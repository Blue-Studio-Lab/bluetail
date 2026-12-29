import AppKit

// Turns the phone's events into real pointer and keyboard events. Needs Accessibility.
final class Input {
    private let src = CGEventSource(stateID: .hidSystemState)
    private var down: Set<UInt8> = [], keys: Set<UInt16> = []
    private var at = CGPoint.zero
    private var held: UInt32 = 0 // modifier keys down now, so Command-click and Shift-click work
    private static let modKeys: [UInt16: UInt32] = [56: 1, 60: 1, 59: 2, 62: 2, 58: 4, 61: 4, 55: 8, 54: 8]
    var bounds = CGRect.zero
    private let lock = NSRecursiveLock()

    private func flags(_ f: UInt32) -> CGEventFlags {
        var o = CGEventFlags()
        for (bit, v) in [(1, .maskShift), (2, .maskControl), (4, .maskAlternate), (8, .maskCommand), (16, .maskAlphaShift), (32, .maskSecondaryFn)] as [(UInt32, CGEventFlags)] where f & bit != 0 { o.insert(v) }
        return o
    }

    private func place(_ x: Float, _ y: Float) {
        guard x.isFinite, y.isFinite else { return }
        at = CGPoint(x: bounds.minX + CGFloat(min(max(x, 0), 1)) * (bounds.width - 1), y: bounds.minY + CGFloat(min(max(y, 0), 1)) * (bounds.height - 1))
    }

    private func mouse(_ type: CGEventType, _ b: CGMouseButton, clicks: Int64 = 0) {
        let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: at, mouseButton: b)
        e?.flags = flags(held)
        if clicks > 0 { e?.setIntegerValueField(.mouseEventClickState, value: clicks) }
        e?.post(tap: .cghidEventTap)
    }

    private func button(_ n: UInt8, _ isDown: Bool, _ clicks: UInt8) {
        let b: CGMouseButton = n == 1 ? .right : n == 2 ? .center : .left
        let t: CGEventType = n == 1 ? (isDown ? .rightMouseDown : .rightMouseUp) : n == 2 ? (isDown ? .otherMouseDown : .otherMouseUp) : (isDown ? .leftMouseDown : .leftMouseUp)
        if isDown { down.insert(n) } else { down.remove(n) }
        mouse(t, b, clicks: Int64(max(clicks, 1)))
    }

    private func key(_ code: UInt16, _ isDown: Bool, _ f: UInt32) {
        if isDown { keys.insert(code) } else { keys.remove(code) }
        if let m = Self.modKeys[code] { if isDown { held |= m } else { held &= ~m } }
        let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: isDown)
        var fl = flags(f | held)
        if (123...126).contains(code) { fl.insert(.maskNumericPad); fl.insert(.maskSecondaryFn) }
        e?.flags = fl
        e?.post(tap: .cghidEventTap)
    }

    private func type(_ s: String) {
        for ch in s {
            if ch == "\n" { key(36, true, 0); key(36, false, 0); continue }
            let u = Array(String(ch).utf16)
            for d in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: d)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    func releaseAll() {
        lock.lock(); defer { lock.unlock() }
        for b in down { button(b, false, 1) }
        for k in keys { key(k, false, 0) }
        held = 0
    }

    func handle(_ d: Data) {
        if Session.testPattern { Demo.handle(d); return } // the demo never touches the real pointer or keyboard
        lock.lock(); defer { lock.unlock() }
        var i = 0
        func has(_ n: Int) -> Bool { i + n <= d.count }
        func byte(_ o: Int) -> UInt8 { d[d.startIndex + i + o] }
        while i < d.count {
            let k = byte(0); i += 1
            switch k {
            case 1:
                guard has(9) else { return }
                place(d.f32(i), d.f32(i + 4)); i += 9
                if down.contains(0) { mouse(.leftMouseDragged, .left) } else if down.contains(1) { mouse(.rightMouseDragged, .right) } else { mouse(.mouseMoved, .left) }
            case 2:
                guard has(11) else { return }
                place(d.f32(i + 3), d.f32(i + 7))
                button(min(byte(0), 2), byte(1) == 1, min(byte(2), 3)); i += 11
            case 3:
                guard has(9) else { return }
                let x = d.f32(i), y = d.f32(i + 4); i += 9
                guard x.isFinite, y.isFinite, abs(x) < 5000, abs(y) < 5000 else { continue }
                CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0).map { $0.flags = flags(held); $0.post(tap: .cghidEventTap) }
            case 4:
                guard has(7) else { return }
                key(d.u16(i) & 0x7f, byte(2) == 1, d.u32(i + 3)); i += 7
            case 5:
                guard has(2) else { return }
                let n = Int(d.u16(i)); i += 2
                guard has(n) else { return }
                type(String(decoding: d[(d.startIndex + i)..<(d.startIndex + i + n)], as: UTF8.self)); i += n
            case 6: releaseAll()
            default: return
            }
        }
    }
}
