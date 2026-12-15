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
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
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

@Suite struct QueueManagementTests {
    @Test @MainActor func playNextMovesTrackAfterCurrent() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: try ["a.mid", "b.mid", "c.mid", "d.mid"].map { try h.song($0) })
        p.queue.play(at: 1)
        p.playNext(at: 3)
        #expect(p.queue.queue.map(\.title) == ["a", "b", "d", "c"])
        #expect(p.queue.currentIndex == 1 && p.queue.currentItem?.title == "b")
        #expect(p.queue.isDirty)
        #expect(p.queueIndex == 2 && p.queueCount == 4)
    }

    @Test @MainActor func sortQueueAlphabeticalKeepsCurrentSong() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.setQueueAutoSort(.off)  // 這個測試要的是「手動排序」，加歌時不要先自動排
        p.appendToQueue(
            urls: try ["track 10.mid", "Banana.mid", "track 2.mid", "apple.mid", "Cherry.mid"].map {
                try h.song($0)
            })
        p.queue.play(at: 2)  // "track 2"
        p.sortQueue(ascending: true)
        #expect(p.queue.queue.map(\.title) == ["apple", "Banana", "Cherry", "track 2", "track 10"])
        #expect(p.queue.currentItem?.title == "track 2" && p.queue.currentIndex == 3)
        #expect(p.queue.isDirty)
        #expect(p.queueIndex == 4 && p.queueCount == 5)
        p.sortQueue(ascending: false)
        #expect(p.queue.queue.map(\.title) == ["track 10", "track 2", "Cherry", "Banana", "apple"])
        #expect(p.queue.currentItem?.title == "track 2" && p.queue.currentIndex == 1)
    }

    @Test @MainActor func sortQueueAlreadySortedStaysCleanAndEmptyIsSafe() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.sortQueue()  // empty: must not crash
        p.appendToQueue(urls: try ["a.mid", "b.mid"].map { try h.song($0) })
        p.queue.markSaved(sourceID: nil, name: nil)
        p.sortQueue(ascending: true)
        #expect(p.queue.queue.map(\.title) == ["a", "b"])
        #expect(!p.queue.isDirty)
    }

    @Test @MainActor func addingFilesAutoSortsAZByDefault() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        #expect(p.settings.queueAutoSort == .ascending)
        p.appendToQueue(urls: try ["c.mid", "a.mid"].map { try h.song($0) })
        #expect(p.queue.queue.map(\.title) == ["a", "c"])
        #expect(p.queue.currentIndex == 0 && p.queue.currentItem?.title == "a")  // 空清單加歌：目前曲目是排序後第一首
        p.queue.play(at: 1)  // "c"
        p.appendToQueue(urls: try ["b.mid", "10.mid", "2.mid"].map { try h.song($0) })
        #expect(p.queue.queue.map(\.title) == ["2", "10", "a", "b", "c"])
        #expect(p.queue.currentItem?.title == "c")  // 正在播的歌位置跟著走
    }

    @Test @MainActor func autoSortOffKeepsAppendOrderAndDescendingWorks() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.setQueueAutoSort(.off)
        p.appendToQueue(urls: try ["c.mid", "a.mid", "b.mid"].map { try h.song($0) })
        #expect(p.queue.queue.map(\.title) == ["c", "a", "b"])
        p.setQueueAutoSort(.descending)  // 切換時立刻套用
        #expect(p.queue.queue.map(\.title) == ["c", "b", "a"])
        p.appendToQueue(urls: try ["d.mid"].map { try h.song($0) })
        #expect(p.queue.queue.map(\.title) == ["d", "c", "b", "a"])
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
        p.setQueueAutoSort(.off)
        let gone = h.root.appendingPathComponent("gone.mid")  // never created
        let b = try h.song("b.mid")
        p.appendToQueue(urls: [gone, b])
        let item = p.queue.queue[0]
        #expect(p.playlistStore.isMissing(item))

        let newURL = try h.song("renamed.mid")
        p.relinkQueueItem(item, to: newURL)
        let fixed = p.queue.queue[0]
        #expect(p.queue.queue.count == 2)
        #expect(fixed.id == item.id)
        #expect(fixed.title == item.title)  // relink keeps the song's title
        #expect(fixed.fallbackPath == newURL.path)
        #expect(fixed.fallbackPath != item.fallbackPath)
        #expect(!p.playlistStore.isMissing(fixed))
        #expect(p.queue.queue[1].title == "b")
        #expect(p.queue.isDirty)
    }

    @Test @MainActor func relinkAlsoFixesSourceList() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let gone = h.root.appendingPathComponent("gone.mid")
        let item = p.playlistStore.makeItem(for: gone)
        let doc = p.playlistStore.createPlaylist(named: "清單", items: [item])
        p.openList(doc)
        #expect(p.queue.sourceListID == doc.id)
        let newURL = try h.song("found.mid")
        p.relinkQueueItem(item, to: newURL)
        let saved = try #require(p.playlistStore.loadDocument(id: doc.id))
        #expect(saved.items.first?.id == item.id)
        #expect(saved.items.first?.fallbackPath == newURL.path)
        #expect(p.queue.sourceListID == doc.id)
        // Written back to the list already: titles match, queue stays clean.
        #expect(saved.items.first?.title == p.queue.queue.first?.title)
        #expect(!p.queue.isDirty)
    }

    @Test @MainActor func appendListToQueueAppendsWithoutReplacing() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("x.mid")])
        let listItems = try ["l1.mid", "l2.mid"].map {
            p.playlistStore.makeItem(for: try h.song($0))
        }
        let doc = p.playlistStore.createPlaylist(named: "L", items: listItems)

        p.appendListToQueue(id: doc.id)
        #expect(p.queue.queue.map(\.title) == ["l1", "l2", "x"])  // 加入後套用預設 A→Z
        #expect(p.queue.currentItem?.title == "x")  // 目前曲目跟著移動
        #expect(p.queue.sourceListID == nil)  // not replaced by the list
        #expect(p.queue.isDirty)
        #expect(p.toasts.toasts.contains { $0.text == DesignTokens.Copy.addedToQueue(2) })

        p.appendListToQueue(id: UUID())  // unknown list
        #expect(p.queue.queue.count == 3)
        #expect(p.toasts.toasts.contains { $0.text == DesignTokens.Copy.listUnreadable })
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

        p.openList(doc)
        #expect(p.queue.queue.count == 2)
        #expect(library.entries.count == 2)
        #expect(await library.waitForInspection())
        let lookup = p.library.durationLookup()
        for item in p.queue.queue {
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

        p.deleteList(id: doc.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.loadDocument(id: doc.id) == nil)
        #expect(!store.summaries.contains { $0.id == doc.id })
        #expect(p.recentlyDeletedList?.id == doc.id)

        p.restoreDeletedList()
        #expect(p.recentlyDeletedList == nil)
        let back = try #require(store.loadDocument(id: doc.id))
        #expect(back.name == "要刪的")
        #expect(back.items.map(\.id) == items.map(\.id))
        #expect(store.summaries.contains { $0.id == doc.id && $0.name == "要刪的" && $0.count == 2 })

        p.restoreDeletedList()  // nothing pending: no-op
        #expect(store.summaries.filter { $0.id == doc.id }.count == 1)
    }

    @Test @MainActor func openFolderAppendsAllMIDIs() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("x.mid")])
        let folder = h.root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try h.song("b.mid", in: folder)
        _ = try h.song("a.mid", in: folder)
        try "hi".write(
            to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        await p.open(urls: [folder])
        #expect(p.queue.queue.map(\.title) == ["a", "b", "x"])  // 資料夾加入後套用預設 A→Z
        #expect(p.queue.currentItem?.title == "x")
        #expect(p.queue.isDirty)
        // No toast assertion here: open() then loads the first song, which
        // can outlast the toast lifetime (timing-dependent).
    }

    @Test @MainActor func importingPlaylistIntoDirtyQueueAsksFirst() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("x.mid"), try h.song("y.mid")])
        #expect(p.queue.isDirty)
        let song = try h.song("z.mid")
        let m3u = h.root.appendingPathComponent("in.m3u8")
        try "#EXTM3U\n\(song.path)\n".write(to: m3u, atomically: true, encoding: .utf8)

        await p.open(urls: [m3u])
        #expect(p.pendingListDoc != nil)
        #expect(p.queue.queue.map(\.title) == ["x", "y"])
    }

    @Test @MainActor func openingOneFileWithQueueKeepsQueueAndPlayerInSync() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid"), try h.song("c.mid")])
        p.queue.play(at: 0)
        let other = try h.song("other.mid")

        await p.open(urls: [other])
        let current = try #require(p.queue.currentItem)
        #expect(
            BookmarkResolver.resolve(current).url?.standardizedFileURL == other.standardizedFileURL)
        #expect(p.songMetadata?.url?.standardizedFileURL == other.standardizedFileURL)
        #expect(p.queue.queue.map(\.title) == ["a", "other", "b", "c"])
    }

    @Test @MainActor func clearEmptiesQueueAndUndoRestores() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid")])
        p.queue.play(at: 1)
        p.queue.setShuffle(true)

        p.queue.clear()
        #expect(p.queue.queue.isEmpty)
        #expect(p.queue.currentIndex == nil)
        #expect(!p.queue.shuffleEnabled)
        #expect(p.queue.canUndo)

        p.queue.undoRemove()
        #expect(p.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queue.currentIndex == 1)
        #expect(p.queue.shuffleEnabled)
        #expect(!p.queue.canUndo)
    }

    @Test @MainActor func clearQueueUnloadsSongAndOffersUndo() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid")])
        await p.playQueueItem(at: 0)
        #expect(p.hasSong)

        await p.clearQueue()
        #expect(p.queue.queue.isEmpty)
        #expect(!p.hasSong)
        #expect(p.toasts.toasts.contains { $0.text == "已清空待播清單" && $0.action == .undoQueue })

        p.undoQueueRemove()
        #expect(p.queue.queue.map(\.title) == ["a", "b"])
    }

    @Test @MainActor func clearThenAddPlaysNewSongNotOld() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("old.mid")
        p.appendToQueue(urls: [a])
        await p.playQueueItem(at: 0)
        try #require(p.hasSong)

        await p.clearQueue()
        #expect(!p.hasSong)

        let b = try h.song("new.mid")
        p.appendToQueue(urls: [b])
        // 播放鍵 fallback：沒有載入歌曲但佇列有歌時，先載入目前曲目再播。
        await p.transport.play()
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
        #expect(p.queue.currentItem?.title == "new")
    }

    @Test @MainActor func removeAllViaDeleteUnloadsStaleSong() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.appendToQueue(urls: [try h.song("a.mid")])
        await p.playQueueItem(at: 0)
        try #require(p.hasSong)

        // 全選刪除（不走清空鈕）也要卸載，否則加新歌後播放鍵續播舊歌。
        p.removeQueue(at: IndexSet(integersIn: 0..<p.queue.queue.count))
        #expect(p.queue.queue.isEmpty)
        #expect(!p.hasSong)

        let b = try h.song("b.mid")
        p.appendToQueue(urls: [b])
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
        p.appendToQueue(urls: [a, b])
        // 直接點播第二首（雙擊路徑）：載入後要自動播，不只停在 ready。
        await p.playQueueItem(at: 1)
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
        p.appendToQueue(urls: [a, b])
        await p.playQueueItem(at: 0)
        try #require(p.hasSong)
        try #require(await waitForPlaying(p))

        // 播放狀態下按下一首：要自動播下一首，不停在 ready。
        await p.stepNext()
        try #require(p.hasSong)
        #expect(p.songMetadata?.url?.standardizedFileURL == b.standardizedFileURL)
        #expect(await waitForPlaying(p))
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
