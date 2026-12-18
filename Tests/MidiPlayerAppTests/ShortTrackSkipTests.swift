// SPDX-License-Identifier: GPL-3.0-or-later
// 跳過 N 秒以下樂曲：偏好型別邊界、清單級／系統級記憶層級、
// autoAdvance／stepNext／stepPrevious／startPlaylist 的跳過流程、
// 未知時長載入複檢、全短曲收尾與 Toast、雙擊路徑不強制跳過。
// Headless engine + ephemeral defaults：不碰使用者設定／曲庫／媒體鍵。

import Foundation
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func minimalMIDI(beats: Int) -> Data {
    var track: [UInt8] = [0, 0x90, 60, 90]
    for _ in 0..<max(0, beats) {
        track += [0x83, 0x60, 0x80, 60, 0, 0, 0x90, 60, 90]
    }
    track += [0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
    var length = [UInt8(track.count & 0x7f)]
    var rest = track.count >> 7
    while rest > 0 {
        length.insert(UInt8((rest & 0x7f) | 0x80), at: 0)
        rest >>= 7
    }
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b,
        ] + length + track)
}

/// Isolated VM: temp playlist/ROM dirs, private defaults, headless engine
/// with a near-realtime pump (playback survives the assertion window).
@MainActor
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    /// `library`: 注入 LibraryStore 工廠（以 root 目錄建置；例如「掃描永不
    /// 回傳時長」的 inspector，讓佇列曲目恆為未知時長，試載複檢路徑得以
    /// deterministic）。
    init(library: ((URL) -> LibraryStore)? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-short-skip-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: library?(root))
    }

    /// 每拍約 0.5 秒（120 bpm）：短曲 ≈1s、長曲 ≥12s，與門檻 10s 有明確距離。
    func song(_ name: String, beats: Int) throws -> URL {
        let url = root.appendingPathComponent(name)
        try minimalMIDI(beats: beats).write(to: url)
        return url
    }

    /// 已知時長的佇列項目（durationSec 與實際檔案一致）。
    func item(_ name: String, beats: Int, duration: Double, id: UUID = UUID()) throws
        -> PlaylistItem
    {
        let url = try song(name, beats: beats)
        return PlaylistItem(
            id: id, title: name, bookmark: Data(), fallbackPath: url.path,
            durationSec: duration)
    }

    /// 未知時長的佇列項目（durationSec nil、曲庫未掃描）。
    func unknownItem(_ name: String, beats: Int) throws -> PlaylistItem {
        let url = try song(name, beats: beats)
        return PlaylistItem(
            id: UUID(), title: name, bookmark: Data(), fallbackPath: url.path,
            durationSec: nil)
    }

    func loadCurrentAndPlay(_ index: Int) async throws {
        player.queueCoordinator.queue.play(at: index)
        player.queueCoordinator.syncQueueState()
        guard let item = player.queueCoordinator.queue.currentItem else { return }
        if let url = BookmarkResolver.resolve(item).url {
            await player.queueCoordinator.loadQueueItem(item)
            await player.queueCoordinator.playAction()
        }
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

/// 掃描永不回傳時長（durationSeconds = 0，durationLookup 只收 >0）：
/// 佇列曲目恆為「未知時長」，試載複檢路徑不受背景掃描時序影響。
@MainActor
private func makeNoDurationLibrary(at directory: URL) -> LibraryStore {
    LibraryStore(
        directory: directory,
        inspector: { url in
            SongMetadata(
                title: url.deletingPathExtension().lastPathComponent, url: url,
                formatDescription: "SMF Type 0", container: .smf, durationSeconds: 0,
                segmentCount: 1, trackCount: 1, standards: [.gm1])
        },
        persists: false)
}

@MainActor
private func waitFor(
    _ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5,
    message: @autoclosure () -> String = "condition",
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record(Comment(stringLiteral: message()), sourceLocation: sourceLocation)
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

// MARK: - Preference type

@Suite struct ShortTrackSkipPreferenceTests {
    @Test @MainActor func defaultsAreOffAndTenSeconds() {
        let pref = ShortTrackSkipPreference()
        #expect(!pref.enabled)
        #expect(pref.thresholdSeconds == 10)
    }

    @Test @MainActor func initAndDecodeAlwaysClamp() throws {
        #expect(ShortTrackSkipPreference(enabled: true, thresholdSeconds: 0).thresholdSeconds == 1)
        #expect(ShortTrackSkipPreference(enabled: true, thresholdSeconds: -5).thresholdSeconds == 1)
        #expect(
            ShortTrackSkipPreference(enabled: true, thresholdSeconds: 999).thresholdSeconds == 600)
        let over = try JSONDecoder().decode(
            ShortTrackSkipPreference.self,
            from: Data(#"{"enabled":true,"thresholdSeconds":999}"#.utf8))
        #expect(over.thresholdSeconds == 600)
        let under = try JSONDecoder().decode(
            ShortTrackSkipPreference.self,
            from: Data(#"{"enabled":true,"thresholdSeconds":0}"#.utf8))
        #expect(under.thresholdSeconds == 1)
    }

    @Test @MainActor func boundaryJudgement() {
        let pref = ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10)
        #expect(pref.shouldSkip(durationSeconds: 9.9))
        #expect(pref.shouldSkip(durationSeconds: 10.0))  // ≤ N 含剛好 N 秒
        #expect(!pref.shouldSkip(durationSeconds: 10.1))
        #expect(!pref.shouldSkip(durationSeconds: nil))  // 未知預檢時長不跳
        #expect(!pref.shouldSkip(durationSeconds: .nan))
        #expect(!pref.shouldSkip(durationSeconds: .infinity))
        let off = ShortTrackSkipPreference(enabled: false, thresholdSeconds: 10)
        #expect(!off.shouldSkip(durationSeconds: 1.0))
    }

    @Test @MainActor func documentBackwardCompatibilityAndRoundTrip() throws {
        // 舊 JSON 無 shortTrackSkip 欄位 → nil、schemaVersion 1。
        let legacy =
            """
            {"schemaVersion":1,"id":"11111111-2222-3333-4444-555555555555",
             "name":"old","createdAt":"2026-01-01T00:00:00Z",
             "modifiedAt":"2026-01-01T00:00:00Z","items":[]}
            """
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(legacy.utf8))
        #expect(doc.schemaVersion == 1)
        #expect(doc.shortTrackSkip == nil)
        // Round-trip。
        var doc2 = doc
        doc2.shortTrackSkip = ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15)
        let data = try JSONEncoder().encode(doc2)
        let back = try JSONDecoder().decode(PlaylistDocument.self, from: data)
        #expect(
            back.shortTrackSkip == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15))
        // 超界門檻 decode 一律 clamp。
        let clamped = try JSONDecoder().decode(
            PlaylistDocument.self,
            from: Data(
                #"{"schemaVersion":1,"id":"11111111-2222-3333-4444-555555555555","name":"x","createdAt":"2026-01-01T00:00:00Z","modifiedAt":"2026-01-01T00:00:00Z","items":[],"shortTrackSkip":{"enabled":true,"thresholdSeconds":5000}}"#
                    .utf8
            ))
        #expect(clamped.shortTrackSkip?.thresholdSeconds == 600)
    }
}

