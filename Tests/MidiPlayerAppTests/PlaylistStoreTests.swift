// SPDX-License-Identifier: GPL-3.0-or-later
// U09–U10: playlist persistence, m3u, coordinator, session tests.

import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeItem(named name: String, in dir: URL, createFile: Bool = true) -> PlaylistItem {
    let url = dir.appendingPathComponent(name)
    if createFile {
        try? "dummy".data(using: .utf8)?.write(to: url)
    }
    let bookmark = (try? BookmarkResolver.makeBookmark(for: url)) ?? Data()
    return PlaylistItem(title: name, bookmark: bookmark, fallbackPath: url.path)
}

@Suite struct PlaylistModelsTests {
    @Test @MainActor func jsonRoundTrip() throws {
        let dir = tempDir()
        let item = makeItem(named: "song.mid", in: dir)
        let doc = PlaylistDocument(name: "測試", items: [item])
        let data = try JSONEncoder().encode(doc)
        let back = try JSONDecoder().decode(PlaylistDocument.self, from: data)
        #expect(back.name == "測試")
        #expect(back.items.count == 1)
        #expect(back.items[0].fallbackPath.hasSuffix("song.mid"))
        #expect(back.schemaVersion == 1)
    }

    @Test @MainActor func corruptFileQuarantined() {
        let dir = tempDir()
        let bad = dir.appendingPathComponent("bad.json")
        try? "not-json{{{".data(using: .utf8)?.write(to: bad)
        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.corruptNames.contains("bad"))
        #expect(FileManager.default.fileExists(atPath: bad.appendingPathExtension("corrupt").path))
    }

    @Test @MainActor func futureSchemaNeedsUpdate() throws {
        let dir = tempDir()
        let id = UUID()
        let payload: [String: Any] = [
            "schemaVersion": 2, "id": id.uuidString, "name": "未來",
            "createdAt": "2026-12-12T00:00:00.000Z",
            "modifiedAt": "2026-12-12T00:00:00.000Z", "items": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: dir.appendingPathComponent("\(id.uuidString).json"))
        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.needsUpdateNames.contains("未來"))
        #expect(store.loadDocument(id: id) == nil)
    }

    @Test @MainActor func missingCacheOnlyChangesOnRefresh() throws {
        let dir = tempDir()
        let item = makeItem(named: "cache.mid", in: dir)
        let store = PlaylistStore(baseDirectory: dir)
        store.refreshMissing(for: [item])
        #expect(!store.isMissing(item))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("cache.mid"))
        // isMissing is a pure memory read: the body path never stat()s.
        #expect(!store.isMissing(item))
        store.refreshMissing(for: [item])
        #expect(store.isMissing(item))
    }

    @Test func missingAndRelink() {
        let dir = tempDir()
        let missing = makeItem(named: "gone.mid", in: dir, createFile: false)
        #expect(BookmarkResolver.resolve(missing).isMissing)
        let realURL = dir.appendingPathComponent("gone.mid")
        try? Data().write(to: realURL)
        // Fallback path now exists -> not missing.
        #expect(!BookmarkResolver.resolve(missing).isMissing)
        // Batch candidates find siblings by filename.
        let otherDir = tempDir()
        try? Data().write(to: otherDir.appendingPathComponent("gone.mid"))
        let cands = BookmarkResolver.batchCandidates(missing: [missing], in: otherDir)
        #expect(cands[missing.id] != nil)
    }

    @Test @MainActor func sessionRestoresPaused() {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = makeItem(named: "a.mid", in: dir)
        let b = makeItem(named: "b.mid", in: dir)
        // Save via the debounced path's immediate variant (no 500ms wait).
        store.saveSessionNow(
            QueueSession(items: [a, b], currentIndex: 1, shuffleEnabled: true, repeatMode: .all))
        let back = store.loadSession()
        #expect(back?.items.count == 2)
        #expect(back?.currentIndex == 1)
        #expect(back?.shuffleEnabled == true)
        #expect(back?.repeatMode == .all)
    }

    @Test @MainActor func thousandItemsLoadFast() throws {
        let dir = tempDir()
        let items = (0..<1000).map { i in
            PlaylistItem(title: "t\(i)", bookmark: Data(), fallbackPath: "/tmp/t\(i).mid")
        }
        let doc = PlaylistDocument(name: "大量", items: items)
        let store = PlaylistStore(baseDirectory: dir)
        store.save(doc)
        let start = Date()
        store.refreshLibrary()
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 0.2)
        #expect(store.summaries.first?.count == 1000)
    }

    /// 寫入結果必須由 `save` 自己回報：`health` 每個來源只留最後一則訊息，
    /// 連續兩次一模一樣的失敗看起來完全沒變，
    /// 不能拿它判斷這次寫入是否成功。
    @Test @MainActor func saveReportsWriteResultIncludingRepeatedFailure() throws {
        let dir = tempDir()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let health = PersistenceHealth()
        let store = PlaylistStore(baseDirectory: dir, health: health)
        var doc = store.createPlaylist(
            named: "Keep",
            items: [PlaylistItem(title: "a", bookmark: Data(), fallbackPath: "/tmp/a.mid")])
        #expect(health.lastErrorBySource[.playlists] == nil)

        // 目錄唯讀 → 寫入必定失敗（決定性，不靠時序）。
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        doc.name = "Lost"
        #expect(store.saveReportingResult(doc) == false)
        #expect(health.lastErrorBySource[.playlists] != nil)
        // 同一種失敗仍需回報；訊息可能包含每次新產生的暫存檔 UUID。
        #expect(store.saveReportingResult(doc) == false)
        #expect(health.lastErrorBySource[.playlists] != nil)
        // 舊檔仍在，重試還能覆蓋同一個清單。
        #expect(try #require(store.loadDocument(id: doc.id)).name == "Keep")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(store.saveReportingResult(doc))
        #expect(try #require(store.loadDocument(id: doc.id)).name == "Lost")
        #expect(health.lastErrorBySource[.playlists] == nil)
    }
}

