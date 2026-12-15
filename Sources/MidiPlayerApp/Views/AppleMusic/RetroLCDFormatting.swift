// SPDX-License-Identifier: GPL-3.0-or-later
// Retro LCD panel text: pure functions only (unit-tested without a view).
// Every string is built from real engine/song state — no fabricated hardware
// model names, SysEx bytes or counters. The only fixed vocab is the standard
// names (GS / MT-32 / GM / GM2 / XG) and the backend names.

import Foundation
import MidiCompat
import MidiEngineCore
import MidiEngineKit

/// Snapshot of everything the retro LCD shows (value type → trivially testable).
public struct RetroLCDInput: Equatable, Sendable {
    public var hasSong = false
    public var songTitle: String?
    public var songFileName: String?
    /// Hardware LCD text from a real display SysEx (nil = none).
    public var lcdText: String?
    public var displaySource: DisplaySource?
    public var backend: BackendID?
    public var romReport: MT32ROMActiveReport = .notInUse
    /// Main SoundFont file name (top of the live FluidSynth stack), if any.
    public var soundFontName: String?
    public var embeddedDLSOnTop = false
    /// "SMF Type 1", "RMI", "KAR", …
    public var formatDescription: String?
    /// Typed container (PLAY5 detection uses this, not the label).
    public var container: SongContainer?
    public var standards: [MIDIStandard] = []
    /// Global standard lock.
    public var standardOverride: MIDIStandard?
    /// This song's own standard (playlist override); wins over the lock.
    public var songStandard: MIDIStandard?
    public var trackCount = 0
    public var bar: Int?
    public var meter: String?
    /// Song-tempo BPM at the playhead (1.0x).
    public var bpm: Double?
    public var tempoScale = 1.0
    public var voices = 0
    public var channelCount = 0
    public var masterGainDB = 0.0
    public var state: MIDIPlayerState = .idle

    public init() {}
}

public struct RetroLCDLines: Equatable, Sendable {
    public var headerLeft: String
    public var headerRight: String
    public var title: String
    public var subtitle: String
    public var statusBPM: String
    public var statusVoices: String
    public var statusVolume: String
}

/// Structured, fixed-width readouts for the 2×3 meter grid on the right of the
/// retro LCD. Every numeric field has a constant character count (space
/// padded) so a changing value never moves its label or neighbours.
public struct RetroLCDTelemetry: Equatable, Sendable {
    /// `GS` / `MT-32` / `XG` / `GM2` / `GM` / `--`.
    public var standard: String
    /// `AUTO` / `LOCK`; nil while idle.
    public var standardMode: String?
    /// Always 3 characters: `112`, ` 96`, `---`.
    public var bpm: String
    /// `1.25×` when the tempo is scaled, else nil.
    public var tempoScale: String?
    /// Always 3 characters: `  5`, ` 14`, `128`.
    public var voices: String
    /// Always 4 characters: `16CH`, ` 0CH`.
    public var channels: String
    /// Always 5 characters: `  0.0`, `-12.5`.
    public var volume: String
    public var volumeUnit: String
    /// `PLAYING` / `PAUSED` / `READY` / `ENDED` / `LOADING` / `FAILED`.
    public var status: String
}

public enum RetroLCDFormatting {
    public static let separator = " · "
    /// Standards shown when no song is loaded (the supported vocabulary).
    public static let idleStandards = "GS · MT-32 · GM · GM2 · XG"

    public static func lines(_ input: RetroLCDInput) -> RetroLCDLines {
        RetroLCDLines(
            headerLeft: headerLeft(input),
            headerRight: headerRight(input),
            title: title(input),
            subtitle: subtitle(input),
            statusBPM: statusBPM(input),
            statusVoices: statusVoices(input),
            statusVolume: statusVolume(input)
        )
    }

