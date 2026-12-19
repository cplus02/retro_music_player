// SPDX-License-Identifier: GPL-3.0-or-later
// E02: SMFParser acceptance (§4.1 items 1-6, §9.2 malformed cases).

import Foundation
import MidiEngineCore
import Testing

private func parse(
    _ data: Data, budget limit: Int = 1 << 20, lenient: Bool = true
) throws -> (ParsedMIDIFile, [Diagnostic]) {
    var budget = MemoryBudget(limit: limit)
    let result = try SMFParser(lenientRunningStatus: lenient).parse(data, budget: &budget)
    return (result.file, result.diagnostics)
}

private func hasCode(_ diags: [Diagnostic], _ code: DiagnosticCode) -> Bool {
    diags.contains(where: { $0.code == code })
}

private func expectThrow(
    _ message: String = "", matching: (EngineError) -> Bool, _ body: () throws -> Void
) {
    do {
        try body()
        Issue.record("expected throw: \(message)")
    } catch let e as EngineError {
        #expect(matching(e), "wrong error: \(e)")
    } catch {
        Issue.record("wrong error type: \(error)")
    }
}

private func songTrack() -> SMFBuilder.Track {
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.noteOff(delta: 480, channel: 0, key: 60)
    t.endOfTrack()
    return t
}

@Test func parsesLegalType0() throws {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [songTrack().build()]
    )
    let (file, diags) = try parse(data)
    #expect(file.format == .type0)
    #expect(file.timeDivision == .ppq(480))
    #expect(file.tracks.count == 1)
    #expect(file.tracks[0].events.count == 3)
    #expect(file.tracks[0].endTick == 480)
    #expect(diags.isEmpty)
    let tempo = file.tracks[0].events[0]
    #expect(tempo.kind == .meta && tempo.data1 == 0x51)
    #expect(tempo.payload == .inlineValue(value: 500_000, length: 3))
    let on = file.tracks[0].events[1]
    #expect(on.kind == .noteOn && on.channel == 0 && on.data1 == 60 && on.data2 == 100)
    #expect(on.tick == 0)
    #expect(file.tracks[0].events[2].kind == .noteOff)
    #expect(file.tracks[0].events[2].tick == 480)
}

@Test func parsesLegalType1And2() throws {
    let t = songTrack().build()
    for format: UInt16 in [1, 2] {
        let data = SMFBuilder.file(
            format: format, division: SMFBuilder.ppq(480), tracks: [t, t]
        )
        let (file, diags) = try parse(data)
        #expect(file.format == MIDIFileFormat(rawValue: format))
        #expect(file.tracks.count == 2)
        #expect(diags.isEmpty)
    }
}

@Test func truncatedTrackKeepsEvents() throws {
    let t = songTrack()
    let full = t.bytes
    let cut = Array(full.prefix(9))  // tempo + delta/status of noteOn, body cut
    var raw: [UInt8] =
        Array("MThd".utf8) + SMFBuilder.be32(6) + SMFBuilder.be16(0)
        + SMFBuilder.be16(1) + SMFBuilder.be16(480)
    raw += Array("MTrk".utf8) + SMFBuilder.be32(UInt32(full.count)) + cut
    let (file, diags) = try parse(Data(raw))
    #expect(file.tracks.count == 1)
    #expect(file.tracks[0].events.count == 1)  // tempo survived
    #expect(file.tracks[0].events[0].kind == .meta)
    #expect(hasCode(diags, .truncatedTrack))
    #expect(hasCode(diags, .missingEndOfTrack))
}

@Test func ignoresMTrkInsideText() throws {
    var t = SMFBuilder.Track()
    // Bait: literal MTrk + sane-looking length *inside* a text payload.
    t.text(type: 0x01, bytes: Array("abMTrk".utf8) + [0x00, 0x00, 0x00, 0x05] + Array("cd".utf8))
    t.noteOn(channel: 1, key: 64, velocity: 80)
    t.endOfTrack()
    let data = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    let (file, diags) = try parse(data)
    #expect(file.tracks.count == 1)
    #expect(file.tracks[0].events.count == 2)
    #expect(diags.isEmpty)
}

