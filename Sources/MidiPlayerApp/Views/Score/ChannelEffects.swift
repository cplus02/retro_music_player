// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit

/// Score and inspector share the same destination snapshot, not song-wide flags.
@MainActor enum ChannelEffects {
    private static let chorusNames = ["Chorus 1", "Chorus 2", "Chorus 3", "Chorus 4",
                                      "Feedback Chorus", "Flanger", "Short Delay", "Feedback Delay"]

    static func customPresetRow(_ live: ChannelTelemetrySnapshot?, vm: PlayerViewModel) -> InspectorRowData? {
        let value: String
        switch live?.presetOrigin {
        case .soundFont(let path):
            // Enrichment normally supplies an already classified filename. Also handle
            // relative development paths and absolute paths without exposing directories.
            guard !path.isEmpty else { return nil }
            if path.contains("/") {
                guard path != SettingsStore.bundledGUPath() else { return nil }
                value = URL(fileURLWithPath: path).lastPathComponent
            } else {
                value = path
            }
        case .embeddedDLS: value = "DLS · RMI"
        case .customTimbre: value = vm.songMetadata?.mt32SyxBankName ?? "MT-32 · SysEx"
        case nil: return nil
        }
        return .init(label: L10n.tr("ui.87eb3a54d8"), value: value, status: nil, note: nil)
    }

    static func rows(_ live: ChannelTelemetrySnapshot?) -> [InspectorRowData] {
        guard let live else { return [] }
        let fx = live.effects
        var result: [InspectorRowData] = []
        func add(_ label: String, _ value: String) {
            result.append(.init(label: label, value: value, status: nil, note: nil))
        }
        if let name = live.insertionName { add("EFX", name) }
        if fx.reverbSend > 0, fx.reverbType != .off {
            let type: String = switch fx.reverbType {
            case .room: "Room"
            case .hall: "Hall"
            case .plate: "Plate"
            case .delay: "Delay"
            case .panning: "Panning Delay"
            case .off: ""
            }
            add(L10n.tr("insp.row.reverbSend"), "\(type) · \(fx.reverbSend)")
        }
        if fx.chorusSend > 0 {
            let i = Int(fx.chorusProgram)
            let type = chorusNames.indices.contains(i) ? chorusNames[i] : "Chorus"
            add(L10n.tr("insp.row.chorusSend"), "\(type) · \(fx.chorusSend)")
        }
        if fx.delaySend > 0 { add(L10n.tr("insp.row.delaySend"), String(fx.delaySend)) }
        if fx.eqEnabled { add("EQ", "GS") }
        return result
    }
}
