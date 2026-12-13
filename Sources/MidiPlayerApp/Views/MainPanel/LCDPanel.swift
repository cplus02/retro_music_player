// SPDX-License-Identifier: GPL-3.0-or-later
// U03: LCDPanel — opaque deep-ground hardware inset (never inverts), ~34pt
// monospaced main text (32 chars fit; longer scrolls, never truncates),
// permanent ≥64pt 16x16 dot reserve, status microline, green/amber tint.
// Text comes only from engine/song state; fabricated retro lines are banned.

import SwiftUI

public struct LCDPanel: View {
    @Environment(PlayerViewModel.self) private var shell

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.blockGap) {
            LCDMainText(
                text: shell.lcdText ?? shell.songTitle ?? shell.backendName
                    ?? DesignTokens.Copy.lcdReady,
                tint: shell.lcdTint.color
            )
            HStack {
                DotMatrixView(analyzer: shell.analyzer, tint: shell.lcdTint.color)
                    .frame(
                        width: DesignTokens.lcdDotHeight,
                        height: DesignTokens.lcdDotHeight
                    )
                Spacer(minLength: 0)
            }
            if let status = shell.lcdStatus {
                Text(status)
                    .font(DesignTokens.lcdStatusFont)
                    .foregroundStyle(shell.lcdTint.color.opacity(DesignTokens.lcdStatusOpacity))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityLabel(status)
            }
        }
        .padding(DesignTokens.panelInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassPanel(.hardwareInset)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Main text (fit → scale ≥30 → marquee; reduced-motion: hand scroll)

struct LCDMainText: View {
    let text: String
    let tint: Color
    var size: CGFloat = DesignTokens.lcdSize
    var minScaleSize: CGFloat = DesignTokens.lcdMinScaleSize
    var tracking: CGFloat = DesignTokens.lcdTracking
    /// When false the text keeps its size and scrolls as soon as it overflows
    /// (retro LCD title); when true it first shrinks down to `minScaleSize`.
    var scaleToFit: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0

    var body: some View {
        let overflow = textWidth > boxWidth && boxWidth > 0
        let fitsScaled =
            overflow && scaleToFit
            && boxWidth / textWidth * size >= minScaleSize
        Group {
            if !overflow || fitsScaled {
                Text(text)
                    .font(lcdFont(scale: fitsScaled ? boxWidth / textWidth : 1))
                    .tracking(tracking)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(measureText)
            } else if reduceMotion {
                ScrollView(.horizontal, showsIndicators: false) {
                    lcdLabel
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                MarqueeLabel(text: text, font: lcdFont(scale: 1), tracking: tracking)
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(measureBox)
        .accessibilityLabel(text)
    }

    private var lcdLabel: some View {
        Text(text)
            .font(lcdFont(scale: 1))
            .tracking(tracking)
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize()
    }

    private func lcdFont(scale: CGFloat) -> Font {
        .system(
            size: size * scale, weight: .medium,
            design: .monospaced
        )
    }

    private var measureText: some View {
        lcdLabel
            .fixedSize()
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: LCDWidthKey.self,
                        value: [true: geo.size.width]
                    )
                }
            )
            .hidden()
            .onPreferenceChange(LCDWidthKey.self) { values in
                textWidth = values[true] ?? 0
            }
    }

    private var measureBox: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: LCDWidthKey.self, value: [false: geo.size.width]
            )
        }
        .onPreferenceChange(LCDWidthKey.self) { values in
            boxWidth = values[false] ?? 0
        }
    }
}

private struct LCDWidthKey: PreferenceKey {
    static var defaultValue: [Bool: CGFloat] { [:] }
    static func reduce(value: inout [Bool: CGFloat], nextValue: () -> [Bool: CGFloat]) {
        value.merge(nextValue()) { _, next in next }
    }
}
