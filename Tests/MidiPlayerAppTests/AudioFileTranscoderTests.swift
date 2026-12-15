// SPDX-License-Identifier: GPL-3.0-or-later
// Real-file checks of the WAV → FLAC / M4A (AAC) / ALAC / AIFF transcoder.

import AVFoundation
import Foundation
import MidiAudio
import Testing

private func makeSourceWAV(in dir: URL, seconds: Double = 1.0) throws -> URL {
    let url = dir.appendingPathComponent("source.wav")
    let sampleRate = 48_000.0
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 24,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(
        forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let frames = AVAudioFrameCount(sampleRate * seconds)
    let buffer = try #require(
        AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    buffer.frameLength = frames
    for ch in 0..<2 {
        let p = try #require(buffer.floatChannelData)[ch]
        for i in 0..<Int(frames) {
            p[i] = Float(0.4 * sin(2 * Double.pi * 440 * Double(i) / sampleRate))
        }
    }
    try file.write(from: buffer)
    return url
}

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "transcoder-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct AudioFileTranscoderTests {
    @Test(arguments: [ExportMediaFormat.flac, .m4aAAC, .alac, .aiff])
    func transcodedFileReadsBack(format: ExportMediaFormat) throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir)
        let dest = dir.appendingPathComponent("out.\(format.fileExtension)")
        let reported = LockedBox<[Double]>([])
        try AudioFileTranscoder.transcode(
            source: source, to: dest, format: format,
            quality: ExportQuality.default(for: format),
            progress: { p in reported.mutate { $0.append(p) } })

        let read = try AVAudioFile(forReading: dest)
        #expect(read.fileFormat.channelCount == 2)
        #expect(read.fileFormat.sampleRate == 48_000)
        #expect(read.length > 0)
        // Roughly one second (codec padding allowed).
        #expect(abs(Double(read.length) - 48_000) < 4_096)
        let values = reported.value
        #expect(values.last == 1)
        #expect(values == values.sorted())
        // No temp leftovers beside the destination.
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!names.contains { $0.hasPrefix(".") })
    }

    @Test func containersMatchTheRequestedCodec() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir, seconds: 0.5)
        let expectations: [(ExportMediaFormat, AudioFormatID)] = [
            (.flac, kAudioFormatFLAC), (.m4aAAC, kAudioFormatMPEG4AAC),
            (.alac, kAudioFormatAppleLossless), (.aiff, kAudioFormatLinearPCM),
        ]
        for (format, codec) in expectations {
            let dest = dir.appendingPathComponent("c.\(format.fileExtension)")
            try? FileManager.default.removeItem(at: dest)
            try AudioFileTranscoder.transcode(source: source, to: dest, format: format)
            let read = try AVAudioFile(forReading: dest)
            let id = read.fileFormat.streamDescription.pointee.mFormatID
            #expect(id == codec, "\(format.rawValue)")
        }
    }

    @Test func aacBitrateChangesFileSize() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir, seconds: 3)
        let low = dir.appendingPathComponent("low.m4a")
        let high = dir.appendingPathComponent("high.m4a")
        try AudioFileTranscoder.transcode(
            source: source, to: low, format: .m4aAAC, quality: ExportQuality(aacBitrateKbps: 192))
        try AudioFileTranscoder.transcode(
            source: source, to: high, format: .m4aAAC, quality: ExportQuality(aacBitrateKbps: 320))
        let lowSize = try #require(
            try FileManager.default.attributesOfItem(atPath: low.path)[.size] as? Int)
        let highSize = try #require(
            try FileManager.default.attributesOfItem(atPath: high.path)[.size] as? Int)
        #expect(highSize > lowSize)
    }

    @Test func overwriteFalseKeepsExistingDestination() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir, seconds: 0.2)
        let dest = dir.appendingPathComponent("out.flac")
        try Data("keep".utf8).write(to: dest)
        #expect(throws: AudioFileTranscoder.TranscodeError.self) {
            try AudioFileTranscoder.transcode(
                source: source, to: dest, format: .flac, overwrite: false)
        }
        #expect(try Data(contentsOf: dest) == Data("keep".utf8))
        // overwrite: true replaces it with a real FLAC.
        try AudioFileTranscoder.transcode(source: source, to: dest, format: .flac, overwrite: true)
        #expect(try AVAudioFile(forReading: dest).length > 0)
    }

    @Test func wavIsNotTranscoded() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir, seconds: 0.1)
        #expect(throws: AudioFileTranscoder.TranscodeError.self) {
            try AudioFileTranscoder.transcode(
                source: source, to: dir.appendingPathComponent("x.wav"), format: .wav)
        }
    }

    @Test func cancellationLeavesNoTempOrDestination() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeSourceWAV(in: dir, seconds: 20)
        let dest = dir.appendingPathComponent("cancelled.flac")
        let task = Task.detached {
            try AudioFileTranscoder.transcode(
                source: source, to: dest, format: .flac,
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        do {
            try await task.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names == ["source.wav"])
    }

    @Test func missingSourceFailsCleanly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: AudioFileTranscoder.TranscodeError.self) {
            try AudioFileTranscoder.transcode(
                source: dir.appendingPathComponent("nope.wav"),
                to: dir.appendingPathComponent("o.flac"), format: .flac)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}

/// Tiny lock-protected box for values mutated from the transcoder's callback.
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}
