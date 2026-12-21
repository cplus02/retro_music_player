// SPDX-License-Identifier: GPL-3.0-or-later
// Presentation control surface: GUI navigation state lives on the
// shared AppCommandActions bridge, and SoundStage changes through the
// CLI are immediate/session-only — they must never write settings.
import Foundation
import MidiAudio
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese())
struct ControlPresentationTests {
    @MainActor
    private func makeService() throws -> (PlayerControlService, PlayerViewModel, SettingsStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "control-presentation-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: LibraryStore(persists: false))
        return (PlayerControlService(vm: vm, actions: AppCommandActions()), vm, settings)
    }

    @Test @MainActor func headlessSessionOnlyOpensWindowsOnRequest() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        vm.beginHeadlessSession()
        var windows: [String] = []
        service.actions.showMainWindow = { windows.append("main") }
        service.actions.enterMiniPlayer = { windows.append("mini") }
        for command in [["status"], ["view", "status"], ["telemetry"], ["volume", "35"]] {
            _ = try await service.execute(command)
        }
        #expect(windows.isEmpty)
        #expect(!vm.uiActive && !vm.miniPlayerUIActive)
        let gain = vm.sessionMasterGainDB
        _ = try await service.execute(["view", "search", "FFVII"])
        #expect(service.actions.searchQuery == "FFVII")
        _ = try await service.execute(["view", "mini-player", "on"])
        _ = try await service.execute(["view", "main"])
        #expect(windows == ["main", "mini", "main"])
        vm.setWindowVisible(.main, true)
        #expect(vm.uiActive && !service.actions.miniPlayerActive)
        #expect(gain != nil && vm.sessionMasterGainDB == gain)
    }

    @Test @MainActor func viewNavigationUpdatesSharedPage() async throws {
        let (service, _, _) = try makeService()
        _ = try await service.presentation(["view", "synth", "gs"])
        #expect(service.actions.page == .synthCategory(.gs))
        _ = try await service.presentation(["view", "now-playing"])
        #expect(service.actions.page == .nowPlaying)
    }

    @Test @MainActor func viewPlaylistByIndexAndUUID() async throws {
        let (service, vm, _) = try makeService()
        let doc = vm.playlistStore.createPlaylist(named: "Edges")
        _ = try await service.presentation(["view", "playlist", "1"])
        #expect(service.actions.page == .playlist(doc.id))
        _ = try await service.presentation(["view", "playlist", doc.id.uuidString])
        #expect(service.actions.page == .playlist(doc.id))
    }

    @Test @MainActor func viewPlaylistErrors() async throws {
        let (service, _, _) = try makeService()
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["view", "playlist", UUID().uuidString])
        }
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["view", "playlist", "9"])
        }
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["view", "synth", "bogus"])
        }
    }

    @Test @MainActor func viewSearchMiniScoreAndInstruments() async throws {
        let (service, _, _) = try makeService()
        _ = try await service.presentation(["view", "search", "hello", "world"])
        #expect(service.actions.searchQuery == "hello world")
        #expect(service.actions.searchPresented)
        _ = try await service.presentation(["view", "mini-player", "on"])
        #expect(service.actions.miniPlayerActive)
        _ = try await service.presentation(["view", "now-playing"])
        #expect(!service.actions.miniPlayerActive)
        _ = try await service.presentation(["view", "score-zoom", "2"])
        #expect(service.actions.scoreZoom == 2)
        #expect(service.actions.page == .nowPlaying)
        _ = try await service.presentation(["view", "instruments", "10"])
        #expect(service.actions.instrumentChannel == 10)
        _ = try await service.presentation(["view", "instruments", "close"])
        #expect(service.actions.instrumentChannel == nil)
    }

    @Test @MainActor func soundStageChangesAreImmediateOnly() async throws {
        let (service, vm, settings) = try makeService()
        let savedBefore = settings.soundStage
        _ = try await service.presentation(["soundstage", "enable"])
        _ = try await service.presentation(["soundstage", "space", "concert-hall"])
        _ = try await service.presentation(["soundstage", "eq", "low", "3"])
        _ = try await service.presentation(["soundstage", "seat", "back"])
        #expect(vm.soundStage.enabled)
        #expect(vm.soundStage.currentSpace == .concertHall)
        #expect(vm.soundStage.simpleEQ.low == 3)
        #expect(vm.soundStage.seat == .back)
        // Nothing reached the persisted settings (the getter re-reads
        // the defaults blob on every access).
        #expect(settings.soundStage == savedBefore)
        // Reset returns to the persisted values.
        _ = try await service.presentation(["soundstage", "reset"])
        #expect(vm.soundStage == savedBefore)
    }

    @Test @MainActor func soundStageValidation() async throws {
        let (service, vm, _) = try makeService()
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["soundstage", "eq", "low", "99"])
        }
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["soundstage", "space", "moon"])
        }
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["soundstage", "song-reverb", "auto", "50"])
        }
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["view", "instruments", "17"])
        }
        #expect(vm.soundStage == SoundStageSettings())
    }

    @Test @MainActor func soundStagePercentForms() async throws {
        let (service, vm, _) = try makeService()
        _ = try await service.presentation(["soundstage", "space-amount", "50"])
        #expect(vm.soundStage.spaceAmount == 0.5)
        _ = try await service.presentation(["soundstage", "stereo-width", "1.25"])
        #expect(vm.soundStage.stereoWidth == 1.25)
        _ = try await service.presentation(["soundstage", "song-reverb", "manual", "80"])
        #expect(vm.soundStage.songReverbMode == .manual)
        #expect(vm.soundStage.songReverbScale == 0.8)

    }

}
