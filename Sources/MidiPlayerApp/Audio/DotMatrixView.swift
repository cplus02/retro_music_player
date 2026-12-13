// SPDX-License-Identifier: GPL-3.0-or-later
// U05: fixed 16x16 dot-matrix view — one Canvas, subscribes DIRECTLY to its
// SpectrumAnalyzer (never through PlayerViewModel, so 60 fps frames don't
// redraw the window). Decorative for VoiceOver.

import MidiCompat
import SwiftUI

public struct DotMatrixView: View {
    private let analyzer: SpectrumAnalyzer
    private let tint: Color

    public init(analyzer: SpectrumAnalyzer, tint: Color) {
        self.analyzer = analyzer
        self.tint = tint
    }

    public var body: some View {
        Canvas { context, size in
            let frame = analyzer.frame
            if let hardware = frame.hardware {
                drawHardware(hardware, in: &context, size: size)
            } else {
                drawSpectrum(cells: frame.cells, peaks: frame.peaks, in: &context, size: size)
            }
        }
        .accessibilityHidden(true)
    }

    private func cellRect(col: Int, row: Int, size: CGSize) -> CGRect {
        let cells = CGFloat(DesignTokens.dotCellsPerSide)
        let cellW = size.width / cells
        let cellH = size.height / cells
        return CGRect(
            x: CGFloat(col) * cellW + cellW * DesignTokens.dotInsetRatio,
            y: CGFloat(row) * cellH + cellH * DesignTokens.dotInsetRatio,
            width: cellW * (1 - DesignTokens.dotInsetRatio * 2),
            height: cellH * (1 - DesignTokens.dotInsetRatio * 2)
        )
    }

    private func drawSpectrum(
        cells: [Int], peaks: [Int], in context: inout GraphicsContext, size: CGSize
    ) {
        for col in 0..<DesignTokens.dotCellsPerSide {
            let level = col < cells.count ? cells[col] : 0
            let peak = col < peaks.count ? peaks[col] : 0
            for row in 0..<DesignTokens.dotCellsPerSide {
                // Row 0 is the TOP; level n lights the bottom n rows.
                let litFrom = DesignTokens.dotCellsPerSide - level
                let rect = cellRect(col: col, row: row, size: size)
                if row >= litFrom {
                    context.fill(Path(ellipseIn: rect), with: .color(tint))
                } else if row == litFrom - 1, peak > level {
                    // Hold dot hovers just above the bar, dimmer.
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(tint.opacity(DesignTokens.dotPeakOpacity))
                    )
                } else if row == DesignTokens.dotCellsPerSide - 1 {
                    // Baseline: bottom cell always glows faintly.
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(tint.opacity(DesignTokens.dotBaselineOpacity))
                    )
                }
            }
        }
    }

    private func drawHardware(
        _ matrix: DotMatrix16, in context: inout GraphicsContext, size: CGSize
    ) {
        for col in 0..<DesignTokens.dotCellsPerSide {
            for row in 0..<DesignTokens.dotCellsPerSide {
                if matrix.isSet(x: col, y: row) {
                    context.fill(
                        Path(ellipseIn: cellRect(col: col, row: row, size: size)),
                        with: .color(tint)
                    )
                }
            }
        }
    }
}
