// SPDX-License-Identifier: GPL-3.0-or-later

import MidiCompat

/// One XG Effect 1 rack per FluidSynth port. Read the stereo part outputs
/// before dry attenuation. Never sum a substituted bus with its native return.
final class XGPortEffects {
    private let system = XGSystemFX()
    private let variation = XGVariation()
    // A key-weighted send must hear the same insert as the dry part. Keep
    // independent histories so a muted key cannot feed the other return.
    private let insertRev = XGVariation(), insertCho = XGVariation()
    var insertionPart: Int? { variation.insertionPart }
    private var dryGain = SIMD16<Float>(repeating: 1)
    private var attenuated: UInt16 = 0
    private(set) var enabled = false

    func configure(sampleRate: Double) {
        system.configure(sampleRate: sampleRate)
        variation.configure(sampleRate: sampleRate)
        insertRev.configure(sampleRate: sampleRate)
        insertCho.configure(sampleRate: sampleRate)
        enabled = false
    }

    func reset(enabled: Bool) {
        if self.enabled || enabled {
            system.reset()
            variation.reset()
            insertRev.reset()
            insertCho.reset()
            attenuated = 0
            dryGain = .init(repeating: 1)
        }
        self.enabled = enabled
    }

    func update(_ state: XGEffectParameters) {
        guard enabled else { return }
        variation.update(state)
        if variation.insertionPart != nil {
            insertRev.update(state)
            insertCho.update(state)
        } else {
            insertRev.reset()
            insertCho.reset()
        }
        var routing = state
        if !variation.active { routing[0x5A] = 0 }
        system.update(routing)
        attenuated = 0
        for c in 0..<16 {
            dryGain[c] = Float(state.dry[c]) / 127
            if state.dry[c] != 127 { attenuated |= 1 << c }
        }
    }

    func process(dry: [UnsafeMutablePointer<Float>], fx: [UnsafeMutablePointer<Float>],
                 port: Int, drumBus: Int, insertBus: Int, drumSends: SIMD16<UInt8>, reverb: [UInt8],
                 chorus: SIMD16<UInt8>, variation sends: SIMD16<UInt8>, count: Int) {
        let rev = system.replaceReverb, cho = system.replaceChorus
        let insert = variation.insertionPart
        let bus = variation.active && insert == nil
        guard rev || cho || variation.active || attenuated != 0 else { return }
        let first = port * 16, wet = port * 4
        // Each stereo tap already includes both the key multiplier and the part CC.
        // Replace only that part's masked sends, never its dry or insertion path.
        let drumReverb = rev && (drumSends & 1) != .zero
        let drumChorus = cho && (drumSends & 2) != .zero
        let drumVariation = bus && (drumSends & 4) != .zero
        var parts = attenuated
        var r = SIMD16<Float>.zero, h = r, v = r
        for c in 0..<16 {
            if rev && drumSends[c] & 1 == 0 { r[c] = Float(reverb[first + c]) / 127 }
            if cho && drumSends[c] & 2 == 0 { h[c] = Float(chorus[c]) / 127 }
            if bus && drumSends[c] & 4 == 0 { v[c] = Float(sends[c]) / 127 }
            if r[c] > 0 || h[c] > 0 || v[c] > 0 || insert == c { parts |= 1 << c }
        }
        for i in 0..<count {
            var rv = drumReverb ? SIMD2(dry[drumBus][i], dry[drumBus + 1][i]) : .zero
            var ch = drumChorus ? SIMD2(dry[drumBus + 2][i], dry[drumBus + 3][i]) : .zero
            var va = drumVariation ? SIMD2(dry[drumBus + 4][i], dry[drumBus + 5][i]) : .zero
            var remaining = parts
            while remaining != 0 {
                let c = remaining.trailingZeroBitCount
                remaining &= remaining - 1
                let index = (first + c) * 2
                var sample = SIMD2(dry[index][i], dry[index + 1][i])
                if insert == c {
                    sample = variation.process(sample)
                    if rev && drumSends[c] & 1 != 0 {
                        rv += insertRev.process(SIMD2(dry[insertBus][i], dry[insertBus + 1][i]))
                    }
                    if cho && drumSends[c] & 2 != 0 {
                        ch += insertCho.process(SIMD2(dry[insertBus + 2][i], dry[insertBus + 3][i]))
                    }
                }
                rv += sample * r[c]
                ch += sample * h[c]
                va += sample * v[c]
                dry[index][i] = sample.x * dryGain[c]
                dry[index + 1][i] = sample.y * dryGain[c]
            }
            // Keep advancing delay lines even after the last send closes.
            var output = SIMD2<Float>.zero
            if bus {
                output = variation.process(va)
                rv += variation.sendOutput * variation.toReverb
                ch += variation.sendOutput * variation.toChorus
            }
            if rev || cho { output += system.process(reverb: rv, chorus: ch) }
            if rev {
                fx[wet][i] = output.x
                fx[wet + 1][i] = output.y
            } else {
                fx[wet][i] += output.x
                fx[wet + 1][i] += output.y
            }
            if cho {
                fx[wet + 2][i] = 0
                fx[wet + 3][i] = 0
            }
        }
    }
}
