// SPDX-License-Identifier: GPL-3.0-or-later
// public configuration + state + snapshot types (ENGINE_SPEC §2.3).
//
// This file is MIDIPlayerEngine's types home: selections, options, profiles, player state,
// metadata, timelines, summaries, and the A3/A4 UI snapshots. The actor
// (`MIDIPlayerEngine`) and publisher (`TelemetryPublisher`) consume these;
// UI/CLI import only this file's vocabulary plus the actor.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

// MARK: - Backend selection (software backends; CoreMIDI is P2)

/// Backend identity (stable raw values for UI/CLI).
public enum BackendID: String, Sendable, Equatable, Hashable, CaseIterable {
    case fluidsynth
    /// Automatic GM/GS emulation; no separate sound-source menu row.
    case emu88
    /// ymfm OPL3; the only FM engine.
    case ymf262
    case mt32
    case mu2000
    /// PLAY5 (.M) songs on an emulated YM2203. Chosen by the format under
    /// `.automatic`; never listed as a sound-source row.
    case opna
    case audiounit
    /// Phase 2 (A1): selectable nowhere in Phase 1; MIDIPlayerEngine errors honestly.
    case coremidi
}

/// Backend selection (§2.3: automatic resolves once per load).
public enum BackendSelection: Sendable, Equatable {
    case automatic
    case fixed(BackendID)
}

/// OPL3 (YMF262) synthesis mode (§ FM source settings). `.original` is the
/// single-chip ymfmidi 0.6.0 upstream model; `.professional` is the
/// multi-chip enhanced model and the default. Stored on the engine only
/// (like `setOplBankPath`); the caller rebuilds the backend to apply it.
public enum OPL3Mode: String, Sendable, CaseIterable {
    case original
    case professional
}

/// One export's OPL3 (ymfm262) controls, snapshotted once by the caller.
/// Passed to `renderOffline(oplSettings:)`; never written back to the
/// engine's saved controls. A nil `bankPath` in an explicit snapshot means
/// the bundled bank — it does not fall back to the saved user bank.
public struct OPL3Settings: Sendable, Equatable {
    public var mode: OPL3Mode
    public var bankPath: String?

    public init(mode: OPL3Mode, bankPath: String?) {
        self.mode = mode
        self.bankPath = bankPath
    }

    public static func validateBank(at url: URL) throws {
        try validateWOPLBank(at: url)
    }
}

// MARK: - Load options (per-load overrides; nil = saved value)

public struct LoadOptions: Sendable, Equatable {
    public var sequenceMode: SequenceMode
    /// Global lock (saved across loads when passed).
    public var standardOverride: MIDIStandard?
    /// This song's own standard (playlist override). Applies to this load only
    /// and never becomes the saved global lock.
    public var songStandard: MIDIStandard?
    public var backend: BackendSelection?
    /// Per-song sound-source override (this load only; never saved as a
    /// global setting). Either a `BackendID` raw value ("fluidsynth",
    /// "emu88", "ymf262", "mt32", "mu2000", "opna", "audiounit") or an
    /// exact-model form "emu88:<deviceKey>" / "mt32:<machineID>". When the
    /// string is invalid or the exact model is unavailable, the load
    /// falls back to the routing that would have applied without it and
    /// records a `.playbackSourceFallback` diagnostic (see
    /// `MIDIPlayerEngine.currentPlaybackSourceReport()`). Offline export
    /// is stricter: `renderOffline` throws
    /// `PlaybackSourceUnavailableError` instead of writing the fallback
    /// routing's audio, so a specified source is never silently swapped.
    public var playbackSource: String?
    public var transpose: Int8?
    public var tempoScale: Double?
    public var loopMode: LoopMode?
    /// RMI embedded DLS stacked on top (default true, §3.1).
    public var useEmbeddedDLS: Bool
    /// SoundFont stack override (nil = profile default).
    public var soundFonts: [String]?
    /// Audio Unit selection (used only when the target is audiounit).
    public var auUnit: AudioUnitSelection
    /// MT-32 ROM directory override (MT-32 BYOR; nil = saved value, then
    /// MIDI_PLAYER_MT32_ROM). Used only when the target is mt32.
    public var mt32ROMDirectory: URL?
    /// MT-32 machine override (MT-32 manual set selection; nil = priority
    /// best (CM-32L > MT-32 New > MT-32 Old)).
    public var mt32MachineID: String?
    /// Leading-silence trim (default false — no surprise skips).
    public var trimLeadingSilence: Bool
    /// Forced lyric/text encoding (nil = auto-detect).
    public var forcedEncoding: String.Encoding?
    /// Optional FluidSynth options override (nil = engine's saved options).
    public var fluidOptions: FluidSynthOptions?

