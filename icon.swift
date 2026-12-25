// Draws the icon: swiftc icon.swift -o icon && ./icon <folder.iconset>
import AppKit

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
func gradient(_ a: CGColor, _ b: CGColor) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [a, b] as CFArray, locations: [0, 1])!
}

func draw(_ c: CGContext, small: Bool) {
    // Background on the macOS grid: 824 of 1024
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    c.addPath(shape); c.setFillColor(color(0x161A2B)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(gradient(color(0x333B5E), color(0x10131F)), start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Two speakers: teal on the left, orange on the right
    let w: CGFloat = small ? 310 : 280, h: CGFloat = small ? 590 : 540
    for (x, light, dark) in [(CGFloat(small ? 334 : 342), UInt32(0x4FE3D6), UInt32(0x12808E)),
                             (CGFloat(small ? 690 : 682), UInt32(0xFFB457), UInt32(0xE05A28))] {
        let box = CGRect(x: x - w / 2, y: 512 - h / 2, width: w, height: h)
        c.saveGState()
        c.addPath(CGPath(roundedRect: box, cornerWidth: 62, cornerHeight: 62, transform: nil)); c.clip()
        c.drawLinearGradient(gradient(color(light), color(dark)), start: CGPoint(x: x, y: box.maxY), end: CGPoint(x: x, y: box.minY), options: [])
        c.restoreGState()

        // Drivers: small on top, large at the bottom
        func disc(_ y: CGFloat, _ r: CGFloat, _ fill: CGColor) {
            c.setFillColor(fill); c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        let low = box.minY + w * 0.5, high = box.maxY - w * 0.32
        disc(high, w * 0.16, color(0x141828))
        disc(low, w * 0.36, color(0x141828))
        if !small {
            disc(high, w * 0.06, color(light))
            c.setStrokeColor(color(light, 0.35)); c.setLineWidth(8)
            c.strokeEllipse(in: CGRect(x: x - w * 0.27, y: low - w * 0.27, width: w * 0.54, height: w * 0.54))
        }
        disc(low, w * 0.13, color(light))
    }
    c.restoreGState()
}

let folder = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        draw(c, small: px <= 64)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try! png.write(to: URL(fileURLWithPath: "\(folder)/icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
    }
}
