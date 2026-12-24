// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Transport capsule isolated from `AppleMusicWindow.body`: it alone reads the
/// 30 Hz playhead / playing state, so the sidebar and queue are not invalidated
/// on every tick.
struct TransportCapsule: View {
    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// 窄版排版：主視窗主欄寬度不足時由呼叫端傳入。只調內距／按鈕尺寸／
    /// 群組間距並隱藏分隔線，不另建一份 View；播放行為完全不變。
    var compact: Bool = false
    let showNowPlaying: () -> Void

    var body: some View {
        let dark = colorScheme == .dark
        if reduceTransparency {
            capsuleContent
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .background(
                    Capsule().fill(
                        dark
                            ? AnyShapeStyle(Color.white.opacity(0.12))
                            : AnyShapeStyle(Color(nsColor: .controlBackgroundColor)))
                )
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0.22 : 0.08), radius: 14, y: 4)
        } else {
            capsuleContent
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .glassEffect(
                    .regular.tint(.white.opacity(dark ? 0.14 : 0.32)), in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        .white.opacity(dark ? 0.18 : 0.55), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(dark ? 0.22 : 0.08), radius: 14, y: 4)
        }
    }

    /// 膠囊內側水平 padding：一般 16pt，窄版 8pt。
    private var horizontalPadding: CGFloat {
        compact ? DesignTokens.space8 : DesignTokens.space16
    }

    /// 六顆按鈕寬度：一般 28pt（觸控熱區），窄版 24pt（總寬收在 343pt 內）。
    private var buttonWidth: CGFloat {
        compact ? 24 : DesignTokens.minHeatSize
    }

    /// Soft transport glyph colours (never full-strength black/white).
    private var transportTint: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.86 : 0.68)
    }

    /// Single clean row: transport | mini spectrum + title/progress | volume.
    /// No nested .buttonStyle(.glass) inside (plain + hover only).
    /// compact（窄版）：群組間距 4、按鈕 24×間距 2、無分隔線、曲名區改單一圖示。
    private var capsuleContent: some View {
        HStack(spacing: compact ? DesignTokens.space4 : DesignTokens.space12) {
            HStack(spacing: compact ? 2 : DesignTokens.space4) {
                capsuleButton(
                    icon: "shuffle", selected: shell.queueCoordinator.queue.shuffleEnabled,
                    label: L10n.tr("ui.96f8065ea8")
                ) {
                    shell.queueCoordinator.toggleShuffle()
                }
                capsuleButton(
                    icon: "backward.fill", tint: transportTint, label: L10n.tr("copy.previous")
                ) {
                    Task { await shell.queueCoordinator.stepPrevious() }
                }
                Button {
                    Task { await shell.transport.togglePlay() }
                } label: {
                    Image(systemName: shell.transport.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: DesignTokens.secondaryGlyphSize, weight: .semibold))
                        .frame(width: buttonWidth, height: DesignTokens.minHeatSize)
                        .foregroundStyle(transportTint)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(
                    !shell.hasSong && shell.queueCoordinator.queue.queue.isEmpty
                        && !shell.transport.isPlaying
                )
                .accessibilityLabel(
                    shell.transport.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
                capsuleButton(
                    icon: "forward.fill", tint: transportTint, label: L10n.tr("copy.next")
                ) {
                    Task { await shell.queueCoordinator.stepNext() }
                }
                let mode = shell.queueCoordinator.queue.repeatMode
                capsuleButton(
                    icon: mode == .one ? "repeat.1" : "repeat",
                    selected: mode != .off, label: L10n.tr("ui.945ef04d63")
                ) {
                    shell.queueCoordinator.cycleQueueRepeat()
                }
                capsuleButton(icon: "rectangle.on.rectangle", label: L10n.tr("ui.eda31aaf1f")) {
                    MiniPlayerMode.enter(openWindow: openWindow)
                }
            }
            Button {
                showNowPlaying()
            } label: {
                nowPlayingLabel
            }
            .buttonStyle(.plain)
            .keyboardShortcut("1", modifiers: .command)
            .accessibilityLabel(L10n.tr("ui.bab50c8735"))
            ShortSkipControl(compact: compact)
            if !compact {
                Divider()
                    .frame(height: 18)
                    .opacity(0.5)
            }
            CapsuleVolumeControl(compact: compact)
        }
    }

    /// 「正在播放」點擊區的內容。一般模式保留曲名／時間／匯出進度；
    /// 窄版只留 20pt 音符圖示（寬度固定，不隨曲名長度撐開膠囊）。
    @ViewBuilder
    private var nowPlayingLabel: some View {
        if compact {
            Image(systemName: "music.note")
                .font(.system(size: 20))
                .foregroundStyle(Color.primary.opacity(0.6))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        } else {
            HStack(spacing: DesignTokens.space8) {
                if shell.hasSong {
                    VStack(alignment: .leading, spacing: 2) {
                        MarqueeLabel(
                            text: shell.songTitle ?? L10n.tr("ui.e6f221f665"),
                            font: DesignTokens.bodyFont.weight(.semibold)
                        )
                        .trackPathHelp(shell.songMetadata?.url?.path ?? "")
                        Text(
                            shell.exports.exportBatchStatus
                                ?? DesignTokens.Copy.timeLine(
                                    position: shell.displaySeconds,
                                    duration: shell.durationSeconds)
                        )
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                        .monospacedDigit()
                    }
                    .frame(maxWidth: 220, alignment: .leading)
                    if shell.exports.exportProgress != nil {
                        ProgressView(value: shell.exports.exportProgress)
                            .frame(width: 56)
                            .controlSize(.small)
                            .accessibilityLabel(L10n.tr("ui.7452e6573b"))
                    }
                } else if shell.exports.exportProgress != nil {
                    // Background batch export with no song loaded (item: 膠囊進度).
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            L10n.tr(
                                "ui.432c8afe40",
                                "\(shell.exports.exportFormatLabel ?? L10n.tr("ui.88d5a44c8e"))"
                            )
                        )
                        .font(DesignTokens.bodyFont)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        Text(shell.exports.exportBatchStatus ?? "")
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(Color.secondary)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: 220, alignment: .leading)
                    ProgressView(value: shell.exports.exportProgress)
                        .frame(width: 56)
                        .controlSize(.small)
                        .accessibilityLabel(L10n.tr("ui.7452e6573b"))
                } else {
                    Image(systemName: "music.note")
                        .foregroundStyle(Color.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(minWidth: 120, maxWidth: 300)
            .contentShape(Rectangle())
        }
    }

    private func capsuleButton(
        icon: String, selected: Bool = false, tint: Color? = nil, label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: DesignTokens.toolbarGlyphSize, weight: .semibold))
                .foregroundStyle(
                    selected ? DesignTokens.accentAmber : (tint ?? Color.primary.opacity(0.45))
                )
                .frame(width: buttonWidth, height: DesignTokens.minHeatSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { _ in }
        .accessibilityLabel(label)
    }
}

