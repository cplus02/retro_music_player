// SPDX-License-Identifier: GPL-3.0-or-later
// E12: keyframes + chase consistency (§6.3, §6.4, §9.2: ChannelState ==).

import MidiBackends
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
    // CC74 is a plain CC now (upstream FluidSynth: no gen conversion).
    #expect(channel.controllers[74] == 80)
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

@Test func chaseRestoresCommittedXGSFXKitNotPendingBank() throws {
    let source = PresetSourceID(rawValue: 1)
    let catalog = PresetCatalog(entries: [
        PresetEntry(source: source, bank: 126, program: 0, name: "SFX Kit 1"),
        PresetEntry(source: source, bank: 127, program: 0, name: "Standard Kit 1"),
        PresetEntry(source: source, bank: 128, program: 0, name: "Standard"),
    ])
    let base = CompatEngine(profiles: [
        (standard: .xg, caps: fullCaps, catalogs: [.xg: catalog])
    ])
    let arena = PayloadArena()
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [
                    voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 126),
                    voice(.programChange, tick: 0, channel: 0, data1: 0),
                    voice(.controlChange, tick: 20, channel: 0, data1: 0, data2: 127),
                ], endTick: 60)
        ], arena: arena)
    let map = TempoMap(events: events, division: .ppq(480), endTick: 60)
    let routing = routing1to1()
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: map, routing: routing, arena: arena,
        baseEngine: base, loop: .disabled, budget: &budget)
    let target = StateChaser.computeTargetState(
        atTick: 40, events: events, keyframes: index, routing: routing, arena: arena,
        baseEngine: base)
    let applied = StateChaser.applyEvents(target: target, caps: [fullCaps])
    let presets = applied.events.filter { event in
        guard event.channel == 0, case .selectPreset = event.event else { return false }
        return true
    }
    #expect(presets.map(\.event) == [.selectPreset(source: source, bank: 126, program: 0)])
    #expect(target.ports[0].channels[0].isPercussion)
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
    // The song's GS "Use For Rhythm Part" flips channel 1 to drum after PC 40;
    // like upstream FluidSynth that re-selects the voice (drum kit), so the
    // chased selection is the drum preset, not melodic program 40.
    #expect(
        kinds.contains(
            .selectPreset(
                source: PresetSourceID(rawValue: 1), bank: 128, program: 0
            )))
    // CC74 replays as a raw CC on the catalog path; no voiceShaping is emitted.
    #expect(kinds.contains(.controlChange(controller: 74, value: 100)))
    #expect(
        !kinds.contains(where: {
            if case .voiceShaping = $0 { return true }
            return false
        }))
    // RPN 00 05 default = 0 semitones + LSB 64 (50 cents; upstream default).
    #expect(kinds.contains(.modDepthRange(semitones: 0, cents: 64)))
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
    // vol/tuning/effects + drum-table clear + octave x16.
    #expect(applied.calls.count == 3 + 1 + 16)
    #expect(applied.calls.contains(.clearDrumKeyParameters(port: 0)))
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

// MARK: - Seek/loop chase holes (channel-mode CCs, pitch wheel, default voice)

/// Chase application of an arbitrary event list at `tick` (single port).
private func chaseApply(
    _ raw: [RawMIDIEvent], atTick tick: UInt32, standard: MIDIStandard = .gm1,
    caps: BackendCapabilities, catalogs: Bool,
    useDefaults: Bool = false
) throws -> (events: [CompatEvent], calls: [CompatBackendCall]) {
    let arena = PayloadArena()
    let merged = mergeFixture(
        [ParsedMIDIFile.Track(events: raw, endTick: tick + 480)], arena: arena)
    let tempoMap = TempoMap(events: merged, division: .ppq(480), endTick: tick + 480)
    let base = CompatEngine(profiles: [
        (
            standard: standard, caps: caps,
            catalogs: catalogs
                ? [.gm1: gmCatalog(), .gs: gmCatalog(), .xg: gmCatalog(), .gm2: gmCatalog()]
                : [:]
        )
    ])
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: merged, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: base, loop: .disabled, budget: &budget
    )
    let target = StateChaser.computeTargetState(
        atTick: tick, events: merged, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: base
    )
    if useDefaults {
        return StateChaser.applyEvents(
            target: target, caps: [caps],
            defaultSelection: { port, isDrum in
                base.defaultCatalogSelection(port: UInt8(port), isDrum: isDrum)
            }
        )
    }
    return StateChaser.applyEvents(target: target, caps: [caps])
}

