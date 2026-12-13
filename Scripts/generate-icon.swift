// SPDX-License-Identifier: GPL-3.0-or-later
// U12: canonical icon rasterizer (zero Homebrew deps).
// Renders the approved Option-A composition with CoreGraphics only:
// dark matte squircle panel (transparent bg) + large ink-green dot-matrix LCD
// (upper ~62% of interior) with coarse bright double-eighth notes +
// single warm amber jewel LED (lower-right); no Play key, no knob.
// Usage: swift Scripts/generate-icon.swift [outDir]
// Outputs: AppIcon.iconset/*.png, MidiDocument.iconset/*.png,
//          AppIcon-1024.png, MidiDocument-1024.png (all sRGB, transparent).

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Palette (matches DesignTokens + approved reference)

let panelTop = rgb(0x3B, 0x40, 0x47)
let panelMid = rgb(0x2C, 0x31, 0x38)
let panelBot = rgb(0x1E, 0x22, 0x27)
let lcdBG = rgb(0x14, 0x1A, 0x0E)
let lcdDim = rgb(0x2A, 0x38, 0x1C)
let lcdLit = rgb(0xC8, 0xE6, 0x4A)
let goldHi = rgb(0xF7, 0xCE, 0x6B)
let goldMid = rgb(0xE8, 0xA8, 0x3A)
let goldEdge = rgb(0xB0, 0x7D, 0x1E)
let darkInk = rgb(0x23, 0x26, 0x2B)

func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
}

// MARK: - Helpers

func makeContext(size: Int) -> CGContext? {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    return CGContext(
        data: nil, width: size, height: size,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
}

func roundRect(_ ctx: CGContext, _ r: CGRect, _ radius: CGFloat) {
    ctx.beginPath()
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
}

func fillVertical(_ ctx: CGContext, rect: CGRect, radius: CGFloat, top: CGColor, mid: CGColor, bottom: CGColor) {
    ctx.saveGState()
    roundRect(ctx, rect, radius)
    ctx.clip()
    guard let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [top, mid, bottom] as CFArray, locations: [0, 0.5, 1]) else { ctx.restoreGState(); return }
    ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    ctx.restoreGState()
}

func fillRadialGold(_ ctx: CGContext, center: CGPoint, radius: CGFloat) {
    ctx.saveGState()
    ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.clip()
    guard let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [goldHi, goldMid, goldEdge] as CFArray, locations: [0, 0.55, 1]) else { ctx.restoreGState(); return }
    // Highlight slightly above center for a domed look.
    let hi = CGPoint(x: center.x - radius * 0.18, y: center.y + radius * 0.22)
    ctx.drawRadialGradient(grad, startCenter: hi, startRadius: radius * 0.05,
        endCenter: center, endRadius: radius, options: [.drawsBeforeStartLocation])
    ctx.restoreGState()
    // Brushed arcs: many faint concentric strokes.
    ctx.saveGState()
    ctx.setLineWidth(max(1, radius * 0.012))
    for i in 0..<44 {
        let f = CGFloat(i) / 44
        let rr = radius * (0.12 + 0.86 * f)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.028 + 0.02 * sin(f * 20)))
        ctx.beginPath()
        ctx.addArc(center: center, radius: rr, startAngle: 0.3, endAngle: 2 * .pi - 0.3, clockwise: false)
        ctx.strokePath()
    }
    ctx.restoreGState()
}

func writePNG(_ ctx: CGContext, to url: URL) throws {
    guard let img = ctx.makeImage() else { throw NSError(domain: "icon", code: 1) }
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "icon", code: 2)
    }
    CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality as String: 1.0] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "icon", code: 3) }
}

// MARK: - Note bitmap (dot-matrix double eighth, modeled on approved ref)

