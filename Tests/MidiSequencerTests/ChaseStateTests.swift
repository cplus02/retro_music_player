// SPDX-License-Identifier: GPL-3.0-or-later
// E12: keyframes + chase consistency (§6.3, §6.4, §9.2: ChannelState ==).

import Foundation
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

/// Exactly-once resume guard for the build-timeout race below.
private final class BuildResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

/// Runs `KeyframeIndex.build` off-thread with a 10 s ceiling so a
/// non-terminating build fails this test instead of hanging the suite.
private func buildKeyframesWithinTimeout(
    events: [MergedEvent], tempoMap: TempoMap, arena: PayloadArena, budgetLimit: Int
) async throws -> (index: KeyframeIndex, used: Int) {
    struct BuildTimedOut: Error {}
    let box = BuildResumeBox()
    let task = Task.detached {
        var budget = MemoryBudget(limit: budgetLimit)
        let index = try KeyframeIndex.build(
            events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
            baseEngine: makeBase(), loop: .disabled, budget: &budget
        )
        return (index: index, used: budget.used)
    }
    return try await withCheckedThrowingContinuation { cont in
        _ = Task {
            try? await Task.sleep(for: .seconds(10))
            if box.claim() { cont.resume(throwing: BuildTimedOut()) }
        }
        _ = Task {
            do {
                let value = try await task.value
                if box.claim() { cont.resume(returning: value) }
            } catch {
                if box.claim() { cont.resume(throwing: error) }
            }
        }
    }
}

@Test func keyframeFirstSnapshotBudgetFailureTerminates() async throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var full = MemoryBudget()
    let dense = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &full
    )
    #expect(!dense.pacingLog.isEmpty)
    // Full-run charges: scratch engine + 2 snapshots + pacing log.
    let snapshotBytes = 16 * MemoryLayout<ChannelState>.stride + 1024 + 1024
    let pacingBytes = full.used - snapshotBytes * 3
    // Scratch engine and the pacing log fit; the very first snapshot does not.
    let starved = try await buildKeyframesWithinTimeout(
        events: events, tempoMap: tempoMap, arena: arena,
        budgetLimit: snapshotBytes + pacingBytes
    )
    #expect(starved.index.keyframes.isEmpty)
    #expect(starved.index.pacingLog == dense.pacingLog)
}

@Test func keyframeLaterSnapshotBudgetFailureKeepsPacingLog() async throws {
    var arena = PayloadArena()
    let (events, _) = richSong(arena: &arena)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 19200)
    var full = MemoryBudget()
    let dense = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: makeBase(), loop: .disabled, budget: &full
    )
    let snapshotBytes = 16 * MemoryLayout<ChannelState>.stride + 1024 + 1024
    // Exactly one snapshot short of the full run: the second snapshot's
    // reserve fails and must be skipped without re-feeding its tick.
    let starved = try await buildKeyframesWithinTimeout(
        events: events, tempoMap: tempoMap, arena: arena,
        budgetLimit: full.used - snapshotBytes
    )
    #expect(starved.index.keyframes.count == 1)
    #expect(starved.index.pacingLog == dense.pacingLog)
}

@Test func emptyPreparedSongPositionDegradesToZero() {
    // Zero-track Type 2 under .concatenate builds no segments: position
    // queries degrade to the zero position instead of trapping.
    let song = PreparedSong(segments: [], mode: .concatenate, totalSeconds: 0)
    #expect(song.positionForSongSeconds(3) == SongPosition(segment: 0, tick: 0, songSeconds: 0))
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
    #expect(target.pacingWrites.count == 1)
    #expect(target.pacingWrites[0].device == 0x10)
    #expect(target.pacingWrites[0].address == 0x040000)
    #expect(target.pacingWrites[0].data == [1, 2, 3, 4])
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

@Test func chaseRestoresNativeParametersAndUndoesLaterOnes() throws {
    let source = PresetSourceID(rawValue: 1)
    let catalog = PresetCatalog(entries: [
        PresetEntry(source: source, bank: 0, program: 0, name: "Piano")
    ])
    let caps = fullCaps.union(.nativeSynthParameters)
    let base = CompatEngine(profiles: [(standard: .gs, caps: caps, catalogs: [.gs: catalog])])
    let arena = PayloadArena()
    func cc(_ tick: UInt32, _ controller: UInt8, _ value: UInt8) -> RawMIDIEvent {
        voice(.controlChange, tick: tick, channel: 0, data1: controller, data2: value)
    }
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [
                    // t=100: tuning bank 2 / program 5; SF2 gen 8 = (2<<7|1); AWE32 effect 5 = 0x20.
                    cc(100, 101, 0), cc(100, 100, 4), cc(100, 6, 2),
                    cc(100, 100, 3), cc(100, 6, 5),
                    cc(100, 99, 120), cc(100, 98, 8), cc(100, 38, 1), cc(100, 6, 2),
                    cc(100, 99, 127), cc(100, 98, 5), cc(100, 38, 0x20),
                ], endTick: 400)
        ], arena: arena)
    let map = TempoMap(events: events, division: .ppq(480), endTick: 400)
    let routing = routing1to1()
    var budget = MemoryBudget()
    let index = try KeyframeIndex.build(
        events: events, tempoMap: map, routing: routing, arena: arena, baseEngine: base,
        loop: .disabled, budget: &budget)
    func channel0(atTick tick: UInt32) -> [BackendEvent] {
        let target = StateChaser.computeTargetState(
            atTick: tick, events: events, keyframes: index, routing: routing, arena: arena,
            baseEngine: base)
        return StateChaser.applyEvents(target: target, caps: [caps]).events
            .filter { $0.channel == 0 }.map(\.event)
    }
    let after = channel0(atTick: 200)
    #expect(after.contains(.nativeParametersClear))
    #expect(after.contains(.tuningSelect(bank: 2, program: 5)))
    #expect(after.contains(.sf2Generator(gen: 8, data: 2 << 7 | 1)))
    #expect(after.contains(.awe32Parameter(gen: 5, data: 0x20)))
    // Backward seek before any of it: clear + default tuning, no generators / effects.
    let before = channel0(atTick: 50)
    #expect(before.contains(.nativeParametersClear))
    #expect(before.contains(.tuningSelect(bank: 0, program: 0)))
    #expect(
        !before.contains(where: {
            if case .sf2Generator = $0 { return true }
            if case .awe32Parameter = $0 { return true }
            return false
        }))
}