private func channelEvents(
    _ applied: (events: [CompatEvent], calls: [CompatBackendCall]), _ ch: UInt8
)
    -> [BackendEvent]
{
    applied.events.filter { $0.channel == ch }.map { $0.event }
}

@Test func chaseNeverEmitsChannelModeControllers() throws {
    // Even if a file leaves values in CC120-127 (and CC121 resets mid-song),
    // the chase must not replay them: CC121 would wash out CC1/CC11/CC64-69,
    // RPN and (FluidSynth) generator overrides.
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 11, data2: 50),
        voice(.controlChange, tick: 0, channel: 0, data1: 1, data2: 30),
        voice(.controlChange, tick: 0, channel: 0, data1: 64, data2: 127),
        voice(.controlChange, tick: 0, channel: 0, data1: 74, data2: 100),
        voice(.controlChange, tick: 10, channel: 0, data1: 120, data2: 0),
        voice(.controlChange, tick: 20, channel: 0, data1: 123, data2: 0),
        voice(.controlChange, tick: 30, channel: 0, data1: 124, data2: 0),
        voice(.controlChange, tick: 40, channel: 0, data1: 127, data2: 0),
        voice(.controlChange, tick: 50, channel: 0, data1: 122, data2: 127),
    ]
    for (caps, catalogs) in [
        (fullCaps, true), ([BackendCapabilities.masterVolume], false),
        ([BackendCapabilities.rawSysEx], false),
    ] {
        let applied = try chaseApply(raw, atTick: 480, caps: caps, catalogs: catalogs)
        for entry in applied.events {
            if case .controlChange(let controller, _) = entry.event {
                #expect(!(120...127).contains(controller), "CC\(controller) replayed by chase")
            }
        }
    }
    // The state that matters survives (FluidSynth path: CC11/1/64/74).
    let catalog = try chaseApply(raw, atTick: 480, caps: fullCaps, catalogs: true)
    let ch0 = channelEvents(catalog, 0)
    #expect(ch0.contains(.controlChange(controller: 11, value: 50)))
    #expect(ch0.contains(.controlChange(controller: 1, value: 30)))
    #expect(ch0.contains(.controlChange(controller: 64, value: 127)))
    #expect(ch0.contains(.controlChange(controller: 74, value: 100)))
}

@Test(arguments: [false, true])
func adlChaseRestoresVibratoAndSharedSelector(afterCC121: Bool) throws {
    var setup: [(UInt8, UInt8)] = [
        (99, 1), (98, 9), (6, 127),
        (98, 0), (101, 0), (6, 8),  // switch to RPN using the shared LSB
    ]
    if afterCC121 { setup.append((121, 0)) }
    setup.append((1, 127))
    let raw = setup.map {
        voice(.controlChange, tick: 0, channel: 0, data1: $0.0, data2: $0.1)
    }
    let backend = ADLMIDIBackend()
    let chased = try chaseApply(
        raw, atTick: 480, standard: .xg, caps: backend.capabilities, catalogs: false)
    func cc(_ pair: (UInt8, UInt8)) -> BackendEvent {
        .controlChange(controller: pair.0, value: pair.1)
    }
    func render(_ synth: ADLMIDIBackend, _ prefix: [BackendEvent]) throws -> [Float] {
        try synth.configure(sampleRate: 48_000)
        synth.reset(port: 0, standard: .xg)
        let events =
            (prefix + [
                cc((6, 12)), .pitchBend(value: 12000),
                .noteOn(note: 60, velocity: 100),
            ])
            .map { TimedBackendEvent(sampleOffset: 0, port: 0, channel: 0, event: $0) }
        events.withUnsafeBufferPointer { synth.send($0) }
        var left = [Float](repeating: 0, count: 4096)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                synth.render(left: l.baseAddress!, right: r.baseAddress!, frameCount: l.count)
            }
        }
        return left
    }
    let live = try render(ADLMIDIBackend(), setup.map(cc))
    let dirty = [(UInt8(99), UInt8(1)), (98, 9), (6, 0)].map(cc)
    let seek = try render(backend, dirty + channelEvents(chased, 0))
    #expect(live.contains { abs($0) > 0.001 })
    #expect(live == seek)
}

