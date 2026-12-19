// SPDX-License-Identifier: GPL-3.0-or-later
// P2-03 PLAY5 converter: a self-generated .M fixture with every token kind.

import Foundation
import Testing

@testable import MidiEngineCore

/// One FM voice (ALG 4, a looping amplitude envelope), one SSG voice
/// (noise+tone), tempo 16 (exactly 2 ticks per interrupt, 48.69 BPM).
private enum Play5Fixture {
    static let fmVoice: [UInt8] = [
        0x34,  // FB 3, ALG 4
        0x12, 0x00, 0x01, 0x01,  // DT/ML per operator
        0x0A, 0x1E, 0x28, 0x00,  // TL (carriers go silent until key-on)
        0x31, 0x31, 0x31, 0x31,  // KS/AR
        0x03, 0x03, 0x07, 0x08,  // AM/DR
        0x00, 0x00, 0x0A, 0x0A,  // SR
        0xF5, 0xF7, 0xF9, 0xA9,  // SL/RR
        0xF0,  // key-on mask base
        0x09, 15, 24,  // amplitude envelope: on, loops from depth 24; rate 15
        0x00, 31, 63,  // pitch envelope: off
    ]
    static let ssgVoice: [UInt8] = [8, 2, 0, 0, 0, 0, 0x10, 0]

    /// FM track 0: C3, then E3 carrying the slur mark (no key-off of its
    /// own; the rest after it continues legato). SSG track 3: one
    /// quarter-tone F3 with an envelope delay.
    static let track0: [UInt8] = [0x86, 0xA8, 0xB0, 0xCE, 0x30, 0xE0, 0x34, 0x0E, 0xF1]
    static let track3: [UInt8] = [0x89, 0xA3, 0xB0, 0xC8, 0xD2, 0x25, 0xF0]

    static func file(tracks custom: [[UInt8]]? = nil, tempo: UInt8 = 16, ssg: [UInt8]? = nil)
        -> Data
    {
        let tracks = custom ?? [track0, [0xF0], [0xF0], track3, [0xF0], [0xF0]]
        var bytes: [UInt8] = []
        func u16(_ value: Int) { bytes += [UInt8(value & 0xFF), UInt8(value >> 8)] }
        u16(6)
        u16(38)
        u16(46)
        bytes += fmVoice + (ssg ?? ssgVoice) + [tempo, 4, 2, 0, 0, 0, 0, 0]
        var offset = 20
        for track in tracks {
            u16(offset)
            offset += track.count
        }
        for track in tracks { bytes += track }
        return Data(bytes)
    }
}

@Suite struct Play5ConverterTests {
    private struct Event: Equatable {
        var tick: UInt32
        var kind: RawMIDIEvent.Kind
        var d1: UInt8
        var d2: UInt8

        init(_ tuple: (UInt32, RawMIDIEvent.Kind, UInt8, UInt8)) {
            tick = tuple.0
            kind = tuple.1
            d1 = tuple.2
            d2 = tuple.3
        }
    }

    private func events(_ file: ParsedMIDIFile, track: Int) -> [Event] {
        file.tracks[track].events.map { Event(($0.tick, $0.kind, $0.data1, $0.data2)) }
    }

    @Test func headerSniff() {
        #expect(Play5.isPlay5(Play5Fixture.file()))
        #expect(!Play5.isPlay5(Data("MThd\u{00}\u{00}\u{00}\u{06}".utf8)))
        #expect(!Play5.isPlay5(Data([0x06, 0, 0x00])))
    }

    @Test func irqGridAndTempo() {
        // tempo 16: 2 ticks per interrupt; events sit ahead of the
        // interrupt's end boundary, every tick distinct.
        var grid = Play5.IRQGrid(tempo: 16)
        #expect(grid.position(ofTick: 0) == 30)
        #expect(grid.position(ofTick: 1) == 31)
        #expect(grid.position(ofTick: 2) == 62)
        #expect(grid.position(ofTick: 89) == 1439)
        #expect(grid.boundary(ofIrq: 0) == 32)
        let located = grid.locate(tick: 89)
        #expect(located.irq == 44 && located.offset == 1 && located.count == 2)
        let spans = grid.irqSpans(through: 95)
        #expect(spans.count == 48)
        #expect(spans.first?.boundary == 32 && spans.first?.lastTick == 1)
        #expect(spans.last?.boundary == 1536 && spans.last?.lastTick == 95)
        var slower = Play5.IRQGrid(tempo: 0)  // 1 tick per interrupt
        #expect(slower.position(ofTick: 7) == 127)
        // 38.9513 Hz × (1 + tempo/16) × 60/96.
        #expect(abs(Play5.bpm(tempo: 16) - 48.689139) < 0.0001)
        #expect(abs(Play5.bpm(tempo: 55) - 108.029026) < 0.0001)
    }

