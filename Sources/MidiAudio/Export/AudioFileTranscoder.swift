// SPDX-License-Identifier: GPL-3.0-or-later
// Native WAV → FLAC / M4A-AAC / ALAC / AIFF transcoder (AVFoundation /
// AudioToolbox only). Writes to a hidden sibling temp file with the real
// extension (AVAudioFile picks the container from it), then moves it over
// the destination atomically. Every exit path (done, cancel, error)
// deletes the temp file; an existing destination stays byte-identical
// unless the move finally replaces it.

import AVFoundation
import Foundation

public enum AudioFileTranscoder {
    public enum TranscodeError: Error, Equatable, CustomStringConvertible {
        case sourceUnreadable(String)
        case unsupportedFormat(String)
        case destinationExists(String)
        case writeFailed(String)

        public var description: String {
            switch self {
            case .sourceUnreadable(let m): "cannot read source: \(m)"
            case .unsupportedFormat(let m): "unsupported format: \(m)"
            case .destinationExists(let m): "destination exists: \(m)"
            case .writeFailed(let m): "write failed: \(m)"
            }
        }
    }

    private static let blockFrames: AVAudioFrameCount = 16_384

    /// Output file settings for `format` at `quality` (exposed for tests).
    public static func outputSettings(
        format: ExportMediaFormat, quality: ExportQuality, sampleRate: Double, channels: Int
    ) throws -> [String: Any] {
        let q = quality.normalized(for: format)
        var settings: [String: Any] = [
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        switch format {
        case .wav, .mp4Video:
            throw TranscodeError.unsupportedFormat(
                "\(format.shortName) is not an audio transcode target")
        case .flac:
            settings[AVFormatIDKey] = kAudioFormatFLAC
            settings[AVLinearPCMBitDepthKey] = q.bitDepth == .bits16 ? 16 : 24
        case .alac:
            settings[AVFormatIDKey] = kAudioFormatAppleLossless
            settings[AVEncoderBitDepthHintKey] = q.bitDepth == .bits16 ? 16 : 24
        case .m4aAAC:
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateKey] = q.aacBitrateKbps * 1000
            settings[AVEncoderAudioQualityKey] = AVAudioQuality.max.rawValue
        case .aiff:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = q.bitDepth == .bits16 ? 16 : 24
            settings[AVLinearPCMIsBigEndianKey] = true
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        }
        return settings
    }

    /// Transcodes `source` (any PCM file AVAudioFile reads) into `format` at
    /// `destination`. Blocking; call from a background task. `progress` is
    /// 0...1 and runs on the calling thread. Throws `CancellationError` when
    /// the surrounding task is cancelled (checked once per block).
    public static func transcode(
        source: URL, to destination: URL, format: ExportMediaFormat,
        quality: ExportQuality = ExportQuality(), overwrite: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws {
        guard format.needsTranscode, !format.isVideo else {
            throw TranscodeError.unsupportedFormat("\(format.shortName) needs no audio transcode")
        }
        let fm = FileManager.default
        if !overwrite, fm.fileExists(atPath: destination.path) {
            throw TranscodeError.destinationExists(destination.lastPathComponent)
        }
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw TranscodeError.sourceUnreadable("\(error)")
        }
        let channels = Int(input.processingFormat.channelCount)
        let settings = try outputSettings(
            format: format, quality: quality,
            sampleRate: input.processingFormat.sampleRate, channels: channels)

        let temp = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(UUID().uuidString.prefix(8))-export.\(format.fileExtension)")
        var finished = false
        defer { if !finished { try? fm.removeItem(at: temp) } }

        do {
            // Scope the writer: AVAudioFile finalizes the container on dealloc.
            try autoreleasepool {
                let output = try AVAudioFile(
                    forWriting: temp, settings: settings,
                    commonFormat: .pcmFormatFloat32, interleaved: false)
                guard
                    let buffer = AVAudioPCMBuffer(
                        pcmFormat: input.processingFormat, frameCapacity: blockFrames)
                else { throw TranscodeError.writeFailed("buffer allocation") }
                let total = max(1, input.length)
                while input.framePosition < input.length {
                    try Task.checkCancellation()
                    try input.read(into: buffer, frameCount: blockFrames)
                    if buffer.frameLength == 0 { break }
                    try output.write(from: buffer)
                    progress?(min(1, Double(input.framePosition) / Double(total)))
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TranscodeError {
            throw error
        } catch {
            throw TranscodeError.writeFailed("\(error)")
        }

        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: destination)
            }
            finished = true
        } catch {
            throw TranscodeError.writeFailed("finalize: \(error)")
        }
        progress?(1)
    }
}