@Test func ignoresTailGarbage() throws {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [songTrack().build()],
        tailGarbage: [0x0D, 0x0A, 0x00]
    )
    let (file, diags) = try parse(data)
    #expect(file.tracks.count == 1)
    #expect(hasCode(diags, .trailingGarbage))
}

@Test func missingEndOfTrack() throws {
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.noteOff(delta: 480, channel: 0, key: 60)
    let data = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    let (file, diags) = try parse(data)
    #expect(file.tracks[0].endTick == 480)
    #expect(hasCode(diags, .missingEndOfTrack))
    #expect(!hasCode(diags, .truncatedTrack))
}

@Test func recoversBadVLQ() throws {
    // Precise case: one malformed 4-byte window acts as delta 0 for the
    // event that follows it directly.
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.raw(SMFBuilder.badVLQ(bytes: 4))
    t.raw([0x90, 60, 100])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(diags.filter({ $0.code == .malformedVLQ }).count == 1)
    let notes = file.tracks[0].events.filter({ $0.kind == .noteOn })
    #expect(notes.count == 1)
    #expect(notes[0].tick == 0)  // Garbage deltas never shift the timeline.
    #expect(!hasCode(diags, .missingEndOfTrack))  // EOT still found.
}

@Test func survivesLongBadVLQRun() throws {
    // Robustness case: 8 unset bytes must not hang, crash, or lose EOT.
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.raw(SMFBuilder.badVLQ(bytes: 8))
    t.raw(SMFBuilder.vlq(0) + [0x90, 60, 100])
    t.endOfTrack()
    let (_, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(diags.contains(where: { $0.code == .malformedVLQ }))
    #expect(!hasCode(diags, .missingEndOfTrack))
}

@Test func rejectsVoiceDataBytesWithHighBit() throws {
    // Data bytes must be < 0x80; a 0x81 "key" is misalignment, not music.
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.raw(SMFBuilder.vlq(0) + [0x90, 0x81, 0x40])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events.count == 1)  // Tempo only; garbage rejected.
    #expect(!hasCode(diags, .missingEndOfTrack))  // EOT still found.
}

@Test func lenientRunningStatusAfterMeta() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.text(type: 0x01, bytes: Array("hi".utf8))
    t.raw(SMFBuilder.vlq(10) + [62, 90])  // Bare key/vel, no status.
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    let notes = file.tracks[0].events.filter({ $0.kind == .noteOn })
    #expect(notes.count == 2)
    #expect(notes[1].channel == 0 && notes[1].data1 == 62 && notes[1].tick == 10)
    #expect(hasCode(diags, .runningStatusRecovered))
}

@Test func strictRunningStatusAfterMeta() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x01, bytes: Array("hi".utf8))
    t.raw(SMFBuilder.vlq(5) + [0x40])
    t.raw(SMFBuilder.vlq(0) + [0xFF, 0x2F, 0x00])
    let data = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    let (file, diags) = try parse(data, lenient: false)
    #expect(!hasCode(diags, .runningStatusRecovered))
    #expect(file.tracks[0].events.count == 1)  // Only the text survives.
    #expect(!hasCode(diags, .missingEndOfTrack))  // EOT still found.
}

@Test func normalRunningStatusIsSilent() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.raw(SMFBuilder.vlq(10) + [62, 90])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events.filter({ $0.kind == .noteOn }).count == 2)
    #expect(!hasCode(diags, .runningStatusRecovered))
}

@Test func splitSysExAcrossTicks() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: [0x43, 0x10])
    t.sysExContinue(delta: 120, bytes: [0x4C, 0x00, 0x7E, 0x00, 0xF7])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    let sysex = file.tracks[0].events.filter({ $0.kind == .sysEx })
    #expect(sysex.count == 1)
    #expect(sysex[0].tick == 120)  // Dispatched at the completion packet.
    let bytes = Array(file.arena[sysex[0].payloadSlice!])
    #expect(bytes == [0xF0, 0x43, 0x10, 0x4C, 0x00, 0x7E, 0x00, 0xF7])
    #expect(!hasCode(diags, .unterminatedSysEx))
}

