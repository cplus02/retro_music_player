// SPDX-License-Identifier: GPL-3.0-or-later
// E18: offline WAV exporter acceptance (§7.3, §9.2).
//
// Uses the shared E17 fixtures (tone backend, song builders — same target).

import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

private struct WAVInfo {
    var tag: UInt16
    var channels: UInt16
    var rate: UInt32
    var bits: UInt16
    var frames: Int
}

private func parseWAV(_ url: URL) throws -> (info: WAVInfo, data: Data) {
    let data = try Data(contentsOf: url)
    #expect(data.count >= 44)
    func tag(_ offset: Int) -> String {
        String(bytes: data[offset..<offset + 4], encoding: .ascii) ?? ""
    }
    func u16(_ offset: Int) -> UInt16 {
        UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }
    func u32(_ offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }
    #expect(tag(0) == "RIFF")
    #expect(tag(8) == "WAVE")
    #expect(tag(12) == "fmt ")
    #expect(u32(16) == 16)
    #expect(tag(36) == "data")
    let bits = u16(34)
    let dataBytes = Int(u32(40))
    #expect(data.count == 44 + dataBytes)  // exact size math (no trailing junk)
    let frameBytes = Int(bits / 8) * 2
    return (
        WAVInfo(
            tag: u16(20), channels: u16(22), rate: u32(24), bits: bits,
            frames: dataBytes / frameBytes
        ), data
    )
}

private func decodedRMS(_ data: Data, info: WAVInfo) -> Float {
    let bytes = [UInt8](data[44...])
    var sum: Float = 0
    var count = 0
    switch info.bits {
    case 16:
        for i in stride(from: 0, to: bytes.count, by: 2) {
            let raw = Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)
            let sample = Float(raw) / 32768
            sum += sample * sample
            count += 1
        }
    case 24:
        for i in stride(from: 0, to: bytes.count, by: 3) {
            var raw = Int32(bytes[i]) | Int32(bytes[i + 1]) << 8 | Int32(bytes[i + 2]) << 16
            if raw & 0x800000 != 0 { raw |= Int32(bitPattern: 0xFF00_0000) }
            let sample = Float(raw) / 8_388_608
            sum += sample * sample
            count += 1
        }
    default:
        bytes.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: Float.self, capacity: bytes.count / 4) {
                floats in
                for i in 0..<(bytes.count / 4) {
                    sum += floats[i] * floats[i]
                    count += 1
                }
            }
        }
    }
    return (sum / Float(max(1, count))).squareRoot()
}

private func exportPayload(sampleRate: Double = 48_000) throws -> CommitSongPayload {
    let tone = TestToneBackend()
    try tone.configure(sampleRate: sampleRate)
    var (payload, _) = try commitPayload(noteKey: 60)
    payload.midiBackends = [tone]
    return payload
}

/// Interleaved stereo, excluding the WAV header. Use a fresh synth for each comparison.
private func floatExport(
    _ options: ExportOptions, sampleRate: Double = 48_000, endTick: UInt32? = nil
) throws -> [Float] {
    let dir = try freshTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("out.wav")
    var payload = try exportPayload(sampleRate: sampleRate)
    if let endTick { payload.song.prepared = makeSong(endTick: endTick) }
    var options = options
    options.format = .float32
    try OfflineAudioExporter.export(
        payload: payload, to: url, options: options, sampleRate: sampleRate)
    let (_, data) = try parseWAV(url)
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        Array(UnsafeRawBufferPointer(rebasing: raw[44...]).bindMemory(to: Float.self))
    }
}

private func freshTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "e18-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func tempFiles(in dir: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
}

@Suite struct OfflineExporterTests {
    @Test func threeFormatsValidWAV() throws {
        for format in [WAVFormat.pcm16, WAVFormat.pcm24, WAVFormat.float32] {
            let dir = try freshTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("out.wav")
            try OfflineAudioExporter.export(
                payload: exportPayload(), to: url,
                options: ExportOptions(format: format, maxOutputSeconds: 0.5)
            )
            let (info, data) = try parseWAV(url)
            #expect(info.channels == 2)
            #expect(info.rate == 48000)
            #expect(info.frames == 24000)  // exact truncation (0.5 s)
            switch format {
            case .pcm16:
                #expect(info.tag == 1)
                #expect(info.bits == 16)
            case .pcm24:
                #expect(info.tag == 1)
                #expect(info.bits == 24)
            case .float32:
                #expect(info.tag == 3)
                #expect(info.bits == 32)
            }
            #expect(decodedRMS(data, info: info) > 0.01)  // tone content, not silence
            #expect(tempFiles(in: dir) == ["out.wav"])  // temp renamed away, none left
        }
    }

