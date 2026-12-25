// SPDX-License-Identifier: GPL-3.0-or-later
// telemetry publisher — 30 Hz Task polling AudioEngine's lock-free buffers into
// AsyncStreams (§2.3 event outputs, p.13 binding).
//
// Split: SequencerEngine/AudioEngine produce (RT rings + snapshots); this actor polls (control
// side) and publishes. Latest-wins streams ride `.bufferingNewest(1)`;
// bounded streams add a manual pending queue (drop-newest + exact overflow
// counts — AsyncStream cannot report its own drops, §2.3 requires queryable
// counts). Every notification carries the song generation + a per-stream
// MIDIPlayerEngine owns one publisher per engine; `finish()` ends the loop and every
// stream on engine teardown, so consumers' loops terminate.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// Static enrichment for one adopted backend (MIDIPlayerEngine sets per commit).
public struct TelemetryEnrichment: Sendable {
    public var backendID: BackendID
    /// Destination ports in use (usually 0..<supportedPortCount).
    public var ports: [UInt8]
    /// Merged preset catalog (preset-name lookups).
    public var catalog: PresetCatalog
    /// Destination → source fan-in, indexed [port][channel] (alternating port and channel bytes).
    public var sources: [[[UInt8]]]
    private let customFonts: [PresetSourceID: String]

    func origin(for live: ChannelTelemetry) -> ChannelTelemetrySnapshot.PresetOrigin? {
        if backendID == .mt32 && live.customTimbre { return .customTimbre }
        guard backendID == .fluidsynth, let source = live.appliedSource else { return nil }
        if source == FluidSynthBackend.memoryDLSSource { return .embeddedDLS }
        return customFonts[source].map(ChannelTelemetrySnapshot.PresetOrigin.soundFont)
    }

    public init(
        backendID: BackendID, ports: [UInt8], catalog: PresetCatalog,
        sources: [[[UInt8]]] = [], customFonts: [PresetSourceID: String] = [:]
    ) {
        self.backendID = backendID
        self.ports = ports
        self.catalog = catalog
        self.sources = sources
        self.customFonts = customFonts
    }
}

