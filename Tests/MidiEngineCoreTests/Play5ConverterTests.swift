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

    static func file(tracks custom: [[UInt8]]? = nil) -> Data {
        let tracks = custom ?? [track0, [0xF0], [0xF0], track3, [0xF0], [0xF0]]
        var bytes: [UInt8] = []
        func u16(_ value: Int) { bytes += [UInt8(value & 0xFF), UInt8(value >> 8)] }
        u16(6)
        u16(38)
        u16(46)
        bytes += fmVoice + ssgVoice + [16, 4, 2, 0, 0, 0, 0, 0]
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
        // tempo 16: 2 ticks per interrupt, 32 sub-ticks apart; the first
        // interrupt lands one period after the start.
        var grid = Play5.IRQGrid(tempo: 16)
        #expect(grid.position(ofTick: 0) == 32)
        #expect(grid.position(ofTick: 1) == 32)
        #expect(grid.position(ofTick: 2) == 64)
        #expect(grid.position(ofTick: 89) == 45 * 32)
        var slower = Play5.IRQGrid(tempo: 0)  // 1 tick per interrupt
        #expect(slower.position(ofTick: 7) == 8 * 16)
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

        // FM track (MIDI channel 0): voice, C3 keyed at the first interrupt
        // and keyed off at its gate (tick 89 → interrupt 44); E3 keyed at
        // tick 96 with no key-off of its own; the rest that follows is a
        // legato continuation (level rewritten, then keyed off at its gate).
        let fm = events(file, track: 1).filter { $0.kind != .meta }
        let expectedFM: [Event] = [
            (32, .programChange, 0, 0),
            (32, .controlChange, 19, 1),
            (32, .noteOn, 48, 68),
            (45 * 32, .noteOff, 48, 0),
            (49 * 32, .controlChange, 19, 1),
            (49 * 32, .noteOn, 52, 68),
            (97 * 32, .controlChange, 20, 68),
            (141 * 32, .noteOff, 52, 0),
        ].map(Event.init)
        #expect(fm == expectedFM)

        // SSG track (MIDI channel 3): F3 with the quarter-tone flag,
        // envelopes held for the delay (2 × 4 = 8 ticks; released at tick 7),
        // keyed off at tick 20.
        let ssg = events(file, track: 4).filter { $0.kind != .meta }
        let expectedSSG: [Event] = [
            (32, .programChange, 0, 0),
            (32, .controlChange, 19, 0),
            (32, .controlChange, 16, 1),
            (32, .noteOn, 41, 28),
            (32, .controlChange, 16, 0),
            (4 * 32, .controlChange, 19, 1),
            (11 * 32, .noteOff, 41, 0),
        ].map(Event.init)
        #expect(ssg == expectedSSG)
        for track in [2, 3, 5, 6] {
            #expect(events(file, track: track).filter { $0.kind != .meta }.isEmpty)
        }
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
