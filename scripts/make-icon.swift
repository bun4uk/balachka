// Draws the app icon at every size macOS uses and packs them into Resources/AppIcon.icns,
// plus docs/icon.png for the README.
//
// usage (from the repository root): swift scripts/make-icon.swift
//
// The icon: a light speech bubble with three voice bars, on red. The menu bar shows the same bubble
// as an outline (Sources/Balachka/MenuBarIcon.swift).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(
        colorSpace: sRGB,
        components: [
            CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, 1,
        ])!
}

let red = color(0xE0483E)
let paper = color(0xF6F0E6)
let ink = color(0x1D1B19)

/// The macOS icon shape on a 1024 grid: an 824-point rounded square with continuous corners
/// (a superellipse), 100 points in from each edge, leaving room for the shadow.
func iconShape() -> CGPath {
    let path = CGMutablePath()
    let (center, radius, exponent) = (512.0, 412.0, 5.0)
    let steps = 720
    for step in 0..<steps {
        let angle = Double(step) / Double(steps) * 2 * .pi
        let (c, s) = (cos(angle), sin(angle))
        let x = center + radius * (c < 0 ? -1 : 1) * pow(abs(c), 2 / exponent)
        let y = center + radius * (s < 0 ? -1 : 1) * pow(abs(s), 2 / exponent)
        if step == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

/// The artwork inside the shape, on a 100 x 100 grid with y pointing down.
func drawArtwork(in context: CGContext) {
    // The bubble: a rounded rectangle with a tail at its lower left.
    context.setFillColor(paper)
    context.addPath(CGPath(
        roundedRect: CGRect(x: 14, y: 18, width: 72, height: 52), cornerWidth: 20, cornerHeight: 20, transform: nil))
    context.fillPath()
    // Filled on its own: drawn in the opposite direction, the overlap would cancel out.
    context.addLines(between: [CGPoint(x: 30, y: 62), CGPoint(x: 23, y: 84), CGPoint(x: 46, y: 62)])
    context.closePath()
    context.fillPath()

    // Three voice bars.
    context.setStrokeColor(ink)
    context.setLineWidth(8)
    context.setLineCap(.round)
    for (x, top, bottom) in [(36.0, 37.0, 53.0), (50, 31, 59), (64, 39, 51)] {
        context.move(to: CGPoint(x: x, y: top))
        context.addLine(to: CGPoint(x: x, y: bottom))
    }
    context.strokePath()
}

func render(pixels: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    // y down, in points of the 1024 grid.
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)

    let shape = iconShape()
    context.saveGState()
    // The shadow offset is in device pixels with y up: this one falls below the shape.
    context.setShadow(
        offset: CGSize(width: 0, height: -12 * scale), blur: 24 * scale,
        color: CGColor(gray: 0, alpha: 0.28))
    context.setFillColor(red)
    context.addPath(shape)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.translateBy(x: 100, y: 100)
    context.scaleBy(x: 8.24, y: 8.24)
    drawArtwork(in: context)
    context.restoreGState()
    return context.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(url.path)") }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("Balachka-\(ProcessInfo.processInfo.processIdentifier).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for points in [16, 32, 128, 256, 512] {
    writePNG(render(pixels: points), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    writePNG(render(pixels: points * 2), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}

let icns = root.appendingPathComponent("Resources/AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["--convert", "icns", "--output", icns.path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }

let docs = root.appendingPathComponent("docs")
try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
writePNG(render(pixels: 256), to: docs.appendingPathComponent("icon.png"))
print("wrote \(icns.path) and docs/icon.png")
