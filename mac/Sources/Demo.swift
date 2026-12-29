import AVFoundation
import AppKit

// The invented desktop of demo mode. It reacts to the phone's pointer, scroll and keys, so the whole path
// can be tried without permissions, and it never reads the real screen or sends events to this Mac.
enum Demo {
    private static let lock = NSLock()
    private static var at = CGPoint(x: 0.5, y: 0.5), hit: (CGPoint, Double)?, scroll: CGFloat = 0
    private static var text = "BLUETAIL drives this desktop from an iPhone.\n\n"

    private static let us = Array("asdfhgzxcv·bqweryt123465=97-80]ou[ip·lj'k;\\,/nm.· ") // letters by key position, US layout

    static func handle(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        var i = 0
        func has(_ n: Int) -> Bool { i + n <= d.count }
        func byte(_ o: Int) -> UInt8 { d[d.startIndex + i + o] }
        func point(_ o: Int) -> CGPoint { CGPoint(x: CGFloat(min(max(d.f32(i + o), 0), 1)), y: CGFloat(min(max(d.f32(i + o + 4), 0), 1))) }
        while i < d.count {
            let k = byte(0); i += 1
            switch k {
            case 1: guard has(9) else { return }; at = point(0); i += 9
            case 2: guard has(11) else { return }; at = point(3); if byte(1) == 1 { hit = (at, ProcessInfo.processInfo.systemUptime) }; i += 11
            case 3: guard has(9) else { return }; scroll = min(max(scroll + CGFloat(d.f32(i)), -200), 200); i += 9
            case 4:
                guard has(7) else { return }
                if byte(2) == 1 {
                    let n = Int(d.u16(i)), up = d.u32(i + 3) & 1 == 1
                    if n == 51 { if !text.isEmpty { text.removeLast() } } else if n == 36 { text += "\n" } else if n < us.count, us[n] != "·", d.u32(i + 3) & 14 == 0 {
                        text += up ? String(us[n]).uppercased().replacingOccurrences(of: "1", with: "!").replacingOccurrences(of: "/", with: "?") : String(us[n])
                    }
                }
                i += 7
            case 5:
                guard has(2) else { return }
                let n = Int(d.u16(i)); i += 2
                guard has(n) else { return }
                text = String((text + String(decoding: d[(d.startIndex + i)..<(d.startIndex + i + n)], as: UTF8.self)).suffix(600)); i += n
            default: return
            }
        }
    }

