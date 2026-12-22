// SPDX-License-Identifier: GPL-3.0-or-later
// E11: tempo/loop/segments/score acceptance (§2.3, §3.1, §6.1, §6.4, A3).

import MidiCompat
import MidiEngineCore
@testable import MidiSequencer
import Testing

private func preparedSong(
    file: ParsedMIDIFile, mode: SequenceMode, standards: [MIDIStandard]
) throws -> PreparedSong {
    // Fixture prepare (tiny inputs, 1 MiB throwaway budget — cannot exceed).
    var budget = MemoryBudget(limit: 1 << 20)
    return try PreparedSong.build(
        file: file, mode: mode, routing: routing1to1(), standards: standards,
        budget: &budget
    )
}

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

private func tempoMeta(tick: UInt32, mpq: UInt32) -> RawMIDIEvent {
    RawMIDIEvent(
        tick: tick, kind: .meta, channel: 0, port: 0, data1: 0x51, data2: 0,
        payload: .inlineValue(value: mpq, length: 3)
    )
}

private func sigMeta(tick: UInt32, numerator: UInt8, power: UInt8) -> RawMIDIEvent {
    let value = UInt32(numerator) << 24 | UInt32(power) << 16 | UInt32(24) << 8 | UInt32(8)
    return RawMIDIEvent(
        tick: tick, kind: .meta, channel: 0, port: 0, data1: 0x58, data2: 0,
        payload: .inlineValue(value: value, length: 4)
    )
}

private func markerMeta(_ text: String, tick: UInt32, arena: inout PayloadArena) -> RawMIDIEvent {
    let slice = arena.append(Array(text.utf8))
    return RawMIDIEvent(
        tick: tick, kind: .meta, channel: 0, port: 0, data1: 0x06, data2: 0,
        payload: .arena(slice)
    )
}

private func sysExMeta(_ bytes: [UInt8], tick: UInt32, arena: inout PayloadArena) -> RawMIDIEvent {
    let slice = arena.append(bytes)
    return RawMIDIEvent(
        tick: tick, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
        payload: .arena(slice)
    )
}

private func track(_ events: [RawMIDIEvent], endTick: UInt32 = 1920) -> ParsedMIDIFile.Track {
    ParsedMIDIFile.Track(events: events, endTick: endTick)
}

private func routing1to1() -> PortRouting {
    PortRouting.build(
        sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold
    )
}

// MARK: - TempoMap

@Test func tempoDefaultAndChanges() {
    let map = TempoMap(events: [], division: .ppq(480), endTick: 960)
    #expect(map.tickToSongSeconds(0) == 0 && map.tickToSongSeconds(480) == 0.5)
    let merged = mergeFixture(
        [track([tempoMeta(tick: 0, mpq: 500_000), tempoMeta(tick: 480, mpq: 250_000)])],
        arena: PayloadArena()
    )
    let changed = TempoMap(events: merged, division: .ppq(480), endTick: 960)
    #expect(abs(changed.tickToSongSeconds(960) - 0.75) < 1e-9)
    #expect(changed.songSecondsToTick(0.75) == 960)
    #expect(changed.songSecondsToTick(1.0) == 1440)
    #expect(changed.songSecondsToTick(-1) == 0)
    // Same-tick duplicates: last wins, no downstream shift.
    let dup = mergeFixture(
        [track([tempoMeta(tick: 0, mpq: 500_000), tempoMeta(tick: 0, mpq: 250_000)])],
        arena: PayloadArena()
    )
    #expect(TempoMap(events: dup, division: .ppq(480), endTick: 480).tickToSongSeconds(480) == 0.25)
}

