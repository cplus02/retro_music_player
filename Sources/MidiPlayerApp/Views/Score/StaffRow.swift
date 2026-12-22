// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

struct StaffState {
    let row: ScoreLayoutModel.Row
    let muted, solo, quiet, playing: Bool
    let sources: [(port: UInt8, channel: UInt8)]

    /// Stable fallback name (the live preset name is rendered by StaffIdentity,
    /// so this struct does not depend on the 30 Hz telemetry snapshot).
    var nameFallback: String { Self.displayName(part: row.part, live: nil, playing: false) }

    /// Shared channel-name rule for the GUI staff row and the
    /// CLI/telemetry `channel list` rows (`PlayerControlService.channelRows`):
    /// MT-32 song patch/timbre names win over the ROM-default label, generic
    /// live names (`Program N`, e.g. FM backends without a catalog) fall back
    /// to the score part, and a live name only overrides the part while
    /// playing (or when its program matches the part, or there is no part).
    static func displayName(
        part: ScorePart?, live: ChannelTelemetrySnapshot?, playing: Bool
    ) -> String {
        // Keep the raw ten-byte MT-32 name in the score; hide only repeated end padding.
        func displayTimbre(_ raw: String) -> String {
            guard raw.hasSuffix("--") else { return raw }
            var name = raw
            while name.last == "-" { name.removeLast() }
            return name.isEmpty ? raw : name
        }
        if let live, let songName = part?.programNames[live.program] {
            return displayTimbre(songName)
        }
        if let live,
            !live.presetName.hasPrefix("Program ")
                && (playing || part == nil || live.program == part?.program)
        {
            return live.presetName
        }
        if let part, part.programNames[part.program] == part.presetName {
            return displayTimbre(part.presetName)
        }
        return part?.presetName ?? live?.presetName ?? DesignTokens.Copy.unknownValue
    }

    static func displayName(
        row: ScoreLayoutModel.Row, live: ChannelTelemetrySnapshot?, playing: Bool
    ) -> String {
        displayName(part: row.part, live: live, playing: playing)
    }

    static func meter(_ peak: Float) -> CGFloat {
        guard peak > 0, peak.isFinite else { return 0 }
        return min(1, max(0, 1 + 20 * log10(Double(peak)) / DesignTokens.Score.meterRange))
    }

    static func voice(
        _ channel: UInt8, _ name: String, muted: Bool, solo: Bool, quiet: Bool, sounding: Bool
    ) -> String {
        let state =
            muted
            ? L10n.tr("score.muted")
            : quiet
                ? L10n.tr("ui.05961d9c3c")
                : sounding ? L10n.tr("ui.40cb7cb502") : L10n.tr("ui.88d5ec9a76")
        return L10n.tr("ui.b6dc9b99b9", "\(Int(channel)+1)", "\(name)")
            + (solo ? L10n.tr("ui.7aef0cd4d6") : "") + state
    }

    var label: String {
        Self.voice(
            row.id.channel, nameFallback, muted: muted, solo: solo, quiet: quiet,
            sounding: playing)
    }

    @MainActor init(
        _ row: ScoreLayoutModel.Row, playing: Bool, mutedSources: Set<UInt16>,
        soloedSources: Set<UInt16>, sources: [(port: UInt8, channel: UInt8)]
    ) {
        self.row = row
        self.playing = playing
        self.sources = sources
        self.muted =
            sources.isEmpty
            ? mutedSources.contains(row.id.packed)
            : sources.allSatisfy {
                mutedSources.contains(UInt16($0.port) << 8 | UInt16($0.channel))
            }
        self.solo =
            sources.isEmpty
            ? soloedSources.contains(row.id.packed)
            : sources.contains { soloedSources.contains(UInt16($0.port) << 8 | UInt16($0.channel)) }
        self.quiet = muted || (!soloedSources.isEmpty && !solo)
    }
}

