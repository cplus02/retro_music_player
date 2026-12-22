// SPDX-License-Identifier: GPL-3.0-or-later
// Retro segmented-LCD spectrum: 16 bands x 12 stacked cells, peak-hold caps
// and a small frequency ruler. Only the lamp Canvas subscribes to the
// SpectrumAnalyzer (like DotMatrixView) so 60 fps frames never redraw
// NowPlayingStage or PlayerViewModel. Decorative for VoiceOver.

import SwiftUI

public struct RetroSpectrumView: View {
    private let analyzer: SpectrumAnalyzer
    private let tint: Color

    static let bands = SpectrumDSP.bandCount
    static let segments = 12
    static let maxBarWidth: CGFloat = 20
    static let barGap: CGFloat = 3
    static let cellGap: CGFloat = 2
    static let rulerHeight: CGFloat = 12
    /// Ruler labels at their real log-band edge positions (0...16).
    static let ruler: [(label: String, hz: Double)] = [
        ("40", 40), ("125", 125), ("400", 400), ("1k", 1_000), ("3k", 3_000), ("12k", 12_000),
    ]

    public init(analyzer: SpectrumAnalyzer, tint: Color) {
        self.analyzer = analyzer
        self.tint = tint
    }

    /// 0...16 analyzer cells → 0...12 lamp count.
    static func lamps(forCells cells: Int) -> Int {
        let clamped = min(max(cells, 0), SpectrumDSP.cellsPerBand)
        return Int(
            (Double(clamped) * Double(segments) / Double(SpectrumDSP.cellsPerBand)).rounded())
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
            let bars = Self.bands
            let barsHeight = max(0, size.height - Self.rulerHeight)
            guard size.width > 0, barsHeight > 0 else { return }
            let layout = Self.layout(width: size.width)
            let barWidth = layout.barWidth
            let originX = layout.originX
            let segs = Self.segments
            let cellHeight = max(
                1, (barsHeight - Self.cellGap * CGFloat(segs - 1)) / CGFloat(segs))
            let unlit = GraphicsContext.Shading.color(tint.opacity(0.09))
            let litShade = GraphicsContext.Shading.color(tint.opacity(0.90))
            let topShade = GraphicsContext.Shading.color(tint)
            let sheen = GraphicsContext.Shading.color(Color.white.opacity(0.22))
            let capShade = GraphicsContext.Shading.color(tint.opacity(0.88))
            for band in 0..<bars {
                let x = originX + CGFloat(band) * (barWidth + Self.barGap)
                let level = Self.lamps(forCells: band < frame.cells.count ? frame.cells[band] : 0)
                let peak = Self.lamps(forCells: band < frame.peaks.count ? frame.peaks[band] : 0)
                for seg in 0..<segs {
                    // seg 0 = bottom lamp.
                    let y = barsHeight - CGFloat(seg + 1) * cellHeight - CGFloat(seg) * Self.cellGap
                    let rect = CGRect(x: x, y: y, width: barWidth, height: cellHeight)
                    let shape = Path(roundedRect: rect, cornerRadius: 1)
                    context.fill(shape, with: unlit)
                    if seg < level {
                        let isTop = seg >= segs - 3
                        context.fill(shape, with: isTop ? topShade : litShade)
                        if isTop { context.fill(shape, with: sheen) }
                    } else if peak > level, seg == peak - 1 {
                        context.fill(shape, with: capShade)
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