@Test func smpte29IgnoresTempo() {
    let division = TimeDivision.smpte(fps: .fps29, ticksPerFrame: 80)
    let plain = TempoMap(events: [], division: division, endTick: 2_400_000)
    // 2,400,000 ticks at 30000/1001*80 ticks/s = exactly 1001 s.
    #expect(abs(plain.tickToSongSeconds(2_400_000) - 1001) < 1e-6)
    #expect(plain.songSecondsToTick(1001) == 2_400_000)
    let merged = mergeFixture(
        [track([tempoMeta(tick: 0, mpq: 250_000)])], arena: PayloadArena()
    )
    let withTempo = TempoMap(events: merged, division: division, endTick: 2_400_000)
    #expect(withTempo == plain)  // FF51 ignored in SMPTE mode.
}

@Test func measuresAndSignatures() {
    let merged = mergeFixture(
        [track([sigMeta(tick: 1920, numerator: 3, power: 2)])], arena: PayloadArena()
    )
    let map = TempoMap(events: merged, division: .ppq(480), endTick: 3360)
    #expect(map.measureAndBeat(atTick: 0) == (0, 0.0))
    #expect(map.measureAndBeat(atTick: 480) == (0, 1.0))
    #expect(map.measureAndBeat(atTick: 1920) == (1, 0.0))
    #expect(map.measureAndBeat(atTick: 3360) == (2, 0.0))  // 3/4 bar = 1440 ticks.
    #expect(map.timeSignature(atTick: 0) == (4, 4))
    #expect(map.timeSignature(atTick: 2000) == (3, 4))
}

// MARK: - LoopDetector

@Test func loopPairLevels() {
    var arena = PayloadArena()
    // Level 1: first valid pair, case-insensitive.
    var merged = mergeFixture(
        [
            track([
                markerMeta("LoopStart", tick: 100, arena: &arena),
                markerMeta("LOOPEND", tick: 500, arena: &arena),
            ])
        ],
        arena: arena
    )
    var (range, diags) = LoopDetector.detect(events: merged, arena: arena, eotTick: 1000)
    #expect(range.startTick == 100 && range.endTick == 500 && range.enabled && diags.isEmpty)
    // Space spellings also pair.
    merged = mergeFixture(
        [
            track([
                markerMeta("Loop Start", tick: 100, arena: &arena),
                markerMeta("loop end", tick: 500, arena: &arena),
            ])
        ],
        arena: arena
    )
    (range, diags) = LoopDetector.detect(events: merged, arena: arena, eotTick: 1000)
    #expect(range.startTick == 100 && range.endTick == 500 && range.enabled)
    // Level 2: lone start.
    merged = mergeFixture(
        [track([markerMeta("loopStart", tick: 100, arena: &arena)])], arena: arena
    )
    (range, diags) = LoopDetector.detect(events: merged, arena: arena, eotTick: 1000)
    #expect(range.startTick == 100 && range.endTick == 1000 && range.enabled && diags.isEmpty)
    // Level 3: first CC111 (any value).
    merged = mergeFixture(
        [track([voice(.controlChange, tick: 200, channel: 0, data1: 111, data2: 0)])],
        arena: arena
    )
    (range, _) = LoopDetector.detect(events: merged, arena: arena, eotTick: 1000)
    #expect(range.startTick == 200 && range.endTick == 1000 && range.enabled)
    // Level 4: whole segment.
    (range, _) = LoopDetector.detect(events: [], arena: arena, eotTick: 1000)
    #expect(range.startTick == 0 && range.endTick == 1000 && range.enabled)
}

@Test func loopTrimOnlyChangesTheUnmarkedFallback() throws {
    var arena = PayloadArena()
    let marker = markerMeta("loopStart", tick: 0, arena: &arena)
    let cc = voice(.controlChange, tick: 0, channel: 0, data1: 111)
    let notes = [
        voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 0),
        voice(.noteOn, tick: 960, channel: 0, data1: 60, data2: 90),
    ]
    func start(_ events: [RawMIDIEvent], trim: Bool = true) throws -> UInt32 {
        let file = ParsedMIDIFile(
            format: .type1, timeDivision: .ppq(480), tracks: [track(events)], arena: arena)
        var budget = MemoryBudget(limit: 1 << 20)
        let song = try PreparedSong.build(
            file: file, mode: .single(0), routing: routing1to1(), standards: [.gm1],
            trimLeadingSilence: trim, budget: &budget)
        return song.segments[0].loop.startTick
    }
    #expect(try start(notes) == 864)  // first note at 1 s, keep 100 ms
    #expect(try start(notes, trim: false) == 0)
    #expect(try start([marker] + notes) == 0)
    #expect(try start([cc] + notes) == 0)
    #expect(try start([]) == 0)
}

