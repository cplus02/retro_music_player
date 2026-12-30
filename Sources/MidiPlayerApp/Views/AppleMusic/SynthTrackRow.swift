// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI

/// Category song row: title, source lists + folder, then the one shared
/// track badge and mono duration on the trailing side.
struct SynthTrackRow: View {
    let entry: SynthTrackEntry
    let isMissing: Bool
    let standardOverride: MIDIStandard?
    /// 逐曲指定播放音源（nil = 跟隨全域）。與規格指定共用右側同一組徽章
    /// （TrackFormatBadge 播放清單模式）：指定時只顯示 music.note＋裝置名，
    /// 不顯示圖釘、規格圖示或規格名；不再在左側另畫分類圖示或圖釘。
    let specifiedPlaybackSource: SpecifiedPlaybackSource?

    /// 與 TrackFormatBadge 相同畫面模式（播放清單模式）的呈現值，整列
    /// 無障礙標籤同用它：指定音源時畫面只有音符＋裝置名，但朗讀保留
    /// 完整裝置名與指定成因（規格詞只來自指定規格或辨識分類，不從
    /// 指定音源的機型推測）。
    var badgePresentation: TrackFormatBadgePresentation {
        TrackFormatBadgePresentation.make(
            category: entry.category, chosenStandard: standardOverride,
            specifiedPlaybackSource: specifiedPlaybackSource)
    }

    /// 整列無障礙標籤（測試直接核對圖釘成因，不靠顏色區分）。
    var combinedAccessibilityLabel: String {
        L10n.tr(
            "format.track", entry.item.title, badgePresentation.specText,
            entry.sourceNames.joined(separator: L10n.tr("format.separator")))
            + (isMissing ? L10n.tr("ui.f8152136f3") : "")
            + badgePresentation.accessibilityFragment
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.space8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.title)
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(isMissing ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .trackPathHelp(entry.item.fallbackPath)
                HStack(spacing: DesignTokens.space4) {
                    Text(entry.sourceNames.joined(separator: L10n.tr("format.separator")))
                    Text("·")
                    Text(entry.folderName)
                    if isMissing {
                        Text(DesignTokens.Copy.missingFile)
                    }
                }
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: DesignTokens.space4)
            TrackFormatBadge(
                category: entry.category, chosenStandard: standardOverride,
                specifiedPlaybackSource: specifiedPlaybackSource)
            Text(clock)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.vertical, DesignTokens.space4)
        .padding(.trailing, DesignTokens.space4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(combinedAccessibilityLabel)
    }

    private var clock: String {
        if let seconds = entry.durationSeconds, seconds > 0 {
            return DesignTokens.Copy.formatClock(seconds)
        }
        return "--:--"
    }
}
