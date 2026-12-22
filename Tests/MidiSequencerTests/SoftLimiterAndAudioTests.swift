// SPDX-License-Identifier: GPL-3.0-or-later
// E17: limiter + render pipeline acceptance (§7.3, §7.4, design p.8).
//
// NOTE (test as mini-E19): these tests prepare payloads control-side, commit
// them, and drive the core exclusively through AudioCommands — the exact E19
// protocol, including payload retention (locals stay alive for the test, so
// nothing can dealloc on RT — the documented E19 contract, trivially met).

import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// MARK: - Fixtures (E13 patterns, copied — no churn on E13's tests)

// Shared E17/E18 fixtures (internal by design — E18's exporter tests reuse
// the tone backend, song builders, and pipeline drivers verbatim).
let fullCaps: BackendCapabilities = [
    .presetSelection, .masterVolume, .reverb, .chorus, .variationEffect,
    .octaveTuning, .mtsTuning, .masterTuning, .drumKeyParameters,
]

func gmCatalog() -> PresetCatalog {
    var entries: [PresetEntry] = []
    for program in 0..<128 {
        entries.append(
            PresetEntry(
                source: PresetSourceID(rawValue: 1), bank: 0, program: UInt8(program), name: ""
            ))
    }
    entries.append(
        PresetEntry(source: PresetSourceID(rawValue: 1), bank: 128, program: 0, name: ""))
    return PresetCatalog(entries: entries)
}

func makeRouting() -> PortRouting {
    PortRouting.build(sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold)
}

func voice(
    _ kind: RawMIDIEvent.Kind, tick: UInt32, channel: UInt8, data1: UInt8, data2: UInt8 = 0
) -> RawMIDIEvent {
    RawMIDIEvent(
        tick: tick, kind: kind, channel: channel, port: 0, data1: data1, data2: data2,
        payload: .inlineValue(value: 0, length: 0)
    )
}

/// ppq 24000 @120bpm @48kHz = exactly 1 frame per tick.
func makeSong(endTick: UInt32) -> PreparedSong {
    let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: endTick)
    let score = ScoreTimelineBuilder.build(
        events: [], tempoMap: tempoMap, routing: makeRouting(), standards: [.gm1],
        arena: PayloadArena(), endTick: endTick
    )
    let segment = PreparedSegment(
        index: 0, events: [], endTick: endTick, tempoMap: tempoMap,
        loop: .disabled, loopDiagnostics: [], score: score,
        durationSeconds: tempoMap.durationSeconds, startSeconds: 0
    )
    return PreparedSong(
        segments: [segment], mode: .concatenate, totalSeconds: segment.durationSeconds)
}

func scanTracker(_ raws: [RawMIDIEvent], routing: PortRouting) throws
    -> ActiveNoteTracker
{
    var budget = MemoryBudget()
    return try ActiveNoteTracker.scan(
        events: raws.map { MergedEvent(event: $0, track: 0, priority: 0) },
        routing: routing, budget: &budget
    )
}

/// Deterministic sine backend (440 Hz @0.5 while sounding; instant on/off).
final class TestToneBackend: AudioSynthBackend, ArenaConsumingBackend, @unchecked Sendable {
    var listeningTrimDB: Float = 0
    var arenaTrimDB: Float?
    func setActiveArena(_ arena: PayloadArena?) {
        if let arenaTrimDB, arena != nil { listeningTrimDB = arenaTrimDB }
    }
    let id = "tone"
    let displayName = "Tone"
    let supportedPortCount = 1
    let capabilities: BackendCapabilities = [.presetSelection, .masterVolume]
    var sampleRate = 48_000.0
    var sounding = false
    var renderCount = 0
    var phase = 0.0
    var amplitude: Float = 0.5

    func configure(sampleRate: Double) throws { self.sampleRate = sampleRate }
    func reset(port: UInt8, standard: MIDIStandard) { sounding = false }
    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        for timed in events {
            switch timed.event {
            case .noteOn(_, let velocity) where velocity > 0:
                sounding = true
            case .noteOff, .noteOn:
                sounding = false
            default:
                break
            }
        }
    }

    func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
    func allNotesOff(port: UInt8?) { sounding = false }
    func allSoundOff(port: UInt8?) { sounding = false }
    func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        renderCount += 1
        for i in 0..<frameCount {
            let sample: Float =
                sounding ? amplitude * sin(Float(phase) * 2 * Float.pi * 440 / Float(sampleRate)) : 0
            phase += 1
            left[i] = sample
            right[i] = sample
        }
    }
}

