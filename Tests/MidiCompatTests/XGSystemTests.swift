// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
import MidiCompat
@testable import MidiBackends

@Test func xgSystemImpulseMatrix() {
    var counts = SIMD2<Int>.zero
    for msb: UInt8 in 1...127 {
        for lsb: UInt8 in 0...127 {
            let id = UInt16(msb) << 8 | UInt16(lsb)
            guard let model = XGEffectTable.model(id), model.blocks & 3 != 0 else { continue }
            let reverb = model.blocks & 1 != 0
            counts[reverb ? 0 : 1] += 1
            let e: EffectMacroEvent = reverb ? .xgReverbType(msb: msb, lsb: lsb)
                : .xgChorusType(msb: msb, lsb: lsb)
            let x = EffectMacroMapper().apply(e, onto: .powerOnDefault).0.xg
            let system = XGSystem(48000)
            system.update(x)
            var peak: Float = 0
            var finite = true
            for i in 0..<16000 {
                let s: Float = i == 0 ? 0.25 : 0
                let y = system.mix(.zero, reverb ? s : 0, reverb ? .zero : XGFrame(repeating: s), .zero, 1)
                finite = finite && y.x.isFinite && y.y.isFinite
                peak = max(peak, abs(y.x), abs(y.y))
            }
            #expect(finite && peak > 0 && peak <= 1, "id \(id)")
            system.reset()
            #expect(system.mix(.zero, 0, .zero, .zero, 1) == .zero)
        }
    }
    #expect(counts == SIMD2(18, 20))
}

@Test func xgSystemDecayFollowsTimeTable() {
    for index: UInt16 in [0, 7] {
        var b = XGEffectState().reverb
        b.values[0] = index
        b.values[12] = 127
        b.values[13] = 10
        let room = XGRoom(48000)
        room.update(b)
        let end = Int(48000 * XGEffectTable.value(4, Int(index)))
        var early = 0.0, late = 0.0
        for i in 0..<(end + 4800) {
            let f = room.tick(i == 0 ? 1 : 0)
            let power = Double(f.x * f.x + f.y * f.y)
            if i < 4800 { early += power }
            if i >= end { late += power }
        }
        #expect(early > 0 && late > early * 1e-8 && late < early * 1e-4)
    }
}

@Test func xgSystemSendsAreIndependentOfReturn() {
    for route in 0...2 {
        var x = XGEffectState()
        x.active = true
        x.system = true
        x.variation.level = 0
        x.variation.values[0] = 50
        x.variation.values[1] = 50
        if route < 2 { x.chorus.level = 0 } else { x.reverb.level = 0 }
        for gain: UInt8 in [0,96] {
            switch route {
            case 0: x.chorusToReverb = gain
            case 1: x.variationToReverb = gain
            default: x.variationToChorus = gain
            }
            let system = XGSystem(48000)
            system.update(x)
            var peak: Float = 0
            for i in 0..<12000 {
                let a = XGFrame(repeating: i == 0 ? 1 : 0)
                let y = system.mix(.zero, 0, route == 0 ? a : .zero, route == 0 ? .zero : a, 1)
                peak = max(peak, abs(y.x), abs(y.y))
            }
            #expect((peak > 0) == (gain > 0))
        }
    }
}

@Test func xgSystemMasterEQAfterDryMix() {
    let system = XGSystem(48000)
    var state = XGEffectState()
    state.active = true
    system.update(state)
    let impulse = XGFrame(0.25, 0)
    #expect(system.mix(impulse, 0, .zero, .zero, 1) == impulse)
    for type: UInt8 in 1...4 {
        state.eq = XGEffectTable.eq(type)
        system.update(state)
        system.reset()
        var energy: Float = 0
        for i in 0..<12000 {
            let x = i == 0 ? impulse : .zero
            let y = system.mix(x, 0, .zero, .zero, 1)
            energy += abs(y.x - x.x) + abs(y.y)
        }
        #expect(energy.isFinite && energy > 0.001)
    }
}

@Test func xgReturnWidth() {
    // Mono excitation must produce distinct arrivals, while retaining
    // enough common energy to survive summing the output to mono.
    for (msb, lsb): (UInt8, UInt8) in [(1, 1), (18, 0), (3, 1)] {
        let event = EffectMacroEvent.xgReverbType(msb: msb, lsb: lsb)
        let room = XGRoom(48000)
        room.update(EffectMacroMapper().apply(event, onto: .powerOnDefault).0.xg.reverb)
        var mid: Float = 0, side: Float = 0
        var left: Float = 0, right: Float = 0, cross: Float = 0
        for i in 0..<24000 {
            let y = room.tick(i == 0 ? 1 : 0)
            let m = y.x + y.y, s = y.x - y.y
            mid += m * m
            side += s * s
            if i >= 12000 {
                left += y.x * y.x
                right += y.y * y.y
                cross += y.x * y.y
            }
        }
        #expect(abs(cross) < 0.5 * (left * right).squareRoot(), "tail MSB \(msb)")
        #expect(mid > 0 && side > mid && side < 6 * mid, "MSB \(msb)")
    }
}
