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
        case inspect, loadseek, render, loop, live, export, exportCancel = "export-cancel"
    }

    static func runOne(_ args: [String]) async -> Int32 {
        let (positionals, flags) = CLIFlags.parse(args)
        guard positionals.count >= 2, let stage = Stage(rawValue: positionals[0]) else {
            fputs(
                "usage: fuzz-one <inspect|loadseek|render|loop|live|export|export-cancel> <file> [--backend X] [--out p] [--format pcm16|pcm24|float32] [--transcode flac|alac|aiff|m4a] [--loop N|infinite] [--seed N]\n",
                stderr)
            return 1
        }
        let url = URL(fileURLWithPath: positionals[1])
        do {
            try await runStage(
                stage, file: url, flags: flags, backend: backendSelection(flags),
                seed: UInt64(flags["seed"] ?? "0") ?? 0)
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
            fputs("usage: fuzz-batch <stage> <listfile> [--backend X] [--seed N]\n", stderr)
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
        var fileIndex = 0
        for path in paths {
            print("FILE \(path)")
            fflush(stdout)
            let url = URL(fileURLWithPath: path)
            let seed = (UInt64(flags["seed"] ?? "0") ?? 0) &+ UInt64(fileIndex)
            fileIndex += 1
            do {
                try await runStage(
                    stage, file: url, flags: flags, backend: backend, engine: engine,
                    seed: seed)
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
        return CLIFlags.backend(flags)
    }

    private static func makeEngine(flags: [String: String]) -> MIDIPlayerEngine {
        let stack = DefaultSoundFont.resolve(explicit: flags["sf2"])
        return MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: stack),
            startAudio: false,
            fluidOptions: CLIFlags.fluidOptions(flags))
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
        engine: MIDIPlayerEngine, file: URL, backend: BackendSelection?,
        fluidOptions: FluidSynthOptions
    ) async throws {
        var options = LoadOptions()
        options.backend = backend
        options.fluidOptions = fluidOptions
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

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func nextInt(_ bound: Int) -> Int {
            Int(next() % UInt64(max(1, bound)))
        }
        mutating func nextDouble() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }
        mutating func nextBool() -> Bool { next() & 1 == 0 }
    }

    enum FuzzStageError: Error {
        case tmpLeftovers([String])
    }

    /// Seeded live-transport workout: 40 ops max / 2 s playback window.
    private static func liveBody(
        engine: MIDIPlayerEngine, file: URL, backend: BackendSelection?, seed: UInt64,
        fluidOptions: FluidSynthOptions
    ) async throws {
        var options = LoadOptions()
        options.backend = backend
        options.fluidOptions = fluidOptions
        try await engine.load(url: file, options: options)
        let metadata = await engine.currentSongMetadata()
        let duration = metadata?.durationSeconds ?? 0
        let segments = metadata?.segmentCount ?? 0
        try await engine.play()
        var rng = SplitMix64(state: seed)
        let deadline = Date().addingTimeInterval(2)
        var muted = [Bool](repeating: false, count: 16)
        var soloed = [Bool](repeating: false, count: 16)
        let backendNames = ["fluidsynth", "ymf262", "opna"]
        var op = 0
        while op < 40, Date() < deadline {
            op += 1
            let choice = rng.nextInt(9)
            do {
                switch choice {
                case 0:
                    try await engine.seek(to: duration * rng.nextDouble())
                case 1:
                    let seg = segments > 0 ? rng.nextInt(segments) : 0
                    try await engine.seek(
                        segment: seg, tick: UInt32(rng.nextInt(100_000)))
                case 2:
                    if rng.nextBool() { try await engine.pause() } else { try await engine.play() }
                case 3:
                    try await engine.setLoopMode(
                        [.off, .infinite, .count(2, fadeOutSeconds: 0.5)][rng.nextInt(3)])
                case 4:
                    try await engine.setTempoScale([0.25, 0.5, 1.0, 1.5, 2.0, 4.0][rng.nextInt(6)])
                case 5:
                    try await engine.setTranspose(Int8(rng.nextInt(25) - 12))
                case 6:
                    let ch = rng.nextInt(16)
                    if rng.nextBool() {
                        muted[ch].toggle()
                        try await engine.setMute(
                            sourcePort: 0, sourceChannel: UInt8(ch), muted: muted[ch])
                    } else {
                        soloed[ch].toggle()
                        try await engine.setSolo(
                            sourcePort: 0, sourceChannel: UInt8(ch), soloed: soloed[ch])
                    }
                case 7:
                    if let sel = CLIFlags.backend(
                        ["backend": backendNames[rng.nextInt(backendNames.count)]])
                    {
                        try await engine.setBackend(sel, persistSelection: false)
                    }
                default:
                    try await engine.stop()
                    try await engine.play()
                }
            } catch {
                print("OPERR op=\(choice) \(error)")
                fflush(stdout)
            }
            try? await Task.sleep(nanoseconds: UInt64(1 + rng.nextInt(20)) * 1_000_000)
        }
        do { try await engine.stop() } catch {
            print("OPERR stop \(error)")
            fflush(stdout)
        }
    }

    /// Per-process temp directory for stage outputs (parallel scans must
    /// never share a fixed path: concurrent processes deleting each
    /// other's `fuzz-export.wav` was the batch-6 D2 contamination).
    private static func uniqueTempDir(_ stage: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fuzz-\(stage)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func exportBody(
        engine: MIDIPlayerEngine, file: URL, backend: BackendSelection?,
        flags: [String: String]
    ) async throws {
        var options = LoadOptions()
        options.backend = backend
        options.fluidOptions = CLIFlags.fluidOptions(flags)
        let format: WAVFormat =
            switch flags["format"] {
            case "pcm24": .pcm24
            case "float32": .float32
            default: .pcm16
            }
        let rounds = max(1, Int(flags["loop"] ?? "1") ?? 1)
        let tempDir: URL? = flags["out"] == nil ? try uniqueTempDir("export") : nil
        defer {
            if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        }
        let out =
            flags["out"].map { URL(fileURLWithPath: $0) }
            ?? tempDir!.appendingPathComponent("out.wav")
        let exportOptions = ExportOptions(
            format: format, maxOutputSeconds: 120,
            loopMode: .count(rounds, fadeOutSeconds: 0), overwrite: true)
        try await engine.renderOffline(
            url: file, loadOptions: options, to: out, exportOptions: exportOptions)
        defer { try? FileManager.default.removeItem(at: out) }
        if let tc = flags["transcode"] {
            let mediaFormat: ExportMediaFormat =
                switch tc {
                case "alac": .alac
                case "aiff": .aiff
                case "m4a": .m4aAAC
                default: .flac
                }
            let dest = out.deletingPathExtension().appendingPathExtension(mediaFormat.fileExtension)
            defer { try? FileManager.default.removeItem(at: dest) }
            try AudioFileTranscoder.transcode(
                source: out, to: dest, format: mediaFormat, overwrite: true)
            let size =
                (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
            guard size > 0 else { throw FuzzStageError.tmpLeftovers(["empty transcode output"]) }
        }
    }

    private static func exportCancelBody(
        engine: MIDIPlayerEngine, file: URL, backend: BackendSelection?, seed: UInt64,
        fluidOptions: FluidSynthOptions
    ) async throws {
        var options = LoadOptions()
        options.backend = backend
        options.fluidOptions = fluidOptions
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fuzz-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("render.wav")
        let exportOptions = ExportOptions(
            format: .pcm16, maxOutputSeconds: 600,
            loopMode: .count(99, fadeOutSeconds: 0), overwrite: true)
        let task = Task {
            try await engine.renderOffline(
                url: file, loadOptions: options, to: out, exportOptions: exportOptions)
        }
        let delayMs = 10 + Int(seed % 190)
        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        task.cancel()
        do {
            try await task.value
            print("OKFINISHED")
        } catch is CancellationError {
            let leftovers =
                ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.contains(".tmp") || $0.hasPrefix(".") }
            if !leftovers.isEmpty {
                print("TMPLEFT \(leftovers)")
                fflush(stdout)
                throw FuzzStageError.tmpLeftovers(leftovers)
            }
            print("CANCELLED")
        }
    }
    private static func runStage(
        _ stage: Stage, file: URL, flags: [String: String], backend: BackendSelection?,

        engine: MIDIPlayerEngine? = nil, seed: UInt64 = 0
    ) async throws {
        let fluidOptions = CLIFlags.fluidOptions(flags)
        switch stage {
        case .inspect:
            _ = try await MIDIPlayerEngine.inspectSong(url: file)
        case .loadseek:
            let engine = engine ?? makeEngine(flags: flags)
            let pump = FuzzPump(engine)
            do {
                try await loadSeekBody(
                    engine: engine, file: file, backend: backend, fluidOptions: fluidOptions)
                await pump.stop()
            } catch {
                await pump.stop()
                throw error
            }
        case .render:
            let engine = engine ?? makeEngine(flags: flags)
            var options = LoadOptions()
            options.backend = backend
            options.fluidOptions = fluidOptions
            let tempDir: URL? = flags["out"] == nil ? try uniqueTempDir("render") : nil
            defer {
                if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
            }
            let out =
                flags["out"].map { URL(fileURLWithPath: $0) }
                ?? tempDir!.appendingPathComponent("out.wav")
            let exportOptions = ExportOptions(
                format: .pcm16, maxOutputSeconds: 1,
                loopMode: .count(1, fadeOutSeconds: 0), overwrite: true)
            try await engine.renderOffline(
                url: file, loadOptions: options, to: out, exportOptions: exportOptions)
            try? FileManager.default.removeItem(at: out)
        case .loop:
            let engine = engine ?? makeEngine(flags: flags)
            var options = LoadOptions()
            options.backend = backend
            options.fluidOptions = fluidOptions
            let infinite = flags["loop"] == "infinite"
            let tempDir: URL? = flags["out"] == nil ? try uniqueTempDir("loop") : nil
            defer {
                if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
            }
            let out =
                flags["out"].map { URL(fileURLWithPath: $0) }
                ?? tempDir!.appendingPathComponent("out.wav")
            let exportOptions = ExportOptions(
                format: .pcm16, maxOutputSeconds: infinite ? 2 : 3,
                loopMode: infinite ? .infinite : .count(3, fadeOutSeconds: 0.5),
                overwrite: true)
            try await engine.renderOffline(
                url: file, loadOptions: options, to: out, exportOptions: exportOptions)
            try? FileManager.default.removeItem(at: out)
        case .live:
            let engine = engine ?? makeEngine(flags: flags)
            let pump = FuzzPump(engine)
            do {
                try await liveBody(
                    engine: engine, file: file, backend: backend, seed: seed,
                    fluidOptions: fluidOptions)
                await pump.stop()
            } catch {
                await pump.stop()
                throw error
            }
        case .export:
            let engine = engine ?? makeEngine(flags: flags)
            try await exportBody(engine: engine, file: file, backend: backend, flags: flags)
        case .exportCancel:
            let engine = engine ?? makeEngine(flags: flags)
            try await exportCancelBody(
                engine: engine, file: file, backend: backend, seed: seed,
                fluidOptions: fluidOptions)
        }
    }
}
