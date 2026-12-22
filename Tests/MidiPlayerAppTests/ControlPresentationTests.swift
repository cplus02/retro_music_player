// SPDX-License-Identifier: GPL-3.0-or-later
// Presentation control surface: GUI navigation state lives on the
// shared AppCommandActions bridge; mixer changes persist across sessions.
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

    @Test @MainActor func soundStagePersistsAndReportsMixerSettings() async throws {
        let (service, vm, settings) = try makeService()
        _ = try await service.execute(["soundstage", "eq-band", "1", "-12"])
        _ = try await service.execute(["soundstage", "eq-band", "10", "12"])
        _ = try await service.execute(["soundstage", "stereo-width", "2"])
        _ = try await service.execute(["soundstage", "reverb-mix", "25%"])
        _ = try await service.execute(["soundstage", "crossfeed", "toggle"])
        var expected = MixerSettings()
        expected.eqDB[0] = -12
        expected.eqDB[9] = 12
        expected.width = 2
        expected.reverbMix = 0.25
        expected.crossfeed = true
        #expect(vm.mixerSettings == expected)
        #expect(settings.mixerSettings == expected)
        let stage = try #require(
            try await service.execute(["soundstage", "status"]) as? [String: Any])
        #expect(stage["enabled"] as? Bool == true)
        #expect(stage["persisted"] as? Bool == true)
        #expect(stage["eqBands"] as? [Double] == expected.eqDB.map { Double($0) })
        #expect(stage["bandTitles"] as? [String] == MixerSettings.bandTitles)
        #expect(stage["stereoWidth"] as? Double == 2)
        #expect(stage["reverbMix"] as? Double == 0.25)
        #expect(stage["headphoneCrossfeed"] as? Bool == true)
        #expect(stage["space"] == nil && stage["eqPreset"] == nil)
        let telemetry = await service.telemetryDict()
        #expect(telemetry["soundStageEnabled"] as? Bool == true)

        let reset = try #require(
            try await service.execute(["soundstage", "reset"]) as? [String: Any])
        #expect(reset["enabled"] as? Bool == true)
        #expect(reset["reverbMix"] as? Double == Double(Float(0.3)))
        #expect(vm.mixerSettings == MixerSettings())
        #expect(settings.mixerSettings == MixerSettings())
    }

    @Test @MainActor func soundStageValidation() async throws {
        let (service, vm, settings) = try makeService()
        _ = try await service.execute(["soundstage", "stereo-width", "175%"])
        let before = vm.mixerSettings
        #expect(before.width == 1.75)
        for args in [
            ["eq-band", "0", "1"], ["eq-band", "11", "1"], ["eq-band", "2", "12.1"],
            ["eq-band", "1", "nan"], ["stereo-width", "2.1"], ["stereo-width", "-0.1"],
            ["reverb-mix", "1.1"], ["reverb-mix", "101%"], ["reverb-mix", "inf"],
            ["crossfeed", "bad"], ["reset", "extra"], ["enable"], ["eq-preset", "jazz"],
            ["space", "studio"], ["seat", "back"], ["song-reverb", "auto"],
        ] {
            await #expect(throws: ControlError.self) {
                _ = try await service.execute(["soundstage"] + args)
            }
        }
        #expect(vm.mixerSettings == before)
        #expect(settings.mixerSettings == before)
        await #expect(throws: ControlError.self) {
            _ = try await service.presentation(["view", "instruments", "17"])
        }
    }

    @Test @MainActor func soundStagePanelSharesViewStateWithoutChangingEffects() async throws {
        let (service, vm, _) = try makeService()
        let stage = try #require(
            try await service.execute(["soundstage", "panel", "on"]) as? [String: Any])
        #expect(stage["panelVisible"] as? Bool == true)
        let view = try #require(
            try await service.execute(["view", "soundstage-panel", "toggle"]) as? [String: Any])
        #expect(view["soundStagePanelVisible"] as? Bool == false)
        let nested = try #require(view["soundStage"] as? [String: Any])
        #expect(nested["panelVisible"] as? Bool == false)
        #expect(vm.mixerEffectsActive)
        #expect(vm.mixerSettings.reverbMix == 0.3)
    }
}
