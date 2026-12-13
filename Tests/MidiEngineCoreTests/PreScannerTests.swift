// SPDX-License-Identifier: GPL-3.0-or-later
// E05: prescan standard detection tests (resets, scoring, inheritance).

import Foundation
import MidiEngineCore
import Testing

private func gsReset() -> [UInt8] {
    [0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7]
}

private func sc88Mode() -> [UInt8] {
    [0x41, 0x10, 0x42, 0x12, 0x00, 0x00, 0x7F, 0x01, 0x02, 0x03, 0xF7]
}

private func xgReset() -> [UInt8] {
    [0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
}

private func gmReset() -> [UInt8] {
    [0x7E, 0x7F, 0x09, 0x01, 0xF7]
}

private func gm2Reset() -> [UInt8] {
    [0x7E, 0x7F, 0x09, 0x03, 0xF7]
}

private func mt32Msg() -> [UInt8] {
    [0x41, 0x10, 0x16, 0x12, 0x00, 0x00, 0x00, 0x01, 0x77, 0xF7]
}

private func gsData() -> [UInt8] {
    [0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x30, 0x02, 0x55, 0xF7]
}

private func xgData() -> [UInt8] {
    [0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x01, 0xF7]
}

private func prescan(
    tracks: [[UInt8]], format: UInt16 = 0, fileName: String? = nil
) throws -> PreScanResult {
    let data = SMFBuilder.file(
        format: format, division: SMFBuilder.ppq(480), tracks: tracks
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, parseDiags) = try SMFParser().parse(data, budget: &budget)
    #expect(parseDiags.isEmpty)
    var pbudget = MemoryBudget(limit: 1 << 20)
    return try PreScanner().scan(file, fileName: fileName, budget: &pbudget)
}

private func verdict(
    _ result: PreScanResult, _ port: UInt8, _ segment: Int = 0
) -> PreScanResult.PortVerdict {
    guard result.segments.count > segment,
        let verdict = result.segments[segment][port]
    else {
        preconditionFailure("missing verdict seg \(segment) port \(port)")
    }
    return verdict
}

private func notesTrack(port: UInt8? = nil, channels: [UInt8] = [0]) -> SMFBuilder.Track {
    var t = SMFBuilder.Track()
    if let port {
        t.port(port)
    }
    for (i, channel) in channels.enumerated() {
        t.noteOn(delta: UInt32(i * 10), channel: channel, key: 60, velocity: 100)
    }
    t.endOfTrack()
    return t
}

@Test func adoptsResets() throws {
    let cases: [(bytes: [UInt8], standard: MIDIStandard)] = [
        (gmReset(), .gm1),
        (gm2Reset(), .gm2),
        (gsReset(), .gs),
        (sc88Mode(), .gs),
        (xgReset(), .xg),
        (mt32Msg(), .mt32),
    ]
    for (bytes, standard) in cases {
        var t = SMFBuilder.Track()
        t.sysExStart(bytes: bytes)
        t.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
        t.endOfTrack()
        let result = try prescan(tracks: [t.build()])
        let v = verdict(result, 0)
        #expect(v.standard == standard)
        #expect(v.inherited == false)
    }
}

@Test func lastResetWinsAndConflict() throws {
    for (first, second, winner) in [
        (gsReset(), xgReset(), MIDIStandard.xg),
        (xgReset(), gsReset(), MIDIStandard.gs),
    ] {
        var t = SMFBuilder.Track()
        t.sysExStart(bytes: first)
        t.sysExStart(delta: 50, bytes: second)
        t.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
        t.endOfTrack()
        let result = try prescan(tracks: [t.build()])
        #expect(verdict(result, 0).standard == winner)
        #expect(result.diagnostics.contains(where: { $0.code == .standardConflict }))
    }
}

@Test func postNoteResetIgnored() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.sysExStart(delta: 100, bytes: gsReset())
    t.endOfTrack()
    let result = try prescan(tracks: [t.build()])
    let v = verdict(result, 0)
    #expect(v.standard == .gm1)
    #expect(v.inherited == false)
    #expect(v.scores.values.allSatisfy({ $0 == 0 }))
    #expect(!result.diagnostics.contains(where: { $0.code == .standardConflict }))
}

