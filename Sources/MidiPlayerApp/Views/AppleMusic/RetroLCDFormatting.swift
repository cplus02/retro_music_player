// SPDX-License-Identifier: GPL-3.0-or-later
// Retro LCD panel text: pure functions only (unit-tested without a view).
// Every string is built from real song state — no fabricated hardware
// model names, SysEx bytes or counters. The panel shows music facts only
// (status, song standard, meter, title, tempo, bar, voices): no engine
// names, no sound-source kinds and no SoundFont file names.

import Foundation
import MidiEngineKit

/// Snapshot of everything the retro LCD shows (value type → trivially testable).
public struct RetroLCDInput: Equatable, Sendable {
    public var hasSong = false
    public var songTitle: String?
    public var songFileName: String?
    /// Hardware LCD text from a real display SysEx (nil = none).
    public var lcdText: String?
    public var displaySource: DisplaySource?
    public var romReport: MT32ROMActiveReport = .notInUse
    /// Typed container (PLAY5 detection uses this, not the label).
    public var container: SongContainer?
    public var standards: [MIDIStandard] = []
    /// Global standard lock.
    public var standardOverride: MIDIStandard?
    /// This song's own standard (playlist override); wins over the lock.
    public var songStandard: MIDIStandard?
    public var bar: Int?
    public var meter: String?
    /// Song-tempo BPM at the playhead (1.0x).
    public var bpm: Double?
    public var tempoScale = 1.0
    public var voices = 0
    public var state: MIDIPlayerState = .idle
    /// MT-32 custom timbres are sounding (loose .syx bank applied or
    /// DT1 writes embedded in the file) on the real MT-32 backend.
    public var isMT32CustomTimbres = false

    public init() {}
}

/// Top-row and title text for the retro LCD: Chinese status, the song
/// standard badge, secondary music info (meter / fallback / SysEx) and the
/// main title line.
public struct RetroLCDLines: Equatable, Sendable {
    /// `播放中` / `已暫停` / `待命` / `已結束` / `載入中` / `無法播放`.
    public var statusText: String
    /// `GS` / `MT-32` / `XG` / `GM2` / `GM` / `PLAY5` / `--`.
    public var standard: String
    /// Meter, plus `降級映射` / `SysEx` markers when active; may be empty.
    public var secondary: String
    public var title: String
}

/// Structured, fixed-width readouts for the three bottom cards on the retro
/// LCD. Every numeric field has a constant character count (space padded)
/// so a changing value never moves its label or neighbours.
public struct RetroLCDTelemetry: Equatable, Sendable {
    /// `GS` / `MT-32` / `XG` / `GM2` / `GM` / `PLAY5` / `--`.
    public var standard: String
    /// Always 3 characters: `112`, ` 96`, `---`.
    public var bpm: String
    /// `1.25×` when the tempo is scaled, else nil.
    public var tempoScale: String?
    /// Current bar number, or `--` while idle / unknown.
    public var bar: String
    /// Always 3 characters: `  5`, ` 14`, `128`.
    public var voices: String
    /// Chinese status, same vocabulary as `RetroLCDLines.statusText`.
    public var status: String
    public var state: MIDIPlayerState
    public var isMT32CustomTimbres: Bool
}

public enum RetroLCDFormatting {
    public static let separator = " · "

    public static func lines(_ input: RetroLCDInput) -> RetroLCDLines {
        RetroLCDLines(
            statusText: statusText(input),
            standard: input.hasSong ? (standardName(input) ?? "--") : "--",
            secondary: secondaryInfo(input),
            title: title(input))
    }

    public static func telemetry(_ input: RetroLCDInput) -> RetroLCDTelemetry {
        let std = input.hasSong ? (standardName(input) ?? "--") : "--"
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
        let barText: String
        if input.hasSong, let bar = input.bar {
            barText = String(max(bar, 0))
        } else {
            barText = "--"
        }
        return RetroLCDTelemetry(
            standard: std,
            bpm: bpmText,
            tempoScale: scaleText,
            bar: barText,
            voices: String(format: "%3d", voices),
            status: statusText(input), state: input.hasSong ? input.state : .idle,
            isMT32CustomTimbres: input.hasSong && input.isMT32CustomTimbres)
    }