@Test func pacingLogRetainsDevicesAndOrder() throws {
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
    #expect(index.pacingLog.map(\.device) == [0x10, 0x05, 0x10, 0x10])
    #expect(index.pacingLog.map(\.tick) == [0, 100, 200, 300])
    let target = StateChaser.computeTargetState(
        atTick: 250, events: events, keyframes: index, routing: routing1to1(),
        arena: arena, baseEngine: makeBase()
    )
    #expect(target.pacingWrites.map(\.device) == [0x10, 0x05, 0x10])
    #expect(target.pacingWrites[1].address == 0x000010)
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

@Test func gsChasePreservesAssignedInsertionAndCrossSends() throws {
    var arena = PayloadArena()
    func dt1(_ tick: UInt32, _ bytes: [UInt8]) -> RawMIDIEvent {
        let checksum = SysExDecoder.rolandChecksum(of: bytes[...])
        return sysEx([0xF0, 0x41, 0x10, 0x42, 0x12] + bytes + [checksum, 0xF7], tick: tick, arena: &arena)
    }
    let raw = [
        dt1(100, [64, 3, 0, 1, 17]), dt1(110, [64, 3, 3, 55]),
        dt1(120, [64, 65, 34, 1]), dt1(130, [64, 1, 56, 4]),
        dt1(140, [64, 1, 63, 0, 80]), dt1(150, [64, 1, 80, 3]),
        dt1(160, [64, 1, 90, 8]), sysEx(gsReset, tick: 960, arena: &arena),
    ]
    let events = mergeFixture([.init(events: raw, endTick: 1920)], arena: arena)
    let caps = fullCaps.union([.nativeSynthParameters, .gsSystemEffects])
    let base = makeBase(standard: .gs, caps: caps)
    let tempoMap = TempoMap(events: events, division: .ppq(480), endTick: 1920)
    var budget = MemoryBudget()
    let frames = try KeyframeIndex.build(
        events: events, tempoMap: tempoMap, routing: routing1to1(), arena: arena,
        baseEngine: base, loop: .disabled, budget: &budget)
    for tick: UInt32 in [480, 1200, 90, 480] {
        let state = StateChaser.computeTargetState(atTick: tick, events: events, keyframes: frames,
            routing: routing1to1(), arena: arena, baseEngine: base)
        let fx = state.ports[0].effectParams
        if tick == 480 {
            #expect(fx.insertionType == 0x0111 && fx.insertionParts == 1 && fx.insertionValues[3] == 55)
            #expect(fx.chorusProgram == 4 && fx.gsChorus[7] == 80)
            #expect(fx.gsDelay[0] == 3 && fx.gsDelay[10] == 8)
        } else {
            #expect(fx == .fluidSynthDefault)
        }
        let result = StateChaser.applyEvents(target: state, caps: [caps])
        #expect(result.calls.contains(.setEffectParameters(port: 0, params: fx)))
        #expect(result.events.filter { $0.event == .controlChange(controller: 91, value: 40) }.count == 16)
    }
}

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
    // CC74 replays as a raw CC on the catalog path.
    #expect(kinds.contains(.controlChange(controller: 74, value: 100)))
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

@Test func fluidChaseRestoresOnlyEffectiveReverbSends() throws {
    let raw = [
        voice(.controlChange, tick: 10, channel: 0, data1: 91, data2: 40),
        voice(.controlChange, tick: 20, channel: 0, data1: 121, data2: 0),
        voice(.controlChange, tick: 30, channel: 0, data1: 91, data2: 0),
        voice(.controlChange, tick: 40, channel: 0, data1: 91, data2: 77),
    ]
    let caps = fullCaps.union(.nativeSynthParameters)
    for (tick, expected): (UInt32, UInt8) in [(41, 77), (31, 0), (21, 40), (10, 0)] {
        let applied = try chaseApply(raw, atTick: tick, caps: caps, catalogs: true)
        let sends = applied.events.filter {
            if case .controlChange(91, _) = $0.event { return true }
            return false
        }
        #expect(sends.count == 16)
        for send in sends {
            #expect(send.event == .controlChange(controller: 91, value: send.channel == 0 ? expected : 0))
        }
    }
    for (tick, expected): (UInt32, UInt8) in [(41, 77), (31, 0), (21, 40), (10, 40)] {
        let gs = try chaseApply(raw, atTick: tick, standard: .gs, caps: caps, catalogs: true)
        #expect(channelEvents(gs, 0).contains(.controlChange(controller: 91, value: expected)))
        #expect(channelEvents(gs, 1).contains(.controlChange(controller: 91, value: 40)))
    }
    // Non-FluidSynth destinations keep their previous reset table.
    let other = try chaseApply(raw, atTick: 10, caps: fullCaps, catalogs: true)
    #expect(channelEvents(other, 0).contains(.controlChange(controller: 91, value: 40)))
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
func ymf262ChaseRestoresNativeRPNRegistersWithoutSharedAddress(afterCC121: Bool) throws {
    // The sole FM backend (ymf262) is non-catalog and carries no
    // adlParameterSemantics: RPN and NRPN registers are independent, the
    // backend ignores raw RPN/NRPN CCs, and XG NRPN 01 08-0A vibrato is
    // forwarded raw (never stored). A sonic live-vs-seek comparison would
    // pass vacuously (both sides no-op), so pin the chase events directly:
    // bend range stays at the default 2 (the (101,0)(6,8) write targets
    // RPN (0,127), not (0,0)), the four selector registers come back
    // separately, and no CC121 / vibrato replay is emitted.
    var setup: [(UInt8, UInt8)] = [
        (99, 1), (98, 9), (6, 127),
        (98, 0), (101, 0), (6, 8),  // NRPN LSB 0 must not rewrite RPN LSB
    ]
    if afterCC121 { setup.append((121, 0)) }
    setup.append((1, 127))
    let raw = setup.map {
        voice(.controlChange, tick: 0, channel: 0, data1: $0.0, data2: $0.1)
    }
    let backend = YMF262Backend()
    #expect(!backend.capabilities.contains(.presetSelection))
    let chased = try chaseApply(
        raw, atTick: 480, standard: .xg, caps: backend.capabilities, catalogs: false)
    let events = channelEvents(chased, 0)
    func cc(_ controller: UInt8, _ value: UInt8) -> BackendEvent {
        .controlChange(controller: controller, value: value)
    }
    func hasSubsequence(_ sequence: [BackendEvent]) -> Bool {
        guard sequence.count <= events.count else { return false }
        for start in 0...(events.count - sequence.count)
        where Array(events[start..<(start + sequence.count)]) == sequence {
            return true
        }
        return false
    }
    // Bend-range RPN (0,0) replays the tracked default, not the stray 8.
    #expect(hasSubsequence([cc(101, 0), cc(100, 0), cc(6, 2), cc(38, 0)]))
    #expect(!hasSubsequence([cc(101, 0), cc(100, 0), cc(6, 8)]))
    // Selector registers restored separately: RPN LSB keeps its 127
    // default while NRPN is (1, 0).
    #expect(hasSubsequence([cc(101, 0), cc(100, 127), cc(99, 1), cc(98, 0)]))
    // No ADL pre-clear and no XG vibrato (NRPN 01 09) replay.
    #expect(!events.contains(cc(121, 0)))
    #expect(!events.contains(cc(98, 9)))
    #expect(!hasSubsequence([cc(99, 1), cc(98, 9), cc(6, 127)]))
    // The controller that does reach the backend (mod wheel) is restored.
    #expect(events.contains(cc(1, 127)))
}

@Test func ymfmidiChaseRestoresStandardBeforeBankReplay() throws {
    // Original-mode (ymfmidi) chase must restore the target standard via a
    // reset call BEFORE any bank/program replay (the driver interprets
    // CC0/CC32 per mode), and the reset must land ahead of master volume.
    // Professional (no .ymfmidi) keeps the plain chase: no reset call.
    let ymCaps: BackendCapabilities = [.masterVolume, .ignoresHoldPedals, .ymfmidi]
    func chase(
        _ caps: BackendCapabilities
    ) throws -> (
        target: ChaseTargetState, applied: (events: [CompatEvent], calls: [CompatBackendCall])
    ) {
        var arena = PayloadArena()
        let raw: [RawMIDIEvent] = [
            sysEx(gsReset, tick: 0, arena: &arena),
            voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 8),
            voice(.programChange, tick: 0, channel: 0, data1: 40),
            voice(.controlChange, tick: 10, channel: 0, data1: 32, data2: 3),
        ]
        let merged = mergeFixture(
            [ParsedMIDIFile.Track(events: raw, endTick: 480)], arena: arena)
        let base = CompatEngine(profiles: [(standard: .gm1, caps: caps, catalogs: [:])])
        var budget = MemoryBudget()
        let index = try KeyframeIndex.build(
            events: merged,
            tempoMap: TempoMap(events: merged, division: .ppq(480), endTick: 480),
            routing: routing1to1(), arena: arena, baseEngine: base, loop: .disabled,
            budget: &budget)
        let target = StateChaser.computeTargetState(
            atTick: 480, events: merged, keyframes: index, routing: routing1to1(),
            arena: arena, baseEngine: base)
        return (target, StateChaser.applyEvents(target: target, caps: [caps]))
    }
    let ym = try chase(ymCaps)
    #expect(ym.target.ports[0].activeStandard == .gs)
    #expect(ym.applied.calls.first == CompatBackendCall.reset(port: 0, standard: .gs))
    let ch0 = channelEvents(ym.applied, 0)
    let bank8 = try #require(ch0.firstIndex(of: .controlChange(controller: 0, value: 8)))
    let program40 = try #require(ch0.firstIndex(of: .programChange(40)))
    let pending3 = try #require(ch0.lastIndex(of: .controlChange(controller: 32, value: 3)))
    #expect(bank8 < program40 && program40 < pending3)
    // CC7 never written: after the GS reset the original default is 127.
    #expect(ch0.contains(.controlChange(controller: 7, value: 127)))
    // Professional backend: same song, no reset call, CC7 default stays 100.
    let pro = try chase([.masterVolume])
    #expect(
        !pro.applied.calls.contains {
            if case .reset = $0 { return true } else { return false }
        })
    #expect(channelEvents(pro.applied, 0).contains(.controlChange(controller: 7, value: 100)))
}

