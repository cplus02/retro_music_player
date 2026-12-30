// SPDX-License-Identifier: GPL-3.0-or-later
// 合成器格式徽章：所有曲目列共用同一組外觀，曲目旁只顯示這一個徽章。
// 播放清單模式無指定音源時維持原樣：只指定規格是圖釘＋原規格圖示＋名稱，
// 全自動只有原規格圖示＋名稱。待播清單（佇列模式）無指定音源時不論
// 全自動或只指定規格，都只顯示原規格圖示（category.symbolName）一個
// 圖示，無文字、無圖釘，手動指定以既有琥珀色區分。指定播放音源時
// 不論有無規格指定，播放清單／音源分類只顯示 music.note＋裝置名，
// 待播清單只顯示 music.note 一個圖示；完整文字保留在 hover 與 VoiceOver。
// Apple HIG Icons 強調單一圖示表達單一概念、與相鄰文字權重一致、
// 細節不過載，待播窄欄因此只用一個圖示，不以文字、裝置名或省略號佔位。

import MidiEngineKit
import SwiftUI

/// 逐曲指定的播放音源（呈現值）：`id` 是穩定識別，`name` 是解析後的
/// 顯示名。`isAvailable` 表示 id 仍在可用清單內；失效的指定仍依 id
/// 還原名稱並標示為「指定」— 那是當初的指定，不是實際播放中的音源。
public struct SpecifiedPlaybackSource: Equatable {
    public let id: String
    public let name: String
    public let isAvailable: Bool

    public init(id: String, name: String, isAvailable: Bool) {
        self.id = id
        self.name = name
        self.isAvailable = isAvailable
    }

    /// 完整說明文字（截斷時的 hover 提示同用它）。
    var helpText: String {
        L10n.tr("playbackSource.specified", name)
    }

    /// 併入整列無障礙標籤的片段（含語言慣用的前導標點）。
    var accessibilityFragment: String {
        L10n.tr("playbackSource.specifiedFragment", name)
    }
}

enum PlaybackSourcePresentation {
    /// 把逐曲指定的 id 解析成呈現值；nil／空字串表示自動（跟隨全域）。
    static func specified(
        id: String?, among options: [PlaybackSourceOption]
    ) -> SpecifiedPlaybackSource? {
        guard let id, !id.isEmpty else { return nil }
        if let option = options.first(where: { $0.id == id }) {
            return SpecifiedPlaybackSource(id: id, name: option.name, isAvailable: true)
        }
        return SpecifiedPlaybackSource(id: id, name: derivedName(forID: id), isAvailable: false)
    }

    /// 清單外的 id 如何還原顯示名（不掃描、不讀檔）：
    /// `emu88:<機型>` 查機型名稱表、`mt32:<機型>` 用機型 ID 原文、
    /// 一般後端 rawValue 用其選單名稱，其餘原文顯示。
    static func derivedName(forID sourceID: String) -> String {
        if sourceID.hasPrefix("emu88:") {
            let model = String(sourceID.dropFirst("emu88:".count))
            return model.isEmpty ? sourceID : RolandROM.name(model)
        }
        if sourceID.hasPrefix("mt32:") {
            let machine = String(sourceID.dropFirst("mt32:".count))
            return machine.isEmpty ? sourceID : machine
        }
        if let backend = BackendID(rawValue: sourceID),
            let title = backend.descriptor.menuTitle
        {
            return title
        }
        return sourceID
    }
}

/// 徽章的畫面模式：播放清單、音源分類與搜尋結果屬播放清單模式，
/// 待播清單屬佇列模式。
enum TrackFormatBadgeDisplayMode: Equatable {
    case playlist
    case queue
}

/// 共用徽章的呈現值：曲目旁只顯示這一組徽章。
/// 規格詞來自指定規格（`specifiedStandard`）或辨識分類（`category`），
/// 絕不從指定播放音源的機型推測（例如指定了 SC-88Pro，規格詞不會因此變成 GS）。
/// 指定音源的畫面只剩音符（播放清單模式再加裝置名）；佇列模式無指定
/// 音源時畫面只剩原規格圖示、沒有規格詞（手動指定以琥珀色區分）。
/// 規格詞仍保留在 hover 與 VoiceOver 的說明中，不必與畫面文字逐字相同。
struct TrackFormatBadgePresentation: Equatable {
    /// 實際分類（有指定規格時以指定規格對應的分類為準）。
    let category: SynthCategory
    let specifiedStandard: MIDIStandard?
    let specifiedSourceName: String?
    let displayMode: TrackFormatBadgeDisplayMode

