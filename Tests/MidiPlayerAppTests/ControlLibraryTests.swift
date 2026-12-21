// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer: library + track verbs against an isolated in-memory
// library / preferences store (never the user's real index).

import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite @MainActor struct ControlLibraryTests {
    private func minimalMIDI() -> Data {
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        return Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
    }

    private func makeService() throws -> (PlayerControlService, PlayerViewModel, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-lib-\(UUID().uuidString)", isDirectory: true)
        let album = root.appendingPathComponent("AlbumA", isDirectory: true)
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try minimalMIDI().write(to: root.appendingPathComponent("plain.mid"))
        try minimalMIDI().write(to: root.appendingPathComponent("songGS.mid"))
        try minimalMIDI().write(to: album.appendingPathComponent("nested.mid"))

        let defaults = try #require(UserDefaults(suiteName: "ctl-lib-\(UUID().uuidString)"))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let library = LibraryStore(
            directory: root.appendingPathComponent("Library", isDirectory: true),
            inspector: { url in
                SongMetadata(
                    title: url.deletingPathExtension().lastPathComponent,
                    url: url, formatDescription: "SMF Type 1", container: .smf,
                    durationSeconds: url.lastPathComponent.lowercased().contains("gs") ? 42 : 12,
                    segmentCount: 1, trackCount: 1,
                    standards: [url.lastPathComponent.lowercased().contains("gs") ? .gs : .gm1])
            },
            persists: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            demoDirectory: root.appendingPathComponent("demos"), library: library,
            songPreferences: SongPreferencesStore.inMemory())
        return (PlayerControlService(vm: vm, actions: AppCommandActions()), vm, root)
    }

    private func dict(_ value: Any) throws -> [String: Any] {
        try #require(value as? [String: Any])
    }

    private func entries(_ value: Any) throws -> [[String: Any]] {
        try #require(try dict(value)["entries"] as? [[String: Any]])
    }

    // MARK: - import / list / search

    @Test func importFolderIsOneLevelUnlessRecursive() async throws {
        let (service, vm, root) = try makeService()
        let direct = try dict(try await service.library(["library", "import", root.path]))
        #expect(direct["added"] as? Int == 2)
        #expect(vm.library.entries.count == 2)

        let recursive = try dict(
            try await service.library(["library", "import", root.path, "--recursive"]))
        #expect(recursive["added"] as? Int == 1)
        #expect(vm.library.entries.count == 3)
        #expect(await vm.library.waitForInspection())
    }

    @Test func importReportsMissingPathsWithoutThrowing() async throws {
        let (service, _, root) = try makeService()
        let result = try dict(
            try await service.library([
                "library", "import", root.appendingPathComponent("nope.mid").path,
            ]))
        #expect(result["added"] as? Int == 0)
        #expect((result["errors"] as? [String])?.count == 1)
    }

    @Test func listSearchAndCategoryFilters() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path, "--recursive"])
        #expect(await vm.library.waitForInspection())

        let all = try entries(try await service.library(["library", "list"]))
        #expect(all.count == 3)
        #expect(all.first?["id"] as? String != nil)

        let found = try entries(try await service.library(["library", "search", "songgs"]))
        #expect(found.count == 1)
        #expect(found.first?["title"] as? String == "songGS")

        let gsOnly = try entries(
            try await service.library(["library", "list", "--category", "gs"]))
        #expect(gsOnly.count == 1)
        #expect(gsOnly.first?["category"] as? String == "gs")

        let folderOnly = try entries(
            try await service.library(["library", "list", "--folder", "AlbumA"]))
        #expect(folderOnly.count == 1)

        do {
            _ = try await service.library(["library", "list", "--category", "bogus"])
            Issue.record("unknown category must throw")
        } catch let error as ControlError {
            guard case .invalid = error else {
                Issue.record("expected .invalid, got \(error)")
                return
            }
        }
    }

    @Test func categoriesAndStatsCountInspectedRows() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path, "--recursive"])
        #expect(await vm.library.waitForInspection())

        let cats = try dict(try await service.library(["library", "categories"]))
        let rows = try #require(cats["categories"] as? [[String: Any]])
        func count(_ raw: String) -> Int {
            rows.first { $0["category"] as? String == raw }?["count"] as? Int ?? -1
        }
        #expect(count("gs") == 1)
        #expect(count("gm") == 2)
        #expect(cats["total"] as? Int == 3)
    }

    // MARK: - missing / remove

    @Test func missingListsDeletedFilesAndRemoveNeedsYes() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let targetGA = try #require(list.first { ($0["title"] as? String) == "plain" })
        let id = try #require(targetGA["id"] as? String)

        try FileManager.default.removeItem(at: root.appendingPathComponent("plain.mid"))
        let missing = try entries(try await service.library(["library", "missing"]))
        #expect(missing.count == 1)
        #expect(missing.first?["id"] as? String == id)

        do {
            _ = try await service.library(["library", "remove", id])
            Issue.record("remove without --yes must throw")
        } catch let error as ControlError {
            guard case .confirmation = error else {
                Issue.record("expected .confirmation, got \(error)")
                return
            }
        }
        #expect(vm.library.entries.count == 2)

        let removed = try dict(try await service.library(["library", "remove", id, "--yes"]))
        #expect(removed["removed"] as? Int == 1)
        #expect(vm.library.entries.count == 1)
    }

    // MARK: - track verbs

    @Test func trackInfoSequencesAndPreferences() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let row = try #require(list.first { ($0["title"] as? String) == "plain" })
        let id = try #require(row["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")

        let info = try dict(try await service.track(["track", "info", id]))
        #expect(info["segmentCount"] as? Int == 1)
        #expect(info["fileExists"] as? Bool == true)

        let sequences = try dict(try await service.track(["track", "sequences", id]))
        #expect(sequences["segmentCount"] as? Int == 1)
        #expect((sequences["sequences"] as? [[String: Any]])?.count == 1)

        let standard = try dict(try await service.track(["track", "standard", id, "gs", "--save"]))
        #expect(standard["standardOverride"] as? String == "gs")
        #expect(vm.songPreferences.standardOverride(for: url) == .gs)

        let cleared = try dict(
            try await service.track(["track", "standard", id, "auto", "--save"]))
        #expect(cleared["standardOverride"] is NSNull)
        #expect(vm.songPreferences.standardOverride(for: url) == nil)

        let tempo = try dict(try await service.track(["track", "tempo", id, "1.5"]))
        #expect(tempo["tempoScale"] as? Double == 1.5)
        #expect(vm.songPreferences.tempoScale(for: url) == 1.5)

        let prefs = try dict(try await service.track(["track", "preferences", id, "--clear"]))
        #expect(prefs["tempoScale"] as? Double == 1.0)
        #expect(vm.songPreferences.tempoScale(for: url) == nil)
    }

    @Test func trackTempoRejectsOutOfRange() async throws {
        let (service, _, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        let list = try entries(try await service.library(["library", "list"]))
        let id = try #require(list.first?["id"] as? String)
        do {
            _ = try await service.track(["track", "tempo", id, "99"])
            Issue.record("out-of-range tempo must throw")
        } catch let error as ControlError {
            guard case .invalid = error else {
                Issue.record("expected .invalid, got \(error)")
                return
            }
        }
    }

    @Test func unknownTrackIDIsNotFound() async throws {
        let (service, _, _) = try makeService()
        do {
            _ = try await service.track(["track", "info", UUID().uuidString])
            Issue.record("unknown ID must throw")
        } catch let error as ControlError {
            guard case .notFound = error else {
                Issue.record("expected .notFound, got \(error)")
                return
            }
        }
    }
}
