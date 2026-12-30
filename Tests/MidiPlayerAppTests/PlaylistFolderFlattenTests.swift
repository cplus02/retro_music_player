// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore 刪除資料夾並把內容上移一層：子清單與子資料夾改到被刪
// 資料夾的父層，清單檔內容只改 parentFolderID（modifiedAt 不變、不刪檔）。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent(
            "PlaylistFolderFlattenTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistFolderFlattenTests {
    private func orderIDs(in dir: URL) throws -> [UUID] {
        let url = dir.appendingPathComponent("playlist-order.order")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([UUID].self, from: data)
    }

    @Test @MainActor func deleteLevelOneLiftsListAndChildFolderToRoot() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let level1 = try #require(store.createFolder(name: "L1"))
        let level2 = try #require(store.createFolder(name: "L2", parentID: level1.id))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: level1.id))
        let beforeModifiedAt = try #require(store.loadDocument(id: list.id)).modifiedAt
        let listFileURL = dir.appendingPathComponent("\(list.id.uuidString).json")
        #expect(FileManager.default.fileExists(atPath: listFileURL.path))

        #expect(store.deleteFolderFlattening(id: level1.id))

        // 記憶體
        #expect(store.summaries.first(where: { $0.id == list.id })?.parentFolderID == nil)
        #expect(store.folders.first(where: { $0.id == level2.id })?.parentFolderID == nil)
        #expect(!store.folders.contains(where: { $0.id == level1.id }))
        // 清單檔還在，只改了 parentFolderID
        #expect(FileManager.default.fileExists(atPath: listFileURL.path))
        let document = try #require(store.loadDocument(id: list.id))
        #expect(document.parentFolderID == nil)
        #expect(
            document.modifiedAt.timeIntervalSince1970
                == beforeModifiedAt.timeIntervalSince1970)
        // 重新讀取後 index 與清單歸屬一致
        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(!reopened.folders.contains(where: { $0.id == level1.id }))
        #expect(reopened.folders.first(where: { $0.id == level2.id })?.parentFolderID == nil)
        #expect(reopened.summaries.first(where: { $0.id == list.id })?.parentFolderID == nil)
    }

    @Test @MainActor func deleteLevelTwoLiftsListToLevelOne() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let level1 = try #require(store.createFolder(name: "L1"))
        let level2 = try #require(store.createFolder(name: "L2", parentID: level1.id))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: level2.id))

        #expect(store.deleteFolderFlattening(id: level2.id))

        #expect(store.summaries.first(where: { $0.id == list.id })?.parentFolderID == level1.id)
        #expect(store.folders.contains(where: { $0.id == level1.id }))
        #expect(!store.folders.contains(where: { $0.id == level2.id }))
        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(reopened.folders.contains(where: { $0.id == level1.id }))
        #expect(reopened.summaries.first(where: { $0.id == list.id })?.parentFolderID == level1.id)
        #expect(try #require(reopened.loadDocument(id: list.id)).parentFolderID == level1.id)
    }

    @Test @MainActor func corruptFoldersIndexReturnsFalseAndWritesNothing() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))

        let indexURL = dir.appendingPathComponent("playlist-folders.index")
        try Data("not-json".utf8).write(to: indexURL)
        store.refreshLibrary()
        #expect(store.foldersIndexState == .corrupt)

        #expect(store.deleteFolderFlattening(id: folder.id) == false)
        #expect(try String(contentsOf: indexURL, encoding: .utf8) == "not-json")
        #expect(try #require(store.loadDocument(id: list.id)).parentFolderID == folder.id)
    }

    @Test @MainActor func nonexistentFolderReturnsFalse() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        _ = try #require(store.createFolder(name: "L1"))

        #expect(store.deleteFolderFlattening(id: UUID()) == false)
    }

    @Test @MainActor func flattenRewritesExistingOrderFileDroppingFolderAndChildLists() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let other = store.createPlaylist(named: "Other")
        let target = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: target.id, folderID: folder.id))
        let foreignID = UUID()
        try JSONEncoder().encode([target.id, other.id, folder.id, foreignID])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        #expect(store.deleteFolderFlattening(id: folder.id))

        #expect(try orderIDs(in: dir) == [other.id, foreignID])
        #expect(store.summaries.first(where: { $0.id == target.id })?.parentFolderID == nil)
    }

    @Test @MainActor func flattenWithoutExistingOrderFileDoesNotCreateOne() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        #expect(!FileManager.default.fileExists(atPath: orderURL.path))

        #expect(store.deleteFolderFlattening(id: folder.id))

        #expect(!FileManager.default.fileExists(atPath: orderURL.path))
        #expect(store.summaries.first(where: { $0.id == list.id })?.parentFolderID == nil)
    }

    @Test @MainActor func corruptOrderFileBlocksFlatteningFolder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))
        let listFileURL = dir.appendingPathComponent("\(list.id.uuidString).json")
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        try Data("not-json".utf8).write(to: orderURL)

        #expect(store.deleteFolderFlattening(id: folder.id) == false)

        #expect(store.folders.contains(where: { $0.id == folder.id }))
        #expect(FileManager.default.fileExists(atPath: listFileURL.path))
        #expect(try #require(store.loadDocument(id: list.id)).parentFolderID == folder.id)
        #expect(try Data(contentsOf: orderURL) == Data("not-json".utf8))
    }

    @Test @MainActor func deleteRemovingListsMovesJSONToTrashAndDropsFolder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let child = try #require(store.createFolder(name: "L2", parentID: folder.id))
        let musicURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("deleteRemovingLists-\(UUID().uuidString).mid")
        try Data("fake-midi".utf8).write(to: musicURL)
        defer { try? FileManager.default.removeItem(at: musicURL) }
        let list = store.createPlaylist(
            named: "Target", items: [store.makeItem(for: musicURL)])
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))
        let childList = store.createPlaylist(named: "ChildTarget")
        #expect(store.setPlaylistParent(id: childList.id, folderID: child.id))
        let other = store.createPlaylist(named: "Other")
        let listFileURL = dir.appendingPathComponent("\(list.id.uuidString).json")
        let beforeData = try Data(contentsOf: listFileURL)
        let beforeDoc = try #require(store.loadDocument(id: list.id))
        let foreignID = UUID()
        try JSONEncoder().encode([list.id, other.id, childList.id, folder.id, child.id, foreignID])
            .write(to: dir.appendingPathComponent("playlist-order.order"))

        #expect(store.deleteFolderRemovingLists(id: folder.id))

        // 資料夾紀錄（被刪資料夾與直接子資料夾）都移除
        #expect(!store.folders.contains(where: { $0.id == folder.id }))
        #expect(!store.folders.contains(where: { $0.id == child.id }))
        // 記憶體 summaries 丟棄被搬走的清單，Other 保留
        #expect(!store.summaries.contains(where: { $0.id == list.id }))
        #expect(!store.summaries.contains(where: { $0.id == childList.id }))
        #expect(store.summaries.contains(where: { $0.id == other.id }))
        // 清單 JSON 不在 Playlists 目錄，改在 .trash- 子目錄
        #expect(!FileManager.default.fileExists(atPath: listFileURL.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let trashName = try #require(entries.first(where: { $0.hasPrefix(".trash-") }))
        #expect(entries.filter { $0.hasPrefix(".trash-") }.count == 1)
        let trashURL = dir.appendingPathComponent(trashName, isDirectory: true)
        let trashedURL = trashURL.appendingPathComponent("\(list.id.uuidString).json")
        #expect(FileManager.default.fileExists(atPath: trashedURL.path))
        #expect(FileManager.default.fileExists(
            atPath: trashURL.appendingPathComponent("\(childList.id.uuidString).json").path))
        // 檔案位元組未變：裡面的音樂路徑字串原封不動，音樂檔本身也還在
        #expect(try Data(contentsOf: trashedURL) == beforeData)
        let trashedDoc = try JSONDecoder().decode(
            PlaylistDocument.self, from: Data(contentsOf: trashedURL))
        #expect(trashedDoc.items.map(\.fallbackPath) == beforeDoc.items.map(\.fallbackPath))
        #expect(trashedDoc.items.first?.fallbackPath == musicURL.path)
        #expect(FileManager.default.fileExists(atPath: musicURL.path))
        // 順序檔移除被刪的 playlist / folder ids
        #expect(try orderIDs(in: dir) == [other.id, foreignID])
        // 重新讀取：index 不再有該資料夾，掃描看不到 .trash- 內的清單
        let reopened = PlaylistStore(baseDirectory: dir)
        #expect(!reopened.folders.contains(where: { $0.id == folder.id }))
        #expect(!reopened.summaries.contains(where: { $0.id == list.id }))
        #expect(reopened.summaries.contains(where: { $0.id == other.id }))
    }

    @Test @MainActor func deleteRemovingListsRefusesCorruptIndexAndMissingFolder() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))

        #expect(store.deleteFolderRemovingLists(id: UUID()) == false)

        let indexURL = dir.appendingPathComponent("playlist-folders.index")
        try Data("not-json".utf8).write(to: indexURL)
        store.refreshLibrary()
        #expect(store.foldersIndexState == .corrupt)

        #expect(store.deleteFolderRemovingLists(id: folder.id) == false)
        #expect(try String(contentsOf: indexURL, encoding: .utf8) == "not-json")
        #expect(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("\(list.id.uuidString).json").path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!entries.contains(where: { $0.hasPrefix(".trash-") }))
    }

    @Test @MainActor func corruptOrderFileBlocksDeleteRemovingLists() throws {
        let dir = tempDir()
        let store = PlaylistStore(baseDirectory: dir)
        let folder = try #require(store.createFolder(name: "L1"))
        let list = store.createPlaylist(named: "Target")
        #expect(store.setPlaylistParent(id: list.id, folderID: folder.id))
        let listFileURL = dir.appendingPathComponent("\(list.id.uuidString).json")
        let orderURL = dir.appendingPathComponent("playlist-order.order")
        try Data("not-json".utf8).write(to: orderURL)

        #expect(store.deleteFolderRemovingLists(id: folder.id) == false)

        #expect(store.folders.contains(where: { $0.id == folder.id }))
        #expect(store.summaries.contains(where: { $0.id == list.id }))
        #expect(FileManager.default.fileExists(atPath: listFileURL.path))
        #expect(try Data(contentsOf: orderURL) == Data("not-json".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!entries.contains(where: { $0.hasPrefix(".trash-") }))
    }
}
