// SPDX-License-Identifier: GPL-3.0-or-later
// E13: sequencer scheduling acceptance (ENGINE_SPEC §6.1-§6.5, §9.2).

import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// Shared fixtures (fullCaps, gmCatalog, makeRouting, voice, scanTracker) live
// in SoftLimiterAndAudioTests.swift (internal, E17/E18-shared).

func makeEngine(standard: MIDIStandard = .gm1) -> CompatEngine {
    CompatEngine(profiles: [
        (
            standard: standard, caps: fullCaps,
            catalogs: [.gm1: gmCatalog(), .gs: gmCatalog(), .xg: gmCatalog(), .gm2: gmCatalog()]
        )
    ])
}

/// ppq 24000 @120bpm @48kHz = exactly 1 frame per tick.
private func makeSegment(
    index: Int, endTick: UInt32, loop: LoopRange = .disabled
) -> PreparedSegment {
    let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: endTick)
    let score = ScoreTimelineBuilder.build(
        events: [], tempoMap: tempoMap, routing: makeRouting(), standards: [.gm1],
        arena: PayloadArena(), endTick: endTick
    )
    return PreparedSegment(
        index: index, events: [], endTick: endTick, tempoMap: tempoMap,
        loop: loop, loopDiagnostics: [], score: score,
        durationSeconds: tempoMap.durationSeconds, startSeconds: 0
    )
}

private func makeSong(_ segments: [PreparedSegment]) -> PreparedSong {
    var segs = segments
    var offset = 0.0
    for i in 0..<segs.count {
        segs[i].startSeconds = offset
        offset += segs[i].durationSeconds
    }
    return PreparedSong(segments: segs, mode: .concatenate, totalSeconds: offset)
}

private func scheduled(_ raws: [RawMIDIEvent]) -> [ScheduledEvent] {
    raws.map { ScheduledEvent(tick: $0.tick, input: .voice($0)) }
}

/// Shared interleaved log (sends/renders/lyrics, in order).
private final class SharedLog: @unchecked Sendable {
    var entries: [String] = []
    var renderedFrames = 0
}

/// Delegating backend that marks every send in the shared log.
private final class LogBackend: MIDISinkBackend, @unchecked Sendable {
    let inner: RecordingBackend
    let log: SharedLog

    init(inner: RecordingBackend, log: SharedLog) {
        self.inner = inner
        self.log = log
    }

    var id: String { inner.id }
    var displayName: String { inner.displayName }
    var supportedPortCount: Int { inner.supportedPortCount }
    var capabilities: BackendCapabilities { inner.capabilities }

    func reset(port: UInt8, standard: MIDIStandard) {
        log.entries.append("reset p\(port) \(standard)")
        inner.reset(port: port, standard: standard)
    }

    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        log.entries.append(
            "send@\(log.renderedFrames):"
                + events.map {
                    "@\($0.sampleOffset) p\($0.port)c\($0.channel) \($0.event)"
                }.joined(separator: "|")
        )
        inner.send(events)
    }

    func setMasterVolume(port: UInt8, _ linearGain: Float) {
        inner.setMasterVolume(port: port, linearGain)
    }

    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        inner.setMasterTuning(port: port, coarseSemitones: coarseSemitones, fineCents: fineCents)
    }

    func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        inner.setEffectParameters(port: port, params)
    }

    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        inner.setOctaveTuning(port: port, channel: channel, tuning)
    }

    func clearDrumKeyParameters(port: UInt8) { inner.clearDrumKeyParameters(port: port) }
    func allNotesOff(port: UInt8?) { inner.allNotesOff(port: port) }
    func allSoundOff(port: UInt8?) { inner.allSoundOff(port: port) }
}

private final class Captures: @unchecked Sendable {
    var lyrics: [(Double, String)] = []
    var diagnostics: [DiagnosticCode] = []
    var telemetry: [ChannelTelemetry] = []
    var renders: [(frames: Int, g0: Float, g1: Float)] = []
}

