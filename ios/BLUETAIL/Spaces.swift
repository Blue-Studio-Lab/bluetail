import SwiftUI

// A workspace is one thing you control: the Mac's screen, a terminal, a machine. The person chooses
// which ones are on the first page and in what order; the same list switches between them anywhere.
struct Space: Identifiable, Hashable {
    let id, title, icon: String
    var up = true
    var detail = ""
}

struct Term: Identifiable, Hashable { let id, title: String }

enum Opened: Identifiable { case screen, console, term(Host, Term); var id: String { switch self { case .term(_, let t): t.id; case .console: "console"; case .screen: "screen" } } }

extension Fleet {
    var all: [Space] {
        var o: [Space] = []
        if let m = mac {
            let locked = m.status["locked"] as? Bool ?? false
            if m.may("screen") || m.may("look") { o.append(Space(id: "screen", title: String(localized: "Mac screen"), icon: "display", up: m.up, detail: m.up ? (locked ? String(localized: "Locked") : String(localized: "Ready")) : String(localized: "No connection"))) }
            let n = Int(num(m.status["desktops"])), now = Int(num(m.status["desktop"]))
            if n > 1, m.may("screen") { for i in 1...n { o.append(Space(id: "desk:\(i)", title: String(localized: "Desktop \(i)"), icon: "macwindow", up: m.up, detail: i == now ? String(localized: "On the screen now") : m.saved.name)) } }
            if m.may("terminal") { o.append(Space(id: "mac", title: String(localized: "Mac terminal"), icon: "terminal", up: m.up, detail: m.saved.name)) }
        }
        if let s = server {
            if s.role == "full" { o.append(Space(id: "console", title: String(localized: "Server screen"), icon: "tv", up: s.up, detail: String(localized: "HDMI output"))) }
            if s.role == "full" { o.append(Space(id: "server", title: String(localized: "Server terminal"), icon: "server.rack", up: s.up, detail: s.saved.name)) }
            for g in s.status["guests"] as? [J] ?? [] {
                let up = g["up"] as? Bool ?? false
                o.append(Space(id: "guest:\(Int(num(g["id"])))", title: g["label"] as? String ?? "", icon: "shippingbox", up: up, detail: up ? String(localized: "Running") : String(localized: "Off")))
            }
        }
        return o
    }
    var chosen: [Space] { let a = all; let p = picks.compactMap { p in a.first { $0.id == p } }; return p.isEmpty ? a : p }
}

struct SpacesPage: View {
    @Environment(Fleet.self) var fleet
    @State private var editing = false
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 156, maximum: 280), spacing: 14)], spacing: 14) {
                ForEach(fleet.chosen) { s in
                    Button { fleet.go(s.id) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: s.icon).font(.system(size: 26)).foregroundStyle(s.up ? Color.accent : Color.quiet)
                            Spacer(minLength: 10)
                            Text(s.title).font(.ui(18, .semibold)).foregroundStyle(Color.ink).multilineTextAlignment(.leading).lineLimit(2)
                            Text(s.detail).font(.ui(14)).foregroundStyle(Color.quiet)
                        }
                        .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading).padding(16).background(Color.card, in: .rect(cornerRadius: 14))
                    }.buttonStyle(.plain).hoverEffect(.lift)
                }
            }.padding(16)
            ForEach(fleet.hosts) { h in Offline(h: h).padding(.horizontal, 16) }
        }
        .page(String(localized: "Workspaces"))
        .toolbar { Button("Arrange") { editing = true }.font(.ui(17)) }
        .sheet(isPresented: $editing) { ArrangePage() }
    }
}

struct ArrangePage: View {
    @Environment(Fleet.self) var fleet
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("On the first page") {
                    ForEach(fleet.chosen) { s in Label(s.title, systemImage: s.icon).font(.ui(17)) }
                        .onMove { a, b in var c = fleet.chosen.map(\.id); c.move(fromOffsets: a, toOffset: b); fleet.picks = c }
                        .onDelete { i in var c = fleet.chosen.map(\.id); c.remove(atOffsets: i); fleet.picks = c }
                }.listRowBackground(Color.card)
                Section("More") {
                    ForEach(fleet.all.filter { s in !fleet.picks.contains(s.id) }) { s in
                        Button { fleet.picks.append(s.id) } label: { HStack { Label(s.title, systemImage: s.icon); Spacer(); Image(systemName: "plus.circle.fill") }.font(.ui(17)) }
                    }
                }.listRowBackground(Color.card)
            }
            .environment(\.editMode, .constant(.active)).scrollContentBackground(.hidden).page(String(localized: "Arrange")).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.font(.ui(17, .semibold)) }
        }
    }
}

struct SpaceMenu<L: View>: View {
    @Environment(Fleet.self) var fleet
    let label: L
    var body: some View {
        Menu { ForEach(fleet.chosen) { s in Button(s.title, systemImage: s.icon) { fleet.go(s.id) } } } label: { label }.accessibilityLabel("Change workspace")
    }
}