    @Test func gateTicksFollowTheDriver() {
        // 96 − (15 − 14) × 7; 48 − 7 × 4; the floor only applies once negative.
        #expect(Play5.gateTicks(total: 96, gate: 14) == 89)
        #expect(Play5.gateTicks(total: 48, gate: 8) == 20)
        #expect(Play5.gateTicks(total: 16, gate: 7) == 0)
        #expect(Play5.gateTicks(total: 16, gate: 0) == 1)
        // Below 16 ticks the step is 0 (driver 0x460C): gate stays total.
        #expect(Play5.gateTicks(total: 12, gate: 8) == 12)
        #expect(Play5.gateTicks(total: 6, gate: 0) == 6)
        #expect(Play5.gateTicks(total: 4, gate: 15) == 4)
        #expect(Play5.gateTicks(total: 18, gate: 14) == 16)
    }

    @Test func convertsTracksInDriverOrder() throws {
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(), budget: &budget)
        #expect(file.format == .type1)
        #expect(file.timeDivision == .ppq(1536))
        #expect(file.tracks.count == 7)
        #expect(file.tracks[0].endTick == 288 * 16)
        #expect(file.tracks[4].endTick == 288 * 16)  // songs end together

        // Conductor: tempo, 4/4, then the voice blob.
        #expect(events(file, track: 0).map(\.d1) == [0x51, 0x58, 0x7F])
        guard case .inlineValue(let microseconds, _) = file.tracks[0].events[0].payload else {
            Issue.record("tempo meta should be inline")
            return
        }
        #expect(Int(microseconds) == 1_232_308)

        // FM track (MIDI channel 0): voice, C4 keyed at the first tick
        // and keyed off at its gate (tick 89); E4 keyed at tick 96 with no
        // key-off of its own; the rest that follows is a legato
        // continuation (level rewritten, then keyed off at its gate).
        // Zero delay emits no hold events.
        let fm = events(file, track: 1).filter { $0.kind != .meta && $0.kind != .channelPressure }
        let expectedFM: [Event] = [
            (30, .programChange, 0, 0),
            (30, .noteOn, 60, 68),
            (1439, .noteOff, 60, 0),
            (1566, .noteOn, 64, 68),
            (3102, .controlChange, 20, 68),
            (4511, .noteOff, 64, 0),
        ].map(Event.init)
        #expect(fm == expectedFM)
        // One envelope marker per interrupt; deactivation where a token
        // ends (ticks 95, 191, 287 → boundaries 48, 96, 144 × 32).
        let fmPasses = events(file, track: 1).filter { $0.kind == .channelPressure }
        #expect(fmPasses.count == 144)
        #expect(fmPasses.allSatisfy { $0.tick % 32 == 0 })
        let fmDeactivated = fmPasses.filter { $0.d1 & 0x20 != 0 }.map(\.tick)
        #expect(fmDeactivated == ([48 * 32, 96 * 32, 144 * 32] as [UInt32]))
        #expect(fmPasses.allSatisfy { $0.d1 & 0x40 != 0 })

