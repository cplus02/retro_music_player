// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore 把清單移進資料夾／移回根層：只改 parentFolderID 與順序檔
// 槽位，modifiedAt 不變（docs/PLAYLIST_FOLDERS_SPEC.md）。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistSetParentTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistSetParentTests {
    private func orderIDs(in dir: URL) throws -> [UUID] {
        let url = dir.appendingPathComponent("playlist-order.order")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([UUID].self, from: data)
    }

    @Test @MainActor func moveIntoLevelOnePersistsAndPreservesModifiedAt() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        let beforeModifiedAt = try #require(store.loadDocument(id: list.id)).modifiedAt

        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))

        let reopened = PlaylistStore(baseDirectory: dir)
        let summary = try #require(reopened.summaries.first(where: { $0.id == list.id }))
        #expect(summary.parentFolderID == folder.id)
        #expect(
            summary.modifiedAt.timeIntervalSince1970
                == beforeModifiedAt.timeIntervalSince1970)
        let document = try #require(reopened.loadDocument(id: list.id))
        #expect(document.parentFolderID == folder.id)
        #expect(
            document.modifiedAt.timeIntervalSince1970
                == beforeModifiedAt.timeIntervalSince1970)
    }

    @Test @MainActor func moveAppendsToOrderFilePreservingOtherIDsRelativeOrder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let other = store.createPlaylist(named: "Other")
        let target = store.createPlaylist(named: "Target")
        try JSONEncoder().encode([other.id, folder.id])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        #expect(store.setPlaylistParent(id: target.id, folderID: folder.id))

        let written = try orderIDs(in: dir)
        #expect(written == [other.id, folder.id, target.id])
        #expect(written.filter { $0 == target.id }.count == 1)
    }

    @Test @MainActor func nonexistentFolderReturnsFalseAndLeavesDocumentAtRoot() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let list = store.createPlaylist(named: "Target")

        #expect(store.setPlaylistParent(id: list.id, folderID: UUID()) == false)

        let document = try #require(store.loadDocument(id: list.id))
        #expect(document.parentFolderID == nil)
    }

    @Test @MainActor func corruptFoldersIndexReturnsFalse() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")

        try Data("not-json".utf8)
            .write(to: dir.appendingPathComponent("playlist-folders.index"))
        store.refreshLibrary()
        #expect(store.foldersIndexState == .corrupt)

        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id) == false)
        #expect(try #require(store.loadDocument(id: list.id)).parentFolderID == nil)
    }

    @Test @MainActor func moveIntoLevelTwoFolderSucceeds() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let level1 = try #require(store.createFolder(name: "L1"))
        let level2 = try #require(store.createFolder(name: "L2", parentID: level1.id))
        let list = store.createPlaylist(named: "Target")

        #expect(store.setPlaylistParent(id: list.id, folderID: level2.id))
        #expect(
            store.summaries.first(where: { $0.id == list.id })?.parentFolderID == level2.id)
    }

    @Test @MainActor func moveBackToRootPersistsNilParentAndPreservesModifiedAt() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        let beforeModifiedAt = try #require(store.loadDocument(id: list.id)).modifiedAt

        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))
        #expect(store.setPlaylistParent(id: list.id, folderID: nil))

        let reopened = PlaylistStore(baseDirectory: dir)
        let summary = try #require(reopened.summaries.first(where: { $0.id == list.id }))
        #expect(summary.parentFolderID == nil)
        #expect(
            summary.modifiedAt.timeIntervalSince1970
                == beforeModifiedAt.timeIntervalSince1970)
        let document = try #require(reopened.loadDocument(id: list.id))
        #expect(document.parentFolderID == nil)
        #expect(
            document.modifiedAt.timeIntervalSince1970
                == beforeModifiedAt.timeIntervalSince1970)
    }

    @Test @MainActor func nonexistentPlaylistReturnsFalse() {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        _ = store.createPlaylist(named: "Target")

        #expect(store.setPlaylistParent(id: UUID(), folderID: nil) == false)
    }

    @Test @MainActor func moveWithoutExistingOrderFileDoesNotCreateOrderFile() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        #expect(!FileManager.default.fileExists(atPath: orderURL.path))

        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))

        #expect(!FileManager.default.fileExists(atPath: orderURL.path))
        #expect(store.summaries.first(where: { $0.id == list.id })?.parentFolderID == folder.id)
        #expect(try #require(store.loadDocument(id: list.id)).parentFolderID == folder.id)
    }

    @Test @MainActor func moveWithExistingOrderFilePlacesMovedIDBeforeReservedIDs() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let other = store.createPlaylist(named: "Other")
        let target = store.createPlaylist(named: "Target")
        // foreignID 不在 summaries 也不在 folders，視為保留區。
        let foreignID1 = UUID()
        let foreignID2 = UUID()
        try JSONEncoder().encode([other.id, foreignID1, target.id, folder.id, foreignID2])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        #expect(store.setPlaylistParent(id: target.id, folderID: folder.id))

        #expect(try orderIDs(in: dir) == [other.id, folder.id, target.id, foreignID1, foreignID2])
    }
}