    public init(
        sequenceMode: SequenceMode = .single(0),
        standardOverride: MIDIStandard? = nil,
        songStandard: MIDIStandard? = nil,
        backend: BackendSelection? = nil,
        playbackSource: String? = nil,
        transpose: Int8? = nil,
        tempoScale: Double? = nil,
        loopMode: LoopMode? = nil,
        useEmbeddedDLS: Bool = true,
        soundFonts: [String]? = nil,
        auUnit: AudioUnitSelection = .default,
        mt32ROMDirectory: URL? = nil,
        mt32MachineID: String? = nil,
        trimLeadingSilence: Bool = false,
        forcedEncoding: String.Encoding? = nil,
        fluidOptions: FluidSynthOptions? = nil
    ) {
        self.sequenceMode = sequenceMode
        self.standardOverride = standardOverride
        self.songStandard = songStandard
        self.backend = backend
        self.playbackSource = playbackSource
        self.transpose = transpose
        self.tempoScale = tempoScale
        self.loopMode = loopMode
        self.useEmbeddedDLS = useEmbeddedDLS
        self.soundFonts = soundFonts
        self.auUnit = auUnit
        self.mt32ROMDirectory = mt32ROMDirectory
        self.mt32MachineID = mt32MachineID
        self.trimLeadingSilence = trimLeadingSilence
        self.forcedEncoding = forcedEncoding
        self.fluidOptions = fluidOptions
    }
}

/// Parsed form of `LoadOptions.playbackSource`.
///
/// - `.backend(id)`: a bare `BackendID` raw value (backend matched
///   case-insensitively; model follows the global selection).
/// - `.emu88(modelID)` / `.mt32(machineID)`: exact-model forms; the model
///   token is matched verbatim (emu88 device keys and MT-32 machine IDs
///   are lowercase) and contains no whitespace or further colon.
/// - `.invalid`: a non-nil string that is empty, names an unknown
///   backend, attaches a model to a backend that takes none, or has an
///   empty model token. Callers fall back to the original routing.
///
/// This is the one shared parser/query for `LoadOptions.playbackSource`:
/// the App and CLI read routing facts through it instead of splitting the
/// raw string (or switching over `BackendID`) locally.
public enum PlaybackSourceRequest: Sendable, Equatable {
    case none
    case invalid
    case backend(BackendID)
    case emu88(modelID: String)
    case mt32(machineID: String)

    public static func parse(_ raw: String?) -> PlaybackSourceRequest {
        guard let raw else { return .none }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .invalid }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard let id = BackendID(rawValue: String(parts[0]).lowercased()) else {
                return .invalid
            }
            return .backend(id)
        case 2:
            let model = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty,
                !model.contains(where: { $0.isWhitespace })
            else { return .invalid }
            switch String(parts[0]).lowercased() {
            case "emu88": return .emu88(modelID: model)
            case "mt32": return .mt32(machineID: model)
            default: return .invalid
            }
        default:
            return .invalid
        }
    }

    /// The backend this request names, if it is a well-formed request at
    /// all (`.emu88(model)` / `.mt32(machine)` name their fixed backend).
    /// nil for `.none` and `.invalid`.
    public var backendID: BackendID? {
        switch self {
        case .none, .invalid: nil
        case .backend(let id): id
        case .emu88: .emu88
        case .mt32: .mt32
        }
    }

    /// The exact-model token (emu88 device key / MT-32 machine ID), if any.
    public var modelID: String? {
        switch self {
        case .emu88(let model), .mt32(let model): model
        case .none, .invalid, .backend: nil
        }
    }

    /// Whether this request can be rendered offline exactly as specified,
    /// judging only what is statically knowable from the request itself:
    /// a malformed string never can; `.coremidi` never can (an external
    /// device has no local audio to render); MT-32 can only when a complete
    /// ROM set is installed (`mt32ROMsAvailable`). Availability only a
    /// backend build can prove (an exact emu88 model, MU-2000 ROMs, one
    /// specific MT-32 machine) is deliberately not guessed here —
    /// `renderOffline` re-checks the prepared song and throws
    /// `PlaybackSourceUnavailableError` when the specified source was
    /// not applied. `.none` follows the surrounding routing as usual.
    public func canRenderOffline(mt32ROMsAvailable: Bool) -> Bool {
        switch self {
        case .none: true
        case .invalid: false
        case .backend(.coremidi): false
        case .backend(.mt32): mt32ROMsAvailable
        case .mt32: mt32ROMsAvailable
        case .backend, .emu88: true
        }
    }
}

