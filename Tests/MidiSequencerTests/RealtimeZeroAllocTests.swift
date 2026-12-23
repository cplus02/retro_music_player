// SPDX-License-Identifier: GPL-3.0-or-later
// E21: real-time zero-allocation suite (§7.4, §9.2).
//
// A malloc hook (CRTAllocHook: fishhook-style GOT rebinding, thread-filtered
// to the calling thread) wraps the steady playback loop — SequencerEngine +
// CompatEngine + backend send/render + PortEffectsUnit + mix + SoftLimiter +
// RealtimePCMTap — for 1,000 render blocks and asserts ZERO heap allocations.
// The full chain INCLUDING FluidSynth's C internals asserts zero too
// (verified 2026-12-12, FluidSynth 2.6.3; corroborates the S02 spike).
// Debug covers the C + Swift-class + FluidSynth channels; run the suite
// in release (`swift test -c release --filter RealtimeZeroAllocTests`) for
// full stdlib-inlined coverage — see the hook header for the analysis.
// Serialized: the hook arms process-wide state (one test at a time).

import CRTAllocHook
import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

/// Lock-free thread-local allocation measurement helper.
/// The measured closure must not suspend (no `await`), because CRTAllocHook
/// tracks allocations per OS thread via pthread TSD.
@inline(__always)
func measureRTAllocations(_ body: () throws -> Void) rethrows -> UInt64 {
    RTAllocHook_begin()
    do {
        try body()
        return RTAllocHook_end()
    } catch {
        _ = RTAllocHook_end()
        throw error
    }
}

// MARK: - Null sink (our-path harness: exercises E13/E09/mix/limiter/tap)

/// Discards all events, renders silence. Scalar state only — by construction
/// it cannot allocate, so any counted allocation is an engine defect.
private final class E21NullSink: AudioSynthBackend, @unchecked Sendable {
    let id = "e21null"
    let displayName = "E21 Null Sink"
    let supportedPortCount = 4
    // FluidSynth-shaped caps (minus octave/rawSysEx) so CompatEngine takes
    // the exact catalog-path branches production uses.
    let capabilities: BackendCapabilities = [
        .presetSelection, .masterVolume, .reverb, .chorus, .variationEffect,
        .mtsTuning, .sampleAccurate, .masterTuning,
        .drumKeyParameters,
    ]
    var sampleRate: Double = 48_000
    var eventCount = 0
    var renderCount = 0

    func configure(sampleRate: Double) throws { self.sampleRate = sampleRate }
    func reset(port: UInt8, standard: MIDIStandard) {}
    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        eventCount += events.count
    }

    func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
    func allNotesOff(port: UInt8?) {}
    func allSoundOff(port: UInt8?) {}
    func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        renderCount += 1
        left.initialize(repeating: 0, count: frameCount)
        right.initialize(repeating: 0, count: frameCount)
    }
}

private func e21NullCatalog() -> PresetCatalog {
    var entries: [PresetEntry] = []
    for program in 0..<128 {
        entries.append(
            PresetEntry(
                source: PresetSourceID(rawValue: 1), bank: 0, program: UInt8(program), name: ""))
    }
    entries.append(
        PresetEntry(
            source: PresetSourceID(rawValue: 1), bank: 128, program: 0, name: ""))
    return PresetCatalog(entries: entries)
}

/// Dense long song: notes/CCs/PCs/bends/shaping/RPN across channels plus
/// mid-song resets/volume/effect SysEx. Covers every CompatOutput shape
/// (calls + events) every few blocks for the whole measurement window.
private func e21LongSong() -> E21SongBuilder {
    var song = E21SongBuilder()
    song.addSysEx(tick: 0, port: 0, decoded: .reset(.gm1))
    for ch: UInt8 in [0, 1, 2, 3, 9] {
        song.addPC(tick: 0, channel: ch, program: ch == 9 ? 0 : ch * 10)
    }
    song.addCC(tick: 0, channel: 0, controller: 91, value: 60)
    song.addCC(tick: 0, channel: 1, controller: 93, value: 40)
    song.addCC(tick: 0, channel: 2, controller: 94, value: 50)
    var i = 0
    var tick = e21Tick(0.1)
    while tick < e21Tick(13.0) {
        let melodic: UInt8 = UInt8(i % 4)
        if i % 8 == 7 {
            // Drum hit on Ch10 (bank-128 path + drum key state).
            song.addNote(
                tick: tick, channel: 9, key: [36, 38, 42][i % 3], velocity: 100,
                lengthTicks: e21Tick(0.05)
            )
        } else {
            song.addNote(
                tick: tick, channel: melodic, key: UInt8(60 + (i % 12)),
                velocity: 100, lengthTicks: e21Tick(0.05)
            )
        }
        song.addCC(
            tick: tick, channel: melodic, controller: 7, value: UInt8(90 + (i % 30))
        )
        song.addCC(
            tick: tick, channel: melodic, controller: 10, value: UInt8(40 + (i % 40))
        )
        if i % 10 == 5 {
            song.addPC(tick: tick, channel: melodic, program: UInt8((i * 7) % 128))
        }
        if i % 25 == 12 {
            song.addVoice(
                tick: tick, kind: .pitchBend, channel: melodic, data1: UInt8(i % 128),
                data2: 64
            )
        }
        if i % 40 == 20 {
            song.addCC(tick: tick, channel: melodic, controller: 74, value: 80)
        }
        if i % 60 == 30 {
            // RPN pitch-bend-sensitivity change (selector + data + null).
            song.addCC(tick: tick, channel: melodic, controller: 101, value: 0)
            song.addCC(tick: tick, channel: melodic, controller: 100, value: 0)
            song.addCC(tick: tick, channel: melodic, controller: 6, value: 4)
            song.addCC(tick: tick, channel: melodic, controller: 38, value: 0)
            song.addCC(tick: tick, channel: melodic, controller: 101, value: 127)
            song.addCC(tick: tick, channel: melodic, controller: 100, value: 127)
        }
        i += 1
        tick += e21Tick(0.1)
    }
    song.addSysEx(tick: e21Tick(2.0), port: 0, decoded: .effect(.gsReverbMacro(4)))
    song.addSysEx(tick: e21Tick(4.0), port: 0, decoded: .reset(.gm1))
    song.addSysEx(
        tick: e21Tick(6.0), port: 0, decoded: .masterVolume(level: 0.8)
    )
    song.addSysEx(
        tick: e21Tick(8.0), port: 0, decoded: .masterVolume(level: 1.0)
    )
    song.addSysEx(tick: e21Tick(10.0), port: 0, decoded: .effect(.gsReverbMacro(0)))
    song.sortStreams()
    return song
}

