// SPDX-License-Identifier: GPL-3.0-or-later
// U12 v2: canonical icon rasterizer (zero Homebrew deps, CoreGraphics only).
// Composition follows the macOS music-app icon convention (full-bleed
// squircle, one big beamed double-eighth note, nothing else) in this app's
// own palette: brushed metallic-black face + green LED dot matrix. The note
// is a vector shape sampled onto the LED grid, so every size gets whole
// dots (coarser grid at 16/32 px keeps it legible).
// Usage: swift Scripts/generate-icon.swift [--document-only] [outDir]
// Outputs: AppIcon.iconset/*.png, MidiDocument.iconset/*.png,
//          AppIcon-1024.png, MidiDocument-1024.png (all sRGB, transparent).

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Palette (DesignTokens: lcdGreen #C8E64A, lcdBg #141A0E)

func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
}

let metalTop = rgb(0x3A, 0x3E, 0x44)
let metalMid = rgb(0x1C, 0x1F, 0x23)
let metalBot = rgb(0x0A, 0x0B, 0x0D)
let ledOff = rgb(0x1E, 0x25, 0x15)
let ledOffRim = rgb(0x2C, 0x36, 0x1E)
let ledHot = rgb(0xF2, 0xFF, 0xA8)
let ledLit = rgb(0xC8, 0xE6, 0x4A)
let ledEdge = rgb(0x7E, 0x9E, 0x22)
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - Helpers

func makeContext(size: Int) -> CGContext? {
    CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
}

/// Continuous-corner squircle (superellipse n≈5), matching macOS app tiles.
func squirclePath(_ r: CGRect) -> CGPath {
    let p = CGMutablePath()
    let n = 5.0
    let steps = 256
    let a = Double(r.width) / 2, b = Double(r.height) / 2
    let cx = Double(r.midX), cy = Double(r.midY)
    for i in 0...steps {
        let t = Double(i) / Double(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = cy + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

func linear(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], from: CGPoint, to: CGPoint) {
    guard let g = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: locs) else { return }
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func radial(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], center: CGPoint, radius: CGFloat) {
    guard let g = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: locs) else { return }
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}

func writePNG(_ ctx: CGContext, to url: URL) throws {
    guard let img = ctx.makeImage(),
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw NSError(domain: "icon", code: 1) }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "icon", code: 3) }
}

// MARK: - Hand-crafted pixel-perfect LED note bitmaps (top row first)

/// 21x21 beamed double-eighth note (128..1024 px):
/// - Centered horizontally (cols 4..16, 4 unlit cols left & right) and vertically (rows 3..17).
/// - Both stems strictly 2 dots wide (cols 7..8 and 15..16) with equal clear height.
/// - Smooth 3-dot-thick ascending beam with mirrored steps (zero stray spurs or 1-dot notches).
/// - Identical 5x4 tilted-oval noteheads (left rows 14..17, right rows 12..15, 3-dot gap between).
let noteBitmap21: [String] = [
    ".....................",  // 00
    ".....................",  // 01
    ".....................",  // 02
    ".............####....",  // 03
    "...........######....",  // 04
    ".......##########....",  // 05
    ".......######..##....",  // 06
    ".......####....##....",  // 07
    ".......##......##....",  // 08
    ".......##......##....",  // 09
    ".......##......##....",  // 10
    ".......##......##....",  // 11
    ".......##....####....",  // 12
    ".......##...#####....",  // 13
    ".....####...#####....",  // 14
    "....#####...####.....",  // 15
    "....#####............",  // 16
    "....####.............",  // 17
    ".....................",  // 18
    ".....................",  // 19
    ".....................",  // 20
]

/// 15x15 beamed double-eighth note (64 px): symmetric 2-dot margins, 2-dot stems, 4x3 noteheads.
let noteBitmap15: [String] = [
    "...............",  // 00
    "...............",  // 01
    "........#####..",  // 02
    "....#########..",  // 03
    "....#####..##..",  // 04
    "....##.....##..",  // 05
    "....##.....##..",  // 06
    "....##.....##..",  // 07
    "....##....###..",  // 08
    "....##...####..",  // 09
    "...###...###...",  // 10
    "..####.........",  // 11
    "..###..........",  // 12
    "...............",  // 13
    "...............",  // 14
]

/// 11x11 beamed double-eighth note (32 px): 1-dot margins, crisp 1-dot stems, identical 3x3 heads.
let noteBitmap11: [String] = [
    "...........",  // 00
    "......####.",  // 01
    "...#######.",  // 02
    "...####..#.",  // 03
    "...#.....#.",  // 04
    "...#.....#.",  // 05
    "...#....##.",  // 06
    "..##...###.",  // 07
    ".###...##..",  // 08
    ".##........",  // 09
    "...........",  // 10
]