@Test func standaloneEscape() throws {
    var t = SMFBuilder.Track()
    t.sysExContinue(delta: 5, bytes: [0x05, 0xF7])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    let esc = file.tracks[0].events.filter({ $0.kind == .escape })
    #expect(esc.count == 1)
    #expect(esc[0].tick == 5)
    let bytes = Array(file.arena[esc[0].payloadSlice!])
    #expect(bytes == [0x05, 0xF7])  // Verbatim: no F0 added.
    #expect(hasCode(diags, .unsupportedEscape))
}

@Test func unterminatedSysExAtEOT() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: [0x43])
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    let sysex = file.tracks[0].events.filter({ $0.kind == .sysEx })
    #expect(sysex.count == 1)
    #expect(Array(file.arena[sysex[0].payloadSlice!]) == [0xF0, 0x43, 0xF7])
    #expect(hasCode(diags, .unterminatedSysEx))
}

@Test func newF0TerminatesPending() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: [0x43])
    t.sysExStart(delta: 10, bytes: [0x41, 0xF7])  // Complete message, new F0.
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    let sysex = file.tracks[0].events.filter({ $0.kind == .sysEx })
    #expect(sysex.count == 2)
    #expect(Array(file.arena[sysex[0].payloadSlice!]) == [0xF0, 0x43, 0xF7])
    #expect(sysex[0].tick == 10)  // Terminated at the boundary.
    #expect(Array(file.arena[sysex[1].payloadSlice!]) == [0xF0, 0x41, 0xF7])
    #expect(hasCode(diags, .unterminatedSysEx))
}

@Test func smpteDivision() throws {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.smpte(fps: -29, ticksPerFrame: 80),
        tracks: [songTrack().build()]
    )
    let (file, _) = try parse(data)
    #expect(file.timeDivision == .smpte(fps: .fps29, ticksPerFrame: 80))
}

@Test func invalidDivisionsThrow() {
    for division in [
        SMFBuilder.smpte(fps: -20, ticksPerFrame: 80), SMFBuilder.ppq(0),
        SMFBuilder.smpte(fps: -25, ticksPerFrame: 0),
    ] {
        let data = SMFBuilder.file(
            format: 0, division: division, tracks: [songTrack().build()]
        )
        expectThrow(matching: {
            if case .invalidMIDIFormat = $0 { return true }
            return false
        }) {
            _ = try parse(data)
        }
    }
}

@Test func smpteOffsetIsMetadataOnly() throws {
    var t = SMFBuilder.Track()
    t.smpteOffset(hour: 1, minute: 0, second: 0, frame: 0, subFrame: 0)
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let (file, _) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.smpteOffset == SMPTEOffset(hour: 1, minute: 0, second: 0, frame: 0, subFrame: 0))
    #expect(file.tracks[0].events[0].tick == 0)  // No shift.
    #expect(!file.tracks[0].events.contains(where: { $0.kind == .meta && $0.data1 == 0x54 }))
}

@Test func portPrefixIsolation() throws {
    var t0 = SMFBuilder.Track()
    t0.port(1)
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(5)
    t1.noteOn(channel: 0, key: 60, velocity: 100)
    t1.endOfTrack()
    var t2 = SMFBuilder.Track()
    t2.noteOn(channel: 0, key: 60, velocity: 100)
    t2.endOfTrack()
    let (file, _) = try parse(
        SMFBuilder.file(
            format: 1, division: SMFBuilder.ppq(480), tracks: [t0.build(), t1.build(), t2.build()])
    )
    #expect(file.tracks[0].events[0].port == 1)
    #expect(file.tracks[1].events[0].port == 5)
    #expect(file.tracks[2].events[0].port == 0)
    for track in file.tracks {
        #expect(!track.events.contains(where: { $0.kind == .meta && $0.data1 == 0x21 }))
    }
    // Out-of-range port ignored (stays previous).
    var t3 = SMFBuilder.Track()
    t3.port(2)
    t3.port(200)
    t3.noteOn(channel: 0, key: 60, velocity: 100)
    t3.endOfTrack()
    let (file2, _) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t3.build()])
    )
    #expect(file2.tracks[0].events[0].port == 2)
}

