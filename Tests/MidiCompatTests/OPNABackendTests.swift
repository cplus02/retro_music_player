// SPDX-License-Identifier: GPL-3.0-or-later
// OPNA backend: PLAY5 register synthesis against the driver's rules, and the
// chip path producing sound from a converted .M.

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private let fmVoice: [UInt8] = [
    0x34,  // FB 3, ALG 4
    0x12, 0x00, 0x01, 0x01,  // DT/ML per operator
    0x0A, 0x1E, 0x28, 0x00,  // TL (carriers go silent until key-on)
    0x31, 0x31, 0x31, 0x31,  // KS/AR
    0x03, 0x03, 0x07, 0x08,  // AM/DR
    0x00, 0x00, 0x0A, 0x0A,  // SR
    0xF5, 0xF7, 0xF9, 0xA9,  // SL/RR
    0xF0,  // key-on mask base
    0x09, 15, 24,  // amplitude envelope: on, loops from depth 24; rate 15
    0x00, 31, 63,  // pitch envelope: off
]
private let ssgVoice: [UInt8] = [8, 2, 0, 0, 0, 0, 0x10, 0]

/// One YM2203 register write: address, data.
private struct Reg: Equatable {
    var address: UInt8
    var data: UInt8
}

private func regs(_ pairs: [(UInt8, UInt8)]) -> [Reg] {
    pairs.map { Reg(address: $0.0, data: $0.1) }
}

/// Register sink the test driver writes into.
private final class RegisterLog {
    var writes: [Reg] = []
    func data(_ address: UInt8) -> [UInt8] { writes.filter { $0.address == address }.map(\.data) }
}

private func makeDriver(_ log: RegisterLog) -> Play5ChipDriver {
    var driver = Play5ChipDriver()
    driver.sink = { log.writes.append(Reg(address: $0, data: $1)) }
    driver.loadVoices(fm: fmVoice, ssg: ssgVoice, tempo: 16)
    return driver
}

/// A voice-blob arena for the real backend. `fm` defaults to the fixture voice.
private func voiceArena(fm: [UInt8] = fmVoice, ssg: [UInt8] = ssgVoice) -> PayloadArena {
    var arena = PayloadArena()
    arena.append(Play5.blobMagic + [16, UInt8(fm.count / 32), UInt8(ssg.count / 8)] + fm + ssg)
    return arena
}