/// Pixel map: 1 = lit. 14 cols x 12 rows, top = beam.
let noteBits: [[Int]] = [
    [0,0,0,0,1,1,1,1,1,1,1,1,0,0],
    [0,0,0,0,1,1,1,1,1,1,1,1,1,0],
    [0,0,0,0,1,1,0,0,0,0,1,1,0,0],
    [0,0,0,0,1,1,0,0,0,0,1,1,0,0],
    [0,0,0,0,1,1,0,0,0,0,1,1,0,0],
    [0,0,0,0,1,1,0,0,0,0,1,1,0,0],
    [0,0,0,0,1,1,0,0,0,0,1,1,0,0],
    [0,0,0,0,1,1,0,0,1,1,1,1,1,0],
    [0,1,1,1,1,1,1,0,1,1,1,1,1,0],
    [0,1,1,1,1,1,1,0,1,1,1,1,1,0],
    [0,1,1,1,1,1,1,0,0,0,1,1,1,0],
    [0,0,1,1,1,1,0,0,0,0,0,1,0,0],
]

func drawDotMatrixNotes(in ctx: CGContext, lcd: CGRect) {
    let cols = 14, rows = 12
    // Notes occupy the center ~60% of the large Option-A LCD.
    let w = lcd.width * 0.52, h = lcd.height * 0.68
    let ox = lcd.midX - w / 2, oy = lcd.midY - h / 2
    let cw = w / CGFloat(cols), ch = h / CGFloat(rows)
    // Dim background dots across the whole LCD (subtle grid).
    ctx.saveGState()
    let bgCols = 30, bgRows = 13
    let gx = lcd.insetBy(dx: lcd.width * 0.07, dy: lcd.height * 0.12)
    for r in 0..<bgRows {
        for c in 0..<bgCols {
            let x = gx.minX + (CGFloat(c) + 0.5) * gx.width / CGFloat(bgCols)
            let y = gx.minY + (CGFloat(r) + 0.5) * gx.height / CGFloat(bgRows)
            let d = min(gx.width / CGFloat(bgCols), gx.height / CGFloat(bgRows)) * 0.42
            ctx.setFillColor(lcdDim.copy(alpha: 0.55)!)
            ctx.fill(CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d))
        }
    }
    ctx.restoreGState()
    // Lit note cells with a soft glow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 0), blur: max(2, lcd.width * 0.008), color: lcdLit.copy(alpha: 0.8))
    for r in 0..<rows {
        for c in 0..<cols where noteBits[r][c] == 1 {
            // Flip rows: bitmap row 0 is the top.
            let y = oy + h - (CGFloat(r) + 1) * ch
            let x = ox + CGFloat(c) * cw
            let inset = min(cw, ch) * 0.12
            ctx.setFillColor(lcdLit)
            ctx.fill(CGRect(x: x + inset, y: y + inset, width: cw - inset * 2, height: ch - inset * 2))
        }
    }
    ctx.restoreGState()
}

// MARK: - App icon