func commitPayload(
    noteKey: UInt8, engines: [CompatEngine]? = nil, tracker: ActiveNoteTracker? = nil
) throws -> (CommitSongPayload, PortRouting) {
    let routing = makeRouting()
    let raws = [
        voice(.noteOn, tick: 0, channel: 0, data1: noteKey, data2: 100),
        voice(.noteOff, tick: 24000, channel: 0, data1: noteKey),
    ]
    let song = makeSong(endTick: 100000)
    let empty = LoopApply(events: [], calls: [])
    let payload = SequencerSong(
        prepared: song,
        streams: [raws.map { ScheduledEvent(tick: $0.tick, input: .voice($0)) }],
        loopApplies: [[empty]],
        loopNeedsPacing: [false],
        lyrics: [[]]
    )
    return (
        CommitSongPayload(
            song: payload, midiBackends: [], engines: engines ?? [makeEngine()],
            tracker: try tracker ?? scanTracker(raws, routing: routing), router: routing
        ), routing
    )
}

func renderBlock(
    _ core: EngineRenderCore, frames: Int = 512
) -> (l: [Float], r: [Float]) {
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            _ = core.render(
                intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, frameCount: frames
            )
        }
    }
    return (l, r)
}
@discardableResult
func run(
    _ core: EngineRenderCore, _ command: AudioCommand, frames: Int = 512
) -> AudioCompletion? {
    _ = core.commands.post(command, generation: 0, timeout: 5)
    _ = renderBlock(core, frames: frames)
    return core.commands.receiveCompletion(timeout: 5)?.payload
}

func tapLatest(_ core: EngineRenderCore, count: Int = 2048) -> [Float] {
    var buf: [Float] = []
    core.realtimePCMTap.readLatest(&buf, count: count)
    return buf
}

@Suite struct SoftLimiterTests {
    @Test func limiterCeilingHoldsOnExtremes() {
        let limiter = SoftLimiter(sampleRate: 48_000)
        // Stacked ±10 impulses + sustained +10 overdrive + silence gaps.
        for round in 0..<4 {
            var l = [Float](repeating: 0, count: 512)
            var r = [Float](repeating: 0, count: 512)
            for i in stride(from: 0, to: 512, by: 64) {
                l[i] = i % 128 == 0 ? 10 : -10
                r[i] = i % 128 == 0 ? -10 : 10
            }
            if round == 2 {
                for i in 100..<200 {
                    l[i] = 10
                    r[i] = 10
                }
            }
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    limiter.process(left: lp.baseAddress!, right: rp.baseAddress!, count: 512)
                }
            }
            #expect(l.allSatisfy { abs($0) <= 1.0 })
            #expect(r.allSatisfy { abs($0) <= 1.0 })
        }
    }

    /// 回歸：增益必須在 5 ms 前瞻內線性漸降，不可在大振幅波形上瞬間跳階（會變成喀聲）。
    @Test func limiterAttackIsSmoothNotStepped() {
        let limiter = SoftLimiter(sampleRate: 48_000)
        let n = 4096
        // 0.5 的 440 Hz 正弦，第 2000 個取樣起升為 2.0（超載 6 dB）。
        var l = (0..<n).map { i -> Float in
            let amp: Float = i < 2000 ? 0.5 : 2.0
            return amp * sin(2 * .pi * 440 * Float(i) / 48_000)
        }
        var r = l
        let dry = l
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                limiter.process(left: lp.baseAddress!, right: rp.baseAddress!, count: n)
            }
        }
        #expect(l.allSatisfy { abs($0) <= 1.0 })
        // 輸出 = 延遲後的輸入 × 增益；逐點推回增益，相鄰差不可有突階。
        var maxStep: Float = 0
        for i in 242..<n where abs(dry[i - 240]) > 0.3 && abs(dry[i - 241]) > 0.3 {
            let g = l[i] / dry[i - 240]
            let p = l[i - 1] / dry[i - 241]
            maxStep = max(maxStep, abs(g - p))
        }
        #expect(maxStep < 0.01)  // 線性斜坡每點約 0.002；舊版瞬間跳階約 0.5
    }

    @Test func limiterIsTransparentUnderThreshold() {
        let limiter = SoftLimiter(sampleRate: 48_000)
        #expect(limiter.latencyFrames == 240)  // 5 ms @48k (E19 feeds the clock)
        var sine = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            sine[i] = 0.5 * sin(Float(i) * 2 * Float.pi * 440 / 48_000)
        }
        var l = sine
        var r = sine
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                limiter.process(left: lp.baseAddress!, right: rp.baseAddress!, count: 2048)
            }
        }
        // Bit-transparent modulo the lookahead delay (gain exactly 1.0).
        for i in 0..<1500 {
            #expect(l[i + 240] == sine[i])
            #expect(r[i + 240] == sine[i])
        }
    }

    @Test func limiterBypassPassesOriginal() {
        let limiter = SoftLimiter(sampleRate: 48_000)
        limiter.isBypassed = true
        // Settle the 5 ms crossfade first.
        var zeros = [Float](repeating: 0, count: 1024)
        zeros.withUnsafeMutableBufferPointer { zp in
            limiter.process(left: zp.baseAddress!, right: zp.baseAddress!, count: 1024)
        }
        var l = [Float](repeating: 0, count: 512)
        var r = [Float](repeating: 0, count: 512)
        l[0] = 10
        r[0] = -10
        l.withUnsafeBufferPointer { lp in
            var lo = Array(lp)
            r.withUnsafeBufferPointer { rp in
                var ro = Array(rp)
                lo.withUnsafeMutableBufferPointer { lop in
                    ro.withUnsafeMutableBufferPointer { rop in
                        limiter.process(
                            left: lop.baseAddress!, right: rop.baseAddress!, count: 512
                        )
                    }
                }
                // Bypassed = delayed original (ceiling lifted by definition).
                #expect(lo[240] == 10)
                #expect(ro[240] == -10)
            }
        }
    }
}

