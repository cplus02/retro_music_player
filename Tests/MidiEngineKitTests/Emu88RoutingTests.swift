// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiBackends
import MidiEngineCore
@testable import MidiEngineKit
import Testing

/// Exercise the routing and handoff without installing any ROMs. A configured
/// FM synth stands in for the device; FluidSynth is always the real fallback.
private struct RoutingFactory: BackendFactory {
    var hasInjectedMT32Emulator: Bool { false }
    var emu88Available = true
    var emu88SupportsGM2 = false
    var fail = false
    var expectGM2 = false

    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend {
        guard target == .emu88 else { return try LiveBackendFactory().build(target, context: context) }
        #expect(context.arena != nil)
        #expect(context.requiresGM2 == expectGM2)
        if fail { throw EngineError.backendInitFailed("injected 88 failure") }
        var built = try LiveBackendFactory().build(.ymf262, context: context)
        built.resolvedID = .emu88
        return built
    }
}

private let fallbackProfile = SoundFontProfile(
    defaultStack: [RuntimePaths.generalUser], isDefaultStack: true)

private func route88(
    _ resets: [[UInt8]] = [], factory: RoutingFactory = RoutingFactory(),
    selection: BackendSelection = .automatic, options: LoadOptions = LoadOptions(),
    profile: SoundFontProfile = fallbackProfile, notes: Bool = true, dls: Bool = false, port: UInt8 = 0
) throws -> ActiveSong {
    var events: [(tick: UInt32, bytes: [UInt8])] = resets.map { (0, RuntimeSMF.sysEx($0)) }
    if port != 0 { events.insert((0, RuntimeSMF.portMeta(port)), at: 0) }
    if notes { events += [(1, [0x90, 60, 100]), (480, [0x80, 60, 0])] }
    var tracks = [RuntimeSMF.track(events)]
    if port != 0 {
        // Exercise two concurrently sounding source ports, not just a lone port prefix.
        tracks.append(RuntimeSMF.track([(0, RuntimeSMF.portMeta(0)),
            (1, [0x90, 64, 100]), (480, [0x80, 64, 0])]))
    }
    let smf = RuntimeSMF.file(tracks: tracks)
    let data = dls ? makeRuntimeRMI(smf: smf, dls: makeRuntimeDLS()) : smf
    let url = try writeRuntimeTemp(data, name: "route88", ext: dls ? "rmi" : "mid")
    defer { try? FileManager.default.removeItem(at: url) }
    return try SongPreparer.prepareSong(
        url: url, options: options, selection: selection, lockedStandard: nil, generation: 0,
        profile: profile, liveBackends: nil, liveIDs: nil, liveStacks: nil,
        liveCatalogs: nil, liveDLS: nil, backendFactory: factory)
}

@Test func emu88AutomaticGMGSAndModelSelection() throws {
    let descriptor = BackendID.emu88.descriptor
    #expect(!descriptor.hasMenuTitle && !descriptor.usesSoundFontStack)
    #expect(descriptor.nameKey == .gmGS)
    for resets in [[], [RuntimeSMF.gmReset()], [RuntimeSMF.gsReset()]] {
        let song = try route88(resets)
        #expect(song.backendIDs == [.emu88])
        #expect(song.soundFontReport == nil && song.stackPaths.isEmpty)
    }
    let gm2: [UInt8] = [0xF0, 0x7E, 0x7F, 0x09, 0x03, 0xF7]
    #expect(try route88([gm2]).backendIDs == [.fluidsynth])
    let capable = RoutingFactory(emu88SupportsGM2: true, expectGM2: true)
    #expect(try route88([gm2], factory: capable).backendIDs == [.emu88])
}

