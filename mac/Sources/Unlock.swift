import AppKit
import OpenDirectory

// Unlocks this Mac's screen with the password the person typed on the phone. macOS checks it first, so
// a wrong one is never typed; then it is typed on the lock screen, and never anywhere else: the lock is
// looked at again before every letter. Nothing is stored or logged. Needs Accessibility.
enum Unlock {
    enum Result: String { case open, wrong, blocked, stuck, unsure }

    static func check(_ pass: String) -> Result {
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
            let user = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try user.verifyPassword(pass)
            return .open
        } catch let e as NSError {
            return e.code == Int(kODErrorCredentialsInvalid.rawValue) ? .wrong : .unsure
        }
    }

    static func run(_ pass: String) -> Result {
        guard Session.locked else { return .open }
        guard AXIsProcessTrusted() else { return .blocked }
        let known = check(pass)
        guard known == .open else { return known }
        Session.wake()
        usleep(1_200_000) // the display may have been asleep
        let src = CGEventSource(stateID: .hidSystemState)
        func key(_ code: UInt16, _ f: CGEventFlags = []) {
            for d in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: d)
                e?.flags = f; e?.post(tap: .cghidEventTap); usleep(12_000)
            }
        }
        // While the screen saver is still closing, the lock screen loses letters and refuses the right
        // password. It was checked above, so it is typed again instead of asking the person twice.
        for wait in [1_200_000, 1_000_000, 1_500_000] as [UInt32] {
            guard Session.locked else { return .open }
            key(56) // Shift: shows the password field without writing in it
            usleep(wait)
            guard Session.locked else { return .open }
            key(0, .maskCommand) // whatever was left in the field is replaced
            usleep(60_000)
            for ch in pass {
                guard Session.locked else { return .open }
                let u = Array(String(ch).utf16)
                for d in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: 49, keyDown: d)
                    e?.flags = []; e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                    e?.post(tap: .cghidEventTap); usleep(12_000)
                }
            }
            guard Session.locked else { return .open }
            key(36)
            for _ in 0..<14 { usleep(250_000); if !Session.locked { return .open } }
        }
        return .stuck
    }
}