/// `renderOffline` rejected a specified `LoadOptions.playbackSource`:
/// the string was invalid, or the exact backend/model it named could not
/// be built, so preparation fell back to the surrounding routing. Offline
/// export throws this instead of writing another source's audio into the
/// file; live playback keeps its documented fallback. `requested` is the
/// trimmed string as passed; `backendID` is the backend it named (nil
/// when the string did not parse to one).
public struct PlaybackSourceUnavailableError: Error, LocalizedError, Sendable, Equatable {
    public var requested: String
    public var backendID: BackendID?

    public init(requested: String, backendID: BackendID?) {
        self.requested = requested
        self.backendID = backendID
    }

    public var errorDescription: String? {
        "playbackSource '\\(requested)' is invalid or unavailable; "
            + "offline export refuses to substitute another sound source"
    }
}

// MARK: - SoundFont profiles (per-standard stacks + default)

/// SoundFont stacks (MIDIPlayerEngine loads each distinct stack once per candidate).
public struct SoundFontProfile: Sendable, Equatable {
    /// Default stack (used unless a standard overrides it).
    public var defaultStack: [String]
    /// Per-standard stack overrides (rarely more than one distinct stack).
    public var perStandard: [MIDIStandard: [String]]

    /// True only for the application's unmodified fallback SoundFont stack.
    /// A user-selected stack keeps priority over automatic GM/GS emulation.
    public var isDefaultStack: Bool

    public init(
        defaultStack: [String], perStandard: [MIDIStandard: [String]] = [:],
        isDefaultStack: Bool = false
    ) {
        self.isDefaultStack = isDefaultStack
        self.defaultStack = defaultStack
        self.perStandard = perStandard
    }

    public func stack(for standard: MIDIStandard) -> [String] {
        perStandard[standard] ?? defaultStack
    }

    /// Distinct stacks in first-use order (MIDIPlayerEngine loads each once).
    public var distinctStacks: [[String]] {
        var seen: [[String]] = []
        for stack in [defaultStack] + perStandard.values {
            if !seen.contains(stack) {
                seen.append(stack)
            }
        }
        return seen
    }
}

// MARK: - SoundFont inspection + runtime reports (SoundFont hot-swap / v1.7 A2)

/// RIFF header summary (never decodes samples).
public struct SoundFontInfo: Sendable, Equatable {
    public enum Format: String, Sendable, Equatable, Codable {
        case sf2, sf3, dls
    }
    public var format: Format
    /// RIFF INFO/INAM (nil when the file has no name chunk).
    public var name: String?
    /// RIFF INFO/ICOP (license display).
    public var copyright: String?
    public var presetCount: Int
    /// SF2/SF3 preset bank 128, or the DLS instrument drum flag.
    public var hasDrumBank: Bool
    public var fileSize: Int64

    public init(
        format: Format, name: String?, copyright: String?, presetCount: Int,
        hasDrumBank: Bool, fileSize: Int64
    ) {
        self.format = format
        self.name = name
        self.copyright = copyright
        self.presetCount = presetCount
        self.hasDrumBank = hasDrumBank
        self.fileSize = fileSize
    }
}

