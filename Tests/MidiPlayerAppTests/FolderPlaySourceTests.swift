// SPDX-License-Identifier: GPL-3.0-or-later
// Folder as queue source: copy-load, session persistence, snapshot/restore.

import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite struct FolderPlaySourceTests {
    private func makeItem(_ title: String) -> PlaylistItem {
        PlaylistItem(title: title, bookmark: Data(), fallbackPath: "/tmp/\(title).mid")
    }

    @Test @MainActor func loadFolderCopySetsFolderSource() {
        let c = PlaybackQueueCoordinator()
        let folderID = UUID()
        var a = makeItem("a")
        a.routing = .source("src-a")
        let items = [a, makeItem("b")]

        c.loadFolderCopy(items: items, sourceFolderID: folderID, sourceName: "資料夾")

        #expect(c.sourceFolderID == folderID)
        #expect(c.sourceListID == nil)
        #expect(c.sourceListName == "資料夾")
        // Queue copies are independent of the source items (fresh ids),
        // with routing and selection position preserved.
        #expect(c.queue.count == items.count)
        #expect(Set(c.queue.map(\.id)).isDisjoint(with: Set(items.map(\.id))))
        #expect(c.queue.first?.routing == .source("src-a"))
        #expect(c.currentIndex == 0)
        #expect(!c.isDirty)
    }

    @Test @MainActor func forceLoadClearsFolderSource() {
        let c = PlaybackQueueCoordinator()
        let folderID = UUID()
        c.loadFolderCopy(items: [makeItem("a")], sourceFolderID: folderID, sourceName: "資料夾")

        let doc = PlaylistDocument(name: "清單", items: [makeItem("x")])
        c.forceLoad(doc)

        #expect(c.sourceFolderID == nil)
        #expect(c.sourceListID == doc.id)
        #expect(c.sourceListName == "清單")
    }

    @Test @MainActor func sessionRoundTripAndMissingKey() throws {
        let folderID = UUID()
        let session = QueueSession(
            items: [makeItem("a")], currentIndex: 0, sourceFolderID: folderID)
        #expect(session.schemaVersion == 1)

        let data = try JSONEncoder().encode(session)
        let back = try JSONDecoder().decode(QueueSession.self, from: data)
        #expect(back.sourceFolderID == folderID)
        #expect(back.sourceListID == nil)
        #expect(back.schemaVersion == 1)

        // Encoding a nil sourceFolderID omits the key.
        let noFolderData = try JSONEncoder().encode(QueueSession(items: [makeItem("a")]))
        let noFolderJSON = try #require(String(data: noFolderData, encoding: .utf8))
        #expect(!noFolderJSON.contains("sourceFolderID"))

        // An old session file without the key decodes (and restores) as nil.
        let payload: [String: Any] = [
            "schemaVersion": 1, "items": [], "shuffleEnabled": false, "repeatMode": "off",
        ]
        let oldData = try JSONSerialization.data(withJSONObject: payload)
        let oldSession = try JSONDecoder().decode(QueueSession.self, from: oldData)
        #expect(oldSession.sourceFolderID == nil)

        let restored = PlaybackQueueCoordinator()
        restored.restore(session: oldSession)
        #expect(restored.sourceFolderID == nil)
    }

    @Test @MainActor func folderPlaybackItemsSumsTwoPlaylistsIntoFolderCopy() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FolderPlaySourceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "資料夾"))
        let aItems = [makeItem("a"), makeItem("b")]
        let bItems = [makeItem("c")]
        let a = store.createPlaylist(named: "A", items: aItems)
        let b = store.createPlaylist(named: "B", items: bItems)
        #expect(store.setPlaylistParent(id: a.id, folderID: folder.id))
        #expect(store.setPlaylistParent(id: b.id, folderID: folder.id))

        let items = store.folderPlaybackItems(folderID: folder.id)
        #expect(items.count == aItems.count + bItems.count)
        #expect(Set(items.map(\.id)) == Set((aItems + bItems).map(\.id)))

        let c = PlaybackQueueCoordinator()
        c.loadFolderCopy(items: items, sourceFolderID: folder.id, sourceName: folder.name)
        #expect(c.queue.count == aItems.count + bItems.count)
        #expect(c.sourceFolderID == folder.id)
        #expect(c.sourceListID == nil)
        #expect(c.sourceListName == folder.name)
        // Loading into the queue copies independently of the list items
        // (folderPlaybackItems above still reports the list items' ids).
        #expect(Set(c.queue.map(\.id)).isDisjoint(with: Set(items.map(\.id))))
    }

    @Test @MainActor func snapshotRestoreKeepsFolderSource() {
        let c = PlaybackQueueCoordinator()
        let folderID = UUID()
        c.loadFolderCopy(items: [makeItem("a"), makeItem("b")], sourceFolderID: folderID, sourceName: "資料夾")

        let session = c.snapshot()
        #expect(session.sourceFolderID == folderID)
        #expect(session.sourceListID == nil)

        let restored = PlaybackQueueCoordinator()
        restored.restore(session: session, sourceListName: "資料夾")
        #expect(restored.sourceFolderID == folderID)
        #expect(restored.sourceListID == nil)
        #expect(restored.queue.count == 2)
    }
}