    @Test(arguments: [44_100.0, 48_000, 96_000])
    func processedMatchesRawAfterDelayCompensation(sampleRate: Double) throws {
        // This tone stays below the limiter threshold. A shifted prefix, a repeated
        // skip at a block boundary, or counting delay toward the cap changes the PCM.
        var dry = MixerSettings()
        dry.reverbMix = 0
        let options = ExportOptions(maxOutputSeconds: 0.125, mixerSettings: dry)
        var rawOptions = options
        rawOptions.applySoundStage = false
        let raw = try floatExport(rawOptions, sampleRate: sampleRate)
        let processed = try floatExport(options, sampleRate: sampleRate)
        #expect(raw.count == 2 * Int(sampleRate * 0.125))
        #expect(raw.contains { abs($0) > 0.1 })
        #expect(processed.elementsEqual(raw))
    }

    @Test func headphonesAreAnExplicitExportChoice() throws {
        var options = ExportOptions(maxOutputSeconds: 0.025)
        let plain = try floatExport(options)
        var settings = MixerSettings()
        settings.crossfeed = true
        options.mixerSettings = settings
        let speakers = try floatExport(options)
        #expect(speakers.elementsEqual(plain))

        settings.crossfeed = false
        options.mixerSettings = settings
        options.exportHeadphones = true
        let headphones = try floatExport(options)
        #expect(headphones.count == plain.count)
        #expect(!headphones.elementsEqual(plain))
    }

    @Test func reverbDrainsBeyondRawEndAndRespectsCap() throws {
        // End just after note-off, while the listening room is still ringing.
        // No explicit settings: the default 30% must produce an audible tail.
        var options = ExportOptions(applySoundStage: false)
        let raw = try floatExport(options, endTick: 24_001)
        #expect(raw.count == 2 * 32_768)  // EOT + source release, no mixer tail
        options.applySoundStage = true
        let wet = try floatExport(options, endTick: 24_001)
        #expect(wet.dropFirst(raw.count).contains { abs($0) > 0.00001 })
        options.maxOutputSeconds = 0.75
        let capped = try floatExport(options, endTick: 24_001)
        #expect(capped.count == 2 * 36_000)
        #expect(capped.elementsEqual(wet.prefix(capped.count)))
    }

    @Test func mixerSetupFailurePreservesTarget() throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        let original = Data("ORIGINAL".utf8)
        try original.write(to: url)
        do {
            // 32 kHz fits WAV but is unsupported by the processed mixer.
            try OfflineAudioExporter.export(
                payload: exportPayload(sampleRate: 32_000), to: url,
                options: ExportOptions(overwrite: true), sampleRate: 32_000)
            Issue.record("mixer failure must not publish silence or fall back to raw")
        } catch EngineError.exportFailed(let message) {
            #expect(message.contains("mixer"))
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(tempFiles(in: dir) == ["out.wav"])
    }

    @Test func infiniteLoopWithoutBoundsRefuses() throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        do {
            try OfflineAudioExporter.export(
                payload: exportPayload(), to: url,
                options: ExportOptions(format: .pcm16, loopMode: .infinite)
            )
            Issue.record("unbounded infinite export must refuse")
        } catch {
            #expect(error is EngineError)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(tempFiles(in: dir).isEmpty)  // refused before creating anything
    }

