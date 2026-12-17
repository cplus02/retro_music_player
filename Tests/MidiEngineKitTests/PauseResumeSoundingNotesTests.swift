// SPDX-License-Identifier: GPL-3.0-or-later
// Known bug 3/3: after pause -> play, notes that were still sounding at the
// pause point (long / sustained notes) stayed silent until the next note-on
// (measured energy ~1248 before pause, ~0.29 after resume). Pause now remembers
// the cut notes and resume re-strikes them (ENGINE_SPEC §7.4 chase).
//
// One test per sound-source module: play a long note, pause, resume, compare
// energy before the pause with energy after the resume, then make sure the
// note still ends (no stuck note) and that Stop leaves nothing ringing.
// Headless: the pump drives the real render core (same code as the device
// callback) and records every rendered block.

import Foundation
import MidiBackends
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Synchronization
import Testing

@testable import MidiEngineKit

// MARK: - Recording pump

private let blockFrames = 512
private let blockSeconds = Double(blockFrames) / 48_000

private final class EnergyLog: @unchecked Sendable {
    private let lock = NSLock()
    private var meanSquares: [Float] = []

    func append(_ value: Float) {
        lock.lock()
        meanSquares.append(value)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return meanSquares.count
    }

    /// Plain RMS (stereo mean) over blocks `from..<to`.
    func rms(from: Int, to: Int) -> Float {
        lock.lock()
        defer { lock.unlock() }
        let lo = max(0, from)
        let hi = min(meanSquares.count, to)
        guard hi > lo else { return 0 }
        var sum: Float = 0
        for i in lo..<hi { sum += meanSquares[i] }
        return (sum / Float(hi - lo)).squareRoot()
    }
}

private final class CapturePump: Sendable {
    private final class Flag: @unchecked Sendable {
        let running = Atomic<Bool>(true)
    }
    private let flag = Flag()
    private let task: Task<Void, Never>
    let log = EnergyLog()

    /// `sleepNanos` paces the pump: ~1 ms is ~10x real time (pure-CPU backends);
    /// streaming backends with their own worker thread want real time.
    init(_ engine: MIDIPlayerEngine, sleepNanos: UInt64 = 1_000_000) {
        let flag = flag
        let log = log
        task = Task {
            while flag.running.load(ordering: .relaxed) {
                let block = engine.testHooks.pumpCapturing(frames: blockFrames)
                var sum: Float = 0
                for i in 0..<blockFrames {
                    sum += block.left[i] * block.left[i] + block.right[i] * block.right[i]
                }
                log.append(sum / Float(blockFrames * 2))
                try? await Task.sleep(nanoseconds: sleepNanos)
            }
        }
    }

    func stop() async {
        flag.running.store(false, ordering: .relaxed)
        await task.value
    }

