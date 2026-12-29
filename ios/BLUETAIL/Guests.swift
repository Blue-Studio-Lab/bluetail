import AuthenticationServices
import CoreImage.CIFilterBuiltins
import Network
import SwiftUI

// The guests' door: for people without Tailscale. The pinned connection to the computer travels
// inside a WebSocket that Cloudflare only opens to an email on the list. A small bridge on this
// device's own loopback joins the two, so everything above it works the same over both roads.
final class Door {
    // Whoever builds the app names their own domain (GUEST_DOMAIN in Local.xcconfig). Empty means no guests' door at all.
    static let trusted = (Bundle.main.object(forInfoDictionaryKey: "GuestDomain") as? String ?? "").lowercased()
    static func good(_ h: String) -> Bool { !trusted.isEmpty && h.hasSuffix("." + trusted) && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } }
    struct SignIn: LocalizedError { var errorDescription: String? { String(localized: "Sign in with the invited email to continue.") } }

    private let listener: NWListener, ws: URLSessionWebSocketTask, session: URLSession, q = DispatchQueue(label: "door", qos: .userInteractive)
    private var c: NWConnection?

    static func open(_ host: String) async throws -> (Door, UInt16) {
        guard good(host), let tok = Chain.load("door:" + host) else { throw SignIn() }
        let d = try Door(host, String(decoding: tok, as: UTF8.self))
        // A ping tells whether the door opened before anything is sent through it.
        do { try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in d.ws.sendPing { e in if let e { k.resume(throwing: e) } else { k.resume() } } } } catch {
            let code = (d.ws.response as? HTTPURLResponse)?.statusCode ?? 0
            d.close()
            if [200, 302, 401, 403, 404].contains(code) { throw SignIn() }
            throw Oops(String(localized: "The guests' door does not answer. Try again in a minute."))
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { k in
            var done = false
            d.listener.stateUpdateHandler = { s in
                if done { return }
                switch s {
                case .ready: done = true; k.resume(returning: d.listener.port?.rawValue ?? 0)
                case .failed(let e): done = true; k.resume(throwing: e)
                default: break
                }
            }
            d.listener.start(queue: d.q)
        }
        return (d, port)
    }

    private init(_ host: String, _ tok: String) throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        var r = URLRequest(url: URL(string: "wss://\(host)/link")!, timeoutInterval: 12)
        r.setValue(tok, forHTTPHeaderField: "cf-access-token")
        session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        ws = session.webSocketTask(with: r)
        ws.maximumMessageSize = 5 << 20
        ws.resume()
        listener.newConnectionHandler = { [weak self] n in
            guard let self, self.c == nil else { return n.cancel() } // one use
            self.c = n
            self.listener.cancel()
            n.stateUpdateHandler = { [weak self] s in if case .failed = s { self?.close() } else if case .cancelled = s { self?.close() } }
            n.start(queue: self.q)
            self.up(n); self.down(n)
        }
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private func up(_ n: NWConnection) {
        n.receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { d, _, end, e in
            guard let d, !d.isEmpty else { if end || e != nil { self.close() }; return }
            self.ws.send(.data(d)) { e in if e != nil || end { self.close() } else { self.up(n) } }
        }
    }
    private func down(_ n: NWConnection) {
        ws.receive { r in
            guard case .success(.data(let d)) = r else { return self.close() }
            n.send(content: d, completion: .contentProcessed { e in if e != nil { self.close() } else { self.down(n) } })
        }
    }
    func close() { q.async { self.listener.cancel(); self.ws.cancel(with: .goingAway, reason: nil); self.session.invalidateAndCancel(); if let c = self.c { self.c = nil; c.cancel() } } }

    // Cloudflare asks for the email and sends a code to it. The answer comes back only to this window.
    @MainActor static func signIn(_ host: String) async throws {
        guard good(host), let u = URL(string: "https://\(host)/enter") else { throw Oops(String(localized: "That invitation is not from a domain this app trusts.")) }
        let back: URL = try await withCheckedThrowingContinuation { k in
            let s = ASWebAuthenticationSession(url: u, callbackURLScheme: "bluetail") { u, e in now = nil; if let u { k.resume(returning: u) } else { k.resume(throwing: e ?? Oops("no answer")) } }
            s.presentationContextProvider = anchor
            now = s
            if !s.start() { now = nil; k.resume(throwing: Oops("the sign-in window did not open")) }
        }
        guard back.host() == "door", let t = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "t" })?.value, t.split(separator: ".").count == 3 else { throw Oops("no answer") }
        Chain.save("door:" + host, Data(t.utf8))
    }
    @MainActor private static var now: ASWebAuthenticationSession?
    @MainActor private static let anchor = Anchor()
    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for s: ASWebAuthenticationSession) -> ASPresentationAnchor {
            let w = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return w.compactMap(\.keyWindow).first ?? ASPresentationAnchor(windowScene: w[0])
        }
    }
}