/// Compact capsule volume (plain slider wired to setMasterGain).
struct CapsuleVolumeControl: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var gain = 0.0
    /// 窄版（膠囊排版緊縮）：slider 由 72pt 收成 44pt，其餘不變。
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            // Fixed 18x18 slot: the mute glyph never shifts the slider.
            Button {
                Task { await shell.toggleMasterMute() }
            } label: {
                Image(
                    systemName: shell.isMasterMuted
                        ? "speaker.slash.fill" : "speaker.wave.2.fill"
                )
                .font(.system(size: 13))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.primary.opacity(0.65))
            .accessibilityLabel(shell.isMasterMuted ? L10n.tr("copy.unmute") : L10n.tr("copy.mute"))
            .help(shell.isMasterMuted ? L10n.tr("ui.7064e18221") : L10n.tr("ui.dd92e13d3d"))
            Slider(value: $gain, in: -60...6)
                .frame(width: compact ? 44 : 72)
                .controlSize(.small)
                .accessibilityLabel(L10n.tr("ui.1aa999a596"))
        }
        .onAppear { gain = shell.sliderGainDB }
        .onChange(of: gain) { _, value in
            if value != shell.sliderGainDB { shell.scheduleMasterGain(value) }
        }
        .onChange(of: shell.sliderGainDB) { _, value in
            if abs(gain - value) > 0.01 { gain = value }
        }
    }
}