    /// Waits until `seconds` more audio has been rendered (fails the test on timeout).
    func advance(_ seconds: Double, wallTimeout: Double = 120) async throws {
        let target = log.count + Int((seconds / blockSeconds).rounded(.up))
        let deadline = Date().addingTimeInterval(wallTimeout)
        while log.count < target {
            if Date() > deadline { throw PauseResumeTimeout() }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

private struct PauseResumeTimeout: Error {}

// MARK: - Songs

/// One channel: a long note (`program`, `key`) from tick 0 to `offSeconds`,
/// song ends at `endSeconds`. Division 480, default tempo 120 -> 960 ticks/s.
private func longNoteSMF(
    program: UInt8, channel: UInt8 = 0, key: UInt8 = 60, velocity: UInt8 = 100,
    offSeconds: Double = 5, endSeconds: Double = 9, extra: [(tick: UInt32, bytes: [UInt8])] = []
) throws -> URL {
    let off = UInt32(offSeconds * 960)
    let end = UInt32(endSeconds * 960)
    var events: [(tick: UInt32, bytes: [UInt8])] = [
        (0, [0xC0 | channel, program]),
        (0, [0x90 | channel, key, velocity]),
        (off, [0x80 | channel, key, 0]),
        (end, [0xFF, 0x06, 0x03, 0x65, 0x6E, 0x64]),  // marker "end" pins the length
    ]
    events += extra
    let body = RuntimeSMF.track(events)
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "pause-long", ext: "mid")
}

// MARK: - Measurement

private struct PauseResumeMeasurement {
    var pre: Float  // 0.5 s before the pause
    var tail: Float  // 0.3 s ending 1.5 s into the pause (decayed release tails only)
    var post: Float  // 0.2...0.7 s after the resume
    var late: Float  // 1.6 s after the song's note-off (must be silent: no stuck note)
    var stopped: Float  // 2 s after Stop (must be silent)

    var summary: String {
        String(
            format: "pre %.5f  tail %.5f  post %.5f  late %.5f  stopped %.5f",
            pre, tail, post, late, stopped)
    }
}

/// play (1.2 s) -> pause (`pauseSeconds`) -> play -> ride past the note-off -> stop.
/// Song: note off at 5 s, so resume (at song time 1.2 s) + 4.8 s is 1.6 s after it.
private func measure(
    engine: MIDIPlayerEngine, url: URL, options: LoadOptions,
    pauseSeconds: Double = 1.5, sleepNanos: UInt64 = 1_000_000,
    requireBackend: BackendID? = nil,
    noteOff: (_ songSeconds: Double) -> Double = { _ in 5 }
) async throws -> PauseResumeMeasurement? {
    // The pump must already run during load: commit/handoff commands wait
    // for the render thread to apply them.
    let pump = CapturePump(engine, sleepNanos: sleepNanos)
    do {
        try await engine.load(url: url, options: options)
        if let requireBackend, await engine.liveBackendID() != requireBackend {
            await pump.stop()
            return nil
        }
        let length = await engine.currentSongMetadata()?.durationSeconds ?? 0
        Issue.record(Comment(rawValue: "song length \(length) s"), severity: .warning)
        try await engine.play()
        try await pump.advance(1.2)
        let preEnd = pump.log.count
        let pre = pump.log.rms(from: preEnd - 47, to: preEnd)

        try await engine.pause()
        try await pump.advance(pauseSeconds)
        let tailEnd = pump.log.count
        let tail = pump.log.rms(from: tailEnd - 28, to: tailEnd)

        try await engine.play()
        let resumeAt = pump.log.count
        try await pump.advance(0.7)
        let post = pump.log.rms(from: resumeAt + 19, to: resumeAt + 66)

        // The note ends at `noteOff` song seconds; the song is at ~1.9 s here.
        let songSeconds = await engine.currentSongMetadata()?.durationSeconds ?? 9
        try await pump.advance(max(0, noteOff(songSeconds) - 1.9) + 1.6)
        let lateEnd = pump.log.count
        let late = pump.log.rms(from: lateEnd - 28, to: lateEnd)

        try await engine.stop()
        try await pump.advance(2.0)
        let stoppedEnd = pump.log.count
        let stopped = pump.log.rms(from: stoppedEnd - 28, to: stoppedEnd)
        await pump.stop()
        return PauseResumeMeasurement(pre: pre, tail: tail, post: post, late: late, stopped: stopped)
    } catch {
        await pump.stop()
        throw error
    }
}

private func makeEngine() -> MIDIPlayerEngine {
    MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
        startAudio: false)
}

/// The held note resumes: clearly audible, comparable with the pre-pause
/// level, and silent again after its own note-off / after Stop.
private func expectResumed(_ measured: PauseResumeMeasurement?, backend: String) {
    guard let m = measured else {
        Issue.record(
            "\(backend) unavailable here (fell back to another engine), skipped",
            severity: .warning)
        return
    }
    Issue.record(Comment(rawValue: "[\(backend)] \(m.summary)"), severity: .warning)
    #expect(m.pre > 0.002, "\(backend): the note never sounded before the pause")
    #expect(m.post > m.pre * 0.25, "\(backend): held note did not resume (\(m.summary))")
    #expect(m.late < m.pre * 0.1, "\(backend): stuck note after its note-off (\(m.summary))")
    #expect(m.stopped < m.pre * 0.05, "\(backend): note still ringing after Stop (\(m.summary))")
}

// MARK: - PC-98 sequences (OPNA backend)

private enum OPNASongs {
    /// PLAY5: one FM voice, two slurred C notes then a rest (the note ends at 2/3 of the song).
    static func play5() -> Data {
        let fmVoice: [UInt8] = [
            0x34, 0x12, 0x00, 0x01, 0x01, 0x0A, 0x1E, 0x28, 0x00,
            0x31, 0x31, 0x31, 0x31, 0x03, 0x03, 0x07, 0x08,
            0x00, 0x00, 0x0A, 0x0A, 0xF5, 0xF7, 0xF9, 0xA9,
            0xF0, 0x09, 15, 24, 0x00, 31, 63,
        ]
        let ssgVoice: [UInt8] = [8, 2, 0, 0, 0, 0, 0x10, 0]
        // Length code 0 = 384 driver ticks (~4.9 s): two slurred notes, then a rest.
        let track0: [UInt8] = [0x80, 0xA8, 0xB0, 0xCF, 0x30, 0xE0, 0x30, 0x0E, 0xF0]
        let tracks: [[UInt8]] = [track0, [0xF0], [0xF0], [0xF0], [0xF0], [0xF0]]
        var bytes: [UInt8] = []
        func u16(_ value: Int) { bytes += [UInt8(value & 0xFF), UInt8(value >> 8)] }
        u16(6)
        u16(38)
        u16(46)
        bytes += fmVoice + ssgVoice + [16, 4, 2, 0, 0, 0, 0, 0]
        var offset = 20
        for track in tracks {
            u16(offset)
            offset += track.count
        }
        for track in tracks { bytes += track }
        return Data(bytes)
    }