@Suite struct M3UCodecTests {
    @Test func relativeExportAndImportRoundTrip() {
        let dir = tempDir()
        let sub = dir.appendingPathComponent("audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let song = sub.appendingPathComponent("song.mid")
        try? Data().write(to: song)
        let listURL = dir.appendingPathComponent("list.m3u8")
        let text = M3UCodec.encode(items: [(song.path, "Song", 60)], exportURL: listURL)
        #expect(text.contains("#EXTM3U"))
        #expect(text.contains("audio/song.mid"))
        let result = M3UCodec.decode(text, baseDirectory: dir)
        #expect(result.entries.count == 1)
        #expect(result.foundCount == 1 && result.missingCount == 0)
    }

    @Test func absoluteAcrossDisksAndUnknownDirectives() {
        let dir = tempDir()
        let text =
            "#EXTM3U\n#EXTINF:120,Title\n/tmp/absent.mid\n#UNKNOWN:ignore\n#EXTINF:-1,Other\nrelative/missing.mid\n"
        let result = M3UCodec.decode(text, baseDirectory: dir)
        #expect(result.entries.count == 2)
        #expect(result.entries[0].path == "/tmp/absent.mid")
        #expect(result.entries[0].title == "Title")
        #expect(result.entries[0].durationSec == 120)
        #expect(result.missingCount == 2)
    }
}

@Suite struct QueueCoordinatorTests {
    @Test @MainActor func dirtyGateAndSave() {
        let c = PlaybackQueueCoordinator()
        let docA = PlaylistDocument(
            name: "A",
            items: [
                PlaylistItem(title: "a", bookmark: Data(), fallbackPath: "/tmp/a.mid")
            ])
        let docB = PlaylistDocument(
            name: "B",
            items: [
                PlaylistItem(title: "b", bookmark: Data(), fallbackPath: "/tmp/b.mid")
            ])
        c.forceLoad(docA)
        #expect(!c.isDirty)
        c.appendItems([PlaylistItem(title: "x", bookmark: Data(), fallbackPath: "/tmp/x.mid")])
        #expect(c.isDirty)
        #expect(c.loadListCopy(docB) == .needsConfirm)
        c.forceLoad(docB)
        #expect(!c.isDirty && c.queue.count == 1)
    }

    @Test @MainActor func shuffleBagNoRepeat() {
        let c = PlaybackQueueCoordinator()
        let items = (0..<5).map {
            PlaylistItem(title: "\($0)", bookmark: Data(), fallbackPath: "/tmp/\($0).mid")
        }
        c.forceLoad(PlaylistDocument(name: "S", items: items))
        c.play(at: 0)
        c.setShuffle(true)
        var seen = Set<Int>()
        for _ in 0..<4 {
            guard let nxt = c.nextIndex(auto: true) else { break }
            #expect(!seen.contains(nxt))
            seen.insert(nxt)
            c.play(at: nxt)
        }
        #expect(seen.count == 4)
    }

    @Test @MainActor func repeatWrapsAndSingle() {
        let c = PlaybackQueueCoordinator()
        let items = (0..<2).map {
            PlaylistItem(title: "\($0)", bookmark: Data(), fallbackPath: "/tmp/\($0).mid")
        }
        c.forceLoad(PlaylistDocument(name: "R", items: items))
        c.play(at: 1)
        #expect(c.nextIndex(auto: true) == nil)
        c.cycleRepeat()  // off -> all
        #expect(c.repeatMode == .all)
        #expect(c.nextIndex(auto: true) == 0)
        c.cycleRepeat()  // all -> one
        c.play(at: 1)
        #expect(c.nextIndex(auto: true) == 1)
    }

    @Test @MainActor func removeUndoAndMissing() {
        let c = PlaybackQueueCoordinator()
        let items = (0..<3).map {
            PlaylistItem(title: "\($0)", bookmark: Data(), fallbackPath: "/tmp/\($0).mid")
        }
        c.forceLoad(PlaylistDocument(name: "Q", items: items))
        c.play(at: 1)
        c.remove(at: IndexSet(integer: 1))
        #expect(c.queue.count == 2 && c.isDirty)
        c.undoRemove()
        #expect(c.queue.count == 3)
        c.removeMissing { $0.title == "0" }
        #expect(!c.queue.map(\.title).contains("0"))
    }
}

@MainActor
private func loadedCoordinator(count: Int, name: String = "L") -> (
    PlaybackQueueCoordinator, PlaylistDocument
) {
    let c = PlaybackQueueCoordinator()
    let items = (0..<count).map {
        PlaylistItem(title: "\($0)", bookmark: Data(), fallbackPath: "/tmp/\($0).mid")
    }
    let doc = PlaylistDocument(name: name, items: items)
    c.forceLoad(doc)
    return (c, doc)
}

@Suite struct QueueCoordinatorPlayNextTests {
    @Test @MainActor func moveToPlayNextFromAfterCurrent() {
        let (c, doc) = loadedCoordinator(count: 5)
        c.play(at: 1)
        c.moveToPlayNext(from: 4)
        #expect(c.queue.map(\.title) == ["0", "1", "4", "2", "3"])
        #expect(c.currentIndex == 1 && c.currentItem?.title == "1")
        #expect(c.sourceListID == doc.id && c.sourceListName == "L")
        #expect(c.isDirty)
    }

