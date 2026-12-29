import Foundation
import LocalAuthentication
import SwiftUI

struct Saved: Codable, Identifiable, Equatable {
    var id: String // SHA-256 of the computer's certificate
    var name, kind, addr: String
    var door: String? // set for a guest without Tailscale
}

// What a pairing code carries.
struct Invite: Codable { let n, k, a, h, t, s: String; let x: Double; var w: String? }

@MainActor @Observable final class Host: Identifiable {
    enum Stage: Int { case off, tunnel, identity, face, open }
    let saved: Saved
    nonisolated let id: String
    var stage = Stage.off
    var problem: String?
    var role = "full"
    var can: [String] = []
    var needsEmail = false // the guests' door wants the person to sign in again
    // Hides what this device may not use. The computer decides again on every request.
    func may(_ what: String) -> Bool { role == "full" || (role == "view" && what == "read") || (role == "guest" && can.contains(what)) }
    var status: J = [:]
    var renew: Date? // a new code is needed before this day
    var renewSoon: Date? { renew.flatMap { $0.timeIntervalSinceNow < 5 * 86400 ? $0 : nil } }
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var session: (id: String, secret: String)?
    @ObservationIgnored private var waits: [Int: CheckedContinuation<Any, Error>] = [:]
    @ObservationIgnored private var next = 0
    @ObservationIgnored private var ping: Task<Void, Never>?
    @ObservationIgnored private var busy = false

    init(_ s: Saved) { saved = s; id = s.id }
    var isMac: Bool { saved.kind == "mac" }
    var hasSession: Bool { session != nil }
    var up: Bool { stage == .open }

    func connect(_ ctx: LAContext?) async {
        guard !busy, stage != .open else { return }
        busy = true; problem = nil
        defer { busy = false }
        do {
            stage = .tunnel
            let l = try await Link.to(saved)
            try await l.open()
            stage = .identity
            guard l.host == saved.id else { throw Oops("wrong computer") }
            var r: J = [:]
            if let s = session {
                l.send(["m": "resume", "session": s.id, "purpose": "control", "mac": macOf(s.secret, proofText("resume", l.host, l.nonce, l.ekm, s.id, "control"))])
                do { r = try await l.readJSON() } catch let e as Refused where !e.m.hasSuffix("try again") { session = nil; stage = .off; if ctx == nil { return }; busy = false; return await connect(ctx) }
            } else {
                guard let ctx else { stage = .off; l.close(); return }
                stage = .face
                let d = try PhoneKey.deviceID
                l.send(["m": "auth", "device": d, "purpose": "control", "sig": try PhoneKey.sign(proofText("auth", l.host, l.nonce, l.ekm, d, "control"), ctx)])
                r = try await l.readJSON()
                session = (r["session"] as? String ?? "", r["secret"] as? String ?? "")
            }
            adopt(l, r)
        } catch { stage = .off; needsEmail = error is Door.SignIn; problem = error.localizedDescription }
    }

    static func pair(_ i: Invite, _ ctx: LAContext) async throws -> Host {
        guard Date(timeIntervalSince1970: i.x) > .now else { throw Oops(String(localized: "This code has expired. Make a new one.")) }
        guard i.ours else { throw Oops(String(localized: "That invitation is not from a domain this app trusts.")) }
        let h = Host(Saved(id: i.h, name: i.n, kind: i.k, addr: i.a, door: i.w))
        let l = try await Link.to(h.saved)
        try await l.open()
        guard l.host == i.h else { throw Oops("wrong computer") }
        let pub = try PhoneKey.pub(), name = UIDevice.current.name
        let t = proofText("pair", l.host, l.nonce, l.ekm, i.t, pub, name)
        l.send(["m": "pair", "ticket": i.t, "name": name, "model": UIDevice.current.model, "pub": pub, "mac": macOf(i.s, t), "sig": try PhoneKey.sign(t, ctx)])
        let r = try await l.readJSON()
        h.session = (r["session"] as? String ?? "", r["secret"] as? String ?? "")
        h.adopt(l, r)
        return h
    }

