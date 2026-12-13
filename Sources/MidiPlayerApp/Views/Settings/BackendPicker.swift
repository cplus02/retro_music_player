// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

struct BackendPicker: View {
    @Environment(PlayerViewModel.self) private var player
    var body: some View {
        VStack(alignment: .leading) {
            Picker("後端", selection: Binding(get: {
                switch player.backendSelection { case .automatic: "auto"; case .fixed(let id): id.rawValue }
            }, set: { raw in
                let selection: BackendSelection = raw == "auto" ? .automatic : .fixed(BackendID(rawValue: raw) ?? .fluidsynth)
                Task { await player.setBackend(selection) }
            })) {
                Text("自動").tag("auto")
                Text("FluidSynth").tag(BackendID.fluidsynth.rawValue)
                Text("OPL3").tag(BackendID.adlmidi.rawValue)
                Text(mt32Title).tag(BackendID.mt32.rawValue)
                Text("AU（DLS 備援）").tag(BackendID.audiounit.rawValue)
            }
            .disabled(player.backendChanging)
        }
    }
    private var mt32Title: String {
        if case .active(let set) = player.activeROMReport { return "MT-32 · \(set.controlDescription)" }
        if let first = player.romLibrary.inspection.complete.first { return "MT-32 · \(first.controlDescription)" }
        return "MT-32 · 降級映射模式（無 ROM）"
    }
}