struct StaffRow: View {
    typealias S = DesignTokens.Score
    @Environment(PlayerViewModel.self) private var vm
    @Environment(\.colorSchemeContrast) private var contrast
    let state: StaffState
    let select: () -> Void
    @State private var busy = false

    /// 靜音／未獨奏時只淡化名稱與音量表。不可對整列（含 M/S 按鈕）套用透明度：
    /// macOS 上低透明度的視圖收不到點擊，會導致靜音後無法再按 M 取消。
    private var dim: Double { state.quiet ? S.quiet : 1 }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                StaffIdentity(
                    row: state.row, playing: state.playing, dim: dim,
                    muted: state.muted, solo: state.solo, quiet: state.quiet
                )
            }.buttonStyle(.plain)
            Spacer(minLength: 0)
            HStack(spacing: DesignTokens.space4) {
                StaffMeter(row: state.row, playing: state.playing, dim: dim)
                toggle(true)
                toggle(false)
            }.frame(width: S.controls)
        }.padding(.leading, S.groupWidth)
    }

    /// Mixer-style M/S keys (item 14): 20x16 rounded rects, amber/green fills.
    private func toggle(_ mute: Bool) -> some View {
        let on = mute ? state.muted : state.solo
        let title = mute ? L10n.tr("copy.mute") : L10n.tr("ui.75d966e7e9")
        return Button {
            busy = true
            Task {
                defer { busy = false }
                var sources = state.row.key.flatMap { vm.staffChannels[$0]?.sourceChannels } ?? []
                if sources.isEmpty { sources = [(state.row.id.port, state.row.id.channel)] }
                let revision = vm.scoreRevision
                for source in sources {
                    guard vm.scoreRevision == revision else { return }
                    if mute {
                        await vm.transport.setMute(
                            sourcePort: source.port, sourceChannel: source.channel, muted: !on)
                    } else {
                        await vm.transport.setSolo(
                            sourcePort: source.port, sourceChannel: source.channel, soloed: !on)
                    }
                }
            }
        } label: {
            Text(mute ? "M" : "S").font(DesignTokens.auxFont.bold())
                .foregroundStyle(on ? Color.black : .primary)
                .frame(width: 20, height: 16)
                .background(
                    on ? (mute ? DesignTokens.accentAmber : Color.green) : .clear,
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(
                            Color.primary.opacity(contrast == .increased ? 1 : 0.4), lineWidth: 1)
                }
                .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                .contentShape(
                    Rectangle())
        }.buttonStyle(.plain).disabled(busy).help(title)
            .accessibilityLabel("\(state.row.id.label) \(title)").accessibilityValue(
                on ? L10n.tr("ui.99529c90ae") : L10n.tr("ui.c56d81678d"))
    }
}

/// Per-frame identity (lamp + name + accessibility label). Only this child
/// reads the 30 Hz channel snapshot; the rest of StaffRow stays stable.
private struct StaffIdentity: View {
    @State private var hovering = false
    typealias S = DesignTokens.Score
    @Environment(PlayerViewModel.self) private var vm
    @Environment(\.colorSchemeContrast) private var contrast
    let row: ScoreLayoutModel.Row
    let playing: Bool
    let dim: Double
    let muted: Bool
    let solo: Bool
    let quiet: Bool