// MARK: - Store level

@Suite(.serialized) struct ShortTrackSkipStoreTests {
    @Test @MainActor func duplicateKeepsPreference() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore(baseDirectory: root)
        let pref = ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15)
        let original = store.createPlaylist(named: "src", shortTrackSkip: pref)
        let copy = try #require(store.duplicate(id: original.id))
        #expect(copy.shortTrackSkip == pref)
    }

    @Test @MainActor func updateKeepsModifiedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore(baseDirectory: root)
        let doc = store.createPlaylist(named: "keep")
        // 直接寫檔種入過去的 modifiedAt（save() 依設計會更新時間，不能用）。
        var seeded = try #require(store.loadDocument(id: doc.id))
        let past = Date(timeIntervalSince1970: 1_000_000)
        seeded.modifiedAt = past
        try JSONEncoder().encode(seeded).write(
            to: root.appendingPathComponent("\(doc.id.uuidString).json"))
        #expect(try #require(store.loadDocument(id: doc.id)).modifiedAt == past)
        // 更新偏好不走 save：modifiedAt 保留。
        store.updateShortTrackSkip(
            ShortTrackSkipPreference(enabled: true, thresholdSeconds: 30), for: doc.id)
        let after = try #require(store.loadDocument(id: doc.id))
        #expect(after.modifiedAt == past)
        #expect(
            after.shortTrackSkip == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 30))
        // nil 清除覆寫（退回系統級）。
        store.updateShortTrackSkip(nil, for: doc.id)
        #expect(try #require(store.loadDocument(id: doc.id)).shortTrackSkip == nil)
        #expect(try #require(store.loadDocument(id: doc.id)).modifiedAt == past)
    }

    @Test @MainActor func saveContentStillBumpsModifiedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore(baseDirectory: root)
        let doc = store.createPlaylist(named: "content")
        let before = try #require(store.loadDocument(id: doc.id)).modifiedAt
        var edited = try #require(store.loadDocument(id: doc.id))
        edited.items.append(
            PlaylistItem(title: "t", bookmark: Data(), fallbackPath: "/tmp/x.mid"))
        store.save(edited)
        #expect(try #require(store.loadDocument(id: doc.id)).modifiedAt >= before)
    }
}