@Test func ymfmidiChaseDefaultsCC7To127ProfessionalKeeps100() throws {
    // No CC7 anywhere and no reset SysEx: the initial/reset default alone
    // decides the chased volume (original driver powers on at 127,
    // professional stays at the project-wide 100). A song-written CC7 wins.
    let ymCaps: BackendCapabilities = [.masterVolume, .ignoresHoldPedals, .ymfmidi]
    let untouched = [voice(.controlChange, tick: 0, channel: 0, data1: 74, data2: 100)]
    let ym = channelEvents(
        try chaseApply(untouched, atTick: 480, caps: ymCaps, catalogs: false), 0)
    #expect(ym.contains(.controlChange(controller: 7, value: 127)))
    let pro = channelEvents(
        try chaseApply(untouched, atTick: 480, caps: [.masterVolume], catalogs: false), 0)
    #expect(pro.contains(.controlChange(controller: 7, value: 100)))
    #expect(!pro.contains(.controlChange(controller: 7, value: 127)))
    let written = [voice(.controlChange, tick: 0, channel: 0, data1: 7, data2: 90)]
    let ymWritten = channelEvents(
        try chaseApply(written, atTick: 480, caps: ymCaps, catalogs: false), 0)
    #expect(ymWritten.contains(.controlChange(controller: 7, value: 90)))
}

