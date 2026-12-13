// SPDX-License-Identifier: GPL-3.0-or-later
// Drawer head: the queue read out like a sound module's song-select LCD
// (slot 03/15, list name + ●, now, NEXT). Same hardware inset + tint as the
// main LCD panel, so the drawer speaks the product's own vernacular.

import SwiftUI

struct LCDSlotStrip: View {
    @Environment(PlayerViewModel.self) private var shell

    var body: some View {
        let q = shell.queue
        let tint = shell.lcdTint.color
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            HStack(alignment: .firstTextBaseline) {
                Text(DesignTokens.Copy.slotReadout(q.currentIndex.map { $0 + 1 }, q.count))
                    .font(.system(size: DesignTokens.lcdSlotSize, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                Spacer(minLength: DesignTokens.space8)
                Text(listName + (q.isDirty ? " ●" : ""))
                    .font(DesignTokens.lcdStatusFont)
                    .foregroundStyle(tint.opacity(DesignTokens.lcdStatusOpacity))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(nowLine)
                .font(DesignTokens.lcdStatusFont)
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: DesignTokens.space8) {
                Text(DesignTokens.Copy.nextUp)
                    .foregroundStyle(tint.opacity(DesignTokens.lcdStatusOpacity))
                Text(nextTitle ?? (shell.queue.shuffleEnabled ? "隨機" : DesignTokens.Copy.unknownValue))
                    .foregroundStyle(tint.opacity(DesignTokens.lcdStatusOpacity))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(DesignTokens.lcdStatusFont)
        }
        .padding(.horizontal, DesignTokens.space12)
        .padding(.vertical, DesignTokens.space8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(.hardwareInset, cornerRadius: DesignTokens.radiusWidget)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var listName: String {
        shell.queue.sourceListName ?? DesignTokens.Copy.unsavedQueue
    }

    private var nowLine: String {
        guard let item = shell.queue.currentItem else { return DesignTokens.Copy.lcdReady }
        return (shell.isPlaying ? "▶ " : "■ ") + item.title
    }

    private var nextTitle: String? {
        let q = shell.queue
        guard let i = q.upcomingIndex, q.queue.indices.contains(i), i != q.currentIndex else { return nil }
        return q.queue[i].title
    }

    private var accessibilityText: String {
        let q = shell.queue
        var parts = ["\(listName)\(q.isDirty ? "，有未儲存修改" : "")"]
        if let cur = q.currentIndex, let item = q.currentItem {
            parts.append("第 \(cur + 1) 首，共 \(q.count) 首：\(item.title)")
        } else {
            parts.append("佇列 \(q.count) 首")
        }
        if let next = nextTitle { parts.append("下一首：\(next)") }
        return parts.joined(separator: "，")
    }
}
