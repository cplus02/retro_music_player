// SPDX-License-Identifier: GPL-3.0-or-later
// MT-32 / CM-32L: 88emu runs the board firmware, DAC and reverb. Queue
// uploads and subsequent shorts in wire order, rendering up to each due
// sample. The last packet must finish on the emulated UART before play.

import MidiCompat
import MidiEngineCore
import Synchronization

/// Clean saturates new-type LA board overdrive instead of folding it back.
/// 88emu retains the original DAC wiring for old-type MT-32 boards.
public enum MT32DACMode: Sendable, Equatable {
    case clean
    case accurate
}

// MARK: - Listening calibration

extension MT32Backend {
    /// Fixed listening-only trim per LA board type, measured on
    /// `TestData/Licensed/generated/calibration/output_level.mid` with `--raw`
    /// against the −27 LUFS target (`TestData/Licensed/README.md`, v2).
    ///
    /// Measured 2026-12-29, 48 kHz, 34 s window:
    /// - MT-32 1.04/1.05/1.06/1.07/BlueRidge: −19.0 … −19.1 LUFS → −7.9 dB
    /// - MT-32 2.04/2.06/2.07: −19.2 … −19.3 LUFS → −7.7 dB
    /// - CM-32L 1.00/1.02: −19.2 LUFS → −7.8 dB
    ///
    /// CM-32LN boots but produced no audio in that measurement (−70 LUFS), so it
    /// stays at unity until the device itself is fixed; unmeasured keys stay at
    /// unity by the same rule.
    package static func listeningTrimDB(forDeviceKey key: String) -> Float {
        switch key {
        case "cm32l": return -7.8
        case "mt322x": return -7.7
        case "mt321x": return -7.9
        default: return 0
        }
    }
}

// MARK: - Emulator seam (real lib + test fake)

/// The synth behind MT32Backend: the 88emu LA board or a test fake.
/// Lets unit tests verify pacing frames, shadow diffs, gating and ready
/// seeks end to end with zero copyrighted bytes anywhere.
public protocol MT32Emulator: AnyObject, Sendable {
    var listeningTrimDB: Float { get }
    var waitsForWire: Bool { get }
    var isOpen: Bool { get }
    var actualSampleRate: Double { get }
    func loadROMs(_ set: MT32ROMSet) throws
    func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws
    func close()
    func memoryByte(atLinear address: UInt32) -> UInt8?
    func playMessage(_ packed: UInt32)
    func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>)
    func renderFloat(
        interleavedInto: UnsafeMutablePointer<Float>, frameCount: Int
    )
}

extension MT32Emulator {
    public var listeningTrimDB: Float { 0 }
    public var waitsForWire: Bool { false }
    public func memoryByte(atLinear address: UInt32) -> UInt8? { nil }
}

private final class Emu88MT32Engine: MT32Emulator, @unchecked Sendable {
    private var roms: MT32ROMSet?
    private var synth: Emu88Synth?
    // The measured calibration belongs to the physical LA board, not injected synths.
    var listeningTrimDB: Float {
        guard let roms else { return MT32Backend.listeningTrimDB(forDeviceKey: "mt322x") }
        return MT32Backend.listeningTrimDB(forDeviceKey: MT32ROMManager.deviceKey(for: roms))
    }
    let waitsForWire = true
    var isOpen: Bool { synth != nil }
    private(set) var actualSampleRate: Double = 0

    func loadROMs(_ set: MT32ROMSet) throws {
        roms = set
    }

    func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws {
        guard let roms else { throw EngineError.romUnavailable }
        synth = try MT32ROMManager.withROMDirectory(for: roms) { directory in
            try Emu88Synth(
                directory: directory, deviceKey: MT32ROMManager.deviceKey(for: roms),
                sampleRate: sampleRate, cleanLaDAC: dacGeneration == 0)
        }
        actualSampleRate = sampleRate
    }

    func close() {
        synth = nil
        actualSampleRate = 0
    }

    func playMessage(_ packed: UInt32) { synth?.message(packed) }
    func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>) { synth?.sysex(bytes) }

    func renderFloat(interleavedInto stream: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard let synth else {
            stream.initialize(repeating: 0, count: frameCount * 2)
            return
        }
        synth.render(stream, frames: frameCount)
    }
}