/// Renders `blocks` straight through the core (mirror of the exporter loop,
/// minus WAV I/O). Buffers are caller-owned: zero allocation by construction.
private func e21Drive(
    _ core: EngineRenderCore, blocks: Int, frames: Int, l: inout [Float], r: inout [Float]
) {
    for _ in 0..<blocks {
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                _ = core.render(
                    intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                    frameCount: frames
                )
            }
        }
    }
}

private func e21PlayingCore(
    backend: any AudioSynthBackend, catalog: PresetCatalog
) throws -> EngineRenderCore {
    let song = e21LongSong()
    let backendCount = backend.supportedPortCount
    let routing = PortRouting.build(
        sourcePortCount: 1, sourceStandards: [.gm1], backends: [backendCount],
        policy: .fold
    )
    let endTick = e21Tick(14.5)  // past the 1200-block window (614400 frames)
    let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: endTick)
    let score = ScoreTimelineBuilder.build(
        events: [], tempoMap: tempoMap, routing: routing, standards: [.gm1],
        arena: PayloadArena(), endTick: endTick
    )
    let segment = PreparedSegment(
        index: 0, events: [], endTick: endTick, tempoMap: tempoMap,
        loop: .disabled, loopDiagnostics: [], score: score,
        durationSeconds: tempoMap.durationSeconds, startSeconds: 0
    )
    let prepared = PreparedSong(
        segments: [segment], mode: .concatenate, totalSeconds: segment.durationSeconds
    )
    let empty = LoopApply(events: [], calls: [])
    let seqSong = SequencerSong(
        prepared: prepared, streams: [song.scheduled], loopApplies: [[empty]],
        loopNeedsPacing: [false], lyrics: [[]]
    )
    var budget = MemoryBudget()
    let tracker = try ActiveNoteTracker.scan(
        events: song.scan, routing: routing, budget: &budget
    )
    let all: [MIDIStandard: PresetCatalog] = [
        .gm1: catalog, .gm2: catalog, .gs: catalog, .xg: catalog, .mt32: catalog,
    ]
    let engine = CompatEngine(profiles: [(.gm1, backend.capabilities, all)])
    let core = EngineRenderCore(sampleRate: 48_000)
    core.loadSongStopped(
        seqSong, backends: [backend], engines: [engine], tracker: tracker,
        router: routing
    )
    _ = core.commands.post(.play, generation: 0, timeout: 5)
    return core
}

// Global anchors: force Swift probe allocations to materialize (a purely
// local, never-read allocation is dead code the optimizer may delete —
// a global store is an opaque side effect it must keep).
// nonisolated(unsafe): written only by the serialized self-test, read right
// after; no other test touches them.
nonisolated(unsafe) private var e21AnchorSum = 0
nonisolated(unsafe) private var e21AnchorBox: E21Box?

private final class E21Box {
    var value: Int
    init(value: Int) { self.value = value }
}

/// R4: non-recording MT32Emulator for the alloc hook — scalar counters
/// only (the ROM-free fake's per-message Array copies are test recording,
/// not the production path, and would pollute the measurement).
private final class R4NullEmulator: MT32Emulator, @unchecked Sendable {
    var isOpen = false
    var messageCount = 0
    var sysexCount = 0
    var checksum = 0
    var renderedFrames = 0

    var actualSampleRate: Double { 48_000 }
    func loadROMs(_ set: MT32ROMSet) throws {}
    func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws {
        isOpen = true
    }
    func close() { isOpen = false }
    func playMessage(_ packed: UInt32) {
        messageCount += 1
        checksum ^= Int(truncatingIfNeeded: packed)
    }
    func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>) {
        sysexCount += 1
        for byte in bytes { checksum ^= Int(byte) }
    }
    func renderFloat(
        interleavedInto stream: UnsafeMutablePointer<Float>, frameCount: Int
    ) {
        guard isOpen, frameCount > 0 else { return }
        stream.initialize(repeating: 0, count: frameCount * 2)
        renderedFrames += frameCount
    }
}