@Suite struct Play5ChipDriverTests {
    @Test func voiceLoadWritesTheOperatorBlock() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(0, 0)
        #expect(
            log.writes
                == regs([
                    (0xB0, 0x34),
                    (0x30, 0x12), (0x34, 0x00), (0x38, 0x01), (0x3C, 0x01),
                    (0x40, 0x0A), (0x44, 0x1E), (0x48, 0x7F), (0x4C, 0x7F),
                    (0x50, 0x31), (0x54, 0x31), (0x58, 0x31), (0x5C, 0x31),
                    (0x60, 0x03), (0x64, 0x03), (0x68, 0x07), (0x6C, 0x08),
                    (0x70, 0x00), (0x74, 0x00), (0x78, 0x0A), (0x7C, 0x0A),
                    (0x80, 0xF5), (0x84, 0xF7), (0x88, 0xF9), (0x8C, 0xA9),
                ]))
    }

    @Test func keyOnWritesFrequencyThenLevelThenKeyOn() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(1, 0)
        driver.noteOn(1, key: 60, velocity: 68, legato: false, quarterTone: false)
        // .M octave 3 → chip block 4 (0x20), code 0: F 618 → A4 = 0x20 | 2,
        // A0 = 0x6A. Level 32 under the depth-24 envelope leaves 8 → TL 55.
        // Then all operators on.
        #expect(
            Array(log.writes.suffix(5))
                == regs([
                    (0xA5, 0x22), (0xA1, 0x6A), (0x49, 0x37), (0x4D, 0x37), (0x28, 0xF1),
                ]))
    }

    @Test func quarterToneAndOctaveSevenFollowTheDriverTables() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(0, 0)
        // F3 as code 5: F-number 805 = 0x325, block 3 → chip block 4:
        // A4 = 0x20 | 0x03 = 0x23.
        driver.noteOn(0, key: 65, velocity: 68, legato: false, quarterTone: true)
        #expect(Array(log.writes.suffix(5).prefix(2)) == regs([(0xA4, 0x23), (0xA0, 0x25)]))
        // Block 7 (MIDI 108) as a slur: the driver's stored block bits
        // ((7 + 1) << 3) & 0x38 wrap to 0; no key-on for a slur.
        log.writes.removeAll()
        driver.noteOn(0, key: 108, velocity: 68, legato: true, quarterTone: false)
        #expect(Array(log.writes.prefix(2)) == regs([(0xA4, 0x02), (0xA0, 0x6A)]))
        #expect(log.data(0x28).isEmpty)
    }

    @Test func keyOffOnlyMatchesTheSoundingKey() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(0, 0)
        driver.noteOn(0, key: 60, velocity: 68, legato: false, quarterTone: false)
        driver.noteOff(0, key: 64)
        driver.noteOff(0, key: 60)
        #expect(log.data(0x28) == [0xF0, 0x00])
    }

    @Test func amplitudeEnvelopeLoopsAcrossInterrupts() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(0, 0)
        driver.noteOn(0, key: 60, velocity: 68, legato: false, quarterTone: false)
        log.writes.removeAll()
        // Depth 24 under a level of 32: one step per interrupt from the
        // second on (rate 15 into a 16-step accumulator), each rewriting
        // the level: value 23…19 → TL 54…50.
        driver.envelopePass(0)
        #expect(log.data(0x48).isEmpty)
        for _ in 0..<5 { driver.envelopePass(0) }
        #expect(log.data(0x48) == [0x36, 0x35, 0x34, 0x33, 0x32])
        // Pitch envelope off: frequency is still rewritten every interrupt.
        #expect(log.data(0xA4).count == 6)
    }

    @Test func ssgAttackSustainRelease() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(3, 0)
        #expect(log.writes.isEmpty)
        log.writes.removeAll()
        driver.noteOn(3, key: 53, velocity: 28, legato: false, quarterTone: true)
        // Period 5668 >> 4 = 354 (0x162), amplitude 0, tone+noise on for A.
        // The folded tick steps once (attack acc 8, no carry yet).
        #expect(
            log.writes == regs([(0x00, 0x62), (0x01, 0x01), (0x08, 0x00), (0x07, 0x36)]))
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 5)  // attack completes: level 1, 2, 3
        #expect(log.data(0x08) == [1, 2, 3])
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 10)
        #expect(log.data(0x08).isEmpty)  // sustain holds
        // Release; decay rate 2 carries every 8 ticks. Level hits 0 on the
        // third carry but idles only on the borrow after that (driver 0x4DAA).
        driver.noteOff(3, key: 53)
        driver.stepSSG(3, ticks: 7)
        #expect(log.data(0x08) == [2])
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 8)
        #expect(log.data(0x08) == [1])
        driver.stepSSG(3, ticks: 8)
        #expect(log.data(0x08) == [1, 0])
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 7)
        #expect(log.data(0x08).isEmpty)
        driver.stepSSG(3, ticks: 1)
        #expect(log.data(0x08) == [0])  // borrow → idle
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 8)
        #expect(log.data(0x08).isEmpty)
    }

    @Test func ssgFoldedStepSoundsInstantNotes() {
        // Attack 197 reaches level 9 in the note-on tick itself: the
        // folded step writes it, so a note released in the same window
        // still sounds (the entry_09 CH06 shape).
        let log = RegisterLog()
        var driver = makeDriver(log)
        var voice = ssgVoice
        voice[0] = 0xC5
        voice[1] = 3
        driver.loadVoices(fm: fmVoice, ssg: voice, tempo: 35)
        driver.programChange(3, 0)
        log.writes.removeAll()
        driver.noteOn(3, key: 60, velocity: 76, legato: false, quarterTone: false)
        #expect(log.data(0x08) == [0, 9])
        driver.noteOff(3, key: 60)
        driver.stepSSG(3, ticks: 20)  // release tail: 9 → 6 over 20 ticks
        #expect(log.data(0x08) == [0, 9, 8, 7, 6])
    }

    @Test func retouchReactivatesAndSteps() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(3, 0)
        driver.noteOn(3, key: 60, velocity: 68, legato: false, quarterTone: false)
        driver.setActive(3, false)
        log.writes.removeAll()
        driver.envelopePass(3)
        #expect(log.writes.isEmpty)  // idle channels are skipped
        driver.retouch(3, velocity: 68)
        #expect(log.data(0x00).count == 1)  // period rewritten, active again
        log.writes.removeAll()
        driver.envelopePass(3)
        #expect(log.data(0x00).count == 1)
    }

    @Test func killSSGCutsTheTail() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(3, 0)
        driver.noteOn(3, key: 60, velocity: 68, legato: false, quarterTone: false)
        driver.stepSSG(3, ticks: 5)
        log.writes.removeAll()
        driver.killSSG(3)
        #expect(log.data(0x08) == [0])
        #expect(driver.channels[3].soundingKey == nil)
        log.writes.removeAll()
        driver.stepSSG(3, ticks: 10)
        #expect(log.writes.isEmpty)
    }

    @Test func ssgChordUsesOriginalDriverPeriods() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(3, 0)
        driver.programChange(4, 0)
        log.writes.removeAll()
        driver.noteOn(3, key: 60, velocity: 68, legato: false, quarterTone: false)
        driver.noteOn(4, key: 52, velocity: 68, legato: false, quarterTone: false)
        // Driver 0x470A shifts octave + 2: 7564 >> 5 = 236 (0xEC),
        // 6006 >> 4 = 375 (0x177).
        #expect(log.data(0x00) == [0xEC])
        #expect(log.data(0x01) == [0x00])
        #expect(log.data(0x02) == [0x77])
        #expect(log.data(0x03) == [0x01])
    }

    @Test func noisePeriodFollowsDriverMixerFlag() {
        for flag in UInt8(0)...UInt8(3) {
            let log = RegisterLog()
            var driver = makeDriver(log)
            var voice = ssgVoice
            voice[5] = flag
            driver.loadVoices(fm: fmVoice, ssg: voice, tempo: 16)
            driver.programChange(3, 0)
            #expect(log.data(0x06) == (flag & 2 != 0 ? [0x10] : []))
        }
    }

    @Test func heldEnvelopesDoNotStep() {
        let log = RegisterLog()
        var driver = makeDriver(log)
        driver.programChange(0, 0)
        driver.noteOn(0, key: 60, velocity: 68, legato: false, quarterTone: false)
        driver.setHeld(0, true)
        log.writes.removeAll()
        for _ in 0..<10 { driver.envelopePass(0) }
        #expect(log.writes.isEmpty)
        driver.setHeld(0, false)
        driver.envelopePass(0)
        driver.envelopePass(0)
        #expect(log.data(0x48) == [0x36])
    }

    @Test func ssgRestAfterKeyOffStaysInLockstepWithConverter() throws {
        // The converter test's track: a C4 keyed off at tick 20 and a rest
        // from tick 48. Replaying its events must reach idle at tick 51
        // (state 0) with the retouch folding the rest's first step.
        let tracks: [[UInt8]] = [
            [0xF0], [0xF0], [0xF0],
            [0x89, 0xA3, 0xB0, 0xC8, 0x30, 0x86, 0x0E, 0xF0],
            [0xF0], [0xF0],
        ]
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(play5File(tracks: tracks), budget: &budget)
        let log = RegisterLog()
        var driver = makeDriver(log)
        for raw in file.tracks[4].events where raw.kind != .meta {
            switch raw.kind {
            case .programChange:
                driver.programChange(3, raw.data1)
            case .noteOn:
                driver.noteOn(
                    3, key: raw.data1, velocity: raw.data2, legato: false, quarterTone: false)
            case .noteOff:
                driver.noteOff(3, key: raw.data1)
            case .controlChange where raw.data1 == Play5.CC.retouch:
                driver.retouch(3, velocity: raw.data2)
            case .channelPressure:
                let value = raw.data1
                if value & Play5.Marker.envelopePass != 0 {
                    if value & Play5.Marker.deactivate != 0 { driver.setActive(3, false) }
                    driver.envelopePass(3)
                } else if value > 0 {
                    driver.stepSSG(3, ticks: Int(value))
                }
            default:
                break
            }
        }
        #expect(driver.channels[3].ssgState == 0)
        #expect(log.data(0x08) == [0, 1, 2, 3, 2, 1, 0, 0, 0])
    }
}

