import CoreGraphics

// The BLUETAIL mark: a whale's tail. Drawn, not an image, so it is sharp at any size. (y grows down)
enum Tail {
    static func path(in r: CGRect) -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x / 100 * r.width, y: r.minY + y / 80 * r.height) }
        let c = CGMutablePath()
        c.move(to: p(50, 25))
        c.addCurve(to: p(2, 6), control1: p(43, 11), control2: p(22, 3))
        c.addCurve(to: p(41, 48), control1: p(8, 28), control2: p(23, 43))
        c.addCurve(to: p(36, 80), control1: p(45, 58), control2: p(43, 70))
        c.addLine(to: p(64, 80))
        c.addCurve(to: p(59, 48), control1: p(57, 70), control2: p(55, 58))
        c.addCurve(to: p(98, 6), control1: p(77, 43), control2: p(92, 28))
        c.addCurve(to: p(50, 25), control1: p(78, 3), control2: p(57, 11))
        c.closeSubpath()
        return c
    }
}