func drawAppIcon(size: Int) -> CGContext? {
    guard let ctx = makeContext(size: size) else { return nil }
    let S = CGFloat(size)
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
    // Panel: 10% safe margin is ~51px; reference uses ~64px — keep >=10%.
    let m = S * 0.0625
    let panel = CGRect(x: m, y: m, width: S - 2 * m, height: S - 2 * m)
    let pr = S * 0.195
    // Drop shadow (baked, subtle — transparent bg keeps squircle crisp).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.012), blur: S * 0.03, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    fillVertical(ctx, rect: panel, radius: pr, top: panelTop, mid: panelMid, bottom: panelBot)
    ctx.restoreGState()
    fillVertical(ctx, rect: panel, radius: pr, top: panelTop, mid: panelMid, bottom: panelBot)
    // Outer hairline + top glass highlight.
    ctx.saveGState()
    roundRect(ctx, panel, pr)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.8))
    ctx.setLineWidth(max(1, S * 0.003))
    ctx.strokePath()
    let hiH = S * 0.10
    let hiRect = CGRect(x: panel.minX + S * 0.06, y: panel.maxY - hiH - S * 0.03, width: panel.width - S * 0.12, height: hiH)
    ctx.saveGState()
    roundRect(ctx, hiRect, hiH / 2)
    ctx.clip()
    guard let sheen = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16), CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0)] as CFArray,
        locations: [0, 1]) else { ctx.restoreGState(); ctx.restoreGState(); return ctx }
    ctx.drawLinearGradient(sheen, start: CGPoint(x: hiRect.midX, y: hiRect.maxY), end: CGPoint(x: hiRect.midX, y: hiRect.minY), options: [])
    ctx.restoreGState()
    ctx.restoreGState()
    // LCD (Option A: large recessed dot-matrix glass, upper ~62% of interior).
    let lcd = CGRect(x: S * 0.175, y: S * 0.325, width: S * 0.65, height: S * 0.465)
    let lr = S * 0.047
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: S * 0.004), blur: S * 0.012, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.6))
    roundRect(ctx, lcd, lr)
    ctx.setFillColor(lcdBG)
    ctx.fillPath()
    ctx.restoreGState()
    roundRect(ctx, lcd, lr)
    ctx.setFillColor(lcdBG)
    ctx.fillPath()
    // LCD bezel: dark outer line + faint inner top light.
    roundRect(ctx, lcd, lr)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85))
    ctx.setLineWidth(max(1, S * 0.004))
    ctx.strokePath()
    roundRect(ctx, lcd.insetBy(dx: S * 0.008, dy: S * 0.008), max(1, lr - S * 0.008))
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.setLineWidth(max(1, S * 0.002))
    ctx.strokePath()
    drawDotMatrixNotes(in: ctx, lcd: lcd.insetBy(dx: S * 0.02, dy: S * 0.02))
    // Option A lower deck: clean minimal left, single warm amber jewel LED lower-right.
    // No Play key, no knob.
    let ledC = CGPoint(x: S * 0.795, y: S * 0.195)
    let ledR = S * 0.040
    // Socket shadow.
    ctx.saveGState()
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
    ctx.beginPath()
    ctx.addArc(center: CGPoint(x: ledC.x, y: ledC.y - S * 0.004), radius: ledR * 1.28, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.fillPath()
    ctx.restoreGState()
    // Warm glow halo (amber, soft).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 0), blur: ledR * 1.1, color: rgb(0xF0, 0xB6, 0x4A, 0.85))
    ctx.beginPath()
    ctx.addArc(center: ledC, radius: ledR * 1.18, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(goldEdge)
    ctx.fillPath()
    ctx.restoreGState()
    // Metal outer ring.
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: ledC, radius: ledR * 1.18, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(goldEdge)
    ctx.fillPath()
    ctx.restoreGState()
    // Jewel body (brushed gold radial).
    fillRadialGold(ctx, center: ledC, radius: ledR)
    // Bright amber heart.
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: ledC, radius: ledR * 0.58, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(rgb(0xF0, 0xB6, 0x4A))
    ctx.fillPath()
    ctx.restoreGState()
    // Hot core + specular dot (gem highlight, upper-left).
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: CGPoint(x: ledC.x - ledR * 0.12, y: ledC.y + ledR * 0.16), radius: ledR * 0.30, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0.92, blue: 0.70, alpha: 0.95))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: CGPoint(x: ledC.x - ledR * 0.18, y: ledC.y + ledR * 0.28), radius: ledR * 0.10, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9))
    ctx.fillPath()
    ctx.restoreGState()
    // Rim: dark inner line + faint outer metal light.
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: ledC, radius: ledR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.65))
    ctx.setLineWidth(max(1, S * 0.004))
    ctx.strokePath()
    ctx.restoreGState()
    return ctx
}

// MARK: - Document icon (same palette: dark sheet + dot-matrix badge)

