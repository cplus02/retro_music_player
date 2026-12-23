// SPDX-License-Identifier: GPL-3.0-or-later
import MidiBackends
import MidiCompat
import Testing

@Suite struct GSPlateCalibrationTests {
    @Test func onlyGSMacroFiveSelectsCalibratedPlate() {
        let mapper = EffectMacroMapper()
        let plate = mapper.apply(.gsReverbMacro(5), onto: .fluidSynthDefault).0
        #expect(plate.gsPlateMacro && plate.gsReverbLevel == 64 && plate.reverbLevel == 1)
        #expect(mapper.apply(.gsReverbCharacter(5), onto: plate).0.gsPlateMacro)
        #expect(!mapper.apply(.gsReverbCharacter(5), onto: .fluidSynthDefault).0.gsPlateMacro)
        #expect(!mapper.apply(.gm2ReverbType(8), onto: plate).0.gsPlateMacro)
        for macro in UInt8(0)...7 where macro != 5 {
            #expect(!mapper.apply(.gsReverbMacro(macro), onto: plate).0.gsPlateMacro)
            #expect(!mapper.apply(.gsReverbCharacter(macro), onto: plate).0.gsPlateMacro)
        }
    }

    @Test func liveLevelAndTimeWritesPreservePlateTrim() throws {
        let mapper = EffectMacroMapper()
        func impulse(_ event: EffectMacroEvent, level: UInt8) -> [Float] {
            let unit = PortEffectsUnit()
            unit.configure(sampleRate: 48_000, maxBlockFrames: 2048)
            var fx = mapper.apply(event, onto: .fluidSynthDefault).0
            unit.snapParameters(fx)
            unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
            var left = [Float](repeating: 0, count: 2048)
            var right = left
            unit.mix(intoLeft: &left, intoRight: &right, count: 2048)
            for change in [EffectMacroEvent.gsReverbLevel(0), .gsReverbTime(80), .gsReverbPreLPF(2), .gsReverbLevel(level)] {
                fx = mapper.apply(change, onto: fx).0
                unit.updateParameters(fx)
            }
            var input: Float = 1
            withUnsafePointer(to: &input) {
                unit.addChannelDry(channel: 0, left: $0, right: $0, count: 1)
            }
            unit.mix(intoLeft: &left, intoRight: &right, count: 2048)
            #expect(left[0] == 1 && right[0] == 1)
            return left
        }
        let reference = impulse(.gm2ReverbType(8), level: 64)
        let tap = try #require(reference.indices.dropFirst().first { reference[$0] != 0 })
        for level: UInt8 in [32, 64] {
            let plate = impulse(.gsReverbMacro(5), level: level)
            #expect(abs(plate[tap] / reference[tap] - 0.23 * Float(level) / 64) < 1e-6)
        }
    }
}
