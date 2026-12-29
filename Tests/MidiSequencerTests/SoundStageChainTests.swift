// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06b: master effect chain (EQ + sound stage) wired into the render core.
//
// Covers bit-exact bypass, Type 2 mid-block cut, Stop/Seek/commit isolation,
// real-time vs offline parity, control-side validation, continuous changes,
// natural-end tail cap. Public API only (shared E17 fixtures).

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// MARK: - Fixtures

private let sr = 48_000.0

private func strongStage() -> SoundStageSettings {
    SoundStageSettings(enabled: true, space: .preset(.cathedral), spaceAmount: 1.0)
}

/// The limiter's look-ahead delays the output by ~5 ms; level checks after a
/// boundary start past (5 ms chain fade + look-ahead).
private let settleFrames = 600

private func lateWetStage() -> MixerSettings {
    var s = MixerSettings()
    s.reverbMix = 0.35
    return s
}

private func peak(_ x: ArraySlice<Float>) -> Float { x.reduce(0) { max($0, abs($1)) } }

private func segment(index: Int, endTick: UInt32) -> PreparedSegment {
    let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: endTick)
    let score = ScoreTimelineBuilder.build(
        events: [], tempoMap: tempoMap, routing: makeRouting(), standards: [.gm1],
        arena: PayloadArena(), endTick: endTick
    )
    return PreparedSegment(
        index: index, events: [], endTick: endTick, tempoMap: tempoMap,
        loop: .disabled, loopDiagnostics: [], score: score,
        durationSeconds: tempoMap.durationSeconds, startSeconds: 0
    )
}

/// Type 2 style song: seg0 (note on at 0, unclosed → EOT releases it) then
/// seg1 (note on at its tick 0, ends at 100000).
func type2Payload(firstEnd: UInt32, tone: TestToneBackend, silentFirst: Bool = false) throws
    -> (CommitSongPayload, PortRouting)
{
    var segs = [segment(index: 0, endTick: firstEnd), segment(index: 5, endTick: 100_000)]
    var offset = 0.0
    for i in 0..<segs.count {
        segs[i].startSeconds = offset
        offset += segs[i].durationSeconds
    }
    let song = PreparedSong(segments: segs, mode: .concatenate, totalSeconds: offset)
    let routing = makeRouting()
    let raws0 = silentFirst ? [] : [voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 100)]
    let raws1 = [
        voice(.noteOn, tick: 0, channel: 1, data1: 64, data2: 100),
        voice(.noteOff, tick: 24_000, channel: 1, data1: 64),
    ]
    let tracker = try scanTracker(raws0 + raws1, routing: routing)
    let empty = LoopApply(events: [], calls: [])
    let payload = SequencerSong(
        prepared: song,
        streams: [raws0, raws1].map { $0.map { ScheduledEvent(tick: $0.tick, input: .voice($0)) } },
        loopApplies: [[empty], [empty]],
        loopNeedsPacing: [false, false],
        lyrics: [[], []]
    )
    return (
        CommitSongPayload(
            song: payload, midiBackends: [tone], engines: [makeEngine()],
            tracker: tracker, router: routing
        ), routing
    )
}

/// Single segment: note on at 0, off at `offTick`, song end 100000.
private func notePayload(offTick: UInt32, tone: TestToneBackend) throws
    -> (CommitSongPayload, PortRouting)
{
    let routing = makeRouting()
    let raws = [
        voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 100),
        voice(.noteOff, tick: offTick, channel: 0, data1: 60),
    ]
    let song = makeSong(endTick: 100_000)
    let empty = LoopApply(events: [], calls: [])
    let payload = SequencerSong(
        prepared: song,
        streams: [raws.map { ScheduledEvent(tick: $0.tick, input: .voice($0)) }],
        loopApplies: [[empty]], loopNeedsPacing: [false], lyrics: [[]]
    )
    return (
        CommitSongPayload(
            song: payload, midiBackends: [tone], engines: [makeEngine()],
            tracker: try scanTracker(raws, routing: routing), router: routing
        ), routing
    )
}

private func loadedCore(
    _ built: (CommitSongPayload, PortRouting), tone: TestToneBackend,
    stage: MixerSettings? = nil, play: Bool = true
) -> EngineRenderCore {
    let core = EngineRenderCore()
    let (payload, routing) = built
    core.loadSongStopped(
        payload.song, backends: [tone], engines: payload.engines,
        tracker: payload.tracker, router: routing
    )
    if let stage {
        core.setMixerStopped(stage)
    }
    if play { _ = core.commands.post(.play, generation: 0, timeout: 5) }
    return core
}

/// Renders blocks of the given sizes back to back (concatenated L / R).
private func render(_ core: EngineRenderCore, blocks: [Int]) -> (l: [Float], r: [Float]) {
    var l: [Float] = []
    var r: [Float] = []
    for n in blocks {
        let b = renderBlock(core, frames: n)
        l += b.l
        r += b.r
        while core.commands.receiveCompletion(timeout: 0) != nil {}
    }
    return (l, r)
}

private func uniform(_ size: Int, count: Int) -> [Int] { Array(repeating: size, count: count) }

private func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
    var m: Float = 0
    for i in 0..<min(a.count, b.count) { m = max(m, abs(a[i] - b[i])) }
    return m
}

// MARK: - Settings validation (control side)

