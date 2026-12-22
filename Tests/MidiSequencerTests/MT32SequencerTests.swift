// SPDX-License-Identifier: GPL-3.0-or-later
// E23: E13-level MT32 dispatch — sysExRaw streams must reach the backend
// pacer (bisects E19 stream-building from E13/E09/backend delivery), and
// loop-fold freezes mute only post-freeze frames (pre-fold audio kept).

import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

@Suite(.serialized) struct MT32SequencerTests {
    @Test func sysExRawStreamReachesBackend() throws {
        let fake = MT32FakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        var arena = PayloadArena()
        // DT1 framer (local: MidiCompatTests helpers are target-private).
        var dt1: [UInt8] = [
            0xF0, 0x41, 0x10, 0x16, 0x12, 0x03, 0x00, 0x00, 0xAA, 0xBB,
        ]
        dt1.append(SysExDecoder.rolandChecksum(of: dt1[5...]))
        dt1.append(0xF7)
        let handle = SysExHandle(slice: arena.append(dt1))
        backend.setActiveArena(arena)
        let compat = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: 100)
        let routing = makeRouting()
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: routing, standards: [.mt32],
            arena: PayloadArena(), endTick: 100
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: 100, tempoMap: tempoMap,
            loop: .disabled, loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let song = PreparedSong(
            segments: [segment], mode: .concatenate,
            totalSeconds: tempoMap.durationSeconds
        )
        let note = RawMIDIEvent(
            tick: 10, kind: .noteOn, channel: 0, port: 0, data1: 60,
            data2: 90, payload: .inlineValue(value: 0, length: 0)
        )
        let streams: [[ScheduledEvent]] = [
            [
                ScheduledEvent(tick: 0, input: .sysExRaw(port: 0, handle: handle)),
                ScheduledEvent(tick: 10, input: .voice(note)),
            ]
        ]
        let tracker = try scanTracker([note], routing: routing)
        let empty = LoopApply(events: [], calls: [])
        let seq = SequencerEngine(
            onLyric: { _, _ in }, onDisplay: { _ in },
            onDiagnostic: { _, _ in }, onTelemetry: { _ in }
        )
        seq.loadSong(
            SequencerSong(
                prepared: song, streams: streams, loopApplies: [[empty]],
                loopNeedsPacing: [false], lyrics: [[]]
            ),
            backends: [backend], engines: [compat], tracker: tracker
        )
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        let clock = OfflineClock(sampleRate: 48_000)
        for _ in 0..<4 {
            _ = seq.advance(
                frameCount: 512, clock: clock, router: routing,
                renderBlock: { n, _, _ in
                    left.withUnsafeMutableBufferPointer { lp in
                        right.withUnsafeMutableBufferPointer { rp in
                            backend.render(
                                left: lp.baseAddress!, right: rp.baseAddress!,
                                frameCount: n
                            )
                        }
                    }
                    return -20
                }
            )
        }
        print("E23 bisect sysex=\(fake.sysex.count) messages=\(fake.messages.count)")
        #expect(fake.sysex.count == 1)
        #expect(fake.sysex.first?.bytes == dt1)
        #expect(fake.messages.contains { $0.packed == 0x5A_3C_90 })
    }

    @Test func foldFreezeMutesOnlyPostFreezeFrames() throws {
        // Review fix (d-ii): a fold freezing mid-block must keep the valid
        // pre-fold audio and mute only [muteFromFrame, blockEnd). 1 frame =
        // 1 tick here, so the fold lands at an exact known offset.
        let fake = MT32FakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        backend.setActiveArena(PayloadArena())
        let compat = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: 2000)
        let routing = makeRouting()
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: routing, standards: [.mt32],
            arena: PayloadArena(), endTick: 2000
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: 2000, tempoMap: tempoMap,
            loop: LoopRange(startTick: 0, endTick: 600, enabled: true),
            loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let song = PreparedSong(
            segments: [segment], mode: .concatenate,
            totalSeconds: tempoMap.durationSeconds
        )
        let on = voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
        let off = voice(.noteOff, tick: 1900, channel: 0, data1: 60)
        let streams: [[ScheduledEvent]] = [
            [
                ScheduledEvent(tick: 0, input: .voice(on)),
                ScheduledEvent(tick: 1900, input: .voice(off)),
            ]
        ]
        let tracker = try scanTracker([on, off], routing: routing)
        // Non-empty fold target (fresh live): the fold MUST freeze.
        let fold = LoopApply(
            events: [], calls: [],
            pacingRestore: PacingRestorePlan(
                writes: [
                    MT32TargetWrite(device: 0x10, address: 0x030000, data: [1])
                ],
                chaseShorts: [])
        )
        let core = EngineRenderCore(sampleRate: 48_000)
        core.loadSongStopped(
            SequencerSong(
                prepared: song, streams: streams, loopApplies: [[fold]],
                loopNeedsPacing: [true], lyrics: [[]]
            ),
            backends: [backend], engines: [compat], tracker: tracker,
            router: routing
        )
        _ = core.commands.post(.loopMode(.infinite), generation: 0, timeout: 5)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        func pump() -> TransportUpdate? {
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    core.render(
                        intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                        frameCount: 512
                    )
                }
            }
        }
        _ = pump()  // [0, 512): note fires, loop armed
        let frozen = pump()  // [512, 1024): fold at frame 600 (offset 88)
        #expect(frozen?.awaitingPacing == true)
        #expect(frozen?.muteFromFrame == 88)
        var pre: Float = 0
        for i in 0..<88 { pre += left[i] * left[i] + right[i] * right[i] }
        #expect((pre / Float(88 * 2)).squareRoot() > 0.05)  // pre-fold kept
        // Post-freeze: the limiter's lookahead smears up to latencyFrames
        // of pre-fold audio forward; past that line the mute reads exact 0.
        let settle = 88 + core.limiterLatencyFrames
        #expect(settle < 512)
        var post: Float = 0
        for i in settle..<512 { post += abs(left[i]) + abs(right[i]) }
        #expect(post == 0)  // frozen frames exactly muted
        print("E23 fold-mute pre=\(pre) post=\(post) latency=\(core.limiterLatencyFrames)")
        // Resume: the fold performs (cursor wraps) and audio returns.
        _ = core.commands.post(.resumeFromPacing, generation: 0, timeout: 5)
        let resumed = pump()
        #expect(resumed?.awaitingPacing == false)
        #expect((resumed?.position.tick ?? 9999) < 1024)  // wrapped, not past
        var tail: Float = 0
        for i in 0..<512 { tail += left[i] * left[i] + right[i] * right[i] }
        #expect((tail / Float(512 * 2)).squareRoot() > 0.05)
    }

    @Test func foldFreezeIDsAdvanceAndIgnoreStaleFoldResume() throws {
        // Regression: consecutive MT-32 fold freezes must emit strictly
        // increasing `pacingFreezeID` values so the telemetry poller never
        // misses a back-to-back freeze, and a stale `.resumeFoldPacing` for
        // an older freeze must never unfreeze a newer fold.
        let fake = MT32FakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        var arena = PayloadArena()
        // Body DT1 at tick 100 dirties address 0x040000 on every loop round so
        // every fold has a non-empty diff and freezes for pacing.
        var bodyDT1: [UInt8] = [
            0xF0, 0x41, 0x10, 0x16, 0x12, 0x04, 0x00, 0x00, 0x22, 0x33,
        ]
        bodyDT1.append(SysExDecoder.rolandChecksum(of: bodyDT1[5...]))
        bodyDT1.append(0xF7)
        let bodyHandle = SysExHandle(slice: arena.append(bodyDT1))
        backend.setActiveArena(arena)
        let compat = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: 2000)
        let routing = makeRouting()
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: routing, standards: [.mt32],
            arena: PayloadArena(), endTick: 2000
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: 2000, tempoMap: tempoMap,
            loop: LoopRange(startTick: 0, endTick: 600, enabled: true),
            loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let song = PreparedSong(
            segments: [segment], mode: .concatenate,
            totalSeconds: tempoMap.durationSeconds
        )
        let on = voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90)
        let off = voice(.noteOff, tick: 1900, channel: 0, data1: 60)
        let streams: [[ScheduledEvent]] = [
            [
                ScheduledEvent(tick: 0, input: .voice(on)),
                ScheduledEvent(tick: 100, input: .sysExRaw(port: 0, handle: bodyHandle)),
                ScheduledEvent(tick: 1900, input: .voice(off)),
            ]
        ]
        let tracker = try scanTracker([on, off], routing: routing)
        let fold = LoopApply(
            events: [], calls: [],
            pacingRestore: PacingRestorePlan(
                writes: [MT32TargetWrite(device: 0x10, address: 0x030000, data: [1])],
                chaseShorts: [])
        )
        let core = EngineRenderCore(sampleRate: 48_000)
        core.loadSongStopped(
            SequencerSong(
                prepared: song, streams: streams, loopApplies: [[fold]],
                loopNeedsPacing: [true], lyrics: [[]]
            ),
            backends: [backend], engines: [compat], tracker: tracker,
            router: routing
        )
        _ = core.commands.post(.loopMode(.infinite), generation: 0, timeout: 5)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        func pump() -> TransportUpdate? {
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    core.render(
                        intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                        frameCount: 512
                    )
                }
            }
        }
        // First fold freezes at frame 600 (second block).
        _ = pump()
        let firstFreeze = pump()
        #expect(firstFreeze?.awaitingPacing == true)
        let firstID = firstFreeze?.pacingFreezeID ?? 0
        #expect(firstID > 0)
        // Drain fold #1 diff, resume with `firstID`, then pump until fold #2 freezes.
        while backend.isDiffActive || backend.pacingPendingCount > 0 { _ = pump() }
        _ = core.commands.post(.resumeFoldPacing(freezeID: firstID), generation: 0, timeout: 5)
        var secondFreeze: TransportUpdate?
        for _ in 0..<64 {
            let u = pump()
            if u?.awaitingPacing == true {
                secondFreeze = u
                break
            }
        }
        #expect(secondFreeze?.awaitingPacing == true)
        let secondID = secondFreeze?.pacingFreezeID ?? 0
        #expect(secondID > firstID)
        // A stale resume carrying `firstID` must NOT unfreeze `secondID`.
        _ = core.commands.post(.resumeFoldPacing(freezeID: firstID), generation: 0, timeout: 5)
        let stillFrozen = pump()
        #expect(stillFrozen?.awaitingPacing == true)
        #expect(stillFrozen?.pacingFreezeID == secondID)
        // The matching `secondID` unfreezes cleanly.
        _ = core.commands.post(.resumeFoldPacing(freezeID: secondID), generation: 0, timeout: 5)
        let unfrozen = pump()
        #expect(unfrozen?.awaitingPacing == false)
        #expect(unfrozen?.pacingFreezeID == 0)
    }

    /// Seek with a large MT-32 diff (the control-version-switch shape that
    /// used to take ~2.5 s of wire time): the position jumps immediately,
    /// the diff drains through the pacer at wire rate (sample-counted, so
    /// deterministic under pumped blocks), and chase shorts + stream
    /// notes queued behind it are released only after the diff lands.
    @Test func seekDiffDrainsBeforeChaseShorts() throws {
        let fake = MT32FakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        let compat = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: 4800)
        let routing = makeRouting()
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: routing, standards: [.mt32],
            arena: PayloadArena(), endTick: 4800
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: 4800, tempoMap: tempoMap,
            loop: .disabled, loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let song = PreparedSong(
            segments: [segment], mode: .concatenate,
            totalSeconds: tempoMap.durationSeconds
        )
        let note = voice(.noteOn, tick: 2400, channel: 0, data1: 60, data2: 90)
        let off = voice(.noteOff, tick: 4700, channel: 0, data1: 60)
        let streams: [[ScheduledEvent]] = [
            [
                ScheduledEvent(tick: 2400, input: .voice(note)),
                ScheduledEvent(tick: 4700, input: .voice(off)),
            ]
        ]
        let tracker = try scanTracker([note, off], routing: routing)
        let empty = LoopApply(events: [], calls: [])
        let seq = SequencerEngine(
            onLyric: { _, _ in }, onDisplay: { _ in },
            onDiagnostic: { _, _ in }, onTelemetry: { _ in }
        )
        seq.loadSong(
            SequencerSong(
                prepared: song, streams: streams, loopApplies: [[empty]],
                loopNeedsPacing: [false], lyrics: [[]]
            ),
            backends: [backend], engines: [compat], tracker: tracker
        )
        // Control-version-scale diff: 32 writes x 256 bytes (~8 KB of wire
        // time, the size that froze playback for ~2.5 s on real hardware).
        var writes: [MT32TargetWrite] = []
        for index in 0..<32 {
            writes.append(
                MT32TargetWrite(
                    device: 0x10, address: UInt32(0x030000 + index * 256),
                    data: [UInt8](repeating: 0x5A, count: 256)))
        }
        let chase: [MT32ChaseShort] = [
            MT32ChaseShort(status: 0xB0, data1: 7, data2: 90),  // CC7 ch0
            MT32ChaseShort(status: 0xC0, data1: 12, data2: 0),  // program ch0
        ]
        seq.applySeek(
            SeekPackage(
                engines: [compat],
                applies: [(events: [], calls: [])],
                pacingRestores: [PacingRestorePlan(writes: writes, chaseShorts: chase)],
                segment: 0, eventIndex: 0,
                songSeconds: Double(2400) / 24000 * 0.5, tick: 2400
            ))
        // The seek lands immediately and the diff is queued, not dumped.
        #expect(backend.isDiffActive)
        // (Pacer pending fills on the first render feed; the diff is
        // already active and position has jumped — asserted below.)
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        let clock = OfflineClock(sampleRate: 48_000)
        func pump() -> TransportUpdate {
            seq.advance(
                frameCount: 512, clock: clock, router: routing,
                renderBlock: { n, _, _ in
                    left.withUnsafeMutableBufferPointer { lp in
                        right.withUnsafeMutableBufferPointer { rp in
                            backend.render(
                                left: lp.baseAddress!, right: rp.baseAddress!,
                                frameCount: n
                            )
                        }
                    }
                    return -20
                }
            )
        }
        let first = pump()
        #expect(first.position.tick >= 2400)
        #expect(fake.sysex.count < writes.count)  // paced, not dumped at once
        var blocks = 0
        while (backend.isDiffActive || backend.pacingPendingCount > 0) && blocks < 2000 {
            _ = pump()
            blocks += 1
        }
        // A muted seek must not spend seconds replaying physical wire gaps.
        #expect(blocks < 16)
        #expect(!backend.isDiffActive)
        let lastSysexFrame = fake.sysex.last?.frame ?? -1
        #expect(fake.sysex.count == writes.count)
        // Chase shorts arrive only after the diff has landed.
        let cc7 = fake.messages.first { $0.packed == 0x5A07B0 }
        let pc = fake.messages.first { $0.packed == 0x000CC0 }
        #expect(cc7 != nil)
        #expect(pc != nil)
        #expect((cc7?.frame ?? -1) >= lastSysexFrame)
        #expect((pc?.frame ?? -1) >= lastSysexFrame)
        // Stream notes issued during the drain are dropped, not sounded
        // with stale timbres ahead of the chase snapshot.
        #expect(fake.messages.first { $0.packed == 0x5A3C90 } == nil)
        print("E23 seek-diff blocks=\(blocks) sysex=\(fake.sysex.count)")
    }
}