    public static func telemetry(_ input: RetroLCDInput) -> RetroLCDTelemetry {
        let std = input.hasSong ? (standardName(input) ?? "--") : "--"
        let mode: String? =
            input.hasSong
            ? (input.songStandard != nil
                ? "SONG" : (input.standardOverride != nil ? "LOCK" : "AUTO"))
            : nil
        var bpmText = "---"
        var scaleText: String?
        if input.hasSong, let bpm = input.bpm {
            let scaled = Int((bpm * input.tempoScale).rounded())
            bpmText = String(format: "%3d", min(max(scaled, 0), 999))
            if abs(input.tempoScale - 1) >= 0.005 {
                scaleText = String(format: "%.2f", input.tempoScale) + "×"
            }
        }
        let voices = input.hasSong ? min(max(input.voices, 0), 999) : 0
        let channels = input.hasSong ? min(max(input.channelCount, 0), 99) : 0
        let rounded = (input.masterGainDB * 10).rounded() / 10
        return RetroLCDTelemetry(
            standard: std,
            standardMode: mode,
            bpm: bpmText,
            tempoScale: scaleText,
            voices: String(format: "%3d", voices),
            channels: String(format: "%2d", channels) + "CH",
            volume: String(format: "%5.1f", rounded == 0 ? 0 : rounded),
            volumeUnit: "dB",
            status: stateName(input))
    }

    // MARK: Standard

    /// Effective standard for the readout: song override, then the user lock,
    /// otherwise the most specific detected standard (MT-32 > XG > GS > GM2 > GM).
    public static func standardName(_ input: RetroLCDInput) -> String? {
        if input.container == .play5 { return "PLAY5" }
        if let song = input.songStandard { return displayName(for: song) }
        if let lock = input.standardOverride { return displayName(for: lock) }
        return detectedStandardName(input)
    }

    /// What the detector said, ignoring manual standards.
    public static func detectedStandardName(_ input: RetroLCDInput) -> String? {
        if input.container == .play5 { return "PLAY5" }
        let rank: [MIDIStandard] = [.mt32, .xg, .gs, .gm2, .gm1]
        for standard in rank where input.standards.contains(standard) {
            return displayName(for: standard)
        }
        return nil
    }

    // MARK: Header

