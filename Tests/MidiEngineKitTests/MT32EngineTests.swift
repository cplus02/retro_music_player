// SPDX-License-Identifier: GPL-3.0-or-later
// E23: MT-32 engine integration — selection, ROM-less behavior, ready seeks,
// loop folds, and offline export, all through public E19 API with the ROM-free
// fake emulator (zero copyrighted bytes). Headless pumps stand in for the
// render callback (same E17 contract as FacadeStateMachineTests).

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiEngineKit

private let e23GUPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

// MARK: - Minimal SMF builder (E23 subset: notes + SysEx + markers)

// NOTE: private to this file (MidiEngineCoreTests owns the full builder,
// which test targets cannot import).
private enum E23SMF {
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

    static func note(_ key: UInt8, _ vel: UInt8, channel: UInt8 = 0) -> [UInt8] {
        [0x90 | channel, key, vel]
    }

    static func off(_ key: UInt8, channel: UInt8 = 0) -> [UInt8] {
        [0x80 | channel, key, 0]
    }

    static func sysEx(_ bytes: [UInt8]) -> [UInt8] {
        [0xF0] + vlq(UInt32(bytes.count - 1)) + Array(bytes.dropFirst())
    }

    static func marker(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return [0xFF, 0x06] + vlq(UInt32(bytes.count)) + bytes
    }

    /// One track from (tick, bytes) events; deltas + EOT handled here.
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

private func writeTemp(_ data: Data, name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("e23-\(name)-\(UInt64.random(in: 0...UInt64.max)).mid")
    try data.write(to: url)
    return url
}

private func makeEmptyDir(name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("e23-\(name)-\(UInt64.random(in: 0...UInt64.max))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// MT-32 fixture: tick-0 setup (timbre + patch + channel map) + two notes.
private func mt32SongURL() throws -> URL {
    let setup: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 7, count: 16)))
        ),
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x050000, data: [1, 2, 3, 4, 5, 6, 7, 8]))
        ),
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(
                    device: 0x10, address: 0x10000D,
                    data: [0, 1, 2, 3, 4, 5, 6, 7, 9]
                ))
        ),
        (0, E23SMF.note(60, 90)),
        (0, [0xC0, 0x05]),
        (480, E23SMF.off(60)),
        (480, E23SMF.note(64, 90)),
        (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x040000, data: [5, 6]))),
        (960, E23SMF.off(64)),
    ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(setup)]), name: "mt32")
}

/// Looping MT-32 fixture: setup + loop markers (0..960) + a body DT1 at 480
/// (forces a non-empty fold diff: the loop-start prefix excludes it).
private func mt32LoopSongURL() throws -> URL {
    let events: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 3, count: 16)))
        ),
        (0, E23SMF.marker("LoopStart")),
        (0, E23SMF.note(60, 90)),
        (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x040000, data: [9, 9]))),
        (480, E23SMF.off(60)),
        (480, E23SMF.note(64, 90)),
        (960, E23SMF.marker("LoopEnd")),
        (960, E23SMF.off(64)),
        (960, E23SMF.note(67, 90)),
        (1920, E23SMF.off(67)),
    ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "mt32loop")
}

/// Long-leg variant for the live fold test: same non-empty body diff as
/// `mt32LoopSongURL`, but the loop leg spans 19200 ticks (20 s of song).
/// At the headless pump rate (4096 frames ≈ 93 ms of audio per ~1 ms sleep)
/// the short 1 s leg is traversed in ~11 pumps while the paced fold freeze
/// dominates wall time, so 33 ms telemetry samples alias onto the frozen
/// tick=960 every cycle and never observe a post-wrap position. The long
/// leg keeps the playing window >> the freeze, so samples land mid-leg.
private func mt32LongLoopSongURL() throws -> URL {
    let events: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 3, count: 16)))
        ),
        (0, E23SMF.marker("LoopStart")),
        (0, E23SMF.note(60, 90)),
        (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x040000, data: [9, 9]))),
        (480, E23SMF.off(60)),
        (480, E23SMF.note(64, 90)),
        (19200, E23SMF.marker("LoopEnd")),
        (19200, E23SMF.off(64)),
        (19200, E23SMF.note(67, 90)),
        (38400, E23SMF.off(67)),
    ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "mt32longloop")
}

/// Clean looping MT-32 fixture: setup only, no body DT1 (every fold diffs
/// empty — must fold with no freeze and no reset traffic).
private func mt32CleanLoopSongURL() throws -> URL {
    let events: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 3, count: 16)))
        ),
        (0, E23SMF.marker("LoopStart")),
        (0, E23SMF.note(60, 90)),
        (480, E23SMF.off(60)),
        (480, E23SMF.note(64, 90)),
        (960, E23SMF.marker("LoopEnd")),
        (960, E23SMF.off(64)),
        (960, E23SMF.note(67, 90)),
        (1920, E23SMF.off(67)),
    ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "mt32cleanloop")
}

// MARK: - Loop fold classification fixtures (offline export, deterministic)

private func cc(_ controller: UInt8, _ value: UInt8, channel: UInt8 = 0) -> [UInt8] {
    [0xB0 | channel, controller, value]
}

/// Loop 480..1440 with tick-0 setup + CC11=100 before the loop. `body` adds
/// events inside the loop body (ticks 480..1440).
private func mt32DriftLoopSongURL(
    body: [(tick: UInt32, bytes: [UInt8])], name: String
) throws -> URL {
    var events: [(tick: UInt32, bytes: [UInt8])] = [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 3, count: 16)))
        ),
        (0, [0xC0, 0x05]),
        (0, cc(11, 100)),
        (0, E23SMF.note(60, 90)),
        (480, E23SMF.marker("LoopStart")),
        (480, E23SMF.off(60)),
        (480, E23SMF.note(64, 90)),
        (1440, E23SMF.marker("LoopEnd")),
        (1440, E23SMF.off(64)),
        (1440, E23SMF.note(67, 90)),
        (2400, E23SMF.off(67)),
    ]
    events += body
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: name)
}

private struct FoldTrace {
    var resets: Int
    var shorts: [(status: UInt8, data1: UInt8, data2: UInt8)]
}

