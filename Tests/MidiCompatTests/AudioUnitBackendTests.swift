// SPDX-License-Identifier: GPL-3.0-or-later
// E24: AudioUnit backend acceptance (ENGINE_SPEC §7.2 item 5, §9.2).
//
// All acoustic tests run against the system Apple DLSMusicDevice (always
// present on macOS). Both MIDI paths are covered: the default EventList
// (UMP) path and, via the preferLegacyMIDI seam, the raw-bytes path.

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func auTimed(
    _ event: BackendEvent, channel: UInt8 = 0, offset: Int32 = 0
) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: offset, port: 0, channel: channel, event: event)
}

private func auSend(_ backend: AudioUnitBackend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func auSelect(
    _ backend: AudioUnitBackend, program: UInt8, channel: UInt8 = 0, bankMSB: UInt8 = 0
) {
    auSend(
        backend,
        [
            auTimed(.controlChange(controller: 0, value: bankMSB), channel: channel),
            auTimed(.controlChange(controller: 32, value: 0), channel: channel),
            auTimed(.programChange(program), channel: channel),
        ]
    )
}

private func auRender(
    _ backend: AudioUnitBackend, seconds: Double, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    let frames = Int(48_000 * seconds)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    var done = 0
    while done < frames {
        let n = min(blockSize, frames - done)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done,
                    frameCount: n
                )
            }
        }
        done += n
    }
    return (l, r)
}

private func auRenderOne(
    _ backend: AudioUnitBackend, frames: Int
) -> (l: [Float], r: [Float]) {
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            backend.render(
                left: lp.baseAddress!, right: rp.baseAddress!, frameCount: frames
            )
        }
    }
    return (l, r)
}

private func auRMS(_ s: [Float]) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func auWindowRMS(_ s: [Float], from: Int, to: Int) -> Float {
    let lo = max(0, min(s.count, from))
    let hi = max(lo, min(s.count, to))
    guard hi > lo else { return 0 }
    var sum: Float = 0
    for i in lo..<hi { sum += s[i] * s[i] }
    return (sum / Float(hi - lo)).squareRoot()
}

/// Normalized PCM similarity distinguishes instruments without depending on
/// the exact gain or samples in the system sound bank.
private func auSimilarity(_ a: [Float], _ b: [Float]) -> Float {
    var dot: Float = 0
    var energyA: Float = 0
    var energyB: Float = 0
    for (x, y) in zip(a, b) {
        dot += x * y
        energyA += x * x
        energyB += y * y
    }
    let scale = (energyA * energyB).squareRoot()
    return scale > 0 ? dot / scale : 0
}

