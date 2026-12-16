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
    /// Owned by AppleMusicWindow so ⌥⌘E can toggle the same popover.
    @Binding var showSoundStage: Bool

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

    /// Retro backlit hardware LCD (title, source/standard/BPM readout, 16x16
    /// pixel window, segmented spectrum) — a single inset screen, no glass card.
    private var spectrumPanel: some View {
        RetroLCDDisplayView()
    }

    /// One uniform icon slot so loop / tempo / transpose glyphs share the same size.
    private func stripIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 15))
            .frame(width: 20, height: 20)
    }

    private var transposeText: String {
        shell.transport.transpose == 0 ? "移調 ±0" : "移調 \(shell.transport.transpose > 0 ? "+" : "")\(shell.transport.transpose)"
    }

    private func transposeMenuText(_ value: Int) -> String {
        value == 0 ? "±0（原調）" : (value > 0 ? "+\(value)" : "\(value)")
    }

    /// Tight up/down pair for fine steps: the native stepper's arrows sit
    /// far apart next to the small strip text; two stacked mini chevrons
    /// (9pt each, no gap) keep the pair inside the strip's 20pt row.
    private func miniStepper(
        upLabel: String, downLabel: String,
        onUp: @escaping () -> Void, onDown: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            Button(action: onUp) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 14, height: 9)
            }
            .help(upLabel)
            .accessibilityLabel(upLabel)
            Button(action: onDown) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 14, height: 9)
            }
            .help(downLabel)
            .accessibilityLabel(downLabel)
        }
        .buttonStyle(.plain)
    }

    /// Compact in-song controls wired to the existing VM methods.
    /// Three separate groups (whitespace only, no divider lines): loop, tempo (icon, value menu, mini stepper) | transpose (icon, value menu, mini stepper).
    private var transportStrip: some View {
        HStack(spacing: 28) {
            Button {
                Task { await shell.transport.toggleLoop() }
            } label: {
                HStack(spacing: DesignTokens.space8) {
                    stripIcon(shell.transport.loopMode != .off ? "repeat.circle.fill" : "repeat.circle")
                    Text(shell.transport.loopMode != .off ? "循環：開" : "循環：關")
                        .frame(width: 52, alignment: .leading)
                }
                .font(DesignTokens.auxFont)
            }
            .buttonStyle(.plain)
            .foregroundStyle(shell.transport.loopMode != .off ? DesignTokens.accentAmber : Color.secondary)
            HStack(spacing: DesignTokens.space8) {
                stripIcon("gauge.with.dots.needle.33percent")
                // Quick menu on the value text (same presets the icon used
                // to open); the mini stepper beside it handles fine steps.
                Menu {
                    ForEach(DesignTokens.tempoPresets, id: \.self) { preset in
                        Button {
                            Task { await shell.transport.setTempo(preset) }
                        } label: {
                            if abs(shell.transport.tempoScale - preset) < 0.001 {
                                Label(
                                    DesignTokens.Copy.tempoPresetText(preset),
                                    systemImage: "checkmark")
                            } else {
                                Text(DesignTokens.Copy.tempoPresetText(preset))
                            }
                        }
                    }
                    Divider()
                    Button(DesignTokens.Copy.tempoResetItem) {
                        Task { await shell.transport.resetTempoToDefault() }
                    }
                    .disabled(!shell.transport.tempoIsCustom)
                } label: {
                    Text("速度 \(DesignTokens.Copy.tempoText(shell.transport.tempoScale))")
                        .font(DesignTokens.auxFont)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(width: 76, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .font(DesignTokens.auxFont)
                .foregroundStyle(
                    shell.transport.tempoIsCustom ? DesignTokens.accentAmber : Color.secondary)
                .help(shell.transport.tempoIsCustom
                    ? DesignTokens.Copy.tempoRememberedTip
                    : "速度：點文字快速選擇（0.5× 到 2×）")
                miniStepper(
                    upLabel: "速度調高",
                    downLabel: "速度調低",
                    onUp: { shell.transport.stepTempo(by: DesignTokens.tempoStep) },
                    onDown: { shell.transport.stepTempo(by: -DesignTokens.tempoStep) })
            }
            HStack(spacing: DesignTokens.space8) {
                stripIcon("pianokeys")
                    .help("音源種類：此曲指定 > 全域鎖定 > 自動偵測")
                SongStandardMenu(
                    currentStandard: shell.transport.songStandardOverride,
                    detectedStandard: shell.transport.detectedStandard,
                    detectedFormat: shell.songMetadata?.container == .play5 ? "PLAY5" : nil,
                    action: { standard in
                        Task { await shell.transport.setSongStandard(standard) }
                    }
                ) {
                    // The Menu style overrides the label's font/color
                    // environment, so size the pin with a fixed frame and
                    // repeat the strip styling on the Menu itself below.
                    HStack(spacing: 3) {
                        if shell.transport.songStandardOverride != nil {
                            Image(systemName: "pin.fill")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 8, height: 8)
                        }
                        Text(shell.transport.effectiveStandardOverride.map(displayName) ?? "自動")
                            .font(DesignTokens.auxFont)
                            .lineLimit(1)
                    }
                    .font(DesignTokens.auxFont)
                    .frame(width: 64, alignment: .leading)
                    .foregroundStyle(
                        shell.transport.effectiveStandardOverride == nil
                            ? Color.secondary : DesignTokens.accentAmber)
                }
                .font(DesignTokens.auxFont)
                .foregroundStyle(
                    shell.transport.effectiveStandardOverride == nil
                        ? Color.secondary : DesignTokens.accentAmber)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            HStack(spacing: DesignTokens.space8) {
                stripIcon("arrow.up.arrow.down.circle")
                    .help(DesignTokens.Copy.transposeTip)
                // Quick menu on the value text: every semitone in range.
                Menu {
                    ForEach(
                        DesignTokens.transposeMin...DesignTokens.transposeMax, id: \.self
                    ) { value in
                        Button {
                            Task { await shell.transport.setTranspose(value) }
                        } label: {
                            if shell.transport.transpose == value {
                                Label(
                                    transposeMenuText(value), systemImage: "checkmark")
                            } else {
                                Text(transposeMenuText(value))
                            }
                        }
                    }
                } label: {
                    Text(transposeText)
                        .font(DesignTokens.auxFont)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(width: 64, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .font(DesignTokens.auxFont)
                .foregroundStyle(
                    shell.transport.transpose == 0 ? Color.secondary : DesignTokens.accentAmber)
                .help(DesignTokens.Copy.transposeTip)
                miniStepper(
                    upLabel: "移調調高",
                    downLabel: "移調調低",
                    onUp: { shell.transport.stepTranspose(by: 1) },
                    onDown: { shell.transport.stepTranspose(by: -1) })
            }
            soundStageButton
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.secondary)
        .padding(.horizontal, DesignTokens.space4)
    }

    /// 音場／EQ 快速面板（點開 popover；完整設定在設定視窗）。啟用時圖示與文字用琥珀色。
    private var soundStageButton: some View {
        let on = shell.soundStage.enabled
        return Button {
            showSoundStage.toggle()
        } label: {
            HStack(spacing: DesignTokens.space8) {
                stripIcon("slider.horizontal.3")
                Text(on ? "音場：開" : "音場：關")
                    .frame(width: 52, alignment: .leading)
            }
            .font(DesignTokens.auxFont)
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? DesignTokens.accentAmber : Color.secondary)
        .help("音色（EQ）與音場快速設定")
        .popover(isPresented: $showSoundStage, arrowEdge: .bottom) {
            SoundStageQuickView()
        }
    }
}
