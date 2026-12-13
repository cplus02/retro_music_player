// SPDX-License-Identifier: GPL-3.0-or-later
// Retro backlit hardware LCD for the Now Playing stage (SC-88 style): one
// inset screen holding the real source/standard/BPM readout, the 16x16 pixel
// animation window (5 beat-driven 16x16 animations), the single segmented
// spectrum and a 2x3 meter grid. The 60 fps parts (RetroDotAnimationView,
// RetroSpectrumView) read the SpectrumAnalyzer directly; this view itself
// only depends on slow-moving PlayerViewModel state (never on frames).

import SwiftUI

struct RetroLCDDisplayView: View {
    @Environment(PlayerViewModel.self) private var shell

    /// Total panel height (a little taller than before so the telemetry grid
    /// can use real type sizes; the score below keeps its room).
    static let panelHeight: CGFloat = 200
    /// Full-size 16x16 dot window (narrow: 64), same height as the spectrum
    /// and the telemetry grid next to it.
    static let dotSide: CGFloat = 78
    static let narrowDotSide: CGFloat = 64
    /// Windows narrower than this use the compact bottom row.
    static let narrowWidth: CGFloat = 580
    static let contentInset: CGFloat = 14
    static let telemetryWidth: CGFloat = 284
    static let narrowTelemetryWidth: CGFloat = 224
    static let telemetryRowGap: CGFloat = 3

    var body: some View {
        let tint = shell.lcdTint.color
        let input = shell.retroLCDInput
        let lines = RetroLCDFormatting.lines(input)
        let telemetry = RetroLCDFormatting.telemetry(input)
        GeometryReader { geo in
            let narrow = geo.size.width < Self.narrowWidth
            let dot = narrow ? Self.narrowDotSide : Self.dotSide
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
                Spacer(minLength: 6)
                Rectangle()
                    .fill(tint.opacity(0.14))
                    .frame(height: 1)
                    .padding(.bottom, 6)
                HStack(alignment: .center, spacing: narrow ? 10 : 14) {
                    RetroDotAnimationView(
                        analyzer: shell.analyzer, tint: tint, hasSong: input.hasSong,
                        state: input.state, bpm: input.bpm, tempoScale: input.tempoScale
                    )
                    .frame(width: dot, height: dot)
                    RetroSpectrumView(analyzer: shell.analyzer, tint: tint)
                        .frame(maxWidth: .infinity)
                        .frame(height: dot)
                    Rectangle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 1, height: dot)
                    // Fixed 2 x 3 meter grid: every value has a constant width,
                    // so changing digits never move labels or the spectrum.
                    telemetryGrid(telemetry, tint: tint, narrow: narrow)
                        .frame(
                            width: narrow ? Self.narrowTelemetryWidth : Self.telemetryWidth,
                            height: dot)
                }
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
                "STD \(telemetry.standard)", "BPM \(telemetry.bpm.trimmingCharacters(in: .whitespaces))",
                "VOICES \(telemetry.voices.trimmingCharacters(in: .whitespaces))",
                telemetry.channels.trimmingCharacters(in: .whitespaces),
                "VOL \(telemetry.volume.trimmingCharacters(in: .whitespaces)) dB",
                telemetry.status,
            ].joined(separator: ", "))
    }

    // MARK: Telemetry grid

    private func telemetryGrid(_ t: RetroLCDTelemetry, tint: Color, narrow: Bool) -> some View {
        let gap = Self.telemetryRowGap
        return Grid(horizontalSpacing: 6, verticalSpacing: gap) {
            GridRow {
                cell("STD", t.standard, badge: t.standardMode, tint: tint, narrow: narrow)
                cell("BPM", t.bpm, badge: t.tempoScale, tint: tint, narrow: narrow)
            }
            GridRow {
                cell("VOICES", t.voices, badge: nil, tint: tint, narrow: narrow)
                cell("CH", t.channels, badge: nil, tint: tint, narrow: narrow)
            }
            GridRow {
                cell("VOL", t.volume, badge: t.volumeUnit, tint: tint, narrow: narrow)
                cell("STATUS", t.status, badge: nil, tint: tint, narrow: narrow)
            }
        }
    }

    /// One meter slot: dim label, bold phosphor value, optional tiny badge.
    private func cell(
        _ label: String, _ value: String, badge: String?, tint: Color, narrow: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label)
                .font(.system(size: 9.5, design: .monospaced))
                .tracking(0.6)
                .foregroundStyle(tint.opacity(0.55))
                .lineLimit(1)
                .frame(width: narrow ? 34 : 40, alignment: .leading)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint.opacity(0.96))
                .shadow(color: tint.opacity(0.35), radius: 3)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let badge {
                Text(badge)
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundStyle(tint.opacity(0.7))
                    .lineLimit(1)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .background(tint.opacity(0.10), in: Capsule())
            }
        }
        .padding(.horizontal, 6)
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
