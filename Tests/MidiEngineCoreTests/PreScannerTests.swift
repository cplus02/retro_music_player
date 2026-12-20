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
    [0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x00, 0x01, 0x6F, 0xF7]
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

// MARK: - Opening evidence on PortVerdict (policy B)

@Test func lastPreNoteResetTracksOpeningOrder() throws {
    for (packets, last, standard) in [
        ([gmReset(), xgReset()], MIDIStandard.xg, MIDIStandard.xg),
        ([xgReset(), gmReset()], MIDIStandard.gm1, MIDIStandard.gm1),
        ([gsReset(), xgReset()], MIDIStandard.xg, MIDIStandard.xg),
    ] {
        var t = SMFBuilder.Track()
        for packet in packets { t.sysExStart(bytes: packet) }
        t.noteOn(channel: 0, key: 60, velocity: 100)
        t.endOfTrack()
        let v = verdict(try prescan(tracks: [t.build()]), 0)
        #expect(v.lastPreNoteReset == last)
        #expect(v.standard == standard)
        #expect(!v.hasPostNoteNonXGReset)
    }
}

@Test func openingFieldsIgnoreVelocityZeroAndSeePostNoteSwitch() throws {
    var lazy = SMFBuilder.Track()
    lazy.sysExStart(bytes: xgReset())
    lazy.zeroVelNoteOn(channel: 0, key: 60)
    lazy.sysExStart(bytes: gmReset())
    lazy.noteOn(channel: 0, key: 60, velocity: 100)
    lazy.endOfTrack()
    let lazyVerdict = verdict(try prescan(tracks: [lazy.build()]), 0)
    #expect(lazyVerdict.lastPreNoteReset == .gm1)
    #expect(!lazyVerdict.hasPostNoteNonXGReset)

    var switched = SMFBuilder.Track()
    switched.sysExStart(bytes: xgReset())
    switched.noteOn(channel: 0, key: 60, velocity: 100)
    switched.sysExStart(delta: 100, bytes: gmReset())
    switched.sysExStart(bytes: xgReset())
    switched.endOfTrack()
    let switchedVerdict = verdict(try prescan(tracks: [switched.build()]), 0)
    #expect(switchedVerdict.lastPreNoteReset == .xg)
    #expect(switchedVerdict.hasPostNoteNonXGReset)
}

@Test func openingResetWinsSameTickAcrossTracks() throws {
    var t0 = SMFBuilder.Track()
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.sysExStart(bytes: xgReset())
    t1.noteOn(delta: 100, channel: 0, key: 64, velocity: 100)
    t1.endOfTrack()
    let v = verdict(try prescan(tracks: [t0.build(), t1.build()], format: 1), 0)
    #expect(v.lastPreNoteReset == .xg)
    #expect(!v.hasPostNoteNonXGReset)
}

@Test func openingSilentPortAfterSegmentStartIsNotOpening() throws {
    // Boundary 1: p0 already sounds at tick 0; silent p1's GM->XG resets
    // land after playback began, so they are not an opening (per-port
    // verdict alone is XG by last-wins).
    var t0 = SMFBuilder.Track()
    t0.port(0)
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(1)
    t1.sysExStart(delta: 100, bytes: gmReset())
    t1.sysExStart(delta: 10, bytes: xgReset())
    t1.noteOn(delta: 100, channel: 0, key: 64, velocity: 100)
    t1.endOfTrack()
    let v1 = verdict(try prescan(tracks: [t0.build(), t1.build()], format: 1), 1)
    #expect(v1.standard == .xg)
    #expect(v1.lastPreNoteReset == nil)
    #expect(v1.hasPostNoteNonXGReset)
}

@Test func openingSilentPortGMBeforeStartXGAfterStartStaysGM() throws {
    // Boundary 2: p1's GM precedes the segment's first note (p0 at tick
    // 100) but its XG lands after playback began — opening stays GM.
    var t0 = SMFBuilder.Track()
    t0.port(0)
    t0.noteOn(delta: 100, channel: 0, key: 60, velocity: 100)
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(1)
    t1.sysExStart(bytes: gmReset())
    t1.sysExStart(delta: 200, bytes: xgReset())
    t1.noteOn(delta: 100, channel: 0, key: 64, velocity: 100)
    t1.endOfTrack()
    let v1 = verdict(try prescan(tracks: [t0.build(), t1.build()], format: 1), 1)
    #expect(v1.lastPreNoteReset == .gm1)
    #expect(!v1.hasPostNoteNonXGReset)
}