// MARK: - Memory hierarchy (QueueCoordinator wiring)

@Suite(.serialized) struct ShortTrackSkipHierarchyTests {
    @Test @MainActor func temporaryQueueWritesSystemLevel() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        #expect(qc.effectiveShortTrackSkip == ShortTrackSkipPreference())
        qc.setShortTrackSkipEnabled(true)
        #expect(h.player.settings.shortTrackSkip.enabled)
        #expect(qc.sourceListSkipPreference == nil)
        #expect(qc.shortTrackSkipScopeName == nil)
        #expect(qc.effectiveShortTrackSkip.enabled)
    }

    @Test @MainActor func listOverrideWritesListOnlyAndNeverSetsDirty() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let doc = store.createPlaylist(named: "HOF")
        qc.openList(store.loadDocument(id: doc.id) ?? doc, force: true)
        #expect(qc.shortTrackSkipScopeName == "HOF")
        // 系統級先前被設過：清單內修改不動它。
        h.player.settings.shortTrackSkip = ShortTrackSkipPreference(
            enabled: true, thresholdSeconds: 30)
        qc.setShortTrackSkipEnabled(false)
        qc.setShortTrackSkipThreshold(5)
        let reloaded = try #require(store.loadDocument(id: doc.id))
        #expect(
            reloaded.shortTrackSkip == ShortTrackSkipPreference(enabled: false, thresholdSeconds: 5)
        )
        #expect(
            h.player.settings.shortTrackSkip
                == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 30))
        #expect(qc.sourceListSkipPreference == reloaded.shortTrackSkip)
        #expect(!qc.queue.isDirty)
    }

    @Test @MainActor func unsetListInheritsSystemLevel() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let doc = store.createPlaylist(named: "fresh")
        qc.openList(store.loadDocument(id: doc.id) ?? doc, force: true)
        // 未覆寫過：沿用系統級。
        h.player.settings.shortTrackSkip = ShortTrackSkipPreference(
            enabled: true, thresholdSeconds: 20)
        #expect(
            qc.effectiveShortTrackSkip
                == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 20))
        #expect(try #require(store.loadDocument(id: doc.id)).shortTrackSkip == nil)
    }

    @Test @MainActor func listsAreIndependent() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let a = store.createPlaylist(named: "A")
        let b = store.createPlaylist(named: "B")
        qc.openList(store.loadDocument(id: a.id) ?? a, force: true)
        qc.setShortTrackSkipThreshold(15)
        qc.openList(store.loadDocument(id: b.id) ?? b, force: true)
        qc.setShortTrackSkipThreshold(30)
        #expect(try #require(store.loadDocument(id: a.id)).shortTrackSkip?.thresholdSeconds == 15)
        #expect(try #require(store.loadDocument(id: b.id)).shortTrackSkip?.thresholdSeconds == 30)
    }

    @Test @MainActor func deletingSourceListFallsBackToSystem() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let doc = store.createPlaylist(named: "gone")
        qc.openList(store.loadDocument(id: doc.id) ?? doc, force: true)
        qc.setShortTrackSkipEnabled(true)
        qc.setShortTrackSkipThreshold(15)
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 15)
        qc.deletePlaylist(id: doc.id)
        #expect(qc.sourceListSkipPreference == nil)
        #expect(qc.shortTrackSkipScopeName == nil)
        #expect(qc.effectiveShortTrackSkip == h.player.settings.shortTrackSkip)
    }

    @Test @MainActor func saveQueueAsCarriesEffectivePreference() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        qc.setShortTrackSkipEnabled(true)
        qc.setShortTrackSkipThreshold(15)
        await qc.saveQueueAs(name: "carried")
        let doc = try #require(store.summaries.first)
        #expect(
            try #require(store.loadDocument(id: doc.id)).shortTrackSkip
                == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15))
        // 既有來源清單的 saveQueue 不覆寫 doc 的設定。
        let first = try #require(store.loadDocument(id: doc.id))
        qc.openList(first, force: true)
        store.updateShortTrackSkip(
            ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15), for: doc.id)
        qc.syncQueueState()
        await qc.saveQueue()
        #expect(
            try #require(store.loadDocument(id: doc.id)).shortTrackSkip
                == ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15))
    }

    @Test @MainActor func sessionRestoreAppliesSourceListPreference() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let item = try h.item("rs.mid", beats: 2, duration: 1.0)
        let doc = store.createPlaylist(named: "restored", items: [item])
        qc.openList(store.loadDocument(id: doc.id) ?? doc, force: true)
        qc.setShortTrackSkipEnabled(true)
        qc.setShortTrackSkipThreshold(20)
        qc.flushSessionNow()
        // 重開：還原 session（loadSession 需非空 items），來源清單設定自動套用。
        // 共用 headless engine（engine: nil 會開真實音訊並觸碰真實偏好庫）。
        let second = PlayerViewModel(
            engine: h.player.engine, settings: h.player.settings,
            playlistStore: PlaylistStore(baseDirectory: store.baseDirectory),
            romLibrary: MT32ROMLibrary(directory: h.root.appendingPathComponent("roms")))
        #expect(second.queueCoordinator.effectiveShortTrackSkip.enabled)
        #expect(second.queueCoordinator.effectiveShortTrackSkip.thresholdSeconds == 20)
        #expect(second.queueCoordinator.shortTrackSkipScopeName == "restored")
    }

    @Test @MainActor func clearQueueAndUndoRestorePreference() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let item = try h.item("ud.mid", beats: 2, duration: 1.0)
        let doc = store.createPlaylist(named: "undo-me", items: [item])
        qc.openList(store.loadDocument(id: doc.id) ?? doc, force: true)
        qc.setShortTrackSkipThreshold(15)
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 15)
        await qc.clearQueue()
        // 清空後無來源 → 系統級；undo 還原來源清單與其設定。
        #expect(qc.sourceListSkipPreference == nil)
        qc.undoQueueRemove()
        #expect(qc.shortTrackSkipScopeName == "undo-me")
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 15)
    }
}

