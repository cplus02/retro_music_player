// SPDX-License-Identifier: GPL-3.0-or-later
// E12: keyframes + chase consistency (§6.3, §6.4, §9.2: ChannelState ==).

import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// Shared fixtures (fullCaps, gmCatalog, voice) live in
// SoftLimiterAndAudioTests.swift (internal, E17/E18-shared).

private func mergeFixture(
    _ tracks: [ParsedMIDIFile.Track], arena: PayloadArena
) -> [MergedEvent] {
    // Fixture merge (tiny inputs, 1 MiB throwaway budget — cannot exceed).
    var budget = MemoryBudget(limit: 1 << 20)
    return try! TrackMerger().merge(tracks: tracks, arena: arena, budget: &budget)
}

private func makeBase(standard: MIDIStandard = .gm1, caps: BackendCapabilities = fullCaps)
    -> CompatEngine
{
    CompatEngine(profiles: [
        (
            standard: standard, caps: caps,
            catalogs: [.gm1: gmCatalog(), .gs: gmCatalog(), .xg: gmCatalog(), .gm2: gmCatalog()]
        )
    ])
}

private func routing1to1() -> PortRouting {
    PortRouting.build(
        sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold
    )
}

private func sysEx(_ bytes: [UInt8], tick: UInt32, arena: inout PayloadArena) -> RawMIDIEvent {
    let slice = arena.append(bytes)
    return RawMIDIEvent(
        tick: tick, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
        payload: .arena(slice)
    )
}

private let gsReset: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7]
private let xgReset: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]

/// Rich fixture: setup at tick 0, mid-song XG reset, notes throughout.
private func richSong(arena: inout PayloadArena) -> (events: [MergedEvent], endTick: UInt32) {
    let scale: [UInt8] =
        [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x11, 0x40, 69]
        + [UInt8](repeating: 64, count: 11) + [0x69, 0xF7]
    let raw: [RawMIDIEvent] = [
        sysEx(gsReset, tick: 0, arena: &arena),
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 8),
        voice(.programChange, tick: 0, channel: 0, data1: 40),
        voice(.controlChange, tick: 0, channel: 0, data1: 7, data2: 90),
        voice(.controlChange, tick: 0, channel: 0, data1: 74, data2: 100),
        voice(.controlChange, tick: 0, channel: 0, data1: 101, data2: 0),
        voice(.controlChange, tick: 0, channel: 0, data1: 100, data2: 0),
        voice(.controlChange, tick: 0, channel: 0, data1: 6, data2: 12),
        voice(.controlChange, tick: 0, channel: 0, data1: 38, data2: 20),
        voice(.controlChange, tick: 0, channel: 9, data1: 99, data2: 0x18),
        voice(.controlChange, tick: 0, channel: 9, data1: 98, data2: 60),
        voice(.controlChange, tick: 0, channel: 9, data1: 6, data2: 70),
        sysEx(
            [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x04, 0x40, 0x7C, 0xF7], tick: 0,
            arena: &arena
        ),
        sysEx([0xF0, 0x7F, 0x7F, 0x04, 0x03, 0x00, 0x40, 0xF7], tick: 0, arena: &arena),
        sysEx([0xF0, 0x7F, 0x7F, 0x04, 0x04, 0x00, 0x42, 0xF7], tick: 0, arena: &arena),
        sysEx(
            [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x30, 0x03, 0x0C, 0xF7], tick: 0,
            arena: &arena
        ),
        sysEx(scale, tick: 0, arena: &arena),
        sysEx(
            [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x11, 0x15, 0x01, 0x19, 0xF7], tick: 0,
            arena: &arena
        ),
        sysEx(
            [0xF0, 0x41, 0x10, 0x16, 0x12, 0x04, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x72, 0xF7],
            tick: 0, arena: &arena
        ),
        voice(.noteOn, tick: 480, channel: 0, data1: 60, data2: 90),
        voice(.noteOff, tick: 960, channel: 0, data1: 60),
        sysEx(xgReset, tick: 9600, arena: &arena),
        voice(.controlChange, tick: 9600, channel: 0, data1: 0, data2: 0),
        voice(.programChange, tick: 9600, channel: 0, data1: 5),
        voice(.controlChange, tick: 9600, channel: 0, data1: 74, data2: 80),
        voice(.noteOn, tick: 14400, channel: 0, data1: 64, data2: 90),
        voice(.noteOff, tick: 14880, channel: 0, data1: 64),
    ]
    let track = ParsedMIDIFile.Track(events: raw, endTick: 19200)
    let merged = mergeFixture([track], arena: arena)
    return (merged, 19200)
}

