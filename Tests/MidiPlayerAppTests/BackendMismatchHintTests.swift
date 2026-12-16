// SPDX-License-Identifier: GPL-3.0-or-later
// 音源與曲目格式不符的提醒：純規則＋載入端對端（不出聲）。

import Foundation
import MidiEngineCore
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) struct BackendMismatchHintRuleTests {
    @Test func mt32SongOnOtherFixedBackendsSuggestsMT32() {
        for id in [BackendID.adlmidi, .opl3, .fluidsynth, .audiounit] {
            let hint = backendMismatchHint(selection: .fixed(id), standard: .mt32)
            #expect(hint?.action == .switchMT32)
            #expect(hint?.text.contains("MT-32 格式") == true)
        }
    }

    @Test func mt32BackendWithExplicitOtherStandardSuggestsAutomatic() {
        for std in [MIDIStandard.gs, .xg, .gm2] {
            let hint = backendMismatchHint(selection: .fixed(.mt32), standard: std)
            #expect(hint?.action == .switchAutomatic)
            #expect(hint?.text.contains(displayName(for: std)) == true)
        }
    }

    @Test func noHintWhenMatchingAutomaticOrUndetermined() {
        #expect(backendMismatchHint(selection: .fixed(.mt32), standard: .mt32) == nil)
        #expect(backendMismatchHint(selection: .automatic, standard: .mt32) == nil)
        #expect(backendMismatchHint(selection: .automatic, standard: .gs) == nil)
        #expect(backendMismatchHint(selection: .fixed(.adlmidi), standard: nil) == nil)
        #expect(backendMismatchHint(selection: .fixed(.mt32), standard: .gm1) == nil)
        // GS／XG 曲用 FM 音源或 GM/GS 音源都是合理選擇，不提醒。
        #expect(backendMismatchHint(selection: .fixed(.adlmidi), standard: .gs) == nil)
    }
}

@MainActor
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-backend-hint-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

/// 載入流程需要真的音訊裝置（固定音源），所以這裡用「使用者指定格式」代替偵測結果，
/// 直接驗證提醒的去重與觸發。
@Suite(TraditionalChinese()) struct BackendMismatchHintStateTests {
    static func metadata(_ standards: [MIDIStandard], strict: Bool) -> SongMetadata {
        SongMetadata(
            title: "t", formatDescription: "SMF Type 0", container: .smf, durationSeconds: 1,
            segmentCount: 1, trackCount: 1, standards: standards, allSegmentsMT32: strict)
    }

    @Test @MainActor func mt32SongOnFixedOPL3PromptsOnceUntilBackendChanges() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.backendSelection = .fixed(.adlmidi)
        p.transport.standardOverride = .mt32

        p.noteBackendMismatch()
        #expect(p.toasts.toasts.filter { $0.action == .switchMT32 }.count == 1)

        // 下一首同格式、同音源：不重複提醒。
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.filter { $0.action == .switchMT32 }.count == 1)

        // 換了音源（仍不符）會重新計算並提醒。
        p.lastBackendHintKey = nil
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.filter { $0.action == .switchMT32 }.count == 2)
    }

    @Test @MainActor func mt32BackendWithGSSongSuggestsAutomatic() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.backendSelection = .fixed(.mt32)
        p.transport.standardOverride = .gs

        p.noteBackendMismatch()
        #expect(p.toasts.toasts.contains { $0.action == .switchAutomatic })
    }

    @Test @MainActor func mutedSettingSuppressesAndReenablingRestores() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.backendSelection = .fixed(.adlmidi)
        p.transport.standardOverride = .mt32

        p.settings.backendMismatchHintEnabled = false  // 按下「不再提醒」
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.isEmpty)

        p.settings.backendMismatchHintEnabled = true  // 設定頁重新開啟
        p.noteBackendMismatch()
        let toast = try #require(p.toasts.toasts.first)
        #expect(toast.action == .switchMT32)
        #expect(toast.secondary == .muteBackendHint)
    }

    @Test @MainActor func strictMT32OnlyWhenWholeSongIsMT32() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.backendSelection = .fixed(.adlmidi)

        // 只有部分段落／埠是 MT-32（allSegmentsMT32 = false）：不提醒。
        p.songMetadata = Self.metadata([.mt32, .gm1], strict: false)
        #expect(p.hintStandard == nil)
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.isEmpty)

        // 全部都是 MT-32：提醒。
        p.songMetadata = Self.metadata([.mt32], strict: true)
        #expect(p.hintStandard == .mt32)
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.contains { $0.action == .switchMT32 })
    }

    @Test @MainActor func automaticOrMatchingSelectionNeverPrompts() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.transport.standardOverride = .mt32
        p.backendSelection = .automatic
        p.noteBackendMismatch()
        p.backendSelection = .fixed(.mt32)
        p.noteBackendMismatch()
        #expect(p.toasts.toasts.isEmpty)
    }
}
