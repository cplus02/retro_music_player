// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist CRUD: create / rename / duplicate / delete + restore, item edits
// (append allowing same-file repeats, remove, reorder) and queue → playlist.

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

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-playlist-crud-\(UUID().uuidString)"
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
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
    }

    var store: PlaylistStore { player.playlistStore }

    func song(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try minimalMIDI().write(to: url)
        return url
    }

    func item(_ name: String) throws -> PlaylistItem {
        store.makeItem(for: try song(name))
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@Suite(TraditionalChinese()) struct PlaylistCRUDTests {
    @Test @MainActor func createTrimsNameAndGuardsBlank() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.player.queueCoordinator.createPlaylist(named: "  Boss Fights \n")
        #expect(a.name == "Boss Fights")
        let b = h.player.queueCoordinator.createPlaylist(named: "   ")
        #expect(b.name == "未命名播放清單")
        #expect(h.store.summaries.count == 2)
        #expect(h.store.loadDocument(id: a.id)?.name == "Boss Fights")
    }

    @Test @MainActor func renameTrimsAndRejectsBlank() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let doc = h.player.queueCoordinator.createPlaylist(named: "Old")
        #expect(h.player.queueCoordinator.renamePlaylist(id: doc.id, to: "  New Name  "))
        #expect(h.store.loadDocument(id: doc.id)?.name == "New Name")
        #expect(h.player.queueCoordinator.renamePlaylist(id: doc.id, to: "   ") == false)
        #expect(h.player.queueCoordinator.renamePlaylist(id: UUID(), to: "x") == false)
        #expect(h.store.loadDocument(id: doc.id)?.name == "New Name")
        h.store.rename(id: doc.id, to: "\n ")  // store ignores blank too
        #expect(h.store.loadDocument(id: doc.id)?.name == "New Name")
    }

    @Test @MainActor func renameSyncsQueueSourceAndSynthCatalog() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let item = try h.item("a.mid")
        let doc = h.player.queueCoordinator.createPlaylist(named: "Before", items: [item])
        h.player.queueCoordinator.openList(try #require(h.store.loadDocument(id: doc.id)), force: true)
        #expect(h.player.queueCoordinator.queue.sourceListName == "Before")
        let dirtyBefore = h.player.queueCoordinator.queue.isDirty
        #expect(h.player.synthEntries.contains { $0.sourceNames.contains("Before") })

        #expect(h.player.queueCoordinator.renamePlaylist(id: doc.id, to: "After"))
        #expect(h.player.queueCoordinator.queue.sourceListID == doc.id)
        #expect(h.player.queueCoordinator.queue.sourceListName == "After")
        #expect(h.player.queueCoordinator.queue.isDirty == dirtyBefore)
        // Immediate (not debounced): no stale name in the catalog.
        #expect(h.player.synthEntries.contains { $0.sourceNames.contains("After") })
        #expect(!h.player.synthEntries.contains { $0.sourceNames.contains("Before") })
    }

    @Test @MainActor func playPlaylistWithNonEmptyQueueAsksThenReplacesAndPlays() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])  // queue 有內容（也會是 dirty）
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        p.queueCoordinator.playPlaylist(id: doc.id)
        #expect(p.queueCoordinator.pendingPlayDoc?.id == doc.id)  // 先詢問，尚未動佇列
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["old"])

        // 模擬 SwiftUI：按鈕觸發前先把 pending 清成 nil，清單由視窗傳入。
        let pending = try #require(p.queueCoordinator.pendingPlayDoc)
        p.queueCoordinator.pendingPlayDoc = nil
        await p.queueCoordinator.confirmPlayPlaylist(pending)
        #expect(p.queueCoordinator.pendingPlayDoc == nil)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.currentIndex == 0)
        #expect(p.queueCoordinator.queue.sourceListID == doc.id)
    }

    @Test @MainActor func playPlaylistDeclinedDoesNothing() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid")])

        p.queueCoordinator.playPlaylist(id: doc.id)
        p.queueCoordinator.pendingPlayDoc = nil  // 使用者按取消：不呼叫 confirm
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["old"])
    }

    @Test @MainActor func trackDoubleClickWithNonEmptyQueueAsksFirst() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        #expect(p.queueCoordinator.requestPlayPlaylistTrack(doc, at: 1))  // 需詢問，佇列不動
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["old"])
    }

    @Test @MainActor func trackAppendAddsToQueueEndWithoutReplacing() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        p.queueCoordinator.appendPlaylistTrackToQueue(doc.items[1])
        // 預設的佇列自動排序可能重排，所以不比順序；目前曲目仍是 old，沒被中斷。
        #expect(Set(p.queueCoordinator.queue.queue.map(\.title)) == ["old", "b"])
        #expect(p.queueCoordinator.queue.currentItem?.title == "old")
    }

    @Test @MainActor func trackReplaceAndPlayLoadsListAndSelectsTrack() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        await p.queueCoordinator.replaceQueueAndPlay(doc, at: 1)
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.currentIndex == 1)
        #expect(p.queueCoordinator.queue.sourceListID == doc.id)
    }

    @Test @MainActor func trackCancelLeavesQueueUntouched() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.appendToQueue(urls: [try h.song("old.mid")])
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid")])

        #expect(p.queueCoordinator.requestPlayPlaylistTrack(doc, at: 0))
        // 使用者按取消：視窗不呼叫任何動作。
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["old"])
    }

    @Test @MainActor func trackDoubleClickWithEmptyQueueReplacesDirectlyWithoutAsking() async throws
    {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        #expect(!p.queueCoordinator.requestPlayPlaylistTrack(doc, at: 1))
        for _ in 0..<100 where p.queueCoordinator.queue.queue.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
    }

    @Test @MainActor func playPlaylistWithEmptyQueueLoadsAndPlaysDirectly() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let doc = p.queueCoordinator.createPlaylist(named: "New", items: [try h.item("a.mid"), try h.item("b.mid")])

        p.queueCoordinator.playPlaylist(id: doc.id)
        #expect(p.queueCoordinator.pendingPlayDoc == nil)
        for _ in 0..<100 where p.queueCoordinator.queue.queue.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(p.queueCoordinator.queue.queue.map(\.title) == ["a", "b"])
        #expect(p.queueCoordinator.queue.currentIndex == 0)
    }

    @Test @MainActor func duplicateMakesIndependentCopy() throws {
        let h = try Harness()
        defer { h.tearDown() }
        var original = try h.item("a.mid")
        original.routing = .standard(.gs)
        let doc = h.player.queueCoordinator.createPlaylist(named: "Mix", items: [original])
        let copy = try #require(h.player.queueCoordinator.duplicatePlaylist(id: doc.id))
        #expect(copy.id != doc.id)
        #expect(copy.name == "Mix 複本")
        #expect(copy.items.count == 1)
        // Copy items are independent (fresh ids) but keep their routing.
        #expect(copy.items.first?.id != doc.items.first?.id)
        #expect(copy.items.first?.routing == .standard(.gs))
        h.store.removeItems(ids: Set(copy.items.map(\.id)), from: copy.id)
        #expect(h.store.loadDocument(id: doc.id)?.items.count == 1)
        #expect(h.store.loadDocument(id: doc.id)?.items.first?.routing == .standard(.gs))
        #expect(h.player.queueCoordinator.duplicatePlaylist(id: UUID()) == nil)
    }

    @Test @MainActor func deleteAndRestoreKeepsFiles() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let url = try h.song("keep.mid")
        let doc = h.player.queueCoordinator.createPlaylist(named: "Gone", items: [h.store.makeItem(for: url)])
        h.player.queueCoordinator.deletePlaylist(id: doc.id)
        #expect(h.store.loadDocument(id: doc.id) == nil)
        #expect(h.store.summaries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))
        h.player.queueCoordinator.restoreDeletedList()
        #expect(h.store.loadDocument(id: doc.id)?.name == "Gone")
        #expect(h.store.summaries.count == 1)
    }

    @Test @MainActor func deletingSourceListUnbindsQueueButKeepsSongs() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let doc = h.player.queueCoordinator.createPlaylist(
            named: "Src", items: [try h.item("a.mid"), try h.item("b.mid")])
        h.player.queueCoordinator.openList(try #require(h.store.loadDocument(id: doc.id)), force: true)
        h.player.queueCoordinator.deletePlaylist(id: doc.id)
        #expect(h.player.queueCoordinator.queue.sourceListID == nil)
        #expect(h.player.queueCoordinator.queue.sourceListName == nil)
        #expect(h.player.queueCoordinator.queue.queue.count == 2)
    }

    @Test @MainActor func appendItemsAllowsRepeatedFilesWithFreshIDs() throws {
        let h = try Harness()
        defer { h.tearDown() }
        var a = try h.item("a.mid")
        a.routing = .source("src-a")
        let b = try h.item("b.mid")
        let doc = h.store.createPlaylist(named: "L", items: [a])
        // Same file may be added repeatedly; every occurrence is an
        // independent copy (fresh id, routing preserved).
        let result = h.store.appendItems([a, b, b], to: doc.id)
        #expect(result.added == 3)
        #expect(result.skippedDuplicates == 0)
        let saved = try #require(h.store.loadDocument(id: doc.id))
        #expect(saved.items.map(\.title) == ["a", "a", "b", "b"])
        #expect(Set(saved.items.map(\.id)).count == 4)
        #expect(saved.items[0].id == a.id)  // seeded item keeps its id
        #expect(saved.items[1].id != a.id && saved.items[1].routing == .source("src-a"))
        #expect(saved.items[2].id != b.id && saved.items[3].id != b.id)
        #expect(saved.items[2].id != saved.items[3].id)
        let again = h.store.appendItems([a, b], to: doc.id)
        #expect(again.added == 2 && again.skippedDuplicates == 0)
        #expect(h.store.loadDocument(id: doc.id)?.items.count == 6)
        #expect(h.store.appendItems([a], to: UUID()) == (0, 0))
    }

    @Test @MainActor func addFilesToPlaylistExpandsFoldersAndAllowsRepeats() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let folder = h.root.appendingPathComponent("pack")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try minimalMIDI().write(to: folder.appendingPathComponent("x.mid"))
        try minimalMIDI().write(to: folder.appendingPathComponent("y.mid"))
        try Data("hi".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        let doc = h.player.queueCoordinator.createPlaylist(named: "Pack")
        h.player.queueCoordinator.addFilesToPlaylist([folder], listID: doc.id)
        #expect(h.store.loadDocument(id: doc.id)?.items.count == 2)
        // Re-adding the same file is allowed: a second, independent entry.
        h.player.queueCoordinator.addFilesToPlaylist([folder.appendingPathComponent("x.mid")], listID: doc.id)
        let saved = try #require(h.store.loadDocument(id: doc.id))
        #expect(saved.items.count == 3)
        #expect(Set(saved.items.map(\.id)).count == 3)
    }

    @Test @MainActor func removeAndMoveItems() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let items = [try h.item("a.mid"), try h.item("b.mid"), try h.item("c.mid")]
        let doc = h.store.createPlaylist(named: "L", items: items)
        h.player.queueCoordinator.movePlaylistItems(from: IndexSet(integer: 0), to: 3, in: doc.id)
        #expect(h.store.loadDocument(id: doc.id)?.items.map(\.title) == ["b", "c", "a"])
        let bID = try #require(h.store.loadDocument(id: doc.id)?.items.first?.id)
        h.player.queueCoordinator.removeItemsFromPlaylist(ids: [bID], listID: doc.id)
        #expect(h.store.loadDocument(id: doc.id)?.items.map(\.title) == ["c", "a"])
        // Files stay on disk.
        #expect(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("b.mid").path))
    }

    @Test @MainActor func saveQueueAsPlaylistCreatesNewList() throws {
        let h = try Harness()
        defer { h.tearDown() }
        h.player.queueCoordinator.appendToQueue(urls: [try h.song("a.mid"), try h.song("b.mid")])
        let doc = h.player.queueCoordinator.saveQueueAsPlaylist(named: " Tonight ")
        #expect(doc.name == "Tonight")
        #expect(doc.items.count == 2)
        #expect(h.store.loadDocument(id: doc.id)?.items.count == 2)
        #expect(h.player.queueCoordinator.queue.queue.count == 2)  // queue untouched
        #expect(h.player.synthEntries.contains { $0.sourceNames.contains("Tonight") })
    }

    @Test @MainActor func addingToSourceListKeepsQueueInStep() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let doc = h.player.queueCoordinator.createPlaylist(named: "Src", items: [try h.item("a.mid")])
        h.player.queueCoordinator.openList(try #require(h.store.loadDocument(id: doc.id)), force: true)
        h.player.queueCoordinator.addFilesToPlaylist([try h.song("b.mid")], listID: doc.id)
        #expect(h.store.loadDocument(id: doc.id)?.items.count == 2)
        #expect(h.player.queueCoordinator.queue.queue.count == 2)
    }
}