/// Live play-through to T (feeds everything, notes included) for == checks.
private func livePorts(
    events: [MergedEvent], toTick tick: UInt32, base: CompatEngine, routing: PortRouting,
    arena: PayloadArena
) -> [PortState] {
    var engine = base
    var output = CompatOutput()
    var scratchArena = PayloadArena()
    let dummy = SysExHandle(slice: scratchArena.append([0xF0, 0xF7] as [UInt8]))
    let decoder = SysExDecoder()
    for merged in events {
        let event = merged.event
        guard event.tick < tick else { break }
        switch event.kind {
        case .noteOn, .noteOff, .polyPressure, .controlChange, .programChange, .channelPressure,
            .pitchBend:
            guard let dest = routing[event.port, event.channel] else { continue }
            engine.process(
                .voice(
                    RawMIDIEvent(
                        tick: event.tick, kind: event.kind, channel: dest.channel, port: dest.port,
                        data1: event.data1, data2: event.data2, payload: event.payload
                    )),
                into: &output
            )
        case .sysEx:
            guard let slice = event.payloadSlice else { continue }
            for decoded in decoder.decode(arena[slice]).events {
                engine.process(
                    .sysEx(port: event.port, decoded: decoded, handle: dummy), into: &output
                )
            }
        case .escape, .meta:
            break
        }
    }
    return (0..<engine.portCount).map { engine.portState(port: UInt8($0))! }
}

// MARK: - Keyframe cadence + budget

@Test func keyframeCadenceAndGaps() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget
    )
    // State at tick 0, mid-song reset at tick 9600 (10 s): snapshots at both.
    #expect(index.keyframes.count == 2)
    #expect(index.keyframes.map { $0.tick } == [0, 9600])
    for keyframe in index.keyframes {
        #expect(events[keyframe.nextEventIndex].event.tick > keyframe.tick)
    }
    // Long tail without state events adds nothing (notes only).
    #expect(index.keyframes.allSatisfy { $0.songSeconds <= 10.1 })
}

@Test func keyframeBudgetSparsifies() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var full = MemoryBudget()
    let dense = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &full
    )
    #expect(dense.keyframes.count == 2)
    // Starve the budget: scratch + log + one snapshot fit, the second
    // snapshot drops out (interval doubles), build still succeeds.
    let snapshotBytes = 16 * MemoryLayout<ChannelState>.stride + 1024 + 1024
    var starved = MemoryBudget(limit: snapshotBytes * 2 + 100)
    let sparse = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &starved
    )
    #expect(sparse.keyframes.count < dense.keyframes.count)
    // And consistency still holds (replay-from-start fallback).
    let target = StateChaser.computeTargetState(
        atTick: 14400, events: events, keyframes: sparse, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    let live = livePorts(
        events: events, toTick: 14400, base: makeBase(), routing: routing1to1(), arena: arena
    )
    #expect(target.ports == live)
}

// MARK: - Chase consistency (the §9.2 == property)

