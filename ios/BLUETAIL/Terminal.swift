import SwiftUI
import UIKit

struct Cell: Equatable { var c: Character = " "; var fg: Int32 = -1, bg: Int32 = -1; var style: UInt8 = 0; var wide: UInt8 = 0 } // colours: -1 default, 0-255 palette, 0x1RRGGBB
// style: 1 bold, 2 underline, 4 inverse, 8 dim. wide: 1 = two columns, 2 = its second half

// A VT/xterm screen: what zsh, bash, top, vim, tmux and Claude Code use.
final class Emulator {
    private(set) var cols = 80, rows = 24
    var lines: [[Cell]] = [], history: [[Cell]] = []
    var x = 0, y = 0, cursorOn = true, appCursor = false, paste = false
    var reply: ((String) -> Void)?
    private var top = 0, bottom = 23, pen = Cell(), saved = (0, 0, Cell()), wrap = false, autowrap = true, origin = false, lineDraw = false
    private var main: [[Cell]]?, mainAt = (0, 0)
    private enum S { case ground, esc, csi, osc, oscEsc, charset, skip }
    private var s = S.ground, args = "", utf: [UInt8] = [], need = 0

    init() { resize(80, 24) }
    private var blank: Cell { Cell(bg: pen.bg) }
    private func row() -> [Cell] { Array(repeating: blank, count: cols) }

    func resize(_ c: Int, _ r: Int) {
        guard c > 1, r > 1 else { return }
        func fit(_ g: inout [[Cell]], keep: Bool) {
            for i in g.indices { if g[i].count > c { g[i].removeLast(g[i].count - c) } else { g[i] += Array(repeating: Cell(), count: c - g[i].count) } }
            while g.count > r { if keep, y >= r { history.append(g.removeFirst()); y -= 1 } else { g.removeLast() } }
            while g.count < r { g.append(Array(repeating: Cell(), count: c)) }
        }
        cols = c; rows = r
        fit(&lines, keep: main == nil)
        if main != nil { fit(&main!, keep: false) }
        top = 0; bottom = r - 1; x = min(x, c - 1); y = min(y, r - 1); wrap = false
    }

    func feed(_ d: Data) { for b in d { byte(b) } }

    private func byte(_ b: UInt8) {
        if s == .ground, need > 0 {
            if b & 0xc0 == 0x80 { utf.append(b); need -= 1; if need == 0 { if let c = String(bytes: utf, encoding: .utf8)?.first { put(c) }; utf = [] }; return }
            need = 0; utf = []
        }
        switch s {
        case .ground:
            switch b {
            case 0x1b: s = .esc
            case 8: x = max(0, x - 1); wrap = false
            case 9: x = min(cols - 1, (x / 8 + 1) * 8)
            case 10, 11, 12: down()
            case 13: x = 0; wrap = false
            case 0..<32, 127: break
            case 32..<127: put(lineDraw ? Self.boxes[b] ?? Character(UnicodeScalar(b)) : Character(UnicodeScalar(b)))
            default: utf = [b]; need = b >= 0xf0 ? 3 : b >= 0xe0 ? 2 : b >= 0xc0 ? 1 : 0; if need == 0 { utf = [] }
            }
        case .esc:
            s = .ground
            switch b {
            case 0x5b: s = .csi; args = ""
            case 0x5d, 0x50, 0x5e, 0x5f, 0x58: s = .osc
            case 0x28: s = .charset
            case 0x29, 0x2a, 0x2b, 0x23, 0x25, 0x20: s = .skip
            case 0x37: saved = (x, y, pen)
            case 0x38: (x, y, pen) = saved; x = min(x, cols - 1); y = min(y, rows - 1)
            case 0x44: down()
            case 0x45: x = 0; down()
            case 0x4d: if y == top { scroll(-1) } else { y = max(0, y - 1) }
            case 0x63: pen = Cell(); lines = lines.map { _ in row() }; x = 0; y = 0; top = 0; bottom = rows - 1; cursorOn = true; appCursor = false
            default: break
            }
        case .charset: lineDraw = b == 0x30; s = .ground
        case .skip: s = .ground
        case .osc: if b == 7 { s = .ground } else if b == 0x1b { s = .oscEsc }
        case .oscEsc: s = b == 0x5c ? .ground : .osc
        case .csi:
            if b == 0x1b { s = .esc } else if b >= 0x40, b <= 0x7e { s = .ground; csi(b) } else if b < 32 { s = .ground; byte(b); s = .csi } else if args.count < 256 { args.append(Character(UnicodeScalar(b))) }
        }
    }
    private static let boxes: [UInt8: Character] = [0x71: "─", 0x78: "│", 0x6c: "┌", 0x6b: "┐", 0x6d: "└", 0x6a: "┘", 0x74: "├", 0x75: "┤", 0x76: "┴", 0x77: "┬", 0x6e: "┼", 0x60: "◆", 0x61: "▒", 0x7e: "·"]

