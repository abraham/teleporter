#!/usr/bin/env swift
// Renders macos/Packaging/AppIcon.icns.
// The mark geometry mirrors android/app/src/main/res/drawable/ic_launcher_foreground.xml
// (108-unit adaptive icon viewport) so both platforms share one logo.
//
// Usage: swift scripts/generate-macos-icon.swift [output.icns]

import AppKit
import CoreGraphics
import Foundation

let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let outputURL = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : rootURL.appendingPathComponent("macos/Packaging/AppIcon.icns")

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// Portal ring + arrow in the 108-unit Android viewport (y down).
func drawMark(in ctx: CGContext) {
    let white = color(0xFFFFFF)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Inner portal glow.
    ctx.setFillColor(color(0xFFFFFF, alpha: 0x38 / 255))
    ctx.fillEllipse(in: CGRect(x: 52 - 13, y: 56 - 13, width: 26, height: 26))

    // Ring centered at (52, 56), r = 16, open toward the upper right.
    let ring = CGMutablePath()
    ring.move(to: CGPoint(x: 68, y: 56))
    ring.addArc(center: CGPoint(x: 52, y: 56), radius: 16, startAngle: 0, endAngle: 1.5 * .pi, clockwise: false)
    ctx.addPath(ring)
    ctx.setStrokeColor(white)
    ctx.setLineWidth(5.5)
    ctx.strokePath()

    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 46, y: 62))
    arrow.addLine(to: CGPoint(x: 69, y: 39))
    arrow.move(to: CGPoint(x: 61, y: 39))
    arrow.addLine(to: CGPoint(x: 69, y: 39))
    arrow.addLine(to: CGPoint(x: 69, y: 47))
    ctx.addPath(arrow)
    ctx.setLineWidth(6)
    ctx.strokePath()
}

func renderIcon(pixels: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    let scale = CGFloat(pixels) / 1024
    ctx.scaleBy(x: scale, y: scale)
    // Work in a y-down 1024 canvas to match the Android viewport orientation.
    ctx.translateBy(x: 0, y: 1024)
    ctx.scaleBy(x: 1, y: -1)

    // Apple macOS icon grid: 824pt body inset 100pt, continuous-corner radius ~185.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    ctx.saveGState()
    // Shadow offsets ignore the CTM, so negative y is downward.
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: color(0x000000, alpha: 0.3))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(0x15377C))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let linear = CGGradient(
        colorsSpace: space,
        colors: [color(0x32C5E6), color(0x2D74DC), color(0x15377C)] as CFArray,
        locations: [0, 0.52, 1]
    )!
    ctx.drawLinearGradient(linear, start: CGPoint(x: 512, y: body.minY), end: CGPoint(x: 512, y: body.maxY), options: [])
    let radial = CGGradient(
        colorsSpace: space,
        colors: [color(0x68E4F7, alpha: 0x38 / 255), color(0x68E4F7, alpha: 0)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawRadialGradient(
        radial, startCenter: CGPoint(x: 512, y: body.minY + 20), startRadius: 0,
        endCenter: CGPoint(x: 512, y: body.minY + 20), endRadius: 600, options: []
    )

    // Map the 72-unit visible area of the Android viewport (18...90) onto the body.
    let unit = body.width / 72
    ctx.translateBy(x: body.minX - 18 * unit, y: body.minY - 18 * unit)
    ctx.scaleBy(x: unit, y: unit)
    drawMark(in: ctx)
    ctx.restoreGState()

    return rep
}

let fileManager = FileManager.default
let workDir = fileManager.temporaryDirectory.appendingPathComponent("teleporter-icon-\(UUID().uuidString)")
let iconset = workDir.appendingPathComponent("AppIcon.iconset")
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: workDir) }

for size in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = factor == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@2x.png"
        let data = renderIcon(pixels: size * factor).representation(using: .png, properties: [:])!
        try data.write(to: iconset.appendingPathComponent(name))
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", outputURL.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("Wrote \(outputURL.path)")
