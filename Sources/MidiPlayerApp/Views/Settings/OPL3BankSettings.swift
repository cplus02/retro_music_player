// SPDX-License-Identifier: GPL-3.0-or-later
// OPL3 bank file picker (user-selected WOPL; empty = bundled fatman).
// Shown only when the sound-source row is OPL3.

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

struct OPL3BankSettings: View {
    @Environment(PlayerViewModel.self) private var player

    static func isVisible(_ player: PlayerViewModel) -> Bool {
        // Visible when the OPL3 menu row is the fixed selection (the row
        // is represented by ymf262 since WP3-1).
        if case .fixed(let id) = player.backendSelection {
            return id.descriptor.menuRowID == .ymf262
        }
        return false
    }

    var body: some View {
        LabeledContent(L10n.tr("ui.oplBank.title")) {
            HStack(spacing: DesignTokens.space8) {
                Text(
                    player.settings.oplBankPath.map {
                        URL(fileURLWithPath: $0).lastPathComponent
                    } ?? L10n.tr("ui.oplBank.bundled"))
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