/// One destination port's effective SoundFont stack.
public struct PortSoundFontInfo: Sendable, Equatable {
    public var destinationPort: UInt8
    public var effectiveStandard: MIDIStandard
    /// Loaded paths, top of the stack first.
    public var loadedPaths: [String]
    public var missingPaths: [String]

    public init(
        destinationPort: UInt8, effectiveStandard: MIDIStandard,
        loadedPaths: [String], missingPaths: [String]
    ) {
        self.destinationPort = destinationPort
        self.effectiveStandard = effectiveStandard
        self.loadedPaths = loadedPaths
        self.missingPaths = missingPaths
    }
}

/// What the live FluidSynth song actually uses (UI honesty panel).
public struct ActiveSoundFontReport: Sendable, Equatable {
    public var perPort: [PortSoundFontInfo]
    /// RMI embedded DLS is stacked above every profile layer for this song.
    public var embeddedDLSOnTop: Bool

    public init(perPort: [PortSoundFontInfo], embeddedDLSOnTop: Bool) {
        self.perPort = perPort
        self.embeddedDLSOnTop = embeddedDLSOnTop
    }
}

/// `setSoundFontProfile` outcome (v1.7 A2/A3).
public enum SoundFontApplyResult: Sendable, Equatable {
    /// No live song, non-FluidSynth backend, or an explicit LoadOptions stack.
    case savedOnly
    /// The live FluidSynth song's effective stacks/order did not change.
    case unchanged
    /// Candidate handed off and chased successfully.
    case applied(ActiveSoundFontReport)
    /// A concurrent load committed a new song before this edit could commit.
    case cancelledBySongChange
}

// MARK: - MT-32 ROM DTOs (MT-32 ROM / v1.8 A3; App never imports MidiBackends)

/// ROM family priority (CM-32L > MT-32 New > MT-32 Old).
public enum MT32ROMFamily: String, Sendable, Equatable, CaseIterable {
    case cm32l
    case mt32New
    case mt32Old
    case unknown
}

/// One missing ROM component (incomplete-set hints).
public enum MT32ROMPart: String, Sendable, Equatable {
    case control
    case pcm
    case reverb
}

/// A complete, backend-loadable control + PCM pair.
public struct MT32ROMSetInfo: Sendable, Equatable {
    public var machineID: String
    public var family: MT32ROMFamily
    public var controlDescription: String
    public var pcmDescription: String
    /// 40-character lowercase hex SHA-1.
    public var controlSHA1: String
    public var pcmSHA1: String

    public init(
        machineID: String, family: MT32ROMFamily, controlDescription: String,
        pcmDescription: String, controlSHA1: String, pcmSHA1: String
    ) {
        self.machineID = machineID
        self.family = family
        self.controlDescription = controlDescription
        self.pcmDescription = pcmDescription
        self.controlSHA1 = controlSHA1
        self.pcmSHA1 = pcmSHA1
    }
}

/// Partial ROM set (kept in the managed library for later completion).
public struct MT32IncompleteROMInfo: Sendable, Equatable {
    public var machineID: String
    public var family: MT32ROMFamily
    public var hasControl: Bool
    public var hasPCM: Bool
    public var hasReverb: Bool

    public init(
        machineID: String, family: MT32ROMFamily, hasControl: Bool, hasPCM: Bool,
        hasReverb: Bool = false
    ) {
        self.machineID = machineID
        self.family = family
        self.hasControl = hasControl
        self.hasPCM = hasPCM
        self.hasReverb = hasReverb
    }

    public var missing: MT32ROMPart {
        if !hasControl { return .control }
        return hasPCM ? .reverb : .pcm
    }
}

/// One recognized LA source file (managed library copies as <sha1>.rom).
public struct MT32IdentifiedROMFile: Sendable, Equatable {
    public var sourceURL: URL
    public var sha1: String
    public var matchedMachineIDs: [String]

    public init(sourceURL: URL, sha1: String, matchedMachineIDs: [String]) {
        self.sourceURL = sourceURL
        self.sha1 = sha1
        self.matchedMachineIDs = matchedMachineIDs
    }
}