@Test func ymfmidiChaseRestoresEffectiveSelectorOnly() throws {
    // After the RPN value replay, only the selector in effect at the target
    // may be re-selected: the original driver's single register is nulled
    // by any CC98/99, so the legacy four-register replay would erase a
    // live RPN 0/0 and strand later CC6 data entry. Professional backends
    // keep the unconditional replay.
    let ymCaps: BackendCapabilities = [.masterVolume, .ignoresHoldPedals, .ymfmidi]
    func selectors(_ events: [BackendEvent]) -> [(UInt8, UInt8)] {
        events.compactMap {
            if case .controlChange(let controller, let value) = $0,
                [98, 99, 100, 101].contains(controller)
            {
                return (controller, value)
            }
            return nil
        }
    }
    func chase(_ setup: [(UInt8, UInt8)], caps: BackendCapabilities) throws -> [BackendEvent] {
        let raw = setup.map {
            voice(.controlChange, tick: 0, channel: 0, data1: $0.0, data2: $0.1)
        }
        return channelEvents(try chaseApply(raw, atTick: 480, caps: caps, catalogs: false), 0)
    }
    // RPN 0/0 selected at the target: selector CCs end at (101,0)(100,0),
    // with no CC99/98 after the value replay to null it.
    let rpn = try chase([(101, 0), (100, 0)], caps: ymCaps)
    #expect(selectors(rpn).suffix(2).elementsEqual([(101, 0), (100, 0)], by: ==))
    #expect(rpn.contains(.controlChange(controller: 6, value: 2)))
    // NRPN selected: ends at its own pair.
    let nrpn = try chase([(99, 1), (98, 9)], caps: ymCaps)
    #expect(selectors(nrpn).suffix(2).elementsEqual([(99, 1), (98, 9)], by: ==))
    // Nothing ever selected: explicit null pair (101,127)(100,127).
    let none = try chase([(74, 100)], caps: ymCaps)
    #expect(selectors(none).suffix(2).elementsEqual([(101, 0x7F), (100, 0x7F)], by: ==))
    // Professional: unconditional legacy four-register replay unchanged.
    let pro = try chase([(101, 0), (100, 0)], caps: [.masterVolume])
    #expect(
        selectors(pro).suffix(4).elementsEqual(
            [(101, 0), (100, 0), (99, 0x7F), (98, 0x7F)], by: ==))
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
    // YMF262 / Audio Unit style (no catalog, no raw SysEx): bank 0/0 + PC 0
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