@Suite("P2-06b SoundStageSettings")
struct SoundStageSettingsTests {
    @Test("default settings are the identity; custom space numbers are always finite and in range")
    func validation() {
        let rt = SoundStageSettings().resolved(sampleRate: sr)
        #expect(!rt.enabled && rt.isEffectIdentity && rt.bank == nil)

        let bad: [Double] = [.nan, .infinity, -.infinity, -1e30, 1e30, 0]
        for v in bad {
            var c = CustomSpace()
            c.preDelayMs = v
            c.rt60 = v
            c.hfRatio = v
            c.erLevelDB = v
            c.lateLevelDB = v
            c.wetHPFHz = v
            c.wetLPFHz = v
            c.diffusion = v
            var s = SoundStageSettings(enabled: true, space: .custom(c), spaceAmount: .nan)
            s.stereoWidth = Float(v)
            s.songReverbScale = Float(v)
            s.eq.gainsDB = [Float](repeating: Float(v), count: 10)
            for amount: Float in [.nan, .infinity, -5, 9, 0.5] {
                s.spaceAmount = amount
                let r = s.resolved(sampleRate: sr)
                #expect(r.spaceAmount.isFinite && r.spaceAmount >= 0 && r.spaceAmount <= 1)
                #expect(r.stereoWidth.isFinite && r.stereoWidth >= 0 && r.stereoWidth <= 1.5)
                #expect(
                    r.songReverbScale.isFinite && r.songReverbScale >= 0 && r.songReverbScale <= 1.5
                )
                #expect(r.outputTrimDB.isFinite && r.outputTrimDB <= 0)
                #expect(r.eqHeadroomDB.isFinite)
                for b in 0..<10 { #expect(r.eqGainsDB[b].isFinite && abs(r.eqGainsDB[b]) <= 12) }
                if let cfg = r.bank {
                    #expect(cfg.preDelaySeconds.isFinite)
                    #expect(cfg.preDelaySeconds >= 0 && cfg.preDelaySeconds <= 0.081)
                    #expect(cfg.rt60.isFinite && cfg.rt60 >= 0.1 && cfg.rt60 <= 8)
                    #expect(cfg.hfRatio.isFinite && cfg.hfRatio >= 0.05 && cfg.hfRatio <= 1)
                    #expect(cfg.erGain.isFinite && cfg.lateGain.isFinite)
                    #expect(cfg.wetHPFHz.isFinite && cfg.wetHPFHz >= 20 && cfg.wetHPFHz <= 500)
                    #expect(cfg.wetLPFHz.isFinite && cfg.wetLPFHz <= 0.45 * sr)
                    #expect(cfg.diffusion.isFinite)
                }
            }
        }
    }

    @Test("Codable round trip, tolerant of missing keys; defaults stay bypass")
    func codable() throws {
        var s = SoundStageSettings(enabled: true, space: .preset(.jazzClub), spaceAmount: 0.4)
        s.seat = .back
        s.stereoWidth = 1.2
        s.eq = EQSettings(
            gainsDB: [1, 2, 3, 0, 0, 0, 0, 0, -2, -3], autoHeadroom: true, preset: .custom)
        let data = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(SoundStageSettings.self, from: data) == s)

        var c = CustomSpace()
        c.rt60 = 2.5
        let custom = SoundStageSettings(enabled: true, space: .custom(c))
        let back = try JSONDecoder().decode(
            SoundStageSettings.self, from: JSONEncoder().encode(custom))
        #expect(back == custom)

