// SPDX-License-Identifier: GPL-3.0-or-later
// E09: CompatEngine state machine acceptance (ENGINE_SPEC §5.4.3-5.6, §9.2).

import MidiCompat
import MidiEngineCore
import Testing

private let fullCaps: BackendCapabilities = [
    .presetSelection, .masterVolume, .reverb, .chorus, .variationEffect,
    .octaveTuning, .mtsTuning, .masterTuning, .drumKeyParameters,
]
private let nativeCaps: BackendCapabilities = [.masterVolume, .rawSysEx]

private func gmCatalog(source: Int = 1) -> PresetCatalog {
    var entries: [PresetEntry] = []
    for program in 0..<128 {
        entries.append(
            PresetEntry(
                source: PresetSourceID(rawValue: source), bank: 0, program: UInt8(program), name: ""
            ))
    }
    entries.append(
        PresetEntry(
            source: PresetSourceID(rawValue: source), bank: 128, program: 0, name: ""
        ))
    return PresetCatalog(entries: entries)
}

private func pianoCatalog() -> PresetCatalog {
    PresetCatalog(entries: [
        PresetEntry(source: PresetSourceID(rawValue: 1), bank: 0, program: 0, name: "Piano")
    ])
}

private func makeEngine(
    standard: MIDIStandard = .gm1,
    caps: BackendCapabilities = fullCaps,
    catalogs: [MIDIStandard: PresetCatalog]? = nil
) -> CompatEngine {
    let catalog =
        catalogs ?? [.gm1: gmCatalog(), .gs: gmCatalog(), .xg: gmCatalog(), .gm2: gmCatalog()]
    return CompatEngine(profiles: [(standard: standard, caps: caps, catalogs: catalog)])
}

private func voice(
    _ kind: RawMIDIEvent.Kind, channel: UInt8, data1: UInt8, data2: UInt8 = 0, port: UInt8 = 0
) -> CompatInput {
    .voice(
        RawMIDIEvent(
            tick: 0, kind: kind, channel: channel, port: port, data1: data1, data2: data2,
            payload: .inlineValue(value: 0, length: 0)
        ))
}

private func cc(_ channel: UInt8, _ controller: UInt8, _ value: UInt8) -> CompatInput {
    voice(.controlChange, channel: channel, data1: controller, data2: value)
}

private func sysEx(_ decoded: DecodedSysEx, arena: inout PayloadArena, port: UInt8 = 0)
    -> CompatInput
{
    // E09 never dereferences handles (forwards only), so dummy bytes suffice.
    let slice = arena.append([0xF0, 0xF7] as [UInt8])
    return .sysEx(port: port, decoded: decoded, handle: SysExHandle(slice: slice))
}

/// Runs one input through the engine and executes the output on the backend
/// (§9.2: assert what was sent, not sound).
private func run(
    _ engine: inout CompatEngine, _ input: CompatInput, backend: RecordingBackend,
    output: inout CompatOutput
) {
    engine.process(input, into: &output)
    for i in 0..<output.callCount {
        switch output.calls[i] {
        case .reset(let port, let standard):
            backend.reset(port: port, standard: standard)
        case .setMasterVolume(let port, let gain):
            backend.setMasterVolume(port: port, gain)
        case .setMasterTuning(let port, let coarse, let fine):
            backend.setMasterTuning(port: port, coarseSemitones: coarse, fineCents: fine)
        case .setEffectParameters(let port, let params):
            backend.setEffectParameters(port: port, params)
        case .setOctaveTuning(let port, let channel, let tuning):
            backend.setOctaveTuning(port: port, channel: channel, tuning)
        case .clearDrumKeyParameters(let port):
            backend.clearDrumKeyParameters(port: port)
        case .setTuningTable(let port, let bank, let program, let cents):
            backend.setTuningTable(port: port, bank: bank, program: program, cents: cents)
        case .none:
            break
        }
    }
    var timed: [TimedBackendEvent] = []
    for i in 0..<output.eventCount {
        if let e = output.events[i] {
            timed.append(
                TimedBackendEvent(
                    sampleOffset: 0, port: e.port, channel: e.channel, event: e.event
                ))
        }
    }
    if !timed.isEmpty {
        timed.withUnsafeBufferPointer { backend.send($0) }
    }
}

private func runBackend(_ engine: inout CompatEngine, _ inputs: [CompatInput]) -> RecordingBackend {
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var output = CompatOutput()
    for input in inputs {
        run(&engine, input, backend: backend, output: &output)
    }
    return backend
}

// MARK: - Reset + CC121 tables

/// Balance (CC8) centred + Expression LSB (CC43) full + Sound Controllers
/// 70–79 neutral: a 0 here is "hard left" on FluidSynth (every dry voice
/// loses its right channel), and StateChaser replays the whole table.
@Test func standardDefaultsCenterBalanceAndSoundControllers() {
    func check(_ state: ChannelState, _ what: String) {
        #expect(state.controllers[8] == 64, "\(what): CC8")
        #expect(state.controllers[43] == 127, "\(what): CC43")
        for cc in 70...79 { #expect(state.controllers[cc] == 64, "\(what): CC\(cc)") }
        #expect(state.controllers[40] == 0 && state.controllers[39] == 0, "\(what): LSBs")
    }
    check(ChannelState(), "init")
    var dirty = ChannelState()
    dirty.controllers[8] = 0
    dirty.controllers[43] = 0
    dirty.controllers[70] = 3
    dirty.controllers[79] = 99
    dirty.systemReset(pbRangeSemitones: 2, isDrum: false)
    check(dirty, "systemReset")
    check(makeEngine().channelState(port: 0, channel: 5)!, "engine")
}

@Test func resetControllersRP015KeepsBalanceAndResetsExpressionLSB() {
    var state = ChannelState()
    state.controllers[8] = 20
    state.controllers[70] = 10
    state.controllers[79] = 90
    state.controllers[11] = 30
    state.controllers[43] = 5
    state.resetControllersRP015()
    #expect(state.controllers[8] == 20)  // balance preserved
    #expect(state.controllers[70] == 10 && state.controllers[79] == 90)
    #expect(state.controllers[11] == 127 && state.controllers[43] == 127)
}

@Test func resetStateDefaults() {
    let engine = makeEngine()
    let ch0 = engine.channelState(port: 0, channel: 0)!
    #expect(ch0.controllers[7] == 100 && ch0.controllers[11] == 127)
    #expect(ch0.controllers[10] == 64 && ch0.controllers[91] == 40)
    #expect(ch0.controllers[93] == 0 && ch0.controllers[94] == 0)
    #expect(ch0.pitchBend == 8192 && ch0.bendRangeSemitones == 2)
    #expect(ch0.fineTuning14 == 8192)
    // RPN 00 05 預設 50 音分＝0 半音 + LSB 64（1/128 半音；上游 fluid_chan.c）。
    #expect(ch0.modDepthSemitones == 0 && ch0.modDepthCents == 64)
    #expect(ch0.isDrum == false && ch0.selection == .none)
    #expect(engine.channelState(port: 0, channel: 9)!.isDrum == true)
    #expect(engine.portState(port: 0)!.masterVolume == 1.0)
}

@Test func fluidNativeDefaultsAndUnsupportedGSDelay() {
    let caps: BackendCapabilities = [.nativeSynthParameters, .reverb, .chorus]
    var engine = makeEngine(standard: .gs, caps: caps)
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
    var output = CompatOutput()
    let initial = engine.channelState(port: 0, channel: 0)!
    #expect(initial.controllers[91] == 40 && initial.reverbSendEnabled)
    #expect(initial.effectiveReverbSend == 40)
    run(&engine, cc(0, 91, 40), backend: backend, output: &output)
    let explicit = engine.channelState(port: 0, channel: 0)!
    #expect(explicit == initial)
    #expect(explicit.controllers[91] == 40 && explicit.effectiveReverbSend == 40)
    let unsupported: [EffectMacroEvent] = [
        .gsReverbMacro(6), .gsChorusMacro(7), .gsChorusMacro(4), .gm2ChorusType(5),
        .gsReverbMacro(5), .gm2ReverbType(8),
    ]
    for macro in unsupported {
        run(&engine, sysEx(.effect(macro), arena: &arena), backend: backend, output: &output)
        #expect(output.callCount == 0)
    }
    #expect(engine.portState(port: 0)!.effectParams == .fluidSynthDefault)
    run(&engine, sysEx(.reset(.gs), arena: &arena), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0) == initial)
    #expect(engine.portState(port: 0)!.effectParams == .fluidSynthDefault)
}

