// SPDX-License-Identifier: GPL-3.0-or-later
// E10: merge + routing + note-tracking acceptance (§6.2, §6.2.1, §7.1.1, §9.2).

import MidiEngineCore
import MidiSequencer
import Testing

private func mergeFixture(
    _ tracks: [ParsedMIDIFile.Track], arena: PayloadArena
) -> [MergedEvent] {
    // Fixture merge (tiny inputs, 1 MiB throwaway budget — cannot exceed).
    var budget = MemoryBudget(limit: 1 << 20)
    return try! TrackMerger().merge(tracks: tracks, arena: arena, budget: &budget)
}

private func voice(
    _ kind: RawMIDIEvent.Kind, tick: UInt32, channel: UInt8, data1: UInt8, data2: UInt8 = 0,
    port: UInt8 = 0
) -> RawMIDIEvent {
    RawMIDIEvent(
        tick: tick, kind: kind, channel: channel, port: port, data1: data1, data2: data2,
        payload: .inlineValue(value: 0, length: 0)
    )
}

private func track(_ events: [RawMIDIEvent]) -> ParsedMIDIFile.Track {
    ParsedMIDIFile.Track(events: events, endTick: 960)
}

private func sysExEvent(_ bytes: [UInt8], tick: UInt32, arena: inout PayloadArena) -> RawMIDIEvent {
    let slice = arena.append(bytes)
    return RawMIDIEvent(
        tick: tick, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
        payload: .arena(slice)
    )
}

private let gsReset: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7]
private let masterVol: [UInt8] = [0xF0, 0x7F, 0x7F, 0x04, 0x01, 0x00, 0x40, 0xF7]

private func routing1to1(ports: Int = 1) -> PortRouting {
    PortRouting.build(
        sourcePortCount: ports, sourceStandards: [MIDIStandard](repeating: .gm1, count: ports),
        backends: [4], policy: .fold
    )
}

// MARK: - Merge order

@Test func crossTrackOffBeforeOn() {
    let arena = PayloadArena()
    let merged = mergeFixture(
        [
            track([voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 100)]),
            track([voice(.noteOff, tick: 10, channel: 0, data1: 60)]),
        ],
        arena: arena
    )
    #expect(merged.map { $0.event.kind } == [.noteOff, .noteOn])
    #expect(merged.map { $0.track } == [1, 0])
}

@Test func zeroLengthSameTrackKept() {
    let arena = PayloadArena()
    let merged = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 100),
                voice(.noteOff, tick: 10, channel: 0, data1: 60),
            ])
        ],
        arena: arena
    )
    #expect(merged.map { $0.event.kind } == [.noteOn, .noteOff])
    // Zero-velocity On normalizes to Off kind.
    let zero = mergeFixture(
        [track([voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 0)])],
        arena: arena
    )
    #expect(zero.count == 1 && zero[0].event.kind == .noteOff && zero[0].priority == 4)
}

@Test func prescanAgreesWithMergeOnBlockedReset() throws {
    // Same shape as Core's blockedResetAcrossTracksIsGM1, both sides at
    // once: the merge plays Note, Note, Reset — and prescan must judge the
    // identical file GM1 (reset never pre-note). Shared MergeOrder rule.
    var arena = PayloadArena()
    let xg: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
    let tracks = [
        track([voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 100)]),
        track([
            voice(.noteOn, tick: 10, channel: 0, data1: 64, data2: 100),
            sysExEvent(xg, tick: 10, arena: &arena),
        ]),
    ]
    let merged = mergeFixture(tracks, arena: arena)
    #expect(merged.map { $0.event.kind } == [.noteOn, .noteOn, .sysEx])
    #expect(merged.map { $0.track } == [0, 1, 1])
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480), tracks: tracks, arena: arena
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let result = try PreScanner().scan(file, budget: &budget)
    #expect(result.segments.count == 1)
    #expect(result.segments[0][0]?.standard == .gm1)
}