@Suite struct AudioPipelineTests {
    /// p.8: sounding → tap carries the real mix (bit-exact); mute → flatline;
    /// master 0 → flatline (tap sits post-gain, post-limiter).
    @Test func tapFollowsAudibleMix() throws {
        let core = EngineRenderCore()
        // Isolate the source from stereo reflections and delayed reverb tails.
        var dry = MixerSettings()
        dry.reverbMix = 0
        core.setMixerStopped(dry)
        let tone = TestToneBackend()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [tone]
        core.loadSongStopped(
            payload.song, backends: [tone], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        var out: [Float] = []
        for _ in 0..<4 {
            out.append(contentsOf: renderBlock(core).l)
        }
        let tap = tapLatest(core)
        #expect(tap.max() ?? 0 > 0.01)  // real PCM, not a flatline
        #expect(tap == Array(out.suffix(2048)))  // bit-exact mix copy
        // Full mute → flatline (mute drains the note; the tap goes exactly 0).
        #expect(
            run(
                core,
                .mute(
                    ChannelMute(
                        sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0,
                        destChannel: 0, enabled: true
                    ))
            ) == .done
        )
        // The tap holds 2048 frames of history: flush with 5 silent blocks.
        for _ in 0..<5 {
            _ = renderBlock(core)
        }
        #expect(tapLatest(core).allSatisfy { $0 == 0 })
        // Master 0 → flatline (settled tail; the 5 ms ramp decays first).
        #expect(
            run(
                core,
                .mute(
                    ChannelMute(
                        sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0,
                        destChannel: 0, enabled: false
                    ))
            ) == .done
        )
        #expect(run(core, .setMasterGain(0)) == .done)
        _ = renderBlock(core, frames: 2048)
        #expect(tapLatest(core).suffix(1024).allSatisfy { $0 == 0 })
    }

    @Test func pausedCommitRefusesLiveSwapAndPreservesOldBackendUntilPause() throws {
        let core = EngineRenderCore()
        let first = TestToneBackend()
        let second = TestToneBackend()
        var (payload, _) = try commitPayload(noteKey: 60)
        payload.midiBackends = [first]
        try core.commitPausedSong(payload, arena: PayloadArena())
        #expect(run(core, .play) == .done)
        payload.midiBackends = [second]
        #expect(throws: ExclusiveRenderError.busy) {
            try core.commitPausedSong(payload, arena: PayloadArena())
        }
        let count = first.renderCount
        _ = renderBlock(core)
        #expect(first.renderCount > count)
        #expect(second.renderCount == 0)
        #expect(run(core, .pause) == .done)
        try core.commitPausedSong(payload, arena: PayloadArena())
        #expect(run(core, .play) == .done)
        #expect(second.renderCount > 0)
    }

    @Test func detachAfterUnloadReleasesAudioAndMIDISlots() throws {
        let core = EngineRenderCore()
        for _ in 0..<3 {
            weak var retired: TestToneBackend?
            do {
                let tone = TestToneBackend()
                retired = tone
                let (payload, routing) = try commitPayload(noteKey: 60)
                core.loadSongStopped(
                    payload.song, backends: [tone], engines: payload.engines,
                    tracker: payload.tracker, router: routing)
                #expect(run(core, .play) == .done)
                #expect(run(core, .unload) == .done)
            }
            #expect(retired != nil)
            try core.detachStoppedSong()
            #expect(retired == nil)
            _ = renderBlock(core)
        }
    }

    /// §7.4 handoff: release fades 5 ms → completion → backend untouched
    /// (render count frozen, output silent) → acquire resumes calling it.
    @Test func releaseBackendFadesAndHandsOff() throws {
        let core = EngineRenderCore()
        // Isolate the source from stereo reflections and delayed reverb tails.
        var dry = MixerSettings()
        dry.reverbMix = 0
        core.setMixerStopped(dry)
        let tone = TestToneBackend()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [tone]
        core.loadSongStopped(
            payload.song, backends: [tone], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        _ = renderBlock(core)
        #expect(core.commands.post(.releaseBackend(0), generation: 0, timeout: 5) != nil)
        var completion: AudioCompletion? = nil
        for _ in 0..<20 {
            _ = renderBlock(core)
            completion = core.commands.tryReceiveCompletion()?.payload
            if completion != nil { break }
        }
        #expect(completion == .backendReleased(0))
        let frozen = tone.renderCount
        let silent = renderBlock(core)
        #expect(silent.l.allSatisfy { $0 == 0 })
        #expect(tone.renderCount == frozen)  // E17 stopped calling it: exclusive
        #expect(run(core, .acquireBackend(0, backend: tone)) == .backendAcquired(0))
        _ = renderBlock(core)
        #expect(tone.renderCount > frozen)  // calling resumed
    }

    /// §7.4 latest-wins commit: song B's events reach its backend; song A's
    /// backend goes quiet (never called again).
    @Test func commitSongSwapsPayload() throws {
        let core = EngineRenderCore()
        let toneA = TestToneBackend()
        var (payloadA, routing) = try commitPayload(noteKey: 60)
        payloadA.midiBackends = [toneA]
        core.loadSongStopped(
            payloadA.song, backends: [toneA], engines: payloadA.engines,
            tracker: payloadA.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        _ = renderBlock(core)
        let recording = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
        var (payloadB, _) = try commitPayload(noteKey: 64)
        payloadB.midiBackends = [recording]
        #expect(run(core, .commitSong(payloadB)) == .songCommitted)
        _ = renderBlock(core)
        let keys = recording.calls.compactMap { call -> UInt8? in
            if case .events(let events) = call {
                for event in events {
                    if case .noteOn(let note, let velocity) = event.event, velocity > 0 {
                        return note
                    }
                }
            }
            return nil
        }
        #expect(keys.contains(64))  // B's stream drives the new backend
        let frozenA = toneA.renderCount
        _ = renderBlock(core)
        #expect(toneA.renderCount == frozenA)  // A retired: never called again
    }

    /// p.8 pause: the tap freezes its last frame (never tracks tails), while
    /// the callback keeps rendering (backend render counts advance); resume
    /// reconnects the tap (live data differs from the frozen frame).
    @Test func pauseFreezesTapButKeepsRendering() throws {
        let core = EngineRenderCore()
        let tone = TestToneBackend()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [tone]
        core.loadSongStopped(
            payload.song, backends: [tone], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        _ = renderBlock(core)
        _ = renderBlock(core)
        let frozen = tapLatest(core)
        #expect(frozen.max() ?? 0 > 0.01)
        #expect(run(core, .pause) == .done)
        let countAtPause = tone.renderCount
        _ = renderBlock(core)
        _ = renderBlock(core)
        #expect(tone.renderCount > countAtPause)  // callback alive: tails ring
        #expect(tapLatest(core) == frozen)  // tap frozen (not tracking tails)
        #expect(run(core, .play) == .done)
        _ = renderBlock(core)
        _ = renderBlock(core)
        #expect(tapLatest(core) != frozen)  // live again (differs from frozen)
    }
}
