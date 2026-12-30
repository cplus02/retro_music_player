// SPDX-License-Identifier: GPL-3.0-or-later
// 逐曲指定播放音源 GUI：選單勾選狀態（自動／混合／失效）、
// id 還原顯示名與標示文字、曲目旁徽章畫面與截斷。指定音源時
// 播放清單／音源分類只顯示 music.note＋裝置名，待播清單只顯示
// music.note；無指定音源時播放清單維持原規格圖示／圖釘，待播清單
// 只顯示原規格圖示一個圖示（手動指定以琥珀色區分）。

import AppKit
import Foundation
import MidiEngineKit
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

private func badgeItem(_ title: String, path: String, duration: Double? = nil) -> PlaylistItem {
    PlaylistItem(
        title: title, bookmark: Data(), fallbackPath: path, durationSec: duration)
}

// MARK: - Menu selection state

@Suite(TraditionalChinese()) struct PlaybackSourceMenuStateTests {
    @Test func singleAutoChecksAutoOnly() {
        let state = PlaybackSourceMenuState(values: [nil])
        #expect(state.isAutoChecked)
        #expect(!state.mixed)
        #expect(!state.showsRestoreAuto)
        #expect(!state.isChecked("fluidsynth"))
    }

    @Test func multiAllAutoChecksAutoOnly() {
        let state = PlaybackSourceMenuState(values: [nil, nil, nil])
        #expect(state.isAutoChecked)
        #expect(!state.mixed)
        #expect(!state.showsRestoreAuto)
    }

    @Test func singleSpecificChecksThatSourceOnly() {
        let state = PlaybackSourceMenuState(values: ["emu88:sc88pro"])
        #expect(state.isChecked("emu88:sc88pro"))
        #expect(!state.isChecked("fluidsynth"))
        #expect(!state.isAutoChecked)
        #expect(!state.mixed)
        #expect(state.showsRestoreAuto)
    }

    @Test func multiSameSpecificChecksThatSourceOnly() {
        let state = PlaybackSourceMenuState(values: ["mt32:mt32_2_04", "mt32:mt32_2_04"])
        #expect(state.isChecked("mt32:mt32_2_04"))
        #expect(!state.isAutoChecked)
        #expect(!state.mixed)
        #expect(state.showsRestoreAuto)
    }

    @Test func mixedAutoAndSpecificChecksNothingButOffersRestore() {
        let state = PlaybackSourceMenuState(values: [nil, "fluidsynth"])
        #expect(state.mixed)
        #expect(!state.isAutoChecked)
        #expect(!state.isChecked("fluidsynth"))
        #expect(state.showsRestoreAuto)
    }

    @Test func mixedTwoSpecificsChecksNothingButOffersRestore() {
        let state = PlaybackSourceMenuState(values: ["fluidsynth", "mt32:mt32_2_04", nil])
        #expect(state.mixed)
        #expect(!state.isAutoChecked)
        #expect(!state.isChecked("fluidsynth"))
        #expect(!state.isChecked("mt32:mt32_2_04"))
        #expect(state.showsRestoreAuto)
    }

    @Test func emptySelectionChecksNothing() {
        let state = PlaybackSourceMenuState(values: [])
        #expect(state.isEmpty)
        #expect(!state.isAutoChecked)
        #expect(!state.mixed)
        #expect(!state.showsRestoreAuto)
        #expect(!state.isChecked("fluidsynth"))
    }

    /// 失效指定（不在可用清單）：狀態上仍是那個指定，但可用列與
    /// 自動列都不勾；「恢復自動」仍能清除它。
    @Test func staleSameSelectionIsNotAutoAndKeepsRestore() {
        let state = PlaybackSourceMenuState(values: ["emu88:gone", "emu88:gone"])
        #expect(state.current == "emu88:gone")
        #expect(state.isChecked("emu88:gone"))
        #expect(!state.isChecked("fluidsynth"))
        #expect(!state.isAutoChecked)
        #expect(!state.mixed)
        #expect(state.showsRestoreAuto)
    }
}

// MARK: - Presentation (id -> badge text)