/// 播放列「跳過短曲」控制：關閉態 28×28 淡灰計時圖示（同 shuffle／repeat
/// 未選中規格）；啟用態琥珀金淺底膠囊「⏱ ≤Ns」。點擊向上彈出設定
/// Popover（零說明文字，作用域一行標示）。
struct ShortSkipControl: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var showsPopover = false
    @State private var thresholdText = ""
    @FocusState private var thresholdFocused: Bool
    /// Mini Player 精簡樣式（20pt 高工具列）：小圖示／小徽章，Popover 內容不變。
    var compact: Bool = false
    var arrowEdge: Edge = .top
    /// Popover 開合回報：Mini Player 工具列的淡入淡出綁此狀態，
    /// 開著 Popover 移開滑鼠時按鈕不會消失。
    var onPopoverPresentedChange: ((Bool) -> Void)? = nil

    private var coordinator: QueueCoordinator { shell.queueCoordinator }
    private var preference: ShortTrackSkipPreference {
        coordinator.effectiveShortTrackSkip
    }
    private var scopeLine: String {
        if let name = coordinator.shortTrackSkipScopeName {
            return L10n.tr("shortSkip.scopeList", name)
        }
        return L10n.tr("shortSkip.scopeSystem")
    }

    var body: some View {
        Button {
            thresholdText = String(preference.thresholdSeconds)
            showsPopover = true
        } label: {
            if preference.enabled {
                enabledBadge
            } else {
                disabledGlyph
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr("shortSkip.button"))
        .help(L10n.tr("shortSkip.button"))
        .popover(isPresented: $showsPopover, arrowEdge: arrowEdge) {
            popoverContent
                .padding(DesignTokens.space12)
                .frame(width: 240)
                .onDisappear { commitThreshold() }
        }
        .onChange(of: showsPopover) { _, presented in
            onPopoverPresentedChange?(presented)
        }
        .onChange(of: preference.thresholdSeconds) { _, seconds in
            thresholdText = String(seconds)
        }
        .onChange(of: thresholdFocused) { _, focused in
            if !focused { commitThreshold() }
        }
    }

    /// 啟用態徽章：琥珀金淺底膠囊「⏱ ≤Ns」＋細描邊。寬度隨內容自適應
    /// （minWidth 不設上限），三位數 `≤600s` 也完整包在膠囊內。
    /// compact（Mini Player）：20pt 高、10pt 字級、水平 padding 6。
    private var enabledBadge: some View {
        HStack(spacing: compact ? 3 : 4) {
            Image(systemName: "timer")
                .font(
                    .system(
                        size: compact ? 10 : DesignTokens.toolbarGlyphSize, weight: .semibold))
            Text("≤\(preference.thresholdSeconds)s")
                .font(
                    compact
                        ? .system(size: 10, weight: .semibold)
                        : DesignTokens.auxFont.weight(.semibold)
                )
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(DesignTokens.accentAmber)
        .padding(.horizontal, compact ? 6 : 9)
        .frame(minWidth: compact ? 24 : DesignTokens.minHeatSize)
        .frame(height: compact ? 20 : DesignTokens.minHeatSize)
        .background(Capsule().fill(DesignTokens.accentAmber.opacity(0.16)))
        .overlay(
            Capsule().strokeBorder(DesignTokens.accentAmber.opacity(0.35), lineWidth: 0.75)
        )
        .contentShape(Capsule())
    }

    private var disabledGlyph: some View {
        Image(systemName: "timer")
            .font(
                .system(
                    size: compact ? 11 : DesignTokens.toolbarGlyphSize,
                    weight: compact ? .medium : .semibold)
            )
            .foregroundStyle(compact ? Color.secondary : Color.primary.opacity(0.45))
            .frame(
                width: compact ? 24 : DesignTokens.minHeatSize,
                height: compact ? 20 : DesignTokens.minHeatSize
            )
            .contentShape(compact ? AnyShape(Rectangle()) : AnyShape(Circle()))
    }

    // MARK: - Popover

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            HStack {
                Text(L10n.tr("shortSkip.toggle"))
                    .font(DesignTokens.bodyFont)
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { preference.enabled },
                        set: { coordinator.setShortTrackSkipEnabled($0) })
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            }
            HStack(spacing: DesignTokens.space8) {
                Text(L10n.tr("shortSkip.threshold"))
                    .font(DesignTokens.bodyFont)
                Spacer()
                TextField("", text: $thresholdText)
                    .frame(width: 54)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .labelsHidden()
                    .focused($thresholdFocused)
                    .onSubmit { commitThreshold() }
                Text(L10n.tr("shortSkip.seconds"))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                Stepper(
                    "",
                    value: Binding(
                        get: { preference.thresholdSeconds },
                        set: { coordinator.setShortTrackSkipThreshold($0) }
                    ),
                    in: ShortTrackSkipPreference
                        .minThresholdSeconds...ShortTrackSkipPreference.maxThresholdSeconds
                )
                .labelsHidden()
                .fixedSize()
            }
            HStack(spacing: DesignTokens.space8) {
                ForEach([5, 10, 15, 30], id: \.self) { seconds in
                    quickPill(seconds)
                }
            }
            Divider()
            Text(scopeLine)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func quickPill(_ seconds: Int) -> some View {
        let selected = preference.thresholdSeconds == seconds
        return Button {
            coordinator.setShortTrackSkipThreshold(seconds)
            thresholdText = String(seconds)
            thresholdFocused = false
        } label: {
            Text("\(seconds)s")
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .padding(.horizontal, DesignTokens.space8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(
                        selected
                            ? DesignTokens.accentAmber.opacity(0.16)
                            : Color.primary.opacity(0.06))
                )
                .foregroundStyle(selected ? DesignTokens.accentAmber : Color.secondary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// 送出（提交或失焦／關閉 Popover）時解析並 clamp；僅在門檻實際
    /// 改變時才寫入（避免只打開檢視就為未覆寫清單寫入多餘覆寫）；非法回復。
    private func commitThreshold() {
        let trimmed = thresholdText.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(trimmed) {
            let clamped = ShortTrackSkipPreference.clamped(seconds)
            if clamped != preference.thresholdSeconds {
                coordinator.setShortTrackSkipThreshold(clamped)
            }
        }
        thresholdText = String(preference.thresholdSeconds)
    }
}
