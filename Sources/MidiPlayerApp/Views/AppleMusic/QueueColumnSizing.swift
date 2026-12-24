// SPDX-License-Identifier: GPL-3.0-or-later

@MainActor
enum QueueColumnSizing {
    /// 視窗過窄時暫時縮小待播欄，保留主欄 480pt 與分隔線 1pt，不改寫偏好。
    static func width(preferred: Double, available: Double, translation: Double = 0) -> Double {
        let range = SettingsStore.queueColumnWidthRange
        let limit = min(range.upperBound, max(range.lowerBound, available - 480 - 1))
        // 從畫面上的分隔線位置開始拖，不必先拖過被壓縮的距離。
        let visible = min(SettingsStore.clampedQueueColumnWidth(preferred), limit)
        return min(limit, max(range.lowerBound, visible - translation))
    }
}
