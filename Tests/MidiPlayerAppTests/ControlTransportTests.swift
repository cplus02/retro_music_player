// SPDX-License-Identifier: GPL-3.0-or-later
// Transport control surface: parsing edges + session-only overrides
// (volume/tempo/backend must never write global settings).
import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese())
struct ControlTransportTests {
    @MainActor
    private func makeService() throws -> (PlayerControlService, PlayerViewModel, SettingsStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "control-transport-\(UUID().uuidString)"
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

    @Test @MainActor func statusWithoutSongIsComplete() async throws {
        let (service, _, _) = try makeService()
        let result = try await service.transport(["status"]) as? [String: Any]
        let status = try #require(result)
        #expect(status["hasSong"] as? Bool == false)
        #expect(status["title"] as? String == "")
        #expect(status["durationSeconds"] as? Double == 0)
        #expect(status["tempo"] as? Double == 1.0)
    }

    @Test @MainActor func invalidArgumentsThrowInvalid() async throws {
        let (service, _, _) = try makeService()
        for args in [
            ["seek", "-5"],
            ["seek", "abc"],
            ["volume", "101"],
            ["volume", "loud"],
            ["tempo", "0"],
            ["tempo", "9"],
            ["transpose", "13"],
            ["loop", "0"],
            ["loop", "forever"],
            ["synth", "use", "nope"],
            ["channel", "mute", "1", "17"],
            ["channel", "mute", "0", "1"],
            ["play", "--sequence", "0", "/tmp/x.mid"],
            ["play", "--bogus"],
            ["bogusverb"],
        ] {
            await #expect(throws: ControlError.self) {
                _ = try await service.transport(args)
            }
        }
    }