@Test func port1InheritsGS() throws {
    var t0 = SMFBuilder.Track()
    t0.port(0)
    t0.sysExStart(bytes: gsReset())
    t0.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    let t1 = notesTrack(port: 1)
    let result = try prescan(tracks: [t0.build(), t1.build()], format: 1)
    let v0 = verdict(result, 0)
    #expect(v0.standard == .gs)
    #expect(v0.inherited == false)
    let v1 = verdict(result, 1)
    #expect(v1.standard == .gs)
    #expect(v1.inherited == true)
}

@Test func nonzeroCC0ThreeChannels() throws {
    var t = SMFBuilder.Track()
    for channel in [0, 1, 2] as [UInt8] {
        t.cc(channel: channel, controller: 0, value: 8)
    }
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let hit = try prescan(tracks: [t.build()])
    let verdictHit = verdict(hit, 0)
    #expect(verdictHit.standard == .gs)
    #expect(verdictHit.scores[.gs] == 30)
    var t2 = SMFBuilder.Track()
    for channel in [0, 1] as [UInt8] {
        t2.cc(channel: channel, controller: 0, value: 8)
    }
    t2.noteOn(channel: 0, key: 60, velocity: 100)
    t2.endOfTrack()
    let miss = try prescan(tracks: [t2.build()])
    let verdictMiss = verdict(miss, 0)
    #expect(verdictMiss.standard == .gm1)
    #expect(verdictMiss.inherited == false)
}

@Test func gm2CC0() throws {
    var t0 = SMFBuilder.Track()
    t0.port(0)
    t0.cc(channel: 0, controller: 0, value: 121)
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(1)
    t1.cc(channel: 0, controller: 0, value: 120)
    t1.noteOn(channel: 0, key: 60, velocity: 100)
    t1.endOfTrack()
    let result = try prescan(tracks: [t0.build(), t1.build()], format: 1)
    #expect(verdict(result, 0).standard == .gm2)
    #expect(verdict(result, 1).standard == .gm2)
}

@Test func xgBanksCapped() throws {
    var t0 = SMFBuilder.Track()
    t0.port(0)
    t0.cc(channel: 0, controller: 0, value: 64)
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(1)
    for value in [64, 126, 127] as [UInt8] {
        t1.cc(channel: 0, controller: 0, value: value)
    }
    t1.noteOn(channel: 0, key: 60, velocity: 100)
    t1.endOfTrack()
    let result = try prescan(tracks: [t0.build(), t1.build()], format: 1)
    let v0 = verdict(result, 0)
    #expect(v0.standard == .xg)
    #expect(v0.scores[.xg] == 40)
    let v1 = verdict(result, 1)
    #expect(v1.standard == .xg)
    #expect(v1.scores[.xg] == 80)  // Three distinct values, capped at +80.
}

@Test func mt32Heuristic() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x03, bytes: Array("MT-32 song".utf8))
    for channel in [1, 5, 9] as [UInt8] {
        t.noteOn(channel: channel, key: 60, velocity: 100)
    }
    t.endOfTrack()
    let hit = try prescan(tracks: [t.build()])
    let verdictHit = verdict(hit, 0)
    #expect(verdictHit.standard == .mt32)
    #expect(verdictHit.scores[.mt32] == 10)
    var t2 = SMFBuilder.Track()
    t2.text(type: 0x03, bytes: Array("MT-32 song".utf8))
    t2.noteOn(channel: 0, key: 60, velocity: 100)
    t2.noteOn(channel: 1, key: 60, velocity: 100)
    t2.endOfTrack()
    let missRange = try prescan(tracks: [t2.build()])
    #expect(verdict(missRange, 0).standard == .gm1)
    var t3 = SMFBuilder.Track()
    t3.noteOn(channel: 1, key: 60, velocity: 100)
    t3.endOfTrack()
    let missName = try prescan(tracks: [t3.build()])
    #expect(verdict(missName, 0).standard == .gm1)
    var t4 = SMFBuilder.Track()
    t4.text(type: 0x03, bytes: Array("MT-32 song".utf8))
    t4.noteOn(channel: 1, key: 60, velocity: 100)
    t4.sysExStart(delta: 10, bytes: gsData())
    t4.endOfTrack()
    let excluded = try prescan(tracks: [t4.build()])
    let verdictExcluded = verdict(excluded, 0)
    #expect(verdictExcluded.standard == .gs)
    #expect(verdictExcluded.scores[.mt32] == 0)
}

