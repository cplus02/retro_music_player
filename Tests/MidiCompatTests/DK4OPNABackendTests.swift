// SPDX-License-Identifier: GPL-3.0-or-later
// DK4ChipDriver register synthesis and shared OPNABackend (YM2203) playback tests.

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private let dk4FMVoice: [UInt8] = [
    1, 1, 2, 1,
    0x18, 0x0A, 0x14, 6,
    0x9F, 0x9F, 0x9F, 0x9F,
    3, 4, 5, 6,
    1, 2, 3, 4,
    0x12, 0x13, 0x14, 0x15,
    0x34,

]

private struct DK4Reg: Equatable {
    var address: UInt8
    var data: UInt8
}

private final class DK4RegisterLog {
    var writes: [DK4Reg] = []
    func data(_ address: UInt8) -> [UInt8] { writes.filter { $0.address == address }.map(\.data) }
}

private func makeDK4Driver(_ log: DK4RegisterLog, calibration: DK4.Calibration = .default)
    -> DK4ChipDriver
{
    var driver = DK4ChipDriver()
    driver.sink = { log.writes.append(DK4Reg(address: $0, data: $1)) }
    driver.loadVoices(fm: dk4FMVoice, calibration: calibration)
    return driver
}

private func dk4VoiceArena(voices: [UInt8] = dk4FMVoice, tempo: UInt8 = 212) -> PayloadArena {
    var arena = PayloadArena()
    let count = UInt8(voices.count / 25)
    arena.append(DK4.blobMagic + [tempo, count, 0x07, 0x00, 0x00, 0x01, 0x2D] + voices)
    return arena
}

