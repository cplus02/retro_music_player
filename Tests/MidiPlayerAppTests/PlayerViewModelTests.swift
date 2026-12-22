// SPDX-License-Identifier: GPL-3.0-or-later
// U04: ViewModel pure-logic acceptance — vocab, interpolation, telemetry
// diff-merge, bar/meter lookup. No engine instance (fast, deterministic).
import Foundation
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiPlayerAppKit

func makeSnap(
    backend: BackendID = .fluidsynth, port: UInt8 = 0, channel: UInt8 = 0,
    program: UInt8 = 0, peak: Float = 0
) -> ChannelTelemetrySnapshot {
    ChannelTelemetrySnapshot(
        key: DestinationKey(backend: backend, destPort: port, destChannel: channel),
        program: program, bankMSB: 0, bankLSB: 0, isDrum: false,
        activeMaskLo: 0, activeMaskHi: 0, volume: 100, pan: 64,
        reverbSend: 40, chorusSend: 0, pitchBend: 8192, lastFallback: nil,
        peakL: peak, peakR: peak, presetName: "Piano",
        sourceChannels: [(port, channel)]
    )
}

@Suite(TraditionalChinese()) struct PlayerViewModelLogicTests {
    /// Polls `condition` until true or `timeout` seconds pass.
    @MainActor private func wait(
        _ timeout: TimeInterval, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    @Test @MainActor func autoAdvanceStopsWhenRepeatQueueIsMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-advance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("playlists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        player.queueCoordinator.appendToQueue(urls: [
            root.appendingPathComponent("missing1.mid"),
            root.appendingPathComponent("missing2.mid"),
        ])
        player.queueCoordinator.queue.play(at: 0)
        player.queueCoordinator.cycleQueueRepeat()  // all
        await player.queueCoordinator.autoAdvance()
        #expect(player.toasts.toasts.contains { $0.text.contains("找不到") })
        player.queueCoordinator.cycleQueueRepeat()  // one
        await player.queueCoordinator.autoAdvance()
        #expect(player.toasts.toasts.contains { $0.text.contains("找不到") })
    }
    @Test func standardVocab() {
        #expect(displayName(for: MIDIStandard.gm1) == "GM")
        #expect(displayName(for: MIDIStandard.gm2) == "GM2")
        #expect(displayName(for: MIDIStandard.gs) == "GS")
        #expect(displayName(for: MIDIStandard.xg) == "XG")
        #expect(displayName(for: MIDIStandard.mt32) == "MT-32")
    }

    @Test func primaryBackendUsesLocalizedOrderAcrossRepeatedDestinations() throws {
        let keys = [makeSnap().key, makeSnap(channel: 1).key, makeSnap(backend: .ymf262).key]
        #expect(primaryBackend(in: [DestinationKey]()) == nil)
        for order in [keys, Array(keys.reversed())] {
            let result = try #require(primaryBackend(in: order))
            #expect(result.name == order.map { displayName(for: $0.backend) }.min())
            #expect(result.id == .ymf262)
        }
    }

    @Test func backendVocab() {
        #expect(displayName(for: BackendID.fluidsynth) == "GM/GS 音源")
        #expect(displayName(for: BackendID.ymf262) == "FM 音源")
        #expect(displayName(for: BackendID.mt32) == "MT-32 音源")
        #expect(displayName(for: BackendID.opna) == "PC-98 音源")
        #expect(displayName(for: BackendID.audiounit) == "系統內建音源")
        #expect(displayName(for: BackendID.coremidi) == "外部 MIDI 裝置")
    }

    @Test @MainActor func loadedSongUsesCurrentROMPreference() async throws {
        let suite = "midi-player-rom-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore(defaults: defaults)
        settings.mt32ROMDirectory = directory
        settings.mt32MachineID = "old-selection"
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }
        let library = MT32ROMLibrary(
            directory: directory.appendingPathComponent("managed", isDirectory: true))
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: directory.appendingPathComponent("lists")),
            romLibrary: library)
        let track: [UInt8] =
            [0, 0xf0, 25, 0x41, 0x10, 0x16, 0x12, 0x03, 0, 0]
            + Array(repeating: 7, count: 16)
            + [13, 0xf7, 0, 0x91, 60, 90, 0x83, 0x60, 0x81, 60, 0, 0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let song = directory.appendingPathComponent("song.mid")
        try midi.write(to: song)
        await player.load(url: song)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        await engine.setMT32ROM(directory: directory, machineID: "new-selection")
        #expect(
            await engine.activeMT32ROMReport()
                == .fallbackMapping(requestedMachineID: "new-selection"))
    }

    /// FM mode switch on a loaded fixed-FM song rebuilds the backend in
    /// place: the song, backend selection and persisted mode all survive,
    /// and a rapid back-and-forth toggle ends on the last choice.
    @Test @MainActor func oplModeSwitchOnLoadedFMRebuildsInPlace() async throws {
        let suite = "midi-player-oplmode-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore(defaults: defaults)
        settings.backendSelection = .fixed(.ymf262)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: directory.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: directory.appendingPathComponent("roms")))
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let song = directory.appendingPathComponent("song.mid")
        try midi.write(to: song)
        await player.load(url: song)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        #expect(player.backendSelection == .fixed(.ymf262))
        await player.setOplMode(.original)
        #expect(settings.oplMode == .original)
        #expect(player.hasSong)
        #expect(player.backendSelection == .fixed(.ymf262))
        #expect(!player.backendChanging)
        // Rapid toggle back: last choice wins, song still loaded.
        await player.setOplMode(.professional)
        #expect(settings.oplMode == .professional)
        #expect(player.hasSong)
        #expect(player.backendSelection == .fixed(.ymf262))
    }

    /// Without a fixed FM backend, a mode switch only persists (and is
    /// pushed stored-only): no rebuild, no session reset.
    @Test @MainActor func oplModeSwitchWithoutFixedFMOnlyPersists() async throws {
        let suite = "midi-player-oplmode-plain-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(engine: engine, settings: settings)
        await player.setOplMode(.original)
        #expect(settings.oplMode == .original)
        #expect(player.backendSelection == .automatic)
        #expect(!player.backendChanging)
        #expect(!player.hasSong)
    }

    /// A session-only FM choice (control surface) must survive a mode
    /// switch: the mode path must not persist the backend selection or
    /// clear the session override.
    @Test @MainActor func oplModeSwitchKeepsSessionBackendSelection() async throws {
        let suite = "midi-player-oplmode-session-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: directory.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: directory.appendingPathComponent("roms")))
        let applied = try await player.setSessionBackend(.fixed(.ymf262))
        #expect(applied)
        #expect(player.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == .automatic)
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let song = directory.appendingPathComponent("song.mid")
        try midi.write(to: song)
        await player.load(url: song)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        await player.setOplMode(.original)
        #expect(settings.oplMode == .original)
        #expect(player.hasSong)
        #expect(player.backendSelection == .fixed(.ymf262))
        #expect(player.sessionBackendSelection == .fixed(.ymf262))
        #expect(settings.backendSelection == .automatic)
        #expect(!player.oplModeChanging)
    }

    /// 播放中拉進度條（seek）之後，頻道遙測必須繼續流通，總譜燈號才會再亮。
    @Test @MainActor func seekWhilePlayingKeepsChannelTelemetryFlowing() async throws {
        let suite = "midi-player-seek-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        // About real time (10 ms blocks), so the song is still playing at the seek.
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { pump.cancel() }
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: directory.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: directory.appendingPathComponent("roms")))
        // Channel 0, 480 ticks per quarter: a fresh 0.5 s note every half second.
        var track: [UInt8] = []
        for _ in 0..<12 {
            track += [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0]
        }
        track += [0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let song = directory.appendingPathComponent("song.mid")
        try midi.write(to: song)
        await player.load(url: song)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        await player.transport.play()
        let sounding: @MainActor () -> Bool = {
            player.channels.values.contains { $0.activeMaskLo != 0 || $0.activeMaskHi != 0 }
        }
        #expect(await wait(5, sounding), "播放後應收到發聲頻道")
        await player.transport.seek(to: 1)  // a note starts exactly on this beat
        #expect(await wait(2, sounding), "播放中 seek 後頻道遙測應繼續流通")
    }

    @Test func interpolationGlidesAndClamps() {
        let base = Date(timeIntervalSinceReferenceDate: 1000)
        #expect(
            interpolatedSeconds(
                base: 10, baseDate: base,
                now: Date(timeIntervalSinceReferenceDate: 1001),
                tempoScale: 1, duration: 100
            ) == 11)
        #expect(
            interpolatedSeconds(
                base: 10, baseDate: base,
                now: Date(timeIntervalSinceReferenceDate: 1001),
                tempoScale: 2, duration: 100
            ) == 12)  // 1.0x song time runs 2x at double tempo
        #expect(
            interpolatedSeconds(
                base: 99, baseDate: base,
                now: Date(timeIntervalSinceReferenceDate: 1010),
                tempoScale: 1, duration: 100
            ) == 100)  // clamped to duration
        #expect(
            interpolatedSeconds(
                base: 10, baseDate: base,
                now: Date(timeIntervalSinceReferenceDate: 999),
                tempoScale: 1, duration: 100
            ) == 9)  // wall-clock wobble self-corrects on the next poll
    }

    @Test func blendSlewsWithinThresholdAndSnapsBeyond() {
        // Within ±0.25 s: only 35% of the error is corrected this frame.
        var c = blendedPosition(predicted: 10, target: 10.2)
        #expect(c.blended && c.value == 10 + 0.2 * 0.35)
        c = blendedPosition(predicted: 10, target: 9.8)
        #expect(c.blended && c.value == 10 - 0.2 * 0.35)
        // The boundary itself still blends.
        c = blendedPosition(predicted: 10, target: 10.25)
        #expect(c.blended && c.value == 10 + 0.25 * 0.35)
        // Beyond the threshold (seek/loop-scale): snap to the target.
        c = blendedPosition(predicted: 10, target: 10.2501)
        #expect(!c.blended && c.value == 10.2501)
        c = blendedPosition(predicted: 10, target: 4)
        #expect(!c.blended && c.value == 4)
    }

    @Test func blendConvergesAndTracksRampWithoutSnap() {
        // Fixed target inside the threshold: residual decays by ×0.65/frame.
        var value = 4.9
        for _ in 0..<10 {
            let c = blendedPosition(predicted: value, target: 5)
            #expect(c.blended)
            value = c.value
        }
        #expect(abs(5 - value) < 0.002)
        // Ramp with a per-frame poll step: the predicted value advances by
        // the frame interval each tick and the poll lands one step ahead;
        // the blend must hold a bounded steady-state lag and never snap.
        value = 0
        var target = 0.0
        let frameDt = 1.0 / 30
        let step = 0.010
        for _ in 0..<300 {
            target += frameDt + step
            let predicted = value + frameDt
            let c = blendedPosition(predicted: predicted, target: target)
            #expect(c.blended)
            value = c.value
        }
        let lag = target - value
        #expect(lag > 0 && lag < 0.025)  // steady state ≈ step × 0.65 / 0.35
    }

    @Test func telemetryDiffMerge() {
        let a0 = makeSnap(channel: 0, program: 0)
        let b0 = makeSnap(channel: 1, program: 5)
        var merged = mergedTelemetry(current: [:], incoming: [a0, b0])
        #expect(merged.changed && merged.merged.count == 2)
        // Identical re-delivery: no change, no redraw.
        merged = mergedTelemetry(current: merged.merged, incoming: [a0, b0])
        #expect(!merged.changed)
        // One entry changes: merge keeps the other intact.
        let b1 = makeSnap(channel: 1, program: 6)
        merged = mergedTelemetry(current: merged.merged, incoming: [a0, b1])
        #expect(merged.changed)
        #expect(merged.merged[b1.key]?.program == 6)
        #expect(merged.merged[a0.key]?.program == 0)
        // Vanished entries drop.
        merged = mergedTelemetry(current: merged.merged, incoming: [b1])
        #expect(merged.changed && merged.merged.count == 1)
    }

    @Test func barAndMeterLookup() {
        let timeline = ScoreTimeline(
            parts: [], notesByMeasure: [], totalMeasures: 4,
            timeSigChanges: [
                ScoreTimeline.SigChange(measure: 1, numerator: 4, denominator: 4),
                ScoreTimeline.SigChange(measure: 3, numerator: 3, denominator: 4),
            ]
        )
        let snapshot = ScoreTimelineSnapshot(segments: [
            ScoreTimelineSnapshot.Segment(
                index: 0, timeline: timeline,
                measures: [
                    MeasureBoundary(tick: 0, seconds: 0),
                    MeasureBoundary(tick: 480, seconds: 0.5),
                    MeasureBoundary(tick: 960, seconds: 1.0),
                    MeasureBoundary(tick: 1440, seconds: 1.5),
                ]
            )
        ])
        #expect(barAndMeter(tick: 0, snapshot: snapshot, segment: 0) == (1, "4/4"))
        #expect(
            barAndMeter(tick: 1000, snapshot: snapshot, segment: 0) == (3, "3/4"))
        #expect(barAndMeter(tick: 0, snapshot: nil, segment: 0) == (nil, nil))
        #expect(barAndMeter(tick: 0, snapshot: snapshot, segment: 9) == (nil, nil))
    }
}
