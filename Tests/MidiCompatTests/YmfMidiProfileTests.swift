// SPDX-License-Identifier: GPL-3.0-or-later
// ymfmidi-profile Compat behavior: original-mode driver parity diverges
// from the RP-015/§5.5 defaults in exactly three places — CC7 reset
// default 127, CC121 ignored (raw forward, no tracked-state reset, no
// compensation), and undecodable SysEx delivery to the driver's raw
// entry point. Every other backend (professional YMF262 included) must
// keep the legacy behavior byte-for-byte.

import MidiCompat
import MidiEngineCore
import Testing

private let ymCaps: BackendCapabilities = [.masterVolume, .ignoresHoldPedals, .ymfmidi]
private let proCaps: BackendCapabilities = [.masterVolume]

private func ymEngine(
    standard: MIDIStandard = .gm1, caps: BackendCapabilities = ymCaps
) -> CompatEngine {
    CompatEngine(profiles: [(standard: standard, caps: caps, catalogs: [:])])
}

private func ymVoice(
    _ kind: RawMIDIEvent.Kind, channel: UInt8, data1: UInt8, data2: UInt8 = 0
) -> CompatInput {
    .voice(
        RawMIDIEvent(
            tick: 0, kind: kind, channel: channel, port: 0,
            data1: data1, data2: data2, payload: .inlineValue(value: 0, length: 0)
        ))
}

private func ymCC(_ channel: UInt8, _ controller: UInt8, _ value: UInt8) -> CompatInput {
    ymVoice(.controlChange, channel: channel, data1: controller, data2: value)
}

private func ymEvents(_ output: CompatOutput) -> [BackendEvent] {
    (0..<output.eventCount).compactMap { output.events[$0]?.event }
}

@Test func ymfmidiFlagIsADriverProfileNotAGenericCapability() {
    #expect(BackendCapabilities.ymfmidi.rawValue == 1 << 16)
    // Test doubles built on `.all` must never silently become ymfmidi drivers.
    #expect(!BackendCapabilities.all.contains(.ymfmidi))
    #expect(BackendCapabilities.all.contains(.rawSysEx))
}

@Test func ymfmidiResetDefaultVolumeIs127ProfessionalAndAllStay100() {
    #expect(ymEngine().channelState(port: 0, channel: 0)!.controllers[7] == 127)
    #expect(ymEngine().channelState(port: 0, channel: 9)!.controllers[7] == 127)
    #expect(ymEngine(caps: proCaps).channelState(port: 0, channel: 0)!.controllers[7] == 100)
    #expect(ymEngine(caps: .all).channelState(port: 0, channel: 0)!.controllers[7] == 100)

    // Load-side reset restores 127 (never the song's earlier CC7).
    var engine = ymEngine()
    var output = CompatOutput()
    engine.process(ymCC(0, 7, 42), into: &output)
    engine.reset(port: 0, standard: .gs, into: &output)
    #expect(output.calls[0] == .reset(port: 0, standard: .gs))
    #expect(engine.channelState(port: 0, channel: 0)!.controllers[7] == 127)
    #expect(engine.portState(port: 0)!.activeStandard == .gs)

    // Decoded SysEx reset: single .reset call carrying the effective
    // standard (the backend sets its midiType from it), no raw packet
    // forwarding, and the 127 default re-applied.
    var arena = PayloadArena()
    let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
    engine.process(ymCC(0, 7, 42), into: &output)
    engine.process(.sysEx(port: 0, decoded: .reset(.xg), handle: handle), into: &output)
    #expect(output.calls[0] == .reset(port: 0, standard: .xg))
    #expect(engine.channelState(port: 0, channel: 0)!.controllers[7] == 127)
    #expect(engine.portState(port: 0)!.activeStandard == .xg)
    #expect(
        !ymEvents(output).contains(where: {
            if case .sysEx = $0 { return true }
            return false
        }))
}