/// Background inspection result; never mutates engine state.
public struct MT32ROMInspection: Sendable, Equatable {
    /// Priority-sorted complete sets (CM-32L > MT-32 New > MT-32 Old).
    public var complete: [MT32ROMSetInfo]
    public var incomplete: [MT32IncompleteROMInfo]
    public var identifiedFiles: [MT32IdentifiedROMFile]
    public var unrecognized: [URL]

    public init(
        complete: [MT32ROMSetInfo] = [], incomplete: [MT32IncompleteROMInfo] = [],
        identifiedFiles: [MT32IdentifiedROMFile] = [], unrecognized: [URL] = []
    ) {
        self.complete = complete
        self.incomplete = incomplete
        self.identifiedFiles = identifiedFiles
        self.unrecognized = unrecognized
    }
}

/// What the live backend actually uses (separate from "identified").
public enum MT32ROMActiveReport: Sendable, Equatable {
    case notInUse
    /// MT-32 ports exist but FluidSynth §5.6 mapping is playing them.
    case fallbackMapping(requestedMachineID: String?)
    /// The live MT32Backend's loaded set.
    case active(MT32ROMSetInfo)
}

/// What a load actually did with `LoadOptions.playbackSource`
/// (query via `MIDIPlayerEngine.currentPlaybackSourceReport()`; the
/// matching fallback also appears as a `.playbackSourceFallback`
/// diagnostic). `requested` is the trimmed string as passed (nil when
/// the song carried no override); `backendID`/`modelID` describe the
/// backend actually sounding at query time — `modelID` is the live
/// emu88 device key or MT-32 machine ID, nil for other backends.
/// `fellBack` is true when an override was requested but not fully
/// applied (invalid string, or the exact model unavailable), even if
/// the fallback routing happens to land on the same backend.
public struct PlaybackSourceReport: Sendable, Equatable {
    public var requested: String?
    public var backendID: BackendID?
    public var modelID: String?
    public var fellBack: Bool

    public init(
        requested: String? = nil, backendID: BackendID? = nil,
        modelID: String? = nil, fellBack: Bool = false
    ) {
        self.requested = requested
        self.backendID = backendID
        self.modelID = modelID
        self.fellBack = fellBack
    }
}

/// `applyMT32ROMSelection()` outcome.
public enum MT32ROMApplyResult: Sendable, Equatable {
    case notUsingMT32
    case unchanged(MT32ROMSetInfo)
    case applied(MT32ROMSetInfo)
    case cancelledBySongChange
}

// MARK: - Player state (§2.3 machine)

public enum MIDIPlayerState: Sendable, Equatable {
    case idle
    case loading
    case ready
    case playing
    case paused
    case ended
    /// Running failure only (device/backend died mid-play — never load errors).
    case failed(EngineError)
}

// MARK: - Song metadata + timelines (MIDIPlayerEngine builds at load)

public struct SongMetadata: Sendable, Equatable {
    public var title: String
    public var url: URL?
    /// Container + type ("SMF Type 1", "RMI", "KAR", …).
    public var formatDescription: String
    /// Typed container parsed from the file. Logic must use this, not
    /// `formatDescription` (a display label).
    public var container: SongContainer
    /// Full-song 1.0x seconds (concatenated when Type 2).
    public var durationSeconds: Double
    public var segmentCount: Int
    public var trackCount: Int
    /// Effective detected standard per source port (selected segments merged;
    /// unused ports read .gm1 — the same array MIDIPlayerEngine routes with).
    public var standards: [MIDIStandard]
    /// True when every selected segment's every port reads MT-32 — the same
    /// strict rule the automatic engine uses to ask for the MT-32 emulator.
    public var allSegmentsMT32: Bool
    /// Text encoding used for names/lyrics (nil = plain ASCII/UTF-8).
    public var encodingName: String?
    /// Prepared events contain MT-32 timbre data, not just setup messages.
    /// This is independent of the current backend and live part selection.
    public var mt32CustomTimbres: Bool
    /// File name of the applied .syx bank, when one was applied.
    public var mt32SyxBankName: String?