/// Offline export (3 rounds → 2 folds) through the fake emulator.
private func exportFoldTrace(_ url: URL) async throws -> FoldTrace {
    let fake = MT32FakeEmulator()
    let engine = MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: []),
        backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
    )
    var options = LoadOptions()
    options.backend = .fixed(.mt32)
    let out = FileManager.default.temporaryDirectory
        .appendingPathComponent("e23-foldtrace-\(UInt64.random(in: 0...UInt64.max)).wav")
    defer { try? FileManager.default.removeItem(at: out) }
    try await engine.renderOffline(
        url: url, loadOptions: options, to: out,
        exportOptions: ExportOptions(
            format: .pcm16, loopMode: .count(3, fadeOutSeconds: 0), overwrite: true
        )
    )
    let resets = fake.sysex.filter {
        $0.bytes.count >= 8 && $0.bytes[5] == 0x7F && $0.bytes[6] == 0x00
            && $0.bytes[7] == 0x00
    }.count
    let shorts = fake.messages.map {
        (
            status: UInt8($0.packed & 0xFF), data1: UInt8(($0.packed >> 8) & 0xFF),
            data2: UInt8(($0.packed >> 16) & 0xFF)
        )
    }
    return FoldTrace(resets: resets, shorts: shorts)
}

/// Plain GM fixture (notes only, 250 s): must never select MT-32. Long on
/// purpose — the release pump runs at ~90× realtime, and post-P0 ended
/// detection is reliable, so liveness asserts need a genuinely live song.
private func gmSongURL() throws -> URL {
    let events: [(tick: UInt32, bytes: [UInt8])] = [
        (0, E23SMF.note(60, 90)),
        (120_000, E23SMF.off(60)),
        (120_000, E23SMF.note(64, 90)),
        (240_000, E23SMF.off(64)),
    ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "gm")
}

// MARK: - Pump driver + position reads (explicit, timeout-guarded)

private final class E23Lock<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class E23Pump: Sendable {
    private let running = E23Lock(true)
    private let task: Task<Void, Never>