@Test func bankPCPairsNeverSplit() throws {
    let arena = PayloadArena()
    let seq: [RawMIDIEvent] = [
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 9),
        voice(.programChange, tick: 0, channel: 0, data1: 1),
        voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 3),
        voice(.programChange, tick: 0, channel: 0, data1: 2),
    ]
    let merged = mergeFixture([track(seq)], arena: arena)
    #expect(merged.map { $0.event.data1 } == [0, 1, 0, 2])
    #expect(merged.map { $0.event.data2 } == [9, 0, 3, 0])
}

@Test func priorityAcrossTracks() {
    let arena = PayloadArena()
    var merged = mergeFixture(
        [
            track([voice(.programChange, tick: 5, channel: 0, data1: 1)]),
            track([voice(.controlChange, tick: 5, channel: 0, data1: 0, data2: 9)]),
        ],
        arena: arena
    )
    #expect(merged.map { $0.event.kind } == [.controlChange, .programChange])
    merged = mergeFixture(
        [
            track([voice(.noteOn, tick: 5, channel: 0, data1: 60, data2: 90)]),
            track([voice(.controlChange, tick: 5, channel: 0, data1: 7, data2: 100)]),
        ],
        arena: arena
    )
    #expect(merged.map { $0.event.kind } == [.controlChange, .noteOn])
    // Same tick + same priority: smaller track number wins.
    merged = mergeFixture(
        [
            track([voice(.noteOn, tick: 5, channel: 0, data1: 60, data2: 90)]),
            track([voice(.noteOn, tick: 5, channel: 0, data1: 64, data2: 90)]),
        ],
        arena: arena
    )
    #expect(merged.map { $0.track } == [0, 1])
}

@Test func resetOutranksGeneralSysEx() {
    var arena = PayloadArena()
    let reset = sysExEvent(gsReset, tick: 0, arena: &arena)
    let vol = sysExEvent(masterVol, tick: 0, arena: &arena)
    let on = voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
    let merged = mergeFixture(
        [track([on]), track([vol]), track([reset])], arena: arena
    )
    #expect(merged.map { $0.track } == [2, 1, 0])
    #expect(merged.map { $0.priority } == [0, 3, 5])
}

@Test func mergeEmptyAndMeta() {
    let arena = PayloadArena()
    #expect(mergeFixture([], arena: arena).isEmpty)
    #expect(mergeFixture([track([])], arena: arena).isEmpty)
    let merged = mergeFixture(
        [track([voice(.meta, tick: 3, channel: 0, data1: 0x51)])], arena: arena
    )
    #expect(merged.count == 1 && merged[0].priority == 0)
}

// MARK: - Routing policies

@Test func routingFold() {
    let routing = PortRouting.build(
        sourcePortCount: 4, sourceStandards: [.gm1, .gs, .xg, .gm2],
        backends: [1], policy: .fold
    )
    #expect(routing[0, 5] == RouteDestination(backend: 0, port: 0, channel: 5))
    #expect(routing[1, 5] == RouteDestination(backend: 0, port: 0, channel: 5))
    #expect(routing[3, 15] == RouteDestination(backend: 0, port: 0, channel: 15))
    #expect(routing.diagnostics.count == 3)
    #expect(routing.diagnostics.allSatisfy { $0.code == .portFolded })
    // Folded destination takes the smallest source port's standard.
    #expect(routing.initialStandards == [DestPortStandard(backend: 0, port: 0, standard: .gm1)])
}

@Test func routingDrop() {
    let routing = PortRouting.build(
        sourcePortCount: 3, sourceStandards: [.gm1, .gm1, .gm1],
        backends: [1], policy: .drop
    )
    #expect(routing[0, 0] != nil && routing[1, 0] == nil && routing[2, 0] == nil)
    #expect(routing.diagnostics.count == 2)
    #expect(routing.diagnostics.allSatisfy { $0.code == .portDropped })
}

