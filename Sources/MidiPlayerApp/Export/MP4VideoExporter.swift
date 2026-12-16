// SPDX-License-Identifier: GPL-3.0-or-later
// Native MP4 export (AVAssetWriter, H.264 + AAC; no ffmpeg). Input is the
// already-rendered offline WAV of the song; the video is a 30 fps "now
// playing" card whose spectrum is computed from the very same samples that
// are encoded into the soundtrack, so picture and sound cannot drift apart.

import AVFoundation
import Accelerate
import CoreMedia
import CoreVideo
import Foundation

public enum MP4VideoExportError: Error, LocalizedError, Equatable {
    case sourceUnreadable(String)
    case backgroundUnreadable(String)
    case destinationExists(String)
    case writerFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .sourceUnreadable(let why): L10n.tr("ui.16706168f6", "\(why)")
        case .backgroundUnreadable(let name): L10n.tr("ui.373dedca2b", "\(name)")
        case .destinationExists(let name): L10n.tr("ui.a1023b14d8", "\(name)")
        case .writerFailed(let why): L10n.tr("ui.0a89e5d651", "\(why)")
        case .timedOut: L10n.tr("MP4VideoExporter.timedOut")
        }
    }
}

public enum MP4VideoExporter {
    /// Encodes `wav` into `destination` (.mp4). Blocking: call it from a
    /// detached task. `progress` runs 0...1 over this stage only. Honours
    /// task cancellation per frame; every exit path deletes the temp file.
    public static func export(
        wav: URL, to destination: URL, settings rawSettings: VideoExportSettings,
        info: VideoSongInfo, overwrite: Bool = true,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) throws {
        let settings = rawSettings.normalized()
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path), !overwrite {
            throw MP4VideoExportError.destinationExists(destination.lastPathComponent)
        }
        try Task.checkCancellation()

        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forReading: wav, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch { throw MP4VideoExportError.sourceUnreadable(error.localizedDescription) }
        let format = file.processingFormat
        let rate = format.sampleRate
        let totalFrames = file.length
        guard totalFrames > 0, rate > 0 else { throw MP4VideoExportError.sourceUnreadable(L10n.tr("ui.efb9ee76c5")) }

        if let url = settings.backgroundImageURL,
            VideoFrameRenderer.loadBackground(url: url, maxPixel: 64) == nil
        {
            throw MP4VideoExportError.backgroundUnreadable(url.lastPathComponent)
        }

        var songInfo = info
        songInfo.durationSeconds = Double(totalFrames) / rate
        let size = CGSize(width: settings.resolution.width, height: settings.resolution.height)
        let renderer = VideoFrameRenderer(settings: settings, info: songInfo, size: size)