    /// 任一種指定是否存在（決定徽章的醒目色，不再等於畫面有圖釘；
    /// 佇列模式只指定規格時畫面無圖釘，但圖示仍以琥珀色顯示）。
    var isSpecified: Bool { specifiedStandard != nil || specifiedSourceName != nil }

    /// 畫面是否顯示圖釘：只有播放清單模式、只指定規格且無指定音源時
    /// 才有一個圖釘；指定音源時不顯示圖釘（不論有無規格指定），佇列
    /// 模式不論有無規格指定也都不顯示圖釘。
    var isPinned: Bool {
        displayMode == .playlist && specifiedSourceName == nil && specifiedStandard != nil
    }
    var pinCount: Int { isPinned ? 1 : 0 }

    /// 規格詞：指定規格優先，否則辨識分類。播放清單模式無指定音源時
    /// 是畫面文字；佇列模式無指定音源時畫面不顯示它（只顯示規格圖示），
    /// 指定音源時畫面也不顯示它，只供 hover 與 VoiceOver 說明。
    var specText: String { category.title }

    /// 規格圖示：維持原 category 圖示（category.symbolName）。
    /// 指定音源時畫面不顯示它，只顯示 music.note；佇列模式無指定
    /// 音源時它是畫面上唯一的圖示。
    var specSymbolName: String { category.symbolName }

    /// 畫面是否顯示規格圖示＋名稱：只有播放清單模式且無指定音源時
    /// 才顯示；佇列模式無指定音源時改顯示單一規格圖示（見
    /// `showsQueueCategoryIcon`），不顯示規格名稱。
    var showsStandardBadge: Bool {
        displayMode == .playlist && specifiedSourceName == nil
    }

    /// 佇列模式無指定音源時（全自動或只指定規格）是否只顯示原
    /// category.symbolName 單一圖示：無文字、無圖釘；只指定規格仍由
    /// `isSpecified` 的既有琥珀色與全自動區分。
    var showsQueueCategoryIcon: Bool {
        displayMode == .queue && specifiedSourceName == nil
    }

    /// 是否顯示音符（music.note）：只有指定播放音源時才有，
    /// 只指定規格與全自動都沒有音符。
    var showsSourceNote: Bool { specifiedSourceName != nil }

    /// 畫面上可見的裝置名：只有播放清單模式顯示；佇列模式不顯示
    /// 名稱或省略號，只顯示音符，完整名稱保留在 hover 與 VoiceOver。
    var visibleSourceName: String? {
        displayMode == .playlist ? specifiedSourceName : nil
    }

    /// 畫面圖示序列：指定音源時只有 music.note；播放清單模式無指定
    /// 音源時維持原樣（只指定規格加一個圖釘，其餘只有原規格圖示）；
    /// 佇列模式無指定音源時不論自動或手動指定都只有原規格圖示。
    var iconNames: [String] {
        if specifiedSourceName != nil { return ["music.note"] }
        if displayMode == .queue { return [category.symbolName] }
        return isPinned
            ? ["pin.fill", category.symbolName] : [category.symbolName]
    }

    /// 畫面可見文字摘要（♪ 代表畫面上的 music.note 圖示）：
    /// 播放清單模式無指定音源時只有規格詞，佇列模式無指定音源時
    /// 只顯示規格圖示故無可見文字；指定音源時播放清單模式是
    /// 「♪ 裝置名」，佇列模式只有「♪」。
    var visibleText: String {
        if specifiedSourceName != nil {
            return visibleSourceName.map { "♪ \($0)" } ?? "♪"
        }
        return displayMode == .queue ? "" : specText
    }

    /// 併入整列無障礙標籤的片段（含語言慣用的前導標點）；全自動時為空。
    /// 兩種指定各自說明指定成因，不因其一存在而吞掉另一；裝置名用
    /// 完整名稱，不因畫面省略而截斷。
    var accessibilityFragment: String {
        var fragment = ""
        if let specifiedStandard {
            fragment +=
                L10n.tr("format.separator")
                + L10n.tr(
                    "ui.1310a8bff3", "\(displayName(for: specifiedStandard))")
        }
        if let specifiedSourceName {
            fragment += L10n.tr("playbackSource.specifiedFragment", specifiedSourceName)
        }
        return fragment
    }