@Test func routingSecondary() {
    let routing = PortRouting.build(
        sourcePortCount: 4, sourceStandards: [.gm1, .gm1, .gm1, .gm1],
        backends: [2, 1], policy: .routeToSecondary(backend: 1)
    )
    #expect(routing[0, 0] == RouteDestination(backend: 0, port: 0, channel: 0))
    #expect(routing[1, 0] == RouteDestination(backend: 0, port: 1, channel: 0))
    #expect(routing[2, 7] == RouteDestination(backend: 1, port: 0, channel: 7))
    #expect(routing[3, 7] == RouteDestination(backend: 1, port: 0, channel: 7))
    #expect(routing.diagnostics.count == 1)
    #expect(routing.diagnostics[0].code == .portFolded)
    #expect(routing.initialStandards.count == 3)
}

@Test func routingCleanAndOutOfRange() {
    let routing = PortRouting.build(
        sourcePortCount: 2, sourceStandards: [.gs, .xg],
        backends: [4], policy: .fold
    )
    #expect(routing.diagnostics.isEmpty)
    #expect(routing[1, 9] == RouteDestination(backend: 0, port: 1, channel: 9))
    #expect(
        routing.initialStandards == [
            DestPortStandard(backend: 0, port: 0, standard: .gs),
            DestPortStandard(backend: 0, port: 1, standard: .xg),
        ])
    #expect(routing[2, 0] == nil && routing[127, 15] == nil)
}

// MARK: - Note tracker

/// Unbounded reference FIFO (ticket: implementation must match this 100%).
private struct RefFIFO {
    var records: [(sent: Int8, released: Bool)] = []
    mutating func push(_ sent: Int8) { records.append((sent, false)) }
    mutating func pop() -> ActiveNoteTracker.NoteOffAction {
        guard !records.isEmpty else { return .orphan }
        let record = records.removeFirst()
        if record.sent >= 0, !record.released {
            return .send(pitch: UInt8(record.sent))
        }
        return .consume
    }
    mutating func markAllReleased() {
        for i in records.indices { records[i].released = true }
    }
}

private func packed(_ channel: UInt8 = 0, _ key: UInt8 = 60) -> UInt32 {
    RouteDestination(backend: 0, port: 0, channel: channel).packed(sourceKey: key)
}