    @Test @MainActor func moveToPlayNextFromBeforeCurrent() {
        let (c, doc) = loadedCoordinator(count: 5)
        c.play(at: 3)
        c.moveToPlayNext(from: 0)
        #expect(c.currentItem?.title == "3")
        #expect(c.currentIndex == 2)
        #expect(c.queue[3].title == "0")  // currentIndex + 1
        #expect(c.queue.map(\.title) == ["1", "2", "3", "0", "4"])
        #expect(c.sourceListID == doc.id && c.sourceListName == "L")
        #expect(c.isDirty)
    }

    @Test @MainActor func moveToPlayNextNoOps() {
        let (c, _) = loadedCoordinator(count: 4)
        c.play(at: 1)
        let before = c.queue.map(\.title)
        c.moveToPlayNext(from: 1)  // current
        c.moveToPlayNext(from: 2)  // already next
        c.moveToPlayNext(from: 9)  // out of range
        c.moveToPlayNext(from: -1)
        #expect(c.queue.map(\.title) == before)
        #expect(c.currentIndex == 1)
        #expect(!c.isDirty)
    }

    @Test @MainActor func replaceItemKeepsPositionAndDirties() {
        let (c, doc) = loadedCoordinator(count: 3)
        c.play(at: 1)
        let fresh = PlaylistItem(title: "new", bookmark: Data(), fallbackPath: "/tmp/new.mid")
        c.replaceItem(at: 2, with: fresh)
        #expect(c.queue.map(\.title) == ["0", "1", "new"])
        #expect(c.queue[2].id == fresh.id)
        #expect(c.currentIndex == 1)
        #expect(c.sourceListID == doc.id)
        #expect(c.isDirty)
    }

    @Test @MainActor func replaceItemOutOfRangeIsNoOp() {
        let (c, _) = loadedCoordinator(count: 2)
        c.replaceItem(
            at: 5, with: PlaylistItem(title: "x", bookmark: Data(), fallbackPath: "/tmp/x.mid"))
        #expect(c.queue.map(\.title) == ["0", "1"])
        #expect(!c.isDirty)
    }

    @Test @MainActor func upcomingIndexSequentialAndRepeat() {
        #expect(PlaybackQueueCoordinator().upcomingIndex == nil)  // empty
        let (c, _) = loadedCoordinator(count: 3)
        c.play(at: 0)
        #expect(c.upcomingIndex == 1)
        c.play(at: 2)
        #expect(c.repeatMode == .off)
        #expect(c.upcomingIndex == nil)  // tail, repeat off
        c.cycleRepeat()  // all
        #expect(c.upcomingIndex == 0)  // wraps
        c.cycleRepeat()  // one
        #expect(c.upcomingIndex == 2)
        c.play(at: 0)
        #expect(c.upcomingIndex == 0)
    }

    @Test @MainActor func upcomingIndexDoesNotConsumeShuffleBag() {
        let (c, _) = loadedCoordinator(count: 6)
        c.play(at: 0)
        c.setShuffle(true)
        // Fill the bag (pops one), then peek without consuming.
        let first = c.nextIndex(auto: false)
        #expect(first != nil && first != 0)
        let peek1 = c.upcomingIndex
        let peek2 = c.upcomingIndex
        #expect(peek1 != nil)
        #expect(peek1 == peek2)
        #expect(c.nextIndex(auto: false) == peek1)
    }
}

@Suite struct MIDIFileIntakeTests {
    @Test func extensionChecksAreCaseInsensitive() {
        #expect(MIDIFileIntake.isMIDI(URL(fileURLWithPath: "/x/a.MID")))
        #expect(MIDIFileIntake.isMIDI(URL(fileURLWithPath: "/x/a.Midi")))
        #expect(MIDIFileIntake.isMIDI(URL(fileURLWithPath: "/x/a.kar")))
        #expect(!MIDIFileIntake.isMIDI(URL(fileURLWithPath: "/x/a.txt")))
        #expect(!MIDIFileIntake.isMIDI(URL(fileURLWithPath: "/x/a.m3u8")))
        #expect(MIDIFileIntake.isPlaylist(URL(fileURLWithPath: "/x/l.M3U8")))
        #expect(MIDIFileIntake.isPlaylist(URL(fileURLWithPath: "/x/l.m3u")))
        #expect(!MIDIFileIntake.isPlaylist(URL(fileURLWithPath: "/x/l.mid")))
    }

    @Test func expandsFoldersAndKeepsPickedOrder() throws {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        let hiddenDir = folder.appendingPathComponent(".hiddenDir", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try fm.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        for path in ["b.mid", "a.MID", "sub/c.kar", "note.txt", ".h.mid", ".hiddenDir/x.mid"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(path))
        }
        let z = root.appendingPathComponent("z.mid")
        let y = root.appendingPathComponent("y.smf")
        let readme = root.appendingPathComponent("readme.txt")
        for url in [z, y, readme] { try Data("x".utf8).write(to: url) }
        let gone = root.appendingPathComponent("gone.mid")

        let out = MIDIFileIntake.midiFiles(in: [z, folder, gone, readme, y])
        #expect(out.map(\.lastPathComponent) == ["z.mid", "a.MID", "b.mid", "c.kar", "y.smf"])
    }