@Test func loopInvalidAndEmpty() {
    var arena = PayloadArena()
    // End on the start tick is invalid (diagnosed); the later end pairs.
    // A second pair after it is extra (2 more diagnostics).
    let merged = mergeFixture(
        [
            track([
                markerMeta("loopStart", tick: 100, arena: &arena),
                markerMeta("loopEnd", tick: 100, arena: &arena),
                markerMeta("loopEnd", tick: 500, arena: &arena),
                markerMeta("loopStart", tick: 600, arena: &arena),
                markerMeta("loopEnd", tick: 700, arena: &arena),
            ])
        ],
        arena: arena
    )
    let (range, diags) = LoopDetector.detect(events: merged, arena: arena, eotTick: 1000)
    #expect(range.startTick == 100 && range.endTick == 500 && range.enabled)
    #expect(diags.count == 3)
    #expect(diags.allSatisfy { $0.code == .invalidLoopMarker })
    // Orphan end: diagnosed, falls through to whole segment.
    let orphan = mergeFixture(
        [track([markerMeta("loopEnd", tick: 500, arena: &arena)])], arena: arena
    )
    let (whole, diags2) = LoopDetector.detect(events: orphan, arena: arena, eotTick: 1000)
    #expect(whole.startTick == 0 && whole.enabled && diags2.count == 1)
    // Empty intervals never fold back.
    let atEOT = mergeFixture(
        [track([markerMeta("loopStart", tick: 1000, arena: &arena)])], arena: arena
    )
    #expect(LoopDetector.detect(events: atEOT, arena: arena, eotTick: 1000).range.enabled == false)
    #expect(LoopDetector.detect(events: [], arena: arena, eotTick: 0).range.enabled == false)
}

// MARK: - PreparedSong (Type 2)

private func type2File() -> ParsedMIDIFile {
    ParsedMIDIFile(
        format: .type2, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 480, channel: 0, data1: 60),
                ],
                endTick: 480
            ),
            track(
                [
                    voice(.noteOn, tick: 0, channel: 1, data1: 64, data2: 90),
                    voice(.noteOff, tick: 480, channel: 1, data1: 64),
                ],
                endTick: 480
            ),
        ]
    )
}

@Test func type2SingleAndBounds() throws {
    let file = type2File()
    let song = try preparedSong(file: file, mode: .single(1), standards: [.gm1])
    #expect(song.segments.count == 1 && song.segments[0].index == 1)
    #expect(song.totalSeconds == 0.5)
    #expect(song.segments[0].events.count == 2)
    do {
        _ = try preparedSong(file: file, mode: .single(9), standards: [.gm1])
        Issue.record("expected invalidSequenceIndex")
    } catch EngineError.invalidSequenceIndex(let index) {
        #expect(index == 9)
    }
}

@Test func type2ConcatenateOffsets() throws {
    let file = type2File()
    let song = try preparedSong(file: file, mode: .concatenate, standards: [.gm1])
    #expect(song.segments.count == 2 && song.totalSeconds == 1.0)
    #expect(song.segments[1].startSeconds == 0.5)
    // Mid-segment position.
    let mid = song.positionForSongSeconds(0.25)
    #expect(mid.segment == 0 && mid.tick == 240 && mid.songSeconds == 0.25)
    // Exactly on the boundary selects the latter segment.
    let boundary = song.positionForSongSeconds(0.5)
    #expect(boundary.segment == 1 && boundary.tick == 0)
    #expect(song.songSeconds(segment: 1, tick: 480) == 1.0)
    #expect(song.songSeconds(segment: 0, tick: 0) == 0.0)
}