@Suite(TraditionalChinese()) struct PlaybackSourcePresentationTests {
    private let options = [
        PlaybackSourceOption(id: "emu88:sc88pro", name: "SC-88Pro"),
        PlaybackSourceOption(id: "fluidsynth", name: "GM/GS 音源"),
        PlaybackSourceOption(id: "mt32:mt32_2_04", name: "MT-32 Control v2.04"),
    ]

    @Test func nilAndEmptyMeanAutomatic() {
        #expect(PlaybackSourcePresentation.specified(id: nil, among: options) == nil)
        #expect(PlaybackSourcePresentation.specified(id: "", among: options) == nil)
    }

    @Test func catalogHitUsesOptionNameAndIsAvailable() {
        let specified = PlaybackSourcePresentation.specified(
            id: "emu88:sc88pro", among: options)
        #expect(
            specified
                == SpecifiedPlaybackSource(
                    id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true))
    }

    /// 失效的 emu88 指定：名稱依機型 ID 還原（例 SC-88Pro），
    /// 不退回原文 id，也不假裝是其他音源。
    @Test func staleEmu88DerivesModelName() {
        let specified = PlaybackSourcePresentation.specified(
            id: "emu88:sc88pro", among: [])
        #expect(specified?.name == RolandROM.name("sc88pro"))
        #expect(specified?.name != "emu88:sc88pro")
        #expect(specified?.isAvailable == false)
    }

    @Test func staleMT32KeepsMachineID() {
        let specified = PlaybackSourcePresentation.specified(
            id: "mt32:mt32_2_04", among: [])
        #expect(
            specified
                == SpecifiedPlaybackSource(
                    id: "mt32:mt32_2_04", name: "mt32_2_04", isAvailable: false))
    }

    @Test func bareBackendUsesMenuTitle() {
        #expect(
            PlaybackSourcePresentation.derivedName(forID: "fluidsynth")
                == displayName(for: .fluidsynth))
        #expect(
            PlaybackSourcePresentation.derivedName(forID: "audiounit")
                == BackendID.audiounit.descriptor.menuTitle)
    }

    /// 無選單列的後端／未知 id 原文顯示，不誤標成泛用名稱。
    @Test func bareModelBackendAndUnknownStayVerbatim() {
        #expect(PlaybackSourcePresentation.derivedName(forID: "emu88") == "emu88")
        #expect(PlaybackSourcePresentation.derivedName(forID: "opna") == "opna")
        #expect(PlaybackSourcePresentation.derivedName(forID: "emu88:") == "emu88:")
        #expect(PlaybackSourcePresentation.derivedName(forID: "mt32:") == "mt32:")
    }

    /// 標示一律寫「指定」：就算失效，也只是當初的指定，
    /// 不是實際播放中的音源。
    @Test func helpAndFragmentSaySpecified() throws {
        let specified = try #require(
            PlaybackSourcePresentation.specified(
                id: "emu88:sc88pro", among: []))
        #expect(specified.helpText.hasPrefix("指定播放音源："))
        #expect(specified.helpText.contains(RolandROM.name("sc88pro")))
        #expect(specified.accessibilityFragment.hasPrefix("，指定播放音源："))
        #expect(specified.accessibilityFragment.contains(RolandROM.name("sc88pro")))
    }
}

// MARK: - Badge presentation by display mode

