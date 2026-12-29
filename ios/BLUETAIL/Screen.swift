import AVFoundation
import GameController
import SwiftUI
import UIKit

// The Mac's screen. Pictures go straight to the system's hardware layer; nothing is copied or redrawn.
final class ScreenView: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    enum Mode: String { case trackpad, touch }
    let keys = KeyCatcher()
    private let content = UIView(), arrow = UIImageView()
    private var layers: [(epoch: UInt32, full: Bool, l: AVSampleBufferDisplayLayer)] = []
    private var format: CMVideoFormatDescription?
    private var seqSeen: UInt32 = 0
    private var zoom: CGFloat = 1, off = CGPoint.zero
    private(set) var cursor = CGPoint(x: 0.5, y: 0.5)
    var aspect: CGFloat = 16 / 9 { didSet { setNeedsLayout() } }
    var mode = Mode.trackpad
    var speed: CGFloat = 1.6
    var send: ((UInt8, Data) -> Void)?
    var needKey: (() -> Void)?
    var wantView: ((CGRect, Int) -> Void)?
    private var asked = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var askTimer: Timer?
    private var dragging = false, lastTap = 0.0, tapAt = CGPoint.zero, taps: UInt8 = 1
    private var pointerDown: UInt8?
    private var mouseUsed = 0.0
    private var noKeyUntilFull = true
    private var watching: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black; clipsToBounds = true; isMultipleTouchEnabled = true
        addSubview(content); addSubview(keys)
        arrow.image = Self.arrowImage(); arrow.sizeToFit(); addSubview(arrow)
        let fingers = [UITouch.TouchType.direct.rawValue as NSNumber, UITouch.TouchType.pencil.rawValue as NSNumber]
        func add(_ g: UIGestureRecognizer) { g.delegate = self; g.allowedTouchTypes = fingers; addGestureRecognizer(g) }
        let t1 = UITapGestureRecognizer(target: self, action: #selector(tap1)); add(t1)
        let t2 = UITapGestureRecognizer(target: self, action: #selector(tap2)); t2.numberOfTouchesRequired = 2; add(t2)
        let p1 = UIPanGestureRecognizer(target: self, action: #selector(pan1)); p1.maximumNumberOfTouches = 1; add(p1)
        let p2 = UIPanGestureRecognizer(target: self, action: #selector(pan2)); p2.minimumNumberOfTouches = 2; p2.maximumNumberOfTouches = 2; add(p2)
        add(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        let h = UILongPressGestureRecognizer(target: self, action: #selector(hold)); h.minimumPressDuration = 0.4; add(h)
        // A real mouse or trackpad on the iPad: its position is the pointer's position.
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        let w = UIPanGestureRecognizer(target: self, action: #selector(wheel)); w.allowedScrollTypesMask = .all; w.allowedTouchTypes = []; addGestureRecognizer(w)
        addInteraction(UIPointerInteraction(delegate: self))
        buildPad()
        // On the iPhone a mouse is not a pointer; read it directly.
        if UIDevice.current.userInterfaceIdiom == .phone {
            GCMouse.mice().forEach(mouse)
            watching.append(NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] n in (n.object as? GCMouse).map { self?.mouse($0) } })
        }
    }
    // The on-screen trackpad: the same gestures, on a surface that does not cover the picture.
    let pad = UIView()
    private var glide: CADisplayLink?, slide = CGPoint.zero
    private func buildPad() {
        pad.isMultipleTouchEnabled = true; pad.isAccessibilityElement = true; pad.accessibilityLabel = String(localized: "Trackpad"); pad.accessibilityTraits = .allowsDirectInteraction
        func add(_ g: UIGestureRecognizer) { g.delegate = self; pad.addGestureRecognizer(g) }
        add(UITapGestureRecognizer(target: self, action: #selector(tap1)))
        let t2 = UITapGestureRecognizer(target: self, action: #selector(tap2)); t2.numberOfTouchesRequired = 2; add(t2)
        let p1 = UIPanGestureRecognizer(target: self, action: #selector(pan1)); p1.maximumNumberOfTouches = 1; add(p1)
        let p2 = UIPanGestureRecognizer(target: self, action: #selector(pan2)); p2.minimumNumberOfTouches = 2; p2.maximumNumberOfTouches = 2; add(p2)
        add(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        let h = UILongPressGestureRecognizer(target: self, action: #selector(hold)); h.minimumPressDuration = 0.35; h.allowableMovement = 6; add(h)
    }
    private var strip = false // the pan started on the scroll strip at the right of the pad
    private func fling(_ v: CGPoint) {
        glide?.invalidate(); glide = nil
        guard hypot(v.x, v.y) > 250 else { return }
        slide = v
        glide = CADisplayLink(target: self, selector: #selector(slideOn)); glide?.add(to: .main, forMode: .common)
    }
    @objc private func slideOn(_ l: CADisplayLink) {
        let dt = CGFloat(l.targetTimestamp - l.timestamp)
        scroll(slide.x * dt * 2, slide.y * dt * 2)
        let k = pow(0.05, dt); slide.x *= k; slide.y *= k
        if hypot(slide.x, slide.y) < 20 || window == nil { l.invalidate(); glide = nil }
    }
    func button(_ b: UInt8, _ down: Bool) { if down { UIImpactFeedbackGenerator(style: .light).impactOccurred() }; press(b, down, b == 0 ? (down ? count() : taps) : 1) }
    // Typing on a phone: come close to where the text goes, and step back afterwards.
    private var before: CGFloat?
    func closeUp(_ on: Bool) {
        if on, zoom < 1.5, bounds.width < 600 { before = zoom; zoom = 2.2; off = CGPoint(x: (0.5 - cursor.x) * content.bounds.width * zoom, y: (0.5 - cursor.y) * content.bounds.height * zoom) }
        else if !on, let b = before { before = nil; zoom = b } else { return }
        UIView.animate(withDuration: 0.25) { self.place() }; askSoon()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { watching.forEach(NotificationCenter.default.removeObserver) }

    private static func arrowImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 18, height: 26)).image { _ in
            let p = UIBezierPath()
            for (i, q) in [(1.5, 1.5), (1.5, 19), (5.8, 15.2), (9, 22.6), (12, 21.3), (8.9, 14.2), (14.6, 13.8)].enumerated() { let c = CGPoint(x: q.0, y: q.1); if i == 0 { p.move(to: c) } else { p.addLine(to: c) } }
            p.close(); UIColor.black.setFill(); p.fill(); UIColor.white.setStroke(); p.lineWidth = 1.5; p.lineJoinStyle = .round; p.stroke()
        }
    }

    // MARK: Pictures

    func picture(_ d: Data) {
        guard d.count > 37 else { return }
        let seq = d.u32(0), epoch = d.u32(4), key = d[d.startIndex + 16] & 1 == 1
        var ack = Data(); ack.be(seq); send?(0x13, ack)
        let r = CGRect(x: d.f32(22), y: d.f32(26), width: d.f32(30), height: d.f32(34))
        var at = 38
        if key {
            var sets: [Data] = []
            let n = Int(d[d.startIndex + at]); at += 1
            for _ in 0..<n { guard at + 2 <= d.count else { return }; let z = d.u16(at); at += 2; guard at + z <= d.count else { return }; sets.append(Data(d[(d.startIndex + at)..<(d.startIndex + at + z)])); at += z }
            var f: CMVideoFormatDescription?
            let ns = sets.map { $0 as NSData }
            let ps = ns.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            withExtendedLifetime(ns) { _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ps.count, parameterSetPointers: ps, parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &f) }
            format = f; noKeyUntilFull = false
        } else if seq != seqSeen &+ 1 { noKeyUntilFull = true; needKey?() }
        seqSeen = seq
        guard !noKeyUntilFull, let format else { return }
        let l = layer(epoch, r, key)
        let body = d[(d.startIndex + at)...]
        var bb: CMBlockBuffer?, sb: CMSampleBuffer?, size = body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr, let bb else { return }
        _ = body.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: size) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard let sb else { return }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary] { a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true; if !key { a.first?[kCMSampleAttachmentKey_NotSync] = true } }
        let rr = l.sampleBufferRenderer
        if rr.status == .failed || rr.requiresFlushToResumeDecoding { rr.flush(); if !key { noKeyUntilFull = true; needKey?(); return } }
        rr.enqueue(sb)
    }

    // Each change of region comes as a new layer over the old one, so zooming never shows a jump.
    private func layer(_ e: UInt32, _ r: CGRect, _ key: Bool) -> AVSampleBufferDisplayLayer {
        if let l = layers.last, l.epoch == e { return l.l }
        let l = AVSampleBufferDisplayLayer(), b = content.bounds
        l.videoGravity = .resize
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.frame = CGRect(x: r.minX * b.width, y: r.minY * b.height, width: r.width * b.width, height: r.height * b.height)
        content.layer.addSublayer(l)
        CATransaction.commit()
        l.setValue(NSValue(cgRect: r), forKey: "region")
        layers.append((e, r.width > 0.99 && r.height > 0.99, l))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, let top = self.layers.last?.epoch else { return }
            let keep = self.layers.last { $0.full }?.epoch
            self.layers.removeAll { x in if x.epoch != top && x.epoch != keep { x.l.removeFromSuperlayer(); return true }; return false }
        }
        return l
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = min(bounds.width, bounds.height * aspect)
        guard w > 0 else { return }
        content.transform = .identity
        content.bounds = CGRect(x: 0, y: 0, width: w, height: w / aspect)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for x in layers { if let r = (x.l.value(forKey: "region") as? NSValue)?.cgRectValue { x.l.frame = CGRect(x: r.minX * w, y: r.minY * w / aspect, width: r.width * w, height: r.height * w / aspect) } }
        CATransaction.commit()
        place()
        askSoon()
    }

    private func place() {
        let s = CGSize(width: content.bounds.width * zoom, height: content.bounds.height * zoom)
        let mx = max(0, (s.width - bounds.width) / 2), my = max(0, (s.height - bounds.height) / 2)
        off = CGPoint(x: min(max(off.x, -mx), mx), y: min(max(off.y, -my), my))
        content.transform = CGAffineTransform(scaleX: zoom, y: zoom)
        content.center = CGPoint(x: bounds.midX + off.x, y: bounds.midY + off.y)
        let p = content.convert(CGPoint(x: cursor.x * content.bounds.width, y: cursor.y * content.bounds.height), to: self)
        arrow.frame.origin = CGPoint(x: p.x - 1.5, y: p.y - 1.5)
    }

    private func askSoon() {
        askTimer?.invalidate()
        askTimer = .scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in self?.askNow() }
    }
    private func askNow() {
        guard content.bounds.width > 0 else { return }
        let v = content.convert(bounds, from: self).intersection(content.bounds)
        guard !v.isNull else { return }
        var r = CGRect(x: 0, y: 0, width: 1, height: 1)
        if zoom > 1.15 {
            // Same proportions as the screen, with a margin around what is seen.
            let s = min(1, max(v.width / content.bounds.width, v.height / content.bounds.height) * 1.15)
            let cx = v.midX / content.bounds.width, cy = v.midY / content.bounds.height
            r = CGRect(x: min(max(cx - s / 2, 0), 1 - s), y: min(max(cy - s / 2, 0), 1 - s), width: s, height: s)
        }
        if abs(r.minX - asked.minX) + abs(r.minY - asked.minY) + abs(r.width - asked.width) < 0.02, seqSeen > 0 { return }
        asked = r
        wantView?(r, Int(content.bounds.width * (window?.screen.scale ?? 3)))
    }
    func forgetView() { asked = .zero; seqSeen = 0; noKeyUntilFull = true }

    // MARK: Pointer

    private func at(_ p: CGPoint) -> CGPoint { let c = content.convert(p, from: self); return CGPoint(x: min(max(c.x / content.bounds.width, 0), 1), y: min(max(c.y / content.bounds.height, 0), 1)) }
    private func move(to p: CGPoint) {
        cursor = p
        var d = Data([1]); d.be(Float(p.x)); d.be(Float(p.y)); d.append(0); send?(0x12, d)
        place()
    }
    private func press(_ b: UInt8, _ down: Bool, _ clicks: UInt8 = 1) {
        var d = Data([2, b, down ? 1 : 0, clicks]); d.be(Float(cursor.x)); d.be(Float(cursor.y)); send?(0x12, d)
    }
    private func count() -> UInt8 {
        let n = CACurrentMediaTime()
        taps = n - lastTap < 0.4 && hypot((cursor.x - tapAt.x) * content.bounds.width, (cursor.y - tapAt.y) * content.bounds.height) < 14 ? min(taps + 1, 3) : 1
        lastTap = n; tapAt = cursor
        return taps
    }
    private func click(_ b: UInt8) { let c = b == 0 ? count() : 1; press(b, true, c); press(b, false, c) }
    private func scroll(_ x: CGFloat, _ y: CGFloat) { var d = Data([3]); d.be(Float(x)); d.be(Float(y)); d.append(0); send?(0x12, d) }
    private func nudge(_ dx: CGFloat, _ dy: CGFloat) {
        let w = content.bounds.width * zoom, h = content.bounds.height * zoom
        let p = CGPoint(x: min(max(cursor.x + dx / w, 0), 1), y: min(max(cursor.y + dy / h, 0), 1))
        move(to: p)
        guard zoom > 1 else { return } // the picture follows the pointer
        let s = CGPoint(x: arrow.frame.minX, y: arrow.frame.minY), m: CGFloat = 60
        off.x += max(0, m - s.x) - max(0, s.x - (bounds.width - m)); off.y += max(0, m - s.y) - max(0, s.y - (bounds.height - m))
        place(); askSoon()
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { a is UIPinchGestureRecognizer && b is UIPanGestureRecognizer || b is UIPinchGestureRecognizer && a is UIPanGestureRecognizer }
    private var mouseJustNow: Bool { CACurrentMediaTime() - mouseUsed < 0.4 }

    @objc private func tap1(_ g: UITapGestureRecognizer) { if mouseJustNow { return }; glide?.invalidate(); if mode == .touch, g.view === self { move(to: at(g.location(in: self))) }; click(0) }
    @objc private func tap2(_ g: UITapGestureRecognizer) { if mode == .touch, g.view === self { move(to: at(g.location(in: self))) }; click(1) }
    @objc private func hold(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if mode == .touch, g.view === self { move(to: at(g.location(in: self))) }
            dragging = true; last = g.location(in: self); press(0, true)
        case .changed:
            let p = g.location(in: self)
            if mode == .touch, g.view === self { move(to: at(p)) } else { nudge((p.x - last.x) * speed, (p.y - last.y) * speed) }
            last = p
        case .ended, .cancelled, .failed: if dragging { dragging = false; press(0, false) }
        default: break
        }
    }
    private var last = CGPoint.zero
    @objc private func pan1(_ g: UIPanGestureRecognizer) {
        if mouseJustNow { g.setTranslation(.zero, in: self); return }
        let t = g.translation(in: self); g.setTranslation(.zero, in: self)
        if g.state == .began { glide?.invalidate(); strip = g.view === pad && g.location(in: pad).x > pad.bounds.width - 40 }
        if strip { scroll(0, t.y * 3); if g.state == .ended { fling(CGPoint(x: 0, y: g.velocity(in: self).y * 1.5)) }; return }
        if mode == .touch, g.view === self { off.x += t.x; off.y += t.y; place(); askSoon(); return }
        let v = hypot(g.velocity(in: self).x, g.velocity(in: self).y), k = speed * (0.7 + min(v / 900, 1.6))
        nudge(t.x * k, t.y * k)
    }
    @objc private func pan2(_ g: UIPanGestureRecognizer) { if pinching { return }; let t = g.translation(in: self); g.setTranslation(.zero, in: self); if g.state == .began { glide?.invalidate() }; scroll(t.x * 2, t.y * 2); if g.state == .ended { fling(g.velocity(in: self)) } }
    private var pinching = false
    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        if g.state == .ended || g.state == .cancelled { pinching = false; askSoon(); return }
        if !pinching, abs(g.scale - 1) < 0.08 { return }
        pinching = true
        let p = g.view === self ? g.location(in: self) : arrow.frame.origin, z = min(max(zoom * g.scale, 1), 10), k = z / zoom
        off.x = (off.x - (p.x - bounds.midX)) * k + (p.x - bounds.midX); off.y = (off.y - (p.y - bounds.midY)) * k + (p.y - bounds.midY)
        zoom = z; g.scale = 1; place(); askSoon()
    }

    func pointerInteraction(_ i: UIPointerInteraction, styleFor r: UIPointerRegion) -> UIPointerStyle? { .hidden() }
    @objc private func hover(_ g: UIHoverGestureRecognizer) { if g.state == .changed || g.state == .began { mouseAt(g.location(in: self)) } }
    private func mouseAt(_ p: CGPoint) {
        move(to: at(p))
        guard zoom > 1 else { return }
        let m: CGFloat = 40, k: CGFloat = 0.25 // pushing an edge pans the zoomed picture
        off.x += (max(0, m - p.x) - max(0, p.x - (bounds.width - m))) * k; off.y += (max(0, m - p.y) - max(0, p.y - (bounds.height - m))) * k
        place(); askSoon()
    }
    @objc private func wheel(_ g: UIPanGestureRecognizer) { let t = g.translation(in: self); g.setTranslation(.zero, in: self); scroll(t.x, t.y) }

    override func touchesBegan(_ ts: Set<UITouch>, with e: UIEvent?) {
        guard let t = ts.first, t.type == .indirectPointer else { return super.touchesBegan(ts, with: e) }
        move(to: at(t.location(in: self)))
        let m = e?.buttonMask ?? .primary
        let b: UInt8 = m.contains(.secondary) ? 1 : m.contains(.button(3)) ? 2 : 0
        pointerDown = b; press(b, true, b == 0 ? count() : 1)
    }
    override func touchesMoved(_ ts: Set<UITouch>, with e: UIEvent?) {
        guard let t = ts.first, t.type == .indirectPointer else { return super.touchesMoved(ts, with: e) }
        mouseAt(t.location(in: self))
    }
    override func touchesEnded(_ ts: Set<UITouch>, with e: UIEvent?) { if let b = pointerDown, ts.first?.type == .indirectPointer { pointerDown = nil; press(b, false, b == 0 ? taps : 1) } else { super.touchesEnded(ts, with: e) } }
    override func touchesCancelled(_ ts: Set<UITouch>, with e: UIEvent?) { touchesEnded(ts, with: e) }

    private func mouse(_ m: GCMouse) {
        guard let i = m.mouseInput else { return }
        i.mouseMovedHandler = { [weak self] _, x, y in guard let self, self.window != nil else { return }; self.mouseUsed = CACurrentMediaTime(); self.nudge(CGFloat(x), CGFloat(-y)) }
        let b = { [weak self] (n: UInt8, down: Bool) in guard let self, self.window != nil else { return }; self.mouseUsed = CACurrentMediaTime(); self.press(n, down, n == 0 ? (down ? self.count() : self.taps) : 1) }
        i.leftButton.pressedChangedHandler = { _, _, d in b(0, d) }
        i.rightButton?.pressedChangedHandler = { _, _, d in b(1, d) }
        i.middleButton?.pressedChangedHandler = { _, _, d in b(2, d) }
        i.scroll.valueChangedHandler = { [weak self] _, x, y in if self?.window != nil { self?.scroll(CGFloat(x) * 4, CGFloat(y) * 4) } }
    }

    func start(at p: CGPoint) { cursor = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)); place() }
    func tapKey(_ t: Tap, _ f: UInt32) {
        var d = Data()
        func k(_ c: UInt16) { for down in [UInt8(1), 0] { d.append(4); d.be(c); d.append(down); d.be(f) } }
        switch t {
        case .key(let c): k(c)
        case .text(let s):
            if f != 0, let ch = s.lowercased().first, let c = MacKey.of[ch] { k(c) } else { let u = Data(s.utf8.prefix(60000)); d.append(5); d.be(UInt16(u.count)); d.append(u) }
        }
        send?(0x12, d)
    }
    func rawKey(_ c: UInt16, _ down: Bool, _ f: UInt32) { var d = Data([4]); d.be(c); d.append(down ? 1 : 0); d.be(f); send?(0x12, d) }
}

enum Quality: String, CaseIterable, Identifiable {
    case saver, normal, sharp
    var id: String { rawValue }
    var name: LocalizedStringKey { switch self { case .saver: "Save data"; case .normal: "Normal"; case .sharp: "Sharpest" } }
    var view: J { switch self { case .saver: ["fps": 15, "kbps": 1500]; case .normal: ["fps": 30, "kbps": 8000]; case .sharp: ["fps": 60, "kbps": 25000] } }
    var most: Int { switch self { case .saver: 1280; case .normal: 2560; case .sharp: 3840 } }
}

@MainActor @Observable final class ScreenModel {
    let h: Host
    @ObservationIgnored let view = ScreenView()
    let mods = Mods()
    var problem: String?
    var ready = false
    var typing = false
    var displays: [J] = []
    var display = 0
    var quality = Quality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .normal { didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality"); push() } }
    var mode = ScreenView.Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .trackpad { didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode"); view.mode = mode } }
    var speed = UserDefaults.standard.object(forKey: "speed") as? Double ?? 1.6 { didSet { UserDefaults.standard.set(speed, forKey: "speed"); view.speed = speed } }
    var place = Sound.Place(rawValue: UserDefaults.standard.string(forKey: "sound") ?? "") ?? .both { didSet { UserDefaults.standard.set(place.rawValue, forKey: "sound"); if place == .mac { sound.silence() }; if place == .phone, !canHush { note = String(localized: "The speakers of this Mac cannot be silenced from here, so the sound is heard in both places.") }; push() } }
    var hears = false
    var canHush = false
    @ObservationIgnored private let sound = Sound()
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var region: [Double] = [0, 0, 1, 1]
    @ObservationIgnored private var width = 1600
    @ObservationIgnored private var turn = 0 // SwiftUI may take a page away and put it back at once: closing ends the turn that was open, not the next

    init(_ h: Host) {
        self.h = h
        view.mode = mode; view.speed = speed
        view.keys.onTap = { [weak self] t, f in guard let self else { return }; self.view.tapKey(t, f | self.mods.take()) }
        view.keys.onKey = { [weak self] c, d, f in self?.view.rawKey(c, d, f) }
        view.wantView = { [weak self] r, w in guard let self else { return }; self.region = [r.minX, r.minY, r.width, r.height].map(Double.init); self.width = w; self.push() }
    }
    private var params: J { quality.view.merging(["w": min(width, quality.most), "region": region, "display": display, "sound": place.rawValue]) { $1 } }
    private func push() { link?.send(params) }

    func run() async {
        turn += 1
        let me = turn
        var over: Bool { me != turn || Task.isCancelled }
        sound.open()
        var wait = 0.5
        while !over {
            do {
                if !h.up { await h.connect(nil) }
                let l = try await h.channel("screen")
                if over { l.close(); return }
                view.forgetView(); region = [0, 0, 1, 1]
                l.send(params)
                let r = try await l.readJSON(), s = r["screen"] as? J ?? [:]
                if over { l.close(); return }
                link = l; problem = nil; wait = 0.5
                hears = s["sound"] as? Bool ?? false && h.role == "full"; canHush = s["canHush"] as? Bool ?? false
                displays = s["displays"] as? [J] ?? []
                display = Int(num(s["display"]))
                view.aspect = max(num(s["w"]), 1) / max(num(s["h"]), 1)
                view.start(at: CGPoint(x: num(s["x"]), y: num(s["y"])))
                view.send = { [weak l] t, d in l?.send(t, d) }
                view.needKey = { [weak l, weak self] in if let self { l?.send(self.params) } }
                ready = true
                while !over { let (t, b) = try await l.read(); if t == 0x10 { view.picture(b) } else if t == 0x14, place != .mac { sound.take(b) } }
            } catch {
                if over { return }
                link?.close(); link = nil; ready = false
                problem = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(wait)); wait = min(wait * 2, 5)
        }
    }
    var note: String?
    func desk(_ c: String, _ p: J = [:]) { Task { do { try await h.ask(c, p) } catch { note = error.localizedDescription } } }
    func change(_ d: Int) { display = d; link?.close() }
    func close() { turn += 1; sound.close(); view.keys.letGo(); link?.close() }
    func shortcut(_ k: UInt16, _ f: UInt32) { view.tapKey(.key(k), f) }
}

struct Hold<V: UIView>: UIViewRepresentable { let v: V; func makeUIView(context: Context) -> V { v }; func updateUIView(_ v: V, context: Context) {} }

struct PadPanel: View {
    let view: ScreenView
    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .trailing) {
                RoundedRectangle(cornerRadius: 14).fill(Color(red: 0.153, green: 0.204, blue: 0.259))
                VStack(spacing: 7) { ForEach(0..<5, id: \.self) { _ in Capsule().fill(.white.opacity(0.28)).frame(width: 14, height: 3) } }.padding(.trailing, 12)
                Hold(v: view.pad)
            }
            HStack(spacing: 8) { side(0, "Left click"); side(1, "Right click") }.frame(height: 50)
        }.padding(10)
    }
    func side(_ b: UInt8, _ n: LocalizedStringKey) -> some View { PressPad(name: n) { view.button(b, $0) } }
}

