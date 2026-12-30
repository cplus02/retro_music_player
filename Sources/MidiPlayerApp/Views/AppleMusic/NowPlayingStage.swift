// SPDX-License-Identifier: GPL-3.0-or-later
// Apple Music rebuild: Now Playing stage.
// Reuses the existing spectrum + score implementation untouched:
// DotMatrixView reads SpectrumAnalyzer directly (60fps, no ViewModel
// redraws); ScoreView keeps its single-Canvas batched rendering and
// viewport virtualization. This file only re-houses them in the
// Apple Music center stage with system glass panels.

import MidiEngineKit
import SwiftUI

struct NowPlayingStage: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var nav = ScoreNavigation()
    @State private var showLoopCount = false
    @State private var loopCountText = ""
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
                    .accessibilityLabel(L10n.tr("ui.809043b8ce", "\(line.text)"))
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
        shell.transport.transpose == 0 ? L10n.tr("ui.1b3e1d64be") : L10n.tr("ui.53b8a52de4", "\(shell.transport.transpose > 0 ? "+" : "")", "\(shell.transport.transpose)")
    }

    private func transposeMenuText(_ value: Int) -> String {
        value == 0 ? L10n.tr("ui.012fe20eea") : (value > 0 ? "+\(value)" : "\(value)")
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
    // Measure whole controls so translations never wrap inside a button.
    private var transportStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 28) {
                playbackControls
                soundControls
            }
            VStack(alignment: .leading, spacing: DesignTokens.space8) {
                playbackControls
                soundControls
            }
        }
        .lineLimit(1)
        .foregroundStyle(Color.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.space4)
    }

    private var loopTitle: String {
        switch shell.transport.loopMode {
        case .off: L10n.tr("ui.9b814566e9")
        case .infinite: L10n.tr("songLoop.label", "∞")
        case .count(let count, _): L10n.tr("songLoop.label", "×\(count)")
        }
    }

    private func selectLoop(_ mode: LoopMode) {
        guard let url = shell.songMetadata?.url else { return }
        Task {
            guard shell.songMetadata?.url == url else { return }
            do { try await shell.transport.setLoopMode(mode) }
            catch { shell.report(error) }
        }
    }

    private var loopMenu: some View {
        let mode = shell.transport.loopMode
        return Menu {
            Button(L10n.tr("copy.repeatOff")) { selectLoop(.off) }
            Button(L10n.tr("songLoop.infinite")) { selectLoop(.infinite) }
            Divider()
            ForEach([2, 3, 4, 5, 10], id: \.self) { n in
                Button(L10n.tr("ui.11a3f3fa56", "\(n)")) {
                    selectLoop(.count(n, fadeOutSeconds: 0))
                }
            }
            Button(L10n.tr("songLoop.custom")) {
                if case .count(let n, _) = mode { loopCountText = String(n) }
                else { loopCountText = "2" }
                showLoopCount = true
            }
        } label: {
            HStack(spacing: DesignTokens.space8) {
                stripIcon(mode == .off ? "repeat.circle" : "repeat.circle.fill")
                Text(loopTitle)
                    .font(DesignTokens.auxFont)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(minWidth: 52, alignment: .leading)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .font(DesignTokens.auxFont)
        .foregroundStyle(mode == .off ? Color.secondary : DesignTokens.accentAmber)
        .disabled(!shell.hasSong)
        .help(L10n.tr("songLoop.help"))
        .onChange(of: shell.songMetadata?.url) { showLoopCount = false }
        .alert(L10n.tr("songLoop.custom"), isPresented: $showLoopCount) {
            TextField("2", text: $loopCountText)
            Button(L10n.tr("copy.done")) {
                guard let n = Int(loopCountText), n > 0 else { return }
                selectLoop(.count(n, fadeOutSeconds: 0))
            }
            .disabled((Int(loopCountText) ?? 0) < 1)
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: {
            Text(L10n.tr("songLoop.help"))
        }
    }

    /// SongStandardMenu action for the now-playing strip. When a queue
    /// row governs the loaded song (activeRoutingItemID), the choice goes
    /// through the per-item setter for that row alone — last setting wins,
    /// so picking a standard clears a pinned playback source and applies
    /// live — instead of transport.setSongStandard, which only writes the
    /// per-file preference and leaves the pinned source winning. Without a
    /// governing row the original per-file behavior is kept.
    @MainActor
    static func selectStandard(_ standard: MIDIStandard?, shell: PlayerViewModel) {
        let activeItem = shell.activeRoutingItemID.flatMap { id in
            shell.queueCoordinator.queue.queue.first { $0.id == id }
        }
        if let activeItem {
            shell.setStandardOverride(standard, for: [activeItem])
        } else {
            Task { await shell.transport.setSongStandard(standard) }
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 20) {
            loopMenu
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
                    Text(L10n.tr("ui.8030e4568f", "\(DesignTokens.Copy.tempoText(shell.transport.tempoScale))"))
                        .font(DesignTokens.auxFont)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(minWidth: 76, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .font(DesignTokens.auxFont)
                .foregroundStyle(
                    shell.transport.tempoIsCustom ? DesignTokens.accentAmber : Color.secondary)
                .help(shell.transport.tempoIsCustom
                    ? DesignTokens.Copy.tempoRememberedTip
                    : L10n.tr("ui.c5cfe730f6"))
                miniStepper(
                    upLabel: L10n.tr("ui.451f570ff9"),
                    downLabel: L10n.tr("ui.2219fda084"),
                    onUp: { shell.transport.stepTempo(by: DesignTokens.tempoStep) },
                    onDown: { shell.transport.stepTempo(by: -DesignTokens.tempoStep) })
            }
            HStack(spacing: DesignTokens.space8) {
                stripIcon("pianokeys")
                    .help(L10n.tr("ui.0c1ed1d375"))
                SongStandardMenu(
                    currentStandard: shell.transport.songStandardOverride,
                    detectedStandard: shell.transport.detectedStandard,
                    detectedFormat: shell.songMetadata?.container == .dk4
                        ? "DK4.M (Witch)"
                        : shell.songMetadata?.container == .play5 ? "PLAY5" : nil,
                    action: { standard in
                        Self.selectStandard(standard, shell: shell)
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
                        Text(shell.transport.effectiveStandardOverride.map(displayName) ?? L10n.tr("SafariSettingsView.automatic"))
                            .font(DesignTokens.auxFont)
                            .lineLimit(1)
                    }
                    .font(DesignTokens.auxFont)
                    .frame(minWidth: 64, alignment: .leading)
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
        }
        .fixedSize()
    }

    private var soundControls: some View {
        HStack(spacing: 20) {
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
                        .frame(minWidth: 64, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .font(DesignTokens.auxFont)
                .foregroundStyle(
                    shell.transport.transpose == 0 ? Color.secondary : DesignTokens.accentAmber)
                .help(DesignTokens.Copy.transposeTip)
                miniStepper(
                    upLabel: L10n.tr("ui.9ffbaf99ba"),
                    downLabel: L10n.tr("ui.6f53cfe971"),
                    onUp: { shell.transport.stepTranspose(by: 1) },
                    onDown: { shell.transport.stepTranspose(by: -1) })
            }
            soundStageButton
        }
        .fixedSize()
    }

    /// 快速面板和設定視窗共用混音控制。效果不是預設值時，以琥珀色標示。
    private var soundStageButton: some View {
        let on = shell.mixerEffectsActive
        return Button {
            showSoundStage.toggle()
        } label: {
            HStack(spacing: DesignTokens.space8) {
                stripIcon("slider.horizontal.3")
                Text(on ? L10n.tr("ui.f2520837d0") : L10n.tr("ui.f8fd3bdd39"))
                    .frame(minWidth: 52, alignment: .leading)
            }
            .font(DesignTokens.auxFont)
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? DesignTokens.accentAmber : Color.secondary)
        .help(L10n.tr("ui.fd78fdfc4d"))
        .popover(isPresented: $showSoundStage, arrowEdge: .bottom) {
            SoundStageQuickView()
        }
    }
}
