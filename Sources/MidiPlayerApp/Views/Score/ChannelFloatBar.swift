// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

/// Docked channel strip (item 16): lives at the score bottom and reserves
/// layout space instead of overlaying notes. Dismiss by re-tapping the row
/// or Esc (handled by ScoreView).
struct ChannelFloatBar: View {
    @Environment(PlayerViewModel.self) private var vm
    let state: StaffState
    let close: () -> Void
    static func fallback(_ info: PresetFallbackInfo?) -> String? {
        guard let info,
            info.requestedCC0 ?? 0 != info.appliedBank || info.requestedCC32 ?? 0 != 0
                || info.requestedProgram != info.appliedProgram
        else { return nil }
        let msb = info.requestedCC0.map(String.init) ?? "–"
        let lsb = info.requestedCC32.map(String.init) ?? "–"
        return L10n.tr("ui.b1070f3c8f", "\(msb)", "\(lsb)", "\(info.appliedBank)")
    }
    static func routes(_ sources: [(port: UInt8, channel: UInt8)], to id: StaffID) -> String? {
        guard
            sources.count > 1
                || sources.contains(where: { $0.port != id.port || $0.channel != id.channel })
        else { return nil }
        return L10n.tr("ui.20430de88e")
            + sources.map { "P\(Int($0.port)+1) Ch \(Int($0.channel)+1)" }.joined(separator: L10n.tr("format.separator"))
    }

    /// Thin value bar (items: Volume / Reverb / Chorus, 0...127).
    private func bar(value: UInt8, tint: Color) -> some View {
        GeometryReader { geo in
            Capsule().fill(Color.primary.opacity(0.15))
                .overlay(alignment: .leading) {
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * min(1, CGFloat(value) / 127))
                }
        }.frame(width: 72, height: 4)
    }

    /// Pan scale (item 17): centered mark, L on the left, R on the right.
    private func panScale(value: UInt8) -> some View {
        GeometryReader { geo in
            ZStack {
                Capsule().fill(Color.primary.opacity(0.15))
                Rectangle().fill(Color.primary.opacity(0.5)).frame(width: 1)
                Circle().fill(DesignTokens.accentAmber).frame(width: 6, height: 6)
                    .offset(x: (CGFloat(value) / 127 - 0.5) * (geo.size.width - 8))
            }
        }.frame(width: 72, height: 10)
    }

    /// Pitch-bend pointer (item 17): center-zero bidirectional needle.
    private func bendPointer(value: Int) -> some View {
        let f = min(1, max(-1, CGFloat(value) / 8192))
        return GeometryReader { geo in
            ZStack {
                Capsule().fill(Color.primary.opacity(0.15))
                Rectangle().fill(Color.primary.opacity(0.5)).frame(width: 1)
                Rectangle().fill(DesignTokens.accentAmber)
                    .frame(width: max(2, abs(f) * (geo.size.width / 2 - 2)), height: 3)
                    .offset(x: (f >= 0 ? 1 : -1) * abs(f) * (geo.size.width / 4))
            }
        }.frame(width: 72, height: 8)
    }

    var body: some View {
        let live = state.row.key.flatMap { vm.staffChannels[$0] }
        HStack(spacing: DesignTokens.space16) {
            VStack(alignment: .leading, spacing: DesignTokens.space4) {
                if let c = live {
                    HStack(spacing: DesignTokens.space12) {
                        Text(state.row.id.label)
                        Text(
                            StaffState.displayName(row: state.row, live: c, playing: state.playing)
                        )
                        .lineLimit(1)
                        Text("Bank \(c.bankMSB)/\(c.bankLSB)").monospacedDigit()
                            .frame(width: 100, alignment: .trailing)
                        Text("Prog \(Int(c.program) + 1)").monospacedDigit()
                            .frame(width: 68, alignment: .trailing)
                    }.bold()
                    HStack(spacing: DesignTokens.space12) {
                        HStack(spacing: 4) {
                            Text("Vol").font(DesignTokens.auxFont).foregroundStyle(.secondary)
                            bar(value: c.volume, tint: .green)
                            Text(String(c.volume)).monospacedDigit().font(DesignTokens.auxFont)
                                .frame(width: 24, alignment: .trailing)
                        }
                        HStack(spacing: 4) {
                            Text("Rev").font(DesignTokens.auxFont).foregroundStyle(.secondary)
                            bar(value: c.reverbSend, tint: DesignTokens.accentAmber)
                            Text(String(c.reverbSend)).monospacedDigit().font(DesignTokens.auxFont)
                                .frame(width: 24, alignment: .trailing)
                        }
                        HStack(spacing: 4) {
                            Text("Cho").font(DesignTokens.auxFont).foregroundStyle(.secondary)
                            bar(value: c.chorusSend, tint: .blue)
                            Text(String(c.chorusSend)).monospacedDigit().font(DesignTokens.auxFont)
                                .frame(width: 24, alignment: .trailing)
                        }
                        HStack(spacing: 4) {
                            Text("Pan").font(DesignTokens.auxFont).foregroundStyle(.secondary)
                            panScale(value: c.pan)
                            Text(panText(c.pan)).monospacedDigit().font(DesignTokens.auxFont)
                                .frame(width: 28, alignment: .trailing)
                        }
                        HStack(spacing: 4) {
                            Text("Bend").font(DesignTokens.auxFont).foregroundStyle(.secondary)
                            bendPointer(value: Int(c.pitchBend) - 8192)
                            Text(String(Int(c.pitchBend) - 8192)).monospacedDigit().font(
                                DesignTokens.auxFont
                            )
                            .frame(width: 42, alignment: .trailing)
                        }
                    }
                    if let route = Self.routes(c.sourceChannels, to: state.row.id) {
                        Text(route).font(DesignTokens.auxFont)
                    }
                    if let hint = Self.fallback(c.lastFallback) {
                        Text(hint).font(DesignTokens.auxFont)
                    }
                } else {
                    Text("\(state.row.id.label)   \(state.nameFallback)").lineLimit(1)
                }
            }.font(DesignTokens.bodyFont)
            Spacer(minLength: 0)
            TipIconButton(icon: "xmark", label: L10n.tr("ui.8708454cb5"), tip: L10n.tr("ui.8708454cb5"), action: close)
        }.padding(.horizontal, DesignTokens.space16).padding(.vertical, DesignTokens.space8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: DesignTokens.radiusWidget))
    }

    private func panText(_ v: UInt8) -> String {
        if v == 64 { return "C" }
        return v < 64 ? "L\(Int(64 - v))" : "R\(Int(v - 64))"
    }
}