    /// 徽章單獨的無障礙標籤：規格詞加上指定成因片段（含完整裝置名）。
    var accessibilityText: String { specText + accessibilityFragment }

    /// Hover 說明：指定規格說明（無指定時退回分類說明）與指定播放音源
    /// 說明分行列出；兩種指定都沒有時只有分類說明。
    var helpText: String {
        var lines: [String] = []
        if let specifiedStandard {
            lines.append(L10n.tr("ui.1310a8bff3", "\(displayName(for: specifiedStandard))"))
        } else {
            lines.append(category.detail)
        }
        if let specifiedSourceName {
            lines.append(L10n.tr("playbackSource.specified", specifiedSourceName))
        }
        return lines.joined(separator: "\n")
    }

    static func make(
        category: SynthCategory, chosenStandard: MIDIStandard?,
        specifiedPlaybackSource: SpecifiedPlaybackSource?,
        displayMode: TrackFormatBadgeDisplayMode = .playlist
    ) -> TrackFormatBadgePresentation {
        // 有指定規格時，規格詞與圖示跟隨指定規格；指定音源只提供名稱，
        // 不參與規格詞的推導。畫面模式決定裝置名、圖釘與文字是否上畫面
        // （佇列模式無指定音源時只顯示原規格圖示）。
        let effectiveCategory: SynthCategory
        if let chosenStandard {
            let parsed = SynthCategory.parse(chosenStandard.rawValue)
            effectiveCategory = parsed != .unidentified ? parsed : category
        } else {
            effectiveCategory = category
        }
        return TrackFormatBadgePresentation(
            category: effectiveCategory, specifiedStandard: chosenStandard,
            specifiedSourceName: specifiedPlaybackSource?.name,
            displayMode: displayMode)
    }
}

struct TrackFormatBadge: View {
    let category: SynthCategory
    let chosenStandard: MIDIStandard?
    let specifiedPlaybackSource: SpecifiedPlaybackSource?
    let displayMode: TrackFormatBadgeDisplayMode

    init(
        category: SynthCategory,
        chosenStandard: MIDIStandard?,
        specifiedPlaybackSource: SpecifiedPlaybackSource? = nil,
        displayMode: TrackFormatBadgeDisplayMode = .playlist
    ) {
        self.category = category
        self.chosenStandard = chosenStandard
        self.specifiedPlaybackSource = specifiedPlaybackSource
        self.displayMode = displayMode
    }

    /// 呈現值（測試直接核對圖釘數、規格詞、音源名稱與無障礙文字）。
    var presentation: TrackFormatBadgePresentation {
        TrackFormatBadgePresentation.make(
            category: category, chosenStandard: chosenStandard,
            specifiedPlaybackSource: specifiedPlaybackSource,
            displayMode: displayMode)
    }

    var body: some View {
        let badge = presentation
        return HStack(spacing: 3) {
            if badge.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .accessibilityHidden(true)
            }
            if badge.showsStandardBadge {
                Label(badge.specText, systemImage: badge.category.symbolName)
                    .labelStyle(.titleAndIcon)
            }
            if badge.showsQueueCategoryIcon {
                // 待播清單無指定音源（自動／手動指定規格）：只顯示原
                // category.symbolName 一個圖示，無文字、無圖釘；手動
                // 指定改由外層既有琥珀色區分，規格詞保留在 hover 與
                // VoiceOver（見 accessibilityText／helpText，不變）。
                Image(systemName: badge.category.symbolName)
                    .accessibilityHidden(true)
            }
            if badge.showsSourceNote {
                // 指定音源時畫面只有音符（播放清單模式再加裝置名）：
                // 不顯示圖釘、規格圖示或規格名。佇列模式連裝置名都不上
                // 畫面，沒有文字便不會出現省略號佔位；完整名稱保留在
                // 下方的 hover 與無障礙標籤。播放清單模式窄欄時先截斷
                // 裝置名，完整名稱同樣保留在 hover 與無障礙標籤。
                Image(systemName: "music.note")
                    .accessibilityHidden(true)
                if let visibleSourceName = badge.visibleSourceName {
                    Text(visibleSourceName)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                }
            }
        }
        .font(DesignTokens.auxFont)
        .foregroundStyle(
            badge.isSpecified
                ? DesignTokens.accentAmber : Color.secondary
        )
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(badge.accessibilityText)
        .help(badge.helpText)
    }
}
