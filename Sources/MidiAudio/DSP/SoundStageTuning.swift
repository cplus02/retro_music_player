// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06a: sound-stage tuning data. EVERY audible starting value lives here
// (SPEC_P2_06 §06a: "聽測調值集中在同一組預設資料") — listening sessions edit
// this file only; structure code never contains magic numbers.
//
// All values are STARTING values from the Claude draft's DSP tables (§4–5),
// kept as-is until a listening pass signs them off.
import Foundation

/// Reverb space presets (`off` = no reverb; EQ/width can still be active).
public enum SpacePreset: UInt8, CaseIterable, Sendable, Codable {
    case off = 0
    case studio = 1
    case jazzClub = 2
    case chamber = 3
    case concertHall = 4
    case cathedral = 5
}

/// Listening seat (relative dry / early-reflection / late balance).
public enum ListeningSeat: UInt8, CaseIterable, Sendable, Codable {
    case front = 0
    case middle = 1
    case back = 2
}

/// One space preset's starting values (48 kHz base; lengths convert by rate).
public struct SpaceTuning: Sendable, Equatable {
    public var preDelayMs: Double
    public var rt60Mid: Double  // seconds, DC ... 1 kHz
    public var hfRatio: Double  // Nyquist RT60 / mid RT60
    public var delayScale: Double  // FDN delay-length scale (custom = 1.0)
    public var erTapCount: Int
    public var erMinMs: Double
    public var erMaxMs: Double
    public var erLevelDB: Double  // vs dry, at 100 % amount
    public var lateLevelDB: Double  // vs dry, at 100 % amount (steady-state RMS)
    public var wetHPFHz: Double
    public var wetLPFHz: Double
    public var wetShelfDB: Double  // 200 Hz low shelf on the late tail
    public var wetLoudnessDB: Double  // A/B loudness estimate (06c)
    public var roomFactor: Double  // song-reverb attenuation factor (06b)

    public init(
        preDelayMs: Double, rt60Mid: Double, hfRatio: Double, delayScale: Double,
        erTapCount: Int, erMinMs: Double, erMaxMs: Double, erLevelDB: Double,
        lateLevelDB: Double, wetHPFHz: Double, wetLPFHz: Double, wetShelfDB: Double,
        wetLoudnessDB: Double, roomFactor: Double
    ) {
        self.preDelayMs = preDelayMs
        self.rt60Mid = rt60Mid
        self.hfRatio = hfRatio
        self.delayScale = delayScale
        self.erTapCount = erTapCount
        self.erMinMs = erMinMs
        self.erMaxMs = erMaxMs
        self.erLevelDB = erLevelDB
        self.lateLevelDB = lateLevelDB
        self.wetHPFHz = wetHPFHz
        self.wetLPFHz = wetLPFHz
        self.wetShelfDB = wetShelfDB
        self.wetLoudnessDB = wetLoudnessDB
        self.roomFactor = roomFactor
    }
}

/// Seat starting values.
public struct SeatTuning: Sendable, Equatable {
    public var dryDB: Double
    public var erDB: Double
    public var lateDB: Double
    public var preDelayScale: Double
    public var wetLPFScale: Double
}

public enum SoundStageTuning {
    // MARK: Presets (spec §5 table)

    public static func space(_ preset: SpacePreset) -> SpaceTuning? {
        switch preset {
        case .off:
            return nil
        case .studio:
            // 2026-12-14 聽感：預設殘響太重，使用者以強度 70% 為基準；
            // 五組預設濕聲統一 −3.1 dB（= ×0.7），強度 100% 即舊 70% 聽感。
            return SpaceTuning(
                preDelayMs: 2, rt60Mid: 0.35, hfRatio: 0.25, delayScale: 0.55,
                erTapCount: 6, erMinMs: 3, erMaxMs: 18, erLevelDB: -13.1, lateLevelDB: -23.1,
                wetHPFHz: 150, wetLPFHz: 9000, wetShelfDB: 0, wetLoudnessDB: 0.5,
                roomFactor: 0.25)
        case .jazzClub:
            return SpaceTuning(
                preDelayMs: 8, rt60Mid: 0.80, hfRatio: 0.20, delayScale: 0.70,
                erTapCount: 8, erMinMs: 6, erMaxMs: 35, erLevelDB: -12.1, lateLevelDB: -19.1,
                wetHPFHz: 120, wetLPFHz: 7000, wetShelfDB: 1, wetLoudnessDB: 1.05,
                roomFactor: 0.40)
        case .chamber:
            return SpaceTuning(
                preDelayMs: 15, rt60Mid: 1.25, hfRatio: 0.20, delayScale: 0.90,
                erTapCount: 10, erMinMs: 10, erMaxMs: 55, erLevelDB: -12.1, lateLevelDB: -17.1,
                wetHPFHz: 100, wetLPFHz: 8000, wetShelfDB: 1.5, wetLoudnessDB: 1.4,
                roomFactor: 0.60)
        case .concertHall:
            return SpaceTuning(
                preDelayMs: 28, rt60Mid: 2.10, hfRatio: 0.15, delayScale: 1.00,
                erTapCount: 12, erMinMs: 15, erMaxMs: 90, erLevelDB: -14.1, lateLevelDB: -15.1,
                wetHPFHz: 90, wetLPFHz: 7500, wetShelfDB: 2, wetLoudnessDB: 1.75,
                roomFactor: 0.80)
        case .cathedral:
            return SpaceTuning(
                preDelayMs: 40, rt60Mid: 4.20, hfRatio: 0.12, delayScale: 1.35,
                erTapCount: 12, erMinMs: 25, erMaxMs: 140, erLevelDB: -15.1, lateLevelDB: -12.1,
                wetHPFHz: 80, wetLPFHz: 6000, wetShelfDB: 1, wetLoudnessDB: 2.45,
                roomFactor: 1.00)
        }
    }

