import SwiftUI
import UIKit

// What the server sends to its monitor output, drawn at the monitor's own size. Pinch or tap twice to
// see all of it; a real or an on-screen keyboard types on it like one plugged into the server.
final class ConsoleView: UIScrollView, UIScrollViewDelegate {
    let term = TermView()
    private var placed = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self; addSubview(term); backgroundColor = TermView.paper
        minimumZoomScale = 0.1; maximumZoomScale = 3; bouncesZoom = true; alwaysBounceVertical = true; contentInsetAdjustmentBehavior = .never
        let two = UITapGestureRecognizer(target: self, action: #selector(twice)); two.numberOfTapsRequired = 2; addGestureRecognizer(two)
        let one = UITapGestureRecognizer(target: self, action: #selector(once)); one.require(toFail: two); addGestureRecognizer(one)
    }
    required init?(coder: NSCoder) { fatalError() }
    func fit(_ cols: Int, _ rows: Int) {
        zoomScale = 1
        term.fix(cols, rows); contentSize = term.frame.size; placed = false; setNeedsLayout()
    }
    private var whole: CGFloat { min(bounds.width / max(term.bounds.width, 1), bounds.height / max(term.bounds.height, 1)) }
    private var close: CGFloat { max(whole, min(bounds.width / (term.bounds.width / CGFloat(max(term.em.cols, 1)) * 84), 2)) }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, term.isFixed else { return }
        minimumZoomScale = whole
        if !placed { placed = true; zoomScale = close; contentOffset = .zero }
        let x = max((bounds.width - term.frame.width) / 2, 0), y = max((bounds.height - term.frame.height) / 2, 0)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
    func viewForZooming(in s: UIScrollView) -> UIView? { term }
    @objc private func once() { term.keys.becomeFirstResponder() }
    @objc private func twice(_ g: UITapGestureRecognizer) {
        if zoomScale > whole * 1.05 { setZoomScale(whole, animated: true); return }
        let p = g.location(in: term), w = bounds.width / close, h = bounds.height / close
        zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
    }
}

@MainActor @Observable final class ConsoleModel {
    let h: Host
    @ObservationIgnored let view = ConsoleView()
    let mods = Mods()
    var problem: String?
    var ready = false
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var turn = 0 // SwiftUI may take a page away and put it back at once: closing ends the turn that was open, not the next
    init(_ h: Host) {
        self.h = h
        view.term.keys.onTap = { [weak self] k, f in guard let self else { return }; self.tap(k, f | self.mods.take()) }
    }
    func tap(_ k: Tap, _ f: UInt32) {
        switch k {
        case .key(let c): link?.send(["key": Int(c), "f": Int(f)])
        case .text(let s):
            if f & 6 != 0, let c = s.lowercased().first, let k = MacKey.of[c] { link?.send(["key": Int(k), "f": Int(f)]) } else { link?.send(["text": s]) }
        }
    }
    func show(_ n: Int) { link?.send(["vt": n]) }
    func run() async {
        turn += 1
        let me = turn
        var over: Bool { me != turn || Task.isCancelled }
        while !over {
            do {
                if !h.up { await h.connect(nil) }
                let l = try await h.channel("screen")
                if over { l.close(); return }
                link = l; problem = nil
                let ping = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(20)); l.send(0x40, Data()) } }
                defer { ping.cancel() }
                while true {
                    let (k, b) = try await l.read()
                    if k == 0x20 { view.term.feed(b); ready = true }
                    else if k == 1, let j = (try? JSONSerialization.jsonObject(with: b)) as? J {
                        if let e = j["err"] as? String { throw Oops(NSLocalizedString(e, comment: "")) }
                        if num(j["cols"]) > 0 { view.fit(Int(num(j["cols"])), Int(num(j["rows"]))) }
                    }
                }
            } catch { if over { return }; link = nil; problem = error.localizedDescription; if problem?.contains("Face ID") == true { return } }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }
    func close() { turn += 1; link?.close() }
}

struct ConsolePage: View {
    @State private var m: ConsoleModel
    @State private var writing = false
    @Environment(\.dismiss) var dismiss
    init(h: Host) { _m = State(initialValue: ConsoleModel(h)) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { dismiss() } label: { glyph("xmark") }.accessibilityLabel("Close")
                Text("Server screen").font(.ui(17, .semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer()
                SpaceMenu(label: glyph("square.grid.2x2"))
                Menu {
                    Button("Paste", systemImage: "doc.on.clipboard") { m.tap(.text(UIPasteboard.general.string ?? ""), 0) }
                    Menu("Change console") { ForEach(1..<7, id: \.self) { n in Button("Console \(n)") { m.show(n) } } }
                } label: { glyph("ellipsis") }.accessibilityLabel("More")
            }.padding(.horizontal, 8)
            if let p = m.problem { Text(p).font(.ui(15)).foregroundStyle(Color(red: 0.92, green: 0.49, blue: 0.2)).padding(8) }
            Hold(v: m.view).overlay { if !m.ready, m.problem == nil { ProgressView().tint(.white) } }
            if writing { Composer { if !$0.isEmpty { m.tap(.text($0), 0) }; if $1 { m.tap(.key(36), 0) } } }
            KeyBar(mods: m.mods, mac: false, writing: $writing, tap: { m.tap($0, $1) }, hide: { writing = false; UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) })
        }
        .background(Color(uiColor: TermView.paper).ignoresSafeArea()).environment(\.colorScheme, .dark)
        .task { await m.run() }
        .onChange(of: writing) { _, w in if !w { m.view.term.keys.becomeFirstResponder() } }
        .onDisappear { m.close() }
    }
    func glyph(_ s: String) -> some View { Image(systemName: s).font(.system(size: 18)).foregroundStyle(.white).frame(width: 46, height: 48).contentShape(.rect) }
}
