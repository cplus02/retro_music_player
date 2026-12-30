// SPDX-License-Identifier: GPL-3.0-or-later
// Standalone: rmp is an executable, not a dependency of MidiPlayerAppTests,
// and Package.swift has no rmp test target. After a debug build, run from
// the repo root (same recipe as Tests/TerminalSpectrumTests.swift):
// dir=$(mktemp -d)
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole .build/debug/RMPWire.o \
//   -emit-library -emit-module -module-name rmp -enable-testing Sources/rmp/*.swift -o "$dir/librmp.dylib"
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole -I "$dir" -L "$dir" -lrmp \
//   Tests/RMPTrackRoutingTests.swift -o "$dir/check" && "$dir/check"
import Foundation

@testable import rmp

@main
struct RMPTrackRoutingTests {
    static func main() {
        let catalog: [Row] = [
            ["id": "fluidsynth", "name": "FluidSynth"],
            ["id": "emu88:sc55", "name": "Roland SC-55"],
            ["id": "ymf262", "name": "Yamaha YMF262"],
        ]

        // MARK: Specified source (playlist/queue routing fields)

        // specifiedPlaybackSource wins; effective fields must not leak in.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "specifiedPlaybackSource": "fluidsynth",
                "specifiedStandard": NSNull(),
                "effectivePlaybackSource": "ymf262",
            ]) == "fluidsynth", "specifiedPlaybackSource")
        // routing.source is the fallback encoding of the same setting.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "routing": ["kind": "source", "source": "emu88:sc55"] as Row
            ]) == "emu88:sc55", "routing.source")
        // Legacy row: routing is null and only the effective (per-file)
        // source is known, so nothing is specified on this row.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "routing": NSNull(), "routingKind": NSNull(),
                "specifiedPlaybackSource": NSNull(), "isLegacyRouting": true,
                "effectiveRouting": ["kind": "source", "source": "fluidsynth"] as Row,
                "effectivePlaybackSource": "fluidsynth",
            ]) == nil, "legacy effective source is not specified")
        // Explicit automatic and standard routings specify no source.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "routing": ["kind": "automatic"] as Row, "routingKind": "automatic",
            ]) == nil, "automatic routing")
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "routing": ["kind": "standard", "standard": "gs"] as Row,
                "routingKind": "standard", "specifiedStandard": "gs",
            ]) == nil, "standard routing")
        // A routing-row read state carries the effective source in
        // playbackSource; that must not be mistaken for specified.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "routing": NSNull(), "routingKind": NSNull(),
                "specifiedPlaybackSource": NSNull(), "playbackSource": "fluidsynth",
                "isAuto": false,
            ]) == nil, "row playbackSource is effective, not specified")
        // Empty strings are automatic, not a source id.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "specifiedPlaybackSource": ""
            ]) == nil, "empty specified source")

        // MARK: Specified source (library-shaped rows)

        // track source read states for a library entry carry the saved
        // per-file source in playbackSource and no routing fields.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "playbackSource": "ymf262", "isAuto": false,
            ]) == "ymf262", "library playbackSource")
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "playbackSource": NSNull(), "isAuto": true,
            ]) == nil, "library automatic")
        // Library list rows emit neither field, so nothing is specified.
        precondition(
            TrackRouting.specifiedSourceID(in: [
                "id": "ABC", "category": "gs",
            ]) == nil, "library list row has no source field")

        // MARK: Synth column text

        // Specified source replaces the category text with the note name.
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "category": "gs", "specifiedPlaybackSource": "fluidsynth",
                ], sources: catalog, width: 12) == "♪ FluidSynth", "note fits at width 12")
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "specifiedPlaybackSource": "emu88:sc55"
                ], sources: catalog, width: 9) == "♪ Roland…", "note truncated at width 9")
        // Unavailable specified ids derive a name from the id itself.
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "specifiedPlaybackSource": "emu88:sc88pro"
                ], sources: catalog, width: 12) == "♪ sc88pro", "derived emu88 name")
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "specifiedPlaybackSource": "mt32:mt32pi"
                ], sources: catalog, width: 12) == "♪ mt32pi", "derived mt32 name")
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "specifiedPlaybackSource": "ymf262"
                ], sources: [], width: 12) == "♪ FM 音源", "derived backend name")
        // No specified source: original spec text is kept verbatim.
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "category": "gs", "routing": NSNull(), "routingKind": NSNull(),
                    "effectivePlaybackSource": "fluidsynth",
                ], sources: catalog, width: 9) == "GS", "unspecified keeps category")
        precondition(
            TrackRouting.synthColumnText(
                in: [
                    "standard": "mt32"
                ], sources: catalog, width: 9) == "MT-32", "unspecified keeps standard")
        precondition(
            TrackRouting.synthColumnText(in: [:], sources: catalog, width: 9) == "--",
            "unspecified empty row")
        // Truncation edges.
        precondition(TrackRouting.noteText(name: "FluidSynth", width: 0) == "", "width 0")
        precondition(TrackRouting.noteText(name: "FluidSynth", width: 1) == "♪", "width 1")
        precondition(TrackRouting.noteText(name: "FluidSynth", width: 2) == "♪", "width 2")
        precondition(TrackRouting.noteText(name: "FluidSynth", width: 3) == "♪ …", "width 3")
        precondition(TrackRouting.noteText(name: "", width: 9) == "♪", "empty name")

        // MARK: Y cycle (auto -> available sources -> auto)

        let available = ["fluidsynth", "emu88:sc55", "ymf262"]
        precondition(
            TrackRouting.nextSourceID(available: available, specified: nil)
                == "fluidsynth", "auto steps to first")
        precondition(
            TrackRouting.nextSourceID(available: available, specified: "fluidsynth")
                == "emu88:sc55", "first steps to second")
        precondition(
            TrackRouting.nextSourceID(available: available, specified: "ymf262")
                == nil, "last wraps to auto")
        precondition(
            TrackRouting.nextSourceArgument(available: available, specified: "ymf262")
                == "auto", "wrap argument is auto")
        precondition(
            TrackRouting.nextSourceID(available: available, specified: "gone")
                == nil, "unavailable specified steps to auto")
        precondition(
            TrackRouting.nextSourceArgument(available: [], specified: nil)
                == "auto", "no available sources")
        // Available list: order kept, blanks and duplicates dropped.
        precondition(
            TrackRouting.availableSourceIDs(in: [
                ["id": "fluidsynth"], ["id": ""], ["id": "fluidsynth"], ["id": "ymf262"],
            ]) == ["fluidsynth", "ymf262"], "available ids dedupe")
        precondition(
            TrackRouting.sourceName(forID: "ymf262", in: catalog) == "Yamaha YMF262",
            "catalog name wins over derived name")

        // MARK: C cycle (auto, gm, gm2, gs, mt32, xg)

        precondition(
            TrackRouting.standardCycle == ["auto", "gm", "gm2", "gs", "mt32", "xg"],
            "cycle order")
        var token = "auto"
        for expected in ["gm", "gm2", "gs", "mt32", "xg", "auto"] {
            token = TrackRouting.nextStandardToken(after: token)
            precondition(token == expected, "cycle step to \(expected)")
        }
        // Rows report the gm raw value as gm1; it normalizes to gm.
        precondition(
            TrackRouting.specifiedStandardToken(in: [
                "specifiedStandard": "gm1", "routingKind": "standard",
            ]) == "gm", "gm1 normalizes to gm")
        precondition(
            TrackRouting.nextStandardToken(in: [
                "specifiedStandard": "gm1"
            ]) == "gm2", "gm1 steps to gm2")
        precondition(
            TrackRouting.nextStandardToken(in: [
                "routing": ["kind": "standard", "standard": "mt32"] as Row
            ]) == "xg", "routing.standard mt32 steps to xg")
        // A row read state carries the effective standard in
        // standardOverride; unspecified rows still start from auto.
        precondition(
            TrackRouting.nextStandardToken(in: [
                "routing": NSNull(), "routingKind": NSNull(),
                "specifiedStandard": NSNull(), "standardOverride": "gs",
            ]) == "gm", "effective standard is not specified")
        // Library read states carry the saved per-file standard.
        precondition(
            TrackRouting.nextStandardToken(in: [
                "standardOverride": "gs"
            ]) == "mt32", "library standardOverride gs steps to mt32")
        precondition(
            TrackRouting.specifiedStandardToken(in: [
                "standardOverride": NSNull()
            ]) == "auto", "library no override is auto")
        precondition(TrackRouting.standardDisplay("auto") == "自動", "display auto")
        precondition(TrackRouting.standardDisplay("gm1") == "GM", "display gm1")
        precondition(TrackRouting.standardDisplay("mt32") == "MT-32", "display mt32")
    }
}
