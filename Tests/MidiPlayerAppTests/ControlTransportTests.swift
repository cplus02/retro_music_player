// SPDX-License-Identifier: GPL-3.0-or-later
// Transport control surface: parsing edges + session-only overrides
// (volume/tempo/backend must never write global settings).
import Foundation
import MidiEngineKit
import MidiSequencer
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

    private func liveSnapshot(
        program: UInt8, presetName: String, destination: UInt8 = 0
    ) -> ChannelTelemetrySnapshot {
        ChannelTelemetrySnapshot(
            key: DestinationKey(backend: .mt32, destPort: 0, destChannel: destination),
            program: program, bankMSB: 0, bankLSB: 0, isDrum: false,
            activeMaskLo: 0, activeMaskHi: 0, volume: 100, pan: 64,
            reverbSend: 0, chorusSend: 0, pitchBend: 8192, lastFallback: nil,
            peakL: 0, peakR: 0, presetName: presetName, sourceChannels: [(0, 0)])
    }

    private func scorePart(
        program: UInt8, presetName: String, programNames: [UInt8: String] = [:]
    ) -> ScorePart {
        ScorePart(
            backend: 0, destPort: 0, destChannel: 0, isDrum: false, program: program,
            bankMSB: nil, bankLSB: nil, presetName: presetName, family: .keyboard,
            clef: .treble, lowPitch: 0, highPitch: 127, noteCount: 1,
            programNames: programNames)
    }

    @Test @MainActor func quitOnlyAfterValidRequest() async throws {
        let (service, _, _) = try makeService()
        let invalid = await service.reply(to: Data(#"["quit","extra"]"#.utf8))
        #expect(!invalid.quit)
        let error = try #require(
            try JSONSerialization.jsonObject(with: invalid.data) as? [String: Any])
        #expect(error["ok"] as? Bool == false)
        let valid = await service.reply(to: Data(#"["quit"]"#.utf8))
        #expect(valid.quit)
        let reply = try #require(
            try JSONSerialization.jsonObject(with: valid.data) as? [String: Any])
        #expect(reply["ok"] as? Bool == true)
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

    @Test @MainActor func invalidSongReportsTheSameReasonAsTheGUI() async throws {
        let (service, vm, _) = try makeService()
        let file = vm.playlistStore.baseDirectory.appendingPathComponent("broken.mid")
        try Data([0x4d, 0x54, 0x68, 0x64]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try await service.transport(["play", file.path])
            Issue.record("a truncated MIDI file must not be reported as playing")
        } catch ControlError.failed(let message) {
            #expect(message == userFacingMessage(for: .invalidMIDIFormat("")))
        }
        #expect(!vm.hasSong)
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
        // TUI y → 0…5 uses the same row order as the app’s sound-source shortcuts.
        #expect(list.compactMap { $0["id"] as? String } == [
            "automatic", "fluidsynth", "ymf262", "mt32", "mu2000", "audiounit",
        ])
        let persisted = settings.backendSelection
        _ = try await service.transport(["synth", "use", "ymf262"])
        #expect(vm.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == persisted)
        _ = try await service.transport(["synth", "use", "auto"])
        #expect(vm.sessionBackendSelection == .automatic)
        #expect(settings.backendSelection == persisted)
    }

    /// Minimal structurally valid WOPL v1 file: 1 melodic bank, 0
    /// percussion, 128 zeroed instruments (parser-exact size).
    private func validWoplData() -> Data {
        var data = Data("WOPL3-BANK".utf8)
        data.append(0)  // magic NUL
        data.append(contentsOf: [1, 0])  // version 1 (LE)
        data.append(contentsOf: [0, 1])  // melodic count 1 (BE)
        data.append(contentsOf: [0, 0, 0, 0])  // percussion 0, flags, volume model
        data.append(Data(repeating: 0, count: 128 * 62))
        return data
    }

    @Test @MainActor func synthFMStatusDefaultsAndHelp() async throws {
        let (service, _, _) = try makeService()
        let dict = try #require(
            try await service.transport(["synth", "fm", "status"]) as? [String: Any])
        #expect(dict["mode"] as? String == "professional")
        #expect(dict["chips"] as? Int == 12)
        #expect(dict["bankPath"] is NSNull)
        #expect(dict["active"] as? Bool == false)
        let capabilities = try #require(
            try await service.execute(["capabilities"]) as? [String: Any])
        let persistent = try #require(capabilities["persistentSettings"] as? [String])
        #expect(persistent.contains("synth fm mode"))
        #expect(persistent.contains("synth fm bank"))
        #expect(persistent.contains("soundstage eq-band"))
        #expect(!persistent.contains("soundstage panel"))
        let help = try #require(
            try await service.execute(["help", "synth", "fm"]) as? [String])
        #expect(help.contains("synth fm status"))
    }

    @Test @MainActor func synthFMModePersistsWithoutTouchingSessionSelection() async throws {
        let (service, vm, settings) = try makeService()
        _ = try await service.transport(["synth", "use", "ymf262"])
        let persistedBackend = settings.backendSelection
        // Re-selecting the active mode is a no-op success.
        var dict = try #require(
            try await service.transport(["synth", "fm", "mode", "professional"])
                as? [String: Any])
        #expect(dict["mode"] as? String == "professional")
        #expect(dict["chips"] as? Int == 12)
        dict = try #require(
            try await service.transport(["synth", "fm", "mode", "original"]) as? [String: Any])
        #expect(dict["mode"] as? String == "original")
        #expect(dict["chips"] as? Int == 1)
        #expect(dict["active"] as? Bool == false)
        #expect(settings.oplMode == .original)
        #expect(vm.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == persistedBackend)
        dict = try #require(
            try await service.transport(["synth", "fm", "mode", "professional"])
                as? [String: Any])
        #expect(dict["chips"] as? Int == 12)
        #expect(settings.oplMode == .professional)
    }

    @Test @MainActor func synthFMBankValidatesBeforePersistingAndResetClears() async throws {
        let (service, vm, settings) = try makeService()
        _ = try await service.transport(["synth", "use", "ymf262"])
        let persistedBackend = settings.backendSelection
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let validURL = root.appendingPathComponent("good.wopl")
        try validWoplData().write(to: validURL)
        let garbageURL = root.appendingPathComponent("garbage.wopl")
        try Data("not a wopl bank".utf8).write(to: garbageURL)
        let wrongExtURL = root.appendingPathComponent("good.txt")
        try validWoplData().write(to: wrongExtURL)

        for args in [
            ["synth", "fm", "bank", "relative/good.wopl"],
            ["synth", "fm", "bank", root.appendingPathComponent("missing.wopl").path],
            ["synth", "fm", "bank", wrongExtURL.path],
            ["synth", "fm", "bank", root.path],
            ["synth", "fm", "bank", garbageURL.path],
        ] {
            await #expect(throws: ControlError.self) {
                _ = try await service.transport(args)
            }
            #expect(settings.oplBankPath == nil)
            #expect(settings.oplBankBookmark == nil)
        }

        let dict = try #require(
            try await service.transport(["synth", "fm", "bank", validURL.path])
                as? [String: Any])
        // Bookmark resolution can turn /var into /private/var on macOS.
        let returnedPath = try #require(dict["bankPath"] as? String)
        #expect(
            URL(fileURLWithPath: returnedPath).resolvingSymlinksInPath().path
                == validURL.resolvingSymlinksInPath().path)
        #expect(settings.oplBankPath == validURL.path)
        #expect(vm.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == persistedBackend)

        // A later invalid bank never clobbers the persisted choice.
        await #expect(throws: ControlError.self) {
            _ = try await service.transport(["synth", "fm", "bank", garbageURL.path])
        }
        #expect(settings.oplBankPath == validURL.path)

        let reset = try #require(
            try await service.transport(["synth", "fm", "bank", "reset"]) as? [String: Any])
        #expect(reset["bankPath"] is NSNull)
        #expect(settings.oplBankPath == nil)
        #expect(settings.oplBankBookmark == nil)
        #expect(vm.sessionBackendSelection == .fixed(.ymf262))
    }

    @Test @MainActor func synthFMInvalidArgumentsThrow() async throws {
        let (service, _, settings) = try makeService()
        for args in [
            ["synth", "fm"],
            ["synth", "fm", "bogus"],
            ["synth", "fm", "status", "extra"],
            ["synth", "fm", "mode"],
            ["synth", "fm", "mode", "pro"],
            ["synth", "fm", "mode", "auto"],
            ["synth", "fm", "mode", "original", "extra"],
            ["synth", "fm", "bank"],
            ["synth", "fm", "bank", "/tmp/a.wopl", "extra"],
            ["synth", "fm", "bank", "reset", "extra"],
        ] {
            await #expect(throws: ControlError.self) {
                _ = try await service.transport(args)
            }
        }
        #expect(settings.oplMode == .professional)
        #expect(settings.oplBankPath == nil)
    }

    @Test @MainActor func synthFluidSynthStatusDefaultsAndCapabilities() async throws {
        let (service, _, _) = try makeService()
        let dict = try #require(
            try await service.transport(["synth", "fluidsynth", "status"]) as? [String: Any])
        #expect(dict["proFX"] as? Bool == true)
        #expect(dict["generalUserMapping"] as? Bool == true)
        #expect(dict["active"] as? Bool == false)
        let capabilities = try #require(
            try await service.execute(["capabilities"]) as? [String: Any])
        let persistent = try #require(capabilities["persistentSettings"] as? [String])
        #expect(persistent.contains("synth fluidsynth profx"))
        #expect(persistent.contains("synth fluidsynth gu-mapping"))
        let commands = try #require(capabilities["commands"] as? [String])
        #expect(commands.contains("synth fluidsynth status"))
        #expect(commands.contains("synth fluidsynth profx on|off|toggle"))
        #expect(commands.contains("synth fluidsynth gu-mapping on|off|toggle"))
    }

    @Test @MainActor func synthFluidSynthTogglesPersistIndependently() async throws {
        let (service, vm, _) = try makeService()
        var dict = try #require(
            try await service.transport(["synth", "fluidsynth", "profx", "off"]) as? [String: Any])
        #expect(dict["proFX"] as? Bool == false)
        #expect(dict["generalUserMapping"] as? Bool == true)
        #expect(vm.settings.fluidProFXEnabled == false)
        #expect(vm.settings.fluidGeneralUserMappingEnabled == true)

        dict = try #require(
            try await service.transport(["synth", "fluidsynth", "profx", "toggle"])
                as? [String: Any])
        #expect(dict["proFX"] as? Bool == true)
        #expect(dict["generalUserMapping"] as? Bool == true)
        #expect(vm.settings.fluidProFXEnabled == true)
        #expect(vm.settings.fluidGeneralUserMappingEnabled == true)

        dict = try #require(
            try await service.transport(["synth", "fluidsynth", "gu-mapping", "off"])
                as? [String: Any])
        #expect(dict["proFX"] as? Bool == true)
        #expect(dict["generalUserMapping"] as? Bool == false)
        #expect(vm.settings.fluidProFXEnabled == true)
        #expect(vm.settings.fluidGeneralUserMappingEnabled == false)

        dict = try #require(
            try await service.transport(["synth", "fluidsynth", "gu-mapping", "toggle"])
                as? [String: Any])
        #expect(dict["proFX"] as? Bool == true)
        #expect(dict["generalUserMapping"] as? Bool == true)
        #expect(vm.settings.fluidProFXEnabled == true)
        #expect(vm.settings.fluidGeneralUserMappingEnabled == true)
    }

    @Test @MainActor func synthFluidSynthInvalidArgumentsReturnError() async throws {
        let (service, vm, _) = try makeService()
        for args in [
            ["synth", "fluidsynth"],
            ["synth", "fluidsynth", "bogus"],
            ["synth", "fluidsynth", "status", "extra"],
            ["synth", "fluidsynth", "profx"],
            ["synth", "fluidsynth", "profx", "maybe"],
            ["synth", "fluidsynth", "profx", "on", "extra"],
            ["synth", "fluidsynth", "gu-mapping"],
            ["synth", "fluidsynth", "gu-mapping", "yes"],
            ["synth", "fluidsynth", "gu-mapping", "off", "extra"],
        ] {
            let payload = try JSONSerialization.data(withJSONObject: args)
            let reply = await service.reply(to: payload)
            let json = try #require(
                try JSONSerialization.jsonObject(with: reply.data) as? [String: Any])
            #expect(json["ok"] as? Bool == false)
            let error = try #require(json["error"] as? [String: Any])
            #expect(error["code"] as? String == "invalid_arguments")
        }
        #expect(vm.settings.fluidProFXEnabled == true)
        #expect(vm.settings.fluidGeneralUserMappingEnabled == true)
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
        let frame = await service.telemetryDict()
        #expect(frame["loopMode"] as? String == "count:3")
        #expect(frame["repeatMode"] as? String == "off")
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
        #expect(status["lcdDots"] == nil)
        #expect(dict["lcdTitle"] as? String == "RETRO MUSIC PLAYER")
        #expect((dict["lcdDots"] as? [String])?.count == 2)
        #expect(status["spectrum"] == nil)
        #expect(status["notes"] == nil)
        #expect(status["channels"] == nil)
    }

    @Test @MainActor func telemetryWithLoadedSongCarriesNearbyNotes() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("telemetry.mid"))
        vm.lcdText = "夜の街 SC-88Pro"
        let frame = await service.telemetryDict()
        #expect(frame["lcdTitle"] as? String == vm.lcdText)
        #expect(frame["lcdSource"] as? String == vm.lcdSource)
        #expect(frame["lcdDots"] as? [String] == LCDDotRun.terminalRows("夜の街 SC-88Pro"))
        vm.lcdText = nil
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

    @Test @MainActor func monitorUsesScoreDestinationsEvenDuringRests() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("one-part.mid"))
        _ = try await service.transport(["channel", "mute", "1", "1"])
        _ = try await service.transport(["channel", "solo", "1", "10"])
        // Inject the fixture after every suspension point: the engine's 30 Hz
        // telemetry poll replaces `channels`/`channelOrder` wholesale on the
        // main actor, so a tick landing inside an `await` would swap the score
        // destinations mid-test (common once suites run in parallel). For the
        // same reason the monitor rows are read synchronously afterwards —
        // `channelRows(forMonitor: true)` is exactly what `telemetry`
        // serializes as `channels`.
        var used = liveSnapshot(program: 0, presetName: "Program 1")
        used.sourceChannels = [(0, 9)]
        var unused = liveSnapshot(program: 0, presetName: "Program 1", destination: 9)
        unused.sourceChannels = [(0, 0)]
        vm.channels = [used.key: used, unused.key: unused]
        vm.channelOrder = [unused.key, used.key]
        vm.settings.showEmptyChannels = false
        let rows = service.channelRows(forMonitor: true)
        #expect(rows.compactMap { $0["channel"] as? Int } == [10])
        #expect(rows.first?["destChannel"] as? Int == 1)
        #expect(rows.first?["soloed"] as? Bool == true)
        #expect(service.channelRows().compactMap { $0["channel"] as? Int } == [1, 10])
        vm.settings.showEmptyChannels = true
        let all = service.channelRows(forMonitor: true)
        #expect(all.compactMap { $0["channel"] as? Int } == [1, 10])
        #expect(all.first?["muted"] as? Bool == true)
    }

    @Test @MainActor func monitorSharesDestinationDetailsOnlyWithMappedSources() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("details.mid"))
        _ = try await service.transport(["channel", "mute", "1", "10"])
        vm.settings.showEmptyChannels = true
        var live = liveSnapshot(program: 0, presetName: "Piano")
        live.sourceChannels = [(0, 0), (0, 1)]
        live.presetOrigin = .soundFont("/private/Banks/Custom.sf2")
        live.effects = .init(reverbType: .plate, reverbSend: 40, eqEnabled: true)
        var plain = liveSnapshot(program: 1, presetName: "Organ", destination: 2)
        plain.sourceChannels = [(0, 2)]
        vm.channels = [live.key: live, plain.key: plain]
        vm.channelOrder = [live.key, plain.key]

        let data = try JSONSerialization.data(withJSONObject: service.channelRows(forMonitor: true))
        let rows = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(rows.compactMap { $0["channel"] as? Int } == [1, 2, 3, 10])
        let expected = ChannelEffects.rows(live).map { ["label": $0.label, "value": $0.value] }
        #expect(expected.count == 2)
        for row in rows.prefix(2) {
            #expect(row["customPreset"] as? String == "Custom.sf2")
            #expect(row["effects"] as? [[String: String]] == expected)
        }
        for row in rows.dropFirst(2) + service.channelRows() {
            #expect(row["customPreset"] == nil)
            #expect(row["effects"] == nil)
        }
    }

    @Test @MainActor func monitorOmitsDisabledEffectsAndPresetIndependently() throws {
        let (service, vm, _) = try makeService()
        var live = liveSnapshot(program: 0, presetName: "Piano")
        live.effects = .init(eqEnabled: true)
        vm.channelOrder = [live.key]
        vm.channels = [live.key: live]
        let active = try #require(service.channelRows(forMonitor: true).first)
        #expect(active["customPreset"] == nil)
        #expect(active["effects"] as? [[String: String]] == [["label": "EQ", "value": "GS"]])

        live.effects = .init()
        live.reverbSend = 40 // A raw controller request does not mean an effect is active.
        live.presetOrigin = .embeddedDLS
        vm.channels = [live.key: live]
        let disabled = try #require(service.channelRows(forMonitor: true).first)
        #expect(disabled["customPreset"] as? String == "DLS · RMI")
        #expect(disabled["effects"] == nil)
    }

    // The shared GUI/CLI staff-name rule (StaffState.displayName).
    @Test func displayNameMT32SongNameWinsEvenPaused() {
        let part = scorePart(
            program: 12, presetName: "ROM Patch", programNames: [12: "Song Timbre"])
        let live = liveSnapshot(program: 12, presetName: "ROM Patch")
        #expect(StaffState.displayName(part: part, live: live, playing: false) == "Song Timbre")
        for (raw, display) in [("HarpSC----", "HarpSC"), ("Timpani---", "Timpani"),
                               ("Honky-Tonk", "Honky-Tonk"), ("Synth-Bas-", "Synth-Bas-")] {
            let custom = scorePart(program: 12, presetName: raw, programNames: [12: raw])
            #expect(StaffState.displayName(part: custom, live: live, playing: true) == display)
            #expect(StaffState.displayName(part: custom, live: nil, playing: false) == display)
            #expect(custom.programNames[12] == raw)
        }
        // A program the song never named falls through to the part rules.
        let other = liveSnapshot(program: 13, presetName: "Other Patch")
        #expect(StaffState.displayName(part: part, live: other, playing: false) == "ROM Patch")
    }

    @Test func displayNameFallsBackToPartForGenericProgramNames() {
        // FM-style generic live names never replace the part name.
        let part = scorePart(program: 0, presetName: "Acoustic Grand Piano")
        let live = liveSnapshot(program: 0, presetName: "Program 1")
        #expect(
            StaffState.displayName(part: part, live: live, playing: true)
                == "Acoustic Grand Piano")
        #expect(
            StaffState.displayName(part: part, live: live, playing: false)
                == "Acoustic Grand Piano")
    }

    @Test func displayNamePausedMismatchKeepsPartPlayingUsesLive() {
        let part = scorePart(program: 0, presetName: "Acoustic Grand Piano")
        let live = liveSnapshot(program: 56, presetName: "Trumpet")
        #expect(
            StaffState.displayName(part: part, live: live, playing: false)
                == "Acoustic Grand Piano")
        #expect(StaffState.displayName(part: part, live: live, playing: true) == "Trumpet")
        // Paused with a matching program still trusts the live name.
        let match = liveSnapshot(program: 0, presetName: "Live Piano")
        #expect(StaffState.displayName(part: part, live: match, playing: false) == "Live Piano")
    }

    @Test func displayNameWithoutPartOrLive() {
        let live = liveSnapshot(program: 40, presetName: "Violin")
        #expect(StaffState.displayName(part: nil, live: live, playing: false) == "Violin")
        let part = scorePart(program: 40, presetName: "Violin (part)")
        #expect(StaffState.displayName(part: part, live: nil, playing: false) == "Violin (part)")
        #expect(
            StaffState.displayName(part: nil, live: nil, playing: false)
                == DesignTokens.Copy.unknownValue)
    }

    @Test @MainActor func channelListUsesGUIStaffDisplayName() async throws {
        let harness = try ControlQueueHarness()
        defer { harness.tearDown() }
        let (service, vm) = (harness.service, harness.player)
        await vm.load(url: try harness.song("staff-name.mid"))
        let segment = try #require(
            vm.scoreSnapshot?.segments.first { $0.index == vm.position.segment })
        let part = try #require(
            segment.timeline.parts.first { $0.destPort == 0 && $0.destChannel == 0 })
        // Both sources fan into dest ch 1; the live program (56) mismatches
        // the part program, and playback is paused.
        var snap = liveSnapshot(program: 56, presetName: "Trumpet")
        snap.sourceChannels = [(0, 0), (0, 5)]
        vm.channels = [snap.key: snap]
        vm.channelOrder = [snap.key]
        vm.transport.playbackState = .paused
        let pausedRows = service.channelRows()
        #expect(pausedRows.count == 2)
        #expect(pausedRows.map { $0["channel"] as? Int } == [1, 6])
        #expect(pausedRows.allSatisfy { $0["presetName"] as? String == part.presetName })
        vm.transport.playbackState = .playing
        let playingRows = service.channelRows()
        #expect(playingRows.allSatisfy { $0["presetName"] as? String == "Trumpet" })
    }
}