extension Invite {
    // Only our two kinds of computer, reached through our guests' door or inside a Tailscale network.
    // An address anywhere else could be somebody imitating them to be given the Mac's password.
    var ours: Bool {
        guard ["mac", "server"].contains(k) else { return false }
        if let w { return Door.good(w) }
        guard let c = a.lastIndex(of: ":") else { return false }
        let ip = a[..<c].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        #if targetEnvironment(simulator)
        if ip == "127.0.0.1" { return true }
        #endif
        if let v = IPv4Address(ip) { let b = [UInt8](v.rawValue); return b[0] == 100 && b[1] & 0xc0 == 64 }
        if let v = IPv6Address(ip) { return [UInt8](v.rawValue.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] }
        return false
    }
    var place: String { (k == "mac" ? "Mac" : String(localized: "Server")) + " · " + (w ?? a) }
    // From a link, or from text pasted by the person.
    static func read(_ s: String) -> Invite? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = try? JSONDecoder().decode(Invite.self, from: Data(t.utf8)) { return i }
        guard let u = t.split(whereSeparator: \.isWhitespace).compactMap({ URL(string: String($0)) }).first(where: { $0.scheme == "bluetail" || $0.scheme == "https" }) else { return nil }
        let c = u.scheme == "bluetail" ? URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "c" }?.value : u.fragment()
        return c.flatMap { Data(b64u: $0) }.flatMap { try? JSONDecoder().decode(Invite.self, from: $0) }
    }
    var link: String {
        let c = (try? JSONEncoder().encode(self))?.b64u ?? ""
        return w.map { "https://\($0)/join#\(c)" } ?? "bluetail://pair?c=\(c)"
    }
}

