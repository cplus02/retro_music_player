// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// 加入播放清單 ▸ existing lists, then 新建播放清單並加入….
/// Stateless: callers supply the summaries and the add/create actions.
struct AddToPlaylistMenu: View {
    let items: [PlaylistItem]
    var excluding: UUID? = nil
    var title: String = L10n.tr("ui.8c529dd3d7")
    let targets: [PlaylistSummary]
    let onAdd: ([PlaylistItem], UUID) -> Void
    let onCreate: ([PlaylistItem]) -> Void

    var body: some View {
        if !items.isEmpty {
            let filtered = targets.filter {
                $0.id != excluding && !$0.isUnreadable && !$0.needsUpdate
            }
            Menu(title) {
                ForEach(filtered, id: \.id) { summary in
                    Button(summary.name) { onAdd(items, summary.id) }
                }
                if !filtered.isEmpty { Divider() }
                Button(L10n.tr("ui.4abaae5f3f")) { onCreate(items) }
            }
        }
    }
}
