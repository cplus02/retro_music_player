// SPDX-License-Identifier: GPL-3.0-or-later
// U01: DesignTokens acceptance — locked hex, radii, spacing, type, motion,
// breakpoints, ranges, formatters, and the p.14 copy table (verbatim).

import Foundation
@testable import MidiPlayerAppKit
import Testing

@Suite struct DesignTokensTests {
    @Test func lockedHex() {
        #expect(DesignTokens.accentAmberHex == 0xB07D1E)
        #expect(DesignTokens.lcdBgHex == 0x141A0E)
        #expect(DesignTokens.lcdGreenHex == 0xC8E64A)
        #expect(DesignTokens.lcdAmberHex == 0xF0B64A)
        #expect(DesignTokens.LCDTint.green.hex == 0xC8E64A)
        #expect(DesignTokens.LCDTint.amber.hex == 0xF0B64A)
    }

    @Test func lcdContrastMeetsAA() {
        // Hardware phosphor on deep ground must clear WCAG AA 4.5:1.
        let green = DesignTokens.contrastRatio(
            DesignTokens.lcdGreenHex, DesignTokens.lcdBgHex
        )
        let amber = DesignTokens.contrastRatio(
            DesignTokens.lcdAmberHex, DesignTokens.lcdBgHex
        )
        print("U01 lcd contrast green=\(green) amber=\(amber)")
        #expect(green >= 4.5 && amber >= 4.5)
        #expect(DesignTokens.contrastRatio(0xFFFFFF, 0x000000) > 20.9)
        #expect(DesignTokens.contrastRatio(0x123456, 0x123456) == 1)
    }

    @Test func radiiAndConcentric() {
        #expect(DesignTokens.radiusWindow == 20)
        #expect(DesignTokens.radiusPanel == 16)
        #expect(DesignTokens.radiusWidget == 10)
        #expect(DesignTokens.concentricRadius(outer: 16, inset: 4) == 12)
        #expect(DesignTokens.concentricRadius(outer: 10, inset: 16) == 0)
    }

    @Test func spacingLadder() {
        #expect(DesignTokens.space4 == 4)
        #expect(DesignTokens.space8 == 8)
        #expect(DesignTokens.space12 == 12)
        #expect(DesignTokens.space16 == 16)
        #expect(DesignTokens.space24 == 24)
        #expect(DesignTokens.space32 == 32)
        #expect(DesignTokens.panelInset == 16)
        #expect(DesignTokens.blockGap == 12)
        #expect(DesignTokens.transportCapsuleClearance == 76)
    }

    @Test func typeSizes() {
        #expect(DesignTokens.songTitleSize == 17)
        #expect(DesignTokens.bodySize == 13)
        #expect(DesignTokens.auxSize == 11)
        #expect(DesignTokens.timeSize == 21)
        #expect(DesignTokens.lcdSize == 34)
        #expect(DesignTokens.lcdStatusSize == 11)
        #expect(DesignTokens.lcdTracking == 4)
    }

    @Test func motionDurations() {
        #expect(DesignTokens.modeSwitchDuration == 0.25)
        #expect(DesignTokens.drawerDuration == 0.28)
        #expect(DesignTokens.reducedFadeDuration == 0.12)
        #expect(DesignTokens.tipDelay == 0.6)
        #expect(DesignTokens.toastLifetime == 2.5)
        #expect(DesignTokens.toastMaxCount == 2)
    }

    @Test func breakpointsAndDrawerWidth() {
        #expect(DesignTokens.wideThreshold == 1024)
        #expect(DesignTokens.isNarrow(windowWidth: 1023))
        #expect(!DesignTokens.isNarrow(windowWidth: 1024))
        #expect(DesignTokens.drawerWidth(windowWidth: 1180) == 300)
        #expect(DesignTokens.drawerWidth(windowWidth: 960) == 300)  // 960*0.85=816>300
        #expect(DesignTokens.drawerWidth(windowWidth: 300) == 255)  // min(300,255)
        #expect(DesignTokens.playerColumnWidth == 408)
        #expect(DesignTokens.lcdDotMinHeight == 64)
        #expect(DesignTokens.lcdMaxChars == 32)
    }

