// SPDX-License-Identifier: GPL-3.0-or-later
// E25: hardware-path scheduling acceptance (§7.2 item 4). MockHostTimeClock
// (HostTimeClock) + MockHardwareBackend (HardwareMIDIBackend) verify the
// SequencerEngine drives without AVAudioSourceNode and emits exact
// hostTime-scheduled sends with latency compensation. No CoreMIDI here
// (Phase 2); the mocks pin the frozen interface contract.

import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// MARK: - Mocks (internal: Phase1AcceptanceTests shares this file's rig)

// NOTE: single-threaded test use (@unchecked Sendable, like LogBackend).

/// Deterministic host-time clock: integer-exact frame→tick mapping.
final class MockHostTimeClock: HostTimeClock, @unchecked Sendable {
    let sampleRate: Double
    let outputLatencySeconds: Double
    /// Ticks per output frame (integer: the mapping stays exact).
    let ticksPerFrame: Int64
    /// hostTime of compensated frame 0 (large: latency never underflows).
    let anchorTicks: UInt64
    private var cursor: Int64 = 0

    init(
        sampleRate: Double = 48_000, latencySeconds: Double = 0,
        ticksPerFrame: Int64 = 1000, anchorTicks: UInt64 = 1 << 40
    ) {
        self.sampleRate = sampleRate
        self.outputLatencySeconds = latencySeconds
        self.ticksPerFrame = ticksPerFrame
        self.anchorTicks = anchorTicks
    }

    func nextWindow(frameCount: Int) -> Range<Int64> {
        let start = cursor
        cursor += Int64(frameCount)
        return start..<(start + Int64(frameCount))
    }

    func hostTime(forOutputFrame frame: Int64) -> UInt64 {
        let latFrames = Int64((outputLatencySeconds * sampleRate).rounded())
        let ticks = Int64(anchorTicks) + (frame - latFrames) * ticksPerFrame
        return UInt64(max(0, ticks))
    }

    /// Exact inverse (assertions): the output frame a hostTime names.
    /// Signed-domain math: latency-compensated times precede the anchor.
    func outputFrame(forHostTime hostTime: UInt64) -> Int64 {
        let latFrames = Int64((outputLatencySeconds * sampleRate).rounded())
        let delta = Int64(bitPattern: hostTime) - Int64(bitPattern: anchorTicks)
        return delta / ticksPerFrame + latFrames
    }
}

/// Recording hardware backend: scheduled batches + control-rate calls.
final class MockHardwareBackend: HardwareMIDIBackend, @unchecked Sendable {
    struct ScheduledBatch: Sendable, Equatable {
        /// Sub-block start in host ticks (§7.2: offsets restart at 0/cut).
        var hostTime: UInt64
        var events: [TimedBackendEvent]
    }

    let id = "mock-hardware"
    let displayName = "Mock Hardware"
    let supportedPortCount: Int
    let capabilities: BackendCapabilities = [.rawSysEx]

    /// Every sendScheduled call, in order.
    var scheduled: [ScheduledBatch] = []
    /// Plain-send fallback calls (must stay empty on the hw path).
    var plainSends: [[TimedBackendEvent]] = []
    var resets: [(port: UInt8, standard: MIDIStandard)] = []
    var notesOff: [UInt8?] = []
    var soundOff: [UInt8?] = []

    init(supportedPortCount: Int = 4) {
        self.supportedPortCount = supportedPortCount
    }

    func sendScheduled(
        _ events: UnsafeBufferPointer<TimedBackendEvent>, hostTime: UInt64
    ) {
        scheduled.append(ScheduledBatch(hostTime: hostTime, events: Array(events)))
    }

    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        plainSends.append(Array(events))
    }

    func reset(port: UInt8, standard: MIDIStandard) {
        resets.append((port, standard))
    }

    func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
    func allNotesOff(port: UInt8?) { notesOff.append(port) }
    func allSoundOff(port: UInt8?) { soundOff.append(port) }
}

// MARK: - Rig (ppq 24000 @120bpm @48kHz = exactly 1 frame per tick)

private func hwEngine(portCount: Int, standard: MIDIStandard = .gm1) -> CompatEngine {
    CompatEngine(
        profiles: (0..<portCount).map { _ in
            (
                standard: standard, caps: [.rawSysEx],
                catalogs: [
                    .gm1: gmCatalog(), .gs: gmCatalog(), .xg: gmCatalog(), .gm2: gmCatalog(),
                ]
            )
        })
}

