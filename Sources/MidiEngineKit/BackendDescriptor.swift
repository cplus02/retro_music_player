// SPDX-License-Identifier: GPL-3.0-or-later
// Single exhaustive BackendID table: presentation and capability facts that
// the app and CLI used to switch over locally now live here, so adding a
// backend case fails to compile until its row is filled in.

import Foundation

/// How a destination channel's level is derived for the part meter.
public enum ChannelPeakKind: Sendable, Equatable {
    /// Real per-channel peak (FluidSynth reports one per channel).
    case perChannelPeak
    /// Only a mixed peak exists; the meter weights it by channel activity.
    case mixedPeak
    /// No audio is rendered locally (external synth); volume stands in.
    case volumeOnly
}

/// Everything the app/CLI needs to know about one backend without switching
/// over `BackendID` itself. Built by one exhaustive switch in `init(_:)`.
public struct BackendDescriptor: Sendable, Equatable {
    public let id: BackendID
    /// Sound-source display name in plain language (e.g. "GM/GS 音源").
    /// Engine/library names never appear here; they live only in the
    /// app's \"About & Licenses\" screen.
    public let nameKey: BackendNameKey
    /// Plain-language label segments for compact surfaces. No engine
    /// names and no SoundFont file names: the LCD shows music facts only.
    public var lcdLabelKeys: [BackendNameKey] { [nameKey] }
    /// Title in the sound-source menu, or nil when this backend has no menu
    /// row of its own (.opl3 shares the OPL3 row; .opna and .coremidi are
    /// never listed). The MT-32 row's dynamic ROM-set title replaces this
    /// base title when `usesROMSetTitle` is true.
    public let hasMenuTitle: Bool
    /// The `BackendID` whose menu row represents this backend (.opl3 maps
    /// to the shared OPL3 row, everything else to itself).
    public let menuRowID: BackendID
    public let channelPeakKind: ChannelPeakKind
    /// Loads a SoundFont stack (and can therefore name it in labels).
    public let usesSoundFontStack: Bool
    /// Labels show the loaded MT-32 ROM set's title instead of the bare name.
    public let usesROMSetTitle: Bool
    /// An FM engine selectable behind the shared OPL3 row.
    public let isFMEngine: Bool
    /// Can lower its own reverb level (SoundStage reverb adjustment).
    public let canLowerOwnReverb: Bool

    public init(_ id: BackendID) {
        switch id {
        case .fluidsynth:
            self.init(
                id: id, nameKey: .gmGS, hasMenuTitle: true, menuRowID: .fluidsynth,
                channelPeakKind: .perChannelPeak, usesSoundFontStack: true,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: true)
        case .adlmidi:
            self.init(
                id: id, nameKey: .fm, hasMenuTitle: true, menuRowID: .adlmidi,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: true, canLowerOwnReverb: false)
        case .opl3:
            self.init(
                id: id, nameKey: .fm, hasMenuTitle: false, menuRowID: .adlmidi,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: true, canLowerOwnReverb: false)
        case .ymf262:
            self.init(
                id: id, nameKey: .fm, hasMenuTitle: false, menuRowID: .adlmidi,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .mt32:
            self.init(
                id: id, nameKey: .mt32, hasMenuTitle: true, menuRowID: .mt32,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: true, isFMEngine: false, canLowerOwnReverb: false)
        case .mu2000:
            self.init(
                id: id, nameKey: .mu2000, hasMenuTitle: true, menuRowID: .mu2000,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .opna:
            self.init(
                id: id, nameKey: .pc98, hasMenuTitle: false, menuRowID: .opna,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .audiounit:
            self.init(
                id: id, nameKey: .system, hasMenuTitle: true, menuRowID: .audiounit,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .coremidi:
            self.init(
                id: id, nameKey: .external, hasMenuTitle: false, menuRowID: .coremidi,
                channelPeakKind: .volumeOnly, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        }
    }

    private init(
        id: BackendID, nameKey: BackendNameKey,
        hasMenuTitle: Bool, menuRowID: BackendID,
        channelPeakKind: ChannelPeakKind, usesSoundFontStack: Bool,
        usesROMSetTitle: Bool, isFMEngine: Bool, canLowerOwnReverb: Bool
    ) {
        self.id = id
        self.nameKey = nameKey
        self.hasMenuTitle = hasMenuTitle
        self.menuRowID = menuRowID
        self.channelPeakKind = channelPeakKind
        self.usesSoundFontStack = usesSoundFontStack
        self.usesROMSetTitle = usesROMSetTitle
        self.isFMEngine = isFMEngine
        self.canLowerOwnReverb = canLowerOwnReverb
    }
}

extension BackendID {
    /// The descriptor row for this backend.
    public var descriptor: BackendDescriptor { BackendDescriptor(self) }
}
