import SwiftUI
import AVFoundation
import CoreImage.CIFilterBuiltins

// One place for "do it, and say so if it failed".
@MainActor @Observable final class Doer {
    var busy = false
    var problem: String?
    var asking: Host.Ask?
    @ObservationIgnored var after: ((J) -> Void)?
    @ObservationIgnored var asked: Host? // the computer that wrote the question, and the only one that gets the answer

    func run(_ f: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do { try await f() } catch let e as LAError where e.code == .userCancel { _ = e } catch { problem = error.localizedDescription }
            busy = false
        }
    }
    // What has a consequence is shown first; the rest goes straight to Face ID.
    func change(_ h: Host, _ m: String, _ p: J = [:], confirm: Bool = true, _ then: @escaping (J) -> Void = { _ in }) {
        run { let a = try await h.prepare(m, p); if confirm { self.after = then; self.asked = h; self.asking = a } else { then(try await h.approve(a)) } }
    }
}

struct Doing: ViewModifier {
    @Bindable var d: Doer
    let h: Host
    func body(content: Content) -> some View {
        content
            .alert("That did not work", isPresented: Binding(get: { d.problem != nil }, set: { if !$0 { d.problem = nil } })) { Button("OK") {} } message: { Text(d.problem ?? "") }
            .sheet(item: $d.asking) { a in
                VStack(alignment: .leading, spacing: 12) {
                    Text(a.text + "?").font(.ui(22, .semibold, .title2))
                    if !a.note.isEmpty { Text(a.note).font(.ui(17)).foregroundStyle(Color.alert) }
                    Spacer(minLength: 12)
                    Button { d.asking = nil; let t = d.after, h = d.asked ?? h; d.run { let r = try await h.approve(a); t?(r) } } label: { Label("Confirm with Face ID", systemImage: "faceid") }.buttonStyle(MainButton())
                    Button("Cancel") { d.asking = nil }.font(.ui(17)).frame(maxWidth: .infinity, minHeight: 48)
                }
                .padding(24).padding(.top, 8).presentationDetents([.height(300)]).presentationBackground(Color.ground)
            }
    }
}
import LocalAuthentication

struct Offline: View {
    let h: Host
    @Environment(Fleet.self) var fleet
    var body: some View {
        if !h.up {
            Card {
                HStack(spacing: 14) { Fluke(filled: h.stage.rawValue, size: 0.4); Text(h.problem.map { LocalizedStringKey($0) } ?? "Connecting…").font(.ui(16)) }
                if h.problem != nil || !h.hasSession {
                    Button { Task { await fleet.unlock() } } label: { Label("Try again with Face ID", systemImage: "faceid") }.buttonStyle(MainButton()).disabled(fleet.unlocking)
                    if h.isMac, let s = fleet.server, s.up, s.role == "full" { Button("Recover the Mac after a restart") { fleet.recover = true }.font(.ui(17)).frame(maxWidth: .infinity, minHeight: 44) }
                }
            }
        } else if let t = h.renewSoon {
            Card { Text("\(h.saved.name): this device must be renewed before \(t.formatted(date: .abbreviated, time: .omitted)). Scan a new code, or trust it for good in People and devices.").font(.ui(16)) }
        }
    }
}

