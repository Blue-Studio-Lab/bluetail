import AppKit

// macOS desktops (Mission Control). Reading them costs nothing. Going to one or adding one presses the
// same buttons a person would in Mission Control, so it needs Accessibility and works with every version
// that keeps those buttons; when it cannot, it says so.
enum Desktops {
    private static func sym<T>(_ n: String, _ t: T.Type) -> T? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), n).map { unsafeBitCast($0, to: t) } }

    static func read() -> (count: Int, now: Int) {
        guard let main = sym("CGSMainConnectionID", (@convention(c) () -> Int32).self), let copy = sym("CGSCopyManagedDisplaySpaces", (@convention(c) (Int32) -> Unmanaged<CFArray>?).self),
              let all = copy(main())?.takeRetainedValue() as? [[String: Any]] else { return (0, 0) }
        let id = CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID()).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        guard let d = all.first(where: { $0["Display Identifier"] as? String == id || $0["Display Identifier"] as? String == "Main" }) ?? all.first, let s = d["Spaces"] as? [[String: Any]] else { return (0, 0) }
        let cur = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int
        return (s.count, (s.firstIndex { $0["ManagedSpaceID"] as? Int == cur } ?? -1) + 1)
    }

    private static func get(_ e: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, k as CFString, &v); return v }
    private static func find(_ e: AXUIElement, _ id: String, _ depth: Int = 0) -> AXUIElement? {
        if get(e, "AXIdentifier") as? String == id { return e }
        guard depth < 6, let c = get(e, "AXChildren") as? [AXUIElement] else { return nil }
        for x in c { if let r = find(x, id, depth + 1) { return r } }
        return nil
    }
    private static func toggle() { sym("CoreDockSendNotification", (@convention(c) (CFString, Int32) -> Int32).self).map { _ = $0("com.apple.expose.awake" as CFString, 0) } }

    private static func inMissionControl(_ f: (AXUIElement) -> Bool) throws {
        guard AXIsProcessTrusted() else { throw Oops("Accessibility is off for BLUETAIL on this Mac") }
        guard let p = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { throw Oops("the Dock is not running") }
        let dock = AXUIElementCreateApplication(p)
        if find(dock, "mc.spaces") == nil { toggle() }
        for _ in 0..<25 {
            usleep(60_000)
            if let s = find(dock, "mc.spaces") {
                usleep(150_000)
                if f(s) { return }
                break
            }
        }
        if find(dock, "mc.spaces") != nil { toggle() }
        throw Oops("Mission Control did not answer")
    }

    static func go(_ n: Int) throws {
        if read().now == n { return }
        try inMissionControl { s in
            guard let l = find(s, "mc.spaces.list"), let c = get(l, "AXChildren") as? [AXUIElement], n >= 1, n <= c.count else { return false }
            return AXUIElementPerformAction(c[n - 1], kAXPressAction as CFString) == .success
        }
    }

    static func add() throws {
        let was = read().count
        guard was < 16 else { throw Oops("this Mac already has 16 desktops") }
        try inMissionControl { s in find(s, "mc.spaces.add").map { AXUIElementPerformAction($0, kAXPressAction as CFString) == .success } ?? false }
        usleep(400_000)
        toggle()
        usleep(500_000)
        let n = read().count
        guard n > was else { throw Oops("the desktop was not created") }
        try go(n)
    }
}
