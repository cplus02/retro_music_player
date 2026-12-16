// SPDX-License-Identifier: GPL-3.0-or-later
// Dragon Knight 4 (Witch MUSIC.BIN v0.38) `.M` decoder and corpus validation tests.

import Foundation
import Testing

@testable import MidiEngineCore

private enum DK4Fixture {
    /// Minimal 25-byte FM voice (ALG 4, carriers op2 & op4).
    static let fmVoice: [UInt8] = [
        1, 1, 1, 1,
        16, 16, 8, 8,
        0x9F, 0x9F, 0x9F, 0x9F,
        4, 4, 6, 6,
        0, 0, 0, 0,
        0x14, 0x14, 0x15, 0x15,
        0x34,
    ]

    /// Build a valid DK4 `.M` buffer from up to 11 track byte arrays (each must end with 0x00).
    static func file(
        tempo: UInt8 = 212,
        tracks custom: [[UInt8]],
        loopRelativeOffsets: [Int?] = [],
        voices: [[UInt8]] = [fmVoice]
    ) -> Data {
        var paddedTracks = custom
        while paddedTracks.count < 11 { paddedTracks.append([0x00]) }

        var bytes = [UInt8](repeating: 0, count: 47)
        bytes[0] = tempo
        var cursor = 47
        for i in 0..<11 {
            let intro = cursor
            let relLoop = i < loopRelativeOffsets.count ? loopRelativeOffsets[i] : nil
            let loop = relLoop.map { intro + $0 } ?? 0
            bytes[1 + i * 4] = UInt8(intro & 0xFF)
            bytes[2 + i * 4] = UInt8(intro >> 8)
            bytes[3 + i * 4] = UInt8(loop & 0xFF)
            bytes[4 + i * 4] = UInt8(loop >> 8)
            cursor += paddedTracks[i].count
        }
        bytes[45] = UInt8(cursor & 0xFF)
        bytes[46] = UInt8(cursor >> 8)
        for trk in paddedTracks { bytes += trk }
        bytes.append(UInt8(voices.count))
        for v in voices { bytes += v }
        bytes += [0, 0, 0, 0, 0]
        return Data(bytes)
    }
}

@Suite struct DK4ConverterTests {
    @Test func witchRegisterUnitsAndTickModulation() throws {
        let data = DK4Fixture.file(tracks: [
            [0xF1, 16, 0xFB, 255, 0xF4, 0, 1, 1, 5, 0, 4, 6, 0x34, 0],
            [0], [0],
            [0xFA, 0, 128, 32, 191, 0, 64, 0xF1, 13, 0xF3, 2, 6, 0x30, 0],
        ])
        let song = try #require(DK4.parse(Array(data)))
        #expect(song.fmVoices == DK4Fixture.fmVoice)
        var budget = MemoryBudget(limit: 1 << 20)
        let (file, _) = try DK4.convert(data, budget: &budget)
        let fm = file.tracks[1].events.filter { $0.kind == .controlChange }
        #expect(fm.filter { $0.data1 == DK4.CC.level }.map(\.data2) == [14, 15])
        let pitch = fm.filter { $0.data1 == DK4.CC.detuneLo }
        #expect(pitch.map(\.tick) == [2, 3, 4, 5])
        #expect(pitch.map(\.data2) == [5, 10, 5, 0])
        let ssg = file.tracks[4].events.filter { $0.kind == .controlChange && $0.data1 == DK4.CC.level }
        #expect(ssg.map(\.data2) == [15, 0, 8, 15, 13, 7, 3])
    }

    @Test func detectsDK4AndDistinguishesFromPlay5AndSMF() {
        let dk4 = DK4Fixture.file(tracks: [[0x30, 0x50, 0x00]])
        #expect(DK4.isDK4(dk4))
        #expect(!Play5.isPlay5(dk4))

        // Standard MIDI header is not DK4.
        let smf = Data("MThd\u{00}\u{00}\u{00}\u{06}\u{00}\u{01}\u{00}\u{01}\u{00}\u{30}".utf8)
        #expect(!DK4.isDK4(smf))

        // Corrupt trailing byte of track 0 (must be 0x00).
        var bad = Array(dk4)
        bad[49] = 0x01
        #expect(!DK4.isDK4(Data(bad)))

        // Wrong file length fails the bank length check.
        #expect(!DK4.isDK4(dk4 + Data([0x00])))
    }

    @Test func intakeRoutesDK4BeforePlay5() throws {
        let dk4 = DK4Fixture.file(tracks: [[0xF0, 0x00, 0xF1, 0x10, 0x30, 0x50, 0x00]])
        var budget = MemoryBudget(limit: 1 << 20)
        let intake = try SongIntake.parse(dk4, budget: &budget)
        #expect(intake.container == .dk4)
        #expect(intake.file.timeDivision == .ppq(48))
        #expect(intake.file.tracks.count == 7)
        #expect(intake.file.arena.firstRange(of: DK4.blobMagic) != nil)
    }