@Suite struct DK4ChipDriverTests {
    @Test func fmPanPersistsAcrossInstruments() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        driver.setPan(1, bits: 2)
        driver.programChange(1, 0)
        driver.setPan(1, bits: 3)
        driver.setPan(4, bits: 0)
        #expect(log.data(0xB5) == [0x80, 0x80, 0xC0])
    }

    @Test func voiceLoadMapsOpOrderAndCarrierVolume() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        driver.setLevel(0, 19)
        log.writes.removeAll()
        driver.programChange(0, 0)

        // FB/ALG
        #expect(log.data(0xB0) == [0x34])
        #expect(log.data(0x78) == [3])
        #expect(log.data(0x30) == [0x01])
        #expect(log.data(0x38) == [0x02])
        #expect(log.data(0x34) == [0x01])
        #expect(log.data(0x3C) == [0x01])
        // Modulators (slots 0 & 1) take raw TL; carriers (slots 2 & 3) take scaled TL.
        #expect(log.data(0x40) == [0x18])
        #expect(log.data(0x44) == [0x0A])
        #expect(log.data(0x48) == [2])
        #expect(log.data(0x4C) == [2])

        // Lower volume by 4 steps (table entry 15).
        log.writes.removeAll()
        driver.setLevel(0, 15)
        #expect(log.data(0x40).isEmpty)
        #expect(log.data(0x44).isEmpty)
        #expect(log.data(0x48) == [13])
        #expect(log.data(0x4C) == [13])
    }

    @Test func fmAndSSGFrequenciesMatchYM2203HardwareFormulas() {
        let log = DK4RegisterLog()
        let driver = makeDK4Driver(log)
        // A4 = 440 Hz -> block 4, fnum 1040 (matches PLAY5.COM FNUM[A]).
        let a4 = driver.fmBlockAndFnum(frequencyHz: 440.0)
        #expect(a4.block == 4 && a4.fnum == 1040)
        // C4 = 261.6256 Hz -> highest-resolution fnum in 0x200..0x7FF is block 3, fnum 1236
        // (exact same frequency as PLAY5's block 4, fnum 618).
        let c4 = driver.fmBlockAndFnum(frequencyHz: 261.625565)
        #expect(c4.block == 3 && c4.fnum == 1236)
        let renderedC4 =
            Double(c4.fnum) * pow(2.0, Double(Int(c4.block) - 1)) * 3_993_600.0 / (72.0 * 1_048_576.0)
        #expect(abs(renderedC4 - 261.625565) < 0.25)
        // SSG A4: 3,993,600 / (32 * 440) = 283.6 -> 284.
        #expect(driver.ssgPeriod(frequencyHz: 440.0) == 284)
    }

    @Test func tieUpdatesPitchWithoutRekeyOn() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        driver.programChange(0, 0)
        driver.noteOn(0, key: 60, velocity: 100, legato: false)
        #expect(log.data(0x28) == [0x00, 0xF0])

        log.writes.removeAll()
        driver.noteOn(0, key: 64, velocity: 100, legato: true)
        #expect(log.data(0x28).isEmpty)  // no key-on on tie
        #expect(log.data(0xA4).count == 1 && log.data(0xA0).count == 1)
    }

    @Test func ssgEnablesToneMixerAndSilencesOnNoteOff() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        driver.setLevel(3, 12)
        driver.noteOn(3, key: 69, velocity: 100, legato: false)
        // Channel A tone enabled (bit 0 clear), noise off (bit 3 set) -> 0x3E.
        #expect(log.data(0x07) == [0x3E])
        #expect(log.data(0x08) == [12])
        #expect(log.data(0x00) == [UInt8(70 & 0xFF)])
        #expect(log.data(0x01) == [UInt8(70 >> 8)])

        log.writes.removeAll()
        driver.noteOff(3, key: 69)
        #expect(log.data(0x08) == [0])
    }

    @Test func m01NoiseSurvivesNoteOn() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        for ch in 3...5 { driver.setMixer(ch, bits: 8) }
        driver.setMixer(5, bits: 0)
        driver.setNoisePeriod(0x13)
        driver.noteOn(5, key: 40, velocity: 100, legato: false)
        #expect(log.data(7).last == 0x18)
        #expect(log.data(6).last == 0x13)
    }

    @Test func detuneAndVibratoModulatePitch() {
        let log = DK4RegisterLog()
        var driver = makeDK4Driver(log)
        driver.programChange(0, 0)
        driver.noteOn(0, key: 69, velocity: 100, legato: false)
        let baseLo = log.data(0xA0).last
        log.writes.removeAll()

        driver.setDetune(0, 15)
        #expect(log.data(0xA0).last != baseLo)

        log.writes.removeAll()
        driver.setVibrato(0, mode: 1)
        driver.advanceVibrato(deltaSeconds: 1.0 / 24.0)  // quarter cycle at 6 Hz
        #expect(!log.data(0xA0).isEmpty)
    }
}

@Suite(.serialized) struct DK4OPNABackendTests {
    private func timed(_ event: BackendEvent, channel: UInt8 = 0) -> TimedBackendEvent {
        TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
    }

    private func send(_ backend: OPNABackend, _ events: [TimedBackendEvent]) {
        events.withUnsafeBufferPointer { backend.send($0) }
    }

    private func render(_ backend: OPNABackend, seconds: Double, blockSize: Int = 512) -> [Float] {
        let frames = max(1, Int(48_000 * seconds))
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
        #expect(l == r)
        return l
    }

