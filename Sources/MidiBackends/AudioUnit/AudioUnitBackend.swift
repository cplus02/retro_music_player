import AVFAudio
// SPDX-License-Identifier: GPL-3.0-or-later
// E24: macOS Audio Unit instrument backend (ENGINE_SPEC §7.2 item 5).
//
// Hosts one kAudioUnitType_MusicDevice (default: Apple DLSMusicDevice).
// Setup (control-side): instantiate AVAudioUnitMIDIInstrument, set the
// output bus to 48 kHz Float32 non-interleaved stereo, cache the render +
// MIDI C blocks BEFORE allocateRenderResources (SDK order), then allocate.
// Render (RT): ONLY the cached C blocks run — zero Obj-C messages, zero
// heap allocation. MIDI from send() accumulates in a preallocated queue and
// flushes at render start with per-message AUEventSampleTime = the running
// sample counter + sampleOffset (.sampleAccurate).
//
// MIDI path: scheduleMIDIEventListBlock (UMP) preferred; when nil the
// backend falls back to scheduleMIDIEventBlock (raw bytes). A test seam
// (preferLegacyMIDI) forces the legacy path when available.
//
// Threading (@unchecked Sendable): the exclusive owner alone may call at any
// moment (§7.4). Control side: configure(). RT side: send/render/reset/
// set*/allNotesOff/allSoundOff/peak. reset() sends a MIDI reset sequence —
// it NEVER calls AUAudioUnit.reset() (spec decision 22).
import AudioToolbox
import CoreMIDI
import Foundation
import MidiCompat
import MidiEngineCore

public final class AudioUnitBackend: PeakReportingBackend, @unchecked Sendable {
    public static let maxBlockFrames = 4096
    // Worst single-producer burst: a full-port chase (≈16 ch × ~150 =
    // ~2.4k: drum + selection + RPN + all controllers) plus a block's
    // events and resets. 8192 holds several bursts with margin; the old
    // 2048 trapped on the first AU seek-chase (R3 found it via setBackend).
    private static let queueCapacity = 8192
    private static let umpListBytes = 8192
    private static let channelCount = 16

    public let id = "audiounit"
    public let displayName = "Audio Unit"
    public let supportedPortCount = 1
    /// Native MIDI stream (no presetSelection) + sample-accurate offsets.
    public let capabilities: BackendCapabilities = [.masterVolume, .sampleAccurate]

    /// One queued MIDI message (channel voice only, ≤3 bytes).
    private struct QueuedMIDI {
        var offset: Int32
        var length: UInt8
        var bytes: (UInt8, UInt8, UInt8)
    }

    private let selection: AudioUnitSelection
    private let preferLegacyMIDI: Bool
    private var avUnit: AVAudioUnitMIDIInstrument?
    private var renderBlock: AURenderBlock?
    private var listBlock: AUMIDIEventListBlock?
    private var eventBlock: AUScheduleMIDIEventBlock?
    private var useLegacyMIDI = false
    private var currentSampleRate: Double = 48_000
    private var queue: [QueuedMIDI] = []
    private var umpRaw: UnsafeMutableRawPointer
    private var umpList: UnsafeMutablePointer<MIDIEventList>
    private var ablRaw: UnsafeMutableRawPointer
    private var abl: UnsafeMutablePointer<AudioBufferList>
    private var tsRaw: UnsafeMutableRawPointer
    private var tsPtr: UnsafeMutablePointer<AudioTimeStamp>
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    private var activeCounts: [UInt8]
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    private var sampleTimeBase: Int64 = 0

