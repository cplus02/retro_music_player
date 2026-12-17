// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06b: control-side sound-stage settings (Codable, persisted) and their
// validated, fixed-size real-time snapshot (`SoundStageRT`).
//
// Contract: every value that reaches `SoundStageBank.apply` / `EQ10` comes
// through `SoundStageSettings.resolved(sampleRate:)`, which forces finite,
// in-range numbers (NaN / ±inf → defaults, out-of-range → clamped). The RT
// side therefore never converts an unchecked Double to Int.
import Foundation

// MARK: - Custom space

/// User-editable reverb parameters (`delayScale` is fixed at 1.0).
public struct CustomSpace: Codable, Equatable, Sendable {
    public static let preDelayRangeMs: ClosedRange<Double> = 0...80
    public static let rt60Range: ClosedRange<Double> = 0.1...8
    public static let hfRatioRange: ClosedRange<Double> = 0.05...1
    public static let levelRangeDB: ClosedRange<Double> = -40...0
    public static let wetHPFRange: ClosedRange<Double> = 20...500
    public static let wetLPFRange: ClosedRange<Double> = 1000...20_000
    public static let diffusionRange: ClosedRange<Double> = 0...1

    public var preDelayMs: Double
    public var rt60: Double
    public var hfRatio: Double
    public var erLevelDB: Double
    public var lateLevelDB: Double
    public var wetHPFHz: Double
    public var wetLPFHz: Double
    public var diffusion: Double

    public init(
        preDelayMs: Double = 20, rt60: Double = 1.5, hfRatio: Double = 0.3,
        erLevelDB: Double = -11, lateLevelDB: Double = -18, wetHPFHz: Double = 100,
        wetLPFHz: Double = 8000, diffusion: Double = 0.6
    ) {
        self.preDelayMs = preDelayMs
        self.rt60 = rt60
        self.hfRatio = hfRatio
        self.erLevelDB = erLevelDB
        self.lateLevelDB = lateLevelDB
        self.wetHPFHz = wetHPFHz
        self.wetLPFHz = wetLPFHz
        self.diffusion = diffusion
    }

    private enum CodingKeys: String, CodingKey {
        case preDelayMs, rt60, hfRatio, erLevelDB, lateLevelDB, wetHPFHz, wetLPFHz, diffusion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CustomSpace()
        preDelayMs = try c.decodeIfPresent(Double.self, forKey: .preDelayMs) ?? d.preDelayMs
        rt60 = try c.decodeIfPresent(Double.self, forKey: .rt60) ?? d.rt60
        hfRatio = try c.decodeIfPresent(Double.self, forKey: .hfRatio) ?? d.hfRatio
        erLevelDB = try c.decodeIfPresent(Double.self, forKey: .erLevelDB) ?? d.erLevelDB
        lateLevelDB = try c.decodeIfPresent(Double.self, forKey: .lateLevelDB) ?? d.lateLevelDB
        wetHPFHz = try c.decodeIfPresent(Double.self, forKey: .wetHPFHz) ?? d.wetHPFHz
        wetLPFHz = try c.decodeIfPresent(Double.self, forKey: .wetLPFHz) ?? d.wetLPFHz
        diffusion = try c.decodeIfPresent(Double.self, forKey: .diffusion) ?? d.diffusion
    }

    private static func clean(
        _ v: Double, _ range: ClosedRange<Double>, fallback: Double
    ) -> Double {
        guard v.isFinite else { return fallback }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    /// Finite and in range (non-finite fields fall back to the defaults).
    public func sanitized() -> CustomSpace {
        let d = CustomSpace()
        return CustomSpace(
            preDelayMs: Self.clean(preDelayMs, Self.preDelayRangeMs, fallback: d.preDelayMs),
            rt60: Self.clean(rt60, Self.rt60Range, fallback: d.rt60),
            hfRatio: Self.clean(hfRatio, Self.hfRatioRange, fallback: d.hfRatio),
            erLevelDB: Self.clean(erLevelDB, Self.levelRangeDB, fallback: d.erLevelDB),
            lateLevelDB: Self.clean(lateLevelDB, Self.levelRangeDB, fallback: d.lateLevelDB),
            wetHPFHz: Self.clean(wetHPFHz, Self.wetHPFRange, fallback: d.wetHPFHz),
            wetLPFHz: Self.clean(wetLPFHz, Self.wetLPFRange, fallback: d.wetLPFHz),
            diffusion: Self.clean(diffusion, Self.diffusionRange, fallback: d.diffusion))
    }
}

/// Space choice: one of the built-in presets (`.off` included) or custom.
public enum SoundStageSpace: Codable, Equatable, Sendable {
    case preset(SpacePreset)
    case custom(CustomSpace)

