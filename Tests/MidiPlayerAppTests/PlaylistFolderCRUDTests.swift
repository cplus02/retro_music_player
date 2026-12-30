// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore 資料夾建立／改名／刪除空資料夾（docs/PLAYLIST_FOLDERS_SPEC.md）。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistFolderCRUDTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func indexFolderCount(in dir: URL) throws -> Int {
    let data = try Data(contentsOf: dir.appendingPathComponent("playlist-folders.index"))
    switch PlaylistFoldersCodec.decode(data) {
    case .ok(let decoded, _):
        return decoded.count
    case .corrupt:
        return -1
    }
}

@Suite struct PlaylistFolderCRUDTests {
    @Test @MainActor func createRootFolderPersistsAndReopensAsOK() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.foldersIndexState == .missing)

        let created = try #require(store.createFolder(name: "RootFolder"))
        #expect(created.name == "RootFolder")
        #expect(created.parentFolderID == nil)
        #expect(created.schemaVersion == 1)
        #expect(store.foldersIndexState == .ok)

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.foldersIndexState == .ok)
        #expect(reopened.folders.first(where: { $0.id == created.id })?.name == "RootFolder")
    }

    @Test @MainActor func createUnderLevelOneSucceedsButUnderLevelTwoFailsAndIndexUnchanged() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let level1 = try #require(store.createFolder(name: "L1"))
        let level2 = try #require(store.createFolder(name: "L2", parentID: level1.id))
        #expect(level2.parentFolderID == level1.id)
        #expect(try indexFolderCount(in: dir) == 2)

        #expect(store.createFolder(name: "L3", parentID: level2.id) == nil)
        #expect(try indexFolderCount(in: dir) == 2)
        #expect(store.folders.count == 2)
    }

    @Test @MainActor func renameFolderPersistsAfterReopen() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "Before"))

        #expect(store.renameFolder(id: folder.id, to: "After"))
        #expect(store.folders.first(where: { $0.id == folder.id })?.name == "After")

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.folders.first(where: { $0.id == folder.id })?.name == "After")
    }

    @Test @MainActor func deleteEmptyFolderSucceedsAndNonEmptyFolderRefusesDelete() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let parent = try #require(store.createFolder(name: "Parent"))
        let child = try #require(store.createFolder(name: "Child", parentID: parent.id))

        #expect(store.deleteEmptyFolder(id: parent.id) == false)
        #expect(store.folders.contains(where: { $0.id == child.id }))
        #expect(store.folders.contains(where: { $0.id == parent.id }))

        #expect(store.deleteEmptyFolder(id: child.id))
        #expect(!store.folders.contains(where: { $0.id == child.id }))

        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(!reopened.folders.contains(where: { $0.id == child.id }))
        #expect(reopened.folders.contains(where: { $0.id == parent.id }))
    }

    @Test @MainActor func deleteEmptyFolderRefusesWhenSummaryInside() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "WithList"))

        let listID = UUID()
        let json = """
        {
          "schemaVersion": 1,
          "id": "\(listID.uuidString)",
          "name": "FolderList",
          "createdAt": "2024-01-01T00:00:00Z",
          "modifiedAt": "2024-01-02T00:00:00Z",
          "items": [],
          "parentFolderID": "\(folder.id.uuidString)"
        }
        """
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(listID.uuidString).json"))
        store.refreshLibrary()
        #expect(store.summaries.first(where: { $0.id == listID })?.parentFolderID == folder.id)

        #expect(store.deleteEmptyFolder(id: folder.id) == false)
        #expect(store.folders.contains(where: { $0.id == folder.id }))
    }

    @Test @MainActor func createFolderFailsWhenIndexCorruptAndLeavesFileUntouched() throws {
        let dir = tempDir()
        let indexURL = dir.appendingPathComponent("playlist-folders.index")
        let store = PlaylistStore(baseDirectory: dir)

        try Data("not-json".utf8).write(to: indexURL)
        store.refreshLibrary()
        #expect(store.foldersIndexState == .corrupt)

        #expect(store.createFolder(name: "ShouldNotWrite") == nil)
        #expect(try String(contentsOf: indexURL, encoding: .utf8) == "not-json")
    }
}
