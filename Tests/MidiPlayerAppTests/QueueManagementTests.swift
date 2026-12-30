// SPDX-License-Identifier: GPL-3.0-or-later
// U10: queue management through the ViewModel — play next, relink a queue
// track, append a saved list, delete/restore a list, open a folder.

import Foundation
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func minimalMIDI() -> Data {
    let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
        ] + track)
}

/// Isolated VM: temp playlist/ROM dirs, private defaults, no audio.
@MainActor
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init(library: LibraryStore? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-queue-mgmt-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        pump = Task.detached {
            while !Task.isCancelled {
                // A 480-tick fixture must outlive a telemetry poll even under CI load.
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: library)
    }

    func song(_ name: String, in dir: URL? = nil) throws -> URL {
        let url = (dir ?? root).appendingPathComponent(name)
        try minimalMIDI().write(to: url)
        return url
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@Suite(TraditionalChinese()) struct QueueManagementTests {
    /// A row item for url carrying the given per-row routing
    /// (nil = legacy row: resolve from the file preferences).
    @MainActor private func routingItem(
        _ p: PlayerViewModel, _ url: URL, _ routing: ItemRouting?
    ) -> PlaylistItem {
        var item = p.playlistStore.makeItem(for: url)
        item.routing = routing
        return item
    }

    /// Same URL in several queue rows: each row plays with its own
    /// routing, .automatic ignores the remembered file values, and a
    /// routing-nil (legacy) row resolves from the file with the
    /// source winning over the standard.
    @Test @MainActor func sameURLRowsPlayWithOwnRouting() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try h.song("same.mid")
        try p.songPreferences.setStandardOverride(.mt32, for: url)
        try p.songPreferences.setPlaybackSource("fluidsynth", for: url)
        p.queueCoordinator.queue.appendItems([
            routingItem(p, url, .standard(.gs)),
            routingItem(p, url, .source("ymf262")),
            routingItem(p, url, .automatic),
            routingItem(p, url, nil),
        ])
        p.queueCoordinator.syncQueueState()
        let rows = p.queueCoordinator.queue.queue
        #expect(rows.count == 4)

        await p.queueCoordinator.playQueueItem(at: 0)
        #expect(p.hasSong)
        #expect(p.activeRoutingItemID == rows[0].id)
        #expect(p.queueCoordinator.activeRoutingItemID == rows[0].id)
        #expect(p.transport.songStandardOverride == .gs)
        #expect(p.transport.songPlaybackSource == nil)

        await p.queueCoordinator.playQueueItem(at: 1)
        #expect(p.activeRoutingItemID == rows[1].id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == "ymf262")

        await p.queueCoordinator.playQueueItem(at: 2)
        #expect(p.activeRoutingItemID == rows[2].id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == nil)

        await p.queueCoordinator.playQueueItem(at: 3)
        #expect(p.activeRoutingItemID == rows[3].id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == "fluidsynth")
    }

    /// Auto-advance hands the candidate row itself to the loader (not
    /// just its URL): the landed row's routing governs, even when the
    /// previous row of the same file carried a different one.
    @Test @MainActor func autoAdvanceUsesCandidateRowRouting() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try h.song("advance-same.mid")
        p.queueCoordinator.queue.appendItems([
            routingItem(p, url, .standard(.gs)),
            routingItem(p, url, .source("ymf262")),
        ])
        p.queueCoordinator.syncQueueState()
        let rows = p.queueCoordinator.queue.queue
        await p.queueCoordinator.playQueueItem(at: 0)
        #expect(p.transport.songStandardOverride == .gs)

        await p.queueCoordinator.autoAdvance()
        #expect(p.queueCoordinator.queue.currentIndex == 1)
        #expect(p.activeRoutingItemID == rows[1].id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == "ymf262")
    }

    /// Reload re-resolves the active row's latest routing: changing
    /// the row (standard -> automatic -> source) is what the reload
    /// applies, never the file preference of the moment.
    @Test @MainActor func reloadUsesLatestActiveRowRouting() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try h.song("reload-row.mid")
        p.queueCoordinator.queue.appendItems([routingItem(p, url, .standard(.gs))])
        p.queueCoordinator.syncQueueState()
        await p.queueCoordinator.playQueueItem(at: 0)
        #expect(p.hasSong)
        #expect(p.transport.songStandardOverride == .gs)
        let row = p.queueCoordinator.queue.queue[0]
        let currentURL = try #require(p.songMetadata?.url)

        var automatic = row
        automatic.routing = .automatic
        p.queueCoordinator.queue.replaceItem(at: 0, with: automatic)
        await p.reloadCurrentSongPreservingState(url: currentURL)
        #expect(p.hasSong)
        #expect(p.activeRoutingItemID == row.id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == nil)

        var sourced = automatic
        sourced.routing = .source("ymf262")
        p.queueCoordinator.queue.replaceItem(at: 0, with: sourced)
        await p.reloadCurrentSongPreservingState(url: currentURL)
        #expect(p.hasSong)
        #expect(p.activeRoutingItemID == row.id)
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.songPlaybackSource == "ymf262")
    }

    @Test @MainActor func playNextMovesTrackAfterCurrent() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(
            urls: try ["a.mid", "b.mid", "c.mid", "d.mid"].map { try h.song($0) })
        p.queueCoordinator.queue.play(at: 1)
        p.queueCoordinator.playNext(at: 3)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b", "d", "c"])
        #expect(
            p.queueCoordinator.queue.currentIndex == 1
                && p.queueCoordinator.queue.currentItem?.title == "b")
        #expect(p.queueCoordinator.queue.isDirty)
        #expect(p.queueCoordinator.queueIndex == 2 && p.queueCoordinator.queueCount == 4)
    }

    @Test @MainActor func sortQueueAlphabeticalKeepsCurrentSong() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)  // 這個測試要的是「手動排序」，加歌時不要先自動排
        p.queueCoordinator.appendToQueue(
            urls: try ["track 10.mid", "Banana.mid", "track 2.mid", "apple.mid", "Cherry.mid"].map {
                try h.song($0)
            })
        p.queueCoordinator.queue.play(at: 2)  // "track 2"
        p.queueCoordinator.sortQueue(ascending: true)
        #expect(
            p.queueCoordinator.queue.queue.map(\.title) == [
                "apple", "Banana", "Cherry", "track 2", "track 10",
            ])
        #expect(
            p.queueCoordinator.queue.currentItem?.title == "track 2"
                && p.queueCoordinator.queue.currentIndex == 3)
        #expect(p.queueCoordinator.queue.isDirty)
        #expect(p.queueCoordinator.queueIndex == 4 && p.queueCoordinator.queueCount == 5)
        p.queueCoordinator.sortQueue(ascending: false)
        #expect(
            p.queueCoordinator.queue.queue.map(\.title) == [
                "track 10", "track 2", "Cherry", "Banana", "apple",
            ])
        #expect(
            p.queueCoordinator.queue.currentItem?.title == "track 2"
                && p.queueCoordinator.queue.currentIndex == 1)
    }

    @Test @MainActor func sortQueueAlreadySortedStaysCleanAndEmptyIsSafe() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.sortQueue()  // empty: must not crash
        p.queueCoordinator.appendToQueue(urls: try ["a.mid", "b.mid"].map { try h.song($0) })
        p.queueCoordinator.queue.markSaved(sourceID: nil, name: nil)
        p.queueCoordinator.sortQueue(ascending: true)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(!p.queueCoordinator.queue.isDirty)
    }

    /// 目錄唯讀 → 儲存失敗：佇列必須維持 dirty、來源清單不變、
    /// 清單舊內容不被破壞；連續兩次失敗都要回報失敗
    /// （錯誤訊息相同，看不出變化）。
    @Test @MainActor func saveQueueFailureKeepsDirtyAndKeepsSource() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: try ["a.mid", "b.mid"].map { try h.song($0) })
        let saved = p.queueCoordinator.saveQueueReportingResult(as: "Locked")
        #expect(saved)
        let sourceID = try #require(p.queueCoordinator.queue.sourceListID)
        #expect(!p.queueCoordinator.queue.isDirty)

        p.queueCoordinator.appendToQueue(urls: [try h.song("c.mid")])
        #expect(p.queueCoordinator.queue.isDirty)

        let lists = p.playlistStore.baseDirectory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lists.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: lists.path)
        }

        // 同樣的失敗再來一次：訊息完全相同，不能靠訊息判斷。
        let firstFailure = p.queueCoordinator.saveQueueReportingResult()
        let repeatedFailure = p.queueCoordinator.saveQueueReportingResult()
        #expect(!firstFailure)
        #expect(!repeatedFailure)
        #expect(p.queueCoordinator.queue.isDirty)
        #expect(p.queueCoordinator.queue.sourceListID == sourceID)
        #expect(p.playlistStore.loadDocument(id: sourceID)?.items.map(\.title) == ["a", "b"])
        #expect(p.playlistStore.summaries.first?.count == 2)  // 摘要也不能前進

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lists.path)
        let retry = p.queueCoordinator.saveQueueReportingResult()
        #expect(retry)
        #expect(!p.queueCoordinator.queue.isDirty)
        #expect(
            p.playlistStore.loadDocument(id: sourceID)?.items.map(\.title) == ["a", "b", "c"])
    }

    /// 換清單前的「先儲存」失敗 → 不得換掉佇列；pending 保留供重試。
    @Test @MainActor func confirmPendingListSaveFailureKeepsQueueAndPending() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: try ["a.mid", "b.mid"].map { try h.song($0) })
        let otherSong = try h.song("x.mid")
        p.queueCoordinator.openList(
            PlaylistDocument(
                name: "Other",
                items: [
                    PlaylistItem(title: "x", bookmark: Data(), fallbackPath: otherSong.path)
                ]))
        #expect(p.queueCoordinator.pendingListDoc != nil)

        let lists = p.playlistStore.baseDirectory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lists.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: lists.path)
        }

        await p.queueCoordinator.confirmPendingList(saveFirst: true)
        #expect(p.queueCoordinator.pendingListDoc != nil)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.isDirty)
    }

    /// 系統開檔前的「先儲存」失敗 → 不開檔（不換佇列），
    /// pending 保留供重試。
    @Test @MainActor func confirmPendingSystemOpenSaveFailureOpensNothing() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: try ["a.mid", "b.mid"].map { try h.song($0) })
        let incoming = try h.song("incoming.mid")
        let gated = await p.queueCoordinator.handleSystemOpen(urls: [incoming])
        #expect(gated == .needsConfirm([incoming]))
        #expect(p.queueCoordinator.pendingSystemOpenURLs == [incoming])

        let lists = p.playlistStore.baseDirectory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lists.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: lists.path)
        }

        let outcome = await p.queueCoordinator.confirmPendingSystemOpen(saveFirst: true)
        #expect(outcome == nil)
        #expect(p.queueCoordinator.pendingSystemOpenURLs == [incoming])
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.isDirty)
    }

    @Test @MainActor func addingFilesAutoSortsAZByDefault() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        #expect(p.settings.queueAutoSort == .ascending)
        p.queueCoordinator.appendToQueue(urls: try ["c.mid", "a.mid"].map { try h.song($0) })
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "c"])
        #expect(
            p.queueCoordinator.queue.currentIndex == 0
                && p.queueCoordinator.queue.currentItem?.title == "a")  // 空清單加歌：目前曲目是排序後第一首
        p.queueCoordinator.queue.play(at: 1)  // "c"
        p.queueCoordinator.appendToQueue(
            urls: try ["b.mid", "10.mid", "2.mid"].map { try h.song($0) })
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["2", "10", "a", "b", "c"])
        #expect(p.queueCoordinator.queue.currentItem?.title == "c")  // 正在播的歌位置跟著走
    }

    @Test @MainActor func autoSortOffKeepsAppendOrderAndDescendingWorks() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        p.queueCoordinator.appendToQueue(
            urls: try ["c.mid", "a.mid", "b.mid"].map { try h.song($0) })
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["c", "a", "b"])
        p.queueCoordinator.setQueueAutoSort(.descending)  // 切換時立刻套用
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["c", "b", "a"])
        p.queueCoordinator.appendToQueue(urls: try ["d.mid"].map { try h.song($0) })
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["d", "c", "b", "a"])
    }

    @Test func tempoPresetsAreHalfToTwoInQuarterSteps() {
        #expect(DesignTokens.tempoPresets == [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0])
        #expect(
            DesignTokens.tempoPresets.map(DesignTokens.Copy.tempoPresetText)
                == ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"])
    }

    @Test @MainActor func relinkQueueItemKeepsPlaceAndClearsMissing() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let gone = h.root.appendingPathComponent("gone.mid")  // never created
        let b = try h.song("b.mid")
        p.queueCoordinator.appendToQueue(urls: [gone, b])
        let item = p.queueCoordinator.queue.queue[0]
        #expect(p.playlistStore.isMissing(item))

        let newURL = try h.song("renamed.mid")
        p.queueCoordinator.relinkQueueItem(item, to: newURL)
        let fixed = p.queueCoordinator.queue.queue[0]
        #expect(p.queueCoordinator.queue.queue.count == 2)
        #expect(fixed.id == item.id)
        #expect(fixed.title == item.title)  // relink keeps the song's title
        #expect(fixed.fallbackPath == newURL.path)
        #expect(fixed.fallbackPath != item.fallbackPath)
        #expect(!p.playlistStore.isMissing(fixed))
        #expect(p.queueCoordinator.queue.queue[1].title == "b")
        #expect(p.queueCoordinator.queue.isDirty)
    }

    @Test @MainActor func relinkAlsoFixesSourceList() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let gone = h.root.appendingPathComponent("gone.mid")
        let item = p.playlistStore.makeItem(for: gone)
        let doc = p.playlistStore.createPlaylist(named: "清單", items: [item])
        p.queueCoordinator.openList(doc)
        #expect(p.queueCoordinator.queue.sourceListID == doc.id)
        let newURL = try h.song("found.mid")
        p.queueCoordinator.relinkQueueItem(item, to: newURL)
        let saved = try #require(p.playlistStore.loadDocument(id: doc.id))
        #expect(saved.items.first?.id == item.id)
        #expect(saved.items.first?.fallbackPath == newURL.path)
        #expect(p.queueCoordinator.queue.sourceListID == doc.id)
        // Written back to the list already: titles match, queue stays clean.
        #expect(saved.items.first?.title == p.queueCoordinator.queue.queue.first?.title)
        #expect(!p.queueCoordinator.queue.isDirty)
    }

    @Test @MainActor func appendListToQueueAppendsWithoutReplacing() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("x.mid")])
        let listItems = try ["l1.mid", "l2.mid"].map {
            p.playlistStore.makeItem(for: try h.song($0))
        }
        let doc = p.playlistStore.createPlaylist(named: "L", items: listItems)

        p.queueCoordinator.appendListToQueue(id: doc.id)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["l1", "l2", "x"])  // 加入後套用預設 A→Z
        #expect(p.queueCoordinator.queue.currentItem?.title == "x")  // 目前曲目跟著移動
        #expect(p.queueCoordinator.queue.sourceListID == nil)  // not replaced by the list
        #expect(p.queueCoordinator.queue.isDirty)
        #expect(p.toasts.toasts.contains { $0.text == DesignTokens.Copy.addedToQueue(2) })

        p.queueCoordinator.appendListToQueue(id: UUID())  // unknown list
        #expect(p.queueCoordinator.queue.queue.count == 3)
        #expect(p.toasts.toasts.contains { $0.text == DesignTokens.Copy.listUnreadable })
    }

    /// appendItemsToQueue must append the rows themselves: routing
    /// survives (not dropped by a round-trip through URLs), each
    /// queue copy gets a fresh UUID, and the same file twice stays
    /// two independent rows.
    @Test @MainActor func appendItemsToQueuePreservesRoutingWithFreshIDs() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try h.song("dup.mid")
        let a = routingItem(p, url, .source("ymf262"))
        let b = routingItem(p, url, .standard(.xg))
        p.queueCoordinator.appendItemsToQueue([a, b])
        let rows = p.queueCoordinator.queue.queue
        #expect(rows.count == 2)
        #expect(rows[0].routing == .source("ymf262"))
        #expect(rows[1].routing == .standard(.xg))
        #expect(rows[0].id != a.id)
        #expect(rows[1].id != b.id)
        #expect(rows[0].id != rows[1].id)
        p.refreshSynthCatalog()
        #expect(p.playbackSource(for: rows[0]) == "ymf262")
        #expect(p.standardOverride(for: rows[0]) == nil)
        #expect(p.playbackSource(for: rows[1]) == nil)
        #expect(p.standardOverride(for: rows[1]) == .xg)
    }

    /// Appending a whole list makes independent queue copies with the
    /// routing kept, and appending it again adds another set of rows
    /// instead of colliding with the first.
    @Test @MainActor func appendListToQueueCopiesRowsIndependently() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try h.song("listcopy.mid")
        let doc = p.queueCoordinator.createPlaylist(
            named: "L", items: [routingItem(p, url, .standard(.mt32))])
        let saved = try #require(p.playlistStore.loadDocument(id: doc.id))

        p.queueCoordinator.appendListToQueue(id: doc.id)
        p.queueCoordinator.appendListToQueue(id: doc.id)
        let rows = p.queueCoordinator.queue.queue
        #expect(rows.count == 2)
        #expect(rows[0].routing == .standard(.mt32))
        #expect(rows[1].routing == .standard(.mt32))
        #expect(rows[0].id != saved.items[0].id)
        #expect(rows[1].id != saved.items[0].id)
        #expect(rows[0].id != rows[1].id)
    }

    /// Adding a row to the source list syncs an independent queue copy
    /// (fresh UUID, routing kept) instead of sharing the list row.
    @Test @MainActor func addItemsToPlaylistSyncsIndependentQueueCopy() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let aURL = try h.song("sync-a.mid")
        let bURL = try h.song("sync-b.mid")
        let doc = p.queueCoordinator.createPlaylist(
            named: "Src", items: [routingItem(p, aURL, .standard(.gs))])
        p.queueCoordinator.openList(
            try #require(p.playlistStore.loadDocument(id: doc.id)), force: true)
        #expect(p.queueCoordinator.queue.queue.count == 1)

        p.queueCoordinator.addItemsToPlaylist(
            [routingItem(p, bURL, .source("ymf262"))], listID: doc.id)
        let saved = try #require(p.playlistStore.loadDocument(id: doc.id))
        let rows = p.queueCoordinator.queue.queue
        #expect(saved.items.count == 2)
        #expect(rows.count == 2)
        #expect(rows[0].routing == .standard(.gs))
        #expect(rows[1].routing == .source("ymf262"))
        #expect(rows[1].id != saved.items[1].id)
        #expect(rows[0].id != saved.items[0].id)
    }

    /// Relink called with the saved-list row (not the queue copy):
    /// the queue copy — rebuilt UUID and all — is found and fixed in
    /// place with its routing kept, and the list row keeps its own id.
    @Test @MainActor func relinkWithListRowFixesQueueCopy() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let gone = h.root.appendingPathComponent("gone.mid")  // never created
        let doc = p.queueCoordinator.createPlaylist(
            named: "R", items: [routingItem(p, gone, .standard(.gs))])
        let saved = try #require(p.playlistStore.loadDocument(id: doc.id))
        let listRow = saved.items[0]
        p.queueCoordinator.openList(saved, force: true)
        let queueRow = try #require(p.queueCoordinator.queue.queue.first)
        #expect(queueRow.id != listRow.id)
        #expect(queueRow.routing == .standard(.gs))

        let newURL = try h.song("found.mid")
        p.queueCoordinator.relinkQueueItem(listRow, to: newURL)
        let fixedQueue = p.queueCoordinator.queue.queue[0]
        #expect(fixedQueue.id == queueRow.id)
        #expect(fixedQueue.fallbackPath == newURL.path)
        #expect(fixedQueue.routing == .standard(.gs))
        let savedAfter = try #require(p.playlistStore.loadDocument(id: doc.id))
        #expect(savedAfter.items[0].id == listRow.id)
        #expect(savedAfter.items[0].fallbackPath == newURL.path)
        #expect(savedAfter.items[0].routing == .standard(.gs))
        #expect(!p.queueCoordinator.queue.isDirty)
    }

    /// Saving the queue writes independent rows (fresh UUIDs, routing
    /// kept): the saved list never shares a row UUID with the queue.
    @Test @MainActor func saveQueueWritesIndependentRowsWithRouting() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        p.queueCoordinator.appendToQueue(urls: [try h.song("saved.mid")])
        var row = p.queueCoordinator.queue.queue[0]
        row.routing = .source("ymf262")
        p.queueCoordinator.queue.replaceItem(at: 0, with: row)

        #expect(p.queueCoordinator.saveQueueReportingResult(as: "Saved"))
        let sid = try #require(p.queueCoordinator.queue.sourceListID)
        let saved = try #require(p.playlistStore.loadDocument(id: sid))
        #expect(saved.items.count == 1)
        #expect(saved.items[0].routing == .source("ymf262"))
        #expect(saved.items[0].id != row.id)
    }

    /// playNow into a non-empty queue inserts after the current row
    /// and tracks the inserted copy as the active routing row.
    @Test @MainActor func playNowTracksInsertedQueueCopy() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let a = try h.song("now-a.mid")
        let b = try h.song("now-b.mid")
        p.queueCoordinator.appendToQueue(urls: [a])
        await p.queueCoordinator.playQueueItem(at: 0)
        #expect(p.hasSong)

        await p.playNow(url: b)
        #expect(p.hasSong)
        #expect(p.queueCoordinator.queue.queue.count == 2)
        #expect(p.queueCoordinator.queue.currentIndex == 1)
        #expect(p.activeRoutingItemID == p.queueCoordinator.queue.queue[1].id)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
    }

    /// 載入播放清單時，它的曲目要送進曲庫背景掃描：清單文件本身沒存時長
    /// （舊清單／匯入情境），掃描完成後佇列與清單明細經由 durationLookup 補上。
    @Test @MainActor func openListSendsListFilesToBackgroundDurationScan() async throws {
        let libDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        let library = LibraryStore(
            directory: libDir,
            inspector: { url in
                SongMetadata(
                    title: url.lastPathComponent, url: url, formatDescription: "SMF Type 0",
                    container: .smf,
                    durationSeconds: 83, segmentCount: 1, trackCount: 1, standards: [.gm1])
            })
        let h = try Harness(library: library)
        defer {
            h.tearDown()
            try? FileManager.default.removeItem(at: libDir)
        }
        let p = h.player
        let urls = try ["d1.mid", "d2.mid"].map { try h.song($0) }
        let items = urls.map { p.playlistStore.makeItem(for: $0) }
        #expect(items.allSatisfy { $0.durationSec == nil })
        let doc = p.playlistStore.createPlaylist(named: "D", items: items)
        #expect(library.entries.isEmpty)

        p.queueCoordinator.openList(doc)
        #expect(p.queueCoordinator.queue.queue.count == 2)
        #expect(library.entries.count == 2)
        #expect(p.queueCoordinator.queueDuration.unknownCount == 2)
        #expect(await library.waitForInspection())
        #expect(p.queueCoordinator.queueDuration.unknownCount == 0)
        #expect(p.queueCoordinator.queueDuration.clock == "02:46")
        let lookup = p.library.durationLookup()
        for item in p.queueCoordinator.queue.queue {
            #expect(lookup(item) == 83)
        }
    }

    @Test @MainActor func deleteListThenRestore() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let store = p.playlistStore
        let items = try ["a.mid", "b.mid"].map { store.makeItem(for: try h.song($0)) }
        let doc = store.createPlaylist(named: "要刪的", items: items)
        let file = store.baseDirectory.appendingPathComponent("\(doc.id.uuidString).json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(store.summaries.contains { $0.id == doc.id })

        p.queueCoordinator.deleteList(id: doc.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.loadDocument(id: doc.id) == nil)
        #expect(!store.summaries.contains { $0.id == doc.id })
        #expect(p.queueCoordinator.recentlyDeletedList?.id == doc.id)

        p.queueCoordinator.restoreDeletedList()
        #expect(p.queueCoordinator.recentlyDeletedList == nil)
        let back = try #require(store.loadDocument(id: doc.id))
        #expect(back.name == "要刪的")
        #expect(back.items.map(\.id) == items.map(\.id))
        #expect(store.summaries.contains { $0.id == doc.id && $0.name == "要刪的" && $0.count == 2 })

        p.queueCoordinator.restoreDeletedList()  // nothing pending: no-op
        #expect(store.summaries.filter { $0.id == doc.id }.count == 1)
    }

    @Test @MainActor func openFolderAppendsAllMIDIs() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("x.mid")])
        let folder = h.root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try h.song("b.mid", in: folder)
        _ = try h.song("a.mid", in: folder)
        try "hi".write(
            to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        await p.open(urls: [folder])
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b", "x"])  // 資料夾加入後套用預設 A→Z
        #expect(p.queueCoordinator.queue.currentItem?.title == "x")
        #expect(p.queueCoordinator.queue.isDirty)
        // No toast assertion here: open() then loads the first song, which
        // can outlast the toast lifetime (timing-dependent).
    }

    @Test @MainActor func importingPlaylistIntoDirtyQueueAsksFirst() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("x.mid"), try h.song("y.mid")])
        #expect(p.queueCoordinator.queue.isDirty)
        let song = try h.song("z.mid")
        let m3u = h.root.appendingPathComponent("in.m3u8")
        try "#EXTM3U\n\(song.path)\n".write(to: m3u, atomically: true, encoding: .utf8)

        await p.open(urls: [m3u])
        #expect(p.queueCoordinator.pendingListDoc != nil)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["x", "y"])
    }

    @Test @MainActor func openingOneFileWithQueueKeepsQueueAndPlayerInSync() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [
            try h.song("a.mid"), try h.song("b.mid"), try h.song("c.mid"),
        ])
        p.queueCoordinator.queue.play(at: 0)
        let other = try h.song("other.mid")

        await p.open(urls: [other])
        let current = try #require(p.queueCoordinator.queue.currentItem)
        #expect(
            BookmarkResolver.resolve(current).url?.standardizedFileURL == other.standardizedFileURL)
        #expect(p.songMetadata?.url?.standardizedFileURL == other.standardizedFileURL)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "other", "b", "c"])
    }

    @Test @MainActor func clearEmptiesQueueAndUndoRestores() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid")])
        p.queueCoordinator.queue.play(at: 1)
        p.queueCoordinator.queue.setShuffle(true)

        p.queueCoordinator.queue.clear()
        #expect(p.queueCoordinator.queue.queue.isEmpty)
        #expect(p.queueCoordinator.queue.currentIndex == nil)
        #expect(!p.queueCoordinator.queue.shuffleEnabled)
        #expect(p.queueCoordinator.queue.canUndo)

        p.queueCoordinator.queue.undoRemove()
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.currentIndex == 1)
        #expect(p.queueCoordinator.queue.shuffleEnabled)
        #expect(!p.queueCoordinator.queue.canUndo)
    }

    @Test @MainActor func clearQueueUnloadsSongAndOffersUndo() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid")])
        await p.queueCoordinator.playQueueItem(at: 0)
        #expect(p.hasSong)

        await p.queueCoordinator.clearQueue()
        #expect(p.queueCoordinator.queue.queue.isEmpty)
        #expect(!p.hasSong)
        #expect(p.toasts.toasts.contains { $0.text == "已清空待播清單" && $0.action == .undoQueue })

        p.queueCoordinator.undoQueueRemove()
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
    }

    @Test @MainActor func clearThenAddPlaysNewSongNotOld() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("old.mid")
        p.queueCoordinator.appendToQueue(urls: [a])
        await p.queueCoordinator.playQueueItem(at: 0)
        try #require(p.hasSong)

        await p.queueCoordinator.clearQueue()
        #expect(!p.hasSong)

        let b = try h.song("new.mid")
        p.queueCoordinator.appendToQueue(urls: [b])
        // 播放鍵 fallback：沒有載入歌曲但佇列有歌時，先載入目前曲目再播。
        await p.transport.play()
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
        #expect(p.queueCoordinator.queue.currentItem?.title == "new")
    }

    @Test @MainActor func removeAllViaDeleteUnloadsStaleSong() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid")])
        await p.queueCoordinator.playQueueItem(at: 0)
        try #require(p.hasSong)

        // 全選刪除（不走清空鈕）也要卸載，否則加新歌後播放鍵續播舊歌。
        p.queueCoordinator.removeQueue(
            at: IndexSet(integersIn: 0..<p.queueCoordinator.queue.queue.count))
        #expect(p.queueCoordinator.queue.queue.isEmpty)
        #expect(!p.hasSong)

        let b = try h.song("b.mid")
        p.queueCoordinator.appendToQueue(urls: [b])
        await p.transport.play()
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
    }

    @Test @MainActor func playQueueItemStartsPlayback() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")
        p.queueCoordinator.appendToQueue(urls: [a, b])
        // 直接點播第二首（雙擊路徑）：載入後要自動播，不只停在 ready。
        await p.queueCoordinator.playQueueItem(at: 1)
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
        // playbackState 經 stateChangesStream 非同步送達，等一下再斷言。
        #expect(await waitForPlaying(p))
    }

    @Test @MainActor func stepNextAutoPlaysWhilePlaying() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")
        p.queueCoordinator.appendToQueue(urls: [a, b])
        await p.queueCoordinator.playQueueItem(at: 0)
        try #require(p.hasSong)
        try #require(await waitForPlaying(p))

        // 播放狀態下按下一首：要自動播下一首，不停在 ready。
        await p.queueCoordinator.stepNext()
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
        #expect(await waitForPlaying(p))
    }

    /// Regression: populating the queue from a saved playlist (or a
    /// restored session) never indexed its files into the library, so
    /// queue durations sat at "--:--". syncQueueState — the funnel
    /// every queue-populating path passes through — must index queue
    /// files synchronously; the background scan then fills durations.
    @Test @MainActor func queueSyncIndexesFilesForDurationScan() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("midi-dur-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(directory: dir, persists: false)
        let h = try Harness(library: library)
        defer { h.tearDown() }
        let p = h.player

        let urls = try ["one.mid", "two.mid"].map { try h.song($0) }
        let items = urls.map { p.playlistStore.makeItem(for: $0) }
        let doc = p.playlistStore.createPlaylist(named: "Durations", items: items)

        // The startPlaylist path: force-load the doc into the queue,
        // then the shared sync point. No await in between runloop turns
        // that could let the synth-sync side task index instead.
        p.queueCoordinator.queue.forceLoad(doc)
        p.queueCoordinator.syncQueueState()

        let known = library.entriesByNormalizedPath()
        for item in p.queueCoordinator.queue.queue {
            let key = SynthTrackCatalog.normalizedPath(item.fallbackPath)
            #expect(known[key] != nil)
        }

        let scanned = await library.waitForInspection(timeout: 10)
        #expect(scanned)
        let lookup = library.durationLookup()
        for item in p.queueCoordinator.queue.queue {
            #expect(lookup(item) != nil)
        }

        // Identification rides the same scan: synthesized standards
        // must resolve the category (no longer "待辨識").
        p.refreshSynthCatalog()
        for item in p.queueCoordinator.queue.queue {
            #expect(p.synthCategory(for: item) != .unidentified)
        }
    }

    /// Regression (1.0.23 field report): the collection folder was
    /// moved, so library entries still carry the old fallbackPath
    /// while their bookmarks resolve to the new location. The dedupe
    /// in add() correctly refuses duplicates via the resolved path,
    /// but the duration/category lookups keyed only by fallbackPath
    /// missed — durations and identification vanished together.
    @Test @MainActor func movedCollectionKeepsDurationsAndCategories() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("midi-moved-\(UUID().uuidString)", isDirectory: true)
        let oldDir = dir.appendingPathComponent("old-place", isDirectory: true)
        let newDir = dir.appendingPathComponent("new-place", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(directory: dir, persists: false)
        let h = try Harness(library: library)
        defer { h.tearDown() }
        let p = h.player

        // Index + scan the files at their original location.
        let oldURLs = try ["one.mid", "two.mid"].map { try h.song($0, in: oldDir) }
        library.add(urls: oldURLs)
        #expect(await library.waitForInspection(timeout: 10))

        // Move the files; bookmarks follow, fallbackPaths do not.
        var newURLs: [URL] = []
        for url in oldURLs {
            let dest = newDir.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            newURLs.append(dest)
        }
        let newItems = newURLs.map { p.playlistStore.makeItem(for: $0) }
        let doc = p.playlistStore.createPlaylist(named: "Moved", items: newItems)
        p.queueCoordinator.queue.forceLoad(doc)
        p.queueCoordinator.syncQueueState()

        // No rescan is needed (entries already inspected): lookups by
        // the new paths must hit through the resolved bookmark paths.
        // P1: second keys come from the background resolution cache — after
        // moving files on disk, explicitly refresh it (the foreground path
        // production uses) and wait for it to land.
        library.refreshMissingAsync()
        #expect(await library.waitForResolutionRefresh(timeout: 10))
        let lookup = library.durationLookup()
        for item in newItems {
            #expect(lookup(item) != nil)
        }
        p.refreshSynthCatalog()
        for item in newItems {
            #expect(p.synthCategory(for: item) != .unidentified)
        }
    }
}

@MainActor
private func waitForPlaying(_ p: PlayerViewModel, timeout: TimeInterval = 5) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if p.transport.playbackState == .playing { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return p.transport.playbackState == .playing
}