    public init(
        title: String, url: URL? = nil, formatDescription: String, container: SongContainer,
        durationSeconds: Double,
        segmentCount: Int, trackCount: Int, standards: [MIDIStandard],
        allSegmentsMT32: Bool = false, encodingName: String? = nil,
        mt32CustomTimbres: Bool = false, mt32SyxBankName: String? = nil
    ) {
        self.title = title
        self.url = url
        self.formatDescription = formatDescription
        self.container = container
        self.durationSeconds = durationSeconds
        self.segmentCount = segmentCount
        self.trackCount = trackCount
        self.standards = standards
        self.allSegmentsMT32 = allSegmentsMT32
        self.encodingName = encodingName
        self.mt32CustomTimbres = mt32CustomTimbres
        self.mt32SyxBankName = mt32SyxBankName
    }
}

/// One lyric line in song time (MIDIPlayerEngine converts ticks via the segment map).
public struct LyricLine: Sendable, Equatable {
    public var songSeconds: Double
    public var text: String

    public init(songSeconds: Double, text: String) {
        self.songSeconds = songSeconds
        self.text = text
    }
}

/// Full lyric timeline (UI scrolls/highlights; MIDIPlayerEngine also streams lines live).
public struct LyricsTimeline: Sendable, Equatable {
    public var lines: [LyricLine]

    public init(lines: [LyricLine] = []) {
        self.lines = lines
    }
}

/// Diagnostics accumulated for the live song + drop counts (ring + stream
/// overflows stay queryable even when every notification was lost, §2.3).
public struct DiagnosticsSummary: Sendable, Equatable {
    public var diagnostics: [Diagnostic]
    public var droppedNotifications: Int

    public init(diagnostics: [Diagnostic] = [], droppedNotifications: Int = 0) {
        self.diagnostics = diagnostics
        self.droppedNotifications = droppedNotifications
    }
}

// MARK: - A3 score snapshot (ScoreView reads this — never MIDI)

/// One measure boundary (UI barlines + position mapping).
public struct MeasureBoundary: Sendable, Equatable {
    public var tick: UInt32
    public var seconds: Double

    public init(tick: UInt32, seconds: Double) {
        self.tick = tick
        self.seconds = seconds
    }
}

/// A3: per-segment score timelines + measure ticks/seconds (O(log N) UI).
public struct ScoreTimelineSnapshot: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        /// File track index (Type 2) or 0.
        public var index: Int
        public var timeline: ScoreTimeline
        /// Measure start boundaries (+ song end as the fencepost).
        public var measures: [MeasureBoundary]
        /// Tempo changes (segment-local ticks, ascending) for the live BPM readout.
        public var tempoSegments: [TempoMap.TempoSegment] = []

        public init(
            index: Int, timeline: ScoreTimeline, measures: [MeasureBoundary],
            tempoSegments: [TempoMap.TempoSegment] = []
        ) {
            self.index = index
            self.timeline = timeline
            self.measures = measures
            self.tempoSegments = tempoSegments
        }
    }

    public var segments: [Segment]

    public init(segments: [Segment] = []) {
        self.segments = segments
    }
}

// MARK: - A4 enriched channel telemetry (float-bar fields included)

/// Destination key (MIDIPlayerEngine maps SequencerEngine's backend index to BackendID).
public struct DestinationKey: Sendable, Equatable, Hashable {
    public var backend: BackendID
    public var destPort: UInt8
    public var destChannel: UInt8

    public init(backend: BackendID, destPort: UInt8, destChannel: UInt8) {
        self.backend = backend
        self.destPort = destPort
        self.destChannel = destChannel
    }
}

/// A4: one destination channel's full UI state (SequencerEngine live fields + MIDIPlayerEngine
/// enrichment: peaks merged, preset name from catalogs, source fan-in).
public struct ChannelTelemetrySnapshot: Sendable, Equatable {
    public var key: DestinationKey
    public var program: UInt8
    public var bankMSB: UInt8
    public var bankLSB: UInt8
    public var isDrum: Bool
    public var activeMaskLo: UInt64
    public var activeMaskHi: UInt64
    public var volume: UInt8
    public var pan: UInt8
    public var reverbSend: UInt8
    public var chorusSend: UInt8
    public var effects: ChannelEffectsSnapshot
    public var insertionName: String? { effects.insertionType.flatMap(GSInsertionProgram.name) }
    public var pitchBend: UInt16
    public var lastFallback: PresetFallbackInfo?
    public var peakL: Float
    public var peakR: Float
    /// Resolved preset display name (catalog → standard table → program).
    public var presetName: String
    public enum PresetOrigin: Sendable, Equatable {
        case soundFont(String), embeddedDLS, customTimbre
    }
    public var presetOrigin: PresetOrigin?
    /// Source (port, channel)s fanning into this destination.
    public var sourceChannels: [(port: UInt8, channel: UInt8)]