    /// Dragon Knight 4: one FM voice, a 510-tick tied note then rests.
    static func dk4() -> Data {
        let voice: [UInt8] = [
            1, 1, 1, 1, 16, 16, 8, 8, 0x9F, 0x9F, 0x9F, 0x9F,
            4, 4, 6, 6, 0, 0, 0, 0, 0x14, 0x14, 0x15, 0x15, 0x34,
        ]
        var track0: [UInt8] = [0xF0, 0x00, 0xF1, 19]
        track0 += [0xFF, 0x50, 0xFD, 0xFF, 0x50]
        for _ in 0..<4 { track0 += [0xEF] }  // 4 x 111 rest ticks
        track0 += [0x00]
        var tracks = [track0]
        while tracks.count < 11 { tracks.append([0x00]) }
        var bytes = [UInt8](repeating: 0, count: 47)
        bytes[0] = 212
        var cursor = 47
        for i in 0..<11 {
            bytes[1 + i * 4] = UInt8(cursor & 0xFF)
            bytes[2 + i * 4] = UInt8(cursor >> 8)
            cursor += tracks[i].count
        }
        bytes[45] = UInt8(cursor & 0xFF)
        bytes[46] = UInt8(cursor >> 8)
        for track in tracks { bytes += track }
        bytes.append(1)
        bytes += voice
        bytes += [0, 0, 0, 0, 0]
        return Data(bytes)
    }
}

// MARK: - Tests

@Suite(.serialized) struct PauseResumeSoundingNotesTests {
    @Test func fluidSynthHeldNoteResumes() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
        expectResumed(m, backend: "FluidSynth")
    }

