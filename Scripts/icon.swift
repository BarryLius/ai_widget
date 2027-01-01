// Build the application icon from the same geometric accents as the usage cards.
import Cocoa

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
        let factor = CGFloat(pixels) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
        func rect(_ r: CGRect, _ radius: CGFloat, _ color: NSColor) {
            color.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        }
        let ink = NSColor(srgbRed: 0.08, green: 0.11, blue: 0.16, alpha: 1)
        rect(CGRect(x: 96, y: 84, width: 832, height: 832), 187, .init(white: 0, alpha: 0.12))
        rect(CGRect(x: 96, y: 100, width: 832, height: 832), 187,
             .init(srgbRed: 0.97, green: 0.94, blue: 0.87, alpha: 1))
        let tri = NSBezierPath()
        tri.move(to: CGPoint(x: 218, y: 572))
        tri.line(to: CGPoint(x: 410, y: 572))
        tri.line(to: CGPoint(x: 314, y: 764))
        tri.close()
        NSColor(srgbRed: 0.11, green: 0.31, blue: 0.54, alpha: 1).setFill()
        tri.fill()
        rect(CGRect(x: 444, y: 578, width: 160, height: 160), 30,
             .init(srgbRed: 0.98, green: 0.75, blue: 0.15, alpha: 1))
        rect(CGRect(x: 640, y: 578, width: 160, height: 160), 80,
             .init(srgbRed: 0.9, green: 0.18, blue: 0.24, alpha: 1))
        rect(CGRect(x: 222, y: 292, width: 580, height: 164), 82, ink)
        rect(CGRect(x: 249, y: 319, width: 526, height: 110), 55, .white)
        rect(CGRect(x: 249, y: 319, width: 346, height: 110), 55,
             .init(srgbRed: 0.18, green: 0.62, blue: 0.39, alpha: 1))
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(name))
    }
}
