import AppKit
import CoreImage

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let pipe = ServicePipe(), stats = Stats()
    var item: NSStatusItem!
    var screens: [UInt32: ScreenSession] = [:] // main thread only
    var fast: [UInt32: ScreenSession] = [:]
    let fastLock = NSLock()
    let inputQ = DispatchQueue(label: "input", qos: .userInteractive)
    var window: NSWindow?
    var quitting = false
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    var service: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bluetaild").path }
    var dir: [String] { ProcessInfo.processInfo.environment["BLUETAIL_DIR"].map { ["--dir", $0] } ?? [] }

    func applicationDidFinishLaunching(_ n: Notification) {
        Session.testPattern = CommandLine.arguments.contains("--demo")
        signal(SIGPIPE, SIG_IGN)
        if !Session.testPattern { Hush.quit() } // the last run may have ended with the speakers silenced
        signal(SIGTERM, SIG_IGN)
        term.setEventHandler { [weak self] in self?.quit() }; term.resume() // launchd stops the app this way
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let m = NSMenu(); m.delegate = self
        item.menu = m
        icon()
        pipe.onFrame = { [weak self] t, b in self?.frame(t, b) }
        pipe.onExit = { [weak self] st in
            NSLog("service ended: %d", st)
            DispatchQueue.main.async { if self?.quitting != true { if !Session.testPattern { Hush.quit() }; exit(1) } } // launchd starts both again
        }
        var args = ["serve", "--engine"] + dir
        if let a = ProcessInfo.processInfo.environment["BLUETAIL_ADDR"] { args += ["--addr", a] }
        do { try pipe.start(service, args) } catch { NSLog("cannot start the service: %@", "\(error)"); exit(1) }
        if !Session.testPattern {
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            if !AXIsProcessTrusted() { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) }
        }
    }

    func icon() {
        // The tail; filled while somebody is looking at this screen.
        let on = !screens.isEmpty
        let i = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            let p = NSBezierPath(cgPath: Tail.path(in: CGRect(x: 1, y: 2, width: 16, height: 14)))
            if on { p.fill() } else { p.lineWidth = 1.2; p.lineJoinStyle = .round; p.stroke() }
            return true
        }
        i.isTemplate = true
        item.button?.image = i
        item.button?.toolTip = on ? "BLUETAIL: \(screens.count) iPhone on this screen" : "BLUETAIL"
        item.button?.setAccessibilityLabel("BLUETAIL")
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        func add(_ t: String, _ a: Selector?, on: Bool? = nil) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self
            if let on { i.state = on ? .on : .off }
            m.addItem(i)
        }
        add(screens.isEmpty ? "Ready. Nobody is on this screen." : "\(screens.count) iPhone is on this screen", nil)
        if !screens.isEmpty { add("Disconnect the screen", #selector(cut)) }
        m.addItem(.separator())
        add("Pair an iPhone…", #selector(pair))
        m.addItem(.separator())
        add("Screen Recording", #selector(openScreen), on: CGPreflightScreenCaptureAccess())
        add("Accessibility", #selector(openAX), on: AXIsProcessTrusted())
        m.addItem(.separator())
        add("Quit BLUETAIL", #selector(quit))
    }

    @objc func openScreen() { CGRequestScreenCaptureAccess(); NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
    @objc func openAX() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
    @objc func quit() { quitting = true; for s in screens.values { s.stop() }; if !Session.testPattern { Hush.quit() }; kill(pipe.pid, SIGTERM); exit(0) }
    @objc func cut() { for id in screens.keys { pipe.send(json: ["m": "screen.lost", "sid": id]); end(id) } }

    func end(_ id: UInt32) {
        fastLock.lock(); fast[id] = nil; fastLock.unlock()
        screens.removeValue(forKey: id)?.stop()
        icon()
    }

    @objc func pair() {
        // The code gives full control, so it is never shown while the screen travels anywhere.
        guard screens.isEmpty else {
            let a = NSAlert(); a.messageText = "Somebody is looking at this screen"
            a.informativeText = "Disconnect the screen first. From an iPhone with full control you can add another one in Security."
            NSApp.activate(ignoringOtherApps: true); a.runModal(); return
        }
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: service); p.arguments = ["pair"] + dir; p.standardOutput = o
        try? p.run()
        let d = o.fileHandleForReading.readDataToEndOfFile()
        guard let f = CIFilter(name: "CIQRCodeGenerator"), !d.isEmpty else { return }
        f.setValue(d, forKey: "inputMessage")
        guard let c = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return }
        let r = NSCIImageRep(ciImage: c), img = NSImage(size: r.size); img.addRepresentation(r)
        let v = NSImageView(image: img)
        let t = NSTextField(wrappingLabelWithString: "On the iPhone, open BLUETAIL and choose Add a computer. This code works once, for 10 minutes. Do not send it to anybody.")
        t.alignment = .center
        t.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let s = NSStackView(views: [v, t]); s.orientation = .vertical; s.spacing = 16; s.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Pair an iPhone"; w.contentView = s; w.isReleasedWhenClosed = false; w.sharingType = .none
        w.setContentSize(s.fittingSize); w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak w] in w?.close() }
    }

    func frame(_ t: UInt8, _ b: Data) {
        if t == Frame.input || t == Frame.ack {
            guard b.count >= 4 else { return }
            fastLock.lock(); let s = fast[b.u32(0)]; fastLock.unlock()
            guard let s else { return }
            let d = Data(b.dropFirst(4))
            if t == Frame.ack { if d.count >= 4 { s.ack(d.u32(0)) } } else { inputQ.async { s.input.handle(d) } }
            return
        }
        guard t == Frame.json, let r = (try? JSONSerialization.jsonObject(with: b)) as? [String: Any], let m = r["m"] as? String else { return }
        let id = r["id"] as? Int, p = r["p"] as? [String: Any] ?? [:]
        Task { @MainActor in
            do {
                let v = try await handle(m, p)
                if let id { pipe.send(json: ["re": id, "r": v]) }
            } catch { if let id { pipe.send(json: ["re": id, "e": error.localizedDescription]) } }
        }
    }

    @MainActor func handle(_ m: String, _ p: [String: Any]) async throws -> [String: Any] {
        let sid = UInt32(clamping: p["sid"] as? Int ?? 0)
        switch m {
        case "stats":
            let d = Desktops.read()
            return stats.read().merging(["desktops": d.count, "desktop": d.now]) { $1 }
        case "desktop.go": try await Task.detached { try Desktops.go(p["n"] as? Int ?? 0) }.value
        case "desktop.add": try await Task.detached { try Desktops.add() }.value
        case "locked": return ["locked": Session.locked]
        case "wake": Session.wake()
        case "unlock":
            let w = p["password"] as? String ?? ""
            return ["r": await Task.detached { Unlock.run(w).rawValue }.value]
        case "lock": if !Session.lock() { throw Oops("this Mac did not lock") }
        case "screen.thumb":
            window?.close()
            return try await ScreenSession.thumb()
        case "clip.get":
            let s = NSPasteboard.general.string(forType: .string) ?? ""
            return ["text": String(s.prefix(200_000))]
        case "clip.set":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(p["text"] as? String ?? "", forType: .string)
        case "screen.start":
            guard Session.canSee else { throw Oops("Screen Recording is off for BLUETAIL on this Mac") }
            window?.close()
            let s = ScreenSession(sid: sid) { [weak self] t, d in self?.pipe.send(t, d) }
            screens[sid] = s
            fastLock.withLock { fast[sid] = s }
            do { let r = try await s.start(p); icon(); return r } catch { end(sid); throw error }
        case "screen.view": screens[sid]?.change(p)
        case "screen.key": screens[sid]?.key()
        case "screen.stop": end(sid)
        default: throw Oops("unknown request")
        }
        return [:]
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
