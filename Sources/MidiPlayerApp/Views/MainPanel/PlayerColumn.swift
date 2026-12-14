// SPDX-License-Identifier: GPL-3.0-or-later
// U03: PlayerColumn — compact transport cluster (fixed ~408pt, never grows).
// Reads PlayerViewModel (live engine mirrors); every control has a tip.

import SwiftUI

public struct PlayerColumn: View {
    @Environment(PlayerViewModel.self) private var shell

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.blockGap) {
            titleBlock
            timeBlock
            ProgressSlider()
            TransportRow()
            clusterRow
        }
        .padding(DesignTokens.panelInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(.l1)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text(shell.songTitle ?? DesignTokens.Copy.unknownValue)
                .font(DesignTokens.songTitleFont)
                .lineLimit(1)
                .truncationMode(.tail)
            if let subtitle {
                Text(subtitle)
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        var parts: [String] = []
        if let index = shell.queueIndex, let count = shell.queueCount {
            parts.append(DesignTokens.Copy.queuePosition(index, count))
        }
        if let engineLine = shell.engineLine {
            parts.append(engineLine)
        }
        return parts.isEmpty ? nil : parts.joined(separator: DesignTokens.Copy.listSeparator)
    }

    private var timeBlock: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text(
                DesignTokens.Copy.timeLine(
                    position: shell.displaySeconds, duration: shell.durationSeconds
                )
            )
            .font(DesignTokens.timeFont)
            Text(
                DesignTokens.Copy.measureLine(bar: shell.bar, meter: shell.meter)
            )
            .font(DesignTokens.auxFont)
            .foregroundStyle(Color.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var clusterRow: some View {
        HStack(spacing: DesignTokens.space8) {
            TempoCluster()
            StandardCluster()
            TransposeCluster()
            LoopButton()
        }
    }
}

/// 音源種類（STD）：自動（偵測：XX）／MT-32／GS／XG／GM2／GM。固定寬度，
/// 選單文字長短不影響版面。
private struct StandardCluster: View {
    @Environment(PlayerViewModel.self) private var shell

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text("音源")
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
            SongStandardMenu(
                currentStandard: shell.songStandardOverride,
                detectedStandard: shell.detectedStandard,
                action: { standard in
                    Task { await shell.setSongStandard(standard) }
                }
            ) {
                HStack(spacing: 3) {
                    if shell.songStandardOverride != nil {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .accessibilityHidden(true)
                    }
                    Text(shell.effectiveStandardOverride.map(displayName) ?? "自動")
                        .font(DesignTokens.bodyFont)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }
                .foregroundStyle(
                    shell.effectiveStandardOverride == nil
                        ? Color.primary : DesignTokens.accentAmber)
                .frame(width: 58, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("音源種類：此曲指定 > 全域鎖定 > 自動偵測")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("音源")
    }
}

// MARK: - Progress (drag previews target; release seeks; loop band underlay)

struct ProgressSlider: View {
    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var dragging = false
    @State private var dragFraction = 0.0
    @State private var hovering = false

    private var active: Bool { hovering || dragging }
    private var dark: Bool { colorScheme == .dark }

    var body: some View {
        GeometryReader { geo in
            let fraction = dragging ? dragFraction : currentFraction
            let trackHeight: CGFloat = active ? 10 : 8
            let thumbSize: CGFloat = active ? 18 : 14
            ZStack(alignment: .leading) {
                glassTrack(width: geo.size.width, fraction: fraction, height: trackHeight)
                glassThumb(size: thumbSize)
                    .offset(x: geo.size.width * fraction - thumbSize / 2)
            }
            .frame(maxHeight: .infinity)
            .animation(.easeOut(duration: 0.16), value: active)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        dragging = true
                        dragFraction = clampedFraction(
                            at: value.location.x, width: geo.size.width
                        )
                    }
                    .onEnded { value in
                        Task {
                            await shell.seek(
                                fraction: clampedFraction(
                                    at: value.location.x, width: geo.size.width
                                )
                            )
                        }
                        dragging = false
                    }
            )
            .overlay(alignment: .top) {
                if dragging {
                    preview(fraction: fraction)
                        .offset(y: -DesignTokens.space32)
                }
            }
        }
        .frame(height: DesignTokens.space24)
        .accessibilityLabel(DesignTokens.Copy.progressLabel)
        .accessibilityValue(
            DesignTokens.Copy.formatClock(previewSeconds(dragging ? dragFraction : currentFraction))
        )
        .tip(DesignTokens.Copy.progressLabel)
    }

    // MARK: Glass pieces

    /// Frosted-glass capsule track; the played fill and the A-B band sit inside it
    /// as translucent light bands so the glass still shows what is behind it.
    private func glassTrack(width: CGFloat, fraction: Double, height: CGFloat) -> some View {
        let rim = Color.white.opacity(dark ? 0.22 : 0.58)
        return Group {
            if reduceTransparency {
                // High-contrast frosted fallback: opaque-ish track, strong rim.
                Capsule().fill(Color.primary.opacity(dark ? 0.28 : 0.2))
            } else {
                Capsule().fill(Color.clear)
                    .glassEffect(
                        .regular.tint(.white.opacity(dark ? 0.10 : 0.28)), in: Capsule())
            }
        }
        .frame(height: height)
        .overlay {
            ZStack(alignment: .leading) {
                if let loop = shell.loopRange {
                    // Soft translucent A-B band.
                    Capsule()
                        .fill(DesignTokens.accentAmber.opacity(reduceTransparency ? 0.5 : 0.28))
                        .padding(.leading, width * loop.lowerBound)
                        .padding(.trailing, width * (1 - loop.upperBound))
                }
                // Played progress: glossy translucent band (soft top highlight → amber).
                Capsule()
                    .fill(
                        reduceTransparency
                            ? AnyShapeStyle(DesignTokens.accentAmber)
                            : AnyShapeStyle(
                                LinearGradient(
                                    stops: [
                                        .init(color: .white.opacity(0.38), location: 0),
                                        .init(
                                            color: DesignTokens.accentAmber.opacity(0.78),
                                            location: 0.5),
                                    ], startPoint: .top, endPoint: .bottom))
                    )
                    .frame(width: max(0, width * fraction))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .clipShape(Capsule())
        }
        .overlay {
            Capsule().strokeBorder(
                reduceTransparency ? Color.primary.opacity(0.55) : rim, lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(dark ? 0.28 : 0.12), radius: 3, y: 1)
    }

    private func glassThumb(size: CGFloat) -> some View {
        Group {
            if reduceTransparency {
                Circle().fill(Color.white)
            } else {
                Circle().fill(Color.clear)
                    .glassEffect(
                        .regular.tint(.white.opacity(dark ? 0.28 : 0.55)), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay {
            Circle().strokeBorder(
                reduceTransparency
                    ? Color.primary.opacity(0.6) : Color.white.opacity(dark ? 0.55 : 0.85),
                lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(dark ? 0.35 : 0.2), radius: 3, y: 1)
    }

    private var currentFraction: Double {
        guard let duration = shell.durationSeconds, duration > 0 else { return 0 }
        return min(max(shell.displaySeconds / duration, 0), 1)
    }

    private func clampedFraction(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(Double(x / width), 0), 1)
    }

    private func previewSeconds(_ fraction: Double) -> Double {
        (shell.durationSeconds ?? 0) * fraction
    }

    private func preview(fraction: Double) -> some View {
        VStack(spacing: 0) {
            Text(DesignTokens.Copy.formatClock(previewSeconds(fraction)))
                .font(DesignTokens.timeFont)
                .monospacedDigit()
            // Bar readout needs the engine meter map (U04); time is exact now.
            Text(
                DesignTokens.Copy.measureLine(bar: shell.bar, meter: shell.meter)
            )
            .font(DesignTokens.auxFont)
            .monospacedDigit()
            .foregroundStyle(Color.secondary)
        }
        .padding(.horizontal, DesignTokens.space12)
        .padding(.vertical, DesignTokens.space4)
        .background {
            if reduceTransparency {
                Capsule().fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.5), lineWidth: 1))
            } else {
                Capsule().fill(Color.clear).glassEffect(.regular, in: Capsule())
            }
        }
    }
}

// MARK: - Tempo / transpose / loop cluster (tap value to type)

private struct TempoCluster: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        cluster(label: DesignTokens.Copy.tempoLabel, tip: DesignTokens.Copy.tempoTip) {
            StepperButton(icon: "minus", label: DesignTokens.Copy.stepDown) {
                Task { await shell.setTempo(shell.tempoScale - DesignTokens.tempoStep) }
            }
            valueButton(
                text: DesignTokens.Copy.tempoText(shell.tempoScale),
                draft: $draft, editing: $editing,
                commit: { text in
                    Task {
                        await shell.setTempo(DesignTokens.Copy.tempoValue(text) ?? shell.tempoScale)
                    }
                }
            )
            StepperButton(icon: "plus", label: DesignTokens.Copy.stepUp) {
                Task { await shell.setTempo(shell.tempoScale + DesignTokens.tempoStep) }
            }
        }
    }

    private func cluster<Content: View>(
        label: String, tip: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text(label)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
            HStack(spacing: DesignTokens.space4) {
                content()
            }
        }
        .tip(tip)
        .accessibilityElement(children: .contain)
    }

    private func valueButton(
        text: String, draft: Binding<String>, editing: Binding<Bool>,
        commit: @escaping (String) -> Void
    ) -> some View {
        Group {
            if editing.wrappedValue {
                TextField("", text: draft)
                    .font(DesignTokens.bodyFont)
                    .multilineTextAlignment(.center)
                    .frame(width: DesignTokens.space32 + DesignTokens.space16)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        commit(draft.wrappedValue)
                        editing.wrappedValue = false
                    }
                    .onExitCommand { editing.wrappedValue = false }
            } else {
                Button {
                    draft.wrappedValue = String(shell.transpose)
                    editing.wrappedValue = true
                } label: {
                    Text(text)
                        .font(DesignTokens.bodyFont)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .frame(minWidth: DesignTokens.space32 + DesignTokens.space16)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private struct StepperButton: View {
        let icon: String
        let label: String
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: DesignTokens.toolbarGlyphSize, weight: .semibold))
                    .frame(
                        width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }
}

private struct TransposeCluster: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text(DesignTokens.Copy.transposeLabel)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
            HStack(spacing: DesignTokens.space4) {
                StepperButton(icon: "minus", label: DesignTokens.Copy.stepDown) {
                    Task { await shell.setTranspose(shell.transpose - 1) }
                }
                Group {
                    if editing {
                        TextField("", text: $draft)
                            .font(DesignTokens.bodyFont)
                            .multilineTextAlignment(.center)
                            .frame(width: DesignTokens.space32 + DesignTokens.space16)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if let value = Int(draft.trimmingCharacters(in: .whitespaces)) {
                                    Task { await shell.setTranspose(value) }
                                }
                                editing = false
                            }
                            .onExitCommand { editing = false }
                    } else {
                        Button {
                            draft = signed(shell.transpose)
                            editing = true
                        } label: {
                            Text(signed(shell.transpose))
                                .font(DesignTokens.bodyFont)
                                .fontWeight(.semibold)
                                .monospacedDigit()
                                .frame(minWidth: DesignTokens.space32 + DesignTokens.space16)
                        }
                        .buttonStyle(.plain)
                    }
                }
                StepperButton(icon: "plus", label: DesignTokens.Copy.stepUp) {
                    Task { await shell.setTranspose(shell.transpose + 1) }
                }
            }
        }
        .tip(DesignTokens.Copy.transposeTip)
        .accessibilityElement(children: .contain)
    }

    private func signed(_ value: Int) -> String {
        value > 0 ? "+\(value)" : "\(value)"
    }

    private struct StepperButton: View {
        let icon: String
        let label: String
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: DesignTokens.toolbarGlyphSize, weight: .semibold))
                    .frame(
                        width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }
}

