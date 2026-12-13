// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

struct BackendPicker: View {
    @Environment(PlayerViewModel.self) private var player
    var body: some View {
        VStack(alignment: .leading) {
            Picker("後端", selection: BackendChoices.binding(player)) { BackendChoices.options(player) }
                .disabled(player.backendChanging)
        }
    }
}

/// Shared by the settings picker and the toolbar menu so both write the same
/// selection. Takes the view model explicitly: toolbar content is hosted by
/// NSToolbar and does not inherit the scene's `.environment(...)` (reading
/// `@Environment(PlayerViewModel.self)` there crashes at launch).
@MainActor
enum BackendChoices {
    static func binding(_ player: PlayerViewModel) -> Binding<String> {
        Binding(get: {
            switch player.backendSelection { case .automatic: "auto"; case .fixed(let id): id.rawValue }
        }, set: { raw in
            let selection: BackendSelection = raw == "auto" ? .automatic : .fixed(BackendID(rawValue: raw) ?? .fluidsynth)
            Task { await player.setBackend(selection) }
        })
    }

    @ViewBuilder static func options(_ player: PlayerViewModel) -> some View {
        Text("自動").tag("auto")
        Text("FluidSynth").tag(BackendID.fluidsynth.rawValue)
        Text("OPL3").tag(BackendID.adlmidi.rawValue)
        Text(mt32Title(player)).tag(BackendID.mt32.rawValue)
        Text("AU（DLS 備援）").tag(BackendID.audiounit.rawValue)
    }

    private static func mt32Title(_ player: PlayerViewModel) -> String {
        if case .active(let set) = player.activeROMReport { return "MT-32 · \(set.controlDescription)" }
        if let first = player.romLibrary.inspection.complete.first { return "MT-32 · \(first.controlDescription)" }
        return "MT-32 · 降級映射模式（無 ROM）"
    }
}

/// Toolbar sound-source switcher: one click opens the list, one click picks.
struct BackendMenu: View {
    let player: PlayerViewModel
    var body: some View {
        Menu {
            Picker("音源", selection: BackendChoices.binding(player)) { BackendChoices.options(player) }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            Label("音源", systemImage: "cable.connector")
        }
        .disabled(player.backendChanging)
        .help("切換音源後端")
    }
}
