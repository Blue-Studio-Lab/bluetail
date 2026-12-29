import AppKit
// swiftc -o icon brand/icon.swift mac/Sources/Tail.swift   (see tools/icons.sh)
@main enum Icon {
    static func main() throws {
        let a = CommandLine.arguments, mac = a.count > 2, S = 1024
        let c = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: (mac ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        c.translateBy(x: 0, y: 1024); c.scaleBy(x: 1, y: -1)
        if mac { c.translateBy(x: 100, y: 100); c.scaleBy(x: 824.0 / 1024, y: 824.0 / 1024); c.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1024, height: 1024), cornerWidth: 230, cornerHeight: 230, transform: nil)); c.clip() }
        func rgb(_ h: Int) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0x4FA3FF), rgb(0x0B63F6), rgb(0x082B78)] as CFArray, locations: [0, 0.55, 1])!
        c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: 1024), options: [])
        c.addPath(Tail.path(in: CGRect(x: 192, y: 214, width: 640, height: 500))); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
        func wave(_ y: CGFloat, _ h: Int) {
            let p = CGMutablePath(); p.move(to: CGPoint(x: 0, y: 1024))
            for x in stride(from: 0.0, through: 1024, by: 8) { p.addLine(to: CGPoint(x: x, y: y + 26 * sin(x / 1024 * .pi * 4))) }
            p.addLine(to: CGPoint(x: 1024, y: 1024)); p.closeSubpath(); c.addPath(p); c.setFillColor(rgb(h)); c.fillPath()
        }
        wave(690, 0x2F86FF); wave(790, 0x0A3FA8)
        try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[1]))
    }
}
