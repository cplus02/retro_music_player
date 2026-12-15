// SPDX-License-Identifier: GPL-3.0-or-later
// OPNA backend: PLAY5 (.M) songs on an emulated YM2203, sounding as the
// original driver made them sound. The sequencer hands over the events the
// Play5 converter derived from the driver's token stream (see
// MidiEngineCore/Parser/Play5.swift); Play5ChipDriver turns each into the
// same register writes PLAY5.COM made, and ymfm renders the chip.
//
// Voices and tempo come from the song's arena, so they are present before
// the first event even when the song is seeked into before it ever played.
//
// Threading (@unchecked Sendable): the exclusive owner alone calls in.
// Control side (may allocate): configure, setActiveArena. Render thread:
// send / render / reset / allNotesOff / allSoundOff / peak. Those do not
// allocate.

import CYMFM
import Foundation
import MidiCompat
import MidiEngineCore

public final class OPNABackend: PeakReportingBackend, ArenaConsumingBackend, @unchecked Sendable {
    public static let maxBlockFrames = 4096
    /// One MIDI channel per .M track: 3 FM, 3 SSG.
    public static let channelCount = 6
    /// Fixed output trim, measured on the 63 Doukyuusei 2 sequences (first 8 s,
    /// ymfm at clock/12): BGM peaks 0.02-0.17, sound effects up to 0.37 at unity.
    /// 1.3 puts the loudest BGM near half scale without clipping any effect.
    public static let trimGain: Float = 1.3
    /// Native samples the chip runs between a key-on and the key-off that
    /// follows it in the same interrupt batch. On the machine the other
    /// channels' register writes (16 µs of busy-wait each) sat between the two,
    /// which let even an instant attack land: 1-tick staccato effects sound.
    public static let sameInterruptGap = 100

    public let id = "opna"
    public let displayName = "OPNA (PLAY5)"
    public let supportedPortCount = 1
    public let capabilities: BackendCapabilities = [.masterVolume]

    private var chip: OpaquePointer?
    private var currentSampleRate: Double = 48_000
    private var nativeRate: Double = 0
    private var driver = Play5ChipDriver()
    private var resampler: WindowedSincResampler?
    private var nativeBuffer: [Int32] = []
    private var monoBuffer: [Float] = []
    /// Master clocks per output frame; Timer B interrupts are counted in these.
    private var clocksPerFrame: Double = 0
    private var clockAccumulator = 0.0
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    /// One-pole DC blocker, the board's coupling capacitor.
    private var dcInput: Float = 0
    private var dcOutput: Float = 0
    private var dcCoefficient: Float = 0.9987
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    /// Per-channel flags that qualify the next note on (CC 16 / CC 17).
    private var quarterTone = [Bool](repeating: false, count: channelCount)
    private var slur = [Bool](repeating: false, count: channelCount)
    /// Keyed on earlier in the send batch being processed.
    private var keyedInBatch = [Bool](repeating: false, count: channelCount)
    /// A marker arrived since the last render: the stream is driving the
    /// envelopes, so the free-running fallback stays off this block.
    private var markersSinceRender = false

    public init() {}

    deinit {
        if let chip { cym2203_free(chip) }
    }

    public var sampleRate: Double { currentSampleRate }

    /// True once a PLAY5 song's voice tables are loaded.
    public var hasVoices: Bool { !driver.fmVoices.isEmpty }

    public func configure(sampleRate: Double) throws {
        guard sampleRate > 0, sampleRate.isFinite else {
            throw EngineError.backendInitFailed("opna: bad sample rate")
        }
        if chip == nil { chip = cym2203_new(1) }  // clock/12: 332.8 kHz
        guard let chip else { throw EngineError.backendInitFailed("opna: cym2203_new failed") }
        currentSampleRate = sampleRate
        nativeRate = Double(cym2203_sample_rate(chip))
        let maxNative =
            Int((Double(Self.maxBlockFrames) * nativeRate / sampleRate).rounded(.up)) + 322
        guard
            let resampler = WindowedSincResampler(
                inputRate: nativeRate, outputRate: sampleRate, maxInputPerCall: maxNative)
        else { throw EngineError.backendInitFailed("opna: resampler setup failed") }
        self.resampler = resampler
        nativeBuffer = [Int32](repeating: 0, count: maxNative)
        monoBuffer = [Float](repeating: 0, count: Self.maxBlockFrames)
        clocksPerFrame = Double(Play5.masterClock) / sampleRate
        dcCoefficient = Float(1 - 2 * Double.pi * 10 / sampleRate)
        cym2203_reset(chip)
        driver.attach(chip: chip)
        resetState()
    }