@Suite(.serialized) struct RealtimeZeroAllocTests {
    @Test func xgLoopRestoresSystemBeforeNextSendWithoutAllocating() throws {
        let caps: BackendCapabilities = [.nativeSynthParameters, .xgSystemEffects]
        var engine = CompatEngine(profiles: [(.xg, caps, [:])])
        var arena = PayloadArena(), output = CompatOutput()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        func connection(_ value: UInt8) -> CompatInput {
            .sysEx(port: 0, decoded: .xgEffect(address: 0x5A, value: value, low: nil), handle: handle)
        }
        engine.process(connection(1), into: &output)
        let snapshot = [try #require(engine.portState(port: 0))]
        let insert = connection(0)
        let send = CompatInput.voice(voice(.controlChange, tick: 10, channel: 0, data1: 94, data2: 77))
        engine.process(send, into: &output) // Simulate first-round playback on private state.
        var delivered = 0
        let count = measureRTAllocations {
            for _ in 0..<100 {
                engine.process(insert, into: &output)
                engine.restoreLoopPorts(snapshot)
                engine.process(send, into: &output)
                delivered += output.eventCount
            }
        }
        #expect(delivered == 100 && count == 0)
        #expect(snapshot[0].channels[0].controllers[94] == 0)
    }

    @Test func drumSetupZeroAlloc() {
        var engine = CompatEngine(profiles: [
            (standard: .gs, caps: [.presetSelection, .drumKeyParameters], catalogs: [:])
        ])
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        let setup = CompatInput.sysEx(
            port: 0, decoded: .gsDrumKey(map: 1, key: 127, parameter: .delaySend, value: 80),
            handle: handle)
        let select = CompatInput.voice(voice(.controlChange, tick: 0, channel: 9, data1: 99, data2: 0x1E))
        let key = CompatInput.voice(voice(.controlChange, tick: 0, channel: 9, data1: 98, data2: 127))
        let data = CompatInput.voice(voice(.controlChange, tick: 0, channel: 9, data1: 6, data2: 50))
        var output = CompatOutput()
        var total = 0
        RTAllocHook_begin()
        for _ in 0..<1000 {
            engine.process(setup, into: &output)
            total += output.eventCount
            engine.process(select, into: &output)
            engine.process(key, into: &output)
            engine.process(data, into: &output)
            total += output.eventCount
        }
        let counted = RTAllocHook_end()
        #expect(total == 4000)
        #expect(counted == 0)
    }

    @Test func generalUserZeroAlloc() {
        let catalog = PresetCatalog(
            entries: [UInt8(0), 56].map {
                PresetEntry(
                    source: PresetSourceID(rawValue: 1), bank: 128, program: $0,
                    name: "Kit", isGeneralUser: true)
            })
        var engine = CompatEngine(profiles: [
            (standard: .xg, caps: [.presetSelection], catalogs: [.xg: catalog])
        ])
        var output = CompatOutput()
        func send(_ kind: RawMIDIEvent.Kind, _ a: UInt8, _ b: UInt8 = 0) {
            engine.process(
                .voice(
                    RawMIDIEvent(
                        tick: 0, kind: kind, channel: 9, port: 0,
                        data1: a, data2: b, payload: .inlineValue(value: 0, length: 0))),
                into: &output)
        }
        send(.controlChange, 0, 127)
        send(.programChange, 48)
        func mapped(_ note: UInt8) -> UInt8? {
            engine.generalUserDrumKey(port: 0, channel: 9, note: note)
        }
        #expect(mapped(19) == 39)
        send(.programChange, 56)
        #expect(mapped(19) == 39)
        send(.controlChange, 0, 126)
        send(.programChange, 0)
        #expect(mapped(36) == 48)
        #expect(mapped(90) == 59)  // Ghost: GU4 selection.
        #expect(mapped(92) == 255)  // Unassigned keys stay silent.
        var extended = catalog
        extended.append(PresetEntry(source: PresetSourceID(rawValue: 1), bank: 129,
                                    program: 120, name: "XG SFX GU", isGeneralUser: true))
        engine.setBackendCaps(port: 0, caps: [.presetSelection], catalogs: [.xg: extended])
        send(.programChange, 0)
        #expect(mapped(41) == 90)
        #expect(mapped(90) == 59)
        send(.programChange, 1)
        #expect(mapped(60) == 91)
        #expect(mapped(63) == 92)
        var total = 0
        RTAllocHook_begin()
        for _ in 0..<1000 {
            send(.programChange, 0)
            total += Int(mapped(36) ?? 0)
        }
        let counted = RTAllocHook_end()
        #expect(total == 48000)
        #expect(counted == 0)
    }

    // Hook self-test: a known heap allocation counts, an empty window is 0.
    // (If the thread filter ever broke toward silence, this fails loudly —
    // the == 0 assertions below can never pass vacuously.)
    @Test func hookCountsHeapAllocations() throws {
        // C malloc alone (pointer escapes via its address hash: the pair
        // cannot be dead-stripped in any configuration).
        RTAllocHook_begin()
        let raw = malloc(32)!
        e21AnchorSum = (Int(bitPattern: raw) >> 4) & 0xFF
        free(raw)
        let cCount = RTAllocHook_end()
        print("E21(RT) hook self-test: cOnly=\(cCount)")
        #expect(cCount == 1)
        // Swift UnsafePointer.allocate (anchored): THE engine-loop primitive
        // for temp buffers — a future in-loop `allocate` regression MUST
        // count here. (Array/Dictionary growth initializes inside
        // libswiftCore behind PAC-signed binds and is intentionally NOT
        // covered — see the hook header; the audited loop uses none.)
        RTAllocHook_begin()
        let tmp = UnsafeMutablePointer<Int>.allocate(capacity: 64)
        tmp.initialize(repeating: 7, count: 64)
        e21AnchorSum = tmp[63]
        tmp.deinitialize(count: 64)
        tmp.deallocate()
        let swiftCount = RTAllocHook_end()
        print("E21(RT) hook self-test: swiftAllocate=\(swiftCount)")
        // Release-only: -Onone keeps stdlib out-of-line inside libswiftCore
        // (PAC-signed, unhookable); -O inlines it to test-image calls.
        #expect(_isDebugAssertConfiguration() || swiftCount >= 1)
        #expect(e21AnchorSum == 7)
        // Swift class instance alone (anchored).
        RTAllocHook_begin()
        let box = E21Box(value: 42)
        e21AnchorBox = box
        let classCount = RTAllocHook_end()
        print("E21(RT) hook self-test: swiftClass=\(classCount)")
        #expect(classCount >= 1)
        #expect(e21AnchorBox?.value == 42)
        // FluidSynth C channel: configure() allocates settings+synth.
        RTAllocHook_begin()
        let fluidProbe = FluidSynthBackend()
        let fluidCount: UInt64
        do {
            try fluidProbe.configure(sampleRate: 48_000)
            fluidCount = RTAllocHook_end()
        } catch {
            _ = RTAllocHook_end()
            throw error
        }
        print("E21(RT) hook self-test: fluidConfigure=\(fluidCount)")
        #expect(fluidCount >= 1)
        _ = fluidProbe

        RTAllocHook_begin()
        let silent = RTAllocHook_end()
        #expect(silent == 0)
        print(
            "E21(RT) images=\(RTAllocHook_imageCount()) patched=\(RTAllocHook_patchedSlots()) protFail=\(RTAllocHook_protectFailures())"
        )
    }

    // §7.4 STRICT: 1,000 render blocks through our full RT path allocate 0.
    @Test func ourPathZeroAllocOver1000Blocks() throws {
        let backend = E21NullSink()
        try backend.configure(sampleRate: 48_000)
        let core = try e21PlayingCore(backend: backend, catalog: e21NullCatalog())
        var l = [Float](repeating: 0, count: 512)
        var r = [Float](repeating: 0, count: 512)
        e21Drive(core, blocks: 200, frames: 512, l: &l, r: &r)  // warmup off-hook
        _ = core.commands.receiveCompletion(timeout: 5)  // drain .play ack
        let eventsWarmed = backend.eventCount
        #expect(eventsWarmed > 100)  // warmup really scheduled events

        RTAllocHook_begin()
        e21Drive(core, blocks: 1000, frames: 512, l: &l, r: &r)
        let counted = RTAllocHook_end()

        print(
            "E21(RT) our-path 1000 blocks: allocs=\(counted) "
                + "events=\(backend.eventCount) renders=\(backend.renderCount)"
        )
        #expect(backend.eventCount > eventsWarmed)  // window really scheduled
        #expect(counted == 0)
    }

    // E15 unit in isolation, with live parameter + send automation.
    @Test func portEffectsUnitZeroAlloc() {
        let unit = PortEffectsUnit()
        unit.configure(sampleRate: 48_000, maxBlockFrames: 4096)
        unit.snapParameters(.powerOnDefault)
        var dry = [Float](repeating: 0, count: 512)
        for i in 0..<512 {
            dry[i] = 0.25 * sin(Float(i) * 2 * Float.pi * 440 / 48_000)
        }
        var outL = [Float](repeating: 0, count: 512)
        var outR = [Float](repeating: 0, count: 512)
        let hall = EffectParameters(
            reverbType: .hall, reverbLevel: 1.0, reverbTime: 0.7,
            chorusLevel: 0.5, chorusRateHz: 0.9, chorusDepthMs: 1.8,
            delayLevel: 0.6, delayTimeMs: 280, delayFeedback: 0.35
        )
        let room = EffectParameters(
            reverbType: .room, reverbLevel: 0.7, reverbTime: 0.3,
            chorusLevel: 0, chorusRateHz: 0.9, chorusDepthMs: 1.8,
            delayLevel: 0, delayTimeMs: 300, delayFeedback: 0.35
        )
        // Warmup (first-mix snaps, smoother settling) off-hook.
        for channel in 0..<16 {
            unit.setChannelSend(
                channel: UInt8(channel), reverb: 0.8, chorus: 0.4, delay: 0.5
            )
        }
        for _ in 0..<50 {
            e21UnitBlock(
                unit: unit, dry: dry, outL: &outL, outR: &outR, channels: 16
            )
        }
        RTAllocHook_begin()
        unit.reset()
        var short = room
        short.reverbType = .delay
        short.reverbDelayTimeMs = 1
        short.reverbDelayFeedback = 0
        short.delayTimeMs = 1
        short.delayFeedback = 0
        unit.snapParameters(short)
        for i in 0..<6 {
            e21UnitBlock(unit: unit, dry: dry, outL: &outL, outR: &outR, channels: i == 0 ? 1 : 0)
        }
        for block in 0..<1000 {
            // Live automation inside the window (every block: sends move;
            // every 100: full parameter swap — both must stay alloc-free).
            for channel in 0..<16 {
                let phase = Float((block + channel * 37) % 100) / 100
                unit.setChannelSend(
                    channel: UInt8(channel), reverb: phase, chorus: 1 - phase,
                    delay: phase * 0.5
                )
            }
            if block % 100 == 0 {
                unit.updateParameters(block % 200 == 0 ? hall : room)
            }
            e21UnitBlock(
                unit: unit, dry: dry, outL: &outL, outR: &outR, channels: 16
            )
        }
        let counted = RTAllocHook_end()
        print("E21(RT) PortEffectsUnit 1000 blocks: allocs=\(counted)")
        #expect(counted == 0)
    }

    // R4 gap ② STRICT: the pacer ring (sustained non-empty churn + a
    // wrap/straddle roll) and the backend diff/chase sub-block feed path
    // allocate 0 under the hook. Mirrors the unit tests' traffic shapes.
    @Test func mt32PacingZeroAlloc() throws {
        // Part A: verbatim churn shape (2 held + pop-1/push-1 × 4096).
        var pacer = MT32SysExPacer()
        let msg: [UInt8] = [0xC0, 5]
        for _ in 0..<2 {
            msg.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        RTAllocHook_begin()
        var cycles = 0
        while cycles < 4096 {
            pacer.advance(frames: 512)
            let popped = pacer.popDue(max: 1) { _ in }
            if popped == 1 {
                cycles += 1
                msg.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
            }
        }
        let churnCount = RTAllocHook_end()
        print("R4(RT) pacer churn 4096: allocs=\(churnCount)")
        #expect(cycles == 4096 && pacer.droppedCount == 0)
        #expect(churnCount == 0)

        // Part B: one wrap/straddle roll (big live fill, half-pop, refill
        // across the wrap, full drain) — exercises the scratch path.
        var ring = MT32SysExPacer()
        var big = (0..<500).map { UInt8($0 & 0xFF) }
        big[0] = 0xF0
        for _ in 0..<2000 {
            big.withUnsafeBufferPointer { _ = ring.enqueue($0) }
        }
        RTAllocHook_begin()
        ring.advance(frames: 40_000_000)
        _ = ring.popDue(max: 1000) { _ in }
        for _ in 0..<1000 {
            big.withUnsafeBufferPointer { _ = ring.enqueue($0) }
        }
        ring.advance(frames: 40_000_000)
        while ring.isPacing {
            _ = ring.popDue { _ in }
        }
        let wrapCount = RTAllocHook_end()
        print("R4(RT) pacer wrap roll: allocs=\(wrapCount)")
        #expect(!ring.isPacing && ring.droppedCount == 0)
        #expect(wrapCount == 0)

        // Part C: backend diff path (dirty-shadow Reset + DT1 + PC/CC
        // chase through beginDiff, driven to idle at both sizes).
        for frames in [512, 4096] {
            let null = R4NullEmulator()
            let backend = MT32Backend(
                emulator: null, partialCount: 32, dacMode: .accurate
            )
            try backend.configure(sampleRate: 48_000)
            var left = [Float](repeating: 0, count: frames)
            var right = [Float](repeating: 0, count: frames)
            let writes1 = [
                MT32TargetWrite(device: 0x10, address: 0x030000, data: [9, 9, 9, 9])
            ]
            let writes2 = [
                MT32TargetWrite(device: 0x10, address: 0x040000, data: [7, 7])
            ]
            let chase = [
                MT32ChaseShort(status: 0xC0, data1: 5, data2: 0),
                MT32ChaseShort(status: 0xB0, data1: 7, data2: 80),
            ]
            RTAllocHook_begin()
            backend.beginDiff(writes: writes1, chaseShorts: [])
            var guardA = 0
            while backend.isDiffActive || backend.pacingPendingCount > 0,
                guardA < 10_000
            {
                guardA += 1
                left.withUnsafeMutableBufferPointer { lp in
                    right.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: frames
                        )
                    }
                }
            }
            backend.beginDiff(writes: writes2, chaseShorts: chase)
            var guardB = 0
            while backend.isDiffActive || backend.pacingPendingCount > 0,
                guardB < 10_000
            {
                guardB += 1
                left.withUnsafeMutableBufferPointer { lp in
                    right.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: frames
                        )
                    }
                }
            }
            let diffCount = RTAllocHook_end()
            print(
                "R4(RT) backend diff frames=\(frames): allocs=\(diffCount) "
                    + "sysex=\(null.sysexCount) msgs=\(null.messageCount)"
            )
            #expect(guardA < 10_000 && guardB < 10_000)
            #expect(null.sysexCount == 3 && null.messageCount == 2)
            #expect(diffCount == 0)
        }
    }

    // FluidSynth C layer, steady render (voices held, no new events).
    // Run twice: identical zeros prove a stable zero, not a lucky pass.
    @Test func fluidSynthSteadyRenderMeasurement() throws {
        func measure() throws -> UInt64 {
            let (backend, catalog) = try e21Fluid()
            _ = catalog
            let select: (UInt8, UInt16, UInt8) -> Void = { ch, bank, prog in
                [
                    TimedBackendEvent(
                        sampleOffset: 0, port: 0, channel: ch,
                        event: .selectPreset(
                            source: PresetSourceID(rawValue: 1), bank: bank, program: prog
                        )
                    )
                ].withUnsafeBufferPointer { backend.send($0) }
            }
            for ch: UInt8 in [0, 1, 2, 3] { select(ch, 0, ch * 10) }
            select(9, 128, 0)
            let note: (UInt8, UInt8) -> Void = { ch, key in
                [
                    TimedBackendEvent(
                        sampleOffset: 0, port: 0, channel: ch,
                        event: .noteOn(note: key, velocity: 100)
                    )
                ].withUnsafeBufferPointer { backend.send($0) }
            }
            note(0, 60)
            note(1, 64)
            note(2, 67)
            note(9, 36)
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            for _ in 0..<50 {  // warmup off-hook (first-render lazies)
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            RTAllocHook_begin()
            for _ in 0..<1000 {
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) fluid steady-render 1000 blocks: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
        // VERDICT (2026-12-12): steady fluid_synth_process + our E16 mix
        // loop allocate ZERO. Strictly asserted.
    }

    // FluidSynth C layer, event-heavy path (note/CC/PC traffic + renders).
    @Test func fluidSynthEventPathMeasurement() throws {
        func measure() throws -> UInt64 {
            let (backend, _) = try e21Fluid()
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            // Scratch event list: capacity reserved OFF-hook, reused in-window
            // (the harness itself must never allocate inside the window).
            var scratch: [TimedBackendEvent] = []
            scratch.reserveCapacity(8)
            var i = 0
            for _ in 0..<50 {  // warmup: same traffic shape, off-hook
                e21FluidTraffic(backend: backend, step: &i, scratch: &scratch)
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            RTAllocHook_begin()
            for _ in 0..<1000 {
                e21FluidTraffic(backend: backend, step: &i, scratch: &scratch)
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) fluid event-path 1000 blocks: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
        // VERDICT (2026-12-12): noteOn/noteOff/CC/preset traffic + renders
        // allocate ZERO — FluidSynth voices/presets come from preallocated
        // pools after warmup. Strictly asserted.
    }

    @Test func fluidSystemEffectsZeroAlloc() throws {
        let (backend, _) = try e21Fluid()
        let events = [
            BackendEvent.selectPreset(source: PresetSourceID(rawValue: 1), bank: 0, program: 0),
            .controlChange(controller: 93, value: 80), .controlChange(controller: 94, value: 85),
            .drumKeyParameter(key: 60, parameter: .delaySend, value: 75),
            .drumKeyParameter(key: 60, parameter: .chorusSend, value: 90),
            .drumKeyParameter(key: 60, parameter: .reverbSend, value: 55),
            .noteOn(note: 60, velocity: 100),
        ].map { TimedBackendEvent(sampleOffset: 0, port: 0, channel: 0, event: $0) }
        var left = [Float](repeating: 0, count: 512)
        var right = left
        func play(_ program: UInt8, insertion: UInt16 = 0) {
            backend.reset(port: 0, standard: .gs)
            var params = EffectParameters.fluidSynthDefault
            params.chorusProgram = program
            params.gsEQ[3] = 70
            params.gsDelay[0] = program
            params.gsDelay[8] = 32
            params.gsDelay[10] = 24
            params.gsChorus[6] = 32
            params.gsChorus[7] = 24
            params.insertionType = insertion
            params.insertionParts = 1
            params.insertionOffsets = SIMD2(72, -64)
            params.gsReverbPreLPF = 5
            params.insertionValues[0x17] = 48
            params.insertionValues[0x18] = 40
            params.insertionValues[0x19] = 60
            backend.setEffectParameters(port: 0, params)
            events.withUnsafeBufferPointer { backend.send($0) }
            for _ in 0..<40 {
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        backend.render(left: l.baseAddress!, right: r.baseAddress!, frameCount: 512)
                    }
                }
            }
        }
        play(0)
        let types = GSInsertionReferenceTests.codes
        let count = measureRTAllocations {
            for type in types { play(4, insertion: type) }
            for program: UInt8 in 4...7 { play(program) }
        }
        #expect(count == 0)
        #expect(left.contains { abs($0) > 0.0001 })
    }

    @Test func xgFluidFirstActivationAndEditsZeroAlloc() throws {
        let (backend, _) = try e21Fluid()
        let events = [91, 93, 94].map { cc in TimedBackendEvent(sampleOffset: 0, port: 0, channel: 0,
            event: .controlChange(controller: UInt8(cc), value: 90)) }
        var left = [Float](repeating: 0, count: 512), right = left
        right[0] = 1
        backend.reset(port: 0, standard: .gm1)
        var params = EffectParameters.fluidSynthDefault
        params.xg[0] = 1; params.xg[1] = 0
        params.xg[0x20] = 0x41; params.xg[0x21] = 0
        params.xg[0x5A] = 1; params.xg[0x41] = 0
        let count = measureRTAllocations {
            backend.reset(port: 0, standard: .xg)
            events.withUnsafeBufferPointer { backend.send($0) }
            for program: UInt8 in 0...0x52 {
                params.xg[0x40] = program
                params.xg[0x2C] = program
                backend.setEffectParameters(port: 0, params)
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        backend.render(left: l.baseAddress!, right: r.baseAddress!, frameCount: 512)
                    }
                }
            }
        }
        #expect(count == 0)
    }

    @Test func fluidFallbackReverbZeroAlloc() throws {
        let (backend, _) = try e21Fluid()
        let events = [
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0,
                event: .selectPreset(source: PresetSourceID(rawValue: 1), bank: 0, program: 0)),
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0,
                event: .controlChange(controller: 91, value: 127)),
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0, event: .noteOn(note: 60, velocity: 100)),
        ]
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        func play(_ type: EffectParameters.ReverbType) {
            backend.reset(port: 0, standard: .gs)
            var params = EffectParameters.fluidSynthDefault
            params.reverbType = type
            params.chorusLevel = 0
            backend.setEffectParameters(port: 0, params)
            events.withUnsafeBufferPointer { backend.send($0) }
            for block in 0..<50 {
                if block == 40 { backend.allSoundOff(port: 0) }
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        backend.render(left: l.baseAddress!, right: r.baseAddress!, frameCount: 512)
                    }
                }
            }
        }
        play(.hall)  // Warm FluidSynth; include first fallback activation in the window.
        let counted = measureRTAllocations {
            for _ in 0..<10 {
                play(.plate)
                play(.delay)
            }
        }
        #expect(counted == 0)
        // Only the echo is left after ten blocks without a voice or chorus.
        #expect(left.contains { abs($0) > 0.0001 })
    }

    // Native-parameter events (tuning select incl. an undefined table, SF2/AWE32 NRPN,
    // clear) and port reset must stay allocation-free on the RT thread.
    @Test func fluidNativeParameterEventsZeroAlloc() throws {
        func measure() throws -> UInt64 {
            let (backend, _) = try e21Fluid()
            var scratch: [TimedBackendEvent] = []
            scratch.reserveCapacity(8)
            func traffic(_ step: Int) {
                let ch = UInt8(step % 4)
                scratch.removeAll(keepingCapacity: true)
                for event in [
                    BackendEvent.tuningSelect(bank: 0, program: 0),
                    .tuningSelect(bank: 3, program: UInt8(step % 128)),  // undefined tables
                    .sf2Generator(gen: 8, data: UInt16(8192 + step)),
                    .sf2Generator(gen: 36, data: 9000),
                    .awe32Parameter(gen: 21, data: UInt16(step % 128)),
                    .nativeParametersClear,
                ] {
                    scratch.append(
                        TimedBackendEvent(sampleOffset: 0, port: 1, channel: ch, event: event))
                }
                scratch.withUnsafeBufferPointer { backend.send($0) }
                if step % 50 == 0 { backend.reset(port: 1, standard: .gm1) }
            }
            for i in 0..<100 { traffic(i) }  // warmup off-hook
            RTAllocHook_begin()
            for i in 0..<400 { traffic(i) }
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) fluid native params: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
    }

    // Whole chain with the real synth (same harness as the strict test).
    @Test func fullChainWithFluidSynthMeasurement() throws {
        func measure() throws -> UInt64 {
            let (backend, catalog) = try e21Fluid()
            let core = try e21PlayingCore(backend: backend, catalog: catalog)
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            e21Drive(core, blocks: 200, frames: 512, l: &l, r: &r)
            _ = core.commands.receiveCompletion(timeout: 5)
            RTAllocHook_begin()
            e21Drive(core, blocks: 1000, frames: 512, l: &l, r: &r)
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) full fluid chain 1000 blocks: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
        // VERDICT (2026-12-12, FluidSynth 2.6.3): the whole chain INCLUDING
        // FluidSynth's C internals allocates ZERO over 1000 steady blocks —
        // corroborates the S02 spike (500 noteon+render cycles, zero heap
        // growth). Asserted strictly per the E21 ticket.
    }

    // Seek/fold chase re-sends identical tuning tables on every fold;
    // fluid_synth_tune_notes allocates a fresh tuning per call upstream,
    // so repeats must be skipped by the backend dedupe (N3).
    @Test func tuningTableRepeatWritesZeroAlloc() throws {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48_000)
        _ = try backend.loadSoundFontStack([e21GUPath])
        var cents = (0..<128).map { Double($0) * 100.0 }
        cents[60] += 50
        // First write creates the table (upstream allocation, off-hook).
        backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        RTAllocHook_begin()
        backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        let repeats = RTAllocHook_end()
        // A changed table goes through once, then repeats are free again.
        cents[60] += 25
        backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        RTAllocHook_begin()
        backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        let afterChange = RTAllocHook_end()
        print("E21(RT) tuning repeat writes: repeats=\(repeats) afterChange=\(afterChange)")
        #expect(repeats == 0)
        #expect(afterChange == 0)
    }

    // E26/E27 §7.4 handoff: release → acquire → adoptLoopData process with
    // zero RT allocations. Command posts/acks stay outside the measured
    // windows (they are control-side); the render blocks are under the hook.
    @Test func hotSwapHandoffBlocksZeroAlloc() throws {
        func measureAcquire(_ makeSecond: () throws -> any AudioSynthBackend) throws
            -> (release: UInt64, acquire: UInt64, adopt: UInt64)
        {
            let first = E21NullSink()
            try first.configure(sampleRate: 48_000)
            let core = try e21PlayingCore(
                backend: first, catalog: e21NullCatalog())
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            e21Drive(core, blocks: 64, frames: 512, l: &l, r: &r)
            _ = core.commands.receiveCompletion(timeout: 5)  // play ack
            let second = try makeSecond()
            let emptyApplies = [[LoopApply(events: [], calls: [])]]
            // One off-hook handoff warms any first-use lazy path (the
            // measured windows below must be genuinely steady-state).
            #expect(
                core.commands.post(.releaseBackend(0), generation: 0, timeout: 5)
                    != nil)
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            _ = core.commands.receiveCompletion(timeout: 5)
            #expect(
                core.commands.post(
                    .acquireBackend(0, backend: first), generation: 0, timeout: 5
                ) != nil)
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            _ = core.commands.receiveCompletion(timeout: 5)

            #expect(
                core.commands.post(.releaseBackend(0), generation: 0, timeout: 5)
                    != nil)
            RTAllocHook_begin()
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            let release = RTAllocHook_end()
            _ = core.commands.receiveCompletion(timeout: 5)

            #expect(
                core.commands.post(
                    .acquireBackend(0, backend: second), generation: 0, timeout: 5
                ) != nil)
            RTAllocHook_begin()
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            let acquire = RTAllocHook_end()
            _ = core.commands.receiveCompletion(timeout: 5)

            let routing = PortRouting.build(
                sourcePortCount: 1, sourceStandards: [.gm1],
                backends: [second.supportedPortCount], policy: .fold)
            let standards = [routing.initialStandards]
            #expect(
                core.commands.post(
                    .setRouting(routing, perSegmentStandards: standards), generation: 0, timeout: 5
                ) != nil)
            RTAllocHook_begin()
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            let route = RTAllocHook_end()
            _ = core.commands.receiveCompletion(timeout: 5)
            #expect(route == 0)
            withExtendedLifetime(standards) {}

            #expect(
                core.commands.post(
                    .adoptLoopData(
                        applies: emptyApplies, needsPacing: [false],
                        setupSysExPreloaded: false
                    ), generation: 0, timeout: 5
                ) != nil)
            RTAllocHook_begin()
            e21Drive(core, blocks: 12, frames: 512, l: &l, r: &r)
            let adopt = RTAllocHook_end()
            _ = core.commands.receiveCompletion(timeout: 5)
            return (release, acquire, adopt)
        }

        let fluidLike = try measureAcquire { E21NullSink() }
        print(
            "E26(RT) handoff fluid-like: release=\(fluidLike.release) "
                + "acquire=\(fluidLike.acquire) adopt=\(fluidLike.adopt)"
        )
        #expect(fluidLike.release == 0)
        #expect(fluidLike.acquire == 0)
        #expect(fluidLike.adopt == 0)

        let mt32 = try measureAcquire {
            let backend = MT32Backend(
                emulator: R4NullEmulator(), partialCount: 32, dacMode: .accurate)
            try backend.configure(sampleRate: 48_000)
            return backend
        }
        print(
            "E27(RT) handoff mt32: release=\(mt32.release) "
                + "acquire=\(mt32.acquire) adopt=\(mt32.adopt)"
        )
        #expect(mt32.release == 0)
        #expect(mt32.acquire == 0)
        #expect(mt32.adopt == 0)
    }

    // §5 dynamic SoundFont fallback: an unpinned selectPreset must queue on
    // the control side without touching program_select (no disk I/O, no
    // allocation) on the RT thread. Run twice for a stable zero.
    @Test func dynamicUnpinnedPresetQueuesZeroAlloc() throws {
        func measure() throws -> UInt64 {
            let backend = FluidSynthBackend()
            try backend.configure(
                sampleRate: 48_000, dynamicSampleLoading: true)
            _ = try backend.loadSoundFontStack([e21GUPath])
            var scratch = [
                TimedBackendEvent(
                    sampleOffset: 0, port: 0, channel: 0,
                    event: .selectPreset(
                        source: PresetSourceID(rawValue: 1), bank: 0, program: 40
                    )
                )
            ]
            RTAllocHook_begin()
            scratch.withUnsafeBufferPointer { backend.send($0) }
            let count = RTAllocHook_end()
            #expect(backend.pendingApproxCount == 1)
            _ = backend.drainPendingPresetRequests()
            return count
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) dynamic unpinned preset queue: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
    }

    // §5 pinned path: selectPreset must stay allocation-free (pin already
    // loaded the samples off the RT thread).
    @Test func dynamicPinnedSelectRendersZeroAlloc() throws {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48_000, dynamicSampleLoading: true)
        _ = try backend.loadSoundFontStack([e21GUPath])
        let source = PresetSourceID(rawValue: 1)
        let keys: Set<FluidPresetKey> = [
            FluidPresetKey(source: source, bank: 0, program: 0),
            FluidPresetKey(source: source, bank: 0, program: 40),
        ]
        #expect(backend.pinPresets(keys) == 2)
        var scratch = [
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0,
                event: .selectPreset(source: source, bank: 0, program: 40))
        ]
        var l = [Float](repeating: 0, count: 512)
        var r = [Float](repeating: 0, count: 512)
        func renderBlock() {
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    backend.render(
                        left: lp.baseAddress!, right: rp.baseAddress!,
                        frameCount: 512)
                }
            }
        }
        // Warmup off-hook: voices/preset caches already used once.
        scratch.withUnsafeBufferPointer { backend.send($0) }
        renderBlock()
        scratch[0] = TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: 0,
            event: .selectPreset(source: source, bank: 0, program: 0))
        RTAllocHook_begin()
        scratch.withUnsafeBufferPointer { backend.send($0) }
        renderBlock()
        let count = RTAllocHook_end()
        print("E21(RT) dynamic pinned select+render: allocs=\(count)")
        #expect(count == 0)
        #expect(backend.pendingApproxCount == 0)
    }

    // ymfm YMF262, steady render. Warmup is off-hook: the first
    // catch_unwind may initialize thread-local state.
    @Test func ymf262SteadyRenderMeasurement() throws {
        func measure() throws -> UInt64 {
            let backend = YMF262Backend()
            try backend.configure(sampleRate: 48_000)
            [
                TimedBackendEvent(
                    sampleOffset: 0, port: 0, channel: 0,
                    event: .noteOn(note: 60, velocity: 100)
                )
            ].withUnsafeBufferPointer { backend.send($0) }
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            for _ in 0..<50 {
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            backend.setMasterVolume(port: 0, 1.0)
            RTAllocHook_begin()
            for _ in 0..<1000 {
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print("E21(RT) ymf262 steady-render 1000 blocks: first=\(first) second=\(second)")
        #expect(first == 0 && second == 0)
    }

    // ymfm YMF262 event path, including the live master-volume knob.
    @Test(arguments: [false, true])
    func ymf262EventPathMeasurement(original: Bool) throws {
        func measure() throws -> UInt64 {
            let backend = YMF262Backend(original: original)
            try backend.configure(sampleRate: 48_000)
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            var scratch: [TimedBackendEvent] = []
            scratch.reserveCapacity(8)
            var step = 0
            for _ in 0..<50 {
                e21YmfTraffic(backend: backend, step: &step, scratch: &scratch)
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            backend.setMasterVolume(port: 0, 0.25)
            RTAllocHook_begin()
            for _ in 0..<1000 {
                e21YmfTraffic(backend: backend, step: &step, scratch: &scratch)
                if step % 16 == 0 {
                    backend.setMasterVolume(port: 0, Float(step % 64) / 64)
                }
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        backend.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: 512
                        )
                    }
                }
            }
            return RTAllocHook_end()
        }
        let first = try measure()
        let second = try measure()
        print(
            "E21(RT) ymf262 original=\(original) event-path 1000 blocks: first=\(first) second=\(second)"
        )
        #expect(first == 0 && second == 0)
    }
}

