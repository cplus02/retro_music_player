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
            mt32Writes: [
                MT32TargetWrite(device: 0x10, address: 0x030000, data: [1])
            ]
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
}