        let empty = try JSONDecoder().decode(SoundStageSettings.self, from: Data("{}".utf8))
        #expect(empty == SoundStageSettings())
        let partial = try JSONDecoder().decode(
            SoundStageSettings.self, from: Data(#"{"enabled":true,"future":1}"#.utf8))
        #expect(partial.enabled && partial.spaceAmount == 1.0)
        // Garbage numbers in a file never reach the engine unvalidated.
        let wild = try JSONDecoder().decode(
            SoundStageSettings.self,
            from: Data(#"{"enabled":true,"spaceAmount":99,"stereoWidth":-4}"#.utf8))
        let rt = wild.resolved(sampleRate: sr)
        #expect(rt.spaceAmount <= 1 && rt.stereoWidth >= 0)
    }

    @Test("stage on + nothing selected is still an exact identity request")
    func enabledButEmptyIsIdentity() {
        let rt = SoundStageSettings(enabled: true).resolved(sampleRate: sr)
        #expect(rt.enabled && rt.isEffectIdentity)
    }
}

// MARK: - Render core integration

@Suite("P2-06b SoundStageChain", .serialized)
struct SoundStageChainTests {
    @Test(arguments: [Float(6.8), 0.4, -0.2, -3.3, -4.4, -4.7, -12.7])
    func listeningTrimOnlyChangesLevel(db: Float) throws {
        let tone = TestToneBackend()
        tone.amplitude = 0.125
        tone.arenaTrimDB = db
        let (payload, _) = try notePayload(offTick: 24_000, tone: tone)
        let core = EngineRenderCore()
        try core.commitPausedSong(payload, arena: PayloadArena())
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var source: [Float] = []
        var left = [Float](repeating: 0, count: 4096)
        var right = left
        _ = core.render(intoLeft: &left, intoRight: &right, frameCount: left.count) { l, _, n in
            source.append(contentsOf: UnsafeBufferPointer(start: l, count: n))
        }
        try #require(source.count == left.count)
        let signal = left.dropFirst(core.limiterLatencyFrames)
        #expect(peak(source[...]) > 0.12)
        #expect(left == right)
        let gain = powf(10, db / 20)
        #expect(zip(signal, source).allSatisfy { abs($0 - $1 * gain) < 1e-7 })
    }

    @Test func mixedBackendsUseIndependentTrims() throws {
        let a = TestToneBackend()
        let b = TestToneBackend()
        a.amplitude = 0.1
        b.amplitude = 0.1
        a.listeningTrimDB = 6.8
        b.listeningTrimDB = -12.7
        let (payload, routing) = try notePayload(offTick: 24_000, tone: a)
        let core = EngineRenderCore()
        core.loadSongStopped(
            payload.song, backends: [a, b], engines: [makeEngine(), makeEngine()],
            tracker: payload.tracker, router: routing)
        #expect(run(core, .play) == .done)
        // Route the song to A; manually start the same in-phase tone on B.
        b.sounding = true
        _ = renderBlock(core)
        let both = renderBlock(core)
        let expected = a.amplitude * (powf(10, 6.8 / 20) + powf(10, -12.7 / 20))
        #expect(abs(peak(both.l[...]) - expected) < 0.0001)
        #expect(both.l == both.r)
    }

    @Test("Raw ignores listening settings, processed protects peaks and uses reported delay")
    func bypassBitExact() throws {
        func play(_ output: EngineRenderCore.Output, _ settings: MixerSettings) throws -> [Float] {
            let tone = TestToneBackend()
            tone.amplitude = 1.5
            tone.listeningTrimDB = 6.8
            let (payload, routing) = try notePayload(offTick: 24_000, tone: tone)
            let core = EngineRenderCore(output: output)
            core.loadSongStopped(payload.song, backends: [tone], engines: payload.engines,
                tracker: payload.tracker, router: routing)
            core.setMixerStopped(settings)
            _ = core.commands.post(.play, generation: 0, timeout: 5)
            let out = render(core, blocks: uniform(512, count: 30)).l
            #expect(!core.mixerFailed)
            #expect(out.prefix(core.limiterLatencyFrames).allSatisfy { $0 == 0 })
            return out
        }
        let raw = try play(.raw, MixerSettings())
        #expect(peak(raw[...]) > 1)
        #expect(try play(.raw, lateWetStage()) == raw)
        let protected = try play(.processed, MixerSettings())
        #expect(peak(protected[...]) <= 1 && peak(protected[...]) > 0.5)
    }

    @Test("true-peak ceiling: −1 dBFS caps loud peaks, quiet audio stays bit-identical")
    func outputCeiling() throws {
        func play(amplitude: Float, ceilingDB: Float) throws -> [Float] {
            let tone = TestToneBackend()
            tone.amplitude = amplitude
            let (payload, routing) = try notePayload(offTick: 24_000, tone: tone)
            let core = EngineRenderCore(output: .processed)
            core.loadSongStopped(
                payload.song, backends: [tone], engines: payload.engines,
                tracker: payload.tracker, router: routing)
            var settings = MixerSettings()
            settings.outputCeilingDB = ceilingDB
            core.setMixerStopped(settings)
            _ = core.commands.post(.play, generation: 0, timeout: 5)
            #expect(!core.mixerFailed)
            return render(core, blocks: uniform(512, count: 30)).l
        }
        // Loud material: the default −1 dBFS ceiling must cap it, and the open
        // ceiling must actually be louder (proving the knob reaches the mixer).
        let loudOpen = try play(amplitude: 1.5, ceilingDB: 0)
        let loudCapped = try play(amplitude: 1.5, ceilingDB: MixerSettings.defaultOutputCeilingDB)
        let bound = Float(pow(10.0, Double(MixerSettings.defaultOutputCeilingDB) / 20.0))
        #expect(peak(loudCapped[...]) <= bound * 1.0001)
        #expect(peak(loudOpen[...]) > bound)

        // Quiet material sits below both ceilings and must not be touched.
        let quietOpen = try play(amplitude: 0.2, ceilingDB: 0)
        let quietCapped = try play(amplitude: 0.2, ceilingDB: -1)
        #expect(quietOpen == quietCapped)
    }

    @Test("track loudness balance scales the mix before the limiter")
    func trackLoudnessBalance() throws {
        func play(measured: Float?) throws -> [Float] {
            let tone = TestToneBackend()
            tone.amplitude = 0.4  // below the ceiling, so peak ∝ gain
            let (payload, routing) = try notePayload(offTick: 24_000, tone: tone)
            let core = EngineRenderCore(output: .processed)
            core.loadSongStopped(
                payload.song, backends: [tone], engines: payload.engines,
                tracker: payload.tracker, router: routing)
            core.setMixerStopped(MixerSettings())
            core.setTrackLoudnessStopped(
                measuredLUFS: measured, targetLUFS: MIDIEngineKitTarget())
            _ = core.commands.post(.play, generation: 0, timeout: 5)
            #expect(!core.mixerFailed)
            return render(core, blocks: uniform(512, count: 30)).l
        }
        func MIDIEngineKitTarget() -> Float { -18 }
        let open = try play(measured: nil)
        let balanced = try play(measured: -12)  // 6 dB below the target
        // Skip the 10 ms track-gain ramp: measure the settled tail.
        let openPeak = peak(open[8_000...])
        let balancedPeak = peak(balanced[8_000...])
        #expect(openPeak > 0.2)
        // −18 − (−12) = −6 dB, so the balanced render sits ~half as loud.
        let ratio = Double(balancedPeak / openPeak)
        #expect(ratio > 0.45 && ratio < 0.56, "ratio \(ratio)")
    }

    @Test("same settings: real-time render equals offline export (block size independent)")
    func realtimeEqualsOffline() throws {
        var stage = MixerSettings()
        stage.reverbMix = 0.35
        stage.eqDB[4] = 3
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "p206b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("o.wav")
        let tone = TestToneBackend()
        let (payload, _) = try notePayload(offTick: 24_000, tone: tone)
        try OfflineAudioExporter.export(
            payload: payload, to: url,
            options: ExportOptions(format: .float32, maxOutputSeconds: 1.0, mixerSettings: stage))
        let data = try Data(contentsOf: url)
        let frames = (data.count - 44) / 8
        #expect(frames == 48_000)
        var wavL = [Float](repeating: 0, count: frames)
        data.withUnsafeBytes { raw in
            let f = raw.baseAddress!.advanced(by: 44).assumingMemoryBound(to: Float.self)
            for i in 0..<frames { wavL[i] = f[2 * i] }
        }

        // Raw export must remain independent of the listening snapshot.
        let tone2 = TestToneBackend()
        let url2 = dir.appendingPathComponent("o2.wav")
        let (p2, _) = try notePayload(offTick: 24_000, tone: tone2)
        try OfflineAudioExporter.export(
            payload: p2, to: url2,
            options: ExportOptions(
                format: .float32, maxOutputSeconds: 1.0, applySoundStage: false, mixerSettings: stage))
        let plain = try Data(contentsOf: url2)
        var plainL = [Float](repeating: 0, count: frames)
        plain.withUnsafeBytes { raw in
            let f = raw.baseAddress!.advanced(by: 44).assumingMemoryBound(to: Float.self)
            for i in 0..<frames { plainL[i] = f[2 * i] }
        }
        #expect(maxAbsDiff(wavL, plainL) > 0.01)
        #expect(peak(wavL[...]) > 0.01)

        for size in [512, 1000, 4096] {
            let t = TestToneBackend()
            let core = loadedCore(
                try notePayload(offTick: 24_000, tone: t), tone: t)
            core.setMixerStopped(stage)
            let delay = core.limiterLatencyFrames
            #expect(delay > 0)
            let total = 48_000 + delay
            var blocks = uniform(size, count: total / size)
            if total % size != 0 { blocks.append(total % size) }
            let rt = render(core, blocks: blocks)
            let diff = maxAbsDiff(Array(rt.l.dropFirst(delay).prefix(frames)), wavL)
            print("[P2-06b] realtime vs offline (block \(size)): max |diff| = \(diff)")
            #expect(diff <= 1e-6)
        }
    }

    @Test("Type 2 cut mid-block: old tail is gone at the segment switch, new content is untouched")
    func type2MidBlockCut() throws {
        let stage = lateWetStage()
        let firstEnd: UInt32 = 20_000 + 137  // never a block multiple
        let toneA = TestToneBackend()
        let toneRef = TestToneBackend()
        let toneCtl = TestToneBackend()
        let blocks = uniform(512, count: 80)
        let withStage = render(
            loadedCore(
                try type2Payload(firstEnd: firstEnd, tone: toneA), tone: toneA, stage: stage),
            blocks: blocks)
        let plain = render(
            loadedCore(
                try type2Payload(firstEnd: firstEnd, tone: toneRef, silentFirst: true),
                tone: toneRef, stage: stage),
            blocks: blocks)
        // Control: same wet, same note-off instant, but no segment switch.
        let control = render(
            loadedCore(
                try notePayload(offTick: firstEnd, tone: toneCtl), tone: toneCtl, stage: stage),
            blocks: blocks)

        let eot = Int(firstEnd)  // EOT at frame firstEnd, seg1 tick 0 renders at +1
        // Wet is present before the switch (so the test means something).
        let ctlAfter = peak(control.l[(eot + 3_000)..<(eot + 6_000)])
        #expect(ctlAfter > 1e-3, "control tail must still ring (\(ctlAfter))")

        // A silent first segment gives the same second segment, including its new wet sound.
        #expect(withStage.l[eot...] == plain.l[eot...])
        #expect(peak(withStage.l[(eot + settleFrames)...]) > 0.01)
        // …and the stage did sit on the old segment (tail existed pre-switch).
        #expect(
            maxAbsDiff(
                Array(withStage.l[(eot - 2_000)..<(eot - 100)]),
                Array(plain.l[(eot - 2_000)..<(eot - 100)])) > 1e-3)
    }

    @Test("pacing mute point (fold freeze + resume): old tail cut at freeze, resumed audio clean")
    func foldPacingMuteCut() throws {
        final class PacingToneBackend: AudioSynthBackend, PacingBackend, @unchecked Sendable {
            let inner = TestToneBackend()
            var id: String { inner.id }
            var displayName: String { inner.displayName }
            var supportedPortCount: Int { inner.supportedPortCount }
            var capabilities: BackendCapabilities { inner.capabilities }
            var sampleRate: Double { inner.sampleRate }
            func configure(sampleRate: Double) throws {
                try inner.configure(sampleRate: sampleRate)
            }
            func reset(port: UInt8, standard: MIDIStandard) {
                inner.reset(port: port, standard: standard)
            }
            func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) { inner.send(events) }
            func setMasterVolume(port: UInt8, _ linearGain: Float) {
                inner.setMasterVolume(port: port, linearGain)
            }
            func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
                inner.setMasterTuning(
                    port: port, coarseSemitones: coarseSemitones, fineCents: fineCents)
            }
            func setEffectParameters(port: UInt8, _ params: EffectParameters) {
                inner.setEffectParameters(port: port, params)
            }
            func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
                inner.setOctaveTuning(port: port, channel: channel, tuning)
            }
            func allNotesOff(port: UInt8?) { inner.allNotesOff(port: port) }
            func allSoundOff(port: UInt8?) { inner.allSoundOff(port: port) }
            func render(
                left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
                frameCount: Int
            ) {
                inner.render(left: left, right: right, frameCount: frameCount)
            }
            var pacingFramesRemaining: Int64 { 0 }
            var pacingPendingCount: Int { 0 }
            var isDiffActive: Bool { false }
            func beginDiff(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) {}
            func beginFold(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) -> Bool {
                true
            }
        }