private struct LoopButton: View {
    @Environment(PlayerViewModel.self) private var shell

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Text(DesignTokens.Copy.loopLabel)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
            TipIconButton(
                icon: shell.loopMode != .off ? "repeat.circle.fill" : "repeat.circle",
                label: DesignTokens.Copy.loopLabel, tip: DesignTokens.Copy.loopLabel,
                selected: shell.loopMode != .off
            ) {
                Task { await shell.toggleLoop() }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct TransportRow: View {
    @Environment(PlayerViewModel.self) private var shell
    var body: some View {
        HStack(spacing: DesignTokens.space12) {
            Spacer(minLength: 0)
            TipIconButton(
                icon: "backward.fill", label: DesignTokens.Copy.previous,
                tip: DesignTokens.Copy.previous, size: .secondary,
                disabled: !shell.canStep
            ) {
                Task { await shell.stepPrevious() }
            }
            TipIconButton(
                icon: shell.isPlaying ? "pause.fill" : "play.fill",
                label: shell.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play,
                tip: shell.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play,
                size: .primary, disabled: !shell.hasSong
            ) {
                Task { await shell.togglePlay() }
            }
            TipIconButton(
                icon: "forward.fill", label: DesignTokens.Copy.next,
                tip: DesignTokens.Copy.next, size: .secondary,
                disabled: !shell.canStep
            ) {
                Task { await shell.stepNext() }
            }
            TipIconButton(
                icon: "stop.fill", label: DesignTokens.Copy.stop,
                tip: DesignTokens.Copy.stop, size: .secondary,
                disabled: !shell.hasSong
            ) {
                Task { await shell.stop() }
            }
            Spacer(minLength: 0)
        }
    }

}
