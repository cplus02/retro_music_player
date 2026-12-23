// SPDX-License-Identifier: GPL-3.0-or-later
// 曲名 hover 顯示完整檔案路徑（設定 → 一般，預設關閉）。
// 呼叫端只傳入已經在記憶體中的路徑字串；書籤解析與檔案檢查一律不在這裡發生。

import SwiftUI

// A marquee inside a path or missing-file tooltip must not compete with it.
private struct AncestorTooltipKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var tooltipSuppliedByAncestor: Bool {
        get { self[AncestorTooltipKey.self] }
        set { self[AncestorTooltipKey.self] = newValue }
    }
}

private struct TrackPathHoverHelp: ViewModifier {
    @Environment(PlayerViewModel.self) private var shell: PlayerViewModel?
    @Environment(\.tooltipSuppliedByAncestor) private var suppliedByAncestor
    let path: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if !suppliedByAncestor, !path.isEmpty, shell?.settings.showTrackPathOnHover == true {
            content.helpIfNotEmpty(path)
        } else {
            content
        }
    }
}

extension View {
    /// 曲名本身的路徑提示（設定關閉或路徑為空時完全不掛 tooltip）。
    func trackPathHelp(_ path: String) -> some View {
        modifier(TrackPathHoverHelp(path: path))
    }

    @ViewBuilder
    func helpIfNotEmpty(_ text: String) -> some View {
        if text.isEmpty {
            self
        } else {
            environment(\.tooltipSuppliedByAncestor, true)
                .help(text)
        }
    }
}
