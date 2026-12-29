// SPDX-License-Identifier: GPL-3.0-or-later

/// Sound-quality tier of the FluidSynth path (Settings → Sound source →
/// FluidSynth, `rmp synth fluidsynth quality`, `midi-cli --fluid-quality`).
///
/// - `normal`: FluidSynth's default 4th-order polynomial interpolation. This is
///   the historical behaviour and stays bit-identical to earlier releases.
/// - `high`: the vendored FluidSynth 2.6.4's 17th-order windowed-sinc voice
///   interpolator (`FLUID_INTERP_HIGH`). Upstream deprecated
///   `FLUID_INTERP_7THORDER` (ringing artifacts found Feb 2025) and documents
///   `FLUID_INTERP_HIGHEST` (25th order) as unusable for real-time rendering,
///   so HIGH is the highest tier this player offers.
public enum FluidSynthQuality: String, Sendable, Equatable, Codable, CaseIterable {
    case normal
    case high
}

/// Runtime switches for FluidSynth-specific host enhancements.
/// ProFX and GeneralUser GS mapping default to `true`; quality defaults to
/// `.normal` so an upgrade never changes the rendered PCM on its own.
public struct FluidSynthOptions: Sendable, Equatable, Codable {
    /// Enable ProFX (GS/XG host-side effects, supplemental Plate/Delay reverb,
    /// GS Pre-LPF, and per-drum-key NRPN/GS overrides).
    public var proFXEnabled: Bool
    /// Enable GeneralUser GS-specific preset remapping, virtual recipes (banks 130/151),
    /// extended bank 129, and XG drum key remapping.
    public var generalUserMappingEnabled: Bool
    /// Voice interpolator tier (see `FluidSynthQuality`).
    public var quality: FluidSynthQuality

    public init(
        proFXEnabled: Bool = true,
        generalUserMappingEnabled: Bool = true,
        quality: FluidSynthQuality = .normal
    ) {
        self.proFXEnabled = proFXEnabled
        self.generalUserMappingEnabled = generalUserMappingEnabled
        self.quality = quality
    }

    public static let `default` = FluidSynthOptions(
        proFXEnabled: true, generalUserMappingEnabled: true)

    /// Pure native FluidSynth + generic SoundFont resolution (both switches disabled).
    public static let native = FluidSynthOptions(
        proFXEnabled: false, generalUserMappingEnabled: false)

    // Keys decoded one by one so a payload written before `quality` existed
    // still decodes (missing quality = the historical .normal).
    private enum CodingKeys: String, CodingKey {
        case proFXEnabled, generalUserMappingEnabled, quality
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        proFXEnabled = try c.decodeIfPresent(Bool.self, forKey: .proFXEnabled) ?? true
        generalUserMappingEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .generalUserMappingEnabled) ?? true
        quality = try c.decodeIfPresent(FluidSynthQuality.self, forKey: .quality) ?? .normal
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(proFXEnabled, forKey: .proFXEnabled)
        try c.encode(generalUserMappingEnabled, forKey: .generalUserMappingEnabled)
        try c.encode(quality, forKey: .quality)
    }
}