@Test func reverbSendIsChannelLocalAndSurvivesCC121ButNotSystemReset() {
    let caps: BackendCapabilities = [.presetSelection, .nativeSynthParameters, .reverb]
    var engine = CompatEngine(profiles: [(.gs, caps, [:]), (.gs, caps, [:])])
    let backend = RecordingBackend(supportedPortCount: 2, capabilities: caps)
    var output = CompatOutput()
    var arena = PayloadArena()
    run(&engine, voice(.controlChange, channel: 0, data1: 91, data2: 85, port: 1),
        backend: backend, output: &output)
    for value: UInt8 in [1, 127, 40, 80, 0] {
        run(&engine, cc(0, 91, value), backend: backend, output: &output)
        #expect(backend.events.last?.event == .controlChange(controller: 91, value: value))
        run(&engine, cc(0, 121, 0), backend: backend, output: &output)
        let state = engine.channelState(port: 0, channel: 0)!
        #expect(state.controllers[91] == value && state.effectiveReverbSend == value)
        #expect(state.reverbSendEnabled == (value > 0))
        #expect(engine.channelState(port: 0, channel: 1)?.effectiveReverbSend == 40)
    }
    run(&engine, sysEx(.reset(.gs), arena: &arena), backend: backend, output: &output)
    let reset = engine.channelState(port: 0, channel: 0)!
    #expect(reset.controllers[91] == 40 && reset.effectiveReverbSend == 40)
    #expect(engine.channelState(port: 1, channel: 0)?.effectiveReverbSend == 85)
}

@Test func xgFallbackRejectsForeignGSEffectEdits() {
    let caps: BackendCapabilities = [.nativeSynthParameters, .gsSystemEffects, .xgSystemEffects, .supplementalReverb, .reverb]
    var engine = makeEngine(standard: .xg, caps: caps)
    var arena = PayloadArena(), output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
    for item: DecodedSysEx in [.gsRhythmPart(channel: 9, isDrum: true, map: 1),
                               .gsDrumKey(map: 1, key: 36, parameter: .level, value: 0),
                               .effect(.gsReverbMacro(5)), .gsInsertionType(0x0173),
                               .gsPartSend(channel: 2, controller: 91, value: 100)] {
        run(&engine, sysEx(item, arena: &arena), backend: backend, output: &output)
    }
    #expect(backend.calls.isEmpty && backend.events.isEmpty)
    #expect(engine.portState(port: 0)?.effectParams == .fluidSynthDefault)
    #expect(engine.channelState(port: 0, channel: 2)?.effectiveReverbSend == 0)
}

@Test func xgEffectsAreScopedAndRestored() throws {
    for (standard, caps): (MIDIStandard, BackendCapabilities) in [
        (.xg, [.nativeSynthParameters, .xgSystemEffects]), (.gs, [.xgSystemEffects]),
        (.xg, []), (.xg, [.firmwareSysEx]), (.xg, [.gsSystemEffects]),
    ] {
        var engine = makeEngine(standard: standard, caps: caps)
        var arena = PayloadArena()
        let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
        var output = CompatOutput()
        func apply(_ message: DecodedSysEx) {
            run(&engine, sysEx(message, arena: &arena), backend: backend, output: &output)
        }
        apply(.xgEffect(address: 0x42, value: 1, low: 2))
        apply(.xgEffect(address: 0x70, value: 12, low: nil))
        apply(.xgEffect(address: 0x56, value: 33, low: nil))
        apply(.xgEffect(address: 0x40, value: 5, low: 0))
        apply(.xgPartEffect(channel: 3, address: 0x11, value: 65))
        apply(.xgPartEffect(channel: 3, address: 0x13, value: 75))
        guard standard == .xg, caps.contains(.xgSystemEffects) else {
            #expect(backend.calls.isEmpty && backend.events.isEmpty)
            continue
        }
        let params = try #require(engine.portState(port: 0)?.effectParams.xg)
        #expect(params[0x42] == 255 && params[0x43] == 255 && params[0x70] == 255)
        #expect(params[0x56] == 33 && params.dry[3] == 65 && params.dry[2] == 127)
        #expect(engine.channelState(port: 0, channel: 3)?.effectiveReverbSend == 75)
        run(&engine, cc(3, 94, 75), backend: backend, output: &output)
        #expect(engine.channelState(port: 0, channel: 3)?.controllers[94] == 0)
        apply(.xgEffect(address: 0x5A, value: 1, low: nil))
        run(&engine, cc(3, 94, 83), backend: backend, output: &output)
        #expect(engine.channelState(port: 0, channel: 3)?.controllers[94] == 83)
        apply(.reset(.xg))
        #expect(engine.portState(port: 0)?.effectParams.xg == XGEffectParameters())
        #expect(engine.channelState(port: 0, channel: 3)?.controllers[94] == 0)
    }
}

@Test func gsSystemEffectsStayOnSeparateBuses() {
    let caps: BackendCapabilities = [.nativeSynthParameters, .reverb, .chorus, .gsSystemEffects]
    var engine = makeEngine(standard: .gs, caps: caps)
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
    var output = CompatOutput()
    func apply(_ message: DecodedSysEx) {
        run(&engine, sysEx(message, arena: &arena), backend: backend, output: &output)
    }
    apply(.gsDelayParameter(index: 0, value: 4))
    apply(.gsDelayParameter(index: 8, value: 21))
    apply(.gsEQParameter(index: 1, value: 76))
    apply(.gsPartEQ(channel: 2, enabled: false))
    for program: UInt8 in 4...7 {
        apply(.effect(.gsChorusMacro(program)))
        let fx = engine.portState(port: 0)!.effectParams
        #expect(fx.chorusProgram == program && fx.chorusLevel == 1)
        #expect(fx.gsDelay[0] == 4 && fx.gsDelay[8] == 21)
        #expect(fx.gsEQ[1] == 76 && fx.gsEQParts == 0xFFFB)
        #expect(engine.channelState(port: 0, channel: 0)?.effectiveReverbSend == 40)
    }
    apply(.effect(.gm2ChorusType(6)))
    #expect(output.callCount == 0)
    apply(.gsDelayParameter(index: 0, value: 2))
    #expect(engine.portState(port: 0)!.effectParams.gsDelay[8] == 0xFF)
    apply(.gsInsertionType(0x0111))
    apply(.gsInsertionParameter(address: 3, value: 90))
    apply(.gsPartInsertion(channel: 3, enabled: true))
    apply(.effect(.gm2ChorusType(4)))
    apply(.gsChorusParameter(address: 0x3B, value: 108))
    apply(.gsChorusParameter(address: 0x3F, value: 64))
    let patch = engine.portState(port: 0)!.effectParams
    #expect(patch.insertionType == 0x0111 && patch.insertionParts == 8)
    #expect(patch.insertionValues[3] == 90 && patch.insertionValues[0x17] == 255)
    #expect(patch.gsChorus[2] == 108 && patch.gsChorus[6] == 64)
    apply(.gsInsertionType(0x0110))
    #expect(engine.portState(port: 0)?.effectParams.insertionValues[3] == 255)
    #expect(engine.portState(port: 0)?.effectParams.insertionParts == 8)
    apply(.gsPartSend(channel: 2, controller: 93, value: 65))
    #expect(engine.channelState(port: 0, channel: 2)?.controllers[93] == 65)
    apply(.reset(.gs))
    #expect(engine.portState(port: 0)?.effectParams == .fluidSynthDefault)
}