    private func width(_ c: Character) -> Int {
        guard let u = c.unicodeScalars.first else { return 0 }
        let v = u.value
        if v < 0x300 { return 1 }
        if u.properties.generalCategory == .nonspacingMark || v == 0x200d || (0xfe00...0xfe0f).contains(v) { return 0 }
        if (0x1100...0x115f).contains(v) || (0x2e80...0xa4cf).contains(v) || (0xac00...0xd7a3).contains(v) || (0xf900...0xfaff).contains(v) || (0xff00...0xff60).contains(v) || (0x20000...0x3fffd).contains(v) || (v >= 0x1f300 && u.properties.isEmojiPresentation) { return 2 }
        return 1
    }
    private func put(_ c: Character) {
        let w = width(c)
        if w == 0 { let p = wrap ? x : x - 1; if p >= 0 { lines[y][p].c = Character(String(lines[y][p].c) + String(c)) }; return }
        if wrap || x + w > cols { if autowrap { x = 0; down() } else { x = cols - w }; wrap = false }
        var k = pen; k.c = c; k.wide = w == 2 ? 1 : 0
        lines[y][x] = k
        if w == 2, x + 1 < cols { k.c = " "; k.wide = 2; lines[y][x + 1] = k }
        if x + w >= cols { x = cols - 1; wrap = true } else { x += w }
    }
    private func down() { wrap = false; if y == bottom { scroll(1) } else if y < rows - 1 { y += 1 } }
    private func scroll(_ n: Int) {
        for _ in 0..<min(abs(n), bottom - top + 1) {
            if n > 0 {
                let l = lines.remove(at: top)
                if top == 0, main == nil { history.append(l); if history.count > 3000 { history.removeFirst(500) } }
                lines.insert(row(), at: bottom)
            } else { lines.remove(at: bottom); lines.insert(row(), at: top) }
        }
    }

