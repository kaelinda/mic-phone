import AppKit

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let k = CGFloat(pixels) / 100
        NSGraphicsContext.current!.cgContext.scaleBy(x: k, y: k)
        let tile = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 84, height: 84), xRadius: 20, yRadius: 20)
        NSGradient(starting: NSColor(srgbRed: 0.97, green: 0.25, blue: 0.06, alpha: 1),
                   ending: NSColor(srgbRed: 1, green: 0.44, blue: 0.23, alpha: 1))!.draw(in: tile, angle: 90)
        NSColor.white.setFill()
        for (index, bar) in [16, 36, 54, 32, 18].enumerated() {
            let rect = NSRect(x: 23 + 12 * index, y: 50 - bar / 2, width: 6, height: bar)
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
        }
        NSGraphicsContext.current = nil
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}