@Suite(.serialized) struct OPNABackendTests {
    private func timed(_ event: BackendEvent, channel: UInt8 = 0) -> TimedBackendEvent {
        TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
    }

    private func render(
        _ backend: OPNABackend, seconds: Double, rate: Double = 48_000, blockSize: Int = 512
    ) -> [Float] {
        let frames = max(1, Int(rate * seconds))
        var l = [Float](repeating: 0, count: frames)
        var r = [Float](repeating: 0, count: frames)
        var done = 0
        while done < frames {
            let n = min(blockSize, frames - done)
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    backend.render(
                        left: lp.baseAddress! + done, right: rp.baseAddress! + done, frameCount: n)
                }
            }
            done += n
        }
        #expect(l == r)  // mono chip
        return l
    }

    private func rms(_ x: ArraySlice<Float>) -> Float {
        sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count))
    }

    private func send(_ backend: OPNABackend, _ events: [TimedBackendEvent]) {
        events.withUnsafeBufferPointer { backend.send($0) }
    }

    @Test func playsTheFirstInterruptOfASequence() throws {
        var budget = MemoryBudget(limit: 1 << 20)
        let file = try Play5.convert(play5File(), budget: &budget)
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        backend.setActiveArena(file.arena)
        #expect(backend.listeningTrimDB == -4.7)
        #expect(backend.hasVoices)
        #expect(backend.id == "opna" && backend.displayName == "OPNA (PLAY5)")
        var first: [TimedBackendEvent] = []
        for raw in file.tracks[1].events + file.tracks[4].events
        where raw.tick <= 96 && raw.kind != .meta {
            let event: BackendEvent
            switch raw.kind {
            case .programChange: event = .programChange(raw.data1)
            case .noteOn: event = .noteOn(note: raw.data1, velocity: raw.data2)
            case .controlChange: event = .controlChange(controller: raw.data1, value: raw.data2)
            case .channelPressure: event = .channelPressure(raw.data1)
            default: continue
            }
            first.append(timed(event, channel: raw.channel))
        }
        send(backend, first)
        let audio = render(backend, seconds: 0.3)
        let body = rms(audio[4800..<14400])
        #expect(body > 0.002)
        #expect(audio.allSatisfy { $0.isFinite && abs($0) <= 1 })
        #expect(backend.peak(port: 0, channel: 0).l > 0)
        #expect(backend.peak(port: 0, channel: 3).l > 0)
        backend.allSoundOff(port: nil)
        let tail = render(backend, seconds: 0.4)
        #expect(rms(tail[14400...]) < body * 0.02)
    }
    @Test func stalledStreamDecaysReleaseTails() throws {
        // Pause sends note-offs then renders with no further events: the
        // free-running fallback must decay the release instead of
        // freezing it audibly.
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(voiceArena())
        send(
            backend,
            [
                timed(.programChange(0), channel: 3),
                timed(.noteOn(note: 48, velocity: 100), channel: 3),
                timed(.channelPressure(30), channel: 3),
            ])
        _ = render(backend, seconds: 0.05)
        send(backend, [timed(.noteOff(note: 48, velocity: 64), channel: 3)])
        // Release from 12 at decay 2 needs 96 ticks ≈ 1.23 s to silence.
        let tail = render(backend, seconds: 1.5)
        #expect(rms(tail[0..<4800]) > 0.0001)
        #expect(rms(tail[(tail.count - 4800)...]) < 0.0001)
    }

    @Test func deactivatedChannelReleaseStillDecays() throws {
        // Song end: the last token's deactivate marker (0x60) lands BEFORE
        // the EOT note-off. The stall fallback must still step the
        // release, or the final SSG note rings into the next song.
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(voiceArena())
        send(
            backend,
            [
                timed(.programChange(0), channel: 3),
                timed(.noteOn(note: 48, velocity: 100), channel: 3),
                timed(.channelPressure(30), channel: 3),
                timed(.channelPressure(0x60), channel: 3),
                timed(.noteOff(note: 48, velocity: 64), channel: 3),
            ])
        let tail = render(backend, seconds: 1.5)
        #expect(rms(tail[(tail.count - 4800)...]) < 0.0001)
        #expect(rms(tail[0..<4800]) > 0.0001)
    }

    @Test func withoutVoicesItStaysSilent() throws {
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(nil)
        send(backend, [timed(.programChange(0)), timed(.noteOn(note: 48, velocity: 100))])
        #expect(rms(render(backend, seconds: 0.1)[...]) == 0)
    }

    @Test func eachSSGChannelProducesAudio() throws {
        for channel in UInt8(3)...UInt8(5) {
            let backend = OPNABackend()
            try backend.configure(sampleRate: 48_000)
            backend.setActiveArena(voiceArena())
            // Attack to level 12 takes 23 ticks past the folded note-on
            // tick; the converter's step marker carries them.
            send(
                backend,
                [
                    timed(.programChange(0), channel: channel),
                    timed(.noteOn(note: 48, velocity: 100), channel: channel),
                    timed(.channelPressure(30), channel: channel),
                ])
            let audio = render(backend, seconds: 0.1)
            #expect(rms(audio[2400...]) > 0.0001)
        }
    }

    @Test func envelopeTimingDoesNotDependOnRenderBlockSize() throws {
        func makeBackend() throws -> OPNABackend {
            let backend = OPNABackend()
            try backend.configure(sampleRate: 48_000)
            backend.setActiveArena(voiceArena())
            send(backend, [timed(.programChange(0)), timed(.noteOn(note: 48, velocity: 100))])
            return backend
        }
        let small = render(try makeBackend(), seconds: 0.2, blockSize: 128)
        let large = render(try makeBackend(), seconds: 0.2, blockSize: 4096)
        let maximumDifference = zip(small, large).map { abs($0 - $1) }.max() ?? 0
        #expect(maximumDifference < 0.00003)
    }

    @Test func masterVolumeScalesTheOutput() throws {
        // A steady voice (no envelopes) so the windows compare like for like.
        var steady = fmVoice
        steady[26] = 0  // no software envelope
        steady.replaceSubrange(17..<21, with: [0, 0, 0, 0])  // sustain rate 0
        steady.replaceSubrange(21..<25, with: [0x05, 0x05, 0x05, 0x05])  // sustain at 0 dB (SL 0)
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(voiceArena(fm: steady, ssg: []))
        send(backend, [timed(.programChange(0)), timed(.noteOn(note: 48, velocity: 68))])
        let loud = rms(render(backend, seconds: 0.1)[2400...])
        backend.setMasterVolume(port: 0, 0.25)
        let quiet = rms(render(backend, seconds: 0.1)[2400...])
        #expect(
            abs(quiet / loud - 0.25) < 0.02, "loud \(loud) quiet \(quiet) ratio \(quiet / loud)")
    }
}

