import AVFoundation

// Plays what the Mac plays. A short cushion hides the unevenness of a mobile network; if it runs dry the
// sound waits a moment and goes on, and if it piles up the oldest is dropped, so it never drifts behind.
final class Sound {
    enum Place: String, CaseIterable { case phone, both, mac }
    private let q = DispatchQueue(label: "sound", qos: .userInteractive)
    private let engine = AVAudioEngine(), node = AVAudioPlayerNode()
    private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var conv: AVAudioConverter?, ready: [AVAudioPCMBuffer] = [], queued = 0, playing = false, up = false, off = false
    private var round = 0, watching: [NSObjectProtocol] = []
    private static let opus: AVAudioFormat = {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }()

    init() {
        engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: pcm)
        for n in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.interruptionNotification] { // headphones came or went, or a call
            watching.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { [weak self] _ in self?.q.async { self?.rest() } })
        }
    }
    deinit { watching.forEach(NotificationCenter.default.removeObserver) }

    // `d` = u32 sequence | one Opus packet of 20 ms
    func take(_ d: Data) {
        guard d.count > 4, d.count < 4000 else { return }
        q.async { [self] in
            guard !off, let b = decode(d.dropFirst(4)) else { return }
            if queued + ready.count > 15 { ready.removeAll(); return }
            ready.append(b)
            if !playing, ready.count < 4 { return } // 80 ms
            guard wake() else { ready.removeAll(); return }
            playing = true
            for b in ready { queued += 1; let r = round; node.scheduleBuffer(b, completionCallbackType: .dataConsumed) { [weak self] _ in self?.q.async { self?.done(r) } } }
            ready.removeAll()
        }
    }
    private func done(_ r: Int) { guard r == round else { return }; queued -= 1; if queued <= 0 { queued = 0; playing = false } }

    private func wake() -> Bool {
        if up, engine.isRunning { return true }
        do {
            // Beside the music of the phone, not instead of it; and heard even with the ring switch off, like a video.
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start(); node.play(); up = true
        } catch { up = false }
        return up
    }
    private func rest() { round += 1; node.stop(); engine.stop(); up = false; playing = false; queued = 0; ready.removeAll() }
    func silence() { q.async { [self] in if up { rest() } } }
    func open() { q.async { [self] in off = false } }
    func close() { q.async { [self] in off = true; rest(); try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } }

    private func decode(_ p: Data) -> AVAudioPCMBuffer? {
        if conv == nil { conv = AVAudioConverter(from: Self.opus, to: pcm) }
        let c = AVAudioCompressedBuffer(format: Self.opus, packetCapacity: 1, maximumPacketSize: p.count)
        p.copyBytes(to: c.data.assumingMemoryBound(to: UInt8.self), count: p.count)
        c.byteLength = UInt32(p.count); c.packetCount = 1
        c.packetDescriptions?.pointee = .init(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.count))
        guard let conv, let o = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760) else { return nil }
        var used = false, e: NSError?
        let st = conv.convert(to: o, error: &e) { _, s in if used { s.pointee = .noDataNow; return nil }; used = true; s.pointee = .haveData; return c }
        if st == .error { self.conv = nil; return nil }
        return o.frameLength > 0 ? o : nil
    }
}