/// 9x9 beamed double-eighth note (16 px): 1-dot margins, bold 2x2 heads for maximum tiny legibility.
let noteBitmap9: [String] = [
    ".........",  // 00
    ".....###.",  // 01
    "..######.",  // 02
    "..#....#.",  // 03
    "..#....#.",  // 04
    "..#...##.",  // 05
    ".##...##.",  // 06
    ".##......",  // 07
    ".........",  // 08
]

/// Hand-tuned dot matrix per pixel size: whole dots stay crisp at every scale.
func noteBitmap(for size: Int) -> [String] {
    switch size {
    case ..<24: return noteBitmap9
    case ..<48: return noteBitmap11
    case ..<100: return noteBitmap15
    default: return noteBitmap21
    }
}

/// Returns true only when the full LED circle (with small margin) sits completely inside `clip`,
/// so corner dots are cleanly omitted instead of being sliced in half by the squircle/rounded frame.
func dotFitsInside(_ center: CGPoint, radius: CGFloat, in clip: CGPath) -> Bool {
    let diag = radius * 0.70710678
    let probes = [
        CGPoint(x: center.x + radius, y: center.y),
        CGPoint(x: center.x - radius, y: center.y),
        CGPoint(x: center.x, y: center.y + radius),
        CGPoint(x: center.x, y: center.y - radius),
        CGPoint(x: center.x + diag, y: center.y + diag),
        CGPoint(x: center.x - diag, y: center.y + diag),
        CGPoint(x: center.x + diag, y: center.y - diag),
        CGPoint(x: center.x - diag, y: center.y - diag),
    ]
    return probes.allSatisfy { clip.contains($0) }
}

func drawLEDField(_ ctx: CGContext, face: CGRect, clip: CGPath, size: Int, bloom: Bool = true) {
    let bitmap = noteBitmap(for: size)
    let n = bitmap.count
    let pitch = face.width / CGFloat(n)
    // Tiny sizes: fatter lit dots and no unlit grid (it reads as noise).
    let tiny = size < 48
    let d = pitch * (tiny ? 0.90 : 0.74)
    let fitRadius = d * 0.5 + max(0.5, pitch * 0.08)
    var lit: [CGPoint] = []
    ctx.saveGState()
    ctx.addPath(clip)
    ctx.clip()
    // Green light spill behind the note (LEDs bleeding into the glass).
    if bloom {
        radial(ctx, [rgb(0xC8, 0xE6, 0x4A, 0.20), rgb(0xC8, 0xE6, 0x4A, 0.06), rgb(0xC8, 0xE6, 0x4A, 0)],
            [0, 0.55, 1], center: CGPoint(x: face.midX, y: face.midY), radius: face.width * 0.62)
    }
    for r in 0..<n {
        // CoreGraphics y runs bottom-up; bitmap[0] is the top row.
        let rowChars = Array(bitmap[n - 1 - r])
        for c in 0..<n {
            let ux = (Double(c) + 0.5) / Double(n)
            let uy = (Double(r) + 0.5) / Double(n)
            let center = CGPoint(x: face.minX + CGFloat(ux) * face.width, y: face.minY + CGFloat(uy) * face.height)
            let isLit = c < rowChars.count && rowChars[c] == "#"
            if isLit {
                lit.append(center)
            } else if !tiny && dotFitsInside(center, radius: fitRadius, in: clip) {
                let dot = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
                ctx.setFillColor(ledOff)
                ctx.fillEllipse(in: dot)
                if size >= 128 {
                    ctx.setStrokeColor(ledOffRim)
                    ctx.setLineWidth(max(0.5, d * 0.06))
                    ctx.strokeEllipse(in: dot.insetBy(dx: d * 0.03, dy: d * 0.03))
                }
            }
        }
    }
    // Lit LEDs: glow pass, then domed body + hot core.
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: d * 0.9, color: rgb(0xC8, 0xE6, 0x4A, 0.85))
    ctx.setFillColor(ledLit)
    for p in lit { ctx.fillEllipse(in: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)) }
    ctx.restoreGState()
    for p in lit {
        let dot = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
        ctx.saveGState()
        ctx.addEllipse(in: dot)
        ctx.clip()
        radial(ctx, [ledHot, ledLit, ledEdge], [0, 0.55, 1],
            center: CGPoint(x: p.x - d * 0.12, y: p.y + d * 0.14), radius: d * 0.62)
        ctx.restoreGState()
    }
    ctx.restoreGState()
}