struct MacPage: View {
    let h: Host
    @State private var d = Doer()
    @Environment(Fleet.self) var fleet
    var s: J { h.status }
    var locked: Bool { s["locked"] as? Bool ?? false }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Offline(h: h)
                Card {
                    HStack {
                        Text(locked ? "Locked" : "Ready").font(.ui(20, .semibold, .title3))
                        Spacer()
                        Text("On for \(since(num(s["uptime"])))").font(.ui(14)).foregroundStyle(Color.quiet)
                    }
                    if locked, h.may("screen") { Button { fleet.unlockMac = true } label: { Label("Unlock the Mac", systemImage: "lock.open") }.buttonStyle(MainButton()) }
                    else { Button { fleet.opened = .screen } label: { Label("Open the screen", systemImage: "display") }.buttonStyle(MainButton()) }
                    if h.role == "full", s["canSee"] as? Bool == false || s["canType"] as? Bool == false {
                        Text("On the Mac, open the BLUETAIL menu and turn on Screen Recording and Accessibility.").font(.ui(15)).foregroundStyle(Color.alert)
                    }
                }.disabled(!h.up || !(h.may("screen") || h.may("look")))
                Card {
                    Meter(name: "Processor", part: num(s["cpu"]), text: String(format: "%.0f %%", num(s["cpu"]) * 100))
                    Meter(name: "Memory", part: gb(s["mem"]) / max(gb(s["maxmem"]), 1), text: of(gb(s["mem"]), gb(s["maxmem"])))
                    Meter(name: "Disk", part: gb(s["disk"]) / max(gb(s["maxdisk"]), 1), text: of(gb(s["disk"]), gb(s["maxdisk"])))
                }
                Card {
                    if h.may("terminal") { Button { openTerm(h, "host", d) { fleet.opened = .term(h, $0) } } label: { Row(icon: "terminal", title: "Terminal") } }
                    if h.may("services") || h.may("read") { NavigationLink { ServicesPage(h: h) } label: { Row(icon: "gearshape.2", title: "Services") } }
                    if h.may("read") { NavigationLink { TopPage(h: h) } label: { Row(icon: "chart.bar", title: "What is using the Mac") } }
                    if !locked && h.may("screen") { Button { d.run { try await h.ask("lock") } } label: { Row(icon: "lock", title: "Lock the Mac") } }
                }.disabled(!h.up)
            }.padding(16)
        }
        .page(h.saved.name).modifier(Doing(d: d, h: h))
    }
}

@MainActor func openTerm(_ h: Host, _ target: String, _ d: Doer, _ then: @escaping (Term) -> Void) {
    d.run {
        if let l = try await h.ask("terms") as? [J], let t = l.first(where: { $0["target"] as? String == target }) { return then(Term(id: t["id"] as? String ?? "", title: t["title"] as? String ?? "")) }
        let r = try await h.approve(h.prepare("term.open", ["target": target, "cols": 80, "rows": 24]))
        then(Term(id: r["id"] as? String ?? "", title: r["title"] as? String ?? ""))
    }
}

struct UnlockSheet: View {
    let h: Host
    var then: () -> Void
    @State private var pass = ""
    @State private var busy = false
    @State private var problem: String?
    @FocusState private var on: Bool
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Unlock the Mac").font(.ui(22, .semibold, .title2))
            Text("Type the password you use on the Mac. It is not saved here.").font(.ui(16)).foregroundStyle(Color.quiet)
            SecureField("Mac password", text: $pass).textContentType(.password).font(.ui(18)).focused($on).submitLabel(.go).onSubmit(go)
                .padding(14).background(Color.card, in: .rect(cornerRadius: 12))
            if let problem { Text(problem).font(.ui(15)).foregroundStyle(Color.alert) }
            Button(busy ? "Unlocking…" : "Unlock", action: go).buttonStyle(MainButton()).disabled(pass.isEmpty || busy)
            Spacer(minLength: 0)
        }
        .padding(24).padding(.top, 8).presentationDetents([.height(340)]).presentationBackground(Color.ground).onAppear { on = true }
    }
    func go() {
        guard !pass.isEmpty, !busy else { return }
        busy = true; problem = nil
        let p = pass
        pass = ""
        Task {
            do { try await h.ask("unlock", ["password": p]); dismiss(); try? await Task.sleep(for: .milliseconds(500)); then() } catch { problem = error.localizedDescription }
            busy = false
        }
    }
}