@Test func ymfmidiCC121ForwardedRawTrackedStateUntouched() {
    var engine = ymEngine()
    var output = CompatOutput()
    // Dirty every piece of state RP-015 would reset: bend off-center,
    // mod wheel up, RPN 0/0 selected with range 12, poly pressure held.
    engine.process(ymCC(0, 1, 99), into: &output)
    engine.process(ymVoice(.pitchBend, channel: 0, data1: 16, data2: 78), into: &output)  // 10000
    engine.process(ymCC(0, 101, 0), into: &output)
    engine.process(ymCC(0, 100, 0), into: &output)
    engine.process(ymCC(0, 6, 12), into: &output)
    engine.process(ymVoice(.polyPressure, channel: 0, data1: 60, data2: 77), into: &output)

    engine.process(ymCC(0, 121, 0), into: &output)

    // Exactly the raw message reaches the driver (which ignores it);
    // no pitch-bend centering or other compensation events.
    #expect(ymEvents(output) == [.controlChange(controller: 121, value: 0)])
    #expect(output.callCount == 0)
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.pitchBend == 10000)
    #expect(state.controllers[1] == 99)
    #expect(state.selectorMode == .rpn)
    #expect(state.bendRangeSemitones == 12)
    #expect(state.polyPressureMaskLo & (UInt64(1) << 60) != 0)

    // Professional path unchanged: CC121 still centers and compensates.
    var pro = ymEngine(caps: proCaps)
    pro.process(ymVoice(.pitchBend, channel: 0, data1: 16, data2: 78), into: &output)
    pro.process(ymCC(0, 121, 0), into: &output)
    #expect(pro.channelState(port: 0, channel: 0)!.pitchBend == 8192)
    #expect(ymEvents(output).contains(.pitchBend(value: 8192)))
}

@Test func ymfmidiRawSysExForwardedProfessionalDroppedRawSysExUnchanged() {
    var arena = PayloadArena()
    let handle = SysExHandle(slice: arena.append([0xF0, 0x41, 0x10, 0x42, 0x12, 0xF7] as [UInt8]))
    var output = CompatOutput()

    var ym = ymEngine()
    ym.process(.sysExRaw(port: 0, handle: handle), into: &output)
    #expect(ymEvents(output) == [.sysEx(handle)])

    var pro = ymEngine(caps: proCaps)
    pro.process(.sysExRaw(port: 0, handle: handle), into: &output)
    #expect(output.eventCount == 0)

    var raw = ymEngine(caps: [.masterVolume, .rawSysEx])
    raw.process(.sysExRaw(port: 0, handle: handle), into: &output)
    #expect(ymEvents(output) == [.sysEx(handle)])
}

@Test func ymfmidiBankSelectForwardedVerbatimForDriverInterpretation() {
    // The driver reads CC0/CC32 per its SysEx-set midiType; Compat's job
    // is delivering the pending bank bytes and program in order.
    var engine = ymEngine(standard: .gs)
    var output = CompatOutput()
    engine.process(ymCC(0, 0, 3), into: &output)
    #expect(ymEvents(output) == [.controlChange(controller: 0, value: 3)])
    engine.process(ymCC(0, 32, 5), into: &output)
    #expect(ymEvents(output) == [.controlChange(controller: 32, value: 5)])
    engine.process(ymVoice(.programChange, channel: 0, data1: 9), into: &output)
    #expect(ymEvents(output) == [.programChange(9)])
    let state = engine.channelState(port: 0, channel: 0)!
    #expect(state.bankMSB == 3 && state.bankLSB == 5)
}

@Test func ymfmidiSetBackendCapsAdoptsDriverDefaultVolume() {
    var engine = ymEngine(caps: proCaps)
    var output = CompatOutput()
    engine.process(ymCC(0, 7, 55), into: &output)
    #expect(engine.channelState(port: 0, channel: 0)!.controllers[7] == 55)
    // Mode switch rebuilds the backend; the new driver powers on at 127,
    // and tracked state must agree before the next load/reset.
    engine.setBackendCaps(port: 0, caps: ymCaps, catalogs: [:])
    #expect(engine.channelState(port: 0, channel: 0)!.controllers[7] == 127)
}
