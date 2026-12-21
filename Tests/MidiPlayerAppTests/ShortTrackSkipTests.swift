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

/// 0 秒 MIDI：單一音軌只有 EOT（模擬純 SysEx／Reset 檔——無發聲事件，
/// 掃描得 durationSeconds == 0.0）。
private func zeroLengthMIDI() -> Data {
    let track: [UInt8] = [0x00, 0xff, 0x2f, 0]
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, 4,
        ] + track)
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

    /// 0 秒檔的佇列項目（durationSec nil；掃描後由曲庫表提供 0.0）。
    func zeroItem(_ name: String) throws -> PlaylistItem {
        let url = root.appendingPathComponent(name)
        try zeroLengthMIDI().write(to: url)
        return PlaylistItem(
            id: UUID(), title: name, bookmark: Data(), fallbackPath: url.path,
            durationSec: nil)
    }

    /// 零軌 Type 2 檔（檔頭宣告 0 軌）：segmentCount == 0、不可播放。
    func zeroTrackItem(_ name: String) throws -> PlaylistItem {
        let url = root.appendingPathComponent(name)
        try Data([
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 2, 0, 0, 0x01, 0xe0,
        ]).write(to: url)
        return PlaylistItem(
            id: UUID(), title: name, bookmark: Data(), fallbackPath: url.path,
            durationSec: nil)
    }

    /// 零軌 Type 2 檔的 URL（playNow／拖入路徑用）。
    func zeroTrackURL(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data([
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 2, 0, 0, 0x01, 0xe0,
        ]).write(to: url)
        return url
    }

    func loadCurrentAndPlay(_ index: Int) async throws {
        player.queueCoordinator.queue.play(at: index)
        player.queueCoordinator.syncQueueState()
        guard let item = player.queueCoordinator.queue.currentItem else { return }
        if BookmarkResolver.resolve(item).url != nil {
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

/// 掃描器恆拋錯：條目停留在 `inspected == false`、`durationSeconds == nil`
/// （真正未掃描，而非「掃出 0 秒」）。佇列曲目恆為未知時長，且不受背景
/// 掃描時序影響——驗證靜態探測／載入複檢路徑皆 deterministic。
@MainActor
private func makeNoDurationLibrary(at directory: URL) -> LibraryStore {
    LibraryStore(
        directory: directory,
        inspector: { _ in throw CancellationError() },
        persists: false)
}

/// 記錄推播快照的假後端：驗證 Now Playing 卡片從未切到短曲。
@MainActor
private final class RecordingBackend: NowPlayingBackend {
    private(set) var applied: [NowPlayingSnapshot] = []
    func install(handlers: NowPlayingCommandHandlers) {}
    func uninstall() {}
    func apply(_ snapshot: NowPlayingSnapshot) { applied.append(snapshot) }
    func clear() {}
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

    @Test @MainActor func sessionOverrideClearsWhenSourceListSwitches() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let store = h.player.playlistStore
        let a = store.createPlaylist(
            named: "sess-a",
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 15))
        let b = store.createPlaylist(
            named: "sess-b",
            shortTrackSkip: ShortTrackSkipPreference(enabled: true, thresholdSeconds: 30))
        qc.openList(store.loadDocument(id: a.id) ?? a, force: true)
        // CLI `skip-short` session override for this source.
        qc.sessionSkip = ShortTrackSkipPreference(enabled: true, thresholdSeconds: 99)
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 99)
        // Same-source syncs keep the session override.
        qc.syncQueueState()
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 99)
        // Switching source list drops it; the new list's own preference applies.
        qc.openList(store.loadDocument(id: b.id) ?? b, force: true)
        #expect(qc.sessionSkip == nil)
        #expect(qc.effectiveShortTrackSkip.thresholdSeconds == 30)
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
        // 保底路徑專測：注入 nil 探測（探測器無法判定），強制走載入複檢。
        qc.inspectSongAction = { _ in QueueCoordinator.SongProbeResult() }
        qc.setShortTrackSkipEnabled(true)
        // 未知時長曲（真未掃描）夾在兩首長曲之間：載入後複檢判短 →
        // 卸載續跳，落在第二首長曲。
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
        qc.inspectSongAction = { _ in QueueCoordinator.SongProbeResult() }  // 保底路徑：試載複檢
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
        qc.inspectSongAction = { _ in QueueCoordinator.SongProbeResult() }  // 保底路徑：試載複檢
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
        let long = try h.item("ro2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short, long])
        qc.queue.cycleRepeat()
        qc.queue.cycleRepeat()  // off → all → one
        #expect(qc.queue.repeatMode == .one)
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        let shortURL = try #require(BookmarkResolver.resolve(short).url).standardizedFileURL
        let originalLoad = qc.loadSongAction
        var reloadedURLs: [URL] = []
        qc.loadSongAction = { url in
            reloadedURLs.append(url.standardizedFileURL)
            await originalLoad(url)
        }
        let originalPlay = qc.playAction
        var playCalls = 0
        qc.playAction = {
            playCalls += 1
            await originalPlay()
        }
        await qc.autoAdvance()
        // 單曲循環重播目前曲目：必須重播 0（短曲），不得滑到 1 或靜默停止。
        #expect(qc.queue.currentIndex == 0)
        #expect(reloadedURLs == [shortURL])
        #expect(playCalls == 1)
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
        qc.inspectSongAction = { _ in QueueCoordinator.SongProbeResult() }  // 保底路徑：試載複檢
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

    // MARK: - 媒體鍵整合（⏮ 與跳過短曲）

    @Test @MainActor func mediaKeyPreviousSkipsUnknownShortWithoutTouchingIt() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("k0.mid", beats: 40, duration: 20.0)
        let unknownShort = try h.unknownItem("k1.mid", beats: 2)
        let long2 = try h.item("k2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, unknownShort, long2])
        qc.syncQueueState()
        // 卡片與載入觀測：短曲 k1 不得被載入、不得出現在系統卡片上。
        let backend = RecordingBackend()
        player.nowPlaying.attach(backend: backend)
        let k1URL = try #require(BookmarkResolver.resolve(unknownShort).url)
        let originalLoad = qc.loadSongAction
        var loadedK1 = false
        qc.loadSongAction = { url in
            if url.standardizedFileURL == k1URL.standardizedFileURL { loadedK1 = true }
            await originalLoad(url)
        }
        try await h.loadCurrentAndPlay(2)
        try await waitFor(player.transport.playbackState == .playing, message: "k2 playing")
        // 3 秒內按媒體鍵 ⏮：探測 k1 判短（零載入、原曲不受打擾），直接落 k0。
        await player.nowPlaying.handlePreviousTrack()
        #expect(qc.queue.currentIndex == 0)
        #expect(!loadedK1)
        try await waitFor(player.songTitle == "k0", message: "lands on long0")
        try await waitFor(player.transport.playbackState == .playing, message: "still playing")
        #expect(!backend.applied.contains { $0.title == "k1" })
    }

    @Test @MainActor func mediaKeyPreviousOnFirstQualifiedTrackRestartsWithinThreeSeconds()
        async throws
    {
        let h = try Harness()
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short0 = try h.item("f0.mid", beats: 2, duration: 1.0)
        let long1 = try h.item("f1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short0, long1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(1)
        await player.transport.seek(to: 1.5)
        // 前方僅剩已知短曲：⏮ 依首曲規則回本曲開頭（不停播、零短曲 Toast）。
        #expect(!qc.canStepPreviousConsideringShortSkip)
        #expect(player.nowPlaying.canGoPrevious)  // 有歌：卡片仍可 ⏮（回開頭）
        let s0URL = try #require(BookmarkResolver.resolve(short0).url)
        let originalLoad = qc.loadSongAction
        var loadedShort = false
        qc.loadSongAction = { url in
            if url.standardizedFileURL == s0URL.standardizedFileURL { loadedShort = true }
            await originalLoad(url)
        }
        await player.nowPlaying.handlePreviousTrack()
        #expect(qc.queue.currentIndex == 1)
        #expect(!loadedShort)
        try await waitFor(player.displaySeconds < 0.5, message: "back to 0")
        try await waitFor(player.transport.playbackState == .playing, message: "still playing")
        #expect(player.toasts.toasts.isEmpty)
    }

    @Test @MainActor func mediaKeyPreviousProbesUnknownShortAndRestartsCurrent() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let unknownShort0 = try h.unknownItem("g0.mid", beats: 2)
        let long1 = try h.item("g1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([unknownShort0, long1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(1)
        await player.transport.seek(to: 1.5)
        // 候選 0 未知（待探測）：可用性為 true → 探測判短 → 無候選 →
        // 回退 long1 開頭：不載入短曲、不卸載、不停播。
        #expect(qc.canStepPreviousConsideringShortSkip)
        let g0URL = try #require(BookmarkResolver.resolve(unknownShort0).url)
        let originalLoad = qc.loadSongAction
        var loadedShort = false
        qc.loadSongAction = { url in
            if url.standardizedFileURL == g0URL.standardizedFileURL { loadedShort = true }
            await originalLoad(url)
        }
        await player.nowPlaying.handlePreviousTrack()
        #expect(qc.queue.currentIndex == 1)
        #expect(!loadedShort)
        #expect(player.hasSong)
        try await waitFor(player.displaySeconds < 0.5, message: "long1 back to 0")
        try await waitFor(player.transport.playbackState == .playing, message: "still playing")
        #expect(player.toasts.toasts.isEmpty)
    }

    @Test @MainActor func canGoNextReflectsShortSkipAndToggling() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("c0.mid", beats: 40, duration: 20.0)
        let short1 = try h.item("c1.mid", beats: 2, duration: 1.0)
        qc.queue.appendItems([long0, short1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        // 尾端僅剩已知短曲：卡片下一首不可用；關閉跳過後即時恢復。
        #expect(!player.nowPlaying.canGoNext)
        var notified = false
        let original = qc.onQueueStateChanged
        qc.onQueueStateChanged = {
            notified = true
            original?()
        }
        qc.updateShortTrackSkip(ShortTrackSkipPreference(enabled: false, thresholdSeconds: 10))
        #expect(notified)  // updateShortTrackSkip 觸發 onQueueStateChanged
        #expect(player.nowPlaying.canGoNext)
    }

    @Test @MainActor func shuffleAvailabilityPollingNeverConsumesBag() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        var items: [PlaylistItem] = []
        for i in 0..<3 { items.append(try h.item("w\(i).mid", beats: 40, duration: 20.0)) }
        qc.queue.appendItems(items)
        qc.queue.setShuffle(true)
        qc.queue.play(at: 0)
        qc.syncQueueState()
        // canGoNext（provider 路徑）與 sync 輪詢皆不消耗洗牌袋。
        for _ in 0..<20 {
            _ = player.nowPlaying.canGoNext
            _ = qc.canStepNextConsideringShortSkip
            player.nowPlaying.sync()
            qc.syncQueueState()
        }
        var visited = Set<Int>()
        while let nxt = qc.queue.nextIndex(auto: false) {
            #expect(visited.insert(nxt).inserted)
        }
        #expect(visited == [1, 2])  // 袋完整：其餘兩首各走一次
        #expect(!player.nowPlaying.canGoNext)  // 袋空（Repeat off）
    }

    @Test @MainActor func autoAdvanceTailAllShortKeepsCurrentIndex() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("t0.mid", beats: 40, duration: 20.0)
        let short1 = try h.item("t1.mid", beats: 2, duration: 1.0)
        qc.queue.appendItems([long0, short1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        // 尾端全短曲（Repeat off）：currentIndex 留在 0，不錯停在短曲 1。
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)  // 已知短曲零載入：原曲未被打擾
        #expect(h.player.songTitle == "t0")
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "none-longer toast")
    }

    @Test @MainActor func zeroSecondScannedTrackIsKnownShortAndSkipsWithoutLoad() async throws {
        let h = try Harness()  // 真實 LibraryStore inspector
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long = try h.item("zz0.mid", beats: 40, duration: 20.0)
        let zero = try h.zeroItem("zz1.mid")
        qc.queue.appendItems([long, zero])
        qc.syncQueueState()  // 佇列檔案進背景掃描
        #expect(await qc.library.waitForInspection(timeout: 10))
        // 掃描完成：0 秒檔在曲庫表是已知短曲（0.0，>= 0 納入）。
        #expect(qc.library.durationLookup()(zero) == 0.0)
        try await h.loadCurrentAndPlay(0)
        await qc.stepNext()
        // 零載入跳過：currentIndex 留在 0（Repeat off 尾端），原曲續播。
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
        #expect(h.player.songTitle == "zz0")
    }

    @Test @MainActor func mediaKeyPreviousDoubleTapSupersededDoesNotRewindOrToast() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("dt0.mid", beats: 40, duration: 20.0)
        let unknownShort1 = try h.unknownItem("dt1.mid", beats: 2)
        let long2 = try h.item("dt2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, unknownShort1, long2])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(2)

        // 第一次 ⏮ 停在靜態探測等待；期間使用者雙擊或連按第二次切歌使世代遞增，
        // 第一次醒來回傳 .superseded 時不得誤觸 seek(to: 0) 或誤彈 Toast。
        var probeContinuation: CheckedContinuation<QueueCoordinator.SongProbeResult, Never>?
        var probeCalls = 0
        qc.inspectSongAction = { _ in
            probeCalls += 1
            if probeCalls == 1 {
                let suspended: QueueCoordinator.SongProbeResult =
                    await withCheckedContinuation { cont in
                        probeContinuation = cont
                    }
                return suspended
            }
            return QueueCoordinator.SongProbeResult(durationSeconds: 1.0)  // 短曲
        }

        let firstTap = Task { await player.nowPlaying.handlePreviousTrack() }
        try await waitFor(probeContinuation != nil, message: "first probe suspended")

        // 第二次 ⏮ 取代第一次並正常切到 long0；再把 long0 拉到 5 秒觀察舊任務醒來是否倒帶。
        await player.nowPlaying.handlePreviousTrack()
        #expect(qc.queue.currentIndex == 0)
        await player.transport.seek(to: 5.0)
        try await waitFor(player.displaySeconds >= 4.5, message: "long0 at 5s")

        probeContinuation?.resume(returning: QueueCoordinator.SongProbeResult(durationSeconds: 1.0))
        await firstTap.value

        #expect(qc.queue.currentIndex == 0)
        #expect(player.displaySeconds >= 4.5)  // 被取代的舊呼叫不得倒帶新歌
        #expect(player.toasts.toasts.isEmpty)
    }

    @Test @MainActor func shuffleRepeatAllAvailabilityMatchesRefillPool() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let player = h.player
        let qc = player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        qc.queue.setShuffle(true)
        qc.queue.cycleRepeat()  // off → all
        #expect(qc.queue.repeatMode == .all)

        // Case 1: [short0, long1, long2]，cur=1，袋內只剩 short0（消耗完 long2）：
        // Repeat all 會重填 {0, 2}，因此 canStepNextConsideringShortSkip 必須為 true。
        let short0 = try h.item("sr0.mid", beats: 2, duration: 1.0)
        let long1 = try h.item("sr1.mid", beats: 40, duration: 20.0)
        let long2 = try h.item("sr2.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short0, long1, long2])
        qc.queue.play(at: 1)
        qc.syncQueueState()
        // 反覆抽 20 次（必經袋內僅剩 [0] 與袋空兩態）：Repeat all 重填池含 2，
        // canStepNextConsideringShortSkip 與 canGoNext 恆為 true。
        for _ in 0..<20 {
            _ = qc.queue.nextIndex(auto: false)
            #expect(qc.canStepNextConsideringShortSkip)
            #expect(player.nowPlaying.canGoNext)
        }

        // Case 2: [short0, long1]，cur=1，Repeat all：重填池排除 cur=1 只剩 {0}（已知短曲），
        // nextIndex 永遠抽不到長曲，因此 canStepNextConsideringShortSkip 必須為 false。
        qc.queue.clear()
        qc.queue.setShuffle(true)
        let s0 = try h.item("sr2_0.mid", beats: 2, duration: 1.0)
        let l1 = try h.item("sr2_1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([s0, l1])
        qc.queue.play(at: 1)
        qc.syncQueueState()
        #expect(!qc.canStepNextConsideringShortSkip)
        _ = qc.queue.nextIndex(auto: false)  // 抽空袋（0）
        #expect(!qc.canStepNextConsideringShortSkip)  // 袋空重填仍只有 {0}
    }

    @Test @MainActor func autoAdvanceFallbackUnknownShortKeepsCurrentIndex() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.inspectSongAction = { _ in QueueCoordinator.SongProbeResult() }  // 走載入複檢保底
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("fb0.mid", beats: 40, duration: 20.0)
        let unknownShort1 = try h.unknownItem("fb1.mid", beats: 2)
        qc.queue.appendItems([long0, unknownShort1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        await qc.autoAdvance()
        // 保底試載複檢發現是短曲並卸載：currentIndex 仍留在 0，不錯停在短曲 1。
        #expect(qc.queue.currentIndex == 0)
        #expect(!h.player.hasSong)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "none-longer toast")
    }
}

// MARK: - Mini Player 起播路徑（多檔拖放／開檔、.m3u8 匯入、空狀態播放鍵）

/// 記錄進入現場引擎的載入 URL：驗證短曲零載入。
@MainActor
private final class LoadRecorder {
    private(set) var urls: [URL] = []
    func record(_ url: URL) { urls.append(url) }
}

@Suite(.serialized) struct ShortTrackSkipMiniPlayerTests {
    @Test @MainActor func openMultipleURLsSkipsLeadingShortTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let shortURL = try h.song("aa.mid", beats: 2)
        let longURL = try h.song("cc.mid", beats: 40)
        let loaded = LoadRecorder()
        let original = qc.loadSongAction
        qc.loadSongAction = { url in
            loaded.record(url)
            await original(url)
        }
        // Mini Player 拖放多檔／開檔：起點短曲零載入略過，直接載入長曲。
        await h.player.open(urls: [shortURL, longURL])
        #expect(qc.queue.currentIndex == 1)
        #expect(h.player.hasSong)
        // 引擎端記錄經 realpath 解析（/private/var 符號連結前綴），以檔名比對。
        let names = loaded.urls.map { $0.lastPathComponent }
        #expect(!names.contains("aa.mid"))
        #expect(names.contains("cc.mid"))
    }

    @Test @MainActor func openMultipleURLsAllShortLeavesUnloadedAndToasts() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let s1 = try h.song("aa.mid", beats: 2)
        let s2 = try h.song("bb.mid", beats: 2)
        await h.player.open(urls: [s1, s2])
        // 全短曲：維持未載入、不播放，並推播一行短 Toast。
        #expect(!h.player.hasSong)
        #expect(!h.player.transport.isPlaying)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "none-longer toast")
    }

    @Test @MainActor func playFromUnloadedQueueSkipsLeadingShortTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short0 = try h.item("aa.mid", beats: 2, duration: 1.0)
        let long1 = try h.item("cc.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short0, long1])
        qc.syncQueueState()
        // 空狀態按播放鍵（Mini Player 播放鍵／空白鍵共用）：零載入跳過起點
        // 短曲，直接載入並播放長曲。
        await h.player.transport.togglePlay()
        #expect(qc.queue.currentIndex == 1)
        #expect(h.player.hasSong)
        try await waitFor(h.player.transport.isPlaying, message: "long track playing")
    }

    @Test @MainActor func playFromUnloadedQueueAllShortStopsAndToasts() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let s0 = try h.item("aa.mid", beats: 2, duration: 1.0)
        let s1 = try h.item("bb.mid", beats: 2, duration: 1.5)
        qc.queue.appendItems([s0, s1])
        qc.syncQueueState()
        await h.player.transport.play()
        // 全短曲：維持未載入、不播放並推播 Toast（不停在短曲上）。
        #expect(!h.player.hasSong)
        #expect(!h.player.transport.isPlaying)
        try await waitFor(
            h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            },
            message: "none-longer toast")
    }

    @Test @MainActor func explicitDoubleClickThenPauseAndResumeKeepsShortTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let short0 = try h.item("aa.mid", beats: 14, duration: 7.0)
        let long1 = try h.item("cc.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([short0, long1])
        qc.syncQueueState()
        // 明確雙擊載入短曲（尊重意圖）：暫停後續播仍是該短曲，不被誤跳。
        // ≈7 秒（仍 < 10 秒門檻）：留足暫停／續播的操作時間，避免在暫停
        // 前自然播完觸發 autoAdvance。
        await qc.playQueueItem(at: 0)
        #expect(h.player.hasSong)
        #expect(qc.queue.currentIndex == 0)
        await h.player.transport.pause()
        // 播放狀態由引擎事件非同步更新：先確認暫停生效再續播，避免
        // togglePlay 在狀態更新前又走暫停分支。
        try await waitFor(!h.player.transport.isPlaying, message: "paused")
        await h.player.transport.togglePlay()
        try await waitFor(h.player.transport.isPlaying, message: "short track resumed")
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
    }

    @Test @MainActor func importM3UPlaylistSkipsLeadingShortTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        qc.setShortTrackSkipEnabled(true)
        let shortURL = try h.song("aa.mid", beats: 2)
        let longURL = try h.song("cc.mid", beats: 40)
        let m3uURL = h.root.appendingPathComponent("mix.m3u8")
        try Data("\(shortURL.path)\n\(longURL.path)\n".utf8).write(to: m3uURL)
        // 匯入 .m3u8：從清單開頭找第一首合格曲目，短曲零載入略過。
        await h.player.importPlaylist(from: m3uURL)
        #expect(qc.queue.currentIndex == 1)
        #expect(h.player.hasSong)
        #expect(h.player.songTitle == "cc")
    }
}

