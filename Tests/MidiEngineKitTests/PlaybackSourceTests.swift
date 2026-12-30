// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song LoadOptions.playbackSource: exact emu88/MT-32 model override,
// rebuild fidelity, fallback to the original routing, and the typed
// report the App reads after load. No ROM files are installed: a fake
// emu88 factory records the requested model, and the MT-32 fake stands
// in for the emulator (its synthetic set carries the requested machine).

import Foundation
import MidiAudio
import MidiBackends
import MidiEngineCore
@testable import MidiEngineKit
import Synchronization
import Testing

private final class Emu88ModelBox: @unchecked Sendable {
    private let models = Mutex<[String?]>([])
    private let gm2Flags = Mutex<[Bool]>([])
    func record(_ modelID: String?) { models.withLock { $0.append(modelID) } }
    func recordGM2(_ requiresGM2: Bool) { gm2Flags.withLock { $0.append(requiresGM2) } }
    var all: [String?] { models.withLock { $0 } }
    var gm2: [Bool] { gm2Flags.withLock { $0 } }
}

/// Records every emu88 build's exact model; fails builds for chosen
/// models (or the global model) to exercise the fallback path.
private struct PlaybackRoutingFactory: BackendFactory {
    var box: Emu88ModelBox
    var emu88Available = true
    var emu88SupportsGM2 = false
    var failExactModels: [String] = []
    var failGlobalModel = false

    var hasInjectedMT32Emulator: Bool { false }

    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend {
        guard target == .emu88 else {
            return try LiveBackendFactory().build(target, context: context)
        }
        box.record(context.emu88ModelID)
        box.recordGM2(context.requiresGM2)
        // Mirror the real factory: RolandROMs.resolve drops a non-GM2
        // exact model when GM2 is required (sc8850/sc8820 only).
        if context.requiresGM2, let model = context.emu88ModelID,
            !RolandROMs.supportsGM2(model)
        {
            throw EngineError.romUnavailable
        }
        if let model = context.emu88ModelID, failExactModels.contains(model) {
            throw EngineError.backendInitFailed("injected exact-model failure")
        }
        if context.emu88ModelID == nil, failGlobalModel {
            throw EngineError.backendInitFailed("injected global-model failure")
        }
        var built = try LiveBackendFactory().build(.ymf262, context: context)
        built.resolvedID = .emu88
        return built
    }
}

private let playbackFallbackProfile = SoundFontProfile(
    defaultStack: [RuntimePaths.generalUser], isDefaultStack: true)

private func playbackPrepareSong(
    factory: PlaybackRoutingFactory = PlaybackRoutingFactory(box: Emu88ModelBox()),
    selection: BackendSelection = .automatic, options: LoadOptions = LoadOptions()
) throws -> ActiveSong {
    let smf = RuntimeSMF.file(tracks: [RuntimeSMF.track([
        (1, [0x90, 60, 100]), (480, [0x80, 60, 0]),
    ])])
    let url = try writeRuntimeTemp(smf, name: "playback-source", ext: "mid")
    defer { try? FileManager.default.removeItem(at: url) }
    return try SongPreparer.prepareSong(
        url: url, options: options, selection: selection, lockedStandard: nil, generation: 0,
        profile: playbackFallbackProfile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
        liveCatalogs: nil, liveDLS: nil, backendFactory: factory)
}

private func playbackMT32Song() throws -> URL {
    let body = RuntimeSMF.track([
        (
            0,
            RuntimeSMF.sysEx(
                RuntimeSMF.dt1(
                    device: 0x10, address: 0x030000,
                    data: [UInt8](repeating: 7, count: 16)))
        ),
        (0, [0x91, 60, 90]),
        (9600, [0x81, 60, 0]),
    ])
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "playback-mt32", ext: "mid")
}

@Test func playbackSourceParsing() {
    #expect(PlaybackSourceRequest.parse(nil) == .none)
    #expect(PlaybackSourceRequest.parse("fluidsynth") == .backend(.fluidsynth))
    #expect(PlaybackSourceRequest.parse("EMU88") == .backend(.emu88))
    #expect(PlaybackSourceRequest.parse(" emu88:sc55mkii ") == .emu88(modelID: "sc55mkii"))
    #expect(PlaybackSourceRequest.parse("mt32:cm32l_1_02") == .mt32(machineID: "cm32l_1_02"))
    let invalidForms = [
        "", "  ", "bogus", "fluidsynth:sc55", "emu88:", "mt32:", "emu88:a:b", ":sc88",
        "mt32:a b",
    ]
    for bad in invalidForms {
        #expect(PlaybackSourceRequest.parse(bad) == .invalid)
    }
    #expect(LoadOptions(playbackSource: "emu88:sc88pro").playbackSource == "emu88:sc88pro")
    #expect(LoadOptions().playbackSource == nil)
}