@Test func trackerSeventeenMatchesReference() throws {
    // 17 same-key Ons (3 muted) then 17 Offs, one track.
    var events: [RawMIDIEvent] = []
    for i in 0..<17 {
        events.append(voice(.noteOn, tick: UInt32(i), channel: 0, data1: 60, data2: 100))
    }
    for i in 0..<17 {
        events.append(voice(.noteOff, tick: UInt32(100 + i), channel: 0, data1: 60))
    }
    let merged = mergeFixture([track(events)], arena: PayloadArena())
    var budget = MemoryBudget()
    var tracker = try ActiveNoteTracker.scan(
        events: merged, routing: routing1to1(), budget: &budget)
    #expect(tracker.capacity(packed: packed()) == 17)
    var reference = RefFIFO()
    var actual: [ActiveNoteTracker.NoteOffAction] = []
    var expected: [ActiveNoteTracker.NoteOffAction] = []
    let muted: Set<Int> = [3, 7, 11]
    for i in 0..<17 {
        let sent: Int8 = muted.contains(i) ? -1 : 60
        tracker.noteOn(packed: packed(), sentPitch: sent)
        reference.push(sent)
    }
    for _ in 0..<17 {
        actual.append(tracker.noteOff(packed: packed()))
        expected.append(reference.pop())
    }
    #expect(actual == expected)
    #expect(
        actual.filter {
            if case .send = $0 { return true }
            return false
        }.count == 14)
    // 18th Off is an orphan on both.
    #expect(tracker.noteOff(packed: packed()) == .orphan)
    #expect(reference.pop() == .orphan)
}
@Test func trackerSustainAndEpochs() throws {
    var budget = MemoryBudget()
    // Sustain holds two Offs: depth 2.
    let held = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOn, tick: 1, channel: 0, data1: 60, data2: 90),
                voice(.controlChange, tick: 2, channel: 0, data1: 64, data2: 127),
                voice(.noteOff, tick: 3, channel: 0, data1: 60),
                voice(.noteOff, tick: 4, channel: 0, data1: 60),
                voice(.controlChange, tick: 5, channel: 0, data1: 64, data2: 0),
            ])
        ],
        arena: PayloadArena()
    )
    let sustain = try ActiveNoteTracker.scan(events: held, routing: routing1to1(), budget: &budget)
    #expect(sustain.capacity(packed: packed()) == 2)
    // Without sustain the same notes pair immediately: depth 1.
    let direct = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOff, tick: 1, channel: 0, data1: 60),
                voice(.noteOn, tick: 2, channel: 0, data1: 60, data2: 90),
                voice(.noteOff, tick: 3, channel: 0, data1: 60),
            ])
        ],
        arena: PayloadArena()
    )
    let plain = try ActiveNoteTracker.scan(events: direct, routing: routing1to1(), budget: &budget)
    #expect(plain.capacity(packed: packed()) == 1)
    // Batch-4 F2: live dispatch never discards records at a reset SysEx, so
    // scan must not clear either — depth accumulates across the reset (3).
    var arena = PayloadArena()
    let reset = sysExEvent(gsReset, tick: 5, arena: &arena)
    let epoch = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOn, tick: 1, channel: 0, data1: 60, data2: 90),
                reset,
                voice(.noteOn, tick: 6, channel: 0, data1: 60, data2: 90),
                voice(.noteOff, tick: 7, channel: 0, data1: 60),
            ])
        ],
        arena: arena
    )
    let split = try ActiveNoteTracker.scan(events: epoch, routing: routing1to1(), budget: &budget)
    #expect(split.capacity(packed: packed()) == 3)
}

@Test func trackerOverflowEvictsOldestAndUnseenDrops() throws {
    var budget = MemoryBudget()
    let merged = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOn, tick: 1, channel: 0, data1: 60, data2: 90),
            ])
        ],
        arena: PayloadArena()
    )
    var tracker = try ActiveNoteTracker.scan(
        events: merged, routing: routing1to1(), budget: &budget)
    #expect(tracker.capacity(packed: packed()) == 2)
    #if !DEBUG
        // Deliberate overflow/unseen trips the debug-only assert by design;
        // the degradation itself is verified in release-configuration runs.
        #expect(tracker.noteOn(packed: packed(), sentPitch: 70) == .recorded)
        #expect(tracker.noteOn(packed: packed(), sentPitch: 71) == .recorded)
        // Overflow: oldest record (70) evicted, new record kept — no trap.
        #expect(tracker.noteOn(packed: packed(), sentPitch: 72) == .overflowEvictedOldest)
        #expect(tracker.noteOff(packed: packed()) == .send(pitch: 71))
        #expect(tracker.noteOff(packed: packed()) == .send(pitch: 72))
        #expect(tracker.noteOff(packed: packed()) == .orphan)
        // Unseen key: dropped from tracking, its Off takes the orphan path.
        #expect(tracker.noteOn(packed: packed(0, 61), sentPitch: 61) == .unseenKeyDropped)
        #expect(tracker.noteOff(packed: packed(0, 61)) == .orphan)
    #endif
}

@Test func trackerLimitExceeded() {
    let merged = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOff, tick: 1, channel: 0, data1: 60),
            ])
        ],
        arena: PayloadArena()
    )
    var tiny = MemoryBudget(limit: 50)
    do {
        _ = try ActiveNoteTracker.scan(events: merged, routing: routing1to1(), budget: &tiny)
        Issue.record("expected limitExceeded")
    } catch EngineError.limitExceeded {
    } catch {
        Issue.record("wrong error: \(error)")
    }
}