// MARK: - Playback skip flows

@Suite(.serialized) struct ShortTrackSkipPlaybackTests {
    @Test @MainActor func autoAdvanceSkipsKnownShortTracks() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short1 = try h.item("aa.mid", beats: 2, duration: 1.0)
        let short2 = try h.item("bb.mid", beats: 2, duration: 1.5)
        let long = try h.item("cc.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short1, short2, long])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "long track loaded")
    }

    @Test @MainActor func autoAdvanceRechecksUnknownDurationAfterLoad() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        // 未知時長曲（掃描回 0 → 恆未知）夾在兩首長曲之間：載入後複檢
        // 判短 → 卸載續跳，落在第二首長曲。
        let long0 = try h.item("k0.mid", beats: 40, duration: 20.0)
        let unknownShort = try h.unknownItem("k1.mid", beats: 2)  // 實際 ≈1.5s
        let long1 = try h.item("k2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, unknownShort, long1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "lands on long1 after recheck")
        #expect(h.player.songTitle == "k2")
    }

    @Test @MainActor func autoAdvanceAllShortStopsUnloadsAndToasts() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        // 目前曲目用長曲（避免 1 秒短曲在 pump 下自然結束觸發真實
        // autoAdvance 與手動呼叫交錯），候選為已知短曲 + 恆未知短曲。
        let long = try h.item("s0.mid", beats: 40, duration: 20.0)
        let s1 = try h.item("s1.mid", beats: 2, duration: 1.0)  // 已知短曲
        let s2 = try h.unknownItem("s2.mid", beats: 2)  // 恆未知 → 試載複檢
        qc.queue.appendItems([long, s1, s2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        // 恆未知短曲試載複檢後卸載重置：引擎無歌、Toast 顯示。
        #expect(!h.player.hasSong)
        let expectedToast = L10n.tr("shortSkip.noneLonger", Int64(10))
        try await waitFor(
            h.player.toasts.toasts.contains { $0.text == expectedToast },
            message: "none-longer toast")
    }

    @Test @MainActor func autoAdvanceAllUnknownShortUnloadsAndToasts() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long = try h.item("v0.mid", beats: 40, duration: 20.0)
        let u1 = try h.unknownItem("v1.mid", beats: 2)
        let u2 = try h.unknownItem("v2.mid", beats: 2)
        qc.queue.appendItems([long, u1, u2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        // 兩首恆未知短曲各自試載複檢後卸載：skippedShort 累計 → Toast。
        #expect(!h.player.hasSong)
        let expectedToast = L10n.tr("shortSkip.noneLonger", Int64(10))
        try await waitFor(
            h.player.toasts.toasts.contains { $0.text == expectedToast },
            message: "none-longer toast")
    }

    @Test @MainActor func repeatOneNeverSkipsCurrentTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short = try h.item("ro.mid", beats: 2, duration: 1.0)
        qc.queue.appendItems([short])
        qc.queue.cycleRepeat()
        qc.queue.cycleRepeat()  // off → all → one
        #expect(qc.queue.repeatMode == .one)
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        // 單曲循環重播目前曲目：不跳過、不卸載。
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "repeat one keeps playing")
        #expect(
            !h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            })
    }

    @Test @MainActor func engineReportsActualSongDuration() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let long = try h.item("cc.mid", beats: 40, duration: 20.0)
        let url = try #require(BookmarkResolver.resolve(long).url)
        await h.player.queueCoordinator.loadSongAction(url)
        #expect((h.player.durationSeconds ?? 0) > 15)
    }

    @Test @MainActor func stepNextSkipsShortTracks() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let s1 = try h.item("n1.mid", beats: 2, duration: 1.0)
        let s2 = try h.item("n2.mid", beats: 2, duration: 1.0)
        let long = try h.item("n3.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([s1, s2, long])
        qc.syncQueueState()
        // 開頭短曲直接略過（Repeat all 讓 0 有候選、2 之後包回首）：
        // 起 0（短）→ stepNext 落在 2（長曲），全程不觸發自然 autoAdvance。
        qc.queue.cycleRepeat()  // off → all
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.stepNext()
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "next lands on long track")
    }

    @Test @MainActor func stepPreviousSkipsShortTracks() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long = try h.item("p1.mid", beats: 40, duration: 20.0)
        let s1 = try h.item("p2.mid", beats: 2, duration: 1.0)
        let long2 = try h.item("p3.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long, s1, long2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(2)
        await qc.stepPrevious()
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "previous lands on long track")
    }

    @Test @MainActor func stepNextAllShortKeepsPositionAndToasts() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let s1 = try h.item("q1.mid", beats: 2, duration: 1.0)
        let s2 = try h.item("q2.mid", beats: 2, duration: 1.0)
        qc.queue.appendItems([s1, s2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.stepNext()
        // 全為已知短曲：零載入、保留原位、一行短 Toast。
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "toast")
    }

    @Test @MainActor func stepNextUnknownShortUnloadsAndToasts() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        // 目前曲目用長曲（避免自然結束競態），候選為恆未知短曲。
        let long = try h.item("u0.mid", beats: 40, duration: 20.0)
        let u1 = try h.unknownItem("u1.mid", beats: 2)
        qc.queue.appendItems([long, u1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.stepNext()
        // 候選為恆未知短曲：試載複檢後卸載重置（試載蓋掉原曲）→ 無歌 + Toast。
        #expect(!h.player.hasSong)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "toast")
    }

    @Test @MainActor func stepNextNoCandidateStaysSilentWhenNothingSkipped() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        // 單首長曲、Repeat off 尾端：無候選且沒有跳過任何短曲 → 靜默
        // 不動作（不得誤報「沒有超過 N 秒」）。
        let long = try h.item("only.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.stepNext()
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
        #expect(h.player.toasts.toasts.isEmpty)
    }

    @Test @MainActor func allLongTracksStaySilentAtRepeatOffBoundaries() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let l1 = try h.item("b1.mid", beats: 40, duration: 20.0)
        let l2 = try h.item("b2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([l1, l2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(1)
        await qc.stepNext()  // 尾端：Repeat off 無候選、零跳過 → 靜默
        #expect(qc.queue.currentIndex == 1)
        await qc.stepPrevious()  // 往前命中 l1（長曲，正常播放）
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "previous lands on l1")
        await qc.stepPrevious()  // 首端：Repeat off 無候選 → 靜默
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.toasts.toasts.isEmpty)  // 全程零「沒有超過 N 秒」誤報
    }

    @Test @MainActor func stepNextLoadsQualifiedTrackOnce() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let s1 = try h.item("m1.mid", beats: 2, duration: 1.0)
        let long = try h.item("m2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([s1, long])
        qc.syncQueueState()
        // Stub 全鏈：只數 loadSongAction 呼叫次數（複檢與命中共用同一載入）。
        var loads = 0
        var stubURL: URL?
        qc.loadSongAction = { url in
            loads += 1
            stubURL = url.standardizedFileURL
        }
        qc.hasSongProvider = { true }
        qc.currentSongURLProvider = { stubURL }
        qc.currentSongDurationProvider = { 20 }  // 複檢：合格
        qc.playAction = {}
        qc.queue.play(at: 0)
        qc.syncQueueState()
        await qc.stepNext()
        #expect(qc.queue.currentIndex == 1)
        #expect(loads == 1)  // s1 已知短曲零載入；long 試載一次即命中（無雙重載入）
    }

    @Test @MainActor func startPlaylistLoadsQualifiedTrackOnce() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        qc.setShortTrackSkipEnabled(true)
        let s1 = try h.item("p1.mid", beats: 2, duration: 1.0)
        let long = try h.item("p2.mid", beats: 40, duration: 20.0)
        let doc = store.createPlaylist(
            named: "once", items: [s1, long],
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10))
        var loads = 0
        var stubURL: URL?
        qc.loadSongAction = { url in
            loads += 1
            stubURL = url.standardizedFileURL
        }
        qc.hasSongProvider = { true }
        qc.currentSongURLProvider = { stubURL }
        qc.currentSongDurationProvider = { 20 }
        qc.playAction = {}
        await qc.confirmPlayPlaylist(try #require(store.loadDocument(id: doc.id)))
        #expect(qc.queue.currentIndex == 1)
        #expect(loads == 1)  // 開頭短曲零載入；合格曲只載入一次
    }

    @Test @MainActor func shuffleStepPreviousSkipsShortWithoutConsumingBag() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long = try h.item("sh1.mid", beats: 40, duration: 20.0)
        let s = try h.item("sh2.mid", beats: 2, duration: 1.0)
        let long2 = try h.item("sh3.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long, s, long2])
        qc.queue.setShuffle(true)
        qc.queue.play(at: 2)
        qc.syncQueueState()
        await qc.stepPrevious()
        // 洗牌模式上一首：以候選位置往前推（不消耗洗牌袋），跳過短曲落 long。
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "lands on sh1")
        // 洗牌袋零消耗：之後 nextIndex 完整遍歷其餘兩首（1、2）且不重訪。
        var visited = Set<Int>()
        while let nxt = qc.queue.nextIndex(auto: false) {
            #expect(visited.insert(nxt).inserted)
        }
        #expect(visited == [1, 2])
    }

    @Test @MainActor func startPlaylistSkipsLeadingShortTracks() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let store = h.player.playlistStore
        let s1 = try h.item("w1.mid", beats: 2, duration: 1.0)
        let long = try h.item("w2.mid", beats: 40, duration: 20.0)
        let doc = store.createPlaylist(
            named: "start", items: [s1, long],
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10))
        await qc.confirmPlayPlaylist(try #require(store.loadDocument(id: doc.id)))
        #expect(qc.queue.currentIndex == 1)
        try await waitFor(h.player.hasSong, message: "starts on long track")
    }

    @Test @MainActor func startPlaylistAllShortToastsWithoutPlaying() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let store = h.player.playlistStore
        let s1 = try h.item("z1.mid", beats: 2, duration: 1.0)
        let s2 = try h.item("z2.mid", beats: 2, duration: 1.0)
        let doc = store.createPlaylist(
            named: "tiny", items: [s1, s2],
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10))
        await qc.confirmPlayPlaylist(try #require(store.loadDocument(id: doc.id)))
        #expect(!h.player.hasSong)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "toast")
    }

    @Test @MainActor func explicitDoubleTapPlaysShortTrackAnyway() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short = try h.item("d1.mid", beats: 2, duration: 1.0)
        let long = try h.item("d2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short, long])
        qc.syncQueueState()
        // 待播清單雙擊／右鍵播放：尊重明確意圖，不跳過。
        await qc.playQueueItem(at: 0)
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "short track plays on explicit tap")
    }

    @Test @MainActor func replaceQueueAndPlayPlaysPickedShortTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let store = h.player.playlistStore
        let short = try h.item("r1.mid", beats: 2, duration: 1.0)
        let long = try h.item("r2.mid", beats: 40, duration: 20.0)
        let doc = store.createPlaylist(
            named: "pick", items: [short, long],
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10))
        await qc.replaceQueueAndPlay(try #require(store.loadDocument(id: doc.id)), at: 0)
        #expect(qc.queue.currentIndex == 0)
        try await waitFor(h.player.hasSong, message: "picked short track plays")
    }

    @Test @MainActor func shuffleBagStaysIntactWithSkipEnabled() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        qc.queue.setShuffle(true)
        var items: [PlaylistItem] = []
        for i in 0..<6 {
            items.append(
                try h.item("sh\(i).mid", beats: 40, duration: 20.0, id: UUID()))
        }
        qc.queue.appendItems(items)
        qc.syncQueueState()
        // 反覆讀 canStepNext 與 sync（媒體鍵輪詢行為）不消耗洗牌袋。
        for _ in 0..<10 {
            _ = qc.queue.canStepNext
            _ = qc.effectiveShortTrackSkip
            qc.syncQueueState()
        }
        // nextIndex 完整遍歷其餘 5 首（不含目前曲目、Repeat off 不重訪）。
        var visited = Set<Int>()
        while let nxt = qc.queue.nextIndex(auto: false) {
            #expect(visited.insert(nxt).inserted)
        }
        #expect(visited.count == 5)
    }
}
