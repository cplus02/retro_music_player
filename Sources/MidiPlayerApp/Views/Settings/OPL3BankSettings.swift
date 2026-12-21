// SPDX-License-Identifier: GPL-3.0-or-later
// OPL3 bank file picker (user-selected WOPL; empty = bundled DMXOPL3).

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

struct OPL3BankSettings: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("ui.oplBank.title")) {
                    HStack(spacing: DesignTokens.space8) {
                        Text(
                            player.settings.oplBankPath.map {
                                URL(fileURLWithPath: $0).lastPathComponent
                            } ?? L10n.tr("ui.oplBank.bundled")
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                        Button(L10n.tr("ui.oplBank.choose")) { chooseBank() }
                        if player.settings.oplBankPath != nil {
                            Button(L10n.tr("ui.oplBank.reset")) {
                                Task { await player.clearOplBank() }
                            }
                        }
                    }
                }
                .help(L10n.tr("ui.oplBank.help"))
            }
            Section {
                Picker(
                    L10n.tr("ui.oplBank.modeTitle"),
                    selection: Binding(
                        get: { player.settings.oplMode },
                        set: { mode in Task { await player.setOplMode(mode) } }
                    )
                ) {
                    Text(L10n.tr("ui.oplBank.modeOriginal")).tag(OPL3Mode.original)
                    Text(L10n.tr("ui.oplBank.modeProfessional")).tag(OPL3Mode.professional)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(player.backendChanging || player.oplModeChanging)
    }

    private func chooseBank() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        if let woplType = UTType(filenameExtension: "wopl") {
            panel.allowedContentTypes = [woplType]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await player.setOplBank(url: url) }
    }
}