@Test func originalDriverChaseTracksGSModeAfterXG() throws {
    let caps: BackendCapabilities = [.ymfmidi, .ignoresHoldPedals]
    var engine = CompatEngine(profiles: [(.xg, caps, [:])])
    var output = CompatOutput(), arena = PayloadArena()
    let packet = arena.append([0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 1, 0x30, 5, 10, 0xF7] as [UInt8])
    let handle = SysExHandle(slice: packet)
    engine.process(.voice(voice(.controlChange, tick: 0, channel: 0, data1: 32, data2: 5)), into: &output)
    engine.noteOriginalGS(port: 0)
    let port = try #require(engine.portState(port: 0))
    #expect(port.activeStandard == .xg && port.channels[0].bankMSB == 5)
    let apply = StateChaser.applyEvents(target: .init(ports: [port], pacingWrites: []), caps: [caps])
    #expect(apply.calls.contains(.reset(port: 0, standard: .gs)))
    engine.process(.sysEx(port: 0, decoded: .reset(.xg), handle: handle), into: &output)
    #expect(engine.portState(port: 0)?.originalDriverGS == false)
}

@Test func firmwareChaseDoesNotOverwritePartSysExWithDefaultOrOlderCC() throws {
    let caps: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
    var engine = CompatEngine(profiles: [(.gs, caps, [:])])
    var output = CompatOutput(), arena = PayloadArena()
    let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
    func sends() throws -> [BackendEvent] {
        let target = ChaseTargetState(ports: [try #require(engine.portState(port: 0))], pacingWrites: [])
        return StateChaser.applyEvents(target: target, caps: [caps]).events.compactMap {
            if case .controlChange(let cc, _) = $0.event, (91...94).contains(cc) { return $0.event }
            return nil
        }
    }
    #expect(try sends().isEmpty)
    engine.process(.voice(voice(.controlChange, tick: 0, channel: 2, data1: 93, data2: 12)), into: &output)
    engine.process(.sysEx(port: 0, decoded: .gsPartSend(channel: 2, controller: 93, value: 80), handle: handle), into: &output)
    #expect(try sends().isEmpty)
    engine.process(.voice(voice(.controlChange, tick: 1, channel: 2, data1: 93, data2: 0)), into: &output)
    #expect(try sends() == [.controlChange(controller: 93, value: 0)])
    engine.process(.sysEx(port: 0, decoded: .reset(.gs), handle: handle), into: &output)
    #expect(try sends().isEmpty)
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

@Test func gsDrumChaseReplaysLastSendAndDisabledPartner() throws {
    let raw: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 9, data1: 99, data2: 0x1F),
        voice(.controlChange, tick: 0, channel: 9, data1: 98, data2: 127),
        voice(.controlChange, tick: 0, channel: 9, data1: 6, data2: 80),
        voice(.controlChange, tick: 10, channel: 9, data1: 99, data2: 0x1E),
        voice(.controlChange, tick: 10, channel: 9, data1: 98, data2: 127),
        voice(.controlChange, tick: 10, channel: 9, data1: 6, data2: 42),
    ]
    let replay = try chaseApply(raw, atTick: 480, standard: .gs, caps: fullCaps, catalogs: true)
    #expect(replay.calls.contains(.clearDrumKeyParameters(port: 0)))
    let events = channelEvents(replay, 9)
    #expect(events.contains(.drumKeyParameter(key: 127, parameter: .chorusSend, value: 42)))
    #expect(events.contains(.drumKeyParameter(key: 127, parameter: .delaySend, value: 0)))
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

// MARK: - P2-4 (f): MTS SysEx 的 Seek／Loop Fold Chase

/// MTS 單音調律（08 02）：表 `program`、單一音鍵 `key`，音高 = `semitone` + `fine`（14 bit）。
private func mtsNoteTune(
    program: UInt8 = 0, key: UInt8 = 60, semitone: UInt8, fine: UInt16 = 0
) -> [UInt8] {
    [
        0xF0, 0x7F, 0x7F, 0x08, 0x02, program, 0x01, key, semitone, UInt8(fine >> 7),
        UInt8(fine & 0x7F), 0xF7,
    ]
}

/// MTS 八度調律 1 byte（08 08），頻道遮罩 `mask`（16 bit）。
private func mtsOctave(mask: UInt16, deltas: [Int] = [Int](repeating: 0, count: 12)) -> [UInt8] {
    [
        0xF0, 0x7F, 0x7F, 0x08, 0x08, UInt8((mask >> 14) & 3), UInt8((mask >> 7) & 0x7F),
        UInt8(mask & 0x7F),
    ] + deltas.map { UInt8($0 + 64) } + [0xF7]
}

@Test func mtsChaseFoldsPrefixAndResetsLaterTunings() throws {
    var arena = PayloadArena()
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [
                    sysEx(mtsNoteTune(semitone: 60, fine: 0x2000), tick: 10, arena: &arena),  // +50c
                    sysEx(mtsNoteTune(semitone: 61), tick: 100, arena: &arena),  // key 60 → 61 (+100c)
                    sysEx(mtsNoteTune(program: 5, key: 61, semitone: 63), tick: 200, arena: &arena),
                ], endTick: 400)
        ], arena: arena)
    func tables(_ tick: UInt32) -> [MTSTuningFold.Table] {
        MTSTuningFold.tables(events: events, arena: arena, beforeTick: tick)
    }
    // t=5：兩張表都碰過但尚未被改 → 都是十二平均律（撤銷較晚的調音）。
    let early = tables(5)
    #expect(early.map { [$0.bank, $0.program] } == [[0, 0], [0, 5]])
    #expect(
        early.allSatisfy {
            $0.cents
                == MTSTuningFold.Table.equalTemperament(bank: $0.bank, program: $0.program).cents
        })
    // t=50：只有 t=10 的調音（前綴要確實重播，不是一律還原成平均律）。
    #expect(tables(50)[0].cents[60] == 6050)
    #expect(tables(50)[1].cents == early[1].cents)
    // t=150：t=100 覆寫了同一音鍵；t=300：表 0/5 的第 61 鍵 +200c。
    #expect(tables(150)[0].cents[60] == 6100)
    #expect(tables(300)[1].cents[61] == 6300)
    #expect(tables(300)[1].cents[60] == 6000)
}