public actor TelemetryPublisher {
    public static let pollHertz = 30.0
    /// Hidden window / non-playing cadence (≤5 Hz; no audible or visible
    /// regression because the surface is not on screen or nothing moves).
    public static let idlePollHertz = 5.0

    /// Effective poll cadence: full rate only while shown and playing.
    public static func cadence(displayActive: Bool, isPlaying: Bool) -> Double {
        displayActive && isPlaying ? pollHertz : idlePollHertz
    }
    public static let boundedCapacity = 64
    private let core: EngineRenderCore
    private var enrichment: [TelemetryEnrichment] = []
    private var generation: UInt64 = 0
    private var started = false
    private var finished = false
    /// Poll cadence inputs: window shown (MIDIPlayerEngine/UI sets it) and transport state
    /// (from publishState). Full 30 Hz only when both are active.
    private var displayActive = true
    private var isPlaying = false
    /// Resolved preset names are cached per destination slot; rebuilt only when
    /// the effective bank/program changes (or a new song adopts a catalog).
    private var presetNameCache: [String] = []
    private var presetKeyCache: [Int] = []
    /// Fan-in lists decoded once per adoption (no per-poll arrays).
    private var sourceCache: [[[[(port: UInt8, channel: UInt8)]]]] = []
    /// Reused snapshot buffer (capacity fixed per song).
    private var telemetrySnapshots: [ChannelTelemetrySnapshot] = []
    /// MIDIPlayerEngine sets this (ended transitions): called per poll with the raw update.
    /// The closure must hop (MIDIPlayerEngine's Task) — publisher never awaits MIDIPlayerEngine.
    public var onUpdate: (@Sendable (TransportUpdate) -> Void)?
    // Latest-wins streams (MIDIPlayerEngine exposes these directly).
    public let playbackPosition: AsyncStream<SequencedUpdate<SongPosition>>
    public let channelTelemetry: AsyncStream<SequencedUpdate<[ChannelTelemetrySnapshot]>>
    public let hardwareDisplay: AsyncStream<SequencedUpdate<HardwareDisplayEvent>>
    public let stateChanges: AsyncStream<SequencedUpdate<MIDIPlayerState>>
    public let lyrics: AsyncStream<SequencedUpdate<LyricLine>>
    public let diagnostics: AsyncStream<SequencedUpdate<Diagnostic>>
    private let positionContinuation: AsyncStream<SequencedUpdate<SongPosition>>.Continuation
    private let telemetryContinuation:
        AsyncStream<SequencedUpdate<[ChannelTelemetrySnapshot]>>.Continuation
    private let displayContinuation: AsyncStream<SequencedUpdate<HardwareDisplayEvent>>.Continuation
    private let stateContinuation: AsyncStream<SequencedUpdate<MIDIPlayerState>>.Continuation
    private let lyricContinuation: AsyncStream<SequencedUpdate<LyricLine>>.Continuation
    private let diagnosticContinuation: AsyncStream<SequencedUpdate<Diagnostic>>.Continuation

    // Bounded pending queues + exact overflow counts (§2.3 queryable loss).
    private var pendingLyrics: [SequencedUpdate<LyricLine>] = []
    private var pendingDiagnostics: [SequencedUpdate<Diagnostic>] = []
    private var pendingStates: [SequencedUpdate<MIDIPlayerState>] = []
    private var droppedLyrics = 0
    private var droppedDiagnostics = 0
    private var droppedStates = 0
    /// Last-seen AudioEngine ring counters (monotonic; MIDIPlayerEngine adds the delta per poll —
    /// ring loss + publisher loss are one queryable count, §2.3).
    private var lastRingLyricDrops = 0
    private var lastRingDiagnosticDrops = 0
    private var lyricSequence: UInt64 = 0
    private var diagnosticSequence: UInt64 = 0
    private var stateSequence: UInt64 = 0
    private var positionSequence: UInt64 = 0
    private var telemetrySequence: UInt64 = 0
    private var displaySequence: UInt64 = 0

    private var telemetryBuffer: [ChannelTelemetry]
    private var peakBuffer: [PeakEntry]

    public init(core: EngineRenderCore) {
        self.core = core
        (playbackPosition, positionContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<SongPosition>.self, bufferingPolicy: .bufferingNewest(1)
        )
        (channelTelemetry, telemetryContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<[ChannelTelemetrySnapshot]>.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (hardwareDisplay, displayContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<HardwareDisplayEvent>.self, bufferingPolicy: .bufferingNewest(1)
        )
        (stateChanges, stateContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<MIDIPlayerState>.self, bufferingPolicy: .bufferingNewest(1)
        )
        (lyrics, lyricContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<LyricLine>.self, bufferingPolicy: .bufferingNewest(1)
        )
        (diagnostics, diagnosticContinuation) = AsyncStream.makeStream(
            of: SequencedUpdate<Diagnostic>.self, bufferingPolicy: .bufferingNewest(1)
        )
        telemetryBuffer = [ChannelTelemetry](
            repeating: ChannelTelemetry(
                backend: 0, port: 0, channel: 0, program: 0, bankMSB: 0, bankLSB: 0,
                isDrum: false, activeMaskLo: 0, activeMaskHi: 0
            ),
            count: 4 * 16 * 16
        )
        peakBuffer = [PeakEntry](repeating: PeakEntry(), count: 4 * 16 * 16)
    }

    /// Starts the 30 Hz poll loop (idempotent; ends at `finish()`).
    public func start() {
        guard !started, !finished else { return }
        started = true
        Task.detached { [weak self] in
            await self?.pollLoop()
        }
    }

    /// Finishes every stream and stops the poll loop (engine teardown).
    /// Idempotent; a finished publisher never restarts (streams are done).
    public func finish() {
        guard !finished else { return }
        finished = true
        positionContinuation.finish()
        telemetryContinuation.finish()
        displayContinuation.finish()
        stateContinuation.finish()
        lyricContinuation.finish()
        diagnosticContinuation.finish()
    }

    /// MIDIPlayerEngine sets the transport hook once (first load — no song, no updates).
    public func setUpdateHandler(_ handler: (@Sendable (TransportUpdate) -> Void)?) {
        onUpdate = handler
    }

    func adoptReadySong(generation: UInt64, enrichment: [TelemetryEnrichment]) {
        adoptSong(generation: generation, enrichment: enrichment)
        publishState(.ready)
    }

    /// MIDIPlayerEngine calls per commit (generation + enrichment for the live backends).
    public func adoptSong(generation: UInt64, enrichment: [TelemetryEnrichment]) {
        self.generation = generation
        self.enrichment = enrichment
        // Rebuild the per-song caches once; polling then reuses them.
        let slots = 4 * 16 * 16
        presetNameCache = [String](repeating: "", count: slots)
        presetKeyCache = [Int](repeating: -1, count: slots)
        sourceCache = enrichment.map { info in
            var ports = [[[(port: UInt8, channel: UInt8)]]](
                repeating: [[(port: UInt8, channel: UInt8)]](repeating: [], count: 16),
                count: 16)
            for port in 0..<16 {
                guard port < info.sources.count else { continue }
                for channel in 0..<min(16, info.sources[port].count) {
                    ports[port][channel] = Self.decodeSources(info.sources[port][channel])
                }
            }
            return ports
        }
        let total = enrichment.reduce(0) { $0 + $1.ports.count * 16 }
        telemetrySnapshots = (0..<total).map { _ in
            ChannelTelemetrySnapshot(
                key: DestinationKey(backend: .fluidsynth, destPort: 0, destChannel: 0),
                program: 0, bankMSB: 0, bankLSB: 0, isDrum: false,
                activeMaskLo: 0, activeMaskHi: 0, volume: 0, pan: 64,
                reverbSend: 0, chorusSend: 0, pitchBend: 8192,
                lastFallback: nil, peakL: 0, peakR: 0, presetName: "",
                sourceChannels: []
            )
        }
    }

    /// UI visibility hook: hidden app/window polls at ≤5 Hz; shown + playing
    /// keeps the full 30 Hz header cadence.
    public func setDisplayActive(_ active: Bool) {
        displayActive = active
    }

    /// MIDIPlayerEngine calls on every state transition (rare + urgent: yielded immediately,
    /// bounded with loss counting like the polled streams).
    public func publishState(_ state: MIDIPlayerState) {
        isPlaying = state == .playing
        let item = SequencedUpdate(
            generation: generation, sequence: stateSequence, payload: state
        )
        stateSequence += 1
        if pendingStates.count < Self.boundedCapacity {
            pendingStates.append(item)
        } else {
            droppedStates += 1
        }
        for queued in pendingStates {
            stateContinuation.yield(queued)
        }
        pendingStates.removeAll(keepingCapacity: true)
    }

    /// Exact overflow counts (§2.3: queryable even when all entries were lost).
    public func overflowCounts() -> (states: Int, lyrics: Int, diagnostics: Int) {
        (droppedStates, droppedLyrics, droppedDiagnostics)
    }

    // MARK: - Poll loop (detached task, 30 Hz)

    private func pollLoop() async {
        while !finished && !Task.isCancelled {
            pollOnce()
            let hertz = Self.cadence(displayActive: displayActive, isPlaying: isPlaying)
            let interval = UInt64(1_000_000_000.0 / hertz)
            do {
                try await Task.sleep(nanoseconds: interval)
            } catch {
                return
            }
        }
    }

    private func pollOnce() {
        let update = core.currentTransportUpdate()
        onUpdate?(update)
        positionSequence += 1
        positionContinuation.yield(
            SequencedUpdate(
                generation: generation, sequence: positionSequence, payload: update.position
            )
        )
        pollTelemetry()
        for event in core.drainDisplays() {
            displaySequence += 1
            displayContinuation.yield(
                SequencedUpdate(generation: generation, sequence: displaySequence, payload: event)
            )
        }
        for event in core.drainLyrics() {
            appendLyric(LyricLine(songSeconds: event.songSeconds, text: event.text))
        }
        let ringLyricDrops = core.lyricOverflowCount
        droppedLyrics += max(0, ringLyricDrops - lastRingLyricDrops)
        lastRingLyricDrops = ringLyricDrops
        flushPendingLyrics()
        for event in core.drainDiagnostics() {
            let location = event.tick.map { DiagnosticLocation(tick: $0) }
            appendDiagnostic(
                Diagnostic(
                    severity: .warning, code: event.code, location: location,
                    message: event.code.rawValue))
        }
        let ringDiagnosticDrops = core.diagnosticOverflowCount
        droppedDiagnostics += max(0, ringDiagnosticDrops - lastRingDiagnosticDrops)
        lastRingDiagnosticDrops = ringDiagnosticDrops
        flushPendingDiagnostics()
    }

    private func pollTelemetry() {
        telemetryBuffer.withUnsafeMutableBufferPointer { core.readTelemetry(into: $0) }
        peakBuffer.withUnsafeMutableBufferPointer { core.readPeaks(into: $0) }
        var slot = 0
        for (backendIndex, info) in enrichment.enumerated() {
            for port in info.ports {
                for channel in 0..<16 {
                    let index = ((backendIndex * 16) + Int(port)) * 16 + channel
                    guard index < telemetryBuffer.count,
                        slot < telemetrySnapshots.count
                    else { continue }
                    let live = telemetryBuffer[index]
                    let peak = peakBuffer[index]
                    // A dedicated SFX kit remains active across pending Bank Selects.
                    let xgSFXKit = live.xgKitBank == 126
                    let bank = live.appliedBank ?? live.lastFallback?.appliedBank ?? (xgSFXKit ? 126 : live.bankMSB)
                    let program = live.lastFallback?.appliedProgram ?? live.program
                    let requestedProgram = live.program
                    let presetKey = ((Int(bank) << 8 | Int(program)) << 8 | Int(requestedProgram)) << 1 | (xgSFXKit ? 1 : 0)
                    if index < presetKeyCache.count,
                        presetKeyCache[index] != presetKey
                    {
                        let name = info.catalog.lookup(bank: bank, program: program)?.name
                        if xgSFXKit, name?.isEmpty != false {
                            presetNameCache[index] =
                                PresetTables.xgKitName(msb: 126, lsb: 0, program: requestedProgram)
                                ?? "Program \(Int(requestedProgram) + 1)"
                        } else {
                            presetNameCache[index] = name ?? "Program \(Int(program) + 1)"
                        }
                        presetKeyCache[index] = presetKey
                    }
                    let presetName =
                        index < presetNameCache.count ? presetNameCache[index] : ""
                    let sources: [(port: UInt8, channel: UInt8)]
                    if backendIndex < sourceCache.count,
                        Int(port) < sourceCache[backendIndex].count,
                        channel < sourceCache[backendIndex][Int(port)].count
                    {
                        sources = sourceCache[backendIndex][Int(port)][channel]
                    } else {
                        sources = []
                    }
                    telemetrySnapshots[slot] = ChannelTelemetrySnapshot(
                        key: DestinationKey(
                            backend: info.backendID, destPort: port,
                            destChannel: UInt8(channel)
                        ),
                        program: live.program, bankMSB: live.bankMSB,
                        bankLSB: live.bankLSB, isDrum: live.isDrum,
                        activeMaskLo: live.activeMaskLo, activeMaskHi: live.activeMaskHi,
                        volume: live.volume, pan: live.pan, reverbSend: live.reverbSend,
                        chorusSend: live.chorusSend, pitchBend: live.pitchBend,
                        lastFallback: live.lastFallback, peakL: peak.peakL,
                        peakR: peak.peakR, presetOrigin: info.origin(for: live), presetName: presetName,
                        sourceChannels: sources, effects: live.effects
                    )
                    slot += 1
                }
            }
        }
        telemetrySequence += 1
        telemetryContinuation.yield(
            SequencedUpdate(
                generation: generation, sequence: telemetrySequence,
                payload: telemetrySnapshots
            )
        )
    }

    // Match MIDIPlayerEngine.enrichment. Source ports range through 127.
    static func decodeSources(_ bytes: [UInt8]) -> [(port: UInt8, channel: UInt8)] {
        stride(from: 0, to: bytes.count - 1, by: 2).map { (bytes[$0], bytes[$0 + 1]) }
    }

    private func appendLyric(_ line: LyricLine) {
        let item = SequencedUpdate(
            generation: generation, sequence: lyricSequence, payload: line
        )
        lyricSequence += 1
        if pendingLyrics.count < Self.boundedCapacity {
            pendingLyrics.append(item)
        } else {
            droppedLyrics += 1
        }
    }

    private func flushPendingLyrics() {
        for queued in pendingLyrics {
            lyricContinuation.yield(queued)
        }
        pendingLyrics.removeAll(keepingCapacity: true)
    }

    private func appendDiagnostic(_ diagnostic: Diagnostic) {
        let item = SequencedUpdate(
            generation: generation, sequence: diagnosticSequence, payload: diagnostic
        )
        diagnosticSequence += 1
        if pendingDiagnostics.count < Self.boundedCapacity {
            pendingDiagnostics.append(item)
        } else {
            droppedDiagnostics += 1
        }
    }

    private func flushPendingDiagnostics() {
        for queued in pendingDiagnostics {
            diagnosticContinuation.yield(queued)
        }
        pendingDiagnostics.removeAll(keepingCapacity: true)
    }
}
