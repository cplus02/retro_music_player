// SPDX-License-Identifier: GPL-3.0-or-later
// Pure CoreGraphics / CoreText renderer for the MP4 export card. The export
// sheet's live preview and the exporter's per-frame drawing run the very same
// code (what you see is what you get). Nothing here touches SwiftUI/AppKit
// state, so it is safe on any thread.
//
// Per song the heavy, unchanging part (background picture, dim, gradient,
// badges, title, subtitle, footer, empty spectrum cells, progress track) is
// composed ONCE into `staticLayer`; each frame only paints the lit spectrum
// cells + peak caps, the progress fill and the time text.

import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// 16 bands × 12 rows level snapshot for one video frame.
public struct VideoSpectrumLevels: Equatable, Sendable {
    public static let bands = 16
    public static let rows = 12
    /// 0...12 lit cells per band.
    public var cells: [Int]
    /// 0...12 peak-cap row per band (0 = none).
    public var peaks: [Int]

    public init(cells: [Int], peaks: [Int]) {
        self.cells = (0..<Self.bands).map {
            $0 < cells.count ? min(Self.rows, max(0, cells[$0])) : 0
        }
        self.peaks = (0..<Self.bands).map {
            $0 < peaks.count ? min(Self.rows, max(0, peaks[$0])) : 0
        }
    }

    public static let silent = VideoSpectrumLevels(cells: [], peaks: [])

    /// Maps the live analyzer's 0...16 cells onto 12 rows.
    public init(analyzerCells: [Int], analyzerPeaks: [Int]) {
        func map(_ v: Int) -> Int { (min(16, max(0, v)) * Self.rows + 8) / 16 }
        self.init(cells: analyzerCells.map(map), peaks: analyzerPeaks.map(map))
    }

    /// Deterministic example shape for previews.
    public static func sample() -> VideoSpectrumLevels {
        let cells = (0..<bands).map { band -> Int in
            let x = Double(band) / Double(bands - 1)
            let v = 0.55 + 0.35 * sin(x * 6.2) - 0.25 * x + 0.12 * sin(x * 17)
            return Int((v * Double(rows)).rounded())
        }
        return VideoSpectrumLevels(cells: cells, peaks: cells.map { $0 + 1 })
    }
}

public final class VideoFrameRenderer: @unchecked Sendable {
    public let size: CGSize
    public let settings: VideoExportSettings
    public let info: VideoSongInfo
    /// The background picture was requested but could not be decoded.
    public private(set) var backgroundFailed = false

    private let scale: CGFloat
    private let accent: Int
    private var staticLayer: CGImage!

    // MARK: Init

    /// `background` lets callers pass an already decoded picture (the
    /// exporter decodes once per batch); nil decodes `settings.backgroundImageURL`.
    public init(
        settings: VideoExportSettings, info: VideoSongInfo, size: CGSize,
        background: CGImage? = nil
    ) {
        self.settings = settings.normalized()
        self.info = info
        self.size = size
        self.scale = size.height / 1080
        self.accent = settings.accentTheme.hex
        var picture = background
        if picture == nil, let url = settings.backgroundImageURL {
            picture = Self.loadBackground(
                url: url, maxPixel: Int(max(size.width, size.height) * 1.5))
            if picture == nil { backgroundFailed = true }
        }
        staticLayer = composeStaticLayer(picture: picture)
    }

    // MARK: Pure helpers (unit-tested)