@Test func channelPrefixTagsMeta() throws {
    var t = SMFBuilder.Track()
    t.channelPrefix(5)
    t.text(type: 0x01, bytes: Array("hi".utf8))
    t.noteOn(channel: 2, key: 60, velocity: 100)
    t.endOfTrack()
    let (file, _) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events[0].channel == 5)
    #expect(file.tracks[0].events[1].channel == 2)
}

@Test func limitExceededOnTrackCount() {
    let one = songTrack().build()
    // 3000 declared tracks (over the 2048 default).
    var raw: [UInt8] =
        Array("MThd".utf8) + SMFBuilder.be32(6) + SMFBuilder.be16(1)
        + SMFBuilder.be16(3000) + SMFBuilder.be16(480)
    raw += one
    expectThrow(
        "track count",
        matching: {
            if case .limitExceeded = $0 { return true }
            return false
        }
    ) {
        _ = try parse(Data(raw))
    }
}

@Test func limitExceededOnBudget() {
    var t = SMFBuilder.Track()
    for k in 0..<200 {
        t.noteOn(channel: UInt8(k % 16), key: 60, velocity: 100)
        t.noteOff(delta: 10, channel: UInt8(k % 16), key: 60)
    }
    t.endOfTrack()
    let data = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    expectThrow(
        "budget",
        matching: {
            if case .limitExceeded = $0 { return true }
            return false
        }
    ) {
        _ = try parse(data, budget: 256)
    }
}

@Test func resyncIntoNextMTrk() throws {
    var t1 = SMFBuilder.Track()
    t1.tempo(usPerQuarter: 500_000)
    t1.raw([0x05, 0x06, 0x07])  // Garbage (bounded skips), then real MTrk.
    var t2 = SMFBuilder.Track()
    t2.noteOn(channel: 3, key: 64, velocity: 90)
    t2.endOfTrack()
    let t2chunk = t2.build()
    // Track 1's declared length overruns into track 2's real chunk.
    let t1body = t1.bytes + t2chunk
    var raw: [UInt8] =
        Array("MThd".utf8) + SMFBuilder.be32(6) + SMFBuilder.be16(1)
        + SMFBuilder.be16(2) + SMFBuilder.be16(480)
    raw += Array("MTrk".utf8) + SMFBuilder.be32(UInt32(t1body.count)) + t1body
    let (file, diags) = try parse(Data(raw))
    #expect(file.tracks.count == 2)
    #expect(file.tracks[0].events.count == 1)  // Tempo only.
    #expect(file.tracks[1].events.count == 1)
    let note = file.tracks[1].events[0]
    #expect(note.kind == .noteOn && note.channel == 3 && note.data1 == 64)
    #expect(hasCode(diags, .truncatedTrack))
}

@Test func zeroVelocityBecomesNoteOff() throws {
    var t = SMFBuilder.Track()
    t.zeroVelNoteOn(channel: 0, key: 40)
    t.endOfTrack()
    let (file, _) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events[0].kind == .noteOff)
    #expect(file.tracks[0].events[0].data2 == 0)
}

@Test func ignoresEventsAfterEOT() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    t.noteOn(channel: 0, key: 64, velocity: 100)  // After EOT: ignored.
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events.count == 1)
    #expect(!hasCode(diags, .missingEndOfTrack))
}

@Test func skipsRealtimeBytes() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.raw(SMFBuilder.vlq(0) + [0xF8])
    t.noteOn(channel: 0, key: 62, velocity: 100)
    t.endOfTrack()
    let (file, diags) = try parse(
        SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    )
    #expect(file.tracks[0].events.filter({ $0.kind == .noteOn }).count == 2)
    #expect(diags.isEmpty)
}

@Test func rejectsBadHeader() {
    let good = songTrack().build()
    let short = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [good], headerLength: 4
    )
    expectThrow(
        "short header",
        matching: {
            if case .invalidMIDIFormat = $0 { return true }
            return false
        }
    ) {
        _ = try parse(short)
    }
    let badFormat = SMFBuilder.file(
        format: 5, division: SMFBuilder.ppq(480), tracks: [good]
    )
    expectThrow(
        "bad format",
        matching: {
            if case .invalidMIDIFormat = $0 { return true }
            return false
        }
    ) {
        _ = try parse(badFormat)
    }
}