    @Test @MainActor func unknownTrackIdThrowsNotFound() async throws {
        let (service, _, _) = try makeService()
        await #expect(throws: ControlError.self) {
            _ = try await service.transport(["play", "--id", UUID().uuidString])
        }
    }

    @Test @MainActor func volumeIsSessionOnly() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm, settings) = (harness.service, harness.player, harness.player.settings)
        let before = settings.masterGainDB
        _ = try await service.transport(["volume", "--db", "-6"])
        #expect(vm.sessionMasterGainDB == -6)
        #expect(settings.masterGainDB == before)
        #expect(vm.effectiveMasterGainDB == -6)
        _ = try await service.transport(["volume", "mute"])
        #expect(vm.isMasterMuted)
        #expect(vm.effectiveMasterGainDB == DesignTokens.muteGainDB)
        _ = try await service.transport(["volume", "unmute"])
        #expect(!vm.isMasterMuted)
        #expect(vm.effectiveMasterGainDB == -6)
        _ = try await service.transport(["volume", "reset"])
        #expect(vm.sessionMasterGainDB == nil)
        #expect(settings.masterGainDB == before)
    }

    @Test @MainActor func synthListAndUseAreSessionOnly() async throws {
        let (service, vm, settings) = try makeService()
        let rows = try await service.transport(["synth", "list"]) as? [[String: Any]]
        let list = try #require(rows)
        #expect(list.first?["id"] as? String == "automatic")
        #expect(list.contains { ($0["id"] as? String) == "ymf262" })
        let persisted = settings.backendSelection
        _ = try await service.transport(["synth", "use", "ymf262"])
        #expect(vm.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == persisted)
        _ = try await service.transport(["synth", "use", "auto"])
        #expect(vm.sessionBackendSelection == .automatic)
        #expect(settings.backendSelection == persisted)
    }

    @Test @MainActor func channelMuteSoloResetRoundTrip() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("channel.mid"))
        _ = try await service.transport(["channel", "mute", "1", "10"])
        #expect(vm.transport.mutedSources == [0x0009])
        _ = try await service.transport(["channel", "solo", "1", "10"])
        #expect(vm.transport.soloedSources == [0x0009])
        let rows = try await service.transport(["channel", "list"]) as? [[String: Any]]
        let list = try #require(rows)
        let channel = try #require(list.first { $0["channel"] as? Int == 10 })
        #expect(channel["muted"] as? Bool == true)
        #expect(channel["soloed"] as? Bool == true)
        _ = try await service.transport(["channel", "reset"])
        #expect(vm.transport.mutedSources.isEmpty)
        #expect(vm.transport.soloedSources.isEmpty)
    }

    @Test @MainActor func loopModes() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("loop.mid"))
        _ = try await service.transport(["loop", "infinite"])
        #expect(vm.transport.loopMode == .infinite)
        _ = try await service.transport(["loop", "3"])
        #expect(vm.transport.loopMode == .count(3, fadeOutSeconds: 0))
        _ = try await service.transport(["loop", "off"])
        #expect(vm.transport.loopMode == .off)
    }

    @Test @MainActor func telemetryWithoutSongIsIdleAndComplete() async throws {
        let (service, _, _) = try makeService()
        let result = try await service.execute(["telemetry"]) as? [String: Any]
        let dict = try #require(result)
        #expect(dict["state"] as? String == "idle")
        #expect(dict["hasSong"] as? Bool == false)
        let spectrum = try #require(dict["spectrum"] as? [Double])
        #expect(spectrum.count == 16)
        #expect(spectrum.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect((dict["channels"] as? [[String: Any]])?.isEmpty == true)
        #expect((dict["notes"] as? [[String: Any]])?.isEmpty == true)
        #expect(dict["scoreSeconds"] as? Double == 0)
        #expect(dict["bpm"] as? Double == 0)
        #expect(dict["voices"] as? Int == 0)
        #expect(dict["soundStageEnabled"] as? Bool == false)
        #expect(dict["customTimbre"] as? Bool == false)
        #expect(dict["shuffleEnabled"] as? Bool == false)
        #expect(dict["repeatMode"] as? String == "off")
        await #expect(throws: ControlError.self) {
            _ = try await service.execute(["telemetry", "extra"])
        }
        // `status` itself must not grow telemetry fields.
        let status = try #require(
            try await service.transport(["status"]) as? [String: Any])
        #expect(status["spectrum"] == nil)
        #expect(status["notes"] == nil)
        #expect(status["channels"] == nil)
    }

    @Test @MainActor func telemetryWithLoadedSongCarriesNearbyNotes() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("telemetry.mid"))
        let result = try await service.execute(["telemetry"]) as? [String: Any]
        let dict = try #require(result)
        #expect(dict["hasSong"] as? Bool == true)
        let spectrum = try #require(dict["spectrum"] as? [Double])
        #expect(spectrum.count == 16)
        #expect(spectrum.allSatisfy { $0 >= 0 && $0 <= 1 })
        let notes = try #require(dict["notes"] as? [[String: Any]])
        let note = try #require(notes.first { $0["pitch"] as? Int == 60 })
        #expect(note["port"] as? Int == 1)
        #expect(note["channel"] as? Int == 1)
        let start = try #require(note["start"] as? Double)
        let end = try #require(note["end"] as? Double)
        #expect(abs(start) < 0.001)
        #expect(end > start && end <= 5.001)
        let channels = try #require(dict["channels"] as? [[String: Any]])
        for row in channels {
            let peakL = try #require(row["peakL"] as? Double)
            let peakR = try #require(row["peakR"] as? Double)
            #expect((0...1).contains(peakL) && (0...1).contains(peakR))
            #expect((0...127).contains(try #require(row["volume"] as? Int)))
            #expect((0...127).contains(try #require(row["pan"] as? Int)))
            #expect(row["presetName"] as? String != nil)
            #expect(row["muted"] as? Bool != nil)
            #expect(row["soloed"] as? Bool != nil)
            #expect(row["program"] as? Int != nil)
        }
    }
}