@Test func playbackSourceCapabilityQuery() {
    // backendID / modelID come from the one shared parser (the App reads
    // offline renderability and prompt labels through these, not through
    // a local re-parse).
    #expect(PlaybackSourceRequest.parse(nil).backendID == nil)
    #expect(PlaybackSourceRequest.parse("").backendID == nil)
    #expect(PlaybackSourceRequest.parse("bogus").backendID == nil)
    #expect(PlaybackSourceRequest.parse("fluidsynth:sc55").backendID == nil)
    #expect(PlaybackSourceRequest.parse("EMU88").backendID == .emu88)
    #expect(PlaybackSourceRequest.parse("emu88:sc55mkii").backendID == .emu88)
    #expect(PlaybackSourceRequest.parse("emu88:sc55mkii").modelID == "sc55mkii")
    #expect(PlaybackSourceRequest.parse("mt32:cm32l_1_02").backendID == .mt32)
    #expect(PlaybackSourceRequest.parse("mt32:cm32l_1_02").modelID == "cm32l_1_02")
    #expect(PlaybackSourceRequest.parse("fluidsynth").modelID == nil)

    // canRenderOffline is the statically knowable half of the contract:
    // malformed and coremidi never render, MT-32 needs a ROM set, and
    // build-time-only availability (exact emu88 model, MU-2000) passes
    // here and is enforced by renderOffline instead.
    #expect(PlaybackSourceRequest.parse(nil).canRenderOffline(mt32ROMsAvailable: false))
    for id in ["fluidsynth", "emu88", "ymf262", "mu2000", "opna", "audiounit", "emu88:sc55mkii"] {
        #expect(PlaybackSourceRequest.parse(id).canRenderOffline(mt32ROMsAvailable: false))
    }
    #expect(PlaybackSourceRequest.parse("mt32").canRenderOffline(mt32ROMsAvailable: true))
    #expect(!PlaybackSourceRequest.parse("mt32").canRenderOffline(mt32ROMsAvailable: false))
    #expect(
        PlaybackSourceRequest.parse("mt32:cm32l_1_02")
            .canRenderOffline(mt32ROMsAvailable: true))
    #expect(
        !PlaybackSourceRequest.parse("mt32:cm32l_1_02")
            .canRenderOffline(mt32ROMsAvailable: false))
    #expect(!PlaybackSourceRequest.parse("coremidi").canRenderOffline(mt32ROMsAvailable: true))
    for bad in [
        "", "  ", "bogus", "fluidsynth:sc55", "emu88:", "mt32:", "emu88:a:b", ":sc88",
        "mt32:a b", "coremidi:foo",
    ] {
        #expect(!PlaybackSourceRequest.parse(bad).canRenderOffline(mt32ROMsAvailable: true))
    }
}

@Test func renderOfflineRejectsSpecifiedSourceThatFallsBack() async throws {
    let engine = MIDIPlayerEngine(
        soundFontProfile: playbackFallbackProfile, startAudio: false)
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    let out = FileManager.default.temporaryDirectory
        .appendingPathComponent("playback-offline-\\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: out) }

    // Parse-level (invalid) and backend-level (coremidi) fallbacks are
    // explicit errors offline, and no output file is written — live load
    // would fall back to the surrounding routing instead.
    for source in ["bogus-source", "coremidi"] {
        await #expect(
            throws: PlaybackSourceUnavailableError(
                requested: source, backendID: PlaybackSourceRequest.parse(source).backendID)) {
            try await engine.renderOffline(
                url: url, loadOptions: LoadOptions(playbackSource: source), to: out,
                exportOptions: ExportOptions(format: .pcm16, overwrite: true))
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    // Build-time-only fallback: the exact emu88 model cannot be built, so
    // preparation substitutes the original routing — offline must refuse
    // rather than write that routing's audio as the requested source.
    let failing = MIDIPlayerEngine(
        soundFontProfile: playbackFallbackProfile,
        backendFactory: PlaybackRoutingFactory(
            box: Emu88ModelBox(), failExactModels: ["badmodel"]),
        startAudio: false)
    await #expect(
        throws: PlaybackSourceUnavailableError(requested: "emu88:badmodel", backendID: .emu88)) {
        try await failing.renderOffline(
            url: url, loadOptions: LoadOptions(playbackSource: "emu88:badmodel"), to: out,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true))
    }
    #expect(!FileManager.default.fileExists(atPath: out.path))

    // A specified source that does apply renders normally.
    try await engine.renderOffline(
        url: url, loadOptions: LoadOptions(playbackSource: "fluidsynth"), to: out,
        exportOptions: ExportOptions(
            format: .pcm16, maxOutputSeconds: 1, overwrite: true))
    #expect(FileManager.default.fileExists(atPath: out.path))
}