        let loopEndTick: UInt32 = 20_000 + 137  // mid-block fold point
        func makePacingLoopCore(stage: MixerSettings?) throws -> EngineRenderCore {
            let tone = PacingToneBackend()
            let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: 40_000)
            let routing = makeRouting()
            let score = ScoreTimelineBuilder.build(
                events: [], tempoMap: tempoMap, routing: routing, standards: [.gm1],
                arena: PayloadArena(), endTick: 40_000)
            let seg = PreparedSegment(
                index: 0, events: [], endTick: 40_000, tempoMap: tempoMap,
                loop: LoopRange(startTick: 0, endTick: loopEndTick, enabled: true),
                loopDiagnostics: [], score: score,
                durationSeconds: tempoMap.durationSeconds, startSeconds: 0)
            let song = PreparedSong(
                segments: [seg], mode: .concatenate, totalSeconds: tempoMap.durationSeconds)
            let raws = [
                voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 100),
                voice(.noteOff, tick: 19_000, channel: 0, data1: 60),
            ]
            let tracker = try scanTracker(raws, routing: routing)
            let empty = LoopApply(events: [], calls: [])
            let payload = SequencerSong(
                prepared: song,
                streams: [raws.map { ScheduledEvent(tick: $0.tick, input: .voice($0)) }],
                loopApplies: [[empty]], loopNeedsPacing: [true], lyrics: [[]])
            let core = EngineRenderCore()
            core.loadSongStopped(
                payload, backends: [tone], engines: [makeEngine()], tracker: tracker,
                router: routing)
            if let stage { core.setMixerStopped(stage) }
            _ = core.commands.post(.loopMode(.infinite), generation: 0, timeout: 5)
            _ = core.commands.post(.play, generation: 0, timeout: 5)
            return core
        }

        let stage = lateWetStage()
        let stagedCore = try makePacingLoopCore(stage: stage)
        let plainCore = try makePacingLoopCore(stage: nil)
        let blocksPre = uniform(512, count: 44)  // crosses loopEndTick (20137) into pacing freeze
        let preStaged = render(stagedCore, blocks: blocksPre)
        let prePlain = render(plainCore, blocks: blocksPre)
        #expect(stagedCore.currentTransportUpdate().awaitingPacing)
        // Old wet existed before the pacing freeze.
        #expect(
            maxAbsDiff(
                Array(preStaged.l[(Int(loopEndTick) - 2_000)..<(Int(loopEndTick) - 100)]),
                Array(prePlain.l[(Int(loopEndTick) - 2_000)..<(Int(loopEndTick) - 100)])) > 1e-3)
        // While frozen on pacing, output is muted (after limiter lookahead settles).
        #expect(peak(preStaged.l[(Int(loopEndTick) + settleFrames)...]) < 1e-6)

        // The committed prefix survives. The freeze resets the delay and remains silent.
        _ = stagedCore.commands.post(.resumeFromPacing, generation: 0, timeout: 5)
        let postStaged = render(stagedCore, blocks: uniform(512, count: 6))
        #expect(postStaged.l.prefix(stagedCore.limiterLatencyFrames).allSatisfy { $0 == 0 })
        #expect(peak(postStaged.l[settleFrames...]) > 0.01)
    }

    @Test("Stop / Seek / song change: no old tail, new content clean")
    func commandBoundaryIsolation() throws {
        let stage = lateWetStage()
        enum Kind { case unload, seek, commit, none }

        func scenario(_ kind: Kind, staged: Bool) throws -> [Float] {
            let tone = TestToneBackend()
            let core = loadedCore(
                try notePayload(offTick: 80_000, tone: tone), tone: tone,
                stage: stage)
            if !staged { tone.amplitude = 0 }
            _ = render(core, blocks: uniform(512, count: 24))  // 0.25 s of sound
            tone.amplitude = 0.5
            switch kind {
            case .unload:
                tone.sounding = false
                _ = core.commands.post(.unload, generation: 0, timeout: 5)
            case .seek:
                tone.sounding = false
                let pkg = SeekPackage(
                    engines: [makeEngine()], applies: [(events: [], calls: [])],
                    segment: 0, eventIndex: 2, songSeconds: 1.2, tick: 57_600)
                _ = core.commands.post(
                    .seek(package: pkg, expectPacing: false), generation: 0, timeout: 5)
            case .commit:
                tone.sounding = false
                var (p2, _) = try commitPayload(noteKey: 64)
                p2.midiBackends = [tone]
                _ = core.commands.post(.commitSong(p2), generation: 0, timeout: 5)
            case .none:
                tone.sounding = false
            }
            return render(core, blocks: uniform(512, count: 10)).l
        }

        let ctrl = try scenario(.none, staged: true)
        #expect(
            peak(ctrl[settleFrames...]) > 1e-3,
            "control tail rings (\(peak(ctrl[settleFrames...])))")

        for kind in [Kind.unload, .seek] {
            let out = try scenario(kind, staged: true)
            // After the 5 ms fade (240 frames) the old tail must be gone.
            let p = peak(out[settleFrames...])
            print(
                "[P2-06b] \(kind) residual peak after 5 ms: \(p) (\(20 * log10(max(p, 1e-12))) dBFS)"
            )
            #expect(p < 3e-5)
            #expect(out.allSatisfy { $0.isFinite })
        }

        // Same new content, with either wet or silent history before the commit.
        let stagedCommit = try scenario(.commit, staged: true)
        let plainCommit = try scenario(.commit, staged: false)
        #expect(stagedCommit.allSatisfy { $0.isFinite })
        let latency = EngineRenderCore().limiterLatencyFrames
        let diff = maxAbsDiff(
            Array(stagedCommit[latency..<1_500]), Array(plainCommit[latency..<1_500]))
        #expect(peak(try scenario(.seek, staged: true)[latency...]) < 3e-5)
        #expect(diff <= 1e-6)
    }

    @Test(
        "continuous reverb / EQ / width / crossfeed changes stay finite and click-free"
    )
    func continuousChanges() throws {
        let tone = TestToneBackend()
        let core = loadedCore(try notePayload(offTick: 90_000, tone: tone), tone: tone)
        var prev: Float = 0
        var worstStep: Float = 0
        var n = 0
        for i in 0..<120 {
            var s = MixerSettings()
            s.reverbMix = Float(i % 11) / 10
            s.width = Float(i % 7) / 4
            s.crossfeed = i % 2 == 0
            s.eqDB = (0..<10).map { Float(((i + $0) % 9) - 4) * 2.5 }
            _ = core.commands.post(.setMixer(MixerSnapshot(s)), generation: 0, timeout: 5)
            let out = renderBlock(core, frames: 977).l
            while core.commands.receiveCompletion(timeout: 0) != nil {}
            #expect(out.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
            for v in out {
                worstStep = max(worstStep, abs(v - prev))
                prev = v
            }
            n += out.count
        }
        print("[P2-06b] 120 setting changes, \(n) frames: worst sample step \(worstStep)")
        // The 440 Hz / 0.5 tone alone steps ≤ 0.03; allow a wide margin for
        // EQ gain and wet but reject clicks (a click would be ≥ 0.5).
        #expect(worstStep < 0.5)
    }

    @Test("Pause freezes a draining mixer; a new song cancels it and accepts the latest settings")
    func interruptDrain() throws {
        let tone = TestToneBackend()
        let core = loadedCore(
            try notePayload(offTick: 100_000, tone: tone), tone: tone, stage: lateWetStage())
        // Beyond EOT and the source's 150 ms silence window, but still in the room tail.
        _ = render(core, blocks: uniform(512, count: 214))
        let renders = tone.renderCount
        let tail = renderBlock(core).l
        #expect(tone.renderCount == renders)
        #expect(tail.contains { abs($0) > 0.00001 })
        #expect(!core.currentTransportUpdate().reachedEnd)
        #expect(run(core, .pause) == .done)
        #expect(renderBlock(core).l.allSatisfy { $0 == 0 })
        #expect(run(core, .setMixer(MixerSnapshot(MixerSettings()))) == .done)
        // Disabling reverb now fades the live tail. Commit while it is still audible,
        // before the 10 ms ramp and limiter look-ahead complete.
        #expect(run(core, .play, frames: 256) == .done)
        #expect(renderBlock(core, frames: 256).l.contains { abs($0) > 0.00001 })
        #expect(!core.currentTransportUpdate().reachedEnd)
        let freshTone = TestToneBackend()
        let (fresh, _) = try notePayload(offTick: 24_000, tone: freshTone)
        _ = core.commands.post(.commitSong(fresh), generation: 0, timeout: 5)
        let next = render(core, blocks: uniform(512, count: 12))
        let refTone = TestToneBackend()
        let reference = loadedCore(try notePayload(offTick: 24_000, tone: refTone), tone: refTone)
        let clean = render(reference, blocks: uniform(512, count: 12))
        #expect(!core.mixerFailed && !core.currentTransportUpdate().reachedEnd)
        #expect(next.l == clean.l && next.r == clean.r)
    }

    @Test("disabling reverb during drain ends the tail after the ramp and look-ahead")
    func disableReverbDuringDrain() throws {
        let tone = TestToneBackend()
        let core = loadedCore(
            try notePayload(offTick: 100_000, tone: tone), tone: tone, stage: lateWetStage())
        _ = render(core, blocks: uniform(512, count: 214))
        let renders = tone.renderCount
        #expect(run(core, .setMixer(MixerSnapshot(MixerSettings()))) == .done)
        #expect(!core.currentTransportUpdate().reachedEnd)
        let last = renderBlock(core)
        #expect(core.currentTransportUpdate().reachedEnd && !core.mixerFailed)
        #expect(tone.renderCount == renders)
        #expect(last.l.contains { abs($0) > 0.00001 })
        #expect(last.l[core.renderedFrames...].allSatisfy { $0 == 0 })
        #expect(renderBlock(core).l.allSatisfy { $0 == 0 })
    }

    @Test("master gain set mid-drain reaches the tail after the gain ramp and look-ahead")
    func drainMasterGainScalesTail() throws {
        let stage = lateWetStage()
        func makeCore() throws -> EngineRenderCore {
            let tone = TestToneBackend()
            return loadedCore(
                try notePayload(offTick: 100_000, tone: tone), tone: tone, stage: stage)
        }
        // Same fixture as interruptDrain: 213 blocks play out, block 214 taps the tail.
        let changed = try makeCore()
        let reference = try makeCore()
        _ = render(changed, blocks: uniform(512, count: 213))
        _ = render(reference, blocks: uniform(512, count: 213))
        let preA = render(changed, blocks: [512])
        let preB = render(reference, blocks: [512])
        #expect(
            maxAbsDiff(preA.l, preB.l) <= 1e-7,
            "identical cores must tap the same tail before the change")
        #expect(!changed.currentTransportUpdate().reachedEnd)
        // Only the gain request differs. 0.5 is non-zero, so it cannot ride the
        // gain == 0 mute path: the drained tail itself must follow the target.
        #expect(run(changed, .setMasterGain(0.5)) == .done)
        _ = renderBlock(reference)  // same one block, gain left alone
        // Cross the 10 ms gain ramp (480 frames) plus the 5 ms look-ahead (240 frames).
        _ = render(changed, blocks: uniform(512, count: 3))
        _ = render(reference, blocks: uniform(512, count: 3))
        let half = render(changed, blocks: uniform(512, count: 3))
        let full = render(reference, blocks: uniform(512, count: 3))
        let fullPeak = peak(full.l[...])
        #expect(fullPeak > 1e-5, "the untouched core must still ring (\(fullPeak))")
        let ratio = peak(half.l[...]) / fullPeak
        print("[P2-06b] master gain 0.5 mid-drain: tail ratio \(ratio) of the untouched core")
        #expect(abs(ratio - 0.5) < 0.05, "0.5 must scale the drained tail (\(ratio))")
        #expect(!changed.mixerFailed && !reference.mixerFailed)
        #expect(half.l.allSatisfy { $0.isFinite })
    }

    @Test("natural end: source release and effect tail share the 4 s budget plus delay")
    func naturalEndTailCap() throws {
        let tone = TestToneBackend()
        var stage = MixerSettings()
        stage.reverbMix = 0.8
        let core = loadedCore(
            try notePayload(offTick: 100_000, tone: tone), tone: tone, stage: stage)
        var all: [Float] = []
        var endAt = -1
        for i in 0..<(48_000 * 9 / 512) {
            all += renderBlock(core, frames: 512).l
            if endAt < 0, core.currentTransportUpdate().reachedEnd {
                endAt = all.count - 512 + core.renderedFrames
            }
            _ = i
        }
        let eot = 100_000
        #expect(endAt > 0, "song must report reachedEnd")
        let tailSeconds = Double(endAt - eot) / sr
        print("[P2-06b] natural end: reachedEnd \(tailSeconds) s after EOT")
        #expect(tailSeconds > 0.15)
        #expect(endAt <= eot + 4 * 48_000 + core.limiterLatencyFrames + 1)
        #expect(all.allSatisfy { $0.isFinite })
        // Tail was audible and the suffix after the last valid frame is zero.
        #expect(peak(all[(eot + 24_000)..<(eot + 48_000)]) > 1e-3)
        #expect(peak(all[endAt...]) == 0)
        let endPeak = peak(all[(endAt - 960)..<endAt])
        print("[P2-06b] natural end: last 20 ms peak \(endPeak)")
        #expect(endPeak < 1e-3)
    }
}

