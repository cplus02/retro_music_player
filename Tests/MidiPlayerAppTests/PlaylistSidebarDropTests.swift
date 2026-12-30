// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore 側欄拖放 applySidebarDrop 與損壞順序檔 gate
// (docs/PLAYLIST_FOLDERS_SPEC.md 第 4、6 節)。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistSidebarDropTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistSidebarDropTests {
    private func orderIDs(in dir: URL) throws -> [UUID] {
        let url = dir.appendingPathComponent("playlist-order.order")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([UUID].self, from: data)
    }

    @Test @MainActor func corruptOrderFileBlocksCreateFolderAndLeavesIndexAbsent() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        try Data("not-json".utf8).write(to: orderURL)

        #expect(store.createFolder(name: "ShouldNotWrite") == nil)
        #expect(!FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("playlist-folders.index").path))
        #expect(try Data(contentsOf: orderURL) == Data("not-json".utf8))
    }

    @Test @MainActor func playlistDropIntoLevelOnePersistsAndKeepsSecondAheadOfForeignID() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let second = store.createPlaylist(named: "Second")
        let target = store.createPlaylist(named: "Target")
        let foreignID = UUID()
        try JSONEncoder().encode([second.id, foreignID, target.id])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        #expect(store.applySidebarDrop(nodeID: target.id, to: folder.id, anchor: .end))

        #expect(store.summaries.first(where: { $0.id == target.id })?.parentFolderID == folder.id)
        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(
            reopened.summaries.first(where: { $0.id == target.id })?.parentFolderID == folder.id)
        let written = try orderIDs(in: dir)
        #expect(written == [folder.id, target.id, second.id, foreignID])
        let secondIndex = try #require(written.firstIndex(of: second.id))
        let foreignIndex = try #require(written.firstIndex(of: foreignID))
        #expect(secondIndex < foreignIndex)
    }

    @Test @MainActor func levelOneFolderWithChildDropIntoAnotherLevelOneReturnsFalse() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let source = try #require(store.createFolder(name: "Source"))
        _ = try #require(store.createFolder(name: "Child", parentID: source.id))
        let other = try #require(store.createFolder(name: "Other"))

        #expect(store.applySidebarDrop(nodeID: source.id, to: other.id, anchor: .end) == false)
        #expect(store.folders.first(where: { $0.id == source.id })?.parentFolderID == nil)

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.folders.first(where: { $0.id == source.id })?.parentFolderID == nil)
    }

    @Test @MainActor func playlistDropIntoMissingFolderReturnsFalse() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let target = store.createPlaylist(named: "Target")

        #expect(store.applySidebarDrop(nodeID: target.id, to: UUID(), anchor: .end) == false)
        #expect(try #require(store.loadDocument(id: target.id)).parentFolderID == nil)
    }

    @Test @MainActor func reorderWithoutOrderFileCreatesOrderFileAndPersists() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let firstID = UUID()
        let secondID = UUID()
        try JSONEncoder().encode(
            PlaylistDocument(
                id: firstID, name: "First", createdAt: base,
                modifiedAt: base.addingTimeInterval(60)))
            .write(to: dir.appendingPathComponent("\(firstID.uuidString).json"))
        try JSONEncoder().encode(
            PlaylistDocument(
                id: secondID, name: "Second", createdAt: base, modifiedAt: base))
            .write(to: dir.appendingPathComponent("\(secondID.uuidString).json"))

        let store = PlaylistStore(baseDirectory: dir)
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        #expect(!FileManager.default.fileExists(atPath: orderURL.path))
        #expect(store.sidebarNodes(in: nil).map(\.id) == [firstID, secondID])

        #expect(store.applySidebarDrop(nodeID: secondID, to: nil, anchor: .before(firstID)))

        #expect(FileManager.default.fileExists(atPath: orderURL.path))
        #expect(try orderIDs(in: dir) == [secondID, firstID])
        #expect(store.sidebarNodes(in: nil).map(\.id) == [secondID, firstID])

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.sidebarNodes(in: nil).map(\.id) == [secondID, firstID])
    }

    @Test @MainActor func dropBeforeUnrankedFolderPlacesPlaylistBeforeFolder() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "UnrankedFolder"))
        let first = store.createPlaylist(named: "First")
        let second = store.createPlaylist(named: "Second")
        let foreignID = UUID()
        try JSONEncoder().encode([first.id, second.id, foreignID])
            .write(to: dir.appendingPathComponent("playlist-order.order"))
        store.refreshLibrary()

        // 起始 P5 序列：unranked folder 在最前，其後為 ranked first、second。
        #expect(store.sidebarNodes(in: nil).map(\.id) == [folder.id, first.id, second.id])

        #expect(store.applySidebarDrop(nodeID: second.id, to: nil, anchor: .before(folder.id)))

        let written = try orderIDs(in: dir)
        #expect(written == [second.id, folder.id, first.id, foreignID])
        #expect(store.sidebarNodes(in: nil).map(\.id) == [second.id, folder.id, first.id])

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.sidebarNodes(in: nil).map(\.id) == [second.id, folder.id, first.id])
    }

    @Test @MainActor func movePlaylistOutOfFolderBackToRootAtBeforeAndEnd() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let rootA = store.createPlaylist(named: "RootA")
        let rootB = store.createPlaylist(named: "RootB")
        let inside = store.createPlaylist(named: "Inside")
        #expect(store.setPlaylistParent(id: inside.id, folderID: folder.id))
        let foreignID = UUID()
        try JSONEncoder().encode([folder.id, inside.id, rootA.id, rootB.id, foreignID])
            .write(to: dir.appendingPathComponent("playlist-order.order"))
        store.refreshLibrary()

        #expect(store.applySidebarDrop(nodeID: inside.id, to: nil, anchor: .before(rootB.id)))
        #expect(store.summaries.first(where: { $0.id == inside.id })?.parentFolderID == nil)
        #expect(try #require(store.loadDocument(id: inside.id)).parentFolderID == nil)
        #expect(try orderIDs(in: dir) == [folder.id, rootA.id, inside.id, rootB.id, foreignID])
        #expect(
            store.sidebarNodes(in: nil).map(\.id) == [folder.id, rootA.id, inside.id, rootB.id])

        // 放回資料夾再移回根層 .end。
        #expect(store.applySidebarDrop(nodeID: inside.id, to: folder.id, anchor: .end))
        #expect(store.applySidebarDrop(nodeID: inside.id, to: nil, anchor: .end))
        #expect(store.summaries.first(where: { $0.id == inside.id })?.parentFolderID == nil)
        #expect(try orderIDs(in: dir) == [folder.id, rootA.id, rootB.id, inside.id, foreignID])
        #expect(
            store.sidebarNodes(in: nil).map(\.id) == [folder.id, rootA.id, rootB.id, inside.id])
    }

    @Test @MainActor func selfAnchorReturnsFalseAndDoesNotWriteOrderFile() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlaylistStore(baseDirectory: dir)
        let list = store.createPlaylist(named: "Self")
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        #expect(!FileManager.default.fileExists(atPath: orderURL.path))

        #expect(store.applySidebarDrop(nodeID: list.id, to: nil, anchor: .before(list.id)) == false)
        #expect(!FileManager.default.fileExists(atPath: orderURL.path))
    }
}
