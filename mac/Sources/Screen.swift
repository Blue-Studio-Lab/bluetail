import AppKit
import CoreMedia
import ScreenCaptureKit
import VideoToolbox
import IOKit.pwr_mgt

struct Want {
    var width = 1600, fps = 30, kbps = 6000
    var region = CGRect(x: 0, y: 0, width: 1, height: 1)
    var display = 0, sound = Sound.Place.mac

    mutating func read(_ p: [String: Any]) {
        if let v = p["w"] as? Int { width = min(max(v, 480), 3840) }
        if let v = p["fps"] as? Int { fps = min(max(v, 5), 60) }
        if let v = p["kbps"] as? Int { kbps = min(max(v, 200), 40000) }
        if let v = p["display"] as? Int { display = v }
        if let v = p["sound"] as? String { sound = Sound.Place(rawValue: v) ?? .mac }
        if let r = p["region"] as? [Double], r.count == 4, r.allSatisfy(\.isFinite) {
            let w = min(max(r[2], 0.05), 1), h = min(max(r[3], 0.05), 1)
            region = CGRect(x: min(max(r[0], 0), 1 - w), y: min(max(r[1], 0), 1 - h), width: w, height: h)
        }
    }
}

// One phone looking at the screen. Everything happens on q.
final class ScreenSession: NSObject, SCStreamOutput, SCStreamDelegate {
    let sid: UInt32
    let input = Input()
    private let out: (UInt8, Data) -> Void
    private lazy var sound = Sound { [sid, out] b in var d = Data(capacity: b.count + 4); d.be(sid); d.append(b); out(Frame.sound, d) }
    private let q = DispatchQueue(label: "screen", qos: .userInteractive)
    private var view = Want()
    private var display: SCDisplay?
    private var stream: SCStream?
    private var enc: VTCompressionSession?
    private var size = (w: 0, h: 0)
    private var epoch: UInt32 = 0, seq: UInt32 = 0
    private var shown = CGRect(x: 0, y: 0, width: 1, height: 1) // what the frames now arriving cover
    private var changing = false, again = false, wantKey = true, stopped = false
    private var lastPixels: CVPixelBuffer?
    private var behind = false, refined = 0, lastSent = 0.0
    private var flying: [(seq: UInt32, at: Double)] = []
    private var rate = 3000.0, base = 9.0, lastDrop = 0.0
    private var timer: DispatchSourceTimer?
    private var awake = IOPMAssertionID(0)
    private var tick = 0

    init(sid: UInt32, out: @escaping (UInt8, Data) -> Void) { self.sid = sid; self.out = out }

    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    static func displays() async throws -> [SCDisplay] {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays
    }