@Test func emu88HonorsOtherStandardsAndExplicitSources() throws {
    let mixed = [RuntimeSMF.xgReset(), RuntimeSMF.gmReset()]
    #expect(try route88(mixed).backendIDs == [.fluidsynth])
    #expect(try route88(notes: false).backendIDs == [.fluidsynth])
    #expect(try route88(port: 1).backendIDs == [.fluidsynth])  // fake device has one port
    #expect(try route88(selection: .fixed(.ymf262)).backendIDs == [.ymf262])
    #expect(try route88(selection: .fixed(.fluidsynth)).backendIDs == [.fluidsynth])
    #expect(try route88(dls: true).backendIDs == [.fluidsynth])
    let options = LoadOptions(soundFonts: [RuntimePaths.generalUser])
    #expect(try route88(options: options).backendIDs == [.fluidsynth])
    let custom = SoundFontProfile(defaultStack: [RuntimePaths.generalUser])
    #expect(try route88(profile: custom).backendIDs == [.fluidsynth])
    var override = fallbackProfile
    override.perStandard[.gs] = [RuntimePaths.generalUser]
    #expect(try route88([RuntimeSMF.gsReset()], profile: override).backendIDs == [.fluidsynth])
}

@Test func emu88UnavailableOrFailedBuildUsesRealFluidStack() throws {
    for factory in [RoutingFactory(emu88Available: false), RoutingFactory(fail: true)] {
        let song = try route88(factory: factory)
        #expect(song.backendIDs == [.fluidsynth])
        #expect(song.backends.first is FluidSynthBackend)
        #expect(song.stackPaths == fallbackProfile.defaultStack)
        #expect(song.soundFontReport != nil)
    }
}

/// Opt-in with the same local ROM directory as midi-cli. No ROM files in test data.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"] != nil))
func emu88RealTransport() async throws {
    let engine = MIDIPlayerEngine(soundFontProfile: fallbackProfile, startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    for program: UInt8 in [0, 40, 80] {
        let url = try longNoteSMF(program: program, offSeconds: 90, endSeconds: 120)
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url)
        #expect(await engine.liveBackendID() == .emu88)
        try await engine.play()
        try await engine.seek(to: 12)
        try await engine.pause()
        try await engine.setBackend(.fixed(.fluidsynth))
        #expect(await engine.liveBackendID() == .fluidsynth)
        try await engine.setBackend(.automatic)
        #expect(await engine.liveBackendID() == .emu88)
        try await engine.seek(to: 0)
        try await engine.play()
        try await engine.stop()
    }
}

/// Optional real-song smoke test. Supply an SC-88Pro ROM directory and a local
/// ED32008P file; neither the ROMs nor the score are included in the test suite.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RMP_ED32008P"] != nil))
func emu88LoFiTelemetry() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["RMP_ED32008P"])
    let engine = MIDIPlayerEngine(soundFontProfile: fallbackProfile, startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    try await engine.load(url: URL(fileURLWithPath: path))
    try #require(await engine.liveBackendID() == .emu88)
    let name = try #require(await engine.liveSourceName())
    #expect(name == (await engine.liveFirstBackend())?.displayName)
    let stream = await engine.channelTelemetryStream()
    let observer = Task {
        for await update in stream {
            if update.payload.contains(where: { $0.insertionName == "Lo-Fi 2" }) { return true }
        }
        return false
    }
    defer { observer.cancel() }
    try await engine.play()
    try await Task.sleep(for: .seconds(2))
    observer.cancel()
    #expect(await observer.value)
    try await engine.stop()
}

@Test func emu88AutomaticLiveHandoffAndFailure() async throws {
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    for fail in [false, true] {
        let engine = MIDIPlayerEngine(
            soundFontProfile: fallbackProfile, backendFactory: RoutingFactory(fail: fail),
            startAudio: false)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
        try await engine.setBackend(.automatic)
        #expect(await engine.liveBackendID() == (fail ? .fluidsynth : .emu88))
        #expect(await engine.liveSourceName() == (fail ? "FluidSynth" : "OPL3 (ymfm)"))
        #expect(await (engine.activeSoundFontReport() != nil) == fail)
        try await engine.setBackend(.fixed(.fluidsynth))
        #expect(await engine.liveBackendID() == .fluidsynth)
    }
}