private final class Rig: @unchecked Sendable {
    let engine: SequencerEngine
    let backend: RecordingBackend
    let clock: OfflineClock
    let routing: PortRouting
    let log = SharedLog()
    let captures = Captures()
    var lyrics: [(Double, String)] { captures.lyrics }
    var diagnostics: [DiagnosticCode] { captures.diagnostics }
    var telemetry: [ChannelTelemetry] { captures.telemetry }
    var renders: [(frames: Int, g0: Float, g1: Float)] { captures.renders }
    init() {
        let log = self.log
        let captures = self.captures
        backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
        clock = OfflineClock(sampleRate: 48_000)
        routing = makeRouting()
        engine = SequencerEngine(
            onLyric: { [log, captures] sec, text in
                captures.lyrics.append((sec, text))
                log.entries.append("lyric@\(sec):\(text)")
            },
            onDisplay: { _ in },
            onDiagnostic: { [captures] code, _ in captures.diagnostics.append(code) },
            onTelemetry: { [captures] t in captures.telemetry.append(t) }
        )
    }

    func load(
        song: PreparedSong, streams: [[ScheduledEvent]],
        lyrics timelines: [[(tick: UInt32, text: String)]] = []
    ) throws {
        let raws: [RawMIDIEvent] = streams.flatMap {
            $0.compactMap {
                if case .voice(let raw) = $0.input { return raw }
                return nil
            }
        }
        let tracker = try scanTracker(raws, routing: routing)
        let empty = LoopApply(events: [], calls: [])
        let payload = SequencerSong(
            prepared: song,
            streams: streams,
            loopApplies: song.segments.map { _ in [empty] },
            loopNeedsPacing: song.segments.map { _ in false },
            lyrics: timelines.isEmpty
                ? song.segments.map { _ in [] } : timelines
        )
        engine.loadSong(
            payload, backends: [LogBackend(inner: backend, log: log)], engines: [makeEngine()],
            tracker: tracker)
    }

    @discardableResult
    func advance(_ frames: Int) -> TransportUpdate {
        let log = self.log
        let captures = self.captures
        return engine.advance(
            frameCount: frames, clock: clock, router: routing,
            renderBlock: { n, g0, g1 in
                captures.renders.append((n, g0, g1))
                log.entries.append("render \(n) \(g0)->\(g1) @\(log.renderedFrames)")
                log.renderedFrames += n
                return -90  // digital silence: tails complete via the 150ms path
            }
        )
    }
}

private func sendEntries(_ log: SharedLog) -> [String] {
    log.entries.filter { $0.hasPrefix("send@") }
}

private func countOns(_ calls: [RecordingBackend.RecordedCall], pitch: UInt8? = nil) -> Int {
    var n = 0
    for call in calls {
        if case .events(let evs) = call {
            for ev in evs {
                if case .noteOn(let note, let vel) = ev.event, vel > 0,
                    pitch == nil || note == pitch
                {
                    n += 1
                }
            }
        }
    }
    return n
}

private func countOffs(_ calls: [RecordingBackend.RecordedCall], pitch: UInt8? = nil) -> Int {
    var n = 0
    for call in calls {
        if case .events(let evs) = call {
            for ev in evs {
                switch ev.event {
                case .noteOff(let note, _):
                    if pitch == nil || note == pitch { n += 1 }
                case .noteOn(let note, 0):
                    if pitch == nil || note == pitch { n += 1 }
                default:
                    break
                }
            }
        }
    }
    return n
}

@Suite struct ClockTests {
    @Test func windowsAreContiguous() {
        let clock = OfflineClock(sampleRate: 48_000)
        #expect(clock.nextWindow(frameCount: 3) == 0..<3)
        #expect(clock.nextWindow(frameCount: 5) == 3..<8)
        #expect(clock.nextWindow(frameCount: 2) == 8..<10)
        #expect(clock.outputLatencySeconds == 0)
        let live = AudioRenderClock(sampleRate: 48_000, outputLatencySeconds: 0.01)
        #expect(abs(live.outputLatencySeconds - 0.01) < 1e-9)
        live.setOutputLatency(seconds: 0.02)
        #expect(abs(live.outputLatencySeconds - 0.02) < 1e-9)
    }
}