    init(_ engine: MIDIPlayerEngine, stopWhen: (@Sendable () -> Bool)? = nil) {
        let running = running
        task = Task {
            while running.get() {
                if let stopWhen, stopWhen() {
                    running.set(false)
                    break
                }
                engine.testHooks.pump(frames: 4096)
                if let stopWhen, stopWhen() {
                    running.set(false)
                    break
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    func stop() async {
        running.set(false)
        await task.value
    }
}

private func waitUntilState(
    _ engine: MIDIPlayerEngine, _ target: MIDIPlayerState, timeoutNS: UInt64 = 5_000_000_000
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNS
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await engine.currentState() == target { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await engine.currentState() == target
}

private func waitUntilPosition(
    _ engine: MIDIPlayerEngine, timeoutNS: UInt64 = 5_000_000_000,
    matching predicate: (SongPosition) -> Bool
) async throws -> SongPosition {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNS
    var latest = try await readPosition(engine)
    while !predicate(latest), DispatchTime.now().uptimeNanoseconds < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
        latest = try await readPosition(engine)
    }
    return latest
}

private enum E23PositionError: Error {
    case timeout
}

private func readPosition(
    _ engine: MIDIPlayerEngine, timeoutNS: UInt64 = 3_000_000_000
) async throws -> SongPosition {
    let stream = await engine.playbackPositionStream()
    return try await withThrowingTaskGroup(of: Optional<MidiEngineCore.SongPosition>.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()?.payload
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: timeoutNS)
            return nil
        }
        let first = try await group.next()!
        group.cancelAll()
        guard let position = first else { throw E23PositionError.timeout }
        return position
    }
}
// MARK: - WAV PCM16 RMS (minimal data-chunk scan)

private func wavRMS16(_ url: URL) throws -> Float {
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
    var sum: Double = 0
    for sample in samples {
        let v = Double(sample) / 32768
        sum += v * v
    }
    return Float((sum / Double(samples.count)).squareRoot())
}

@Test func fixtureParsesAsAuthored() throws {
    // Pins the E23 fixture shapes (a delta-encoding bug once shifted every
    // event; this fails loudly rather than testing the wrong song).
    let url = try mt32SongURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let data = try Data(contentsOf: url)
    var budget = MemoryBudget()
    let (file, diags) = try SMFParser().parse(data, budget: &budget)
    #expect(diags.isEmpty)
    #expect(file.tracks.count == 1)
    let track = file.tracks[0]
    #expect(track.endTick == 960)
    #expect(track.events.count == 9)  // 4 sysex + 2 on + 2 off + 1 PC
    let sysexTicks = track.events.filter { $0.kind == .sysEx }.map(\.tick)
    #expect(sysexTicks == [0, 0, 0, 480])
    let noteTicks = track.events.filter { $0.kind == .noteOn }.map(\.tick)
    #expect(noteTicks == [0, 480])
    let loopURL = try mt32LoopSongURL()
    defer { try? FileManager.default.removeItem(at: loopURL) }
    let loopData = try Data(contentsOf: loopURL)
    let (loopFile, loopDiags) = try SMFParser().parse(loopData, budget: &budget)
    #expect(loopDiags.isEmpty)
    #expect(loopFile.tracks[0].endTick == 1920)
    #expect(loopFile.tracks[0].events.count == 10)
}

@Suite(.serialized) struct MT32EngineTests {
    @Test func fixedMT32WithoutROMThrows() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let romDir = try makeEmptyDir(name: "norom")
        defer { try? FileManager.default.removeItem(at: romDir) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        options.mt32ROMDirectory = romDir  // explicit: env-proof
        do {
            try await engine.load(url: url, options: options)
            Issue.record("expected romUnavailable")
        } catch let error as EngineError {
            #expect(error == .romUnavailable)
        }
        print("E23 fixed-mt32-no-rom throws romUnavailable")
    }

    @Test func automaticFallsBackToFluid() async throws {
        // R2: empty stacks no longer load — the fallback target needs GU.
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [e23GUPath]), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let romDir = try makeEmptyDir(name: "norom")
        defer { try? FileManager.default.removeItem(at: romDir) }
        var options = LoadOptions()
        options.backend = .automatic
        options.mt32ROMDirectory = romDir
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        // The file really is MT-32 (else the fallback proves nothing)…
        #expect(await engine.currentSongMetadata()?.standards == [.mt32])
        // …and load succeeding means FluidSynth took it (MT-32 would throw).
        print("E23 automatic-no-rom falls back to fluid")
    }

    @Test func liveSysExFlowsEndToEnd() async throws {
        // Tick-0 setup is preloaded once at load and NEVER re-sent live
        // (K2TEST10_10: re-sending 030000 clobbered just-applied programs);
        // the mid-song DT1 still lands — nothing silently vanishes.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        let atLoad = fake.sysex.count
        try await engine.play()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let addrs = fake.sysex.map {
            $0.bytes.count >= 8 ? ($0.bytes[5], $0.bytes[6], $0.bytes[7]) : (0, 0, 0)
        }
        print("E23 live-flow atLoad=\(atLoad) total=\(fake.sysex.count) addrs=\(addrs)")
        print("E23 live-flow messages=\(fake.messages.count) state=\(await engine.currentState())")
        print(
            "E23 live-flow msgs=\(fake.messages.prefix(12).map { String(format: "%06X@%d", $0.packed, $0.frame) })"
        )
        let pos = try await readPosition(engine)
        print("E23 live-flow pos tick=\(pos.tick) sec=\(pos.songSeconds)")
        // No synthetic reset for MT32 dests (fresh + load-setup); the
        // preloaded tick-0 setup is never repeated live, and the mid-song
        // DT1 lands promptly.
        #expect(!addrs.contains { $0 == (0x7F, 0x00, 0x00) })
        #expect(addrs.filter { $0 == (0x03, 0x00, 0x00) }.count == 1)  // preload only
        #expect(addrs.filter { $0 == (0x05, 0x00, 0x00) }.count == 1)  // preload only
        #expect(addrs.contains { $0 == (0x04, 0x00, 0x00) })  // mid-song DT1 landed
        #expect(addrs.contains { $0 == (0x10, 0x00, 0x0D) })  // channel map landed
        // Notes + program only — no multi-dozen restore blast. The song
        // legitimately ends inside the sleep window on a fast pump,
        // adding the releaseAllSounding CC123 burst (16); exclude those.
        let musical = fake.messages.filter {
            !(($0.packed & 0xF0) == 0xB0 && (($0.packed >> 8) & 0xFF) == 123)
        }
        #expect(musical.count <= 10)
    }

    @Test func automaticSelectsMT32WithFake() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        #expect(!fake.sysex.isEmpty)  // setup drove at load
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("e23-mt32-\(UInt64.random(in: 0...UInt64.max)).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        try await engine.renderOffline(
            url: url, loadOptions: options, to: out,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true)
        )
        let rms = try wavRMS16(out)
        #expect(rms > 0.05)  // fake sine through the full offline path
        // 3 (load silent setup) + 3 (export prepare silent setup) + 1
        // (export live: the mid-song DT1 only — preloaded tick-0 setups are
        // never re-sent, K2TEST10_10).
        #expect(fake.sysex.count == 7)
        #expect(fake.sysex.contains { $0.bytes.count >= 8 && $0.bytes[5] == 0x04 })
        print("E23 automatic-fake export rms=\(rms) sysex=\(fake.sysex.count)")
    }

    @Test func readySeekStaysReady() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        await pump.stop()  // true no-callback from here (device never boots)
        let before = fake.sysex.count
        #expect(before == 3)  // load setup: the three tick-0 DT1s
        // Seek past the mid-song DT1 WITHOUT any test pump: the gate drives
        // renders itself (bounded), the cursor jumps, state stays ready.
        try await engine.seek(segment: 0, tick: 500)
        #expect(await engine.currentState() == .ready)  // never playing
        #expect(fake.sysex.count > before)  // seek diff delivered the DT1
        // Chase shorts landed paced (after the diff — never under a reset).
        let lastSysex = fake.sysex.map(\.frame).max()!
        let chased = fake.messages.filter { $0.frame > lastSysex }
        #expect(chased.contains { $0.packed == 0x00_05_C0 })  // PC 5 chased
        #expect(chased.count > 50)  // full native chase, pruned not gutted
        // Cursor proof: play to the end from the seek target (restarts the
        // driver for completions; the seek itself used none).
        let pump2 = E23Pump(engine)
        defer { await pump2.stop() }
        try await engine.play()
        #expect(await waitUntilState(engine, .ended))
        let position = try await readPosition(engine)
        #expect(position.songSeconds >= 0.9)  // ran 500 -> end, no drift home
        print("E23 ready-seek end=\(position.songSeconds)s sysex=\(fake.sysex.count)")
    }

    @Test func trimLeadingSilenceSkipsSeekWhenFirstNoteAtTickZero() async throws {
        // Regression: trim always seeked, even with the first note at tick 0,
        // which sent an All-Parameters-Reset + full setup replay before the
        // first note. Fixture's first note is at tick 0 → load must not touch
        // the device beyond the three setup DT1s.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        options.trimLeadingSilence = true
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        #expect(fake.sysex.count == 3)
        #expect(
            !fake.sysex.contains {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x7F && $0.bytes[6] == 0x00
            })
    }

    @Test func seekChaseKeepsSetupLevelsButKeepsExplicitSongLevels() async throws {
        // Regression: the seek chaser describes untouched channels with GM
        // defaults (CC7 = 100, CC10 = 64). On MT-32 those overwrite the
        // patch-temp output level / panpot written by the song's setup SysEx
        // (a cold start never sends them). Only controllers the song itself
        // sent may be chased.
        let events: [(tick: UInt32, bytes: [UInt8])] = [
            (
                0,
                E23SMF.sysEx(
                    E23SMF.dt1(
                        device: 0x10, address: 0x030000, data: [UInt8](repeating: 7, count: 16)))
            ),
            (0, [0xB1, 7, 90]),  // song sets channel 2 volume explicitly
            (0, E23SMF.note(60, 90)),
            (480, E23SMF.off(60)),
            (960, E23SMF.note(64, 90)),
            (1440, E23SMF.off(64)),
        ]
        let url = try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "mt32lvl")
        defer { try? FileManager.default.removeItem(at: url) }
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        await pump.stop()  // true no-callback from here, like readySeekStaysReady
        try await engine.seek(segment: 0, tick: 960)
        let shorts = fake.messages
        func isCC(_ packed: UInt32, _ cc: UInt32) -> Bool {
            packed & 0xF0 == 0xB0 && (packed >> 8) & 0xFF == cc
        }
        // Explicit CC7=90 on channel 2 is chased…
        #expect(shorts.contains { $0.packed == 0x5A_07_B1 })
        // …but no invented GM-default volume (100) or pan (64) anywhere.
        #expect(!shorts.contains { isCC($0.packed, 7) && ($0.packed >> 16) & 0xFF == 100 })
        #expect(!shorts.contains { isCC($0.packed, 10) && ($0.packed >> 16) & 0xFF == 64 })
    }

    @Test func mt32SetupAndSeekPrefixesNeverDoubleRawWrites() {
        let setup = MT32TargetWrite(device: 2, address: 0x000010, data: [1])
        let later = MT32TargetWrite(device: 2, address: 0x000010, data: [2])
        for prefix in [[], [setup], [setup, later], [setup, setup, later]] {
            let target = ChaseTargetState(ports: [], pacingWrites: prefix.map { ($0.device, $0.address, $0.data) })
            let plan = MT32ROMCoordinator.restoreWrites(setup: [setup], target: target)
            #expect(plan == (prefix.isEmpty ? [setup] : prefix))
        }
    }

    @Test func seekToZeroUnionsSetupSilently() async throws {
        // Review fix (c-i): MT32 seeks always gate, and the target unions
        // setup — seek-to-restart neither hangs nor pointlessly resets a
        // device that already holds setup.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        let before = fake.sysex.count
        #expect(before == 3)
        try await engine.seek(segment: 0, tick: 0)
        #expect(await engine.currentState() == .ready)
        #expect(fake.sysex.count == before)  // setup-union diff: silent
        print("E23 seek-to-zero silent sysex=\(fake.sysex.count)")
    }

    @Test func playingSeekEmptyPrefixDirtyShadowResets() async throws {
        // Review gap ③(a): empty DT1 prefix (seek-to-0) with a shadow
        // dirtied past setup must trigger a paced reset and drain it fully.
        // NOTE: ready+dirty-beyond-setup is unreachable via public API —
        // only live play dirties past setup (leaving playing/paused/ended),
        // and stop() always re-chases (self-cleaning to setup). The playing
        // variant below exercises identical gate/pump-mode machinery; the
        // ready-state pump path itself is covered by readySeekStaysReady.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        // Event-driven (P0): stop the pump on the exact block the body DT1
        // lands so the release pump cannot overrun the 1 s fixture to `.ended`
        // before `pump.stop()` finishes (which would park post-seek `.paused`).
        let bodyDirty: @Sendable () -> Bool = {
            fake.sysex.contains {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x04
            }
        }
        let pump = E23Pump(engine, stopWhen: bodyDirty)
        let url = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        try await engine.play()
        var spins = 0
        while !bodyDirty(), spins < 15_000 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            spins += 1
        }
        #expect(bodyDirty())
        await pump.stop()  // freeze mid-play: true no-callback from here
        func resets() -> Int {
            fake.sysex.filter {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x7F && $0.bytes[6] == 0x00
                    && $0.bytes[7] == 0x00
            }.count
        }
        func setupCount() -> Int {
            fake.sysex.filter {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x03 && $0.bytes[6] == 0x00
                    && $0.bytes[7] == 0x00
            }.count
        }
        #expect(resets() == 0)  // no synthetic reset for MT32 dests
        #expect(
            fake.sysex.contains {  // body dirtied live (precondition!)
                $0.bytes.count >= 8 && $0.bytes[5] == 0x04
            })
        let setupBefore = setupCount()
        // Seek home WITHOUT any test pump: the gate drives the reset +
        // setup re-send to completion, bounded; playback state unchanged.
        try await engine.seek(segment: 0, tick: 0)
        #expect(await engine.currentState() == .playing)
        #expect(resets() == 1)  // empty prefix + dirty shadow → reset, drained
        #expect(setupCount() > setupBefore)  // setup restored after reset
        // Cursor proof: the full song plays home→end with no drift.
        let pump2 = E23Pump(engine)
        defer { await pump2.stop() }
        #expect(await waitUntilState(engine, .ended))
        let position = try await readPosition(engine)
        #expect(position.songSeconds >= 0.9)
        print("E23 playing-seek-reset resets=\(resets()) end=\(position.songSeconds)s")
    }

    @Test func liveFoldAcceleratesAllBatchesButExportKeepsWireTiming() async throws {
        let url = try mt32LongLoopSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        // Exceed the first inline batch, then require a program change after the last DT1.
        let writes = (0..<64).map {
            MT32TargetWrite(device: 0x10, address: 0x080000 + UInt32($0 * 256), data: [1, 2, 3])
        }
        let chase = [MT32ChaseShort(status: 0xC1, data1: 5, data2: 0)]
        for generation: UInt64 in [0, 1] {
            let fake = MT32FakeEmulator()
            let song = try await MIDIPlayerEngine.prepare(
                url: url, options: LoadOptions(), selection: .fixed(.mt32), lockedStandard: nil,
                generation: generation, profile: SoundFontProfile(defaultStack: []),
                liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil,
                backendFactory: LiveBackendFactory(mt32Emulator: fake))
            let backend = try #require(song.backends.first as? MT32Backend)
            let start = fake.sampleClock
            let before = fake.sysex.count
            #expect(backend.beginFold(writes: writes, chaseShorts: chase))
            var left = [Float](repeating: 0, count: 512)
            var right = left
            for _ in 0..<500 where !backend.isDrained {
                backend.render(left: &left, right: &right, frameCount: 512)
            }
            #expect(backend.isDrained)
            let packets = fake.sysex.dropFirst(before)
            #expect(packets.count >= writes.count)
            let last = try #require(packets.last)
            let pc = try #require(fake.messages.last)
            #expect(pc.packed == 0x05C1 && pc.frame > last.frame)
            if generation == 0 {
                #expect(last.frame - start >= Int64(writes.count - 1) * MT32SysExPacer.gapFrames)
            } else {
                #expect(pc.frame - start < 4_800)
            }
        }
    }

    @Test func loopFoldResumesAndWraps() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        // Long-leg fixture (loop end = tick 19200): the accelerated pump
        // traverses the leg in hundreds of pumps, so telemetry samples land
        // mid-leg instead of aliasing onto the paced fold freeze.
        let url = try mt32LongLoopSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        options.loopMode = .infinite
        try await engine.load(url: url, options: options)
        try await engine.play()
        func resets() -> Int {
            fake.sysex.filter {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x7F && $0.bytes[6] == 0x00
                    && $0.bytes[7] == 0x00
            }.count
        }
        let resetsBefore = resets()
        // Bounded condition waits only (no fixed sleeps): require two fold
        // resets past the baseline (also guards any load-time reset), so the
        // position sampled below is necessarily after a real fold.
        let foldDeadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while resets() <= resetsBefore + 1,
            DispatchTime.now().uptimeNanoseconds < foldDeadline
        {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        #expect(resets() > resetsBefore + 1)  // fold diffs ran (empty target)
        // Post-fold samples are post-wrap: tick < loop end while playing.
        let position = try await waitUntilPosition(engine, timeoutNS: 5_000_000_000) {
            $0.tick < 19_200
        }
        #expect(await engine.currentState() == .playing)
        #expect(position.tick < 19_200)  // wrapped (infinite-loop invariant)
        let resetsAfter = resets()
        #expect(resetsAfter > resetsBefore)  // fold diffs ran (empty target)
        print(
            "E23 fold tick=\(position.tick) resets=\(resetsBefore)->\(resetsAfter)"
        )
    }

    @Test func cleanFoldSkipsFreezeSilently() async throws {
        // Review fix (d-i): setup-only loops diff empty at every fold —
        // no freeze (no pause), no reset traffic, cursor still wraps.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try mt32CleanLoopSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        options.loopMode = .infinite
        try await engine.load(url: url, options: options)
        try await engine.play()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let position = try await readPosition(engine)
        #expect(await engine.currentState() == .playing)
        #expect(position.tick < 960)  // wrapped at least once
        let resets = fake.sysex.filter {
            $0.bytes.count >= 8 && $0.bytes[5] == 0x7F && $0.bytes[6] == 0x00
                && $0.bytes[7] == 0x00
        }.count
        #expect(resets == 0)  // no synthetic, no fold resets
        print("E23 clean-fold tick=\(position.tick) resets=\(resets)")
    }

    @Test func cleanFoldWithControllerDriftSendsShortsOnly() async throws {
        // Loop body only drifts CC11 (100 -> 50): proven clean at load time.
        // The fold restores CC11=100 as an ordinary short — no reset DT1
        // (which would silence the device and force the pacing freeze).
        let url = try mt32DriftLoopSongURL(
            body: [(720, cc(11, 50))], name: "mt32drift")
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = try await exportFoldTrace(url)
        #expect(trace.resets == 0)
        // Once from the song start + once per fold (2 folds).
        let restores = trace.shorts.filter {
            $0.status == 0xB0 && $0.data1 == 11 && $0.data2 == 100
        }.count
        #expect(restores == 3)
    }

    @Test func foldWithProgramChangeInBodyKeepsFullRestore() async throws {
        // A body program change ends on a different timbre than the loop
        // entry: that reloads timbre-temp, so the original diff + full chase
        // path must still run (this is what keeps timbres correct).
        let url = try mt32DriftLoopSongURL(
            body: [(720, [0xC0, 0x09])], name: "mt32pcbody")
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = try await exportFoldTrace(url)
        // Each fold must put the loop-entry program (5) back before the
        // body changes it to 9 again: 5, 9 | 5, 9 | 5, 9.
        let programs = trace.shorts.filter { $0.status == 0xC0 }.map { $0.data1 }
        #expect(programs == [5, 9, 5, 9, 5, 9])
    }

    @Test func foldWithDT1InBodyKeepsFullRestore() async throws {
        let url = try mt32DriftLoopSongURL(
            body: [
                (
                    720,
                    E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x040000, data: [9, 9]))
                )
            ], name: "mt32dt1body")
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = try await exportFoldTrace(url)
        #expect(trace.resets >= 2)
    }

    @Test func foldWithIdenticalEndStateSendsNothingExtra() async throws {
        // Notes only in the body: end state == entry state, so the fold
        // sends no reset and no restore shorts at all.
        let url = try mt32DriftLoopSongURL(body: [], name: "mt32identical")
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = try await exportFoldTrace(url)
        #expect(trace.resets == 0)
        let cc11 = trace.shorts.filter { $0.status == 0xB0 && $0.data1 == 11 }.count
        #expect(cc11 == 1)  // only the song's own CC11
    }

    @Test func exportWithLoopCompletes() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let url = try mt32LoopSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("e23-mt32loop-\(UInt64.random(in: 0...UInt64.max)).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        try await engine.renderOffline(
            url: url, loadOptions: options, to: out,
            exportOptions: ExportOptions(
                format: .pcm16, loopMode: .count(2, fadeOutSeconds: 0),
                overwrite: true
            )
        )
        let rms = try wavRMS16(out)
        #expect(rms > 0.05)
        print("E23 loop-export rms=\(rms) sysex=\(fake.sysex.count)")
    }

    @Test func romSettingsNeverAutoSwitch() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [e23GUPath]),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try gmSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic  // GM file → fluid, even with a fake ready
        try await engine.load(url: url, options: options)
        try await engine.play()
        let first = try await waitUntilPosition(engine) { $0.songSeconds > 0.05 }
        #expect(first.songSeconds > 0.05)
        // Import ROM settings mid-play: the song must not flinch.
        let romDir = try makeEmptyDir(name: "imported")
        defer { try? FileManager.default.removeItem(at: romDir) }
        await engine.setMT32ROMDirectory(romDir)
        await engine.setMT32MachineID("mt32_2_07")
        let second = try await waitUntilPosition(engine) { $0.songSeconds > first.songSeconds }
        #expect(await engine.currentState() == .playing)
        #expect(second.songSeconds > first.songSeconds)  // no reload reset
        print("E23 no-autoswitch \(first.songSeconds)s -> \(second.songSeconds)s")
    }

    @Test func setBackendNoROMKeepsPlaying() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [e23GUPath]), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try gmSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic
        try await engine.load(url: url, options: options)
        try await engine.play()
        let first = try await waitUntilPosition(engine) { $0.songSeconds > 0.05 }
        #expect(first.songSeconds > 0.05)
        let romDir = try makeEmptyDir(name: "norom")
        defer { try? FileManager.default.removeItem(at: romDir) }
        await engine.setMT32ROMDirectory(romDir)
        do {
            try await engine.setBackend(.fixed(.mt32))
            Issue.record("expected romUnavailable")
        } catch let error as EngineError {
            #expect(error == .romUnavailable)
        }
        let second = try await waitUntilPosition(engine) { $0.songSeconds > first.songSeconds }
        #expect(await engine.currentState() == .playing)
        #expect(second.songSeconds > first.songSeconds)
        print("E23 setbackend-norom still playing \(second.songSeconds)s")
    }
}