// MARK: - Backend

/// MT-32 backend: single 16-channel port, native MIDI in, paced SysEx.
/// Control-side: init/loadROMs/configure/setActiveArena/beginDiff are
/// called pre-adopt or through RT commands (never raced). The Swift pacer
/// and render buffers are allocated up front; 88emu owns its internal queues.
public final class MT32Backend: PeakReportingBackend, PacingBackend,
    ArenaConsumingBackend, @unchecked Sendable
{
    public static let portCount = 1
    public static let channelCount = 16
    public static let engineSampleRate = 48_000.0
    public static let maxRenderFrames = 4096
    /// Ready-state silent-drive budget (load + ready seeks share it): 8M
    /// frames ≈ 167 s of audio — any sane diff drains far inside it.
    public static let maxSilentDriveFrames: Int64 = 8_000_000
    /// Chase-short hold buffer (a full 16-channel native chase is ~2K).
    public static let maxChaseShorts = 4096
    /// Chase shorts released per pacer feed (feeds run at block start and
    /// after every sub-block drain, so a full hold buffer clears within a
    /// render or two while each feed stays cheap).
    public static let chaseReleasePerFeed = 64
    /// Pop-loop spins per sub-block chunk (each pops up to
    /// `MT32SysExPacer.maxPopPerBlock` due messages; 8 × 64 far exceeds
    /// any reachable single-chunk backlog — see the render loop comment).
    private static let maxPopSpins = 8

    public let id = "mt32"
    public var listeningTrimDB: Float { emulator.listeningTrimDB }
    public let displayName = "MT-32"
    public let supportedPortCount = 1
    public let capabilities: BackendCapabilities = [.masterVolume, .rawSysEx, .nativeSustainPedal]
    public private(set) var sampleRate = 0.0

    private let emulator: any MT32Emulator
    private let partialCount: Int
    private let dacMode: MT32DACMode
    private var romFamily = MT32ROMFamily.unknown

    private var arena: PayloadArena?
    private var shadow = MT32ShadowMemory()
    private var pacer: MT32SysExPacer
    private var groupMParts: UInt8 = 0
    private var differ = MT32ShadowDiffer()
    private var chaseShorts: [MT32ChaseShort] = []
    private var chaseIndex = 0
    private let accelerateLoopRestore: Bool
    private var acceleratedRestore = false
    /// Per-channel RPN-select scratch for chase pruning (reused, never grows).
    private var pruneRPNMSB = [UInt8](repeating: 0xFF, count: 16)
    private var pruneRPNLSB = [UInt8](repeating: 0xFF, count: 16)
    private var pruneNRPNMask: UInt16 = 0
    /// Chase shorts dropped (buffer full — control-readable, pathological).
    public private(set) var droppedChaseShortCount = 0
    private let pacingRemaining = Atomic<Int64>(0)
    private let pacingPending = Atomic<Int>(0)
    /// RT-written diff flag mirror (control-side polling must not touch the
    /// RT-owned differ — a formal data race with benign-but-real risk).
    private let diffActiveFlag = Atomic<Bool>(false)

    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    private var activeCounts = [UInt8](repeating: 0, count: 16)
    private var sounding = [UInt64](repeating: 0, count: 128)
    /// Keep peaks active under CC64 and release held notes before CC123.
    private var sustainMask: UInt16 = 0
    private var sustainHeldCounts = [UInt8](repeating: 0, count: 16)
    /// All-Parameters-Reset DT1 (checksum 0x00; read-only, shared, RT-safe).
    private static let resetDT1: [UInt8] = [
        0xF0, 0x41, 0x10, 0x16, 0x12, 0x7F, 0x00, 0x00, 0x01, 0x00, 0xF7,
    ]
    private var interleaved: [Float] = []

    /// §5.2 lenient checksum fixes applied to live SysEx (control-readable).
    public private(set) var checksumFixCount = 0
    /// Live SysEx dropped (no arena, or pacer full — control-readable).
    public private(set) var droppedLiveSysExCount = 0
    /// Live short messages dropped while pacing (pacer full — control-readable).
    public private(set) var droppedLiveShortCount = 0

    public init(
        emulator: (any MT32Emulator)? = nil,
        partialCount: Int = 32,
        dacMode: MT32DACMode = .accurate,
        accelerateLoopRestore: Bool = false
    ) {
        self.accelerateLoopRestore = accelerateLoopRestore
        self.emulator = emulator ?? Emu88MT32Engine()
        pacer = MT32SysExPacer(waitsForWire: self.emulator.waitsForWire)
        self.partialCount = min(256, max(1, partialCount))
        self.dacMode = dacMode
        interleaved.reserveCapacity(Self.maxRenderFrames * 2)
        interleaved = [Float](repeating: 0, count: Self.maxRenderFrames * 2)
        chaseShorts.reserveCapacity(Self.maxChaseShorts)
    }

    // MARK: - Control-side setup

    public func loadROMs(_ set: MT32ROMSet) throws {
        try emulator.loadROMs(set)
        romFamily = set.family
    }

    public func configure(sampleRate: Double) throws {
        guard sampleRate == Self.engineSampleRate else {
            throw EngineError.backendInitFailed(
                "MT32Backend requires 48000 Hz (got \(sampleRate))"
            )
        }
        try emulator.open(
            sampleRate: sampleRate, partials: partialCount,
            dacGeneration: dacGeneration()
        )
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        self.sampleRate = sampleRate
    }

    public func setActiveArena(_ arena: PayloadArena?) {
        self.arena = arena
    }

    // MARK: - PacingBackend

    public var pacingFramesRemaining: Int64 {
        pacingRemaining.load(ordering: .relaxed)
    }

    public var pacingPendingCount: Int {
        pacingPending.load(ordering: .relaxed)
    }
    public var isDiffActive: Bool { diffActiveFlag.load(ordering: .relaxed) }

    public func beginDiff(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    ) {
        acceleratedRestore = false
        pacer.invalidate()
        differ.begin(writes: writes)
        fillChase(chaseShorts)
        diffActiveFlag.store(true, ordering: .relaxed)
        pacingPending.store(0, ordering: .relaxed)
        pacingRemaining.store(0, ordering: .relaxed)
    }

    public func beginSeekRestore(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) {
        beginDiff(writes: writes, chaseShorts: chaseShorts)
        // Only feedPacer's restore packets use this rate. Live messages, even
        // if queued during the drain, always retain their normal wire timing.
        acceleratedRestore = true
    }

    public func beginFold(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    ) -> Bool {
        // The inline first batch and later render feeds must use the same
        // spacing. Keep beginFold's empty-diff verdict and the drain barrier.
        acceleratedRestore = accelerateLoopRestore
        pacer.invalidate()
        fillChase(chaseShorts)
        let shadow = shadow
        differ.beginFold(writes: writes, live: shadow) { [self] bytes in
            pacer.tryEnqueue(bytes, acceleratedRestore: acceleratedRestore)
        }
        // Verdict: work remains (streaming, queued, or held chase) or the
        // fold is a proven no-op. (Invalidation safety: dropped packets are
        // either abandoned-timeline data or shadowed dups — both correct.)
        let pending =
            differ.isActive || pacer.pendingCount > 0
            || chaseIndex < chaseShorts.count
        publishPacingState()
        return pending
    }

    /// Holds (pruned) chase shorts for post-diff release. Prune rules mirror
    /// the library's MIDI switch exactly (Synth.cpp: honored are 1/6/7/10/
    /// 11/64/98-101/121/123-127): keep honored-and-constructive, drop the
    /// ignored — plus three judgment calls: 121/123-127 dropped despite
    /// honored (they would wipe chased state / kill notes the chase must
    /// not touch), bend-RPN DataEntry dropped at value 12 (the CompatEngine default;
    /// timbre-owned ranges win — explicit-12 RPN is the documented edge),
    /// DataEntry with no RPN selected dropped (would misroute on stale
    /// selection). Selectors (98-101) always kept (device must track CompatEngine).
    private func fillChase(_ shorts: [MT32ChaseShort]) {
        chaseShorts.removeAll(keepingCapacity: true)
        chaseIndex = 0
        for i in pruneRPNMSB.indices {
            pruneRPNMSB[i] = 0xFF
            pruneRPNLSB[i] = 0xFF
        }
        pruneNRPNMask = 0
        for short in shorts {
            guard chaseShorts.count < Self.maxChaseShorts else {
                droppedChaseShortCount += 1
                continue
            }
            if keepChase(short) {
                chaseShorts.append(short)
            }
        }
    }

    private func keepChase(_ short: MT32ChaseShort) -> Bool {
        let kind = short.status & 0xF0
        guard kind == 0xB0 else { return true }  // PC/bend/pressure honored
        let channel = Int(short.status & 0x0F)
        switch short.data1 {
        case 98, 99:
            pruneNRPNMask |= 1 << channel
            return true
        case 100:
            pruneNRPNMask &= ~(1 << channel)
            pruneRPNLSB[channel] = short.data2
            return true
        case 101:
            pruneNRPNMask &= ~(1 << channel)
            pruneRPNMSB[channel] = short.data2
            return true
        case 6:
            if pruneNRPNMask & (1 << channel) != 0 { return false }
            if pruneRPNMSB[channel] == 0, pruneRPNLSB[channel] == 0 {
                return short.data2 != 12  // timbre-owned default wins
            }
            return false  // RPN 1/2/5/none: unsupported by the device
        case 1, 7, 10, 11, 64:
            return true
        default:
            return false  // banks/shaping/unsupported/mode CCs: ignored
        }
    }

    // MARK: - MIDISinkBackend (RT)

    public func reset(port: UInt8, standard: MIDIStandard) {
        guard port == 0 else { return }
        // The device only resets on its own
        // Roland MT-32 All-Parameters-Reset DT1 (7F 00 00); GM/GS/XG/GM2
        // reset requests are dropped there, so they must not wipe custom
        // timbres / patch memory or re-send CC defaults here either. Only our
        // software tracking below (master gain) follows the generic reset;
        // note tracking stays truthful because the device keeps its notes.
        if standard == .mt32 {
            // Order volume/pan behind the reset; do not overwrite live expression or bend.
            let hadPending = pacer.pendingCount > 0
            Self.resetDT1.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
            for channel in 0..<16 {
                let status = UInt8(0xB0 | channel)
                withShort(status: status, data1: 7, data2: 100) { pacer.enqueue($0) }
                withShort(status: status, data1: 10, data2: 64) { pacer.enqueue($0) }
            }
            // If earlier paced messages are ahead of this reset, defer voice
            // clearing until resetDT1 actually delivers in recordShadow().
            if !hadPending {
                clearVoices(resetSustain: true)
            }
        }
        masterVol.snapTo(1.0)  // mirrors CompatEngine's tracked masterVolume = 1.0
        publishPacingState()
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        for timed in events {
            guard timed.port == 0, timed.channel < 16 else { continue }
            // Pop already-due paced messages before every event so anything
            // due at the current clock lands first. If unmatured paced items
            // remain (e.g. reset DT1 + CC7/CC10 defaults or multi-packet
            // mid-song timbre uploads), live shorts enqueue behind them in
            // FIFO wire order instead of overtaking them.
            drainDuePaced()
            let ch = timed.channel
            switch timed.event {
            case .noteOn(let note, let velocity):
                emitLiveShort(status: 0x90 | ch, data1: note, data2: velocity)
            case .noteOff(let note, let velocity):
                // Forwarded verbatim (velocity included); the device
                // ignores off velocity, the wire stays honest.
                emitLiveShort(status: 0x80 | ch, data1: note, data2: velocity)
            case .controlChange(let controller, let value):
                // Native path: every CC passes through raw for the
                // library to interpret (unknown CCs are ignored there).
                emitLiveShort(status: 0xB0 | ch, data1: controller, data2: value)
            case .programChange(let program):
                emitLiveShort(status: 0xC0 | ch, data1: program, data2: 0)
            case .pitchBend(let value):
                emitLiveShort(
                    status: 0xE0 | ch,
                    data1: UInt8(value & 0x7F),
                    data2: UInt8((value >> 7) & 0x7F)
                )
            case .channelPressure(let pressure):
                emitLiveShort(status: 0xD0 | ch, data1: pressure, data2: 0)
            case .polyPressure(let note, let pressure):
                emitLiveShort(status: 0xA0 | ch, data1: note, data2: pressure)
            case .sysEx(let handle):
                deliverLiveSysEx(handle: handle)
            case .setDrumChannel:
                break  // Rhythm routing lives in the device's channel map.
            case .selectPreset, .pitchBendRange, .channelFineTuning,
                .channelCoarseTuning, .modDepthRange,
                .drumKeyParameter, .clearChannelDrumKeyParameters, .tuningSelect, .sf2Generator, .awe32Parameter,
                .nativeParametersClear:
                break  // Unreachable: caps exclude catalog/MTS paths.
            }
        }
        publishPacingState()
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port == 0 else { return }
        masterVol.setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        // Unreachable (no .masterTuning cap): silent no-op.
    }

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        // Unreachable (no .reverb/.chorus cap): silent no-op.
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        // Unreachable (no .octaveTuning cap): silent no-op.
    }

    public func allNotesOff(port: UInt8?) {
        guard port == nil || port == 0 else { return }
        pacer.suppressPendingNoteOns()
        for channel in 0..<16 {
            emulator.playMessage(pack(UInt8(0xB0 | channel), 123, 0))
        }
        clearVoices(resetSustain: false)
    }

    public func allSoundOff(port: UInt8?) {
        guard port == nil || port == 0 else { return }
        pacer.suppressPendingNoteOns()
        // Release active sustain pedals before tracked offs and CC123.
        for channel in 0..<16 {
            if sustainMask & (1 << UInt16(channel)) != 0 {
                emulator.playMessage(pack(UInt8(0xB0 | channel), 64, 0))
            }
            for slot in 0..<8 {
                var bits = sounding[channel * 8 + slot]
                while bits != 0 {
                    let key = bits.trailingZeroBitCount
                    emulator.playMessage(
                        pack(UInt8(0x80 | channel), UInt8(slot * 16 + key), 64)
                    )
                    bits &= bits &- 1
                }
            }
            emulator.playMessage(pack(UInt8(0xB0 | channel), 123, 0))
        }
        clearVoices(resetSustain: true)
    }

    // MARK: - AudioSynthBackend (RT)

    /// Feeds the pacer from the differ, then the held chase once the differ
    /// idles — same call, so the handoff never waits a block boundary and
    /// Reset → DT1 → Chase stays strictly FIFO. Bounded per call (one differ
    /// step + a capped chase burst), zero-alloc; pacer-full simply pauses
    /// the cursors for the next feed.
    private func feedPacer() {
        if differ.isActive {
            // O(1) COW share (step never mutates live).
            let shadow = shadow
            _ = differ.step(live: shadow) { [self] bytes in
                pacer.tryEnqueue(bytes, acceleratedRestore: acceleratedRestore)
            }
        }
        if !differ.isActive, chaseIndex < chaseShorts.count {
            var budget = Self.chaseReleasePerFeed
            while chaseIndex < chaseShorts.count, budget > 0 {
                let short = chaseShorts[chaseIndex]
                let queued = withShort(status: short.status, data1: short.data1, data2: short.data2) {
                    pacer.tryEnqueue($0, acceleratedRestore: acceleratedRestore)
                }
                guard queued else { break }
                chaseIndex += 1
                budget -= 1
            }
        }
    }

    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        // Feed first (block-start clock): anything the differ or hold can
        // emit lands in the pacer before the clock moves, so its readyTime
        // chains exactly — never pushed by an already-advanced clock.
        feedPacer()
        // Sub-block loop (§6.3 sample-exact delivery): pop what is due at the
        // current clock, refill what drained, render exactly to the next due
        // frame, advance, and repeat. Delivery frames equal readyTimes
        // exactly — independent of the outer block size (512 realtime vs
        // 4096 offline identical) — while audio/gain/peak sequencing stays
        // bit-identical to unchunked. Bounded (spin-capped pops, capped
        // feeds, strictly-progressing chunks), zero-alloc.
        let frames = min(frameCount, Self.maxRenderFrames)
        var peakL: Float = 0
        var peakR: Float = 0
        var offset = 0
        while offset < frames {
            var spins = 0
            while pacer.hasDue, spins < Self.maxPopSpins {
                pacer.popDue { [self] bytes in
                    deliverPaced(bytes)
                }
                spins += 1
            }
            feedPacer()  // drained room → refill before advancing
            let remaining = frames - offset
            let chunk: Int
            if let next = pacer.framesUntilNextDue(), next < Int64(remaining) {
                // Break exactly at the due frame (0 only if spun out, which
                // per-render enqueue caps make unreachable — still advances).
                chunk = max(1, Int(next))
            } else {
                chunk = remaining
            }
            interleaved.withUnsafeMutableBufferPointer { buf in
                emulator.renderFloat(
                    interleavedInto: buf.baseAddress! + offset * 2,
                    frameCount: chunk
                )
            }
            for i in offset..<(offset + chunk) {
                let l = interleaved[i * 2]
                let r = interleaved[i * 2 + 1]
                peakL = max(peakL, abs(l))
                peakR = max(peakR, abs(r))
                let gain = masterVol.next()
                left[i] = l * gain
                right[i] = r * gain
            }
            pacer.advance(frames: chunk)
            offset += chunk
        }
        if frames < frameCount {
            (left + frames).initialize(repeating: 0, count: frameCount - frames)
            (right + frames).initialize(repeating: 0, count: frameCount - frames)
        }
        mixPeak = (peakL, peakR)
        publishPacingState()
    }

    /// Publishes pacing atomics for control-side polling (cheap relaxed
    /// stores; called wherever the pacer/differ move: send/reset/render).
    /// Unreleased chase counts as active (the gate must outwait it too).
    private func publishPacingState() {
        pacingRemaining.store(pacer.framesRemaining(), ordering: .relaxed)
        pacingPending.store(pacer.pendingCount, ordering: .relaxed)
        diffActiveFlag.store(
            differ.isActive || chaseIndex < chaseShorts.count, ordering: .relaxed
        )
    }

    public func usesCustomTimbre(port: UInt8, channel: UInt8) -> Bool {
        guard port == 0, channel < Self.channelCount else { return false }
        // Read the applied patch, not queued SysEx or an unselected patch-bank entry.
        // Multiple melodic parts can share a channel; rhythm chooses by key instead.
        for part in UInt32(0)..<8 {
            let assignment = emulator.memoryByte(atLinear: MT32ShadowMemory.chanAssignBase + part)
                ?? assignedChannel(part)
            guard assignment == channel else { continue }
            let patch = MT32ShadowMemory.patchTempBase + part * MT32ShadowMemory.patchTempStride
            if let group = emulator.memoryByte(atLinear: patch) {
                if group == 2 { return true }
            } else if groupMParts & (1 << part) != 0 {
                return true
            }
        }
        return false
    }

    // MARK: - PeakReportingBackend

    /// Pre-gain mix peak, gated by channel activity (an idle channel
    /// reports silence, not the mix).
    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        let ch = Int(channel)
        return (activeCounts[ch] > 0 || sustainHeldCounts[ch] > 0) ? mixPeak : (0, 0)
    }

    // MARK: - Private RT helpers (all zero-alloc)

    private func dacGeneration() -> Int {
        switch dacMode {
        case .clean:
            return 0
        case .accurate:
            switch romFamily {
            case .mt32Old: return 1
            case .cm32l, .mt32New, .unknown: return 2
            }
        }
    }

    private func pack(_ status: UInt8, _ data1: UInt8, _ data2: UInt8) -> UInt32 {
        UInt32(status) | UInt32(data1) << 8 | UInt32(data2) << 16
    }

    private func markOn(_ channel: UInt8, _ note: UInt8) {
        let count = Int(activeCounts[Int(channel)])
        activeCounts[Int(channel)] = UInt8(min(255, count + 1))
        let slot = Int(channel) * 8 + Int(note) / 16
        sounding[slot] |= 1 << (Int(note) % 16)
    }

    private func noteOff(_ channel: UInt8, _ note: UInt8) {
        let ch = Int(channel)
        let count = Int(activeCounts[ch])
        if count > 0 {
            activeCounts[ch] = UInt8(count - 1)
            if sustainMask & (1 << UInt16(channel)) != 0 {
                let held = Int(sustainHeldCounts[ch])
                sustainHeldCounts[ch] = UInt8(min(255, held + 1))
            }
        }
        let slot = ch * 8 + Int(note) / 16
        sounding[slot] &= ~(1 << (Int(note) % 16))
    }

    private func clearVoices(resetSustain: Bool = true) {
        for i in activeCounts.indices { activeCounts[i] = 0 }
        for i in sounding.indices { sounding[i] = 0 }
        if resetSustain {
            sustainMask = 0
            for i in sustainHeldCounts.indices { sustainHeldCounts[i] = 0 }
        }
    }

    /// Runs body over a 3-byte short message on the stack (no allocation).
    @discardableResult
    private func withShort(
        status: UInt8, data1: UInt8, data2: UInt8,
        body: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        var bytes = (status, data1, data2)
        return withUnsafeBytes(of: &bytes) { raw in
            raw.withMemoryRebound(to: UInt8.self) { body($0) }
        }
    }

    /// Routes a live short message through the pacer while unmatured paced
    /// traffic is queued, or straight to the emulator when the wire is clear.
    private func emitLiveShort(status: UInt8, data1: UInt8, data2: UInt8) {
        // While a seek diff is streaming in, stream notes must not sound:
        // the differ feeds the pacer lazily per render, so a note arriving
        // now would overtake not-yet-fed diff chunks and play with stale
        // timbres. Notes issued during the drain are dropped (counted);
        // chase shorts re-establish target state when the diff lands.
        // (Fold paths never reach here: the sequencer freezes position.)
        let kind = status & 0xF0
        if kind == 0x90 || kind == 0x80, differ.isActive {
            droppedLiveShortCount += 1
            return
        }
        if pacer.pendingCount > 0 {
            let queued = withShort(status: status, data1: data1, data2: data2) {
                pacer.enqueue($0)
            }
            if !queued {
                droppedLiveShortCount += 1
            }
            return
        }
        deliverShortNow(status: status, data1: data1, data2: data2)
    }

    /// Delivers one short message to the emulator and updates voice / shadow
    /// state identically for both immediate and paced paths.
    private func deliverShortNow(status: UInt8, data1: UInt8, data2: UInt8) {
        emulator.playMessage(pack(status, data1, data2))
        let kind = status & 0xF0
        let ch = status & 0x0F
        if kind == 0x90 {
            if data2 == 0 {
                noteOff(ch, data1)
            } else {
                markOn(ch, data1)
            }
        } else if kind == 0x80 {
            noteOff(ch, data1)
        } else {
            if kind == 0xB0 {
                let bit = UInt16(1) << UInt16(ch)
                switch data1 {
                case 64:
                    if data2 >= 64 {
                        sustainMask |= bit
                    } else {
                        sustainMask &= ~bit
                        sustainHeldCounts[Int(ch)] = 0
                    }
                case 121, 124, 125, 126, 127:
                    // CC121 and CC124–127 release the hold pedal.
                    sustainMask &= ~bit
                    sustainHeldCounts[Int(ch)] = 0
                default:
                    break
                }
            }
            if kind == 0xC0 {
                // A PC copies the selected patch to each assigned part. Later bank
                // edits do not change that part until the next program change.
                let patch = MT32ShadowMemory.linearAddress(0x050000) + UInt32(data1) * 8
                let group = shadow.image.value(atLinear: patch)
                for part in UInt32(0)..<8 where assignedChannel(part) == ch {
                    setGroupM(part, group == 2)
                }
            }
            shadow.noteShort(status: status, data1: data1)
        }
    }

    private func deliverLiveSysEx(handle: SysExHandle) {
        guard let arena else {
            droppedLiveSysExCount += 1
            return
        }
        let bytes = arena[handle.slice]
        guard !bytes.isEmpty else { return }
        if isFixableDT1(bytes), !checksumValid(bytes) {
            // §5.2 lenient fix on a stack copy (arena stays pristine).
            let count = bytes.count
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { tmp in
                bytes.withUnsafeBufferPointer { src in
                    tmp.baseAddress!.initialize(from: src.baseAddress!, count: count)
                }
                tmp[count - 2] = rolandChecksum(tmp[5..<(count - 2)])
                let fixed = UnsafeBufferPointer(
                    start: tmp.baseAddress!, count: count
                )
                if !pacer.enqueue(fixed) { droppedLiveSysExCount += 1 }
                checksumFixCount += 1
            }
            return
        }
        bytes.withUnsafeBufferPointer {
            if !pacer.enqueue($0) { droppedLiveSysExCount += 1 }
        }
    }

    private func isFixableDT1(_ bytes: ArraySlice<UInt8>) -> Bool {
        bytes.count >= 11 && bytes[bytes.startIndex] == 0xF0
            && bytes[bytes.startIndex + 1] == 0x41
            && bytes[bytes.startIndex + 3] == 0x16
            && bytes[bytes.startIndex + 4] == 0x12
            && bytes[bytes.startIndex + bytes.count - 1] == 0xF7
    }

    private func checksumValid(_ bytes: ArraySlice<UInt8>) -> Bool {
        SysExDecoder.rolandChecksum(of: bytes[(bytes.startIndex + 5)..<(bytes.endIndex - 2)])
            == bytes[bytes.endIndex - 2]
    }

    private func rolandChecksum(_ payload: Slice<UnsafeMutableBufferPointer<UInt8>>) -> UInt8 {
        var sum = 0
        for byte in payload { sum = (sum + Int(byte)) & 0x7F }
        return UInt8((128 - sum) & 0x7F)
    }

    /// Pops already-due paced messages to the emulator (same-thread, same
    /// clock as the render sub-block loop — sample-exact by construction).
    /// Bounded (`maxPopSpins` × `maxPopPerBlock` far exceeds any reachable
    /// single-flush backlog); zero-alloc, no added latency.
    private func drainDuePaced() {
        var spins = 0
        while pacer.hasDue, spins < Self.maxPopSpins {
            pacer.popDue { [self] bytes in
                deliverPaced(bytes)
            }
            spins += 1
        }
    }

    /// Delivers one paced byte string: F0-led goes to the SysEx parser
    /// (with shadow recording for DT1), anything else plays as a short.
    private func deliverPaced(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }
        if bytes[0] == 0xF0 {
            emulator.playSysexNow(bytes)
            recordShadow(bytes)
        } else if bytes.count >= 2 {
            let d2: UInt8 = bytes.count >= 3 ? bytes[2] : 0
            deliverShortNow(status: bytes[0], data1: bytes[1], data2: d2)
        }
    }

    // 88emu exposes MIDI, not a realtime board-memory read API.
    private func assignedChannel(_ part: UInt32) -> UInt8 {
        shadow.image.value(atLinear: MT32ShadowMemory.chanAssignBase + part) ?? UInt8(part + 1)
    }

    private func setGroupM(_ part: UInt32, _ enabled: Bool) {
        let bit = UInt8(1) << part
        if enabled { groupMParts |= bit } else { groupMParts &= ~bit }
    }

    private func recordShadow(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard bytes.count >= 11, bytes[1] == 0x41, bytes[3] == 0x16,
            bytes[4] == 0x12, bytes[bytes.count - 1] == 0xF7
        else { return }
        let address =
            UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        if MT32ShadowMemory.isResetAddress(address) {
            clearVoices(resetSustain: true)
            groupMParts = 0
        } else if bytes[2] >= 0x10, bytes[5] == 0x03 {
            let start = MT32ShadowMemory.linearAddress(address)
            for part in UInt32(0)..<8 {
                let patch = MT32ShadowMemory.patchTempBase + part * MT32ShadowMemory.patchTempStride
                guard patch >= start, Int(patch - start) < bytes.count - 10 else { continue }
                setGroupM(part, bytes[8 + Int(patch - start)] == 2)
            }
        }
        shadow.noteSent(
            address: address, device: bytes[2],
            bytes: bytes[8..<(bytes.count - 2)]
        )
    }
}
