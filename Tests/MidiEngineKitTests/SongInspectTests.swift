// SPDX-License-Identifier: GPL-3.0-or-later
// Wave A: E29 song inspection — load-identical metadata with no synth,
// no audio, and no engine state change.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

private let x29GUPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

private enum X29SMF {
    static func vlq(_ value: UInt32) -> [UInt8] {
        var v = value
        var out = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        return out.reversed()
    }

    static func track(_ events: [(tick: UInt32, bytes: [UInt8])]) -> [UInt8] {
        var body: [UInt8] = []
        var last: UInt32 = 0
        for event in events.sorted(by: { $0.tick < $1.tick }) {
            body += vlq(event.tick - last)
            last = event.tick
            body += event.bytes
        }
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    static func file(format: UInt8, tracks: [[UInt8]]) -> Data {
        var out: [UInt8] = [0x4D, 0x54, 0x68, 0x64]
        out += [0, 0, 0, 6, 0, format]
        out += [0, UInt8(tracks.count), 0x01, 0xE0]  // PPQ 480
        for body in tracks {
            out += [0x4D, 0x54, 0x72, 0x6B]
            let n = UInt32(body.count)
            out += [
                UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF),
                UInt8(n & 0xFF),
            ]
            out += body
        }
        return Data(out)
    }

    static func dt1(device: UInt8, address: UInt32, data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [
            0xF0, 0x41, device, 0x16, 0x12, UInt8((address >> 16) & 0xFF),
            UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF),
        ]
        out.append(contentsOf: data)
        out.append(SysExDecoder.rolandChecksum(of: out[5...]))
        out.append(0xF7)
        return out
    }

    static func sysEx(_ bytes: [UInt8]) -> [UInt8] {
        [0xF0] + vlq(UInt32(bytes.count - 1)) + Array(bytes.dropFirst())
    }
}

private func x29WriteTemp(_ data: Data, name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("x29-\(name)-\(UInt64.random(in: 0...UInt64.max)).mid")
    try data.write(to: url)
    return url
}

private func x29GMSongURL() throws -> URL {
    let events: [(tick: UInt32, bytes: [UInt8])] = [
        (0, [0x90, 60, 90]),
        (960, [0x80, 60, 0]),
    ]
    return try x29WriteTemp(
        X29SMF.file(format: 0, tracks: [X29SMF.track(events)]), name: "gm")
}

private func x29MT32SongURL() throws -> URL {
    let setup: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            X29SMF.sysEx(
                X29SMF.dt1(
                    device: 0x10, address: 0x030000, data: [UInt8](repeating: 7, count: 8)))
        ),
        (0, [0xC0, 5]),
        (0, [0x90, 60, 90]),
        (960, [0x80, 60, 0]),
    ]
    return try x29WriteTemp(
        X29SMF.file(format: 0, tracks: [X29SMF.track(setup)]), name: "mt32")
}

private func x29Type2SongURL() throws -> URL {
    // Track 0: 1 s of notes. Track 1: 2 s of notes.
    let short: [(tick: UInt32, bytes: [UInt8])] = [
        (0, [0x90, 60, 90]), (960, [0x80, 60, 0]),
    ]
    let long: [(tick: UInt32, bytes: [UInt8])] = [
        (0, [0x90, 64, 90]), (1920, [0x80, 64, 0]),
    ]
    return try x29WriteTemp(
        X29SMF.file(format: 2, tracks: [X29SMF.track(short), X29SMF.track(long)]),
        name: "type2")
}

private func x29LongGMLoopURL() throws -> URL {
    var events: [(tick: UInt32, bytes: [UInt8])] = []
    for i in 0..<40 {
        let tick = UInt32(i) * 480
        events.append((tick, [0x90, 60, 90]))
        events.append((tick + 240, [0x80, 60, 0]))
    }
    return try x29WriteTemp(
        X29SMF.file(format: 0, tracks: [X29SMF.track(events)]), name: "longgm")
}