// MARK: - Chain-level measurements

@Suite("P2-06b MasterFXChain", .serialized)
struct MasterFXChainMeasurements {
    private func run(
        _ chain: MasterFXChain, _ l: inout [Float], _ r: inout [Float], tail: Int64 = -1
    ) {
        let n = l.count
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                chain.process(
                    left: lp.baseAddress!, right: rp.baseAddress!, frames: n,
                    tailElapsedFrames: tail)
            }
        }
    }

    @Test("T10 (chain): 60 s silence after a burst — block time stays flat")
    func denormal60s() {
        let chain = MasterFXChain(sampleRate: sr, maxBlockFrames: 4096)
        var s = strongStage()
        s.eq.gainsDB = [3, 2, 1, 0, -1, 0, 1, 2, 3, 2]
        s.stereoWidth = 1.3
        chain.apply(s.resolved(sampleRate: sr))
        chain.snapEngage()
        let block = 256
        var l = [Float](repeating: 0, count: block)
        var r = l
        l[0] = 1
        r[0] = 1
        let blocks = Int(sr * 60) / block
        let first = Int(sr) / block
        var early: UInt64 = 0
        var total: UInt64 = 0
        var late: UInt64 = 0
        for i in 0..<blocks {
            let t0 = DispatchTime.now().uptimeNanoseconds
            run(chain, &l, &r)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            l = [Float](repeating: 0, count: block)
            r = l
            if i < first { early += dt }
            if i >= blocks - first { late += dt }
            total += dt
        }
        let a = Double(early) / Double(first)
        let z = Double(late) / Double(first)
        print(
            "[P2-06b] chain denormal 60 s: first s \(a / 1000) µs/block, last s \(z / 1000) µs/block, overall \(Double(total) / Double(blocks) / 1000) µs/block"
        )
        #expect(z <= a * 1.5)
    }

    @Test(
        "T6 (chain): hardClear leaves nothing but a ≤5 ms fade; a fresh instance and a cleared one agree"
    )
    func cleanTail() {
        let s = strongStage()
        let rt = s.resolved(sampleRate: sr)
        func make() -> MasterFXChain {
            let c = MasterFXChain(sampleRate: sr, maxBlockFrames: 4096)
            c.apply(rt)
            c.snapEngage()
            return c
        }
        let used = make()
        var rng: UInt32 = 12345
        func noise() -> Float {
            rng = rng &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: rng)) / Float(Int32.max) * 0.3
        }
        for _ in 0..<200 {
            var l = (0..<256).map { _ in noise() }
            var r = (0..<256).map { _ in noise() }
            run(used, &l, &r)
        }
        used.hardClear(fadeOldTail: true)
        var l = [Float](repeating: 0, count: 1024)
        var r = l
        run(used, &l, &r)
        let residual = peak(l[300...])
        print("[P2-06b] hardClear fade: peak after 6 ms \(residual)")
        #expect(residual < 1e-5)

        // New content after the clear == fresh instance (dry path only).
        let fresh = make()
        var x = (0..<64).map { i in 0.4 * sin(Float(i) * 0.3) }
        var y = x
        var xf = x
        var yf = y
        run(used, &x, &y)
        run(fresh, &xf, &yf)
        #expect(maxAbsDiff(x, xf) <= 1e-6)
    }

    @Test("CPU at 48 kHz / 256 frames, release numbers: steady and dual-Bank crossfade")
    func cpuLoad() {
        let block = 256
        var rng: UInt32 = 99
        func noise() -> Float {
            rng = rng &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: rng)) / Float(Int32.max) * 0.3
        }
        let baseL = (0..<block).map { _ in noise() }
        let baseR = (0..<block).map { _ in noise() }
        var steady = SoundStageSettings(
            enabled: true, space: .preset(.concertHall), spaceAmount: 0.8)
        steady.eq.gainsDB = [4, 3, 2, 0, -1, 0, 2, 3, 4, 3]
        steady.stereoWidth = 1.2
        let cathedral = SoundStageSettings(
            enabled: true, space: .preset(.cathedral), spaceAmount: 0.8)
        func measure(dual: Bool) -> Double {
            let chain = MasterFXChain(sampleRate: sr, maxBlockFrames: 4096)
            chain.apply(steady.resolved(sampleRate: sr))
            chain.snapEngage()
            var l = baseL
            var r = baseR
            for _ in 0..<200 {
                l = baseL
                r = baseR
                run(chain, &l, &r)
            }
            let iters = 1_500
            var best = Double.infinity
            for round in 0..<3 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                for i in 0..<iters {
                    if dual, i % 20 == 0 {
                        // Re-trigger a crossfade (always two Banks alive).
                        var t = (i / 20 + round) % 2 == 0 ? cathedral : steady
                        t.spaceAmount = 0.8
                        chain.apply(t.resolved(sampleRate: sr))
                    }
                    l = baseL
                    r = baseR
                    run(chain, &l, &r)
                }
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
            }
            return best / (Double(iters * block) / sr) * 100
        }
        let one = measure(dual: false)
        let two = measure(dual: true)
        print("[P2-06b] chain CPU steady (1 Bank + 10-band EQ + width): \(one) % of one core")
        print("[P2-06b] chain CPU with crossfade retriggers (2 Banks): \(two) % of one core")
        #expect(one.isFinite && two.isFinite)
    }
}