@Test func supplementalReverbOnlyAcceptsReverbBusPrograms() {
    let caps: BackendCapabilities = [.nativeSynthParameters, .reverb, .chorus, .supplementalReverb]
    var engine = makeEngine(standard: .gs, caps: caps)
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
    var output = CompatOutput()
    func apply(_ macro: EffectMacroEvent) {
        run(&engine, sysEx(.effect(macro), arena: &arena), backend: backend, output: &output)
    }
    apply(.gsReverbMacro(6))
    #expect(engine.portState(port: 0)?.effectParams.reverbType == .delay)
    #expect(engine.channelState(port: 0, channel: 0)?.controllers[91] == 40)
    #expect(engine.channelState(port: 0, channel: 0)?.effectiveReverbSend == 40)
    apply(.gsReverbPreLPF(6))
    #expect(output.callCount == 1 && engine.portState(port: 0)?.effectParams.gsReverbPreLPF == 6)
    apply(.gsReverbDelayFeedback(0))
    #expect(engine.portState(port: 0)?.effectParams.reverbDelayFeedback == 0)
    apply(.gsReverbLevel(32))
    #expect(engine.portState(port: 0)?.effectParams.reverbLevel == 0.5)
    apply(.gsReverbCharacter(7))
    #expect(engine.portState(port: 0)?.effectParams.reverbDelayTimeMs == 112.40625)  // Character keeps Time 32
    #expect(engine.portState(port: 0)?.effectParams.gsReverbPreLPF == 6)
    apply(.gsReverbMacro(5))
    #expect(engine.portState(port: 0)?.effectParams.reverbType == .plate)
    apply(.gsReverbMacro(3))
    #expect(engine.portState(port: 0)?.effectParams.reverbType == .hall)
    apply(.gm2ReverbType(8))
    #expect(engine.portState(port: 0)?.effectParams.reverbType == .plate)
    apply(.gsChorusMacro(7))
    #expect(output.callCount == 0)
    #expect(engine.portState(port: 0)?.effectParams.delayLevel == 0)
    run(&engine, sysEx(.reset(.gs), arena: &arena), backend: backend, output: &output)
    #expect(engine.portState(port: 0)?.effectParams == .fluidSynthDefault)
}

@Test func resetEmitsCallAndDrums() {
    var engine = makeEngine()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var output = CompatOutput()
    run(&engine, sysEx(.reset(.gs), arena: &arena), backend: backend, output: &output)
    #expect(output.callCount == 1)
    #expect(output.eventCount == 16)
    #expect(backend.calls.contains(.reset(port: 0, standard: .gs)))
    let drums = backend.events.filter {
        if case .setDrumChannel = $0.event { return true }
        return false
    }
    #expect(drums.count == 16)
    // Only channel 9 flips to drum.
    #expect(drums.contains(where: { $0.channel == 9 && $0.event == .setDrumChannel(true) }))
    #expect(drums.allSatisfy { $0.channel == 9 || $0.event == .setDrumChannel(false) })
    // No pitch-bend-range spam: backend.reset owns its defaults by contract.
    #expect(
        !backend.events.contains(where: {
            if case .pitchBendRange = $0.event { return true }
            return false
        }))
}

@Test func resetLockedStandardKeepsProfile() {
    var engine = makeEngine(standard: .gs)
    engine.setLockedStandard(port: 0, standard: .gs)
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var output = CompatOutput()
    run(&engine, sysEx(.reset(.xg), arena: &arena), backend: backend, output: &output)
    #expect(backend.calls.contains(.reset(port: 0, standard: .gs)))
    #expect(engine.portState(port: 0)!.activeStandard == .gs)
}

@Test func resetUnlockedSwitchesCatalog() {
    var engine = CompatEngine(profiles: [
        (
            standard: .gm1, caps: fullCaps,
            catalogs: [.gm1: gmCatalog(source: 1), .xg: gmCatalog(source: 2)]
        )
    ])
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var output = CompatOutput()
    var arena = PayloadArena()
    run(&engine, voice(.programChange, channel: 0, data1: 5), backend: backend, output: &output)
    run(&engine, sysEx(.reset(.xg), arena: &arena), backend: backend, output: &output)
    run(&engine, voice(.programChange, channel: 0, data1: 5), backend: backend, output: &output)
    let selects = backend.events.compactMap { event -> PresetSourceID? in
        if case .selectPreset(let source, _, _) = event.event { return source }
        return nil
    }
    #expect(selects == [PresetSourceID(rawValue: 1), PresetSourceID(rawValue: 2)])
}

@Test func cc121ResetsNarrowPreservesBroad() {
    var engine = makeEngine()
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // Dirty state: mod, bend, shaping, bank, RPN selector, sends.
    for input in [
        cc(0, 1, 100), cc(0, 91, 80), cc(0, 74, 100), cc(0, 0, 9),
        voice(.pitchBend, channel: 0, data1: 0, data2: 0),
        cc(0, 101, 0), cc(0, 100, 0), cc(0, 6, 12),
    ] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    backend.resetRecording()
    run(&engine, cc(0, 121, 0), backend: backend, output: &output)
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.controllers[1] == 0 && state.controllers[11] == 127)
    #expect(state.pitchBend == 8192 && state.selectorMode == .none)
    // Preserved: bank, shaping, sends, volume, RPN values.
    #expect(state.bankMSB == 9 && state.controllers[74] == 100)
    #expect(state.controllers[91] == 80 && state.controllers[7] == 100)
    #expect(state.bendRangeSemitones == 12)
    // Catalog: raw CC121 consumed; 9 compensation events delivered.
    #expect(output.eventCount == 9)
    #expect(
        !backend.events.contains(where: {
            if case .controlChange(121, _) = $0.event { return true }
            return false
        }))
    #expect(backend.events.contains(where: { $0.event == .pitchBend(value: 8192) }))
}

@Test func cc121NativeForwardsAndCompensates() {
    var engine = makeEngine(caps: nativeCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeCaps)
    run(&engine, cc(0, 121, 0), backend: backend, output: &output)
    #expect(output.eventCount == 10)  // Forwarded 121 + 9 compensations.
    #expect(
        backend.events.contains(where: {
            if case .controlChange(121, _) = $0.event { return true }
            return false
        }))
}

@Test func setupWindowResetKeepsGSVerdictUntilFirstNote() {
    var arena = PayloadArena()
    var engine = makeEngine(standard: .gs)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, cc(0, 7, 90), backend: backend, output: &output)
    // Pre-scan verdict GS; head Reset XG / GM1 must not revert it (but still resets).
    for marker in [ResetMarker.xg, ResetMarker.gm1] {
        backend.resetRecording()
        run(&engine, sysEx(.reset(marker), arena: &arena), backend: backend, output: &output)
        #expect(engine.portState(port: 0)!.activeStandard == .gs)
        #expect(backend.calls.contains(.reset(port: 0, standard: .gs)))
        #expect(engine.channelState(port: 0, channel: 0)!.controllers[7] == 100)
    }
    // First Note On closes the window: a mid-song XG Reset now applies.
    run(
        &engine, voice(.noteOn, channel: 0, data1: 60, data2: 90), backend: backend,
        output: &output)
    run(&engine, sysEx(.reset(.xg), arena: &arena), backend: backend, output: &output)
    #expect(engine.portState(port: 0)!.activeStandard == .xg)
}

