// SPDX-License-Identifier: GPL-3.0-or-later
// Real-file checks of the MP4 video exporter and its frame renderer. Nothing
// here plays sound: audio is a generated WAV, the picture is a generated PNG.

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MidiAudio
import Testing
import UniformTypeIdentifiers

@testable import MidiPlayerAppKit

private func makeDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "mp4-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeWAV(in dir: URL, seconds: Double) throws -> URL {
    let url = dir.appendingPathComponent("source.wav")
    let rate = 48_000.0
    let file = try AVAudioFile(
        forWriting: url,
        settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    let frames = AVAudioFrameCount(rate * seconds)
    let buffer = try #require(
        AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    buffer.frameLength = frames
    for ch in 0..<2 {
        let p = try #require(buffer.floatChannelData)[ch]
        for i in 0..<Int(frames) {
            let t = Double(i) / rate
            p[i] = Float(0.35 * sin(2 * Double.pi * 440 * t) + 0.2 * sin(2 * Double.pi * 3_000 * t))
        }
    }
    try file.write(from: buffer)
    return url
}

/// A bright two-colour PNG, generated in code.
private func makePNG(in dir: URL, width: Int = 320, height: Int = 200) throws -> URL {
    let url = dir.appendingPathComponent("bg.png")
    let ctx = try #require(VideoFrameRenderer.makeContext(width: width, height: height))
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.6, blue: 0.1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    let image = try #require(ctx.makeImage())
    let dest = try #require(
        CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    return url
}

private func meanBrightness(_ image: CGImage) -> Double {
    guard
        let ctx = CGContext(
            data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let data = ctx.data
    else { return 0 }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 9))
    let bytes = data.bindMemory(to: UInt8.self, capacity: 16 * 9 * 4)
    var sum = 0
    for i in 0..<(16 * 9) {
        sum += Int(bytes[4 * i]) + Int(bytes[4 * i + 1]) + Int(bytes[4 * i + 2])
    }
    return Double(sum) / Double(16 * 9 * 3) / 255
}