        let fps = VideoResolution.framesPerSecond
        let chunk = max(1, Int((rate / Double(fps)).rounded()))
        let videoFrameCount = Int((totalFrames + Int64(chunk) - 1) / Int64(chunk))

        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString.prefix(8))-export.mp4")
        try? fm.removeItem(at: temp)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: temp) } }

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: temp, fileType: .mp4) } catch {
            throw MP4VideoExportError.writerFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: settings.resolution.width,
                AVVideoHeightKey: settings.resolution.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: settings.resolution.videoBitRate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey: fps * 2,
                    AVVideoExpectedSourceFrameRateKey: fps,
                ],
            ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: settings.resolution.width,
                kCVPixelBufferHeightKey as String: settings.resolution.height,
            ])

        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: settings.audioBitrateKbps * 1000,
            ])
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw MP4VideoExportError.writerFailed(L10n.tr("ui.f9c49340a6"))
        }
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            throw MP4VideoExportError.writerFailed(
                writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        func abort(_ error: Error) -> Error {
            writer.cancelWriting()
            return error
        }

        // Spectrum state.
        let dft: vDSP.DiscreteFourierTransform<Float>
        do {
            dft = try vDSP.DiscreteFourierTransform<Float>(
                previous: nil, count: SpectrumDSP.frameSize, direction: .forward,
                transformType: .complexComplex, ofType: Float.self)
        } catch { throw abort(MP4VideoExportError.writerFailed("FFT")) }
        let window = SpectrumDSP.hannWindow()
        var ballistics = SpectrumBallistics()
        var mono = [Float](repeating: 0, count: SpectrumDSP.frameSize)

        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk))
        else { throw abort(MP4VideoExportError.sourceUnreadable("buffer")) }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var formatDescription: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &formatDescription)
        guard let formatDescription else { throw abort(MP4VideoExportError.writerFailed(L10n.tr("ui.01e1db05fe"))) }

        var position: Int64 = 0
        var produced = 0
        var appendedVideo = 0
        let channels = Int(format.channelCount)
        var interleaved = [Float](repeating: 0, count: chunk * 2)
        // The writer interleaves by time and may hold video back until the
        // audio is a little ahead (and vice versa), so feeding strictly in
        // lock-step can deadlock. Slices are produced into two small queues
        // (the video queue holds only spectrum levels, not pixels) and each
        // input is fed whenever it says it is ready.
        var pendingVideo: [(index: Int, time: Double, levels: VideoSpectrumLevels)] = []
        var pendingAudio: [CMSampleBuffer] = []
        var lastProgress = Date()
        var videoFinished = false
        var audioFinished = false

        func produceSlice() throws {
            let want = AVAudioFrameCount(min(Int64(chunk), totalFrames - position))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: want)
            let n = Int(buffer.frameLength)
            if n == 0 {
                position = totalFrames
                return
            }
            guard let data = buffer.floatChannelData else {
                throw MP4VideoExportError.sourceUnreadable("PCM")
            }
            let left = data[0]
            let right = channels > 1 ? data[1] : data[0]
            var monoChunk = [Float](repeating: 0, count: n)
            for i in 0..<n {
                interleaved[2 * i] = left[i]
                interleaved[2 * i + 1] = right[i]
                monoChunk[i] = 0.5 * (left[i] + right[i])
            }
            if n >= mono.count {
                mono = Array(monoChunk.suffix(mono.count))
            } else {
                mono.removeFirst(n)
                mono.append(contentsOf: monoChunk)
            }
            let targets = SpectrumDSP.bandPeaks(
                magnitudes: SpectrumDSP.magnitudes(frames: mono, window: window, dft: dft)
            ).map(SpectrumDSP.dbfs(magnitude:))
            // The live meter advances at 60 Hz; two steps per video frame
            // keep the same fall speed.
            let t = Double(position) / rate
            ballistics.advance(targetDb: targets, now: t)
            ballistics.advance(targetDb: targets, now: t + 1.0 / 60)
            pendingVideo.append(
                (
                    produced, t,
                    VideoSpectrumLevels(
                        analyzerCells: ballistics.cells(), analyzerPeaks: ballistics.peakCells())
                ))
            pendingAudio.append(
                try makeSampleBuffer(
                    interleaved: interleaved, frames: n, rate: rate,
                    pts: CMTime(value: position, timescale: CMTimeScale(rate)),
                    format: formatDescription))
            position += Int64(n)
            produced += 1
        }

        func appendVideo(_ item: (index: Int, time: Double, levels: VideoSpectrumLevels)) throws {
            guard let pool = adaptor.pixelBufferPool else {
                throw MP4VideoExportError.writerFailed("pixel pool")
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard let pixelBuffer else { throw MP4VideoExportError.writerFailed("pixel buffer") }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer),
                let ctx = CGContext(
                    data: base, width: settings.resolution.width,
                    height: settings.resolution.height, bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue)
            {
                renderer.draw(into: ctx, spectrum: item.levels, position: item.time)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let time = CMTime(value: CMTimeValue(item.index), timescale: CMTimeScale(fps))
            guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                throw MP4VideoExportError.writerFailed(
                    writer.error?.localizedDescription ?? "append video")
            }
        }

        do {
            while !videoFinished || !audioFinished {
                try Task.checkCancellation()
                var moved = false
                // Feed the starved input's queue first.
                if position < totalFrames, pendingVideo.isEmpty || pendingAudio.isEmpty {
                    try produceSlice()
                    moved = true
                }
                while videoInput.isReadyForMoreMediaData, !pendingVideo.isEmpty {
                    try appendVideo(pendingVideo.removeFirst())
                    appendedVideo += 1
                    progress(min(0.99, Double(appendedVideo) / Double(videoFrameCount)))
                    moved = true
                }
                while audioInput.isReadyForMoreMediaData, !pendingAudio.isEmpty {
                    guard audioInput.append(pendingAudio.removeFirst()) else {
                        throw MP4VideoExportError.writerFailed(
                            writer.error?.localizedDescription ?? "append audio")
                    }
                    moved = true
                }
                // A drained input must be closed as soon as possible: the writer
                // holds the other track back until it knows no more is coming.
                if position >= totalFrames {
                    if pendingAudio.isEmpty, !audioFinished {
                        audioInput.markAsFinished()
                        audioFinished = true
                        moved = true
                    }
                    if pendingVideo.isEmpty, !videoFinished {
                        videoInput.markAsFinished()
                        videoFinished = true
                        moved = true
                    }
                }
                if writer.status == .failed || writer.status == .cancelled {
                    throw MP4VideoExportError.writerFailed(
                        writer.error?.localizedDescription ?? "writer")
                }
                if moved {
                    lastProgress = Date()
                } else {
                    if Date().timeIntervalSince(lastProgress) > 60 {
                        throw MP4VideoExportError.timedOut
                    }
                    usleep(1000)
                }
            }
            try Task.checkCancellation()
        } catch {
            throw abort(error)
        }

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            if Task.isCancelled {
                writer.cancelWriting()
                throw CancellationError()
            }
        }
        guard writer.status == .completed else {
            throw MP4VideoExportError.writerFailed(writer.error?.localizedDescription ?? "finish")
        }

        // Atomic publish.
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
        finished = true
        progress(1)
    }

    // MARK: Helpers

    private static func makeSampleBuffer(
        interleaved: [Float], frames: Int, rate: Double, pts: CMTime,
        format: CMAudioFormatDescription
    ) throws -> CMSampleBuffer {
        let bytes = frames * 8
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == kCMBlockBufferNoErr, let block else {
            throw MP4VideoExportError.writerFailed("block buffer \(status)")
        }
        status = interleaved.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                dataLength: bytes)
        }
        guard status == kCMBlockBufferNoErr else {
            throw MP4VideoExportError.writerFailed("block copy \(status)")
        }
        var sample: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frames, presentationTimeStamp: pts, packetDescriptions: nil,
            sampleBufferOut: &sample)
        guard status == noErr, let sample else {
            throw MP4VideoExportError.writerFailed("sample buffer \(status)")
        }
        return sample
    }
}
