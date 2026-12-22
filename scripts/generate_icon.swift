#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a minimal, flat, utilitarian technical icon:
// One flat warm-gray tile, crisp charcoal border, four viewfinder corner ticks, one flat red record dot.
let args = CommandLine.arguments
let outDir = args.count > 1 ? args[1] : "assets"
let fm = FileManager.default
try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int = 1024) -> Data {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let S = CGFloat(size)
    let u = S / 1024.0

    let bgFill    = CGColor(srgbRed: 0.918, green: 0.914, blue: 0.890, alpha: 1.0) // Flat classic putty/ivory
    let ink       = CGColor(srgbRed: 0.145, green: 0.157, blue: 0.176, alpha: 1.0) // Flat charcoal ink
    let recordRed = CGColor(srgbRed: 0.810, green: 0.180, blue: 0.155, alpha: 1.0) // Flat signal red

    // 1. Simple flat square badge
    let margin: CGFloat = 116 * u
    let box = CGRect(x: margin, y: margin, width: S - margin * 2, height: S - margin * 2)
    let radius: CGFloat = 96 * u
    let borderW: CGFloat = max(1.0, 28 * u)

    let tilePath = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(tilePath)
    ctx.setFillColor(bgFill)
    ctx.fillPath()

    ctx.addPath(tilePath)
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(borderW)
    ctx.strokePath()

    // 2. Four crisp right-angle corner brackets (mitered, technical, no rounded candy)
    let cx = S * 0.5
    let cy = S * 0.5
    let halfW: CGFloat = 236 * u
    let halfH: CGFloat = 196 * u
    let arm: CGFloat = 96 * u
    let bracketW: CGFloat = max(1.2, 36 * u)

    ctx.setStrokeColor(ink)
    ctx.setLineWidth(bracketW)
    ctx.setLineCap(.square)
    ctx.setLineJoin(.miter)

    for (sx, sy) in [(-1.0 as CGFloat, 1.0 as CGFloat), (1, 1), (1, -1), (-1, -1)] {
        let vx = cx + sx * halfW
        let vy = cy + sy * halfH
        ctx.move(to: CGPoint(x: vx - sx * arm, y: vy))
        ctx.addLine(to: CGPoint(x: vx, y: vy))
        ctx.addLine(to: CGPoint(x: vx, y: vy - sy * arm))
        ctx.strokePath()
    }

    // 3. Single flat red record dot in the center
    let dotR: CGFloat = 92 * u
    let dotRect = CGRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)
    ctx.setFillColor(recordRed)
    ctx.fillEllipse(in: dotRect)

    let cgImg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cgImg)
    return rep.representation(using: .png, properties: [:])!
}

let iconsetPath = "\(outDir)/AppIcon.iconset"
try? fm.removeItem(atPath: iconsetPath)
try fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in specs {
    let png = renderIcon(size: px)
    try png.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(filename)"))
}

try renderIcon(size: 256).write(to: URL(fileURLWithPath: "\(outDir)/icon-256.png"))

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetPath, "-o", "\(outDir)/AppIcon.icns"]
try proc.run()
proc.waitUntilExit()
try? fm.removeItem(atPath: iconsetPath)

guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}
print("Generated \(outDir)/AppIcon.icns and \(outDir)/icon-256.png")
