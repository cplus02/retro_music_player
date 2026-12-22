// SPDX-License-Identifier: GPL-3.0-or-later
// P1-5: exclusive-render gate safety regressions.
//
// The previous timeout path (~200 ms) posted a renderGateTimeout and then
// ran the gated body UNSYNCHRONIZED. That raced any in-flight render block
// and wrote the RT-owned diagnostic SPSC ring (NotificationRing, sole
// producer = render thread) from the control thread. These tests pin the
// replacement contract:
// - bounded entry throws (busy/timedOut) and NEVER runs its body on failure;
// - the legacy non-throwing entry blocks until acquired, never early;
// - a waiting writer is announced so the next render entry stays silent
//   (no starvation under a continuous render loop);
// - the timeout diagnostic is posted by the next acquired render block
//   (render thread), not by the timed-out control thread.

import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Synchronization
import Testing

private struct GateBodyProbeError: Error {}

/// Backend whose first armed render blocks (holding the gate) until the
/// test releases it, so gate contention is deterministic — no sleeps.
private final class GateBlockingBackend: AudioSynthBackend, @unchecked Sendable {
    let id = "gate-blocking"
    let displayName = "GateBlocking"
    let supportedPortCount = 1
    let capabilities: BackendCapabilities = [.presetSelection, .masterVolume]
    var sampleRate = 48_000.0

    /// One-shot: only the first render after arming blocks.
    let holdNextRender = Atomic<Bool>(true)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let renderCountBox = Atomic<Int>(0)

    var renderCountValue: Int { renderCountBox.load(ordering: .acquiring) }

    func configure(sampleRate: Double) throws { self.sampleRate = sampleRate }
    func reset(port: UInt8, standard: MIDIStandard) {}
    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {}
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
        _ = renderCountBox.add(1, ordering: .relaxed)
        if holdNextRender.compareExchange(
            expected: true, desired: false,
            successOrdering: .acquiring, failureOrdering: .relaxed
        ).exchanged {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        for i in 0..<frameCount {
            left[i] = 0
            right[i] = 0
        }
    }
}

@Suite("P1-5 ExclusiveRenderGate", .serialized)
struct ExclusiveRenderGateTests {
    private func makeBlockingCore(backend: GateBlockingBackend) throws -> EngineRenderCore {
        let core = EngineRenderCore()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        return core
    }

    private func makeToneCore(tone: TestToneBackend) throws -> EngineRenderCore {
        let core = EngineRenderCore()
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [tone]
        core.loadSongStopped(
            payload.song, backends: [tone], engines: payload.engines,
            tracker: payload.tracker, router: routing)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        return core
    }

