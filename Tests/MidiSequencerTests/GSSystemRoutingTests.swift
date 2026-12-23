// SPDX-License-Identifier: GPL-3.0-or-later

import MidiCompat
import Testing

@testable import MidiBackends

@Suite struct GSSystemRoutingTests {
    /// A fresh stereo impulse on part 2. Capture only the two effect returns,
    /// not the dry signal or native FluidSynth effects.
    private func impulse(_ fx: EffectParameters, cc93: UInt8 = 0, cc94: UInt8 = 0,
                         block: Int = 512, reset: Bool = false) -> [Float] {
        let port = GSSystemEffects()
        port.configure(sampleRate: 48_000)
        port.reset(standard: .gs)
        port.update(fx)
        port.send(channel: 1, controller: 93, value: cc93)
        port.send(channel: 1, controller: 94, value: cc94)
        var samples = [Float](repeating: 0, count: 34 * block)
        var result = [Float]()
        samples.withUnsafeMutableBufferPointer { buffer in
            let planes = (0..<34).map { buffer.baseAddress! + $0 * block }
            for offset in stride(from: 0, to: 48_000, by: block) {
                let count = min(block, 48_000 - offset)
                buffer.baseAddress!.update(repeating: 0, count: buffer.count)
                if offset == 0 { planes[2][0] = 0.5; planes[3][0] = 0.5 }
                if reset && offset == block { port.reset(standard: .gs) }
                port.process(dry: planes, first: 0, left: planes[32], right: planes[33], count: count)
                result.append(contentsOf: UnsafeBufferPointer(start: planes[32], count: count))
            }
        }
        return result
    }

    @Test func crossSendsRequireSignalAndSurviveBlockBoundaries() {
        var fx = EffectParameters.fluidSynthDefault
        fx.chorusProgram = 6
        fx.chorusRateHz = 0
        fx.chorusDepthMs = 40
        fx.chorusLevel = 0 // taps to other effects are before the return fader
        fx.gsDelay[0] = 3
        let silence = impulse(fx, cc93: 127)
        #expect(silence.allSatisfy { $0 == 0 })
        fx.gsChorus[7] = 80
        let toDelay = impulse(fx, cc93: 127)
        #expect(toDelay.prefix(6_000).allSatisfy { $0 == 0 })
        #expect(toDelay.contains { abs($0) > 0.01 })
        #expect(toDelay == impulse(fx, cc93: 127, block: 127))
        #expect(impulse(fx, cc93: 127, reset: true) == silence)
        fx.gsChorus[7] = 0
        fx.gsChorus[6] = 96
        let toReverb = impulse(fx, cc93: 127)
        #expect(toReverb.contains { abs($0) > 0.0001 })
        #expect(toReverb != toDelay)
        #expect(impulse(fx) == silence)
        fx.gsChorus[6] = 0
        fx.gsDelay[8] = 0
        fx.gsDelay[10] = 96
        #expect(impulse(fx, cc94: 127).contains { abs($0) > 0.0001 })
        #expect(impulse(fx, cc94: 127, reset: true) == silence)
    }

    @Test func gsReverbPreLPFFiltersCrossSendsOnce() throws {
        var fx = EffectParameters.fluidSynthDefault
        fx.chorusLevel = 0
        fx.gsChorus[6] = 96
        fx.gsDelay[0] = 3
        fx.gsDelay[8] = 0
        fx.gsDelay[10] = 96
        for cc93: UInt8 in [0, 127] {
            let cc94: UInt8 = cc93 == 0 ? 127 : 0
            fx.gsReverbPreLPF = 0
            let plain = impulse(fx, cc93: cc93, cc94: cc94)
            fx.gsReverbPreLPF = 7
            let filtered = impulse(fx, cc93: cc93, cc94: cc94, block: 127)
            let onset = try #require(plain.firstIndex { $0 != 0 })
            // First coefficient at 48 kHz. Applying twice would square this ratio.
            #expect(abs(filtered[onset] / plain[onset] - 5.0 / 47) < 1e-6)
        }
    }

    @Test func gsInsertionUsesFactoryReverbUnlessOverridden() {
        var fx = EffectParameters.fluidSynthDefault
        fx.insertionType = 0x0111
        fx.insertionParts = 2
        let factory = impulse(fx)
        #expect(factory.contains { abs($0) > 0.00001 })
        fx.insertionValues[0x17] = 40
        #expect(impulse(fx) == factory)
        fx.insertionValues[0x17] = 80
        #expect(impulse(fx) != factory)
        fx.insertionValues[0x17] = 0
        #expect(impulse(fx, cc93: 127, cc94: 127).allSatisfy { $0 == 0 })
        for address in 0x17...0x19 {
            fx.insertionValues[address] = 64
            #expect(impulse(fx).contains { abs($0) > 0.00001 })
            fx.insertionValues[address] = 0
        }
    }

    @Test func assignedPartsShareOneProcessorAndUnassignedPartsAreUntouched() {
        var fx = EffectParameters.fluidSynthDefault
        fx.insertionType = 0x0110
        fx.insertionParts = 0b101
        let unit = GSInsertion()
        unit.configure(sampleRate: 48_000)
        let count = 1024
        var storage = [Float](repeating: 0, count: 6 * count)
        storage.withUnsafeMutableBufferPointer { buffer in
            let planes = (0..<6).map { buffer.baseAddress! + $0 * count }
            func setup() {
                buffer.baseAddress!.update(repeating: 0, count: buffer.count)
                planes[0][0] = 0.25
                planes[1][0] = 0.5
                planes[2][0] = -0.125
                planes[4][0] = 0.25
            }
            setup()
            unit.update(fx)
            unit.process(dry: planes, first: 0, count: count)
            #expect(planes[2][0] == -0.125 && planes[4][0] == 0)
            let drive = GSDrive()
            drive.configure(sampleRate: 48_000)
            drive.setType(0x0110)
            var matches = true
            for i in 0..<count {
                let sample: Float = i == 0 ? 0.5 : 0
                let expected = drive.process(left: sample, right: sample)
                matches = matches && expected.left == planes[0][i] && expected.right == planes[1][i]
            }
            #expect(matches)
            setup()
            fx.insertionType = 0x7F7F
            unit.update(fx)
            unit.process(dry: planes, first: 0, count: count)
            #expect(planes[0][0] == 0.25 && planes[4][0] == 0.25)
        }
    }
}
