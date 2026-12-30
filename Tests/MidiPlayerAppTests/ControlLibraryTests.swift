// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer: library + track verbs against an isolated in-memory
// library / preferences store (never the user's real index).

import Foundation
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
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

    @Test func trackSourceListsAvailableSourcesAndSaveAutoClears() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let row = try #require(list.first { ($0["title"] as? String) == "plain" })
        let id = try #require(row["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")
        let item = try #require(vm.library.entries.first { $0.id.uuidString == id }?.item)

        // Query: available list is exactly the view-model catalog,
        // initially nothing selected (auto).
        let initial = try dict(try await service.track(["track", "source", id]))
        #expect(initial["playbackSource"] is NSNull)
        #expect(initial["isAuto"] as? Bool == true)
        #expect(initial["isCurrent"] as? Bool == false)
        let initialSources = try #require(initial["sources"] as? [[String: Any]])
        #expect(initialSources.count == vm.playbackSources.count)
        #expect(
            zip(initialSources, vm.playbackSources).allSatisfy { $0["id"] as? String == $1.id })
        #expect(
            initialSources.first { ($0["id"] as? String) == "fluidsynth" }?["selected"]
                as? Bool == false)

        let saved = try dict(
            try await service.track(["track", "source", id, "fluidsynth", "--save"]))
        #expect(saved["playbackSource"] as? String == "fluidsynth")
        #expect(saved["isAuto"] as? Bool == false)
        #expect(saved["saved"] as? Bool == true)
        #expect(vm.songPreferences.playbackSource(for: url) == "fluidsynth")
        #expect(vm.playbackSource(for: item) == "fluidsynth")

        let after = try dict(try await service.track(["track", "source", id]))
        let afterSources = try #require(after["sources"] as? [[String: Any]])
        #expect(
            afterSources.first { ($0["id"] as? String) == "fluidsynth" }?["selected"]
                as? Bool == true)

        // track info carries the same saved source and available list.
        let info = try dict(try await service.track(["track", "info", id]))
        #expect(info["playbackSource"] as? String == "fluidsynth")
        #expect((info["sources"] as? [[String: Any]])?.count == vm.playbackSources.count)

        // Like track standard/tempo, a bare value also saves.
        let bare = try dict(try await service.track(["track", "source", id, "ymf262"]))
        #expect(bare["playbackSource"] as? String == "ymf262")
        #expect(vm.songPreferences.playbackSource(for: url) == "ymf262")

        let cleared = try dict(try await service.track(["track", "source", id, "auto", "--save"]))
        #expect(cleared["playbackSource"] is NSNull)
        #expect(cleared["isAuto"] as? Bool == true)
        #expect(vm.songPreferences.playbackSource(for: url) == nil)
        #expect(vm.playbackSource(for: item) == nil)
    }

    /// Library list rows carry per-row routing fields (mirroring the
    /// playlist/queue rows' controlRoutingFields), read from the
    /// cached routing only: a specified source is visible on its row,
    /// an unspecified row reports null, and the byte-identical fixture
    /// copies at different paths (plain.mid / songGS.mid, same
    /// content hash) stay independent — a list that hashed each file
    /// would leak the source across both rows.
    @Test func libraryListRowsCarrySpecifiedRoutingIndependentlyPerPath() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let initial = try entries(try await service.library(["library", "list"]))
        let plainInitial = try #require(
            initial.first { ($0["title"] as? String) == "plain" })
        let id = try #require(plainInitial["id"] as? String)
        #expect(plainInitial["playbackSource"] is NSNull)
        #expect(plainInitial["specifiedPlaybackSource"] is NSNull)
        #expect(plainInitial["specifiedStandard"] is NSNull)
        #expect(plainInitial["routing"] is NSNull)
        #expect(plainInitial["routingKind"] is NSNull)
        #expect(
            (plainInitial["effectiveRouting"] as? [String: Any])?["kind"] as? String == "automatic")
        #expect(plainInitial["effectivePlaybackSource"] is NSNull)
        #expect(plainInitial["effectiveStandard"] is NSNull)

        _ = try await service.track(["track", "source", id, "fluidsynth", "--save"])

        let listed = try entries(try await service.library(["library", "list"]))
        let plain = try #require(listed.first { ($0["title"] as? String) == "plain" })
        #expect(plain["playbackSource"] as? String == "fluidsynth")
        #expect(plain["specifiedPlaybackSource"] as? String == "fluidsynth")
        #expect(plain["specifiedStandard"] is NSNull)
        #expect(plain["routingKind"] as? String == "source")
        #expect((plain["routing"] as? [String: Any])?["kind"] as? String == "source")
        #expect((plain["routing"] as? [String: Any])?["source"] as? String == "fluidsynth")
        #expect((plain["effectiveRouting"] as? [String: Any])?["kind"] as? String == "source")
        #expect(
            (plain["effectiveRouting"] as? [String: Any])?["source"] as? String == "fluidsynth")
        #expect(plain["effectivePlaybackSource"] as? String == "fluidsynth")
        #expect(plain["effectiveStandard"] is NSNull)

        // Same content, different path: the source specified on plain
        // must not appear on the songGS row.
        let other = try #require(listed.first { ($0["title"] as? String) == "songGS" })
        #expect(other["playbackSource"] is NSNull)
        #expect(other["specifiedPlaybackSource"] is NSNull)
        #expect(other["specifiedStandard"] is NSNull)
        #expect(other["routing"] is NSNull)
        #expect(other["routingKind"] is NSNull)
        #expect(
            (other["effectiveRouting"] as? [String: Any])?["kind"] as? String == "automatic")
        #expect(other["effectivePlaybackSource"] is NSNull)

        // Search shares the library list builder, fields included.
        let searched = try entries(try await service.library(["library", "search", "plain"]))
        #expect(searched.count == 1)
        #expect(searched.first?["playbackSource"] as? String == "fluidsynth")
        #expect(searched.first?["specifiedPlaybackSource"] as? String == "fluidsynth")

        // A standard specified on the same row replaces the source
        // (last write wins per file); the other row stays unspecified.
        _ = try await service.track(["track", "standard", id, "gs", "--save"])
        let standardListed = try entries(try await service.library(["library", "list"]))
        let plainStandard = try #require(
            standardListed.first { ($0["title"] as? String) == "plain" })
        #expect(plainStandard["specifiedStandard"] as? String == "gs")
        #expect(plainStandard["effectiveStandard"] as? String == "gs")
        #expect(plainStandard["routingKind"] as? String == "standard")
        #expect(
            (plainStandard["routing"] as? [String: Any])?["standard"] as? String == "gs")
        #expect(plainStandard["playbackSource"] is NSNull)
        #expect(plainStandard["specifiedPlaybackSource"] is NSNull)
        #expect(plainStandard["effectivePlaybackSource"] is NSNull)
        let otherAfter = try #require(
            standardListed.first { ($0["title"] as? String) == "songGS" })
        #expect(otherAfter["playbackSource"] is NSNull)
        #expect(otherAfter["specifiedStandard"] is NSNull)
        #expect(otherAfter["effectiveStandard"] is NSNull)
    }

    @Test func trackSourceRejectsUnknownSourceAndSaveWithoutValue() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let id = try #require(list.first?["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")

        // Bare model backends and unavailable exact models are not
        // available ids, so they must not be stored.
        for bad in [
            "opna", "coremidi", "emu88", "mt32", "bogus", "emu88:no-such-model",
            "mt32:no-such-machine", "",
        ] {
            do {
                _ = try await service.track(["track", "source", id, bad, "--save"])
                Issue.record("unknown playback source must throw: \(bad)")
            } catch let error as ControlError {
                guard case .invalid = error else {
                    Issue.record("expected .invalid for \(bad), got \(error)")
                    return
                }
            }
        }
        #expect(vm.songPreferences.playbackSource(for: url) == nil)

        do {
            _ = try await service.track(["track", "source", id, "--save"])
            Issue.record("--save without a value must throw")
        } catch let error as ControlError {
            guard case .invalid = error else {
                Issue.record("expected .invalid, got \(error)")
                return
            }
        }

        do {
            _ = try await service.track(["track", "source"])
            Issue.record("track source without an ID must throw")
        } catch let error as ControlError {
            guard case .invalid = error else {
                Issue.record("expected .invalid, got \(error)")
                return
            }
        }
    }

    @Test func trackSourceMissingFileCanBeQueriedButNotSaved() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let row = try #require(list.first { ($0["title"] as? String) == "plain" })
        let id = try #require(row["id"] as? String)
        try FileManager.default.removeItem(at: root.appendingPathComponent("plain.mid"))

        let state = try dict(try await service.track(["track", "source", id]))
        let sources = try #require(state["sources"] as? [[String: Any]])
        #expect(sources.count == vm.playbackSources.count)
        #expect(
            zip(sources, vm.playbackSources).allSatisfy { $0["id"] as? String == $1.id })

        do {
            _ = try await service.track(["track", "source", id, "fluidsynth", "--save"])
            Issue.record("saving a source for a missing file must throw")
        } catch let error as ControlError {
            guard case .failed = error else {
                Issue.record("expected .failed, got \(error)")
                return
            }
        }
    }

    @Test func trackPreferencesClearAlsoClearsPlaybackSource() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let row = try #require(list.first { ($0["title"] as? String) == "plain" })
        let id = try #require(row["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")

        _ = try await service.track(["track", "source", id, "ymf262", "--save"])
        #expect(vm.songPreferences.playbackSource(for: url) == "ymf262")

        let prefs = try dict(try await service.track(["track", "preferences", id]))
        #expect(prefs["playbackSource"] as? String == "ymf262")

        let cleared = try dict(try await service.track(["track", "preferences", id, "--clear"]))
        #expect(cleared["playbackSource"] is NSNull)
        #expect(vm.songPreferences.playbackSource(for: url) == nil)
    }

    @Test func statusCarriesPlaybackSourceAndAvailableSources() async throws {
        let (service, vm, _) = try makeService()
        let status = try dict(try await service.transport(["status"]))
        #expect(status["playbackSource"] is NSNull)
        #expect(status["playbackSourceFellBack"] as? Bool == false)
        let sources = try #require(status["playbackSources"] as? [[String: Any]])
        #expect(sources.count == vm.playbackSources.count)
        #expect(
            zip(sources, vm.playbackSources).allSatisfy { $0["id"] as? String == $1.id })
        #expect(sources.contains { ($0["id"] as? String) == "fluidsynth" })

        let help = try #require(try await service.execute(["help", "track"]) as? [String])
        #expect(help.contains("track source ID [sourceID|auto] [--save]"))
    }

    @Test func trackStandardAndSourceWritesAreMutuallyExclusivePerFile() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let id = try #require(
            list.first { ($0["title"] as? String) == "plain" }?["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")

        // LibraryEntry addressing keeps the legacy per-file default, but
        // the two dimensions are mutually exclusive: last write wins.
        _ = try await service.track(["track", "source", id, "fluidsynth", "--save"])
        #expect(vm.songPreferences.playbackSource(for: url) == "fluidsynth")
        #expect(vm.songPreferences.standardOverride(for: url) == nil)

        let standard = try dict(try await service.track(["track", "standard", id, "gs", "--save"]))
        #expect(standard["standardOverride"] as? String == "gs")
        #expect(standard["playbackSource"] is NSNull)
        #expect(vm.songPreferences.standardOverride(for: url) == .gs)
        #expect(vm.songPreferences.playbackSource(for: url) == nil)

        _ = try await service.track(["track", "source", id, "ymf262", "--save"])
        #expect(vm.songPreferences.playbackSource(for: url) == "ymf262")
        #expect(vm.songPreferences.standardOverride(for: url) == nil)

        // auto clears both dimensions (explicit automatic routing).
        _ = try await service.track(["track", "standard", id, "auto", "--save"])
        #expect(vm.songPreferences.standardOverride(for: url) == nil)
        #expect(vm.songPreferences.playbackSource(for: url) == nil)
    }

    /// Regression (library addressing): switching the currently loaded
    /// song from a remembered per-file source to a standard must use
    /// the complete old/new routing difference. The old code answered
    /// with transport.setSongStandard only, leaving the loaded song's
    /// playbackBackend (ymf262) winning every rebuild; auto from a
    /// standard lock likewise left the GS lock live because the new
    /// source (nil) equalled the live source (nil).
    @Test func trackStandardOnLoadedSourceSongReloadsWithStandardLive() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let list = try entries(try await service.library(["library", "list"]))
        let id = try #require(
            list.first { ($0["title"] as? String) == "plain" }?["id"] as? String)
        let url = root.appendingPathComponent("plain.mid")
        let item = try #require(vm.library.entries.first { $0.id.uuidString == id }?.item)
        let loadURL = BookmarkResolver.resolve(item).url ?? url

        try vm.songPreferences.setPlaybackSource("ymf262", for: url)
        let engine = vm.engine
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }

        await vm.load(url: loadURL)
        try #require(vm.hasSong, "load failed: \(vm.toasts.toasts.map(\.text))")
        #expect(vm.transport.songPlaybackSource == "ymf262")
        var sawYmf262 = false
        for _ in 0..<1000 {
            if await vm.engine.liveBackendID() == .ymf262 { sawYmf262 = true; break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(sawYmf262)

        // Library standard write on the loaded song: source -> standard
        // reloads in place (source cleared, GS locked, backend moved).
        _ = try await service.track(["track", "standard", id, "gs", "--save"])
        #expect(vm.transport.songPlaybackSource == nil)
        #expect(vm.transport.songStandardOverride == .gs)
        var leftYmf262 = false
        for _ in 0..<1000 {
            if await vm.engine.liveBackendID() != .ymf262 { leftYmf262 = true; break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(leftYmf262)
        #expect(vm.songPreferences.standardOverride(for: url) == .gs)
        #expect(vm.songPreferences.playbackSource(for: url) == nil)

        // Auto from the GS lock: source component unchanged (nil), the
        // standard clears live through the transport instead of
        // leaving the old GS lock applied.
        _ = try await service.track(["track", "source", id, "auto", "--save"])
        #expect(vm.transport.songPlaybackSource == nil)
        var clearedStandard = vm.transport.songStandardOverride == nil
        if !clearedStandard {
            for _ in 0..<1000 {
                if vm.transport.songStandardOverride == nil { clearedStandard = true; break }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        #expect(clearedStandard)
    }

    @Test func trackStandardAndSourceAddressPlaylistAndQueueRowsByUUID() async throws {
        let (service, vm, root) = try makeService()
        _ = try await service.library(["library", "import", root.path])
        #expect(await vm.library.waitForInspection())
        let url = root.appendingPathComponent("plain.mid")
        let list = try entries(try await service.library(["library", "list"]))
        let libraryID = try #require(
            list.first { ($0["title"] as? String) == "plain" }?["id"] as? String)

        let created = try dict(
            try await service.playlist(["playlist", "create", "Rows", "--path", url.path]))
        let playlistID = try #require(created["id"] as? String)
        let playlistUUID = try #require(UUID(uuidString: playlistID))
        let shown = try dict(try await service.playlist(["playlist", "show", playlistID]))
        let shownItems = try #require(shown["items"] as? [[String: Any]])
        let rowID = try #require(shownItems.first?["id"] as? String)

        // Playlist row JSON exposes its UUID plus routing fields; a legacy
        // row specifies nothing yet but resolves to automatic.
        let shownRow = try #require(shownItems.first)
        #expect(shownRow["routing"] is NSNull)
        #expect(shownRow["routingKind"] is NSNull)
        #expect(shownRow["isLegacyRouting"] as? Bool == true)
        #expect((shownRow["effectiveRouting"] as? [String: Any])?["kind"] as? String == "automatic")

        // Read via the row UUID: no specified routing, not current.
        let initial = try dict(try await service.track(["track", "standard", rowID]))
        #expect(initial["scope"] as? String == "playlist")
        #expect(initial["addressing"] as? String == "item")
        #expect(initial["routing"] is NSNull)
        #expect(initial["isCurrent"] as? Bool == false)

        // Write standard on the row only; the per-file default is untouched.
        let std = try dict(try await service.track(["track", "standard", rowID, "gs", "--save"]))
        #expect(std["saved"] as? Bool == true)
        #expect(std["standardOverride"] as? String == "gs")
        #expect(std["specifiedStandard"] as? String == "gs")
        #expect((std["routing"] as? [String: Any])?["kind"] as? String == "standard")
        #expect((std["routing"] as? [String: Any])?["standard"] as? String == "gs")
        #expect(vm.songPreferences.standardOverride(for: url) == nil)
        #expect(
            vm.playlistStore.loadDocument(id: playlistUUID)?.items.first?.routing
                == .standard(.gs))

        // Source write replaces the standard on the same row (last wins).
        let src = try dict(
            try await service.track(["track", "source", rowID, "fluidsynth", "--save"]))
        #expect(src["playbackSource"] as? String == "fluidsynth")
        #expect(src["specifiedPlaybackSource"] as? String == "fluidsynth")
        #expect(src["specifiedStandard"] is NSNull)
        #expect((src["routing"] as? [String: Any])?["kind"] as? String == "source")
        #expect(vm.songPreferences.playbackSource(for: url) == nil)
        #expect(vm.songPreferences.standardOverride(for: url) == nil)
        #expect(
            vm.playlistStore.loadDocument(id: playlistUUID)?.items.first?.routing
                == .source("fluidsynth"))

        // auto writes an explicit automatic routing on the row.
        let auto = try dict(try await service.track(["track", "source", rowID, "auto", "--save"]))
        #expect(auto["playbackSource"] is NSNull)
        #expect((auto["routing"] as? [String: Any])?["kind"] as? String == "automatic")
        #expect(
            vm.playlistStore.loadDocument(id: playlistUUID)?.items.first?.routing == .automatic)

        // A LibraryEntry (per-file) write must not override the row that
        // has its own explicit routing.
        _ = try await service.track(["track", "source", rowID, "fluidsynth", "--save"])
        _ = try await service.track(["track", "standard", libraryID, "gs", "--save"])
        #expect(vm.songPreferences.standardOverride(for: url) == .gs)
        #expect(
            vm.playlistStore.loadDocument(id: playlistUUID)?.items.first?.routing
                == .source("fluidsynth"))
        let reread = try dict(try await service.track(["track", "standard", rowID]))
        #expect((reread["routing"] as? [String: Any])?["kind"] as? String == "source")
        #expect(reread["effectivePlaybackSource"] as? String == "fluidsynth")

        // Queue rows are addressable too, independently of the list row.
        _ = try await service.playlist(["playlist", "append-to-queue", playlistID])
        let queueState = try dict(try await service.queue(["queue", "list"]))
        let queueItems = try #require(queueState["items"] as? [[String: Any]])
        let queueRow = try #require(queueItems.first)
        let queueRowID = try #require(queueRow["id"] as? String)
        #expect(queueRowID != rowID)
        #expect((queueRow["routing"] as? [String: Any])?["kind"] as? String == "source")

        let qsrc = try dict(
            try await service.track(["track", "source", queueRowID, "ymf262", "--save"]))
        #expect(qsrc["scope"] as? String == "queue")
        #expect(qsrc["playbackSource"] as? String == "ymf262")
        #expect(
            vm.queueCoordinator.queue.queue.first?.routing == .source("ymf262"))
        // The playlist row keeps its own setting.
        #expect(
            vm.playlistStore.loadDocument(id: playlistUUID)?.items.first?.routing
                == .source("fluidsynth"))

        // Standard on the queue row replaces its source (last wins).
        _ = try await service.track(["track", "standard", queueRowID, "xg", "--save"])
        #expect(vm.queueCoordinator.queue.queue.first?.routing == .standard(.xg))

        // Unknown UUIDs are not found.
        do {
            _ = try await service.track(["track", "standard", UUID().uuidString])
            Issue.record("unknown track id must throw")
        } catch let error as ControlError {
            guard case .notFound = error else {
                Issue.record("expected .notFound, got \(error)")
                return
            }
        }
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