    public static let off = SoundStageSpace.preset(.off)
}

// MARK: - EQ settings

public struct EQSettings: Codable, Equatable, Sendable {
    /// 31.5 Hz … 16 kHz, ±12 dB (values are re-validated on resolve).
    public var gainsDB: [Float]
    public var autoHeadroom: Bool
    public var preset: EQPreset

    public init(
        gainsDB: [Float] = Array(repeating: 0, count: EQ10Layout.bandCount),
        autoHeadroom: Bool = false, preset: EQPreset = .flat
    ) {
        self.gainsDB = gainsDB
        self.autoHeadroom = autoHeadroom
        self.preset = preset
    }

    private enum CodingKeys: String, CodingKey { case gainsDB, autoHeadroom, preset }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gainsDB =
            try c.decodeIfPresent([Float].self, forKey: .gainsDB)
            ?? Array(repeating: 0, count: EQ10Layout.bandCount)
        autoHeadroom = try c.decodeIfPresent(Bool.self, forKey: .autoHeadroom) ?? false
        preset = try c.decodeIfPresent(EQPreset.self, forKey: .preset) ?? .flat
    }

    /// Exactly 10 finite, quantized gains in ±12 dB.
    public var validatedGains: [Float] {
        (0..<EQ10Layout.bandCount).map {
            $0 < gainsDB.count ? EQ10Layout.quantized(gainsDB[$0]) : 0
        }
    }
}

// MARK: - Settings

public struct SoundStageSettings: Codable, Equatable, Sendable {
    public static let spaceAmountRange: ClosedRange<Float> = 0...1
    public static let stereoWidthRange: ClosedRange<Float> = 0...1.5
    public static let songReverbScaleRange: ClosedRange<Float> = 0...1.5

    /// Master switch ("原音" when false: user settings stay, output is the
    /// bit-exact Phase 1 path).
    public var enabled: Bool
    public var space: SoundStageSpace
    public var spaceAmount: Float
    public var seat: ListeningSeat
    public var autoAttenuateSongReverb: Bool
    /// Manual in-song reverb scale (0 ... 1.5); overrides the automatic one.
    public var songReverbScale: Float?
    public var eq: EQSettings
    public var stereoWidth: Float
    /// Headphone crossfeed (last stereo stage of the chain; follows the master
    /// switch like EQ and width: 原音 is the untouched signal).
    public var headphoneCrossfeed: Bool
    /// Real-time-only A/B loudness match (processed path only; export ignores).
    public var loudnessMatch: Bool

    public init(
        enabled: Bool = false, space: SoundStageSpace = .off, spaceAmount: Float = 1.0,
        seat: ListeningSeat = .middle, autoAttenuateSongReverb: Bool = false,
        songReverbScale: Float? = nil, eq: EQSettings = EQSettings(),
        stereoWidth: Float = 1.0, headphoneCrossfeed: Bool = false,
        loudnessMatch: Bool = false
    ) {
        self.enabled = enabled
        self.space = space
        self.spaceAmount = spaceAmount
        self.seat = seat
        self.autoAttenuateSongReverb = autoAttenuateSongReverb
        self.songReverbScale = songReverbScale
        self.eq = eq
        self.stereoWidth = stereoWidth
        self.headphoneCrossfeed = headphoneCrossfeed
        self.loudnessMatch = loudnessMatch
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, space, spaceAmount, seat, autoAttenuateSongReverb, songReverbScale, eq
        case stereoWidth, headphoneCrossfeed, loudnessMatch
    }

