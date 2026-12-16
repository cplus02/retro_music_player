// SPDX-License-Identifier: GPL-3.0-or-later
// Retro backlit hardware LCD for the Now Playing stage: one inset screen
// with music facts only on the left (status, song standard, meter, title,
// tempo / bar / voices cards) and the full-height segmented spectrum on
// the right. The 60 fps spectrum (RetroSpectrumView) reads the
// SpectrumAnalyzer directly; this view itself only depends on slow-moving
// PlayerViewModel state (never on frames). No engine names, sound-source
// kinds or SoundFont file names appear here.

import SwiftUI

struct RetroLCDDisplayView: View {
    @Environment(PlayerViewModel.self) private var shell

    /// Total panel height (scheme 1: 136pt, returning ~34pt to the score).
    static let panelHeight: CGFloat = 136
    /// Windows narrower than this use the compact spectrum width.
    static let narrowWidth: CGFloat = 580
    static let narrowSpectrumWidth: CGFloat = 160

    var body: some View {
        let tint = shell.lcdTint.color
        let input = shell.retroLCDInput
        let lines = RetroLCDFormatting.lines(input)
        let telemetry = RetroLCDFormatting.telemetry(input)
        GeometryReader { geo in
            let narrow = geo.size.width < Self.narrowWidth
            let spectrumWidth: CGFloat =
                narrow
                ? Self.narrowSpectrumWidth
                : min(320, max(210, (geo.size.width - 32) * 0.44))
            HStack(alignment: .center, spacing: 0) {
                infoColumn(lines: lines, telemetry: telemetry, tint: tint, narrow: narrow)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle()
                    .fill(tint.opacity(0.16))
                    .frame(width: 1)
                    .padding(.horizontal, narrow ? 8 : 12)
                RetroSpectrumView(analyzer: shell.analyzer, tint: tint)
                    .frame(width: spectrumWidth)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .frame(height: Self.panelHeight)
        .background { screen(tint: tint) }
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.radiusPanel, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(lines: lines, telemetry: telemetry))
    }

    // MARK: Left info column

    private func infoColumn(
        lines: RetroLCDLines, telemetry: RetroLCDTelemetry, tint: Color, narrow: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            topRow(lines: lines, telemetry: telemetry, tint: tint, narrow: narrow)
            LCDMainText(
                text: lines.title, tint: tint, size: 26, minScaleSize: 18, tracking: 2.5,
                scaleToFit: false
            )
            .shadow(color: tint.opacity(0.45), radius: 6)
            .padding(.top, 6)
            Spacer(minLength: 4)
            telemetryCards(telemetry, tint: tint, narrow: narrow)
        }
    }

    /// Fixed-slot top row: status dot + Chinese status, standard capsule,
    /// then trailing music info (meter / fallback mapping / SysEx).
    private func topRow(
        lines: RetroLCDLines, telemetry: RetroLCDTelemetry, tint: Color, narrow: Bool
    ) -> some View {
        let playing = telemetry.status == "播放中"
        return HStack(spacing: 8) {
            Circle()
                .fill(tint.opacity(playing ? 0.95 : 0.35))
                .frame(width: 6, height: 6)
                .shadow(color: tint.opacity(playing ? 0.8 : 0), radius: playing ? 4 : 0)
                .accessibilityHidden(true)
            Text(lines.statusText)
                .font(.system(size: 11, design: .monospaced))
                .tracking(1)
                .foregroundStyle(tint.opacity(0.85))
                .lineLimit(1)
                .frame(width: 52, alignment: .leading)
            standardCapsule(lines.standard, tint: tint)
            if !lines.secondary.isEmpty {
                Text(lines.secondary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .tracking(1)
                    .foregroundStyle(tint.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.75)
            }
            Spacer(minLength: 0)
        }
    }

    private func standardCapsule(_ standard: String, tint: Color) -> some View {
        let known = standard != "--"
        return Text(standard)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(known ? Color.black.opacity(0.82) : tint.opacity(0.45))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(minWidth: 34)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(
                Capsule().fill(known ? tint.opacity(0.92) : Color.clear))
            .overlay(
                Capsule().strokeBorder(
                    known ? Color.clear : tint.opacity(0.3), lineWidth: 0.5))
    }

    // MARK: Bottom telemetry cards

    private func telemetryCards(
        _ t: RetroLCDTelemetry, tint: Color, narrow: Bool
    ) -> some View {
        HStack(spacing: 6) {
            card(
                label: "曲速", value: t.bpm, unit: "BPM", tint: tint, narrow: narrow)
            card(
                label: "小節", value: t.bar, unit: nil, tint: tint, narrow: narrow)
            card(
                label: "發聲", value: t.voices, unit: nil, tint: tint, narrow: narrow)
        }
    }

    /// One fixed-slot card: dim label pinned left, bold value pinned right
    /// (right edges aligned, so changing digits never move anything).
    private func card(
        label: String, value: String, unit: String?, tint: Color, narrow: Bool
    ) -> some View {
        let displayedValue = value.trimmingCharacters(in: .whitespaces)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 9.5, design: .monospaced))
                .tracking(0.6)
                .foregroundStyle(tint.opacity(0.55))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(displayedValue)
                    .font(
                        .system(size: narrow ? 12 : 14, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(tint.opacity(0.96))
                    .shadow(color: tint.opacity(0.35), radius: 3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let unit {
                    Text(unit)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(tint.opacity(0.5))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, narrow ? 8 : 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(tint.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(tint.opacity(0.11), lineWidth: 0.5))
    }

    private func accessibilitySummary(
        lines: RetroLCDLines, telemetry: RetroLCDTelemetry
    ) -> String {
        let bpm = telemetry.bpm.trimmingCharacters(in: .whitespaces)
        var parts = [
            lines.title,
            lines.statusText,
            "標準 \(lines.standard)",
            "曲速 \(bpm) BPM",
            "小節 \(telemetry.bar)",
            "發聲 \(telemetry.voices.trimmingCharacters(in: .whitespaces))",
        ]
        if lines.secondary.contains("自訂音色") {
            parts.append("自訂音色")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Screen chrome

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
