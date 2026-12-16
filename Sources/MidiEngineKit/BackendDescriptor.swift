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
    public let displayName: String
    /// Plain-language label segments for compact surfaces. No engine
    /// names and no SoundFont file names: the LCD shows music facts only.
    public let lcdLabelSegments: [String]
    /// Title in the sound-source menu, or nil when this backend has no menu
    /// row of its own (.opl3 shares the OPL3 row; .opna and .coremidi are
    /// never listed). The MT-32 row's dynamic ROM-set title replaces this
    /// base title when `usesROMSetTitle` is true.
    public let menuTitle: String?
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
                id: id, displayName: "GM/GS 音源", lcdLabelSegments: ["GM/GS 音源"],
                menuTitle: "GM/GS 音源", menuRowID: .fluidsynth,
                channelPeakKind: .perChannelPeak, usesSoundFontStack: true,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: true)
        case .adlmidi:
            self.init(
                id: id, displayName: "FM 音源（OPL3）", lcdLabelSegments: ["FM 音源（OPL3）"],
                menuTitle: "FM 音源（OPL3）", menuRowID: .adlmidi,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: true, canLowerOwnReverb: false)
        case .opl3:
            self.init(
                id: id, displayName: "FM 音源（OPL3）", lcdLabelSegments: ["FM 音源（OPL3）"],
                menuTitle: nil, menuRowID: .adlmidi,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: true, canLowerOwnReverb: false)
        case .mt32:
            self.init(
                id: id, displayName: "MT-32 音源", lcdLabelSegments: ["MT-32 音源"],
                menuTitle: "MT-32 音源", menuRowID: .mt32,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: true, isFMEngine: false, canLowerOwnReverb: false)
        case .opna:
            self.init(
                id: id, displayName: "PC-98 音源",
                lcdLabelSegments: ["PC-98 音源"],
                menuTitle: nil, menuRowID: .opna,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .audiounit:
            self.init(
                id: id, displayName: "系統內建音源", lcdLabelSegments: ["系統內建音源"],
                menuTitle: "系統內建音源（備援）", menuRowID: .audiounit,
                channelPeakKind: .mixedPeak, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        case .coremidi:
            self.init(
                id: id, displayName: "外部 MIDI 裝置", lcdLabelSegments: ["外部 MIDI 裝置"],
                menuTitle: nil, menuRowID: .coremidi,
                channelPeakKind: .volumeOnly, usesSoundFontStack: false,
                usesROMSetTitle: false, isFMEngine: false, canLowerOwnReverb: false)
        }
    }

    private init(
        id: BackendID, displayName: String, lcdLabelSegments: [String],
        menuTitle: String?, menuRowID: BackendID,
        channelPeakKind: ChannelPeakKind, usesSoundFontStack: Bool,
        usesROMSetTitle: Bool, isFMEngine: Bool, canLowerOwnReverb: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.lcdLabelSegments = lcdLabelSegments
        self.menuTitle = menuTitle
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
