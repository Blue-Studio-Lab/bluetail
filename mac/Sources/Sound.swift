import AVFoundation
import CoreAudio
import ScreenCaptureKit

// What this Mac plays, sent to the phone as Opus. Silence sends nothing. The microphone is never used.
final class Sound: NSObject, SCStreamOutput, SCStreamDelegate {
    enum Place: String { case mac, both, phone } // where it is heard
    private let out: (Data) -> Void
    private let q = DispatchQueue(label: "sound", qos: .userInteractive)
    private var stream: SCStream?, conv: AVAudioConverter?, wait: [AVAudioPCMBuffer] = []
    private var tune: DispatchSourceTimer?
    private var seq: UInt32 = 0, quiet = 0, wanted = false, muting = false
    static let opus: AVAudioFormat = {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }()

    init(_ out: @escaping (Data) -> Void) { self.out = out }

    func play(_ p: Place) {
        q.async { [self] in
            if Session.testPattern { tune?.cancel(); tune = p == .mac ? nil : Demo.tune(q) { [weak self] in self?.feed($0) }; wanted = p != .mac; return }
            if (p == .phone) != muting { muting.toggle(); if muting { Hush.on() } else { Hush.off() } }
            let on = p != .mac
            guard on != wanted else { return }
            wanted = on
            if on { open() } else { stream?.stopCapture { _ in }; stream = nil; wait = [] }
        }
    }

    private func open() {
        Task { [weak self] in
            do {
                guard let d = try await ScreenSession.displays().first, let self else { return }
                let c = SCStreamConfiguration()
                c.capturesAudio = true; c.sampleRate = 48000; c.channelCount = 2; c.excludesCurrentProcessAudio = true
                c.width = 16; c.height = 16; c.minimumFrameInterval = CMTime(value: 1, timescale: 1) // only the sound of this stream is used
                let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: c, delegate: self)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.q)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                try await s.startCapture()
                self.q.async { if self.wanted, self.stream == nil { self.stream = s } else { s.stopCapture { _ in } } }
            } catch { NSLog("sound: %@", error.localizedDescription); self?.again() }
        }
    }
    private func again() { q.asyncAfter(deadline: .now() + 3) { [weak self] in if let self, self.wanted, self.stream == nil { self.open() } } }
    func stream(_ s: SCStream, didStopWithError e: Error) { q.async { if self.stream === s { self.stream = nil; self.again() } } }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of t: SCStreamOutputType) {
        guard t == .audio, wanted, let f = b.formatDescription.map({ AVAudioFormat(cmAudioFormatDescription: $0) }), b.numSamples > 0,
              let p = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(b.numSamples)) else { return }
        p.frameLength = p.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(b, at: 0, frameCount: Int32(b.numSamples), into: p.mutableAudioBufferList) == noErr else { return }
        feed(p)
    }

    func feed(_ p: AVAudioPCMBuffer) {
        var peak: Float = 0
        if let ch = p.floatChannelData { for c in 0..<(p.format.isInterleaved ? 1 : Int(p.format.channelCount)) { for i in 0..<Int(p.frameLength) * (p.format.isInterleaved ? Int(p.format.channelCount) : 1) { peak = max(peak, abs(ch[c][i])) } } }
        quiet = peak < 0.00003 ? quiet + Int(p.frameLength) : 0
        if quiet > 24000 { wait = []; return } // half a second of nothing
        if conv?.inputFormat != p.format { conv = AVAudioConverter(from: p.format, to: Self.opus); conv?.bitRate = 128000 }
        guard let conv else { return }
        wait.append(p)
        while true {
            let o = AVAudioCompressedBuffer(format: Self.opus, packetCapacity: 1, maximumPacketSize: max(conv.maximumOutputPacketSize, 1500))
            var err: NSError?
            let st = conv.convert(to: o, error: &err) { _, s in if self.wait.isEmpty { s.pointee = .noDataNow; return nil }; s.pointee = .haveData; return self.wait.removeFirst() }
            guard st != .error, o.packetCount > 0, let pd = o.packetDescriptions?.pointee, pd.mDataByteSize > 0 else { return }
            var d = Data(capacity: Int(pd.mDataByteSize) + 4)
            d.be(seq); seq &+= 1
            d.append(Data(bytes: o.data + Int(pd.mStartOffset), count: Int(pd.mDataByteSize)))
            out(d)
        }
    }
}

// Silences this Mac's speakers while the sound is heard only on the phone, and gives them back after:
// when the phone leaves, when the app quits, and at the next start if the app was cut short.
enum Hush {
    private static let lock = NSLock(), memo = "hushed"
    private static var users = 0
    private static func at(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain) }
    private static func speakers() -> AudioObjectID? {
        var a = at(kAudioHardwarePropertyDefaultOutputDevice), d = AudioObjectID(0), z = UInt32(4)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &z, &d) == noErr && d != 0 ? d : nil
    }
    private static func uid(_ d: AudioObjectID) -> String? {
        var a = at(kAudioDevicePropertyDeviceUID), z = UInt32(MemoryLayout<CFString?>.size), s: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &s) == noErr ? s?.takeRetainedValue() as String? : nil
    }
    private static func named(_ u: String) -> AudioObjectID? {
        var a = at(kAudioHardwarePropertyDevices), z = UInt32(0); let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &z) == noErr else { return nil }
        var l = [AudioObjectID](repeating: 0, count: Int(z) / 4)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &z, &l) == noErr else { return nil }
        return l.first { uid($0) == u }
    }
    static func muted(_ d: AudioObjectID) -> Bool? {
        var a = at(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), v = UInt32(0), z = UInt32(4)
        return AudioObjectGetPropertyData(d, &a, 0, nil, &z, &v) == noErr ? v != 0 : nil
    }
    @discardableResult private static func mute(_ d: AudioObjectID, _ on: Bool) -> Bool {
        var a = at(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), v: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(d, &a, 0, nil, 4, &v) == noErr
    }
    // Some HDMI monitors leave the volume to the monitor; there the Mac cannot be silenced from here.
    static var can: Bool {
        guard let d = speakers() else { return false }
        var a = at(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), y = DarwinBoolean(false)
        return AudioObjectHasProperty(d, &a) && AudioObjectIsPropertySettable(d, &a, &y) == noErr && y.boolValue
    }
    static func on() {
        lock.lock(); defer { lock.unlock() }
        users += 1
        guard users == 1, let d = speakers(), muted(d) == false, let u = uid(d) else { return } // already silent: leave it as the person had it
        UserDefaults.standard.set(u, forKey: memo); UserDefaults.standard.synchronize()
        mute(d, true)
    }
    static func off() { lock.lock(); defer { lock.unlock() }; users = max(users - 1, 0); if users == 0 { giveBack() } }
    static func quit() { lock.lock(); defer { lock.unlock() }; users = 0; giveBack() }
    private static func giveBack() {
        guard let u = UserDefaults.standard.string(forKey: memo) else { return }
        UserDefaults.standard.removeObject(forKey: memo)
        if let d = named(u) { mute(d, false) }
    }
}