    @Test func windowAndSurfaceSizes() {
        #expect(DesignTokens.windowDefaultWidth == 1180)
        #expect(DesignTokens.windowDefaultHeight == 760)
        #expect(DesignTokens.windowMinWidth == 960)
        #expect(DesignTokens.windowMinHeight == 620)
        #expect(DesignTokens.fileSheetWidth == 640)
        #expect(DesignTokens.fileSheetHeight == 560)
        #expect(DesignTokens.inspectorWidth == 340)
        #expect(DesignTokens.playButtonSize == 48)
        #expect(DesignTokens.secondaryButtonSize == 38)
        #expect(DesignTokens.drawerDragThreshold == 80)
        #expect(DesignTokens.drawerDimOpacity == 0.18)
    }

    @Test func controlRanges() {
        #expect(DesignTokens.tempoMin == 0.25)
        #expect(DesignTokens.tempoMax == 4.0)
        #expect(DesignTokens.transposeMin == -12)
        #expect(DesignTokens.transposeMax == 12)
    }

    @Test(TraditionalChinese()) func copyTableVerbatim() {
        #expect(DesignTokens.Copy.playlist == "播放清單")
        #expect(DesignTokens.Copy.file == "檔案")
        #expect(DesignTokens.Copy.settings == "設定")
        #expect(DesignTokens.Copy.transposeTip == "移調 ±12 半音，鼓組頻道自動跳過")
        #expect(DesignTokens.Copy.tempoTip == "播放速度 0.25–4 倍，音高不變")
        #expect(DesignTokens.Copy.degradedMode == "降級映射模式")
        #expect(DesignTokens.Copy.emptyScore == "拖入 MIDI 檔案，或按「檔案」開啟")
        #expect(DesignTokens.Copy.emptyQueue == "拖入 MIDI 檔案加入佇列")
        #expect(DesignTokens.Copy.midiBadge == "MIDI")
        #expect(DesignTokens.Copy.midiTip == "硬體輸出無回傳音訊，顯示頻道活動")
        #expect(DesignTokens.Copy.librarySection == "已儲存清單")
        #expect(DesignTokens.Copy.queueSection == "目前佇列")
        #expect(DesignTokens.Copy.queueTip == "佇列是工作副本，儲存才寫回清單")
        #expect(DesignTokens.Copy.saveList == "儲存清單")
        #expect(DesignTokens.Copy.saveListAs == "另存新清單")
        #expect(DesignTokens.Copy.addToQueue == "加入目前佇列")
        #expect(DesignTokens.Copy.exportM3U == "匯出.m3u8")
        #expect(DesignTokens.Copy.importList == "匯入清單")
        #expect(DesignTokens.Copy.missingFile == "找不到檔案")
        #expect(DesignTokens.Copy.lcdReady == "READY")
        #expect(DesignTokens.Copy.loopLabel == "Loop")
        #expect(DesignTokens.Copy.tempoLabel == "Tempo")
        // Terms stay English (exact pins above); tips carry the CJK context.
        #expect(DesignTokens.Copy.missingFileTip(path: "/a/b.mid").contains("/a/b.mid"))
    }

    @Test(TraditionalChinese()) func formatters() {
        #expect(DesignTokens.Copy.formatClock(0) == "00:00")
        #expect(DesignTokens.Copy.formatClock(83) == "01:23")
        #expect(DesignTokens.Copy.formatClock(59.6) == "00:59")  // truncates, never rounds up
        #expect(DesignTokens.Copy.formatClock(61.5) == "01:01")
        #expect(DesignTokens.Copy.timeLine(position: 83, duration: 222) == "01:23 / 03:42")
        #expect(DesignTokens.Copy.timeLine(position: 0, duration: nil) == "00:00 / --:--")
        #expect(DesignTokens.Copy.measureLine(bar: 12, meter: "4/4") == "小節 12 · 4/4")
        #expect(DesignTokens.Copy.measureLine(bar: nil, meter: nil) == "小節 – · –")
        #expect(DesignTokens.Copy.queuePosition(3, 12) == "3 / 12")
        #expect(DesignTokens.Copy.slotReadout(3, 15) == "03/15")
        #expect(DesignTokens.Copy.slotReadout(nil, 15) == "--/15")
        #expect(DesignTokens.Copy.slotReadout(7, 120) == "007/120")
        #expect(DesignTokens.Copy.tempoText(1) == "1.00×")
        #expect(DesignTokens.Copy.tempoValue("1.25×") == 1.25)
        #expect(DesignTokens.Copy.tempoValue("oops") == nil)
        #expect(DesignTokens.Copy.listSeparator == " · ")
        #expect(DesignTokens.Copy.placeholderGlyph == "♪")
        #expect(DesignTokens.Copy.done == "完成")
        #expect(DesignTokens.Copy.closeDrawer == "關閉播放清單")
        #expect(DesignTokens.Copy.closeSettings == "關閉設定")
        #expect(DesignTokens.seekStepShort == 5)
        #expect(DesignTokens.seekStepLong == 30)
        #expect(DesignTokens.tempoStep == 0.05)
        #expect(DesignTokens.dotCellsPerSide == 16)
        #expect(DesignTokens.lcdDotHeight >= DesignTokens.lcdDotMinHeight)
    }