// MARK: - MT-32 DT1 address plausibility + GS drum-key NRPN evidence

private func dt1(device: UInt8, address: [UInt8], data: [UInt8] = [0x02]) -> [UInt8] {
    // Checksum value is irrelevant to detection (lenient at decode).
    [0xF0, 0x41, device, 0x16, 0x12] + address + data + [0x00, 0xF7]
}

@Test func mt32DataRejectsUnmappedGlobalAddresses() {
    // The Farland Saga BGM04 typo: GS Model ID 42 written as 16, high byte
    // 40 written as 00. Not an MT-32 write on a global device.
    let bad: [UInt8] = [0xF0, 0x41, 0x10, 0x16, 0x12, 0x00, 0x10, 0x14, 0x02, 0x5A, 0xF7]
    #expect(!ResetMarker.isMT32Data(bad[...]))
    #expect(ResetMarker.classify(bad[...]) == nil)
    for high: UInt8 in [0x00, 0x01, 0x02, 0x06, 0x40] {
        for device: UInt8 in [0x10, 0x1F, 0x7F] {
            let message = dt1(device: device, address: [high, 0x00, 0x00])
            #expect(!ResetMarker.isMT32Data(message[...]), "dev \(device) addr \(high)")
            #expect(ResetMarker.classify(message[...]) == nil)
        }
    }
}

@Test func mt32DataKeepsSinglePartAddressesBelowDevice10() {
    for device: UInt8 in [0x00, 0x05, 0x0F] {
        for high: UInt8 in [0x00, 0x01, 0x02] {
            let message = dt1(device: device, address: [high, 0x00, 0x00])
            #expect(ResetMarker.isMT32Data(message[...]), "dev \(device) addr \(high)")
            #expect(ResetMarker.classify(message[...]) == .mt32)
        }
    }
}

@Test func mt32DataKeepsMappedGlobalAddresses() {
    for device: UInt8 in [0x10, 0x7F] {
        for high: UInt8 in [0x03, 0x04, 0x05, 0x08, 0x10, 0x20, 0x7F] {
            let message = dt1(device: device, address: [high, 0x00, 0x00])
            #expect(ResetMarker.isMT32Data(message[...]), "dev \(device) addr \(high)")
            #expect(ResetMarker.classify(message[...]) == .mt32)
        }
    }
    // Too short to carry an address + data byte.
    #expect(!ResetMarker.isMT32Data([0xF0, 0x41, 0x10, 0x16, 0x12, 0x03, 0xF7][...]))
}

@Test func mistypedMT32SysExDoesNotMakeFileMT32() throws {
    // BGM04-like: lone invalid "MT-32" DT1 + GS drum pan NRPN on the drum
    // channel (ch 10) → GS, never MT-32.
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: [0x41, 0x10, 0x16, 0x12, 0x00, 0x10, 0x14, 0x02, 0x5A, 0xF7])
    t.cc(channel: 9, controller: 99, value: 0x1C)
    t.cc(channel: 9, controller: 98, value: 38)
    t.cc(channel: 9, controller: 6, value: 64)
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let v = verdict(try prescan(tracks: [t.build()]), 0)
    #expect(v.standard == .gs)
    #expect(v.scores[.mt32] == 0)
    #expect(v.scores[.gs] == 30)
    // Without the NRPN the typo alone is just "unknown": plain GM.
    var plain = SMFBuilder.Track()
    plain.sysExStart(bytes: [0x41, 0x10, 0x16, 0x12, 0x00, 0x10, 0x14, 0x02, 0x5A, 0xF7])
    plain.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    plain.endOfTrack()
    let pv = verdict(try prescan(tracks: [plain.build()]), 0)
    #expect(pv.standard == .gm1)
    #expect(pv.scores[.mt32] == 0)
}

@Test func gsDrumNRPNCountsOnceOnDrumChannelOnly() throws {
    // All four drum-key NRPN MSBs, repeated: +30 once.
    var t = SMFBuilder.Track()
    for msb in [0x18, 0x19, 0x1A, 0x1C, 0x1C] as [UInt8] {
        t.cc(channel: 9, controller: 99, value: msb)
    }
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let v = verdict(try prescan(tracks: [t.build()]), 0)
    #expect(v.scores[.gs] == 30)
    #expect(v.standard == .gs)
    // Other NRPN MSBs (vibrato 0x01) and non-drum channels give nothing.
    var other = SMFBuilder.Track()
    other.cc(channel: 9, controller: 99, value: 0x01)
    other.cc(channel: 0, controller: 99, value: 0x1C)
    other.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    other.endOfTrack()
    let ov = verdict(try prescan(tracks: [other.build()]), 0)
    #expect(ov.scores[.gs] == 0)
    #expect(ov.standard == .gm1)
}

