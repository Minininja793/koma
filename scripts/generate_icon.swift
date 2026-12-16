#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Deterministic macOS AppIcon.icns generator for Koma Photo Studio.
// Renders Neutral Dark studio squircle + viewfinder brackets + 6-blade Fujifilm emerald
// aperture at all 10 standard macOS .iconset sizes and compiles via `/usr/bin/iconutil`.

func cgColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
}

func renderIconPNG(size px: Int, dpi: Int, to url: URL) throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "KomaIconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate CGContext"])
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Flip to top-left origin and scale from canonical 256×256 coordinate space
    let scale = CGFloat(px) / 256.0
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: scale, y: -scale)

    // 1. Neutral Dark macOS HIG squircle (~10% transparent outer margin, subtle drop shadow)
    let bodyRect = CGRect(x: 24, y: 24, width: 208, height: 208)
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: 46, cornerHeight: 46, transform: nil)

    ctx.saveGState()
    if px >= 64 {
        ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 10 * scale, color: cgColor(0x000000, alpha: 0.42))
    }
    ctx.addPath(bodyPath)
    ctx.setFillColor(cgColor(0x181818))
    ctx.fillPath()
    ctx.restoreGState()

    // Vertical dark gradient inside squircle
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x2B2B2B), cgColor(0x1A1A1A), cgColor(0x121212)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 128, y: 24), end: CGPoint(x: 128, y: 232), options: [])

    // Subtle emerald ambient glow behind aperture
    let glowGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x2DB573, alpha: 0.14), cgColor(0x2DB573, alpha: 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: 128, y: 128),
        startRadius: 8,
        endCenter: CGPoint(x: 128, y: 128),
        endRadius: 94,
        options: []
    )
    ctx.restoreGState()

    // Outer metallic studio hairline rim
    ctx.addPath(bodyPath)
    ctx.setStrokeColor(cgColor(0x4E4E4E))
    ctx.setLineWidth(2.6)
    ctx.strokePath()

    let innerRect = CGRect(x: 31, y: 31, width: 194, height: 194)
    let innerPath = CGPath(roundedRect: innerRect, cornerWidth: 40, cornerHeight: 40, transform: nil)
    ctx.addPath(innerPath)
    ctx.setStrokeColor(cgColor(0x2F2F2F))
    ctx.setLineWidth(1.25)
    ctx.strokePath()

    // 2. Precision optical viewfinder corner brackets (skip ultra-fine details at 16px)
    if px >= 32 {
        ctx.saveGState()
        ctx.setStrokeColor(cgColor(0xDCDCDC, alpha: 0.76))
        ctx.setLineWidth(px <= 32 ? 6.0 : 4.5)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let brackets: [[CGPoint]] = [
            [CGPoint(x: 56, y: 80), CGPoint(x: 56, y: 56), CGPoint(x: 80, y: 56)],
            [CGPoint(x: 176, y: 56), CGPoint(x: 200, y: 56), CGPoint(x: 200, y: 80)],
            [CGPoint(x: 200, y: 176), CGPoint(x: 200, y: 200), CGPoint(x: 176, y: 200)],
            [CGPoint(x: 80, y: 200), CGPoint(x: 56, y: 200), CGPoint(x: 56, y: 176)],
        ]
        for pts in brackets {
            let p = CGMutablePath()
            p.move(to: pts[0])
            p.addArc(tangent1End: pts[1], tangent2End: pts[2], radius: 6)
            p.addLine(to: pts[2])
            ctx.addPath(p)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // 3. Outer lens barrel circle
    let center = CGPoint(x: 128, y: 128)
    let barrelRadius: CGFloat = 61
    let barrelPath = CGPath(
        ellipseIn: CGRect(x: center.x - barrelRadius, y: center.y - barrelRadius, width: barrelRadius * 2, height: barrelRadius * 2),
        transform: nil
    )
    ctx.saveGState()
    ctx.addPath(barrelPath)
    ctx.clip()
    let coreGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x222D28), cgColor(0x111312)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        coreGrad,
        startCenter: CGPoint(x: 128, y: 118),
        startRadius: 4,
        endCenter: center,
        endRadius: barrelRadius,
        options: []
    )
    ctx.restoreGState()

    ctx.addPath(barrelPath)
    ctx.setStrokeColor(cgColor(0x3B3B3B))
    ctx.setLineWidth(2.2)
    ctx.strokePath()

    // 4. 6-blade geometric Fujifilm emerald aperture ring
    let ringRadius: CGFloat = 50
    let ringLineWidth: CGFloat = px <= 32 ? 15.0 : 11.5

    // Render ring gradient via clipping stroked arcs
    ctx.saveGState()
    let ringPaths = CGMutablePath()
    for i in 0..<6 {
        let startDeg = CGFloat(i) * 60.0 - 90.0 + 3.5
        let endDeg = startDeg + 53.0
        let arc = CGMutablePath()
        arc.addArc(
            center: center,
            radius: ringRadius,
            startAngle: startDeg * .pi / 180.0,
            endAngle: endDeg * .pi / 180.0,
            clockwise: false
        )
        ringPaths.addPath(arc)
    }
    let strokedRing = ringPaths.copy(
        strokingWithWidth: ringLineWidth,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedRing)
    ctx.clip()
    let emeraldGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x42DA91), cgColor(0x2DB573), cgColor(0x1C9459)] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        emeraldGrad,
        start: CGPoint(x: 72, y: 72),
        end: CGPoint(x: 184, y: 184),
        options: []
    )
    ctx.restoreGState()

    // 5. Mechanical blade separation tangents (clipped cleanly inside the outer lens barrel)
    if px >= 32 {
        ctx.saveGState()
        let innerClipRadius: CGFloat = 58
        ctx.addEllipse(in: CGRect(x: center.x - innerClipRadius, y: center.y - innerClipRadius, width: innerClipRadius * 2, height: innerClipRadius * 2))
        ctx.clip()
        ctx.setStrokeColor(cgColor(0x151515))
        ctx.setLineWidth(px <= 32 ? 5.5 : 4.2)
        ctx.setLineCap(.round)
        for i in 0..<6 {
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: CGFloat(i) * (.pi / 3.0))
            ctx.move(to: CGPoint(x: 0, y: -58))
            ctx.addLine(to: CGPoint(x: 19, y: -25))
            ctx.strokePath()
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    // 6. Center iris opening + warm amber optical index glint
    let irisRadius: CGFloat = 24
    let irisRect = CGRect(x: center.x - irisRadius, y: center.y - irisRadius, width: irisRadius * 2, height: irisRadius * 2)
    ctx.setFillColor(cgColor(0x121413))
    ctx.fillEllipse(in: irisRect)
    ctx.setStrokeColor(cgColor(0x2DB573, alpha: 0.6))
    ctx.setLineWidth(2.0)
    ctx.strokeEllipse(in: irisRect)

    let glintRadius: CGFloat = px <= 32 ? 6.5 : 5.0
    let glintRect = CGRect(x: 136 - glintRadius, y: 120 - glintRadius, width: glintRadius * 2, height: glintRadius * 2)
    ctx.setFillColor(cgColor(0xE5A23C))
    ctx.fillEllipse(in: glintRect)

    guard let image = ctx.makeImage() else {
        throw NSError(domain: "KomaIconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage"])
    }
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "KomaIconGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "KomaIconGen", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG at \(url.path)"])
    }
}

