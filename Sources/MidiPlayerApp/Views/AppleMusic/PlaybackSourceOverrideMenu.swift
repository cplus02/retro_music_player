// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// 多選播放音源的選取狀態（純邏輯，與畫面分離以便測試）。
///
/// - 全部相同（單選，或多選且值一致，含全部自動）→ 該值被勾選，`mixed` 為假。
/// - 值不一致（含自動與指定混合）→ `mixed` 為真，不勾任何一列；
///   「恢復自動」仍可一次清除全部指定。
/// - 空選取 → 不勾任何列（沒有可代表的狀態）。
/// - 全部相同但不在可用清單（失效指定）→ 不勾任何可用列、自動也不勾；
///   勾選狀態回復自動仍可清除它（見 `showsRestoreAuto`）。
struct PlaybackSourceMenuState: Equatable {
    let current: String?
    let mixed: Bool
    let isEmpty: Bool

    init(values: [String?]) {
        isEmpty = values.isEmpty
        if let first = values.first, values.allSatisfy({ $0 == first }) {
            current = first
            mixed = false
        } else {
            current = nil
            mixed = !isEmpty
        }
    }

    /// 全部為自動（nil）時才勾自動列。
    var isAutoChecked: Bool {
        !isEmpty && !mixed && current == nil
    }

    /// 有任一指定、或選取混合時才顯示：一次清除全部逐曲指定。
    var showsRestoreAuto: Bool {
        !isEmpty && (mixed || current != nil)
    }

    func isChecked(_ optionID: String) -> Bool {
        !isEmpty && !mixed && current == optionID
    }
}

/// 指定播放音源 ▸（多選批次；不用先播放）。與「指定音源種類」
/// （MIDI 規格）平行並存：自動列在最上、其餘依 `options` 順序，
/// 中間以分隔線分組，並以勾選標示目前狀態（Apple HIG：Menus／
/// Toggled items）；混合選取不勾任何一列。子選單只一層深，
/// 標題用「播放音源」讓人能預期內容。
/// Stateless: callers supply each item's current source and the action.
struct PlaybackSourceOverrideMenu: View {
    let values: [String?]
    let options: [PlaybackSourceOption]
    let onSelect: (String?) -> Void

    var body: some View {
        let state = PlaybackSourceMenuState(values: values)
        Menu {
            Button {
                onSelect(nil)
            } label: {
                if state.isAutoChecked {
                    Label(L10n.tr("SafariSettingsView.automatic"), systemImage: "checkmark")
                } else {
                    Text(L10n.tr("SafariSettingsView.automatic"))
                }
            }
            if state.showsRestoreAuto {
                Button(L10n.tr("ui.017d8cd53e")) { onSelect(nil) }
            }
            Divider()
            ForEach(options) { option in
                Button {
                    onSelect(option.id)
                } label: {
                    if state.isChecked(option.id) {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            Label(L10n.tr("playbackSource.setTitle"), systemImage: "cable.connector")
        }
    }
}
