// SPDX-License-Identifier: GPL-3.0-or-later
import MidiCompat
import MidiEngineCore
@testable import MidiEngineKit
import MidiSequencer
import Testing

private func scFold(
    _ from: ChannelState, _ to: ChannelState, events: [MergedEvent] = [],
    arena: PayloadArena = PayloadArena(), setup: Set<UInt32> = []
) -> [BackendEvent] {
    func snapshot(_ channel: ChannelState) -> ChaseTargetState {
        var port = PortState(standard: .gs)
        port.channels[0] = channel
        return ChaseTargetState(ports: [port], pacingWrites: [])
    }
    let start = snapshot(from)
    let index = KeyframeIndex(keyframes: [], loopStartState: start, loopEndState: snapshot(to))
    return SongPreparer.firmwareLoopRestore(
        start: start, index: index, base: CompatEngine(profiles: [(.gs, [.firmwareSysEx], [:])]),
        events: events, loop: LoopRange(startTick: 10, endTick: 20, enabled: true),
        arena: arena, setup: setup).events.map(\.event)
}

@Test func scFoldRestoresOnlyChangedNativeState() {
    var start = ChannelState()
    start.selection = .native(bankMSB: 8, bankLSB: nil, program: 5)
    start.bankMSB = 9
    #expect(scFold(start, start).isEmpty)
    var end = start
    end.selection = .native(bankMSB: 9, bankLSB: nil, program: 5)
    end.controllers[7] = 60
    end.pitchBend = 1234
    #expect(scFold(start, end) == [
        .controlChange(controller: 0, value: 8), .programChange(5),
        .controlChange(controller: 0, value: 9), .controlChange(controller: 7, value: 100),
        .pitchBend(value: 8192),
    ])
}

@Test func scFoldSkipsReplayedCCAndRearmsParkedPedal() {
    var start = ChannelState()
    start.controllers[64] = 127
    var end = start
    end.controllers[7] = 12
    let cc = RawMIDIEvent(tick: 10, kind: .controlChange, channel: 0, port: 0,
        data1: 7, data2: 12, payload: .inlineValue(value: 0, length: 0))
    let events = [MergedEvent(event: cc, track: 0, priority: 0)]
    #expect(scFold(start, end, events: events) == [.controlChange(controller: 64, value: 127)])
}

@Test func scFoldUsesOriginalSetupHandleOnlyForChangedDT1() {
    var arena = PayloadArena()
    func packet(_ tick: UInt32, _ value: UInt8) -> MergedEvent {
        let bytes: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 1, 0x33, value, 0, 0xF7]
        let event = RawMIDIEvent(tick: tick, kind: .sysEx, channel: 0, port: 0,
            data1: 0, data2: 0, payload: .arena(arena.append(bytes)))
        return MergedEvent(event: event, track: 0, priority: 0)
    }
    let setup = packet(10, 44), later = packet(15, 80), back = packet(18, 44)
    let slice = setup.event.payloadSlice!
    let state = ChannelState()
    #expect(scFold(state, state, events: [setup, later], arena: arena, setup: [slice.offset])
        == [.sysEx(SysExHandle(slice: slice))])
    #expect(scFold(state, state, events: [setup, later, back], arena: arena, setup: [slice.offset]).isEmpty)
    #expect(scFold(state, state, events: [setup, later], arena: arena).isEmpty)
}

@Test func scFoldResetsUnknownStateAndReplaysPrefixInOrder() {
    var arena = PayloadArena()
    func packet(_ tick: UInt32, _ bytes: [UInt8]) -> MergedEvent {
        let e = RawMIDIEvent(tick: tick, kind: .sysEx, channel: 0, port: 0,
            data1: 0, data2: 0, payload: .arena(arena.append(bytes)))
        return MergedEvent(event: e, track: 0, priority: 0)
    }
    func voice(_ tick: UInt32, _ kind: RawMIDIEvent.Kind, _ a: UInt8, _ b: UInt8) -> MergedEvent {
        let e = RawMIDIEvent(tick: tick, kind: kind, channel: 0, port: 0,
            data1: a, data2: b, payload: .inlineValue(value: 0, length: 0))
        return MergedEvent(event: e, track: 0, priority: 0)
    }
    let dt1: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40]
    let block = packet(0, dt1 + [1, 0x33, 40, 50, 0, 0xF7])
    let override = packet(4, dt1 + [1, 0x34, 60, 0, 0xF7])
    let prefix = [block, voice(2, .controlChange, 7, 80), voice(3, .noteOn, 64, 90),
        override, voice(5, .programChange, 8, 0), voice(10, .controlChange, 1, 5)]
    let volume = packet(12, dt1 + [0, 4, 0, 0x3C, 0xF7])
    let reset = packet(12, [0xF0, 0x7E, 0x7F, 9, 1, 0xF7])
    let originalReset = packet(0, [0xF0, 0x7E, 0x7F, 9, 1, 0xF7])
    #expect(ResetMarker.classify(arena[originalReset.event.payloadSlice!]) == .gm1)
    let overlap = packet(12, dt1 + [1, 0x33, 10, 0, 0xF7])
    let nrpn = [voice(12, .controlChange, 99, 1), voice(13, .controlChange, 98, 8),
        voice(14, .controlChange, 6, 40)]
    let start = ChaseTargetState(ports: [PortState(standard: .gs)], pacingWrites: [])
    let index = KeyframeIndex(keyframes: [], loopStartState: start, loopEndState: start)
    let first = block.event.payloadSlice!
    func plan(_ events: [MergedEvent]) -> (events: [CompatEvent], reset: Bool) {
        SongPreparer.firmwareLoopRestore(
            start: start, index: index, base: CompatEngine(profiles: [(.gs, [.firmwareSysEx], [:])]),
            events: events, loop: LoopRange(startTick: 10, endTick: 20, enabled: true),
            arena: arena, setup: [first.offset])
    }
    for body in [[volume], [reset], [overlap], nrpn] {
        let result = plan(prefix + body)
        #expect(result.reset)
        #expect(result.events.map(\.event) == [
            .sysEx(SysExHandle(slice: first)), .controlChange(controller: 7, value: 80),
            .sysEx(SysExHandle(slice: override.event.payloadSlice!)), .programChange(8),
        ])
    }
    let original = plan([originalReset, volume])
    #expect(!original.reset)
    #expect(original.events.map(\.event) == [.sysEx(SysExHandle(slice: originalReset.event.payloadSlice!))])
    #expect(plan([volume]).reset)
    #expect(plan([volume]).events.isEmpty)
    #expect(!plan(prefix).reset)
    #expect(plan(prefix).events.isEmpty)
}