@Test func gsDrumNRPNDoesNotOutvoteXG() throws {
    // XG files reuse the drum-key NRPN; XG Bank (+40) / XG Reset still win.
    var bank = SMFBuilder.Track()
    bank.cc(channel: 9, controller: 99, value: 0x1C)
    bank.cc(channel: 0, controller: 0, value: 64)
    bank.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    bank.endOfTrack()
    let bv = verdict(try prescan(tracks: [bank.build()]), 0)
    #expect(bv.scores[.gs] == 30)
    #expect(bv.scores[.xg] == 40)
    #expect(bv.standard == .xg)
    var reset = SMFBuilder.Track()
    reset.sysExStart(bytes: xgReset())
    reset.cc(channel: 9, controller: 99, value: 0x1C)
    reset.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    reset.endOfTrack()
    let rv = verdict(try prescan(tracks: [reset.build()]), 0)
    #expect(rv.standard == .xg)
}

// MARK: - Spec §11 format checks (T01–T10, T16–T22)

private func gsExit() -> [UInt8] {
    [0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x7F, 0x42, 0xF7]
}

private func sc55Display(_ text: String) -> [UInt8] {
    [0x41, 0x10, 0x45, 0x12, 0x10, 0x00, 0x00] + Array(text.utf8) + [0x00, 0xF7]
}

private func mt32System() -> [UInt8] {
    // System Area 10 00 0D: part 1–8 MIDI channels (no timbre upload).
    [0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x0D, 0x00, 0x01, 0x02, 0x03, 0xF7]
}

private func mt32TimbreUpload() -> [UInt8] {
    // Timbre Memory 08 00 00: custom timbre upload (MT32_CUSTOM_TIMBRES).
    [0x41, 0x10, 0x16, 0x12, 0x08, 0x00, 0x00, 0x01, 0x00, 0xF7]
}

private func gsRhythmPart11() -> [UInt8] {
    // Use for Rhythm Part, x=A → ch11.
    [0x41, 0x10, 0x42, 0x12, 0x40, 0x1A, 0x15, 0x02, 0x0F, 0xF7]
}

private func gmMelodyTrack() -> SMFBuilder.Track {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.noteOn(delta: 10, channel: 9, key: 36, velocity: 100)
    t.endOfTrack()
    return t
}

/// §11 T09 shape: no SysEx, ch1 empty, ch2–6 melody, ch10 rhythm, bass
/// program 66, CC10 pan, and a high-bank MT-32 program on a busy channel.
private func mt32FingerprintTrack(bassProgram: UInt8 = 66, dirty: Bool = false)
    -> SMFBuilder.Track
{
    var t = SMFBuilder.Track()
    t.cc(channel: 0, controller: 10, value: 64)
    if dirty {
        t.cc(channel: 0, controller: 91, value: 40)
        t.cc(channel: 0, controller: 101, value: 0)
        t.cc(channel: 0, controller: 100, value: 0)
        t.cc(channel: 0, controller: 6, value: 2)
    }
    t.programChange(channel: 1, program: bassProgram)
    t.noteOn(channel: 1, key: 40, velocity: 90)
    t.noteOff(delta: 20, channel: 1, key: 40)
    t.programChange(channel: 2, program: 113)
    for _ in 0..<220 {
        t.noteOn(delta: 1, channel: 2, key: 60, velocity: 80)
        t.noteOff(delta: 1, channel: 2, key: 60)
    }
    for channel in [3, 4, 5] as [UInt8] {
        t.noteOn(channel: channel, key: 64, velocity: 90)
        t.noteOff(delta: 10, channel: channel, key: 64)
    }
    t.noteOn(channel: 9, key: 36, velocity: 100)
    t.noteOff(delta: 10, channel: 9, key: 36)
    t.endOfTrack()
    return t
}

@Test func t01GMOnWithMelodyIsGM() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gmReset())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.noteOn(delta: 10, channel: 9, key: 36, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gm1)
}

@Test func t02GMOnThenGSResetWinsGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gmReset())
    t.sysExStart(delta: 10, bytes: gsReset())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t03ExitGSLeansGM() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsExit())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let v = verdict(try prescan(tracks: [t.build()]), 0)
    #expect(v.standard == .gm1)
    #expect(v.scores[.gs] == -30)
}