    @Test func emptyAndNonMIDIInputsYieldNothing() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let txt = root.appendingPathComponent("a.txt")
        try? Data("x".utf8).write(to: txt)
        #expect(MIDIFileIntake.midiFiles(in: []).isEmpty)
        #expect(
            MIDIFileIntake.midiFiles(in: [txt, root.appendingPathComponent("missing.mid")]).isEmpty)
        #expect(MIDIFileIntake.midiFiles(in: [root]).isEmpty)
    }
}

@Suite struct PlaylistSidebarOrderTests {
    @Test @MainActor func moveSummariesPersistsAndKeepsOrderAfterEdit() {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = store.createPlaylist(named: "A")
        let b = store.createPlaylist(named: "B")
        let c = store.createPlaylist(named: "C")
        // 沒排過序：修改時間新到舊（C、B、A 或同刻的穩定結果），先固定成 A、B、C。
        store.moveSummaries(from: IndexSet(0..<3), to: 3)  // 先建立順序檔
        let initial = store.summaries.map(\.id)
        #expect(Set(initial) == [a.id, b.id, c.id])

        // 把最後一個拖到最前面。
        store.moveSummaries(from: IndexSet(integer: 2), to: 0)
        let moved = store.summaries.map(\.id)
        #expect(moved == [initial[2], initial[0], initial[1]])

        // 編輯（修改時間更新）不會改變排序。
        store.rename(id: initial[1], to: "Renamed")
        #expect(store.summaries.map(\.id) == moved)

        // 重新載入（重啟 app）仍維持。
        #expect(PlaylistStore(baseDirectory: dir).summaries.map(\.id) == moved)

        // 新建的清單排在最上面，其餘順序不變。
        let d = store.createPlaylist(named: "D")
        #expect(store.summaries.map(\.id) == [d.id] + moved)
    }
}

@Suite struct PlaylistStoreIncrementalSummaryTests {
    /// Normalized comparison: unreadable summaries carry a random UUID and
    /// `Date()` per scan, so compare name/count/flags for those.
    private func normalized(_ summaries: [PlaylistSummary]) -> [[String]] {
        summaries.map { s in
            [
                s.isUnreadable ? "unreadable" : s.id.uuidString, s.name,
                String(s.count), String(s.needsUpdate), String(s.isUnreadable),
                s.isUnreadable
                    ? "x" : String(Int((s.modifiedAt.timeIntervalSince1970 * 1000).rounded())),
            ]
        }
    }

    @MainActor
    private func assertMatchesFreshScan(
        _ store: PlaylistStore, _ dir: URL, ignoringUnreadable: Bool = false
    ) {
        let fresh = PlaylistStore(baseDirectory: dir)
        func filtered(_ summaries: [PlaylistSummary]) -> [[String]] {
            normalized(summaries.filter { !ignoringUnreadable || !$0.isUnreadable })
        }
        #expect(filtered(store.summaries) == filtered(fresh.summaries))
    }

    @Test @MainActor func ownMutationsMatchFullRefresh() throws {
        let dir = tempDir()
        let music = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = store.createPlaylist(
            named: "A", items: (0..<3).map { makeItem(named: "a\($0).mid", in: music) })
        let b = store.createPlaylist(
            named: "B", items: (0..<2).map { makeItem(named: "b\($0).mid", in: music) })
        let c = store.createPlaylist(named: "C")
        assertMatchesFreshScan(store, dir)
        // Custom sidebar order first, then edits must preserve it.
        store.moveSummaries(from: IndexSet(0..<3), to: 3)
        store.moveSummaries(
            from: IndexSet(integer: store.summaries.firstIndex(where: { $0.id == c.id }) ?? 0),
            to: 0)
        assertMatchesFreshScan(store, dir)
        store.rename(id: a.id, to: "A-renamed")
        assertMatchesFreshScan(store, dir)
        let bItems = try #require(store.loadDocument(id: b.id)?.items)
        store.removeItems(ids: [bItems[0].id], from: b.id)
        assertMatchesFreshScan(store, dir)
        store.moveItems(from: IndexSet(integer: 0), to: 2, in: a.id)
        assertMatchesFreshScan(store, dir)
        store.updateShortTrackSkip(
            ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10), for: c.id)
        assertMatchesFreshScan(store, dir)
        store.updateShortTrackSkip(nil, for: c.id)
        assertMatchesFreshScan(store, dir)
        let duplicated = try #require(store.duplicate(id: a.id))
        _ = duplicated
        assertMatchesFreshScan(store, dir)
        _ = store.delete(id: b.id)
        assertMatchesFreshScan(store, dir)
    }

    @Test @MainActor func ownMutationsPreserveLinkedSiblingStates() throws {
        let dir = tempDir()
        // Sibling fixtures present before first launch: future schema +
        // corrupt file. Init quarantines/flags them; own mutations must not
        // disturb or lose those states.
        let futureID = UUID()
        let futurePayload: [String: Any] = [
            "schemaVersion": 2, "id": futureID.uuidString, "name": "未來",
            "createdAt": "2026-12-12T00:00:00.000Z",
            "modifiedAt": "2026-12-12T00:00:00.000Z", "items": [],
        ]
        try JSONSerialization.data(withJSONObject: futurePayload)
            .write(to: dir.appendingPathComponent("\(futureID.uuidString).json"))
        try "not-json{{{".data(using: .utf8)?
            .write(to: dir.appendingPathComponent("bad.json"))
        let store = PlaylistStore(baseDirectory: dir)
        let music = tempDir()
        let mine = store.createPlaylist(
            named: "Mine", items: [makeItem(named: "m.mid", in: music)])
        // A fresh store no longer sees bad.json (already quarantined at
        // first launch), so its unreadable summary is absent there; compare
        // the remaining summaries and assert the quarantined state survives.
        assertMatchesFreshScan(store, dir, ignoringUnreadable: true)
        #expect(store.summaries.contains { $0.isUnreadable && $0.name == "bad" })
        store.rename(id: mine.id, to: "Mine2")
        assertMatchesFreshScan(store, dir, ignoringUnreadable: true)
        #expect(store.summaries.contains { $0.isUnreadable && $0.name == "bad" })
        #expect(store.needsUpdateNames.contains("未來"))
        #expect(store.corruptNames.contains("bad"))

    }
    @Test @MainActor func updateShortTrackSkipKeepsModifiedOrder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let older = store.createPlaylist(named: "Older")
        let newer = store.createPlaylist(named: "Newer")
        // No custom order file: unranked sorts by modifiedAt desc (newer first).
        #expect(store.summaries.map(\.id) == [newer.id, older.id])
        let olderModified = store.summaries.first(where: { $0.id == older.id })?.modifiedAt
        store.updateShortTrackSkip(
            ShortTrackSkipPreference(enabled: false, thresholdSeconds: 3), for: older.id)
        #expect(store.summaries.map(\.id) == [newer.id, older.id])
        #expect(store.summaries.first(where: { $0.id == older.id })?.modifiedAt == olderModified)
        assertMatchesFreshScan(store, dir)
    }
}