/// rig for zero-track tests: static probe + loaded-song recheck both key on
/// the file's last path component.
private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int?, Never>?
    private var _entered = false
    var entered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _entered
    }
    func wait() async -> Int? {
        await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            _entered = true
            lock.unlock()
        }
    }
    func release(_ value: Int?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

@MainActor
private func rigZeroTrackSegmentProbes(_ qc: QueueCoordinator, zeroNames: Set<String>) {
    qc.inspectSongAction = { url in
        QueueCoordinator.SongProbeResult(
            segmentCount: zeroNames.contains(url.lastPathComponent) ? 0 : 1)
    }
    qc.currentSongSegmentCountProvider = { [weak qc] in
        guard let name = qc?.currentSongURLProvider()?.lastPathComponent else { return nil }
        return zeroNames.contains(name) ? 0 : 1
    }
}

// MARK: - Zero-track silent skip

@Suite(.serialized) struct ZeroTrackSkipPlaybackTests {
    @Test @MainActor func autoAdvanceSkipsZeroTrackWhenShortSkipDisabled() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        rigZeroTrackSegmentProbes(qc, zeroNames: ["zt.mid"])
        let long0 = try h.item("z0.mid", beats: 40, duration: 20.0)
        let zero = try h.zeroTrackItem("zt.mid")
        let long1 = try h.item("z1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, zero, long1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        let toastsBefore = h.player.toasts.toasts.map(\.text)
        await qc.autoAdvance()
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "lands on long1")
        #expect(h.player.songTitle == "z1")
        #expect(h.player.toasts.toasts.map(\.text) == toastsBefore)
    }

    @Test @MainActor func autoAdvanceSkipsZeroTrackWhenShortSkipEnabled() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        rigZeroTrackSegmentProbes(qc, zeroNames: ["zt.mid"])
        qc.setShortTrackSkipEnabled(true)
        let long0 = try h.item("z0.mid", beats: 40, duration: 20.0)
        let zero = try h.unknownItem("zt.mid", beats: 2)
        let long1 = try h.item("z1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, zero, long1])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        let toastsBefore = h.player.toasts.toasts.map(\.text)
        await qc.autoAdvance()
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "lands on long1")
        #expect(h.player.toasts.toasts.map(\.text) == toastsBefore)
        #expect(
            !h.player.toasts.toasts.contains {
                $0.text == L10n.tr("shortSkip.noneLonger", Int64(10))
            })
    }

    @Test @MainActor func loadFirstQualifiedTrackSkipsLeadingZeroTrack() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        rigZeroTrackSegmentProbes(qc, zeroNames: ["zt.mid"])
        let zero = try h.zeroTrackItem("zt.mid")
        let long = try h.item("z9.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([zero, long])
        qc.syncQueueState()
        let toastsBefore = h.player.toasts.toasts.map(\.text)
        let loaded = await qc.loadFirstQualifiedTrack(autoPlay: true)
        #expect(loaded)
        #expect(qc.queue.currentIndex == 1)
        try await waitFor(h.player.hasSong, message: "long track loaded")
        #expect(h.player.toasts.toasts.map(\.text) == toastsBefore)
    }

    @Test @MainActor func autoAdvanceAllZeroTracksEndsSilently() async throws {
        for mode in ["off", "all", "shuffle"] {
            let h = try Harness(library: { root in
                makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
            })
            defer { h.tearDown() }
            let qc = h.player.queueCoordinator
            rigZeroTrackSegmentProbes(qc, zeroNames: ["zt1.mid", "zt2.mid"])
            let long = try h.item("z0.mid", beats: 40, duration: 20.0)
            let z1 = try h.zeroTrackItem("zt1.mid")
            let z2 = try h.zeroTrackItem("zt2.mid")
            qc.queue.appendItems([long, z1, z2])
            if mode == "all" { qc.queue.cycleRepeat() }
            if mode == "shuffle" {
                qc.queue.cycleRepeat()
                qc.toggleShuffle()
            }
            qc.syncQueueState()
            try await h.loadCurrentAndPlay(0)
            let toastsBefore = h.player.toasts.toasts.map(\.text)
            await qc.autoAdvance()
            #expect(qc.queue.currentIndex == 0, "mode \(mode)")
            #expect(h.player.hasSong, "mode \(mode)")
            #expect(h.player.toasts.toasts.map(\.text) == toastsBefore, "mode \(mode)")
        }
    }

    @Test @MainActor func directPlayOnlyZeroTrackKeepsCurrentSong() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        rigZeroTrackSegmentProbes(qc, zeroNames: ["zt.mid", "zt2.mid", "zt3.mid"])
        let long = try h.item("z0.mid", beats: 40, duration: 20.0)
        let zero = try h.zeroTrackItem("zt.mid")
        qc.queue.appendItems([long, zero])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        let toastsBefore = h.player.toasts.toasts.map(\.text)
        await qc.playQueueItem(at: 1)
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
        #expect(h.player.songTitle == "z0")
        await h.player.playNow(url: try h.zeroTrackURL("zt2.mid"))
        #expect(qc.queue.currentIndex == 0)
        #expect(qc.queue.queue.count == 2)
        #expect(h.player.hasSong)
        _ = await qc.handleSystemOpen(urls: [try h.zeroTrackURL("zt3.mid")])
        #expect(qc.queue.currentIndex == 0)
        #expect(qc.queue.queue.count == 2)
        #expect(h.player.hasSong)
        #expect(h.player.toasts.toasts.map(\.text) == toastsBefore)
    }

    @Test @MainActor func zeroSecondButSegmentedTrackStillPlays() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        // 0-second file with one real segment (EOT only): not zero-track,
        // must stay playable with short-skip disabled (real inspector rig).
        let item = try h.zeroItem("zs.mid")
        qc.queue.appendItems([item])
        qc.syncQueueState()
        let played = await qc.playQueueItem(at: 0)
        #expect(played)
        #expect(qc.queue.currentIndex == 0)
        #expect(h.player.hasSong)
    }

    @Test @MainActor func stepAndAvailabilityExcludeKnownZeroTracks() async throws {
        let h = try Harness(library: { root in
            LibraryStore(
                directory: root.appendingPathComponent("lib"),
                inspector: { url in
                    let zero = url.lastPathComponent.hasPrefix("zt")
                    return SongMetadata(
                        title: url.lastPathComponent, url: url,
                        formatDescription: "SMF Type 2", container: .smf,
                        durationSeconds: zero ? 0 : 20,
                        segmentCount: zero ? 0 : 1, trackCount: zero ? 0 : 1,
                        standards: [.gm1])
                },
                persists: false)
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let long0 = try h.item("z0.mid", beats: 40, duration: 20.0)
        let zero = try h.zeroTrackItem("zt.mid")
        let long1 = try h.item("z1.mid", beats: 40, duration: 20.0)
        qc.queue.appendItems([long0, zero, long1])
        qc.syncQueueState()
        #expect(await qc.library.waitForInspection())
        #expect(qc.library.segmentCountLookup()(zero) == 0)
        try await h.loadCurrentAndPlay(0)
        // 下一首可用性越過零軌看到 long1；實際步進也落在 long1。
        #expect(qc.canStepNextConsideringShortSkip)
        let toastsBefore = h.player.toasts.toasts.map(\.text)
        #expect(await qc.stepNext())
        #expect(qc.queue.currentIndex == 2)
        try await waitFor(h.player.hasSong, message: "stepped to long1")
        #expect(h.player.toasts.toasts.map(\.text) == toastsBefore)
        // 上一首方向只剩零軌：不可用且步進無候選、不動位置。
        let h2 = try Harness(library: { root in
            LibraryStore(
                directory: root.appendingPathComponent("lib"),
                inspector: { url in
                    let zero = url.lastPathComponent.hasPrefix("zt")
                    return SongMetadata(
                        title: url.lastPathComponent, url: url,
                        formatDescription: "SMF Type 2", container: .smf,
                        durationSeconds: zero ? 0 : 20,
                        segmentCount: zero ? 0 : 1, trackCount: zero ? 0 : 1,
                        standards: [.gm1])
                },
                persists: false)
        })
        defer { h2.tearDown() }
        let qc2 = h2.player.queueCoordinator
        let zeroFirst = try h2.zeroTrackItem("zt.mid")
        let longSecond = try h2.item("z1.mid", beats: 40, duration: 20.0)
        qc2.queue.appendItems([zeroFirst, longSecond])
        qc2.syncQueueState()
        #expect(await qc2.library.waitForInspection())
        try await h2.loadCurrentAndPlay(1)
        #expect(!qc2.canStepPreviousConsideringShortSkip)
        let toastsBefore2 = h2.player.toasts.toasts.map(\.text)
        let outcome = await qc2.stepPreviousOutcome(toastIfNoCandidate: true)
        #expect(outcome == .noCandidate(skippedShort: false))
        #expect(qc2.queue.currentIndex == 1)
        #expect(h2.player.toasts.toasts.map(\.text) == toastsBefore2)
    }

    @Test @MainActor func autoAdvanceSupersededDuringZeroProbeDoesNotLoadStaleCandidate()
        async throws
    {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let gate = ProbeGate()
        qc.inspectSongAction = { url in
            QueueCoordinator.SongProbeResult(
                segmentCount: url.lastPathComponent == "g1.mid" ? await gate.wait() : 1)
        }
        qc.currentSongSegmentCountProvider = { 1 }
        var recordedLoads: [String] = []
        let originalLoad = qc.loadSongAction
        qc.loadSongAction = { url in
            recordedLoads.append(url.lastPathComponent)
            await originalLoad(url)
        }
        qc.queue.appendItems([
            try h.item("g0.mid", beats: 40, duration: 20.0),
            try h.item("g1.mid", beats: 40, duration: 20.0),
            try h.item("g2.mid", beats: 40, duration: 20.0),
        ])
        qc.syncQueueState()
        try await h.loadCurrentAndPlay(0)
        recordedLoads.removeAll()
        let advanceTask = Task { await qc.autoAdvance() }
        try await waitFor(gate.entered, message: "autoAdvance probe reached gate")
        await qc.playQueueItem(at: 2)
        try await waitFor(h.player.songTitle == "g2", message: "newer navigation plays g2")
        let loadsBeforeRelease = recordedLoads
        gate.release(1)
        await advanceTask.value
        #expect(qc.queue.currentIndex == 2)
        #expect(h.player.songTitle == "g2")
        #expect(recordedLoads == loadsBeforeRelease)
        #expect(!recordedLoads.contains("g1.mid"))
    }

    @Test @MainActor func loadFirstSupersededDuringZeroProbeDoesNotLoadStaleStart() async throws {
        let h = try Harness(library: { root in
            makeNoDurationLibrary(at: root.appendingPathComponent("lib"))
        })
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        let gate = ProbeGate()
        qc.inspectSongAction = { url in
            QueueCoordinator.SongProbeResult(
                segmentCount: url.lastPathComponent == "g1.mid" ? await gate.wait() : 1)
        }
        qc.currentSongSegmentCountProvider = { 1 }
        var recordedLoads: [String] = []
        let originalLoad = qc.loadSongAction
        qc.loadSongAction = { url in
            recordedLoads.append(url.lastPathComponent)
            await originalLoad(url)
        }
        qc.queue.appendItems([
            try h.item("g1.mid", beats: 40, duration: 20.0),
            try h.item("g2.mid", beats: 40, duration: 20.0),
        ])
        qc.syncQueueState()
        let loadTask = Task { await qc.loadFirstQualifiedTrack(autoPlay: true) }
        try await waitFor(gate.entered, message: "loadFirst probe reached gate")
        await qc.playQueueItem(at: 1)
        try await waitFor(h.player.songTitle == "g2", message: "newer navigation plays g2")
        let loadsBeforeRelease = recordedLoads
        gate.release(1)
        _ = await loadTask.value
        #expect(qc.queue.currentIndex == 1)
        #expect(h.player.songTitle == "g2")
        #expect(recordedLoads == loadsBeforeRelease)
        #expect(!recordedLoads.contains("g1.mid"))
    }
}
