import SwiftUI

@main struct BLUETAILApp: App {
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var phase
    init() {
        let a = UINavigationBarAppearance(); a.configureWithDefaultBackground()
        let round = { (s: CGFloat, w: UIFont.Weight) in UIFont.systemFont(ofSize: s, weight: w).fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: s) } ?? .systemFont(ofSize: s, weight: w) }
        a.titleTextAttributes = [.font: round(17, .semibold)]; a.largeTitleTextAttributes = [.font: round(32, .bold)]
        UINavigationBar.appearance().standardAppearance = a
    }
    var body: some Scene {
        WindowGroup {
            ZStack {
                if fleet.isOpen, !fleet.covered { Tabs() } else { LockPage() }
                if phase != .active { Color.ground.ignoresSafeArea().overlay(Fluke(filled: 4)) } // nothing to see in the app switcher
            }
            .environment(fleet).tint(Color.accent).foregroundStyle(Color.ink)
            .onChange(of: phase) { _, p in
                if p == .active { fleet.comeBack(); fleet.readFile(); if fleet.isOpen { Task { await fleet.back(); if !fleet.pending.isEmpty, !fleet.covered { await fleet.unlock() } } } }
                if p == .background { fleet.leave(); fleet.hosts.forEach { $0.drop() } }
            }
            .onOpenURL { u in if u.host() == "pair" { if let i = Invite.read(u.absoluteString), i.ours { fleet.scanned = false; fleet.invited = i } } }
            .alert("Add this computer?", isPresented: Binding(get: { fleet.invited != nil }, set: { if !$0 { fleet.invited = nil } }), presenting: fleet.invited) { i in
                Button("Add") { fleet.accept(i, link: !fleet.scanned) }
                Button("Cancel", role: .cancel) {}
            } message: { i in Text("It adds \(i.n) to this device. Accept it only if you were expecting it.") + Text(verbatim: "\n" + i.place) + (fleet.scanned ? fleet.replaced(by: i).map { Text(verbatim: "\n") + Text("It replaces \($0.saved.name).") } ?? Text(verbatim: "") : Text(verbatim: "")) }
            .task { while true { try? await Task.sleep(for: .seconds(4)); if phase == .active, fleet.isOpen { await fleet.back() } } }
        }
    }
}

struct LockPage: View {
    @Environment(Fleet.self) var fleet
    @State private var adding = false
    var empty: Bool { fleet.hosts.isEmpty && fleet.pending.isEmpty }
    var stage: Int { fleet.hosts.map(\.stage.rawValue).max() ?? 0 }
    var says: LocalizedStringKey {
        switch stage { case 1: "Opening the tunnel"; case 2: "Checking the computer"; case 3: "Proving it is you"; default: empty ? "Add your first computer to begin." : fleet.hosts.isEmpty ? "Your computers are ready to pair." : "Your computers are locked." }
    }
    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Fluke(filled: stage, size: 1.5)
            Text("BLUETAIL").font(.ui(32, .bold, .largeTitle)).padding(.top, 36)
            Text(says).font(.ui(17)).foregroundStyle(Color.quiet).padding(.top, 8)
            Spacer()
            if let p = fleet.problem ?? fleet.hosts.compactMap(\.problem).first {
                Text(p).font(.ui(15)).foregroundStyle(Color.alert).multilineTextAlignment(.center).padding(.bottom, 18)
            }
            if empty {
                Button("Add a computer") { adding = true }.buttonStyle(MainButton())
            } else {
                Button { Task { await fleet.unlock() } } label: { Label(fleet.hosts.isEmpty ? "Pair with Face ID" : "Open with Face ID", systemImage: "faceid") }
                    .buttonStyle(MainButton()).disabled(fleet.unlocking)
                Button("Add a computer") { adding = true }.font(.ui(16)).frame(minHeight: 48).padding(.top, 6)
            }
        }
        .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity).background(Color.ground.ignoresSafeArea())
        .sheet(isPresented: $adding) { ScanPage() }
    }
}

struct Tabs: View {
    @Environment(Fleet.self) var fleet
    var body: some View {
        @Bindable var fleet = fleet
        TabView {
            Tab("Workspaces", systemImage: "square.grid.2x2") {
                NavigationStack { SpacesPage().navigationDestination(item: $fleet.guest) { id in if let s = fleet.server { GuestPage(h: s, id: id) } } }
            }
            if let h = fleet.mac { Tab("Mac", systemImage: "desktopcomputer") { NavigationStack { MacPage(h: h) } } }
            if let h = fleet.server { Tab("Server", systemImage: "server.rack") { NavigationStack { ServerPage(h: h) } } }
            Tab("Security", systemImage: "lock.shield") { NavigationStack { SecurityPage() } }
        }
        .tabViewStyle(.sidebarAdaptable)
        .modifier(MaybeDoing(d: fleet.doer, h: fleet.hosts.first))
        .fullScreenCover(item: $fleet.opened) { o in
            switch o {
            case .screen: if let m = fleet.mac { ScreenPage(h: m) }
            case .console: if let s = fleet.server { ConsolePage(h: s) }
            case .term(let h, let t): TermPage(h: h, t: t)
            }
        }
        .sheet(isPresented: $fleet.recover) { if let s = fleet.server { RecoverSheet(s: s) } }
        .sheet(isPresented: $fleet.unlockMac) { if let m = fleet.mac { UnlockSheet(h: m) { fleet.opened = .screen } } }
    }
}

struct MaybeDoing: ViewModifier {
    let d: Doer, h: Host?
    func body(content: Content) -> some View { if let h { content.modifier(Doing(d: d, h: h)) } else { content } }
}