    func start(_ p: [String: Any]) async throws -> [String: Any] {
        view.read(p)
        Session.wake()
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "BLUETAIL is showing the screen" as CFString, &awake)
        var names: [[String: Any]] = [], frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        if !Session.testPattern {
            let ds = try await Self.displays()
            guard !ds.isEmpty else { throw Oops("this Mac has no display on") }
            let d = ds.first { Int($0.displayID) == view.display } ?? ds.first { $0.displayID == CGMainDisplayID() } ?? ds[0]
            display = d
            frame = CGDisplayBounds(d.displayID)
            names = ds.map { x in ["id": Int(x.displayID), "w": x.width, "h": x.height, "name": NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == x.displayID }?.localizedName ?? "Display"] }
        }
        q.sync { input.bounds = frame; self.setSize(frame) }
        if let d = display {
            let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: config(), delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
            try await s.startCapture()
            stream = s
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.pulse() }
        t.resume()
        timer = t
        let m = CGEvent(source: nil)?.location ?? .zero
        q.async { if !self.stopped { self.sound.play(self.view.sound) } }
        return ["sound": true, "canHush": Hush.can, "w": Int(frame.width), "h": Int(frame.height), "displays": names, "canType": AXIsProcessTrusted(), "display": Int(display?.displayID ?? 0),
                "x": Double((m.x - frame.minX) / frame.width), "y": Double((m.y - frame.minY) / frame.height)]
    }

    private func setSize(_ frame: CGRect) {
        let w = min(view.width, Int(frame.width) * 2) & ~15
        let h = Int((Double(w) * frame.height / frame.width).rounded()) & ~1
        if w == size.w && h == size.h && enc != nil { return }
        size = (w, h)
        if let e = enc { VTCompressionSessionInvalidate(e) }
        enc = nil
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
        guard let e = enc else { return }
        for (k, v) in [(kVTCompressionPropertyKey_RealTime, true), (kVTCompressionPropertyKey_AllowFrameReordering, false), (kVTCompressionPropertyKey_MaxFrameDelayCount, 0),
                       (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel), (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100000),
                       (kVTCompressionPropertyKey_ExpectedFrameRate, view.fps)] as [(CFString, Any)] { VTSessionSetProperty(e, key: k, value: v as CFTypeRef) }
        rate = min(rate, Double(view.kbps))
        setRate()
        VTCompressionSessionPrepareToEncodeFrames(e)
        wantKey = true
    }

    private func setRate() {
        guard let e = enc else { return }
        VTSessionSetProperty(e, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(rate * 1000) as CFNumber)
        VTSessionSetProperty(e, key: kVTCompressionPropertyKey_DataRateLimits, value: [Int(rate * 1000 / 8 * 1.5), 1] as CFArray)
    }

    private func config() -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = size.w; c.height = size.h
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(view.fps))
        c.showsCursor = false // the phone draws the pointer itself, so it moves with the finger and not with the network
        c.queueDepth = 5
        c.scalesToFit = true
        c.colorSpaceName = CGColorSpace.sRGB
        if let d = display {
            let b = CGDisplayBounds(d.displayID), r = view.region
            c.sourceRect = CGRect(x: r.minX * b.width, y: r.minY * b.height, width: r.width * b.width, height: r.height * b.height)
        }
        return c
    }

    // A new region or size starts a new epoch with a whole picture; the phone lays it over the old one.
    func change(_ p: [String: Any]) {
        q.async { [self] in
            view.read(p)
            if !stopped { sound.play(view.sound) }
            if changing { again = true } else { apply() }
        }
    }

    private func apply() {
        setSize(input.bounds)
        rate = min(max(rate, 800), Double(view.kbps)); setRate()
        guard let s = stream else { shown = view.region; epoch += 1; wantKey = true; return }
        changing = true
        let region = view.region
        s.updateConfiguration(config()) { [weak self] _ in
            self?.q.asyncAfter(deadline: .now() + 0.034) { // frames already on their way still show the old region
                guard let self else { return }
                self.changing = false
                if self.again { self.again = false; self.apply(); return }
                self.shown = region; self.epoch += 1; self.wantKey = true; self.lastPixels = nil
                self.snapshotSoon()
            }
        }
    }

    // A still screen sends no frame after a change of region, so ask for one.
    private func snapshotSoon() {
        guard let d = display else { return }
        let e = epoch, c = config()
        Task { [weak self] in
            guard let b = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: c), let px = b.imageBuffer else { return }
            self?.q.async { if let self, self.epoch == e, self.lastPixels == nil, !self.changing { self.lastPixels = px; self.refined = 0; self.encode(px) } }
        }
    }

    func key() { q.async { self.wantKey = true; self.behind = true } }

    func stop() {
        q.async { [self] in
            guard !stopped else { return }
            stopped = true
            sound.play(.mac)
            input.releaseAll()
            timer?.cancel()
            stream?.stopCapture { _ in }
            stream = nil
            if let e = enc { VTCompressionSessionInvalidate(e) }
            enc = nil
            IOPMAssertionRelease(awake)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("screen stream stopped: %@", error.localizedDescription)
        out(Frame.json, (try? JSONSerialization.data(withJSONObject: ["m": "screen.lost", "sid": sid])) ?? Data())
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !changing, !stopped, let px = b.imageBuffer,
              let a = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let st = a[.status] as? Int, st == SCFrameStatus.complete.rawValue,
              CVPixelBufferGetWidth(px) == size.w, CVPixelBufferGetHeight(px) == size.h else { return }
        lastPixels = px
        refined = 0
        encode(px)
    }

    private var crowded: Bool {
        guard let f = flying.first else { return false }
        return flying.count >= max(4, view.fps / 4) || Self.now - f.at > max(0.25, base * 2.5)
    }

    private func pulse() {
        tick += 1
        if Session.testPattern { if tick % 2 == 0 { lastPixels = pattern(); refined = 0; if let p = lastPixels { encode(p) } }; return }
        if let f = flying.first, Self.now - f.at > 6 { flying.removeAll(); behind = true; wantKey = true } // acks lost with a broken radio
        guard let px = lastPixels, !crowded else { return }
        if behind || wantKey { encode(px) } else if refined < 4, Self.now - lastSent > 0.15 { refined += 1; encode(px, refine: true) } // a still picture gets sharper
    }

    private func encode(_ px: CVPixelBuffer, refine: Bool = false) {
        guard let e = enc else { return }
        if crowded { behind = true; return }
        behind = false
        let isKey = wantKey
        wantKey = false
        seq += 1
        let n = seq, ep = epoch, reg = shown, t = Self.now
        lastSent = t
        flying.append((n, t))
        let pts = CMTime(seconds: t, preferredTimescale: 90000)
        let props = isKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(e, imageBuffer: px, presentationTimeStamp: pts, duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] st, _, s in
            guard let self else { return }
            guard st == noErr, let s, let d = self.pack(s, n, ep, reg, t) else {
                self.q.async { self.flying.removeAll { $0.seq == n }; self.wantKey = true; self.behind = true }
                return
            }
            self.out(Frame.video, d)
        }
    }

    private func pack(_ s: CMSampleBuffer, _ n: UInt32, _ ep: UInt32, _ r: CGRect, _ t: Double) -> Data? {
        guard let bb = s.dataBuffer, let fd = s.formatDescription else { return nil }
        let att = (CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]])?.first
        let isKey = !((att?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        let dim = CMVideoFormatDescriptionGetDimensions(fd)
        var d = Data(capacity: bb.dataLength + 256)
        d.be(sid); d.be(n); d.be(ep); d.be(UInt64(t * 1e6)); d.append(isKey ? 1 : 0); d.append(1)
        d.be(UInt16(dim.width)); d.be(UInt16(dim.height))
        for v in [r.minX, r.minY, r.width, r.height] { d.be(Float(v)) }
        if isKey {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            d.append(UInt8(count))
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?, z = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &z, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard let p else { return nil }
                d.be(UInt16(z)); d.append(p, count: z)
            }
        }
        guard let body = try? bb.dataBytes() else { return nil }
        d.append(body)
        return d
    }

    // Rate follows the round trip of each picture: up slowly while it is quick, down at once when a
    // queue builds somewhere on the way (4G in a parking lot, not only the home Wi-Fi).
    func ack(_ n: UInt32) {
        q.async { [self] in
            guard let i = flying.firstIndex(where: { $0.seq == n }) else { return }
            let now = Self.now, d = now - flying[i].at
            flying.removeFirst(i + 1)
            base = min(base * 1.002, d)
            if d > base + 0.12, now - lastDrop > max(0.4, d) {
                lastDrop = now; rate = max(300, rate * 0.7); setRate()
            } else if d < base + 0.05, rate < Double(view.kbps), now - lastDrop > 1 {
                let next = min(Double(view.kbps), rate * 1.02)
                if Int(next / 100) != Int(rate / 100) { rate = next; setRate() } else { rate = next }
            }
            if behind, !crowded, let px = lastPixels { encode(px) }
        }
    }

    private func pattern() -> CVPixelBuffer? {
        var px: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.w, size.h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &px)
        guard let px else { return nil }
        CVPixelBufferLockBaseAddress(px, [])
        defer { CVPixelBufferUnlockBaseAddress(px, []) }
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(px), width: size.w, height: size.h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(px),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let W = CGFloat(size.w), H = CGFloat(size.h)
        c.translateBy(x: -shown.minX / shown.width * W, y: -(1 - shown.maxY) / shown.height * H)
        c.scaleBy(x: 1 / shown.width, y: 1 / shown.height)
        Demo.draw(c, W, H, tick)
        return px
    }

    static func thumb() async throws -> [String: Any] {
        guard Session.canSee else { throw Oops("Screen Recording is off for BLUETAIL on this Mac") }
        if Session.testPattern { return [:] }
        guard let d = try await displays().first(where: { $0.displayID == CGMainDisplayID() }) else { throw Oops("this Mac has no display on") }
        let c = SCStreamConfiguration()
        c.width = 960; c.height = 960 * d.height / d.width; c.showsCursor = false
        let i = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: c)
        let j = NSBitmapImageRep(cgImage: i).representation(using: .jpeg, properties: [.compressionFactor: 0.6])
        return ["jpeg": j?.base64EncodedString() ?? ""]
    }
}

struct Oops: LocalizedError { let m: String; init(_ m: String) { self.m = m }; var errorDescription: String? { m } }