// MARK: - Measurement-loop helpers (caller buffers; no allocation inside)

private func e21UnitBlock(
    unit: PortEffectsUnit, dry: [Float], outL: inout [Float], outR: inout [Float],
    channels: Int
) {
    dry.withUnsafeBufferPointer { dp in
        outL.withUnsafeMutableBufferPointer { lp in
            outR.withUnsafeMutableBufferPointer { rp in
                for channel in 0..<channels {
                    unit.addChannelDry(
                        channel: UInt8(channel), left: dp.baseAddress!,
                        right: dp.baseAddress!, count: 512
                    )
                }
                unit.mix(
                    intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                    count: 512
                )
            }
        }
    }
}

/// One block's worth of mixed synth traffic (notes + CCs + periodic PC).
private func e21YmfTraffic(
    backend: YMF262Backend, step: inout Int, scratch: inout [TimedBackendEvent]
) {
    let ch = UInt8(step % 4)
    let key = UInt8(48 + (step % 24))
    scratch.removeAll(keepingCapacity: true)
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .noteOn(note: key, velocity: 100)
        ))
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .noteOff(note: UInt8(48 + ((step + 23) % 24)), velocity: 0)
        ))
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .controlChange(controller: 11, value: UInt8(40 + (step % 80)))
        ))
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .pitchBend(value: UInt16(8192 + (step % 17) * 40))
        ))
    if step % 20 == 0 {
        scratch.append(
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: ch,
                event: .programChange(UInt8((step * 3) % 128))
            ))
    }
    scratch.withUnsafeBufferPointer { backend.send($0) }
    step += 1
}

private func e21FluidTraffic(
    backend: FluidSynthBackend, step: inout Int, scratch: inout [TimedBackendEvent]
) {
    let ch = UInt8(step % 4)
    let key = UInt8(60 + (step % 12))
    scratch.removeAll(keepingCapacity: true)
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .noteOn(note: key, velocity: 100)
        ))
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .noteOff(note: UInt8(60 + ((step + 11) % 12)), velocity: 64)
        ))
    scratch.append(
        TimedBackendEvent(
            sampleOffset: 0, port: 0, channel: ch,
            event: .controlChange(controller: 10, value: UInt8(40 + (step % 40)))
        ))
    if step % 25 == 0 {
        scratch.append(
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: ch,
                event: .selectPreset(
                    source: PresetSourceID(rawValue: 1), bank: 0,
                    program: UInt8((step * 7) % 128)
                )
            ))
    }
    scratch.withUnsafeBufferPointer { backend.send($0) }
    step += 1
}