    // Four soft notes, over and over.
    static func tune(_ q: DispatchQueue, _ feed: @escaping (AVAudioPCMBuffer) -> Void) -> DispatchSourceTimer {
        let f = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!, t = DispatchSource.makeTimerSource(queue: q)
        var n = 0
        t.schedule(deadline: .now(), repeating: 0.02, leeway: .milliseconds(1))
        t.setEventHandler {
            let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 960)!; b.frameLength = 960
            for i in 0..<960 {
                let s = Double(n) / 48000, at = s.truncatingRemainder(dividingBy: 0.6), hz = [261.63, 329.63, 392.0, 523.25][Int(s / 0.6) % 4]
                let v = Float(sin(2 * .pi * hz * s) * exp(-at * 5) * min(at * 200, 1) * 0.08)
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v; n += 1
            }
            feed(b)
        }
        t.resume(); return t
    }

    private static func rgb(_ h: Int, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }

    static func draw(_ g: CGContext, _ W: CGFloat, _ H: CGFloat, _ tick: Int) {
        lock.lock(); let text = self.text, hit = self.hit, scroll = self.scroll; lock.unlock()
        g.saveGState(); defer { g.restoreGState() }
        g.translateBy(x: 0, y: H); g.scaleBy(x: W / 1600, y: -H / 900) // a 1600 x 900 page, y down
        let old = NSGraphicsContext.current; NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true); defer { NSGraphicsContext.current = old }
        let t = Double(tick) / 20
        func box(_ r: CGRect, _ c: CGColor, _ k: CGFloat = 0) { g.setFillColor(c); g.addPath(CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil)); g.fillPath() }
        func say(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ c: Int, _ w: NSFont.Weight = .regular, mono: Bool = false, in wide: CGFloat = 900) {
            (s as NSString).draw(with: CGRect(x: x, y: y, width: wide, height: 600), options: .usesLineFragmentOrigin,
                attributes: [.font: mono ? NSFont.monospacedSystemFont(ofSize: size, weight: w) : NSFont.systemFont(ofSize: size, weight: w), .foregroundColor: NSColor(cgColor: rgb(c))!])
        }
        let sky = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0x7CC4FF), rgb(0x2F7DF6), rgb(0x0A2A66)] as CFArray, locations: [0, 0.5, 1])!
        g.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: 900), options: [])
        for (n, c) in [(0, 0x2B6FE0), (1, 0x1B51B4), (2, 0x103A86)] {
            let p = CGMutablePath(); p.move(to: CGPoint(x: 0, y: 900))
            for x in stride(from: 0, through: 1600, by: 20) { p.addLine(to: CGPoint(x: Double(x), y: 560 + Double(n) * 95 + sin(Double(x) / (210 - Double(n) * 30) + t * 0.5 + Double(n)) * 26)) }
            p.addLine(to: CGPoint(x: 1600, y: 900)); p.closeSubpath(); g.addPath(p); g.setFillColor(rgb(c, 0.85)); g.fillPath()
        }
        box(CGRect(x: 0, y: 0, width: 1600, height: 34), rgb(0xFFFFFF, 0.35))
        say("Notes   File   Edit   View   Window", 24, 8, 15, 0x0A1F44, .semibold); say("Demo desktop", 1470, 8, 15, 0x0A1F44)
        func window(_ r: CGRect, _ title: String, _ bg: Int, _ fg: Int) {
            g.setShadow(offset: CGSize(width: 0, height: -14), blur: 40, color: rgb(0, 0.4)); box(r, rgb(bg), 14); g.setShadow(offset: .zero, blur: 0, color: nil)
            for (k, c) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() { g.setFillColor(rgb(c)); g.fillEllipse(in: CGRect(x: r.minX + 18 + CGFloat(k) * 22, y: r.minY + 16, width: 13, height: 13)) }
            say(title, r.minX + 96, r.minY + 13, 15, fg, .semibold)
        }
        window(CGRect(x: 90, y: 90, width: 800, height: 560), "Notes", 0xFFFFFF, 0x1C2733)
        g.saveGState(); g.clip(to: CGRect(x: 90, y: 136, width: 800, height: 500))
        say(text + (Int(t * 2) % 2 == 0 ? "|" : ""), 126, 160 + min(scroll, 60), 27, 0x1C2733, in: 730); g.restoreGState()
        window(CGRect(x: 940, y: 90, width: 570, height: 330), "Traffic", 0x0F1B2D, 0xDCE9FF)
        for k in 0..<18 { let h = 60 + 85 * (1 + sin(t * 0.8 + Double(k) * 0.55)); box(CGRect(x: 972 + Double(k) * 28.5, y: 390 - h, width: 18, height: h), rgb(k % 3 == 0 ? 0x7CC4FF : 0x2F7DF6), 5) }
        window(CGRect(x: 940, y: 460, width: 570, height: 250), "Build", 0x0F1B2D, 0xDCE9FF)
        say("$ make release\n✓ service      4.1 s\n✓ mac app      9.6 s\n✓ tests        all passed", 970, 512, 20, 0x9FE8B5, mono: true, in: 520)
        box(CGRect(x: 520, y: 800, width: 560, height: 78), rgb(0xFFFFFF, 0.3), 22)
        for (k, c) in [0x2F7DF6, 0x28C840, 0xFEBC2E, 0xFF6B6B, 0x9B6BFF, 0x14B8C4, 0x5B6B80].enumerated() { box(CGRect(x: 542 + CGFloat(k) * 75, y: 812, width: 54, height: 54), rgb(c), 14) }
        if let (p, s) = hit { let a = ProcessInfo.processInfo.systemUptime - s; if a < 0.6 {
            let r = 14 + CGFloat(a) * 90; g.setStrokeColor(rgb(0xFFFFFF, 1 - a / 0.6)); g.setLineWidth(5); g.strokeEllipse(in: CGRect(x: p.x * 1600 - r, y: p.y * 900 - r, width: 2 * r, height: 2 * r)) } }
    }
}