@Test func mtsChaseIsEmptyWithoutMTSAndIgnoresBulkDump() throws {
    var arena = PayloadArena()
    // Bulk Dump（08 01）上游直接忽略，不算調律事件；一般 SysEx 也不算。
    let bulk: [UInt8] =
        [0xF0, 0x7E, 0x7F, 0x08, 0x01, 0x00] + [UInt8](repeating: 0, count: 16 + 128 * 3) + [
            0x00, 0xF7,
        ]
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [
                    sysEx(bulk, tick: 10, arena: &arena),
                    sysEx(gsReset, tick: 20, arena: &arena),
                ], endTick: 400)
        ], arena: arena)
    #expect(MTSTuningFold.tables(events: events, arena: arena, beforeTick: 300).isEmpty)
    #expect(!MTSTuningFold.hasApplied(events: events, arena: arena, from: 0, to: 400))
    let target = ChaseTargetState(ports: [], pacingWrites: [])
    #expect(target.mtsTables.isEmpty)
}

@Test func mtsChaseRejectsMalformedLikeUpstream() {
    func parse(_ bytes: [UInt8]) -> MTSTuningFold.Operation? { MTSTuningFold.parse(bytes[...]) }
    #expect(parse(mtsNoteTune(semitone: 60)) != nil)
    var badLength = mtsNoteTune(semitone: 60)
    badLength.insert(0, at: badLength.count - 1)  // 長度與 count 欄位不符
    #expect(parse(badLength) == nil)
    var highBit = mtsNoteTune(semitone: 60)
    highBit[8] = 0x80
    #expect(parse(highBit) == nil)
    // 「不變」(7F 7F 7F) 不算調音，整則無效果。
    #expect(parse(mtsNoteTune(semitone: 0x7F, fine: 0x3FFF)) == nil)
}

