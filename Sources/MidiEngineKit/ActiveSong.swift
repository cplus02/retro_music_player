// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// The engine owns the live value; offline preparation builds a separate one.
struct ActiveSong: Sendable {
    var generation: UInt64
    var url: URL
    var originalSMF: Data? = nil
    var prepared: PreparedSong
    var streams: [[ScheduledEvent]]
    /// Per-segment base engines: chase computation replays from the
    /// target segment's own standards. Position-aligned with prepared.
    var baseEngines: [[CompatEngine]]
    /// Per-segment destination initial standards: SequencerEngine re-profiles
    /// at each Type 2 boundary.
    var perSegmentStandards: [[DestPortStandard]]
    /// Per-segment source standards (ActiveNoteTracker backend/route rebuilds).
    var perSegmentSource: [[MIDIStandard]]
    /// All detected standards including mid-song resets, before any lock.
    /// Empty for note-less fragments. Retained for live automatic rerouting.
    var detectedStandards: Set<MIDIStandard>
    var tracker: ActiveNoteTracker
    var routing: PortRouting
    var keyframes: [[KeyframeIndex]]
    var backends: [any AudioSynthBackend]
    var backendIDs: [BackendID]
    var stackPaths: [String]
    /// RMI embedded DLS (kept iff the load used it; backend rebuilds reuse it).
    var embeddedDLS: Data?
    /// AU selection (reused when setBackend rebuilds an audiounit backend).
    var auUnit: AudioUnitSelection
    /// MT-32 ROM sources this song loaded with (rebuild fidelity for
    /// setBackend; nil when the target is not mt32).
    var mt32ROMDirectory: URL?
    var mt32MachineID: String?
    var arena: PayloadArena
    var metadata: SongMetadata
    var lyrics: [[(tick: UInt32, text: String)]]
    var lyricsTimeline: LyricsTimeline
    var score: ScoreTimelineSnapshot
    var diagnostics: [Diagnostic]
    var loopApplies: [[LoopApply]]
    var loopNeedsPacing: [Bool]
    var catalogs: [PresetSourceID: PresetCatalog]
    // SoundFont hot-swap (v1.7): per-standard stacks actually in force, their file
    // identities, and the honest per-destination-port report.
    var soundFontProfileUsed: SoundFontProfile
    var explicitSoundFontPaths: [String]?
    var resolvedStacks: [MIDIStandard: [String]]
    var missingStacks: [MIDIStandard: [String]]
    var stackIdentities: [String: SoundFontFileIdentity]
    var soundFontReport: ActiveSoundFontReport?
    // MT-32 ROM (v1.8): only the per-song explicit LoadOptions override is stored;
    // nil means setBackend/apply read the latest saved settings.
    var mt32ROMOverrideDirectory: URL?
    var mt32ROMOverrideMachineID: String?
    var mt32ExplicitROMOverride: Bool
    var mt32ROMSet: MT32ROMSet?
    /// The live MT-32 device already holds the segment-0 setup DT1s (the load
    /// silent-drive drained): the RT stream withholds their live re-send
    /// (K2TEST10_10). Set once in prepare(); re-synced post-handoff via
    /// adoptLoopData after the seek chase restores the fresh device.
    var setupSysExPreloaded: Bool
    // Per-song LoadOptions.playbackSource resolution (rebuild fidelity:
    // setBackend / standard-change rebuilds re-apply the exact backend +
    // model instead of the saved global selection). `playbackBackend` is
    // nil when the song carried no override or the override fell back.
    var playbackSourceRaw: String? = nil
    var playbackBackend: BackendID? = nil
    /// Applied exact model: emu88 device key or MT-32 machine ID.
    var playbackModelID: String? = nil
    var playbackFellBack: Bool = false
    /// OPL3 mode the live FM backend was built with (meaningful only when
    /// `backendIDs == [.ymf262]`; lets `applyOplMode` skip a no-op rebuild).
    var oplMode: OPL3Mode = .professional
    /// FluidSynth options the live FluidSynth backend was built with.
    var fluidOptions: FluidSynthOptions = .default
}