    /// Rect that places an image of `imageSize` in `container` (fill = cover,
    /// fit = contain), centred.
    public static func aspectRect(imageSize: CGSize, in container: CGSize, fill: Bool) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let sx = container.width / imageSize.width
        let sy = container.height / imageSize.height
        let factor = fill ? max(sx, sy) : min(sx, sy)
        let w = imageSize.width * factor
        let h = imageSize.height * factor
        return CGRect(
            x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    /// "01:12 / 03:45" (h:mm:ss once the song reaches an hour).
    public static func timeText(position: Double, duration: Double) -> String {
        let hours = duration >= 3600
        let positionText = DesignTokens.Copy.clockText(position, hours: hours)
        let durationText = DesignTokens.Copy.clockText(duration, hours: hours)
        return "\(positionText) / \(durationText)"
    }

    /// Decodes a picture (PNG/JPG/HEIC/WebP/TIFF…) no larger than `maxPixel`
    /// on its long side, EXIF-rotated.
    public static func loadBackground(url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixel),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Example frame for the export sheet (sample spectrum, 35 % progress).
    public static func renderPreviewImage(
        settings: VideoExportSettings, metadata: VideoSongInfo, size: CGSize,
        background: CGImage? = nil
    ) -> CGImage? {
        var info = metadata
        if info.durationSeconds <= 0 { info.durationSeconds = 225 }
        if info.title.isEmpty { info.title = L10n.tr("ui.caeac8b0e5") }
        let renderer = VideoFrameRenderer(
            settings: settings, info: info, size: size, background: background)
        guard let ctx = makeContext(width: Int(size.width), height: Int(size.height)) else {
            return nil
        }
        renderer.draw(
            into: ctx, spectrum: .sample(), position: info.durationSeconds * 0.35)
        return ctx.makeImage()
    }

    // MARK: Per-frame drawing

    /// Draws one complete frame into a bottom-left-origin RGBA/BGRA context
    /// (an offscreen bitmap or a locked `CVPixelBuffer`).
    public func draw(into ctx: CGContext, spectrum: VideoSpectrumLevels, position: Double) {
        let rect = CGRect(origin: .zero, size: size)
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(staticLayer, in: rect)
        // Top-down coordinates from here on.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        if settings.showSpectrum { drawLitSpectrum(ctx, spectrum) }
        if settings.showProgressBar { drawProgress(ctx, position: position) }
        ctx.restoreGState()
    }

    // MARK: Layout (1080p design units × `scale`)

    private var margin: CGFloat { 96 * scale }
    private var contentWidth: CGFloat { size.width - 2 * margin }

    private struct SpectrumGeometry {
        var originX: CGFloat, originY: CGFloat
        var barWidth: CGFloat, barGap: CGFloat
        var cellHeight: CGFloat, cellGap: CGFloat
    }

    private var spectrumGeometry: SpectrumGeometry {
        SpectrumGeometry(
            originX: margin, originY: 486 * scale,
            barWidth: 44 * scale, barGap: 12 * scale,
            cellHeight: 20 * scale, cellGap: 6 * scale)
    }

    private var progressRect: CGRect {
        CGRect(x: margin, y: 900 * scale, width: contentWidth, height: 8 * scale)
    }

    // MARK: Static layer

    private func composeStaticLayer(picture: CGImage?) -> CGImage? {
        guard let ctx = Self.makeContext(width: Int(size.width), height: Int(size.height)) else {
            return nil
        }
        ctx.interpolationQuality = .high
        let full = CGRect(origin: .zero, size: size)
        // Work top-down.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        drawBackground(ctx, picture: picture, full: full)

        // Soft bottom gradient so the time text stays legible. Only drawn
        // with the progress bar: without it nothing needs the darkening,
        // even when the spectrum is on. (The full-frame dim above and any
        // background's own gradient are unaffected.)
        if settings.showProgressBar {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let colors = [Self.cg(0x000000, 0), Self.cg(0x000000, 0.58)] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    gradient, start: CGPoint(x: 0, y: size.height * 0.42),
                    end: CGPoint(x: 0, y: size.height), options: [.drawsAfterEndLocation])
            }
        }

        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        drawHeader(ctx)
        drawTitleBlock(ctx)
        if settings.showSpectrum { drawEmptySpectrum(ctx) }
        if settings.showProgressBar {
            ctx.setFillColor(Self.cg(0xFFFFFF, 0.18))
            let track = progressRect
            ctx.addPath(
                CGPath(
                    roundedRect: track, cornerWidth: track.height / 2,
                    cornerHeight: track.height / 2, transform: nil))
            ctx.fillPath()
        }
        if !settings.customFooter.trimmed.isEmpty {
            let font = Self.font(size: 28 * scale, weight: .regular)
            drawText(
                ctx, settings.customFooter.trimmed, font: font, color: Self.cg(0xFFFFFF, 0.62),
                x: margin, baseline: 1000 * scale, maxWidth: contentWidth)
        }
        return ctx.makeImage()
    }

    private func drawBackground(_ ctx: CGContext, picture: CGImage?, full: CGRect) {
        if let picture {
            let imageSize = CGSize(width: picture.width, height: picture.height)
            if settings.backgroundScaleMode == .fit {
                drawBlurredFill(ctx, picture: picture, full: full)
                ctx.setFillColor(Self.cg(0x000000, 0.35))
                ctx.fill(full)
                let rect = Self.aspectRect(imageSize: imageSize, in: size, fill: false)
                Self.drawUpright(ctx, picture, in: rect)
            } else {
                let rect = Self.aspectRect(imageSize: imageSize, in: size, fill: true)
                Self.drawUpright(ctx, picture, in: rect)
            }
            ctx.setFillColor(Self.cg(0x000000, settings.clampedDim))
            ctx.fill(full)
            return
        }
        // Default: deep retro LCD ground with faint scan lines.
        let top: Int
        let bottom: Int
        switch settings.accentTheme {
        case .lcdGreen: (top, bottom) = (0x1E2713, 0x0A0D07)
        case .lcdAmber: (top, bottom) = (0x2A1E0D, 0x0D0904)
        case .cleanWhite: (top, bottom) = (0x262A30, 0x0D0F13)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        if let gradient = CGGradient(
            colorsSpace: space, colors: [Self.cg(top), Self.cg(bottom)] as CFArray,
            locations: [0, 1])
        {
            ctx.drawLinearGradient(
                gradient, start: .zero, end: CGPoint(x: size.width * 0.25, y: size.height),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.setFillColor(Self.cg(0xFFFFFF, 0.022))
        let step = max(3, 4 * scale)
        var y: CGFloat = 0
        while y < size.height {
            ctx.fill(CGRect(x: 0, y: y, width: size.width, height: max(1, scale)))
            y += step
        }
    }

    /// Cheap blur: shrink to a tiny bitmap, scale back up with smoothing.
    private func drawBlurredFill(_ ctx: CGContext, picture: CGImage, full: CGRect) {
        let tiny = CGSize(width: max(16, size.width / 28), height: max(9, size.height / 28))
        guard let small = Self.makeContext(width: Int(tiny.width), height: Int(tiny.height)) else {
            return
        }
        small.interpolationQuality = .medium
        let rect = Self.aspectRect(
            imageSize: CGSize(width: picture.width, height: picture.height), in: tiny, fill: true)
        small.draw(picture, in: rect)
        if let blurred = small.makeImage() {
            ctx.interpolationQuality = .high
            Self.drawUpright(ctx, blurred, in: full)
        }
    }

    /// Draws `image` upright inside the (flipped, top-down) context.
    private static func drawUpright(_ ctx: CGContext, _ image: CGImage, in rect: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
    }

    private func drawHeader(_ ctx: CGContext) {
        var x = margin
        let baseline = 128 * scale
        if settings.showStandardBadge, let badge = info.standardBadge, !badge.isEmpty {
            let font = Self.mono(size: 30 * scale, bold: true)
            let line = Self.line(badge, font: font, color: Self.cg(0x10140A))
            let width = CTLineGetTypographicBoundsWidth(line)
            let pillH = 48 * scale
            let pillW = width + 40 * scale
            let pill = CGRect(x: x, y: baseline - pillH + 12 * scale, width: pillW, height: pillH)
            ctx.setFillColor(Self.cg(accent))
            ctx.addPath(
                CGPath(
                    roundedRect: pill, cornerWidth: pillH / 2, cornerHeight: pillH / 2,
                    transform: nil))
            ctx.fillPath()
            ctx.textPosition = CGPoint(x: pill.minX + 20 * scale, y: baseline)
            CTLineDraw(line, ctx)
            x = pill.maxX + 20 * scale
        }
        if settings.showSynthSource, let source = info.synthSource, !source.isEmpty {
            let font = Self.font(size: 30 * scale, weight: .medium)
            drawText(
                ctx, source, font: font, color: Self.cg(0xFFFFFF, 0.84),
                x: x, baseline: baseline, maxWidth: size.width - margin - x)
        }
    }

    private func drawTitleBlock(_ ctx: CGContext) {
        guard settings.showTitle else { return }
        let title = settings.resolvedTitle(songTitle: info.title)
        let titleFont = Self.font(size: 88 * scale, weight: .bold)
        let used = drawText(
            ctx, title, font: titleFont, color: Self.cg(0xFFFFFF, 0.98),
            x: margin, baseline: 330 * scale, maxWidth: contentWidth, shrinkTo: 0.55)
        _ = used
        let subtitle = settings.customSubtitle.trimmed
        if !subtitle.isEmpty {
            let font = Self.font(size: 40 * scale, weight: .regular)
            drawText(
                ctx, subtitle, font: font, color: Self.cg(0xFFFFFF, 0.78),
                x: margin, baseline: 404 * scale, maxWidth: contentWidth)
        }
    }

    // MARK: Spectrum + progress

    private func cellRect(_ g: SpectrumGeometry, band: Int, row: Int) -> CGRect {
        // Row 0 is the bottom cell.
        let bottom =
            g.originY + CGFloat(VideoSpectrumLevels.rows) * (g.cellHeight + g.cellGap) - g.cellGap
        let y = bottom - CGFloat(row + 1) * g.cellHeight - CGFloat(row) * g.cellGap
        return CGRect(
            x: g.originX + CGFloat(band) * (g.barWidth + g.barGap), y: y,
            width: g.barWidth, height: g.cellHeight)
    }

    private func fillCell(_ ctx: CGContext, _ rect: CGRect) {
        ctx.addPath(
            CGPath(
                roundedRect: rect, cornerWidth: 3 * scale, cornerHeight: 3 * scale, transform: nil))
        ctx.fillPath()
    }

    private func drawEmptySpectrum(_ ctx: CGContext) {
        let g = spectrumGeometry
        ctx.setFillColor(Self.cg(accent, 0.075))
        for band in 0..<VideoSpectrumLevels.bands {
            for row in 0..<VideoSpectrumLevels.rows {
                fillCell(ctx, cellRect(g, band: band, row: row))
            }
        }
    }

    private func drawLitSpectrum(_ ctx: CGContext, _ levels: VideoSpectrumLevels) {
        let g = spectrumGeometry
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 16 * scale, color: Self.cg(accent, 0.65))
        ctx.setFillColor(Self.cg(accent, 0.94))
        for band in 0..<VideoSpectrumLevels.bands {
            let lit = levels.cells[band]
            for row in 0..<lit { fillCell(ctx, cellRect(g, band: band, row: row)) }
        }
        ctx.restoreGState()
        // Peak caps: a brighter single cell above the bar.
        ctx.setFillColor(Self.cg(0xFFFFFF, 0.92))
        for band in 0..<VideoSpectrumLevels.bands {
            let peak = levels.peaks[band]
            if peak > 0, peak > levels.cells[band] {
                var rect = cellRect(g, band: band, row: peak - 1)
                rect.size.height = max(3, 6 * scale)
                rect.origin.y += (g.cellHeight - rect.height) / 2
                fillCell(ctx, rect)
            }
        }
    }

    private func drawProgress(_ ctx: CGContext, position: Double) {
        let duration = info.durationSeconds
        let fraction = duration > 0 ? min(1, max(0, position / duration)) : 0
        var fill = progressRect
        fill.size.width = max(fill.height, fill.width * CGFloat(fraction))
        if fraction > 0 {
            ctx.setFillColor(Self.cg(accent))
            ctx.addPath(
                CGPath(
                    roundedRect: fill, cornerWidth: fill.height / 2, cornerHeight: fill.height / 2,
                    transform: nil))
            ctx.fillPath()
        }
        let text = Self.timeText(position: position, duration: duration)
        let font = Self.mono(size: 30 * scale, bold: false)
        let line = Self.line(text, font: font, color: Self.cg(0xFFFFFF, 0.86))
        let width = CTLineGetTypographicBoundsWidth(line)
        ctx.textPosition = CGPoint(x: size.width - margin - width, y: 880 * scale)
        CTLineDraw(line, ctx)
    }

    // MARK: Text

    @discardableResult
    private func drawText(
        _ ctx: CGContext, _ text: String, font: CTFont, color: CGColor,
        x: CGFloat, baseline: CGFloat, maxWidth: CGFloat, shrinkTo: CGFloat = 1
    ) -> CGFloat {
        var currentFont = font
        var line = Self.line(text, font: currentFont, color: color)
        let basePoints = CTFontGetSize(font)
        var width = CTLineGetTypographicBoundsWidth(line)
        while width > maxWidth, CTFontGetSize(currentFont) > basePoints * shrinkTo {
            currentFont = CTFontCreateCopyWithAttributes(
                currentFont, CTFontGetSize(currentFont) * 0.94, nil, nil)
            line = Self.line(text, font: currentFont, color: color)
            width = CTLineGetTypographicBoundsWidth(line)
        }
        if width > maxWidth {
            let token = Self.line("…", font: currentFont, color: color)
            if let truncated = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, token) {
                line = truncated
                width = CTLineGetTypographicBoundsWidth(line)
            }
        }
        ctx.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, ctx)
        return width
    }

    private static func line(_ text: String, font: CTFont, color: CGColor) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes))
    }

    /// System UI font (CoreText cascades to a CJK face for 中文 automatically).
    private static func font(size: CGFloat, weight: FontWeight) -> CTFont {
        let base =
            CTFontCreateUIFontForLanguage(weight == .bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        if weight == .medium {
            return CTFontCreateCopyWithSymbolicTraits(base, size, nil, [], []) ?? base
        }
        return base
    }

    private static func mono(size: CGFloat, bold: Bool) -> CTFont {
        CTFontCreateWithName((bold ? "Menlo-Bold" : "Menlo-Regular") as CFString, size, nil)
    }

    private enum FontWeight { case regular, medium, bold }

    // MARK: Context / colour

    /// Bottom-left-origin premultiplied BGRA bitmap context (same layout as
    /// a `kCVPixelFormatType_32BGRA` pixel buffer).
    public static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    static func cg(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

private func CTLineGetTypographicBoundsWidth(_ line: CTLine) -> CGFloat {
    CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
