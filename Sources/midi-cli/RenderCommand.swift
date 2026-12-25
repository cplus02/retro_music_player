// SPDX-License-Identifier: GPL-3.0-or-later
// render — offline WAV via MIDIPlayerEngine.renderOffline (independent stack, so
// rendering never disturbs live playback). Progress on one carriage line.

import Foundation
import MidiAudio
import MidiEngineCore
import MidiEngineKit
import MidiSequencer

enum RenderCommand {
    static func run(_ args: [String]) async -> Int32 {
        let (positionals, flags) = CLIFlags.parse(args)
        guard let path = positionals.first else {
            fputs("midi-cli: render needs a file\n", stderr)
            return 1
        }
        guard let out = flags["o"] ?? flags["output"] else {
            fputs("midi-cli: render needs -o out.wav\n", stderr)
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
        let format: WAVFormat
        switch flags["format"] ?? "pcm16" {
        case "pcm16": format = .pcm16
        case "pcm24": format = .pcm24
        case "float32": format = .float32
        default:
            fputs("midi-cli: bad --format (pcm16|pcm24|float32)\n", stderr)
            return 1
        }
        let fluidOptions = CLIFlags.fluidOptions(flags)
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: stack,
                isDefaultStack: flags["sf2"] == nil && ProcessInfo.processInfo.environment["MIDI_PLAYER_SF2"] == nil),
            startAudio: false,
            fluidOptions: fluidOptions
        )
        var loadOptions = LoadOptions()
        loadOptions.backend = backendSelection
        loadOptions.fluidOptions = fluidOptions
        loadOptions.auUnit = CLIFlags.auUnit(flags)
        loadOptions.mt32ROMDirectory = flags["mt32-rom"].map { URL(fileURLWithPath: $0) }
        loadOptions.mt32MachineID = flags["mt32-machine"]
        if let locked = CLIFlags.standard(flags) {
            loadOptions.standardOverride = locked
        } else if flags["standard"] != nil {
            return 1
        }
        guard let sequenceMode = CLIFlags.sequence(flags) else { return 1 }
        loadOptions.sequenceMode = sequenceMode
        let loop = CLIFlags.loopMode(flags)
        let maxSeconds = CLIFlags.maxSeconds(flags)
        if flags["max-seconds"] != nil, maxSeconds == nil { return 1 }
        var exportOptions = ExportOptions(
            format: format, maxOutputSeconds: maxSeconds, loopMode: loop,
            overwrite: flags["overwrite"] != nil, applySoundStage: flags["raw"] == nil
        )
        exportOptions.progress = { fraction in
            print("\rrendering \(Int((fraction * 100).rounded()))%", terminator: "")
            fflush(stdout)
        }
        do {
            try await engine.renderOffline(
                url: URL(fileURLWithPath: path), loadOptions: loadOptions,
                to: URL(fileURLWithPath: out), exportOptions: exportOptions
            )
        } catch {
            print("")
            if case EngineError.romUnavailable = error, backendSelection == .fixed(.emu88) {
                fputs("midi-cli: check MIDI_PLAYER_ROLAND_ROM and MIDI_PLAYER_ROLAND_MODEL\n", stderr)
                return 2
            }
            if case EngineError.romUnavailable = error {
                fputs(
                    "midi-cli: render failed: romUnavailable (BYOR: --mt32-rom <dir> or MIDI_PLAYER_MT32_ROM)\n",
                    stderr
                )
                return 2
            }
            fputs("midi-cli: render failed: \(error)\n", stderr)
            return 1
        }
        print("\nwrote \(out)")
        return 0
    }
}