@Suite struct VideoFrameRendererTests {
    @Test func previewRendersWithAndWithoutBackground() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var settings = VideoExportSettings()
        // Word overlays default off; this case composites them on purpose.
        settings.showTitle = true
        settings.showStandardBadge = true
        settings.showSynthSource = true
        settings.showProgressBar = true
        settings.customSubtitle = "作者"
        settings.customFooter = "footer"
        let info = VideoSongInfo(
            title: "測試曲目 Test", standardBadge: "GS", synthSource: "GM/GS 音源", durationSeconds: 120
        )
        let plain = try #require(
            VideoFrameRenderer.renderPreviewImage(
                settings: settings, metadata: info, size: CGSize(width: 640, height: 360)))
        #expect(plain.width == 640 && plain.height == 360)
        #expect(meanBrightness(plain) > 0.02)

        settings.backgroundImageURL = try makePNG(in: dir)
        settings.backgroundDimOpacity = 0
        let withBG = try #require(
            VideoFrameRenderer.renderPreviewImage(
                settings: settings, metadata: info, size: CGSize(width: 640, height: 360)))
        #expect(meanBrightness(withBG) > meanBrightness(plain))
        settings.backgroundScaleMode = .fit
        let fit = try #require(
            VideoFrameRenderer.renderPreviewImage(
                settings: settings, metadata: info, size: CGSize(width: 640, height: 360)))
        #expect(meanBrightness(fit) > 0.1)
        // Dimming darkens.
        settings.backgroundDimOpacity = 0.8
        let dim = try #require(
            VideoFrameRenderer.renderPreviewImage(
                settings: settings, metadata: info, size: CGSize(width: 640, height: 360)))
        #expect(meanBrightness(dim) < meanBrightness(fit))
    }

    @Test func unreadableBackgroundIsReported() {
        var settings = VideoExportSettings()
        settings.backgroundImageURL = URL(fileURLWithPath: "/nonexistent/none.png")
        let renderer = VideoFrameRenderer(
            settings: settings, info: VideoSongInfo(title: "x"),
            size: CGSize(width: 320, height: 180))
        #expect(renderer.backgroundFailed)
    }

    @Test func aspectRectFillAndFit() {
        let fill = VideoFrameRenderer.aspectRect(
            imageSize: CGSize(width: 100, height: 100), in: CGSize(width: 160, height: 90),
            fill: true)
        #expect(fill.width == 160 && fill.height == 160 && fill.minY == -35)
        let fit = VideoFrameRenderer.aspectRect(
            imageSize: CGSize(width: 100, height: 100), in: CGSize(width: 160, height: 90),
            fill: false)
        #expect(fit.width == 90 && fit.height == 90 && fit.minX == 35)
    }

    @Test func timeTextFormats() {
        #expect(VideoFrameRenderer.timeText(position: 72, duration: 225) == "01:12 / 03:45")
        #expect(
            VideoFrameRenderer.timeText(position: 3_700, duration: 7_200) == "1:01:40 / 2:00:00")
        #expect(VideoFrameRenderer.timeText(position: 59.6, duration: 120.9) == "00:59 / 02:00")
    }

    @Test func spectrumLevelsClampAndMap() {
        let levels = VideoSpectrumLevels(analyzerCells: [0, 16, 8, 99], analyzerPeaks: [16])
        #expect(levels.cells.count == 16 && levels.cells[0] == 0 && levels.cells[1] == 12)
        #expect(levels.cells[2] == 6 && levels.cells[3] == 12)
        #expect(levels.peaks[0] == 12 && levels.peaks[1] == 0)
    }

    @Test func hidingTitleRemovesTitleAndSubtitlePixels() throws {
        var s = VideoExportSettings()
        s.showTitle = true  // words default off; opt in to compare shown vs hidden
        s.showStandardBadge = false
        s.showSynthSource = false
        s.showSpectrum = false
        s.showProgressBar = false
        s.customSubtitle = "Subtitle"
        let info = VideoSongInfo(title: "Song Title")
        let size = CGSize(width: 800, height: 450)
        let shown = try #require(
            VideoFrameRenderer.renderPreviewImage(settings: s, metadata: info, size: size))
        s.showTitle = false
        let hidden = try #require(
            VideoFrameRenderer.renderPreviewImage(settings: s, metadata: info, size: size))
        s.customSubtitle = ""
        let blank = try #require(
            VideoFrameRenderer.renderPreviewImage(settings: s, metadata: info, size: size))
        #expect(pixelBytes(shown) != pixelBytes(hidden))
        #expect(pixelBytes(hidden) == pixelBytes(blank))
    }

    private func pixelBytes(_ image: CGImage) -> Data {
        image.dataProvider?.data as Data? ?? Data()
    }

    /// Mean of the (premultiplied BGRA) channels at one pixel, 0...1.
    private func pixelLuminance(_ image: CGImage, x: Int, yFromTop: Int) -> Double {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let offset = yFromTop * image.bytesPerRow + x * 4
        guard offset + 2 < data.count else { return 0 }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return (Double(bytes[offset]) + Double(bytes[offset + 1]) + Double(bytes[offset + 2]))
                / 3 / 255
        }
    }

    @Test func exportDefaultsKeepWordsOffSpectrumOn() {
        let s = VideoExportSettings()
        #expect(s.showTitle == false)
        #expect(s.showStandardBadge == false)
        #expect(s.showSynthSource == false)
        #expect(s.showProgressBar == false)
        #expect(s.showSpectrum == true)
        #expect(s.customTitle.isEmpty && s.customSubtitle.isEmpty && s.customFooter.isEmpty)
    }

    @Test(arguments: [true, false])
    func bottomGradientFollowsProgressBarToggle(showSpectrum: Bool) throws {
        // Sample above and below the spectrum on a solid background.
        // Keep the spectrum identical when comparing manual text overlays.
        let bgCtx = try #require(VideoFrameRenderer.makeContext(width: 64, height: 64))
        bgCtx.setFillColor(CGColor(srgbRed: 0.78, green: 0.78, blue: 0.78, alpha: 1))
        bgCtx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let bg = try #require(bgCtx.makeImage())
        let size = CGSize(width: 640, height: 360)
        let info = VideoSongInfo(title: "Song", durationSeconds: 120)

        func render(progress: Bool) throws -> CGImage {
            var s = VideoExportSettings()
            s.backgroundDimOpacity = 0
            s.showSpectrum = showSpectrum
            s.showProgressBar = progress
            let renderer = VideoFrameRenderer(
                settings: s, info: info, size: size, background: bg)
            let ctx = try #require(VideoFrameRenderer.makeContext(width: 640, height: 360))
            renderer.draw(into: ctx, spectrum: .silent, position: 0)
            return try #require(ctx.makeImage())
        }
        let off = try render(progress: false)
        let on = try render(progress: true)
        let x = 320
        let topY = 60  // above the gradient's 42% start
        let bottomY = 345  // below track, footer line and time text
        let offTop = pixelLuminance(off, x: x, yFromTop: topY)
        let offBottom = pixelLuminance(off, x: x, yFromTop: bottomY)
        let onTop = pixelLuminance(on, x: x, yFromTop: topY)
        let onBottom = pixelLuminance(on, x: x, yFromTop: bottomY)
        #expect(abs(offBottom - offTop) < 0.02, "off top \(offTop) bottom \(offBottom)")
        #expect(abs(onTop - offTop) < 0.02, "on-top \(onTop) vs off-top \(offTop)")
        #expect(onBottom < offBottom - 0.15, "off \(offBottom) on \(onBottom)")

        // Turning words back on by hand still changes the picture.
        var manual = VideoExportSettings()
        manual.backgroundDimOpacity = 0
        manual.showSpectrum = showSpectrum
        manual.showTitle = true
        manual.customFooter = "footer"
        let manualRenderer = VideoFrameRenderer(
            settings: manual, info: info, size: size, background: bg)
        let mctx = try #require(VideoFrameRenderer.makeContext(width: 640, height: 360))
        manualRenderer.draw(into: mctx, spectrum: .silent, position: 0)
        let manualImage = try #require(mctx.makeImage())
        #expect(pixelBytes(manualImage) != pixelBytes(off))
    }

    @Test func settingsNormalizeAndResolveTitle() {
        var s = VideoExportSettings()
        s.backgroundDimOpacity = 3
        s.audioBitrateKbps = 999
        let n = s.normalized()
        #expect(n.backgroundDimOpacity == VideoExportSettings.maxDim && n.audioBitrateKbps == 256)
        #expect(s.resolvedTitle(songTitle: "Song") == "Song")
        s.customTitle = "  Custom "
        #expect(
            s.resolvedTitle(songTitle: "Song") == "  Custom ".trimmingCharacters(in: .whitespaces))
        #expect(VideoSongInfo.badge(for: [.gm1, .gs]) == "GS")
        #expect(VideoSongInfo.badge(for: []) == nil)
    }
}