    private func rms(_ slice: ArraySlice<Float>) -> Float {
        sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count))
    }

    @Test func sharedOPNABackendRendersDK4FMAndSSG() throws {
        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(dk4VoiceArena())
        #expect(backend.listeningTrimDB == -12.7)
        #expect(backend.hasVoices)

        send(
            backend,
            [
                timed(.programChange(0), channel: 0),
                timed(.controlChange(controller: DK4.CC.level, value: 18), channel: 0),
                timed(.noteOn(note: 60, velocity: 100), channel: 0),
                timed(.controlChange(controller: DK4.CC.level, value: 11), channel: 3),
                timed(.noteOn(note: 67, velocity: 90), channel: 3),
            ])
        let audio = render(backend, seconds: 0.25)
        let body = rms(audio[2400..<12000])
        #expect(body > 0.002)
        #expect(audio.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        #expect(backend.peak(port: 0, channel: 0).l > 0)
        #expect(backend.peak(port: 0, channel: 3).l > 0)

        backend.allSoundOff(port: nil)
        let tail = render(backend, seconds: 0.3)
        #expect(rms(tail[9600...]) < body * 0.02)
    }

    @Test func vibratoRenderIsBlockSizeIndependent() throws {
        func run(blockSize: Int) throws -> [Float] {
            let backend = OPNABackend()
            try backend.configure(sampleRate: 48_000)
            backend.setActiveArena(dk4VoiceArena())
            send(
                backend,
                [
                    timed(.programChange(0), channel: 0),
                    timed(.controlChange(controller: DK4.CC.level, value: 18), channel: 0),
                    timed(.controlChange(controller: DK4.CC.vibrato, value: 1), channel: 0),
                    timed(.noteOn(note: 69, velocity: 100), channel: 0),
                ])
            return render(backend, seconds: 0.15, blockSize: blockSize)
        }
        let small = try run(blockSize: 128)
        let large = try run(blockSize: 4096)
        let maxDiff = zip(small, large).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 0.0001)
    }

    @Test func realAuditionSongsRenderCleanlyWhenCorpusPresent() throws {
        let corpusDir = URL(
            fileURLWithPath:
                "/Users/hideman/midi-collection/Game/PC-98/Dragon Knight 4 (1994)/FM/original-m")
        guard FileManager.default.fileExists(atPath: corpusDir.path) else { return }

        let backend = OPNABackend()
        try backend.configure(sampleRate: 48_000)

        for filename in ["M01.M", "FAN.M", "ELF.M"] {
            let data = try Data(contentsOf: corpusDir.appendingPathComponent(filename))
            var budget = MemoryBudget(limit: 4 << 20)
            let (file, _) = try DK4.convert(data, budget: &budget)
            if filename == "M01.M" {
                let log = DK4RegisterLog()
                var driver = makeDK4Driver(log)
                driver.loadVoices(fm: try #require(DK4.parse(Array(data))).fmVoices)
                driver.programChange(0, 0)
                driver.setLevel(0, 15)
                driver.noteOn(0, key: 40, velocity: 100, legato: false)
                #expect(log.data(0x30).last == 7)
                #expect(log.data(0x40).last == 0x2D)
                #expect(log.data(0x4C).last == 0x0D)
                #expect(log.data(0xB0).last == 0x30)
                #expect(log.data(0xA4).last == 0x1B)
                #expect(log.data(0xA0).last == 0x0B)
            }
            backend.reset(port: 0, standard: .gm1)
            backend.setActiveArena(file.arena)
            #expect(backend.hasVoices)

            // Deliver opening events (first 192 ticks) and render 0.3s.
            var batch: [TimedBackendEvent] = []
            for track in file.tracks.dropFirst() {
                for raw in track.events where raw.tick <= 192 && raw.kind != .meta {
                    let ev: BackendEvent
                    switch raw.kind {
                    case .programChange: ev = .programChange(raw.data1)
                    case .noteOn: ev = .noteOn(note: raw.data1, velocity: raw.data2)
                    case .noteOff: ev = .noteOff(note: raw.data1, velocity: raw.data2)
                    case .controlChange: ev = .controlChange(controller: raw.data1, value: raw.data2)
                    default: continue
                    }
                    batch.append(timed(ev, channel: raw.channel))
                }
            }
            send(backend, batch)
            let audio = render(backend, seconds: 0.3)
            #expect(rms(audio[1200...]) > 0.001, "\(filename) rendered silent")
            #expect(audio.allSatisfy { $0.isFinite && abs($0) <= 1.0 }, "\(filename) clipped/NaN")
        }
    }
}
