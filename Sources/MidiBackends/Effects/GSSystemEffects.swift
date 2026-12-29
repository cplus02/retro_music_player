// SPDX-License-Identifier: GPL-3.0-or-later

import MidiCompat
import MidiEngineCore

/// Per-port system effects. CC93 replacements and CC94 have independent
/// inputs, state and tails. Both return before the MIDI master volume.
final class GSSystemEffects {
    private let eq = GSEqualizer()
    let insertion = GSInsertion()
    private let crossReverb = PortEffectsUnit()
    private var crossInput = [Float]()
    private var crossL = [Float]()
    private var crossR = [Float]()
    private var crossStarted = false
    private var chorusToReverb: Float = 0
    private var chorusToDelay: Float = 0
    private(set) var chorusCC = SIMD16<UInt8>.zero
    private(set) var delayCC = SIMD16<UInt8>.zero
    // Per-part sends replaced by the voice-weighted stereo taps (1/2/4 = CC91/93/94).
    var drumSends = SIMD16<UInt8>.zero
    func hasDrumSend(_ mask: UInt8) -> Bool { (drumSends & mask) != .zero }
    private let chorus = GSChorusUnit()
    private let delay = GSSystemDelayUnit()
    private var chorusSends = SIMD16<Float>.zero
    private var delaySends = SIMD16<Float>.zero
    private var delayParameters = SIMD16<UInt8>(repeating: 0xFF)
    private var gsMode = false
    // Direct part/drum sends only. SC-88Pro wet/dry ratios are ~2.87 dB
    // above 1.2 (chorus.ts, PC 115, CC 32/64). Never boost a cross-send twice.
    private var directSendGain: Float { gsMode ? 1.67 : 1.2 }
    private var chorusStarted = false
    private var delayStarted = false
    private var replaceChorus = false
    private var chorusLevel: Float = 1
    private(set) var directReverbGain: Float = 1

    /// Frames this unit can process in one call (the FluidSynth host feeds it
    /// the synth's own block, which is one device block today).
    var bufferCapacity: Int { crossInput.count }

    func configure(sampleRate: Double) {
        // Must cover a full internal block. Buffer sizing used to assume 4096
        // while an oversampling tier handed us 8192 (2026-12-29 crash), so this
        // follows the backend's block size instead of a constant.
        let count = FluidSynthBackend.bufferFrames
        crossInput = [Float](repeating: 0, count: count)
        crossL = [Float](repeating: 0, count: count)
        crossR = [Float](repeating: 0, count: count)
        crossReverb.configure(sampleRate: sampleRate, maxBlockFrames: count)
        insertion.configure(sampleRate: sampleRate)
        eq.configure(sampleRate: sampleRate)
        chorus.configure(sampleRate: sampleRate)
        delay.configure(sampleRate: sampleRate)
        reset(standard: .gm1)
    }

    func reset(standard: MIDIStandard) {
        gsMode = standard == .gs
        chorusStarted = false
        delayStarted = false
        chorusSends = .zero
        delaySends = .zero
        chorusCC = .zero
        delayCC = .zero
        drumSends = .zero
        crossStarted = false
        crossReverb.reset()
        crossReverb.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        insertion.reset()
        eq.reset()
        chorus.reset()
        delay.reset()
        update(.fluidSynthDefault)
    }

    func send(channel: Int, controller: UInt8, value: UInt8) {
        guard (0..<16).contains(channel) else { return }
        if controller == 93 {
            chorusCC[channel] = value
            chorusSends[channel] = Float(value) * directSendGain / 127
            if value > 0 { chorusStarted = true }
        }
        // CC94 in XG is a Variation send, not a GS Delay send.
        if controller == 94 { delayCC[channel] = value }
        if controller == 94 && gsMode {
            delaySends[channel] = Float(value) * directSendGain / 127
            if value > 0 { delayStarted = true }
        }
    }