    var body: some View {
        let live = row.key.flatMap { vm.staffChannels[$0] }
        let sounding =
            playing && (live?.activeMaskLo != 0 || live?.activeMaskHi != 0) && live != nil
        let name = StaffState.displayName(row: row, live: live, playing: playing)
        let effects = ChannelEffects.rows(live)
        let custom = ChannelEffects.customPresetRow(live, vm: vm)
        let details = ([custom].compactMap { $0 } + effects)
            .map { "\($0.label): \($0.value)" }.joined(separator: "\n")
        let help = details.isEmpty ? name : name + "\n" + details
        // Lamp X and name X never depend on the text, so program changes cannot shift them.
        HStack(spacing: DesignTokens.space4) {
            Circle()
                .fill(
                    sounding
                        ? (contrast == .increased ? Color.blue : S.voiceLampActive)
                        : Color.primary.opacity(S.quiet)
                )
                .frame(width: S.voiceLampSize, height: S.voiceLampSize)
                .shadow(
                    color: sounding && contrast != .increased
                        ? S.voiceLampActive.opacity(0.6) : .clear, radius: 3
                )
                .frame(width: S.voiceLampSlotWidth, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                // Item 15: 12pt medium name; Ch label in 10pt monospaced secondary.
                Text(name).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.tail)
                StaffChannelBadges(id: row.id, custom: custom != nil, effects: !effects.isEmpty)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.trailing, 6).frame(width: S.nameWidth, alignment: .leading)
            .opacity(dim)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .anchorPreference(key: StaffHint.self, value: .bounds) { anchor in
                hovering ? StaffHint(text: help, bounds: anchor) : nil
            }
            .accessibilityElement(children: .ignore)
            .accessibilityValue(details)
            .accessibilityLabel(
                StaffState.voice(
                    row.id.channel, name, muted: muted, solo: solo, quiet: quiet, sounding: sounding
                )
            )
    }
}

/// Reserve separate slots for both markers. At 16 ports the long label
/// plus both markers would exceed the 96 pt text column.
struct StaffChannelBadges: View {
    let id: StaffID
    let custom: Bool
    let effects: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 4) {
            let label = custom && effects
                ? String(format: "Ch%02d P%d", Int(id.channel) + 1, Int(id.port) + 1) : id.label
            Text(verbatim: label)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(contrast == .increased ? Color.primary : .secondary)
            if custom {
                Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.orange)
                    .frame(width: 14)
            }
            if effects {
                Text(verbatim: "FX").font(.system(size: 9, weight: .bold))
                    .frame(width: 20).background(.tint.opacity(0.2), in: Capsule())
            }
        }.lineLimit(1).fixedSize()
    }
}

/// Present at the viewport level so adjacent rows never cover the hint.
struct StaffHint: PreferenceKey {
    let text: String
    let bounds: Anchor<CGRect>
    static var defaultValue: StaffHint? { nil }
    static func reduce(value: inout StaffHint?, nextValue: () -> StaffHint?) {
        if let next = nextValue() { value = next }
    }
}

/// Per-frame 10-segment LED meter only.
private struct StaffMeter: View {
    typealias S = DesignTokens.Score
    @Environment(PlayerViewModel.self) private var vm
    @Environment(\.colorSchemeContrast) private var contrast
    let row: ScoreLayoutModel.Row
    let playing: Bool
    let dim: Double
    /// Peak-hold level (0...10) + expiry for the 10-segment LED meter (item 13).
    @State private var peakHold = 0
    @State private var peakExpiry = Date.distantPast

    private var level: Int {
        let live = row.key.flatMap { vm.staffChannels[$0] }
        let peak = playing ? min(1, max(0, max(live?.peakL ?? 0, live?.peakR ?? 0))) : 0
        return Int((StaffState.meter(peak) * 10).rounded())
    }

    private func ledColor(_ index: Int) -> Color {
        if contrast == .increased { return .primary }
        if index < 6 { return .green }
        if index < 8 { return DesignTokens.accentAmber }
        return .red
    }

    var body: some View {
        // 10 segments: 0-6 green, 7-8 amber, 9-10 red.
        HStack(spacing: 1.5) {
            ForEach(0..<10, id: \.self) { i in
                let held = max(level, (peakExpiry > Date() ? peakHold : 0))
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < held ? ledColor(i) : Color.primary.opacity(S.staffInk))
                    .frame(width: (S.meterWidth - 9 * 1.5) / 10, height: DesignTokens.space4)
            }
        }
        .frame(width: S.meterWidth)
        .opacity(dim)
        .accessibilityHidden(true)
        .onChange(of: level) { _, v in
            if v >= peakHold || peakExpiry <= Date() {
                peakHold = v
                peakExpiry = Date().addingTimeInterval(0.3)
            }
        }
    }
}
