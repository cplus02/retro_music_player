// SPDX-License-Identifier: GPL-3.0-or-later
// midi-cli entry — inspect/play/render dispatch + shared flag parsing.
// Hand-rolled args (stdlib only — a dev acceptance tool, not a product CLI).

import Foundation
import MidiBackends
import MidiEngineCore
import MidiEngineKit
import MidiSequencer

@main struct MidiCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let verb = args.first else {
            printUsage()
            exit(1)
        }
        let rest = Array(args.dropFirst())
        let code: Int32
        switch verb {
        case "inspect":
            code = await InspectCommand.run(rest)
        case "play":
            code = await PlayCommand.run(rest)
        case "render":
            code = await RenderCommand.run(rest)
        case "fuzz-one":
            code = await FuzzCommand.runOne(rest)
        case "fuzz-batch":
            code = await FuzzCommand.runBatch(rest)
        case "help", "--help", "-h":
            printUsage()
            code = 0
        default:
            fputs("midi-cli: unknown command '\(verb)'\n", stderr)
            printUsage()
            code = 1
        }
        exit(code)
    }

    static func printUsage() {
        print(
            """
            midi-cli — MidiEngineKit acceptance tool
            Usage:
              midi-cli inspect <file.mid>
              midi-cli play <file.mid> [--backend auto|fluidsynth|emu88|ymf262|mt32|au|mu2000|opna]
                [--sf2 <path[|path...]>] [--standard auto|gm|gm2|gs|xg|mt32] [--au <name>]
                [--no-profx] [--no-gu-mapping] [--fluid-quality normal|high]
                [--mt32-rom <dir>] [--mt32-machine <id>]
                [--sequence <index>|all] [--transpose N] [--tempo X]
                [--loop-count N] [--fade-out S]
              midi-cli render <file.mid> -o out.wav [--format pcm16|pcm24|float32] [--raw]
                [--loop-count N] [--fade-out S] [--max-seconds S] [--sequence <index>|all]
                [--standard auto|gm|gm2|gs|xg|mt32] [--backend auto|fluidsynth|emu88|ymf262|mt32|au|mu2000|opna]
                [--no-profx] [--no-gu-mapping] [--fluid-quality normal|high]
                [--sf2 <path[|path...]>] [--au <name>] [--mt32-rom <dir>] [--mt32-machine <id>]
              midi-cli fuzz-one <inspect|loadseek|render> <file> [--backend X] [--out wav]
              midi-cli fuzz-batch <inspect|loadseek|render> <listfile> [--backend X]  (dev fuzz, batch 4)
                [--overwrite]
            """
        )
    }
}

// MARK: - Shared flag parsing (boring string scans; failures print + exit 1)

enum CLIFlags {
    /// Flags that take no positional value (unless written `--flag=value`).
    private static let booleanFlags: Set<String> = [
        "profx", "no-profx", "gu-mapping", "no-gu-mapping",
    ]