    // MARK: - Arena (control side)

    /// Finds the Play5 voice blob ("PLAY5\x01", tempo, counts, voices).
    public func setActiveArena(_ arena: PayloadArena?) {
        guard let arena, let magic = arena.firstRange(of: Play5.blobMagic) else {
            driver.loadVoices(fm: [], ssg: [], tempo: 100)
            return
        }
        let blob = arena.suffix(from: magic)
        guard blob.count >= 9 else {
            driver.loadVoices(fm: [], ssg: [], tempo: 100)
            return
        }
        let fmCount = Int(blob[blob.startIndex + 7])
        let ssgCount = Int(blob[blob.startIndex + 8])
        let voiceStart = blob.startIndex + 9
        let fmEnd = voiceStart + fmCount * 32
        let ssgEnd = fmEnd + ssgCount * 8
        guard ssgEnd <= blob.endIndex else {
            driver.loadVoices(fm: [], ssg: [], tempo: 100)
            return
        }
        driver.loadVoices(
            fm: Array(blob[voiceStart..<fmEnd]), ssg: Array(blob[fmEnd..<ssgEnd]),
            tempo: blob[blob.startIndex + 6])
    }

    // MARK: - Events (render thread)

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard chip != nil else { return }
        for index in 0..<Self.channelCount { keyedInBatch[index] = false }
        for timed in events {
            guard timed.port == 0, timed.channel < Self.channelCount else { continue }
            let channel = Int(timed.channel)
            switch timed.event {
            case .programChange(let voice):
                driver.programChange(channel, voice)
            case .noteOn(let note, let velocity) where velocity > 0:
                driver.noteOn(
                    channel, key: note, velocity: velocity,
                    legato: slur[channel], quarterTone: quarterTone[channel])
                slur[channel] = false
                quarterTone[channel] = false
                keyedInBatch[channel] = !driver.channels[channel].isSSG
            case .noteOff(let note, _), .noteOn(let note, 0):
                if keyedInBatch[channel], driver.channels[channel].soundingKey == note {
                    runChip(Self.sameInterruptGap)
                }
                keyedInBatch[channel] = false
                driver.noteOff(channel, key: note)
            case .controlChange(let controller, let value):
                switch controller {
                case Play5.CC.quarterTone: quarterTone[channel] = value != 0
                case Play5.CC.slur: slur[channel] = value != 0
                case Play5.CC.envelopeHold: driver.setHeld(channel, value == 0)
                case Play5.CC.retouch: driver.retouch(channel, velocity: value)
                default: break
                }
            case .channelPressure(let value):
                // PLAY5 markers (converter-owned; other songs never carry
                // them once voices are loaded). Below 0x40: step that SSG
                // channel's amplitude envelope; 0x40: its Timer B pass,
                // deactivating it first when the song went idle.
                guard hasVoices else { break }
                markersSinceRender = true
                if value & Play5.Marker.envelopePass != 0 {
                    if value & Play5.Marker.deactivate != 0 {
                        driver.setActive(channel, false)
                    }
                    driver.envelopePass(channel)
                } else if value > 0 {
                    driver.stepSSG(channel, ticks: Int(value))
                }
            default:
                break
            }
        }
    }

    /// Clocks the chip for `samples` without keeping the output.
    private func runChip(_ samples: Int) {
        guard let chip else { return }
        let count = min(samples, nativeBuffer.count)
        nativeBuffer.withUnsafeMutableBufferPointer {
            cym2203_generate(chip, $0.baseAddress!, UInt32(count))
        }
    }

    // MARK: - Transport

    public func reset(port: UInt8, standard: MIDIStandard) {
        guard let chip, port == 0 else { return }
        cym2203_reset(chip)
        cym2203_write(chip, 0x07, 0x3F)
        driver.silence()
        clockAccumulator = 0
        resampler?.reset()
        for index in 0..<Self.channelCount {
            quarterTone[index] = false
            slur[index] = false
        }
        masterVol.snapTo(1.0)
        mixPeak = (0, 0)
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port == 0 else { return }
        masterVol.setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {}

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}

    public func allNotesOff(port: UInt8?) {
        guard chip != nil, port == nil || port == 0 else { return }
        for index in driver.channels.indices {
            if driver.channels[index].isSSG {
                driver.killSSG(index)
            } else if let key = driver.channels[index].soundingKey {
                driver.noteOff(index, key: key)
            }
        }
    }

    public func allSoundOff(port: UInt8?) {
        guard chip != nil, port == nil || port == 0 else { return }
        driver.allSoundOff()
        mixPeak = (0, 0)
    }

    // MARK: - Render

    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)")
        guard let chip, let resampler else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        // Free-run only when the stream stalls: mid-song every pass
        // arrives as a marker, but pause and tails send nothing while
        // audio keeps rendering, so releases must keep decaying there.
        // Straight blocks still track the interrupt phase so a later
        // stall resumes on grid instead of firing spuriously.
        let stalled = hasVoices && !markersSinceRender
        markersSinceRender = false
        if !hasVoices || stalled {
            renderSplit(
                left: left, right: right, frameCount: frameCount, chip: chip, resampler: resampler)
            return
        }
        let period = Double(Play5.irqClocks)
        clockAccumulator += clocksPerFrame * Double(frameCount)
        while clockAccumulator >= period { clockAccumulator -= period }
        renderStraight(
            left: left, right: right, frameCount: frameCount, chip: chip, resampler: resampler)
    }

    /// Render up to the next interrupt before updating the envelopes.
    /// Otherwise the result depends on the host's audio block size.
    private func renderSplit(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int, chip: OpaquePointer, resampler: WindowedSincResampler
    ) {
        let period = Double(Play5.irqClocks)
        while clockAccumulator >= period {
            clockAccumulator -= period
            driver.advanceStall()
        }
        let untilInterrupt = max(1, Int(ceil((period - clockAccumulator) / clocksPerFrame)))
        if untilInterrupt < frameCount {
            renderSplit(
                left: left, right: right, frameCount: untilInterrupt, chip: chip,
                resampler: resampler)
            let firstPeak = mixPeak
            renderSplit(
                left: left + untilInterrupt, right: right + untilInterrupt,
                frameCount: frameCount - untilInterrupt, chip: chip, resampler: resampler)
            mixPeak = (max(firstPeak.l, mixPeak.l), max(firstPeak.r, mixPeak.r))
            return
        }
        clockAccumulator += clocksPerFrame * Double(frameCount)
        renderStraight(
            left: left, right: right, frameCount: frameCount, chip: chip, resampler: resampler)
    }

    private func renderStraight(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int, chip: OpaquePointer, resampler: WindowedSincResampler
    ) {
        // Exactly the native samples the resampler asks for: its window then
        // stays the same size from block to block, so the delay never drifts.
        let nativeCount = min(resampler.inputNeeded(forOutputs: frameCount), nativeBuffer.count)
        nativeBuffer.withUnsafeMutableBufferPointer {
            cym2203_generate(chip, $0.baseAddress!, UInt32(nativeCount))
        }
        let produced = monoBuffer.withUnsafeMutableBufferPointer { mono -> Int in
            nativeBuffer.withUnsafeBufferPointer {
                resampler.process(
                    $0.baseAddress!, count: nativeCount, into: mono.baseAddress!,
                    capacity: frameCount)
            }
        }
        for index in produced..<frameCount { monoBuffer[index] = 0 }

        // Constant multiplies; the smoother steps once per sample.
        let trim = Self.trimGain
        let coefficient = dcCoefficient
        var input = dcInput
        var blocked = dcOutput
        var peak: Float = 0
        for index in 0..<frameCount {
            let sample = monoBuffer[index] * trim
            blocked = sample - input + coefficient * blocked
            input = sample
            let value = blocked * masterVol.next()
            left[index] = value
            right[index] = value
            let magnitude = abs(value)
            if magnitude > peak { peak = magnitude }
        }
        dcInput = input
        dcOutput = blocked
        mixPeak = (peak, peak)
    }

    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        return driver.channels[Int(channel)].soundingKey != nil ? mixPeak : (0, 0)
    }

    private func resetState() {
        clockAccumulator = 0
        driver.silence()
        dcInput = 0
        dcOutput = 0
        mixPeak = (0, 0)
    }
}
