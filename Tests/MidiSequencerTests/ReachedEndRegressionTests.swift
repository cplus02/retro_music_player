// SPDX-License-Identifier: GPL-3.0-or-later
// P0 ended-sticky regression (E25 carryover): reachedEnd must survive late
// snapshot reads (the 30 Hz poller samples between renders), and every
// explicit state change (seek/replay/swap/unload) must clear it.

import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// Uses the bundle-internal E17 harness (commitPayload/run/renderBlock).

/// 8-tick song, no notes: EOT at tick 8, then the 150 ms silence tail.
/// Total ≈ 8 + 7200 frames (ppq 24000 @120bpm @48kHz = 1 frame/tick).
private func p0ShortPayload() throws -> (CommitSongPayload, PortRouting) {
    let routing = makeRouting()
    let song = makeSong(endTick: 8)
    let empty = LoopApply(events: [], calls: [])
    let tracker = try scanTracker([], routing: routing)
    return (
        CommitSongPayload(
            song: SequencerSong(
                prepared: song, streams: [[]], loopApplies: [[empty]],
                loopNeedsPacing: [false], lyrics: [[]]
            ),
            midiBackends: [], engines: [makeEngine()], tracker: tracker,
            router: routing
        ), routing
    )
}

private func p0Render(_ core: EngineRenderCore, frames: Int = 512) -> TransportUpdate? {
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    return left.withUnsafeMutableBufferPointer { lp in
        right.withUnsafeMutableBufferPointer { rp in
            core.render(
                intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                frameCount: frames
            )
        }
    }
}

private func p0DriveToEnd(_ core: EngineRenderCore, maxBlocks: Int = 60) -> TransportUpdate? {
    var update: TransportUpdate?
    var guards = 0
    while update?.reachedEnd != true, guards < maxBlocks {
        update = p0Render(core)
        guards += 1
    }
    return update?.reachedEnd == true ? update : nil
}

@Suite(.serialized) struct ReachedEndRegressionTests {
    @Test func lateSnapshotReadStaysEnded() throws {
        // Reviewer repro: 8-tick song to end, then MORE blocks without
        // reading returns — the latest snapshot must stay reachedEnd.
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        var (payload, routing) = try p0ShortPayload()
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        #expect(p0DriveToEnd(core) != nil)
        for _ in 0..<5 {
            _ = p0Render(core)  // late reader: never touches returns
        }
        let late = core.currentTransportUpdate()
        #expect(late.reachedEnd)
        #expect(late.position.songSeconds == payload.song.prepared.totalSeconds)
        #expect(!core.isPlaying)  // halted at end (tails ring, tap holds)
        print("P0 late snapshot reachedEnd=\(late.reachedEnd)")
    }

    @Test func stateChangesClearStickyEnd() throws {
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        var (payload, routing) = try p0ShortPayload()
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        #expect(p0DriveToEnd(core) != nil)
        #expect(core.currentTransportUpdate().reachedEnd)

        // (a) Seek clears immediately (position tracks the target).
        let package = SeekPackage(
            engines: [makeEngine()], applies: [(events: [], calls: [])],
            segment: 0, eventIndex: 0, songSeconds: 0, tick: 0
        )
        #expect(run(core, .seek(package: package, expectPacing: false)) == .done)
        var snap = core.currentTransportUpdate()
        #expect(!snap.reachedEnd)
        #expect(snap.position.songSeconds == 0 && snap.position.tick == 0)

        // (b) Replay re-ends cleanly (clear didn't break re-ending).
        #expect(run(core, .play) == .done)
        _ = p0Render(core)
        #expect(!core.currentTransportUpdate().reachedEnd)
        #expect(p0DriveToEnd(core) != nil)
        #expect(core.currentTransportUpdate().reachedEnd)

        // (c) Song swap clears (fresh song at zero).
        var (payload2, _) = try commitPayload(noteKey: 60)
        payload2.midiBackends = [backend]
        #expect(run(core, .commitSong(payload2)) == .songCommitted)
        snap = core.currentTransportUpdate()
        #expect(!snap.reachedEnd)
        #expect(snap.position.songSeconds == 0 && snap.position.tick == 0)

        // (d) Unload clears (no song, no end).
        #expect(run(core, .unload) == .done)
        snap = core.currentTransportUpdate()
        #expect(!snap.reachedEnd)
        print("P0 clears all ok")
    }

    @Test func supersededPacingSeeksReturnEachReservationOnce() throws {
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        let (payload, routing) = try p0ShortPayload()
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing)
        let package = SeekPackage(
            engines: [makeEngine()], applies: [(events: [], calls: [])],
            segment: 0, eventIndex: 0, songSeconds: 0, tick: 0)
        let seek = AudioCommand.seek(package: package, expectPacing: true)
        let first = try #require(core.commands.post(seek, generation: 1, timeout: 1))
        let second = try #require(core.commands.post(seek, generation: 1, timeout: 1))
        let unload = try #require(core.commands.post(.unload, generation: 2, timeout: 1))
        _ = p0Render(core)
        for sequence in [first, second, unload] {
            let ack = try #require(core.commands.tryReceiveCompletion())
            #expect(ack.sequence == sequence)
            #expect(ack.payload == (sequence == unload ? .done : .failed(3)))
        }
        #expect(core.commands.tryReceiveCompletion() == nil)
        try core.detachStoppedSong()
    }

    @Test func pacingSeekPublishesAppliedSequenceOnlyAfterRenderApplies() throws {
        // Regression (gate race): E19's pacing gate must not trust "drained"
        // until the render thread has actually consumed the .seek. The core
        // publishes the sequence of the applied pacing seek for that check.
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        var (payload, routing) = try p0ShortPayload()
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        let package = SeekPackage(
            engines: [makeEngine()], applies: [(events: [], calls: [])],
            segment: 0, eventIndex: 0, songSeconds: 0, tick: 0
        )
        #expect(run(core, .play) == .done)  // sequences start at 0: burn one
        let before = core.appliedSeekSequence
        let sequence = try #require(
            core.commands.post(
                .seek(package: package, expectPacing: true), generation: 0, timeout: 5))
        // Posted, but no render block has run yet: not applied.
        #expect(core.appliedSeekSequence == before)
        #expect(sequence > 0 && core.appliedSeekSequence < sequence)
        _ = p0Render(core)
        #expect(core.appliedSeekSequence >= sequence)
        // A non-pacing seek leaves it alone; resume completes the pending one.
        _ = core.commands.post(.resumeFromPacing, generation: 0, timeout: 5)
        _ = p0Render(core)
        #expect(core.commands.receiveCompletion(timeout: 5)?.payload == .done)
    }
}