@Test func setupWindowDoesNotOverrideUserLockOrNonGSVerdict() {
    var arena = PayloadArena()
    var locked = makeEngine(standard: .gs)
    locked.setLockedStandard(port: 0, standard: .gm1)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&locked, sysEx(.reset(.xg), arena: &arena), backend: backend, output: &output)
    #expect(locked.portState(port: 0)!.activeStandard == .gm1)  // user lock wins
    var xgVerdict = makeEngine(standard: .xg)
    run(&xgVerdict, sysEx(.reset(.gm1), arena: &arena), backend: backend, output: &output)
    #expect(xgVerdict.portState(port: 0)!.activeStandard == .gm1)  // unprotected
}

@Test func partKeyShiftAddsToRPNCoarseAndSkipsDrums() {
    var arena = PayloadArena()
    var engine = makeEngine()
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    func coarseEvents(_ channel: UInt8) -> [Int8] {
        backend.events.compactMap { event -> Int8? in
            if case .channelCoarseTuning(let s) = event.event, event.channel == channel { return s }
            return nil
        }
    }
    // RPN 00 02 = +1 semitone, then Part Key Shift +12: effective 13; RPN and shift stay separate.
    for input in [cc(0, 101, 0), cc(0, 100, 2), cc(0, 6, 65)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    backend.resetRecording()
    run(
        &engine, sysEx(.partCoarseTuning(channel: 0, semitones: 12), arena: &arena),
        backend: backend, output: &output)
    #expect(coarseEvents(0) == [13])
    #expect(engine.channelState(port: 0, channel: 0)!.coarseTuning == 1)
    // A later RPN write keeps the shift.
    backend.resetRecording()
    for input in [cc(0, 6, 66)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(coarseEvents(0) == [14])
    // Drum part (Ch 10) stores the shift but plays it unshifted.
    backend.resetRecording()
    run(
        &engine, sysEx(.partCoarseTuning(channel: 9, semitones: 5), arena: &arena),
        backend: backend, output: &output)
    #expect(coarseEvents(9) == [0])
    #expect(engine.channelState(port: 0, channel: 9)!.partKeyShift == 5)
    // System Reset clears it.
    run(&engine, sysEx(.reset(.gs), arena: &arena), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.partKeyShift == 0)
}

private let nativeParamCaps = fullCaps.union(.nativeSynthParameters)

@Test func rpnTuningSelectLatchesBankAndActivatesOnProgram() {
    var engine = makeEngine(caps: nativeParamCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeParamCaps)
    for input in [cc(0, 101, 0), cc(0, 100, 4), cc(0, 6, 2)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.isEmpty)  // bank only latches
    for input in [cc(0, 100, 3), cc(0, 6, 5)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.map(\.event) == [.tuningSelect(bank: 2, program: 5)])
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.tuningBank == 2 && state.tuningProgram == 5)
    // Without the capability nothing is emitted (AudioUnit / DLS paths unchanged).
    var plain = makeEngine()
    let plainBackend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    for input in [cc(0, 101, 0), cc(0, 100, 3), cc(0, 6, 5)] as [CompatInput] {
        run(&plain, input, backend: plainBackend, output: &output)
    }
    #expect(plainBackend.events.isEmpty)
}

@Test func sf2NRPNAccumulatesAndAppliesOnDataMSB() {
    var engine = makeEngine(caps: nativeParamCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeParamCaps)
    // Gen 8: LSB alone does nothing; MSB applies with the LSB register's value.
    for input in [cc(0, 99, 120), cc(0, 98, 8), cc(0, 38, 1)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.isEmpty)
    run(&engine, cc(0, 6, 2), backend: backend, output: &output)
    #expect(backend.events.map(\.event) == [.sf2Generator(gen: 8, data: 2 << 7 | 1)])
    // Selector writes clear the data registers: MSB-only write → LSB 0.
    backend.resetRecording()
    for input in [cc(0, 99, 120), cc(0, 98, 9), cc(0, 6, 3)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.map(\.event) == [.sf2Generator(gen: 9, data: 3 << 7)])
    // Accumulator: 100 + 8 ≥ GEN_LAST is ignored; the state stays untouched.
    backend.resetRecording()
    for input in [cc(0, 99, 120), cc(0, 98, 100), cc(0, 98, 8), cc(0, 38, 0), cc(0, 6, 1)]
        as [CompatInput]
    {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.isEmpty)
}

@Test func awe32NRPNAppliesOnEitherDataByte() {
    var engine = makeEngine(caps: nativeParamCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeParamCaps)
    // LSB-only (ALTITUDE.MID style), then an MSB write on top (LSB register kept).
    for input in [cc(0, 99, 127), cc(0, 98, 5), cc(0, 38, 0x20)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.map(\.event) == [.awe32Parameter(gen: 5, data: 0x20)])
    backend.resetRecording()
    run(&engine, cc(0, 6, 3), backend: backend, output: &output)
    #expect(backend.events.map(\.event) == [.awe32Parameter(gen: 5, data: 3 << 7 | 0x20)])
    // Effect numbers above 26 are ignored.
    backend.resetRecording()
    for input in [cc(0, 99, 127), cc(0, 98, 27), cc(0, 38, 1)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.isEmpty)
}

@Test func cc121ZeroesOnlyKeysHoldingPolyPressure() {
    var engine = makeEngine()
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // Keys 3 and 100 held non-zero, key 7 set then released, other channel too.
    for input in [
        voice(.polyPressure, channel: 0, data1: 3, data2: 40),
        voice(.polyPressure, channel: 0, data1: 100, data2: 90),
        voice(.polyPressure, channel: 0, data1: 7, data2: 20),
        voice(.polyPressure, channel: 0, data1: 7, data2: 0),
        voice(.polyPressure, channel: 1, data1: 50, data2: 10),
    ] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    backend.resetRecording()
    run(&engine, cc(0, 121, 0), backend: backend, output: &output)
    let zeroed = backend.events.compactMap { event -> UInt8? in
        if case .polyPressure(let key, 0) = event.event, event.channel == 0 { return key }
        return nil
    }
    #expect(zeroed == [3, 100])
    #expect(
        backend.events.filter {
            if case .polyPressure = $0.event { return true }
            return false
        }.count == 2)
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.polyPressureMaskLo == 0 && state.polyPressureMaskHi == 0)
    // A second CC121 emits no poly-pressure events; channel 1 is untouched.
    backend.resetRecording()
    run(&engine, cc(0, 121, 0), backend: backend, output: &output)
    #expect(output.eventCount == 9)
    #expect(engine.channelState(port: 0, channel: 1)!.polyPressureMaskLo != 0)
}

@Test func cc121WithAll128KeysFitsOutput() {
    var engine = makeEngine(caps: nativeCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeCaps)
    for key in 0..<128 {
        run(
            &engine, voice(.polyPressure, channel: 0, data1: UInt8(key), data2: 1),
            backend: backend, output: &output)
    }
    backend.resetRecording()
    run(&engine, cc(0, 121, 0), backend: backend, output: &output)
    #expect(output.eventCount == 128 + 10)
}

// MARK: - RPN/NRPN selector + translation

@Test func singleSelector() {
    var engine = makeEngine()
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, cc(0, 101, 0), backend: backend, output: &output)
    run(&engine, cc(0, 100, 0), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.selectorMode == .rpn)
    run(&engine, cc(0, 99, 1), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.selectorMode == .nrpn)
    run(&engine, cc(0, 99, 0x7F), backend: backend, output: &output)
    run(&engine, cc(0, 98, 0x7F), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.selectorMode == .none)
    // Catalog: selector CCs never forwarded.
    #expect(backend.events.isEmpty)
}

