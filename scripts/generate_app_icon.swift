import Cocoa
import CoreGraphics

// Generates a macOS Sequoia HIG-compliant 1024x1024 squircle AppIcon PNG
// with transparent canvas, soft macOS icon shadow, BlueTide deep-to-bright blue gradient,
// subtle inner glass highlight, and crisp geometric Wi-Fi signal arcs.

let outPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "/tmp/MarvellWiFi_1024.png"

let size: CGFloat = 1024.0
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: Int(size),
    height: Int(size),
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

// Apple macOS App Icon grid: 824x824 icon tile centered in 1024x1024 canvas
let inset: CGFloat = 100.0
let tileRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let cornerRadius: CGFloat = tileRect.width * 0.2237 // Apple continuous corner ratio

func squirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).cgPath
}

let tilePath = squirclePath(in: tileRect, radius: cornerRadius)

// 1. Soft macOS icon drop shadow
ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -18),
    blur: 32,
    color: CGColor(red: 0.02, green: 0.08, blue: 0.22, alpha: 0.38)
)
ctx.addPath(tilePath)
ctx.setFillColor(CGColor(red: 0.05, green: 0.35, blue: 0.85, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// 2. Clip to squircle for interior artwork
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()

// Main BlueTide / macOS Wi-Fi vibrant gradient (top-left bright sky-cyan to bottom-right deep royal blue)
let bgColors = [
    CGColor(red: 0.14, green: 0.72, blue: 1.00, alpha: 1.0),
    CGColor(red: 0.05, green: 0.45, blue: 0.96, alpha: 1.0),
    CGColor(red: 0.03, green: 0.20, blue: 0.62, alpha: 1.0)
] as CFArray
let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: bgLocations) {
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: tileRect.minX + tileRect.width * 0.15, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX - tileRect.width * 0.10, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

// Soft radial glow behind the Wi-Fi waves for depth
let glowColors = [
    CGColor(red: 0.45, green: 0.90, blue: 1.00, alpha: 0.38),
    CGColor(red: 0.15, green: 0.60, blue: 1.00, alpha: 0.12),
    CGColor(red: 0.03, green: 0.20, blue: 0.60, alpha: 0.0)
] as CFArray
let glowLocations: [CGFloat] = [0.0, 0.55, 1.0]
if let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: glowLocations) {
    let glowCenter = CGPoint(x: tileRect.midX, y: tileRect.midY + 90)
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: glowCenter,
        startRadius: 10,
        endCenter: glowCenter,
        endRadius: 460,
        options: []
    )
}

// Subtle bottom dark wave sheen for BlueTide polish
let sheenColors = [
    CGColor(red: 0.0, green: 0.05, blue: 0.20, alpha: 0.22),
    CGColor(red: 0.0, green: 0.05, blue: 0.20, alpha: 0.0)
] as CFArray
if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: tileRect.midX, y: tileRect.minY),
        end: CGPoint(x: tileRect.midX, y: tileRect.minY + tileRect.height * 0.35),
        options: []
    )
}

// 3. Subtle circular tech rings in background (very faint, 6% opacity)
ctx.saveGState()
let ringOrigin = CGPoint(x: tileRect.midX, y: tileRect.minY + tileRect.height * 0.27)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.07))
ctx.setLineWidth(3.0)
for r in [CGFloat(210), CGFloat(330), CGFloat(450)] {
    ctx.addArc(center: ringOrigin, radius: r, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
}
ctx.restoreGState()

// 4. Crisp white Wi-Fi signal icon (3 arcs + solid dot) with soft drop shadow
let wifiOrigin = CGPoint(x: tileRect.midX, y: tileRect.minY + tileRect.height * 0.28)
let halfSpread: CGFloat = 42.0 * .pi / 180.0
let startAngle = CGFloat.pi / 2.0 - halfSpread
let endAngle = CGFloat.pi / 2.0 + halfSpread

ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -10),
    blur: 22,
    color: CGColor(red: 0.01, green: 0.12, blue: 0.38, alpha: 0.42)
)

// Draw Wi-Fi arcs
let arcRadii: [CGFloat] = [148, 258, 368]
let arcWidth: CGFloat = 58.0
let arcAlphas: [CGFloat] = [1.0, 0.96, 0.92]

ctx.setLineCap(.round)
ctx.setLineWidth(arcWidth)

for (idx, radius) in arcRadii.enumerated() {
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: arcAlphas[idx]))
    ctx.addArc(center: wifiOrigin, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
    ctx.strokePath()
}

// Central Wi-Fi dot
let dotRadius: CGFloat = 48.0
ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
ctx.addEllipse(in: CGRect(
    x: wifiOrigin.x - dotRadius,
    y: wifiOrigin.y - dotRadius,
    width: dotRadius * 2,
    height: dotRadius * 2
))
ctx.fillPath()
ctx.restoreGState()

// 5. Crisp inner glass rim highlight (top specular edge)
ctx.saveGState()
let innerRect = tileRect.insetBy(dx: 4, dy: 4)
let innerPath = squirclePath(in: innerRect, radius: cornerRadius - 4)
ctx.addPath(innerPath)
ctx.setLineWidth(6.0)
ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
ctx.strokePath()
ctx.restoreGState()

ctx.restoreGState() // end squircle clip

// Save PNG
guard let cgImage = ctx.makeImage() else {
    fputs("Failed to make CGImage\n", stderr)
    exit(1)
}
let rep = NSBitmapImageRep(cgImage: cgImage)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try pngData.write(to: URL(fileURLWithPath: outPath))
print("Generated icon PNG: \(outPath)")