    private func adopt(_ l: Link, _ r: J) {
        role = r["role"] as? String ?? "view"; if saved.door != nil { role = "guest" } // that door is only for guests
        can = r["can"] as? [String] ?? []; needsEmail = false
        renew = r["renew"].map { Date(timeIntervalSince1970: num($0)) }
        link = l; stage = .open; problem = nil
        l.onClose = { [weak self] in Task { @MainActor in self?.dropped(l) } }
        Task { [weak self] in
            while let (t, b) = try? await l.read() {
                guard t == 1, let j = (try? JSONSerialization.jsonObject(with: b)) as? J else { continue }
                self?.got(j)
            }
            l.close()
            self?.dropped(l)
        }
        ping?.cancel()
        ping = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(20)); l.send(0x40, Data()) } }
        l.send(["id": 0, "m": "status.sub", "p": ["every": 3]])
    }

    private func got(_ j: J) {
        if j["ev"] as? String == "status" { status = j["d"] as? J ?? [:]; return }
        guard let id = j["id"] as? Int, let k = waits.removeValue(forKey: id) else { return }
        if let e = j["e"] as? String { k.resume(throwing: Oops(NSLocalizedString(e, comment: ""))) } else { k.resume(returning: j["r"] ?? J()) }
    }

    private func dropped(_ l: Link) {
        guard link === l else { return }
        link = nil; ping?.cancel(); stage = .off
        waits.values.forEach { $0.resume(throwing: Oops(String(localized: "The connection closed."))) }
        waits = [:]
    }

    func drop() { link?.close(); if let l = link { dropped(l) } }
    func lock() { if up { link?.send(["id": 0, "m": "signout"]) }; session = nil; let l = link; Task { try? await Task.sleep(for: .milliseconds(200)); l?.close() }; if let l { dropped(l) } }

    @discardableResult func ask(_ m: String, _ p: J = [:]) async throws -> Any {
        guard let l = link else { throw Oops(String(localized: "Not connected.")) }
        next += 1
        let id = next
        return try await withCheckedThrowingContinuation { k in waits[id] = k; l.send(["id": id, "m": m, "p": p]) }
    }

    // Anything that changes a computer: its text comes from there, and Face ID signs exactly that text.
    struct Ask: Identifiable { let id, nonce, text, note, method: String }

    func prepare(_ m: String, _ p: J = [:]) async throws -> Ask {
        let r = try await ask("op.request", ["m": m, "p": p]) as? J ?? [:]
        return Ask(id: r["id"] as? String ?? "", nonce: r["nonce"] as? String ?? "", text: r["text"] as? String ?? "", note: r["note"] as? String ?? "", method: m)
    }

    @discardableResult func approve(_ a: Ask) async throws -> J {
        let c = try await PhoneKey.faceID(a.text)
        let sig = try PhoneKey.sign(proofText("approve", saved.id, a.nonce, a.id, a.method, a.text), c)
        return try await ask("op.confirm", ["id": a.id, "sig": sig]) as? J ?? [:]
    }

    func channel(_ purpose: String) async throws -> Link {
        guard let s = session else { throw Oops(String(localized: "Not connected.")) }
        let l = try await Link.to(saved)
        try await l.open()
        l.send(["m": "resume", "session": s.id, "purpose": purpose, "mac": macOf(s.secret, proofText("resume", l.host, l.nonce, l.ekm, s.id, purpose))])
        _ = try await l.readJSON()
        return l
    }
}

@MainActor @Observable final class Fleet {
    var hosts: [Host] = []
    var pending: [Invite] = []
    var unlocking = false
    var problem: String?
    var mac: Host? { hosts.first { $0.isMac } }
    var server: Host? { hosts.first { !$0.isMac } }
    // Workspaces on the first page, in the person's own order.
    var picks: [String] = UserDefaults.standard.stringArray(forKey: "picks") ?? ["screen", "console", "mac", "server", "guest:100"] { didSet { UserDefaults.standard.set(picks, forKey: "picks") } }
    var opened: Opened?
    var guest: Int?
    var unlockMac = false
    var recover = false
    var invited: Invite?
    var scanned = false // read with the camera, in front of the computer
    func replaced(by i: Invite) -> Host? { hosts.first { $0.saved.kind == i.k && $0.saved.id != i.h } }
    let doer = Doer()