        // SSG track (MIDI channel 3): F3 with the quarter-tone flag,
        // envelopes held for the delay (2 × 4 = 8 ticks; released at
        // tick 7), keyed off at tick 20.
        let ssg = events(file, track: 4).filter { $0.kind != .meta && $0.kind != .channelPressure }
        let expectedSSG: [Event] = [
            (30, .programChange, 0, 0),
            (30, .controlChange, 16, 1),
            (30, .noteOn, 53, 28),
            (30, .controlChange, 16, 0),
            (30, .controlChange, 19, 0),
            (127, .controlChange, 19, 1),
            (350, .noteOff, 53, 0),
        ].map(Event.init)
        #expect(ssg == expectedSSG)
        // Attack (rate 8 to level 3) steps ticks 1-5; release (rate 2
        // from 3) steps ticks 21-47 (level hits 0 at 43, idles on the
        // borrow at 51, past the track end); the envelope pass
        // deactivates at the track end (tick 47 → boundary 768).
        let ssgSteps = events(file, track: 4).filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 == 0
        }
        let expectedSteps: [Event] = [(95, .channelPressure, 5, 0), (767, .channelPressure, 27, 0)]
            .map(Event.init)
        #expect(ssgSteps == expectedSteps)
        let ssgPasses = events(file, track: 4).filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 != 0
        }
        #expect(ssgPasses.count == 24)
        #expect(ssgPasses.filter { $0.d1 & 0x20 != 0 }.map(\.tick) == [768])
        for track in [2, 3, 5, 6] {
            #expect(events(file, track: track).filter { $0.kind != .meta }.isEmpty)
        }
    }

    @Test func ssgKeyOffLossHasNoNoteOff() throws {
        // c=15 (gate = total) and G=0 lose the SSG key-off; FM falls back
        // to the last tick in both cases.
        let tracks = [
            [0x86, 0xA8, 0xB0, 0xCF, 0x30, 0xF0] as [UInt8],
            [0x8E, 0xA8, 0xB0, 0xC7, 0x30, 0xF0],
            [0xF0],
            [0x86, 0xA8, 0xB0, 0xCF, 0x30, 0xF0],
            [0x8E, 0xA8, 0xB0, 0xC7, 0x30, 0xF0],
            [0xF0],
        ]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        let fmLost = events(file, track: 1).filter { $0.kind == .noteOff }
        #expect(fmLost.map(\.tick) == [1535])  // tick 95
        let fmZero = events(file, track: 2).filter { $0.kind == .noteOff }
        #expect(fmZero.map(\.tick) == [255])  // tick 15
        #expect(events(file, track: 4).filter { $0.kind == .noteOff }.isEmpty)
        #expect(events(file, track: 5).filter { $0.kind == .noteOff }.isEmpty)
    }
    @Test func restGateReleasesLostSustain() throws {
        // A c=15 note never keys off; the rest after it (fresh gate 8)
        // releases the sustain at tick 68; the tail runs to the rest end.
        let tracks =
            [[0xF0], [0xF0], [0xF0]] as [[UInt8]]
            + [[0x89, 0xA3, 0xB0, 0xCF, 0x25, 0xC8, 0x0E, 0xF0]] + [[0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        let offs = events(file, track: 4).filter { $0.kind == .noteOff }
        #expect(offs.map(\.tick) == [1118])  // tick 68
        let steps = events(file, track: 4).filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 == 0
        }
        let expectedSteps: [Event] = [
            (95, .channelPressure, 5, 0), (1535, .channelPressure, 27, 0),
        ]
        .map(Event.init)
        #expect(steps == expectedSteps)
    }

    @Test func ssgRestAfterKeyOffRetouchesAndKeepsLockstep() throws {
        // A note keyed off at tick 20 leaves its release tail running at
        // the token end (level 0, state release, acc 8). The rest at tick
        // 48 must retouch so the backend folds in the same first step and
        // the release markers finish at tick 51.
        let tracks =
            [[0xF0], [0xF0], [0xF0]] as [[UInt8]]
            + [[0x89, 0xA3, 0xB0, 0xC8, 0x30, 0x86, 0x0E, 0xF0]] + [[0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        let ssg = events(file, track: 4)
        #expect(ssg.filter { $0.kind == .noteOff }.map(\.tick) == [350])
        #expect(
            ssg.filter { $0.kind == .controlChange && $0.d1 == 20 }
                == [(798, .controlChange, 20, 28)].map(Event.init))
        let steps = ssg.filter { $0.kind == .channelPressure && $0.d1 & 0x40 == 0 }
        #expect(
            steps
                == [
                    (95, .channelPressure, 5, 0), (767, .channelPressure, 27, 0),
                    (831, .channelPressure, 3, 0),
                ].map(Event.init))
        // The rest starts after the token-end deactivate at tick 47 (768)
        // and its retouch lands at 798, before the next pass boundary.
        let deactivates = ssg.filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 != 0 && $0.d1 & 0x20 != 0
        }.map(\.tick)
        #expect(deactivates == [768, 2304])
    }

    @Test func legatoQuarterToneKeepsPitchCodeFive() throws {
        // E0 slurs D4 into the next token; that token is code 5 legato, so
        // it must carry CC16 around the slurred note-on like a fresh attack.
        let tracks =
            [[0x86, 0xA8, 0xB0, 0xCE, 0x30, 0xE0, 0x32, 0x35, 0xF0]] as [[UInt8]]
            + [[0xF0], [0xF0], [0xF0], [0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        let legato = events(file, track: 1).filter { $0.tick == 3102 }
        #expect(
            legato
                == [
                    (3102, .controlChange, 17, 1),
                    (3102, .controlChange, 16, 1),
                    (3102, .noteOn, 65, 68),
                    (3102, .controlChange, 16, 0),
                    (3102, .controlChange, 17, 0),
                    (3102, .noteOff, 62, 0),
                ].map(Event.init))
    }

    @Test func midiNoteMatchesChipBlockOctave() {
        #expect(Play5.midiNote(0x30) == 60)  // .M octave 3 → chip block 4, C4
        #expect(Play5.midiNote(0x25) == 53)  // quarter-tone F at octave 2
        #expect(Play5.midiNote(0x70) == 108)  // octave 7 → chip block 8 (wraps)
        // Legal pitch codes 0...13 keep their exact mapping after F3 fix.
        let expectedSemitones: [UInt8] = [0, 1, 2, 3, 4, 5, 5, 6, 7, 8, 9, 10, 11, 11]
        for code in 0...13 {
            #expect(Play5.midiNote(UInt8(0x30 + code)) == 60 + expectedSemitones[code])
        }
        #expect(Play5.semitone == expectedSemitones)
    }

    @Test func pitchCode15RejectedCleanly() throws {
        // Batch-4 F3 regression: pitch codes with no entry in the driver's
        // 14-entry pitch tables (low nibble 15, and low nibble 14 except the
        // whole-byte rest 0x0E) must throw a descriptive invalidMIDIFormat
        // instead of trapping in midiNote.
        let empty = [[UInt8]](repeating: [0xF0], count: 5)
        let cases: [[UInt8]] = [
            [0x84, 0x1F, 0xF0],  // code 15
            [0x84, 0x1E, 0xF0],  // low nibble 14 with octave bit: not a rest
            [0x84, 0xE0, 0x1E, 0xF0],  // 0x1E with preceding slur marker
            [0x84, 0x7E, 0xF0],  // low nibble 14 at top octave
            [0x84, 0x7F, 0xF0],  // code 15 at top octave
        ]
        for track in cases {
            let built = Play5Fixture.file(tracks: [track] + empty)
            var budget = MemoryBudget(limit: 1 << 20)
            #expect(throws: EngineError.invalidMIDIFormat("PLAY5 pitch code out of range")) {
                _ = try SongIntake.parse(Data(built), budget: &budget)
            }
        }
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fuzz-play5-note-code-15.mid")
        let data = try Data(contentsOf: fixture)
        var budget = MemoryBudget(limit: 1 << 20)
        #expect(throws: EngineError.invalidMIDIFormat("PLAY5 pitch code out of range")) {
            _ = try SongIntake.parse(data, budget: &budget)
        }
    }

    @Test func delayHoldsLegatoAndRests() throws {
        // The delay counter reloads on every token (driver 0x464B).
        let tracks =
            [[0x86, 0xA8, 0xB0, 0xCE, 0xD2, 0x30, 0xE0, 0x34, 0xD1, 0x0E, 0xF0]]
            as [[UInt8]] + [[0xF0], [0xF0], [0xF0], [0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        let holds = events(file, track: 1).filter { $0.kind == .controlChange && $0.d1 == 19 }
        #expect(
            holds
                == [
                    (30, .controlChange, 19, 0), (223, .controlChange, 19, 1),
                    (1566, .controlChange, 19, 0), (1759, .controlChange, 19, 1),
                    (3102, .controlChange, 19, 0), (3198, .controlChange, 19, 1),
                ].map(Event.init))
    }

    @Test func missingGateDefaultsTo14() throws {
        // No cX anywhere: G = 96 − 7, not a 1-tick blip.
        let tracks =
            [[0x86, 0xA8, 0xB0, 0x30, 0xF0]] as [[UInt8]]
            + [[0xF0], [0xF0], [0xF0], [0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        #expect(events(file, track: 1).filter { $0.kind == .noteOff }.map(\.tick) == [1439])
    }

    @Test func loopTailRingsWithoutNoteOff() throws {
        // A slurred looping tail has no key-off of its own and gets none
        // appended: only C3's key-off exists.
        let tracks =
            [[0x86, 0xA8, 0xB0, 0xCE, 0x30, 0xE0, 0x34, 0xF1]] as [[UInt8]]
            + [[0xF0], [0xF0], [0xF0], [0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(tracks: tracks), budget: &budget)
        #expect(events(file, track: 1).filter { $0.kind == .noteOff }.map(\.tick) == [1439])
    }

    @Test func entry09StyleReleaseFreezesAtTrackEnd() throws {
        // Tempo 35, attack 197 to level 9 (done in the folded tick, so no
        // attack markers), gate 12 → release at tick 75; the tail runs
        // 20 ticks to the track end and freezes there (no markers past it).
        let tracks =
            [[0xF0], [0xF0], [0xF0]] as [[UInt8]]
            + [[0x86, 0xA9, 0xB0, 0xCC, 0xD0, 0x18, 0xF0]] + [[0xF0], [0xF0]]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(
            Play5Fixture.file(
                tracks: tracks, tempo: 35, ssg: [0xC5, 3, 0x0A, 8, 1, 1, 0, 0]),
            budget: &budget)
        #expect(events(file, track: 4).filter { $0.kind == .noteOff }.map(\.tick) == [1223])
        let steps = events(file, track: 4).filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 == 0
        }
        #expect(steps == [(1578, .channelPressure, 20, 0)].map(Event.init))
        let passes = events(file, track: 4).filter {
            $0.kind == .channelPressure && $0.d1 & 0x40 != 0
        }
        #expect(passes.count == 31)
        #expect(passes.filter { $0.d1 & 0x20 != 0 }.map(\.tick) == [1581])
    }

    @Test func voiceBlobRidesTheArena() throws {
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(Play5Fixture.file(), budget: &budget)
        guard let magic = file.arena.firstRange(of: Play5.blobMagic) else {
            Issue.record("voice blob missing")
            return
        }
        let blob = Array(file.arena.suffix(from: magic))
        #expect(Array(blob[0..<6]) == Play5.blobMagic)
        #expect(blob[6] == 16)
        #expect(blob[7] == 1 && blob[8] == 1)
        #expect(Array(blob[9..<41]) == Play5Fixture.fmVoice)
        #expect(Array(blob[41..<49]) == Play5Fixture.ssgVoice)
    }

    @Test func intakeRoutesAndRefusesMalformed() throws {
        var budget = MemoryBudget(limit: 1 << 20)
        let play5 = try SongIntake.parse(Play5Fixture.file(), budget: &budget)
        #expect(play5.container == .play5)
        #expect(play5.riffInfo.isEmpty && play5.embeddedDLS == nil)
        let smf = try SongIntake.parse(
            Data([
                0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 0x01, 0xE0,
                0x4D, 0x54, 0x72, 0x6B, 0, 0, 0, 4, 0, 0xFF, 0x2F, 0,
            ]),
            budget: &budget)
        #expect(smf.container == .smf)
    }

    @Test func malformedSequencesAreContainerErrors() {
        let empty = [[UInt8]](repeating: [0xF0], count: 5)
        // No terminator: the track never ends for the driver either.
        let unterminated = Play5Fixture.file(
            tracks: [Array(Play5Fixture.track0.dropLast())] + empty)
        // A note before any duration code would wrap the driver's counter.
        let noteFirst = Play5Fixture.file(
            tracks: [[0x30] + Array(Play5Fixture.track0.dropFirst(4))] + empty)
        // 0x95 reads past the driver's length table.
        let badLength = Play5Fixture.file(tracks: [[0x95, 0x30, 0xF0]] + empty)
        for data in [unterminated, noteFirst, badLength] {
            var budget = MemoryBudget(limit: 1 << 20)
            #expect(throws: EngineError.self) {
                _ = try SongIntake.parse(data, budget: &budget)
            }
        }
    }
}