/// Brushed metallic black: vertical falloff, fine horizontal grain,
/// soft top-left sheen, bevel highlight on the upper rim.
func drawMetal(_ ctx: CGContext, rect: CGRect, path: CGPath, size: Int) {
    let S = rect.width
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    linear(ctx, [metalTop, metalMid, metalBot], [0, 0.48, 1],
        from: CGPoint(x: rect.midX, y: rect.maxY), to: CGPoint(x: rect.midX, y: rect.minY))
    if size >= 64 {
        // Deterministic brushed grain (no RNG: reproducible output).
        let lines = Int(S / 2)
        for i in 0..<lines {
            let y = rect.minY + CGFloat(i) * S / CGFloat(lines)
            let k = sin(Double(i) * 12.9898) * 43758.5453
            let f = k - floor(k)
            let a = 0.018 + 0.03 * f
            ctx.setFillColor(i % 2 == 0 ? CGColor(gray: 1, alpha: a) : CGColor(gray: 0, alpha: a * 1.4))
            ctx.fill(CGRect(x: rect.minX, y: y, width: rect.width, height: max(0.5, S / CGFloat(lines) * 0.5)))
        }
    }
    // Sheen: diagonal light from the top-left.
    radial(ctx, [CGColor(gray: 1, alpha: 0.13), CGColor(gray: 1, alpha: 0)], [0, 1],
        center: CGPoint(x: rect.minX + S * 0.25, y: rect.maxY - S * 0.12), radius: S * 0.75)
    ctx.restoreGState()
    // Bevel: bright upper rim fading out, dark lower rim.
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(max(1, S * 0.012))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    linear(ctx, [CGColor(gray: 1, alpha: 0.38), CGColor(gray: 1, alpha: 0.04), CGColor(gray: 0, alpha: 0.6)],
        [0, 0.45, 1], from: CGPoint(x: rect.midX, y: rect.maxY), to: CGPoint(x: rect.midX, y: rect.minY))
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.85))
    ctx.setLineWidth(max(0.5, S * 0.002))
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - App icon

func drawAppIcon(size: Int) -> CGContext? {
    guard let ctx = makeContext(size: size) else { return nil }
    let S = CGFloat(size)
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
    // macOS icon grid: 824/1024 tile, centered, room for the drop shadow.
    let m = S * 100 / 1024
    let tile = CGRect(x: m, y: m + S * 0.006, width: S - 2 * m, height: S - 2 * m)
    let path = squirclePath(tile)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.012), blur: S * 0.03, color: CGColor(gray: 0, alpha: 0.45))
    ctx.addPath(path)
    ctx.setFillColor(metalMid)
    ctx.fillPath()
    ctx.restoreGState()
    drawMetal(ctx, rect: tile, path: path, size: size)
    let face = tile.insetBy(dx: tile.width * 0.075, dy: tile.height * 0.075)
    let faceClip = squirclePath(tile.insetBy(dx: tile.width * 0.055, dy: tile.height * 0.055))
    drawLEDField(ctx, face: face, clip: faceClip, size: size)
    // Faint glass reflection across the upper half.
    if size >= 64 {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let gloss = CGMutablePath()
        gloss.move(to: CGPoint(x: tile.minX, y: tile.maxY))
        gloss.addLine(to: CGPoint(x: tile.maxX, y: tile.maxY))
        gloss.addLine(to: CGPoint(x: tile.maxX, y: tile.midY + tile.height * 0.18))
        gloss.addQuadCurve(to: CGPoint(x: tile.minX, y: tile.midY + tile.height * 0.02),
            control: CGPoint(x: tile.midX, y: tile.midY + tile.height * 0.02))
        gloss.closeSubpath()
        ctx.addPath(gloss)
        ctx.clip()
        linear(ctx, [CGColor(gray: 1, alpha: 0.07), CGColor(gray: 1, alpha: 0.0)], [0, 1],
            from: CGPoint(x: tile.midX, y: tile.maxY), to: CGPoint(x: tile.midX, y: tile.midY))
        ctx.restoreGState()
    }
    return ctx
}

// MARK: - Document icon (dark sheet + LED note badge, same palette)