    // The screen of the server is root: the server itself asks for a Face ID signature each time.
    func openConsole(_ s: Host, _ d: Doer) { d.change(s, "console.open") { _ in self.opened = .console } }

    // Away for more than two minutes: the connections come back alone, but nobody sees them without Face ID.
    var covered = false
    @ObservationIgnored private var left: Date?
    func leave() { if left == nil { left = .now } }
    func comeBack() { if let l = left, Date.now.timeIntervalSince(l) > 120 || Date.now < l { covered = true }; left = nil }

    func go(_ id: String) {
        let was = opened != nil
        opened = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + (was ? 0.6 : 0)) { [self] in
            if id == "screen" || id.hasPrefix("desk:"), let m = mac {
                if let n = Int(id.dropFirst(5)), id.hasPrefix("desk:"), m.status["locked"] as? Bool != true { doer.run { try await m.ask("desktop.go", ["n": n]) } }
                if m.status["locked"] as? Bool == true, m.may("screen") { unlockMac = true } else { opened = .screen }
            } else if id == "mac", let m = mac { openTerm(m, "host", doer) { self.opened = .term(m, $0) } }
            else if id == "console", let s = server { openConsole(s, doer) }
            else if id == "server", let s = server { openTerm(s, "host", doer) { self.opened = .term(s, $0) } }
            else if id.hasPrefix("guest:") { guest = Int(id.dropFirst(6)) }
        }
    }

    var isOpen: Bool { hosts.contains { $0.up || $0.hasSession } }

    init() {
        if let d = Chain.load("hosts"), let s = try? JSONDecoder().decode([Saved].self, from: d) { hosts = s.map(Host.init) }
        readFile()
    }

    // The first install leaves the pairing codes in the app's own folder; they are read once and erased.
    func readFile() {
        let u = URL.documentsDirectory.appending(path: "pair.json")
        guard let d = try? Data(contentsOf: u) else { return }
        try? FileManager.default.removeItem(at: u)
        pending = (try? JSONDecoder().decode([Invite].self, from: d)) ?? []
    }

    func save() { if let d = try? JSONEncoder().encode(hosts.map(\.saved)) { Chain.save("hosts", d) } }

    func unlock() async {
        guard !unlocking else { return }
        unlocking = true; problem = nil
        defer { unlocking = false }
        do {
            let c = try await PhoneKey.faceID(String(localized: "Open BLUETAIL"))
            covered = false
            for h in hosts where h.needsEmail { if let w = h.saved.door { try await Door.signIn(w) } }
            for i in pending { await add(i, c) }
            pending = []
            await withTaskGroup(of: Void.self) { g in for h in hosts where !h.up { g.addTask { await h.connect(c) } } }
        } catch let e as LAError where [.userCancel, .appCancel, .systemCancel].contains(e.code) {
        } catch { problem = error.localizedDescription }
    }

    func add(_ i: Invite, _ c: LAContext, link: Bool = false) async {
        do {
            // A link can add a computer, never take the place of one that is already trusted. Only a code
            // read in front of the computer can.
            if link, hosts.contains(where: { $0.saved.kind == i.k && $0.saved.id != i.h }) { throw Oops(String(localized: "There is already a computer of this kind here. Remove it first in Security.")) }
            let h: Host
            do { h = try await Host.pair(i, c) } catch is Door.SignIn { try await Door.signIn(i.w ?? ""); h = try await Host.pair(i, c) }
            hosts.removeAll { $0.saved.id == h.saved.id || (!link && $0.saved.kind == h.saved.kind) }
            hosts.append(h)
            hosts.sort { $0.isMac && !$1.isMac }
            save()
        } catch { problem = "\(i.n): \(error.localizedDescription)" }
    }

    func accept(_ i: Invite, link: Bool) {
        problem = nil
        Task { do { await add(i, try await PhoneKey.faceID(String(localized: "Add \(i.n)")), link: link) } catch { problem = error.localizedDescription }; if let p = problem, isOpen { doer.problem = p } }
    }

    func forget(_ h: Host) { h.lock(); hosts.removeAll { $0 === h }; save() }
    func back() async { await withTaskGroup(of: Void.self) { g in for h in hosts where !h.up && h.hasSession { g.addTask { await h.connect(nil) } } } }
    func lock() { hosts.forEach { $0.lock() } }
}