    // MARK: Standard

    /// Effective standard for the readout: song override, then the user lock,
    /// otherwise the most specific detected standard (MT-32 > XG > GS > GM2 > GM).
    public static func standardName(_ input: RetroLCDInput) -> String? {
        if input.container == .dk4 { return "DK4.M (Witch)" }
        if input.container == .play5 { return "PLAY5" }
        if let song = input.songStandard { return displayName(for: song) }
        if let lock = input.standardOverride { return displayName(for: lock) }
        return detectedStandardName(input)
    }

    /// What the detector said, ignoring manual standards.
    public static func detectedStandardName(_ input: RetroLCDInput) -> String? {
        if input.container == .dk4 { return "DK4.M (Witch)" }
        if input.container == .play5 { return "PLAY5" }
        let rank = MIDIStandard.priorityOrder
        for standard in rank where input.standards.contains(standard) {
            return displayName(for: standard)
        }
        return nil
    }

    // MARK: Status / secondary info

    /// 目前語言下所有可能出現的狀態文字，用來量固定欄寬。
    public static var allStatusTexts: [String] {
        [
            L10n.tr("ui.1a0db8dc43"), L10n.tr("ui.5f7e5d5768"), L10n.tr("ui.0478e8abbe"),
            L10n.tr("ui.2825622986"), L10n.tr("ui.c75836dd98"), L10n.tr("ui.1e57a486db"),
        ]
    }

    public static func statusText(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return L10n.tr("ui.1a0db8dc43") }
        switch input.state {
        case .playing: return L10n.tr("ui.5f7e5d5768")
        case .paused: return L10n.tr("ui.0478e8abbe")
        case .idle, .ready: return L10n.tr("ui.1a0db8dc43")
        case .ended: return L10n.tr("ui.2825622986")
        case .loading: return L10n.tr("ui.c75836dd98")
        case .failed: return L10n.tr("ui.1e57a486db")
        }
    }

    /// Meter first; the MT-32 fallback-mapping and active hardware SysEx
    /// markers trail it. Music facts only — never an engine or bank name.
    public static func secondaryInfo(_ input: RetroLCDInput) -> String {
        guard input.hasSong else { return "" }
        var parts: [String] = []
        if let meter = input.meter, !meter.isEmpty {
            parts.append(meter)
        }
        if case .fallbackMapping = input.romReport {
            parts.append(L10n.tr("ui.08d206cdea"))
        }
        if input.isMT32CustomTimbres {
            parts.append(L10n.tr("ui.87eb3a54d8"))
        }
        if input.lcdText != nil, input.displaySource != nil {
            parts.append("SysEx")
        }
        return parts.joined(separator: separator)
    }

    // MARK: Title

    public static func title(_ input: RetroLCDInput) -> String {
        if let text = input.lcdText { return text }
        if let title = input.songTitle, !title.isEmpty { return title }
        return DesignTokens.Copy.lcdReady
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
        input.romReport = activeROMReport
        input.container = songMetadata?.container
        input.standards = songMetadata?.standards ?? []
        input.standardOverride = transport.standardOverride
        input.songStandard = transport.songStandardOverride
        input.bar = bar
        input.meter = meter
        input.bpm = currentBPM
        input.tempoScale = transport.tempoScale
        var voices = 0
        for snap in channels.values {
            voices += snap.activeMaskLo.nonzeroBitCount + snap.activeMaskHi.nonzeroBitCount
        }
        input.voices = voices
        input.state = transport.playbackState
        input.isMT32CustomTimbres =
            (songMetadata?.mt32CustomTimbres ?? false) && activeBackendID == .mt32
        return input
    }
}
