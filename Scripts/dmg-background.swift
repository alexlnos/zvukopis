import AppKit

// Finder places the real app and Applications link over this background.
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = NSSize(width: 640, height: 350)
for scale in [1, 2] {
    guard
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)
    else { fatalError("Cannot allocate installer background") }
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGradient(
        starting: NSColor(srgbRed: 0.98, green: 0.987, blue: 1, alpha: 1),
        ending: NSColor(srgbRed: 0.91, green: 0.936, blue: 0.99, alpha: 1)
    )?.draw(in: NSRect(origin: .zero, size: size), angle: -90)
    func line(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
        let value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let bounds = value.size()
        value.draw(at: NSPoint(x: (size.width - bounds.width) / 2, y: size.height - y - bounds.height / 2))
    }
    line(
        "Звукопись · Zvukopis", y: 48, font: .systemFont(ofSize: 26, weight: .semibold),
        color: NSColor(srgbRed: 0.095, green: 0.11, blue: 0.16, alpha: 1))
    line(
        "Перетащите приложение в папку «Программы»", y: 82,
        font: .systemFont(ofSize: 16), color: NSColor(srgbRed: 0.28, green: 0.31, blue: 0.385, alpha: 1))
    line(
        "Drag the app to Applications", y: 310,
        font: .systemFont(ofSize: 16), color: NSColor(srgbRed: 0.28, green: 0.31, blue: 0.385, alpha: 1))
    let arrow = NSBezierPath()
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 282, y: 164))
    arrow.line(to: NSPoint(x: 358, y: 164))
    arrow.move(to: NSPoint(x: 339, y: 183))
    arrow.line(to: NSPoint(x: 358, y: 164))
    arrow.line(to: NSPoint(x: 339, y: 145))
    NSColor(srgbRed: 0.14, green: 0.35, blue: 0.85, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let path = directory.appending(path: scale == 2 ? "Install@2x.png" : "Install.png")
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("Cannot encode installer background")
    }
    try data.write(to: path)
}