// Presses for as long as the finger stays, so one thumb can hold while the other drags.
struct PressPad: View {
    let name: LocalizedStringKey, press: (Bool) -> Void
    @State private var down = false
    var body: some View {
        RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.153, green: 0.204, blue: 0.259).mix(with: .white, by: down ? 0.25 : 0.06))
            .overlay(Text(name).font(.ui(15)).foregroundStyle(.white.opacity(0.85)))
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in if !down { down = true; press(true) } }.onEnded { _ in down = false; press(false) })
            .onDisappear { if down { press(false) } }
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(name)).accessibilityAddTraits(.isButton).accessibilityAction { press(true); press(false) }
    }
}

struct ScreenPage: View {
    @State private var m: ScreenModel
    @State private var bar = true
    @State private var writing = false
    @State private var pad = GCMouse.mice().isEmpty && (UserDefaults.standard.object(forKey: "pad") as? Bool ?? true)
    @Environment(\.dismiss) var dismiss
    @Environment(Fleet.self) var fleet
    init(h: Host) { _m = State(initialValue: ScreenModel(h)) }
    var body: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height || g.size.width > 700, showPad = pad && !m.typing
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    Hold(v: m.view).ignoresSafeArea(.container)
                    if !m.ready {
                        VStack(spacing: 16) { Fluke(filled: m.problem == nil ? 3 : 1); Text(m.problem ?? String(localized: "Opening the screen")).font(.ui(17)).multilineTextAlignment(.center) }
                            .foregroundStyle(.white).padding(32).frame(maxWidth: .infinity, maxHeight: .infinity).environment(\.colorScheme, .dark)
                    }
                    tools
                }
                .overlay(alignment: .bottomTrailing) { if showPad && wide { PadPanel(view: m.view).frame(width: 330, height: 250).background(.black.opacity(0.5), in: .rect(cornerRadius: 20)).padding(12) } }
                if showPad && !wide { PadPanel(view: m.view).frame(height: g.size.height * 0.4) }
                if m.typing {
                    if writing { Composer { m.view.tapKey(.text($0), 0); if $1 { m.view.tapKey(.key(36), 0) } } }
                    KeyBar(mods: m.mods, mac: true, writing: $writing, tap: { m.view.tapKey($0, $1) }, hide: { type(false) })
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden().persistentSystemOverlays(.hidden).defersSystemGestures(on: .all)
        .task { await m.run() }
        .alert("That did not work", isPresented: Binding(get: { m.note != nil }, set: { if !$0 { m.note = nil } })) { Button("OK") {} } message: { Text(m.note ?? "") }
        .onChange(of: writing) { _, w in if !w, m.typing { m.view.keys.becomeFirstResponder() } }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; if GCKeyboard.coalesced != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { _ = m.view.keys.becomeFirstResponder() } } }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in m.typing = false; writing = false; _ = m.view.keys.becomeFirstResponder() }
        .onReceive(NotificationCenter.default.publisher(for: .GCMouseDidConnect)) { _ in pad = false }
        .onReceive(NotificationCenter.default.publisher(for: .GCMouseDidDisconnect)) { _ in pad = UserDefaults.standard.object(forKey: "pad") as? Bool ?? true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false; m.close() }
    }
    var tools: some View {
        @Bindable var m = m
        return HStack(spacing: 2) {
            if bar {
                glyph("xmark", "Close") { dismiss() }
                SpaceMenu(label: glyphLabel("square.grid.2x2"))
                glyph(pad ? "rectangle.and.hand.point.up.left.fill" : "rectangle.and.hand.point.up.left", "Trackpad") { if m.typing { type(false); pad = true } else { pad.toggle() }; UserDefaults.standard.set(pad, forKey: "pad") }
                glyph("keyboard", "Keyboard") { type(!m.typing) }
                if m.hears {
                    Menu {
                        Picker("Sound", selection: $m.place) {
                            Label("Only on this device", systemImage: "iphone").tag(Sound.Place.phone)
                            Label("Here and on the Mac", systemImage: "speaker.wave.2").tag(Sound.Place.both)
                            Label("Only on the Mac", systemImage: "desktopcomputer").tag(Sound.Place.mac)
                        }.pickerStyle(.inline)
                    } label: { glyphLabel(m.place == .mac ? "speaker.slash" : m.place == .phone ? "speaker.wave.2.fill" : "speaker.wave.2") }.accessibilityLabel("Sound")
                }
                Menu {
                    Section("Desktops") {
                        let n = Int(num(m.h.status["desktops"])), now = Int(num(m.h.status["desktop"]))
                        if n > 0 { ForEach(1...n, id: \.self) { i in Button("Desktop \(i)", systemImage: i == now ? "checkmark" : "macwindow") { m.desk("desktop.go", ["n": i]) } } }
                        Button("New desktop", systemImage: "plus") { m.desk("desktop.add") }
                        Button("All windows", systemImage: "rectangle.3.group") { m.shortcut(126, 2) }
                        Button("Search", systemImage: "magnifyingglass") { m.shortcut(49, 8) }
                    }
                    Section("Clipboard") {
                        Button("Send to the Mac", systemImage: "arrow.up.doc") { let t = UIPasteboard.general.string ?? ""; Task { try? await m.h.ask("clip.set", ["text": t]) } }
                        Button("Bring from the Mac", systemImage: "arrow.down.doc") { Task { if let r = try? await m.h.ask("clip.get") as? J { UIPasteboard.general.setItems([["public.utf8-plain-text": r["text"] as? String ?? ""]], options: [.localOnly: true]) } } }
                    }
                    if m.displays.count > 1 { Picker("Display", selection: Binding(get: { m.display }, set: { m.change($0) })) { ForEach(m.displays.indices, id: \.self) { i in Text(m.displays[i]["name"] as? String ?? "").tag(Int(num(m.displays[i]["id"]))) } } }
                    Picker("Finger on the picture", selection: $m.mode) { Text("Like a trackpad").tag(ScreenView.Mode.trackpad); Text("Touch the screen").tag(ScreenView.Mode.touch) }
                    Picker("Pointer speed", selection: $m.speed) { Text("Slow").tag(1.0); Text("Normal").tag(1.6); Text("Fast").tag(2.6) }
                    Picker("Picture", selection: $m.quality) { ForEach(Quality.allCases) { Text($0.name).tag($0) } }
                } label: { glyphLabel("ellipsis") }.accessibilityLabel("More")
            }
            glyph(bar ? "chevron.up" : "chevron.down", bar ? "Hide the bar" : "Show the bar") { withAnimation { bar.toggle() } }
        }
        .padding(.horizontal, 6).background(.black.opacity(0.55), in: .capsule).padding(.top, 6)
    }
    func type(_ on: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { m.typing = on }
        if on { m.view.keys.becomeFirstResponder(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { m.view.closeUp(true) } }
        else { writing = false; m.view.closeUp(false); if GCKeyboard.coalesced == nil { m.view.keys.resignFirstResponder(); UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) } }
    }
    func glyphLabel(_ s: String) -> some View { Image(systemName: s).font(.system(size: 18)).foregroundStyle(.white).frame(width: 46, height: 44).contentShape(.rect) }
    func glyph(_ s: String, _ n: LocalizedStringKey, _ f: @escaping () -> Void) -> some View { Button(action: f) { glyphLabel(s) }.accessibilityLabel(n) }
}
