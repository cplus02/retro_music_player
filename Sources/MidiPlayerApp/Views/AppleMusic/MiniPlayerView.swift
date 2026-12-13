// SPDX-License-Identifier: GPL-3.0-or-later
// Mini player (replaces the vinyl/simple-mode idea): a compact 340x140
// always-handy window with spectrum, title/progress, transport and volume.

import SwiftUI

public struct MiniPlayerView: View {
    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var gain = 0.0
    @State private var gainTask: Task<Void, Never>?

    public init() {}

    public var body: some View {
        Group {
            if reduceTransparency {
                content
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.radiusPanel)
                            .fill(Color(nsColor: .windowBackgroundColor))
                            .shadow(color: .black.opacity(0.18), radius: 12, y: 4))
            } else {
                content
                    .glassEffect(.regular, in: RoundedRectangle(
                        cornerRadius: DesignTokens.radiusPanel))
            }
        }
        .frame(width: 340, height: 140)
    }

    private var content: some View {
        HStack(spacing: DesignTokens.space12) {
            if shell.hasSong {
                DotMatrixView(analyzer: shell.analyzer, tint: shell.lcdTint.color)
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 24))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(shell.songTitle ?? "未載入歌曲")
                    .font(DesignTokens.bodyFont)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(DesignTokens.Copy.timeLine(
                    position: shell.displaySeconds, duration: shell.durationSeconds))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .monospacedDigit()
                HStack(spacing: DesignTokens.space8) {
                    Button {
                        Task { await shell.stepPrevious() }
                    } label: {
                        Image(systemName: "backward.fill")
                            .frame(
                                width: DesignTokens.minHeatSize,
                                height: DesignTokens.minHeatSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(DesignTokens.Copy.previous)
                    Button {
                        Task { await shell.togglePlay() }
                    } label: {
                        Image(systemName: shell.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: DesignTokens.secondaryGlyphSize, weight: .semibold))
                            .frame(
                                width: DesignTokens.minHeatSize,
                                height: DesignTokens.minHeatSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!shell.hasSong && shell.queue.queue.isEmpty && !shell.isPlaying)
                    .accessibilityLabel(
                        shell.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
                    Button {
                        Task { await shell.stepNext() }
                    } label: {
                        Image(systemName: "forward.fill")
                            .frame(
                                width: DesignTokens.minHeatSize,
                                height: DesignTokens.minHeatSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(DesignTokens.Copy.next)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 2) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
                Slider(value: $gain, in: -60...6)
                    .frame(width: 64)
                    .controlSize(.small)
                    .accessibilityLabel("音量")
            }
        }
        .padding(DesignTokens.space12)
        .onAppear { gain = shell.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            gainTask?.cancel()
            gainTask = Task {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                await shell.setMasterGain(value)
            }
        }
    }
}