    @Test func fluidSynthLongPauseStillResumes() async throws {
        // Position is frozen while paused, so a long pause (here 45 s of audio
        // time, no timers involved) must behave exactly like a short one.
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.fluidsynth)),
            pauseSeconds: 45)
        expectResumed(m, backend: "FluidSynth/long pause")
    }

    @Test func libADLMIDIHeldNoteResumes() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.adlmidi)))
        expectResumed(m, backend: "OPL3 (libADLMIDI)")
    }

    @Test func inHouseOPL3HeldNoteResumes() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.opl3)),
            requireBackend: .opl3)
        expectResumed(m, backend: "OPL3 (in-house)")
    }

    @Test func audioUnitHeldNoteResumes() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m: PauseResumeMeasurement?
        do {
            m = try await measure(
                engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.audiounit)),
                sleepNanos: 10_000_000, requireBackend: .audiounit)
        } catch is PauseResumeTimeout {
            throw PauseResumeTimeout()
        } catch {
            Issue.record(
                "system Audio Unit unavailable here, skipped: \(error)", severity: .warning)
            return
        }
        expectResumed(m, backend: "Audio Unit")
    }

    @Test func mt32HeldNoteResumes() async throws {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("MIDIPlayer/MT32ROMs")
        guard MT32ROMManager.bestSet(in: dir) != nil else {
            Issue.record("no MT-32 ROM set on this machine, skipped", severity: .warning)
            return
        }
        let url = try longNoteSMF(program: 48, channel: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions(backend: .fixed(.mt32))
        options.mt32ROMDirectory = dir
        let m = try await measure(
            engine: makeEngine(), url: url, options: options, sleepNanos: 3_000_000)
        expectResumed(m, backend: "MT-32")
    }

    @Test func mt32SustainPedalHeldNoteResumes() async throws {
        // Native-pedal synth: the Off already went out, CC64 keeps the tail.
        // Pause parks the pedal (tail dies), resume must rebuild it.
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("MIDIPlayer/MT32ROMs")
        guard MT32ROMManager.bestSet(in: dir) != nil else {
            Issue.record("no MT-32 ROM set on this machine, skipped", severity: .warning)
            return
        }
        let url = try longNoteSMF(
            program: 48, channel: 1, offSeconds: 0.4, endSeconds: 9,
            extra: [(0, [0xB1, 64, 127]), (UInt32(5 * 960), [0xB1, 64, 0])])
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions(backend: .fixed(.mt32))
        options.mt32ROMDirectory = dir
        let m = try await measure(
            engine: makeEngine(), url: url, options: options, sleepNanos: 3_000_000)
        expectResumed(m, backend: "MT-32 (sustain pedal)")
    }

    @Test func fluidSynthSustainPedalHeldNoteResumes() async throws {
        // Host-side pedal hold: key is already up at the pause, only the
        // pedal keeps it. Resume must bring it back and the pedal-up must end it.
        let url = try longNoteSMF(
            program: 19, offSeconds: 0.4, endSeconds: 9,
            extra: [(0, [0xB0, 64, 127]), (UInt32(5 * 960), [0xB0, 64, 0])])
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
        expectResumed(m, backend: "FluidSynth (sustain pedal)")
    }

    @Test func opnaPlay5HeldNoteResumes() async throws {
        let url = try writeRuntimeTemp(OPNASongs.play5(), name: "pause-play5", ext: "M")
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .automatic),
            requireBackend: .opna, noteOff: { $0 * 2 / 3 })
        expectResumed(m, backend: "OPNA (PLAY5)")
    }

    @Test func opnaDK4HeldNoteResumes() async throws {
        let url = try writeRuntimeTemp(OPNASongs.dk4(), name: "pause-dk4", ext: "M")
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .automatic),
            requireBackend: .opna, noteOff: { $0 * 510 / (510 + 444) })
        expectResumed(m, backend: "OPNA (DK4)")
    }

    @Test func mu2000HeldNoteResumes() async throws {
        // The app's ROM folder holds links into a download folder; if those
        // are gone, rebuild an equivalent folder from the original dumps.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appRoms = home.appendingPathComponent(
            "Library/Application Support/Retro Music Player/MU2000/rom")
        let dumps = home.appendingPathComponent("Downloads/MU-2000")
        let romDir = try makeRuntimeDir(name: "mu2000-rom")
        defer { try? FileManager.default.removeItem(at: romDir) }
        let fm = FileManager.default
        try fm.createDirectory(
            at: romDir.appendingPathComponent("dump"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(
            at: romDir.appendingPathComponent("mu2000_flash.bin"),
            withDestinationURL: appRoms.appendingPathComponent("mu2000_flash.bin"))
        for name in ["xv364a0.ic49", "xv365a0.ic50", "xw848a0.ic53", "xw849a0.ic54"] {
            try? fm.createSymbolicLink(
                at: romDir.appendingPathComponent("dump/\(name)"),
                withDestinationURL: dumps.appendingPathComponent(name))
        }
        let previous = UserDefaults.standard.string(forKey: "MU2000ROMDirectory")
        UserDefaults.standard.set(romDir.path, forKey: "MU2000ROMDirectory")
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: "MU2000ROMDirectory")
            } else {
                UserDefaults.standard.removeObject(forKey: "MU2000ROMDirectory")
            }
        }
        guard MU2000Backend.available else {
            Issue.record("no S-MU2000 ROM set on this machine, skipped", severity: .warning)
            return
        }
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.mu2000)),
            sleepNanos: 10_000_000, requireBackend: .mu2000)
        expectResumed(m, backend: "S-MU2000")
    }

    // MARK: - Scenarios that must NOT bring the note back / must not stick

    /// Runs `body` with a recording pump on a FluidSynth engine that has `url` loaded.
    private func withLoadedFluidSong(
        _ url: URL,
        _ body: (MIDIPlayerEngine, CapturePump) async throws -> Void
    ) async throws {
        let engine = makeEngine()
        let pump = CapturePump(engine)
        do {
            try await engine.load(url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
            try await body(engine, pump)
            await pump.stop()
        } catch {
            await pump.stop()
            throw error
        }
    }

    @Test func mutedWhilePausedStaysSilentAfterResume() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        try await withLoadedFluidSong(url) { engine, pump in
            try await engine.play()
            try await pump.advance(1.2)
            let preEnd = pump.log.count
            let pre = pump.log.rms(from: preEnd - 47, to: preEnd)
            try await engine.pause()
            try await engine.setMute(sourcePort: 0, sourceChannel: 0, muted: true)
            try await pump.advance(1.5)  // let the release tail decay first
            try await engine.play()
            let resumeAt = pump.log.count
            try await pump.advance(0.7)
            let post = pump.log.rms(from: resumeAt + 19, to: resumeAt + 66)
            #expect(pre > 0.002)
            #expect(post < pre * 0.08, "muted channel came back after resume (pre \(pre) post \(post))")
        }
    }

    @Test func seekWhilePausedDoesNotChaseOldNotes() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        try await withLoadedFluidSong(url) { engine, pump in
            try await engine.play()
            try await pump.advance(1.2)
            let preEnd = pump.log.count
            let pre = pump.log.rms(from: preEnd - 47, to: preEnd)
            try await engine.pause()
            // Past the note-off (5 s): nothing is held at the new position.
            try await engine.seek(to: 6.5)
            try await pump.advance(1.5)  // let the release tail decay first
            try await engine.play()
            let resumeAt = pump.log.count
            try await pump.advance(0.7)
            let post = pump.log.rms(from: resumeAt + 19, to: resumeAt + 66)
            #expect(pre > 0.002)
            #expect(post < pre * 0.08, "old note re-struck after a seek (pre \(pre) post \(post))")
        }
    }

    @Test func percussionHitIsNotRestruckOnResume() async throws {
        // Crash cymbal (key 49, channel 10) is a one-shot: resuming must not re-hit it.
        let body = RuntimeSMF.track([
            (0, [0x99, 49, 127]),
            (UInt32(9 * 960), [0xFF, 0x06, 0x03, 0x65, 0x6E, 0x64]),
        ])
        let url = try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "pause-drum", ext: "mid")
        defer { try? FileManager.default.removeItem(at: url) }
        try await withLoadedFluidSong(url) { engine, pump in
            try await engine.play()
            try await pump.advance(0.35)
            let preEnd = pump.log.count
            let pre = pump.log.rms(from: preEnd - 20, to: preEnd)
            try await engine.pause()
            try await pump.advance(1.5)
            try await engine.play()
            let resumeAt = pump.log.count
            try await pump.advance(0.5)
            let post = pump.log.rms(from: resumeAt + 10, to: resumeAt + 47)
            #expect(pre > 0.002)
            #expect(post < pre * 0.2, "one-shot was re-struck (pre \(pre) post \(post))")
        }
    }

    @Test func manyPauseResumeCyclesLeaveNoStuckNote() async throws {
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        try await withLoadedFluidSong(url) { engine, pump in
            try await engine.play()
            try await pump.advance(0.8)
            for _ in 0..<6 {
                try await engine.pause()
                try await pump.advance(0.2)
                try await engine.play()
                try await pump.advance(0.2)
            }
            let preEnd = pump.log.count
            let level = pump.log.rms(from: preEnd - 47, to: preEnd)
            #expect(level > 0.002, "note lost after repeated pause/resume")
            // ~2.0 s of song time played; the note ends at 5 s. Ride past it.
            try await pump.advance(3.0 + 1.6)
            let end = pump.log.count
            let late = pump.log.rms(from: end - 28, to: end)
            #expect(late < level * 0.1, "stuck note after pause/resume cycles (level \(level) late \(late))")
        }
    }
}