@Test func chaseMatchesLiveCatalog() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget
    )
    for tick in [4800, 9600, 14400] as [UInt32] {
        let target = StateChaser.computeTargetState(
            atTick: tick, events: events, keyframes: index, routing: routing1to1(),
            arena: arena, baseEngine: makeBase()
        )
        let live = livePorts(
            events: events, toTick: tick, base: makeBase(), routing: routing1to1(), arena: arena
        )
        #expect(target.ports == live, "mismatch at tick \(tick)")
    }
    // Post-reset state really is post-reset (shaping + program from tick 9600).
    let target = StateChaser.computeTargetState(
        atTick: 14400, events: events, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    let channel = target.ports[0].channels[0]
    #expect(channel.shapingRaw[shapingIndex(.filterCutoff)] == 80)
    if case .catalog(_, _, let program) = channel.selection {
        #expect(program == 5)
    } else {
        Issue.record("expected catalog selection")
    }
    #expect(target.ports[0].activeStandard == .xg)
    // MT-32 writes collected from the tick-0 upload (device preserved).
    #expect(target.mt32Writes.count == 1)
    #expect(target.mt32Writes[0].device == 0x10)
    #expect(target.mt32Writes[0].address == 0x040000)
    #expect(target.mt32Writes[0].data == [1, 2, 3, 4])
}

@Test func mt32LogRetainsDevicesAndOrder() throws {
    // E23: the E12 log keeps device bytes (channel-specific replay needs
    // them) in tick order; targets slice tick < T.
    var arena = PayloadArena()
    func dt1(_ device: UInt8, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0xF0, 0x41, device, 0x16, 0x12, a, b, c] + data
        out.append(SysExDecoder.rolandChecksum(of: out[5...]))
        out.append(0xF7)
        return out
    }
    let raw: [RawMIDIEvent] = [
        sysEx(dt1(0x10, 0x03, 0x00, 0x00, [1, 2]), tick: 0, arena: &arena),
        sysEx(dt1(0x05, 0x00, 0x00, 0x10, [3, 4]), tick: 100, arena: &arena),
        sysEx(dt1(0x10, 0x7F, 0x00, 0x00, [1]), tick: 200, arena: &arena),
        sysEx(dt1(0x10, 0x04, 0x00, 0x00, [5]), tick: 300, arena: &arena),
    ]
    let track = ParsedMIDIFile.Track(events: raw, endTick: 960)
    let events = mergeFixture([track], arena: arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 960)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget
    )
    #expect(index.mt32Log.map(\.device) == [0x10, 0x05, 0x10, 0x10])
    #expect(index.mt32Log.map(\.tick) == [0, 100, 200, 300])
    let target = StateChaser.computeTargetState(
        atTick: 250, events: events, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    #expect(target.mt32Writes.map(\.device) == [0x10, 0x05, 0x10])
    #expect(target.mt32Writes[1].address == 0x000010)
}

@Test func chaseMatchesLiveNative() throws {
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 9),
        voice(.programChange, tick: 0, channel: 0, data1: 5),
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 3),
        voice(.controlChange, tick: 100, channel: 0, data1: 101, data2: 0),
        voice(.controlChange, tick: 100, channel: 0, data1: 100, data2: 0),
        voice(.controlChange, tick: 100, channel: 0, data1: 6, data2: 7),
        voice(.noteOn, tick: 200, channel: 0, data1: 60, data2: 90),
        voice(.noteOff, tick: 400, channel: 0, data1: 60),
    ]
    let merged = mergeFixture(
        [ParsedMIDIFile.Track(events: raw, endTick: 960)], arena: PayloadArena()
    )
    let tempoMap = TempoMap(events: merged, division: .ppq(480), endTick: 960)
    let nativeCaps: BackendCapabilities = [.masterVolume]
    let base = CompatEngine(profiles: [(standard: .gs, caps: nativeCaps, catalogs: [:])])
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: merged, tempoMap: tempoMap, routing: routing1to1(), arena: PayloadArena(),
        baseEngine: base, loop: .disabled, budget: &budget
    )
    let target = StateChaser.computeTargetState(
        atTick: 300, events: merged, keyframes: index, routing: routing1to1(),
        arena: PayloadArena(), baseEngine: base
    )
    let live = livePorts(
        events: merged, toTick: 300, base: base, routing: routing1to1(), arena: PayloadArena()
    )
    #expect(target.ports == live)
    let channel = target.ports[0].channels[0]
    #expect(channel.selection == .native(bankMSB: 9, bankLSB: nil, program: 5))
    #expect(channel.bankMSB == 3 && channel.bendRangeSemitones == 7)
}