@Test func type01SingleSequence() throws {
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [track([voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)])]
    )
    let single = try preparedSong(file: file, mode: .single(0), standards: [.gm1])
    let concat = try preparedSong(file: file, mode: .concatenate, standards: [.gm1])
    #expect(single.segments.count == 1 && concat.segments.count == 1)
    #expect(single.segments == concat.segments)
    do {
        _ = try preparedSong(file: file, mode: .single(1), standards: [.gm1])
        Issue.record("expected invalidSequenceIndex")
    } catch EngineError.invalidSequenceIndex {
    }
}

// MARK: - Score timeline

private func scoreTestSong() throws -> PreparedSong {
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    voice(.programChange, tick: 0, channel: 0, data1: 0),
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOn, tick: 0, channel: 9, data1: 36, data2: 100),
                    voice(.noteOn, tick: 0, channel: 1, data1: 67, data2: 80),  // Unclosed.
                    voice(.noteOff, tick: 100, channel: 2, data1: 70),  // Orphan.
                    voice(.noteOff, tick: 120, channel: 9, data1: 36),
                    voice(.noteOff, tick: 480, channel: 0, data1: 60),
                    voice(.noteOn, tick: 1920, channel: 0, data1: 64, data2: 90),
                    voice(.noteOff, tick: 2400, channel: 0, data1: 64),
                ],
                endTick: 4800
            )
        ]
    )
    return try preparedSong(file: file, mode: .single(0), standards: [.gm1])
}

@Test func scoreSpansAndMeasures() throws {
    let song = try scoreTestSong()
    let score = song.segments[0].score
    #expect(score.totalMeasures == 3)  // 4800 ticks = 2.5 bars of 1920.
    #expect(score.notesByMeasure.count == 3)
    // Measure 0: piano C4 + drum + unclosed G4; measure 1: piano E4.
    #expect(score.notesByMeasure[0].count == 3)
    #expect(score.notesByMeasure[1].count == 1)
    let first = score.notesByMeasure[0].first { $0.pitch == 60 }!
    #expect(first.startTick == 0 && first.endTick == 480)
    #expect(first.startSeconds == 0 && first.endSeconds == 0.5)
    #expect(first.isDrum == false && first.destChannel == 0)
    let drum = score.notesByMeasure[0].first { $0.pitch == 36 }!
    #expect(drum.isDrum == true && drum.destChannel == 9)
    // Unclosed pairs at the last event tick (2400); orphan Off ignored.
    let hanging = score.notesByMeasure[0].first { $0.pitch == 67 }!
    #expect(hanging.endTick == 2400)
    #expect(score.notesByMeasure.flatMap { $0 }.allSatisfy { $0.pitch != 70 })
}

@Test func scorePartsGroupingAndClefs() throws {
    let song = try scoreTestSong()
    let parts = song.segments[0].score.parts
    // Family order: percussion (drums) before keyboard (piano).
    #expect(parts.map { $0.destChannel } == [9, 0, 1])
    #expect(parts.map { $0.family } == [.percussion, .keyboard, .keyboard])
    #expect(parts.map { $0.clef } == [.percussion, .treble, .treble])
    let piano = parts.first { $0.destChannel == 0 }!
    #expect(piano.program == 0 && piano.presetName == "Acoustic Grand Piano")
    #expect(piano.lowPitch == 60 && piano.highPitch == 64 && piano.noteCount == 2)
    let drums = parts.first { $0.destChannel == 9 }!
    #expect(drums.presetName == "Drums" && drums.noteCount == 1)
}

