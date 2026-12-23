// SPDX-License-Identifier: GPL-3.0-or-later
// Queue row: slot number (the queue is a real sequence), title, duration on
// the right; a missing-file warning on a quiet second line only when present.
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
    /// Per-song standard override pin (nil = automatic). Shown in a
    /// fixed slot so the duration never shifts when it appears.
    let standardOverride: MIDIStandard?
    /// 啟用「跳過短曲」時被標記的短曲整列輕微淡化（目前播放中不淡化）。
    let isSkippedShort: Bool

    public init(
        item: PlaylistItem, index: Int, isCurrent: Bool, isMissing: Bool = false,
        scannedDuration: Double? = nil, standardOverride: MIDIStandard? = nil,
        isSkippedShort: Bool = false
    ) {
        self.scannedDuration = scannedDuration
        self.item = item
        self.index = index
        self.isCurrent = isCurrent
        self.isMissing = isMissing
        self.standardOverride = standardOverride
        self.isSkippedShort = isSkippedShort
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
            // Fixed 12pt slot (invisible while automatic) so the
            // duration at the trailing edge never shifts.
            Image(systemName: "pin.fill")
                .font(.system(size: 8))
                .foregroundStyle(DesignTokens.accentAmber)
                .accessibilityHidden(true)
                .frame(width: 12)
                .opacity(standardOverride != nil ? 1 : 0)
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
        .accessibilityLabel(
            "\(item.title)\(isMissing ? L10n.tr("ui.f8152136f3") : "")\(isCurrent ? L10n.tr("ui.a559b048aa") : "")"
        )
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
