// SPDX-License-Identifier: GPL-3.0-or-later

import MidiCompat
import Testing

@Suite struct EffectMacroMapperTests {
    private let mapper = EffectMacroMapper()

    @Test func gsReverbPreLPFIsPresetOnlyByGSMacros() {
        let base = EffectParameters.fluidSynthDefault
        #expect(base.gsReverbPreLPF == 0 && EffectParameters.powerOnDefault.gsReverbPreLPF == 0)
        let custom = mapper.apply(.gsReverbPreLPF(7), onto: base).0
        #expect(custom.gsReverbPreLPF == 7)
        #expect(mapper.apply(.gsReverbPreLPF(8), onto: custom).0 == custom)
        #expect(mapper.apply(.gsReverbPreLPF(0), onto: custom).0 == base)
        let presets: [UInt8] = [3, 4, 0, 4, 0, 0, 0, 0]
        for type: UInt8 in 0...7 {
            #expect(mapper.apply(.gsReverbMacro(type), onto: custom).0.gsReverbPreLPF == presets[Int(type)])
            #expect(mapper.apply(.gsReverbCharacter(type), onto: custom).0.gsReverbPreLPF == 7)
        }
        #expect(mapper.apply(.gm2ReverbType(3), onto: base).0.gsReverbPreLPF == 0)
    }

    @Test func gsDelayCharacterSelectsAlgorithmWithoutResettingFeedback() {
        let base = EffectParameters.powerOnDefault
        #expect(!base.reverbDelayPanning && !EffectParameters.fluidSynthDefault.reverbDelayPanning)
        let delay = mapper.apply(.gsReverbMacro(6), onto: base).0
        #expect(delay.reverbType == .delay && !delay.reverbDelayPanning && delay.gsReverbDelay)
        #expect(delay.reverbDelayTimeMs == 112.40625 && delay.gsReverbTime == 32)
        #expect(abs(delay.reverbDelayFeedback + 0.30753968) < 1e-7)
        let adjusted = mapper.apply(.gsReverbDelayFeedback(0), onto: delay).0
        let panning = mapper.apply(.gsReverbCharacter(7), onto: adjusted).0
        #expect(panning.reverbType == .delay && panning.reverbDelayPanning)
        #expect(panning.reverbDelayTimeMs == 112.40625 && panning.reverbDelayFeedback == 0)
        #expect(mapper.apply(.gsReverbCharacter(6), onto: panning).0 == adjusted)
        let preset = mapper.apply(.gsReverbMacro(7), onto: adjusted).0
        #expect(preset.reverbDelayPanning && preset.gsReverbTime == 64)
        #expect(preset.reverbDelayTimeMs == 224.40625)
        #expect(abs(preset.reverbDelayFeedback + 0.24603175) < 1e-7)
        #expect(mapper.apply(.gsReverbMacro(6), onto: preset).0 == delay)
        for event: EffectMacroEvent in [
            .gsReverbMacro(4), .gsReverbCharacter(5), .gm2ReverbType(8),
        ] {
            let next = mapper.apply(event, onto: preset).0
            #expect(next.reverbType != .delay && !next.reverbDelayPanning && !next.gsReverbDelay)
        }
    }

    @Test func gsDelayRegistersSurviveCharacterButMacroRestoresDefaults() {
        var fx = EffectParameters.fluidSynthDefault
        for event: EffectMacroEvent in [
            .gsReverbTime(0), .gsReverbDelayFeedback(64), .gsReverbLevel(127), .gsReverbCharacter(7),
        ] {
            fx = mapper.apply(event, onto: fx).0
        }
        #expect(fx.reverbLevel == 127.0 / 64 && fx.reverbDelayTimeMs == 0.40625)
        #expect(abs(fx.reverbDelayFeedback + 0.49206349) < 1e-7)
        fx = mapper.apply(.gsReverbTime(127), onto: fx).0
        #expect(fx.reverbDelayTimeMs == 444.90625)
        let limit = mapper.apply(.gsReverbDelayFeedback(95), onto: fx).0
        fx = mapper.apply(.gsReverbDelayFeedback(127), onto: fx).0
        #expect(fx.reverbDelayFeedback == limit.reverbDelayFeedback)
        #expect(abs(fx.reverbDelayFeedback + 0.73040675) < 1e-7)
        fx = mapper.apply(.gsReverbMacro(6), onto: fx).0
        #expect(fx.reverbLevel == 1 && fx.gsReverbFeedback == 40 && fx.gsReverbTime == 32)
        #expect(fx.delayTimeMs == 0 && fx.delayFeedback == 0 && fx.delayLevel == 0)
    }

    @Test func undefinedTypesLeaveAllEffectsUntouched() {
        let base = mapper.apply(.gsReverbMacro(7), onto: .powerOnDefault).0
        let undefined: [EffectMacroEvent] = [
            .gm2ChorusType(6), .gm2ChorusType(7), .gm2ChorusType(127),
            .gm2ReverbType(5), .gm2ReverbType(6), .gm2ReverbType(7), .gm2ReverbType(127),
            .gsReverbMacro(8), .gsReverbCharacter(8),
        ]
        for event in undefined {
            let (next, diagnostic) = mapper.apply(event, onto: base)
            #expect(next == base && diagnostic == nil)
        }
        // GS still defines both chorus delays, and GM2 still includes Flanger.
        for type: UInt8 in [6, 7] {
            let gs = mapper.apply(.gsChorusMacro(type), onto: base).0
            #expect(gs != base)
        }
        #expect(mapper.apply(.gm2ChorusType(5), onto: base).0.chorusRateHz == 0.5)
    }
}
