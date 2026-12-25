// SPDX-License-Identifier: GPL-3.0-or-later
// play — realtime playback with terminal status + graceful Ctrl-C.
// Status: 1 Hz position/duration/state line + LCD messages + diagnostic count.

import Foundation
import MidiEngineCore
import MidiEngineKit
import MidiSequencer
import Synchronization

enum PlayCommand {
    static func run(_ args: [String]) async -> Int32 {
        let (positionals, flags) = CLIFlags.parse(args)
        guard let path = positionals.first else {
            fputs("midi-cli: play needs a file\n", stderr)
            return 1
        }
        let parsedBackend = CLIFlags.backend(flags)
        if flags["backend"] != nil, parsedBackend == nil {
            return 1  // bad value already reported
        }
        let backendSelection = parsedBackend
        let needsStack = CLIFlags.needsSoundFontStack(backendSelection)
        let stack = needsStack ? DefaultSoundFont.resolve(explicit: flags["sf2"]) : []
        guard !needsStack || !stack.isEmpty else { return 1 }
        let fluidOptions = CLIFlags.fluidOptions(flags)
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: stack,
                isDefaultStack: flags["sf2"] == nil && ProcessInfo.processInfo.environment["MIDI_PLAYER_SF2"] == nil),
            startAudio: true,
            fluidOptions: fluidOptions
        )
        var options = LoadOptions()
        options.backend = backendSelection
        options.fluidOptions = fluidOptions
        options.auUnit = CLIFlags.auUnit(flags)
        options.mt32ROMDirectory = flags["mt32-rom"].map { URL(fileURLWithPath: $0) }
        options.mt32MachineID = flags["mt32-machine"]
        if let locked = CLIFlags.standard(flags) {
            options.standardOverride = locked
        } else if flags["standard"] != nil {
            return 1
        }
        guard let sequenceMode = CLIFlags.sequence(flags) else { return 1 }
        options.sequenceMode = sequenceMode
        if let raw = flags["transpose"], let semitones = Int8(raw) {
            options.transpose = semitones
        }
        if let raw = flags["tempo"], let scale = Double(raw) {
            options.tempoScale = scale
        }
        let loop = CLIFlags.loopMode(flags)
        options.loopMode = loop == .off ? nil : loop
        do {
            try await engine.load(url: URL(fileURLWithPath: path), options: options)
        } catch {
            if case EngineError.romUnavailable = error, backendSelection == .fixed(.emu88) {
                fputs("midi-cli: check MIDI_PLAYER_ROLAND_ROM and MIDI_PLAYER_ROLAND_MODEL\n", stderr)
                return 2
            }
            if case EngineError.romUnavailable = error {
                fputs(
                    "midi-cli: load failed: romUnavailable (BYOR: --mt32-rom <dir> or MIDI_PLAYER_MT32_ROM)\n",
                    stderr
                )
                return 2
            }
            fputs("midi-cli: load failed: \(error)\n", stderr)
            return 1
        }
        if let metadata = await engine.currentSongMetadata() {
            print(
                "\(metadata.title) — \(metadata.formatDescription), "
                    + "\(String(format: "%.1f", metadata.durationSeconds))s, "
                    + "\(metadata.trackCount) tracks"
            )
        }
        // Graceful Ctrl-C (flag polled by the status loop). A dispatch
        // source consumes the signal: nothing but SIG_IGN runs in signal
        // context, so no lock is ever taken there.
        signal(SIGINT, SIG_IGN)
        let stopRequested = Atomic<Bool>(false)
        let interruptSource = DispatchSource.makeSignalSource(
            signal: SIGINT, queue: .global(qos: .userInitiated))
        interruptSource.setEventHandler { @Sendable in
            stopRequested.store(true, ordering: .relaxed)
        }
        interruptSource.resume()
        defer { interruptSource.cancel() }
        do {
            try await engine.play()
        } catch {
            fputs("midi-cli: play failed: \(error)\n", stderr)
            return 1
        }
        let positionStream = await engine.playbackPositionStream()
        let displayStream = await engine.hardwareDisplayStream()
        let lyricStream = await engine.lyricsStream()
        var lastSecond = -1
        // LCD/lyrics drain in the background (status loop samples position).
        let drain = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await update in displayStream {
                        if case .lcdText(_, let text) = update.payload {
                            print("\n[LCD] \(text)")
                        }
                    }
                }
                group.addTask {
                    for await update in lyricStream {
                        print(
                            "\n[lyric @\(String(format: "%.1f", update.payload.songSeconds))s] "
                                + update.payload.text
                        )
                    }
                }
            }
        }
        for await update in positionStream {
            if stopRequested.load(ordering: .relaxed) {
                break
            }
            let second = Int(update.payload.songSeconds)
            if second != lastSecond {
                lastSecond = second
                let state = await engine.currentState()
                let summary = await engine.diagnosticsSummary()
                print(
                    "\r\(formatTime(update.payload.songSeconds)) [\(state)] "
                        + "diags:\(summary.diagnostics.count)",
                    terminator: ""
                )
                fflush(stdout)
            }
            if await engine.currentState() == .ended {
                break
            }
        }
        drain.cancel()
        print("")
        await engine.unload()
        return 0
    }

    private static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
