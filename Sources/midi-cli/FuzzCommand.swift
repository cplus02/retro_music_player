// SPDX-License-Identifier: GPL-3.0-or-later
// fuzz-one / fuzz-batch — dev-only load-pipeline fuzz harness (batch 4).
// One stage per invocation; EngineError exits 3 (expected rejection), a
// trap/hang is the process dying / the driver timing out. Batch mode
// prints `FILE <name>` (flushed) before each input so a crash later
// identifies the exact seed file being processed.

import Foundation
import MidiAudio
import MidiEngineCore
@_spi(Testing) import MidiEngineKit

enum FuzzCommand {
    private enum Stage: String {
        case inspect, loadseek, render
    }

    static func runOne(_ args: [String]) async -> Int32 {
        let (positionals, flags) = CLIFlags.parse(args)
        guard positionals.count >= 2, let stage = Stage(rawValue: positionals[0]) else {
            fputs(
                "usage: fuzz-one <inspect|loadseek|render> <file> [--backend X] [--out wav]\n",
                stderr)
            return 1
        }
        let url = URL(fileURLWithPath: positionals[1])
        do {
            try await runStage(stage, file: url, flags: flags, backend: backendSelection(flags))
            print("OK")
            return 0
        } catch {
            print("ERR \(error)")
            return 3
        }
    }

    static func runBatch(_ args: [String]) async -> Int32 {
        let (positionals, flags) = CLIFlags.parse(args)
        guard positionals.count >= 2, let stage = Stage(rawValue: positionals[0]) else {
            fputs("usage: fuzz-batch <inspect|loadseek|render> <listfile> [--backend X]\n", stderr)
            return 1
        }
        let listURL = URL(fileURLWithPath: positionals[1])
        guard let text = try? String(contentsOf: listURL, encoding: .utf8) else {
            fputs("fuzz-batch: cannot read list file\n", stderr)
            return 1
        }
        let paths = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let backend = backendSelection(flags)
        // One engine reused across files for loadseek/render batch speed.
        let engine = makeEngine(flags: flags)
        var ok = 0
        var errs = 0
        for path in paths {
            print("FILE \(path)")
            fflush(stdout)
            let url = URL(fileURLWithPath: path)
            do {
                try await runStage(stage, file: url, flags: flags, backend: backend, engine: engine)
                ok += 1
            } catch {
                print("ERR \(path) \(error)")
                fflush(stdout)
                errs += 1
            }
        }
        print("DONE ok=\(ok) err=\(errs)")
        return 0
    }

    private static func backendSelection(_ flags: [String: String]) -> BackendSelection? {
        if flags["backend"] != nil, CLIFlags.backend(flags) == nil { return nil }
        return CLIFlags.applyingFMEngine(flags, to: CLIFlags.backend(flags))
    }

    private static func makeEngine(flags: [String: String]) -> MIDIPlayerEngine {
        let stack = DefaultSoundFont.resolve(explicit: flags["sf2"])
        return MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: stack),
            startAudio: false)
    }

    /// Headless render pump (same contract as the audio callback): drains
    /// command completions so loads/seeks complete without an audio device.
    private final class FuzzPump: Sendable {
        private final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var running = true
            var isRunning: Bool {
                lock.lock()
                defer { lock.unlock() }
                return running
            }
            func stop() {
                lock.lock()
                running = false
                lock.unlock()
            }
        }
        private let box = Box()
        private let task: Task<Void, Never>
        init(_ engine: MIDIPlayerEngine) {
            let box = self.box
            task = Task {
                while box.isRunning {
                    engine.testHooks.pump(frames: 4096)
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }
        func stop() async {
            box.stop()
            await task.value
        }
    }
    private static func loadSeekBody(
        engine: MIDIPlayerEngine, file: URL, backend: BackendSelection?
    ) async throws {
        var options = LoadOptions()
        options.backend = backend
        try await engine.load(url: file, options: options)
        let metadata = await engine.currentSongMetadata()
        let duration = metadata?.durationSeconds ?? 0
        let segments = metadata?.segmentCount ?? 0
        for target in [0.0, duration / 2, duration, duration + 1] {
            do { try await engine.seek(to: target) } catch {
                print("SEEKERR to=\(target) \(error)")
                fflush(stdout)
            }
        }
        do { try await engine.seek(segment: 0, tick: 0) } catch {
            print("SEEKERR segment=0 \(error)")
            fflush(stdout)
        }
        if segments > 0 {
            do { try await engine.seek(segment: segments - 1, tick: 0) } catch {
                print("SEEKERR segment=last \(error)")
                fflush(stdout)
            }
            do { try await engine.seek(segment: segments - 1, tick: UInt32.max) } catch {
                print("SEEKERR segment=last tick=max \(error)")
                fflush(stdout)
            }
        }
    }

    private static func runStage(
        _ stage: Stage, file: URL, flags: [String: String], backend: BackendSelection?,
        engine: MIDIPlayerEngine? = nil
    ) async throws {
        switch stage {
        case .inspect:
            _ = try await MIDIPlayerEngine.inspectSong(url: file)
        case .loadseek:
            let engine = engine ?? makeEngine(flags: flags)
            let pump = FuzzPump(engine)
            do {
                try await loadSeekBody(engine: engine, file: file, backend: backend)
                await pump.stop()
            } catch {
                await pump.stop()
                throw error
            }
        case .render:
            let engine = engine ?? makeEngine(flags: flags)
            var options = LoadOptions()
            options.backend = backend
            let out =
                flags["out"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("fuzz-render.wav")
            let exportOptions = ExportOptions(
                format: .pcm16, maxOutputSeconds: 1,
                loopMode: .count(1, fadeOutSeconds: 0), overwrite: true)
            try await engine.renderOffline(
                url: file, loadOptions: options, to: out, exportOptions: exportOptions)
            try? FileManager.default.removeItem(at: out)
        }
    }
}
