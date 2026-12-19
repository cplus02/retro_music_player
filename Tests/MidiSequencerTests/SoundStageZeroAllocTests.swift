// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06b: the master effect chain adds zero heap allocations on the render
// thread (playing, live setting changes, hard boundaries). Debug covers the C /
// class channels; run `swift test -c release --filter SoundStageZeroAllocTests`
// for the stdlib-inlined coverage (see RealtimeZeroAllocTests header).

import CRTAllocHook
import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

@Suite("P2-06b SoundStageZeroAlloc", .serialized)
struct SoundStageZeroAllocTests {
    private func makeCore(tone: TestToneBackend) throws -> EngineRenderCore {
        let core = EngineRenderCore()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [tone]
        core.loadSongStopped(
            payload.song, backends: [tone], engines: payload.engines,
            tracker: payload.tracker, router: routing)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        return core
    }

    /// Render one block with the hook armed; returns allocations counted.
    private func hooked(
        _ core: EngineRenderCore, _ l: inout [Float], _ r: inout [Float], frames: Int
    ) -> UInt64 {
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                RTAllocHook_begin()
                _ = core.render(
                    intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, frameCount: frames)
                return RTAllocHook_end()
            }
        }
    }

    @Test(
        "render with a live chain: playing, setting changes, EQ/space/width swaps = 0 allocations")
    func chainZeroAlloc() throws {
        let tone = TestToneBackend()
        let core = try makeCore(tone: tone)
        var l = [Float](repeating: 0, count: 512)
        var r = l
        let presets = SpacePreset.allCases
        var settings: [SoundStageRT] = []
        for i in 0..<64 {
            var s = SoundStageSettings(
                enabled: i % 13 != 0, space: .preset(presets[i % presets.count]),
                spaceAmount: Float(i % 9) / 8, seat: ListeningSeat.allCases[i % 3])
            s.stereoWidth = Float(i % 5) / 3
            s.eq.gainsDB = (0..<10).map { Float(((i + $0) % 7) - 3) * 3 }
            settings.append(s.resolved(sampleRate: 48_000, generation: UInt32(i)))
        }
        // Warm up off-hook (first-use snaps, lazy state).
        for i in 0..<64 {
            _ = core.commands.post(.setSoundStage(settings[i]), generation: 0, timeout: 5)
            _ = hooked(core, &l, &r, frames: 512)
            while core.commands.receiveCompletion(timeout: 0) != nil {}
        }
        var counted: UInt64 = 0
        for i in 0..<400 {
            // The command (post) is control-thread work: keep it outside the window.
            _ = core.commands.post(
                .setSoundStage(settings[i % settings.count]), generation: 0, timeout: 5)
            counted += hooked(core, &l, &r, frames: i % 3 == 0 ? 512 : 333)
            while core.commands.receiveCompletion(timeout: 0) != nil {}
        }
        print("[P2-06b] zero-alloc: 400 blocks with live setting changes: allocs=\(counted)")
        #expect(counted == 0)
    }

    @Test("seek hard boundaries allocate nothing in the chain")
    func boundaryZeroAlloc() throws {
        let stage = SoundStageSettings(
            enabled: true, space: .preset(.concertHall), spaceAmount: 0.8
        )
        .resolved(sampleRate: 48_000)
        func boundaryAllocs(withStage: Bool) throws -> UInt64 {
            let tone = TestToneBackend()
            let core = try makeCore(tone: tone)
            var l = [Float](repeating: 0, count: 512)
            var r = l
            if withStage {
                _ = core.commands.post(.setSoundStage(stage), generation: 0, timeout: 5)
            }
            for _ in 0..<40 { _ = hooked(core, &l, &r, frames: 512) }
            while core.commands.receiveCompletion(timeout: 0) != nil {}
            var counted: UInt64 = 0
            for round in 0..<20 {
                let pkg = SeekPackage(
                    engines: [makeEngine()], applies: [(events: [], calls: [])],
                    segment: 0, eventIndex: 0, songSeconds: 0.5, tick: 24_000)
                _ = core.commands.post(
                    .seek(package: pkg, expectPacing: false), generation: 0, timeout: 5)
                counted += hooked(core, &l, &r, frames: 512)
                while core.commands.receiveCompletion(timeout: 0) != nil {}
                for _ in 0..<8 { counted += hooked(core, &l, &r, frames: 512) }
                _ = round
            }
            return counted
        }
        // The seek itself may allocate in the sequencer (not the chain's concern):
        // compare against the identical run without the stage.
        let base = try boundaryAllocs(withStage: false)
        let staged = try boundaryAllocs(withStage: true)
        print(
            "[P2-06b] zero-alloc: 20 seek boundaries: baseline allocs=\(base), with stage=\(staged)"
        )
        #expect(staged <= base)
    }

    /// Batch-6 R1 deterministic gate regression: while the exclusive gate
    /// is held, `render` must return nil with digital silence and touch no
    /// backend; after release it resumes normal rendering.
    @Test func renderGateSilencesBlockWhileExclusiveHeld() throws {
        let tone = TestToneBackend()
        let core = try makeCore(tone: tone)
        var l = [Float](repeating: 1, count: 512)
        var r = l
        // Warm render: drains the .play command and starts the tone.
        _ = core.render(
            intoLeft: &l, intoRight: &r, frameCount: 512)
        let rendersBefore = tone.renderCount
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let holder = Thread {
            core.withExclusiveRender {
                entered.signal()
                release.wait()
            }
            done.signal()
        }
        holder.start()
        #expect(entered.wait(timeout: .now() + 5) == .success)
        l = [Float](repeating: 1, count: 512)
        r = l
        let gatedUpdate = l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                core.render(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, frameCount: 512)
            }
        }
        #expect(gatedUpdate == nil)
        #expect(l.allSatisfy { $0 == 0 } && r.allSatisfy { $0 == 0 })
        #expect(tone.renderCount == rendersBefore)
        release.signal()
        #expect(done.wait(timeout: .now() + 5) == .success)
        let resumedUpdate = l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                core.render(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, frameCount: 512)
            }
        }
        #expect(resumedUpdate != nil)
        #expect(tone.renderCount > rendersBefore)
    }
}