    /// Starts one render on a thread; its first backend render blocks until
    /// the test signals the backend release semaphore. Returns the
    /// completion semaphore and the thread.
    private func startBlockedRender(
        _ core: EngineRenderCore
    ) -> (done: DispatchSemaphore, thread: Thread) {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            _ = renderBlock(core)
            done.signal()
        }
        return (done, thread)
    }

    @Test("bounded busy/timedOut never run the body; timeout diagnostic deferred to RT")
    func boundedFailureNeverRunsBody() throws {
        let backend = GateBlockingBackend()
        let core = try makeBlockingCore(backend: backend)
        let (rtDone, rtThread) = startBlockedRender(core)
        rtThread.start()
        #expect(backend.entered.wait(timeout: .now() + 5) == .success)

        var bodyRan = false
        do {
            _ = try core.withExclusiveRender(timeout: 0) { bodyRan = true; return 1 }
            Issue.record("expected ExclusiveRenderError.busy")
        } catch {
            #expect(error as? ExclusiveRenderError == .busy)
        }
        #expect(!bodyRan)

        do {
            _ = try core.withExclusiveRender(timeout: 0.05) { bodyRan = true; return 1 }
            Issue.record("expected ExclusiveRenderError.timedOut")
        } catch {
            #expect(error as? ExclusiveRenderError == .timedOut)
        }
        #expect(!bodyRan)

        // The timed-out control thread must NOT have written the RT ring:
        // no gate-timeout diagnostic exists until a render block acquires.
        let before = core.drainDiagnostics()
        #expect(!before.contains { $0.code == .renderGateTimeout })

        backend.release.signal()
        #expect(rtDone.wait(timeout: .now() + 5) == .success)
        let rendersAfterBlocked = backend.renderCountValue

        // Next acquired block posts it (render-thread producer).
        _ = renderBlock(core)
        let after = core.drainDiagnostics()
        #expect(after.contains { $0.code == .renderGateTimeout })
        #expect(backend.renderCountValue > rendersAfterBlocked)
    }

    @Test("legacy entry blocks until the in-flight block finishes, never runs early")
    func legacyEntryWaitsForInFlightBlock() throws {
        let backend = GateBlockingBackend()
        let core = try makeBlockingCore(backend: backend)
        let (rtDone, rtThread) = startBlockedRender(core)
        rtThread.start()
        #expect(backend.entered.wait(timeout: .now() + 5) == .success)

        let bodyEntered = DispatchSemaphore(value: 0)
        let bodyRelease = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        let writer = Thread {
            core.withExclusiveRender {
                bodyEntered.signal()
                _ = bodyRelease.wait(timeout: .now() + 10)
            }
            writerDone.signal()
        }
        writer.start()
        // Gate is held by the blocked block: the body cannot have entered.
        #expect(bodyEntered.wait(timeout: .now() + 0.15) == .timedOut)

        backend.release.signal()
        #expect(bodyEntered.wait(timeout: .now() + 5) == .success)
        bodyRelease.signal()
        #expect(writerDone.wait(timeout: .now() + 5) == .success)
        #expect(rtDone.wait(timeout: .now() + 5) == .success)
    }

    @Test("waiting writer is not starved by a continuous render loop")
    func waitingWriterBeatsRenderLoop() throws {
        let tone = TestToneBackend()
        let core = try makeToneCore(tone: tone)
        _ = renderBlock(core)

        let stop = Atomic<Bool>(false)
        let loopDone = DispatchSemaphore(value: 0)
        let loop = Thread {
            while !stop.load(ordering: .acquiring) {
                _ = renderBlock(core)
                Thread.sleep(forTimeInterval: 0.00005)
            }
            loopDone.signal()
        }
        loop.start()

        let entered = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        let writer = Thread {
            core.withExclusiveRender {
                entered.signal()
                _ = releaseWriter.wait(timeout: .now() + 10)
            }
            writerDone.signal()
        }
        writer.start()
        // Despite the loop hammering render entries, the announced writer
        // must acquire promptly (next RT entry stays silent for it).
        #expect(entered.wait(timeout: .now() + 5) == .success)

        let frozen = tone.renderCount
        let buf = renderBlock(core)
        #expect(tone.renderCount == frozen)
        #expect(buf.l.allSatisfy { $0 == 0 } && buf.r.allSatisfy { $0 == 0 })

        releaseWriter.signal()
        #expect(writerDone.wait(timeout: .now() + 5) == .success)
        stop.store(true, ordering: .releasing)
        #expect(loopDone.wait(timeout: .now() + 5) == .success)
    }

    @Test("bounded entry runs body on success and rethrows body errors, gate released")
    func boundedSuccessAndRethrow() throws {
        let core = EngineRenderCore()
        let value = try core.withExclusiveRender(timeout: 1) { 42 }
        #expect(value == 42)

        do {
            _ = try core.withExclusiveRender(timeout: 1, { () throws -> Int in throw GateBodyProbeError() })
            Issue.record("expected GateBodyProbeError")
        } catch {
            #expect(error is GateBodyProbeError)
        }
        // Gate was released even though the body threw.
        let again = try core.withExclusiveRender(timeout: 0) { 7 }
        #expect(again == 7)
    }
}