struct ServicesPage: View {
    let h: Host
    @State private var list: [J] = []
    @State private var d = Doer()
    @State private var log: Log?
    struct Log: Identifiable { let id: String; let text: String }
    var body: some View {
        List {
            ForEach(list.indices, id: \.self) { i in
                let s = list[i], up = s["up"] as? Bool ?? false, label = s["label"] as? String ?? "", name = s["name"] as? String ?? ""
                Menu {
                    if h.may("services") {
                        Button("Restart", systemImage: "arrow.clockwise") { d.change(h, "svc.restart", ["label": label]) { _ in Task { try? await Task.sleep(for: .seconds(2)); await load() } } }
                        Button("See its log", systemImage: "doc.text") { d.run { log = Log(id: name, text: (try await h.ask("svc.log", ["label": label]) as? J)?["text"] as? String ?? "") } }
                    }
                } label: {
                    HStack {
                        Circle().fill(up ? Color.accent : num(s["exit"]) == 0 ? Color.track : Color.alert).frame(width: 10, height: 10)
                        Text(name).font(.ui(17)).foregroundStyle(Color.ink)
                        Spacer()
                        Text(up ? "Running" : num(s["exit"]) == 0 ? "Waiting" : "Stopped").font(.ui(14)).foregroundStyle(Color.quiet)
                    }.frame(minHeight: 40).contentShape(.rect)
                }
            }.listRowBackground(Color.card)
        }
        .scrollContentBackground(.hidden).page(String(localized: "Services")).modifier(Doing(d: d, h: h)).task { await load() }.refreshable { await load() }
        .sheet(item: $log) { l in NavigationStack { ScrollView { Text(l.text.isEmpty ? String(localized: "The log is empty.") : l.text).font(.mono(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }.defaultScrollAnchor(.bottom).page(l.id).navigationBarTitleDisplayMode(.inline) } }
    }
    func load() async { do { list = try await h.ask("svc.list") as? [J] ?? [] } catch { d.problem = error.localizedDescription } }
}

struct TopPage: View {
    let h: Host
    @State private var list: [J] = []
    var body: some View {
        List { ForEach(list.indices, id: \.self) { i in
            HStack { Text(list[i]["name"] as? String ?? "").font(.ui(17)).lineLimit(1); Spacer(); Text(String(format: "%.0f %%  %.0f MB", num(list[i]["cpu"]), num(list[i]["mb"]))).font(.mono(13)).foregroundStyle(Color.quiet) }
        }.listRowBackground(Color.card) }
        .scrollContentBackground(.hidden).page(String(localized: "What is using the Mac")).navigationBarTitleDisplayMode(.inline)
        .task { while !Task.isCancelled { if let l = try? await h.ask("proc.top") as? [J] { list = l }; try? await Task.sleep(for: .seconds(3)) } }
    }
}

struct ServerPage: View {
    let h: Host
    @State private var d = Doer()
    @Environment(Fleet.self) var fleet
    var node: J { h.status["node"] as? J ?? [:] }
    var guests: [J] { h.status["guests"] as? [J] ?? [] }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Offline(h: h)
                Card {
                    HStack { Text("Machines").font(.ui(20, .semibold, .title3)); Spacer(); if h.may("read") { Text("On for \(since(num(node["uptime"])))").font(.ui(14)).foregroundStyle(Color.quiet) } }
                    VStack(spacing: 0) {
                        ForEach(guests.indices, id: \.self) { i in
                            let g = guests[i], up = g["up"] as? Bool ?? false
                            NavigationLink { GuestPage(h: h, id: Int(num(g["id"]))) } label: {
                                HStack(spacing: 12) {
                                    Circle().fill(up ? Color.accent : Color.track).frame(width: 10, height: 10)
                                    Text(g["label"] as? String ?? "").font(.ui(17)).foregroundStyle(Color.ink)
                                    Spacer()
                                    Text(up ? String(format: "%.0f %%", num(g["cpu"]) * 100) : String(localized: "Off")).font(.mono(13)).foregroundStyle(Color.quiet)
                                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.quiet)
                                }.frame(minHeight: 48).contentShape(.rect)
                            }
                        }
                    }
                }
                if h.may("read") { Card {
                    Meter(name: "Processor", part: num(node["cpu"]), text: String(format: "%.0f %%", num(node["cpu"]) * 100))
                    Meter(name: "Memory", part: gb(node["mem"]) / max(gb(node["maxmem"]), 1), text: of(gb(node["mem"]), gb(node["maxmem"])))
                    let st = h.status["storages"] as? [J] ?? []
                    ForEach(st.indices, id: \.self) { i in Meter(name: LocalizedStringKey(st[i]["name"] as? String ?? ""), part: num(st[i]["used"]) / max(num(st[i]["total"]), 1), text: of(gb(st[i]["used"]), gb(st[i]["total"]))) }
                } }
                if h.may("read") { Card {
                    if h.role == "full" {
                        Button { openTerm(h, "host", d) { fleet.opened = .term(h, $0) } } label: { Row(icon: "terminal", title: "Server terminal") }
                        Button { fleet.openConsole(h, d) } label: { Row(icon: "tv", title: "Server screen") }
                        Button { openTerm(h, "mac", d) { fleet.opened = .term(h, $0) } } label: { Row(icon: "lifepreserver", title: "Reach the Mac from here") }
                        Button { fleet.recover = true } label: { Row(icon: "power.circle", title: "Recover the Mac after a restart") }
                    }
                    NavigationLink { TasksPage(h: h) } label: { Row(icon: "clock.arrow.circlepath", title: "Recent tasks") }
                    if h.role == "full" { Button { d.change(h, "node.reboot") } label: { Row(icon: "arrow.clockwise", title: "Restart the server") } }
                } }
            }.padding(16).disabled(!h.up)
        }
        .page(h.saved.name).modifier(Doing(d: d, h: h))
    }
}

