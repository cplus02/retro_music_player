// SPDX-License-Identifier: GPL-3.0-or-later
// E20: play — realtime playback with terminal status + graceful Ctrl-C.
// Status: 1 Hz position/duration/state line + LCD messages + diagnostic count.

import Foundation
import MidiEngineCore
import MidiEngineKit
import MidiSequencer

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
        if flags["fm-engine"] != nil, CLIFlags.fmEngine(flags) == nil {
            return 1
        }
        let backendSelection = CLIFlags.applyingFMEngine(flags, to: parsedBackend)
        let needsStack = CLIFlags.needsSoundFontStack(backendSelection)
        let stack = needsStack ? DefaultSoundFont.resolve(explicit: flags["sf2"]) : []
        guard !needsStack || !stack.isEmpty else { return 1 }
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: stack),
            startAudio: true
        )
        var options = LoadOptions()
        options.backend = backendSelection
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
        // Graceful Ctrl-C (flag polled by the status loop).
        let stopRequested = AtomicFlag()
        signal(SIGINT) { _ in AtomicFlag.shared?.set() }
        AtomicFlag.shared = stopRequested
        defer { AtomicFlag.shared = nil }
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
            if stopRequested.value {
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
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Signal-safe flag (SIGINT handler only sets; the loop polls).
private final class AtomicFlag: @unchecked Sendable {
    nonisolated(unsafe) static var shared: AtomicFlag?
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func set() {
        lock.lock()
        _value = true
        lock.unlock()
    }
}