    @Test func maxSecondsTruncatesExactly() throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        try OfflineAudioExporter.export(
            payload: exportPayload(), to: url,
            options: ExportOptions(format: .float32, maxOutputSeconds: 1.0)
        )
        let (info, _) = try parseWAV(url)
        #expect(info.frames == 48000)  // hard cap, exact frames
    }
    @Test func cancelDeletesTempAndPreservesTarget() async throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        let dummy = Data("ORIGINAL-DUMMY-CONTENT".utf8)
        try dummy.write(to: url)
        final class TaskBox: @unchecked Sendable {
            var task: Task<Void, Error>?
        }
        let box = TaskBox()
        let task = Task {
            var options = ExportOptions(
                format: .pcm16, maxOutputSeconds: 30, overwrite: true
            )
            options.progress = { [box] progress in
                if progress > 0.05 {
                    box.task?.cancel()  // deterministic mid-export cancel
                }
            }
            try OfflineAudioExporter.export(
                payload: exportPayload(), to: url, options: options
            )
        }
        box.task = task
        do {
            try await task.value
            Issue.record("cancelled export must throw")
        } catch is CancellationError {
            // Expected.
        }
        #expect(try Data(contentsOf: url) == dummy)  // target byte-identical
        #expect(tempFiles(in: dir) == ["out.wav"])  // temp deleted, nothing extra
    }

    @Test func noOverwritePreservesTarget() throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        let dummy = Data("ORIGINAL-DUMMY-CONTENT".utf8)
        try dummy.write(to: url)
        do {
            try OfflineAudioExporter.export(
                payload: exportPayload(), to: url,
                options: ExportOptions(format: .pcm16, maxOutputSeconds: 0.1)
            )
            Issue.record("existing target without overwrite must refuse")
        } catch {
            #expect(error is EngineError)
        }
        #expect(try Data(contentsOf: url) == dummy)
        #expect(tempFiles(in: dir) == ["out.wav"])
    }

    @Test func naturalEndCompletes() throws {
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        // Isolate the source release and limiter delay from the mixer tail.
        var dry = MixerSettings()
        dry.reverbMix = 0
        try OfflineAudioExporter.export(
            payload: exportPayload(), to: url, options: ExportOptions(format: .pcm16, mixerSettings: dry)
        )
        let (info, data) = try parseWAV(url)
        // The source releases after 27 full blocks. The short final drain
        // replaces exactly the initial delay, without padding to a 28th block.
        #expect(info.frames == 110_592)
        #expect(decodedRMS(data, info: info) > 0.001)
    }

    @Test func capInsideNaturalEndBlockTruncatesExactly() throws {
        // This binary-exact time floors to frame 110437, inside the final
        // delay drain. Even the reachedEnd block must obey the output cap.
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        try OfflineAudioExporter.export(
            payload: exportPayload(), to: url,
            options: ExportOptions(format: .pcm16, maxOutputSeconds: 2.30078125)
        )
        let (info, data) = try parseWAV(url)
        #expect(info.frames == 110_437)
        #expect(decodedRMS(data, info: info) > 0.001)
    }

    @Test func nonFiniteOrOutOfRangeCapRefuses() throws {
        // inf/nan/negative/zero/overflowing caps must throw (never trap on
        // Double→Int), create nothing, and leave no temp files.
        for maxSeconds in [
            Double.infinity, -.infinity, Double.nan, -1.0, 0.0, 1e300, 1e308,
        ] {
            let dir = try freshTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("out.wav")
            do {
                try OfflineAudioExporter.export(
                    payload: exportPayload(), to: url,
                    options: ExportOptions(format: .pcm16, maxOutputSeconds: maxSeconds)
                )
                Issue.record("cap \(maxSeconds) must refuse")
            } catch {
                #expect(error is EngineError)
            }
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(tempFiles(in: dir).isEmpty)
        }
    }

    @Test func overwriteAtomicallyReplaces() throws {
        // Overwrite path (replaceItemAt): valid export replaces the target
        // with a parseable WAV and leaves no temp files behind.
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        try Data("ORIGINAL-DUMMY-CONTENT".utf8).write(to: url)
        try OfflineAudioExporter.export(
            payload: exportPayload(), to: url,
            options: ExportOptions(
                format: .pcm16, maxOutputSeconds: 0.5, overwrite: true
            )
        )
        let (info, data) = try parseWAV(url)
        #expect(info.frames == 24000)
        #expect(decodedRMS(data, info: info) > 0.01)
        #expect(tempFiles(in: dir) == ["out.wav"])
    }

    @Test func failedReplacePreservesOriginal() throws {
        // Forced publish-phase failure (target locked immutable, so the
        // atomic replace cannot swap it): throws, the original bytes are
        // untouched, temp is cleaned.
        let dir = try freshTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.wav")
        let dummy = Data("ORIGINAL-DUMMY-CONTENT".utf8)
        try dummy.write(to: url)
        guard chflags(url.path, UInt32(UF_IMMUTABLE)) == 0 else {
            Issue.record("chflags lock failed, cannot force publish failure")
            return
        }
        defer { _ = chflags(url.path, 0) }  // unlock so cleanup can remove it
        do {
            try OfflineAudioExporter.export(
                payload: exportPayload(), to: url,
                options: ExportOptions(
                    format: .pcm16, maxOutputSeconds: 0.1, overwrite: true
                )
            )
            Issue.record("replacing a locked target must fail")
        } catch {
            #expect(error is EngineError)
        }
        #expect(try Data(contentsOf: url) == dummy)  // byte-identical
        #expect(!tempFiles(in: dir).contains(where: { $0.hasPrefix(".out.wav.tmp.") }))
    }
}