    /// Missing keys fall back to defaults (older / newer files stay loadable).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SoundStageSettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        space = try c.decodeIfPresent(SoundStageSpace.self, forKey: .space) ?? d.space
        spaceAmount = try c.decodeIfPresent(Float.self, forKey: .spaceAmount) ?? d.spaceAmount
        seat = try c.decodeIfPresent(ListeningSeat.self, forKey: .seat) ?? d.seat
        autoAttenuateSongReverb =
            try c.decodeIfPresent(Bool.self, forKey: .autoAttenuateSongReverb)
            ?? d.autoAttenuateSongReverb
        songReverbScale = try c.decodeIfPresent(Float.self, forKey: .songReverbScale)
        eq = try c.decodeIfPresent(EQSettings.self, forKey: .eq) ?? d.eq
        stereoWidth = try c.decodeIfPresent(Float.self, forKey: .stereoWidth) ?? d.stereoWidth
        headphoneCrossfeed =
            try c.decodeIfPresent(Bool.self, forKey: .headphoneCrossfeed) ?? d.headphoneCrossfeed
        loudnessMatch = try c.decodeIfPresent(Bool.self, forKey: .loudnessMatch) ?? d.loudnessMatch
    }

    private static func clean(
        _ v: Float, _ range: ClosedRange<Float>, fallback: Float
    ) -> Float {
        guard v.isFinite else { return fallback }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    /// Resolved bank configuration (nil = no space). Seat applied.
    private func resolvedBank(sampleRate: Double) -> (
        config: SoundStageBankConfig, roomFactor: Double
    )? {
        switch space {
        case .preset(let preset):
            guard let tuning = SoundStageTuning.space(preset),
                let cfg = SoundStageTuning.bankConfig(preset: preset, seat: seat)
            else { return nil }
            return (cfg, tuning.roomFactor)
        case .custom(let raw):
            let c = raw.sanitized()
            let s = SoundStageTuning.seat(seat)
            let nyquistCap = 0.45 * sampleRate
            let cfg = SoundStageBankConfig(
                preDelaySeconds: min(
                    c.preDelayMs * s.preDelayScale, SoundStageTuning.maxPreDelaySeconds * 1000)
                    / 1000,
                rt60: c.rt60, hfRatio: c.hfRatio, delayScale: 1.0,
                erTapCount: 10, erMinSeconds: 0.010, erMaxSeconds: 0.055,
                erGain: Float(AudioMath.linearGain(fromDB: c.erLevelDB + s.erDB)),
                lateGain: Float(AudioMath.linearGain(fromDB: c.lateLevelDB + s.lateDB)),
                wetHPFHz: c.wetHPFHz,
                wetLPFHz: min(c.wetLPFHz * s.wetLPFScale, nyquistCap),
                wetShelfDB: 0, diffusion: 0.4 + 0.3 * c.diffusion)
            return (cfg, min(1, c.rt60 / 4.2))
        }
    }

    /// Control-side validation + resolution into the fixed-size RT snapshot.
    /// Every number in the result is finite and in range.
    public func resolved(sampleRate: Double, generation: UInt32 = 0) -> SoundStageRT {
        let amount = Self.clean(spaceAmount, Self.spaceAmountRange, fallback: 0)
        let width = Self.clean(stereoWidth, Self.stereoWidthRange, fallback: 1)
        let gains = eq.validatedGains
        let bank = amount > 0 ? resolvedBank(sampleRate: sampleRate) : nil
        let tuningFor: SpaceTuning? = {
            if case .preset(let p) = space { return SoundStageTuning.space(p) }
            return nil
        }()

        var gainVec = SIMD16<Float>(repeating: 0)
        for b in 0..<EQ10Layout.bandCount { gainVec[b] = gains[b] }
        let headroom: Float =
            eq.autoHeadroom ? EQ10Layout.autoHeadroomDB(gainsDB: gains, sampleRate: sampleRate) : 0

        var trimDB: Float = 0
        if loudnessMatch {
            // Octave-weighted mean boost 63 Hz ... 8 kHz + wet loudness.
            let freqs: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000]
            let resp = EQ10Layout.compositeResponseDB(
                gainsDB: gains, sampleRate: sampleRate, frequencies: freqs)
            let avg = resp.reduce(0, +) / Double(resp.count)
            let wetDB = (tuningFor?.wetLoudnessDB ?? (bank != nil ? 2.0 : 0)) * Double(amount)
            let headroomApplied = Double(headroom)
            trimDB = Float(-max(0, avg + (bank != nil ? wetDB : 0) + headroomApplied))
        }

        // In-song reverb scale: only while the stage is on (原音 = Phase 1).
        var songScale: Float = 1
        if enabled {
            if let manual = songReverbScale {
                songScale = Self.clean(manual, Self.songReverbScaleRange, fallback: 1)
            } else if autoAttenuateSongReverb, let b = resolvedBank(sampleRate: sampleRate) {
                let raw = 1 - 0.6 * Double(amount) * b.roomFactor
                songScale = Float(min(max(raw, 0.4), 1.0))
            }
        }

        let dryDB = bank != nil ? SoundStageTuning.seat(seat).dryDB : 0
        return SoundStageRT(
            enabled: enabled, bank: bank?.config, spaceAmount: bank != nil ? amount : 0,
            dryGain: Float(AudioMath.linearGain(fromDB: dryDB)), stereoWidth: width,
            eqGainsDB: gainVec,
            eqHeadroomDB: headroom, outputTrimDB: min(0, max(trimDB, -24)),
            songReverbScale: songScale, generation: generation,
            headphoneCrossfeed: headphoneCrossfeed)
    }
}