    private func csi(_ f: UInt8) {
        let priv = args.first == "?", other = args.first.map { ">=<!".contains($0) } ?? false
        let body = priv || other ? String(args.dropFirst()) : args
        let p = body.split(maxSplits: 40, omittingEmptySubsequences: false, whereSeparator: { $0 == ";" || $0 == ":" }).map { min(Int($0) ?? 0, 9999) }
        let n = max(p.first ?? 1, 1)
        func arg(_ i: Int, _ d: Int = 1) -> Int { i < p.count && p[i] > 0 ? p[i] : d }
        if f == 0x63, args.isEmpty || args == "0" { reply?("\u{1b}[?62;22c"); return }
        if other || body.contains(where: { " $'\"".contains($0) }) { return }
        wrap = false
        switch f {
        case 0x41: y = max(y >= top ? top : 0, y - n)
        case 0x42, 0x65: y = min(y <= bottom ? bottom : rows - 1, y + n)
        case 0x43, 0x61: x = min(cols - 1, x + n)
        case 0x44: x = max(0, x - n)
        case 0x45: x = 0; y = min(rows - 1, y + n)
        case 0x46: x = 0; y = max(0, y - n)
        case 0x47, 0x60: x = min(cols, n) - 1
        case 0x64: y = min(rows, n) - 1
        case 0x48, 0x66: y = min(rows - 1, (origin ? top : 0) + arg(0) - 1); x = min(cols, arg(1)) - 1
        case 0x4a:
            let k = p.first ?? 0
            if k == 0 { wipe(y, x, cols); for r in (y + 1)..<max(rows, y + 1) { lines[r] = row() } } else if k == 1 { for r in 0..<y { lines[r] = row() }; wipe(y, 0, x + 1) } else { for r in 0..<rows { lines[r] = row() }; if k == 3 { history = [] } }
        case 0x4b: let k = p.first ?? 0; wipe(y, k == 0 ? x : 0, k == 1 ? x + 1 : cols)
        case 0x4c: if y >= top, y <= bottom { for _ in 0..<min(n, bottom - y + 1) { lines.remove(at: bottom); lines.insert(row(), at: y) } }
        case 0x4d: if y >= top, y <= bottom { for _ in 0..<min(n, bottom - y + 1) { lines.remove(at: y); lines.insert(row(), at: bottom) } }
        case 0x50: let k = min(n, cols - x); lines[y].removeSubrange(x..<(x + k)); lines[y] += Array(repeating: blank, count: k)
        case 0x40: let k = min(n, cols - x); lines[y].insert(contentsOf: Array(repeating: blank, count: k), at: x); lines[y].removeLast(k)
        case 0x58: wipe(y, x, min(cols, x + n))
        case 0x53: scroll(n)
        case 0x54: scroll(-n)
        case 0x72: if !priv { let a = arg(0) - 1, b = min(arg(1, rows), rows) - 1; if a < b { top = a; bottom = b; x = 0; y = origin ? top : 0 } }
        case 0x73: if !priv { saved = (x, y, pen) }
        case 0x75: (x, y, pen) = saved; x = min(x, cols - 1); y = min(y, rows - 1)
        case 0x6e: if p.first == 6 { reply?("\u{1b}[\(y + 1);\(x + 1)R") } else if p.first == 5 { reply?("\u{1b}[0n") }
        case 0x68, 0x6c: if priv { for m in p { mode(m, f == 0x68) } }
        case 0x6d: sgr(p.isEmpty ? [0] : p)
        default: break
        }
    }
    private func wipe(_ r: Int, _ a: Int, _ b: Int) { if a < b { for i in a..<min(b, cols) { lines[r][i] = blank } } }
    private func mode(_ m: Int, _ on: Bool) {
        switch m {
        case 1: appCursor = on
        case 6: origin = on
        case 7: autowrap = on
        case 25: cursorOn = on
        case 2004: paste = on
        case 47, 1047, 1049:
            if on, main == nil { main = lines; mainAt = (x, y); lines = (0..<rows).map { _ in row() }; if m == 1049 { x = 0; y = 0 } }
            else if !on, let l = main { lines = l; main = nil; (x, y) = mainAt; x = min(x, cols - 1); y = min(y, rows - 1) }
            top = 0; bottom = rows - 1
        default: break
        }
    }
    private func sgr(_ p: [Int]) {
        var i = 0
        while i < p.count {
            let v = p[i]
            switch v {
            case 0: pen = Cell()
            case 1: pen.style |= 1
            case 2: pen.style |= 8
            case 4: pen.style |= 2
            case 7: pen.style |= 4
            case 22: pen.style &= ~9
            case 24: pen.style &= ~2
            case 27: pen.style &= ~4
            case 30...37: pen.fg = Int32(v - 30)
            case 40...47: pen.bg = Int32(v - 40)
            case 90...97: pen.fg = Int32(v - 82)
            case 100...107: pen.bg = Int32(v - 92)
            case 39: pen.fg = -1
            case 49: pen.bg = -1
            case 38, 48:
                var c: Int32 = -1
                if i + 2 < p.count, p[i + 1] == 5 { c = Int32(min(p[i + 2], 255)); i += 2 } else if i + 4 < p.count, p[i + 1] == 2 {
                    let r: Int = p[i + 2] & 255, g: Int = p[i + 3] & 255, b: Int = p[i + 4] & 255
                    let rgb: Int = (r << 16) | (g << 8) | b
                    c = Int32(0x1000000 | rgb); i += 4
                }
                if v == 38 { pen.fg = c } else { pen.bg = c }
            default: break
            }
            i += 1
        }
    }
}

