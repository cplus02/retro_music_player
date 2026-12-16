// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
@testable import MidiCompat
@testable import MidiBackends

@Test func xgBandBounds() {
    var state = XGEffectState()
    for band in 0..<5 {
        let low = [52, [4,14,14,14,28][band], 1, 0]
        let high = [76, [40,54,54,54,58][band], 120, 1]
        for j in 0..<4 where j != 3 || band == 0 || band == 4 {
            let i = 4 * band + j
            for n in 0...127 {
                state.writeEQ(UInt8(i+1), UInt8(n))
                #expect(Int(state.eq[i]) == min(high[j], max(low[j], n)))
            }
            for type: UInt8 in 0...4 {
                #expect((low[j]...high[j]).contains(Int(XGEffectTable.eq(type)[i])))
            }
        }
    }
}

@Test func xgFourInsertAddresses() {
    let decoder = SysExDecoder()
    var slots = [InsertionState](repeating: .init(), count: 5)
    for physical: UInt8 in 0...3 {
        let slot = [0,1,3,4][Int(physical)]
        let bytes: [UInt8] = [0xf0,0x43,0x10,0x4c,3,physical,0x0c,physical,0xf7]
        let events = decoder.decode(bytes[...]).events
        #expect(events == [.insertion(slot: UInt8(slot), address: 12, value: physical)])
        for case let .insertion(index, a, v) in events {
            slots[Int(index)].apply(address: a, value: v, variation: false)
        }
    }
    #expect(slots.map(\.part) == [0,1,127,2,3])
}

@Test func xgExpandedDensity() {
    let halls: [UInt16] = [0x0100, 0x0101, 0x0200, 0x0201, 0x0202, 0x0300, 0x0301, 0x0400]
    for id in halls + [0x0106, 0x0107, 0x0205, 0x0206, 0x0207, 0x0407] {
        let range = XGEffectTable.parameter(id, index: 11, block: 8)?.range
        #expect(range == 0...4)
    }
}

@Test func xgInitialDelayRange() {
    for (index, ms) in [(63, 99.3), (64, 100.8), (65, 102.4), (127, 200.0), (128, 200.0)] {
        #expect(XGEffectTable.value(5, index) == ms)
    }
    for id: UInt16 in [0x0900, 0x0901, 0x0A00, 0x0B00] {
        for block in [4, 8] {
            let field = XGEffectTable.parameter(id, index: 3, block: block)
            #expect(field?.range == 0...127)
            #expect(field?.table == 5)
        }
    }
}

@Test func xgInsertDelayAndModulationRanges() {
    for id: UInt16 in [0x0500, 0x0600, 0x0700, 0x0800] {
        let indices = id == 0x0700 ? [0, 2, 5, 6] : (id == 0x0800 ? [0, 1] : [0, 1, 2, 3])
        for i in indices {
            let field = XGEffectTable.parameter(id, index: i, block: 8)
            #expect(field?.range == 1...(id < 0x0700 ? 14860 : 7430))
        }
    }
    for id: UInt16 in [0x4300, 0x4301, 0x4307, 0x4308] {
        for block in [2, 4, 8] {
            #expect(XGEffectTable.parameter(id, index: 3, block: block)?.range == 0...127)
        }
    }
    #expect(XGEffectTable.parameter(0x4800, index: 10, block: 8)?.range == 4...12)
}

@Test func xgSystemReservedFields() {
    let decoder = SysExDecoder()
    for address: UInt8 in [0x0B, 0x15, 0x2B, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35] {
        let bytes: [UInt8] = [0xf0, 0x43, 0x10, 0x4c, 2, 1, address, 60, 0xf7]
        #expect(decoder.decode(bytes[...]).events.isEmpty)
    }
    #expect(XGEffectTable.parameter(0x0100, index: 9, block: 1) == nil)
    for i in 10...14 {
        #expect(XGEffectTable.parameter(0x0100, index: i, block: 1) != nil)
        #expect(XGEffectTable.parameter(0x4100, index: i, block: 2) == nil)
    }
}

@Test func xgRangeSystemChorusIgnoresExtendedWrites() {
    for id: UInt16 in [0x4100, 0x4200, 0x4300, 0x4400, 0x4800, 0x5700] {
        let reference = XGModulator(48000)
        let probe = XGModulator(48000)
        var b = XGEffectBlock(id)
        reference.update(b)
        for i in 9...15 { b.values[i] = 127 }
        probe.update(b)
        for i in 0..<4800 {
            let sample = i == 0 ? XGFrame(0.5, 0.25) : .zero
            if reference.tick(sample) != probe.tick(sample) {
                Issue.record("Reserved write changed chorus \(id)")
                break
            }
        }
    }
}

@Test func xgRangeMaximumDelayTaps() {
    for id: UInt16 in [0x0500, 0x0600, 0x0700, 0x0800] {
        var b = XGEffectBlock(id)
        for i in 0..<7 {
            if let upper = XGEffectTable.parameter(id, index: i, block: 8)?.range.upperBound, upper > 1000 {
                b.values[i] = UInt16(upper)
            }
        }
        let delay = XGDelay(48000)
        delay.update(b, system: true)
        let frames = id < 0x0700 ? 71328 : 35664
        var first = -1
        for i in 0...frames {
            let output = delay.tick(i == 0 ? XGFrame(repeating: 0.25) : .zero)
            if output != .zero {
                first = i
                break
            }
        }
        #expect(first == frames)
    }
}

@Test func xgRangeGateLastReflectionFitsHistory() {
    for id: UInt16 in [0x0A00, 0x0B00] {
        var b = XGEffectBlock(id)
        b.values[1] = 44
        b.values[3] = 127
        b.values[4] = 64
        b.values[5] = 0
        b.values[6] = 60
        b.values[12] = 10
        let dsp = XGVariation(48000)
        dsp.configure(b)
        var first: Int?
        var last: Int?
        for i in 0...36480 {
            let y = dsp.tick(.init(repeating: i == 0 ? 0.25 : 0))
            if y != .zero {
                first = first ?? i
                last = i
            }
        }
        #expect(first == 9600)
        #expect(last == 36480)
    }
}
