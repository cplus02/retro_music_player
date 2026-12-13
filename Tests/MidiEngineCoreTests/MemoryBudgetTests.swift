// SPDX-License-Identifier: GPL-3.0-or-later
// E01: layout pins (16-byte event), bit-packing roundtrips, budget
// overflow safety, and arena behavior.

import Testing

@testable import MidiEngineCore

@Test func eventFits16Bytes() {
    #expect(MemoryLayout<RawMIDIEvent>.size <= 16)
    #expect(MemoryLayout<RawMIDIEvent>.stride <= 16)
}

@Test func eventFieldRoundTrip() {
    let slice = PayloadSlice(offset: 100, length: 8)
    let e = RawMIDIEvent(
        tick: 12_345, kind: .controlChange, channel: 9, port: 3,
        data1: 7, data2: 100, payload: .arena(slice)
    )
    #expect(e.tick == 12_345)
    #expect(e.kind == .controlChange)
    #expect(e.channel == 9)
    #expect(e.port == 3)
    #expect(e.data1 == 7)
    #expect(e.data2 == 100)
    #expect(e.isInlinePayload == false)
    #expect(e.payloadSlice == slice)
    #expect(e.payload == .arena(slice))

    let m = RawMIDIEvent(
        tick: 0, kind: .meta, channel: 0, port: 0,
        data1: 0x51, data2: 0, payload: .inlineValue(value: 500_000, length: 3)
    )
    #expect(m.kind == .meta)
    #expect(m.isInlinePayload == true)
    #expect(m.payloadSlice == nil)
    #expect(m.payload == .inlineValue(value: 500_000, length: 3))
    // Inline flag must not corrupt the port number.
    let p = RawMIDIEvent(
        tick: 0, kind: .meta, channel: 0, port: 127,
        data1: 0x51, data2: 0, payload: .inlineValue(value: 1, length: 1)
    )
    #expect(p.port == 127)
}

@Test func budgetAllowsExactFillThenRejects() throws {
    var b = MemoryBudget(limit: 4096)
    try b.reserve(4096, context: "fill")
    #expect(b.used == 4096)
    #expect(b.remaining == 0)
    var threw = false
    do {
        try b.reserve(1, context: "over")
    } catch {
        threw = true
        guard case EngineError.limitExceeded = error else {
            Issue.record("wrong error: \(error)")
            return
        }
    }
    #expect(threw)
    #expect(b.used == 4096)
}

@Test func budgetRejectsOverflow() throws {
    var b = MemoryBudget(limit: .max)
    try b.reserve(.max - 100, context: "fill")
    var threw = false
    do {
        try b.reserve(200, context: "overflow")
    } catch {
        threw = true
    }
    #expect(threw)
    #expect(b.used == .max - 100)
}

@Test func arenaRoundTrip() {
    var arena = PayloadArena()
    let a = arena.append([1, 2, 3] as [UInt8])
    let c = arena.append([4, 5] as [UInt8])
    #expect(a == PayloadSlice(offset: 0, length: 3))
    #expect(c == PayloadSlice(offset: 3, length: 2))
    #expect(Array(arena[a]) == [1, 2, 3])
    #expect(Array(arena[c]) == [4, 5])
    #expect(arena.count == 5)
    let h = SysExHandle(slice: a)
    #expect(h.slice == a)
}