struct GuestPage: View {
    let h: Host, id: Int
    @State private var d = Doer()
    @State private var info: J = [:]
    @Environment(Fleet.self) var fleet
    var mine: Bool { h.may("guest:\(id)") }
    var g: J { (h.status["guests"] as? [J] ?? []).first { Int(num($0["id"])) == id } ?? [:] }
    var body: some View {
        let up = g["up"] as? Bool ?? false, p: J = ["id": id], svcs = info["services"] as? [J] ?? []
        ScrollView {
            VStack(spacing: 16) {
                Card {
                    HStack { Text(up ? "Running" : "Off").font(.ui(20, .semibold, .title3)); Spacer(); if up { Text("On for \(since(num(g["uptime"])))").font(.ui(14)).foregroundStyle(Color.quiet) } }
                    if up {
                        Meter(name: "Processor", part: num(g["cpu"]), text: String(format: "%.0f %%", num(g["cpu"]) * 100))
                        Meter(name: "Memory", part: num(g["mem"]) / max(num(g["maxmem"]), 1), text: String(format: "%.1f / %.1f GB", gb(g["mem"]), gb(g["maxmem"])))
                    } else if mine { Button("Start") { d.change(h, "guest.start", p) }.buttonStyle(MainButton()) }
                    if num(info["backup"]) > 0 { Text("Last backup \(when(num(info["backup"])))").font(.ui(14)).foregroundStyle(Color.quiet) }
                }
                if !svcs.isEmpty {
                    Card { ForEach(svcs.indices, id: \.self) { i in
                        let s = svcs[i], on = s["up"] as? Bool ?? false
                        HStack(spacing: 12) {
                            Circle().fill(on ? Color.accent : Color.alert).frame(width: 10, height: 10)
                            Text(s["unit"] as? String ?? "").font(.mono(14))
                            Spacer()
                            if mine { Button("Restart") { d.change(h, "guest.service", ["id": id, "unit": s["unit"] ?? ""]) { _ in Task { await load() } } }.font(.ui(16)).frame(minHeight: 44) }
                        }
                    } }
                }
                if mine {
                    Card {
                        if up, h.may("terminal"), g["type"] as? String == "lxc" { Button { openTerm(h, "guest:\(id)", d) { fleet.opened = .term(h, $0) } } label: { Row(icon: "terminal", title: "Terminal") } }
                        if h.role == "full" { Button { d.change(h, "guest.backup", p) } label: { Row(icon: "externaldrive", title: "Back up now") }
                        Button { d.change(h, "guest.snapshot", p) } label: { Row(icon: "camera", title: "Save a snapshot") } }
                        if up {
                            Button { d.change(h, "guest.reboot", p) } label: { Row(icon: "arrow.clockwise", title: "Restart") }
                            if h.role == "full" {
                                Button { d.change(h, "guest.shutdown", p) } label: { Row(icon: "power", title: "Shut down") }
                                Button { d.change(h, "guest.stop", p) } label: { Row(icon: "bolt.slash", title: "Force off") }
                            }
                        }
                    }
                }
            }.padding(16)
        }
        .page(g["label"] as? String ?? "").navigationBarTitleDisplayMode(.inline).modifier(Doing(d: d, h: h)).task { await load() }
    }
    func load() async { info = (try? await h.ask("guest.detail", ["id": id]) as? J) ?? [:] }
}