func drawDocumentIcon(size: Int) -> CGContext? {
    guard let ctx = makeContext(size: size) else { return nil }
    let S = CGFloat(size)
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
    let sheet = CGRect(x: S * 0.25, y: S * 0.125, width: S * 0.50, height: S * 0.75)
    let sr = S * 0.094
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.01), blur: S * 0.025, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    fillVertical(ctx, rect: sheet, radius: sr, top: panelTop, mid: panelMid, bottom: panelBot)
    ctx.restoreGState()
    fillVertical(ctx, rect: sheet, radius: sr, top: panelTop, mid: panelMid, bottom: panelBot)
    roundRect(ctx, sheet, sr)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.8))
    ctx.setLineWidth(max(1, S * 0.003))
    ctx.strokePath()
    // Folded corner hint (top-right).
    ctx.saveGState()
    let fw = S * 0.13
    let fold = CGMutablePath()
    fold.move(to: CGPoint(x: sheet.maxX - fw, y: sheet.maxY))
    fold.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY))
    fold.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY - fw))
    fold.closeSubpath()
    ctx.addPath(fold)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.fillPath()
    ctx.restoreGState()
    // Dot-matrix badge.
    let badge = CGRect(x: S * 0.328, y: S * 0.512, width: S * 0.344, height: S * 0.20)
    roundRect(ctx, badge, S * 0.028)
    ctx.setFillColor(lcdBG)
    ctx.fillPath()
    roundRect(ctx, badge, S * 0.028)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85))
    ctx.setLineWidth(max(1, S * 0.004))
    ctx.strokePath()
    // Mini note: reuse the bitmap scaled into the badge.
    drawDotMatrixNotes(in: ctx, lcd: badge.insetBy(dx: S * 0.012, dy: S * 0.012))
    // Amber key dot (legible at 16px).
    let dotC = CGPoint(x: S * 0.5, y: S * 0.36)
    fillRadialGold(ctx, center: dotC, radius: S * 0.052)
    ctx.saveGState()
    ctx.beginPath()
    ctx.addArc(center: dotC, radius: S * 0.052, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.65))
    ctx.setLineWidth(max(1, S * 0.006))
    ctx.strokePath()
    ctx.restoreGState()
    // Two staff lines hint (large shapes only for small sizes).
    ctx.saveGState()
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20))
    ctx.fill(CGRect(x: sheet.minX + S * 0.10, y: S * 0.24, width: S * 0.30, height: S * 0.014))
    ctx.fill(CGRect(x: sheet.minX + S * 0.10, y: S * 0.19, width: S * 0.22, height: S * 0.014))
    ctx.restoreGState()
    return ctx
}

// MARK: - Main

let fm = FileManager.default
let rawArgs = Array(CommandLine.arguments.dropFirst())
let documentOnly = rawArgs.contains("--document-only")
let positional = rawArgs.filter { !$0.hasPrefix("--") }
let outRoot: URL = {
    if let first = positional.first { return URL(fileURLWithPath: first, isDirectory: true) }
    // Default: repo Design/AppIcon (script lives in Scripts/).
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    return here.appendingPathComponent("Design/AppIcon", isDirectory: true)
}()
try fm.createDirectory(at: outRoot, withIntermediateDirectories: true)

// iconutil expects <name>.iconset with icon_<s>x<s>.png + @2x variants.
let appSet = outRoot.appendingPathComponent("AppIcon.iconset", isDirectory: true)
let docSet = outRoot.appendingPathComponent("MidiDocument.iconset", isDirectory: true)
if !documentOnly {
    try fm.createDirectory(at: appSet, withIntermediateDirectories: true)
}
try fm.createDirectory(at: docSet, withIntermediateDirectories: true)

let spec: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]
for (px, name) in spec {
    if !documentOnly {
        guard let a = drawAppIcon(size: px) else {
            fputs("render AppIcon failed at \(px)\n", stderr); exit(1)
        }
        try writePNG(a, to: appSet.appendingPathComponent(name))
    }
    guard let d = drawDocumentIcon(size: px) else {
        fputs("render MidiDocument failed at \(px)\n", stderr); exit(1)
    }
    try writePNG(d, to: docSet.appendingPathComponent(name))
}
// 1024 masters (no white bg; transparent preserved).
if !documentOnly {
    guard let a1024 = drawAppIcon(size: 1024) else { exit(1) }
    try writePNG(a1024, to: outRoot.appendingPathComponent("AppIcon-1024.png"))
}
guard let d1024 = drawDocumentIcon(size: 1024) else { exit(1) }
try writePNG(d1024, to: outRoot.appendingPathComponent("MidiDocument-1024.png"))
print(documentOnly ? "document icon masters written to \(outRoot.path)" : "icon masters written to \(outRoot.path)")
