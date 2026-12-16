// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat
import MidiEngineCore
import Testing
@testable import MidiBackends

private func eqState(part: UInt8) -> InsertionState {
    var state = InsertionState()
    state.apply(address: 0, value: 0x4D, variation: false)
    state.apply(address: 12, value: part, variation: false)
    return state
}

@Test func insertionEQFrequencyResponseAndChannelIsolation() {
    let slot = InsertionSlot()
    var state = eqState(part: 1)
    state.parameters[0] = 28
    state.parameters[1] = 76
    state.parameters[2] = 40
    state.parameters[3] = 52
    slot.update(state, sampleRate: 48000)
    var l = (0..<4800).map { Float(sin(Double($0) * .pi / 240)) }
    var r = (0..<4800).map { Float(sin(Double($0) * .pi / 3)) }
    let originalL = l, originalR = r
    slot.render(channel: 0, left: &l, right: &r, count: 4800)
    #expect(l == originalL && r == originalR)
    slot.render(channel: 1, left: &l, right: &r, count: 4800)
    func gain(_ samples: [Float]) -> Float {
        sqrt(samples.suffix(2400).reduce(Float(0)) { $0 + $1 * $1 } / 1200)
    }
    #expect(abs(gain(l) - 3.98) < 0.1)
    #expect(abs(gain(r) - 0.251) < 0.02)
}

private final class DelayProbe: StereoInsert {
    var last: Float = 0
    func reset() { last = 0 }
    func configure(_ state: InsertionState, sampleRate: Double) {}
    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count { swap(&last, &left[i]) }
    }
}

@Test func insertionSilentBlockEmitsTailAndReassignmentClearsIt() {
    let slot = InsertionSlot(eq: DelayProbe())
    slot.update(eqState(part: 0), sampleRate: 48000)
    var l: Float = 1, r: Float = 0
    slot.render(channel: 0, left: &l, right: &r, count: 1)
    #expect(l == 0)
    slot.render(channel: 0, left: &l, right: &r, count: 1)
    #expect(l == 1)
    slot.render(channel: 0, left: &l, right: &r, count: 1)
    slot.update(eqState(part: 1), sampleRate: 48000)
    slot.render(channel: 1, left: &l, right: &r, count: 1)
    #expect(l == 0)
}

@Test func insertionSysExChangesRenderedPianoAndOffIsBitExact() throws {
    func audio(_ part: UInt8?) throws -> [Float] {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48000)
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
        let catalogs = try backend.loadSoundFontStack([path])
        let source = try #require(catalogs.keys.first)
        if let part {
            var engine = CompatEngine(profiles: [(standard: .xg, caps: backend.capabilities, catalogs: [:])])
            var arena = PayloadArena()
            var output = CompatOutput()
            for bytes: [UInt8] in [[0, 0x4D, 0, 40, 52, 46, 64], [12, part]] {
                let raw: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 3, 0] + bytes + [0xF7]
                let handle = SysExHandle(slice: arena.append(raw))
                for event in SysExDecoder().decode(raw[...]).events {
                    engine.process(.sysEx(port: 0, decoded: event, handle: handle), into: &output)
                    for i in 0..<output.callCount {
                        if case .setInsertion(let port, let slot, let state) = output.calls[i] {
                            backend.setInsertion(port: port, slot: slot, state: state)
                        }
                    }
                }
            }
        }
        let events: [BackendEvent] = [
            .selectPreset(source: source, bank: 0, program: 0), .noteOn(note: 60, velocity: 100),
        ]
        events.map { TimedBackendEvent(sampleOffset: 0, port: 0, channel: 0, event: $0) }
            .withUnsafeBufferPointer { backend.send($0) }
        var l = [Float](repeating: 0, count: 512), r = l
        var result = [Float]()
        for _ in 0..<12 {
            backend.render(left: &l, right: &r, frameCount: 512)
            result += l
            result += r
        }
        return result
    }
    let baseline = try audio(nil), off = try audio(127), cut = try audio(0)
    let identical = baseline.elementsEqual(off) { $0.bitPattern == $1.bitPattern }
    #expect(identical)
    #expect(cut.allSatisfy { $0.isFinite && abs($0) < 1 })
    func energy(_ x: [Float]) -> Float { x.reduce(0) { $0 + $1 * $1 } }
    #expect(energy(cut) > 0 && energy(cut) < energy(baseline) * 0.6)
}

@Test func insertionThreeBandMonoAndStereoMidGain() {
    let slot = InsertionSlot()
    var state = InsertionState()
    state.apply(address: 0, value: 0x4C, variation: false)
    state.part = 0
    state.parameters[0] = 64
    state.parameters[2] = 76
    state.parameters[4] = 64
    for mode: UInt16 in [0, 1] {
        state.parameters[14] = mode
        slot.update(state, sampleRate: 48000)
        var l = (0..<4800).map { Float(sin(Double($0) * .pi / 24)) }
        var r = [Float](repeating: 0, count: l.count)
        slot.render(channel: 0, left: &l, right: &r, count: 4800)
        let amplitude = sqrt(l.suffix(2400).reduce(Float.zero) { $0 + $1 * $1 } / 1200)
        #expect(abs(amplitude - (mode == 0 ? 1.99 : 3.98)) < 0.02)
        #expect(mode == 0 ? l == r : r.allSatisfy { $0 == 0 })
    }
}