struct TasksPage: View {
    let h: Host
    @State private var list: [J] = []
    var body: some View {
        List { ForEach(list.indices, id: \.self) { i in
            let t = list[i]
            VStack(alignment: .leading, spacing: 3) {
                Text("\(t["type"] as? String ?? "") \(t["on"] as? String ?? "")").font(.ui(16))
                Text(when(num(t["start"])) + (t["running"] as? Bool == true ? " · " + String(localized: "running") : t["ok"] as? Bool == true ? "" : " · \(t["status"] as? String ?? "")")).font(.ui(14)).foregroundStyle(t["ok"] as? Bool == true || t["running"] as? Bool == true ? Color.quiet : Color.alert)
            }
        }.listRowBackground(Color.card) }
        .scrollContentBackground(.hidden).page(String(localized: "Recent tasks")).navigationBarTitleDisplayMode(.inline).task { list = (try? await h.ask("tasks") as? [J]) ?? [] }
    }
}

struct SecurityPage: View {
    @Environment(Fleet.self) var fleet
    @State private var adding = false
    @State private var leaving: Host?
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Card {
                    Text("Only the people and devices on these lists can get in, always with Face ID.").font(.ui(16)).foregroundStyle(Color.quiet)
                    Button { fleet.lock() } label: { Label("Lock now", systemImage: "lock") }.buttonStyle(MainButton())
                }
                ForEach(fleet.hosts) { h in
                    Card {
                        Text(h.saved.name).font(.ui(20, .semibold, .title3))
                        if h.may("read") {
                            NavigationLink { DevicesPage(h: h) } label: { Row(icon: "person.2", title: "People and devices") }.disabled(!h.up)
                            NavigationLink { ActivityPage(h: h) } label: { Row(icon: "list.bullet.rectangle", title: "Activity") }.disabled(!h.up)
                        }
                        Button { leaving = h } label: { Row(icon: "minus.circle", title: "Remove from this device") }
                    }
                }
                Card { Button { adding = true } label: { Row(icon: "qrcode.viewfinder", title: "Add a computer") } }
            }.padding(16)
        }.page(String(localized: "Security")).sheet(isPresented: $adding) { ScanPage() }
        .alert("Remove from this device?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { h in
            Button("Remove", role: .destructive) { fleet.forget(h) }
            Button("Cancel", role: .cancel) {}
        } message: { h in Text("To control \(h.saved.name) from here again you will need a new code.") }
    }
}