    // MARK: Seats (spec §4.3)

    public static func seat(_ seat: ListeningSeat) -> SeatTuning {
        switch seat {
        case .front:
            return SeatTuning(
                dryDB: 0, erDB: 3, lateDB: -4, preDelayScale: 0.7, wetLPFScale: 1.0)
        case .middle:
            return SeatTuning(
                dryDB: 0, erDB: 0, lateDB: 0, preDelayScale: 1.0, wetLPFScale: 1.0)
        case .back:
            return SeatTuning(
                dryDB: -2, erDB: -2, lateDB: 3, preDelayScale: 1.25, wetLPFScale: 0.85)
        }
    }

    // MARK: Structure constants (not tuning knobs, but kept in one place)

    /// FDN base delay lengths at 48 kHz (primes); scaled by `delayScale`.
    public static let fdnBaseLengths: [Int] = [1201, 1399, 1621, 1801, 2039, 2309, 2579, 2897]
    /// Largest `delayScale` any preset may use (buffers are allocated for it).
    public static let maxDelayScale: Double = 1.35
    /// 4-stage allpass diffusers at 48 kHz.
    public static let allpassLengthsL: [Int] = [113, 163, 211, 281]
    public static let allpassLengthsR: [Int] = [127, 181, 233, 307]
    public static let defaultDiffusion: Double = 0.6
    /// Capacities (seconds): pre-delay ≤ 80 ms, early reflections ≤ 160 ms.
    public static let maxPreDelaySeconds: Double = 0.080
    public static let maxEarlyReflectionSeconds: Double = 0.160
    /// FDN read modulation: ±6 samples @ 48 kHz, line i at 0.11 + 0.037 i Hz.
    public static let modulationDepth48k: Double = 6
    public static let modulationBaseHz: Double = 0.11
    public static let modulationStepHz: Double = 0.037
    /// ER jitter table (ms, fixed — no RNG) and pan table (weight to L).
    public static let erJitterMs: [Double] = [
        0.7, -1.1, 1.3, -0.4, 0.2, -1.5, 1.0, -0.8, 1.5, -0.3, 0.9, -1.2,
    ]
    public static let erPanToLeft: [Double] = [
        0.85, 0.15, 0.70, 0.30, 0.60, 0.40, 0.80, 0.20, 0.65, 0.35, 0.55, 0.45,
    ]
    public static let erSpacingExponent: Double = 1.4
    public static let erDecayTauRatio: Double = 0.6  // τ = 0.6 × tMax
    public static let maxERTaps = 12

    // MARK: Bank configuration

    /// Resolved (seat applied, dB → linear) configuration for one Bank.
    public static func bankConfig(
        preset: SpacePreset, seat seatChoice: ListeningSeat
    ) -> SoundStageBankConfig? {
        guard let s = space(preset) else { return nil }
        let seatT = seat(seatChoice)
        return SoundStageBankConfig(
            preDelaySeconds: s.preDelayMs * seatT.preDelayScale / 1000,
            rt60: s.rt60Mid, hfRatio: s.hfRatio, delayScale: s.delayScale,
            erTapCount: s.erTapCount, erMinSeconds: s.erMinMs / 1000,
            erMaxSeconds: s.erMaxMs / 1000,
            erGain: Float(AudioMath.linearGain(fromDB: s.erLevelDB + seatT.erDB)),
            lateGain: Float(AudioMath.linearGain(fromDB: s.lateLevelDB + seatT.lateDB)),
            wetHPFHz: s.wetHPFHz, wetLPFHz: s.wetLPFHz * seatT.wetLPFScale,
            wetShelfDB: s.wetShelfDB, diffusion: defaultDiffusion
        )
    }
}
