import SwiftUI

extension Color {
    init(_ l: UInt32, _ d: UInt32) {
        func c(_ h: UInt32) -> UIColor { UIColor(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? c(d) : c(l) })
    }
    static let ground = Color(0xF4F8FF, 0x07101F), card = Color(0xFFFFFF, 0x111E33), ink = Color(0x0B1B33, 0xF1F6FF)
    static let quiet = Color(0x55657D, 0x9DB0CC), accent = Color(0x0B63F6, 0x6FB4FF), onAccent = Color(0xFFFFFF, 0x07101F)
    static let track = Color(0xDCE7F7, 0x22334F), alert = Color(0xB3361F, 0xFF9A6B)
}

extension Font {
    static func ui(_ s: CGFloat, _ w: Font.Weight = .regular, _ r: Font.TextStyle = .body) -> Font { .system(size: scaled(s, r), weight: w, design: .rounded) }
    static func mono(_ s: CGFloat) -> Font { .system(size: scaled(s, .caption), design: .monospaced) }
    private static func scaled(_ s: CGFloat, _ r: Font.TextStyle) -> CGFloat {
        UIFontMetrics(forTextStyle: r == .largeTitle ? .largeTitle : r == .title2 ? .title2 : r == .caption ? .caption1 : .body).scaledValue(for: s)
    }
}

// The tail fills from the bottom as the connection is proved: tunnel, computer, person, open.
struct Fluke: View {
    var filled: Int
    var size: CGFloat = 1
    struct Mark: Shape { func path(in r: CGRect) -> Path { Path(Tail.path(in: r)) } }
    var body: some View {
        ZStack(alignment: .bottom) {
            Mark().fill(Color.track)
            Mark().fill(Color.accent).mask(alignment: .bottom) { Rectangle().frame(height: 72 * size * CGFloat(min(filled, 4)) / 4) }
        }
        .frame(width: 96 * size, height: 72 * size)
        .animation(.easeOut(duration: 0.3), value: filled)
        .accessibilityHidden(true)
    }
}

struct Card<C: View>: View {
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(Color.card, in: .rect(cornerRadius: 14))
    }
}

struct Meter: View {
    let name: LocalizedStringKey, part: Double, text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(name).font(.ui(15)); Spacer(); Text(text).font(.mono(13)).foregroundStyle(Color.quiet) }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.track)
                    Capsule().fill(part > 0.9 ? Color.alert : Color.accent).frame(width: max(6, g.size.width * min(max(part, 0), 1)))
                }
            }.frame(height: 6)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(Text(name)).accessibilityValue(text)
    }
}

struct MainButton: ButtonStyle {
    @Environment(\.isEnabled) var on
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.ui(17, .semibold)).frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(Color.onAccent).background(Color.accent.opacity(on ? (c.isPressed ? 0.8 : 1) : 0.4), in: .rect(cornerRadius: 12))
    }
}

struct Row: View {
    let icon: String, title: LocalizedStringKey
    var detail = ""
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Color.accent).frame(width: 26)
            Text(title).font(.ui(17)).foregroundStyle(Color.ink)
            Spacer()
            if !detail.isEmpty { Text(detail).font(.ui(14)).foregroundStyle(Color.quiet) }
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.quiet)
        }.frame(minHeight: 48).contentShape(.rect)
    }
}

extension View {
    func page(_ t: String) -> some View { navigationTitle(t).background(Color.ground.ignoresSafeArea()) }
}

func gb(_ v: Any?) -> Double { ((v as? NSNumber)?.doubleValue ?? 0) / 1_073_741_824 }
func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
func since(_ s: Double) -> String {
    let f = DateComponentsFormatter(); f.allowedUnits = s > 86400 ? [.day, .hour] : [.hour, .minute]; f.unitsStyle = .short
    return f.string(from: s) ?? ""
}
func when(_ t: Double) -> String { t == 0 ? "" : Date(timeIntervalSince1970: t).formatted(.relative(presentation: .named)) }
func of(_ a: Double, _ b: Double) -> String { String(format: "%.0f / %.0f GB", a, b) }