// Invite one person, by email, to exactly what is chosen here.
struct InvitePage: View {
    let h: Host
    var done: () -> Void
    @State private var email = ""
    @State private var can: Set<String> = []
    @State private var days = 7
    @State private var made: Invite?
    @State private var d = Doer()
    @Environment(\.dismiss) var dismiss
    var choices: [(String, LocalizedStringKey, String)] {
        if h.isMac { return [("look", "See the screen", "eye"), ("services", "Services", "gearshape.2")] }
        return (h.status["guests"] as? [J] ?? []).map { ("guest:\(Int(num($0["id"])))", LocalizedStringKey($0["label"] as? String ?? ""), "shippingbox") } + [("terminal", "Terminal of those machines", "terminal")]
    }
    var body: some View {
        NavigationStack {
            Form {
                if let made { ready(made) } else {
                    Section("Who") {
                        TextField("Email", text: $email).keyboardType(.emailAddress).textContentType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled().font(.ui(17))
                    }.listRowBackground(Color.card)
                    Section { ForEach(choices, id: \.0) { c in
                        Toggle(isOn: Binding(get: { can.contains(c.0) }, set: { if $0 { can.insert(c.0) } else { can.remove(c.0) } })) { Label(c.1, systemImage: c.2).font(.ui(17)) }
                    } } header: { Text("What they can use") } footer: {
                        if can.contains("terminal") { Text("With a terminal, the person controls everything inside those machines.").font(.ui(14)).foregroundStyle(Color.alert) }
                        else if can.contains("look") { Text("The person sees everything that is on the screen.").font(.ui(14)).foregroundStyle(Color.alert) }
                        else if h.isMac { Text("To let somebody control the Mac, add their device with full control.").font(.ui(14)) }
                    }.listRowBackground(Color.card)
                    Section { Picker("For how long", selection: $days) { Text("1 day").tag(1); Text("1 week").tag(7); Text("1 month").tag(30); Text("3 months").tag(90) }.font(.ui(17)) }.listRowBackground(Color.card)
                    Section { Button { make() } label: { Label("Create the invitation", systemImage: "faceid") }.buttonStyle(MainButton()).disabled(!email.contains("@") || can.subtracting(["terminal"]).isEmpty || d.busy) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .scrollContentBackground(.hidden).page(String(localized: "Invite a person")).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(made == nil ? "Cancel" : "Done") { dismiss() }.font(.ui(17)) }
            .modifier(Doing(d: d, h: h))
        }
    }
    @ViewBuilder func ready(_ i: Invite) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text("The invitation is ready").font(.ui(20, .semibold, .title3))
                Text("It works once, within 24 hours, and only for \(email).").font(.ui(16)).foregroundStyle(Color.quiet)
                if i.w == nil { Text("This person needs Tailscale with access to this computer.").font(.ui(15)).foregroundStyle(Color.alert) }
                ShareLink(item: i.link) { Label("Send the link", systemImage: "square.and.arrow.up") }.buttonStyle(MainButton())
                Button("Copy the link") { UIPasteboard.general.setItems([["public.utf8-plain-text": i.link]], options: [.expirationDate: Date.now.addingTimeInterval(600)]) }.font(.ui(17)).frame(maxWidth: .infinity, minHeight: 44)
            }.padding(.vertical, 6)
        }.listRowBackground(Color.card)
    }
    func make() {
        d.change(h, "pair.create", ["role": "guest", "email": email.trimmingCharacters(in: .whitespaces), "can": can.sorted(), "days": days]) { r in
            made = (try? JSONSerialization.data(withJSONObject: r)).flatMap { try? JSONDecoder().decode(Invite.self, from: $0) }
            done()
        }
    }
}

// After a power cut or a restart nothing of ours runs on the Mac until somebody signs in. The server
// does it from the local network.
struct RecoverSheet: View {
    let s: Host
    @State private var pass = ""
    @State private var busy = false
    @State private var said: String?
    @State private var problem: String?
    @FocusState private var on: Bool
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Recover the Mac").font(.ui(22, .semibold, .title2))
            Text(said.map { LocalizedStringKey($0) } ?? "If the Mac restarted, the server can sign it in from the local network. Type the password you use on the Mac. It is not saved.").font(.ui(16)).foregroundStyle(said == nil ? Color.quiet : Color.ink)
            SecureField("Mac password", text: $pass).textContentType(.password).font(.ui(18)).focused($on).submitLabel(.go).onSubmit(go).padding(14).background(Color.card, in: .rect(cornerRadius: 12))
            if let problem { Text(LocalizedStringKey(problem)).font(.ui(15)).foregroundStyle(Color.alert) }
            Button(busy ? "Working…" : said == nil ? "Recover" : "Recover again", action: go).buttonStyle(MainButton()).disabled(pass.isEmpty || busy)
            Button("Close") { dismiss() }.font(.ui(17)).frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(24).padding(.top, 8).presentationDetents([.height(460), .large]).presentationBackground(Color.ground).onAppear { on = true }
    }
    func go() {
        guard !pass.isEmpty, !busy else { return }
        busy = true; problem = nil
        let p = pass
        pass = ""
        Task {
            do { said = (try await s.ask("mac.recover", ["password": p]) as? J)?["text"] as? String } catch { problem = error.localizedDescription }
            busy = false
        }
    }
}
