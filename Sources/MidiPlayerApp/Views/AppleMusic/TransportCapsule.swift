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
    let showNowPlaying: () -> Void

    var body: some View {
        let dark = colorScheme == .dark
        if reduceTransparency {
            capsuleContent
                .padding(.horizontal, DesignTokens.space16)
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
                .padding(.horizontal, DesignTokens.space16)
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

    /// Soft transport glyph colours (never full-strength black/white).
    private var transportTint: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.86 : 0.68)
    }

    /// Single clean row: transport | mini spectrum + title/progress | volume.
    /// No nested .buttonStyle(.glass) inside (plain + hover only).
    private var capsuleContent: some View {
        HStack(spacing: DesignTokens.space12) {
            HStack(spacing: DesignTokens.space4) {
                capsuleButton(icon: "shuffle", selected: shell.queueCoordinator.queue.shuffleEnabled, label: "隨機") {
                    shell.queueCoordinator.toggleShuffle()
                }
                capsuleButton(icon: "backward.fill", tint: transportTint, label: "上一首") {
                    Task { await shell.queueCoordinator.stepPrevious() }
                }
                Button {
                    Task { await shell.transport.togglePlay() }
                } label: {
                    Image(systemName: shell.transport.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: DesignTokens.secondaryGlyphSize, weight: .semibold))
                        .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                        .foregroundStyle(transportTint)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!shell.hasSong && shell.queueCoordinator.queue.queue.isEmpty && !shell.transport.isPlaying)
                .accessibilityLabel(
                    shell.transport.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
                capsuleButton(icon: "forward.fill", tint: transportTint, label: "下一首") {
                    Task { await shell.queueCoordinator.stepNext() }
                }
                let mode = shell.queueCoordinator.queue.repeatMode
                capsuleButton(
                    icon: mode == .one ? "repeat.1" : "repeat",
                    selected: mode != .off, label: "重複"
                ) {
                    shell.queueCoordinator.cycleQueueRepeat()
                }
                capsuleButton(icon: "rectangle.on.rectangle", label: "迷你播放器") {
                    MiniPlayerMode.enter(openWindow: openWindow)
                }
            }
            Button {
                showNowPlaying()
            } label: {
                HStack(spacing: DesignTokens.space8) {
                    if shell.hasSong {
                        VStack(alignment: .leading, spacing: 2) {
                            MarqueeLabel(
                                text: shell.songTitle ?? "未載入歌曲",
                                font: DesignTokens.bodyFont.weight(.semibold))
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
                                .accessibilityLabel("匯出進度")
                        }
                    } else if shell.exports.exportProgress != nil {
                        // Background batch export with no song loaded (item: 膠囊進度).
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在匯出 \(shell.exports.exportFormatLabel ?? "音訊")…")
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
                            .accessibilityLabel("匯出進度")
                    } else {
                        Image(systemName: "music.note")
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(minWidth: 160, maxWidth: 300)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("1", modifiers: .command)
            .accessibilityLabel("回到正在播放")
            CapsuleVolumeControl()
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
                .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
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

    var body: some View {
        HStack(spacing: 4) {
            // Fixed 18x18 slot: the mute glyph never shifts the slider.
            Button {
                Task { await shell.toggleMasterMute() }
            } label: {
                Image(
                    systemName: shell.isMasterMuted
                        ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.primary.opacity(0.65))
            .accessibilityLabel(shell.isMasterMuted ? "取消靜音" : "靜音")
            .help(shell.isMasterMuted ? "取消靜音（⌥⌘↓）" : "靜音（⌥⌘↓）")
            Slider(value: $gain, in: -60...6)
                .frame(width: 72)
                .controlSize(.small)
                .accessibilityLabel("音量")
        }
        .onAppear { gain = shell.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            shell.scheduleMasterGain(value)
        }
        .onChange(of: shell.settings.masterGainDB) { _, value in
            if abs(gain - value) > 0.01 { gain = value }
        }
    }
}

