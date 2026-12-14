// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06c: pure UI-side rules for the 「音色與音場」 inspector section.
// Everything here is value logic (no engine, no SwiftUI) so it is unit-tested
// without a window. Validation of the final numbers stays in the engine
// (`SoundStageSettings.resolved`); these helpers only keep the UI consistent.

import Foundation
import MidiAudio

// MARK: - Vocabulary (display names)

public enum SoundStageVocab {
    public static func name(of preset: EQPreset) -> String {
        switch preset {
        case .flat: return "平直"
        case .classical: return "古典"
        case .jazz: return "爵士"
        case .vintageWarm: return "復古溫暖"
        case .bassBoost: return "低音加強"
        case .vocalClarity: return "人聲清晰"
        case .nightQuiet: return "夜間小聲"
        case .custom: return "自訂"
        }
    }

    public static func name(of seat: ListeningSeat) -> String {
        switch seat {
        case .front: return "前排"
        case .middle: return "中排"
        case .back: return "後排"
        }
    }

    /// Ten band centres, matching `EQ10Layout` order.
    public static let bandTitles = [
        "31.5 Hz", "63 Hz", "125 Hz", "250 Hz", "500 Hz",
        "1 kHz", "2 kHz", "4 kHz", "8 kHz", "16 kHz",
    ]

    /// 0-based indices of the three simple knobs (125 Hz / 1 kHz / 8 kHz).
    public static let simpleBands = (low: 2, mid: 5, high: 8)
}

/// What the space picker shows (one fixed set of rows, including 「自訂」).
public enum SpaceChoice: Hashable, CaseIterable, Sendable {
    case off, studio, jazzClub, chamber, concertHall, cathedral, custom

    public var title: String {
        switch self {
        case .off: return "無"
        case .studio: return "錄音室"
        case .jazzClub: return "爵士俱樂部"
        case .chamber: return "室內樂廳"
        case .concertHall: return "音樂廳"
        case .cathedral: return "大教堂"
        case .custom: return "自訂"
        }
    }

    var preset: SpacePreset? {
        switch self {
        case .off: return .off
        case .studio: return .studio
        case .jazzClub: return .jazzClub
        case .chamber: return .chamber
        case .concertHall: return .concertHall
        case .cathedral: return .cathedral
        case .custom: return nil
        }
    }
}

/// How the in-song reverb of the synth backend is treated.
public enum SongReverbMode: Hashable, CaseIterable, Sendable {
    case untouched, auto, manual

    public var title: String {
        switch self {
        case .untouched: return "不調整"
        case .auto: return "自動"
        case .manual: return "手動"
        }
    }
}

// MARK: - Editing rules

extension SoundStageSettings {
    /// Default intensity used when a space is first chosen from 「無」.
    /// 2026-12-14 起為 100%：預設濕聲已烘焙舊 70% 聽感（見 SoundStageTuning）。
    public static let defaultSpaceAmount: Float = 1.0

    /// Current picker row.
    public var currentSpace: SpaceChoice {
        switch space {
        case .custom: return .custom
        case .preset(let p):
            switch p {
            case .off: return .off
            case .studio: return .studio
            case .jazzClub: return .jazzClub
            case .chamber: return .chamber
            case .concertHall: return .concertHall
            case .cathedral: return .cathedral
            }
        }
    }

    /// Switching space updates the space values only: EQ, seat, width, bypass
    /// and in-song reverb choices stay. Intensity is kept, except that picking
    /// a space while the intensity is 0 would be silent, so it restarts at 100%.
    public mutating func selectSpace(_ row: SpaceChoice) {
        if let preset = row.preset {
            space = .preset(preset)
        } else if case .custom = space {
            // already custom: keep its numbers
        } else {
            space = .custom(CustomSpace())
        }
        if currentSpace != .off, spaceAmount <= 0 { spaceAmount = Self.defaultSpaceAmount }
    }

    /// The custom space being edited (a default one while a preset is active,
    /// so the editor rows always have numbers to show).
    public var customSpace: CustomSpace {
        get { if case .custom(let c) = space { return c } else { return CustomSpace() } }
        set { if case .custom = space { space = .custom(newValue.sanitized()) } }
    }

    // EQ ------------------------------------------------------------------

    /// The three simple knobs read from the ten bands.
    public var simpleEQ: (low: Float, mid: Float, high: Float) {
        let g = eq.validatedGains
        let b = SoundStageVocab.simpleBands
        return (g[b.low], g[b.mid], g[b.high])
    }

    /// Turning a simple knob interpolates the other bands on log2(frequency),
    /// quantised to 0.5 dB (spec), and marks the EQ as custom.
    public mutating func setSimpleEQ(low: Float? = nil, mid: Float? = nil, high: Float? = nil) {
        let cur = simpleEQ
        eq.gainsDB = EQ10Layout.tenBands(
            fromThree: low ?? cur.low, mid: mid ?? cur.mid, high: high ?? cur.high)
        eq.preset = .custom
    }

    /// Direct edit of one of the ten bands (custom values are kept as given,
    /// quantised and limited to ±12 dB).
    public mutating func setBand(_ index: Int, gainDB: Float) {
        guard (0..<EQ10Layout.bandCount).contains(index) else { return }
        var g = eq.validatedGains
        g[index] = EQ10Layout.quantized(gainDB.isFinite ? min(max(gainDB, -12), 12) : 0)
        eq.gainsDB = g
        eq.preset = .custom
    }

    /// Choosing a built-in EQ preset loads its ten gains; 「自訂」 keeps the
    /// current values untouched.
    public mutating func selectEQPreset(_ preset: EQPreset) {
        if preset != .custom { eq.gainsDB = preset.gainsDB }
        eq.preset = preset
    }

    // In-song reverb --------------------------------------------------------

    public var songReverbMode: SongReverbMode {
        if songReverbScale != nil { return .manual }
        return autoAttenuateSongReverb ? .auto : .untouched
    }

    public mutating func setSongReverbMode(_ mode: SongReverbMode) {
        switch mode {
        case .untouched:
            autoAttenuateSongReverb = false
            songReverbScale = nil
        case .auto:
            autoAttenuateSongReverb = true
            songReverbScale = nil
        case .manual:
            // Manual wins over auto; start from the value currently in effect.
            songReverbScale = songReverbScale ?? 1.0
        }
    }

    /// 0…150 % in 1 % steps (what the slider shows).
    public mutating func setSongReverbPercent(_ percent: Double) {
        let p = percent.isFinite ? min(max(percent, 0), 150) : 100
        songReverbScale = Float((p / 100).rounded(toPlaces: 2))
    }
}

extension Double {
    fileprivate func rounded(toPlaces places: Int) -> Double {
        let f = pow(10.0, Double(places))
        return (self * f).rounded() / f
    }
}