@Suite(.serialized) struct SongInspectTests {
    @Test func gmFileSummary() async throws {
        let url = try x29GMSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let summary = try await MIDIPlayerEngine.inspectSong(url: url)
        #expect(summary.title == url.deletingPathExtension().lastPathComponent)
        #expect(summary.url == url)
        #expect(summary.formatDescription == "Type 0")
        #expect(abs(summary.durationSeconds - 1.0) < 0.02)
        #expect(summary.segmentCount == 1)
        #expect(summary.trackCount == 1)
        #expect(summary.standards == [.gm1])
        print("E29 gm duration=\(summary.durationSeconds)s")
    }

    @Test func mt32FileStandardDetected() async throws {
        let url = try x29MT32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let summary = try await MIDIPlayerEngine.inspectSong(url: url)
        #expect(summary.standards == [.mt32])
        #expect(summary.trackCount == 1)
    }

    @Test func type2ReportsFirstSegment() async throws {
        let url = try x29Type2SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let summary = try await MIDIPlayerEngine.inspectSong(url: url)
        // Default load is sequenceMode .single(0): the index shows what
        // playback would show for the same file.
        #expect(summary.segmentCount == 1)
        #expect(summary.trackCount == 2)
        #expect(abs(summary.durationSeconds - 1.0) < 0.02)
        #expect(summary.formatDescription == "Type 2")
    }

    @Test func invalidFileThrows() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("x29-bad-\(UInt64.random(in: 0...UInt64.max)).mid")
        try Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await MIDIPlayerEngine.inspectSong(url: url)
            Issue.record("expected an error for garbage input")
        } catch let error as EngineError {
            #expect(error != .cancelled)
        }
    }

    @Test func missingFileThrowsFileReadFailed() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("x29-nope-\(UInt64.random(in: 0...UInt64.max)).mid")
        do {
            _ = try await MIDIPlayerEngine.inspectSong(url: url)
            Issue.record("expected fileReadFailed")
        } catch let error as EngineError {
            #expect(error == .fileReadFailed(url.lastPathComponent))
        }
    }

    @Test func matchesLoadedMetadata() async throws {
        // The index must agree field-for-field with what a load reports.
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x29GUPath]), startAudio: false
        )
        // Fluid loads need render ticks for command completions (the MT-32
        // pacing gate self-pumps; fluid has no gate).
        let pump = X28PumpBridge(engine)
        defer { await pump.stop() }
        let url = try x29GMSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic
        try await engine.load(url: url, options: options)
        let loaded = await engine.currentSongMetadata()
        let summary = try await MIDIPlayerEngine.inspectSong(url: url)
        #expect(loaded != nil)
        #expect(loaded.map { $0 == summary } == true)
    }

    @Test func doesNotDisturbPlayingEngine() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x29GUPath]), startAudio: false
        )
        let pump = X28PumpBridge(engine)
        defer { await pump.stop() }
        let url = try x29LongGMLoopURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic
        try await engine.load(url: url, options: options)
        try await engine.play()
        try? await Task.sleep(nanoseconds: 500_000_000)
        #expect(await engine.currentState() == .playing)
        let other = try x29GMSongURL()
        defer { try? FileManager.default.removeItem(at: other) }
        let summary = try await MIDIPlayerEngine.inspectSong(url: other)
        #expect(summary.trackCount == 1)
        // Still playing the original song, cursor still advancing.
        #expect(await engine.currentState() == .playing)
        try? await Task.sleep(nanoseconds: 500_000_000)
        #expect(await engine.currentState() == .playing)
        print("E29 non-disturbing ok")
    }
}

// MARK: - Pump (local copy; MidiEngineKitTests cannot see the E28 file's one)

private final class X28PumpBridgeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class X28PumpBridge: Sendable {
    private let running = X28PumpBridgeFlag()
    private let task: Task<Void, Never>

    init(_ engine: MIDIPlayerEngine) {
        let running = running
        task = Task {
            while running.get() {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    func stop() async {
        running.set(false)
        await task.value
    }
}
