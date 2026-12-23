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
    var beats: [Float] = []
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

    func setEffectBeat(_ seconds: Float) { log.beats.append(seconds) }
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
    func setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double]) {
        inner.setTuningTable(port: port, bank: bank, program: program, cents: cents)
    }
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
    init(capabilities: BackendCapabilities = fullCaps, sampleRate: Double = 48_000) {
        let log = self.log
        let captures = self.captures
        backend = RecordingBackend(supportedPortCount: 4, capabilities: capabilities)
        clock = OfflineClock(sampleRate: sampleRate)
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
        lyrics timelines: [[(tick: UInt32, text: String)]] = [],
        compat: CompatEngine = makeEngine()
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
            payload, backends: [LogBackend(inner: backend, log: log)], engines: [compat],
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

    /// Batch-4 F2 regression: the minimized fixture pattern (same-key
    /// note-ons straddling a GS reset SysEx, no note-offs) must play through
    /// the pump without trapping and without an overflow diagnostic — the
    /// scan now models live record lifetimes (SysEx never clears records).
    @Test func leakedNotesAcrossSysExResetDoNotOverflowTracker() throws {
        let rig = Rig()
        var arena = PayloadArena()
        let reset = RawMIDIEvent(
            tick: 1, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
            payload: .arena(
                arena.append([0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7])))
        let song = makeSong([makeSegment(index: 0, endTick: 48000)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 9, data1: 0, data2: 1),
                    reset,
                    voice(.noteOn, tick: 2, channel: 9, data1: 0, data2: 127),
                ])
            ]
        )
        _ = rig.advance(48000)
        _ = rig.advance(48000)
        #expect(countOns(rig.backend.calls, pitch: 0) == 2)
        #expect(!rig.diagnostics.contains(.noteTrackerOverflow))
        #expect(!rig.diagnostics.contains(.noteTrackerUnseenKey))
    }

    /// Batch-4 F2 loop: leaked same-key note-ons inside a loop region fold
    /// 5 rounds without overflowing (foldback releases records each round).
    @Test func leakedNotesLoopFiveRoundsWithoutOverflow() throws {
        let rig = Rig()
        let loop = LoopRange(startTick: 0, endTick: 100, enabled: true)
        let song = makeSong([makeSegment(index: 0, endTick: 200, loop: loop)])
        try rig.load(
            song: song,
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 90),
                    voice(.noteOn, tick: 20, channel: 0, data1: 60, data2: 90),
                ])
            ]
        )
        rig.engine.applyLoopMode(.count(5, fadeOutSeconds: 0))
        var update = rig.advance(48000)
        var guard_ = 0
        while !update.reachedEnd, guard_ < 20 {
            update = rig.advance(48000)
            guard_ += 1
        }
        #expect(update.reachedEnd)
        #expect(countOns(rig.backend.calls, pitch: 60) == 15)
        #expect(!rig.diagnostics.contains(.noteTrackerOverflow))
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

    @Test func ymfmidiKeepsDistinctTicksWithinOneFrame() throws {
        let rig = Rig(capabilities: [.ymfmidi, .ignoresHoldPedals], sampleRate: 12_000)
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 100)]),
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 1, channel: 0, data1: 60),
                ])
            ])
        _ = rig.advance(8)
        let batches = sendEntries(rig.log).filter { $0.contains("note: 60") }
        #expect(batches.count == 2)
        #expect(batches.first?.hasPrefix("send@0:") == true)
        #expect(batches.last?.hasPrefix("send@0:") == true)
    }

    @Test func ignoredPedalsNeverDeferNoteOff() throws {
        let rig = Rig(capabilities: [.masterVolume, .ignoresHoldPedals])
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 100)]),
            streams: [
                scheduled([
                    voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                    voice(.controlChange, tick: 5, channel: 0, data1: 66, data2: 127),
                    voice(.controlChange, tick: 10, channel: 0, data1: 64, data2: 127),
                    voice(.noteOff, tick: 20, channel: 0, data1: 60),
                    voice(.controlChange, tick: 30, channel: 0, data1: 64, data2: 0),
                    voice(.controlChange, tick: 40, channel: 0, data1: 66, data2: 0),
                ])
            ])
        _ = rig.advance(50)
        let offs = sendEntries(rig.log).filter { $0.contains("noteOff(note: 60") }
        #expect(offs.count == 1)
        #expect(offs.first?.hasPrefix("send@20:") == true)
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

    @Test func xgGeneralUserRetainsSourceKeyOnlyForRemappedDrumHits() throws {
        let rig = Rig()
        let catalog = PresetCatalog(entries: [UInt8(0), 56].map {
            PresetEntry(source: PresetSourceID(rawValue: 1), bank: 128, program: $0,
                        name: "Kit", isGeneralUser: true)
        })
        let compat = CompatEngine(profiles: [
            (standard: .xg, caps: fullCaps, catalogs: [.xg: catalog])
        ])
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 1000)]),
            streams: [scheduled([
                voice(.controlChange, tick: 0, channel: 9, data1: 0, data2: 127),
                voice(.programChange, tick: 0, channel: 9, data1: 0),
                voice(.controlChange, tick: 1, channel: 9, data1: 99, data2: 0x1A),
                voice(.controlChange, tick: 1, channel: 9, data1: 98, data2: 29),
                voice(.controlChange, tick: 1, channel: 9, data1: 6, data2: 0),
                // 29 and 38 share a sample, while 17 sounds on the NRPN key itself.
                voice(.noteOn, tick: 2, channel: 9, data1: 29, data2: 90),
                voice(.noteOn, tick: 3, channel: 9, data1: 38, data2: 90),
                voice(.noteOn, tick: 4, channel: 9, data1: 17, data2: 90),
                voice(.noteOff, tick: 5, channel: 9, data1: 17),
                voice(.controlChange, tick: 6, channel: 9, data1: 0, data2: 126),
                voice(.programChange, tick: 6, channel: 9, data1: 0),
                voice(.noteOn, tick: 7, channel: 9, data1: 36, data2: 90),
                voice(.noteOn, tick: 8, channel: 9, data1: 48, data2: 90),  // dropped SFX key
                voice(.noteOn, tick: 9, channel: 0, data1: 60, data2: 90),
            ])], compat: compat)
        rig.engine.applyTranspose(12)
        rig.advance(100)
        let events = rig.backend.events
        let hits = events.filter {
            if case .noteOn = $0.event { return true }
            return false
        }
        let pitches: [UInt8] = [38, 38, 29, 48, 72]
        #expect(hits.map(\.event) == pitches.map { BackendEvent.noteOn(note: $0, velocity: 90) })
        #expect(hits.map(\.sourceDrumKey) == [29, nil, 17, 36, nil])
        #expect(events.compactMap(\.sourceDrumKey) == [29, 17, 36])
        #expect(events.map(\.event).contains(.drumKeyParameter(key: 29, parameter: .level, value: 0)))
    }

    @Test func xgSFXKitPreservesKeysAndMutesMissingPrograms() throws {
        let rig = Rig()
        let source = PresetSourceID(rawValue: 1)
        let catalog = PresetCatalog(entries: [
            PresetEntry(source: source, bank: 126, program: 0, name: "SFX Kit 1"),
            PresetEntry(source: source, bank: 127, program: 1, name: "Standard Kit 2"),
            PresetEntry(source: source, bank: 128, program: 0, name: "Standard"),
            PresetEntry(source: source, bank: 0, program: 0, name: "Piano"),
        ])
        let compat = CompatEngine(profiles: [
            (standard: .xg, caps: fullCaps, catalogs: [.xg: catalog])
        ])
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 1000)]),
            streams: [
                scheduled([
                    voice(.controlChange, tick: 0, channel: 0, data1: 0, data2: 126),
                    voice(.programChange, tick: 0, channel: 0, data1: 0),
                    voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 90),
                    voice(.noteOff, tick: 20, channel: 0, data1: 60),
                    voice(.programChange, tick: 30, channel: 0, data1: 1),
                    voice(.noteOn, tick: 40, channel: 0, data1: 61, data2: 90),
                    voice(.noteOff, tick: 50, channel: 0, data1: 61),
                    voice(.controlChange, tick: 60, channel: 0, data1: 0, data2: 0),
                    voice(.programChange, tick: 60, channel: 0, data1: 0),
                    voice(.noteOn, tick: 70, channel: 0, data1: 62, data2: 90),
                    voice(.noteOff, tick: 80, channel: 0, data1: 62),
                ])
            ],
            compat: compat)
        rig.engine.applyTranspose(12)
        rig.advance(200)
        let ons = rig.backend.events.compactMap { event -> UInt8? in
            guard case .noteOn(let pitch, let velocity) = event.event, velocity > 0 else {
                return nil
            }
            return pitch
        }
        #expect(ons == [60, 74])
        let selected = rig.backend.events.compactMap { event -> UInt16? in
            guard event.channel == 0, case .selectPreset(_, let bank, _) = event.event else {
                return nil
            }
            return bank
        }
        #expect(selected.suffix(2) == [126, 0])
        #expect(rig.diagnostics.contains(.missingDrumPreset))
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
        // The rebuilt cursor sits after the tick-60 note: the setup window is
        // closed (Chase replay signals it), so the XG reset applies natively.
        unlocked.closeSetupWindow(port: 0)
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

    @Test(arguments: [MIDIStandard.gs, .gm1, .gm2, .xg, .mt32])
    func telemetryShowsEffectiveReverbSend(standard: MIDIStandard) throws {
        let rig = Rig(capabilities: fullCaps.union(.nativeSynthParameters))
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 4096)]),
            streams: [scheduled([
                voice(.controlChange, tick: 1100, channel: 0, data1: 91, data2: 80),
                voice(.controlChange, tick: 2200, channel: 0, data1: 91, data2: 0),
            ])], compat: makeEngine(standard: standard))
        for _ in 0..<3 { _ = rig.advance(1024) }
        let sends = rig.telemetry.filter { $0.channel == 0 }.map(\.reverbSend)
        #expect(sends == [standard == .gs ? 40 : 0, 80, 0])
    }

    @Test(arguments: [MIDIStandard.gm1, .gm2, .xg])
    func telemetryFluidEffectsOutsideGS(standard: MIDIStandard) throws {
        let rig = Rig(capabilities: [.nativeSynthParameters, .reverb, .chorus, .gsSystemEffects])
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 4096)]),
            streams: [scheduled([
                voice(.controlChange, tick: 1100, channel: 0, data1: 91, data2: 80),
                voice(.controlChange, tick: 1101, channel: 0, data1: 93, data2: 32),
                voice(.controlChange, tick: 1102, channel: 0, data1: 94, data2: 90),
                voice(.controlChange, tick: 2200, channel: 0, data1: 91, data2: 0),
                voice(.controlChange, tick: 2201, channel: 0, data1: 93, data2: 0),
            ])], compat: makeEngine(standard: standard))
        for _ in 0..<3 { _ = rig.advance(1024) }
        #expect(rig.telemetry.filter { $0.channel == 0 }.map(\.effects) == [
            .init(), .init(reverbType: .hall, reverbSend: 80, chorusSend: 32), .init(),
        ])
        #expect(rig.telemetry.filter { $0.channel == 1 }.allSatisfy { $0.effects == .init() })
    }

    @Test func firmwareRollbackRearmsOnlyHeldPedals() throws {
        let caps: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
        let rig = Rig(capabilities: caps)
        var target = CompatEngine(profiles: [(.gs, caps, [:])])
        var output = CompatOutput()
        target.process(.voice(voice(.controlChange, tick: 0, channel: 2, data1: 64, data2: 99)), into: &output)
        try rig.load(song: makeSong([makeSegment(index: 0, endTick: 100)]), streams: [[]], compat: target)
        rig.engine.applySeek(SeekPackage(engines: [target], applies: [(events: [], calls: [])],
                                        segment: 0, eventIndex: 0, songSeconds: 0, tick: 0))
        let writes = sendEntries(rig.log).filter { $0.contains("controller: 64") }
        #expect(writes.count == 2)
        #expect(writes.first?.contains("value: 0") == true)
        #expect(writes.last?.contains("p0c2") == true && writes.last?.contains("value: 99") == true)
    }

    @Test func firmwareResetDoesNotExtendFade() throws {
        let caps: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
        let rig = Rig(capabilities: caps)
        let loop = LoopRange(startTick: 0, endTick: 100, enabled: true)
        try rig.load(song: makeSong([makeSegment(index: 0, endTick: 100, loop: loop)]),
                     streams: [scheduled([voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)])],
                     compat: CompatEngine(profiles: [(.gs, caps, [:])]))
        let plan = LoopApply(events: [], calls: [], firmwareReset: true)
        rig.engine.adoptLoopData(applies: [[plan]], needsPacing: [false], setupSysExPreloaded: false)
        rig.engine.applyLoopMode(.count(1, fadeOutSeconds: 0.1))
        #expect(!rig.advance(4899).reachedEnd)
        #expect(rig.advance(1).reachedEnd)
        #expect(rig.renders.last?.g1 == 0)
    }

    @Test func firmwareFoldPacesWritesBeforeNextAttack() throws {
        let caps: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
        let rig = Rig(capabilities: caps)
        let loop = LoopRange(startTick: 0, endTick: 100, enabled: true)
        try rig.load(song: makeSong([makeSegment(index: 0, endTick: 300, loop: loop)]),
                     streams: [scheduled([voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90),
                                          voice(.noteOff, tick: 40, channel: 0, data1: 60)])],
                     compat: CompatEngine(profiles: [(.gs, caps, [:])]))
        let plan = LoopApply(events: [], calls: [], firmwareRestore: [
            .init(port: 0, channel: 0, event: .controlChange(controller: 93, value: 80)),
            .init(port: 0, channel: 0, event: .programChange(3))])
        rig.engine.adoptLoopData(applies: [[plan]], needsPacing: [false], setupSysExPreloaded: false)
        rig.engine.applyLoopMode(.count(2, fadeOutSeconds: 0))
        _ = rig.advance(120)
        _ = rig.advance(80)
        let log = sendEntries(rig.log)
        #expect(log.contains { $0.hasPrefix("send@100:") && $0.contains("controller: 93") })
        #expect(log.contains { $0.hasPrefix("send@147:") && $0.contains("programChange") })
        #expect(log.contains { $0.hasPrefix("send@194:") && $0.contains("noteOn") })
    }

    @Test func nativePacketsAndControllersBypassProFX() throws {
        var arena = PayloadArena()
        let gs = SysExHandle(slice: arena.append([0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 1, 0x30, 5, 0, 10, 0xF7] as [UInt8]))
        let xg = SysExHandle(slice: arena.append([0xF0, 0x43, 0x10, 0x4C, 2, 1, 0x5A, 1, 0xF7] as [UInt8]))
        for caps: BackendCapabilities in [[.rawSysEx, .nativeSustainPedal, .firmwareSysEx],
                                         [.rawSysEx, .nativeSustainPedal, .masterVolume],
                                         [.ymfmidi, .ignoresHoldPedals, .masterVolume], [], [.masterVolume]] {
            let rig = Rig(capabilities: caps)
            let cc = scheduled([voice(.controlChange, tick: 3, channel: 0, data1: 121, data2: 0)])
            let stream: [ScheduledEvent] = [
                .init(tick: 0, input: .sysEx(port: 0, decoded: .effect(.gsReverbMacro(5)), handle: gs),
                      firmwarePacket: gs, originalDriverDT1: true),
                .init(tick: 0, input: .sysEx(port: 0, decoded: .effect(.gsReverbCharacter(0)), handle: gs)),
                .init(tick: 2, input: .sysEx(port: 0, decoded: .xgEffect(address: 0x5A, value: 1, low: nil),
                                            handle: xg), firmwarePacket: xg),
            ] + cc
            try rig.load(song: makeSong([makeSegment(index: 0, endTick: 4096)]), streams: [stream],
                         compat: CompatEngine(profiles: [(.xg, caps, [:])]))
            _ = rig.advance(1024)
            #expect(!rig.backend.calls.contains { if case .effectParameters = $0 { true } else { false } })
            let events = rig.backend.events.map(\.event)
            if caps.contains(.firmwareSysEx) || caps.contains(.ymfmidi) {
                #expect(events == [.sysEx(gs), .sysEx(xg), .controlChange(controller: 121, value: 0)])
            } else if caps.contains(.rawSysEx) {
                #expect(events == [.sysEx(xg), .controlChange(controller: 121, value: 0)])
            } else {
                #expect(!events.contains { if case .sysEx = $0 { true } else { false } })
            }
        }
    }

    @Test func telemetryFirmwareTracksFXWithoutSendingHostEffects() throws {
        let caps: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
        let rig = Rig(capabilities: caps)
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        func item(_ tick: UInt32, _ message: DecodedSysEx, send: Bool = false) -> ScheduledEvent {
            ScheduledEvent(tick: tick, input: .sysEx(port: 0, decoded: message, handle: handle),
                           firmwarePacket: send ? handle : nil)
        }
        let stream = [
            item(0, .effect(.gsReverbMacro(5))),
            item(1, .gsInsertionType(0x0173)),
            item(2, .gsPartInsertion(channel: 0, enabled: true)),
            item(3, .gsEQParameter(index: 1, value: 76)),
            item(4, .gsPartSend(channel: 0, controller: 93, value: 52)),
            item(5, .gsPartSend(channel: 0, controller: 94, value: 38)),
            item(1100, .gsPartInsertion(channel: 0, enabled: false), send: true),
            item(1101, .effect(.gsChorusMacro(5))),
            item(2200, .reset(.gm1)),
        ]
        var compat = CompatEngine(profiles: [(.gs, caps, [:])])
        // Simulate a mid-song GM reset, not a conflicting reset before the first note.
        compat.closeSetupWindow(port: 0)
        try rig.load(song: makeSong([makeSegment(index: 0, endTick: 4096)]), streams: [stream],
                     compat: compat)
        for _ in 0..<3 { rig.advance(1024) }
        let fx = rig.telemetry.filter { $0.channel == 0 }.map(\.effects)
        #expect(fx == [
            .init(reverbType: .plate, reverbSend: 40, eqEnabled: true, insertionType: 0x0173),
            .init(reverbType: .plate, chorusProgram: 5, reverbSend: 40, chorusSend: 52,
                  delaySend: 38, eqEnabled: true),
            .init(),
        ])
        #expect(rig.telemetry.filter { $0.channel == 1 }.allSatisfy { $0.effects.insertionType == nil })
        #expect(rig.backend.events.map(\.event) == [.sysEx(handle)])
        #expect(!rig.backend.calls.contains { if case .effectParameters = $0 { true } else { false } })
    }

    @Test func telemetryDoesNotInventNativeChipEffects() {
        for standard in [MIDIStandard.xg, .mt32] {
            var port = PortState(standard: standard)
            port.channels[0].controllers[93] = 80
            let caps: BackendCapabilities = standard == .xg ? [] : [.masterVolume, .rawSysEx, .nativeSustainPedal]
            #expect(port.channelEffects(0, capabilities: caps) == .init())
        }
    }

    @Test func telemetryEffectsFollowDestinationPortAndReset() throws {
        var gs = PortState(standard: .gs)
        gs.effectParams.reverbType = .delay
        gs.effectParams.reverbDelayPanning = true
        gs.effectParams.chorusProgram = 6
        gs.channels[2].controllers[93] = 31
        gs.channels[2].controllers[94] = 55
        var xg = PortState(standard: .xg)
        xg.channels[2].controllers[94] = 99
        var engine = CompatEngine(profiles: [(.gs, .all, [:]), (.xg, .all, [:])])
        engine.adoptPorts([gs, xg])
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        let reset = ScheduledEvent(tick: 1100, input: .sysEx(port: 0, decoded: .reset(.gs), handle: handle))
        let rig = Rig(capabilities: .all)
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 4096)]), streams: [[reset]], compat: engine)
        rig.advance(1024)
        rig.advance(1024)
        let snapshots = rig.telemetry.filter { $0.channel == 2 }.map(\.effects)
        #expect(snapshots == [
            .init(reverbType: .panning, chorusProgram: 6, reverbSend: 40, chorusSend: 31, delaySend: 55),
            .init(), .init(reverbType: .hall, reverbSend: 40), .init(),
        ])
        #expect(MemoryLayout<ChannelEffectsSnapshot>.stride <= 12)
    }

    @Test func telemetryEffectsReplacePartSendsOnlyForSupportedInsertion() {
        var port = PortState(standard: .gs)
        port.channels[2].controllers[91] = 91
        port.channels[2].controllers[93] = 93
        port.channels[2].controllers[94] = 94
        port.effectParams.insertionParts = 1 << 2
        port.effectParams.insertionType = 0x0110
        port.effectParams.gsEQParts = 0
        port.effectParams.gsEQ[1] = 65
        #expect(port.channelEffects(2, capabilities: .all) == .init(
            reverbType: .hall, reverbSend: 40, eqEnabled: true, insertionType: 0x0110))
        #expect(port.channelEffects(1, capabilities: .all) == .init(reverbType: .hall, reverbSend: 40))
        port.effectParams.insertionValues[0x17] = 0
        port.effectParams.insertionValues[0x18] = 22
        port.effectParams.insertionValues[0x19] = 33
        port.effectParams.insertionValues[0x1F] = 0
        #expect(port.channelEffects(2, capabilities: .all) == .init(
            chorusSend: 22, delaySend: 33, insertionType: 0x0110))
        port.effectParams.insertionType = 0x7F7F
        port.effectParams.gsEQParts = 1 << 2
        #expect(port.channelEffects(2, capabilities: .all) == .init(
            reverbType: .hall, reverbSend: 91, chorusSend: 93, delaySend: 94, eqEnabled: true))
        #expect(port.channelEffects(2, capabilities: [.rawSysEx]) == .init())
    }

    @Test func telemetryEffectsUsePreFaderCrossSendsButRequireAnOpenReturn() {
        var port = PortState(standard: .gs)
        port.channels[0].controllers[91] = 0
        port.channels[0].controllers[93] = 64
        port.effectParams.chorusLevel = 0
        port.effectParams.gsChorus[7] = 36
        port.effectParams.gsDelay[8] = 0
        port.effectParams.gsDelay[10] = 27
        #expect(port.channelEffects(0, capabilities: .all) == .init(reverbType: .hall, reverbSend: 27))
        port.effectParams.reverbLevel = 0
        #expect(port.channelEffects(0, capabilities: .all) == .init())
        port.effectParams.reverbLevel = 1
        port.effectParams.gsChorus[6] = 71
        port.effectParams.gsChorus[7] = 0
        #expect(port.channelEffects(0, capabilities: .all).reverbSend == 71)
        port.channels[0].controllers[93] = 0
        #expect(port.channelEffects(0, capabilities: .all) == .init())
    }

    /// Telemetry sweeps every 1024 output frames with un-transposed masks.
    @Test func telemetryKeepsAppliedBankUntilProgramChange() throws {
        let rig = Rig()
        try rig.load(
            song: makeSong([makeSegment(index: 0, endTick: 100000)]),
            streams: [scheduled([
                voice(.programChange, tick: 0, channel: 0, data1: 43),
                voice(.controlChange, tick: 1, channel: 0, data1: 0, data2: 127),
            ])], compat: makeEngine(standard: .gs))
        _ = rig.advance(1024)
        let live = try #require(rig.telemetry.first { $0.channel == 0 })
        #expect(live.bankMSB == 127 && live.appliedBank == 0)
        #expect(live.program == 43 && !live.isDrum)
    }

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

    // MARK: - P1-2: MT-32 native hardware pedal alignment

    /// Minimal PacingBackend spy that also models munt's POLY_Playing →
    /// POLY_Held → POLY_Releasing voice-stealing priority under CC64 sustain
    /// and ignores CC66/CC69 just like real MT-32 hardware (Synth.cpp/Part.cpp).
    private final class MT32PedalModelBackend: PacingBackend, @unchecked Sendable {
        enum PolyState: Equatable { case playing, held, releasing }
        struct Poly {
            var channel: UInt8
            var note: UInt8
            var state: PolyState
        }

        let id = "mt32"
        let displayName = "MT-32"
        let supportedPortCount = 1
        let capabilities: BackendCapabilities = [.masterVolume, .rawSysEx, .nativeSustainPedal]
        let log: SharedLog
        let polyCap: Int
        var holdPedal = [Bool](repeating: false, count: 16)
        var polys: [Poly] = []
        var stolenNotes: [UInt8] = []
        var sentEvents: [(frame: Int, channel: UInt8, event: BackendEvent)] = []

        var pacingFramesRemaining: Int64 { 0 }
        var pacingPendingCount: Int { 0 }
        var isDiffActive: Bool { false }

        init(log: SharedLog, polyCap: Int = 32) {
            self.log = log
            self.polyCap = polyCap
        }

        func beginDiff(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) {}
        func beginFold(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) -> Bool {
            false
        }
        func reset(port: UInt8, standard: MIDIStandard) {}
        func setMasterVolume(port: UInt8, _ linearGain: Float) {}
        func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
        func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
        func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
        func allNotesOff(port: UInt8?) {}
        func allSoundOff(port: UInt8?) {}

        func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
            for timed in events {
                sentEvents.append((log.renderedFrames, timed.channel, timed.event))
                let ch = Int(timed.channel)
                switch timed.event {
                case .controlChange(let cc, let val):
                    if cc == 64 {
                        let down = val >= 64
                        if holdPedal[ch] && !down {
                            holdPedal[ch] = false
                            for i in polys.indices
                            where polys[i].channel == timed.channel
                                && polys[i].state == .held
                            {
                                polys[i].state = .releasing
                            }
                        } else {
                            holdPedal[ch] = down
                        }
                    }
                // CC66 / CC69 ignored by real MT-32 / munt.
                case .noteOn(let note, let velocity) where velocity > 0:
                    let active = polys.indices.filter { polys[$0].state != .releasing }
                    if active.count >= polyCap {
                        // Munt PartialManager: steal POLY_Held before POLY_Playing.
                        if let victim = polys.firstIndex(where: { $0.state == .held })
                            ?? polys.firstIndex(where: { $0.state == .playing })
                        {
                            stolenNotes.append(polys[victim].note)
                            polys.remove(at: victim)
                        }
                    }
                    polys.append(Poly(channel: timed.channel, note: note, state: .playing))
                case .noteOff(let note, _), .noteOn(let note, _):
                    if let idx = polys.firstIndex(where: {
                        $0.channel == timed.channel && $0.note == note && $0.state == .playing
                    }) {
                        polys[idx].state = holdPedal[ch] ? .held : .releasing
                    }
                default:
                    break
                }
            }
        }
    }

    private func makeMT32Sequencer(
        backend: MT32PedalModelBackend,
        events: [RawMIDIEvent],
        endTick: UInt32 = 200,
        loop: LoopRange = .disabled,
        loopApplies: [[LoopApply]]? = nil
    ) throws -> (SequencerEngine, OfflineClock, PortRouting, Captures) {
        let captures = Captures()
        let engine = SequencerEngine(
            onLyric: { t, s in captures.lyrics.append((t, s)) },
            onDisplay: { _ in },
            onDiagnostic: { c, _ in captures.diagnostics.append(c) },
            onTelemetry: { t in captures.telemetry.append(t) }
        )
        let compat = CompatEngine(profiles: [
            (standard: .mt32, caps: [.masterVolume, .rawSysEx], catalogs: [:])
        ])
        let routing = PortRouting.build(
            sourcePortCount: 1, sourceStandards: [.mt32], backends: [1], policy: .fold
        )
        let song = makeSong([makeSegment(index: 0, endTick: endTick, loop: loop)])
        let tracker = try scanTracker(events, routing: routing)
        let applies = loopApplies ?? [[LoopApply(events: [], calls: [])]]
        engine.loadSong(
            SequencerSong(
                prepared: song, streams: [scheduled(events)],
                loopApplies: applies, loopNeedsPacing: [false], lyrics: [[]]
            ),
            backends: [backend], engines: [compat], tracker: tracker
        )
        return (engine, OfflineClock(sampleRate: 48_000), routing, captures)
    }

    @Test func mt32ForwardsNoteOffUnderCC64ForHardwareHeldStealingAndIgnoresCC66() throws {
        let log = SharedLog()
        let backend = MT32PedalModelBackend(log: log, polyCap: 2)
        let events: [RawMIDIEvent] = [
            // 1. CC64 down: note 60 released at tick 20 → immediately enters POLY_Held;
            //    note 64 stays finger-held (POLY_Playing); note 67 at tick 30 fills
            //    polyCap=2 and must steal POLY_Held (60), preserving POLY_Playing (64).
            voice(.controlChange, tick: 0, channel: 0, data1: 64, data2: 127),
            voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 90),
            voice(.noteOff, tick: 20, channel: 0, data1: 60),
            voice(.noteOn, tick: 25, channel: 0, data1: 64, data2: 90),
            voice(.noteOn, tick: 30, channel: 0, data1: 67, data2: 90),
            voice(.controlChange, tick: 50, channel: 0, data1: 64, data2: 0),
            voice(.noteOff, tick: 60, channel: 0, data1: 64),
            voice(.noteOff, tick: 60, channel: 0, data1: 67),
            // 2. CC66 (Sostenuto) is ignored by real MT-32: note 72 released at tick 90
            //    must NOT be withheld until CC66=0 at tick 110.
            voice(.noteOn, tick: 70, channel: 0, data1: 72, data2: 90),
            voice(.controlChange, tick: 80, channel: 0, data1: 66, data2: 127),
            voice(.noteOff, tick: 90, channel: 0, data1: 72),
            voice(.controlChange, tick: 110, channel: 0, data1: 66, data2: 0),
        ]
        let (engine, clock, routing, _) = try makeMT32Sequencer(
            backend: backend, events: events, endTick: 200
        )
        _ = engine.advance(frameCount: 150, clock: clock, router: routing) { frames, _, _ in
            log.renderedFrames += frames
            return -20
        }

        // NoteOff(60) landed immediately at frame 20 (NOT delayed to frame 50) and was
        // NOT duplicated when CC64=0 arrived at frame 50.
        let offs60 = backend.sentEvents.filter {
            if case .noteOff(let n, _) = $0.event { return n == 60 }
            return false
        }
        #expect(offs60.map(\.frame) == [20])

        // Hardware voice stealing stole POLY_Held (60), keeping finger-held 64 and 67.
        #expect(backend.stolenNotes == [60])

        // CC66 did not withhold NoteOff(72): landed at frame 90, no duplicate at 110.
        let offs72 = backend.sentEvents.filter {
            if case .noteOff(let n, _) = $0.event { return n == 72 }
            return false
        }
        #expect(offs72.map(\.frame) == [90])
    }

    @Test func mt32MuteSoloSeekAndLoopFoldReleaseHeldNotesViaCC64Only() throws {
        let log = SharedLog()
        let backend = MT32PedalModelBackend(log: log, polyCap: 32)
        let loop = LoopRange(startTick: 0, endTick: 100, enabled: true)
        let events: [RawMIDIEvent] = [
            voice(.controlChange, tick: 0, channel: 0, data1: 64, data2: 127),
            voice(.controlChange, tick: 0, channel: 0, data1: 66, data2: 127),
            voice(.noteOn, tick: 10, channel: 0, data1: 60, data2: 90),
            voice(.noteOff, tick: 20, channel: 0, data1: 60),  // POLY_Held in munt
            voice(.noteOn, tick: 25, channel: 0, data1: 64, data2: 90),  // POLY_Playing
            voice(.noteOn, tick: 25, channel: 1, data1: 67, data2: 90),  // ch1 active
        ]
        let (engine, clock, routing, _) = try makeMT32Sequencer(
            backend: backend, events: events, endTick: 200, loop: loop
        )
        _ = engine.advance(frameCount: 40, clock: clock, router: routing) { frames, _, _ in
            log.renderedFrames += frames
            return -20
        }
        #expect(backend.polys.contains { $0.note == 60 && $0.state == .held })
        #expect(backend.polys.contains { $0.note == 64 && $0.state == .playing })

        // 1. Mute ch0: parks CC64=0 (NOT CC66=0) + NoteOff(64), no duplicate NoteOff(60).
        let muteBase = backend.sentEvents.count
        engine.applyMute(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            muted: true
        )
        let muteSent = backend.sentEvents.dropFirst(muteBase)
        #expect(muteSent.contains { $0.event == .controlChange(controller: 64, value: 0) })
        #expect(!muteSent.contains { $0.event == .controlChange(controller: 66, value: 0) })
        #expect(muteSent.contains { $0.event == .noteOff(note: 64, velocity: 64) })
        #expect(
            !muteSent.contains {
                if case .noteOff(let n, _) = $0.event { return n == 60 }
                return false
            })
        // Both POLY_Held (60) and POLY_Playing (64) on ch0 are now releasing.
        #expect(backend.polys.filter { $0.channel == 0 }.allSatisfy { $0.state == .releasing })

        // 2. Unmute ch0: restores CC64=127 only (NOT CC66=127).
        let unmuteBase = backend.sentEvents.count
        engine.applyMute(
            sourcePort: 0, sourceChannel: 0, destBackend: 0, destPort: 0, destChannel: 0,
            muted: false
        )
        let unmuteSent = backend.sentEvents.dropFirst(unmuteBase)
        #expect(unmuteSent.contains { $0.event == .controlChange(controller: 64, value: 127) })
        #expect(!unmuteSent.contains { $0.event == .controlChange(controller: 66, value: 127) })

        // 3. Loop fold across tick 100: releases sounding notes and parks CC64=0 cleanly.
        engine.applyLoopMode(.infinite)
        _ = engine.advance(frameCount: 100, clock: clock, router: routing) { frames, _, _ in
            log.renderedFrames += frames
            return -20
        }
        // Round 2 replayed note 60 (held) and 64 (playing) at frame 140; solo ch1 cuts ch0.
        let soloBase = backend.sentEvents.count
        engine.applySolo(
            sourcePort: 0, sourceChannel: 1, destBackend: 0, destPort: 0, destChannel: 1,
            soloed: true, router: routing
        )
        let soloSent = backend.sentEvents.dropFirst(soloBase)
        #expect(
            soloSent.contains {
                $0.channel == 0 && $0.event == .controlChange(controller: 64, value: 0)
            })
        #expect(backend.polys.filter { $0.channel == 0 }.allSatisfy { $0.state == .releasing })
        engine.applySolo(
            sourcePort: 0, sourceChannel: 1, destBackend: 0, destPort: 0, destChannel: 1,
            soloed: false, router: routing
        )

        // 4. Seek: releases POLY_Held and POLY_Playing via CC64=0 + NoteOff without duplicates.
        _ = engine.advance(frameCount: 100, clock: clock, router: routing) { frames, _, _ in
            log.renderedFrames += frames
            return -20
        }
        let seekBase = backend.sentEvents.count
        let freshCompat = CompatEngine(profiles: [
            (standard: .mt32, caps: [.masterVolume, .rawSysEx], catalogs: [:])
        ])
        engine.applySeek(
            SeekPackage(
                engines: [freshCompat], applies: [(events: [], calls: [])],
                segment: 0, eventIndex: 0, songSeconds: 0, tick: 0
            )
        )
        let seekSent = backend.sentEvents.dropFirst(seekBase)
        #expect(seekSent.contains { $0.event == .controlChange(controller: 64, value: 0) })
        #expect(backend.polys.allSatisfy { $0.state == .releasing })
    }
}

@Test func xgTempoSubBlockSeekAndReload() throws {
    let rig = Rig()
    var segment = makeSegment(index: 0, endTick: 4800)
    segment.tempoMap.tempoSegments.append(
        .init(startTick: 64, microsPerQuarter: 1_000_000, startSeconds: 64.0 / 48000))
    try rig.load(song: makeSong([segment]), streams: [[]])
    rig.advance(128)
    #expect(rig.log.beats == [0.5, 1])
    #expect(rig.renders.map { $0.frames } == [64, 64])
    rig.engine.applySeek(
        SeekPackage(
            engines: [makeEngine()], applies: [(events: [], calls: [])],
            segment: 0, eventIndex: 0, songSeconds: 0, tick: 0))
    rig.advance(32)
    #expect(rig.log.beats.last == 0.5)
    rig.advance(96)
    #expect(rig.log.beats.last == 1)
    try rig.load(song: makeSong([makeSegment(index: 0, endTick: 4800)]), streams: [[]])
    rig.advance(32)
    #expect(rig.log.beats.last == 0.5)
}
