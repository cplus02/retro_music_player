import AVFAudio
// SPDX-License-Identifier: GPL-3.0-or-later
// macOS Audio Unit instrument backend (ENGINE_SPEC §7.2 item 5).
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

public final class AudioUnitBackend: PeakReportingBackend, RuntimeFailureReportingBackend,
    @unchecked Sendable
{
    public static let maxBlockFrames = 4096
    // Worst single-producer burst: a full-port chase (≈16 ch × ~150 =
    // ~2.4k: drum + selection + RPN + all controllers) plus a block's
    // events and resets. 8192 holds several bursts with margin; the old
    // 2048 trapped on the first AU seek-chase (audio session interruption found it via setBackend).
    private static let queueCapacity = 8192
    private static let umpListBytes = 8192
    private static let channelCount = 16

    public let id = "audiounit"
    public var listeningTrimDB: Float { supportsGSRhythmPart ? -4.4 : 0 }
    public let displayName = "Audio Unit"
    public let supportedPortCount = 1
    /// Native MIDI stream (no presetSelection) + sample-accurate offsets.
    public let capabilities: BackendCapabilities = [.masterVolume, .sampleAccurate]

    private struct QueuedMIDI {
        var offset: Int32
        var message: MIDIMessage
    }

    private enum MIDIMessage {
        case voice(length: UInt8, bytes: (UInt8, UInt8, UInt8))
        case gsRhythmPart(RhythmPart)
    }

    /// DLSMusicDevice accepts GS DT1 "Use for Rhythm Part" (40 1p 15)
    /// directly, without translating the song's Bank Select messages.
    private struct RhythmPart {
        let address: UInt8
        let value: UInt8

        init(channel: UInt8, isDrum: Bool) {
            // GS part 0 is Ch10, parts 1–9 are Ch1–9, then Ch11–16.
            let part = channel < 9 ? channel + 1 : (channel == 9 ? 0 : channel)
            address = 0x10 | part
            value = isDrum ? 1 : 0
        }

        var checksum: UInt8 { (0 &- 0x40 &- address &- 0x15 &- value) & 0x7F }
    }

    private let selection: AudioUnitSelection
    private let preferLegacyMIDI: Bool
    private var avUnit: AVAudioUnitMIDIInstrument?
    private var renderBlock: AURenderBlock?
    private var listBlock: AUMIDIEventListBlock?
    private var eventBlock: AUScheduleMIDIEventBlock?
    private var useLegacyMIDI = false
    private var supportsGSRhythmPart = false
    private var currentSampleRate: Double = 48_000
    /// Main queue slots (≤ capacity physical). Overflow admissions
    /// tombstone victims to nil; `compactQueueForFlush` restores a dense
    /// live prefix at flush. See `enqueue`.
    private var queue: [QueuedMIDI?] = []
    /// Note-off-like events admitted past a full queue, in arrival order.
    /// Bounded by the victim count (≤ capacity), pre-reserved: no realloc.
    private var overflowOffs: [QueuedMIDI] = []
    private var liveMainCount = 0
    private var evictableCount = 0
    private var evictCursor = 0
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
    /// Latched when the MIDI queue overflows (see `enqueue`); reported once
    /// via `consumeRuntimeFailure` as `.midiQueueOverflow`.
    private var overflowLatched = false
    private var droppedMIDIEvents = 0

    public init(
        selection: AudioUnitSelection = .default, preferLegacyMIDI: Bool = false
    ) {
        self.selection = selection
        self.preferLegacyMIDI = preferLegacyMIDI
        queue.reserveCapacity(Self.queueCapacity)
        overflowOffs.reserveCapacity(Self.queueCapacity)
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
        let component = info.componentDescription
        let unit = AVAudioUnitMIDIInstrument(audioComponentDescription: component)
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
        supportsGSRhythmPart =
            component.componentManufacturer == kAudioUnitManufacturer_Apple
            && component.componentSubType == kAudioUnitSubType_DLSSynth
        currentSampleRate = sampleRate
        queue.removeAll(keepingCapacity: true)
        overflowOffs.removeAll(keepingCapacity: true)
        liveMainCount = 0
        evictableCount = 0
        evictCursor = 0
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
        mixPeak = (0, 0)
        sampleTimeBase = 0
        overflowLatched = false
        droppedMIDIEvents = 0
    }

    /// Test seams (scalars only; safe anywhere).
    func midiPathForTesting() -> String {
        useLegacyMIDI ? "legacyEvent" : "eventList"
    }

    func renderSampleTimeForTesting() -> Int64 { sampleTimeBase }

    /// Whether GS DT1 "Use for Rhythm Part" is applied (only Apple's
    /// DLSMusicDevice; every other AU receives Bank/Program untouched).
    func appliesGSRhythmPartForTesting() -> Bool { supportsGSRhythmPart }

    /// Dropped-event count since `configure` (control-side test seam).
    func droppedMIDIEventsForTesting() -> Int { droppedMIDIEvents }

    /// True only the first time after a queue overflow (render thread).
    public func consumeRuntimeFailure() -> Bool {
        guard overflowLatched else { return false }
        overflowLatched = false
        return true
    }

    public var runtimeFailureDiagnostic: DiagnosticCode { .midiQueueOverflow }

    /// Wire bytes of the not-yet-rendered queue (control-side test seam;
    /// allocates, never call from the render thread). GS DT1 is returned as
    /// the full SysEx frame.
    func queuedBytesForTesting() -> [[UInt8]] {
        let live = queue.compactMap { $0 } + overflowOffs
        return live.map { item in
            switch item.message {
            case .voice(let length, let bytes):
                return Array([bytes.0, bytes.1, bytes.2].prefix(Int(length)))
            case .gsRhythmPart(let part):
                return [
                    0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, part.address, 0x15, part.value,
                    part.checksum, 0xF7,
                ]
            }
        }
    }

    // MARK: - RT side (cached C blocks only; zero alloc, no Obj-C)

    /// MIDI reset sequence per channel (CC120/CC123 + §5.5 defaults). NEVER
    /// calls AUAudioUnit.reset() — that is an Obj-C call, banned on RT.
    public func reset(port: UInt8, standard: MIDIStandard) {
        guard port == 0, renderBlock != nil else { return }
        let pbs: UInt8 = standard == .mt32 ? 12 : 2
        for channel: UInt8 in 0..<16 {
            enqueue(offset: 0, channel: channel, data: (120, 0))
            enqueue(offset: 0, channel: channel, data: (123, 0))
            enqueueRhythmPart(offset: 0, channel: channel, isDrum: channel == 9)
            enqueue(offset: 0, channel: channel, data: (0, 0))
            enqueue(offset: 0, channel: channel, data: (32, 0))
            enqueueProgram(offset: 0, channel: channel, program: 0)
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
            for cc: UInt8 in 70...79 {
                enqueue(offset: 0, channel: channel, data: (cc, 64))
            }
            enqueue(offset: 0, channel: channel, data: (91, 40))
            enqueue(offset: 0, channel: channel, data: (93, 0))
            enqueue(offset: 0, channel: channel, data: (94, 0))
            enqueueBend(offset: 0, channel: channel, value: 8192)
            enqueueRPN(channel: channel, parameter: 0, msb: pbs, lsb: 0)
            enqueueRPN(channel: channel, parameter: 1, msb: 64, lsb: 0)
            enqueueRPN(channel: channel, parameter: 2, msb: 64)
            enqueueRPN(channel: channel, parameter: 5, msb: 0, lsb: 64)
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
                enqueueProgram(offset: offset, channel: ch, program: program)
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
            case .setDrumChannel(let isDrum):
                enqueueRhythmPart(offset: offset, channel: ch, isDrum: isDrum)
            case .selectPreset, .pitchBendRange, .channelFineTuning,
                .channelCoarseTuning, .modDepthRange,
                .drumKeyParameter, .clearChannelDrumKeyParameters, .sysEx,
                .tuningSelect, .sf2Generator, .awe32Parameter, .nativeParametersClear:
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

    /// Pre-gain mix peak, gated by channel activity (an idle channel
    /// reports silence, not the mix).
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

    private func enqueueProgram(offset: Int32, channel: UInt8, program: UInt8) {
        enqueueVoice(
            offset: offset, status: 0xC0, channel: channel, data1: program,
            data2: 0, length: 2
        )
    }

    private func enqueueRPN(channel: UInt8, parameter: UInt8, msb: UInt8, lsb: UInt8? = nil) {
        enqueue(offset: 0, channel: channel, data: (101, 0))
        enqueue(offset: 0, channel: channel, data: (100, parameter))
        enqueue(offset: 0, channel: channel, data: (6, msb))
        if let lsb {
            enqueue(offset: 0, channel: channel, data: (38, lsb))
        }
    }

    private func enqueueRhythmPart(offset: Int32, channel: UInt8, isDrum: Bool) {
        guard supportsGSRhythmPart else { return }
        enqueue(
            offset: offset, message: .gsRhythmPart(RhythmPart(channel: channel, isDrum: isDrum)))
    }

    private func enqueueVoice(
        offset: Int32, status: UInt8, channel: UInt8, data1: UInt8, data2: UInt8,
        length: UInt8 = 3
    ) {
        enqueue(
            offset: offset,
            message: .voice(length: length, bytes: (status | (channel & 0x0F), data1, data2))
        )
    }

    private func enqueue(offset: Int32, message: MIDIMessage) {
        if queue.count < Self.queueCapacity {
            queue.append(QueuedMIDI(offset: offset, message: message))
            liveMainCount += 1
            if !Self.isNoteOffLike(message) { evictableCount += 1 }
            return
        }
        // Queue full (e.g. a black-MIDI burst on one tick): never trap, and
        // never scan/remove quadratically. Note-off-like messages are still
        // admitted — tombstoning (nil) the next evictable slot at/after the
        // monotonic `evictCursor` and appending to the pre-reserved
        // overflow buffer — so a burst cannot strand a sounding note.
        // Admissions are bounded by the victim count (≤ capacity), the
        // cursor only moves forward, and `evictableCount == 0` rejects in
        // O(1): every overflow event costs amortized O(1) (≤ one lap of
        // capacity simple checks worst case), zero allocation. Flush order
        // is live main slots in original order, then overflow arrivals.
        // Anything not admitted drops; either loss latches a one-shot
        // `.midiQueueOverflow` diagnostic.
        overflowLatched = true
        droppedMIDIEvents += 1
        if Self.isNoteOffLike(message), evictableCount > 0 {
            admitOverflowNoteOff(QueuedMIDI(offset: offset, message: message))
        }
    }

    /// Tombstones the first evictable slot at/after `evictCursor` (wrapping
    /// at most one lap) and appends the admitted note-off. Callers gate on
    /// `evictableCount > 0`, so a victim exists.
    private func admitOverflowNoteOff(_ entry: QueuedMIDI) {
        let count = queue.count
        var scanned = 0
        while scanned < count {
            if evictCursor >= count { evictCursor = 0 }
            let slot = evictCursor
            evictCursor += 1
            scanned += 1
            if let victim = queue[slot], !Self.isNoteOffLike(victim.message) {
                queue[slot] = nil
                liveMainCount -= 1
                evictableCount -= 1
                overflowOffs.append(entry)
                return
            }
        }
    }

    private static func isNoteOffLike(_ message: MIDIMessage) -> Bool {
        guard case .voice(_, let bytes) = message else { return false }
        let kind = bytes.0 & 0xF0
        return kind == 0x80 || (kind == 0x90 && bytes.2 == 0)
            || (kind == 0xB0 && (bytes.1 == 120 || bytes.1 == 123))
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
        compactQueueForFlush()
        if useLegacyMIDI {
            flushLegacy()
        } else {
            flushEventLists()
        }
        queue.removeAll(keepingCapacity: true)
        liveMainCount = 0
        evictableCount = 0
        evictCursor = 0
    }

    /// Restores the dense live prefix the flush walks expect: live main
    /// entries in original order, then overflow arrivals. In place, zero
    /// alloc (overflow count ≤ tombstone count ≤ physical slots).
    private func compactQueueForFlush() {
        guard liveMainCount < queue.count || !overflowOffs.isEmpty else { return }
        var write = 0
        for read in 0..<queue.count {
            if let entry = queue[read] {
                queue[write] = entry
                write += 1
            }
        }
        for entry in overflowOffs {
            queue[write] = entry
            write += 1
        }
        overflowOffs.removeAll(keepingCapacity: true)
        if write < queue.count { queue.removeLast(queue.count - write) }
    }

    private func flushLegacy() {
        guard let eventBlock else { return }
        for slot in queue {
            guard let entry = slot else { continue }
            let time = sampleTimeBase + Int64(entry.offset)
            switch entry.message {
            case .voice(let length, let bytes):
                withUnsafeBytes(of: bytes) { raw in
                    eventBlock(time, 0, Int(length), raw.bindMemory(to: UInt8.self).baseAddress!)
                }
            case .gsRhythmPart(let part):
                let bytes: InlineArray<11, UInt8> = [
                    0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, part.address, 0x15,
                    part.value, part.checksum, 0xF7,
                ]
                withUnsafeBytes(of: bytes) { raw in
                    eventBlock(time, 0, raw.count, raw.bindMemory(to: UInt8.self).baseAddress!)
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
            let offset = queue[runStart]!.offset
            var runEnd = runStart + 1
            while runEnd < queue.count && queue[runEnd]!.offset == offset {
                runEnd += 1
            }
            flushOneList(from: runStart, to: runEnd, time: sampleTimeBase + Int64(offset))
            runStart = runEnd
        }
    }

    private func flushOneList(from: Int, to: Int, time: Int64) {
        guard let listBlock, from < to else { return }
        // The Swift import reports a non-optional packet (the C "null when
        // full" is invisible), so budget for 400 packets of 1–2 words (up
        // to 20 bytes each), even without coalescing the common timestamp.
        let timestamp = UInt64(bitPattern: time)
        var index = from
        while index < to {
            var budget = 400
            var packet = MIDIEventListInit(umpList, ._1_0)
            packets: while index < to && budget > 0 {
                switch queue[index]!.message {
                case .voice(_, let bytes):
                    var word = umpWord(status: bytes.0, data1: bytes.1, data2: bytes.2)
                    packet = withUnsafePointer(to: &word) {
                        MIDIEventListAdd(umpList, Self.umpListBytes, packet, timestamp, 1, $0)
                    }
                    budget -= 1
                case .gsRhythmPart(let part):
                    guard budget >= 2 else { break packets }
                    // SysEx7 Start (6 bytes) and End (3 bytes), without F0/F7.
                    let words: InlineArray<4, UInt32> = [
                        0x3016_4110, 0x4212_4000 | UInt32(part.address),
                        0x3033_1500 | UInt32(part.value), UInt32(part.checksum) << 24,
                    ]
                    packet = withUnsafePointer(to: words) {
                        $0.withMemoryRebound(to: UInt32.self, capacity: 4) {
                            MIDIEventListAdd(umpList, Self.umpListBytes, packet, timestamp, 4, $0)
                        }
                    }
                    budget -= 2
                }
                index += 1
            }
            _ = listBlock(time, 0, umpList)
        }
    }

    /// MIDI 1.0 channel-voice UMP word (messageType 2, group 0).
    private func umpWord(status: UInt8, data1: UInt8, data2: UInt8) -> UInt32 {
        0x2000_0000 | UInt32(status) << 16 | UInt32(data1) << 8 | UInt32(data2)
    }
}
