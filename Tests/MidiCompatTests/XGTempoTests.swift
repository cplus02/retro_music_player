// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
@testable import MidiCompat
@testable import MidiBackends

@Test func xgTempoImpulse() {
    for id: UInt16 in [0x1500, 0x1508, 0x1600] {
        for (bpm, note, frames) in [(60, 11, id == 0x1500 ? 12000 : 6000), (120, 11, 6000), (180, 11, 4000), (15, 19, id == 0x1508 ? 4500 : 9000)] {
            var fx = XGExtended()
            let d = XGDelay(12000)
            var b = XGEffectBlock(id)
            b.values[0] = UInt16(note)
            if id == 0x1600 { b.values[1] = UInt16(note); b.values[3] = 0 }
            else { b.values[3] = 64 }
            fx.setBeat(60 / Float(bpm))
            _ = fx.update(b, rate: 12000)
            var first = -1
            for i in 0...frames {
                let y = fx.tick(i == 0 ? XGFrame(repeating: 1) : .zero, d)
                if max(y.x, y.y) > 0.5 { first = i; break }
            }
            #expect(first == frames)
        }
    }
}

@Test func xgTempoTransition() {
    var fx = XGExtended()
    let d = XGDelay(48000)
    var b = XGEffectBlock(0x1500)
    b.values[0] = 11
    b.values[3] = 64
    _ = fx.update(b, rate: 48000)
    for _ in 0..<30000 { _ = fx.tick(XGFrame(repeating: 1), d) }
    fx.setBeat(1)
    var last: Float = 1
    var jump: Float = 0
    for _ in 0..<600 {
        let y = fx.tick(.zero, d).x
        jump = max(jump, abs(y - last))
        last = y
    }
    #expect(jump < 0.003 && last == 0)
}

@Test func xgSliceGateFloorAndDuty() {
    var fx = XGExtended()
    let line = XGDelay(48000)
    _ = fx.update(XGEffectBlock(0x7200), rate: 48000)
    var open = 0
    var lowest: Float = 1
    for _ in 0..<6000 {
        let y = fx.tick(XGFrame(repeating: 1), line)
        if y.x > 0.5 { open += 1 }
        lowest = min(lowest, y.x)
    }
    #expect(abs(lowest - 0.49) < 0.001)
    #expect((2350...2450).contains(open))
}

@Test func xgNoiseLevelAndTone() {
    let line = XGDelay(48000)
    for (tone, target) in [(0, 0.0076), (2, 0.0133), (6, 0.0924)] {
        var fx = XGExtended()
        var b = XGEffectBlock(0x7500)
        b.values[2] = UInt16(tone)
        b.values[8] = 127
        _ = fx.update(b, rate: 48000)
        var power = 0.0
        for _ in 0..<24000 {
            let sample = Double(fx.tick(.zero, line).x)
            power += sample * sample
        }
        #expect(abs((power / 24000).squareRoot() / target - 1) < 0.03)
        b.values[8] = 0
        _ = fx.update(b, rate: 48000)
        #expect(fx.tick(.zero, line) == .zero)
    }
}