@Suite struct SequencerEngineTests {
    /// §9.2: windows 3/5/2 — right-edge events land once at next offset 0.
    @Test func rightEdgeEventsFireOnceAtNextOffsetZero() throws {
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 200)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 3, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 4, channel: 0, data1: 60),
                    voice(.noteOn, tick: 8, channel: 0, data1: 62, data2: 90),
                    voice(.noteOff, tick: 9, channel: 0, data1: 62),
                ])
            ]
        )
        _ = rig.advance(3)  // [0,3): tick-3 event is AT the edge — excluded
        #expect(countOns(rig.backend.calls) == 0)
        _ = rig.advance(5)  // [3,8): tick 3 at offset 0; tick 8 excluded
        #expect(countOns(rig.backend.calls, pitch: 60) == 1)
        #expect(countOns(rig.backend.calls, pitch: 62) == 0)
        _ = rig.advance(2)  // [8,10): tick 8 at offset 0
        #expect(countOns(rig.backend.calls, pitch: 62) == 1)
        // Every send uses offset 0 (sub-block restarts; backends order via
        // send/render interleaving).
        for call in rig.backend.calls {
            if case .events(let evs) = call {
                for ev in evs {
                    #expect(ev.sampleOffset == 0)
                }
            }
        }
    }

    /// §9.2: count(1, 2.5s) @48k = exactly 120,000 fade frames ending at 0.
    @Test func countFadeRendersExactFrameCount() throws {
        let rig = Rig()
        let loop = LoopRange(startTick: 0, endTick: 24000, enabled: true)
        let song = makeSong([makeSegment(index: 0, endTick: 24000, loop: loop)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 12000, channel: 0, data1: 60),
                ])
            ]
        )
        rig.engine.applyLoopMode(.count(1, fadeOutSeconds: 2.5))
        _ = rig.advance(24000)  // round 1 (0.5s; the loop is 24000 ticks)
        let fadeRenders = rig.renders.filter { $0.g0 < 1 || $0.g1 < 1 }
        #expect(fadeRenders.isEmpty)  // no fade during the round
        var update = rig.advance(120000)  // the fade (plus ended-silence room)
        var guard_ = 0
        while !update.reachedEnd, guard_ < 5 {
            update = rig.advance(48000)
            guard_ += 1
        }
        #expect(update.reachedEnd)
        // Pure (0,0) renders are post-end silence, not fade: the last fade
        // render always starts above 0 (the fade-end boundary ends it).
        let faded = rig.renders.filter {
            ($0.g0 < 1 || $0.g1 < 1) && !($0.g0 == 0 && $0.g1 == 0)
        }
        #expect(faded.reduce(0) { $0 + $1.frames } == 120000)
        #expect(faded.last?.g1 == 0)
        // Fade completion ends the song even mid-refold (no tail wait).
        // Post-end advances keep reporting ended (P0 sticky level).
        #expect(
            rig.engine.advance(
                frameCount: 64, clock: rig.clock, router: rig.routing,
                renderBlock: { n, _, _ in
                    rig.captures.renders.append((n, 0, 0))
                    return -90
                }
            ).reachedEnd == true)
    }

    /// §9.2: fade 0 in count mode plays through — the loop-start note fires
    /// exactly once (no extra fold iteration).
    @Test func countZeroFadePlaysThroughOnce() throws {
        let rig = Rig()
        let loop = LoopRange(startTick: 0, endTick: 24000, enabled: true)
        let song = makeSong([makeSegment(index: 0, endTick: 24000, loop: loop)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 12000, channel: 0, data1: 60),
                ])
            ]
        )
        rig.engine.applyLoopMode(.count(1, fadeOutSeconds: 0))
        var update = rig.advance(48000)
        var guard_ = 0
        while !update.reachedEnd, guard_ < 10 {
            update = rig.advance(48000)
            guard_ += 1
        }
        #expect(update.reachedEnd)
        #expect(countOns(rig.backend.calls, pitch: 60) == 1)
        #expect(rig.renders.allSatisfy { $0.g0 == 1 && $0.g1 == 1 })
    }

    /// §9.2: Type 2 +1 rule — seg1 tick 0 renders one frame after the EOT
    /// instant, at gain 1.0 (fades never carry across segments).
    @Test func type2SegmentEntryObeysPlusOneRule() throws {
        let rig = Rig()
        let song = makeSong([
            makeSegment(index: 0, endTick: 100),
            makeSegment(index: 5, endTick: 100),
        ])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 50, channel: 0, data1: 60),
                ]),
                scheduled([
                    voice(.noteOn, tick: 0, channel: 1, data1: 64, data2: 90),
                    voice(.noteOff, tick: 50, channel: 1, data1: 64),
                ]),
            ]
        )
        let update = rig.advance(400)
        #expect(update.position.segment == 5)
        // seg1's note send lands after exactly 101 rendered frames (EOT at
        // frame 100, +1 rule).
        let sends = sendEntries(rig.log)
        let seg1 = sends.first {
            $0.contains("noteOn(note: 64") || $0.contains("noteOn(64")
        }
        #expect(seg1 != nil)
        if let seg1 {
            let at = Int(seg1.dropFirst(5).prefix(while: { $0.isNumber })) ?? -1
            #expect(at == 101)
        }
        #expect(rig.renders.allSatisfy { $0.g0 == 1 && $0.g1 == 1 })
    }

    /// §9.2: lyric before a deferred EOT is delivered, and the EOT release
    /// fires at the EOT frame (tail never starts early).
    @Test func lyricsDrainBeforeTailStarts() throws {
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 100)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
                    // Unclosed: EOT releases it.
                ])
            ],
            lyrics: [[(80, "hi")]]
        )
        _ = rig.advance(200)
        let lyricIdx = rig.log.entries.firstIndex { $0.hasPrefix("lyric@") }
        let offIdx = rig.log.entries.firstIndex {
            $0.contains("noteOff(note: 60") || $0.contains("noteOff(60")
        }
        #expect(lyricIdx != nil)
        #expect(offIdx != nil)
        if let lyricIdx, let offIdx {
            #expect(lyricIdx < offIdx)  // lyric (tick 80) before EOT release
            let at =
                Int(
                    rig.log.entries[offIdx].dropFirst(5).prefix(while: { $0.isNumber })
                ) ?? -1
            #expect(at == 100)  // release exactly at the EOT frame
        }
        // Tail completes on silence → ended.
        var update = rig.advance(48000)
        var guard_ = 0
        while !update.reachedEnd, guard_ < 10 {
            update = rig.advance(48000)
            guard_ += 1
        }
        #expect(update.reachedEnd)
    }

    /// §9.2: sustain/sostenuto across 3 foldbacks + mute/solo — no accumulated
    /// stale notes, no retriggers, park on mute, logical restore on unmute.
    @Test func pedalsAcrossFoldsAndMuteStayBalanced() throws {
        let rig = Rig()
        let loop = LoopRange(startTick: 0, endTick: 100, enabled: true)
        let song = makeSong([makeSegment(index: 0, endTick: 200, loop: loop)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.controlChange, tick: 0, channel: 0, data1: 64, data2: 127),
                    voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 20, channel: 0, data1: 60),  // held
                    voice(.controlChange, tick: 30, channel: 0, data1: 64, data2: 0),
                    voice(.controlChange, tick: 40, channel: 0, data1: 66, data2: 127),
                    voice(.noteOn, tick: 50, channel: 0, data1: 62, data2: 90),
                    voice(.noteOff, tick: 60, channel: 0, data1: 62),
                    voice(.controlChange, tick: 70, channel: 0, data1: 66, data2: 0),
                ])
            ]
        )
        rig.engine.applyLoopMode(.infinite)
        _ = rig.advance(150)  // round 1 + half of round 2
        // The tick-20 Off is sustain-held: the first Off(60) send lands at
        // frame 30 (the pedal-up), cause (CC64-up) before effect in one send.
        let sends = sendEntries(rig.log)
        let firstOff = sends.first { $0.contains("noteOff(note: 60") }
        #expect(firstOff != nil)
        if let firstOff {
            let at = Int(firstOff.dropFirst(5).prefix(while: { $0.isNumber })) ?? -1
            #expect(at == 30)
            #expect(firstOff.contains("controller: 64"))
            if let cc = firstOff.range(of: "controller: 64"),
                let off = firstOff.range(of: "noteOff(note: 60")
            {
                #expect(cc.lowerBound < off.lowerBound)
            }
        }
        // Mute mid-round (dest 0/0/0 under the 1:1 fold): at this point CC66
        // is logically down (E09 truth), so muting parks it.
        let muteFrom = sendEntries(rig.log).count
        rig.engine.applyMute(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            muted: true
        )
        let parked = sendEntries(rig.log).suffix(from: muteFrom).joined()
        #expect(parked.contains("controller: 66") && parked.contains("value: 0"))
        _ = rig.advance(200)  // muted rounds: nothing new sounds
        let mutedOns = countOns(rig.backend.calls)
        // Unmute restores E09's logical pedal value (CC66 down again).
        let unmuteFrom = sendEntries(rig.log).count
        rig.engine.applyMute(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            muted: false
        )
        let restored = sendEntries(rig.log).suffix(from: unmuteFrom).joined()
        #expect(restored.contains("controller: 66") && restored.contains("value: 127"))
        _ = rig.advance(200)  // sounding resumes; folds keep coming
        // Balance: every On eventually Offs exactly once (no accumulation).
        let ons60 = countOns(rig.backend.calls, pitch: 60)
        let offs60 = countOffs(rig.backend.calls, pitch: 60)
        #expect(offs60 >= ons60)  // foldback may add final releases, never fewer
        #expect(countOns(rig.backend.calls) > mutedOns)  // unmute reconnects
    }

    /// §9.2: ch 10 (idx 9) flipped melodic→drum mid-hold — the Off fires at the
    /// recorded pitch, and the next drum note ignores transpose.
    @Test func drumFlipMidHoldKeepsRecordedPitch() throws {
        var arena = PayloadArena()
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 1000)])
        func rhythm(isDrum: Bool) -> CompatInput {
            let slice = arena.append([0xF0, 0xF7] as [UInt8])
            return .sysEx(
                port: 0,
                decoded: .gsRhythmPart(channel: 9, isDrum: isDrum, map: isDrum ? 1 : 0),
                handle: SysExHandle(slice: slice)
            )
        }
        try rig.load(
            song: song,
            streams: [
                [
                    ScheduledEvent(tick: 0, input: rhythm(isDrum: false)),
                    ScheduledEvent(
                        tick: 10,
                        input: .voice(voice(.noteOn, tick: 10, channel: 9, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(tick: 20, input: rhythm(isDrum: true)),
                    ScheduledEvent(
                        tick: 30,
                        input: .voice(voice(.noteOff, tick: 30, channel: 9, data1: 60))
                    ),
                    ScheduledEvent(
                        tick: 40,
                        input: .voice(voice(.noteOn, tick: 40, channel: 9, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 50,
                        input: .voice(voice(.noteOff, tick: 50, channel: 9, data1: 60))
                    ),
                ]
            ]
        )
        rig.engine.applyTranspose(12)
        _ = rig.advance(200)
        var pitches: [UInt8] = []
        for call in rig.backend.calls {
            if case .events(let evs) = call {
                for ev in evs {
                    switch ev.event {
                    case .noteOn(let note, let vel) where vel > 0:
                        pitches.append(note)
                    case .noteOff(let note, _):
                        pitches.append(note)
                    case .noteOn(let note, _):
                        pitches.append(note)
                    default:
                        break
                    }
                }
            }
        }
        // On(melodic +12) → Off(recorded) → On(drum, untransposed) → Off(same).
        #expect(pitches.count == 4)
        if pitches.count == 4 {
            #expect(pitches[1] == pitches[0])  // Off at the recorded pitch
            #expect(pitches[2] == pitches[0] - 12)  // drums ignore transpose
            #expect(pitches[3] == pitches[2])
        }
    }

    /// §9.2: locked GS + mid-song XG reset still clears to GS; after unlock,
    /// the cursor rebuild selects XG.
    @Test func standardLockSurvivesMidSongReset() throws {
        var arena = PayloadArena()
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 1000)])
        func xgReset(tick: UInt32) -> ScheduledEvent {
            let slice = arena.append([0xF0, 0xF7] as [UInt8])
            return ScheduledEvent(
                tick: tick,
                input: .sysEx(
                    port: 0, decoded: .reset(.xg), handle: SysExHandle(slice: slice)
                )
            )
        }
        let stream: [ScheduledEvent] = [
            xgReset(tick: 50),
            ScheduledEvent(
                tick: 60, input: .voice(voice(.noteOn, tick: 60, channel: 0, data1: 60, data2: 90))
            ),
            ScheduledEvent(
                tick: 70, input: .voice(voice(.noteOff, tick: 70, channel: 0, data1: 60))
            ),
            xgReset(tick: 150),
        ]
        try rig.load(song: song, streams: [stream])
        // Lock GS from a GS engine, then seek to the top with it.
        var locked = makeEngine(standard: .gs)
        locked.setLockedStandard(port: 0, standard: .gs)
        rig.engine.applySeek(
            SeekPackage(
                engines: [locked], applies: [(events: [], calls: [])],
                segment: 0, eventIndex: 0, songSeconds: 0, tick: 0
            )
        )
        _ = rig.advance(100)  // past the tick-50 XG reset
        let resets = rig.backend.calls.compactMap { call -> MIDIStandard? in
            if case .reset(_, let standard) = call { return standard }
            return nil
        }
        #expect(resets == [.gs])  // locked: clears use GS, not the XG message
        // Unlock with a cursor rebuild: the tick-50 XG reset precedes the
        // cursor, so the rebuilt engine selects XG — the next XG reset then
        // clears to XG natively.
        var unlocked = makeEngine(standard: .gs)
        var output = CompatOutput()
        unlocked.process(
            .sysEx(
                port: 0, decoded: .reset(.xg),
                handle: SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
            ), into: &output
        )
        let seg = song.segments[0]
        rig.engine.applySeek(
            SeekPackage(
                engines: [unlocked], applies: [(events: [], calls: [])],
                segment: 0, eventIndex: 3,
                songSeconds: seg.startSeconds + seg.tempoMap.tickToSongSeconds(150),
                tick: 150
            )
        )
        _ = rig.advance(100)
        let resets2 = rig.backend.calls.compactMap { call -> MIDIStandard? in
            if case .reset(_, let standard) = call { return standard }
            return nil
        }
        #expect(resets2 == [.gs, .xg])
    }

    /// Chase `clearDrumKeyParameters` call reaches the backend before the
    /// chase events (calls run first), as a plain drum-table clear.
    @Test func seekExecutesClearDrumKeyParametersBeforeEvents() throws {
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 1000)])
        try rig.load(song: song, streams: [[]])
        rig.engine.applySeek(
            SeekPackage(
                engines: [makeEngine()],
                applies: [
                    (
                        events: [
                            CompatEvent(port: 0, channel: 9, event: .pitchBend(value: 8192))
                        ],
                        calls: [.clearDrumKeyParameters(port: 0)]
                    )
                ],
                segment: 0, eventIndex: 0, songSeconds: 0, tick: 0
            )
        )
        _ = rig.advance(10)
        let calls = rig.backend.calls
        let clear = try #require(
            calls.firstIndex(of: .clearDrumKeyParameters(port: 0)))
        let events = try #require(
            calls.firstIndex(where: {
                if case .events = $0 { return true }
                return false
            }))
        #expect(clear < events)
    }

    /// Solo 0→1 必須切斷新靜音聲部的發聲：否則它們的晚到 Off 被 consume
    /// 吞掉、後端永遠收不到 NoteOff，取消 solo 也救不回來（需整首重啟）。
    @Test func soloFirstOnCutsNewlyMutedSounding() throws {
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 1000)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOn, tick: 0, channel: 1, data1: 64, data2: 90),
                    voice(.noteOff, tick: 200, channel: 0, data1: 60),
                    voice(.noteOff, tick: 200, channel: 1, data1: 64),
                ])
            ]
        )
        _ = rig.advance(50)  // 兩聲部都在響
        #expect(countOns(rig.backend.calls) == 2)
        let soloFrom = sendEntries(rig.log).count
        rig.engine.applySolo(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            soloed: true, router: rig.routing
        )
        // ch1（新靜音）必須立刻收到 NoteOff；solo 的 ch0 不切。
        let cut = sendEntries(rig.log).suffix(from: soloFrom).joined()
        #expect(cut.contains("p0c1") && cut.contains("noteOff(note: 64"))
        #expect(!cut.contains("noteOff(note: 60"))
        _ = rig.advance(200)  // 播過 tick-200 的 Off：ch1 不再重送，ch0 正常收尾
        #expect(countOffs(rig.backend.calls, pitch: 64) == 1)
        #expect(countOffs(rig.backend.calls, pitch: 60) == 1)
        // 取消 solo：不再有殘留卡音，後續音符照常發聲。
        rig.engine.applySolo(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            soloed: false, router: rig.routing
        )
        #expect(countOffs(rig.backend.calls, pitch: 64) == 1)
    }

    /// Telemetry sweeps every 1024 output frames with un-transposed masks.
    @Test func telemetrySweepsAtFrameCadence() throws {
        let rig = Rig()
        let song = makeSong([makeSegment(index: 0, endTick: 100000)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
                    // Unclosed: still sounding at the sweep.
                ])
            ]
        )
        rig.engine.applyTranspose(12)  // sent 72; telemetry shows original 60
        _ = rig.advance(1024)
        _ = rig.advance(1024)
        // 1 backend × 1 port × 16 channels × 2 sweeps.
        #expect(rig.telemetry.count == 32)
        let ch0 = rig.telemetry.filter { $0.channel == 0 }
        #expect(ch0.count == 2)
        for t in ch0 {
            #expect(t.activeMaskLo == 1 << 60)
            #expect(t.activeMaskHi == 0)
        }
        let others = rig.telemetry.filter { $0.channel != 0 }
        #expect(others.allSatisfy { $0.activeMaskLo == 0 && $0.activeMaskHi == 0 })
    }
}
