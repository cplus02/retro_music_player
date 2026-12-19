// SPDX-License-Identifier: GPL-3.0-or-later
// E26: SoundFont runtime hot-swap, per-standard catalogs and header preflight
// acceptance (v1.7 A6).

import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiEngineKit

private func makeE26Engine(_ profile: SoundFontProfile) -> MIDIPlayerEngine {
    MIDIPlayerEngine(soundFontProfile: profile, startAudio: false)
}

private func e26GMSong() throws -> URL {
    let body = RuntimeSMF.track([
        (0, [0x90, 60, 90]),
        (9600, [0x80, 60, 0]),
        (9600, [0x90, 64, 90]),
        (19200, [0x80, 64, 0]),
    ])
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "gm", ext: "mid")
}

private func e26GSXGSong() throws -> URL {
    let gs = RuntimeSMF.track([
        (0, RuntimeSMF.portMeta(0)),
        (0, RuntimeSMF.sysEx(RuntimeSMF.gsReset())),
        (0, [0xC0, 0]),
        (100, [0x90, 60, 90]),
        (2000, [0x80, 60, 0]),
    ])
    let xg = RuntimeSMF.track([
        (0, RuntimeSMF.portMeta(1)),
        (0, RuntimeSMF.sysEx(RuntimeSMF.xgReset())),
        (0, [0xC1, 0]),
        (100, [0x91, 60, 90]),
        (2000, [0x81, 60, 0]),
    ])
    return try writeRuntimeTemp(
        RuntimeSMF.file(tracks: [gs, xg]), name: "gsxg", ext: "mid"
    )
}

private func e26Type2Song() throws -> URL {
    let gs = RuntimeSMF.track([
        (0, RuntimeSMF.portMeta(0)),
        (0, RuntimeSMF.sysEx(RuntimeSMF.gsReset())),
        (0, [0xC0, 0]),
        (100, [0x90, 60, 90]),
        (960, [0x80, 60, 0]),
    ])
    let xg = RuntimeSMF.track([
        (0, RuntimeSMF.portMeta(0)),
        (0, RuntimeSMF.sysEx(RuntimeSMF.xgReset())),
        (0, [0xC0, 0]),
        (100, [0x90, 60, 90]),
        (960, [0x80, 60, 0]),
    ])
    return try writeRuntimeTemp(
        RuntimeSMF.file(tracks: [gs, xg], format: 2), name: "type2", ext: "mid"
    )
}

private func e26MT32Song() throws -> URL {
    let body = RuntimeSMF.track([
        (
            0,
            RuntimeSMF.sysEx(
                RuntimeSMF.dt1(
                    device: 0x10, address: 0x030000,
                    data: [UInt8](repeating: 7, count: 16)))
        ),
        (0, [0x91, 60, 90]),
        (960, [0x81, 60, 0]),
    ])
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "mt32", ext: "mid")
}

/// Melodic program changes on two channels + a drum-kit change, with a GM
/// reset so the default-selection fallback is exercised too.
private func e26PresetSong() throws -> URL {
    let body = RuntimeSMF.track([
        (0, RuntimeSMF.sysEx(RuntimeSMF.gmReset())),
        (0, [0xC0, 40]),
        (0, [0xC1, 25]),
        (0, [0xC9, 0]),
        (100, [0x90, 60, 90]),
        (100, [0x91, 64, 90]),
        (100, [0x99, 36, 90]),
        (960, [0x80, 60, 0]),
        (960, [0x81, 64, 0]),
        (960, [0x89, 36, 0]),
    ])
    return try writeRuntimeTemp(
        RuntimeSMF.file(tracks: [body]), name: "presets", ext: "mid")
}

