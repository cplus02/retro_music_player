// SPDX-License-Identifier: GPL-3.0-or-later
// Queue row: slot number (the queue is a real sequence), title, then the
// synth category badge and duration on the right; a missing-file warning on
// a quiet second line only when present.
// Current track gets an amber bar + speaker in place of its number.

import MidiEngineKit
import SwiftUI

public struct QueueRow: View {
    let item: PlaylistItem
    let index: Int
    let isCurrent: Bool
    let isMissing: Bool
    /// 曲庫背景掃描得到的時長；項目本身沒有時長時用它顯示。
    let scannedDuration: Double?
    /// 背景掃描得到的合成器種類，交給共用的 `TrackFormatBadge` 顯示。
    let category: SynthCategory
    /// Per-song standard override (nil = automatic). Non-nil makes the
    /// category badge amber (no pin icon in queue mode); the badge itself
    /// is always visible.
    let standardOverride: MIDIStandard?
    /// 逐曲指定播放音源（nil = 跟隨全域）。與規格指定共用同一組徽章
    /// （TrackFormatBadge 佇列模式）：指定時只顯示 music.note 一個
    /// 圖示，不顯示圖釘、規格圖示／名稱、裝置名或省略號佔位，完整
    /// 裝置名保留在 hover 與 VoiceOver。無指定音源時（全自動或只
    /// 指定規格）都只顯示原 category.symbolName 一個圖示，無文字、
    /// 無圖釘，只指定規格時以既有琥珀色區分。
    let specifiedPlaybackSource: SpecifiedPlaybackSource?
    /// 啟用「跳過短曲」時被標記的短曲整列輕微淡化（目前播放中不淡化）。
    let isSkippedShort: Bool

    public init(
        item: PlaylistItem, index: Int, isCurrent: Bool, isMissing: Bool = false,
        scannedDuration: Double? = nil, category: SynthCategory = .unidentified,
        standardOverride: MIDIStandard? = nil,
        specifiedPlaybackSource: SpecifiedPlaybackSource? = nil,
        isSkippedShort: Bool = false
    ) {
        self.scannedDuration = scannedDuration
        self.item = item
        self.index = index
        self.isCurrent = isCurrent
        self.isMissing = isMissing
        self.category = category
        self.standardOverride = standardOverride
        self.specifiedPlaybackSource = specifiedPlaybackSource
        self.isSkippedShort = isSkippedShort
    }

    /// 與 TrackFormatBadge 相同畫面模式（佇列模式）的呈現值，整列
    /// 無障礙標籤同用它：畫面只顯示一個圖示（指定音源時 music.note，
    /// 否則原 category.symbolName），但朗讀保留完整裝置名、規格詞與
    /// 指定成因（規格詞只來自指定規格或辨識分類，不從指定音源的
    /// 機型推測）。
    var badgePresentation: TrackFormatBadgePresentation {
        TrackFormatBadgePresentation.make(
            category: category, chosenStandard: standardOverride,
            specifiedPlaybackSource: specifiedPlaybackSource,
            displayMode: .queue)
    }

    /// 整列無障礙標籤（測試直接核對圖釘成因，不靠顏色區分）。
    var combinedAccessibilityLabel: String {
        "\(item.title)\(L10n.tr("format.separator"))\(badgePresentation.specText)\(isMissing ? L10n.tr("ui.f8152136f3") : "")\(isCurrent ? L10n.tr("ui.a559b048aa") : "")\(badgePresentation.accessibilityFragment)"
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.space8) {
            Group {
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(DesignTokens.accentAmber)
                        .accessibilityHidden(true)
                } else {
                    Text("\(index + 1)")
                        .foregroundStyle(Color.secondary)
                }
            }
            .font(DesignTokens.auxFont)
            .monospacedDigit()
            .frame(width: DesignTokens.minHeatSize, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                titleLabel
                if let detail {
                    HStack(spacing: DesignTokens.space4) {
                        if isMissing {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                                .accessibilityHidden(true)
                        }
                        Text(detail)
                    }
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                }
            }
            Spacer(minLength: DesignTokens.space4)
            TrackFormatBadge(
                category: category, chosenStandard: standardOverride,
                specifiedPlaybackSource: specifiedPlaybackSource,
                displayMode: .queue)
            Text(
                (item.durationSec ?? scannedDuration).flatMap {
                    $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
                } ?? "--:--"
            )
            .font(DesignTokens.auxFont)
            .monospacedDigit()
            .foregroundStyle(Color.secondary)
            .frame(width: 44, alignment: .trailing)
        }
        .padding(.vertical, DesignTokens.space4)
        .padding(.trailing, DesignTokens.space4)
        .opacity(isSkippedShort ? 0.45 : 1)
        .overlay(alignment: .leading) {
            if isCurrent {
                Capsule()
                    .fill(DesignTokens.accentAmber)
                    .frame(width: DesignTokens.currentBarWidth)
                    .padding(.vertical, 2)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(combinedAccessibilityLabel)
        .helpIfNotEmpty(missingTip)
    }

    /// 遺失檔案優先顯示「原路徑…可重新連結」；沒有記錄到路徑時退回單純的遺失提示。
    private var missingTip: String {
        guard isMissing else { return "" }
        return item.fallbackPath.isEmpty
            ? DesignTokens.Copy.missingFile
            : DesignTokens.Copy.missingFileTip(path: item.fallbackPath)
    }

    /// Only the playing row scrolls long titles; the rest stay still (no page-wide motion).
    @ViewBuilder private var titleLabel: some View {
        if isCurrent {
            MarqueeLabel(
                text: item.title, font: DesignTokens.bodyFont.weight(.semibold)
            )
            .foregroundStyle(isMissing ? Color.secondary : Color.primary)
            .trackPathHelp(item.fallbackPath)
        } else {
            Text(item.title)
                .font(DesignTokens.bodyFont)
                .foregroundStyle(isMissing ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .trackPathHelp(item.fallbackPath)
        }
    }

    private var detail: String? {
        isMissing ? DesignTokens.Copy.missingFile : nil
    }
}
