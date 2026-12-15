// SPDX-License-Identifier: GPL-3.0-or-later
// U09–U10: playlist persistence, m3u, coordinator, session tests.

import Foundation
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