/// The same .M as the converter test, built inline (test targets cannot share helpers).
private func play5File(tracks custom: [[UInt8]]? = nil) -> Data {
    let tracks: [[UInt8]] =
        custom ?? [
            [0x86, 0xA8, 0xB0, 0xCE, 0x30, 0xE0, 0x34, 0x0E, 0xF1],
            [0xF0], [0xF0],
            [0x89, 0xA3, 0xB0, 0xC8, 0xD2, 0x25, 0xF0],
            [0xF0], [0xF0],
        ]
    var bytes: [UInt8] = []
    func u16(_ value: Int) { bytes += [UInt8(value & 0xFF), UInt8(value >> 8)] }
    u16(6)
    u16(38)
    u16(46)
    bytes += fmVoice + ssgVoice + [16, 4, 2, 0, 0, 0, 0, 0]
    var offset = 20
    for track in tracks {
        u16(offset)
        offset += track.count
    }
    for track in tracks { bytes += track }
    return Data(bytes)
}

@Suite struct WindowedSincResamplerTests {
    @Test func retainsWideInputHeadroom() throws {
        let resampler = try #require(
            WindowedSincResampler(inputRate: 48_000, outputRate: 48_000, maxInputPerCall: 2048))
        let input = [Int32](repeating: 49_152, count: 2048)
        var output = [Float](repeating: 0, count: 1024)
        let count = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                resampler.process(
                    source.baseAddress!, count: source.count,
                    into: destination.baseAddress!, capacity: destination.count)
            }
        }
        #expect(count == output.count)
        #expect(abs(output[512] - 1.5) < 0.001)
    }

    @Test func sineSurvivesTheRateChange() throws {
        let resampler = try #require(
            WindowedSincResampler(inputRate: 332_800, outputRate: 48_000, maxInputPerCall: 4096))
        var output: [Float] = []
        var block = [Int32](repeating: 0, count: 4096)
        var input = 0
        while output.count < 50_000 {
            for index in 0..<4096 {
                block[index] = Int32(
                    max(
                        -32768,
                        min(32767, 32000 * sin(2 * Double.pi * 1000 * Double(input) / 332_800))))
                input += 1
            }
            var out = [Float](repeating: 0, count: 1024)
            let produced = block.withUnsafeBufferPointer { b in
                out.withUnsafeMutableBufferPointer {
                    resampler.process(
                        b.baseAddress!, count: 4096, into: $0.baseAddress!, capacity: 1024)
                }
            }
            output += out[0..<produced]
        }
        let body = Array(output[2000..<(2000 + 48_000)])
        let mean = Double(body.reduce(0) { $0 + Double($1) }) / Double(body.count)
        let rmsValue = sqrt(
            Double(body.reduce(0) { $0 + Double($1) * Double($1) }) / Double(body.count) - mean
                * mean)
        #expect(abs(rmsValue - 0.7071 * 32000 / 32768) < 0.01)
        var crossings = 0
        for index in 1..<body.count where body[index - 1] < 0 && body[index] >= 0 { crossings += 1 }
        #expect(abs(Double(crossings) - 1000) <= 1.5)
    }

    @Test func upsamplesFromChipRateToDeviceRate() throws {
        // Batch-6 WP2b-1: input rate below output rate (YMF262 native
        // 49,715 -> 96,000 device) must construct and interpolate.
        let resampler = try #require(
            WindowedSincResampler(inputRate: 49_715, outputRate: 96_000, maxInputPerCall: 4096))
        var input = [Int32](repeating: 0, count: 8192)
        var producedTotal = 0
        var output: [Float] = []
        var phase = 0.0
        while producedTotal < 9600 {
            let needed = resampler.inputNeeded(forOutputs: 480)
            for i in 0..<needed {
                phase += 2 * Double.pi * 440 / 49_715
                input[i] = Int32(sin(phase) * 16000)
            }
            var block = [Float](repeating: 0, count: 480)
            let written = input.withUnsafeBufferPointer { src in
                block.withUnsafeMutableBufferPointer { dst in
                    resampler.process(
                        src.baseAddress!, count: needed, into: dst.baseAddress!, capacity: 480)
                }
            }
            block.removeLast(480 - written)
            output.append(contentsOf: block)
            producedTotal += written
            if written == 0 { break }
        }
        #expect(producedTotal >= 9600 - 480)
        let body = Array(output.dropFirst(4800))
        let rmsValue =
            (body.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, body.count)))
            .squareRoot()
        #expect(abs(rmsValue - 0.7071 * 16000 / 32768) < 0.03)
        var crossings = 0
        for index in 1..<body.count where body[index - 1] < 0 && body[index] >= 0 { crossings += 1 }
        #expect(abs(Double(crossings) - 22) <= 1.5)
    }
}