    /// Splits `--key value` / `--key=value` pairs from positionals.
    static func parse(_ args: [String]) -> (positionals: [String], flags: [String: String]) {
        var positionals: [String] = []
        var flags: [String: String] = [:]
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg.hasPrefix("--") {
                let body = String(arg.dropFirst(2))
                if let equals = body.firstIndex(of: "=") {
                    flags[String(body[..<equals])] = String(body[body.index(after: equals)...])
                } else if !booleanFlags.contains(body), index + 1 < args.count, !args[index + 1].hasPrefix("-") {
                    flags[body] = args[index + 1]
                    index += 1
                } else {
                    flags[body] = ""
                }
            } else if arg == "-o", index + 1 < args.count {
                flags["o"] = args[index + 1]
                index += 1
            } else {
                positionals.append(arg)
            }
            index += 1
        }
        return (positionals, flags)
    }

    static func backend(_ flags: [String: String]) -> BackendSelection? {
        guard let raw = flags["backend"] else { return nil }
        switch raw {
        case "auto": return .automatic
        case "fluidsynth": return .fixed(.fluidsynth)
        case "ymf262": return .fixed(.ymf262)
        case "mt32": return .fixed(.mt32)
        case "emu88": return .fixed(.emu88)
        case "mu2000": return .fixed(.mu2000)
        case "opna": return .fixed(.opna)
        case "au": return .fixed(.audiounit)
        default:
            fputs("midi-cli: bad --backend '\(raw)'\n", stderr)
            return nil
        }
    }

    /// AU component override (--au <name substring>; absent = DLS default).
    static func auUnit(_ flags: [String: String]) -> AudioUnitSelection {
        flags["au"].map { .nameContains($0) } ?? .default
    }

    /// Whether the selected backend needs a SoundFont stack (only
    /// FluidSynth — and .automatic, which resolves to it — does).
    static func needsSoundFontStack(_ selection: BackendSelection?) -> Bool {
        guard let selection else { return true }
        if case .fixed(let id) = selection, !id.descriptor.usesSoundFontStack {
            return false
        }
        return true
    }

    static func standard(_ flags: [String: String]) -> MIDIStandard?? {
        guard let raw = flags["standard"] else { return nil }
        switch raw {
        case "auto": return .some(nil)
        case "gm": return .some(.some(.gm1))
        case "gm2": return .some(.some(.gm2))
        case "gs": return .some(.some(.gs))
        case "xg": return .some(.some(.xg))
        case "mt32": return .some(.some(.mt32))
        default:
            fputs("midi-cli: bad --standard '\(raw)'\n", stderr)
            return nil
        }
    }

    /// Absent → default `.single(0)` (returned as non-nil); invalid →
    /// message + nil. Callers: `guard let mode = sequence(flags)`.
    static func sequence(_ flags: [String: String]) -> SequenceMode? {
        guard let raw = flags["sequence"] else { return .single(0) }
        if raw == "all" { return .concatenate }
        if let index = Int(raw), index >= 0 { return .single(index) }
        fputs("midi-cli: bad --sequence '\(raw)' (index >= 0 or all)\n", stderr)
        return nil
    }

    /// Absent → nil (uncapped); invalid → message + nil. Callers must check
    /// `flags["max-seconds"] != nil` to tell invalid from absent.
    static func maxSeconds(_ flags: [String: String]) -> Double? {
        guard let raw = flags["max-seconds"] else { return nil }
        if let value = Double(raw), value.isFinite, value > 0 { return value }
        fputs("midi-cli: bad --max-seconds '\(raw)' (finite seconds > 0)\n", stderr)
        return nil
    }

    static func fluidOptions(_ flags: [String: String]) -> FluidSynthOptions {
        func boolFlag(_ onKey: String, _ offKey: String) -> Bool {
            if flags[offKey] != nil { return false }
            guard let raw = flags[onKey] else { return true }
            switch raw.lowercased() {
            case "", "1", "true", "on", "yes": return true
            case "0", "false", "off", "no": return false
            default: return true
            }
        }
        let quality: FluidSynthQuality
        switch (flags["fluid-quality"] ?? "normal").lowercased() {
        case "high": quality = .high
        default:
            if let raw = flags["fluid-quality"],
                !["normal", "1", "0", "off"].contains(raw.lowercased())
            {
                fputs("midi-cli: bad --fluid-quality '\(raw)' (using normal)\n", stderr)
            }
            quality = .normal
        }
        return FluidSynthOptions(
            proFXEnabled: boolFlag("profx", "no-profx"),
            generalUserMappingEnabled: boolFlag("gu-mapping", "no-gu-mapping"),
            quality: quality
        )
    }

    static func loopMode(_ flags: [String: String]) -> LoopMode {
        guard let raw = flags["loop-count"], let count = Int(raw), count > 0 else {
            return .off
        }
        let fade = Double(flags["fade-out"] ?? "0") ?? 0
        return .count(count, fadeOutSeconds: fade)
    }
}

// MARK: - Default SoundFont (dev layouts; --sf2 always wins)

enum DefaultSoundFont {
    /// `--sf2` / `MIDI_PLAYER_SF2` accepts a `|`-separated stack (top layer
    /// first); a single path is the common case and is unchanged.
    static func resolve(explicit: String?) -> [String] {
        if let explicit {
            return splitStack(explicit)
        }
        if let env = ProcessInfo.processInfo.environment["MIDI_PLAYER_SF2"] {
            return splitStack(env)
        }
        let name = "GeneralUser-GS.sf2"
        let candidates = [
            "Vendor/SoundFonts/\(name)",
            "../Vendor/SoundFonts/\(name)",
            "../../Vendor/SoundFonts/\(name)",
        ]
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate) {
                return [candidate]
            }
        }
        // Executable-adjacent (installed layout: <prefix>/bin + <prefix>/share).
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().path
        let installed = "\(exeDir)/../share/midi-player/\(name)"
        if FileManager.default.fileExists(atPath: installed) {
            return [installed]
        }
        fputs("midi-cli: no SoundFont (pass --sf2 or set MIDI_PLAYER_SF2)\n", stderr)
        return []
    }

    private static func splitStack(_ value: String) -> [String] {
        value.split(separator: "|").map(String.init).filter { !$0.isEmpty }
    }
}
