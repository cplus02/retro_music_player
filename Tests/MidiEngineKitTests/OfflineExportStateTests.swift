// SPDX-License-Identifier: GPL-3.0-or-later
// Wave A: E28 offline-export performance state + E29 song inspection.
// E28: export runs off-actor (controls stay live) and applies tempo /
// transpose / mute / solo to the independent export core.
// E29: static preflight returning load-identical metadata, no synth, no
// state change.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiEngineKit

private let x28GUPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

// MARK: - Minimal SMF builder (X28 subset)

private enum X28SMF {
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

    static func file(tracks: [[UInt8]]) -> Data {
        var out: [UInt8] = [0x4D, 0x54, 0x68, 0x64]
        out += [0, 0, 0, 6, 0, tracks.count > 1 ? 1 : 0]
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
}

private func x28WriteTemp(_ data: Data, name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("x28-\(name)-\(UInt64.random(in: 0...UInt64.max)).mid")
    try data.write(to: url)
    return url
}

private func x28OutURL(name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("x28-\(name)-\(UInt64.random(in: 0...UInt64.max)).wav")
}

/// 12-note scale, quarters at 480 ticks (≈6 s at 120 bpm).
private func x28ScaleSongURL(notes: [UInt8] = [60, 62, 64, 65, 67, 69, 71, 72, 71, 69, 67, 64])
    throws -> URL
{
    var events: [(tick: UInt32, bytes: [UInt8])] = []
    for (i, note) in notes.enumerated() {
        let tick = UInt32(i) * 480
        events.append((tick, [0x90, note, 90]))
        events.append((tick + 240, [0x80, note, 0]))
    }
    return try x28WriteTemp(X28SMF.file(tracks: [X28SMF.track(events)]), name: "scale")
}

/// Two channels: melody on ch 0, bass on ch 1 (2 s).
private func x28DuetSongURL() throws -> URL {
    var events: [(tick: UInt32, bytes: [UInt8])] = []
    for i in 0..<4 {
        let tick = UInt32(i) * 480
        events.append((tick, [0x90, 72, 90]))
        events.append((tick + 240, [0x80, 72, 0]))
        events.append((tick, [0x91, 48, 90]))
        events.append((tick + 240, [0x81, 48, 0]))
    }
    return try x28WriteTemp(X28SMF.file(tracks: [X28SMF.track(events)]), name: "duet")
}

/// Long dense song for the non-blocking test (≈120 s of audio).
private func x28LongSongURL() throws -> URL {
    var events: [(tick: UInt32, bytes: [UInt8])] = []
    for i in 0..<240 {
        let tick = UInt32(i) * 480
        for note in [60, 64, 67, 72] as [UInt8] {
            events.append((tick, [0x90, note, 80]))
            events.append((tick + 400, [0x80, note, 0]))
        }
    }
    return try x28WriteTemp(X28SMF.file(tracks: [X28SMF.track(events)]), name: "long")
}

// MARK: - WAV readers (16-bit stereo 48 kHz export)

private func x28WAVDataBytes(_ url: URL) throws -> (dataBytes: Int, bytesPerFrame: Int) {
    let data = try Data(contentsOf: url)
    let bytes = [UInt8](data)
    #expect(bytes.count > 44)
    #expect(String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF")
    var at = 12
    var dataBytes = 0
    var bytesPerFrame = 4  // pcm16 stereo
    while at + 8 <= bytes.count {
        let id = String(bytes: bytes[at..<(at + 4)], encoding: .ascii) ?? ""
        let size =
            Int(bytes[at + 4]) | Int(bytes[at + 5]) << 8 | Int(bytes[at + 6]) << 16
            | Int(bytes[at + 7]) << 24
        if id == "fmt " {
            let channels = Int(bytes[at + 10]) | Int(bytes[at + 11]) << 8
            let bits = Int(bytes[at + 22]) | Int(bytes[at + 23]) << 8
            bytesPerFrame = channels * bits / 8
        } else if id == "data" {
            dataBytes = size
            break
        }
        at += 8 + size
    }
    #expect(dataBytes > 0)
    return (dataBytes, bytesPerFrame)
}

private func x28WAVDuration(_ url: URL) throws -> Double {
    let (dataBytes, bytesPerFrame) = try x28WAVDataBytes(url)
    return Double(dataBytes / bytesPerFrame) / 48_000
}

private func x28WAVRMS(_ url: URL) throws -> Float {
    let data = try Data(contentsOf: url)
    let bytes = [UInt8](data)
    var at = 12
    var samples: [Int16] = []
    while at + 8 <= bytes.count {
        let id = String(bytes: bytes[at..<(at + 4)], encoding: .ascii) ?? ""
        let size =
            Int(bytes[at + 4]) | Int(bytes[at + 5]) << 8 | Int(bytes[at + 6]) << 16
            | Int(bytes[at + 7]) << 24
        if id == "data" {
            var i = at + 8
            while i + 1 < min(at + 8 + size, bytes.count) {
                samples.append(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8))
                i += 2
            }
            break
        }
        at += 8 + size
    }
    #expect(!samples.isEmpty)
    var sum = 0.0
    for sample in samples {
        let v = Double(sample) / 32768
        sum += v * v
    }
    return Float((sum / Double(samples.count)).squareRoot())
}

