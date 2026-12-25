// SPDX-License-Identifier: GPL-3.0-or-later

/// Runtime switches for FluidSynth-specific host enhancements.
/// Both default to `true` (ProFX and GeneralUser GS mapping enabled).
public struct FluidSynthOptions: Sendable, Equatable, Codable {
    /// Enable ProFX (GS/XG host-side effects, supplemental Plate/Delay reverb,
    /// GS Pre-LPF, and per-drum-key NRPN/GS overrides).
    public var proFXEnabled: Bool
    /// Enable GeneralUser GS-specific preset remapping, virtual recipes (banks 130/151),
    /// extended bank 129, and XG drum key remapping.
    public var generalUserMappingEnabled: Bool

    public init(proFXEnabled: Bool = true, generalUserMappingEnabled: Bool = true) {
        self.proFXEnabled = proFXEnabled
        self.generalUserMappingEnabled = generalUserMappingEnabled
    }

    public static let `default` = FluidSynthOptions(
        proFXEnabled: true, generalUserMappingEnabled: true)

    /// Pure native FluidSynth + generic SoundFont resolution (both switches disabled).
    public static let native = FluidSynthOptions(
        proFXEnabled: false, generalUserMappingEnabled: false)
}