    @Test func languagePreferences() {
        let auto = AppLanguage.system
        #expect(auto.resolved(preferences: []) == .english)
        #expect(auto.resolved(preferences: ["fr-FR", "zh-Hans-CN"]) == .english)
        #expect(auto.resolved(preferences: ["fr-FR", "ja-JP", "en-US"]) == .japanese)
        #expect(auto.resolved(preferences: ["zh-TW"]) == .traditionalChinese)
        #expect(auto.resolved(preferences: ["zh-HK"]) == .traditionalChinese)
        #expect(auto.resolved(preferences: ["en-GB", "ja"]) == .english)
        #expect(AppLanguage.japanese.resolved(preferences: ["en"]) == .japanese)
    }

    @Test func missingTranslationUsesEnglish() {
        L10n.$bundle.withValue(Bundle(for: NSObject.self)) {
            L10n.$locale.withValue(Locale(identifier: "ja")) {
                #expect(L10n.tr("language.label") == "Language")
                #expect(DesignTokens.Copy.trackCount(1) == "1 song")
            }
        }
    }

    @Test func localizedPlaybackAndCounts() throws {
        let resources = try #require(Bundle.module.resourceURL)
        for (language, play, counts) in [
            ("zh-Hant", "播放", ["0 首", "1 首", "2 首"]),
            ("en", "Play", ["0 songs", "1 song", "2 songs"]),
            ("ja", "再生", ["0曲", "1曲", "2曲"]),
        ] {
            let bundle = try #require(Bundle(url: resources.appendingPathComponent(language + ".lproj")))
            L10n.$bundle.withValue(bundle) {
                L10n.$locale.withValue(Locale(identifier: language)) {
                    #expect(DesignTokens.Copy.play == play)
                    #expect((0...2).map(DesignTokens.Copy.trackCount) == counts)
                    if language == "en" {
                        #expect(L10n.tr("ui.4322f54162", "A", Int64(1)) == "Applied MT-32 timbres from A (1 message)")
                        #expect(L10n.tr("ui.82c54ee665", Int64(2), "A") == "Used A and skipped 2 other timbre files in the same folder.")
                    }
                }
            }
        }
    }

    @MainActor @Test func queueColumnSizingReservesMainColumnAndClampsDrag() {
        #expect(QueueColumnSizing.width(preferred: 550, available: 1440) == 550)
        #expect(QueueColumnSizing.width(preferred: 550, available: 900) == 419)
        // 壓縮後向右拉 30pt，必須從畫面上的 419pt 開始，而非儲存的 550pt。
        #expect(QueueColumnSizing.width(preferred: 550, available: 900, translation: 30) == 389)
        #expect(QueueColumnSizing.width(preferred: 550, available: 900, translation: -30) == 419)
        #expect(QueueColumnSizing.width(preferred: 550, available: 600) == 300)
        #expect(QueueColumnSizing.width(preferred: 550, available: 1440, translation: -100) == 600)
        #expect(QueueColumnSizing.width(preferred: 550, available: 1440, translation: 300) == 300)
    }
}

struct TraditionalChinese: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let resources = try #require(Bundle.module.resourceURL)
        let bundle = try #require(Bundle(url: resources.appendingPathComponent("zh-Hant.lproj")))
        try await L10n.$bundle.withValue(bundle) {
            try await L10n.$locale.withValue(Locale(identifier: "zh-Hant"), operation: function)
        }
    }
}
