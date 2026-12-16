// SPDX-License-Identifier: GPL-3.0-or-later
// Retro backlit hardware LCD for the Now Playing stage (SC-88 style): one
// inset screen holding the real source/standard/BPM readout, the single
// segmented spectrum and a 3x2 meter grid. The 60 fps spectrum
// (RetroSpectrumView) reads the SpectrumAnalyzer directly; this view itself
// only depends on slow-moving PlayerViewModel state (never on frames).

import SwiftUI

struct RetroLCDDisplayView: View {
    @Environment(PlayerViewModel.self) private var shell

    /// Total panel height. The dot window is gone, so the freed height goes
    /// to the score below; the bottom row still fits the 3x2 meter grid.
    static let panelHeight: CGFloat = 170
    /// Windows narrower than this use the compact bottom row.
    static let narrowWidth: CGFloat = 580
    static let contentInset: CGFloat = 14
    /// The spectrum keeps a compact fixed width (16 bands of ~12 / ~8 pt);
    /// everything left over goes to the 3x2 meter grid so STATUS etc. fit.
    static let spectrumWidth: CGFloat = 240
    static let narrowSpectrumWidth: CGFloat = 170
    static let telemetryRowGap: CGFloat = 3

    var body: some View {
        let tint = shell.lcdTint.color
        let input = shell.retroLCDInput
        let lines = RetroLCDFormatting.lines(input)
        let telemetry = RetroLCDFormatting.telemetry(input)
        GeometryReader { geo in
            let narrow = geo.size.width < Self.narrowWidth
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    microText(lines.headerLeft, tint: tint)
                    Spacer(minLength: 8)
                    microText(lines.headerRight, tint: tint)
                }
                LCDMainText(
                    text: lines.title, tint: tint, size: 26, minScaleSize: 18, tracking: 3,
                    scaleToFit: false
                )
                .shadow(color: tint.opacity(0.45), radius: 6)
                .padding(.top, 6)
                Text(lines.subtitle)
                    .font(.system(size: 12, design: .monospaced))
                    .tracking(1.5)
                    .foregroundStyle(tint.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.top, 2)
                Rectangle()
                    .fill(tint.opacity(0.14))
                    .frame(height: 1)
                    .padding(.top, 6)
                    .padding(.bottom, 6)
                HStack(alignment: .center, spacing: narrow ? 10 : 14) {
                    RetroSpectrumView(analyzer: shell.analyzer, tint: tint)
                        .frame(
                            width: narrow ? Self.narrowSpectrumWidth : Self.spectrumWidth
                        )
                        .frame(maxHeight: .infinity)
                    Rectangle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                    // 3 x 2 meter grid fills the remaining width; each cell is
                    // label-left / value-right, so changing digits never move
                    // labels and value right edges stay aligned.
                    telemetryGrid(telemetry, tint: tint, narrow: narrow)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
            .padding(Self.contentInset)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .frame(height: Self.panelHeight)
        .background { screen(tint: tint) }
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.radiusPanel, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [
                lines.title, lines.subtitle,
                "STD \(telemetry.standard)",
                "BPM \(telemetry.bpm.trimmingCharacters(in: .whitespaces))",
                "VOICES \(telemetry.voices.trimmingCharacters(in: .whitespaces))",
                telemetry.channels.trimmingCharacters(in: .whitespaces),
                "VOL \(telemetry.volume.trimmingCharacters(in: .whitespaces)) dB",
                telemetry.status,
            ].joined(separator: ", "))
    }

    // MARK: Telemetry grid

    private func telemetryGrid(_ t: RetroLCDTelemetry, tint: Color, narrow: Bool) -> some View {
        let gap = Self.telemetryRowGap
        return Grid(horizontalSpacing: narrow ? 4 : 6, verticalSpacing: gap) {
            GridRow {
                cell("STD", t.standard, tint: tint, narrow: narrow)
                cell("BPM", t.bpm, tint: tint, narrow: narrow)
                cell("VOICES", t.voices, tint: tint, narrow: narrow)
            }
            GridRow {
                cell("CH", t.channels, tint: tint, narrow: narrow)
                cell("VOL", t.volume, tint: tint, narrow: narrow)
                cell("STATUS", t.status, tint: tint, narrow: narrow)
            }
        }
    }

    /// One meter slot, unified across all six cells: dim label pinned left,
    /// bold phosphor value pinned right (right edges aligned, so the last
    /// digit never jitters as values change). The 3-column grid has no room
    /// for the optional AUTO/LOCK and unit badges; those values stay in the
    /// formatted telemetry and are shown by the source menu instead.
    private func cell(
        _ label: String, _ value: String, tint: Color, narrow: Bool
    ) -> some View {
        // Numeric fields arrive space-padded to a fixed width (e.g. "  6",
        // "  6.0"); trim so alignment comes from the layout, not the padding.
        let displayedValue = value.trimmingCharacters(in: .whitespaces)
        return HStack(alignment: .firstTextBaseline, spacing: narrow ? 6 : 8) {
            Text(label)
                .font(.system(size: 9.5, design: .monospaced))
                .tracking(0.6)
                .foregroundStyle(tint.opacity(0.55))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(displayedValue)
                .font(.system(size: narrow ? 14 : 16, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint.opacity(0.96))
                .shadow(color: tint.opacity(0.35), radius: 3)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, narrow ? 8 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(tint.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(tint.opacity(0.08), lineWidth: 0.5))
    }

    private func microText(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, design: .monospaced))
            .tracking(2)
            .foregroundStyle(tint.opacity(0.7))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    /// Dark olive backlit glass: back-glow, scanlines, corner vignette, bezel.
    private func screen(tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.radiusPanel, style: .continuous)
        return ZStack {
            shape.fill(DesignTokens.lcdBg)
            RadialGradient(
                colors: [tint.opacity(0.09), .clear],
                center: .topLeading, startRadius: 0, endRadius: 420)
            Canvas { context, size in
                var y: CGFloat = 0
                while y < size.height {
                    var line = Path()
                    line.move(to: CGPoint(x: 0, y: y))
                    line.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        line, with: .color(.black.opacity(DesignTokens.scanlineOpacity)),
                        lineWidth: 1)
                    y += DesignTokens.scanlineSpacing
                }
            }
            RadialGradient(
                colors: [.clear, .black.opacity(0.38)],
                center: .center, startRadius: 80, endRadius: 420)
            shape.strokeBorder(Color.black.opacity(0.9), lineWidth: 1.5)
            shape.inset(by: 1.5).strokeBorder(Color.white.opacity(0.05), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}