@Test func rpnPitchBendRange() {
    var engine = makeEngine()
    let backend = runBackend(
        &engine,
        [
            cc(0, 101, 0), cc(0, 100, 0), cc(0, 6, 12), cc(0, 38, 50),
        ])
    let ranges = backend.events.compactMap { event -> (UInt8, UInt8)? in
        if case .pitchBendRange(let s, let c) = event.event { return (s, c) }
        return nil
    }
    #expect(ranges.last?.0 == 12 && ranges.last?.1 == 50)
    #expect(engine.channelState(port: 0, channel: 0)!.bendRangeSemitones == 12)
    // No raw CC6/38 leaked.
    #expect(
        !backend.events.contains(where: {
            if case .controlChange(6, _) = $0.event { return true }
            if case .controlChange(38, _) = $0.event { return true }
            return false
        }))
}

@Test func rpnFineCoarseAndAdjust() {
    var engine = makeEngine()
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    for input in [cc(0, 101, 0), cc(0, 100, 1), cc(0, 6, 64), cc(0, 38, 0)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(engine.channelState(port: 0, channel: 0)!.fineTuning14 == 8192)
    run(&engine, cc(0, 96, 0), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.fineTuning14 == 8193)
    if case .channelFineTuning(let cents) = output.events[output.eventCount - 1]!.event {
        #expect(abs(cents - 100 / 8192) < 0.0001)
    } else {
        Issue.record("expected channelFineTuning")
    }
    for input in [cc(0, 100, 2), cc(0, 6, 70)] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    #expect(backend.events.contains(where: { $0.event == .channelCoarseTuning(semitones: 6) }))
}

@Test func rpnUnknownConsumedCatalogForwardedNative() {
    var catalog = makeEngine()
    let catBackend = runBackend(&catalog, [cc(0, 101, 0), cc(0, 100, 3), cc(0, 6, 9)])
    #expect(catBackend.events.isEmpty)
    var native = makeEngine(caps: nativeCaps)
    let natBackend = runBackend(&native, [cc(0, 101, 0), cc(0, 100, 3), cc(0, 6, 9)])
    #expect(natBackend.events.count == 3)  // All raw, in order.
}

/// CC71–78 在相容層當一般 CC 原樣送入（FluidSynth 後端再把 CC71–75 換成 generator）。
@Test func cc71to78ForwardedRawOnCatalog() {
    var engine = makeEngine()
    let backend = runBackend(&engine, [cc(0, 74, 100), cc(0, 71, 90), cc(0, 78, 10)])
    #expect(
        backend.events.map(\.event) == [
            .controlChange(controller: 74, value: 100),
            .controlChange(controller: 71, value: 90),
            .controlChange(controller: 78, value: 10),
        ])
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.controllers[74] == 100 && state.controllers[71] == 90)
}

/// NRPN 01xx（上游 synth.midi-bank-select=gs）：01 08/09/0A 轉 CC76/77/78，
/// 濾波／包絡 01 20/21/63/64/66 轉同義 CC74/71/73/75/72（Data MSB 取值），
/// 其餘 01xx 忽略。
@Test func nrpn01xxBecomesEquivalentCC() {
    var engine = makeEngine()
    // 未知 NRPN 01 7F：忽略。
    let ignored = runBackend(&engine, [cc(0, 99, 1), cc(0, 98, 0x7F), cc(0, 6, 80)])
    #expect(ignored.events.isEmpty)
    // 濾波截止 01 20、共鳴 01 21、起音 01 63、衰減 01 64、放音 01 66。
    let shaping = runBackend(
        &engine,
        [
            cc(0, 98, 0x20), cc(0, 6, 80), cc(0, 98, 0x21), cc(0, 6, 70), cc(0, 98, 0x63),
            cc(0, 6, 37), cc(0, 98, 0x64), cc(0, 6, 90), cc(0, 98, 0x66), cc(0, 6, 50),
        ])
    #expect(
        shaping.events.map(\.event) == [
            .controlChange(controller: 74, value: 80),
            .controlChange(controller: 71, value: 70),
            .controlChange(controller: 73, value: 37),
            .controlChange(controller: 75, value: 90),
            .controlChange(controller: 72, value: 50),
        ])
    // 顫音 01 08/09/0A → CC76/77/78。
    let backend = runBackend(
        &engine,
        [
            cc(0, 98, 0x08), cc(0, 6, 70), cc(0, 98, 0x09), cc(0, 6, 80), cc(0, 98, 0x0A),
            cc(0, 6, 90), cc(0, 38, 5),
        ])
    #expect(
        backend.events.map(\.event) == [
            .controlChange(controller: 76, value: 70),
            .controlChange(controller: 77, value: 80),
            .controlChange(controller: 78, value: 90),
        ])
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(
        state.controllers[76] == 70 && state.controllers[77] == 80 && state.controllers[78] == 90)
    #expect(state.controllers[73] == 37 && state.controllers[74] == 80)
}

@Test func pcPreservesCC74AndSelectsPreset() {
    var engine = makeEngine()
    let backend = runBackend(
        &engine, [cc(0, 74, 100), voice(.programChange, channel: 0, data1: 5)])
    #expect(engine.channelState(port: 0, channel: 0)!.controllers[74] == 100)
    #expect(
        backend.events.contains(where: {
            if case .selectPreset = $0.event { return true }
            return false
        }))
}

// MARK: - Catalog vs native preset paths

@Test func catalogNoDoubleSend() {
    var engine = makeEngine()
    let backend = runBackend(
        &engine,
        [
            cc(0, 0, 9), cc(0, 32, 5), voice(.programChange, channel: 0, data1: 5),
        ])
    #expect(backend.events.count == 1)
    if case .selectPreset(_, let bank, let program) = backend.events[0].event {
        #expect(bank == 0 && program == 5)  // GM bank bytes ignored.
    } else {
        Issue.record("expected selectPreset")
    }
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.lastFallback?.kind == .bankIgnored)
}

@Test func nativeActivePendingSplit() {
    var engine = makeEngine(standard: .gs, caps: nativeCaps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: nativeCaps)
    for input in [
        cc(0, 0, 9), voice(.programChange, channel: 0, data1: 5), cc(0, 0, 3),
    ] as [CompatInput] {
        run(&engine, input, backend: backend, output: &output)
    }
    let state = engine.channelState(port: 0, channel: 0)!
    // Active (at last PC) vs pending (written after): Chase restores both.
    #expect(state.selection == .native(bankMSB: 9, bankLSB: nil, program: 5))
    #expect(state.bankMSB == 3)
    // Native forwards everything raw, in order.
    let kinds = backend.events.map { $0.event }
    #expect(
        kinds == [
            .controlChange(controller: 0, value: 9), .programChange(5),
            .controlChange(controller: 0, value: 3),
        ])
}

// MARK: - Unresolved channels

@Test func unresolvedSuppressesAndResumes() {
    var engine = CompatEngine(profiles: [
        (
            standard: .gm1, caps: fullCaps, catalogs: [.gm1: pianoCatalog()]
        )
    ])
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // PC=5 misses (piano-only catalog): muted + diagnosed.
    run(&engine, voice(.programChange, channel: 0, data1: 5), backend: backend, output: &output)
    #expect(output.eventCount == 0 && output.diagnostic == .missingMelodicPreset)
    #expect(engine.channelState(port: 0, channel: 0)!.unresolved == true)
    // Note On suppressed, Note Off still delivered.
    run(
        &engine, voice(.noteOn, channel: 0, data1: 60, data2: 100), backend: backend,
        output: &output
    )
    #expect(output.eventCount == 0)
    run(&engine, voice(.noteOff, channel: 0, data1: 60), backend: backend, output: &output)
    #expect(output.eventCount == 1)
    // Staying muted is silent (edge-triggered).
    run(&engine, voice(.programChange, channel: 0, data1: 6), backend: backend, output: &output)
    #expect(output.diagnostic == nil)
    // Next success resumes (silently).
    run(&engine, voice(.programChange, channel: 0, data1: 0), backend: backend, output: &output)
    #expect(output.eventCount == 1 && output.diagnostic == nil)
    run(
        &engine, voice(.noteOn, channel: 0, data1: 60, data2: 100), backend: backend,
        output: &output
    )
    #expect(output.eventCount == 1)
}

