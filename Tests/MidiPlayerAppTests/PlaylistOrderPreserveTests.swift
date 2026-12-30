// SPDX-License-Identifier: GPL-3.0-or-later
// Order-file preservation: moving root playlists must not drop
// non-playlist ids (e.g. folder ids) already present in
// playlist-order.order.

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistOrderPreserveTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistOrderPreserveTests {
    private func orderIDs(in dir: URL) throws -> [UUID] {
        let url = dir.appendingPathComponent("playlist-order.order")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([UUID].self, from: data)
    }

    @Test @MainActor func movePreservesForeignFolderID() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = store.createPlaylist(named: "A")
        let b = store.createPlaylist(named: "B")
        let before = store.summaries.map(\.id)
        #expect(Set(before) == [a.id, b.id])

        // Folder id (not any playlist id) pinned at the head of the order file.
        let folderID = UUID()
        let seeded = try JSONEncoder().encode([folderID, a.id, b.id])
        try seeded.write(to: dir.appendingPathComponent("playlist-order.order"))

        store.moveSummaries(from: IndexSet(integer: 0), to: 2)

        let written = try orderIDs(in: dir)
        #expect(written.contains(folderID))
        #expect(written == [folderID] + Array(before.reversed()))
        #expect(store.summaries.map(\.id) == Array(before.reversed()))
    }

    @Test @MainActor func moveSummariesDoesNotWriteChildPlaylistIDIntoRootSlots() throws {
        let dir = tempDir()
        // No folder record is written to the store: folderID exists only as
        // an order-file entry and as the child playlist's parentFolderID.
        let folderID = UUID()
        let childID = UUID()
        let rootAID = UUID()
        let rootBID = UUID()
        try JSONEncoder().encode(PlaylistDocument(id: rootAID, name: "Root A"))
            .write(to: dir.appendingPathComponent("\(rootAID.uuidString).json"))
        try JSONEncoder().encode(PlaylistDocument(id: rootBID, name: "Root B"))
            .write(to: dir.appendingPathComponent("\(rootBID.uuidString).json"))
        try JSONEncoder()
            .encode(PlaylistDocument(id: childID, name: "Child", parentFolderID: folderID))
            .write(to: dir.appendingPathComponent("\(childID.uuidString).json"))
        try JSONEncoder().encode([folderID, childID, rootAID, rootBID])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.summaries.map(\.id) == [childID, rootAID, rootBID])
        #expect(store.summaries.first(where: { $0.id == childID })?.parentFolderID == folderID)
        #expect(store.summaries.first(where: { $0.id == rootAID })?.parentFolderID == nil)
        #expect(store.summaries.first(where: { $0.id == rootBID })?.parentFolderID == nil)

        // Swap the root playlists' relative order on screen (child stays put
        // in the moved summaries array).
        let rootADisplayIndex = try #require(
            store.summaries.firstIndex(where: { $0.id == rootAID }))
        store.moveSummaries(
            from: IndexSet(integer: rootADisplayIndex), to: store.summaries.count)
        #expect(store.summaries.map(\.id) == [childID, rootBID, rootAID])

        let written = try orderIDs(in: dir)
        #expect(written == [folderID, childID, rootBID, rootAID])
        #expect(written.filter { $0 == childID }.count == 1)
        #expect(written.firstIndex(of: childID) == 1)
        #expect(written.contains(folderID))
        #expect(!written.dropFirst(2).contains(childID))
    }

    @Test @MainActor func moveWithoutOrderFileWritesNewOrder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = store.createPlaylist(named: "A")
        let b = store.createPlaylist(named: "B")
        let before = store.summaries.map(\.id)
        #expect(Set(before) == [a.id, b.id])
        #expect(
            !FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("playlist-order.order").path))

        store.moveSummaries(from: IndexSet(integer: 0), to: 2)

        let written = try orderIDs(in: dir)
        #expect(store.summaries.map(\.id) == Array(before.reversed()))
        #expect(written == Array(before.reversed()))
    }

    @Test @MainActor func moveSummariesPreservesCorruptOrderFile() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let a = store.createPlaylist(named: "A")
        let b = store.createPlaylist(named: "B")
        let before = store.summaries.map(\.id)
        #expect(Set(before) == [a.id, b.id])
        #expect(before.allSatisfy { id in
            store.summaries.first(where: { $0.id == id })?.parentFolderID == nil
        })

        let orderURL = dir.appendingPathComponent("playlist-order.order")
        try Data("not-json".utf8).write(to: orderURL)

        store.moveSummaries(from: IndexSet(integer: 0), to: 2)

        // 畫面移動仍生效，但損壞的順序檔原封不動。
        #expect(store.summaries.map(\.id) == Array(before.reversed()))
        #expect(try Data(contentsOf: orderURL) == Data("not-json".utf8))
    }
}