@Test func playbackSourcePlainBackendOverridesRouting() throws {
    // Automatic GM/GS + the default stack would route to the fake emu88.
    let fluid = try playbackPrepareSong(options: LoadOptions(playbackSource: "fluidsynth"))
    #expect(fluid.backendIDs == [.fluidsynth])
    #expect(fluid.playbackBackend == .fluidsynth && fluid.playbackModelID == nil)
    #expect(!fluid.playbackFellBack && fluid.playbackSourceRaw == "fluidsynth")

    let fm = try playbackPrepareSong(options: LoadOptions(playbackSource: "ymf262"))
    #expect(fm.backendIDs == [.ymf262] && !fm.playbackFellBack)
}

@Test func playbackSourceExactEmu88ModelApplied() throws {
    let box = Emu88ModelBox()
    let song = try playbackPrepareSong(
        factory: PlaybackRoutingFactory(box: box),
        options: LoadOptions(playbackSource: "emu88:sc55mkii"))
    #expect(song.backendIDs == [.emu88])
    #expect(song.playbackBackend == .emu88)
    #expect(song.playbackModelID == "sc55mkii" && !song.playbackFellBack)
    #expect(box.all == ["sc55mkii"])
    #expect(!song.diagnostics.contains(where: { $0.code == .playbackSourceFallback }))
}

@Test func playbackSourceExactEmu88UnavailableFallsBackToOriginalRouting() throws {
    let box = Emu88ModelBox()
    let song = try playbackPrepareSong(
        factory: PlaybackRoutingFactory(box: box, failExactModels: ["badmodel"]),
        options: LoadOptions(playbackSource: "emu88:badmodel"))
    // Original routing for this song is the automatic global emu88.
    #expect(song.backendIDs == [.emu88])
    #expect(song.playbackFellBack && song.playbackBackend == nil && song.playbackModelID == nil)
    #expect(song.playbackSourceRaw == "emu88:badmodel")
    #expect(box.all == ["badmodel", nil])
    #expect(song.diagnostics.contains(where: { $0.code == .playbackSourceFallback }))
}

@Test func playbackSourcePlainEmu88UnavailableFallsBack() throws {
    let box = Emu88ModelBox()
    let song = try playbackPrepareSong(
        factory: PlaybackRoutingFactory(box: box, failGlobalModel: true),
        options: LoadOptions(playbackSource: "emu88"))
    // Both the requested and the original (automatic) emu88 builds fail,
    // so the automatic route's own fluidsynth fallback ends the chain.
    #expect(song.backendIDs == [.fluidsynth])
    #expect(song.playbackFellBack && song.playbackBackend == nil)
    #expect(box.all == [nil, nil])
    #expect(song.diagnostics.contains(where: { $0.code == .playbackSourceFallback }))
}

@Test func playbackSourceInvalidFallsBackToOriginalRouting() throws {
    let song = try playbackPrepareSong(options: LoadOptions(playbackSource: "bogus-source"))
    #expect(song.backendIDs == [.emu88])  // automatic GM/GS emu88, as without the override
    #expect(song.playbackFellBack && song.playbackBackend == nil)
    #expect(song.diagnostics.contains(where: { $0.code == .playbackSourceFallback }))

    // coremidi parses as a raw value but cannot build yet: fallback, not a throw.
    let core = try playbackPrepareSong(
        factory: PlaybackRoutingFactory(box: Emu88ModelBox(), emu88Available: false),
        options: LoadOptions(playbackSource: "coremidi"))
    #expect(core.backendIDs == [.fluidsynth] && core.playbackFellBack)
}

@Test func playbackSourceExactEmu88LiveRebuildAndReport() async throws {
    let box = Emu88ModelBox()
    let engine = MIDIPlayerEngine(
        soundFontProfile: playbackFallbackProfile,
        backendFactory: PlaybackRoutingFactory(box: box), startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    #expect(await engine.currentPlaybackSourceReport() == nil)

    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    try await engine.load(url: url, options: LoadOptions(playbackSource: "emu88:sc55mkii"))
    #expect(await engine.liveBackendID() == .emu88)
    #expect(
        await engine.currentPlaybackSourceReport()
            == PlaybackSourceReport(
                requested: "emu88:sc55mkii", backendID: .emu88,
                modelID: "sc55mkii", fellBack: false))

    // Rebuilds re-apply the exact model instead of the saved selection.
    try await engine.setBackend(.automatic, force: true, persistSelection: false)
    #expect(await engine.liveBackendID() == .emu88)
    #expect(box.all.last == "sc55mkii")
    try await engine.setStandardOverride(.gm1)
    #expect(await engine.liveBackendID() == .emu88)
    #expect(await engine.currentPlaybackSourceReport()?.modelID == "sc55mkii")
}

