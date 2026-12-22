// SPDX-License-Identifier: GPL-3.0-or-later
// four-level loop detection per subsequence (ENGINE_SPEC §6.4).

import Foundation
import MidiEngineCore

/// Loop interval `[startTick, endTick)`; `enabled == false` never folds back.
public struct LoopRange: Sendable, Equatable {
    public var startTick: UInt32
    public var endTick: UInt32
    public var enabled: Bool

    public init(startTick: UInt32, endTick: UInt32, enabled: Bool) {
        self.startTick = startTick
        self.endTick = endTick
        self.enabled = enabled
    }

    public static let disabled = LoopRange(startTick: 0, endTick: 0, enabled: false)
}

/// Strict 4-level detector (§6.4). Only FF06 Marker text participates (never
/// lyrics/text); matching is case-insensitive over the four spellings
/// `loopstart`/`loopend`/`loop start`/`loop end`.
public enum LoopDetector {
    private enum MarkerKind { case start, end }

    private struct Marker {
        var tick: UInt32
        var kind: MarkerKind
    }

    public static func detect(
        events: [MergedEvent], arena: PayloadArena, eotTick: UInt32,
        fallbackStartTick: UInt32 = 0
    ) -> (range: LoopRange, diagnostics: [Diagnostic]) {
        var markers: [Marker] = []
        var cc111Tick: UInt32? = nil
        for merged in events {
            let event = merged.event
            if event.kind == .meta, event.data1 == 0x06,
                let slice = event.payloadSlice,
                let kind = classify(arena[slice])
            {
                markers.append(Marker(tick: event.tick, kind: kind))
            } else if event.kind == .controlChange, event.data1 == 111, cc111Tick == nil {
                cc111Tick = event.tick
            }
        }
        // Level 1: first valid start/end pair (end strictly after start).
        if let firstStart = markers.firstIndex(where: { $0.kind == .start }) {
            var diagnostics: [Diagnostic] = []
            var pairEndIndex: Int? = nil
            var invalidEnds: Set<Int> = []
            for index in (firstStart + 1)..<markers.count where markers[index].kind == .end {
                if markers[index].tick > markers[firstStart].tick {
                    pairEndIndex = index
                    break
                }
                invalidEnds.insert(index)
                diagnostics.append(
                    invalid(
                        tick: markers[index].tick,
                        message:
                            "loopEnd at tick \(markers[index].tick) is not after its loopStart; ignored"
                    ))
            }
            if let pairEnd = pairEndIndex {
                let startTick = markers[firstStart].tick
                for index in markers.indices
                where index != firstStart && index != pairEnd && !invalidEnds.contains(index) {
                    diagnostics.append(
                        invalid(
                            tick: markers[index].tick,
                            message:
                                "extra \(markers[index].kind == .start ? "loopStart" : "loopEnd") "
                                + "at tick \(markers[index].tick); using the first pair"
                        ))
                }
                let clampedEnd = min(markers[pairEnd].tick, eotTick)
                return (
                    LoopRange(
                        startTick: startTick, endTick: clampedEnd,
                        enabled: startTick < clampedEnd && startTick < eotTick
                    ),
                    diagnostics
                )
            }
            // Level 2: lone first start (all ends unusable, if any).
            for marker in markers where marker.kind == .end {
                diagnostics.append(
                    invalid(
                        tick: marker.tick,
                        message: "loopEnd at tick \(marker.tick) "
                            + "has no loopStart before it; ignored"
                    ))
            }
            for marker in markers.dropFirst(firstStart + 1) where marker.kind == .start {
                diagnostics.append(
                    invalid(
                        tick: marker.tick,
                        message: "extra loopStart at tick \(marker.tick); "
                            + "using the first"
                    ))
            }
            let startTick = markers[firstStart].tick
            return (
                LoopRange(startTick: startTick, endTick: eotTick, enabled: startTick < eotTick),
                diagnostics
            )
        }
        // No starts at all: every end is invalid.
        let diagnostics = markers.filter { $0.kind == .end }.map {
            invalid(
                tick: $0.tick, message: "loopEnd at tick \($0.tick) has no loopStart; ignored"
            )
        }
        // Level 3: first CC111.
        if let cc = cc111Tick {
            return (LoopRange(startTick: cc, endTick: eotTick, enabled: cc < eotTick), diagnostics)
        }
        // Level 4: whole segment (disabled when empty).
        let start = fallbackStartTick < eotTick ? fallbackStartTick : 0
        return (LoopRange(startTick: start, endTick: eotTick, enabled: eotTick > 0), diagnostics)
    }

    private static func classify(_ bytes: ArraySlice<UInt8>) -> MarkerKind? {
        guard let text = String(bytes: bytes, encoding: .ascii) else { return nil }
        switch text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(["\0"])))
            .lowercased()
        {
        case "loopstart", "loop start": return .start
        case "loopend", "loop end": return .end
        default: return nil
        }
    }

    private static func invalid(tick: UInt32, message: String) -> Diagnostic {
        Diagnostic(
            severity: .warning, code: .invalidLoopMarker,
            location: DiagnosticLocation(tick: Int64(tick)), message: message
        )
    }
}
