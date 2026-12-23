// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import MidiCompat
import Testing

@testable import MidiBackends

@Suite struct GSSystemCalibrationTests {
    @Test func conventionalChorusNeedsASendAndOnlyReplacesGS() {
        let port = GSSystemEffects()
        port.configure(sampleRate: 32_000)
        let count = 1024
        var samples = [Float](repeating: 0, count: 34 * count)
        samples.withUnsafeMutableBufferPointer { buffer in
            let planes = (0..<34).map { buffer.baseAddress! + $0 * count }
            func render() {
                planes[0][0] = 1
                planes[1][0] = 1
                planes[32][0] = 0.25 // Native return sentinel.
                port.process(dry: planes, first: 0, left: planes[32], right: planes[33], count: count)
            }
            port.reset(standard: .gm2)
            port.send(channel: 0, controller: 93, value: 127)
            render()
            #expect(planes[32][0] == 0.25)
            port.reset(standard: .gs)
            port.send(channel: 0, controller: 93, value: 0)
            render()
            #expect(planes[32][0] == 0.25)
            var fx = EffectParameters.fluidSynthDefault
            for macro in UInt8(0)...3 {
                fx.chorusProgram = macro
                RTAllocHook_begin()
                port.update(fx)
                port.send(channel: 0, controller: 93, value: 64)
                render()
                let allocations = RTAllocHook_end()
                #expect(RTAllocHook_patchedSlots() > 0)
                #expect(allocations == 0)
                let left = UnsafeBufferPointer(start: planes[32], count: count)
                let first = left.firstIndex { $0 != 0 } ?? -1
                let base = [672, 480, 480, 384][Int(macro)]
                #expect((base...base + 100).contains(first))
                #expect(left.max()! > 0.4)
            }
        }
    }

    @Test func directDelayAndReverbEchoUseTheSameSingleGSBoost() {
        let port = GSSystemEffects()
        port.configure(sampleRate: 8_000)
        port.reset(standard: .gs)
        var fx = EffectParameters.fluidSynthDefault
        #expect(port.directReverbGain == 1)
        fx.gsReverbDelay = true
        port.update(fx)
        #expect(port.directReverbGain == 1.67)
        port.send(channel: 0, controller: 94, value: 127)
        let count = 2800
        var samples = [Float](repeating: 0, count: 34 * count)
        samples.withUnsafeMutableBufferPointer { buffer in
            let planes = (0..<34).map { buffer.baseAddress! + $0 * count }
            planes[0][0] = 1
            port.process(dry: planes, first: 0, left: planes[32], right: planes[33], count: count)
            // One-sided impulse, 340 ms; DSP-only amplitude from GSSystemDelayUnitTests.
            #expect(abs(planes[32][2720] - 0.49225074 * 1.67) < 1e-6)
        }
    }
}