@Test func chaseHonorsStandardLock() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var locked = makeBase()
    locked.setLockedStandard(port: 0, standard: .gs)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: locked, loop: .disabled, budget: &budget
    )
    // Past the mid-song XG reset: locked profile stays GS (no return to start).
    let target = StateChaser.computeTargetState(
        atTick: 14400, events: events, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: locked
    )
    #expect(target.ports[0].activeStandard == .gs)
    let live = livePorts(
        events: events, toTick: 14400, base: locked, routing: routing1to1(), arena: arena
    )
    #expect(target.ports == live)
    // Unlocked: the reset switches to XG (keyframes are lock-specific, so a
    // fresh unlocked index is built — E19 rebuilds on lock changes too).
    var budget2 = MemoryBudget()
    let freeIndex = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget2
    )
    let free = StateChaser.computeTargetState(
        atTick: 14400, events: events, keyframes: freeIndex, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    #expect(free.ports[0].activeStandard == .xg)
}

// MARK: - Application events

@Test func applyCatalogEstablishesAll() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget
    )
    let target = StateChaser.computeTargetState(
        atTick: 4800, events: events, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    let applied = StateChaser.applyEvents(target: target, caps: [fullCaps])
    let kinds = applied.events.map { $0.event }
    #expect(
        kinds.contains(
            .selectPreset(
                source: PresetSourceID(rawValue: 1), bank: 0, program: 40
            )))
    #expect(kinds.contains(.voiceShaping(.filterCutoff, value: 36 / 64)))
    #expect(kinds.contains(.drumKeyParameter(key: 60, parameter: .pitchCoarse, value: 70)))
    #expect(kinds.contains(.pitchBendRange(semitones: 12, cents: 20)))
    #expect(
        kinds.filter {
            if case .setDrumChannel = $0 { return true }
            return false
        }.count == 16)
    #expect(
        !kinds.contains(where: {
            if case .noteOn = $0 { return true }
            if case .noteOff = $0 { return true }
            return false
        }))
    #expect(applied.calls.count == 3 + 16)  // vol/tuning/effects + octave x16.
}

@Test func applyNativeActiveThenPending() throws {
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 9),
        voice(.programChange, tick: 0, channel: 0, data1: 5),
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 3),
    ]
    let merged = mergeFixture(
        [ParsedMIDIFile.Track(events: raw, endTick: 480)], arena: PayloadArena()
    )
    let tempoMap = TempoMap(events: merged, division: .ppq(480), endTick: 480)
    let nativeCaps: BackendCapabilities = [.masterVolume]
    let base = CompatEngine(profiles: [(standard: .gs, caps: nativeCaps, catalogs: [:])])
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: merged, tempoMap: tempoMap, routing: routing1to1(), arena: PayloadArena(),
        baseEngine: base, loop: .disabled, budget: &budget
    )
    let target = StateChaser.computeTargetState(
        atTick: 480, events: merged, keyframes: index, routing: routing1to1(),
        arena: PayloadArena(), baseEngine: base
    )
    let applied = StateChaser.applyEvents(target: target, caps: [nativeCaps])
    let channel0 = applied.events.filter { $0.channel == 0 }.map { $0.event }
    let activeBank = channel0.firstIndex(of: .controlChange(controller: 0, value: 9))!
    let program = channel0.firstIndex(of: .programChange(5))!
    let pendingBank = channel0.firstIndex(of: .controlChange(controller: 0, value: 3))!
    #expect(activeBank < program && program < pendingBank)
}

@Test func loopStartTargetPrecomputed() throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: LoopRange(startTick: 9600, endTick: 19200, enabled: true),
        budget: &budget
    )
    let live = livePorts(
        events: events, toTick: 9600, base: makeBase(), routing: routing1to1(), arena: arena
    )
    #expect(index.loopStartState != nil)
    #expect(index.loopStartState!.ports == live)
    // Disabled loops store nothing.
    let plain = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &budget
    )
    #expect(plain.loopStartState == nil)
}
