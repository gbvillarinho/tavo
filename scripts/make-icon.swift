#!/usr/bin/env swift
// Renders the Round trip app icon (docs/design/brand/) into App/Assets.xcassets/AppIcon.appiconset.
// Run from the repository root after changing the geometry or colors: swift scripts/make-icon.swift
// The geometry matches docs/design/brand/tavo-app-icon.svg (1024 pt canvas, symbol in 100-unit space).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvas: CGFloat = 1024
let body = CGRect(x: 100, y: 100, width: 824, height: 824)  // macOS icon grid
let symbolCrop = CGRect(x: 8, y: 24, width: 80, height: 52)  // symbol bounds in its own units
let symbolWidth = body.width * 0.6

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The rounded-square body, at the corner radius of the macOS icon grid.
func roundedSquare(in rect: CGRect) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)
}

/// The stroke that goes out and comes back, in y-down symbol units.
func roundTrip() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 42, y: 24))
    p.addLine(to: CGPoint(x: 62, y: 24))
    p.addRelativeArc(center: CGPoint(x: 62, y: 50), radius: 26, startAngle: -.pi / 2, delta: .pi)
    p.addLine(to: CGPoint(x: 30, y: 76))
    p.addRelativeArc(center: CGPoint(x: 30, y: 68), radius: 8, startAngle: .pi / 2, delta: .pi)
    p.addLine(to: CGPoint(x: 62, y: 60))
    p.addRelativeArc(center: CGPoint(x: 62, y: 50), radius: 10, startAngle: .pi / 2, delta: -.pi)
    p.addLine(to: CGPoint(x: 42, y: 40))
    p.addRelativeArc(center: CGPoint(x: 42, y: 32), radius: 8, startAngle: .pi / 2, delta: .pi)
    p.closeSubpath()
    return p
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / canvas
    // Work in a y-down 1024 space, like the SVG.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)
    let shape = roundedSquare(in: body)

    // Drop shadow (shadow offset and blur are in device pixels, y up).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 22 * scale, color: color(0x000000, 0.3))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x17181B))
    ctx.fillPath()
    ctx.restoreGState()

    // Graphite body, lighter at the top, with a faint edge.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: nil, colors: [color(0x2F3136), color(0x17181B)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY), options: [])
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0xFFFFFF, 0.08))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()

    // Symbol, centered on the body.
    let s = symbolWidth / symbolCrop.width
    ctx.translateBy(x: body.midX - symbolWidth / 2, y: body.midY - symbolCrop.height * s / 2)
    ctx.scaleBy(x: s, y: s)
    ctx.translateBy(x: -symbolCrop.minX, y: -symbolCrop.minY)
    ctx.addPath(roundTrip())
    ctx.setFillColor(color(0xF2F1ED))
    ctx.fillPath()
    ctx.addEllipse(in: CGRect(x: 8, y: 23, width: 18, height: 18))
    ctx.setFillColor(color(0x2FA572))
    ctx.fillPath()
    return ctx.makeImage()!
}

let folder = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
var images: [[String: String]] = []
for point in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        // iconset names, so scripts/dev.sh can hand the same files to iconutil.
        let name = "icon_\(point)x\(point)\(factor == 2 ? "@2x" : "").png"
        let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(name) as CFURL,
                                                          UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, render(pixels: point * factor), nil)
        guard CGImageDestinationFinalize(destination) else { fatalError("Could not write \(name)") }
        images.append(["idiom": "mac", "size": "\(point)x\(point)", "scale": "\(factor)x", "filename": name])
    }
}
let info = ["author": "xcode", "version": 1] as [String: Any]
let json = try JSONSerialization.data(withJSONObject: ["images": images, "info": info], options: [.prettyPrinted, .sortedKeys])
try json.write(to: folder.appendingPathComponent("Contents.json"))
try JSONSerialization.data(withJSONObject: ["info": info], options: [.prettyPrinted, .sortedKeys])
    .write(to: folder.deletingLastPathComponent().appendingPathComponent("Contents.json"))
print("Wrote \(images.count) images to \(folder.path)")