@Test func mtsOctaveTuneRewritesTableAndReattachesChannelsInOrder() throws {
    let caps = fullCaps.union(.nativeSynthParameters).union(.mtsTuning)
    let base = CompatEngine(profiles: [
        (standard: .gm1, caps: caps, catalogs: [.gm1: gmCatalog()])
    ])
    var arena = PayloadArena()
    func cc(_ tick: UInt32, _ controller: UInt8, _ value: UInt8) -> RawMIDIEvent {
        voice(.controlChange, tick: tick, channel: 0, data1: controller, data2: value)
    }
    let select: (UInt32) -> [RawMIDIEvent] = { tick in
        [cc(tick, 101, 0), cc(tick, 100, 4), cc(tick, 6, 3), cc(tick, 100, 3), cc(tick, 6, 5)]
    }
    func bankProgram(_ track: [RawMIDIEvent], at tick: UInt32) -> (
        UInt8, UInt8, [MTSTuningFold.Table]
    ) {
        let events = mergeFixture([ParsedMIDIFile.Track(events: track, endTick: 400)], arena: arena)
        var budget = MemoryBudget()
        let index = try! KeyframeIndex.build(
            events: events, tempoMap: TempoMap(events: events, division: .ppq(480), endTick: 400),
            routing: routing1to1(), arena: arena, baseEngine: base, loop: .disabled, budget: &budget
        )
        let target = StateChaser.computeTargetState(
            atTick: tick, events: events, keyframes: index, routing: routing1to1(), arena: arena,
            baseEngine: base)
        let channel = target.ports[0].channels[0]
        return (channel.tuningBank, channel.tuningProgram, target.mtsTables)
    }
    let octave = sysEx(
        mtsOctave(mask: 0b1, deltas: [10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -20]), tick: 200,
        arena: &arena)
    // 先 RPN 選表 (3,5)，之後八度調律把頻道接回 0/0 → 0/0。
    let reattached = bankProgram(select(100) + [octave], at: 300)
    #expect(reattached.0 == 0 && reattached.1 == 0)
    // 先八度調律，之後 RPN 選表 → RPN 的表勝出。
    let octaveFirst = sysEx(mtsOctave(mask: 0b1), tick: 100, arena: &arena)
    let selected = bankProgram([octaveFirst] + select(200), at: 300)
    #expect(selected.0 == 3 && selected.1 == 5)
    // 八度調律改寫整張 0/0 表：C = +10c、B = −20c。
    let table = reattached.2[0]
    #expect(table.cents[60] == 6010 && table.cents[71] == 7080 && table.cents[61] == 6100)
}

@Test func chaseEmitsTuningTableCallsBeforeAnyChannelEvent() throws {
    var arena = PayloadArena()
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [sysEx(mtsNoteTune(semitone: 60, fine: 0x2000), tick: 100, arena: &arena)],
                endTick: 400)
        ], arena: arena)
    let caps = fullCaps.union(.nativeSynthParameters).union(.mtsTuning)
    let base = CompatEngine(profiles: [
        (standard: .gm1, caps: caps, catalogs: [.gm1: gmCatalog()])
    ])
    var budget = MemoryBudget()
    let loop = LoopRange(startTick: 0, endTick: 400, enabled: true)
    let index = try KeyframeIndex.build(
        events: events, tempoMap: TempoMap(events: events, division: .ppq(480), endTick: 400),
        routing: routing1to1(), arena: arena, baseEngine: base, loop: loop, budget: &budget)
    #expect(index.mtsInLoopBody)
    let target = StateChaser.computeTargetState(
        atTick: 50, events: events, keyframes: index, routing: routing1to1(), arena: arena,
        baseEngine: base)
    let applied = StateChaser.applyEvents(target: target, caps: [caps])
    let tableCalls = applied.calls.compactMap { call -> [Double]? in
        if case .setTuningTable(_, 0, 0, let cents) = call { return cents }
        return nil
    }
    #expect(tableCalls.count == 1)
    #expect(tableCalls[0][60] == 6000)  // t=100 的 +50c 被撤銷
    // 沒宣告 mtsTuning 的後端不收調律表呼叫。
    let noMTS = StateChaser.applyEvents(target: target, caps: [caps.subtracting(.mtsTuning)])
    #expect(
        !noMTS.calls.contains { if case .setTuningTable = $0 { return true } else { return false } }
    )
    // Loop 內沒有 MTS：不必每圈重寫。
    let quietLoop = try KeyframeIndex.build(
        events: events, tempoMap: TempoMap(events: events, division: .ppq(480), endTick: 400),
        routing: routing1to1(), arena: arena, baseEngine: base,
        loop: LoopRange(startTick: 150, endTick: 400, enabled: true), budget: &budget)
    #expect(!quietLoop.mtsInLoopBody)
}