@Test func t04GSResetBadChecksumStillGS() throws {
    var bad = gsReset()
    bad[8] = 0x40  // checksum 0x41 → 0x40
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: bad)
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t05XGOnWithCC127WinsXG() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: xgReset())
    t.cc(channel: 10, controller: 0, value: 127)
    t.noteOn(delta: 10, channel: 9, key: 36, velocity: 100)
    t.noteOn(delta: 1, channel: 10, key: 38, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .xg)
}

@Test func t06GSAndXGWithCC32MapPicksGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsReset())
    t.sysExStart(delta: 10, bytes: xgReset())
    t.cc(channel: 1, controller: 32, value: 2)
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t07GM2OnWithGM2BankWinsGM2() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gm2Reset())
    t.cc(channel: 0, controller: 0, value: 121)
    t.cc(channel: 0, controller: 32, value: 1)
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gm2)
}

@Test func t08MT32ResetWithTimbreUploadWinsMT32() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: mt32Msg())
    t.sysExStart(delta: 10, bytes: mt32TimbreUpload())
    t.noteOn(delta: 10, channel: 1, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .mt32)
}

@Test func t09NoSysExMT32FingerprintIsMT32() throws {
    let v = verdict(
        try prescan(tracks: [mt32FingerprintTrack().build()]), 0
    )
    #expect(v.standard == .mt32)
    #expect(v.scores[.mt32] == 40)
}

@Test func t10GMConversionWithRPNAndCC91StaysGM() throws {
    let v = verdict(
        try prescan(
            tracks: [mt32FingerprintTrack(bassProgram: 33, dirty: true).build()]
        ), 0
    )
    #expect(v.standard == .gm1)
    #expect(v.scores[.mt32] == 0)
}

@Test func t16MT32SystemOnlyWithGSResetIsGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsReset())
    t.sysExStart(delta: 10, bytes: mt32System())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t17GSRhythmPartIsGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsReset())
    t.sysExStart(delta: 10, bytes: gsRhythmPart11())
    t.noteOn(delta: 10, channel: 10, key: 38, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t18BarePianoTrackIsGM() throws {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gm1)
}

@Test func t19SongForSongsDoesNotTriggerGS() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x03, bytes: Array("Song for SONGS".utf8))
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gm1)
}

@Test func t20PostNoteXGResetDoesNotSwitch() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gsReset())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.sysExStart(delta: 10, bytes: xgReset())
    t.noteOn(delta: 10, channel: 0, key: 64, velocity: 100)
    t.endOfTrack()
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gs)
}

@Test func t21SC55DisplayIsGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: sc55Display("MIDIPlayer"))
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let v = verdict(try prescan(tracks: [t.build()]), 0)
    #expect(v.standard == .gs)
    #expect(v.scores[.gs] == 60)
}

@Test func t22RMIDWrapperKeepsGS() throws {
    var t = SMFBuilder.Track()
    t.sysExStart(bytes: gmReset())
    t.sysExStart(delta: 10, bytes: gsReset())
    t.noteOn(delta: 10, channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()]
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let (rmi, _) = try RIFFMIDIParser().parse(
        SMFBuilder.rmi(smf: smf), budget: &budget
    )
    var pbudget = MemoryBudget(limit: 1 << 20)
    let result = try PreScanner().scan(rmi.midi, budget: &pbudget)
    #expect(verdict(result, 0).standard == .gs)
}

@Test func mt32FingerprintRejectsGMDrumKitProgram() throws {
    var t = mt32FingerprintTrack()
    // Same layout, but ch10 carries a GM drum-kit program → GM, not MT-32.
    var events = t.bytes
    t = SMFBuilder.Track()
    t.cc(channel: 0, controller: 10, value: 64)
    t.programChange(channel: 1, program: 66)
    t.noteOn(channel: 1, key: 40, velocity: 90)
    t.noteOff(delta: 20, channel: 1, key: 40)
    t.programChange(channel: 2, program: 113)
    for _ in 0..<220 {
        t.noteOn(delta: 1, channel: 2, key: 60, velocity: 80)
        t.noteOff(delta: 1, channel: 2, key: 60)
    }
    for channel in [3, 4, 5] as [UInt8] {
        t.noteOn(channel: channel, key: 64, velocity: 90)
        t.noteOff(delta: 10, channel: channel, key: 64)
    }
    t.programChange(channel: 9, program: 0)
    t.noteOn(channel: 9, key: 36, velocity: 100)
    t.noteOff(delta: 10, channel: 9, key: 36)
    t.endOfTrack()
    _ = events
    #expect(verdict(try prescan(tracks: [t.build()]), 0).standard == .gm1)
}