struct DevicesPage: View {
    let h: Host
    @State private var list: [J] = []
    @State private var d = Doer()
    @State private var code: Code?
    @State private var inviting = false
    struct Code: Identifiable { let id = UUID(); let image: UIImage }
    var body: some View {
        List {
            Section { ForEach(list.indices, id: \.self) { i in
                let v = list[i], mine = v["id"] as? String == (try? PhoneKey.deviceID)
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(v["name"] as? String ?? "").font(.ui(17))
                        Text(mine ? "This device" : v["role"] as? String == "guest" ? "Guest" : v["role"] as? String == "view" ? "View only" : "Full control").font(.ui(14)).foregroundStyle(Color.quiet)
                        if v["role"] as? String == "guest" {
                            Text(gives(v)).font(.ui(14)).foregroundStyle(Color.quiet)
                        } else {
                            Text(renewal(v)).font(.ui(14)).foregroundStyle(Color.quiet)
                            if h.role == "full", v["role"] as? String == "full" {
                                let on = v["trusted"] as? Bool ?? false
                                Button(on ? "Renew it every month" : "Trust it for good") { d.change(h, "device.trust", ["id": v["id"] ?? "", "on": !on]) { _ in Task { await load() } } }.font(.ui(16)).buttonStyle(.borderless).frame(minHeight: 40)
                            }
                        }
                    }
                    Spacer()
                    if h.role == "full", !mine { Button("Remove") { d.change(h, "device.revoke", ["id": v["id"] ?? ""]) { _ in Task { await load() } } }.font(.ui(16)) }
                }
            } }.listRowBackground(Color.card)
            if h.role == "full" { Section {
                Button("Invite a person") { inviting = true }
                Button("Add a device with full control") { invite("full") }
                Button("Add a device that can only look") { invite("view") }
            }.font(.ui(17)).listRowBackground(Color.card) }
        }
        .scrollContentBackground(.hidden).page(String(localized: "People and devices")).navigationBarTitleDisplayMode(.inline).modifier(Doing(d: d, h: h)).task { await load() }
        .sheet(isPresented: $inviting) { InvitePage(h: h) { Task { await load() } } }
        .sheet(item: $code) { c in
            VStack(spacing: 20) {
                Text("Scan it from the other device").font(.ui(22, .semibold, .title2))
                Image(uiImage: c.image).interpolation(.none).resizable().scaledToFit().padding(14).background(.white, in: .rect(cornerRadius: 14))
                Text("It works once, for 10 minutes. The other device needs Tailscale with access to this computer.").font(.ui(16)).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
            }.padding(24).presentationBackground(Color.ground)
        }
    }
    func renewal(_ v: J) -> String {
        if v["trusted"] as? Bool == true { return String(localized: "Trusted, no renewal") }
        let s = v["created"] as? String ?? ""
        guard let t = (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ?? (try? Date(s, strategy: .iso8601)) else { return "" }
        return String(localized: "Renew before \(t.addingTimeInterval(30 * 86400).formatted(date: .abbreviated, time: .omitted))")
    }
    func gives(_ v: J) -> String {
        let names = ["look": String(localized: "See the screen"), "screen": String(localized: "Control the screen"), "terminal": String(localized: "Terminal"), "services": String(localized: "Services")]
        let gs = h.status["guests"] as? [J] ?? []
        let what = (v["can"] as? [String] ?? []).map { c in names[c] ?? gs.first { "guest:\(Int(num($0["id"])))" == c }?["label"] as? String ?? c }
        let until = (try? Date(v["until"] as? String ?? "", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ?? (try? Date(v["until"] as? String ?? "", strategy: .iso8601))
        return ([v["login"] as? String ?? ""] + what + [until.map { String(localized: "until \($0.formatted(date: .abbreviated, time: .omitted))") } ?? ""]).filter { !$0.isEmpty }.joined(separator: " · ")
    }
    func load() async { list = (try? await h.ask("devices") as? [J]) ?? [] }
    func invite(_ role: String) {
        d.change(h, "pair.create", ["role": role]) { r in
            let f = CIFilter.qrCodeGenerator()
            f.message = (try? JSONSerialization.data(withJSONObject: r)) ?? Data()
            if let o = f.outputImage, let c = CIContext().createCGImage(o, from: o.extent) { code = Code(image: UIImage(cgImage: c)) }
        }
    }
}

struct ActivityPage: View {
    let h: Host
    @State private var list: [J] = []
    func says(_ e: String) -> String {
        ["signed-in": String(localized: "Signed in"), "denied": String(localized: "Refused"), "paired": String(localized: "Paired"), "screen": String(localized: "Opened the screen"), "screen.end": String(localized: "Closed the screen"),
         "term.end": String(localized: "Terminal ended"), "unlock": String(localized: "Unlocked the Mac"), "recover": String(localized: "Recovered the Mac"), "pair-code": String(localized: "Made a pairing code")][e] ?? ""
    }
    var body: some View {
        List { ForEach(list.indices, id: \.self) { i in
            let l = list[i], e = l["ev"] as? String ?? "", x = l["d"] as? J ?? [:], t = says(e)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.isEmpty ? x["what"] as? String ?? e : t).font(.ui(16)).foregroundStyle(e == "denied" || x["error"] != nil ? Color.alert : Color.ink)
                Text([l["who"] as? String ?? "", ((try? Date(l["t"] as? String ?? "", strategy: .iso8601))?.formatted(date: .abbreviated, time: .shortened)) ?? "", x["error"] as? String ?? x["why"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.ui(14)).foregroundStyle(Color.quiet)
            }
        }.listRowBackground(Color.card) }
        .scrollContentBackground(.hidden).page(String(localized: "Activity")).navigationBarTitleDisplayMode(.inline).task { list = (try? await h.ask("activity", ["n": 100]) as? [J]) ?? [] }
    }
}

struct ScanPage: View {
    @Environment(Fleet.self) var fleet
    @Environment(\.dismiss) var dismiss
    @State private var problem: String?
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a computer").font(.ui(22, .semibold, .title2))
            Text("On the Mac, open the BLUETAIL menu and choose Pair an iPhone. Point the camera at the code.").font(.ui(16)).foregroundStyle(Color.quiet)
            PasteButton(payloadType: String.self) { l in Task { @MainActor in
                if let i = l.first.flatMap(Invite.read) { dismiss(); try? await Task.sleep(for: .milliseconds(600)); fleet.scanned = false; fleet.invited = i } else { problem = String(localized: "That is not a BLUETAIL invitation.") }
            } }.labelStyle(.titleAndIcon)
            Scanner { s in
                guard !busy else { return }
                guard let i = try? JSONDecoder().decode(Invite.self, from: Data(s.utf8)) else { problem = String(localized: "That is not a BLUETAIL code."); return }
                guard i.ours else { problem = String(localized: "That invitation is not from a domain this app trusts."); return }
                busy = true; dismiss()
                Task { try? await Task.sleep(for: .milliseconds(600)); fleet.scanned = true; fleet.invited = i }
            }.clipShape(.rect(cornerRadius: 14))
            if let problem { Text(problem).font(.ui(15)).foregroundStyle(Color.alert) }
        }.padding(24).presentationBackground(Color.ground)
    }
}

