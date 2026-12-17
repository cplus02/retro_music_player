// SPDX-License-Identifier: GPL-3.0-or-later
// S04: verifies SMFBuilder emits what it claims (byte level). Parser
// behavior tests arrive with E02+ and consume this builder.

import Foundation
import MidiEngineCore
import Testing

private func contains(_ data: Data, _ seq: [UInt8]) -> Bool {
    data.range(of: Data(seq)) != nil
}

private func be32At(_ data: Data, _ offset: Int) -> UInt32 {
    UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16
        | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
}

private func simpleTrack(withEOT: Bool = true) -> SMFBuilder.Track {
    var t = SMFBuilder.Track()
    t.tempo(usPerQuarter: 500_000)
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.noteOff(delta: 480, channel: 0, key: 60)
    if withEOT {
        t.endOfTrack()
    }
    return t
}

@Test func buildsType0() {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [simpleTrack().build()]
    )
    #expect(data.prefix(4) == Data("MThd".utf8))
    #expect(data[8] == 0 && data[9] == 0)  // format 0
    #expect(data[10] == 0 && data[11] == 1)  // 1 track
    #expect(contains(data, Array("MTrk".utf8)))
    #expect(data.suffix(3) == Data([0xFF, 0x2F, 0x00]))
}

@Test func buildsType1And2() {
    let t = simpleTrack().build()
    for format: UInt16 in [1, 2] {
        let data = SMFBuilder.file(
            format: format, division: SMFBuilder.ppq(480), tracks: [t, t]
        )
        #expect(data[8] == 0 && data[9] == UInt8(format))
        #expect(data[10] == 0 && data[11] == 2)
    }
}

@Test func buildsTruncatedTrack() {
    let t = simpleTrack()
    let overlong = t.build(declaredLength: UInt32(t.bytes.count) + 100)
    #expect(be32At(Data(overlong), 4) == UInt32(t.bytes.count) + 100)
}

@Test func buildsTailGarbageAndPrefixNoise() {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [simpleTrack().build()],
        prefixNoise: [0x00, 0xFF], tailGarbage: [0x0D, 0x0A, 0x00]
    )
    #expect(data.prefix(2) == Data([0x00, 0xFF]))
    #expect(data.suffix(3) == Data([0x0D, 0x0A, 0x00]))
}

@Test func buildsMissingEOT() {
    let data = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480),
        tracks: [simpleTrack(withEOT: false).build()]
    )
    #expect(data.suffix(3) != Data([0xFF, 0x2F, 0x00]))
}

@Test func buildsBadVLQ() {
    let bad = SMFBuilder.badVLQ()
    #expect(bad.count == 8)
    #expect(bad.prefix(4).allSatisfy { $0 & 0x80 != 0 })
}

@Test func buildsSMPTEAndPorts() {
    #expect(SMFBuilder.smpte(fps: -29, ticksPerFrame: 80) == 0xE350)
    var t = SMFBuilder.Track()
    t.port(3)
    t.channelPrefix(5)
    t.smpteOffset(hour: 1, minute: 0, second: 0, frame: 0, subFrame: 0)
    t.endOfTrack()
    let data = Data(t.build())
    #expect(contains(data, [0xFF, 0x21, 0x01, 0x03]))
    #expect(contains(data, [0xFF, 0x20, 0x01, 0x05]))
    #expect(contains(data, [0xFF, 0x54, 0x05, 0x01]))
}

@Test func buildsSplitSysEx() {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: [0x43, 0x10, 0x4C])
    t.sysExContinue(delta: 120, bytes: [0x00, 0x00, 0x7E, 0x00, 0xF7])
    t.endOfTrack()
    let data = Data(t.build())
    #expect(contains(data, [0xF0, 0x03, 0x43, 0x10, 0x4C]))
    #expect(contains(data, [0xF7, 0x05, 0x00, 0x00, 0x7E, 0x00, 0xF7]))
}

@Test func buildsRMI() {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [simpleTrack().build()]
    )
    let rmi = SMFBuilder.rmi(
        smf: smf, info: [("INAM", Array("Test Song".utf8))],
        dlsContent: [0x01, 0x02, 0x03, 0x04]
    )
    #expect(rmi.prefix(4) == Data("RIFF".utf8))
    #expect(contains(rmi, Array("RMID".utf8)))
    #expect(contains(rmi, Array("data".utf8)))
    #expect(contains(rmi, Array("INAM".utf8) + [0x09, 0x00, 0x00, 0x00]))  // RIFF LE
    #expect(contains(rmi, Array("DLS ".utf8)))
}

@Test func buildsKaraokeLyricBytes() {
    let header = Array("@KMIDI KARAOKE FILE".utf8)
    var kar = SMFBuilder.Track()
    kar.text(type: 0x01, bytes: header)
    kar.text(type: 0x01, bytes: Array("/Hel-".utf8))
    kar.text(type: 0x05, bytes: Array("Hello".utf8))
    kar.endOfTrack()
    let data = Data(kar.build())
    #expect(contains(data, [0xFF, 0x01] + SMFBuilder.vlq(UInt32(header.count)) + header))
    #expect(contains(data, [0xFF, 0x05, 0x05] + Array("Hello".utf8)))
}

// MARK: - stable surface pins (S04 types)

@Test func stableTypeSurface() {
    #expect(DiagnosticCode.allCases.count == 38)  // E07 adds .gsMapSelectNoted; E09 adds 3 cap codes; E23 adds .mt32SetupDeferred; R2 adds .soundFontMissing; R3 adds .audioSessionInterrupted; U04 adds .controlError; E27 adds .mt32ROMFallback; in-house OPL3 adds .oplEngineFailed; PLAY5 adds .play5Sequence; preset-service restore adds .presetServiceFailed; MT-32 .syx patch bank adds .mt32SyxPatchBank; XP-2a adds .xgVariationNotImplemented; S-MU2000 adds .mu2000ROMFallback
    #expect(MIDIStandard.allCases.count == 5)
    let d = Diagnostic(severity: .warning, code: .missingEndOfTrack, message: "x")
    #expect(d.location == nil)
    #expect(d == Diagnostic(severity: .warning, code: .missingEndOfTrack, message: "x"))
    let p = SongPosition(segment: 1, tick: 480, songSeconds: 0.5)
    #expect(p.segment == 1 && p.tick == 480 && p.songSeconds == 0.5)
}
