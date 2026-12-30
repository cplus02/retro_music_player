// SPDX-License-Identifier: GPL-3.0-or-later
// PlaylistStore 資料夾索引載入與 summary 的 parentFolderID（規格 docs/PLAYLIST_FOLDERS_SPEC.md）。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PlaylistStoreFolderIndexTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct PlaylistStoreFolderIndexTests {
    @Test @MainActor func missingIndexIsMissingWithNoFolders() {
        let dir = tempDir()
        let health = PersistenceHealth()
        let store = PlaylistStore(baseDirectory: dir, health: health)
        #expect(store.foldersIndexState == .missing)
        #expect(store.folders.isEmpty)
        #expect(health.failureCount == 0)
    }

    @Test @MainActor func validIndexLoadsFolders() throws {
        let dir = tempDir()
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        let rootID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let childID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let folders = [
            PlaylistFolder(
                id: rootID, name: "Root", parentFolderID: nil,
                createdAt: fixed, modifiedAt: fixed),
            PlaylistFolder(
                id: childID, name: "Child", parentFolderID: rootID,
                createdAt: fixed, modifiedAt: fixed),
        ]
        let data = try PlaylistFoldersCodec.encode(folders)
        try data.write(to: dir.appendingPathComponent("playlist-folders.index"))

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.foldersIndexState == .ok)
        #expect(store.folders == folders)
        #expect(store.folders.count == 2)
    }

    @Test @MainActor func corruptIndexStaysInPlace() throws {
        let dir = tempDir()
        let indexURL = dir.appendingPathComponent("playlist-folders.index")
        try Data("not-json".utf8).write(to: indexURL)

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.foldersIndexState == .corrupt)
        #expect(store.folders.isEmpty)
        #expect(FileManager.default.fileExists(atPath: indexURL.path))
        #expect(!FileManager.default.fileExists(atPath: indexURL.appendingPathExtension("corrupt").path))
        #expect(try String(contentsOf: indexURL, encoding: .utf8) == "not-json")
    }

    @Test @MainActor func summaryCarriesParentFolderIDFromDocumentJSON() throws {
        let dir = tempDir()
        let listID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let folderID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let json = """
        {
          "schemaVersion": 1,
          "id": "\(listID.uuidString)",
          "name": "巢狀清單",
          "createdAt": "2024-01-01T00:00:00Z",
          "modifiedAt": "2024-01-02T00:00:00Z",
          "items": [],
          "parentFolderID": "\(folderID.uuidString)"
        }
        """
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(listID.uuidString).json"))

        let store = PlaylistStore(baseDirectory: dir)
        #expect(store.summaries.first(where: { $0.id == listID })?.parentFolderID == folderID)

        // upsertSummary 路徑（rename → save）同樣要保留 parentFolderID。
        store.rename(id: listID, to: "改名清單")
        #expect(store.summaries.first(where: { $0.id == listID })?.name == "改名清單")
        #expect(store.summaries.first(where: { $0.id == listID })?.parentFolderID == folderID)
    }
}
