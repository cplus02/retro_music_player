// SPDX-License-Identifier: GPL-3.0-or-later
// 「在 Finder 顯示」共用按鈕（右鍵選單）。body 只依呼叫端傳入的狀態決定
// 啟用與否；書籤解析與檔案檢查一律在背景執行，選單開啟／重繪時不打磁碟。

import AppKit
import SwiftUI

/// 把清單項目批次解析成可顯示的檔案 URL（背景用，不碰 UI 或共享狀態）。
enum TrackFileReveal {
    /// 依傳入順序回傳仍存在的檔案 URL；遺失者略過，重複 URL 只留第一次。
    static func urls(for items: [PlaylistItem]) -> [URL] {
        var seen = Set<URL>()
        var urls: [URL] = []
        urls.reserveCapacity(items.count)
        for item in items {
            guard let url = BookmarkResolver.resolve(item).url else { continue }
            if seen.insert(url).inserted { urls.append(url) }
        }
        return urls
    }
}

/// 對清單／待播清單選取項目開啟 Finder 選取視窗。
struct RevealTracksInFinderButton: View {
    let items: [PlaylistItem]
    let missingIDs: Set<UUID>

    /// 空清單或全數遺失時沒有可顯示的檔案，按鈕停用（部分遺失仍可用）。
    private var hasRevealableItem: Bool {
        items.contains { !missingIDs.contains($0.id) }
    }

    var body: some View {
        Button(DesignTokens.Copy.revealInFinder) {
            reveal()
        }
        .disabled(!hasRevealableItem)
    }

    /// 解析移到背景執行緒；真正存在檔案才喚起 Finder。
    private func reveal() {
        let items = items
        Task.detached(priority: .userInitiated) {
            let urls = TrackFileReveal.urls(for: items)
            guard !urls.isEmpty else { return }
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        }
    }
}