@Suite(.serialized) struct AudioUnitBackendTests {
    @Test func enumeratorFindsDLSMusicDevice() {
        let devices = AudioUnitEnumerator.musicDevices()
        print("E24 devices=\(devices.map(\.name))")
        #expect(!devices.isEmpty)
        let dls = AudioUnitEnumerator.defaultDLSMusicDevice()
        #expect(dls != nil)
        #expect(dls?.manufacturerName == "Apple")
        #expect(AudioUnitEnumerator.resolve(.default) == dls)
        #expect(
            AudioUnitEnumerator.resolve(.nameContains("dlsmusicdevice")) == dls
        )
        #expect(
            AudioUnitEnumerator.resolve(.nameContains("definitely-not-a-unit-xyz"))
                == nil
        )
        if let dls {
            #expect(
                AudioUnitEnumerator.resolve(
                    .component(
                        type: dls.type, subtype: dls.subtype,
                        manufacturer: dls.manufacturer
                    )) == dls
            )
        }
    }

    @Test func capabilitiesAndSelectionErrors() throws {
        let backend = AudioUnitBackend()
        #expect(backend.capabilities == [.masterVolume, .sampleAccurate])
        #expect(backend.supportedPortCount == 1)
        #expect(!backend.capabilities.contains(.presetSelection))
        // Unmatchable selection fails loudly, never silently.
        let bad = AudioUnitBackend(
            selection: .nameContains("definitely-not-a-unit-xyz")
        )
        do {
            try bad.configure(sampleRate: 48_000)
            Issue.record("unmatchable AU selection must throw")
        } catch {
            #expect(error is EngineError)
        }
        // Non-48 kHz refused (the engine graph is fixed-rate).
        do {
            try backend.configure(sampleRate: 44_100)
            Issue.record("non-48k configure must throw")
        } catch {
            #expect(error is EngineError)
        }
    }

    @Test func eventListPathLoadsAndSounds() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        print("E24 midiPath=\(backend.midiPathForTesting())")
        // DLS exposes both MIDI blocks today, so the default path is the
        // UMP event list (ticket order). Fail loudly if Apple changes DLS.
        #expect(backend.midiPathForTesting() == "eventList")
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100))])
        let out = auRender(backend, seconds: 0.5)
        let rms = auRMS(out.l)
        let peak = out.l.reduce(0) { max($0, abs($1)) }
        print("E24 dls rms=\(rms) peak=\(peak)")
        #expect(rms > 0.005 && peak > 0.02)
        #expect(peak <= 1.0)
        #expect(backend.peak(port: 0, channel: 0).l > 0)
        #expect(backend.peak(port: 0, channel: 5) == (0, 0))
        auAllOff(backend)
    }

    @Test func legacyEventPathSounds() throws {
        let backend = AudioUnitBackend(preferLegacyMIDI: true)
        try backend.configure(sampleRate: 48_000)
        #expect(backend.midiPathForTesting() == "legacyEvent")
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        auSend(backend, [auTimed(.noteOn(note: 64, velocity: 100))])
        let rms = auRMS(auRender(backend, seconds: 0.5).l)
        print("E24 legacy rms=\(rms)")
        #expect(rms > 0.005)
        auAllOff(backend)
    }

    @Test func sampleOffsetSchedulesPrecisely() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        // Flush the setup (PC) through so the measured block starts clean.
        _ = auRenderOne(backend, frames: 512)
        let baseBefore = backend.renderSampleTimeForTesting()
        // One noteOn 256 samples into a single 512-frame render (.sampleAccurate
        // keeps the offset; a benthic backend would sound it at frame 0).
        auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100), offset: 256)])
        let out = auRenderOne(backend, frames: 512).l
        let baseAfter = backend.renderSampleTimeForTesting()
        #expect(baseAfter - baseBefore == 512)  // sample clock advances exactly
        let pre = auWindowRMS(out, from: 0, to: 240)
        let post = auWindowRMS(out, from: 270, to: 511)
        print(
            "E24 onset pre=\(pre) post=\(post) frame240=\(out[240]) frame260=\(out[260])"
        )
        #expect(pre < 0.002)  // silence before the scheduled offset
        #expect(post > 0.005)  // sounding right after it
        auAllOff(backend)
    }

    /// Seek-back Chase on a never-selected channel (StateChaser `.none`):
    /// CC0=0, CC32=0, Program 0 returns a channel that a later song part
    /// switched to another timbre to the default voice.
    @Test func chaseNeverSelectedRestoresDefaultProgram() throws {
        func note(_ prepare: (AudioUnitBackend) -> Void) throws -> [Float] {
            let backend = AudioUnitBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .gm1)
            prepare(backend)
            auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100))])
            let out = auRender(backend, seconds: 0.5).l
            auAllOff(backend)
            return out
        }
        let fresh = try note { auSelect($0, program: 0) }
        let switched = try note { auSelect($0, program: 40) }
        let chased = try note { backend in
            auSelect(backend, program: 40)
            auSend(
                backend,
                [
                    auTimed(.controlChange(controller: 0, value: 0)),
                    auTimed(.controlChange(controller: 32, value: 0)),
                    auTimed(.programChange(0)),
                ]
            )
        }
        let rFresh = auRMS(fresh)
        let rSwitched = auRMS(switched)
        let rChased = auRMS(chased)
        print("seekback au fresh=\(rFresh) switched=\(rSwitched) chased=\(rChased)")
        #expect(rFresh > 0.005 && rChased > 0.005)
        #expect(abs(rSwitched - rFresh) > rFresh * 0.15)  // premise: PC 40 differs
        #expect(abs(rChased - rFresh) < rFresh * 0.1)
    }

    @Test(arguments: [false, true])
    func dlsRhythmPartSwitchPreservesSelectedProgram(preferLegacyMIDI: Bool) throws {
        func note(channel: UInt8, isDrum: Bool? = nil, bankMSB: UInt8 = 0) throws -> [Float] {
            let backend = AudioUnitBackend(preferLegacyMIDI: preferLegacyMIDI)
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .gs)
            auSelect(backend, program: 25, channel: channel, bankMSB: bankMSB)
            _ = auRenderOne(backend, frames: 512)
            if let isDrum {
                auSend(backend, [auTimed(.setDrumChannel(isDrum), channel: channel, offset: 256)])
            }
            auSend(
                backend, [auTimed(.noteOn(note: 38, velocity: 100), channel: channel, offset: 256)])
            return auRenderOne(backend, frames: 4096).l
        }

        let melodic = try note(channel: 13)
        let kit = try note(channel: 9)
        let assigned = try note(channel: 13, isDrum: true)
        let unassigned = try note(channel: 9, isDrum: false)
        // Explicit GM2 bank selection must still reach DLS unchanged.
        let explicitBank = try note(channel: 13, bankMSB: 120)
        #expect(auRMS(melodic) > 0.005 && auRMS(kit) > 0.005)
        #expect(auSimilarity(melodic, kit) < 0.5)
        #expect(auSimilarity(kit, assigned) > 0.95)
        #expect(auSimilarity(melodic, unassigned) > 0.95)
        #expect(auSimilarity(kit, explicitBank) > 0.95)
    }

    /// P2-5 boundary: only Apple's DLSMusicDevice gets GS DT1 "Use for Rhythm
    /// Part". Any other AU (stand-in: Apple AUMIDISynth, same manufacturer,
    /// different subtype; a third-party plugin differs in manufacturer too)
    /// must see Bank/Program untouched and no SysEx at all.
    @Test(
        .enabled(
            if: AudioUnitEnumerator.musicDevices().contains { $0.name.contains("AUMIDISynth") }))
    func nonDLSUnitPassesBankProgramThroughAndGetsNoGSRhythmDT1() throws {
        let sequence: [TimedBackendEvent] = [
            auTimed(.controlChange(controller: 0, value: 127), channel: 13),
            auTimed(.controlChange(controller: 32, value: 3), channel: 13),
            auTimed(.setDrumChannel(true), channel: 13),
            auTimed(.programChange(25), channel: 13),
            auTimed(.setDrumChannel(false), channel: 13),
        ]
        let other = AudioUnitBackend(selection: .nameContains("AUMIDISynth"))
        try other.configure(sampleRate: 48_000)
        auSend(other, sequence)
        #expect(!other.appliesGSRhythmPartForTesting())
        #expect(
            other.queuedBytesForTesting() == [
                [0xBD, 0, 127], [0xBD, 32, 3], [0xCD, 25],  // verbatim, in order
            ])
        #expect(!other.queuedBytesForTesting().contains { $0.first == 0xF0 })

        // Control: the same sequence on DLSMusicDevice does add the DT1 frames.
        let dls = AudioUnitBackend()
        try dls.configure(sampleRate: 48_000)
        auSend(dls, sequence)
        #expect(dls.appliesGSRhythmPartForTesting())
        let dlsBytes = dls.queuedBytesForTesting()
        #expect(dlsBytes.count == 5)
        #expect(dlsBytes.filter { $0.first == 0xF0 }.count == 2)
        #expect(dlsBytes[2] == [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x1D, 0x15, 0x01, 0x0D, 0xF7])
    }

    @Test(arguments: [UInt8(0), 9])
    func resetRestoresDLSFactoryVoices(channel: UInt8) throws {
        func note(dirty: Bool, reset: Bool) throws -> [Float] {
            let backend = AudioUnitBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .gs)
            if dirty {
                auSend(backend, [auTimed(.setDrumChannel(channel != 9), channel: channel)])
                auSelect(backend, program: 25, channel: channel, bankMSB: channel == 9 ? 121 : 120)
            }
            _ = auRenderOne(backend, frames: 512)
            if reset { backend.reset(port: 0, standard: .gs) }
            auSend(backend, [auTimed(.noteOn(note: 38, velocity: 100), channel: channel)])
            return auRenderOne(backend, frames: 4096).l
        }

        let factory = try note(dirty: false, reset: false)
        let dirty = try note(dirty: true, reset: false)
        let restored = try note(dirty: true, reset: true)
        #expect(auRMS(factory) > 0.005 && auRMS(dirty) > 0.005)
        #expect(auSimilarity(factory, dirty) < 0.5)
        #expect(auSimilarity(factory, restored) > 0.95)
    }

    @Test(arguments: [UInt8(1), 2])
    func resetRestoresDLSChannelTuning(rpn: UInt8) throws {
        func note(detuned: Bool, reset: Bool) throws -> [Float] {
            let backend = AudioUnitBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .gm1)
            if detuned {
                auSend(
                    backend,
                    [
                        auTimed(.controlChange(controller: 101, value: 0)),
                        auTimed(.controlChange(controller: 100, value: rpn)),
                        auTimed(.controlChange(controller: 6, value: 80)),
                        auTimed(.controlChange(controller: 38, value: 80)),
                    ]
                )
            }
            _ = auRenderOne(backend, frames: 512)
            if reset { backend.reset(port: 0, standard: .gm1) }
            auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100))])
            return auRenderOne(backend, frames: 4096).l
        }

        let factory = try note(detuned: false, reset: false)
        let dirty = try note(detuned: true, reset: false)
        let restored = try note(detuned: true, reset: true)
        #expect(auRMS(factory) > 0.005 && auRMS(dirty) > 0.005)
        #expect(auSimilarity(factory, dirty) < 0.9)
        #expect(auSimilarity(factory, restored) > 0.95)
    }

    @Test func midiResetRestoresWithoutCrash() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100))])
        let body = auRMS(auRender(backend, seconds: 0.3).l)
        #expect(body > 0.005)
        // reset() is a MIDI sequence (CC120/CC123 + defaults) — voices stop,
        // tails settle, nothing crashes. (AUAudioUnit.reset() is never
        // called: it is an Obj-C call, banned on RT — see the backend.)
        backend.reset(port: 0, standard: .gm1)
        let relA = auRMS(auRender(backend, seconds: 0.3).l)
        let relB = auRMS(auRender(backend, seconds: 0.3).l)
        print("E24 body=\(body) relA=\(relA) relB=\(relB)")
        #expect(relB < relA * 0.6)
        #expect(relB < body * 0.2)
        // Master gain snapped back to 1 by the reset.
        backend.setMasterVolume(port: 0, 0.0)
        auSend(backend, [auTimed(.noteOn(note: 64, velocity: 100))])
        _ = auRender(backend, seconds: 0.1)
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        auSend(backend, [auTimed(.noteOn(note: 64, velocity: 100))])
        let afterReset = auRMS(auRender(backend, seconds: 0.3).l)
        print("E24 afterReset=\(afterReset)")
        #expect(afterReset > body * 0.5)
        auAllOff(backend)
    }

    @Test func masterVolumeFadeHasNoClicks() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        auSelect(backend, program: 0)
        auSend(backend, [auTimed(.noteOn(note: 60, velocity: 100))])
        let steady = auRender(backend, seconds: 0.3).l
        var steadyJump: Float = 0
        for i in 1..<steady.count {
            steadyJump = max(steadyJump, abs(steady[i] - steady[i - 1]))
        }
        backend.setMasterVolume(port: 0, 0.0)
        let faded = auRender(backend, seconds: 0.5).l
        var fadeJump: Float = 0
        for i in 1..<faded.count {
            fadeJump = max(fadeJump, abs(faded[i] - faded[i - 1]))
        }
        let tail = auRMS(Array(faded.suffix(4800)))
        var windows: [Float] = []
        for start in stride(from: 0, to: faded.count - 1200, by: 1200) {
            windows.append(auRMS(Array(faded[start..<start + 1200])))
        }
        print(
            "E24 steadyJump=\(steadyJump) fadeJump=\(fadeJump) tail=\(tail) windows=\(windows)"
        )
        #expect(tail < 0.002)
        #expect(windows.first! > 0.002)
        for i in 1..<windows.count {
            #expect(windows[i] <= windows[i - 1] * 1.05 + 0.0005)
        }
        #expect(fadeJump <= steadyJump * 1.2 + 0.005)
        auAllOff(backend)
    }

    @Test func midiQueueOverflowDropsWithoutTrapping() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        // Queue capacity is 8192 (private); overflow the same-tick burst
        // without rendering: excess note-ons drop, nothing traps.
        let burst = (0..<(8192 + 100)).map { _ in
            auTimed(.noteOn(note: 60, velocity: 100))
        }
        auSend(backend, burst)
        #expect(backend.queuedBytesForTesting().count == 8192)
        #expect(backend.droppedMIDIEventsForTesting() == 100)
        #expect(backend.runtimeFailureDiagnostic == .midiQueueOverflow)
        #expect(backend.consumeRuntimeFailure())
        #expect(!backend.consumeRuntimeFailure())
        // A note-off still lands (evicting the oldest queued note-on), so a
        // burst cannot strand a sounding note.
        auSend(backend, [auTimed(.noteOff(note: 60, velocity: 64))])
        let queued = backend.queuedBytesForTesting()
        #expect(queued.count == 8192)
        #expect(queued.last == [0x80, 60, 64])
        #expect(backend.droppedMIDIEventsForTesting() == 101)
        // The retained queue still flushes through render without trapping.
        _ = auRenderOne(backend, frames: 512)
        #expect(backend.queuedBytesForTesting().isEmpty)
    }

    @Test func midiQueueOverflowBurstKeepsRetainedOrder() throws {
        let backend = AudioUnitBackend()
        try backend.configure(sampleRate: 48_000)
        // Fill capacity: every 4th event is a note-off (retained forever);
        // the 6144 note-ons are the evictable victims, in cursor order.
        var fill: [TimedBackendEvent] = []
        fill.reserveCapacity(8192)
        for i in 0..<8192 {
            if i % 4 == 3 {
                fill.append(auTimed(.noteOff(note: UInt8(i % 128), velocity: 64)))
            } else {
                fill.append(auTimed(.noteOn(note: UInt8(i % 128), velocity: 100)))
            }
        }
        auSend(backend, fill)
        // 100k-event same-tick burst, half note-offs: admissions tombstone
        // victims via the monotonic cursor (amortized O(1) each); once no
        // evictable slot remains, further events drop in O(1).
        var burst: [TimedBackendEvent] = []
        burst.reserveCapacity(91_808)
        for i in 0..<91_808 {
            if i % 2 == 0 {
                burst.append(auTimed(.noteOff(note: 60, velocity: 64)))
            } else {
                burst.append(auTimed(.noteOn(note: 61, velocity: 100)))
            }
        }
        auSend(backend, burst)
        let queued = backend.queuedBytesForTesting()
        #expect(queued.count == 8192)
        #expect(backend.droppedMIDIEventsForTesting() == 91_808)
        let retained = (0..<8192).filter { $0 % 4 == 3 }.map { i in
            [UInt8(0x80), UInt8(i % 128), UInt8(64)]
        }
        #expect(queued.prefix(retained.count) == ArraySlice(retained))
        #expect(queued.dropFirst(retained.count).allSatisfy { $0 == [0x80, 60, 64] })
        #expect(queued.dropFirst(retained.count).count == 6144)
        #expect(backend.consumeRuntimeFailure())
        _ = auRenderOne(backend, frames: 512)
        #expect(backend.queuedBytesForTesting().isEmpty)
    }
}

/// Release every key (this target already has several note-off helpers; a
/// distinct name avoids drift).
private func auAllOff(_ backend: AudioUnitBackend) {
    auSend(
        backend,
        (0..<128).map { auTimed(.noteOff(note: UInt8($0), velocity: 64)) }
    )
    _ = auRender(backend, seconds: 0.1)
}
