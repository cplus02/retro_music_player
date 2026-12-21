// SPDX-License-Identifier: GPL-3.0-or-later
// MP4 video export: pure value types (no drawing, no I/O) so the sheet, the
// preview, the exporter and the tests share one description of "what the
// video looks like".

import Foundation
import MidiEngineKit

public enum VideoResolution: String, CaseIterable, Identifiable, Sendable, Hashable {
    case hd1080
    case hd720

    public var id: String { rawValue }
    public var width: Int { self == .hd1080 ? 1920 : 1280 }
    public var height: Int { self == .hd1080 ? 1080 : 720 }
    /// Fixed frame rate of every export.
    public static let framesPerSecond = 30
    public var title: String {
        self == .hd1080
            ? L10n.tr("format.detail", "1080p", "1920×1080")
            : L10n.tr("format.detail", "720p", "1280×720")
    }
    /// Average H.264 bit rate that suits the frame size (mostly static card).
    public var videoBitRate: Int { self == .hd1080 ? 6_000_000 : 3_500_000 }
}

public enum VideoBackgroundScaleMode: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// Aspect-fill, centre-cropped.
    case fill
    /// Whole picture, over a darkened blurred copy of itself.
    case fit

    public var id: String { rawValue }
    public var title: String { self == .fill ? L10n.tr("ui.a7ed2086bd") : L10n.tr("ui.a16b33a8a9") }
}

public enum VideoAccentTheme: String, CaseIterable, Identifiable, Sendable, Hashable {
    case lcdGreen
    case lcdAmber
    case cleanWhite

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lcdGreen: L10n.tr("VideoExportSettings.lcdGreen")
        case .lcdAmber: L10n.tr("VideoExportSettings.lcdAmber")
        case .cleanWhite: L10n.tr("VideoExportSettings.cleanWhite")
        }
    }

    public var hex: Int {
        switch self {
        case .lcdGreen: 0xC8E64A
        case .lcdAmber: 0xF0B64A
        case .cleanWhite: 0xF2F4F8
        }
    }

    /// Follows the app's current LCD tint.
    @MainActor
    public init(lcdTint: DesignTokens.LCDTint) {
        self = lcdTint == .amber ? .lcdAmber : .lcdGreen
    }
}

public struct VideoExportSettings: Equatable, Hashable, Sendable {
    public var resolution: VideoResolution = .hd1080
    /// AAC bit rate of the soundtrack (192 / 256 / 320).
    public var audioBitrateKbps: Int = 256
    public var backgroundImageURL: URL?
    public var backgroundScaleMode: VideoBackgroundScaleMode = .fill
    /// 0...0.80 black overlay over the background (keeps text readable).
    public var backgroundDimOpacity: Double = 0.45
    /// Empty = each song's own title.
    public var customTitle: String = ""
    public var customSubtitle: String = ""
    public var customFooter: String = ""
    /// false = draw no title and no subtitle at all (the title field is ignored).
    /// Every element that puts words on the picture defaults to off; the
    /// spectrum (no words) stays on. Users opt in per export.
    public var showTitle = false
    public var showStandardBadge = false
    public var showSynthSource = false
    public var showSpectrum = true
    public var showProgressBar = false
    public var accentTheme: VideoAccentTheme = .lcdGreen

    public static let maxDim = 0.80
    public static let audioBitrates = [192, 256, 320]
    /// Image types the background picker offers (ImageIO decodes all of them).
    public static let backgroundImageExtensions = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff",
    ]

    public init() {}

    /// Dim opacity clamped to the allowed range.
    public var clampedDim: Double { min(Self.maxDim, max(0, backgroundDimOpacity)) }

    /// Title to draw for a song: the custom one when set, else the song's.
    public func resolvedTitle(songTitle: String) -> String {
        let custom = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? songTitle : custom
    }

    /// Same settings with values the exporter cannot honour fixed up.
    public func normalized() -> VideoExportSettings {
        var out = self
        out.backgroundDimOpacity = clampedDim
        if !Self.audioBitrates.contains(out.audioBitrateKbps) { out.audioBitrateKbps = 256 }
        return out
    }
}

/// Per-song facts shown on the card. Values come from real detection; a nil
/// field simply hides that element.
public struct VideoSongInfo: Equatable, Sendable {
    public var title: String
    /// "GS", "MT-32", "XG", "GM2", "GM".
    public var standardBadge: String?
    /// "MT-32 · CM-32L", "GM/GS 音源", "FM 音源".
    public var synthSource: String?
    public var durationSeconds: Double

    public init(
        title: String, standardBadge: String? = nil, synthSource: String? = nil,
        durationSeconds: Double = 0
    ) {
        self.title = title
        self.standardBadge = standardBadge
        self.synthSource = synthSource
        self.durationSeconds = durationSeconds
    }

    /// Most specific standard of a song's ports (MT-32 > XG > GS > GM2 > GM).
    public static func badge(for standards: [MIDIStandard]) -> String? {
        let order = MIDIStandard.priorityOrder
        for candidate in order where standards.contains(candidate) {
            return displayName(for: candidate)
        }
        return nil
    }
}