// MARK: - Wave A: K2TEST10_10 tick-0 setup resend regression

/// K2TEST10_10-shaped fixture: a bulk of tick-0 MT-32 setup DT1s
/// (64 custom timbres, the real file's shape) with a tick-0 PC + NoteOn,
/// then a mid-song DT1 sharing its tick with a PC, plus an LCD write.
/// The tick-0 setups must reach the device exactly once (load preload) and
/// never ride the live stream again.
private func k2LikeSongURL(includeReset: Bool = false) throws -> URL {
    var setup: [(tick: UInt32, bytes: [UInt8])] = []
    if includeReset {
        setup.append(
            (0, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x7F0000, data: [1]))))
    }
    setup += [
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(
                    device: 0x10, address: 0x030000, data: [UInt8](repeating: 7, count: 16)))
        ),
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x030110, data: [1, 2, 3, 4]))
        ),
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(device: 0x10, address: 0x050000, data: [1, 2, 3, 4, 5, 6, 7, 8]))
        ),
        (
            0,
            E23SMF.sysEx(
                E23SMF.dt1(
                    device: 0x10, address: 0x100000,
                    data: [0, 1, 2, 3, 4, 5, 6, 7, 9]
                ))
        ),
    ]
    for i in 0..<64 {
        let addr = UInt32(0x08000A + i * 0x100)
        setup.append(
            (
                0,
                E23SMF.sysEx(
                    E23SMF.dt1(
                        device: 0x10, address: addr,
                        data: [UInt8](repeating: UInt8(i & 0xFF), count: 16)))
            ))
    }
    let events: [(tick: UInt32, bytes: [UInt8])] =
        setup + [
            (0, [0xC0, 51]),
            (0, E23SMF.note(60, 90)),
            (
                240,
                E23SMF.sysEx(
                    E23SMF.dt1(device: 0x10, address: 0x200000, data: Array("HELLO".utf8)))
            ),
            (
                480,
                E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x040000, data: [5, 6]))
            ),
            (480, [0xC1, 20]),
            (480, E23SMF.note(64, 90, channel: 1)),
            (960, E23SMF.off(60)),
            (960, E23SMF.off(64, channel: 1)),
        ]
    return try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "k2like")
}