@Suite(TraditionalChinese()) struct PlaybackSourceBadgePresentationTests {
    private var sc88Pro: SpecifiedPlaybackSource {
        SpecifiedPlaybackSource(id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true)
    }

    private func presentation(
        _ category: SynthCategory, _ standard: MIDIStandard?,
        _ source: SpecifiedPlaybackSource?,
        displayMode: TrackFormatBadgeDisplayMode = .playlist
    ) -> TrackFormatBadgePresentation {
        TrackFormatBadgePresentation.make(
            category: category, chosenStandard: standard,
            specifiedPlaybackSource: source, displayMode: displayMode)
    }

    /// 全自動維持原樣：沒有圖釘、沒有音源名稱，只有辨識出的規格詞，
    /// 無障礙標籤也沒有任何「指定」字眼。
    @Test func automaticHasNoPinAndRecognizedStandardOnly() {
        let p = presentation(.gs, nil, nil)
        #expect(p.pinCount == 0)
        #expect(!p.isPinned)
        #expect(p.specText == SynthCategory.gs.title)
        #expect(p.visibleText == SynthCategory.gs.title)
        #expect(p.specifiedSourceName == nil)
        #expect(p.accessibilityFragment.isEmpty)
        #expect(p.accessibilityText == SynthCategory.gs.title)
        #expect(p.helpText == SynthCategory.gs.detail)
        // 全自動維持原樣：只有原分類圖示，沒有圖釘、沒有音符。
        #expect(p.specSymbolName == SynthCategory.gs.symbolName)
        #expect(p.iconNames == [SynthCategory.gs.symbolName])
        #expect(p.showsStandardBadge)
        #expect(p.visibleSourceName == nil)
        #expect(!p.isSpecified)
        #expect(!p.showsSourceNote)
    }

    /// 只指定規格：一個圖釘，規格詞與名稱如常，不出現音源名稱，
    /// 無障礙與 hover 只說明規格指定。
    @Test func standardOnlyHasSinglePinAndNoSource() {
        let p = presentation(.gs, .gs, nil)
        #expect(p.pinCount == 1)
        #expect(p.visibleText == SynthCategory.gs.title)
        #expect(!p.visibleText.contains("SC-88Pro"))
        // 只指定規格：圖釘＋原規格圖示＋名稱，沒有音符。
        #expect(p.specSymbolName == SynthCategory.gs.symbolName)
        #expect(p.iconNames == ["pin.fill", SynthCategory.gs.symbolName])
        #expect(p.showsStandardBadge)
        #expect(p.visibleSourceName == nil)
        #expect(p.isSpecified)
        #expect(!p.showsSourceNote)
        #expect(!p.visibleText.contains("♪"))
        #expect(p.accessibilityFragment.contains("已指定"))
        #expect(p.accessibilityFragment.contains(displayName(for: .gs)))
        #expect(!p.accessibilityFragment.contains("指定播放音源"))
        #expect(p.helpText.contains("已指定"))
        #expect(!p.helpText.contains("指定播放音源"))
    }

    /// 只指定音源（規格是辨識結果）：畫面只剩「♪ SC-88Pro」，沒有圖釘、
    /// 規格圖示或規格名；無障礙與 hover 仍保留完整裝置名，只說明音源
    /// 指定，不誤稱規格也被指定。
    @Test func sourceOnlyShowsNoteAndDeviceNameOnly() {
        let p = presentation(.gs, nil, sc88Pro)
        #expect(p.pinCount == 0)
        #expect(!p.isPinned)
        #expect(p.isSpecified)
        #expect(p.visibleText == "♪ SC-88Pro")
        #expect(p.visibleSourceName == "SC-88Pro")
        #expect(p.specifiedSourceName == "SC-88Pro")
        // 指定音源：只有 music.note，不顯示圖釘與原規格圖示。
        #expect(p.iconNames == ["music.note"])
        #expect(!p.showsStandardBadge)
        #expect(p.showsSourceNote)
        // 規格詞仍是辨識結果（供 hover／VoiceOver），不是畫面文字。
        #expect(p.specText == SynthCategory.gs.title)
        #expect(p.accessibilityText.contains("指定播放音源：SC-88Pro"))
        #expect(p.accessibilityFragment.contains("指定播放音源：SC-88Pro"))
        #expect(!p.accessibilityFragment.contains("已指定"))
        #expect(p.helpText.contains("指定播放音源：SC-88Pro"))
        #expect(!p.helpText.contains("已指定"))
    }

    /// 兩種指定同時存在：畫面與只指定音源時完全相同（只有「♪ SC-88Pro」，
    /// 沒有圖釘或規格），只出現一次音源名稱；無障礙與 hover 仍分行說明
    /// 兩個指定成因，互不吞沒。
    @Test func bothSpecifiedStillShowsNoteAndDeviceNameOnly() {
        let p = presentation(.gs, .gs, sc88Pro)
        #expect(p.pinCount == 0)
        #expect(!p.isPinned)
        #expect(p.visibleText == "♪ SC-88Pro")
        #expect(p.visibleText == presentation(.gs, nil, sc88Pro).visibleText)
        // 圖示序列也完全相同：沒有 pin.fill、只有一個 music.note。
        #expect(p.iconNames == presentation(.gs, nil, sc88Pro).iconNames)
        #expect(p.iconNames.filter { $0 == "pin.fill" }.count == 0)
        #expect(p.iconNames.filter { $0 == "music.note" }.count == 1)
        #expect(p.accessibilityFragment.contains("已指定"))
        #expect(p.accessibilityFragment.contains("指定播放音源：SC-88Pro"))
        #expect(p.helpText.contains("已指定"))
        #expect(p.helpText.contains("指定播放音源：SC-88Pro"))
        // 畫面元件本身也只有這一組呈現值。
        let badge = TrackFormatBadge(
            category: .gs, chosenStandard: .gs, specifiedPlaybackSource: sc88Pro)
        #expect(badge.presentation == p)
    }

    /// 規格詞絕不從指定音源的機型推測：指定了 SC-88Pro，
    /// 辨識結果是待辨識或 XG 時，底層規格詞仍是該辨識結果，不變成 GS；
    /// 畫面只顯示「♪ SC-88Pro」，不顯示任何規格詞或規格圖示。
    @Test func sourceNeverInfersStandardFromModel() {
        let unidentified = presentation(.unidentified, nil, sc88Pro)
        #expect(unidentified.pinCount == 0)
        #expect(unidentified.specText == SynthCategory.unidentified.title)
        #expect(unidentified.visibleText == "♪ SC-88Pro")
        #expect(!unidentified.visibleText.contains(SynthCategory.unidentified.title))
        #expect(!unidentified.visibleText.hasPrefix("GS"))
        #expect(unidentified.iconNames == ["music.note"])

        let xg = presentation(.xg, nil, sc88Pro)
        #expect(xg.specText == SynthCategory.xg.title)
        #expect(xg.specSymbolName == SynthCategory.xg.symbolName)
        #expect(xg.iconNames == ["music.note"])
        #expect(xg.visibleText == "♪ SC-88Pro")
    }

    /// 有指定規格時規格詞跟隨指定規格（即使辨識分類不同），
    /// 這是「已指定所以底層是 GS」，不是從 SC-88Pro 機型推測的 GS。
    /// 指定音源時畫面不顯示該規格詞或圖釘，只顯示「♪ SC-88Pro」；
    /// hover 與 VoiceOver 仍說明規格指定。
    @Test func specifiedStandardWinsOverRecognizedCategory() {
        let p = presentation(.unidentified, .gs, sc88Pro)
        #expect(p.pinCount == 0)
        #expect(p.category == .gs)
        #expect(p.specText == SynthCategory.gs.title)
        #expect(p.specSymbolName == SynthCategory.gs.symbolName)
        #expect(p.visibleText == "♪ SC-88Pro")
        #expect(p.iconNames == ["music.note"])
        #expect(p.accessibilityFragment.contains("已指定"))
        #expect(p.accessibilityFragment.contains("指定播放音源：SC-88Pro"))
        #expect(p.helpText.contains("已指定"))
        #expect(p.helpText.contains("指定播放音源：SC-88Pro"))
    }

    /// 佇列模式：指定音源時（不論有無規格指定）畫面只有 music.note 一個
    /// 圖示，沒有圖釘、規格圖示／名稱、裝置名或省略號；完整裝置名仍在
    /// hover 與 VoiceOver。無指定音源時（全自動或只指定規格）畫面都只
    /// 有原 category.symbolName 一個圖示，無文字、無圖釘，手動指定以
    /// 琥珀色（isSpecified）區分；規格詞仍保留在 hover 與 VoiceOver。
    @Test func queueSpecifiedSourceShowsNoteIconOnly() {
        let longSource = SpecifiedPlaybackSource(
            id: "emu88:sc8850", name: "Roland Sound Canvas SC-8850", isAvailable: true)
        for standard in [nil, MIDIStandard.gs] as [MIDIStandard?] {
            let q = presentation(.gs, standard, longSource, displayMode: .queue)
            #expect(q.visibleText == "♪")
            #expect(q.visibleSourceName == nil)
            #expect(q.specifiedSourceName == "Roland Sound Canvas SC-8850")
            #expect(q.iconNames == ["music.note"])
            #expect(q.pinCount == 0)
            #expect(!q.isPinned)
            #expect(!q.showsStandardBadge)
            #expect(q.showsSourceNote)
            #expect(!q.visibleText.contains("Roland"))
            #expect(!q.visibleText.contains("…"))
            #expect(q.helpText.contains("指定播放音源：Roland Sound Canvas SC-8850"))
            #expect(q.accessibilityText.contains("Roland Sound Canvas SC-8850"))
            #expect(
                q.accessibilityFragment.contains("指定播放音源：Roland Sound Canvas SC-8850"))
            if standard != nil {
                #expect(q.accessibilityFragment.contains("已指定"))
                #expect(q.helpText.contains("已指定"))
            } else {
                #expect(!q.accessibilityFragment.contains("已指定"))
                #expect(!q.helpText.contains("已指定"))
            }
        }
        // 無指定音源：佇列模式全自動／只指定規格都只顯示原規格圖示
        // 一個圖示，無文字、無圖釘；規格詞與指定成因仍在 hover／VoiceOver。
        let auto = presentation(.gs, nil, nil, displayMode: .queue)
        #expect(auto.visibleText == "")
        #expect(auto.iconNames == [SynthCategory.gs.symbolName])
        #expect(auto.pinCount == 0)
        #expect(!auto.isPinned)
        #expect(!auto.isSpecified)
        #expect(!auto.showsStandardBadge)
        #expect(auto.showsQueueCategoryIcon)
        #expect(!auto.showsSourceNote)
        #expect(auto.visibleSourceName == nil)
        #expect(auto.specText == SynthCategory.gs.title)
        #expect(auto.specSymbolName == SynthCategory.gs.symbolName)
        #expect(auto.accessibilityText == SynthCategory.gs.title)
        #expect(auto.accessibilityFragment.isEmpty)
        #expect(auto.helpText == SynthCategory.gs.detail)
        let standardOnly = presentation(.gs, .gs, nil, displayMode: .queue)
        #expect(standardOnly.visibleText == "")
        #expect(standardOnly.iconNames == [SynthCategory.gs.symbolName])
        #expect(standardOnly.iconNames == auto.iconNames)
        #expect(standardOnly.pinCount == 0)
        #expect(!standardOnly.isPinned)
        #expect(standardOnly.isSpecified)  // 畫面唯一差異：既有琥珀色
        #expect(!standardOnly.showsStandardBadge)
        #expect(standardOnly.showsQueueCategoryIcon)
        #expect(!standardOnly.showsSourceNote)
        #expect(standardOnly.visibleSourceName == nil)
        #expect(standardOnly.specText == SynthCategory.gs.title)
        #expect(standardOnly.specSymbolName == SynthCategory.gs.symbolName)
        #expect(standardOnly.accessibilityText.contains("已指定"))
        #expect(standardOnly.accessibilityFragment.contains("已指定"))
        #expect(standardOnly.helpText.contains("已指定"))
        #expect(!standardOnly.helpText.contains("指定播放音源"))
    }
}