@Test func playbackSourceExactMT32LiveRebuildAndGlobalUntouched() async throws {
    let fake = MT32FakeEmulator()
    let engine = MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
        backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false)
    let url = try playbackMT32Song()
    defer { try? FileManager.default.removeItem(at: url) }
    let dir = try makeRuntimeDir(name: "playback-mt32roms")
    defer { try? FileManager.default.removeItem(at: dir) }
    await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")

    try await pumpUntilDone(engine) {
        try await engine.load(url: url, options: LoadOptions(playbackSource: "mt32:mt32_1_07"))
    }
    guard case .active(let info) = await engine.activeMT32ROMReport() else {
        Issue.record("expected active MT-32 report")
        return
    }
    #expect(info.machineID == "mt32_1_07")
    #expect(
        await engine.currentPlaybackSourceReport()
            == PlaybackSourceReport(
                requested: "mt32:mt32_1_07", backendID: .mt32,
                modelID: "mt32_1_07", fellBack: false))
    // The per-song machine is an explicit override: the global apply does not switch it.
    #expect(try await engine.applyMT32ROMSelection() == .notUsingMT32)

    // A forced rebuild (even toward the global selection) keeps the exact machine.
    try await pumpUntilDone(engine) {
        try await engine.setBackend(.fixed(.fluidsynth), force: true, persistSelection: false)
    }
    #expect(await engine.liveBackendID() == .mt32)
    guard case .active(let rebuilt) = await engine.activeMT32ROMReport() else {
        Issue.record("expected active MT-32 report after rebuild")
        return
    }
    #expect(rebuilt.machineID == "mt32_1_07")

    // The override never became the saved machine: the next song follows the global.
    try await pumpUntilDone(engine) { try await engine.load(url: url) }
    guard case .active(let next) = await engine.activeMT32ROMReport() else {
        Issue.record("expected active MT-32 report on reload")
        return
    }
    #expect(next.machineID == "cm32l_1_02")
    #expect(await engine.currentPlaybackSourceReport()?.requested == nil)
}

@Test func playbackSourceUnavailableMT32FallsBackAndReports() async throws {
    let engine = MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
        startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try playbackMT32Song()
    defer { try? FileManager.default.removeItem(at: url) }
    let empty = try makeRuntimeDir(name: "playback-norom")
    defer { try? FileManager.default.removeItem(at: empty) }
    await engine.setMT32ROM(directory: empty, machineID: "cm32l_1_02")

    try await engine.load(url: url, options: LoadOptions(playbackSource: "mt32:mt32_2_07"))
    #expect(await engine.currentState() == .ready)
    #expect(await engine.liveBackendID() == .fluidsynth)
    let report = await engine.currentPlaybackSourceReport()
    #expect(report?.requested == "mt32:mt32_2_07")
    #expect(report?.backendID == .fluidsynth && report?.fellBack == true)
    let diagnostics = await engine.diagnosticsSummary()
    #expect(diagnostics.diagnostics.contains(where: { $0.code == .playbackSourceFallback }))
    #expect(diagnostics.diagnostics.contains(where: { $0.code == .mt32ROMFallback }))

    // Bare "mt32" with no resolvable ROM set falls back the same way.
    try await engine.load(url: url, options: LoadOptions(playbackSource: "mt32"))
    #expect(await engine.liveBackendID() == .fluidsynth)
    #expect(await engine.currentPlaybackSourceReport()?.fellBack == true)
}

/// Reviewer case: a non-GM2 exact emu88 model applied at load, then a GM2
/// standard lock. resolveBackend falls through to the normal routing
/// (global GM2-capable emu88 here); the rebuild must not re-apply the
/// blocked sc55mkii — the old code passed it as .fixed and threw.
@Test func playbackSourceGM2LockRebuildDropsBlockedEmu88Model() async throws {
    let box = Emu88ModelBox()
    let engine = MIDIPlayerEngine(
        soundFontProfile: playbackFallbackProfile,
        backendFactory: PlaybackRoutingFactory(box: box, emu88SupportsGM2: true),
        startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    try await engine.load(url: url, options: LoadOptions(playbackSource: "emu88:sc55mkii"))
    #expect(await engine.liveBackendID() == .emu88)
    #expect(box.all == ["sc55mkii"] && box.gm2 == [false])

    try await engine.setStandardOverride(.gm2)
    #expect(await engine.liveBackendID() == .emu88)
    // The GM2 rebuild built the global model (nil), never sc55mkii again.
    #expect(box.all == ["sc55mkii", nil])
    #expect(box.gm2 == [false, true])
    #expect(await engine.currentPlaybackSourceReport()?.backendID == .emu88)
}