    public init(
        selection: AudioUnitSelection = .default, preferLegacyMIDI: Bool = false
    ) {
        self.selection = selection
        self.preferLegacyMIDI = preferLegacyMIDI
        queue.reserveCapacity(Self.queueCapacity)
        umpRaw = UnsafeMutableRawPointer.allocate(
            byteCount: Self.umpListBytes, alignment: 16
        )
        umpList = umpRaw.bindMemory(to: MIDIEventList.self, capacity: 1)
        ablRaw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size,
            alignment: 16
        )
        abl = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)
        tsRaw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioTimeStamp>.size, alignment: 8
        )
        memset(tsRaw, 0, MemoryLayout<AudioTimeStamp>.size)
        tsPtr = tsRaw.bindMemory(to: AudioTimeStamp.self, capacity: 1)
        tsPtr.pointee.mFlags = .sampleTimeValid
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
    }

    deinit {
        umpRaw.deallocate()
        ablRaw.deallocate()
        tsRaw.deallocate()
    }

    // MARK: - Control side (setup; never RT)

    public var sampleRate: Double { currentSampleRate }

    public func configure(sampleRate: Double) throws {
        // The engine runs a fixed 48 kHz graph (§7.3); anything else is a
        // caller bug, failed loudly here rather than mis-rendered.
        guard sampleRate == 48_000 else {
            throw EngineError.backendInitFailed(
                "audiounit: only 48 kHz supported (got \(sampleRate))"
            )
        }
        guard let info = AudioUnitEnumerator.resolve(selection) else {
            throw EngineError.backendInitFailed(
                "audiounit: no component matches \(selection)"
            )
        }
        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: 2
        )
        guard let format else {
            throw EngineError.backendInitFailed("audiounit: format build failed")
        }
        let unit = AVAudioUnitMIDIInstrument(
            audioComponentDescription: info.componentDescription
        )
        do {
            try unit.withAUAudioUnit { au in
                guard au.outputBusses.count >= 1 else {
                    throw EngineError.backendInitFailed(
                        "audiounit: component has no output bus"
                    )
                }
                try au.outputBusses[0].setFormat(format)
                au.maximumFramesToRender = UInt32(Self.maxBlockFrames)
                // Cache every C block BEFORE allocating (SDK order).
                renderBlock = au.renderBlock
                listBlock = au.scheduleMIDIEventListBlock
                eventBlock = au.scheduleMIDIEventBlock
                if preferLegacyMIDI {
                    useLegacyMIDI = eventBlock != nil
                } else {
                    useLegacyMIDI = listBlock == nil
                }
                guard listBlock != nil || eventBlock != nil else {
                    throw EngineError.backendInitFailed(
                        "audiounit: component has no MIDI input"
                    )
                }
                try au.allocateRenderResources()
            }
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.backendInitFailed(
                "audiounit: setup failed (\(error.localizedDescription))"
            )
        }
        avUnit = unit  // retained; never touched on RT
        currentSampleRate = sampleRate
        queue.removeAll(keepingCapacity: true)
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
        mixPeak = (0, 0)
        sampleTimeBase = 0
    }

    /// Test seams (scalars only; safe anywhere).
    public func midiPathForTesting() -> String {
        useLegacyMIDI ? "legacyEvent" : "eventList"
    }

    public func renderSampleTimeForTesting() -> Int64 { sampleTimeBase }

    // MARK: - RT side (cached C blocks only; zero alloc, no Obj-C)

    /// MIDI reset sequence per channel (CC120/CC123 + §5.5 defaults). NEVER
    /// calls AUAudioUnit.reset() — that is an Obj-C call, banned on RT.
    public func reset(port: UInt8, standard: MIDIStandard) {
        guard port == 0, renderBlock != nil else { return }
        let pbs: UInt8 = standard == .mt32 ? 12 : 2
        for channel: UInt8 in 0..<16 {
            enqueue(offset: 0, channel: channel, data: (120, 0))
            enqueue(offset: 0, channel: channel, data: (123, 0))
            enqueue(offset: 0, channel: channel, data: (7, 100))
            enqueue(offset: 0, channel: channel, data: (11, 127))
            enqueue(offset: 0, channel: channel, data: (10, 64))
            enqueue(offset: 0, channel: channel, data: (8, 64))
            enqueue(offset: 0, channel: channel, data: (1, 0))
            enqueue(offset: 0, channel: channel, data: (64, 0))
            enqueue(offset: 0, channel: channel, data: (66, 0))
            enqueue(offset: 0, channel: channel, data: (67, 0))
            enqueue(offset: 0, channel: channel, data: (69, 0))
            enqueue(offset: 0, channel: channel, data: (5, 0))
            enqueue(offset: 0, channel: channel, data: (65, 0))
            enqueue(offset: 0, channel: channel, data: (91, 40))
            enqueue(offset: 0, channel: channel, data: (93, 0))
            enqueue(offset: 0, channel: channel, data: (94, 0))
            enqueueBend(offset: 0, channel: channel, value: 8192)
            enqueue(offset: 0, channel: channel, data: (101, 0))
            enqueue(offset: 0, channel: channel, data: (100, 0))
            enqueue(offset: 0, channel: channel, data: (6, pbs))
            enqueue(offset: 0, channel: channel, data: (38, 0))
            enqueue(offset: 0, channel: channel, data: (101, 127))
            enqueue(offset: 0, channel: channel, data: (100, 127))
        }
        for i in activeCounts.indices {
            activeCounts[i] = 0
        }
        masterVol.snapTo(1.0)
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard renderBlock != nil else { return }
        for timed in events {
            guard timed.port == 0, timed.channel < 16 else { continue }
            let ch = timed.channel
            let offset = max(0, timed.sampleOffset)
            switch timed.event {
            case .noteOn(let note, let velocity):
                enqueueVoice(
                    offset: offset, status: 0x90, channel: ch, data1: note,
                    data2: velocity
                )
                if velocity == 0 {
                    clearActive(ch)
                } else {
                    markActive(ch)
                }
            case .noteOff(let note, let velocity):
                enqueueVoice(
                    offset: offset, status: 0x80, channel: ch, data1: note,
                    data2: velocity
                )
                clearActive(ch)
            case .controlChange(let controller, let value):
                enqueueVoice(
                    offset: offset, status: 0xB0, channel: ch, data1: controller,
                    data2: value
                )
            case .programChange(let program):
                enqueueVoice(
                    offset: offset, status: 0xC0, channel: ch, data1: program,
                    data2: 0, length: 2
                )
            case .pitchBend(let value):
                enqueueVoice(
                    offset: offset, status: 0xE0, channel: ch,
                    data1: UInt8(value & 0x7F), data2: UInt8((value >> 7) & 0x7F)
                )
            case .channelPressure(let pressure):
                enqueueVoice(
                    offset: offset, status: 0xD0, channel: ch, data1: pressure,
                    data2: 0, length: 2
                )
            case .polyPressure(let note, let pressure):
                enqueueVoice(
                    offset: offset, status: 0xA0, channel: ch, data1: note,
                    data2: pressure
                )
            case .setDrumChannel:
                break  // Fixed GM drum map (ch 10); nothing to switch.
            case .selectPreset, .pitchBendRange, .channelFineTuning,
                .channelCoarseTuning, .modDepthRange, .voiceShaping,
                .drumKeyParameter, .sysEx:
                break  // Unreachable: caps exclude catalog/MTS/raw paths.
            }
        }
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port == 0 else { return }
        masterVol.setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        // Unreachable (no .masterTuning cap): silent no-op.
    }

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        // Unreachable (no effect caps): silent no-op.
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        // Unreachable (no .octaveTuning cap): silent no-op.
    }

    public func allNotesOff(port: UInt8?) {
        guard port == nil || port == 0, renderBlock != nil else { return }
        for channel: UInt8 in 0..<16 {
            enqueue(offset: 0, channel: channel, data: (123, 0))
        }
        for i in activeCounts.indices {
            activeCounts[i] = 0
        }
    }

    public func allSoundOff(port: UInt8?) {
        guard port == nil || port == 0, renderBlock != nil else { return }
        for channel: UInt8 in 0..<16 {
            enqueue(offset: 0, channel: channel, data: (120, 0))
        }
        for i in activeCounts.indices {
            activeCounts[i] = 0
        }
    }

    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(
            frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)"
        )
        guard let renderBlock else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        flushMIDI()
        let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        abl.pointee.mNumberBuffers = 2
        abl.pointee.mBuffers.mNumberChannels = 1
        abl.pointee.mBuffers.mDataByteSize = byteSize
        abl.pointee.mBuffers.mData = UnsafeMutableRawPointer(left)
        let second = ablRaw.advanced(by: MemoryLayout<AudioBufferList>.size)
            .assumingMemoryBound(to: AudioBuffer.self)
        second.pointee = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(right)
        )
        tsPtr.pointee.mSampleTime = Float64(sampleTimeBase)
        var flags = AudioUnitRenderActionFlags(rawValue: 0)
        let status = renderBlock(
            &flags, tsPtr, UInt32(frameCount), 0, abl, nil
        )
        if status != 0 {
            // Defensive: never propagate garbage on AU failure.
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            mixPeak = (0, 0)
        } else {
            var peakL: Float = 0
            var peakR: Float = 0
            for i in 0..<frameCount {
                peakL = max(peakL, abs(left[i]))
                peakR = max(peakR, abs(right[i]))
                let gain = masterVol.next()
                left[i] *= gain
                right[i] *= gain
            }
            mixPeak = (peakL, peakR)
        }
        sampleTimeBase += Int64(frameCount)
    }

    /// Pre-gain mix peak, gated by channel activity (same convention as
    /// ADLMIDIBackend: the honest single-output approximation).
    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        return activeCounts[Int(channel)] > 0 ? mixPeak : (0, 0)
    }

    // MARK: - Private RT helpers (all zero-alloc, no Obj-C)

    private func enqueue(offset: Int32, channel: UInt8, data: (UInt8, UInt8)) {
        enqueueVoice(
            offset: offset, status: 0xB0, channel: channel, data1: data.0,
            data2: data.1
        )
    }

    private func enqueueBend(offset: Int32, channel: UInt8, value: UInt16) {
        enqueueVoice(
            offset: offset, status: 0xE0, channel: channel,
            data1: UInt8(value & 0x7F), data2: UInt8((value >> 7) & 0x7F)
        )
    }

    private func enqueueVoice(
        offset: Int32, status: UInt8, channel: UInt8, data1: UInt8, data2: UInt8,
        length: UInt8 = 3
    ) {
        precondition(
            queue.count < Self.queueCapacity, "MIDI queue overflow (E24 bug)"
        )
        queue.append(
            QueuedMIDI(
                offset: offset, length: length,
                bytes: (status | (channel & 0x0F), data1, data2)
            ))
    }

    private func markActive(_ channel: UInt8) {
        let count = Int(activeCounts[Int(channel)])
        activeCounts[Int(channel)] = UInt8(min(255, count + 1))
    }

    private func clearActive(_ channel: UInt8) {
        let count = Int(activeCounts[Int(channel)])
        activeCounts[Int(channel)] = UInt8(max(0, count - 1))
    }

    private func flushMIDI() {
        if useLegacyMIDI {
            flushLegacy()
        } else {
            flushEventLists()
        }
        queue.removeAll(keepingCapacity: true)
    }

    private func flushLegacy() {
        guard let eventBlock else { return }
        for i in queue.indices {
            let time = sampleTimeBase + Int64(queue[i].offset)
            let length = queue[i].length
            withUnsafePointer(to: &queue[i].bytes) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 3) { bytes in
                    eventBlock(time, 0, Int(length), bytes)
                }
            }
        }
    }

    /// One event list per maximal equal-offset run (each message lands on
    /// exactly its AUEventSampleTime; order-independent by construction).
    private func flushEventLists() {
        guard listBlock != nil else { return }
        var runStart = 0
        while runStart < queue.count {
            let offset = queue[runStart].offset
            var runEnd = runStart + 1
            while runEnd < queue.count && queue[runEnd].offset == offset {
                runEnd += 1
            }
            flushOneList(from: runStart, to: runEnd, time: sampleTimeBase + Int64(offset))
            runStart = runEnd
        }
    }

    private func flushOneList(from: Int, to: Int, time: Int64) {
        guard let listBlock, from < to else { return }
        // The Swift import reports a non-optional packet (the C "null when
        // full" is invisible), so chunk manually: 400 one-word messages
        // ≈ 6.4 KB worst case, safely inside the 8 KB list.
        var chunkStart = from
        while chunkStart < to {
            let chunkEnd = min(to, chunkStart + 400)
            var packet = MIDIEventListInit(umpList, ._1_0)
            for i in chunkStart..<chunkEnd {
                var word = umpWord(
                    status: queue[i].bytes.0, data1: queue[i].bytes.1,
                    data2: queue[i].length >= 3 ? queue[i].bytes.2 : 0
                )
                packet = withUnsafePointer(to: &word) { words in
                    MIDIEventListAdd(
                        umpList, Self.umpListBytes, packet,
                        UInt64(bitPattern: time), 1, words
                    )
                }
            }
            _ = listBlock(time, 0, umpList)
            chunkStart = chunkEnd
        }
    }

    /// MIDI 1.0 channel-voice UMP word (messageType 2, group 0).
    private func umpWord(status: UInt8, data1: UInt8, data2: UInt8) -> UInt32 {
        0x2000_0000 | UInt32(status) << 16 | UInt32(data1) << 8 | UInt32(data2)
    }
}