// MARK: - Track badges

@Suite(TraditionalChinese()) @MainActor struct PlaybackSourceBadgeRowTests {
    private var longNameSource: SpecifiedPlaybackSource {
        SpecifiedPlaybackSource(
            id: "emu88:sc8850", name: "Roland Sound Canvas SC-8850", isAvailable: true)
    }

    /// 佇列窄欄（230pt）：兩種指定同時存在時也只有一組徽章，
    /// 指定音源時只顯示音符、長裝置名不上畫面，列寬不超出、高度維持單行。
    @Test func queueRowFitsNarrowColumnWithSpecifiedSourceIconOnly() throws {
        let long = badgeItem(
            "A Much Longer Song Title Than The Queue Column Can Hold In One Piece (Extended Mix)",
            path: "/m/long.mid", duration: 240)
        let column: CGFloat = 230
        let states: [(MIDIStandard?, SpecifiedPlaybackSource?)] = [
            (nil, nil), (nil, longNameSource), (.gs, longNameSource), (.gs, nil),
        ]
        let resources = try #require(Bundle.module.resourceURL)
        let bundle = try #require(Bundle(url: resources.appendingPathComponent("zh-Hant.lproj")))
        L10n.$bundle.withValue(bundle) {
            for (standard, source) in states {
                let host = NSHostingController(
                    rootView: QueueRow(
                        item: long, index: 0, isCurrent: false, category: .gs,
                        standardOverride: standard, specifiedPlaybackSource: source))
                let narrow = host.sizeThatFits(in: CGSize(width: column, height: 400))
                let wide = host.sizeThatFits(in: CGSize(width: 1200, height: 400))
                #expect(narrow.width <= column, "超出欄寬 \(narrow.width)")
                #expect(abs(narrow.height - wide.height) < 0.5, "折行")
            }
        }
    }

    /// 畫面徽章帶：佇列模式無指定音源時全自動／只指定規格都只顯示原
    /// category.symbolName 一個圖示（換分類圖示畫面必須不同；只指定
    /// 規格與全自動畫面只差既有琥珀色）；指定音源時只顯示 music.note
    /// （不論有無規格指定），且換成長／不同裝置名時畫面完全相同，
    /// 證明裝置名與省略號沒有上畫面。
    @Test func queueRowBadgeShowsSourceNoteOnlyForSpecifiedSource() throws {
        func render(
            _ standard: MIDIStandard?, _ source: SpecifiedPlaybackSource?,
            category: SynthCategory = .gs
        ) throws -> Data {
            let width: CGFloat = 420
            let scale: CGFloat = 2
            let band: CGFloat = 220
            let renderer = ImageRenderer(
                content: QueueRow(
                    item: badgeItem("Tiny", path: "/m/t.mid", duration: 3), index: 0,
                    isCurrent: false, category: category, standardOverride: standard,
                    specifiedPlaybackSource: source
                )
                .frame(width: width)
                .environment(\.colorScheme, .light))
            renderer.scale = scale
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            let full = try #require(renderer.cgImage, "ImageRenderer 沒有輸出 CGImage")
            let box = CGRect(
                x: (width - 4 - 44 - 8 - band) * scale, y: 0, width: band * scale,
                height: CGFloat(full.height))
            let crop = try #require(full.cropping(to: box.integral), "徽章帶裁切失敗")
            let bitmap = NSBitmapImageRep(cgImage: crop)
            return try #require(
                bitmap.representation(using: .png, properties: [:]), "PNG 編碼失敗")
        }
        let source = SpecifiedPlaybackSource(
            id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true)
        let autoOnly = try render(nil, nil)
        let sourceOnly = try render(nil, source)
        let standardOnly = try render(.gs, nil)
        let both = try render(.gs, source)
        let again = try render(.gs, source)
        try #require(again == both, "ImageRenderer 不穩定，比較不可靠")
        // 全自動與只指定規格圖示相同，只差琥珀色：畫面仍必須不同，
        // 證明手動指定的琥珀色有上畫面（不再是圖釘差異）。
        #expect(autoOnly != standardOnly, "全自動與只指定規格相同（琥珀色遺失）")
        #expect(standardOnly != both, "只指定規格與指定音源相同（音符遺失）")
        #expect(autoOnly != sourceOnly, "全自動與指定音源相同")
        // 無指定音源時圖示跟隨原分類：換分類（圖示與名稱都不同）畫面
        // 必須不同，證明畫面上的是 category.symbolName 而非固定圖示。
        let autoXG = try render(nil, nil, category: .xg)
        #expect(autoXG != autoOnly, "待播清單全自動沒有顯示原分類圖示")
        let standardXG = try render(.xg, nil, category: .xg)
        #expect(standardXG != autoXG, "待播清單只指定規格與全自動相同（琥珀色遺失）")
        #expect(standardXG != standardOnly, "待播清單只指定規格沒有顯示原分類圖示")
        // 兩種一起指定時畫面與只指定音源時完全相同：沒有圖釘與規格。
        #expect(both == sourceOnly, "指定音源時仍顯示圖釘或規格")
        // 裝置名不上畫面：換成長名或別的裝置名，佇列畫面仍完全相同，
        // 證明沒有裝置名、沒有因截斷產生的省略號佔位。
        let longName = try render(nil, longNameSource)
        let otherName = try render(
            .gs,
            SpecifiedPlaybackSource(
                id: "mt32:mt32_2_04", name: "MT-32 Control v2.04", isAvailable: true))
        #expect(sourceOnly == longName, "待播清單顯示了長裝置名")
        #expect(sourceOnly == otherName, "待播清單顯示了裝置名")
    }

    /// 音源分類列：右側同一組徽章在窄寬下先截斷音源名稱，
    /// 列高維持單行（左側不再另畫圖示或圖釘）。
    @Test func synthTrackRowFitsWithPlaybackBadge() throws {
        let entry = SynthTrackEntry(
            id: UUID(), item: badgeItem("Category Song", path: "/m/cat.mid", duration: 61),
            normalizedPath: "/m/cat.mid", folderName: "m", sourceNames: ["清單一"],
            category: .gs, durationSeconds: 61)
        let column: CGFloat = 230
        let resources = try #require(Bundle.module.resourceURL)
        let bundle = try #require(Bundle(url: resources.appendingPathComponent("zh-Hant.lproj")))
        L10n.$bundle.withValue(bundle) {
            let states: [(MIDIStandard?, SpecifiedPlaybackSource?)] = [
                (nil, nil), (nil, longNameSource), (.gs, longNameSource), (.gs, nil),
            ]
            for (standard, source) in states {
                let host = NSHostingController(
                    rootView: SynthTrackRow(
                        entry: entry, isMissing: false, standardOverride: standard,
                        specifiedPlaybackSource: source))
                let narrow = host.sizeThatFits(in: CGSize(width: column, height: 400))
                let wide = host.sizeThatFits(in: CGSize(width: 1200, height: 400))
                #expect(narrow.width <= column, "超出欄寬 \(narrow.width)")
                #expect(abs(narrow.height - wide.height) < 0.5, "折行")
            }
        }
    }

    /// 音源分類列畫面：四種狀態都只靠右側同一組徽章區分；指定音源時
    /// 只顯示 music.note＋裝置名（換裝置名畫面必須不同），且兩種指定
    /// 同時存在時整列與只指定音源時完全相同，證明沒有圖釘與規格。
    @Test func synthTrackRowShowsNoteAndDeviceNameOnlyForSpecifiedSource() throws {
        func render(_ standard: MIDIStandard?, _ source: SpecifiedPlaybackSource?) throws -> Data {
            let entry = SynthTrackEntry(
                id: UUID(), item: badgeItem("Tiny", path: "/m/t.mid", duration: 3),
                normalizedPath: "/m/t.mid", folderName: "m", sourceNames: ["清單一"],
                category: .gs, durationSeconds: 3)
            let width: CGFloat = 420
            let renderer = ImageRenderer(
                content: SynthTrackRow(
                    entry: entry, isMissing: false, standardOverride: standard,
                    specifiedPlaybackSource: source
                )
                .frame(width: width)
                .environment(\.colorScheme, .light))
            renderer.scale = 2
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            let full = try #require(renderer.cgImage, "ImageRenderer 沒有輸出 CGImage")
            let bitmap = NSBitmapImageRep(cgImage: full)
            return try #require(
                bitmap.representation(using: .png, properties: [:]), "PNG 編碼失敗")
        }
        let source = SpecifiedPlaybackSource(
            id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true)
        let autoOnly = try render(nil, nil)
        let standardOnly = try render(.gs, nil)
        let sourceOnly = try render(nil, source)
        let both = try render(.gs, source)
        let again = try render(.gs, source)
        try #require(again == both, "ImageRenderer 不穩定，比較不可靠")
        #expect(autoOnly != standardOnly, "全自動與只指定規格相同（圖釘遺失）")
        #expect(standardOnly != both, "只指定規格與指定音源相同（裝置名遺失）")
        #expect(autoOnly != sourceOnly, "全自動與指定音源相同")
        #expect(both == sourceOnly, "指定音源時仍顯示圖釘或規格")
        // 裝置名有上畫面：換一個裝置名，畫面必須不同。
        let otherName = try render(
            nil,
            SpecifiedPlaybackSource(
                id: "mt32:mt32_2_04", name: "MT-32 Control v2.04", isAvailable: true))
        #expect(otherName != sourceOnly, "音源分類列沒有顯示裝置名")
    }

    /// 佇列列無障礙標籤與畫面徽章同源：指定成因只說明實際存在的那一種
    /// （或兩種一起說明），畫面佇列模式無指定音源時只有原規格圖示、
    /// 指定音源時只有音符，但朗讀仍保留規格詞、完整裝置名與成因。
    @Test func queueRowAccessibilityLabelMatchesSpecifiedSource() {
        func row(_ standard: MIDIStandard?, _ source: SpecifiedPlaybackSource?) -> QueueRow {
            QueueRow(
                item: badgeItem("Tiny", path: "/m/t.mid", duration: 3), index: 0,
                isCurrent: false, category: .gs, standardOverride: standard,
                specifiedPlaybackSource: source)
        }
        let source = SpecifiedPlaybackSource(
            id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true)

        let auto = row(nil, nil)
        #expect(auto.badgePresentation.pinCount == 0)
        #expect(auto.badgePresentation.visibleText == "")
        #expect(auto.badgePresentation.iconNames == [SynthCategory.gs.symbolName])
        #expect(auto.combinedAccessibilityLabel.contains("Tiny"))
        #expect(auto.combinedAccessibilityLabel.contains(SynthCategory.gs.title))
        #expect(!auto.combinedAccessibilityLabel.contains("已指定"))
        #expect(!auto.combinedAccessibilityLabel.contains("指定播放音源"))

        let standardOnly = row(.gs, nil)
        // 待播清單只指定規格：畫面無圖釘、無文字，只有原規格圖示，
        // 但朗讀與 hover 仍保留規格詞及指定成因（不因畫面省略而消失）。
        #expect(standardOnly.badgePresentation.pinCount == 0)
        #expect(!standardOnly.badgePresentation.isPinned)
        #expect(standardOnly.badgePresentation.isSpecified)
        #expect(standardOnly.badgePresentation.visibleText == "")
        #expect(standardOnly.badgePresentation.iconNames == [SynthCategory.gs.symbolName])
        #expect(standardOnly.combinedAccessibilityLabel.contains(SynthCategory.gs.title))
        #expect(standardOnly.combinedAccessibilityLabel.contains("已指定"))
        #expect(!standardOnly.combinedAccessibilityLabel.contains("指定播放音源"))
        #expect(standardOnly.badgePresentation.helpText.contains("已指定"))

        let sourceOnly = row(nil, source)
        #expect(sourceOnly.badgePresentation.pinCount == 0)
        #expect(sourceOnly.badgePresentation.visibleText == "♪")
        #expect(sourceOnly.badgePresentation.visibleSourceName == nil)
        #expect(sourceOnly.combinedAccessibilityLabel.contains("指定播放音源：SC-88Pro"))
        #expect(!sourceOnly.combinedAccessibilityLabel.contains("已指定"))

        let both = row(.gs, source)
        #expect(both.badgePresentation.pinCount == 0)
        #expect(both.badgePresentation.visibleText == "♪")
        #expect(both.combinedAccessibilityLabel.contains("已指定"))
        #expect(both.combinedAccessibilityLabel.contains("指定播放音源：SC-88Pro"))
        #expect(
            both.combinedAccessibilityLabel.components(separatedBy: "SC-88Pro").count == 2,
            "音源名稱在標籤中出現多次")
    }

    /// 音源分類列無障礙標籤與畫面徽章同源，核對方式與佇列列相同；
    /// 畫面是「♪ 裝置名」，朗讀保留完整裝置名與指定成因。
    @Test func synthTrackRowAccessibilityLabelMatchesSpecifiedSource() {
        func row(_ standard: MIDIStandard?, _ source: SpecifiedPlaybackSource?) -> SynthTrackRow {
            SynthTrackRow(
                entry: SynthTrackEntry(
                    id: UUID(), item: badgeItem("Tiny", path: "/m/t.mid", duration: 3),
                    normalizedPath: "/m/t.mid", folderName: "m", sourceNames: ["清單一"],
                    category: .gs, durationSeconds: 3),
                isMissing: false, standardOverride: standard,
                specifiedPlaybackSource: source)
        }
        let source = SpecifiedPlaybackSource(
            id: "emu88:sc88pro", name: "SC-88Pro", isAvailable: true)

        let auto = row(nil, nil)
        #expect(auto.badgePresentation.pinCount == 0)
        #expect(auto.combinedAccessibilityLabel.contains("Tiny"))
        #expect(auto.combinedAccessibilityLabel.contains(SynthCategory.gs.title))
        #expect(!auto.combinedAccessibilityLabel.contains("已指定"))
        #expect(!auto.combinedAccessibilityLabel.contains("指定播放音源"))

        let both = row(.gs, source)
        #expect(both.badgePresentation.pinCount == 0)
        #expect(both.badgePresentation.visibleText == "♪ SC-88Pro")
        #expect(both.badgePresentation.iconNames == ["music.note"])

        let sourceOnly = row(nil, source)
        #expect(sourceOnly.badgePresentation.pinCount == 0)
        #expect(sourceOnly.badgePresentation.visibleText == "♪ SC-88Pro")
        #expect(sourceOnly.combinedAccessibilityLabel.contains("指定播放音源：SC-88Pro"))
        #expect(!sourceOnly.combinedAccessibilityLabel.contains("已指定"))
        #expect(both.combinedAccessibilityLabel.contains("已指定"))
        #expect(both.combinedAccessibilityLabel.contains("指定播放音源：SC-88Pro"))
        #expect(
            both.combinedAccessibilityLabel.components(separatedBy: "SC-88Pro").count == 2,
            "音源名稱在標籤中出現多次")
    }
}