final class HWRig: @unchecked Sendable {
    let engine = SequencerEngine(
        onLyric: { _, _ in }, onDisplay: { _ in },
        onDiagnostic: { _, _ in }, onTelemetry: { _ in }
    )
    let backend: MockHardwareBackend
    let clock: MockHostTimeClock
    let routing: PortRouting

    init(
        routing: PortRouting, portCount: Int = 1,
        latencySeconds: Double = 0, anchorTicks: UInt64 = 1 << 40
    ) {
        self.routing = routing
        backend = MockHardwareBackend(supportedPortCount: 4)
        clock = MockHostTimeClock(latencySeconds: latencySeconds, anchorTicks: anchorTicks)
        _ = portCount
    }

    func load(song: PreparedSong, streams: [[ScheduledEvent]]) throws {
        let raws: [RawMIDIEvent] = streams.flatMap {
            $0.compactMap {
                if case .voice(let raw) = $0.input { return raw }
                return nil
            }
        }
        let tracker = try scanTracker(raws, routing: routing)
        let empty = LoopApply(events: [], calls: [])
        engine.loadSong(
            SequencerSong(
                prepared: song, streams: streams,
                loopApplies: song.segments.map { _ in [empty] },
                loopNeedsPacing: song.segments.map { _ in false },
                lyrics: song.segments.map { _ in [] }
            ),
            backends: [backend],
            engines: [hwEngine(portCount: backend.supportedPortCount)],
            tracker: tracker
        )
    }

    @discardableResult
    func advance(_ frames: Int) -> TransportUpdate {
        engine.advance(
            frameCount: frames, clock: clock, router: routing,
            renderBlock: { _, _, _ in -90 }  // no AVAudioSourceNode anywhere
        )
    }

    /// Scheduled event frames in arrival order (via the exact inverse).
    func scheduledFrames() -> [Int64] {
        backend.scheduled.flatMap { batch in
            batch.events.map { _ in clock.outputFrame(forHostTime: batch.hostTime) }
        }
    }
}