@Suite struct TrackFileRevealTests {
    @Test func emptyAndMissingYieldNoURLs() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = makeItem(named: "gone.mid", in: dir, createFile: false)
        let deleted = makeItem(named: "deleted.mid", in: dir)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("deleted.mid"))
        let blank = PlaylistItem(
            title: "blank", bookmark: Data(),
            fallbackPath: dir.appendingPathComponent("nope.mid").path)
        #expect(TrackFileReveal.urls(for: []).isEmpty)
        #expect(TrackFileReveal.urls(for: [missing, deleted, blank]).isEmpty)
    }

    @Test func mixedSelectionDedupesPreservingOrder() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = makeItem(named: "first.mid", in: dir)
        let second = makeItem(named: "second.mid", in: dir)
        let missing = makeItem(named: "gone.mid", in: dir, createFile: false)
        let duplicate = PlaylistItem(
            id: UUID(), title: "again", bookmark: first.bookmark, fallbackPath: first.fallbackPath)
        let urls = TrackFileReveal.urls(for: [missing, first, second, duplicate, first])
        let expected = [
            try #require(BookmarkResolver.resolve(first).url).standardizedFileURL,
            try #require(BookmarkResolver.resolve(second).url).standardizedFileURL,
        ]
        #expect(urls.map { $0.standardizedFileURL } == expected)
    }

    @Test func sameNameInDifferentFoldersKeepsBothIncludingSpecialCharacters() throws {
        let leftDir = tempDir()
        let rightDir = tempDir()
        defer {
            try? FileManager.default.removeItem(at: leftDir)
            try? FileManager.default.removeItem(at: rightDir)
        }
        let name = "曲目 (live) #1.mid"
        let left = makeItem(named: name, in: leftDir)
        let right = makeItem(named: name, in: rightDir)
        let urls = TrackFileReveal.urls(for: [left, right, left])
        #expect(urls.map { $0.lastPathComponent } == [name, name])
        #expect(urls.map { $0.standardizedFileURL } == [
            try #require(BookmarkResolver.resolve(left).url).standardizedFileURL,
            try #require(BookmarkResolver.resolve(right).url).standardizedFileURL,
        ])
    }

    @Test func bookmarkWinsOverDifferentFallback() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let book = dir.appendingPathComponent("book.mid")
        let fall = dir.appendingPathComponent("fall.mid")
        try Data("book".utf8).write(to: book)
        try Data("fall".utf8).write(to: fall)
        let item = PlaylistItem(
            title: "picked", bookmark: try BookmarkResolver.makeBookmark(for: book),
            fallbackPath: fall.path)
        let got = try #require(TrackFileReveal.urls(for: [item]).first).standardizedFileURL
        #expect(got == book.standardizedFileURL)
        #expect(got != fall.standardizedFileURL)
    }
}

@Suite struct ItemRoutingTests {
    @Test func codableRoundTripAllCases() throws {
        for routing in [ItemRouting.automatic, ItemRouting.standard(.xg), ItemRouting.source("fluidsynth")] {
            let data = try JSONEncoder().encode(routing)
            #expect(try JSONDecoder().decode(ItemRouting.self, from: data) == routing)
        }
        #expect(ItemRouting.automatic.standard == nil && ItemRouting.automatic.source == nil)
        #expect(ItemRouting.standard(.gs).standard == .gs && ItemRouting.standard(.gs).source == nil)
        #expect(ItemRouting.source("x").source == "x" && ItemRouting.source("x").standard == nil)
    }