/// 端到端（真的 FluidSynth）：MTS 在 t=100 改調音，Seek 回 t=50 必須回到平均律，
/// 有 t=10 的調音時回到 t=10 的音高，往後 Seek 則重新套上。
@Test func mtsSeekRestoresPitchOnFluidSynth() throws {
    let (backend, catalog) = try e21Fluid()
    let source = catalog.entries.first!.source
    func fundamental(_ samples: [Float]) -> Double {
        let take = min(16384, samples.count)
        var windowed = [Double](repeating: 0, count: take)
        for i in 0..<take {
            windowed[i] =
                Double(samples[i]) * (0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(take - 1)))
        }
        let n = 65536.0
        var best = 0
        var bestMag = -1.0
        for k in Int(150.0 / (48_000.0 / n))...Int(400.0 / (48_000.0 / n)) {
            var re = 0.0
            var im = 0.0
            for i in 0..<take {
                let angle = 2 * Double.pi * Double(k * i) / n
                re += windowed[i] * cos(angle)
                im -= windowed[i] * sin(angle)
            }
            if re * re + im * im > bestMag {
                bestMag = re * re + im * im
                best = k
            }
        }
        return Double(best) * 48_000.0 / n
    }
    func c4() -> Double {
        let events: [TimedBackendEvent] = [
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0,
                event: .selectPreset(source: source, bank: 0, program: 0)),
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0, event: .noteOn(note: 60, velocity: 100)),
        ]
        events.withUnsafeBufferPointer { backend.send($0) }
        var mono: [Float] = []
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        for _ in 0..<32 {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    backend.render(left: l.baseAddress!, right: r.baseAddress!, frameCount: 512)
                }
            }
            mono += zip(left, right).map(+)
        }
        let off = [
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0, event: .noteOff(note: 60, velocity: 64))
        ]
        off.withUnsafeBufferPointer { backend.send($0) }
        backend.allSoundOff(port: nil)
        return fundamental(mono)
    }
    var arena = PayloadArena()
    let events = mergeFixture(
        [
            ParsedMIDIFile.Track(
                events: [
                    sysEx(mtsNoteTune(semitone: 60, fine: 0x2000), tick: 10, arena: &arena),  // +50c
                    sysEx(mtsNoteTune(semitone: 61), tick: 100, arena: &arena),  // +100c
                ], endTick: 400)
        ], arena: arena)
    let caps = backend.capabilities
    let base = CompatEngine(
        profiles: (0..<4).map { _ in
            (
                standard: MIDIStandard.gm1, caps: caps,
                catalogs: [.gm1: catalog, .gs: catalog, .xg: catalog, .gm2: catalog]
            )
        })
    var budget = MemoryBudget()
    let routing = PortRouting.build(
        sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold)
    let index = try KeyframeIndex.build(
        events: events, tempoMap: TempoMap(events: events, division: .ppq(480), endTick: 400),
        routing: routing, arena: arena, baseEngine: base, loop: .disabled, budget: &budget)
    func seek(to tick: UInt32) {
        let target = StateChaser.computeTargetState(
            atTick: tick, events: events, keyframes: index, routing: routing, arena: arena,
            baseEngine: base)
        let applied = StateChaser.applyEvents(
            target: target, caps: [BackendCapabilities](repeating: caps, count: 4))
        for call in applied.calls {
            if case .setTuningTable(let port, let bank, let program, let cents) = call {
                backend.setTuningTable(port: port, bank: bank, program: program, cents: cents)
            }
        }
        let timed = applied.events.map {
            TimedBackendEvent(sampleOffset: 0, port: $0.port, channel: $0.channel, event: $0.event)
        }
        timed.withUnsafeBufferPointer { backend.send($0) }
    }
    // 線性播放：把 MTS 依序送給後端（與 buildStreams 相同，已是 0x7F）。
    var linear = PayloadArena()
    var handles: [SysExHandle] = []
    for merged in events {
        handles.append(SysExHandle(slice: linear.append(Array(arena[merged.event.payloadSlice!]))))
    }
    backend.setActiveArena(linear)
    let plain = c4()
    for handle in handles {
        [TimedBackendEvent(sampleOffset: 0, port: 0, channel: 0, event: .sysEx(handle))]
            .withUnsafeBufferPointer { backend.send($0) }
    }
    let tunedLinear = c4()
    #expect(tunedLinear / plain > 1.055 && tunedLinear / plain < 1.065)  // 非空轉：+100c
    seek(to: 5)
    #expect(abs(c4() / plain - 1) < 0.005)  // 回到平均律
    seek(to: 50)
    let mid = c4()
    #expect(mid / plain > 1.02 && mid / plain < 1.04)  // 只剩 t=10 的 +50c
    seek(to: 150)
    #expect(abs(c4() / tunedLinear - 1) < 0.005)
}
