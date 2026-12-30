// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore.sidebarNodes(in:)：未入列者依 modifiedAt 新到舊排最前，
// 已入列者依順序檔相對順序排在後面；不可讀清單不列入。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent(
            "PlaylistSidebarNodesTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistSidebarNodesTests {
    private func seedFolder(in dir: URL, id: UUID, modifiedAt: Date) throws {
        let folder = PlaylistFolder(
            id: id, name: "Folder", parentFolderID: nil,
            createdAt: modifiedAt, modifiedAt: modifiedAt)
        try PlaylistFoldersCodec.encode([folder])
            .write(to: dir.appendingPathComponent("playlist-folders.index"))
    }

    private func seedPlaylist(in dir: URL, id: UUID, name: String, modifiedAt: Date) throws {
        let document = PlaylistDocument(
            id: id, name: name, createdAt: modifiedAt, modifiedAt: modifiedAt)
        try JSONEncoder().encode(document)
            .write(to: dir.appendingPathComponent("\(id.uuidString).json"))
    }

    private func seedOrder(in dir: URL, ids: [UUID]) throws {
        try JSONEncoder().encode(ids)
            .write(to: dir.appendingPathComponent("playlist-order.order"))
    }

    @Test @MainActor func rankedPlaylistComesBeforeFolderAtRoot() throws {
        let dir = tempDir()
        let folderID = UUID()
        let listID = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try seedFolder(in: dir, id: folderID, modifiedAt: base)
        try seedPlaylist(in: dir, id: listID, name: "List", modifiedAt: base)
        try seedOrder(in: dir, ids: [listID, folderID])

        let store = PlaylistStore(baseDirectory: dir)

        #expect(store.sidebarNodes(in: nil).map(\.id) == [listID, folderID])
    }

    @Test @MainActor func unrankedNewerPlaylistComesBeforeRankedNodes() throws {
        let dir = tempDir()
        let folderID = UUID()
        let rankedListID = UUID()
        let unrankedListID = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try seedFolder(in: dir, id: folderID, modifiedAt: base)
        try seedPlaylist(in: dir, id: rankedListID, name: "Ranked", modifiedAt: base)
        try seedPlaylist(
            in: dir, id: unrankedListID, name: "Unranked",
            modifiedAt: base.addingTimeInterval(60))
        try seedOrder(in: dir, ids: [rankedListID, folderID])

        let store = PlaylistStore(baseDirectory: dir)

        #expect(
            store.sidebarNodes(in: nil).map(\.id)
                == [unrankedListID, rankedListID, folderID])
    }

    @Test @MainActor func sidebarNodesReadsCachedOrderWithoutTouchingDisk() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folderID = UUID()
        let listID = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try seedFolder(in: dir, id: folderID, modifiedAt: base)
        try seedPlaylist(in: dir, id: listID, name: "List", modifiedAt: base)
        try seedOrder(in: dir, ids: [listID, folderID])

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.sidebarNodes(in: nil).map(\.id) == [listID, folderID])

        let orderURL = dir.appendingPathComponent("playlist-order.order")

        // 改寫磁碟順序檔後，sidebarNodes(in:) 仍只讀記憶體 cachedOrder。
        try seedOrder(in: dir, ids: [folderID, listID])
        #expect(store.sidebarNodes(in: nil).map(\.id) == [listID, folderID])

        // 刪除磁碟順序檔後，sidebarNodes(in:) 仍回 cachedOrder。
        try FileManager.default.removeItem(at: orderURL)
        #expect(store.sidebarNodes(in: nil).map(\.id) == [listID, folderID])

        // 寫入損壞順序檔後，sidebarNodes(in:) 仍回 cachedOrder，但寫入操作會被擋下。
        try Data("not-json".utf8).write(to: orderURL)
        #expect(store.sidebarNodes(in: nil).map(\.id) == [listID, folderID])
        #expect(store.createFolder(name: "Blocked") == nil)
        #expect(store.applySidebarDrop(nodeID: listID, to: nil, anchor: .end) == false)
        #expect(try Data(contentsOf: orderURL) == Data("not-json".utf8))
    }

    @Test @MainActor func danglingParentFolderIDAppearsAtRoot() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let validFolderID = UUID()
        let missingFolderID = UUID()
        let rootListID = UUID()
        let danglingListID = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try seedFolder(in: dir, id: validFolderID, modifiedAt: base)
        try seedPlaylist(
            in: dir, id: rootListID, name: "Root", modifiedAt: base.addingTimeInterval(30))
        let danglingDoc = PlaylistDocument(
            id: danglingListID, name: "Dangling", createdAt: base,
            modifiedAt: base.addingTimeInterval(60), parentFolderID: missingFolderID)
        try JSONEncoder().encode(danglingDoc)
            .write(to: dir.appendingPathComponent("\(danglingListID.uuidString).json"))

        let store = PlaylistStore(baseDirectory: dir)

        #expect(
            store.sidebarNodes(in: nil).map(\.id)
                == [danglingListID, rootListID, validFolderID])
        #expect(store.sidebarNodes(in: missingFolderID).isEmpty)
        #expect(
            store.summaries.first(where: { $0.id == danglingListID })?.parentFolderID
                == missingFolderID)
    }

    @Test @MainActor func corruptFoldersIndexShowsAllPlaylistsAtRootByModifiedAt() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folderID = UUID()
        let olderID = UUID()
        let newerID = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let olderDoc = PlaylistDocument(
            id: olderID, name: "Older", createdAt: base,
            modifiedAt: base, parentFolderID: folderID)
        let newerDoc = PlaylistDocument(
            id: newerID, name: "Newer", createdAt: base,
            modifiedAt: base.addingTimeInterval(120), parentFolderID: folderID)
        try JSONEncoder().encode(olderDoc)
            .write(to: dir.appendingPathComponent("\(olderID.uuidString).json"))
        try JSONEncoder().encode(newerDoc)
            .write(to: dir.appendingPathComponent("\(newerID.uuidString).json"))
        // 即使順序檔排了 older 在前，index 損壞時依規格 P5 不套用順序檔。
        try seedOrder(in: dir, ids: [olderID, newerID])
        try Data("not-json".utf8)
            .write(to: dir.appendingPathComponent("playlist-folders.index"))

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.foldersIndexState == .corrupt)
        #expect(store.sidebarNodes(in: nil).map(\.id) == [newerID, olderID])
        #expect(store.sidebarNodes(in: folderID).isEmpty)
    }
}