    func update(_ params: EffectParameters) {
        insertion.update(params, gsMode: gsMode)
        directReverbGain = params.gsReverbDelay ? directSendGain : 1
        let parts = insertion.parts
        let eqParts = insertion.sendEQ ? params.gsEQParts | parts : params.gsEQParts & ~parts
        eq.update(params.gsEQ, parts: eqParts)
        var cross = params
        cross.chorusLevel = 0
        cross.delayLevel = 0
        crossReverb.updateParameters(cross)
        let controls = params.gsChorus
        func sendGain(_ index: Int) -> Float { controls[index] < 128 ? Float(controls[index]) / 128 : 0 }
        chorusToReverb = sendGain(6)
        chorusToDelay = sendGain(7)
        if chorusToDelay > 0 || insertion.delay > 0 { delayStarted = true }
        // SC-88Pro chorus 0...3 peaks at ~15–22 ms, unlike the native
        // FluidSynth taps. Retain the native path for non-GS standards.
        if insertion.chorus > 0 { chorusStarted = true }
        replaceChorus = gsMode || (4...7).contains(params.chorusProgram) || insertion.chorus > 0
            || controls[0] <= 7 || controls[2] < 128 || controls[3] < 128
            || chorusToReverb > 0 || chorusToDelay > 0
        chorusLevel = params.chorusLevel
        let preset = Int(min(3, params.chorusProgram))
        let defaults = SIMD4<UInt8>(0, 5, 8, 16)
        let feedback = replaceChorus && params.chorusProgram < 4 && controls[2] == 0xFF
            ? defaults[preset] : controls[2]
        // Native FluidSynth defaults are not the GS modulation table. When a
        // native program needs a custom bus, start from its GS macro unless
        // the song actually supplied a rate/depth override.
        let custom = params.chorusProgram >= 4
        chorus.setMacro(params.chorusProgram,
                        rateHz: custom || controls[4] < 128 ? params.chorusRateHz : nil,
                        depthMs: custom || controls[5] < 128 ? params.chorusDepthMs : nil,
                        feedback: feedback, delay: controls[3], preLPF: controls[0], soundCanvas: gsMode)
        let values = params.gsDelay
        guard values != delayParameters else { return }
        // A new macro restores its preset. An unrelated level change must
        // not reset the LPF, discard a tail or reinitialize other controls.
        let reload = values[0] != delayParameters[0] || (1...10).contains {
            values[$0] == 0xFF && delayParameters[$0] != 0xFF
        }
        if reload { delay.setMacro(values[0] == 0xFF ? 0 : values[0], soundCanvas: gsMode) }
        for index in 1...10 where values[index] != 0xFF && (reload || values[index] != delayParameters[index]) {
            delay.setParameter(0x50 + UInt8(index), value: values[index])
        }
        delayParameters = values
    }

    func process(dry: [UnsafeMutablePointer<Float>], first: Int, drumBus: Int = 0,
                 left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        insertion.process(dry: dry, first: first, count: count)
        defer { eq.process(dry: dry, first: first, count: count) }
        // Once started, keep advancing tails even when the send drops to zero.
        let runChorus = replaceChorus && (!gsMode || chorusStarted)
        guard runChorus || delayStarted || insertion.reverb > 0 || crossStarted else { return }
        var hasCrossInput = false
        let drumChorus = runChorus && hasDrumSend(2)
        let drumDelay = gsMode && hasDrumSend(4)
        var ordinaryChorus = chorusSends
        var ordinaryDelay = delaySends
        if drumChorus || drumDelay {
            for c in 0..<16 {
                if drumSends[c] & 2 != 0 { ordinaryChorus[c] = 0 }
                if drumSends[c] & 4 != 0 { ordinaryDelay[c] = 0 }
            }
        }
        for frame in 0..<count {
            crossInput[frame] = 0
            if insertion.reverb > 0 {
                let output = (first + insertion.parts.trailingZeroBitCount) * 2
                crossInput[frame] = (dry[output][frame] + dry[output + 1][frame]) * 0.5 * insertion.reverb
            }
            var chorusInput = drumChorus
                ? SIMD2(dry[drumBus + 2][frame], dry[drumBus + 3][frame]) * directSendGain : .zero
            var delayInput = drumDelay
                ? SIMD2(dry[drumBus + 4][frame], dry[drumBus + 5][frame]) * directSendGain : .zero
            for c in 0..<16 {
                let assigned = insertion.parts & (1 << c) != 0
                let gain = runChorus ? (assigned ? insertion.chorus : ordinaryChorus[c]) : 0
                let delayGain = assigned ? insertion.delay : ordinaryDelay[c]
                if gain == 0 && delayGain == 0 { continue }
                let offset = (first + c) * 2
                let sample = SIMD2(dry[offset][frame], dry[offset + 1][frame])
                chorusInput += sample * gain
                delayInput += sample * delayGain
            }
            if runChorus {
                let wet = chorus.process(left: chorusInput.x, right: chorusInput.y)
                let combined = wet.left + wet.right
                crossInput[frame] += combined * chorusToReverb
                delayInput += SIMD2<Float>(repeating: combined * chorusToDelay)
                left[frame] = wet.left * chorusLevel
                right[frame] = wet.right * chorusLevel
            }
            if delayStarted {
                let echo = delay.process(left: delayInput.x, right: delayInput.y)
                left[frame] += echo.left
                right[frame] += echo.right
                crossInput[frame] += delay.reverbOutput
            }
            hasCrossInput = hasCrossInput || crossInput[frame] != 0
        }
        // Only explicit effect-to-effect routing reaches this wet-only input.
        // The native group doesn't accept external audio; don't replace direct CC91.
        if hasCrossInput {
            crossStarted = true
            crossInput.withUnsafeBufferPointer { input in
                crossReverb.addChannelDry(channel: 0, left: input.baseAddress!, right: input.baseAddress!,
                                           count: count, sendOnly: true)
            }
        }
        guard crossStarted else { return }
        crossL.withUnsafeMutableBufferPointer { l in
            crossR.withUnsafeMutableBufferPointer { r in
                crossReverb.mix(intoLeft: l.baseAddress!, intoRight: r.baseAddress!, count: count)
            }
        }
        for i in 0..<count {
            left[i] += crossL[i]
            right[i] += crossR[i]
        }
    }
}
