// SPDX-License-Identifier: GPL-3.0-or-later
// Export container/codec choices (pure value types; no AVFoundation work
// here so the UI and tests can reason about them freely). Native macOS only:
// every format below is written by AudioToolbox/AVFoundation, no external
// encoder binaries. Designed so a video container can be added as one more
// case later without touching callers that switch over `ExportMediaFormat`.

import Foundation
import UniformTypeIdentifiers

/// Sample precision choices shared by the PCM-like formats.
public enum ExportBitDepth: String, CaseIterable, Identifiable, Sendable {
    case bits16
    case bits24
    case float32

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bits16: "16-bit"
        case .bits24: "24-bit"
        case .float32: "Float32"
        }
    }

    /// Title when the container is WAV (PCM wording kept from the old sheet).
    public var wavTitle: String {
        switch self {
        case .bits16: "16-bit PCM"
        case .bits24: "24-bit PCM"
        case .float32: "Float32"
        }
    }

    public var wavFormat: WAVFormat {
        switch self {
        case .bits16: .pcm16
        case .bits24: .pcm24
        case .float32: .float32
        }
    }

    public init(wav: WAVFormat) {
        switch wav {
        case .pcm16: self = .bits16
        case .pcm24: self = .bits24
        case .float32: self = .float32
        }
    }

    public var bits: Int {
        switch self {
        case .bits16: 16
        case .bits24: 24
        case .float32: 32
        }
    }
}

/// The quality knobs of one export (only the ones the format supports apply).
public struct ExportQuality: Equatable, Sendable {
    public var bitDepth: ExportBitDepth
    public var aacBitrateKbps: Int

    public init(bitDepth: ExportBitDepth = .bits24, aacBitrateKbps: Int = 256) {
        self.bitDepth = bitDepth
        self.aacBitrateKbps = aacBitrateKbps
    }

    /// Default quality of `format` (its own preferred depth / bit rate).
    public static func `default`(for format: ExportMediaFormat) -> ExportQuality {
        ExportQuality(
            bitDepth: format.defaultBitDepth ?? .bits24,
            aacBitrateKbps: format.defaultBitrateKbps ?? 256)
    }

    /// Same quality with values the format cannot honour replaced by its defaults.
    public func normalized(for format: ExportMediaFormat) -> ExportQuality {
        var out = self
        if let depths = Optional(format.supportedBitDepths), !depths.isEmpty,
            !depths.contains(bitDepth)
        {
            out.bitDepth = format.defaultBitDepth ?? .bits24
        }
        if !format.supportedBitrates.isEmpty, !format.supportedBitrates.contains(aacBitrateKbps) {
            out.aacBitrateKbps = format.defaultBitrateKbps ?? 256
        }
        return out
    }
}

public enum ExportMediaFormat: String, CaseIterable, Identifiable, Sendable {
    case wav
    case flac
    case m4aAAC
    case alac
    case aiff
    /// H.264 + AAC video (spectrum card). Rendered by the app layer; the
    /// audio-only transcoder never handles it.
    case mp4Video

    public var id: String { rawValue }

    /// Full menu name.
    public var displayName: String {
        switch self {
        case .wav: "WAV（無損）"
        case .flac: "FLAC（無損壓縮）"
        case .m4aAAC: "M4A / AAC（高相容壓縮）"
        case .alac: "ALAC（Apple 無損）"
        case .aiff: "AIFF（無損）"
        case .mp4Video: "MP4 影片（H.264 + AAC）"
        }
    }

    /// Short name for progress text ("正在匯出 FLAC…").
    public var shortName: String {
        switch self {
        case .wav: "WAV"
        case .flac: "FLAC"
        case .m4aAAC: "M4A"
        case .alac: "ALAC"
        case .aiff: "AIFF"
        case .mp4Video: "MP4"
        }
    }

    public var fileExtension: String {
        switch self {
        case .wav: "wav"
        case .flac: "flac"
        case .m4aAAC, .alac: "m4a"
        case .aiff: "aiff"
        case .mp4Video: "mp4"
        }
    }

    public var contentType: UTType {
        switch self {
        case .wav: .wav
        case .flac: UTType(filenameExtension: "flac") ?? .audio
        case .m4aAAC, .alac: .mpeg4Audio
        case .aiff: .aiff
        case .mp4Video: .mpeg4Movie
        }
    }

    /// Bit depths the format can write (empty = not applicable, e.g. AAC).
    public var supportedBitDepths: [ExportBitDepth] {
        switch self {
        case .wav: [.bits16, .bits24, .float32]
        case .flac, .alac, .aiff: [.bits16, .bits24]
        case .m4aAAC, .mp4Video: []
        }
    }

    public var defaultBitDepth: ExportBitDepth? {
        switch self {
        case .wav, .flac, .alac, .aiff: .bits24
        case .m4aAAC, .mp4Video: nil
        }
    }

    /// AAC bit rates (kbps); empty for every non-AAC format.
    public var supportedBitrates: [Int] {
        (self == .m4aAAC || self == .mp4Video) ? [192, 256, 320] : []
    }

    public var defaultBitrateKbps: Int? {
        (self == .m4aAAC || self == .mp4Video) ? 256 : nil
    }

    public var isLossless: Bool { self != .m4aAAC && self != .mp4Video }

    /// True for the video container.
    public var isVideo: Bool { self == .mp4Video }

    /// WAV is rendered straight to the target; every other format goes
    /// through a temporary 24-bit WAV (then `AudioFileTranscoder`, or the
    /// MP4 video exporter for `.mp4Video`).
    public var needsTranscode: Bool { self != .wav }

    /// Default file name for `base` ("Song" → "Song.flac").
    public func fileName(base: String) -> String { "\(base).\(fileExtension)" }
}