@Test func insertionDrivesRespectMixAndSuppressFoldback() {
    // 11 kHz at 48 kHz: the third harmonic folds onto 15 kHz without filtering.
    let signal = (0..<4800).map { Float(sin(2 * .pi * Double($0) * 11 / 48)) }
    func amplitude(_ samples: [Float], _ khz: Double) -> Double {
        var a = 0.0, b = 0.0
        for i in 2400..<4800 {
            let phase = 2 * Double.pi * Double(i) * khz / 48
            a += Double(samples[i]) * cos(phase)
            b += Double(samples[i]) * sin(phase)
        }
        return hypot(a, b) / 1200
    }
    let slot = InsertionSlot()
    for model: UInt8 in [0x49, 0x4A] {
        var state = InsertionState()
        state.apply(address: 0, value: model, variation: false)
        state.part = 0
        state.parameters[0] = 100
        state.parameters[2] = 64
        state.parameters[3] = 60
        state.parameters[7] = 64
        for mix: UInt16 in [1, 127] {
            state.parameters[9] = mix
            slot.update(state, sampleRate: 48000)
            var l = signal, r = [Float](repeating: 0, count: signal.count)
            slot.render(channel: 0, left: &l, right: &r, count: signal.count)
            if mix == 1 {
                #expect(l == signal && r.allSatisfy { $0 == 0 })
            } else {
                #expect(l == r && l.allSatisfy { $0.isFinite && abs($0) < 1 })
                let fundamental = amplitude(l, 11)
                #expect(fundamental > 0.01)
                #expect(amplitude(l, 15) < fundamental * 0.1)
            }
        }
    }
}

@Test func xgFourIndependentInserts() {
    let slots = (0..<4).map { _ in InsertionSlot() }
    for i in 0..<4 {
        var state = InsertionState()
        state.apply(address: 0, value: [1, 0x41, 5, 0x43][i], variation: false)
        state.part = UInt8(i)
        slots[i].update(state, sampleRate: 48000)
    }
    let input = (0..<2048).map { Float($0 % 97) / 500 }
    for i in 0..<4 {
        var l = input, r = input
        for j in 0..<4 where i != j {
            slots[j].render(channel: UInt8(i), left: &l, right: &r, count: input.count)
        }
        #expect(l == input && r == input)
        slots[i].render(channel: UInt8(i), left: &l, right: &r, count: input.count)
        #expect(l != input)
        slots[i].reset()
        l = input
        r = input
        slots[i].render(channel: UInt8(i), left: &l, right: &r, count: input.count)
        #expect(l == input && r == input)
    }
}

// Exercise the same physical slot repeatedly, including fractional delays and quiet tails.
@Test func xgInsertionModelSweep() {
    let slot = InsertionSlot()
    var count = 0
    for id: UInt16 in 0...0x7f7f {
        guard let m = XGEffectTable.model(id), m.blocks & 8 != 0 else { continue }
        var state = InsertionState()
        state.apply(address: 0, value: UInt8(id >> 8), variation: false)
        state.apply(address: 1, value: UInt8(id & 127), variation: false)
        state.part = 0
        #expect(state.type == id)
        for i in 0..<16 {
            guard let parameter = XGEffectTable.parameter(id, index: i, block: 8) else { continue }
            var probe = state
            let value = parameter.range.upperBound
            if i >= 10 {
                probe.apply(address: UInt8(0x20+i-10), value: UInt8(value), variation: false)
            } else if XGEffectTable.wideInsertion(id) {
                probe.apply(address: UInt8(0x30+2*i), value: UInt8(value >> 7), variation: false)
                probe.apply(address: UInt8(0x31+2*i), value: UInt8(value & 127), variation: false)
            } else {
                probe.apply(address: UInt8(i+2), value: UInt8(value), variation: false)
            }
            #expect(probe.parameters[i] == UInt16(value))
        }
        count += 1
        if id == 0 || id == 0x4000 { continue }
        let frames = [0x15,0x16].contains(id >> 8) ? 32000 : 4096
        let dry = (0..<frames).map { Float(($0 * 37) % 211 - 105)/300 }
        let other = dry.map { -0.3 * $0 }
        func run(_ state: InsertionState) -> [Float] {
            slot.reset()
            slot.update(state, sampleRate: 48000)
            var l = dry, r = other
            slot.render(channel: 0, left: &l, right: &r, count: frames)
            return l + r
        }
        let wet = run(state)
        let name = String(id,radix:16)
        #expect(wet.allSatisfy { $0.isFinite }, "finite \(name)")
        #expect(wet != dry + other, "active \(name)")
        var changed = state
        for i in 0..<16 {
            if let parameter = XGEffectTable.parameter(id,index:i,block:8) {
                let bounds = parameter.range
                changed.parameters[i] = UInt16(Int(state.parameters[i]) == bounds.lowerBound ? bounds.upperBound : bounds.lowerBound)
            }
        }
        let alternate = run(changed)
        #expect(alternate.allSatisfy { $0.isFinite }, "bounds \(name)")
        #expect(wet != alternate, "response \(name)")
        state.enabled = false
        slot.update(state, sampleRate: 48000)
        var l = dry, r = other
        slot.render(channel: 0, left: &l, right: &r, count: frames)
        #expect(l == dry && r == other)
    }
    #expect(count == 118)
}