private func sysexCount(
    _ fake: MT32FakeEmulator, _ b0: UInt8, _ b1: UInt8, _ b2: UInt8
) -> Int {
    fake.sysex.filter {
        $0.bytes.count >= 8 && $0.bytes[5] == b0 && $0.bytes[6] == b1
            && $0.bytes[7] == b2
    }.count
}

private func pcFrames(_ fake: MT32FakeEmulator, channel: UInt8) -> [Int64] {
    fake.messages.filter { ($0.packed & 0xFF) == (0xC0 | channel) }.map(\.frame)
}

private func pollEnded(_ engine: MIDIPlayerEngine, timeoutNS: UInt64 = 15_000_000_000) async
    -> Bool
{
    let deadline = Date().addingTimeInterval(Double(timeoutNS) / 1_000_000_000)
    while await engine.currentState() != .ended {
        if Date() > deadline { return false }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return true
}

@Suite(.serialized) struct MT32TickZeroResendTests {
    @Test func setupPreloadedOnceNeverRepeated() async throws {
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try k2LikeSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == 1)  // load preload only
        #expect(sysexCount(fake, 0x05, 0x00, 0x00) == 1)
        #expect(sysexCount(fake, 0x08, 0x00, 0x0A) == 1)  // first custom timbre
        try await engine.play()
        #expect(await pollEnded(engine))
        // No live re-send of anything the preload already put on the device.
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == 1)
        #expect(sysexCount(fake, 0x05, 0x00, 0x00) == 1)
        #expect(sysexCount(fake, 0x08, 0x00, 0x0A) == 1)
        #expect(
            !fake.sysex.contains {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x7F
            })
        // Preload strictly precedes every live program change (the K2 bug
        // put a second 030000 after the PCs and wiped them).
        let setupFrames = fake.sysex.filter {
            $0.bytes.count >= 8 && $0.bytes[5] == 0x03
        }.map(\.frame)
        let firstPC = pcFrames(fake, channel: 0).min()
        #expect(firstPC != nil)
        #expect(setupFrames.allSatisfy { $0 < firstPC! })
        // Mid-song traffic still flows: the 040000 DT1 and the LCD write.
        #expect(sysexCount(fake, 0x04, 0x00, 0x00) == 1)
        #expect(
            fake.sysex.contains {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x20
            })
        // Same-tick order: the mid-song DT1 lands no later than its PC.
        let dt1Frame = fake.sysex.first {
            $0.bytes.count >= 8 && $0.bytes[5] == 0x04
        }!.frame
        let ch1PC = pcFrames(fake, channel: 1).min()
        #expect(ch1PC != nil)
        #expect(dt1Frame <= ch1PC!)
        print("E23 tick0-once sysex=\(fake.sysex.count) msgs=\(fake.messages.count)")
    }

    @Test func resetVariantNeverClearedLive() async throws {
        // The file itself carries a tick-0 7F0000 reset: the live stream
        // must still never repeat setup traffic (a repeat would wipe the
        // preloaded timbres mid-song).
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        let url = try k2LikeSongURL(includeReset: true)
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: url, options: options)
        let resetsAtLoad = sysexCount(fake, 0x7F, 0x00, 0x00)
        let setupsAtLoad = sysexCount(fake, 0x03, 0x00, 0x00)
        try await engine.play()
        #expect(await pollEnded(engine))
        #expect(sysexCount(fake, 0x7F, 0x00, 0x00) == resetsAtLoad)
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == setupsAtLoad)
        print(
            "E23 reset-variant resets=\(resetsAtLoad) setups=\(setupsAtLoad)"
        )
    }

    @Test func exportMatchesLiveNoResend() async throws {
        // Offline export of the same shape: one preload, no live repeats —
        // realtime and offline agree frame for frame on program order.
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let url = try k2LikeSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("e23-k2like-\(UInt64.random(in: 0...UInt64.max)).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        try await engine.renderOffline(
            url: url, loadOptions: options, to: out,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true)
        )
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == 1)  // export preload only
        #expect(sysexCount(fake, 0x04, 0x00, 0x00) == 1)  // mid-song DT1
        let firstPC = pcFrames(fake, channel: 0).min()
        #expect(firstPC != nil)
        #expect(
            fake.sysex.filter {
                $0.bytes.count >= 8 && $0.bytes[5] == 0x03
            }.allSatisfy { $0.frame < firstPC! })
        print("E23 k2like-export sysex=\(fake.sysex.count)")
    }

    // Local-only fixture documented in docs/CM32L_DAC_DIAGNOSIS.md. Measure the
    // source before the listening trim/limiter; never store a copy of the score or PCM.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RMP_DANCING_MEGALOPOLIS"] != nil))
    func cm32lCleanDAC() throws {
        let env = ProcessInfo.processInfo.environment
        let file = try #require(env["RMP_DANCING_MEGALOPOLIS"])
        let roms = try #require(env["MIDI_PLAYER_MT32_ROM"])
        let song = try SongPreparer.prepareSong(
            url: URL(fileURLWithPath: file), options: LoadOptions(), selection: .fixed(.mt32),
            lockedStandard: .mt32, generation: 0, profile: SoundFontProfile(defaultStack: []),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil,
            mt32ROMDirectory: URL(fileURLWithPath: roms), mt32MachineID: "cm32l_1_02")
        try #require(song.backendIDs == [.mt32] && song.mt32ROMSet?.machineID == "cm32l_1_02")
        for backend in song.backends {
            (backend as? ArenaConsumingBackend)?.setActiveArena(song.arena)
        }
        let p = song.makeCommitPayload()
        let core = EngineRenderCore(output: .raw)
        core.loadSongStopped(
            p.song, backends: song.backends, engines: p.engines, tracker: p.tracker, router: p.router)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var left = [Float](repeating: 0, count: 512)
        var right = left
        var previous: Float = 0, jump: Float = 0, energy: Double = 0
        for start in stride(from: 0, to: 40 * 48_000, by: 512) {
            core.render(intoLeft: &left, intoRight: &right, frameCount: 512)
            for (i, sample) in left.enumerated() {
                if start + i >= 38 * 48_000 {
                    jump = max(jump, abs(sample - previous))
                    energy += Double(sample * sample)
                }
                previous = sample
            }
        }
        let rms = (energy / 96_000).squareRoot()
        print("CM-32L DAC probe: left RMS=\(rms), max step=\(jump)")
        #expect((0.30...0.36).contains(rms))  // preserve the original level (0.327)
        #expect(jump < 0.6)  // pre-fix 1.261; see the independent DAC experiment
    }

    // Same local fixture as cm32lCleanDAC. The file opens with the Roland
    // All-Parameters-Reset DT1 (F0 41 10 16 12 7F 00 00 01 00 F7), so a live
    // device reset must leave the host-side clean DAC flag untouched.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RMP_DANCING_MEGALOPOLIS"] != nil))
    func cm32lCleanDACSurvivesDeviceReset() throws {
        let env = ProcessInfo.processInfo.environment
        let file = try #require(env["RMP_DANCING_MEGALOPOLIS"])
        let roms = try #require(env["MIDI_PLAYER_MT32_ROM"])
        let song = try SongPreparer.prepareSong(
            url: URL(fileURLWithPath: file), options: LoadOptions(), selection: .fixed(.mt32),
            lockedStandard: .mt32, generation: 0, profile: SoundFontProfile(defaultStack: []),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil,
            mt32ROMDirectory: URL(fileURLWithPath: roms), mt32MachineID: "cm32l_1_02")
        try #require(song.backendIDs == [.mt32] && song.mt32ROMSet?.machineID == "cm32l_1_02")
        for backend in song.backends {
            (backend as? ArenaConsumingBackend)?.setActiveArena(song.arena)
        }
        let backend = try #require(song.backends.first as? MT32Backend)
        let p = song.makeCommitPayload()
        let core = EngineRenderCore(output: .raw)
        core.loadSongStopped(
            p.song, backends: song.backends, engines: p.engines, tracker: p.tracker, router: p.router)
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        var left = [Float](repeating: 0, count: 512)
        var right = left
        var frame = 0
        var previous: Float = 0
        var window = 38 * 48_000..<40 * 48_000
        var maxStep: Float = 0
        func renderTo(_ endFrame: Int) {
            while frame < endFrame {
                core.render(intoLeft: &left, intoRight: &right, frameCount: 512)
                for (i, sample) in left.enumerated() {
                    let position = frame + i
                    if window.contains(position) {
                        maxStep = max(maxStep, abs(sample - previous))
                    }
                    previous = sample
                }
                frame += 512
            }
        }
        // Let the song run so its own reset DT1 lands, then issue a live device reset
        // through the backend's MIDI path and keep playing into the loud passage.
        renderTo(2 * 48_000)
        backend.reset(port: 0, standard: .mt32)
        renderTo(4 * 48_000)  // let the reset and its volume edits land
        maxStep = 0
        renderTo(40 * 48_000)
        let after = maxStep
        print("CM-32L DAC reset probe: loud passage after a live device reset max step=\(after)")
        // Without the clean DAC this passage wraps (independent experiment: 1.261).
        #expect(after < 0.6)
    }

    @Test func realFileDoesNotResendSetup() async throws {
        // Optional real-file check: point MT32_REAL_MIDI at a local MT-32
        // MIDI file (read-only; never copied into the repo).
        guard
            let path = ProcessInfo.processInfo.environment["MT32_REAL_MIDI"],
            FileManager.default.fileExists(atPath: path)
        else { return }
        let fake = MT32FakeEmulator()
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false
        )
        let pump = E23Pump(engine)
        defer { await pump.stop() }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await engine.load(url: URL(fileURLWithPath: path), options: options)
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == 1)
        try await engine.play()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        // All 135 setup DT1s went out in the preload; the live stream adds
        // none (pre-fix this count kept climbing past 2x).
        #expect(sysexCount(fake, 0x03, 0x00, 0x00) == 1)
        #expect(fake.messages.contains { ($0.packed & 0xF0) == 0xC0 })
        print("E23 k2-real sysex=\(fake.sysex.count) msgs=\(fake.messages.count)")
    }

    @Test func midSongTimbreUploadMatchesBetweenLiveAndExport() async throws {
        // P1 end-to-end fixture: tick-0 setup uploads OLD timbre (0x11) to slot 25
        // (0x083200), plays note 60, then mid-song sends 4 DT1 packets uploading
        // NEW timbre (0x55) to slot 25 followed immediately by PC 62 + NoteOn 64.
        // Verifies: tick-0 preload fires once, mid-song NEW timbre lands strictly
        // before PC 62 + NoteOn 64, and realtime + offline export agree.
        let oldTimbre = [UInt8](repeating: 0x11, count: 64)
        let newTimbre = [UInt8](repeating: 0x55, count: 128)
        let filler = [UInt8](repeating: 0x22, count: 128)
        let events: [(tick: UInt32, bytes: [UInt8])] = [
            (0, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x083200, data: oldTimbre))),
            (0, [0xC1, 62]),
            (0, E23SMF.note(60, 90, channel: 1)),
            (240, E23SMF.off(60, channel: 1)),
            // Mid-song burst (King's Quest V shape: multiple DT1s ending on slot 25).
            (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x082C00, data: filler))),
            (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x082E00, data: filler))),
            (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x083000, data: filler))),
            (480, E23SMF.sysEx(E23SMF.dt1(device: 0x10, address: 0x083200, data: newTimbre))),
            (480, [0xC1, 62]),
            (480, E23SMF.note(64, 100, channel: 1)),
            (720, E23SMF.off(64, channel: 1)),
        ]
        let url = try writeTemp(E23SMF.file(tracks: [E23SMF.track(events)]), name: "kqv-shape")
        defer { try? FileManager.default.removeItem(at: url) }

        func verify(_ fake: MT32FakeEmulator) -> (
            newTimbreFrame: Int64, secondPCFrame: Int64, secondNoteFrame: Int64
        ) {
            let slot25Writes = fake.sysex.filter {
                $0.bytes.count >= 10 && $0.bytes[5] == 0x08 && $0.bytes[6] == 0x32
                    && $0.bytes[7] == 0x00
            }
            // Exactly 2 writes to slot 25: tick-0 preload (0x11) + mid-song upload (0x55).
            #expect(slot25Writes.count == 2)
            #expect(slot25Writes[0].bytes[8] == 0x11)
            #expect(slot25Writes[1].bytes[8] == 0x55)

            let ch1PCs = pcFrames(fake, channel: 1)
            #expect(ch1PCs.count == 2)
            let note64Frames = fake.messages.filter { $0.packed == 0x64_40_91 }.map(\.frame)
            #expect(note64Frames.count == 1)

            // Tick-0 preload precedes first PC; mid-song NEW timbre precedes second PC & note 64.
            #expect(slot25Writes[0].frame < ch1PCs[0])
            #expect(slot25Writes[1].frame < ch1PCs[1])
            #expect(ch1PCs[1] < note64Frames[0])
            return (slot25Writes[1].frame, ch1PCs[1], note64Frames[0])
        }

        // Realtime path.
        let liveFake = MT32FakeEmulator()
        let liveEngine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: liveFake), startAudio: false
        )
        let pump = E23Pump(liveEngine)
        defer { await pump.stop() }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        try await liveEngine.load(url: url, options: options)
        try await liveEngine.play()
        #expect(await pollEnded(liveEngine))
        let liveTiming = verify(liveFake)

        // Offline export path.
        let exportFake = MT32FakeEmulator()
        let exportEngine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: []),
            backendFactory: LiveBackendFactory(mt32Emulator: exportFake), startAudio: false
        )
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("e23-kqv-\(UInt64.random(in: 0...UInt64.max)).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        try await exportEngine.renderOffline(
            url: url, loadOptions: options, to: out,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true)
        )
        let exportTiming = verify(exportFake)

        // Realtime and offline share the exact same sample-counted pacing gap from
        // the new-timbre DT1 to PC 62 and NoteOn 64.
        #expect(
            liveTiming.secondPCFrame - liveTiming.newTimbreFrame
                == exportTiming.secondPCFrame - exportTiming.newTimbreFrame
        )
        #expect(
            liveTiming.secondNoteFrame - liveTiming.secondPCFrame
                == exportTiming.secondNoteFrame - exportTiming.secondPCFrame
        )
    }
}