    @Test func repeatBreakTieTempoF4AndUnknownEvents() throws {
        // Track 0 (FM):
        // - f4 00 + 5 definition bytes (must be skipped, not parsed as notes)
        // - f7 01, f8 03 (FM pan), f9, fc (others logged)
        // - repeat (2 passes) with break on final pass:
        //     body: 0x18 0x50 (24t C4), fe (break), 0x18 0x52 (24t D4), f6
        //     pass 1: 24 + 24 = 48 ticks; pass 2: 24 ticks + break = 72 ticks total
        // - mid-song tempo change: fa 26 e2 (Timer B = 226)
        // - tie: 0x18 0x54 fd 0x18 0x54 (same-pitch tie -> 48t single note)
        //        then 0x18 0x55 fd 0x18 0x57 (pitch-change legato -> CC.tie)
        // Total ticks = 72 + 48 + 48 = 168.
        let t0: [UInt8] = [
            0xF4, 0x00, 0x1E, 0x01, 0x05, 0x00, 0x07,  // f4 00 + 5 bytes
            0xF7, 0x01, 0xF8, 0x03, 0xF9, 0xFC,
            0xF0, 0x00, 0xF1, 0x10,
            // f5 len=10 -> points to f6 at offset +10 from f5:
            // f5(3) + 18 50(2) + fe len(3) + 18 52(2) = 10
            0xF5, 0x0A, 0x00,
            0x18, 0x50,
            0xFE, 0x05, 0x00,  // fe(3) + 18 52(2) = 5 -> lands on f6
            0x18, 0x52,
            0xF6, 0x01, 0x02, 0x0C, 0x00,  // b=2 passes
            0xFA, 0x26, 0xE2,  // mid-song tempo change at tick 72
            0x18, 0x54, 0xFD, 0x18, 0x54,  // same-pitch tie (E4)
            0x18, 0x55, 0xFD, 0x18, 0x57,  // legato tie (F4 -> G4)
            0x00,
        ]
        // Track 3 (SSG): fa 6-byte envelope + 1 note.
        let t3: [UInt8] = [
            0xFA, 0xFF, 0xFF, 0xFF, 0xC8, 0x03, 0x08,
            0xF1, 0x0C, 0x30, 0x50, 0x00,
        ]
        let data = DK4Fixture.file(
            tempo: 212,
            tracks: [t0, [0x00], [0x00], t3],
            loopRelativeOffsets: [17, nil, nil, nil])

        let parsed = try #require(DK4.parse(Array(data)))
        #expect(parsed.segments[0].expandedTicks == 168)
        #expect(parsed.segments[3].expandedTicks == 48)
        #expect(parsed.unknownOpcodeCounts == [0xF7: 1, 0xF9: 1, 0xFC: 1])

        var budget = MemoryBudget(limit: 1 << 20)
        let (file, diagnostics) = try DK4.convert(data, budget: &budget)
        #expect(diagnostics.count == 1)

        // Conductor has initial tempo (tick 0), mid-song tempo (tick 72), loopStart marker, and arena blob.
        let conductor = file.tracks[0].events
        let tempos = conductor.filter { $0.kind == .meta && $0.data1 == 0x51 }
        #expect(tempos.map(\.tick) == [0, 72])
        let loopMarkers = conductor.filter { $0.kind == .meta && $0.data1 == 0x06 }
        #expect(loopMarkers.count == 1 && loopMarkers[0].tick == 0)

        // Track 1 (FM1) note-on sequence: C4(0), D4(24), C4(48), E4(72, tied to 120), F4(120), G4(144, CC.tie)
        let fmNotes = file.tracks[1].events.filter { $0.kind == .noteOn }
        #expect(fmNotes.map { ($0.tick, $0.data1) }.map { "\($0.0):\($0.1)" } == [
            "0:60", "24:62", "48:60", "72:64", "120:65", "144:67",
        ])
        let tieCCs = file.tracks[1].events.filter {
            $0.kind == .controlChange && $0.data1 == DK4.CC.tie
        }
        #expect(tieCCs.map { ($0.tick, $0.data2) }.map { "\($0.0):\($0.1)" } == ["144:1", "144:0"])
    }

    @Test func simultaneousTimerWritesAndPan() throws {
        let data = DK4Fixture.file(tempo: 226, tracks: [
            [0xFA, 0x26, 216, 0xFA, 0x26, 226, 0xF8, 3, 12, 0x30, 0]
        ])
        var budget = MemoryBudget(limit: 1 << 20)
        let (file, diagnostics) = try DK4.convert(data, budget: &budget)
        #expect(diagnostics.isEmpty)
        let tempos = file.tracks[0].events.filter { $0.data1 == 0x51 }
        if case .inlineValue(let value, _) = try #require(tempos.last).payload {
            #expect(value == 415385)
        } else { Issue.record("Missing Timer B tempo") }
        #expect(file.tracks[1].events.contains {
            $0.kind == .controlChange && $0.data1 == DK4.CC.fmPan && $0.data2 == 3
        })
    }

    @Test func independentTrackPeriods() throws {
        let data = DK4Fixture.file(
            tracks: [[4, 0x30, 0], [6, 0x40, 0]], loopRelativeOffsets: [0, 0])
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try DK4.convert(data, budget: &budget).file
        #expect(file.tracks[0].endTick == 12)
        #expect(file.tracks[1].events.filter { $0.kind == .noteOn }.map(\.tick) == [0, 4, 8])
        #expect(file.tracks[2].events.filter { $0.kind == .noteOn }.map(\.tick) == [0, 6])
    }

    @Test func tiedPitchAndRestReleaseAdvance() throws {
        let data = DK4Fixture.file(tracks: [
            [0xF4, 0, 0, 1, 1, 0, 8, 2, 0x30, 0xFD, 2, 0x30, 0], [0], [0],
            [0xFA, 255, 0, 0, 255, 0, 64, 0xF1, 13, 2, 0x30, 0x86, 0],
        ])
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try DK4.convert(data, budget: &budget).file
        let pitch = file.tracks[1].events.filter {
            $0.kind == .controlChange && $0.data1 == DK4.CC.detuneLo
        }
        #expect(pitch.map(\.tick) == [1, 2, 3])
        let tail = file.tracks[4].events.filter {
            $0.tick >= 2 && $0.kind == .controlChange && $0.data1 == DK4.CC.level
        }
        #expect(tail.map(\.data2) == [11, 7, 3, 0])
        #expect(file.tracks[4].events.first { $0.kind == .noteOff }?.tick == 5)
    }

    @Test func fullCorpusAcceptanceWhenPresent() throws {
        let corpusDir = URL(
            fileURLWithPath:
                "/Users/hideman/midi-collection/Game/PC-98/Dragon Knight 4 (1994)/FM/original-m")
        let refDir = corpusDir.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: corpusDir.path) else {
            return  // Optional local corpus; skip cleanly on CI without the collection.
        }
        let mFiles = try FileManager.default.contentsOfDirectory(
            at: corpusDir, includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension.uppercased() == "M" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(mFiles.count == 57)

        var segmentCount = 0
        var matchedRefTracks = 0
        var totalNonEmptyTracks = 0
        var mismatchReport: [String] = []

        for url in mFiles {
            let data = try Data(contentsOf: url)
            #expect(DK4.isDK4(data), "DK4 detection failed on \(url.lastPathComponent)")
            let parsed = try #require(
                DK4.parse(Array(data)), "DK4.parse failed on \(url.lastPathComponent)")
            #expect(parsed.segments.count == 11)
            segmentCount += parsed.segments.count

            var budget = MemoryBudget(limit: 8 << 20)
            let intake = try SongIntake.parse(data, budget: &budget)
            #expect(intake.container == .dk4)

            #expect(parsed.unknownOpcodeCounts.isEmpty)
            if url.lastPathComponent == "M27.M" {
                #expect(intake.file.tracks[0].endTick == 101248)
            }
            if url.lastPathComponent == "FAN.M" {
                let ticks = parsed.segments.prefix(6).map(\.expandedTicks)
                #expect(ticks == [384, 384, 384, 384, 384, 384])
            } else if url.lastPathComponent == "ELF.M" {
                let ticks = parsed.segments.prefix(3).map(\.expandedTicks)
                #expect(ticks == [234, 249, 255])
            }

            // Compare expanded ticks against reference FM/*.mid tracks.
            let refURL = refDir.appendingPathComponent(
                url.deletingPathExtension().lastPathComponent + ".mid")
            if let refData = try? Data(contentsOf: refURL) {
                var refBudget = MemoryBudget(limit: 8 << 20)
                if let (refFile, _) = try? SMFParser().parse(refData, budget: &refBudget) {
                    let refNonEmpty = refFile.tracks.dropFirst().map { Int($0.endTick) }.filter {
                        $0 > 0
                    }
                    let dk4NonEmpty = parsed.segments.prefix(6).filter { $0.expandedTicks > 0 }
                    for (idx, seg) in dk4NonEmpty.enumerated() {
                        totalNonEmptyTracks += 1
                        let refTicks = idx < refNonEmpty.count ? refNonEmpty[idx] : -1
                        if seg.expandedTicks == refTicks {
                            matchedRefTracks += 1
                        } else {
                            mismatchReport.append(
                                "\(url.lastPathComponent) T\(seg.trackIndex): dk4=\(seg.expandedTicks) mid=\(refTicks)"
                            )
                        }
                    }
                }
            }
        }

        #expect(segmentCount == 627)
        #expect(totalNonEmptyTracks == 310)
        #expect(
            matchedRefTracks >= 249,
            "Matched \(matchedRefTracks)/\(totalNonEmptyTracks); sample diffs: \(mismatchReport.prefix(5))"
        )
    }
}