extension ActiveSong {
    /// The live and offline paths share the data, not their rendering instances.
    func makeCommitPayload() -> CommitSongPayload {
        CommitSongPayload(
            song: SequencerSong(
                prepared: prepared, streams: streams,
                loopApplies: loopApplies, loopNeedsPacing: loopNeedsPacing,
                lyrics: lyrics,
                perSegmentStandards: perSegmentStandards,
                setupSysExPreloaded: setupSysExPreloaded
            ),
            midiBackends: backends.map { $0 as any MIDISinkBackend },
            engines: segment0Engines(), tracker: tracker,
            router: routing
        )
    }

    /// Segment-0 engines for a commit payload. A degenerate empty song
    /// (zero-track Type 2 concatenated) has no segments and thus no base
    /// engines; fabricate one inert GM engine per backend so the
    /// backends/engines alignment invariant holds (never called — the
    /// sequencer's advance guard returns on empty segments).
    private func segment0Engines() -> [CompatEngine] {
        if let first = baseEngines.first { return first }
        return backends.map { backend in
            CompatEngine(profiles: [(.gm1, backend.capabilities, [:])])
        }
    }

    func telemetryEnrichment() -> [TelemetryEnrichment] {
        // Fan-in: destination (port, channel) -> contributing source channels.
        // Sized by each backend's supported ports (telemetry buckets exist for
        // all of them; unused ones simply yield empty lists).
        let sourcePortCount = metadata.standards.count
        return backendIDs.enumerated().map { backendIndex, backendID in
            let backend = backends[backendIndex]
            let ports = (0..<backend.supportedPortCount).map { UInt8($0) }
            var sources = [[[UInt8]]](
                repeating: [[UInt8]](repeating: [], count: 16),
                count: backend.supportedPortCount
            )
            for sourcePort in 0..<sourcePortCount {
                for channel in 0..<16 {
                    guard
                        let dest = routing[UInt8(sourcePort), UInt8(channel)],
                        dest.backend == UInt8(backendIndex),
                        Int(dest.port) < sources.count
                    else { continue }
                    sources[Int(dest.port)][Int(dest.channel & 0x0F)].append(
                        contentsOf: [UInt8(sourcePort), UInt8(channel)]
                    )
                }
            }
            return TelemetryEnrichment(
                backendID: backendID, ports: ports,
                catalog: Self.mergedCatalog(
                    catalogs, dlsOnTop: embeddedDLS != nil),
                sources: sources,
                // Classification uses the existing per-source content check, not a filename.
                customFonts: Dictionary(uniqueKeysWithValues: stackPaths.enumerated().compactMap { index, path in
                    let source = PresetSourceID(rawValue: index + 1)
                    guard catalogs[source]?.bundledGeneralUserOnly == false else { return nil }
                    return (source, URL(fileURLWithPath: path).lastPathComponent)
                })
            )
        }
    }

    /// Merges per-source catalogs top-down (first writer wins per slot —
    /// matches the SF2 stack order FluidSynthBackend loads). Embedded DLS source 1000 is
    /// appended first when requested so it stays above the file stack.
    private static func mergedCatalog(
        _ catalogs: [PresetSourceID: PresetCatalog], dlsOnTop: Bool = false
    ) -> PresetCatalog {
        var merged = PresetCatalog(entries: [])
        let memorySource = FluidSynthBackend.memoryDLSSource
        if dlsOnTop, let dls = catalogs[memorySource] {
            for entry in dls.entries { merged.append(entry) }
        }
        for source in catalogs.keys.sorted(by: { $0.rawValue < $1.rawValue })
        where !(dlsOnTop && source == memorySource) {
            for entry in catalogs[source]?.entries ?? [] {
                merged.append(entry)
            }
        }
        return merged
    }
}
