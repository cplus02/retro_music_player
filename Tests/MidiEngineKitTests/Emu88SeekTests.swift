// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore
@testable import MidiEngineKit
import MidiSequencer
import Testing

@Suite struct Emu88SeekTests {
    @Test func originalOrderAndExclusiveCursorWithoutNotesOrDefaults() throws {
        func voice(_ kind: RawMIDIEvent.Kind, _ a: UInt8, _ b: UInt8, tick: UInt32 = 1) -> ScheduledEvent {
            let event = RawMIDIEvent(
                tick: tick, kind: kind, channel: 3, port: 1, data1: a, data2: b,
                payload: .inlineValue(value: 0, length: 0))
            return ScheduledEvent(tick: tick, input: .voice(event))
        }
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append(RuntimeSMF.gsReset()))
        let reset = CompatInput.sysEx(port: 0, decoded: .reset(.gs), handle: handle)
        let stream: [ScheduledEvent] = [
            ScheduledEvent(tick: 0, input: reset, syntheticReset: true),
            ScheduledEvent(tick: 0, input: reset),  // preloaded
            voice(.controlChange, 0, 8), voice(.programChange, 42, 0),
            voice(.noteOn, 60, 100),
            ScheduledEvent(tick: 1, input: reset, firmwarePacket: handle),
            ScheduledEvent(tick: 1, input: reset),  // another decoded item of the same packet
            voice(.controlChange, 64, 127), voice(.pitchBend, 1, 65),
            voice(.channelPressure, 22, 0), voice(.polyPressure, 60, 23),
            voice(.noteOff, 60, 0), voice(.programChange, 11, 0, tick: 2),
            ScheduledEvent(tick: 2, input: .sysExRaw(port: 0, handle: handle), firmwarePacket: handle),
        ]
        func messages(before tick: UInt32) throws -> [UInt32] {
            var result: [UInt32] = []
            try Emu88Backend.visitRestoreMessages(stream, before: tick) { packed, port, length in
                #expect(port == 1)
                let status = packed & 0xf0
                #expect(length == (status == 0xc0 || status == 0xd0 ? 2 : 3))
                result.append(packed)
            } packet: { value, port in
                #expect(port == 0)
                #expect(value == handle)
                result.append(0xf0)
            }
            return result
        }
        let prefix: [UInt32] = [0x0800b3, 0x2ac3, 0xf0, 0x7f40b3, 0x4101e3, 0x16d3, 0x173ca3]
        #expect(try messages(before: 0).isEmpty)
        #expect(try messages(before: 1).isEmpty)
        #expect(try messages(before: 2) == prefix)
        #expect(try messages(before: 3) == prefix + [0x0bc3, 0xf0])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"] != nil))
    func seekAndRewindReplaceTheDeviceWithoutChangingModel() async throws {
        let url = try longNoteSMF(program: 40, extra: [
            (120, RuntimeSMF.sysEx(RuntimeSMF.gsReset())), (240, [0xb0, 64, 127]),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let profile = SoundFontProfile(defaultStack: [RuntimePaths.generalUser], isDefaultStack: true)
        let engine = MIDIPlayerEngine(soundFontProfile: profile, startAudio: false)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url)
        let original = try #require(await engine.liveFirstBackend() as? Emu88Backend)
        try await engine.seek(segment: 0, tick: 480)
        let sought = try #require(await engine.liveFirstBackend() as? Emu88Backend)
        #expect(sought !== original)
        #expect(sought.displayName == original.displayName)
        try await engine.stop()
        let rewound = try #require(await engine.liveFirstBackend() as? Emu88Backend)
        #expect(rewound !== sought)
        #expect(rewound.displayName == original.displayName)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"] != nil))
    func type2HandoffSeekAndStopDoNotShareAThirtySecondHistoryLimit() async throws {
        // Either prefix alone exceeds 30 seconds of MIDI wire + firmware time.
        // Segment 0's setup must not disqualify SC when switching in segment 1.
        let reset = RuntimeSMF.sysEx(RuntimeSMF.gsReset())
        var first: [(tick: UInt32, bytes: [UInt8])] = Array(repeating: (0, reset), count: 150)
        first += [(1, [0x90, 60, 100]), (480, [0x80, 60, 0])]
        var second: [(tick: UInt32, bytes: [UInt8])] = [(0, [0x90, 60, 100])]
        for tick in 1...32_000 {
            second.append((UInt32(tick), [0xb0, 11, UInt8(tick & 127)]))
        }
        second.append((33_000, [0x80, 60, 0]))
        let data = RuntimeSMF.file(tracks: [RuntimeSMF.track(first), RuntimeSMF.track(second)], format: 2)
        let url = try writeRuntimeTemp(data, name: "sc-type2-long", ext: "mid")
        defer { try? FileManager.default.removeItem(at: url) }
        let profile = SoundFontProfile(defaultStack: [RuntimePaths.generalUser], isDefaultStack: true)
        let engine = MIDIPlayerEngine(soundFontProfile: profile, startAudio: false)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        var options = LoadOptions(backend: .fixed(.ymf262))
        options.sequenceMode = .concatenate
        try await engine.load(url: url, options: options)
        try await engine.seek(segment: 1, tick: 1)
        try await engine.setBackend(.automatic)
        try #require(await engine.liveBackendID() == .emu88)
        try await engine.seek(segment: 1, tick: 32_001)
        try await engine.stop()
        #expect(await engine.liveBackendID() == .emu88)
    }
}