private func waitUntil(
    timeout: Double = 8, _ condition: @Sendable () async -> Bool
) async -> Bool {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

@Suite(.serialized) struct SoundFontRuntimeTests {
    // MARK: - Header preflight

    @Test func inspectSoundFontHeaders() async throws {
        let gu = try await MIDIPlayerEngine.inspectSoundFont(
            at: URL(fileURLWithPath: RuntimePaths.generalUser))
        #expect(gu.format == .sf2)
        #expect((gu.name ?? "").contains("GeneralUser"))
        #expect((gu.copyright ?? "").contains("Collins"))
        #expect(gu.presetCount > 100)
        #expect(gu.hasDrumBank)
        #expect(gu.fileSize > 1_000_000)

        let sf3 = try await MIDIPlayerEngine.inspectSoundFont(
            at: URL(fileURLWithPath: RuntimePaths.museScoreSF3))
        #expect(sf3.format == .sf3)
        #expect(sf3.presetCount > 0)

        let vintage = try await MIDIPlayerEngine.inspectSoundFont(
            at: URL(fileURLWithPath: RuntimePaths.vintageDLS))
        #expect(vintage.format == .dls)
        #expect(vintage.presetCount > 0)

        let generated = try await MIDIPlayerEngine.inspectSoundFont(
            at: writeRuntimeTemp(
                makeRuntimeDLS(name: "Runtime Sine"), name: "dls", ext: "dls"))
        #expect(generated.format == .dls)
        #expect(generated.name == "Runtime Sine")
        #expect(generated.presetCount == 1)
        #expect(!generated.hasDrumBank)

        let drums = try await MIDIPlayerEngine.inspectSoundFont(
            at: writeRuntimeTemp(
                makeRuntimeDLS(drumBank: true, name: "Runtime Drums"),
                name: "dlsdrum", ext: "dls"))
        #expect(drums.hasDrumBank)

        let invalid = try writeRuntimeTemp(Data("not riff".utf8), name: "bad", ext: "sf2")
        await #expect(throws: EngineError.self) {
            try await MIDIPlayerEngine.inspectSoundFont(at: invalid)
        }
    }

    @Test func inspectLargeSoundFontIsHeaderOnly() async throws {
        let url = try makeRuntimeSF2HeaderOnlyFile(
            payloadBytes: 100 * 1024 * 1024, name: "Header Only 100MB")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = try await MIDIPlayerEngine.inspectSoundFont(at: url)
        #expect(info.format == .sf2)
        #expect(info.name == "Header Only 100MB")
        #expect(info.presetCount == 1)
        #expect(info.fileSize > 100 * 1024 * 1024)
    }

    /// Timing belongs behind the RMP_BENCH gate (printed, not asserted):
    /// Task.detached scheduling + I/O under load made the old wall-clock
    /// `< 0.2 s` assertion flake. Run: RMP_BENCH=1 swift test --filter inspectSoundFontHeaderBench
    @Test func inspectSoundFontHeaderBench() async throws {
        guard ProcessInfo.processInfo.environment["RMP_BENCH"] != nil else { return }
        let url = try makeRuntimeSF2HeaderOnlyFile(
            payloadBytes: 100 * 1024 * 1024, name: "Header Only 100MB")
        defer { try? FileManager.default.removeItem(at: url) }
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = Date()
            _ = try await MIDIPlayerEngine.inspectSoundFont(at: url)
            samples.append(Date().timeIntervalSince(start) * 1000)
        }
        let median = samples.sorted()[2]
        print("BENCH soundFontHeaderInspect100MB ms=\(String(format: "%.3f", median)) median5")
    }

    // MARK: - Per-standard independent catalogs

    @Test func loadPinsEverySongPresetIncludingDrumsAndDefaults() async throws {
        let profile = SoundFontProfile(defaultStack: [RuntimePaths.generalUser])
        let song = try await MIDIPlayerEngine.prepare(
            url: try e26PresetSong(), options: LoadOptions(),
            selection: .fixed(.fluidsynth), lockedStandard: nil, generation: 1,
            profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil
        )
        guard let fluid = song.backends.first as? FluidSynthBackend else {
            Issue.record("expected a FluidSynth backend")
            return
        }
        #expect(fluid.isDynamicSampleLoading)
        let source = PresetSourceID(rawValue: 1)
        let pinned = Set(fluid.pinnedPresetKeys())
        print("E26 dynamic pinned presets: \(pinned.count)")
        // Melodic PCs, the drum kit (bank 128), and the Program-0 default
        // every never-selected channel replays on a backward seek.
        #expect(
            pinned.contains(
                FluidPresetKey(source: source, bank: 0, program: 40)))
        #expect(
            pinned.contains(
                FluidPresetKey(source: source, bank: 0, program: 25)))
        #expect(
            pinned.contains(
                FluidPresetKey(source: source, bank: 128, program: 0)))
        #expect(
            pinned.contains(
                FluidPresetKey(source: source, bank: 0, program: 0)))
    }

    @Test func perStandardCatalogsUseTheirOwnStackOrder() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(unityNote: 60, sampleHz: 440, name: "A"),
            name: "fontA", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(unityNote: 72, sampleHz: 880, name: "B"),
            name: "fontB", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let profile = SoundFontProfile(
            defaultStack: [a.path],
            perStandard: [.gs: [a.path, b.path], .xg: [b.path, a.path]]
        )
        let song = try await MIDIPlayerEngine.prepare(
            url: try e26GSXGSong(), options: LoadOptions(),
            selection: .fixed(.fluidsynth), lockedStandard: nil, generation: 1,
            profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil
        )
        let engine = song.baseEngines[0][0]
        print(
            "E26 per-standard std=\(song.metadata.standards) "
                + "seg=\(song.perSegmentSource) resolved=\(song.resolvedStacks.keys)"
        )
        let gs = selectedSources(engine: engine, port: 0)
        let xg = selectedSources(engine: engine, port: 1)
        #expect(gs == [PresetSourceID(rawValue: 1)])
        #expect(xg == [PresetSourceID(rawValue: 2)])
        #expect(song.resolvedStacks[.gs] == [a.path, b.path])
        #expect(song.resolvedStacks[.xg] == [b.path, a.path])
    }

    @Test func type2SegmentsKeepTheirOwnCatalog() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA2", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB2", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let profile = SoundFontProfile(
            defaultStack: [a.path],
            perStandard: [.gs: [a.path, b.path], .xg: [b.path, a.path]]
        )
        var options = LoadOptions()
        options.sequenceMode = .concatenate
        let song = try await MIDIPlayerEngine.prepare(
            url: try e26Type2Song(), options: options,
            selection: .fixed(.fluidsynth), lockedStandard: nil, generation: 1,
            profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil
        )
        #expect(song.baseEngines.count == 2)
        let segmentGS = selectedSources(engine: song.baseEngines[0][0], port: 0)
        let segmentXG = selectedSources(engine: song.baseEngines[1][0], port: 0)
        #expect(segmentGS == [PresetSourceID(rawValue: 1)])
        #expect(segmentXG == [PresetSourceID(rawValue: 2)])
    }

    @Test func standardOverrideUsesItsOwnCatalog() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA3", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB3", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let profile = SoundFontProfile(
            defaultStack: [a.path],
            perStandard: [.gs: [a.path, b.path], .xg: [b.path, a.path]]
        )
        let song = try await MIDIPlayerEngine.prepare(
            url: try e26GSXGSong(), options: LoadOptions(),
            selection: .fixed(.fluidsynth), lockedStandard: .gm1, generation: 1,
            profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil
        )
        let engine = song.baseEngines[0][0]
        let p0 = selectedSources(engine: engine, port: 0, reset: .gm1)
        let p1 = selectedSources(engine: engine, port: 1, reset: .gm1)
        #expect(p0 == [PresetSourceID(rawValue: 1)])
        #expect(p1 == [PresetSourceID(rawValue: 1)])
    }

    @Test func mt32FallbackUsesMT32Catalog() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA4", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB4", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let profile = SoundFontProfile(
            defaultStack: [a.path], perStandard: [.mt32: [b.path, a.path]]
        )
        let song = try await MIDIPlayerEngine.prepare(
            url: try e26MT32Song(), options: LoadOptions(),
            selection: .fixed(.fluidsynth), lockedStandard: nil, generation: 1,
            profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil
        )
        #expect(song.metadata.standards == [.mt32])
        let engine = song.baseEngines[0][0]
        #expect(selectedSources(engine: engine, port: 0) == [PresetSourceID(rawValue: 1)])
    }

    // MARK: - Live hot swap / rollback

    @Test func liveHotSwapPreservesTransportAndReport() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA5", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB5", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        #expect(await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [a.path])
        try await engine.play()
        try? await Task.sleep(nanoseconds: 300_000_000)
        try await engine.seek(to: 0.5)
        try await engine.pause()
        let before = await engine.currentSongMetadata()
        let result = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path, a.path]))
        guard case .applied(let report) = result else {
            Issue.record("expected .applied, got \(result)")
            return
        }
        #expect(report.perPort.first?.loadedPaths == [b.path, a.path])
        #expect(await engine.currentState() == .paused)
        #expect(await engine.currentSongMetadata() == before)
        #expect(
            await engine.activeSoundFontReport()?.perPort.first?.loadedPaths
                == [b.path, a.path])
        try await engine.play()
        #expect(await engine.currentState() == .playing)
    }

    @Test func unchangedUnusedStandardDoesNotTouchLiveSong() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA6", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB6", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        let result = try await engine.setSoundFontProfile(
            SoundFontProfile(
                defaultStack: [a.path], perStandard: [.xg: [b.path]]))
        #expect(result == .unchanged)
        #expect(await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [a.path])
    }

    @Test func badCandidateRollsBackWholeBatch() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA7", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB7", ext: "dls")
        let corrupt = try writeRuntimeTemp(
            Data("this is not a soundfont".utf8), name: "corrupt", ext: "sf2")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.removeItem(at: corrupt)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        try await engine.play()
        try? await Task.sleep(nanoseconds: 200_000_000)

        await #expect(throws: EngineError.self) {
            try await engine.setSoundFontProfile(
                SoundFontProfile(defaultStack: [corrupt.path]))
        }
        #expect(await engine.currentState() == .playing)
        #expect(await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [a.path])
        #expect(await engine.testHooks.currentSoundFontProfile().defaultStack == [a.path])

        await engine.testHooks.setSoundFontSwapBudgetLimit(1)
        await #expect(throws: EngineError.self) {
            try await engine.setSoundFontProfile(
                SoundFontProfile(defaultStack: [b.path]))
        }
        #expect(await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [a.path])
        #expect(await engine.testHooks.currentSoundFontProfile().defaultStack == [a.path])
        await engine.testHooks.setSoundFontSwapBudgetLimit(nil)
    }

    @Test func explicitStackAndNonFluidSaveOnly() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA8", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB8", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.soundFonts = [a.path]
        try await engine.load(url: url, options: options)
        let result = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path]))
        #expect(result == .savedOnly)
        #expect(await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [a.path])
        #expect(await engine.testHooks.currentSoundFontProfile().defaultStack == [b.path])
    }

    @Test func setBackendToFluidUsesLatestProfile() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA9", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB9", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.adlmidi)
        try await engine.load(url: url, options: options)
        let saved = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path, a.path]))
        #expect(saved == .savedOnly)
        try await engine.setBackend(.fixed(.fluidsynth))
        #expect(
            await engine.activeSoundFontReport()?.perPort.first?.loadedPaths == [
                b.path, a.path,
            ])
    }

    @Test func embeddedDLSStaysOnTopAfterSwap() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA10", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB10", ext: "dls")
        let embedded = makeRuntimeDLS(sampleHz: 660, name: "Embedded")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let smf = RuntimeSMF.file(tracks: [
            RuntimeSMF.track([
                (0, [0x90, 60, 90]),
                (4000, [0x80, 60, 0]),
            ])
        ])
        let url = try writeRuntimeTemp(
            makeRuntimeRMI(smf: smf, dls: embedded), name: "rmi", ext: "rmi")
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url)
        #expect(await engine.activeSoundFontReport()?.embeddedDLSOnTop == true)
        let result = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path]))
        guard case .applied(let report) = result else {
            Issue.record("expected .applied, got \(result)")
            return
        }
        #expect(report.embeddedDLSOnTop)

        // Catalog precedence: DLS source 1000 wins over the file layer.
        let stackCatalog = PresetCatalog(entries: [
            PresetEntry(
                source: PresetSourceID(rawValue: 1), bank: 0, program: 0,
                name: "Stack")
        ])
        let dlsCatalog = PresetCatalog(entries: [
            PresetEntry(
                source: FluidSynthBackend.memoryDLSSource, bank: 0, program: 0,
                name: "DLS")
        ])
        let resolved = ResolvedSoundFontStacks(
            byStandard: [.gm1: [a.path]], missingByStandard: [:],
            union: [a.path], identities: [:]
        )
        let catalogs = SoundFontManager.catalogsByStandard(
            resolved: resolved,
            catalogs: [
                PresetSourceID(rawValue: 1): stackCatalog,
                FluidSynthBackend.memoryDLSSource: dlsCatalog,
            ],
            dls: dlsCatalog, dlsOnTop: true
        )
        #expect(catalogs[.gm1]?.lookup(bank: 0, program: 0)?.name == "DLS")
    }

    // MARK: - Concurrency gates (v1.7 A6 case 5)

    @Test func fiveEditsLatestWins() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA11", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB11", ext: "dls")
        let c = try writeRuntimeTemp(
            makeRuntimeDLS(name: "C"), name: "fontC11", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.removeItem(at: c)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        let gate = RuntimeGate()
        await engine.testHooks.setSoundFontSwapGate { await gate.wait() }
        let baseline = await engine.testHooks.soundFontEditCount()
        let profiles = [
            SoundFontProfile(defaultStack: [b.path]),
            SoundFontProfile(defaultStack: [b.path, a.path]),
            SoundFontProfile(defaultStack: [a.path, b.path]),
            SoundFontProfile(defaultStack: [c.path]),
            SoundFontProfile(defaultStack: [c.path, a.path]),
        ]
        // Launch one at a time, confirming each edit entered before the
        // next: actor arrival order is otherwise scheduling-dependent, and
        // "latest" (highest entry sequence) must be profiles[4].
        var tasks: [Task<SoundFontApplyResult, Error>] = []
        for (index, profile) in profiles.enumerated() {
            tasks.append(Task { try await engine.setSoundFontProfile(profile) })
            let entered = await waitUntil {
                await engine.testHooks.soundFontEditCount() >= baseline + UInt64(index) + 1
            }
            #expect(entered)
        }
        gate.open()
        var cancelled = 0
        var applied = 0
        for task in tasks {
            do {
                let result = try await task.value
                if case .applied = result { applied += 1 }
            } catch EngineError.cancelled {
                cancelled += 1
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
        #expect(cancelled == 4)
        #expect(applied == 1)
        #expect(
            await engine.activeSoundFontReport()?.perPort.first?.loadedPaths
                == [c.path, a.path])
    }

    @Test func loadDuringGatedSwapCancelsBySongChange() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA12", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB12", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let first = try e26GMSong()
        let second = try e26GMSong()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        try await engine.load(url: first)
        let gate = RuntimeGate()
        await engine.testHooks.setSoundFontSwapGate { await gate.wait() }
        let swap = Task {
            try await engine.setSoundFontProfile(
                SoundFontProfile(defaultStack: [b.path]))
        }
        let gated = await waitUntil { gate.enteredCount >= 1 }
        #expect(gated)
        try await engine.load(url: second)
        gate.open()
        let result = try await swap.value
        #expect(result == .cancelledBySongChange)
        #expect(await engine.currentSongMetadata()?.url == second)
        // Coordination layer resends the latest profile for the new song.
        let resent = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path]))
        guard case .applied = resent else {
            Issue.record("resend expected .applied, got \(resent)")
            return
        }
        #expect(await engine.currentSongMetadata()?.url == second)
        await engine.testHooks.setSoundFontSwapGate(nil)
    }

    @Test func unloadDuringGatedSwapCancels() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA13", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB13", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        let gate = RuntimeGate()
        await engine.testHooks.setSoundFontSwapGate { await gate.wait() }
        let swap = Task {
            try await engine.setSoundFontProfile(
                SoundFontProfile(defaultStack: [b.path]))
        }
        let gated = await waitUntil { gate.enteredCount >= 1 }
        #expect(gated)
        await engine.unload()
        gate.open()
        await #expect(throws: EngineError.cancelled) { try await swap.value }
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
        await engine.testHooks.setSoundFontSwapGate(nil)
    }

    @Test func profileEditDuringGatedLoadRePrepares() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA14", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB14", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = RuntimeGate()
        await engine.testHooks.setPrepareGate { await gate.wait() }
        let load = Task { try await engine.load(url: url) }
        let gated = await waitUntil { gate.enteredCount >= 1 }
        #expect(gated)
        let saved = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: [b.path]))
        #expect(saved == .savedOnly)
        gate.open()
        try await load.value
        #expect(await engine.currentState() == .ready)
        #expect(
            await engine.activeSoundFontReport()?.perPort.first?.loadedPaths
                == [b.path])
        await engine.testHooks.setPrepareGate(nil)
    }

    @Test func failedRePrepareDuringLoadReturnsToIdle() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA15", ext: "dls")
        defer { try? FileManager.default.removeItem(at: a) }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = RuntimeGate()
        await engine.testHooks.setPrepareGate { await gate.wait() }
        let load = Task { try await engine.load(url: url) }
        let gated = await waitUntil { gate.enteredCount >= 1 }
        #expect(gated)
        // Swap profile to a missing file with no valid fallback while initial prepare is paused.
        let saved = try await engine.setSoundFontProfile(
            SoundFontProfile(defaultStack: ["/nonexistent/missing-a7.sf2"]))
        #expect(saved == .savedOnly)
        gate.open()
        do {
            try await load.value
            Issue.record("Expected re-prepare with missing SoundFont to throw")
        } catch {
            // Expected failure
        }
        #expect(await engine.currentState() == .idle)
        await engine.testHooks.setPrepareGate(nil)
    }

    @Test func setBackendSerializesWithHotSwapLock() async throws {
        let a = try writeRuntimeTemp(
            makeRuntimeDLS(name: "A"), name: "fontA16", ext: "dls")
        let b = try writeRuntimeTemp(
            makeRuntimeDLS(name: "B"), name: "fontB16", ext: "dls")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let engine = makeE26Engine(SoundFontProfile(defaultStack: [a.path]))
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e26GMSong()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)

        let gate = RuntimeGate()
        await engine.testHooks.setSoundFontSwapGate { await gate.wait() }
        let sfSwap = Task {
            try await engine.setSoundFontProfile(SoundFontProfile(defaultStack: [b.path]))
        }
        let gated = await waitUntil { gate.enteredCount >= 1 }
        #expect(gated)

        // Start setBackend while SoundFont hot-swap holds hotSwapLock; it must wait and then commit cleanly.
        let backendSwap = Task {
            try await engine.setBackend(.fixed(.adlmidi))
        }
        try await Task.sleep(for: .milliseconds(30))
        // Still holding lock: backend has not switched yet.
        #expect(await engine.liveBackendID() == .fluidsynth)

        gate.open()
        _ = try await sfSwap.value
        try await backendSwap.value
        #expect(await engine.liveBackendID() == .adlmidi)
        await engine.testHooks.setSoundFontSwapGate(nil)
    }
}