final class TermView: UIView {
    let em = Emulator(), keys = KeyCatcher()
    var onSize: ((Int, Int) -> Void)?
    private var font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular), bold = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    private var cw: CGFloat = 8, ch: CGFloat = 17, back = 0, carry: CGFloat = 0, dirty = false
    var size: CGFloat = CGFloat(UserDefaults.standard.object(forKey: "termSize") as? Double ?? 13) { didSet { setFont() } }
    static let ink = UIColor(red: 0.91, green: 0.93, blue: 0.94, alpha: 1), paper = UIColor(red: 0.07, green: 0.09, blue: 0.106, alpha: 1)
    private static let base: [UInt32] = [0x273442, 0xE0705A, 0x7FB58A, 0xE0B45C, 0x5F9DC0, 0xB28FC4, 0x74B9C0, 0xD5DCE1, 0x7D8792, 0xEE8B77, 0x9CCDA5, 0xF0CB80, 0x8CBFDD, 0xCBAEDB, 0x9AD3D9, 0xF9FAFB]
    static func colour(_ c: Int32, _ d: UIColor) -> UIColor {
        if c < 0 { return d }
        var v = UInt32(c) & 0xffffff
        if c < 16 { v = base[Int(c)] } else if c < 232 { let n = Int(c) - 16, q = [0, 95, 135, 175, 215, 255]; v = UInt32(q[n / 36] << 16 | q[n / 6 % 6] << 8 | q[n % 6]) } else if c < 256 { let g = UInt32(8 + (c - 232) * 10); v = g << 16 | g << 8 | g }
        return UIColor(red: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.paper; contentMode = .redraw; addSubview(keys)
        setFont()
        let p = UIPanGestureRecognizer(target: self, action: #selector(pan)); p.allowedScrollTypesMask = .all; addGestureRecognizer(p)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
    }
    required init?(coder: NSCoder) { fatalError() }
    private func setFont() {
        font = font.withSize(size); bold = bold.withSize(size)
        cw = ("M" as NSString).size(withAttributes: [.font: font]).width; ch = ceil(font.lineHeight * 1.05)
        setNeedsLayout(); setNeedsDisplay()
    }
    private(set) var isFixed = false
    // For a monitor: its own number of columns and rows, whatever the size of the phone.
    func fix(_ cols: Int, _ rows: Int) {
        if !isFixed { isFixed = true; gestureRecognizers?.forEach(removeGestureRecognizer); size = 8; contentScaleFactor = 4 }
        em.resize(cols, rows); transform = .identity
        frame = CGRect(x: 0, y: 0, width: CGFloat(cols) * cw + 12, height: CGFloat(rows) * ch + 8); setNeedsDisplay()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if isFixed { return }
        let c = Int((bounds.width - 12) / cw), r = Int((bounds.height - 8) / ch)
        if c > 1, r > 1, c != em.cols || r != em.rows { em.resize(c, r); onSize?(c, r); setNeedsDisplay() }
    }
    func feed(_ d: Data) {
        em.feed(d)
        guard !dirty else { return } // at most one drawing per screen refresh, however much arrives
        dirty = true
        DispatchQueue.main.async { self.dirty = false; self.setNeedsDisplay() }
    }
    func toEnd() { if back != 0 { back = 0; setNeedsDisplay() } }
    @objc private func tap() { keys.becomeFirstResponder() }
    @objc private func pinch(_ g: UIPinchGestureRecognizer) { let n = min(max(size * g.scale, 8), 26); if abs(n - size) >= 0.5 { size = n; g.scale = 1; UserDefaults.standard.set(Double(n), forKey: "termSize") } }
    @objc private func pan(_ g: UIPanGestureRecognizer) {
        carry += g.translation(in: self).y; g.setTranslation(.zero, in: self)
        let n = Int(carry / ch); carry -= CGFloat(n) * ch
        if n != 0 { back = min(max(back + n, 0), em.history.count); setNeedsDisplay() }
    }
    var text: String { (em.history.suffix(400) + em.lines).map { String($0.filter { $0.wide != 2 }.map(\.c)).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }.joined(separator: "\n") }

    override func draw(_ rect: CGRect) {
        guard let g = UIGraphicsGetCurrentContext() else { return }
        back = min(back, em.history.count)
        let start = em.history.count - back
        for r in 0..<em.rows {
            let i = start + r
            let l = i < em.history.count ? em.history[i] : em.lines[i - em.history.count], y0 = 4 + CGFloat(r) * ch
            var a = 0
            while a < l.count {
                var b = a + 1
                let k = l[a]
                while b < l.count, l[b].fg == k.fg, l[b].bg == k.bg, l[b].style == k.style, l[b].c.isASCII, k.c.isASCII { b += 1 }
                if k.wide == 1 { b = min(a + 2, l.count) }
                var fg = Self.colour(k.style & 1 != 0 && (0..<8).contains(k.fg) ? k.fg + 8 : k.fg, Self.ink), bg = Self.colour(k.bg, Self.paper)
                if k.style & 4 != 0 { swap(&fg, &bg) }
                if k.style & 8 != 0 { fg = fg.withAlphaComponent(0.6) }
                let x0 = 6 + CGFloat(a) * cw
                if bg != Self.paper { g.setFillColor(bg.cgColor); g.fill(CGRect(x: x0, y: y0, width: CGFloat(b - a) * cw, height: ch)) }
                let s = String(l[a..<b].filter { $0.wide != 2 }.map(\.c))
                if s.contains(where: { $0 != " " }) || k.style & 2 != 0 {
                    var at: [NSAttributedString.Key: Any] = [.font: k.style & 1 != 0 ? bold : font, .foregroundColor: fg, .ligature: 0]
                    if k.style & 2 != 0 { at[.underlineStyle] = 1 }
                    (s as NSString).draw(at: CGPoint(x: x0, y: y0), withAttributes: at)
                }
                a = b
            }
        }
        if em.cursorOn, back == 0 {
            UIColor(red: 0.73, green: 0.84, blue: 0.89, alpha: 0.7).setFill()
            UIRectFillUsingBlendMode(CGRect(x: 6 + CGFloat(em.x) * cw, y: 4 + CGFloat(em.y) * ch, width: cw, height: ch), .normal)
        }
    }
}

@MainActor @Observable final class TermModel {
    let h: Host, t: Term
    @ObservationIgnored let view = TermView()
    let mods = Mods()
    var problem: String?
    var ended = false
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var turn = 0 // SwiftUI may take a page away and put it back at once: closing ends the turn that was open, not the next
    init(_ h: Host, _ t: Term) {
        self.h = h; self.t = t
        view.em.reply = { [weak self] s in self?.out(s) }
        view.keys.onTap = { [weak self] k, f in guard let self else { return }; self.tap(k, f | self.mods.take()) }
        view.onSize = { [weak self] c, r in self?.link?.send(["cols": c, "rows": r]) }
    }
    func out(_ s: String) { link?.send(0x20, Data(s.utf8)) }
    func tap(_ k: Tap, _ f: UInt32) {
        view.toEnd()
        let e = "\u{1b}", arrow = view.em.appCursor ? e + "O" : e + "["
        switch k {
        case .text(let s):
            if f & 2 != 0, let c = s.lowercased().unicodeScalars.first, c.isASCII { out(String(UnicodeScalar(UInt8(c.value & 0x1f)))) }
            else if s.count > 1, view.em.paste { out(e + "[200~" + s.replacingOccurrences(of: e, with: "") + e + "[201~") } else { out(s) }
        case .key(let c):
            if f & 2 != 0, let ch = MacKey.of.first(where: { $0.value == c })?.key, let v = ch.asciiValue { return out(String(UnicodeScalar(v & 0x1f))) }
            let m: [UInt16: String] = [36: "\r", 48: f & 1 != 0 ? e + "[Z" : "\t", 51: "\u{7f}", 53: e, 117: e + "[3~", 123: arrow + "D", 124: arrow + "C", 125: arrow + "B", 126: arrow + "A", 115: e + "[H", 119: e + "[F", 116: e + "[5~", 121: e + "[6~"]
            if let s = m[c] { out(s) }
        }
    }
    func run() async {
        turn += 1
        let me = turn
        var over: Bool { me != turn || Task.isCancelled }
        while !over, !ended {
            do {
                if !h.up { await h.connect(nil) }
                let l = try await h.channel("term")
                if over { l.close(); return }
                l.send(["id": t.id])
                view.em.feed(Data("\u{1b}c\u{1b}[3J".utf8)) // the host sends again what was on the screen
                link = l; problem = nil
                l.send(["cols": view.em.cols, "rows": view.em.rows])
                let ping = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(20)); l.send(0x40, Data()) } }
                defer { ping.cancel() }
                while true {
                    let (k, b) = try await l.read()
                    if k == 0x20 { view.feed(b) } else if k == 1, String(decoding: b, as: UTF8.self).contains("\"exit\"") { ended = true; l.close(); return }
                }
            } catch { if over || ended { return }; link = nil; problem = error.localizedDescription }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }
    func close() { turn += 1; link?.close() }
}

