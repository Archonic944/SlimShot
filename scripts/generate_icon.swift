#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a 1024x1024 Apple HIG squircle icon and compiles AppIcon.icns via iconutil.
let args = CommandLine.arguments
let outDir = args.count > 1 ? args[1] : "assets"
let fm = FileManager.default
try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func makeSquirclePath(rect: CGRect, radius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, midY = rect.midY, maxY = rect.maxY
    let k = r * 0.55228475

    path.move(to: CGPoint(x: minX, y: midY))
    path.addLine(to: CGPoint(x: minX, y: maxY - r))
    path.addCurve(to: CGPoint(x: minX + r, y: maxY), control1: CGPoint(x: minX, y: maxY - r + k), control2: CGPoint(x: minX + r - k, y: maxY))
    path.addLine(to: CGPoint(x: maxX - r, y: maxY))
    path.addCurve(to: CGPoint(x: maxX, y: maxY - r), control1: CGPoint(x: maxX - r + k, y: maxY), control2: CGPoint(x: maxX, y: maxY - r + k))
    path.addLine(to: CGPoint(x: maxX, y: minY + r))
    path.addCurve(to: CGPoint(x: maxX - r, y: minY), control1: CGPoint(x: maxX, y: minY + r - k), control2: CGPoint(x: maxX - r + k, y: minY))
    path.addLine(to: CGPoint(x: minX + r, y: minY))
    path.addCurve(to: CGPoint(x: minX, y: minY + r), control1: CGPoint(x: minX + r - k, y: minY), control2: CGPoint(x: minX, y: minY + r - k))
    path.closeSubpath()
    return path
}

