// SPDX-License-Identifier: GPL-3.0-or-later
// Dot-matrix LCD spectrum: 16 log bands, peak-hold dots and a frequency
// ruler. Only the dot Canvas subscribes to the
// SpectrumAnalyzer (like DotMatrixView) so 60 fps frames never redraw
// NowPlayingStage or PlayerViewModel. Decorative for VoiceOver.

import SwiftUI

public struct RetroSpectrumView: View {
    private let analyzer: SpectrumAnalyzer
    private let tint: Color

    static let bands = SpectrumDSP.bandCount
    static let levels = SpectrumDSP.cellsPerBand
    @Environment(\.displayScale) private var displayScale
    static let maxBarWidth: CGFloat = 20
    static let barGap: CGFloat = 3
    static let rulerHeight: CGFloat = 12
    /// Ruler labels at their real log-band edge positions (0...16).
    static let ruler: [(label: String, hz: Double)] = [
        ("40", 40), ("125", 125), ("400", 400), ("1k", 1_000), ("3k", 3_000), ("12k", 12_000),
    ]

    public init(analyzer: SpectrumAnalyzer, tint: Color) {
        self.analyzer = analyzer
        self.tint = tint
    }

    /// Reuse one level's worth of square dots for all bands. Match the LCD
    /// text's physical pitch, leaving one device pixel between neighbours.
    @MainActor struct DotGrid {
        let dots: Path
        let peakRow: Path
        let levelHeight: CGFloat
        private let scale, firstX, strideX, top: CGFloat

        init?(size: CGSize, scale: CGFloat) {
            let height = size.height - rulerHeight
            guard scale > 0, size.width > 0, height > 0 else { return nil }
            let layout = RetroSpectrumView.layout(width: size.width)
            let pitch = max(2, Int((1.5 * scale).rounded()))
            let columns = (Int(layout.barWidth * scale) + 1) / pitch
            let rows = (Int(height * scale) + 1) / pitch / levels
            guard columns > 0, rows > 0 else { return nil }
            self.scale = scale
            levelHeight = CGFloat(rows * pitch) / scale
            strideX = layout.barWidth + barGap
            firstX = layout.originX + (layout.barWidth - CGFloat(columns * pitch - 1) / scale) / 2
            top = ((height * scale - CGFloat(rows * pitch * levels - 1)) / 2).rounded() / scale

            let side = CGFloat(pitch - 1) / scale
            var line = Path()
            for x in 0..<columns {
                line.addRect(CGRect(x: CGFloat(x * pitch) / scale, y: 0, width: side, height: side))
            }
            peakRow = line
            var block = Path()
            for y in 0..<rows {
                block.addPath(line, transform: .init(translationX: 0, y: CGFloat(y * pitch) / scale))
            }
            dots = block
        }

        /// Both indices are zero-based; level zero sits just above the ruler.
        func origin(band: Int, level: Int) -> CGPoint {
            CGPoint(x: ((firstX + CGFloat(band) * strideX) * scale).rounded() / scale,
                    y: top + CGFloat(levels - 1 - level) * levelHeight)
        }
    }

    /// Band-edge position (0...16) of a frequency on the analyzer's log scale.
    static func bandPosition(hz: Double) -> Double {
        let span = log(SpectrumDSP.highFreq / SpectrumDSP.lowFreq)
        return log(hz / SpectrumDSP.lowFreq) / span * Double(bands)
    }

    static func layout(width: CGFloat) -> (barWidth: CGFloat, originX: CGFloat) {
        let slot = (width + barGap) / CGFloat(bands)
        let barWidth = min(max(1, slot - barGap), maxBarWidth)
        let totalWidth = barWidth * CGFloat(bands) + barGap * CGFloat(bands - 1)
        return (barWidth, (width - totalWidth) / 2)
    }

    public var body: some View {
        Canvas { context, size in
            let frame = analyzer.frame
            guard let grid = DotGrid(size: size, scale: displayScale) else { return }
            let unlit = GraphicsContext.Shading.color(tint.opacity(0.09))
            let lit = GraphicsContext.Shading.color(tint.opacity(0.90))
            let top = GraphicsContext.Shading.color(tint)
            let sheen = GraphicsContext.Shading.color(Color.white.opacity(0.22))
            let held = GraphicsContext.Shading.color(tint.opacity(0.88))
            let style = FillStyle(antialiased: false)
            for band in 0..<Self.bands {
                let level = frame.cells.indices.contains(band) ? frame.cells[band] : 0
                let peak = frame.peaks.indices.contains(band) ? frame.peaks[band] : 0
                for row in 0..<Self.levels {
                    let origin = grid.origin(band: band, level: row)
                    var cell = context
                    cell.translateBy(x: origin.x, y: origin.y)
                    if row < level {
                        let high = row >= Self.levels * 3 / 4
                        cell.fill(grid.dots, with: high ? top : lit, style: style)
                        if high { cell.fill(grid.dots, with: sheen, style: style) }
                    } else {
                        cell.fill(grid.dots, with: unlit, style: style)
                        if peak == row + 1 { cell.fill(grid.peakRow, with: held, style: style) }
                    }
                }
            }
        }
        .overlay {
            // No frame dependency: only layout, tint and environment affect the ruler.
            Canvas { context, size in
                let barsHeight = size.height - Self.rulerHeight
                guard size.width > 0, barsHeight > 0 else { return }
                let layout = Self.layout(width: size.width)
                for mark in Self.ruler {
                    let pos = Self.bandPosition(hz: mark.hz)
                    let edgeX = layout.originX + CGFloat(pos) * (layout.barWidth + Self.barGap) - Self.barGap / 2
                    let text = Text(mark.label)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(tint.opacity(0.55))
                    let resolved = context.resolve(text)
                    let w = resolved.measure(in: size).width
                    let cx = min(max(edgeX, w / 2), size.width - w / 2)
                    context.draw(
                        resolved, at: CGPoint(x: cx, y: barsHeight + Self.rulerHeight / 2 + 1),
                        anchor: .center)
                }
            }
            .allowsHitTesting(false)
        }
        .accessibilityHidden(true)
    }
}