// MARK: - RT snapshot

/// Fixed-size, validated snapshot posted through `AudioCommand.setSoundStage`.
/// Plain values only (no references, no collections): safe to copy on RT.
public struct SoundStageRT: Sendable, Equatable {
    public var enabled: Bool
    /// nil = no space (EQ / width may still be active).
    public var bank: SoundStageBankConfig?
    public var spaceAmount: Float
    /// Seat dry gain (linear).
    public var dryGain: Float
    public var stereoWidth: Float
    public var eqGainsDB: SIMD16<Float>
    public var eqHeadroomDB: Float
    /// Processed-path trim (A/B loudness match; ≤ 0 dB).
    public var outputTrimDB: Float
    public var songReverbScale: Float
    public var generation: UInt32
    /// Headphone crossfeed on (final stereo stage).
    public var headphoneCrossfeed: Bool

    public init(
        enabled: Bool = false, bank: SoundStageBankConfig? = nil, spaceAmount: Float = 0,
        dryGain: Float = 1, stereoWidth: Float = 1,
        eqGainsDB: SIMD16<Float> = SIMD16<Float>(repeating: 0), eqHeadroomDB: Float = 0,
        outputTrimDB: Float = 0, songReverbScale: Float = 1, generation: UInt32 = 0,
        headphoneCrossfeed: Bool = false
    ) {
        self.enabled = enabled
        self.bank = bank
        self.spaceAmount = spaceAmount
        self.dryGain = dryGain
        self.stereoWidth = stereoWidth
        self.eqGainsDB = eqGainsDB
        self.eqHeadroomDB = eqHeadroomDB
        self.outputTrimDB = outputTrimDB
        self.songReverbScale = songReverbScale
        self.generation = generation
        self.headphoneCrossfeed = headphoneCrossfeed
    }

    /// EQ is flat (all ten bands 0 dB, no headroom compensation).
    public var eqIsFlat: Bool {
        for b in 0..<EQ10Layout.bandCount where eqGainsDB[b] != 0 { return false }
        return eqHeadroomDB == 0
    }

    /// True when nothing would change the signal (bank-less, flat, unit width,
    /// no crossfeed).
    public var isEffectIdentity: Bool {
        bank == nil && stereoWidth == 1 && eqIsFlat && !headphoneCrossfeed
    }
}