// MARK: - Per-song standard override (P1)

@Suite struct SongStandardEngineTests {
    private func isMT32Active(_ engine: MIDIPlayerEngine) async -> Bool {
        if case .active = await engine.activeMT32ROMReport() { return true }
        return false
    }

    private func makeEngine(_ fake: MT32FakeEmulator) -> MIDIPlayerEngine {
        MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [e23GUPath]),
            backendFactory: LiveBackendFactory(mt32Emulator: fake), startAudio: false)
    }

    @Test func automaticUsesSongStandardOverDetection() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeEngine(fake)
        let pump = E23Pump(engine)
        defer { Task { await pump.stop() } }
        let url = try gmSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var options = LoadOptions()
        options.backend = .automatic
        options.songStandard = .mt32  // file itself detects GM
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        #expect(await engine.currentSongMetadata()?.standards == [.gm1])
        #expect(await isMT32Active(engine))  // MT-32 emulator was chosen
    }

    @Test func songStandardDoesNotStickToTheNextLoad() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeEngine(fake)
        let pump = E23Pump(engine)
        defer { Task { await pump.stop() } }
        let first = try gmSongURL()
        let second = try gmSongURL()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        var options = LoadOptions()
        options.backend = .automatic
        options.songStandard = .mt32
        try await engine.load(url: first, options: options)
        #expect(await isMT32Active(engine))

        try await engine.load(url: second, options: LoadOptions(backend: .automatic))
        // No song standard: back to detection → FluidSynth, not inherited.
        #expect(!(await isMT32Active(engine)))
        #expect(await engine.currentState() == .ready)
    }

    @Test func songStandardBeatsGlobalLockAndNilFallsBack() async throws {
        // Song .mt32 with a GM global lock → MT-32 wins.
        let fakeA = MT32FakeEmulator()
        let engineA = makeEngine(fakeA)
        let pumpA = E23Pump(engineA)
        defer { Task { await pumpA.stop() } }
        let urlA = try gmSongURL()
        defer { try? FileManager.default.removeItem(at: urlA) }
        var optionsA = LoadOptions()
        optionsA.backend = .automatic
        optionsA.standardOverride = .gm1
        optionsA.songStandard = .mt32
        try await engineA.load(url: urlA, options: optionsA)
        #expect(await isMT32Active(engineA))

        // Song .gm1 with an MT-32 global lock → the song wins (FluidSynth).
        let fakeB = MT32FakeEmulator()
        let engineB = makeEngine(fakeB)
        let pumpB = E23Pump(engineB)
        defer { Task { await pumpB.stop() } }
        let urlB = try mt32SongURL()
        defer { try? FileManager.default.removeItem(at: urlB) }
        var optionsB = LoadOptions()
        optionsB.backend = .automatic
        optionsB.standardOverride = .mt32
        optionsB.songStandard = .gm1
        try await engineB.load(url: urlB, options: optionsB)
        #expect(!(await isMT32Active(engineB)))

        // Clearing the song value falls back to the (MT-32) global lock.
        try await engineB.load(url: urlB, options: LoadOptions(backend: .automatic))
        #expect(await isMT32Active(engineB))
    }

    @Test func liveSongStandardSwitchesEngineAndComesBack() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeEngine(fake)
        let pump = E23Pump(engine)
        defer { Task { await pump.stop() } }
        let url = try gmSongURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.load(url: url, options: LoadOptions(backend: .automatic))
        #expect(!(await isMT32Active(engine)))  // GM → FluidSynth

        try await engine.setSongStandard(.mt32)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(await isMT32Active(engine))  // handoff to the MT-32 emulator
        weak var retired = await engine.testHooks.liveFirstBackend()
        #expect(retired != nil)

        try await engine.setSongStandard(nil)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(!(await isMT32Active(engine)))  // back to FluidSynth
        #expect(retired == nil)
        #expect(await engine.currentState() == .ready)
    }
}
