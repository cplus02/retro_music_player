// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct DiagnosticsView: View {
    @Environment(PlayerViewModel.self) private var player
    var body: some View {
        DisclosureGroup("診斷（\(player.fileWarningCount) 個警告）") {
            let fallbacks = player.diagnostics.filter { $0.code == .presetFallback }.count
            Text("Preset 降級：\(fallbacks) 次")
            ForEach(Array(player.transport.loopRanges.enumerated()), id: \.offset) { index, range in
                if range.enabled {
                    Text("段落 \(index + 1)：Loop \(range.startTick)–\(range.endTick) tick")
                }
            }
            if player.diagnostics.isEmpty { Text("沒有診斷訊息").foregroundStyle(.secondary) }
            ForEach(Array(player.diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                Text(diagnostic.message).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
