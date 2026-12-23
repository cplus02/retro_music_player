// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

@testable import MidiBackends

@Suite struct GSInsertionControlTests {
    private static let caps: BackendCapabilities = [.gsSystemEffects, .nativeSynthParameters, .reverb]

    private static func dt1(_ bytes: [UInt8]) -> [UInt8] {
        [0xF0, 0x41, 0x10, 0x42, 0x12] + bytes + [SysExDecoder.rolandChecksum(of: bytes[...]), 0xF7]
    }

    @Test func controlAddressesSkipReservedByte() {
        let packet = Self.dt1([0x40, 3, 0x19, 13, 99, 95, 0, 0x71, 127, 1])
        #expect(SysExDecoder().decode(packet[...]).events == [
            .gsInsertionParameter(address: 0x19, value: 13),
            .gsInsertionParameter(address: 0x1B, value: 95), .gsInsertionParameter(address: 0x1C, value: 0),
            .gsInsertionParameter(address: 0x1D, value: 0x71), .gsInsertionParameter(address: 0x1E, value: 127),
            .gsInsertionParameter(address: 0x1F, value: 1),
        ])
    }

    @Test func assignedPartsShareLatchedInputsAndSignedDepths() {
        var engine = CompatEngine(profiles: [(.gs, Self.caps, [:]), (.gs, Self.caps, [:])])
        var output = CompatOutput(), arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        func send(_ event: DecodedSysEx) {
            engine.process(.sysEx(port: 0, decoded: event, handle: handle), into: &output)
        }
        func write(_ address: UInt8, _ value: UInt8) {
            send(.gsInsertionParameter(address: address, value: value))
        }
        func midi(_ kind: RawMIDIEvent.Kind, _ a: UInt8, _ b: UInt8 = 0, channel: UInt8 = 0) {
            engine.process(.voice(voice(kind, tick: 0, channel: channel, data1: a, data2: b)), into: &output)
        }
        func fx() -> EffectParameters { engine.portState(port: 0)!.effectParams }
        send(.gsPartInsertion(channel: 0, enabled: true))
        send(.gsPartInsertion(channel: 2, enabled: true))
        write(0x1B, 95); write(0x1D, 95); write(0x1E, 32)
        midi(.controlChange, 95, 111, channel: 1)
        #expect(output.callCount == 0 && fx().insertionControlValues == .zero)
        midi(.controlChange, 95, 65)
        #expect(fx().insertionControlValues == SIMD2(65, 65))
        #expect(fx().insertionOffsets == SIMD2(0, -33))
        #expect(output.callCount == 1 && output.calls[0] == .setEffectParameters(port: 0, params: fx()))
        write(0x1C, 127); write(0x1D, 0x70)
        #expect(fx().insertionOffsets == SIMD2(0, -33))
        midi(.controlChange, 0x70, 25) // CC112 is not channel pressure.
        midi(.polyPressure, 60, 25)
        #expect(fx().insertionControlValues == SIMD2(65, 65))
        midi(.channelPressure, 25, channel: 2)
        #expect(fx().insertionOffsets == SIMD2(65, -12))
        write(3, 33); write(0x17, 20); write(0x1E, 127)
        send(.gsInsertionType(0x0110))
        #expect(fx().insertionOffsets == SIMD2(65, 25))
        #expect(fx().insertionValues[3] == 255 && fx().insertionValues[0x17] == 255)
        #expect(fx().insertionValues[0x1B] == 95 && fx().insertionParts == 5)
        write(0x1B, 0x71); write(0x1D, 0x71); write(0x1C, 0); write(0x1E, 1)
        midi(.pitchBend, 0, 0)
        #expect(fx().insertionOffsets == SIMD2(-128, -128)) // +128 wraps to -128.
        midi(.pitchBend, 127, 63)
        #expect(fx().insertionOffsets == SIMD2(1, 1))
        midi(.pitchBend, 127, 127)
        #expect(fx().insertionOffsets == SIMD2(-127, -127))
        midi(.controlChange, 121, 0)
        #expect(fx().insertionOffsets == SIMD2(-127, -127))
        midi(.pitchBend, 0, 64)
        #expect(fx().insertionOffsets == .zero)
        write(0x1B, 96); write(0x1D, 0)
        midi(.controlChange, 96, 127); midi(.controlChange, 0, 64)
        #expect(fx().insertionControlValues == .zero)
        #expect(engine.portState(port: 1)?.effectParams == .fluidSynthDefault)
        engine.reset(port: 0, standard: .gs, into: &output)
        #expect(fx() == .fluidSynthDefault)
    }

    @Test func firmwareChaseUsesOriginalControllersAndDisplayOnlyDT1() throws {
        var arena = PayloadArena()
        func dt1(_ tick: UInt32, _ bytes: [UInt8]) -> RawMIDIEvent {
            RawMIDIEvent(tick: tick, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
                         payload: .arena(arena.append(Self.dt1(bytes))))
        }
        let raw = [
            dt1(1, [64, 3, 0, 1, 0x73]), dt1(2, [64, 65, 34, 1]),
            dt1(3, [64, 17, 0x21, 57]), dt1(400, [64, 65, 34, 0]),
            voice(.controlChange, tick: 600, channel: 0, data1: 93, data2: 14),
        ]
        let caps: BackendCapabilities = [.rawSysEx, .firmwareSysEx, .nativeSustainPedal]
        let base = CompatEngine(profiles: [(.gs, caps, [:])])
        let routing = makeRouting()
        var budget = MemoryBudget()
        let events = try TrackMerger().merge(tracks: [.init(events: raw, endTick: 1920)], arena: arena, budget: &budget)
        let tempo = TempoMap(events: events, division: .ppq(480), endTick: 1920)
        let frames = try KeyframeIndex.build(events: events, tempoMap: tempo, routing: routing, arena: arena,
                                             baseEngine: base, loop: .disabled, budget: &budget)
        for tick: UInt32 in [700, 500, 200, 700] {
            let state = StateChaser.computeTargetState(atTick: tick, events: events, keyframes: frames,
                routing: routing, arena: arena, baseEngine: base)
            let fx = state.ports[0].channelEffects(0, capabilities: caps)
            #expect(fx.insertionType == (tick < 400 ? 0x0173 : nil))
            #expect(fx.chorusSend == (tick < 400 ? 0 : tick < 600 ? 57 : 14))
            #expect(state.ports[0].channels[0].controllers[93] == (tick < 600 ? 0 : 14))
            let replay = StateChaser.applyEvents(target: state, caps: [caps])
            #expect(!replay.calls.contains { if case .setEffectParameters = $0 { true } else { false } })
        }
    }

    @Test func chaseRetainsPendingDepthAndLastAssignedPart() throws {
        var arena = PayloadArena()
        func dt1(_ tick: UInt32, _ bytes: [UInt8]) -> RawMIDIEvent {
            RawMIDIEvent(tick: tick, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
                         payload: .arena(arena.append(Self.dt1(bytes))))
        }
        let raw = [
            dt1(1, [64, 3, 0, 1, 16]), dt1(2, [64, 65, 34, 1]), dt1(3, [64, 66, 34, 1]),
            dt1(4, [64, 3, 0x1B, 1, 127, 0x70, 127]),
            voice(.controlChange, tick: 10, channel: 1, data1: 1, data2: 60),
            voice(.controlChange, tick: 20, channel: 0, data1: 1, data2: 19),
            voice(.channelPressure, tick: 30, channel: 1, data1: 47),
            dt1(40, [64, 3, 0x1C, 1]),
            voice(.controlChange, tick: 500, channel: 0, data1: 1, data2: 19),
            dt1(960, [64, 0, 127, 0]),
        ]
        let base = CompatEngine(profiles: [(.gs, Self.caps, [:])])
        let routing = makeRouting()
        var budget = MemoryBudget()
        let events = try TrackMerger().merge(tracks: [.init(events: raw, endTick: 1920)], arena: arena, budget: &budget)
        let tempo = TempoMap(events: events, division: .ppq(480), endTick: 1920)
        let frames = try KeyframeIndex.build(events: events, tempoMap: tempo, routing: routing, arena: arena,
                                             baseEngine: base, loop: .disabled, budget: &budget)
        for tick: UInt32 in [720, 480, 1200, 480] {
            let state = StateChaser.computeTargetState(atTick: tick, events: events, keyframes: frames,
                routing: routing, arena: arena, baseEngine: base)
            let fx = state.ports[0].effectParams
            if tick > 960 {
                #expect(fx == .fluidSynthDefault)
            } else {
                #expect(fx.insertionControlValues == SIMD2(19, 47))
                #expect(fx.insertionOffsets == SIMD2(tick < 500 ? 19 : -19, 47))
                #expect(fx.insertionValues[0x1C] == 1)
            }
            let result = StateChaser.applyEvents(target: state, caps: [Self.caps])
            #expect(result.calls.contains(.setEffectParameters(port: 0, params: fx)))
        }
    }

    @Test func authoredValuesAndSpecialSteps() {
        var bytes = SIMD32<UInt8>(repeating: 0xFF)
        bytes[3] = 20; bytes[21] = 110
        GSInsertionControl.apply(0x0111, SIMD2(-50, 40), to: &bytes)
        #expect(bytes[3] == 0 && bytes[21] == 127)
        bytes[5] = 3
        GSInsertionControl.apply(0x0103, SIMD2(-25, 0), to: &bytes)
        #expect(bytes[5] == 3)
        GSInsertionControl.apply(0x0103, SIMD2(-26, 0), to: &bytes)
        #expect(bytes[5] == 2)
        bytes[6] = 1
        GSInsertionControl.apply(0x0170, SIMD2(0, -63), to: &bytes)
        #expect(bytes[6] == 1)
        GSInsertionControl.apply(0x0170, SIMD2(0, -64), to: &bytes)
        #expect(bytes[6] == 0)
        bytes[3] = 64; bytes[7] = 64
        GSInsertionControl.apply(0x0160, SIMD2(127, -128), to: &bytes)
        #expect(bytes[3] == 76 && bytes[7] == 40)
    }

    // Measured with DefaultGSInsertion at 4a6935c3, 32 kHz, in 128-frame blocks.
    // Select each type with CC1=74 / bend=-70 already active, then change both
    // controls live and release. Stereo RMS includes all three 8192-frame sections.
    @Test func allProgramsMatchControlledReference() throws {
        let expected: [(Double, Double)] = [
            (0.109099682, 0.135553079), (0.056122615, 0.044630528), (0.308033182, 0.216897368),
            (0.009042110, 0.009041654), (0.036806052, 0.035073099), (0.017288628, 0.017213807),
            (0.138612979, 0.151164371), (0.080328932, 0.080328782), (0.050809498, 0.055866611),
            (0.142406522, 0.148736717), (0.145968335, 0.150214218), (0.098111240, 0.096668603),
            (0.098111240, 0.116224770), (0.022657244, 0.015630947), (0.010870123, 0.010816588),
            (0.107536312, 0.097848772), (0.136558183, 0.128023389), (0.111390347, 0.113318230),
            (0.121288336, 0.121232318), (0.095038302, 0.093242000), (0.156208514, 0.140583087),
            (0.138835824, 0.141093617), (0.136059525, 0.146602044), (0.117107386, 0.120674727),
            (0.143142608, 0.140913265), (0.128178744, 0.127041790), (0.092158246, 0.102537719),
            (0.122803627, 0.121973790), (0.116291936, 0.113476376), (0.107967563, 0.123006290),
            (0.081760269, 0.117801244), (0.093184352, 0.064000876), (0.037426262, 0.044427998),
            (0.065784487, 0.069886539), (0.017512490, 0.023019940), (0.018309611, 0.023499098),
            (0.017942677, 0.023213356), (0.015255266, 0.020390760), (0.015912377, 0.020747708),
            (0.015232999, 0.020232062), (0.252322224, 0.067686347), (0.314157468, 0.085917500),
            (0.288561523, 0.197025488), (0.083470806, 0.092498193), (0.134783987, 0.133133894),
            (0.085823848, 0.084900939), (0.034854339, 0.035852173), (0.022747829, 0.022760748),
            (0.026309872, 0.026222680), (0.023134470, 0.023134451), (0.027210902, 0.027530695),
            (0.155910432, 0.157284744), (0.007754748, 0.007374379), (0.197967950, 0.194020482),
            (0.081878660, 0.082939302), (0.088572952, 0.106554099), (0.104741261, 0.112762705),
            (0.078720669, 0.086568619), (0.035219236, 0.034959205), (0.035219236, 0.107358767),
            (0.035219236, 0.191832058), (0.035219236, 0.259355298), (0.240588744, 0.107358767),
            (0.240588744, 0.259355298),
        ]
        let codes = GSInsertionReferenceTests.codes
        try #require(codes.count == expected.count)
        let unit = GSInsertion()
        unit.configure(sampleRate: 32_000)
        let frames = 8192
        let dry = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        defer { for b in dry { b.deallocate() } }
        let offsets: [SIMD2<Int8>] = [SIMD2(74, -70), SIMD2(-39, 84), .zero]
        for (index, type) in codes.enumerated() {
            var fx = EffectParameters.fluidSynthDefault
            fx.insertionParts = 1
            fx.insertionType = type
            var left = 0.0, right = 0.0
            for (section, control) in offsets.enumerated() {
                fx.insertionOffsets = control
                unit.update(fx)
                for j in 0..<frames {
                    let i = section * frames + j
                    dry[0][j] = Float((i * 197 + 55) % 1021 - 510) / 2048
                    dry[1][j] = Float((i * 43 + 71) % 503 - 251) / 1024
                }
                unit.process(dry: dry, first: 0, count: frames)
                for j in 0..<frames {
                    let l = Double(dry[0][j]), r = Double(dry[1][j])
                    left += l * l; right += r * r
                }
            }
            let count = Double(frames * offsets.count)
            let l = sqrt(left / count), r = sqrt(right / count)
            let error = max(abs(l - expected[index].0), abs(r - expected[index].1))
            #expect(error < 0.000001, "EFX \(String(type, radix: 16)): L \(l), R \(r)")
        }
    }
}