// MARK: - Pump (control-side completions need render ticks)

private final class X28Flag: @unchecked Sendable {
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

private final class X28Pump: Sendable {
    private let running = X28Flag()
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

private enum X28Timeout: Error { case tooSlow }

@Suite(.serialized) struct OfflineExportStateTests {
    @Test func exportAppliesTempoScale() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x28GUPath]), startAudio: false
        )
        let url = try x28ScaleSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var loadOptions = LoadOptions()
        loadOptions.backend = .automatic
        let out1 = x28OutURL(name: "tempo1")
        defer { try? FileManager.default.removeItem(at: out1) }
        try await engine.renderOffline(
            url: url, loadOptions: loadOptions, to: out1,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true))
        let out2 = x28OutURL(name: "tempo2")
        defer { try? FileManager.default.removeItem(at: out2) }
        try await engine.renderOffline(
            url: url, loadOptions: loadOptions, to: out2,
            exportOptions: ExportOptions(
                format: .pcm16, overwrite: true, tempoScale: 2.0))
        let d1 = try x28WAVDuration(out1)
        let d2 = try x28WAVDuration(out2)
        print("E28 tempo d1=\(d1)s d2=\(d2)s diff=\(d1 - d2)s")
        // The reverb tail is output-time (tempo-independent), so the
        // DIFFERENCE isolates the tempo effect: exactly half the 5.75 s
        // song shortens.
        #expect(d1 > 5.0)
        #expect(abs((d1 - d2) - 2.875) < 0.4)
    }

    @Test func exportAppliesMuteAndSolo() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x28GUPath]), startAudio: false
        )
        let url = try x28DuetSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var loadOptions = LoadOptions()
        loadOptions.backend = .automatic
        func render(_ options: ExportOptions, name: String) async throws -> Float {
            let out = x28OutURL(name: name)
            defer { try? FileManager.default.removeItem(at: out) }
            try await engine.renderOffline(
                url: url, loadOptions: loadOptions, to: out, exportOptions: options)
            return try x28WAVRMS(out)
        }
        let full = try await render(
            ExportOptions(format: .pcm16, overwrite: true), name: "full")
        // Mute the bass channel (source port 0, channel 1).
        let muted = try await render(
            ExportOptions(format: .pcm16, overwrite: true, mutedSources: [0x0001]),
            name: "muted")
        // Solo the melody channel: identical effective mix to muting the bass.
        let soloed = try await render(
            ExportOptions(format: .pcm16, overwrite: true, soloedSources: [0x0000]),
            name: "soloed")
        print("E28 mix full=\(full) muted=\(muted) soloed=\(soloed)")
        // Sparse piano over a reverb tail is quiet in absolute RMS; what
        // matters is the mix relationship (mute drops the bass, soloing the
        // melody isolates the identical content).
        #expect(full > 0.01)
        #expect(muted > 0.003)
        #expect(muted < full)
        #expect(abs(muted - soloed) < 1e-9)
    }

    @Test func exportMutesToSilence() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x28GUPath]), startAudio: false
        )
        let url = try x28ScaleSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var loadOptions = LoadOptions()
        loadOptions.backend = .automatic
        let out = x28OutURL(name: "silent")
        defer { try? FileManager.default.removeItem(at: out) }
        try await engine.renderOffline(
            url: url, loadOptions: loadOptions, to: out,
            exportOptions: ExportOptions(
                format: .pcm16, overwrite: true, mutedSources: [0x0000]))
        #expect(try x28WAVRMS(out) < 0.001)
    }

    @Test func exportTransposeShiftsPitch() async throws {
        // MT-32 fake backend: the transposed note bytes are directly visible.
        // (Fresh engine + fake per export — the fake records cumulatively.)
        func exportNotes(transpose: Int8) async throws -> [UInt8] {
            let fake = MT32FakeEmulator()
            let engine = MIDIPlayerEngine(
                soundFontProfile: SoundFontProfile(defaultStack: []),
                backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
            )
            let url = try x28ScaleSongURL(notes: [60])
            defer { try? FileManager.default.removeItem(at: url) }
            var loadOptions = LoadOptions()
            loadOptions.backend = .fixed(.mt32)
            let out = x28OutURL(name: "transpose")
            defer { try? FileManager.default.removeItem(at: out) }
            try await engine.renderOffline(
                url: url, loadOptions: loadOptions, to: out,
                exportOptions: ExportOptions(
                    format: .pcm16, overwrite: true, transpose: transpose))
            return fake.messages.filter { ($0.packed & 0xF0) == 0x90 }
                .map { UInt8(($0.packed >> 8) & 0xFF) }
        }
        let plain = try await exportNotes(transpose: 0)
        #expect(plain == [60])
        let shifted = try await exportNotes(transpose: 2)
        #expect(shifted == [62])
        print("E28 transpose plain=\(plain) shifted=\(shifted)")
    }

    @Test func exportDoesNotBlockControls() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [x28GUPath]), startAudio: false
        )
        let pump = X28Pump(engine)
        defer { await pump.stop() }
        let url = try x28LongSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var loadOptions = LoadOptions()
        loadOptions.backend = .automatic
        try await engine.load(url: url, options: loadOptions)
        try await engine.play()
        try? await Task.sleep(nanoseconds: 500_000_000)
        #expect(await engine.currentState() == .playing)
        let out = x28OutURL(name: "nonblocking")
        defer { try? FileManager.default.removeItem(at: out) }
        // Flags instead of withTaskGroup: awaiting a detached Task's value
        // is cancellation-insensitive, so a group waiting on
        // exportTask.value can never observe the sleep racing it — it wedges
        // until the whole 120 s render finishes and cancel never runs.
        let exportStarted = X28Flag()
        exportStarted.set(false)
        let exportFinished = X28Flag()
        exportFinished.set(false)
        let exportTask = Task {
            defer { exportFinished.set(true) }
            try await engine.renderOffline(
                url: url, loadOptions: loadOptions, to: out,
                exportOptions: ExportOptions(
                    format: .pcm16, overwrite: true,
                    progress: { _ in exportStarted.set(true) }))
        }
        // Wait (bounded) until the background render is provably underway.
        let startDeadline = Date().addingTimeInterval(20)
        while !exportStarted.get() && Date() < startDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard exportStarted.get() else { throw X28Timeout.tooSlow }
        // A control call must return promptly even mid-export (pre-fix it
        // queued behind the whole render loop on the actor).
        let t0 = Date()
        try await engine.pause()
        let controlSeconds = Date().timeIntervalSince(t0)
        // ...while the export is provably still running.
        let stillRunning = !exportFinished.get()
        print("E28 nonblocking control=\(controlSeconds)s stillRunning=\(stillRunning)")
        #expect(controlSeconds < 2.0)
        #expect(stillRunning)
        exportTask.cancel()
        // Cancellation must land promptly (bounded wait — never hang the
        // suite if propagation regresses).
        let c0 = Date()
        let result = await exportTask.result
        let cancelSeconds = Date().timeIntervalSince(c0)
        print("E28 cancel cancelSeconds=\(cancelSeconds)s")
        #expect(cancelSeconds < 5.0)
        guard case .failure(let error) = result else {
            Issue.record("expected CancellationError, got success")
            return
        }
        #expect(error is CancellationError)
    }
}