@Test func chaseDefaultsCenterBalanceAndSkipsOneShotControllers() throws {
    // Untouched channels must replay CC8=64 (hard-left 0 silences the right
    // channel on FluidSynth), CC43=127 and CC70/79=64, and must NOT replay
    // CC84 (one-shot portamento source note) or an untouched CC37=0
    // (flips FluidSynth portamento time to 14-bit mode).
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 7, data2: 90)
    ]
    for (caps, catalogs) in [
        (fullCaps, true), ([BackendCapabilities.masterVolume], false),
        ([BackendCapabilities.rawSysEx], false),
    ] {
        let applied = try chaseApply(raw, atTick: 480, caps: caps, catalogs: catalogs)
        for ch in [UInt8(0), 3, 15] {
            let events = channelEvents(applied, ch)
            #expect(events.contains(.controlChange(controller: 8, value: 64)), "ch\(ch) CC8")
            #expect(events.contains(.controlChange(controller: 43, value: 127)))
            #expect(events.contains(.controlChange(controller: 70, value: 64)))
            #expect(events.contains(.controlChange(controller: 79, value: 64)))
        }
        for entry in applied.events {
            if case .controlChange(let controller, let value) = entry.event {
                #expect(controller != 84, "CC84 replayed")
                #expect(!(controller == 37 && value == 0), "CC37=0 replayed")
                #expect(!(controller == 8 && value == 0), "CC8=0 replayed")
            }
        }
    }
}

@Test func chaseStillReplaysSongWrittenBalanceAndPortamentoTime() throws {
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 8, data2: 100),
        voice(.controlChange, tick: 0, channel: 0, data1: 37, data2: 12),
        voice(.controlChange, tick: 0, channel: 0, data1: 84, data2: 60),
    ]
    let applied = try chaseApply(raw, atTick: 480, caps: fullCaps, catalogs: true)
    let ch0 = channelEvents(applied, 0)
    #expect(ch0.contains(.controlChange(controller: 8, value: 100)))
    #expect(ch0.contains(.controlChange(controller: 37, value: 12)))
    #expect(!ch0.contains(.controlChange(controller: 84, value: 60)))  // never
}

@Test func chaseSendsPitchWheelPosition() throws {
    // 12000 = msb 93 / lsb 96; ch1 bends then re-centres (the centre must be
    // re-sent: a backward seek may undo a later bend).
    let raw: [RawMIDIEvent] = [
        voice(.pitchBend, tick: 0, channel: 0, data1: 96, data2: 93),
        voice(.pitchBend, tick: 0, channel: 1, data1: 0, data2: 100),
        voice(.pitchBend, tick: 10, channel: 1, data1: 0, data2: 64),
    ]
    for (caps, catalogs) in [
        (fullCaps, true), ([BackendCapabilities.masterVolume], false),
        ([BackendCapabilities.rawSysEx], false),
    ] {
        let applied = try chaseApply(raw, atTick: 480, caps: caps, catalogs: catalogs)
        #expect(channelEvents(applied, 0).contains(.pitchBend(value: 12000)))
        #expect(channelEvents(applied, 1).contains(.pitchBend(value: 8192)))
        #expect(channelEvents(applied, 2).contains(.pitchBend(value: 8192)))
        let wheel = applied.events.filter {
            if case .pitchBend = $0.event { return true }
            return false
        }
        #expect(wheel.count == 16)  // exactly one per channel
    }
}

