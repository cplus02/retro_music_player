// SPDX-License-Identifier: GPL-3.0-or-later
// backend capability flags (ENGINE_SPEC §7.1, verbatim).

/// What a backend can do. `CompatEngine` consults these to pick delivery
/// paths or degrade, never assuming full support.
public struct BackendCapabilities: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// 可直接指定 (bank, program)
    public static let presetSelection = BackendCapabilities(rawValue: 1 << 0)
    public static let masterVolume = BackendCapabilities(rawValue: 1 << 1)
    public static let reverb = BackendCapabilities(rawValue: 1 << 2)
    public static let chorus = BackendCapabilities(rawValue: 1 << 3)
    /// GS Delay / XG Variation
    public static let variationEffect = BackendCapabilities(rawValue: 1 << 4)
    /// GS/XG Scale Tuning
    public static let octaveTuning = BackendCapabilities(rawValue: 1 << 5)
    public static let mtsTuning = BackendCapabilities(rawValue: 1 << 6)
    /// 原生理解 SysEx（如 MT-32）
    public static let rawSysEx = BackendCapabilities(rawValue: 1 << 8)
    public static let sampleAccurate = BackendCapabilities(rawValue: 1 << 9)
    public static let masterTuning = BackendCapabilities(rawValue: 1 << 10)
    public static let drumKeyParameters = BackendCapabilities(rawValue: 1 << 11)
    /// FluidSynth-native parameters the compat layer parses into structured events
    /// (RPN 0/3-0/4 tuning select, SF2 NRPN generators, AWE32 NRPN).
    public static let nativeSynthParameters = BackendCapabilities(rawValue: 1 << 13)
    /// Native sustain-pedal handling: the backend itself holds CC64
    /// (sustain notes stay held in the synth) and ignores CC66.
    public static let nativeSustainPedal = BackendCapabilities(rawValue: 1 << 14)
    /// Opt out of pedal emulation and held-note replay. Mutually exclusive
    /// with nativeSustainPedal, so this restriction isn't part of `all`.
    public static let ignoresHoldPedals = BackendCapabilities(rawValue: 1 << 15)
    /// ymfmidi original-mode driver profile (the upstream ymfmidi player
    /// semantics, e.g. YMF262 original mode): a driver-personality marker,
    /// not a generic capability, so it is excluded from `all`. Compat consults
    /// it for exactly the paths where the upstream driver diverges from the
    /// RP-015/§5.5 defaults: undecodable SysEx delivery, CC121 pass-through,
    /// and the CC7=127 reset default. Deliberately distinct from `rawSysEx`:
    /// rawSysEx also unlocks MT-32-only paths (setup patches, LCD display,
    /// chase bank-skip) that must not apply to this driver.
    public static let ymfmidi = BackendCapabilities(rawValue: 1 << 16)

    /// Plate and GS delay on the reverb bus only, not XG Variation or CC94.
    public static let supplementalReverb = BackendCapabilities(rawValue: 1 << 17)

    /// GS chorus replacements, system delay and part EQ; not XG Variation.
    public static let gsSystemEffects = BackendCapabilities(rawValue: 1 << 18)

    /// Every capability (test doubles; extend when adding flags).
    /// Firmware consumes one original packet, not the host’s decoded DSP commands.
    public static let firmwareSysEx = BackendCapabilities(rawValue: 1 << 19)

    /// Host-side XG Effect 1 subset, independent of GS Delay and firmware.
    public static let xgSystemEffects = BackendCapabilities(rawValue: 1 << 20)

    public static let all: BackendCapabilities = [
        .presetSelection, .masterVolume, .reverb, .chorus, .variationEffect,
        .octaveTuning, .mtsTuning, .rawSysEx, .sampleAccurate,
        .masterTuning, .drumKeyParameters, .nativeSynthParameters,
        .nativeSustainPedal, .supplementalReverb, .gsSystemEffects, .xgSystemEffects,
    ]
}