let args = CommandLine.arguments
let scriptURL = URL(fileURLWithPath: args[0]).standardizedFileURL
let projectRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outputICNS: URL = args.count > 1
    ? URL(fileURLWithPath: args[1]).standardizedFileURL
    : projectRoot.appendingPathComponent("assets/branding/AppIcon.icns")

let fm = FileManager.default
try fm.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)

let tempDir = URL(fileURLWithPath: "/tmp/koma-iconset-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tempDir) }

let entries: [(name: String, px: Int, dpi: Int)] = [
    ("icon_16x16.png", 16, 72),
    ("icon_16x16@2x.png", 32, 144),
    ("icon_32x32.png", 32, 72),
    ("icon_32x32@2x.png", 64, 144),
    ("icon_128x128.png", 128, 72),
    ("icon_128x128@2x.png", 256, 144),
    ("icon_256x256.png", 256, 72),
    ("icon_256x256@2x.png", 512, 144),
    ("icon_512x512.png", 512, 72),
    ("icon_512x512@2x.png", 1024, 144),
]

for entry in entries {
    try renderIconPNG(size: entry.px, dpi: entry.dpi, to: iconsetDir.appendingPathComponent(entry.name))
}

// Also export a 512px preview PNG next to the script output if requested via 2nd argument
if args.count > 2 {
    let previewURL = URL(fileURLWithPath: args[2]).standardizedFileURL
    try renderIconPNG(size: 512, dpi: 144, to: previewURL)
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetDir.path, "-o", outputICNS.path]
let errPipe = Pipe()
process.standardError = errPipe
try process.run()
process.waitUntilExit()

guard process.terminationStatus == 0 else {
    let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    fputs("iconutil failed: \(errText)\n", stderr)
    exit(1)
}

print("Generated \(outputICNS.path)")