@Test func chaseBackwardToNeverSelectedRestoresCatalogDefaultPreset() throws {
    // Target tick 480 precedes the song's first Program Change (tick 1000):
    // ch0 (melodic) -> bank 0 prog 0; ch9 (drum) -> drum kit bank 128 prog 0.
    let raw: [RawMIDIEvent] = [
        voice(.programChange, tick: 1000, channel: 0, data1: 40),
        voice(.programChange, tick: 1000, channel: 9, data1: 25),
    ]
    let applied = try chaseApply(
        raw, atTick: 480, caps: fullCaps, catalogs: true, useDefaults: true
    )
    let gu = PresetSourceID(rawValue: 1)
    #expect(channelEvents(applied, 0).contains(.selectPreset(source: gu, bank: 0, program: 0)))
    #expect(channelEvents(applied, 9).contains(.selectPreset(source: gu, bank: 128, program: 0)))
    // Without a lookup (legacy callers) nothing is invented.
    let plain = try chaseApply(raw, atTick: 480, caps: fullCaps, catalogs: true)
    #expect(
        !plain.events.contains(where: {
            if case .selectPreset = $0.event { return true }
            return false
        }))
    // A channel that did select keeps its own preset.
    let later = try chaseApply(
        raw, atTick: 1500, caps: fullCaps, catalogs: true, useDefaults: true
    )
    #expect(channelEvents(later, 0).contains(.selectPreset(source: gu, bank: 0, program: 40)))
    #expect(!channelEvents(later, 0).contains(.selectPreset(source: gu, bank: 0, program: 0)))
}

@Test func chaseKeepsUnresolvedChannelMuted() throws {
    // PC 40 against a catalog without it: channel is muted on purpose
    // (never falls back to piano), so the chase must not "default" it.
    let arena = PayloadArena()
    let raw: [RawMIDIEvent] = [voice(.programChange, tick: 0, channel: 0, data1: 40)]
    let merged = mergeFixture([ParsedMIDIFile.Track(events: raw, endTick: 960)], arena: arena)
    let tempoMap = TempoMap(events: merged, division: .ppq(480), endTick: 960)
    let sparse = PresetCatalog(entries: [
        PresetEntry(source: PresetSourceID(rawValue: 1), bank: 0, program: 0, name: "")
    ])
    let base = CompatEngine(profiles: [
        (standard: .gm1, caps: fullCaps, catalogs: [.gm1: sparse])
    ])
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: merged, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: base, loop: .disabled, budget: &budget
    )
    let target = StateChaser.computeTargetState(
        atTick: 480, events: merged, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: base
    )
    #expect(target.ports[0].channels[0].unresolved)
    let applied = StateChaser.applyEvents(
        target: target, caps: [fullCaps],
        defaultSelection: { port, isDrum in
            base.defaultCatalogSelection(port: UInt8(port), isDrum: isDrum)
        }
    )
    #expect(
        !applied.events.contains(where: {
            $0.channel == 0
                && { if case .selectPreset = $0.event { return true } else { return false } }($0)
        }))
}