    @Test @MainActor func legacyJSONWithoutRoutingDecodesNil() throws {
        let docJSON = "{\"schemaVersion\":1,\"id\":\"11111111-2222-3333-4444-555555555555\",\"name\":\"old\",\"createdAt\":\"2026-01-01T00:00:00Z\",\"modifiedAt\":\"2026-01-01T00:00:00Z\",\"items\":[{\"id\":\"11111111-2222-3333-4444-555555555556\",\"title\":\"a\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/a.mid\"}]}"
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(docJSON.utf8))
        #expect(doc.items.first?.routing == nil)
        let sessionJSON = "{\"schemaVersion\":1,\"items\":[{\"id\":\"11111111-2222-3333-4444-555555555556\",\"title\":\"a\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/a.mid\"}],\"shuffleEnabled\":false,\"repeatMode\":\"off\"}"
        let session = try JSONDecoder().decode(QueueSession.self, from: Data(sessionJSON.utf8))
        #expect(session.items.first?.routing == nil)
    }

    @Test func resolvedLegacyFallsBackToFilePreferencesSourceFirst() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("song.mid")
        try Data("x".utf8).write(to: url)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setStandardOverride(.mt32, for: url)
        try prefs.setPlaybackSource("some-source", for: url)
        let legacy = PlaylistItem(title: "s", bookmark: Data(), fallbackPath: url.path)
        #expect(legacy.routing == nil)
        // Both remembered: playback source wins over standard override.
        #expect(ItemRouting.resolved(legacy, preferences: prefs) == .source("some-source"))
        try prefs.setPlaybackSource(nil, for: url)
        #expect(ItemRouting.resolved(legacy, preferences: prefs) == .standard(.mt32))
        try prefs.setStandardOverride(nil, for: url)
        #expect(ItemRouting.resolved(legacy, preferences: prefs) == .automatic)
    }

    @Test func resolvedExplicitRoutingNeverFallsBackToFilePreferences() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("song.mid")
        try Data("x".utf8).write(to: url)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setStandardOverride(.mt32, for: url)
        try prefs.setPlaybackSource("file-source", for: url)
        func item(_ routing: ItemRouting?) -> PlaylistItem {
            PlaylistItem(title: "s", bookmark: Data(), fallbackPath: url.path, routing: routing)
        }
        // Explicit automatic does not revive the older file preferences.
        #expect(ItemRouting.resolved(item(.automatic), preferences: prefs) == .automatic)
        #expect(ItemRouting.resolved(item(.standard(.gs)), preferences: prefs) == .standard(.gs))
        #expect(ItemRouting.resolved(item(.source("mine")), preferences: prefs) == .source("mine"))
    }

    @Test @MainActor func storeSetItemRoutingPersistsOnItemsLastWriteWins() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let music = tempDir()
        defer { try? FileManager.default.removeItem(at: music) }
        let store = PlaylistStore(baseDirectory: dir)
        let a = makeItem(named: "a.mid", in: music)
        let b = makeItem(named: "b.mid", in: music)
        let doc = store.createPlaylist(named: "R", items: [a, b])
        let modifiedBefore = try #require(store.loadDocument(id: doc.id)).modifiedAt
        let matched = store.setItemRouting(.standard(.xg), ids: [a.id, UUID()])
        #expect(matched == [a.id])
        let saved = try #require(store.loadDocument(id: doc.id))
        #expect(saved.items.first?.routing == .standard(.xg))
        #expect(saved.items.last?.routing == nil)
        // Routing is a preference-like write: modifiedAt (sidebar order) stays.
        #expect(saved.modifiedAt == modifiedBefore)
        // Last write wins; explicit automatic is stored, not cleared to nil.
        #expect(store.setItemRouting(.automatic, ids: [a.id]) == [a.id])
        #expect(store.loadDocument(id: doc.id)?.items.first?.routing == .automatic)
        #expect(store.setItemRouting(.source("s"), ids: []) == [])
    }

    @Test @MainActor func queueSetItemRoutingLivesInSessionNotSourceList() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let music = tempDir()
        defer { try? FileManager.default.removeItem(at: music) }
        let store = PlaylistStore(baseDirectory: dir)
        let a = makeItem(named: "a.mid", in: music)
        var b = makeItem(named: "b.mid", in: music)
        b.routing = .standard(.gs)
        let doc = store.createPlaylist(named: "Q", items: [a, b])
        let c = PlaybackQueueCoordinator()
        c.forceLoad(doc)
        // Queue copies: independent ids, routing preserved.
        #expect(Set(c.queue.map(\.id)).isDisjoint(with: Set(doc.items.map(\.id))))
        #expect(c.queue.last?.routing == .standard(.gs))
        c.play(at: 1)
        let qid = c.queue[0].id
        #expect(c.setItemRouting(.source("queue-src"), ids: [qid, UUID()]) == [qid])
        #expect(c.queue[0].routing == .source("queue-src"))
        #expect(c.currentIndex == 1)  // selection/playing position kept
        #expect(c.isDirty)
        // Not written back to the source list.
        #expect(store.loadDocument(id: doc.id)?.items.first?.routing == nil)
        // Stored in the session snapshot and restored with ids/index intact.
        let session = c.snapshot()
        #expect(session.items.first?.routing == .source("queue-src"))
        #expect(session.currentIndex == 1 && session.sourceListID == doc.id)
        let restored = PlaybackQueueCoordinator()
        restored.restore(session: session)
        #expect(restored.queue.first?.routing == .source("queue-src"))
        #expect(restored.currentIndex == 1)
        #expect(Set(restored.queue.map(\.id)) == Set(c.queue.map(\.id)))
        store.saveSessionNow(session)
        #expect(store.loadSession()?.items.first?.routing == .source("queue-src"))
    }

    @Test @MainActor func sameItemAppendedTwiceToQueueStaysIndependent() {
        let c = PlaybackQueueCoordinator()
        let item = PlaylistItem(
            title: "t", bookmark: Data(), fallbackPath: "/tmp/t.mid", routing: .standard(.gs))
        c.appendItems([item, item])
        #expect(c.queue.count == 2)
        #expect(c.queue[0].id != item.id && c.queue[1].id != item.id)
        #expect(c.queue[0].id != c.queue[1].id)
        #expect(c.setItemRouting(.automatic, ids: [c.queue[0].id]) == [c.queue[0].id])
        #expect(c.queue[0].routing == .automatic)
        #expect(c.queue[1].routing == .standard(.gs))  // other occurrence untouched
    }

    @Test @MainActor func legacySessionCollidingWithSourceListIDsIsRepairedOnLoad() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let music = tempDir()
        defer { try? FileManager.default.removeItem(at: music) }
        let store = PlaylistStore(baseDirectory: dir)
        let a = makeItem(named: "a.mid", in: music)
        let doc = store.createPlaylist(named: "L", items: [a])
        var sessionItem = a  // legacy session shared the list item id
        sessionItem.routing = .standard(.mt32)
        store.saveSessionNow(
            QueueSession(items: [sessionItem], currentIndex: 0, sourceListID: doc.id))
        let back = try #require(store.loadSession())
        #expect(back.items.first?.id != a.id)
        #expect(back.items.first?.routing == .standard(.mt32))
        #expect(back.sourceListID == doc.id && back.currentIndex == 0)
    }

    @Test func legacyDocumentDuplicateIDsAreUniquedOnDecode() throws {
        let shared = "11111111-2222-3333-4444-555555555556"
        let json = "{\"schemaVersion\":1,\"id\":\"11111111-2222-3333-4444-555555555555\",\"name\":\"dup\",\"createdAt\":\"2026-01-01T00:00:00Z\",\"modifiedAt\":\"2026-01-01T00:00:00Z\",\"items\":[{\"id\":\"\(shared)\",\"title\":\"one\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/one.mid\"},{\"id\":\"\(shared)\",\"title\":\"two\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/two.mid\",\"routing\":{\"kind\":\"standard\",\"standard\":\"gs\"}}]}"
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(json.utf8))
        #expect(doc.items.count == 2)
        #expect(doc.items[0].id.uuidString == shared)  // first occurrence keeps id
        #expect(doc.items[1].id != doc.items[0].id)
        #expect(doc.items[1].routing == .standard(.gs))  // routing preserved
    }

    @Test func legacyDuplicateIDsDecodeIdenticallyOnRepeatedReads() throws {
        let shared = "11111111-2222-3333-4444-555555555556"
        func itemJSON(id: String, title: String, routing: String? = nil) -> String {
            let routingJSON = routing.map { ",\"routing\":\($0)" } ?? ""
            return "{\"id\":\"\(id)\",\"title\":\"\(title)\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/\(title).mid\"\(routingJSON)}"
        }
        let items = [
            itemJSON(id: shared, title: "one"),
            itemJSON(id: shared, title: "two", routing: "{\"kind\":\"standard\",\"standard\":\"gs\"}"),
            itemJSON(id: shared, title: "three"),
        ].joined(separator: ",")
        let json = "{\"schemaVersion\":1,\"id\":\"11111111-2222-3333-4444-555555555555\",\"name\":\"dup\",\"createdAt\":\"2026-01-01T00:00:00Z\",\"modifiedAt\":\"2026-01-01T00:00:00Z\",\"items\":[\(items)]}"
        let first = try JSONDecoder().decode(PlaylistDocument.self, from: Data(json.utf8))
        let second = try JSONDecoder().decode(PlaylistDocument.self, from: Data(json.utf8))
        // Repeated reads of the same legacy bytes must agree row for row, or
        // a row addressed from one read cannot be found by the next.
        #expect(first == second)
        #expect(first.items.map(\.id) == second.items.map(\.id))
        #expect(first.items[0].id.uuidString == shared)  // first occurrence keeps id
        #expect(Set(first.items.map(\.id)).count == first.items.count)
        #expect(first.items[1].routing == .standard(.gs))  // routing preserved
        let sessionJSON = "{\"schemaVersion\":1,\"items\":[\(items)],\"shuffleEnabled\":false,\"repeatMode\":\"off\"}"
        let sessionFirst = try JSONDecoder().decode(QueueSession.self, from: Data(sessionJSON.utf8))
        let sessionSecond = try JSONDecoder().decode(QueueSession.self, from: Data(sessionJSON.utf8))
        #expect(sessionFirst == sessionSecond)
        #expect(Set(sessionFirst.items.map(\.id)).count == sessionFirst.items.count)
    }

    @Test @MainActor func legacyCrossListSharedIDsAreStableAndIndependent() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Legacy duplicate playlist: list B was copied from list A keeping
        // the item UUIDs; list A also carries one intra-list duplicate.
        let docA = "11111111-2222-3333-4444-555555555555"
        let docB = "11111111-2222-3333-4444-555555555666"
        let shared = "11111111-2222-3333-4444-555555555556"
        let uniqueA = "11111111-2222-3333-4444-555555555557"
        let uniqueB = "11111111-2222-3333-4444-555555555558"
        func itemJSON(id: String, title: String, routing: String? = nil) -> String {
            let routingJSON = routing.map { ",\"routing\":\($0)" } ?? ""
            return "{\"id\":\"\(id)\",\"title\":\"\(title)\",\"bookmark\":\"\",\"fallbackPath\":\"/tmp/\(title).mid\"\(routingJSON)}"
        }
        func writeDoc(_ docID: String, _ name: String, _ items: [String]) throws {
            let list = items.joined(separator: ",")
            let json = "{\"schemaVersion\":1,\"id\":\"\(docID)\",\"name\":\"\(name)\",\"createdAt\":\"2026-01-01T00:00:00Z\",\"modifiedAt\":\"2026-01-01T00:00:00Z\",\"items\":[\(list)]}"
            try Data(json.utf8).write(to: dir.appendingPathComponent("\(docID).json"))
        }
        try writeDoc(docA, "A", [
            itemJSON(id: shared, title: "one"),
            itemJSON(id: shared, title: "two", routing: "{\"kind\":\"standard\",\"standard\":\"gs\"}"),
            itemJSON(id: uniqueA, title: "unique-a"),
        ])
        try writeDoc(docB, "B", [
            itemJSON(id: shared, title: "one-copy"),
            itemJSON(id: uniqueB, title: "unique-b"),
        ])
        let store = PlaylistStore(baseDirectory: dir)
        let aID = try #require(UUID(uuidString: docA))
        let bID = try #require(UUID(uuidString: docB))

        // Consecutive reads agree, normal/document ids are untouched, and
        // the shared legacy id is only retained by one list.
        let aFirst = try #require(store.loadDocument(id: aID))
        let aSecond = try #require(store.loadDocument(id: aID))
        let bFirst = try #require(store.loadDocument(id: bID))
        let bSecond = try #require(store.loadDocument(id: bID))
        #expect(aFirst == aSecond)
        #expect(bFirst == bSecond)
        #expect(aFirst.id.uuidString == docA && bFirst.id.uuidString == docB)
        #expect(aFirst.items[0].id.uuidString == shared)  // smaller doc id keeps it
        #expect(aFirst.items[2].id.uuidString == uniqueA)  // unique ids unchanged
        #expect(bFirst.items[1].id.uuidString == uniqueB)
        #expect(bFirst.items[0].id.uuidString != shared)
        #expect(Set(aFirst.items.map(\.id)).isDisjoint(with: Set(bFirst.items.map(\.id))))
        #expect(Set(aFirst.items.map(\.id)).count == aFirst.items.count)
        #expect(aFirst.items[1].routing == .standard(.gs))

        // Routing addressed to list A's copy changes only that copy.
        let targetA = aFirst.items[0]
        #expect(store.setItemRouting(.standard(.xg), ids: [targetA.id]) == [targetA.id])
        let aAfterA = try #require(store.loadDocument(id: aID))
        let bAfterA = try #require(store.loadDocument(id: bID))
        #expect(aAfterA.items[0].routing == .standard(.xg))
        #expect(aAfterA.items[1].routing == .standard(.gs))  // sibling occurrence untouched
        #expect(bAfterA.items[0].id == bFirst.items[0].id)  // still the same row
        #expect(bAfterA.items[0].routing == nil)  // other list untouched

        // And routing addressed to list B's copy changes only that copy.
        let targetB = bAfterA.items[0]
        #expect(store.setItemRouting(.source("b-only"), ids: [targetB.id]) == [targetB.id])
        #expect(store.loadDocument(id: bID)?.items.first?.routing == .source("b-only"))
        #expect(store.loadDocument(id: aID)?.items.first?.routing == .standard(.xg))
    }

    @Test @MainActor func legacySessionCollidingIDsAreStableAcrossLoads() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let music = tempDir()
        defer { try? FileManager.default.removeItem(at: music) }
        let store = PlaylistStore(baseDirectory: dir)
        let a = makeItem(named: "a.mid", in: music)
        let doc = store.createPlaylist(named: "L", items: [a])
        var sessionItem = a  // legacy session shared the list item id
        sessionItem.routing = .standard(.mt32)
        store.saveSessionNow(
            QueueSession(items: [sessionItem], currentIndex: 0, sourceListID: doc.id))
        let first = try #require(store.loadSession())
        let second = try #require(store.loadSession())
        #expect(first == second)
        #expect(first.items.first?.id != a.id)
        #expect(first.items.first?.routing == .standard(.mt32))
        #expect(first.sourceListID == doc.id && first.currentIndex == 0)
    }

    @Test @MainActor func relinkByIndependentQueueCopyStillFixesSourceList() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let music = tempDir()
        defer { try? FileManager.default.removeItem(at: music) }
        let store = PlaylistStore(baseDirectory: dir)
        var a = makeItem(named: "a.mid", in: music)
        a.routing = .standard(.gs)
        let doc = store.createPlaylist(named: "L", items: [a])
        var queueCopy = a
        queueCopy.id = UUID()  // independent queue copy of the same song
        let newURL = music.appendingPathComponent("found.mid")
        try Data("x".utf8).write(to: newURL)
        store.relink(queueCopy, in: doc.id, to: newURL)
        let saved = try #require(store.loadDocument(id: doc.id))
        #expect(saved.items.first?.id == a.id)  // list item identity kept
        #expect(saved.items.first?.fallbackPath == newURL.path)
        #expect(saved.items.first?.routing == .standard(.gs))
    }
}