@Test func unresolvedDrumNeverPiano() {
    var engine = CompatEngine(profiles: [
        (
            standard: .gm1, caps: fullCaps, catalogs: [.gm1: pianoCatalog()]
        )
    ])
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, voice(.programChange, channel: 9, data1: 8), backend: backend, output: &output)
    #expect(output.eventCount == 0 && output.diagnostic == .missingDrumPreset)
    // Nothing was selected (certainly not (0, 0) piano).
    #expect(engine.channelState(port: 0, channel: 9)!.selection == .none)
}

// MARK: - Drum keys

@Test func drumKeyParameterFlow() {
    var engine = makeEngine()
    let backend = runBackend(
        &engine,
        [
            cc(9, 99, 0x18), cc(9, 98, 60), cc(9, 6, 70),
        ])
    #expect(backend.events.count == 1)
    #expect(
        backend.events[0].event == .drumKeyParameter(key: 60, parameter: .pitchCoarse, value: 70))
    let state = engine.channelState(port: 0, channel: 9)!
    #expect(state.drumValue(key: 60, parameter: .pitchCoarse) == 70)
    #expect(state.drumEntries.count == 1)
}

@Test func drumFilterAndEnvelopeReachLastKey() {
    var engine = makeEngine()
    for (i, p) in [DrumKeyParameter.cutoff, .resonance, .attack, .decay].enumerated() {
        let backend = runBackend(&engine, [
            cc(9, 99, UInt8(0x14 + i)), cc(9, 98, 127), cc(9, 6, 30),
        ])
        #expect(backend.events.first?.event == .drumKeyParameter(key: 127, parameter: p, value: 30))
    }
    #expect(engine.channelState(port: 0, channel: 9)?.drumEntries.count == 4)
}

@Test func drumUnsupportedBackendDiagnosesOnce() {
    var caps = fullCaps
    caps.remove(.drumKeyParameters)
    var engine = makeEngine(caps: caps)
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: caps)
    let seq: [CompatInput] = [cc(9, 99, 0x18), cc(9, 98, 60), cc(9, 6, 70)]
    for input in seq { run(&engine, input, backend: backend, output: &output) }
    #expect(output.eventCount == 0 && output.diagnostic == .unsupportedDrumKeyParameter)
    // Stored anyway (Chase replays when the backend can).
    #expect(
        engine.channelState(port: 0, channel: 9)!.drumValue(key: 60, parameter: .pitchCoarse) == 70)
    // Second episode: deduped (song-scoped per port).
    for input in seq { run(&engine, input, backend: backend, output: &output) }
    #expect(output.diagnostic == nil)
}

@Test func drumPanZeroAndIndependentXGSends() {
    var engine = makeEngine(standard: .xg)
    let backend = runBackend(&engine, [
        cc(9, 99, 0x1C), cc(9, 98, 127), cc(9, 6, 0),
        cc(9, 99, 0x1D), cc(9, 98, 127), cc(9, 6, 10), cc(9, 38, 42),
        cc(9, 99, 0x1E), cc(9, 98, 127), cc(9, 6, 20),
        cc(9, 99, 0x1F), cc(9, 98, 127), cc(9, 6, 30),
    ])
    #expect(backend.events.map(\.event) == [
        .drumKeyParameter(key: 127, parameter: .pan, value: 0),
        .drumKeyParameter(key: 127, parameter: .reverbSend, value: 10),
        .drumKeyParameter(key: 127, parameter: .chorusSend, value: 20),
        .drumKeyParameter(key: 127, parameter: .delaySend, value: 30),
    ])
    #expect(engine.channelState(port: 0, channel: 9)?.drumEntries.count == 4)
}

@Test func gsDrumSetupTargetsAssignedPartsAndResetsOnMapOrKitChange() {
    var engine = makeEngine(standard: .gs)
    var arena = PayloadArena()
    let map1 = sysEx(.gsDrumKey(map: 1, key: 36, parameter: .level, value: 90), arena: &arena)
    let map2 = sysEx(.gsDrumKey(map: 2, key: 36, parameter: .pan, value: 20), arena: &arena)
    let assign = sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 1), arena: &arena)
    _ = runBackend(&engine, [assign])
    let writes = runBackend(&engine, [map1, map2])
    #expect(writes.events.map(\.channel) == [0, 9])
    let change = sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 2), arena: &arena)
    let changed = runBackend(&engine, [change, map2, cc(0, 121, 0)])
    #expect(changed.events.first?.event == .clearChannelDrumKeyParameters)
    #expect(engine.channelState(port: 0, channel: 0)?.drumEntries.count == 1)
    #expect(engine.channelState(port: 0, channel: 0)?.drumValue(key: 36, parameter: .pan) == 20)
    let kit = runBackend(&engine, [voice(.programChange, channel: 0, data1: 8)])
    #expect(kit.events.first?.event == .clearChannelDrumKeyParameters)
    #expect(engine.channelState(port: 0, channel: 0)?.drumEntries.isEmpty == true)
    #expect(engine.channelState(port: 0, channel: 9)?.drumValue(key: 36, parameter: .level) == 90)
    _ = runBackend(&engine, [sysEx(.reset(.gs), arena: &arena)])
    #expect(engine.channelState(port: 0, channel: 9)?.drumEntries.isEmpty == true)
    let resetWrites = runBackend(&engine, [map1])
    #expect(resetWrites.events.map(\.channel) == [9])
    var native = makeEngine(standard: .gs, caps: nativeCaps)
    #expect(runBackend(&native, [map1]).events.isEmpty)
    #expect(native.channelState(port: 0, channel: 9)?.drumEntries.isEmpty == true)
}

@Test func gsDrumChorusAndDelayLastWriteWinsAcrossSysExAndNRPN() {
    var engine = makeEngine(standard: .gs)
    var arena = PayloadArena()
    let delay = sysEx(.gsDrumKey(map: 1, key: 40, parameter: .delaySend, value: 77), arena: &arena)
    let sent = runBackend(&engine, [delay, cc(9, 99, 0x1E), cc(9, 98, 40), cc(9, 6, 80)])
    #expect(sent.events.map(\.event) == [
        .drumKeyParameter(key: 40, parameter: .chorusSend, value: 0),
        .drumKeyParameter(key: 40, parameter: .delaySend, value: 77),
        .drumKeyParameter(key: 40, parameter: .delaySend, value: 0),
        .drumKeyParameter(key: 40, parameter: .chorusSend, value: 80),
    ])
    #expect(engine.channelState(port: 0, channel: 9)?.drumValue(key: 40, parameter: .delaySend) == 0)
}

@Test func gsDrumSendNativeOnlyForwardsOriginalCCs() {
    var native = makeEngine(standard: .gs, caps: nativeCaps)
    let backend = runBackend(&native, [
        cc(9, 99, 0x1F), cc(9, 98, 40), cc(9, 6, 90),
        cc(9, 99, 0x1E), cc(9, 98, 40), cc(9, 6, 20),
    ])
    #expect(backend.events.map(\.event) == [
        .controlChange(controller: 99, value: 0x1F), .controlChange(controller: 98, value: 40),
        .controlChange(controller: 6, value: 90), .controlChange(controller: 99, value: 0x1E),
        .controlChange(controller: 98, value: 40), .controlChange(controller: 6, value: 20),
    ])
    let entries = native.channelState(port: 0, channel: 9)?.drumEntries
    #expect(entries?.count == 1)
    #expect(entries?.first?.parameter == .chorusSend)
}