@Test func scoreBassClefAndVotes() throws {
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    voice(.programChange, tick: 0, channel: 0, data1: 0),
                    voice(.programChange, tick: 0, channel: 0, data1: 42),
                    voice(.programChange, tick: 0, channel: 0, data1: 42),
                    voice(.noteOn, tick: 0, channel: 0, data1: 36, data2: 90),
                    voice(.noteOff, tick: 480, channel: 0, data1: 36),
                ],
                endTick: 480)
        ]
    )
    let song = try preparedSong(file: file, mode: .single(0), standards: [.gm1])
    let part = song.segments[0].score.parts.first!
    #expect(part.program == 42)  // Most frequent wins.
    #expect(part.presetName == "Cello" && part.clef == .bass && part.family == .strings)
}

@Test func scoreDrumFlipSimulation() throws {
    var arena = PayloadArena()
    // GS part 1 (channel 1, index 0) -> drum map 1 at tick 480.
    let flip = sysExMeta(
        [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x11, 0x15, 0x01, 0x19, 0xF7], tick: 480,
        arena: &arena)
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 240, channel: 0, data1: 60),
                    flip,
                    voice(.noteOn, tick: 960, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 1200, channel: 0, data1: 60),
                ],
                endTick: 1200
            )
        ],
        arena: arena
    )
    let song = try preparedSong(file: file, mode: .single(0), standards: [.gs])
    let spans = song.segments[0].score.notesByMeasure.flatMap { $0 }
    #expect(spans.count == 2)
    #expect(spans[0].isDrum == false && spans[1].isDrum == true)
    // Part clef follows the first note (melodic here).
    #expect(song.segments[0].score.parts.first!.isDrum == false)
}

@Test func scoreXGKitNamesFollowSelectedBank() throws {
    let file = ParsedMIDIFile(
        format: .type0, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 126),
                    voice(.programChange, tick: 0, channel: 0, data1: 0),
                    voice(.controlChange, tick: 0, channel: 1, data1: 0, data2: 127),
                    voice(.programChange, tick: 0, channel: 1, data1: 0),
                    voice(.controlChange, tick: 0, channel: 2, data1: 0, data2: 127),
                    voice(.programChange, tick: 0, channel: 2, data1: 43),
                    // Merely queuing a melodic bank must not change the active SFX kit.
                    voice(.controlChange, tick: 120, channel: 0, data1: 0, data2: 0),
                    voice(.noteOn, tick: 240, channel: 0, data1: 36, data2: 100),
                    voice(.noteOn, tick: 240, channel: 1, data1: 36, data2: 100),
                    voice(.noteOn, tick: 240, channel: 2, data1: 36, data2: 100),
                    voice(.noteOff, tick: 480, channel: 0, data1: 36),
                    voice(.noteOff, tick: 480, channel: 1, data1: 36),
                    voice(.noteOff, tick: 480, channel: 2, data1: 36),
                ], endTick: 480)
        ])
    let routing = PortRouting.build(
        sourcePortCount: 1, sourceStandards: [.xg], backends: [1], policy: .fold)
    var budget = MemoryBudget(limit: 1 << 20)
    let song = try PreparedSong.build(
        file: file, mode: .single(0), routing: routing, standards: [.xg], budget: &budget)
    let score = song.segments[0].score
    #expect(score.parts.map(\.presetName) == ["SFX Kit 1", "Standard Kit 1", "Drums"])
    #expect(score.parts.map(\.clef) == [.percussion, .percussion, .percussion])
}

@Test func scoreTimeSigChanges() throws {
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [track([sigMeta(tick: 1920, numerator: 3, power: 2)], endTick: 3360)])
    let song = try preparedSong(file: file, mode: .single(0), standards: [.gm1])
    let changes = song.segments[0].score.timeSigChanges
    #expect(changes.count == 2)
    #expect(changes[0].measure == 0 && changes[0].numerator == 4)
    #expect(changes[1].measure == 1 && changes[1].numerator == 3 && changes[1].denominator == 4)
}