@Test func chaseBackwardToNeverSelectedResetsNativeVoiceKeepingPendingBank() throws {
    // ADLMIDI / Audio Unit style (no catalog, no raw SysEx): bank 0/0 + PC 0
    // first (drum part: kit 0), then any pending bank bytes still win.
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 9),
        voice(.controlChange, tick: 0, channel: 0, data1: 32, data2: 4),
        voice(.programChange, tick: 5000, channel: 0, data1: 30),
        voice(.programChange, tick: 5000, channel: 9, data1: 30),
    ]
    for caps: BackendCapabilities in [[.masterVolume], [.masterVolume, .octaveTuning]] {
        let applied = try chaseApply(raw, atTick: 480, caps: caps, catalogs: false)
        let ch0 = channelEvents(applied, 0)
        let bank0 = try #require(ch0.firstIndex(of: .controlChange(controller: 0, value: 0)))
        let lsb0 = try #require(ch0.firstIndex(of: .controlChange(controller: 32, value: 0)))
        let program0 = try #require(ch0.firstIndex(of: .programChange(0)))
        let pendingMSB = try #require(ch0.firstIndex(of: .controlChange(controller: 0, value: 9)))
        let pendingLSB = try #require(ch0.firstIndex(of: .controlChange(controller: 32, value: 4)))
        #expect(bank0 < program0 && lsb0 < program0)
        #expect(program0 < pendingMSB && program0 < pendingLSB)
        #expect(!ch0.contains(.programChange(30)))
        // Drum channel goes back to kit 0 as well.
        let ch9 = channelEvents(applied, 9)
        #expect(ch9.contains(.programChange(0)))
        #expect(ch9.contains(.setDrumChannel(true)))
    }
}

@Test func chaseNeverSelectedOnMT32LeavesPatchTimbresAlone() throws {
    // MT-32 (raw SysEx): Setup-SysEx patch-temp timbres must not be
    // overwritten by a Program Change 0 on never-selected channels; channels
    // that did select keep their own PC; pitch wheel still goes out.
    let raw: [RawMIDIEvent] = [
        voice(.programChange, tick: 0, channel: 1, data1: 5)
    ]
    let applied = try chaseApply(
        raw, atTick: 480, standard: .gs, caps: [.rawSysEx, .masterVolume], catalogs: false
    )
    #expect(channelEvents(applied, 0).isEmpty == false)
    for channel in [0, 2, 3, 9] as [UInt8] {
        let events = channelEvents(applied, channel)
        #expect(
            !events.contains(where: {
                if case .programChange = $0 { return true }
                return false
            }), "ch\(channel) got a Program Change")
        #expect(!events.contains(.controlChange(controller: 0, value: 0)))
    }
    #expect(channelEvents(applied, 1).contains(.programChange(5)))
    #expect(channelEvents(applied, 0).contains(.pitchBend(value: 8192)))
}

@Test func chaseClearsDrumTableOnlyWhenBackendHasOne() throws {
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 9, data1: 99, data2: 0x18),
        voice(.controlChange, tick: 0, channel: 9, data1: 98, data2: 60),
        voice(.controlChange, tick: 0, channel: 9, data1: 6, data2: 70),
    ]
    let withTable = try chaseApply(raw, atTick: 480, caps: fullCaps, catalogs: true)
    #expect(withTable.calls.contains(.clearDrumKeyParameters(port: 0)))
    // The clear comes BEFORE events in the apply order (calls run first), and
    // the target's own entry is re-sent as an event.
    #expect(
        channelEvents(withTable, 9).contains(
            .drumKeyParameter(key: 60, parameter: .pitchCoarse, value: 70)))
    // ... and a seek to before the override re-sends nothing for the key.
    let before = try chaseApply(
        [voice(.controlChange, tick: 600, channel: 9, data1: 99, data2: 0x18)]
            + raw.dropFirst().map {
                voice($0.kind, tick: 600, channel: $0.channel, data1: $0.data1, data2: $0.data2)
            },
        atTick: 480, caps: fullCaps, catalogs: true
    )
    #expect(before.calls.contains(.clearDrumKeyParameters(port: 0)))
    #expect(
        !before.events.contains(where: {
            if case .drumKeyParameter = $0.event { return true }
            return false
        }))
    // No drumKeyParameters capability = no call.
    let native = try chaseApply(
        raw, atTick: 480, caps: [.masterVolume], catalogs: false
    )
    #expect(!native.calls.contains(.clearDrumKeyParameters(port: 0)))
}