@Test func drumNRPNMelodicIgnoredCatalogForwardedNative() {
    var catalog = makeEngine()
    let catBackend = runBackend(&catalog, [cc(0, 99, 0x18), cc(0, 98, 60), cc(0, 6, 70)])
    #expect(catBackend.events.isEmpty)
    #expect(catalog.channelState(port: 0, channel: 0)!.drumEntries.isEmpty)
    var native = makeEngine(caps: nativeCaps)
    let natBackend = runBackend(&native, [cc(0, 99, 0x18), cc(0, 98, 60), cc(0, 6, 70)])
    #expect(natBackend.events.count == 3)
}

// MARK: - GS/XG rhythm part flip reselects (upstream fluid_synth.c)

@Test func gsRhythmPartFlipReselectsStoredProgram() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    let src = PresetSourceID(rawValue: 1)
    // Channel 1 (index 0) melodic with program 0 stored.
    run(&engine, voice(.programChange, channel: 0, data1: 0), backend: backend, output: &output)
    backend.resetRecording()
    // Flag flips to drum: flag event first, then the drum-kit selection.
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 1), arena: &arena),
        backend: backend, output: &output)
    #expect(
        backend.events.map(\.event) == [
            .setDrumChannel(true), .selectPreset(source: src, bank: 128, program: 0),
        ])
    // Same flag again: nothing happens (only an actual flip reselects).
    backend.resetRecording()
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 1), arena: &arena),
        backend: backend, output: &output)
    #expect(backend.events.isEmpty)
    // Flip back to melodic: the stored program is re-selected in bank 0.
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: false, map: 0), arena: &arena),
        backend: backend, output: &output)
    #expect(
        backend.events.map(\.event) == [
            .setDrumChannel(false), .selectPreset(source: src, bank: 0, program: 0),
        ])
    // Already-drum channel 10 announced as drum: no flip, no reselect.
    backend.resetRecording()
    run(
        &engine, sysEx(.gsRhythmPart(channel: 9, isDrum: true, map: 1), arena: &arena),
        backend: backend, output: &output)
    #expect(backend.events.isEmpty)
}

@Test func gsGeneralUserRhythmSwitchWaitsForProgramChange() {
    let src = PresetSourceID(rawValue: 1)
    let catalog = PresetCatalog(entries: [
        PresetEntry(source: src, bank: 0, program: 43, name: "Bass", isGeneralUser: true),
        PresetEntry(source: src, bank: 0, program: 56, name: "Trumpet", isGeneralUser: true),
        PresetEntry(source: src, bank: 128, program: 56, name: "SFX", isGeneralUser: true),
    ])
    var engine = makeEngine(standard: .gs, catalogs: [.gs: catalog])
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    func send(_ input: CompatInput) {
        run(&engine, input, backend: backend, output: &output)
    }
    send(cc(0, 0, 127))
    send(voice(.programChange, channel: 0, data1: 56))
    #expect(backend.events.last?.event == .selectPreset(source: src, bank: 0, program: 43))
    send(cc(0, 0, 0))
    send(sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 1), arena: &arena))
    #expect(backend.events.last?.event == .selectPreset(source: src, bank: 128, program: 56))
    send(sysEx(.gsRhythmPart(channel: 0, isDrum: false, map: 0), arena: &arena))
    #expect(backend.events.last?.event == .selectPreset(source: src, bank: 0, program: 43))
    send(voice(.programChange, channel: 0, data1: 56))
    #expect(backend.events.last?.event == .selectPreset(source: src, bank: 0, program: 56))
}

@Test func gsRhythmPartFlipUsesStoredNonZeroProgram() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, voice(.programChange, channel: 0, data1: 5), backend: backend, output: &output)
    backend.resetRecording()
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: false, map: 0), arena: &arena),
        backend: backend, output: &output)
    #expect(backend.events.isEmpty)  // melodic -> melodic: no flip
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: true, map: 1), arena: &arena),
        backend: backend, output: &output)
    run(
        &engine, sysEx(.gsRhythmPart(channel: 0, isDrum: false, map: 0), arena: &arena),
        backend: backend, output: &output)
    // Flip back to melodic re-selects bank 0 program 5 (program was kept).
    #expect(
        backend.events.last?.event
            == .selectPreset(source: PresetSourceID(rawValue: 1), bank: 0, program: 5))
}

@Test func xgPartModeFlipReselectsAndNativeDoesNot() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(
        &engine, sysEx(.xgPartMode(channel: 0, mode: .drum), arena: &arena), backend: backend,
        output: &output)
    #expect(
        backend.events.map(\.event) == [
            .setDrumChannel(true),
            .selectPreset(source: PresetSourceID(rawValue: 1), bank: 128, program: 0),
        ])
    // Native (no presetSelection): only the flag event, no program change.
    var native = makeEngine(caps: nativeCaps)
    let nativeBackend = RecordingBackend(supportedPortCount: 4, capabilities: nativeCaps)
    run(
        &native, sysEx(.xgPartMode(channel: 0, mode: .drum), arena: &arena),
        backend: nativeBackend, output: &output)
    #expect(nativeBackend.events.map(\.event) == [.setDrumChannel(true)])
}

// MARK: - MT-32 degraded mode

@Test func mt32ProgramMapping() {
    var engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    let backend = runBackend(&engine, [voice(.programChange, channel: 1, data1: 41)])
    // Ice Rain (41) -> GM 96 (ScummVM table).
    #expect(backend.events.count == 1)
    if case .selectPreset(_, let bank, let program) = backend.events[0].event {
        #expect(bank == 0 && program == 96)
    } else {
        Issue.record("expected selectPreset")
    }
}

@Test func mt32RhythmChannelPCIgnored() {
    var engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    let backend = runBackend(&engine, [voice(.programChange, channel: 9, data1: 5)])
    #expect(backend.events.isEmpty)
    #expect(engine.channelState(port: 0, channel: 9)!.selection == .none)
}

@Test func mt32UnassignedSuppressed() {
    var engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // Channel 1 (index 0): no factory part -> Note On suppressed, Off passes.
    run(
        &engine, voice(.noteOn, channel: 0, data1: 60, data2: 100), backend: backend,
        output: &output
    )
    #expect(output.eventCount == 0)
    run(&engine, voice(.noteOff, channel: 0, data1: 60), backend: backend, output: &output)
    #expect(output.eventCount == 1)
}

@Test func mt32RhythmRemapRoundTrip() {
    var engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    let backend = runBackend(
        &engine,
        [
            voice(.noteOn, channel: 9, data1: 60, data2: 100),
            voice(.noteOff, channel: 9, data1: 60),
        ])
    #expect(backend.events.count == 2)
    if case .noteOn(let note, _) = backend.events[0].event {
        #expect(note == 60)  // Identity (no verified divergences).
    }
}

@Test func mt32AssignmentFlips() {
    var engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // Move rhythm to channel 1 (index 0); channel 10 loses its part.
    let assignment = MT32ChannelAssignment([1, 2, 3, 4, 5, 6, 7, 8, 0])
    run(
        &engine, sysEx(.mt32ChannelAssignment(assignment), arena: &arena), backend: backend,
        output: &output)
    #expect(output.eventCount == 2)
    #expect(output.events[0]!.event == .setDrumChannel(true) && output.events[0]!.channel == 0)
    #expect(output.events[1]!.event == .setDrumChannel(false) && output.events[1]!.channel == 9)
    // Channel 10 now unassigned: suppressed.
    run(
        &engine, voice(.noteOn, channel: 9, data1: 60, data2: 100), backend: backend,
        output: &output
    )
    #expect(output.eventCount == 0)
}