struct Scanner: UIViewRepresentable {
    var found: (String) -> Void
    final class V: UIView, AVCaptureMetadataOutputObjectsDelegate {
        let s = AVCaptureSession()
        var found: ((String) -> Void)?
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        func metadataOutput(_ o: AVCaptureMetadataOutput, didOutput m: [AVMetadataObject], from c: AVCaptureConnection) {
            if let t = (m.first as? AVMetadataMachineReadableCodeObject)?.stringValue { found?(t) }
        }
        func start() {
            guard let d = AVCaptureDevice.default(for: .video), let i = try? AVCaptureDeviceInput(device: d), s.canAddInput(i) else { return }
            s.addInput(i)
            let o = AVCaptureMetadataOutput(); s.addOutput(o)
            o.setMetadataObjectsDelegate(self, queue: .main); o.metadataObjectTypes = [.qr]
            (layer as? AVCaptureVideoPreviewLayer)?.session = s
            (layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            DispatchQueue.global().async { [s] in s.startRunning() }
        }
    }
    func makeUIView(context: Context) -> V { let v = V(); v.backgroundColor = .black; v.found = found; AVCaptureDevice.requestAccess(for: .video) { ok in if ok { DispatchQueue.main.async { v.start() } } }; return v }
    func updateUIView(_ v: V, context: Context) { v.found = found }
    static func dismantleUIView(_ v: V, coordinator: ()) { v.s.stopRunning() }
}