// MARK: - In-song reverb return scale (cooperation with the sound stage)

@Suite("P2-06b SongReverbScale", .serialized)
struct SongReverbScaleTests {
    private func mixBlocks(scale: Float?, blocks: Int = 60) -> (l: [Float], r: [Float]) {
        let unit = PortEffectsUnit()
        unit.configure(sampleRate: 48_000, maxBlockFrames: 512)
        let hall = EffectParameters(
            reverbType: .hall, reverbLevel: 1.0, reverbTime: 0.7,
            chorusLevel: 0.5, chorusRateHz: 0.9, chorusDepthMs: 1.8,
            delayLevel: 0.4, delayTimeMs: 280, delayFeedback: 0.35)
        unit.snapParameters(hall)
        for c in 0..<16 {
            unit.setChannelSend(channel: UInt8(c), reverb: 0.8, chorus: 0.4, delay: 0.5)
        }
        if let scale { unit.setReverbReturnScale(scale) }
        var dry = [Float](repeating: 0, count: 512)
        var outL: [Float] = []
        var outR: [Float] = []
        var phase = 0
        for _ in 0..<blocks {
            for i in 0..<512 {
                dry[i] = 0.2 * sin(Float(phase + i) * 2 * Float.pi * 330 / 48_000)
            }
            phase += 512
            var l = [Float](repeating: 0, count: 512)
            var r = l
            dry.withUnsafeBufferPointer { dp in
                for c in 0..<16 {
                    unit.addChannelDry(
                        channel: UInt8(c), left: dp.baseAddress!, right: dp.baseAddress!, count: 512
                    )
                }
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        unit.mix(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, count: 512)
                    }
                }
            }
            outL += l
            outR += r
        }
        return (outL, outR)
    }

    @Test("scale 1.0 is bit-exact; 0 removes the reverb return only (chorus / delay untouched)")
    func scaleBehaviour() {
        let ref = mixBlocks(scale: nil)
        let one = mixBlocks(scale: 1.0)
        #expect(ref.l == one.l && ref.r == one.r)

        let half = mixBlocks(scale: 0.5)
        let zero = mixBlocks(scale: 0.0)
        #expect(half.l != ref.l && zero.l != ref.l)
        // Reverb return is linear: out(s) = base + s · reverb ⇒ out(0.5) is the
        // midpoint of out(1) and out(0) (the 20 ms ramp is long finished).
        var worst: Float = 0
        for i in 20_000..<ref.l.count {
            worst = max(worst, abs(half.l[i] - 0.5 * (zero.l[i] + ref.l[i])))
        }
        print(
            "[P2-06b] reverb return scale linearity: max |out(0.5) − mid(out(0), out(1))| = \(worst)"
        )
        #expect(worst <= 1e-5)
        #expect(maxAbsDiff(zero.l, ref.l) > 1e-3)  // reverb return was audible
        // Out-of-range / non-finite requests are clamped, never propagated.
        let wild = mixBlocks(scale: .nan)
        #expect(wild.l == ref.l)
        #expect(mixBlocks(scale: 99).l.allSatisfy { $0.isFinite })
    }

    @Test("resolved settings: manual overrides auto; auto only while enabled; off = untouched")
    func resolution() {
        var s = SoundStageSettings(enabled: true, space: .preset(.cathedral), spaceAmount: 1)
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 1)
        s.autoAttenuateSongReverb = true
        let auto = s.resolved(sampleRate: 48_000).songReverbScale
        #expect(auto >= 0.4 && auto < 1)
        s.songReverbScale = 1.2
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 1.2)
        s.enabled = false
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 1)
        s.enabled = true
        s.songReverbScale = .nan
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 1)
    }

    @Test("backends without support say so (UI shows the notice) and ignore the call")
    func unsupportedBackends() {
        let tone = TestToneBackend()
        #expect(!tone.supportsSongReverbScale)
        tone.setSongReverbScale(0.3)  // default no-op
        #expect(FluidSynthBackend().supportsSongReverbScale)
    }
}
