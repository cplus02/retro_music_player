// SPDX-License-Identifier: GPL-3.0-or-later
// S04: non-fatal diagnostic model (ENGINE_SPEC §2.3 item 4).

/// Non-fatal note recorded while loading or playing; processing continues.
public struct Diagnostic: Sendable, Equatable {
    /// Severity of a diagnostic note.
    public enum Severity: String, Sendable, Equatable {
        case info
        case warning
    }

    public var severity: Severity
    public var code: DiagnosticCode
    public var location: DiagnosticLocation?
    public var message: String
    public let engineMessage: EngineMessage?

    public init(
        severity: Severity, code: DiagnosticCode, location: DiagnosticLocation? = nil,
        engineMessage: EngineMessage
    ) {
        self.severity = severity
        self.code = code
        self.location = location
        self.message = code.rawValue
        self.engineMessage = engineMessage
    }

    public init(
        severity: Severity,
        code: DiagnosticCode,
        location: DiagnosticLocation? = nil,
        message: String
    ) {
        self.severity = severity
        self.code = code
        self.location = location
        self.message = message
        self.engineMessage = nil
    }
}

/// Stable codes for test assertions (see §9.2).
public enum DiagnosticCode: String, Sendable, Equatable, CaseIterable {
    case truncatedTrack
    case missingEndOfTrack
    case trailingGarbage
    case malformedVLQ
    case runningStatusRecovered
    case unterminatedSysEx
    case unsupportedEscape
    case rolandChecksumFixed
    case encodingDetected
    case standardConflict
    case missingDrumPreset
    case missingMelodicPreset
    case presetFallback
    case gsMapSelectNoted
    case octaveTuningUnsupported
    case mtsTuningUnsupported
    case masterTuningUnsupported
    case unsupportedEffect
    case unsupportedDrumKeyParameter
    case portFolded
    case portDropped
    case orphanNoteOff
    case unclosedNoteAtEnd
    case invalidLoopMarker
    case embeddedDLSIgnored
    case notificationOverflow
    case prescanVerdict
    /// MT-32 setup pacing exceeded the silent-drive budget at load; the song
    /// plays while the remainder drains (notes may briefly predate setup).
    case mt32SetupDeferred
    /// A SoundFont stack path did not resolve to a loadable file; MIDIPlayerEngine
    /// dropped it (falling back to the default stack for that port when one
    /// resolves, else failing the load with `noSoundFont`).
    case soundFontMissing
    /// System sleep (or device loss) interrupted rendering; MIDIPlayerEngine mirrors to
    /// paused/failed and records it (wake stays paused, never auto-sounds).
    case audioSessionInterrupted
    /// A UI-issued control call failed (SettingsStore logs the engine error text here
    /// so FileSheet diagnostics keep it; the toast is transient).
    case controlError
    /// An MT-32 song fell back to FluidSynth mapping because the selected
    /// ROM set is missing (v1.8 A4 bug 3; `.automatic` only).
    case mu2000ROMFallback
    case mt32ROMFallback
    /// A backend's pre-render MIDI queue overflowed and events were
    /// dropped (AudioUnit backend; e.g. a black-MIDI burst landing on one
    /// tick). Playback continues; dropped events are lost for that burst.
    case midiQueueOverflow
    /// The ymfm OPL3 driver (ymf262) had no available voice; the note-on
    /// was dropped. Playback continues.
    case ymf262VoiceDropped
    /// The ymfm OPL3 driver (ymf262) ran out of voices and replaced a
    /// sounding note; playback continues.
    case ymf262VoiceStolen
    /// A live note-on overflowed its scan-sized ActiveNoteTracker FIFO;
    /// the oldest same-key record was evicted (diagnosed once per load).
    /// Playback continues; the evicted note's later Off takes the orphan
    /// path. Indicates scan/live depth divergence.
    case noteTrackerOverflow
    /// A live note-on arrived for a key the load-time scan never sized;
    /// it was dropped from tracking (diagnosed once per load) and its Off
    /// takes the orphan path.
    case noteTrackerUnseenKey
    /// The exclusive-render gate timed out (~200 ms) waiting for an
    /// in-flight render block; a control-side mutation proceeded without
    /// exclusivity (previous behavior). Indicates a render block far
    /// slower than normal, or a render thread stuck.
    case renderGateTimeout
    /// A PLAY5 (.M) sequence was converted at load. OPNA reproduces the
    /// original driver; any other backend plays plain MIDI notes.
    case play5Sequence
    /// A queued SoundFont preset update failed between releasing and
    /// re-acquiring the synth; the engine re-acquired it (or does so once the
    /// audio device is back) instead of leaving the song silent.
    case presetServiceFailed
    /// A loose MT-32 .syx patch bank beside the song was applied, skipped
    /// (the song already embeds DT1 writes), deduplicated, or unreadable.
    case mt32SyxPatchBank
    /// The user-selected FM (ymf262) WOPL bank could not be read; playback
    /// continues on the bundled bank. Not a preset fallback: no preset
    /// was substituted, so diagnostics must not count it as one.
    case fmBankUnreadable
    /// A per-song LoadOptions.playbackSource was invalid or its exact
    /// emu88/MT-32 model was unavailable; playback continues on the
    /// routing that would have applied without the override.
    case playbackSourceFallback
}

/// Optional source location of a diagnostic.
public struct DiagnosticLocation: Sendable, Equatable {
    public var track: Int?
    public var byteOffset: Int?
    public var tick: Int64?

    public init(track: Int? = nil, byteOffset: Int? = nil, tick: Int64? = nil) {
        self.track = track
        self.byteOffset = byteOffset
        self.tick = tick
    }
}

public enum BackendNameKey: String, Sendable, Equatable {
    case gmGS, fm, mt32, mu2000, pc98, system, external
}

public enum EngineMessage: Sendable, Equatable {
    case play5Converted(BackendNameKey)
    case missingROM
    case missingMU2000ROM
    case embeddedUnsupported(BackendNameKey)
    case bankEmbedded(String)
    case bankUnreadable(String)
    case bankTooLarge(String)
    case bankApplied(String, count: Int)
    case banksIgnored(String, count: Int)
}