struct TermPage: View {
    @State private var m: TermModel
    @State private var writing = false
    @Environment(\.dismiss) var dismiss
    init(h: Host, t: Term) { _m = State(initialValue: TermModel(h, t)) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { dismiss() } label: { glyph("xmark") }.accessibilityLabel("Close")
                Text(m.t.title).font(.ui(17, .semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer()
                SpaceMenu(label: glyph("square.grid.2x2"))
                Menu {
                    Button("Paste", systemImage: "doc.on.clipboard") { m.tap(.text(UIPasteboard.general.string ?? ""), 0) }
                    Button("Copy what is shown", systemImage: "doc.on.doc") { UIPasteboard.general.setItems([["public.utf8-plain-text": m.view.text]], options: [.localOnly: true]) }
                    Button("End this terminal", systemImage: "stop.circle") { Task { try? await m.h.ask("term.close", ["id": m.t.id]); dismiss() } }
                } label: { glyph("ellipsis") }.accessibilityLabel("More")
            }.padding(.horizontal, 8)
            if m.ended || m.problem != nil { Text(m.ended ? String(localized: "This terminal ended.") : m.problem ?? "").font(.ui(15)).foregroundStyle(Color(red: 0.92, green: 0.49, blue: 0.2)).padding(8) }
            Hold(v: m.view)
            if writing { Composer { if !$0.isEmpty { m.tap(.text($0), 0) }; if $1 { m.tap(.key(36), 0) } } }
            KeyBar(mods: m.mods, mac: false, writing: $writing, tap: { m.tap($0, $1) }, hide: { writing = false; UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) })
        }
        .background(Color(uiColor: TermView.paper).ignoresSafeArea()).environment(\.colorScheme, .dark)
        .task { await m.run() }
        .onChange(of: writing) { _, w in if !w { m.view.keys.becomeFirstResponder() } }
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { m.view.keys.becomeFirstResponder() } }
        .onDisappear { m.close() }
    }
    func glyph(_ s: String) -> some View { Image(systemName: s).font(.system(size: 18)).foregroundStyle(.white).frame(width: 46, height: 48).contentShape(.rect) }
}