@Suite struct MP4VideoExporterTests {
    @Test func exports720pWithBackgroundAndCustomText() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeWAV(in: dir, seconds: 1.5)
        var settings = VideoExportSettings()
        settings.resolution = .hd720
        // Words default off; enable them by hand to exercise the text path.
        settings.showTitle = true
        settings.showStandardBadge = true
        settings.showSynthSource = true
        settings.showProgressBar = true
        settings.customTitle = "自訂標題 Custom"
        settings.customSubtitle = "Subtitle"
        settings.customFooter = "Footer"
        settings.backgroundImageURL = try makePNG(in: dir)
        settings.backgroundDimOpacity = 0.2
        let out = dir.appendingPathComponent("out.mp4")
        let reported = Box([Double]())
        try await Task.detached {
            try MP4VideoExporter.export(
                wav: wav, to: out, settings: settings,
                info: VideoSongInfo(title: "Song", standardBadge: "GS", synthSource: "GM/GS 音源"),
                progress: { p in reported.mutate { $0.append(p) } })
        }.value

        let asset = AVURLAsset(url: out)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(video.count == 1 && audio.count == 1)
        let size = try await video[0].load(.naturalSize)
        #expect(Int(size.width) == 1280 && Int(size.height) == 720)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 1.5) < 0.25, "duration \(duration)")
        let fps = try await video[0].load(.nominalFrameRate)
        #expect(abs(fps - 30) < 1)