func drawDocumentIcon(size: Int) -> CGContext? {
    guard let ctx = makeContext(size: size) else { return nil }
    let S = CGFloat(size)
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
    let sheet = CGRect(x: S * 0.20, y: S * 0.08, width: S * 0.60, height: S * 0.84)
    let fw = S * 0.15
    let body = CGMutablePath()
    let r = S * 0.04
    body.move(to: CGPoint(x: sheet.minX + r, y: sheet.minY))
    body.addLine(to: CGPoint(x: sheet.maxX - r, y: sheet.minY))
    body.addQuadCurve(to: CGPoint(x: sheet.maxX, y: sheet.minY + r), control: CGPoint(x: sheet.maxX, y: sheet.minY))
    body.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY - fw))
    body.addLine(to: CGPoint(x: sheet.maxX - fw, y: sheet.maxY))
    body.addLine(to: CGPoint(x: sheet.minX + r, y: sheet.maxY))
    body.addQuadCurve(to: CGPoint(x: sheet.minX, y: sheet.maxY - r), control: CGPoint(x: sheet.minX, y: sheet.maxY))
    body.addLine(to: CGPoint(x: sheet.minX, y: sheet.minY + r))
    body.addQuadCurve(to: CGPoint(x: sheet.minX + r, y: sheet.minY), control: CGPoint(x: sheet.minX, y: sheet.minY))
    body.closeSubpath()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.01), blur: S * 0.025, color: CGColor(gray: 0, alpha: 0.4))
    ctx.addPath(body)
    ctx.setFillColor(metalMid)
    ctx.fillPath()
    ctx.restoreGState()
    drawMetal(ctx, rect: sheet, path: body, size: size)
    // Folded corner.
    let fold = CGMutablePath()
    fold.move(to: CGPoint(x: sheet.maxX - fw, y: sheet.maxY))
    fold.addLine(to: CGPoint(x: sheet.maxX - fw, y: sheet.maxY - fw))
    fold.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY - fw))
    fold.closeSubpath()
    ctx.addPath(fold)
    ctx.setFillColor(metalTop)
    ctx.fillPath()
    // LED note badge (square, centered in the upper part of the sheet).
    let side = sheet.width * 0.78
    let badge = CGRect(x: sheet.midX - side / 2, y: sheet.minY + sheet.height * 0.30, width: side, height: side)
    let badgePath = CGPath(roundedRect: badge, cornerWidth: side * 0.14, cornerHeight: side * 0.14, transform: nil)
    ctx.addPath(badgePath)
    ctx.setFillColor(rgb(0x0C, 0x0F, 0x09))
    ctx.fillPath()
    drawLEDField(ctx, face: badge.insetBy(dx: side * 0.06, dy: side * 0.06), clip: badgePath,
        size: max(16, Int(CGFloat(size) * 0.62)))
    // "MIDI" hint lines under the badge (large sizes only).
    if size >= 64 {
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.18))
        ctx.fill(CGRect(x: sheet.minX + sheet.width * 0.16, y: sheet.minY + sheet.height * 0.18, width: sheet.width * 0.68, height: S * 0.014))
        ctx.fill(CGRect(x: sheet.minX + sheet.width * 0.16, y: sheet.minY + sheet.height * 0.11, width: sheet.width * 0.46, height: S * 0.014))
    }
    return ctx
}

// MARK: - Main

let fm = FileManager.default
let rawArgs = Array(CommandLine.arguments.dropFirst())
let documentOnly = rawArgs.contains("--document-only")
let positional = rawArgs.filter { !$0.hasPrefix("--") }
let outRoot: URL = {
    if let first = positional.first { return URL(fileURLWithPath: first, isDirectory: true) }
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    return here.appendingPathComponent("Design/AppIcon", isDirectory: true)
}()
try fm.createDirectory(at: outRoot, withIntermediateDirectories: true)

let appSet = outRoot.appendingPathComponent("AppIcon.iconset", isDirectory: true)
let docSet = outRoot.appendingPathComponent("MidiDocument.iconset", isDirectory: true)
if !documentOnly { try fm.createDirectory(at: appSet, withIntermediateDirectories: true) }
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
        guard let a = drawAppIcon(size: px) else { fputs("render AppIcon failed at \(px)\n", stderr); exit(1) }
        try writePNG(a, to: appSet.appendingPathComponent(name))
    }
    guard let d = drawDocumentIcon(size: px) else { fputs("render MidiDocument failed at \(px)\n", stderr); exit(1) }
    try writePNG(d, to: docSet.appendingPathComponent(name))
}
if !documentOnly {
    guard let a1024 = drawAppIcon(size: 1024) else { exit(1) }
    try writePNG(a1024, to: outRoot.appendingPathComponent("AppIcon-1024.png"))
}
guard let d1024 = drawDocumentIcon(size: 1024) else { exit(1) }
try writePNG(d1024, to: outRoot.appendingPathComponent("MidiDocument-1024.png"))
print(documentOnly ? "document icon masters written to \(outRoot.path)" : "icon masters written to \(outRoot.path)")