@Test func mergeReservesBeforeMerging() {
    let events = [
        voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
        voice(.noteOff, tick: 10, channel: 0, data1: 60),
    ]
    // Room for 1 of 2 merged events: the up-front reserve throws before
    // any output array is allocated (output count == input count, exact).
    var tiny = MemoryBudget(limit: MemoryLayout<MergedEvent>.stride)
    do {
        _ = try TrackMerger().merge(
            tracks: [track(events)], arena: PayloadArena(), budget: &tiny
        )
        Issue.record("expected limitExceeded")
    } catch EngineError.limitExceeded {
    } catch {
        Issue.record("wrong error: \(error)")
    }
    // Exact bound succeeds.
    var exact = MemoryBudget(limit: 2 * MemoryLayout<MergedEvent>.stride)
    do {
        let merged = try TrackMerger().merge(
            tracks: [track(events)], arena: PayloadArena(), budget: &exact
        )
        #expect(merged.count == 2)
    } catch {
        Issue.record("exact bound must succeed: \(error)")
    }
}

@Test func trackerDrainClearAndMask() throws {
    let merged = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                voice(.noteOn, tick: 1, channel: 1, data1: 64, data2: 90),
            ])
        ],
        arena: PayloadArena()
    )
    var budget = MemoryBudget()
    var tracker = try ActiveNoteTracker.scan(
        events: merged, routing: routing1to1(), budget: &budget)
    tracker.noteOn(packed: packed(0, 60), sentPitch: 62)  // Transposed up 2.
    tracker.noteOn(packed: packed(1, 64), sentPitch: -1)  // Muted.
    // Drain channel 0 only: one pitch out.
    var drained: [(UInt32, UInt8)] = []
    tracker.drainSounding(prefix: 0x00_00_00_00, mask: 0xFFFF_FF00) { packed, pitch in
        drained.append((packed, pitch))
    }
    #expect(drained.count == 1 && drained[0].1 == 62)
    // Late Offs consume (released / muted), never re-send.
    #expect(tracker.noteOff(packed: packed(0, 60)) == .consume)
    #expect(tracker.noteOff(packed: packed(1, 64)) == .consume)
    // Clear drops everything; unknown keys are orphans with zero capacity.
    tracker.clear()
    #expect(tracker.noteOff(packed: packed(0, 60)) == .orphan)
    #expect(tracker.capacity(packed: packed(2, 60)) == 0)
}

@Test func trackerDroppedPortsSkipped() throws {
    let routing = PortRouting.build(
        sourcePortCount: 2, sourceStandards: [.gm1, .gm1],
        backends: [1], policy: .drop
    )
    let merged = mergeFixture(
        [
            track([
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90, port: 1),
                voice(.noteOff, tick: 1, channel: 0, data1: 60, port: 1),
            ])
        ],
        arena: PayloadArena()
    )
    var budget = MemoryBudget()
    let tracker = try ActiveNoteTracker.scan(events: merged, routing: routing, budget: &budget)
    #expect(tracker.capacity(packed: packed()) == 0)
}

@Test func trackerMappedDrumCollisionAndDrop() throws {
    let events = [UInt8(19), 39, 90].map {
        voice(.noteOn, tick: 0, channel: 0, data1: $0, data2: 100)
    }
    var budget = MemoryBudget()
    var tracker = try ActiveNoteTracker.scan(
        events: mergeFixture([track(events)], arena: PayloadArena()),
        routing: routing1to1(), budget: &budget)
    for _ in 0..<1000 {
        tracker.noteOn(packed: packed(0, 19), sentPitch: 39, mappedDrum: true)
        tracker.noteOn(packed: packed(0, 39), sentPitch: 39, mappedDrum: true)
        tracker.noteOn(packed: packed(0, 90), sentPitch: -1)
        #expect(tracker.noteOff(packed: packed(0, 19)) == .consume)
        #expect(tracker.noteOff(packed: packed(0, 39)) == .send(pitch: 39))
        #expect(tracker.noteOff(packed: packed(0, 90)) == .consume)
    }
}
