// SPDX-License-Identifier: GPL-3.0-or-later
// Control `playlist` domain: CRUD through PlayerControlService against the
// live store/coordinator — destructive gates, dirty-queue protection,
// relink, and M3U round-trip.

import Foundation
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func plMinimalMIDI() -> Data {
    let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
        ] + track)
}

@MainActor
private final class PLHarness {
    let player: PlayerViewModel
    let service: PlayerControlService
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init(library: LibraryStore = LibraryStore(persists: false)) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-control-playlist-\(UUID().uuidString)"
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
            library: library)
        service = PlayerControlService(vm: player, actions: AppCommandActions())
    }

    func song(_ name: String, in folder: String = "songs") throws -> URL {
        let dir = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try plMinimalMIDI().write(to: url)
        return url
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
private func plErrorCode(_ body: () async throws -> Any) async -> String? {
    do {
        _ = try await body()
        return nil
    } catch let error as ControlError {
        return error.detail.code
    } catch {
        return "other"
    }
}

@Suite(TraditionalChinese()) struct ControlPlaylistTests {
    @Test @MainActor func playlistReflectsInspectionAfterCreation() async throws {
        let library = LibraryStore(
            inspector: { url in
                SongMetadata(
                    title: "Battle", url: url, formatDescription: "SMF Type 1", container: .smf,
                    durationSeconds: 129, segmentCount: 1, trackCount: 2, standards: [.mt32])
            }, persists: false)
        let h = try PLHarness(library: library)
        defer { h.tearDown() }
        let song = try h.song("Battle.mid")
        let created = try await h.dict(["playlist", "create", "Game", "--path", song.path])
        let id = try #require(created["id"] as? String)
        try #require(await library.waitForInspection())
        let shown = try await h.dict(["playlist", "show", id])
        let row = try #require((shown["items"] as? [[String: Any]])?.first)
        #expect(row["category"] as? String == "mt32")
        #expect(row["format"] as? String == "SMF Type 1")
        #expect(row["durationSeconds"] as? Double == 129)
    }

    @Test @MainActor func createShowListAndDuplicate() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")

        let created = try await h.dict(
            ["playlist", "create", "Boss", "Fights", "--path", a.path, "--path", b.path])
        #expect(created["name"] as? String == "Boss Fights")
        #expect(created["count"] as? Int == 2)
        let id = try #require(created["id"] as? String)

        let shown = try await h.dict(["playlist", "show", id])
        #expect((shown["items"] as? [Any])?.count == 2)

        let listed = try await h.dict(["playlist", "list"])
        #expect(listed["count"] as? Int == 1)

        let dup = try await h.dict(["playlist", "duplicate", id])
        #expect(dup["id"] as? String != id)
        #expect(dup["count"] as? Int == 2)
        #expect(dup["sourceId"] as? String == id)
    }

    @Test @MainActor func addDedupesMoveAndRemoveRequiresYes() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")
        let created = try await h.dict(
            ["playlist", "create", "List", "--path", a.path, "--path", b.path])
        let id = try #require(created["id"] as? String)
        let uuid = try #require(UUID(uuidString: id))

        // Re-adding the same file is a duplicate, not a second entry.
        let again = try await h.dict(["playlist", "add", id, "--path", a.path])
        #expect(again["added"] as? Int == 0)
        #expect(again["skippedDuplicates"] as? Int == 1)

        // Moving track 1 to position 2 swaps the order.
        let moved = try await h.dict(["playlist", "move", id, "1", "2"])
        let items = try #require(moved["items"] as? [[String: Any]])
        #expect(items.first?["title"] as? String == "b")

        // Removal is destructive: no --yes means confirmation, no mutation.
        let code = await plErrorCode {
            try await h.service.playlist(["playlist", "remove", id, "1"])
        }
        #expect(code == "confirmation_required")
        #expect(h.player.playlistStore.loadDocument(id: uuid)?.items.count == 2)

        let removed = try await h.dict(["playlist", "remove", id, "1", "--yes"])
        #expect(removed["removed"] as? Int == 1)
        #expect(removed["count"] as? Int == 1)
    }

    @Test @MainActor func deleteRequiresYesAndRestoreBringsSameIDBack() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let created = try await h.dict(["playlist", "create", "List", "--path", a.path])
        let id = try #require(created["id"] as? String)
        let uuid = try #require(UUID(uuidString: id))

        let code = await plErrorCode {
            try await h.service.playlist(["playlist", "delete", id])
        }
        #expect(code == "confirmation_required")
        #expect(h.player.playlistStore.loadDocument(id: uuid) != nil)

        let deleted = try await h.dict(["playlist", "delete", id, "--yes"])
        #expect(deleted["deleted"] as? Bool == true)
        #expect(h.player.playlistStore.loadDocument(id: uuid) == nil)

        let restored = try await h.dict(["playlist", "restore"])
        #expect(restored["id"] as? String == id)
        #expect(restored["restored"] as? Bool == true)
        #expect(h.player.playlistStore.loadDocument(id: uuid)?.items.count == 1)
    }

    @Test @MainActor func playNeverReplacesNonEmptyQueueWithoutYes() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")
        // Existing queue content that a play must not silently discard.
        h.player.queueCoordinator.appendToQueue(urls: [a])
        #expect(!h.player.queueCoordinator.queue.queue.isEmpty)

        let created = try await h.dict(["playlist", "create", "List", "--path", b.path])
        let id = try #require(created["id"] as? String)

        let code = await plErrorCode {
            try await h.service.playlist(["playlist", "play", id])
        }
        #expect(code == "confirmation_required")
        #expect(h.player.queueCoordinator.queue.sourceListID == nil)

        let played = try await h.dict(["playlist", "play", id, "--yes"])
        #expect(played["played"] as? Bool == true)
        #expect(h.player.queueCoordinator.queue.sourceListID == UUID(uuidString: id))
        #expect(h.player.queueCoordinator.queue.queue.count == 1)
    }

    @Test @MainActor func appendToQueueWholeListAndSingleTrack() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let b = try h.song("b.mid")
        let created = try await h.dict(
            ["playlist", "create", "List", "--path", a.path, "--path", b.path])
        let id = try #require(created["id"] as? String)

        let one = try await h.dict(["playlist", "append-to-queue", id, "2"])
        #expect(one["added"] as? Int == 1)
        #expect(one["queueCount"] as? Int == 1)

        let all = try await h.dict(["playlist", "append-to-queue", id])
        #expect(all["added"] as? Int == 2)
        #expect(all["queueCount"] as? Int == 3)
    }

    @Test @MainActor func relinkMissingTrackToMovedFile() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let created = try await h.dict(["playlist", "create", "List", "--path", a.path])
        let id = try #require(created["id"] as? String)

        // The file "moves": old location gone, same filename elsewhere.
        try FileManager.default.removeItem(at: a)
        let moved = try h.song("a.mid", in: "moved")
        let shown = try await h.dict(["playlist", "show", id])
        let items = try #require(shown["items"] as? [[String: Any]])
        #expect(items.first?["missing"] as? Bool == true)

        let relinked = try await h.dict(
            ["playlist", "relink", id, "1", "--path", moved.path])
        #expect(relinked["relinked"] != nil)
        let after = try #require(relinked["items"] as? [[String: Any]])
        #expect(after.first?["missing"] as? Bool == false)
        let path = try #require(after.first?["path"] as? String)
        let inode =
            try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber
        let expected =
            try FileManager.default.attributesOfItem(atPath: moved.path)[.systemFileNumber]
            as? NSNumber
        #expect(inode != nil && inode == expected)
    }

    @Test @MainActor func exportOverwriteGateAndImportRoundTrip() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let a = try h.song("a.mid")
        let created = try await h.dict(["playlist", "create", "List", "--path", a.path])
        let id = try #require(created["id"] as? String)

        let output = h.root.appendingPathComponent("roundtrip.m3u8")
        let exported = try await h.dict(
            ["playlist", "export", id, "--output", output.path])
        #expect(exported["count"] as? Int == 1)
        #expect(FileManager.default.fileExists(atPath: output.path))

        // Overwriting an existing file is destructive without --yes.
        let code = await plErrorCode {
            try await h.service.playlist(
                ["playlist", "export", id, "--output", output.path])
        }
        #expect(code == "confirmation_required")

        let imported = try await h.dict(
            ["playlist", "import", "--path", output.path, "--name", "Imported"])
        #expect(imported["name"] as? String == "Imported")
        #expect(imported["count"] as? Int == 1)
        #expect(imported["id"] as? String != id)
    }

    @Test @MainActor func unknownPlaylistAndBadIndexAreNotFound() async throws {
        let h = try PLHarness()
        defer { h.tearDown() }
        let code = await plErrorCode {
            try await h.service.playlist(["playlist", "show", UUID().uuidString])
        }
        #expect(code == "not_found")

        let a = try h.song("a.mid")
        let created = try await h.dict(["playlist", "create", "List", "--path", a.path])
        let id = try #require(created["id"] as? String)
        let trackCode = await plErrorCode {
            try await h.service.playlist(["playlist", "remove", id, "9", "--yes"])
        }
        #expect(trackCode == "not_found")
        // Validation happens before mutation: the track survives.
        let shown = try await h.dict(["playlist", "show", id])
        #expect(shown["count"] as? Int == 1)
    }
}
