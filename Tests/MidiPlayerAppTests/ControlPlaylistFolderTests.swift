// SPDX-License-Identifier: GPL-3.0-or-later
// Control `playlist folder` / `move-to-folder` domain: folder CRUD and
// playlist reparenting through PlayerControlService against the live
// PlaylistStore (same calling shape as ControlPlaylistTests).

import Foundation
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@MainActor
private final class PLFolderHarness {
    let player: PlayerViewModel
    let service: PlayerControlService
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-control-playlist-folder-\(UUID().uuidString)"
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
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: LibraryStore(persists: false))
        service = PlayerControlService(vm: player, actions: AppCommandActions())
    }

    func dict(_ args: [String]) async throws -> [String: Any] {
        let result = try await service.playlist(args)
        return try #require(result as? [String: Any])
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@MainActor
private func plFolderErrorCode(_ body: () async throws -> Any) async -> String? {
    do {
        _ = try await body()
        return nil
    } catch let error as ControlError {
        return error.detail.code
    } catch {
        return "other"
    }
}

@Suite(TraditionalChinese()) struct ControlPlaylistFolderTests {
    @Test @MainActor func createThenFolderListShowsIt() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let created = try await h.dict(["playlist", "folder", "create", "Game", "Music"])
        #expect(created["ok"] as? Bool == true)
        #expect(created["name"] as? String == "Game Music")
        let id = try #require(created["id"] as? String)

        let listed = try await h.dict(["playlist", "folder", "list"])
        #expect(listed["ok"] as? Bool == true)
        let folders = try #require(listed["folders"] as? [[String: Any]])
        #expect(folders.count == 1)
        #expect(folders.first?["id"] as? String == id)
        #expect(folders.first?["name"] as? String == "Game Music")
        #expect(folders.first?["parentFolderID"] is NSNull)
    }

    @Test @MainActor func createUnderLevelTwoParentFailsAndCountUnchanged() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let level1 = try await h.dict(["playlist", "folder", "create", "L1"])
        let level1ID = try #require(level1["id"] as? String)
        let level2 = try await h.dict(
            ["playlist", "folder", "create", "L2", "--parent", level1ID])
        #expect(level2["parentFolderID"] as? String == level1ID)
        let level2ID = try #require(level2["id"] as? String)
        let before = h.player.playlistStore.folders.count
        #expect(before == 2)

        let code = await plFolderErrorCode {
            try await h.service.playlist(
                ["playlist", "folder", "create", "L3", "--parent", level2ID])
        }
        #expect(code == "failed")
        #expect(h.player.playlistStore.folders.count == before)
    }

    @Test @MainActor func moveToFolderRootClearsParent() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let folder = try await h.dict(["playlist", "folder", "create", "Folder"])
        let folderID = try #require(folder["id"] as? String)
        let folderUUID = try #require(UUID(uuidString: folderID))
        let created = try await h.dict(["playlist", "create", "List"])
        let listID = try #require(created["id"] as? String)
        let listUUID = try #require(UUID(uuidString: listID))

        _ = try await h.dict(["playlist", "move-to-folder", listID, "--folder", folderID])
        #expect(
            h.player.playlistStore.summaries.first(where: { $0.id == listUUID })?.parentFolderID
                == folderUUID)

        // Both --folder and --root (and neither) are invalid and must not move it.
        let bothCode = await plFolderErrorCode {
            try await h.service.playlist(
                ["playlist", "move-to-folder", listID, "--folder", folderID, "--root"])
        }
        #expect(bothCode == "invalid_arguments")
        let neitherCode = await plFolderErrorCode {
            try await h.service.playlist(["playlist", "move-to-folder", listID])
        }
        #expect(neitherCode == "invalid_arguments")
        #expect(
            h.player.playlistStore.summaries.first(where: { $0.id == listUUID })?.parentFolderID
                == folderUUID)

        let moved = try await h.dict(["playlist", "move-to-folder", listID, "--root"])
        #expect(moved["parentFolderID"] is NSNull)
        #expect(
            h.player.playlistStore.summaries.first(where: { $0.id == listUUID })?.parentFolderID
                == nil)
    }

    @Test @MainActor func deleteWithoutFlattenModeIsInvalid() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let created = try await h.dict(["playlist", "folder", "create", "Folder"])
        let id = try #require(created["id"] as? String)

        let missingMode = await plFolderErrorCode {
            try await h.service.playlist(["playlist", "folder", "delete", id])
        }
        #expect(missingMode == "invalid_arguments")
        let wrongMode = await plFolderErrorCode {
            try await h.service.playlist(["playlist", "folder", "delete", id, "--mode", "purge"])
        }
        #expect(wrongMode == "invalid_arguments")
        #expect(h.player.playlistStore.folders.count == 1)
    }

    @Test @MainActor func renameByUUIDAndDeleteFlatten() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let created = try await h.dict(["playlist", "folder", "create", "Old"])
        let id = try #require(created["id"] as? String)
        let folderUUID = try #require(UUID(uuidString: id))

        // Rename accepts a UUID only, never a folder name.
        let nameRefCode = await plFolderErrorCode {
            try await h.service.playlist(["playlist", "folder", "rename", "Old", "New"])
        }
        #expect(nameRefCode == "invalid_arguments")

        let renamed = try await h.dict(["playlist", "folder", "rename", id, "New", "Name"])
        #expect(renamed["name"] as? String == "New Name")
        #expect(
            h.player.playlistStore.folders.first(where: { $0.id == folderUUID })?.name
                == "New Name")

        let deleted = try await h.dict(
            ["playlist", "folder", "delete", id, "--mode", "flatten"])
        #expect(deleted["deleted"] as? Bool == true)
        #expect(h.player.playlistStore.folders.isEmpty)
    }

    @Test @MainActor func deleteWithDeleteModeRemovesListsViaStore() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let folder = try await h.dict(["playlist", "folder", "create", "Folder"])
        let folderID = try #require(folder["id"] as? String)
        let folderUUID = try #require(UUID(uuidString: folderID))
        let created = try await h.dict(["playlist", "create", "List"])
        let listID = try #require(created["id"] as? String)
        let listUUID = try #require(UUID(uuidString: listID))
        _ = try await h.dict(["playlist", "move-to-folder", listID, "--folder", folderID])
        let store = h.player.playlistStore
        let listFileURL = store.baseDirectory.appendingPathComponent("\(listID).json")
        #expect(FileManager.default.fileExists(atPath: listFileURL.path))

        let deleted = try await h.dict(
            ["playlist", "folder", "delete", folderID, "--mode", "delete"])
        #expect(deleted["ok"] as? Bool == true)
        #expect(deleted["deleted"] as? Bool == true)
        #expect(deleted["mode"] as? String == "delete")
        #expect(!store.folders.contains(where: { $0.id == folderUUID }))
        #expect(!store.summaries.contains(where: { $0.id == listUUID }))
        #expect(!FileManager.default.fileExists(atPath: listFileURL.path))
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: store.baseDirectory.path)
        let trashName = try #require(entries.first(where: { $0.hasPrefix(".trash-") }))
        #expect(FileManager.default.fileExists(
            atPath: store.baseDirectory.appendingPathComponent(trashName)
                .appendingPathComponent("\(listID).json").path))
    }

    @Test @MainActor func playlistListShowsParentFolderIDAlongsideLegacyKeys() async throws {
        let h = try PLFolderHarness()
        defer { h.tearDown() }

        let folder = try await h.dict(["playlist", "folder", "create", "Folder"])
        let folderID = try #require(folder["id"] as? String)
        let folderUUID = try #require(UUID(uuidString: folderID))

        let movedCreated = try await h.dict(["playlist", "create", "MovedList"])
        let movedID = try #require(movedCreated["id"] as? String)
        let movedUUID = try #require(UUID(uuidString: movedID))
        let rootCreated = try await h.dict(["playlist", "create", "RootList"])
        let rootID = try #require(rootCreated["id"] as? String)

        #expect(h.player.playlistStore.setPlaylistParent(id: movedUUID, folderID: folderUUID))

        let listed = try await h.dict(["playlist", "list"])
        #expect(listed["ok"] as? Bool == true)
        let playlists = try #require(listed["playlists"] as? [[String: Any]])

        let moved = try #require(playlists.first(where: { $0["id"] as? String == movedID }))
        #expect(moved["id"] as? String == movedID)
        #expect(moved["name"] as? String == "MovedList")
        #expect(moved["count"] as? Int == 0)
        #expect(moved["parentFolderID"] as? String == folderID)

        let root = try #require(playlists.first(where: { $0["id"] as? String == rootID }))
        #expect(root["id"] as? String == rootID)
        #expect(root["name"] as? String == "RootList")
        #expect(root["count"] as? Int == 0)
        #expect(root["parentFolderID"] is NSNull)

        let movedShown = try await h.dict(["playlist", "show", movedID])
        #expect(movedShown["id"] as? String == movedID)
        #expect(movedShown["name"] as? String == "MovedList")
        #expect(movedShown["count"] as? Int == 0)
        #expect(movedShown["parentFolderID"] as? String == folderID)

        let rootShown = try await h.dict(["playlist", "show", rootID])
        #expect(rootShown["id"] as? String == rootID)
        #expect(rootShown["parentFolderID"] is NSNull)
    }
}