        let descriptions = try await audio[0].load(.formatDescriptions)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(descriptions[0]))
        #expect(asbd.pointee.mFormatID == kAudioFormatMPEG4AAC)
        #expect(asbd.pointee.mChannelsPerFrame == 2)
        #expect(asbd.pointee.mSampleRate == 48_000)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let frame = try await generator.image(at: CMTime(seconds: 0.7, preferredTimescale: 600))
            .image
        #expect(meanBrightness(frame) > 0.08)

        let values = reported.value
        #expect(values.last == 1)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
        // Only the finished file remains.
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: dir.path).filter {
                $0.hasSuffix(".mp4")
            } == ["out.mp4"])
    }

    @Test func longerClipStreamsWithoutStallingEitherTrack() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeWAV(in: dir, seconds: 12)
        var settings = VideoExportSettings()
        settings.resolution = .hd720
        let out = dir.appendingPathComponent("long.mp4")
        try await Task.detached {
            try MP4VideoExporter.export(
                wav: wav, to: out, settings: settings, info: VideoSongInfo(title: "Long"))
        }.value
        let asset = AVURLAsset(url: out)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 12) < 0.3, "duration \(duration)")
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let vRange = try await video[0].load(.timeRange).duration.seconds
        let aRange = try await audio[0].load(.timeRange).duration.seconds
        #expect(abs(vRange - aRange) < 0.2, "video \(vRange) audio \(aRange)")
    }

    @Test func missingBackgroundFailsBeforeWriting() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeWAV(in: dir, seconds: 0.5)
        var settings = VideoExportSettings()
        settings.resolution = .hd720
        settings.backgroundImageURL = dir.appendingPathComponent("nope.png")
        let out = dir.appendingPathComponent("out.mp4")
        await #expect(throws: MP4VideoExportError.self) {
            try MP4VideoExporter.export(
                wav: wav, to: out, settings: settings, info: VideoSongInfo(title: "x"))
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: dir.path).filter {
                $0.hasSuffix(".mp4")
            }.isEmpty)
    }

    @Test func overwriteFalseRefusesExistingFile() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeWAV(in: dir, seconds: 0.4)
        let out = dir.appendingPathComponent("exists.mp4")
        try Data("keep".utf8).write(to: out)
        var settings = VideoExportSettings()
        settings.resolution = .hd720
        #expect(throws: MP4VideoExportError.destinationExists("exists.mp4")) {
            try MP4VideoExporter.export(
                wav: wav, to: out, settings: settings, info: VideoSongInfo(title: "x"),
                overwrite: false)
        }
        #expect(try Data(contentsOf: out) == Data("keep".utf8))
    }

    @Test func cancellationLeavesNoFiles() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeWAV(in: dir, seconds: 20)
        var settings = VideoExportSettings()
        settings.resolution = .hd720
        let out = dir.appendingPathComponent("cancel.mp4")
        let started = Box(false)
        let task = Task.detached {
            try MP4VideoExporter.export(
                wav: wav, to: out, settings: settings, info: VideoSongInfo(title: "x"),
                progress: { _ in started.mutate { $0 = true } })
        }
        for _ in 0..<400 where !started.value { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        do {
            try await task.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".mp4") }
        #expect(leftovers.isEmpty)
    }
}

private final class Box<T>: @unchecked Sendable {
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
