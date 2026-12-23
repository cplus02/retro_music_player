// SPDX-License-Identifier: GPL-3.0-or-later
// inspect — direct parse + analysis (no engine, no audio, fast).
// Prints format, encoding, segments, standards, SysEx, LCD, loops, lyrics,
// and every diagnostic (§9.1).

import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer

enum InspectCommand {
    static func run(_ args: [String]) async -> Int32 {
        let (positionals, _) = CLIFlags.parse(args)
        guard let path = positionals.first else {
            fputs("midi-cli: inspect needs a file\n", stderr)
            return 1
        }
        let url = URL(fileURLWithPath: path)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            fputs("midi-cli: cannot read \(path)\n", stderr)
            return 1
        }
        var budget = MemoryBudget()
        let file: ParsedMIDIFile
        let riffInfo: [String: [UInt8]]
        var diagnostics: [Diagnostic] = []
        do {
            let intake = try SongIntake.parse(data, budget: &budget, useEmbeddedDLS: false)
            file = intake.file
            riffInfo = intake.riffInfo
            diagnostics += intake.diagnostics
            switch intake.container {
            case .rmi:
                print("container: RMI (RIFF RMID)")
                if !riffInfo.isEmpty {
                    print("riff info: \(riffInfo.keys.sorted().joined(separator: ", "))")
                }
            case .play5:
                print("container: PLAY5 (elf PC-98 .M)")
            case .dk4:
                print("container: DK4.M (Witch)")
            case .smf:
                print("container: SMF")
            }
        } catch {
            fputs("midi-cli: parse failed: \(error)\n", stderr)
            return 1
        }
        let lyrics = KaraokeLyricExtractor().extract(from: file)
        let isKAR = !lyrics.headers.isEmpty
        let formatName =
            switch file.format {
            case .type0: "Type 0"
            case .type1: "Type 1"
            case .type2: "Type 2"
            }
        print("format: \(formatName)\(isKAR ? " (KAR lyrics)" : "")")
        print("tracks: \(file.tracks.count)")
        switch file.timeDivision {
        case .ppq(let ppq):
            print("division: PPQ \(ppq)")
        case .smpte(let fps, let ticks):
            print("division: SMPTE \(fps)fps \(ticks)tpf")
        }
        let detection: (detection: EncodingDetector.Detection, diagnostic: Diagnostic)
        do {
            detection = try EncodingDetector().detect(
                file: file, riffInfo: riffInfo, budget: &budget
            )
        } catch {
            fputs("midi-cli: encoding detect failed: \(error)\n", stderr)
            return 1
        }
        diagnostics.append(detection.diagnostic)
        print(
            "encoding: \(encodingName(detection.detection.encoding)) "
                + "(\(detection.detection.method), \(detection.detection.confidence))"
        )
        do {
            let prescan = try PreScanner().scan(
                file, fileName: url.lastPathComponent, budget: &budget
            )
            diagnostics += prescan.diagnostics
            print("segments: \(prescan.segments.count)")
            for (index, verdicts) in prescan.segments.enumerated() {
                let ports = verdicts.keys.sorted().map { port in
                    let verdict = verdicts[port]!
                    return "p\(port)=\(verdict.standard)"
                        + (verdict.inherited ? "(inherited)" : "")
                }
                print("  [\(index)] ports: \(ports.joined(separator: " "))")
            }
        } catch {
            fputs("midi-cli: prescan failed: \(error)\n", stderr)
            return 1
        }
        // Per-segment merge + tempo + loop (Type 2: per track; else pooled).
        let merger = TrackMerger()
        let groups: [(index: Int, tracks: [ParsedMIDIFile.Track])]
        if file.format == .type2 {
            groups = file.tracks.enumerated().map { ($0.offset, [$0.element]) }
        } else {
            groups = [(0, file.tracks)]
        }
        let decoder = SysExDecoder()
        var sysExTally: [String: Int] = [:]
        var lcdMessages: [String] = []
        var noteCount = 0
        var sysExCount = 0
        for group in groups {
            let merged: [MergedEvent]
            do {
                merged = try merger.merge(
                    tracks: group.tracks, arena: file.arena, budget: &budget
                )
            } catch {
                fputs("midi-cli: merge failed: \(error)\n", stderr)
                return 1
            }
            let endTick = group.tracks.map { $0.endTick }.max() ?? 0
            let tempoMap = TempoMap(
                events: merged, division: file.timeDivision, endTick: endTick
            )
            let (loop, loopDiags) = LoopDetector.detect(
                events: merged, arena: file.arena, eotTick: endTick
            )
            diagnostics += loopDiags
            let duration = String(format: "%.3f", tempoMap.durationSeconds)
            let loopText =
                loop.enabled
                ? "loop \(loop.startTick)-\(loop.endTick)" : "no loop"
            print(
                "  [\(group.index)] ticks 0-\(endTick) (\(duration)s) "
                    + "events \(merged.count) \(loopText)"
            )
            for mergedEvent in merged {
                let event = mergedEvent.event
                switch event.kind {
                case .noteOn where event.data2 > 0:
                    noteCount += 1
                case .sysEx:
                    sysExCount += 1
                    guard let slice = event.payloadSlice else { continue }
                    for decoded in decoder.decode(file.arena[slice]).events {
                        sysExTally[sysExLabel(decoded), default: 0] += 1
                        if case .hardwareDisplay(let display) = decoded,
                            case .lcdText(_, let text) = display
                        {
                            lcdMessages.append(text)
                        }
                    }
                default:
                    break
                }
            }
        }
        print("notes: \(noteCount)  sysEx: \(sysExCount)")
        if !sysExTally.isEmpty {
            print("sysEx summary:")
            for key in sysExTally.keys.sorted() {
                print("  \(key): \(sysExTally[key]!)")
            }
        }
        if !lcdMessages.isEmpty {
            print("LCD messages (\(lcdMessages.count)):")
            for text in lcdMessages.prefix(20) {
                print("  \"\(text)\"")
            }
            if lcdMessages.count > 20 {
                print("  … +\(lcdMessages.count - 20) more")
            }
        }
        if !lyrics.lines.isEmpty {
            print("lyrics: \(lyrics.lines.count) lines")
            for line in lyrics.lines.prefix(5) {
                let bytes = Array(file.arena[line.slice])
                let text = EncodingDetector.decode(
                    bytes, as: detection.detection.encoding
                )
                print("  @\(line.tick) \"\(text)\"")
            }
            if lyrics.lines.count > 5 {
                print("  … +\(lyrics.lines.count - 5) more")
            }
        }
        if !diagnostics.isEmpty {
            print("diagnostics (\(diagnostics.count)):")
            for diagnostic in diagnostics {
                print("  [\(diagnostic.severity)] \(diagnostic.code): \(diagnostic.message)")
            }
        } else {
            print("diagnostics: none")
        }
        return 0
    }

    private static func encodingName(_ encoding: String.Encoding) -> String {
        switch encoding {
        case .utf8: return "UTF-8"
        case .ascii: return "ASCII"
        case .shiftJIS: return "Shift_JIS"
        case .windowsCP1252: return "windows-1252"
        default: return "IANA(\(encoding.description))"
        }
    }

    private static func sysExLabel(_ decoded: DecodedSysEx) -> String {
        switch decoded {
        case .reset(let marker): return "reset.\(marker)"
        case .gsRhythmPart: return "gs.rhythm"
        case .gsDrumKey: return "gs.drumKey"
        case .xgPartMode: return "xg.partMode"
        case .masterVolume: return "masterVolume"
        case .masterFineTuning: return "masterFineTuning"
        case .masterCoarseTuning: return "masterCoarseTuning"
        case .xgPartPan: return "xgPartPan"
        case .xgEffect: return "xg.effect"
        case .xgPartEffect: return "xg.partEffect"
        case .partCoarseTuning: return "partCoarseTuning"
        case .effect, .gsDelayParameter, .gsEQParameter, .gsPartEQ, .gsPartSend,
            .gsChorusParameter, .gsInsertionType, .gsInsertionParameter, .gsPartInsertion:
            return "effect"
        case .mtsPassthrough: return "mts.passthrough"
        case .scaleTuning: return "scaleTuning"
        case .hardwareDisplay: return "display"
        case .mt32ChannelAssignment: return "mt32.chanAssign"
        }
    }
}