    public init(
        key: DestinationKey, program: UInt8, bankMSB: UInt8, bankLSB: UInt8,
        isDrum: Bool, activeMaskLo: UInt64, activeMaskHi: UInt64, volume: UInt8,
        pan: UInt8, reverbSend: UInt8, chorusSend: UInt8, pitchBend: UInt16,
        lastFallback: PresetFallbackInfo?, peakL: Float, peakR: Float,
        presetOrigin: PresetOrigin? = nil,
        presetName: String, sourceChannels: [(port: UInt8, channel: UInt8)],
        effects: ChannelEffectsSnapshot = .init()
    ) {
        self.key = key
        self.program = program
        self.bankMSB = bankMSB
        self.bankLSB = bankLSB
        self.isDrum = isDrum
        self.activeMaskLo = activeMaskLo
        self.activeMaskHi = activeMaskHi
        self.volume = volume
        self.pan = pan
        self.reverbSend = reverbSend
        self.chorusSend = chorusSend
        self.effects = effects
        self.pitchBend = pitchBend
        self.lastFallback = lastFallback
        self.peakL = peakL
        self.peakR = peakR
        self.presetName = presetName
        self.presetOrigin = presetOrigin
        self.sourceChannels = sourceChannels
    }

    public static func == (lhs: ChannelTelemetrySnapshot, rhs: ChannelTelemetrySnapshot) -> Bool {
        lhs.key == rhs.key && lhs.program == rhs.program && lhs.bankMSB == rhs.bankMSB
            && lhs.bankLSB == rhs.bankLSB && lhs.isDrum == rhs.isDrum
            && lhs.activeMaskLo == rhs.activeMaskLo && lhs.activeMaskHi == rhs.activeMaskHi
            && lhs.volume == rhs.volume && lhs.pan == rhs.pan
            && lhs.reverbSend == rhs.reverbSend && lhs.chorusSend == rhs.chorusSend
            && lhs.effects == rhs.effects
            && lhs.pitchBend == rhs.pitchBend && lhs.lastFallback == rhs.lastFallback
            && lhs.peakL == rhs.peakL && lhs.peakR == rhs.peakR
            && lhs.presetName == rhs.presetName && lhs.presetOrigin == rhs.presetOrigin
            && lhs.sourceChannels.elementsEqual(
                rhs.sourceChannels, by: { $0.port == $1.port && $0.channel == $1.channel }
            )
    }
}

// MARK: - Stream envelopes (§2.3: every item carries generation + sequence)

/// One sequenced notification (bounded streams; MIDIPlayerEngine assigns both counters).
public struct SequencedUpdate<Payload: Sendable>: Sendable {
    public var generation: UInt64
    public var sequence: UInt64
    public var payload: Payload

    public init(generation: UInt64, sequence: UInt64, payload: Payload) {
        self.generation = generation
        self.sequence = sequence
        self.payload = payload
    }
}

extension SequencedUpdate: Equatable where Payload: Equatable {}

// MARK: - MT-32 pacing gate (MT32Backend conforms; default resumes immediately)

/// command channel SysEx-pacing drain gate (Phase 1D implements for MT32Backend; all other
/// backends need no pacing, so the default is a no-op — correct, not a stub).
public protocol PacingGate: Sendable {
    /// Waits until the backend's pacing queue drains (or throws on error).
    func waitForDrain() async throws
}

/// Immediate gate (FluidSynth/FM/AU: no pacing exists).
public struct ImmediatePacingGate: PacingGate, Sendable {
    public init() {}
    public func waitForDrain() async throws {}
}
