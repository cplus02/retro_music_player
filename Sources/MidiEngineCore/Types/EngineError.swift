// SPDX-License-Identifier: GPL-3.0-or-later
// S04: cross-module error model (ENGINE_SPEC §2.3).

/// Errors returned by engine operations. A returned error means *that
/// operation* failed; it never implies playback halted (see §2.3).
public enum EngineError: Error, Sendable, Equatable {
    /// File could not be read (path or reason in payload).
    case fileReadFailed(String)
    /// Bytes are not a supported MIDI container, or violate hard format rules.
    case invalidMIDIFormat(String)
    /// A defensive limit or the 1 GiB work budget was exceeded.
    case limitExceeded(String)
    /// The FluidSynth path has no usable SoundFont at all.
    case noSoundFont
    /// `.fixed(.mt32)` (or MT-32 selection) without usable ROMs.
    case romUnavailable
    /// `.fixed(.mu2000)` without a complete MU-2000 ROM set.
    case mu2000ROMUnavailable
    /// A queued/background candidate was revoked by a newer load/unload.
    case cancelled
    /// Type 2 segment index out of range.
    case invalidSequenceIndex(Int)
    /// Illegal state × operation combination.
    case invalidStateTransition(from: String, action: String)
    /// A candidate backend failed to initialize.
    case backendInitFailed(String)
    /// No usable audio output device.
    case audioDeviceUnavailable
    /// Offline export failed (reason in payload).
    case exportFailed(String)
}