func renderMasterIcon(size: Int = 1024) -> Data {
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
    let scale = S / 1024.0
    let bodyInset: CGFloat = 100.0 * scale
    let bodyRect = CGRect(x: bodyInset, y: bodyInset, width: S - bodyInset * 2, height: S - bodyInset * 2)
    let cornerR: CGFloat = 185.0 * scale
    let squircle = makeSquirclePath(rect: bodyRect, radius: cornerR)

    // 1. Ambient macOS icon drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12 * scale),
        blur: 28 * scale,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.38)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip to squircle for interior artwork
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep obsidian-titanium gradient background
    let bgColors = [
        CGColor(srgbRed: 0.15, green: 0.165, blue: 0.205, alpha: 1.0),
        CGColor(srgbRed: 0.05, green: 0.055, blue: 0.07, alpha: 1.0)
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: S * 0.5, y: bodyRect.maxY),
        end: CGPoint(x: S * 0.5, y: bodyRect.minY),
        options: []
    )

    // Warm crimson ambient center glow
    let glowColors = [
        CGColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 0.24),
        CGColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 0.0)
    ] as CFArray
    let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: S * 0.5, y: S * 0.46),
        startRadius: 8 * scale,
        endCenter: CGPoint(x: S * 0.5, y: S * 0.46),
        endRadius: S * 0.35,
        options: []
    )

    // 3. Centered MacBook Notch + Extending Right Ear at top bezel
    let notchW = bodyRect.width * 0.24
    let earExtraW = bodyRect.width * 0.135
    let notchH = bodyRect.height * 0.092
    let notchLeft = S * 0.5 - notchW * 0.5
    let notchCenterRight = S * 0.5 + notchW * 0.5
    let notchRight = notchCenterRight + earExtraW
    let notchTop = bodyRect.maxY + 4 * scale
    let notchBottom = bodyRect.maxY - notchH
    let fillet: CGFloat = 20 * scale
    let botR: CGFloat = 22 * scale

    let notchPath = CGMutablePath()
    notchPath.move(to: CGPoint(x: notchLeft - fillet, y: notchTop))
    notchPath.addLine(to: CGPoint(x: notchRight + fillet, y: notchTop))
    notchPath.addQuadCurve(to: CGPoint(x: notchRight, y: notchTop - fillet - 4 * scale), control: CGPoint(x: notchRight, y: notchTop - 4 * scale))
    notchPath.addLine(to: CGPoint(x: notchRight, y: notchBottom + botR))
    notchPath.addQuadCurve(to: CGPoint(x: notchRight - botR, y: notchBottom), control: CGPoint(x: notchRight, y: notchBottom))
    notchPath.addLine(to: CGPoint(x: notchLeft + botR, y: notchBottom))
    notchPath.addQuadCurve(to: CGPoint(x: notchLeft, y: notchBottom + botR), control: CGPoint(x: notchLeft, y: notchBottom))
    notchPath.addLine(to: CGPoint(x: notchLeft, y: notchTop - fillet - 4 * scale))
    notchPath.addQuadCurve(to: CGPoint(x: notchLeft - fillet, y: notchTop), control: CGPoint(x: notchLeft, y: notchTop - 4 * scale))
    notchPath.closeSubpath()

    ctx.addPath(notchPath)
    ctx.setFillColor(CGColor(srgbRed: 0.01, green: 0.01, blue: 0.015, alpha: 0.98))
    ctx.fillPath()

    // Subtle hairline seam between physical notch and SlimShot ear + luminous status pill
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(3.0 * scale)
    ctx.move(to: CGPoint(x: notchCenterRight, y: notchBottom + 14 * scale))
    ctx.addLine(to: CGPoint(x: notchCenterRight, y: bodyRect.maxY - 12 * scale))
    ctx.strokePath()

    let earPillRect = CGRect(
        x: notchCenterRight + 16 * scale,
        y: notchBottom + notchH * 0.31,
        width: earExtraW - 36 * scale,
        height: notchH * 0.34
    )
    let earPill = CGPath(roundedRect: earPillRect, cornerWidth: earPillRect.height / 2, cornerHeight: earPillRect.height / 2, transform: nil)
    ctx.addPath(earPill)
    ctx.setFillColor(CGColor(srgbRed: 0.30, green: 0.85, blue: 0.48, alpha: 0.95))
    ctx.fillPath()

    // 4. Four crisp Cmd+Shift+5 Screenshot viewfinder L-brackets
    let vfCenter = CGPoint(x: S * 0.5, y: S * 0.46)
    let vfHalfW: CGFloat = 240 * scale
    let vfHalfH: CGFloat = 196 * scale
    let armLen: CGFloat = 86 * scale
    let armR: CGFloat = 34 * scale
    let strokeW: CGFloat = 30 * scale

    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.97, blue: 1.0, alpha: 0.96))

    for (sx, sy) in [(-1.0 as CGFloat, 1.0 as CGFloat), (1, 1), (1, -1), (-1, -1)] {
        let cx = vfCenter.x + sx * vfHalfW
        let cy = vfCenter.y + sy * vfHalfH
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx - sx * armLen, y: cy))
        p.addLine(to: CGPoint(x: cx - sx * armR, y: cy))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy - sy * armR), control: CGPoint(x: cx, y: cy))
        p.addLine(to: CGPoint(x: cx, y: cy - sy * armLen))
        ctx.addPath(p)
        ctx.strokePath()
    }

    // 5. Inward compression chevrons (left » and right «) squeezing the recording
    let chevStroke: CGFloat = 25 * scale
    let chevSpan: CGFloat = 40 * scale
    let chevOffset: CGFloat = 156 * scale
    ctx.setLineWidth(chevStroke)
    ctx.setStrokeColor(CGColor(srgbRed: 0.35, green: 0.78, blue: 1.0, alpha: 0.94))

    for dir in [-1.0 as CGFloat, 1.0 as CGFloat] {
        let tipX = vfCenter.x + dir * (chevOffset - chevSpan * 0.65)
        let tailX = vfCenter.x + dir * (chevOffset + chevSpan * 0.35)
        let cp = CGMutablePath()
        cp.move(to: CGPoint(x: tailX, y: vfCenter.y + chevSpan))
        cp.addLine(to: CGPoint(x: tipX, y: vfCenter.y))
        cp.addLine(to: CGPoint(x: tailX, y: vfCenter.y - chevSpan))
        ctx.addPath(cp)
        ctx.strokePath()
    }

    // 6. Central tactile macOS Screen Recording button (outer ring + vibrant crimson core)
    let outerRingR: CGFloat = 95 * scale
    ctx.setLineWidth(14 * scale)
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
    ctx.strokeEllipse(in: CGRect(
        x: vfCenter.x - outerRingR,
        y: vfCenter.y - outerRingR,
        width: outerRingR * 2,
        height: outerRingR * 2
    ))

    let coreR: CGFloat = 66 * scale
    let coreRect = CGRect(x: vfCenter.x - coreR, y: vfCenter.y - coreR, width: coreR * 2, height: coreR * 2)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -4 * scale),
        blur: 22 * scale,
        color: CGColor(srgbRed: 1.0, green: 0.20, blue: 0.16, alpha: 0.65)
    )
    ctx.addEllipse(in: coreRect)
    ctx.clip()
    let recColors = [
        CGColor(srgbRed: 1.0, green: 0.38, blue: 0.31, alpha: 1.0),
        CGColor(srgbRed: 0.90, green: 0.13, blue: 0.12, alpha: 1.0)
    ] as CFArray
    let recGrad = CGGradient(colorsSpace: cs, colors: recColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        recGrad,
        start: CGPoint(x: vfCenter.x, y: coreRect.maxY),
        end: CGPoint(x: vfCenter.x, y: coreRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 7. Crisp inner glass rim around the squircle
    ctx.addPath(squircle)
    ctx.setLineWidth(3.0 * scale)
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.17))
    ctx.strokePath()

    ctx.restoreGState()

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
    let png = renderMasterIcon(size: px)
    try png.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(filename)"))
}

try renderMasterIcon(size: 256).write(to: URL(fileURLWithPath: "\(outDir)/icon-256.png"))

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
