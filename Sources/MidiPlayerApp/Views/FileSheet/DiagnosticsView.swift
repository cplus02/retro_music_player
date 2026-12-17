// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct DiagnosticsView: View {
    @Environment(PlayerViewModel.self) private var player
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        DisclosureGroup(L10n.tr("ui.4925b8b122", Int64(player.fileWarningCount))) {
            let fallbacks = player.diagnostics.filter { $0.code == .presetFallback }.count
            Text(L10n.tr("ui.53e2f1513c", "\(fallbacks)"))
            ForEach(Array(player.transport.loopRanges.enumerated()), id: \.offset) { index, range in
                if range.enabled {
                    Text(L10n.tr("ui.e221e2a584", "\(index + 1)", "\(range.startTick)", "\(range.endTick)"))
                }
            }
            if player.diagnostics.isEmpty { Text(L10n.tr("ui.ab217d8886")).foregroundStyle(.secondary) }
            ForEach(Array(player.diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.space8) {
                    Text(diagnostic.displayMessage).frame(maxWidth: .infinity, alignment: .leading)
                    if diagnostic.code == .mu2000ROMFallback || diagnostic.code == .mt32ROMFallback {
                        Button(L10n.tr("ui.d212a02d2b")) {
                            player.settingsScrollTarget = "rom"
                            player.settingsPinned = true
                            openSettings()
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
    }
}