    public static func headerLeft(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return "MIDI PLAYER" + separator + "STANDBY" }
        switch input.romReport {
        case .fallbackMapping:
            return "MT-32" + separator + "FLUIDSYNTH MAP"
        case .active(let info):
            return "MT-32" + separator + romFamilyName(info)
        case .notInUse:
            break
        }
        switch input.backend {
        case .fluidsynth:
            var bank = input.soundFontName.map(soundFontLabel) ?? ""
            if input.embeddedDLSOnTop { bank = bank.isEmpty ? "EMBEDDED DLS" : "DLS+" + bank }
            return bank.isEmpty ? "FLUIDSYNTH" : "FLUIDSYNTH" + separator + bank
        case .adlmidi:
            return "ADLMIDI" + separator + "OPL3"
        case .opl3:
            return "自製 OPL3"
        case .opna:
            return "OPNA" + separator + "PLAY5"
        case .audiounit:
            return "APPLE AUDIO UNIT"
        case .coremidi:
            return "COREMIDI"
        case .mt32:
            return "MT-32"
        case nil:
            return "MIDI PLAYER" + separator + "--"
        }
    }

    public static func headerRight(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return "48kHz" + separator + "READY" }
        if let source = input.displaySource {
            // The number is the real LCD text capacity of that hardware
            // family (MT-32 20 chars; SC / MU 32 chars).
            switch source {
            case .mt32: return "SYSEX MT-32" + separator + "20 CHARS"
            case .sc: return "SYSEX SC" + separator + "32 CHARS"
            case .mu: return "SYSEX MU" + separator + "32 CHARS"
            }
        }
        var parts: [String] = []
        if let format = input.formatDescription, !format.isEmpty {
            parts.append(format.uppercased())
        }
        if input.channelCount > 0 { parts.append("\(input.channelCount)CH") }
        parts.append("48kHz")
        if input.songStandard != nil {
            parts.append("SONG")
        } else if input.standardOverride != nil {
            parts.append("LOCK")
        }
        return parts.joined(separator: separator)
    }

    // MARK: Title / subtitle

    public static func title(_ input: RetroLCDInput) -> String {
        if let text = input.lcdText { return text }
        if let title = input.songTitle, !title.isEmpty { return title }
        return DesignTokens.Copy.lcdReady
    }

    public static func subtitle(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return idleStandards + separator + "READY" }
        let std = standardName(input) ?? "--"
        if input.lcdText != nil {
            let name = (input.songFileName ?? input.songTitle ?? "").uppercased()
            return name.isEmpty ? "STD " + std : "STD " + std + separator + name
        }
        let mode =
            input.songStandard != nil
            ? " (SONG)" : (input.standardOverride != nil ? " (LOCK)" : " (AUTO)")
        var parts = ["STD " + std + mode]
        // Manual standards must not hide what the detector actually said.
        if input.songStandard != nil || input.standardOverride != nil,
            let detected = detectedStandardName(input)
        {
            parts.append("DET " + detected)
        }
        if input.trackCount > 0 { parts.append("\(input.trackCount) TRK") }
        if let bar = input.bar { parts.append("BAR \(bar)") }
        if let meter = input.meter { parts.append(meter) }
        return parts.joined(separator: separator)
    }

    // MARK: Status lines (bottom right)

    public static func statusBPM(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return "STD --" + separator + "--- BPM" }
        let std = standardName(input) ?? "--"
        guard let bpm = input.bpm else { return "STD " + std + separator + "--- BPM" }
        let scaled = Int((bpm * input.tempoScale).rounded())
        var text = "STD " + std + separator + String(format: "%3d", scaled) + " BPM"
        if abs(input.tempoScale - 1) >= 0.005 {
            text += " (" + String(format: "%.2f", input.tempoScale) + "×)"
        }
        return text
    }

    public static func statusVoices(_ input: RetroLCDInput) -> String {
        // Fixed-width fields (voices %3d, channels %2d) so the text never changes length.
        let voices = input.hasSong ? input.voices : 0
        let channels = input.hasSong ? input.channelCount : 0
        return "VOICES " + String(format: "%3d", voices) + separator
            + String(format: "%2d", channels) + "CH"
    }

    public static func statusVolume(_ input: RetroLCDInput) -> String {
        "VOL " + dBText(input.masterGainDB) + separator + stateName(input)
    }

    public static func stateName(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return "READY" }
        switch input.state {
        case .playing: return "PLAYING"
        case .paused: return "PAUSED"
        case .idle, .ready: return "READY"
        case .ended: return "ENDED"
        case .loading: return "LOADING"
        case .failed: return "FAILED"
        }
    }

    // MARK: Helpers

    static func dBText(_ db: Double) -> String {
        let rounded = (db * 10).rounded() / 10
        // %5.1f: fixed width ("  0.0", " -3.0", "-12.5") so VOL never shifts.
        return String(format: "%5.1f", rounded == 0 ? 0 : rounded) + "dB"
    }

    static func soundFontLabel(_ fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return base.uppercased()
    }

    static func romFamilyName(_ info: MT32ROMSetInfo) -> String {
        switch info.family {
        case .cm32l: "CM-32L"
        case .mt32New: "MT-32 NEW"
        case .mt32Old: "MT-32 OLD"
        case .unknown: info.machineID.uppercased()
        }
    }
}

extension PlayerViewModel {
    /// Real state → LCD input (reads only what the retro panel shows).
    var retroLCDInput: RetroLCDInput {
        var input = RetroLCDInput()
        input.hasSong = hasSong
        input.songTitle = songTitle
        input.songFileName = songMetadata?.url?.lastPathComponent
        input.lcdText = lcdText
        input.displaySource = lcdDisplaySource
        input.backend = activeBackendID
        input.romReport = activeROMReport
        if let path = soundFontReport?.perPort.first?.loadedPaths.first {
            input.soundFontName = URL(fileURLWithPath: path).lastPathComponent
        }
        input.embeddedDLSOnTop = soundFontReport?.embeddedDLSOnTop ?? false
        input.formatDescription = songMetadata?.formatDescription
        input.container = songMetadata?.container
        input.standards = songMetadata?.standards ?? []
        input.standardOverride = standardOverride
        input.songStandard = songStandardOverride
        input.trackCount = songMetadata?.trackCount ?? 0
        input.bar = bar
        input.meter = meter
        input.bpm = currentBPM
        input.tempoScale = tempoScale
        var voices = 0
        for snap in channels.values {
            voices += snap.activeMaskLo.nonzeroBitCount + snap.activeMaskHi.nonzeroBitCount
        }
        input.voices = voices
        input.channelCount = staffChannels.count
        input.masterGainDB = settings.masterGainDB
        input.state = playbackState
        return input
    }
}