@Suite(.serialized) struct HardwareClockMockTests {
    @Test func scheduledSendsCarryExactSubBlockHostTime() throws {
        let rig = HWRig(routing: makeRouting())
        let song = makeSong(endTick: 400)
        try rig.load(
            song: song,
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 100,
                        input: .voice(voice(.noteOff, tick: 100, channel: 0, data1: 60))
                    ),
                    ScheduledEvent(
                        tick: 200,
                        input: .voice(voice(.noteOn, tick: 200, channel: 0, data1: 64, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 300,
                        input: .voice(voice(.noteOff, tick: 300, channel: 0, data1: 64))
                    ),
                ]
            ]
        )
        var update = rig.advance(512)
        var guards = 0
        while !update.reachedEnd, guards < 60 {
            update = rig.advance(512)
            guards += 1
        }
        #expect(update.reachedEnd)
        #expect(rig.backend.plainSends.isEmpty)  // everything scheduled
        #expect(rig.backend.scheduled.count == 4)  // one cut per event
        #expect(rig.scheduledFrames() == [0, 100, 200, 300])  // exact ticks
        for batch in rig.backend.scheduled {
            #expect(batch.events.count == 1)
            #expect(batch.events[0].sampleOffset == 0)  // §7.2 restarts
        }
        if case .noteOn(let note, _) = rig.backend.scheduled[0].events[0].event {
            #expect(note == 60)
        } else {
            Issue.record("first batch must be the C4 note-on")
        }
        print("E25 hw frames=\(rig.scheduledFrames())")
    }

    @Test func latencyCompensationShiftsHostTimeNotSchedule() throws {
        func run(latency: Double) throws -> (frames: [Int64], ticks: [UInt64]) {
            let rig = HWRig(routing: makeRouting(), latencySeconds: latency)
            try rig.load(
                song: makeSong(endTick: 400),
                streams: [
                    [
                        ScheduledEvent(
                            tick: 0,
                            input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                        ),
                        ScheduledEvent(
                            tick: 100,
                            input: .voice(voice(.noteOff, tick: 100, channel: 0, data1: 60))
                        ),
                    ]
                ]
            )
            var update = rig.advance(512)
            var guards = 0
            while !update.reachedEnd, guards < 60 {
                update = rig.advance(512)
                guards += 1
            }
            return (
                rig.scheduledFrames(),
                rig.backend.scheduled.map(\.hostTime)
            )
        }
        let plain = try run(latency: 0)
        let late = try run(latency: 0.01)  // 480 frames @48kHz
        #expect(plain.frames == [0, 100] && late.frames == [0, 100])
        #expect(plain.ticks.count == 2 && late.ticks.count == 2)
        // 10 ms of latency pulls every hostTime earlier by 480 × 1000 ticks.
        #expect(plain.ticks[0] - late.ticks[0] == 480_000)
        #expect(plain.ticks[1] - late.ticks[1] == 480_000)
        print("E25 hw latency shift=\(plain.ticks[0] - late.ticks[0])")
    }

    @Test func slowerTempoMovesScheduling() throws {
        // 60 bpm (mpq 1,000,000): 1 tick = 2 frames; hostTime tracks.
        let mpqRaw = RawMIDIEvent(
            tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x51, data2: 0,
            payload: .inlineValue(value: 1_000_000, length: 3)
        )
        let tempoMap = TempoMap(
            events: [MergedEvent(event: mpqRaw, track: 0, priority: 0)],
            division: .ppq(24000), endTick: 400
        )
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: makeRouting(), standards: [.gm1],
            arena: PayloadArena(), endTick: 400
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: 400, tempoMap: tempoMap,
            loop: .disabled, loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let song = PreparedSong(
            segments: [segment], mode: .concatenate, totalSeconds: segment.durationSeconds
        )
        let rig = HWRig(routing: makeRouting())
        try rig.load(
            song: song,
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 100,
                        input: .voice(voice(.noteOff, tick: 100, channel: 0, data1: 60))
                    ),
                ]
            ]
        )
        var update = rig.advance(512)
        var guards = 0
        while !update.reachedEnd, guards < 60 {
            update = rig.advance(512)
            guards += 1
        }
        #expect(rig.scheduledFrames() == [0, 200])
        #expect(rig.backend.plainSends.isEmpty)
        print("E25 hw 60bpm frames=\(rig.scheduledFrames())")
    }

    @Test func multiPortRawSysExAndNotes() throws {
        let routing = PortRouting.build(
            sourcePortCount: 2, sourceStandards: [.gm1, .gm1],
            backends: [4], policy: .fold
        )
        let rig = HWRig(routing: routing)
        var arena = PayloadArena()
        let bytes: [UInt8] = [0xF0, 0x7E, 0x7F, 0x06, 0x01, 0xF7]
        let handle = SysExHandle(slice: arena.append(bytes))
        let p1On = RawMIDIEvent(
            tick: 25, kind: .noteOn, channel: 3, port: 1, data1: 67, data2: 80,
            payload: .inlineValue(value: 0, length: 0)
        )
        let p1Off = RawMIDIEvent(
            tick: 75, kind: .noteOff, channel: 3, port: 1, data1: 67, data2: 0,
            payload: .inlineValue(value: 0, length: 0)
        )
        try rig.load(
            song: makeSong(endTick: 400),
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(tick: 25, input: .voice(p1On)),
                    ScheduledEvent(tick: 50, input: .sysExRaw(port: 0, handle: handle)),
                    ScheduledEvent(tick: 75, input: .voice(p1Off)),
                    ScheduledEvent(
                        tick: 100,
                        input: .voice(voice(.noteOff, tick: 100, channel: 0, data1: 60))
                    ),
                ]
            ]
        )
        var update = rig.advance(512)
        var guards = 0
        while !update.reachedEnd, guards < 60 {
            update = rig.advance(512)
            guards += 1
        }
        #expect(rig.backend.plainSends.isEmpty)
        #expect(rig.scheduledFrames() == [0, 25, 50, 75, 100])
        let sysex = rig.backend.scheduled[2].events
        #expect(sysex.count == 1)  // fan-out: one per dest port
        #expect(sysex[0].port == 0 && sysex[0].channel == 0)
        #expect(sysex[0].event == .sysEx(handle))
        #expect(rig.backend.scheduled[1].events[0].port == 1)  // port 1 intact
        #expect(rig.backend.scheduled[1].events[0].channel == 3)
        print("E25 hw multiport frames=\(rig.scheduledFrames())")
    }

    @Test func resetAndSilenceCallsReachHardware() throws {
        let rig = HWRig(routing: makeRouting())
        var arena = PayloadArena()
        let slice = arena.append([0xF0, 0xF7] as [UInt8])
        try rig.load(
            song: makeSong(endTick: 400),
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 10,
                        input: .sysEx(
                            port: 0, decoded: .reset(.gs), handle: SysExHandle(slice: slice)
                        )
                    ),
                    ScheduledEvent(
                        tick: 20,
                        input: .voice(voice(.noteOff, tick: 20, channel: 0, data1: 60))
                    ),
                ]
            ]
        )
        var update = rig.advance(512)
        var guards = 0
        while !update.reachedEnd, guards < 60 {
            update = rig.advance(512)
            guards += 1
        }
        // Reset runs as an immediate control-rate call (not a scheduled send).
        #expect(rig.backend.resets.count == 1)
        #expect(rig.backend.resets[0].port == 0)
        #expect(rig.backend.resets[0].standard == .gs)
        // ...while its 16 per-channel drum flags ride the tick-10 cut.
        let cutFrames = rig.backend.scheduled.map {
            rig.clock.outputFrame(forHostTime: $0.hostTime)
        }
        #expect(cutFrames == [0, 10, 20])
        #expect(rig.backend.scheduled.count == 3)
        let drumBatch = rig.backend.scheduled[1].events
        #expect(drumBatch.count == 16)
        for (channel, timed) in drumBatch.enumerated() {
            #expect(timed.port == 0 && timed.channel == UInt8(channel))
            // GS reset: Ch10 (index 9) is the drum channel, rest melodic.
            #expect(timed.event == .setDrumChannel(channel == 9))
        }
        rig.backend.allNotesOff(port: 0)
        rig.backend.allSoundOff(port: nil)
        #expect(rig.backend.notesOff == [0])
        #expect(rig.backend.soundOff.count == 1 && rig.backend.soundOff[0] == nil)
        print("E25 hw resets=\(rig.backend.resets.count)")
    }

    @Test func oddWindowsDeliverRightEdgeOnce() throws {
        // §9.2 clock bullet, hardware flavor: windows 3/5/2; events at abs
        // frames 3 and 8 each appear once at the next block's cut.
        let rig = HWRig(routing: makeRouting())
        try rig.load(
            song: makeSong(endTick: 400),
            streams: [
                [
                    ScheduledEvent(
                        tick: 3,
                        input: .voice(voice(.noteOn, tick: 3, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 8, input: .voice(voice(.noteOff, tick: 8, channel: 0, data1: 60))
                    ),
                ]
            ]
        )
        _ = rig.advance(3)  // [0,3): right-edge 3 stays out
        #expect(rig.backend.scheduled.isEmpty)
        _ = rig.advance(5)  // [3,8): 3 lands at the cut; 8 stays out
        #expect(rig.scheduledFrames() == [3])
        _ = rig.advance(2)  // [8,10): 8 lands at the cut
        #expect(rig.scheduledFrames() == [3, 8])
        #expect(rig.backend.plainSends.isEmpty)
        print("E25 hw edges=\(rig.scheduledFrames())")
    }

    @Test func plainSendFallbackWithoutHostClock() throws {
        // Hardware backend + a clock with no host timebase: plain send (the
        // documented E25 fallback; Phase 2 always pairs the two).
        let backend = MockHardwareBackend()
        let clock = OfflineClock(sampleRate: 48_000)
        let routing = makeRouting()
        let engine = SequencerEngine(
            onLyric: { _, _ in }, onDisplay: { _ in },
            onDiagnostic: { _, _ in }, onTelemetry: { _ in }
        )
        let note = voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
        let off = voice(.noteOff, tick: 100, channel: 0, data1: 60)
        let tracker = try scanTracker([note, off], routing: routing)
        let empty = LoopApply(events: [], calls: [])
        let song = makeSong(endTick: 400)
        engine.loadSong(
            SequencerSong(
                prepared: song,
                streams: [
                    [
                        ScheduledEvent(tick: 0, input: .voice(note)),
                        ScheduledEvent(tick: 100, input: .voice(off)),
                    ]
                ],
                loopApplies: song.segments.map { _ in [empty] },
                loopNeedsPacing: song.segments.map { _ in false },
                lyrics: song.segments.map { _ in [] }
            ),
            backends: [backend],
            engines: [hwEngine(portCount: 4)],
            tracker: tracker
        )
        _ = engine.advance(
            frameCount: 512, clock: clock, router: routing,
            renderBlock: { _, _, _ in -90 }
        )
        #expect(backend.scheduled.isEmpty)
        #expect(backend.plainSends.count == 2)  // on + off, unscheduled
        #expect(backend.plainSends[0].count == 1)
        #expect(backend.plainSends[1].count == 1)
        print("E25 hw fallback plain=\(backend.plainSends.count)")
    }
}