@Test func mt32DefaultBendRange12() {
    let engine = CompatEngine(profiles: [
        (
            standard: .mt32, caps: fullCaps, catalogs: [.mt32: gmCatalog()]
        )
    ])
    #expect(engine.channelState(port: 0, channel: 1)!.bendRangeSemitones == 12)
    // Reset output carries no per-channel range (backend.reset contract owns it).
    var mutable = engine
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var output = CompatOutput()
    run(&mutable, sysEx(.reset(.gm1), arena: &arena), backend: backend, output: &output)
    #expect(output.eventCount == 16)  // Drums only.
}

// MARK: - Port controls, effects, tuning, display, raw

@Test func masterVolumeAndTuning() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, sysEx(.masterVolume(level: 0.5), arena: &arena), backend: backend, output: &output)
    #expect(output.calls[0]! == .setMasterVolume(port: 0, gain: 0.5))
    run(
        &engine, sysEx(.masterCoarseTuning(semitones: 2), arena: &arena), backend: backend,
        output: &output)
    run(
        &engine, sysEx(.masterFineTuning(cents: 100), arena: &arena), backend: backend,
        output: &output)
    // Last-writer each, sent combined.
    #expect(output.calls[0]! == .setMasterTuning(port: 0, coarseSemitones: 2, fineCents: 100))
    // Missing caps: skip + diagnose once.
    var bare = makeEngine(caps: [.presetSelection])
    run(
        &bare, sysEx(.masterFineTuning(cents: 10), arena: &arena), backend: backend, output: &output
    )
    #expect(output.callCount == 0 && output.diagnostic == .masterTuningUnsupported)
    run(
        &bare, sysEx(.masterFineTuning(cents: 20), arena: &arena), backend: backend, output: &output
    )
    #expect(output.diagnostic == nil)
}

@Test func octaveAndMTSGating() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    var tuning = OctaveTuning()
    tuning[0] = 5
    run(
        &engine, sysEx(.scaleTuning(channel: 3, tuning: tuning), arena: &arena), backend: backend,
        output: &output)
    #expect(output.calls[0]! == .setOctaveTuning(port: 0, channel: 3, tuning: tuning))
    #expect(engine.channelState(port: 0, channel: 3)!.octaveTuning[0] == 5)
    run(
        &engine, sysEx(.mtsPassthrough(data: [0xF0, 0x7F, 0x7F]), arena: &arena), backend: backend,
        output: &output)
    #expect(output.eventCount == 1)
    // Missing caps: diagnosed, state still tracks scale (backend-agnostic truth).
    var bare = makeEngine(caps: [.presetSelection])
    run(
        &bare, sysEx(.scaleTuning(channel: 3, tuning: tuning), arena: &arena), backend: backend,
        output: &output)
    #expect(output.callCount == 0 && output.diagnostic == .octaveTuningUnsupported)
    #expect(bare.channelState(port: 0, channel: 3)!.octaveTuning[0] == 5)
    run(
        &bare, sysEx(.mtsPassthrough(data: [0xF0]), arena: &arena), backend: backend,
        output: &output
    )
    #expect(output.eventCount == 0 && output.diagnostic == .mtsTuningUnsupported)
}

@Test func effectCapGating() {
    var engine = makeEngine()
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    // Reverb macro with caps: applied + sent.
    run(
        &engine, sysEx(.effect(.gsReverbMacro(3)), arena: &arena), backend: backend, output: &output
    )
    #expect(output.callCount == 1 && output.diagnostic == nil)
    // Missing reverb block: skipped + diagnosed.
    var caps = fullCaps
    caps.remove(.reverb)
    var bare = makeEngine(caps: caps)
    run(&bare, sysEx(.effect(.gsReverbMacro(3)), arena: &arena), backend: backend, output: &output)
    #expect(output.callCount == 0 && output.diagnostic == .unsupportedEffect)
}

@Test func displayPassthroughAndRaw() {
    var engine = makeEngine(caps: [.presetSelection, .rawSysEx])
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    let text = HardwareDisplayEvent.lcdText(source: .mt32, text: "HI")
    run(&engine, sysEx(.hardwareDisplay(text), arena: &arena), backend: backend, output: &output)
    #expect(output.display == text)
    #expect(output.eventCount == 1)  // Raw MT-32 forwarded to rawSysEx backend.
    var plain = makeEngine()
    run(&plain, sysEx(.hardwareDisplay(text), arena: &arena), backend: backend, output: &output)
    #expect(output.display == text && output.eventCount == 0)
    // Undecoded raw: gated on rawSysEx too.
    let slice = arena.append([0xF0, 0x41] as [UInt8])
    var raw = CompatEngine(profiles: [(standard: .mt32, caps: [.rawSysEx], catalogs: [:])])
    run(
        &raw, .sysExRaw(port: 0, handle: SysExHandle(slice: slice)), backend: backend,
        output: &output)
    #expect(output.eventCount == 1)
    run(
        &plain, .sysExRaw(port: 0, handle: SysExHandle(slice: slice)), backend: backend,
        output: &output)
    #expect(output.eventCount == 0)
}

// MARK: - Engine management

@Test func exchangeStorageAndRecap() {
    var a = makeEngine(standard: .gm1)
    var b = makeEngine(standard: .gs)
    a.exchangeStorage(with: &b)
    #expect(a.portState(port: 0)!.activeStandard == .gs)
    #expect(b.portState(port: 0)!.activeStandard == .gm1)
    // Backend swap re-arms capability diagnostics.
    var engine = makeEngine(caps: [.presetSelection])
    var output = CompatOutput()
    var arena = PayloadArena()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(
        &engine, sysEx(.mtsPassthrough(data: [0xF0]), arena: &arena), backend: backend,
        output: &output)
    #expect(output.diagnostic == .mtsTuningUnsupported)
    engine.setBackendCaps(port: 0, caps: [.presetSelection], catalogs: [:])
    run(
        &engine, sysEx(.mtsPassthrough(data: [0xF0]), arena: &arena), backend: backend,
        output: &output)
    #expect(output.diagnostic == .mtsTuningUnsupported)
}

@Test func velocityZeroIsNoteOffEverywhere() {
    var engine = CompatEngine(profiles: [
        (
            standard: .gm1, caps: fullCaps, catalogs: [.gm1: pianoCatalog()]
        )
    ])
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
    run(&engine, voice(.programChange, channel: 0, data1: 5), backend: backend, output: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.unresolved == true)
    run(&engine, voice(.noteOn, channel: 0, data1: 60, data2: 0), backend: backend, output: &output)
    #expect(output.eventCount == 1)
    if case .noteOff(let note, _) = output.events[0]!.event {
        #expect(note == 60)
    } else {
        Issue.record("expected noteOff")
    }
}

@Test func xgDanceKitRemapsDrumKeysWithGeneralUserCatalog() {
    let gu = PresetSourceID(rawValue: 1)
    let catalog = PresetCatalog(entries: [
        PresetEntry(source: gu, bank: 128, program: 0, name: "Standard 1", isGeneralUser: true),
        PresetEntry(source: gu, bank: 128, program: 26, name: "Dance", isGeneralUser: true),
    ])
    var engine = CompatEngine(profiles: [
        (standard: .xg, caps: [.presetSelection], catalogs: [.xg: catalog])
    ])
    var output = CompatOutput()
    let backend = RecordingBackend(supportedPortCount: 1, capabilities: [.presetSelection])
    run(&engine, cc(9, 0, 127), backend: backend, output: &output)
    run(&engine, voice(.programChange, channel: 9, data1: 27), backend: backend, output: &output)
    #expect(engine.generalUserDrumKey(port: 0, channel: 9, note: 13) == 86)
    #expect(engine.generalUserDrumKey(port: 0, channel: 9, note: 25) == 38)
    #expect(engine.generalUserDrumKey(port: 0, channel: 9, note: 36) == 36)
    for note: UInt8 in [85, 86, 87] {
        #expect(engine.generalUserDrumKey(port: 0, channel: 9, note: note) == 255)
    }
}
