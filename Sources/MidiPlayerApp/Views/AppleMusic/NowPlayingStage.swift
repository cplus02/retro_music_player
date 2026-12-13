// SPDX-License-Identifier: GPL-3.0-or-later
// Apple Music rebuild: Now Playing stage.
// Reuses the existing spectrum + score implementation untouched:
// DotMatrixView reads SpectrumAnalyzer directly (60fps, no ViewModel
// redraws); ScoreView keeps its single-Canvas batched rendering and
// viewport virtualization. This file only re-houses them in the
// Apple Music center stage with system glass panels.

import SwiftUI

struct NowPlayingStage: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var nav = ScoreNavigation()

    var body: some View {
        VStack(spacing: DesignTokens.blockGap) {
            spectrumPanel
            if let line = shell.currentLyric {
                Text(line.text)
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityLabel("歌詞：\(line.text)")
            }
            // Progress stays full-width under the spectrum (Music-style),
            // drag previews locally and seeks on release (existing behavior).
            ProgressSlider()
                .padding(.horizontal, DesignTokens.space4)
            transportStrip
            ScoreView(nav: nav)
        }
    }

    private var spectrumPanel: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            HStack(alignment: .firstTextBaseline) {
                Text(shell.songTitle ?? DesignTokens.Copy.unknownValue)
                    .font(DesignTokens.songTitleFont)
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.space8)
                if let line = shell.engineLine {
                    Text(line)
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            DotMatrixView(analyzer: shell.analyzer, tint: shell.lcdTint.color)
                .frame(height: AppleMusicTokens.spectrumHeight)
                .frame(maxWidth: .infinity)
                .glassPanel(.hardwareInset, cornerRadius: DesignTokens.radiusWidget)
        }
        .padding(DesignTokens.panelInset)
        .glassPanel(.l1)
    }

    /// Compact in-song controls wired to the existing VM methods.
    private var transportStrip: some View {
        HStack(spacing: DesignTokens.space16) {
            Button {
                Task { await shell.toggleLoop() }
            } label: {
                Label(
                    shell.loopMode != .off ? "循環：開" : "循環：關",
                    systemImage: shell.loopMode != .off ? "repeat.circle.fill" : "repeat.circle"
                )
                .font(DesignTokens.auxFont)
            }
            .buttonStyle(.plain)
            .foregroundStyle(shell.loopMode != .off ? DesignTokens.accentAmber : Color.secondary)
            Stepper("速度 \(DesignTokens.Copy.tempoText(shell.tempoScale))") {
                Task { await shell.setTempo(shell.tempoScale + DesignTokens.tempoStep) }
            } onDecrement: {
                Task { await shell.setTempo(shell.tempoScale - DesignTokens.tempoStep) }
            }
            .font(DesignTokens.auxFont)
            Stepper(shell.transpose == 0 ? "移調 ±0" : "移調 \(shell.transpose > 0 ? "+" : "")\(shell.transpose)") {
                Task { await shell.setTranspose(shell.transpose + 1) }
            } onDecrement: {
                Task { await shell.setTranspose(shell.transpose - 1) }
            }
            .font(DesignTokens.auxFont)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.secondary)
        .padding(.horizontal, DesignTokens.space4)
    }
}