@Test func scoreMT32Gating() throws {
    var arena = PayloadArena()
    // MT-32 assignment moving rhythm to channel 1 (index 0).
    var bytes: [UInt8] = [
        0xF0, 0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x0D, 1, 2, 3, 4, 5, 6, 7, 8, 0,
    ]
    var sum = 0
    for byte in bytes[5...] { sum += Int(byte) }
    bytes.append(UInt8((128 - sum & 0x7F) & 0x7F))
    bytes.append(0xF7)
    let assign = sysExMeta(bytes, tick: 0, arena: &arena)
    let note: [RawMIDIEvent] = [
        voice(.noteOn, tick: 480, channel: 0, data1: 60, data2: 90),
        voice(.noteOff, tick: 960, channel: 0, data1: 60),
    ]
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [track([assign] + note, endTick: 960)], arena: arena)
    // GM port: assignment ignored.
    let gm = try preparedSong(file: file, mode: .single(0), standards: [.gm1])
    #expect(gm.segments[0].score.notesByMeasure[0].first!.isDrum == false)
    // MT-32 port: rhythm moves to channel 0.
    let mt = try preparedSong(file: file, mode: .single(0), standards: [.mt32])
    #expect(mt.segments[0].score.notesByMeasure[0].first!.isDrum == true)
}

@Test func scoreMT32PartNameFollowsSongTimbreMemory() throws {
    var arena = PayloadArena()
    // Timbre memory #8 "HiHat-----" and patch 111 -> group M #8 (DT1; sums not checked).
    var name: [UInt8] = [0xF0, 0x41, 0x10, 0x16, 0x12, 0x08, 0x10, 0x00]
    name += Array("HiHat-----".utf8) + [0x00, 0xF7]
    let off = 111 * 8
    let patch: [UInt8] =
        [
            0xF0, 0x41, 0x10, 0x16, 0x12, 0x05, UInt8(off >> 7), UInt8(off & 0x7F), 2, 8, 24, 50,
            12, 0, 0, 0, 0x00, 0xF7,
        ]
    let file = ParsedMIDIFile(
        format: .type0, timeDivision: .ppq(480),
        tracks: [
            track(
                [
                    sysExMeta(name, tick: 0, arena: &arena),
                    sysExMeta(patch, tick: 0, arena: &arena),
                    voice(.programChange, tick: 0, channel: 4, data1: 111),
                    voice(.programChange, tick: 0, channel: 5, data1: 47),
                    voice(.noteOn, tick: 0, channel: 4, data1: 60, data2: 100),
                    voice(.noteOff, tick: 240, channel: 4, data1: 60),
                    voice(.noteOn, tick: 0, channel: 5, data1: 60, data2: 100),
                    voice(.noteOff, tick: 240, channel: 5, data1: 60),
                ], endTick: 480)
        ], arena: arena)
    let song = try preparedSong(file: file, mode: .single(0), standards: [.mt32])
    let parts = song.segments[0].score.parts
    let remapped = parts.first { $0.destChannel == 4 }!
    #expect(remapped.presetName == "HiHat-----")
    #expect(remapped.programNames[111] == "HiHat-----")
    // A program the song did not remap keeps its ROM-default name.
    let plain = parts.first { $0.destChannel == 5 }!
    #expect(plain.presetName == PresetTables.mt32Name(program: 47))
}

@Test func xgTempoClockSeekAndScale() {
    let events = mergeFixture([track([tempoMeta(tick: 480, mpq: 1_000_000)])], arena: PayloadArena())
    let map = TempoMap(events: events, division: .ppq(480), endTick: 960)
    #expect(map.effectTiming(at: 0.5, scale: 1).beat == 1)
    #expect(map.effectTiming(at: 0, scale: 1).beat == 0.5)
    #expect(map.effectTiming(at: 0.5, scale: 2).beat == 0.5)
    #expect(map.effectTiming(at: 0, scale: 1).next == 0.5)
}