@Test func type2SegmentsIndependent() throws {
    var t0 = SMFBuilder.Track()
    t0.sysExStart(bytes: gsReset())
    t0.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.sysExStart(bytes: xgReset())
    t1.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
    t1.endOfTrack()
    let result = try prescan(tracks: [t0.build(), t1.build()], format: 2)
    #expect(result.segments.count == 2)
    #expect(verdict(result, 0, 0).standard == .gs)
    #expect(verdict(result, 0, 1).standard == .xg)
}

@Test func scoreTiePriority() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsData())
    t.sysExStart(delta: 10, bytes: xgData())
    t.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let result = try prescan(tracks: [t.build()])
    let v = verdict(result, 0)
    #expect(v.standard == .xg)  // 80 vs 80: xg outranks gs.
    #expect(result.diagnostics.contains(where: { $0.code == .standardConflict }))
}

@Test func sameTickOrder() throws {
    var sameFirst = SMFBuilder.Track()
    sameFirst.sysExStart(bytes: gsReset())
    sameFirst.noteOn(channel: 0, key: 60, velocity: 100)
    sameFirst.endOfTrack()
    let first = try prescan(tracks: [sameFirst.build()])
    #expect(verdict(first, 0).standard == .gs)
    var sameLast = SMFBuilder.Track()
    sameLast.noteOn(channel: 0, key: 60, velocity: 100)
    sameLast.sysExStart(bytes: gsReset())
    sameLast.endOfTrack()
    let last = try prescan(tracks: [sameLast.build()])
    #expect(verdict(last, 0).standard == .gm1)
    var c0 = SMFBuilder.Track()
    c0.noteOn(channel: 0, key: 60, velocity: 100)
    c0.endOfTrack()
    var c1 = SMFBuilder.Track()
    c1.sysExStart(bytes: gsReset())
    c1.endOfTrack()
    let crossed = try prescan(tracks: [c0.build(), c1.build()], format: 1)
    #expect(verdict(crossed, 0).standard == .gs)
}

@Test func mt32Filename() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 1, key: 60, velocity: 100)
    t.endOfTrack()
    let named = try prescan(tracks: [t.build()], fileName: "song_mt32.mid")
    #expect(verdict(named, 0).standard == .mt32)
    let plain = try prescan(tracks: [t.build()], fileName: "song.mid")
    #expect(verdict(plain, 0).standard == .gm1)
}

@Test func emptySegments() throws {
    var t = SMFBuilder.Track()
    t.endOfTrack()
    let single = try prescan(tracks: [t.build()], format: 0)
    #expect(single.segments.count == 1)
    #expect(single.segments[0].isEmpty)
    #expect(single.diagnostics.isEmpty)
    let two = try prescan(tracks: [t.build(), t.build()], format: 2)
    #expect(two.segments.count == 2)
    #expect(two.segments.allSatisfy({ $0.isEmpty }))
}

@Test func blockedResetAcrossTracksIsGM1() throws {
    // Reviewer counterexample: both tracks lead with a same-tick Note On;
    // track 1's XG Reset sits BEHIND its note. E10 head order plays Note,
    // Note, Reset — the reset never precedes a note, so no reset evidence
    // (GM1 by default, not inherited; the old (tick,track,seq) rule said XG).
    var t0 = SMFBuilder.Track()
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.noteOn(channel: 0, key: 64, velocity: 100)
    t1.sysExStart(bytes: xgReset())
    t1.endOfTrack()
    let result = try prescan(tracks: [t0.build(), t1.build()], format: 1)
    let v = verdict(result, 0)
    #expect(v.standard == .gm1)
    #expect(v.inherited == false)
    #expect(v.scores.values.allSatisfy({ $0 == 0 }))
}
