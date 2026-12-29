// SPDX-License-Identifier: GPL-3.0-or-later
// E19: facade state-machine + load-race + query acceptance (§2.3, §7.4).
//
// Headless (startAudio: false, empty SoundFont stack — FluidSynth renders
// silence, which is all a state machine needs). E17 completions flow from
// render, so every test runs a background PumpDriver (production renders
// continuously — same contract, no test-only path). Poll sleeps are generous
// (150 ms vs the 33 ms cadence); synchronous bursts stay exact.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiEngineKit

// MARK: - Minimal SMF builder (E19's subset; the full builder lives in
// MidiEngineCoreTests, which test targets cannot import)

private enum SMF {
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

    static func be32(_ v: UInt32) -> [UInt8] {
        [
            UInt8(v >> 24), UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF),
        ]
    }

    static func le32(_ v: UInt32) -> [UInt8] {
        [
            UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF),
            UInt8((v >> 16) & 0xFF), UInt8(v >> 24),
        ]
    }
    /// Port meta (FF 21 01 pp) at the current position (delta 0).
    static func portMeta(_ port: UInt8) -> [UInt8] {
        [0x00, 0xFF, 0x21, 0x01, port]
    }

    /// One track: lyric FF05s (spread or burst-at-zero) + one note + EOT.
    static func track(
        lyrics: Int = 0, burstLyrics: Bool = false,
        noteTick: UInt32 = 0, noteLength: UInt32 = 480
    ) -> [UInt8] {
        var body: [UInt8] = []
        var lastTick: UInt32 = 0
        func advance(to tick: UInt32) {
            body += vlq(tick - lastTick)
            lastTick = tick
        }
        for i in 0..<lyrics {
            advance(to: burstLyrics ? 0 : UInt32(i) * 10)
            let text = Array("line\(i)".utf8)
            body += [0xFF, 0x05] + vlq(UInt32(text.count)) + text
        }
        advance(to: noteTick)
        body += [0x90, 60, 90]
        advance(to: noteTick + noteLength)
        body += [0x80, 60, 0]
        advance(to: noteTick + noteLength)
        body += [0xFF, 0x2F, 0x00]
        return body
    }

    /// One track: FF05 lyrics (raw bytes) + one note 60 + EOT.
    static func lyricTrack(texts: [[UInt8]], noteLength: UInt32 = 480) -> [UInt8] {
        var body: [UInt8] = []
        var last: UInt32 = 0
        for (i, text) in texts.enumerated() {
            let at = UInt32(i * 10)
            body += vlq(at - last)
            last = at
            body += [0xFF, 0x05] + vlq(UInt32(text.count)) + text
        }
        body += vlq(0) + [0x90, 60, 90]
        body += vlq(noteLength) + [0x80, 60, 0]
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    /// One track: DT1 SysEx at 0 + note 60 + pitch bend + EOT (Type 2 seg).
    static func bendTrack(
        dt1: [UInt8], bendTick: UInt32, bendValue: UInt16, noteLength: UInt32 = 960,
        channel: UInt8 = 0
    ) -> [UInt8] {
        precondition(dt1.first == 0xF0 && dt1.last == 0xF7)
        var body: [UInt8] = []
        body += vlq(0) + [0xF0] + vlq(UInt32(dt1.count - 1)) + Array(dt1.dropFirst())
        body += vlq(0) + [0x90 | (channel & 0x0F), 60, 90]
        body +=
            vlq(bendTick) + [
                0xE0 | (channel & 0x0F), UInt8(bendValue & 0x7F), UInt8((bendValue >> 7) & 0x7F),
            ]
        body += vlq(noteLength - bendTick) + [0x80 | (channel & 0x0F), 60, 0]
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    static func sysExTrack(packet: [UInt8], noteLength: UInt32 = 960) -> [UInt8] {
        precondition(packet.first == 0xF0 && packet.last == 0xF7)
        var body: [UInt8] = []
        body += vlq(0) + [0xF0] + vlq(UInt32(packet.count - 1)) + Array(packet.dropFirst())
        body += vlq(0) + [0x90, 60, 90]
        body += vlq(noteLength) + [0x80, 60, 0]
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    /// FF21 port prefix + SysEx packet(s) at 0 + one note 60 + EOT.
    static func portPacketTrack(
        port: UInt8, packets: [[UInt8]], noteLength: UInt32 = 960
    ) -> [UInt8] {
        var body: [UInt8] = portMeta(port)
        for packet in packets {
            precondition(packet.first == 0xF0 && packet.last == 0xF7)
            body += vlq(0) + [0xF0] + vlq(UInt32(packet.count - 1)) + Array(packet.dropFirst())
        }
        body += vlq(0) + [0x90, 60, 90]
        body += vlq(noteLength) + [0x80, 60, 0]
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }
    private static func packetChunk(_ packet: [UInt8], delta: UInt32 = 0) -> [UInt8] {
        precondition(packet.first == 0xF0 && packet.last == 0xF7)
        return vlq(delta) + [0xF0] + vlq(UInt32(packet.count - 1)) + Array(packet.dropFirst())
    }

    /// Port prefix + pre-note packets + note 60, packets again mid-note.
    static func midResetTrack(
        port: UInt8, pre: [[UInt8]], mid: [[UInt8]], noteLength: UInt32 = 960
    ) -> [UInt8] {
        var body: [UInt8] = portMeta(port)
        for packet in pre { body += packetChunk(packet) }
        body += vlq(0) + [0x90, 60, 90]
        for (index, packet) in mid.enumerated() {
            body += packetChunk(packet, delta: index == 0 ? 480 : 10)
        }
        body += vlq(noteLength - 480 - UInt32(max(0, mid.count - 1)) * 10) + [0x80, 60, 0]
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    static let gmReset: [UInt8] = [0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7]
    static let gsReset: [UInt8] = [
        0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7,
    ]
    static let xgReset: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0, 0, 0x7E, 0, 0xF7]

    static func file(tracks: [[UInt8]], format: UInt16? = nil) -> Data {
        var out: [UInt8] = []
        let f = format ?? (tracks.count > 1 ? 1 : 0)
        out += [0x4D, 0x54, 0x68, 0x64]  // MThd
        out += be32(6)
        out += [UInt8(f >> 8), UInt8(f & 0xFF)]
        out += [0x00, UInt8(tracks.count)]
        out += [0x01, 0xE0]  // PPQ 480
        for body in tracks {
            out += [0x4D, 0x54, 0x72, 0x6B]  // MTrk
            out += be32(UInt32(body.count))
            out += body
        }
        return Data(out)
    }
}

private func writeTemp(_ data: Data, name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("e19-\(name)-\(UInt64.random(in: 0...UInt64.max)).mid")
    try data.write(to: url)
    return url
}

/// Installs RMP_TEST_MU_ROM (when set) as the MU2000 ROM directory for one
/// test; call the returned closure (defer) to restore the volatile domain.
/// Without the env var this is a no-op, so ROM-available branches key off
/// `MU2000Backend.available` either way.
private func installTestMUROMDirectory(fallback: String? = nil) -> () -> Void {
    let defaults = UserDefaults.standard
    let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    guard let rom = ProcessInfo.processInfo.environment["RMP_TEST_MU_ROM"] ?? fallback else { return {} }
    defaults.setVolatileDomain(
        args.merging(["MU2000ROMDirectory": rom]) { _, new in new },
        forName: UserDefaults.argumentDomain)
    return { defaults.setVolatileDomain(args, forName: UserDefaults.argumentDomain) }
}

/// Automatic-mode prepare for MU2000 routing tests (policy B).
private func prepareAutomaticRoute(
    _ url: URL, lockedStandard: MIDIStandard? = nil, mode: SequenceMode = .single(0)
) async throws -> ActiveSong {
    var options = LoadOptions()
    options.sequenceMode = mode
    return try await MIDIPlayerEngine.prepare(
        url: url, options: options, selection: .automatic,
        lockedStandard: lockedStandard, generation: 1,
        profile: SoundFontProfile(defaultStack: [e19GUPath]),
        liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil)
}

/// Opening selects XG: MU2000 with ROM, else FluidSynth + fallback diagnostic.
private func expectXGRoute(_ song: ActiveSong) {
    if MU2000Backend.available {
        #expect(song.backendIDs == [.mu2000])
        #expect(!song.diagnostics.contains { $0.code == .mu2000ROMFallback })
    } else {
        #expect(song.backendIDs == [.fluidsynth])
        #expect(song.diagnostics.contains { $0.code == .mu2000ROMFallback })
    }
}

/// Opening does not select XG: plain FluidSynth fallback, no MU diagnostic.
private func expectNoXGRoute(_ song: ActiveSong) {
    #expect(song.backendIDs == [.fluidsynth])
    #expect(!song.diagnostics.contains { $0.code == .mu2000ROMFallback })
}

// MARK: - MTS audio helpers (E08/E16)

private func mtsPacket(device: UInt8) -> [UInt8] {
    [0xF0, 0x7F, device, 0x08, 0x02, 0x00, 0x01, 0x3C, 0x3C, 0x40, 0x00, 0xF7]
}

/// Fundamental peak over the first 16384 frames (Hann + 65536 zero-padded
/// DFT, 150..400 Hz zone = C4 ± a semitone; test-only).
private func mtsFundamental(_ s: [Float], lo: Double = 150, hi: Double = 400) -> Double {
    let take = min(16384, s.count)
    var windowed = [Double](repeating: 0, count: take)
    for i in 0..<take {
        let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(take - 1))
        windowed[i] = Double(s[i]) * w
    }
    let n = 65536.0
    let klo = Int(lo / (48_000.0 / n))
    let khi = Int(hi / (48_000.0 / n))
    var best = klo
    var bestMag = -1.0
    for k in klo...khi {
        var re = 0.0
        var im = 0.0
        for i in 0..<take {
            let a = 2 * Double.pi * Double(k * i) / n
            re += windowed[i] * cos(a)
            im -= windowed[i] * sin(a)
        }
        let mag = re * re + im * im
        if mag > bestMag {
            bestMag = mag
            best = k
        }
    }
    return Double(best) * 48_000.0 / n
}

/// Normalized-autocorrelation pitch estimate (lag search 100...600 Hz;
/// second opinion next to the DFT peak pick; test-only).
private func mtsAutocorrPitch(_ s: [Float]) -> Double {
    let take = min(16384, s.count)
    var xs = [Double](repeating: 0, count: take)
    var energy = 0.0
    for i in 0..<take {
        xs[i] = Double(s[i])
        energy += xs[i] * xs[i]
    }
    if energy == 0 { return 0 }
    var bestLag = 0
    var bestVal = -1.0
    for lag in 80...480 {
        var sum = 0.0
        for i in 0..<(take - lag) {
            sum += xs[i] * xs[i + lag]
        }
        let v = sum / energy
        if v > bestVal {
            bestVal = v
            bestLag = lag
        }
    }
    return bestLag > 0 ? 48_000.0 / Double(bestLag) : 0
}

/// First 16384 mono frames of a pcm16 stereo WAV (44-byte header, E18 shape).
private func wavMono16(_ url: URL) throws -> [Float] {
    try wavMonoWindow(url, fromSample: 0, count: 16384)
}

/// Mono frames [fromSample, fromSample+count) of a pcm16 stereo WAV.
private func wavMonoWindow(_ url: URL, fromSample: Int, count: Int) throws -> [Float] {
    let data = try Data(contentsOf: url)
    let bytes = [UInt8](data)
    var mono: [Float] = []
    mono.reserveCapacity(count)
    var at = 44 + fromSample * 4
    while at + 4 <= bytes.count, mono.count < count {
        let l = Int16(bitPattern: UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8)
        let r = Int16(bitPattern: UInt16(bytes[at + 2]) | UInt16(bytes[at + 3]) << 8)
        mono.append((Float(l) + Float(r)) / 2 / 32768)
        at += 4
    }
    return mono
}

/// Single-bin DFT magnitude at an exact frequency (Hann, first 16384
/// frames; test-only polyphony probe).
private func bandEnergy(_ s: [Float], freq: Double, rate: Double = 48_000) -> Double {
    let take = min(16384, s.count)
    var re = 0.0
    var im = 0.0
    for i in 0..<take {
        let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(take - 1))
        let a = 2 * Double.pi * freq * Double(i) / rate
        re += Double(s[i]) * w * cos(a)
        im -= Double(s[i]) * w * sin(a)
    }
    return re * re + im * im
}

/// Downsampled spectral centroid (4x decimate + 2048-bin DFT, test-only
/// brightness probe for timbre contrasts like piano-vs-SFX).
private func centroid(_ s: [Float], rate: Double = 48_000) -> Double {
    let take = min(16384, s.count)
    var ds: [Double] = []
    ds.reserveCapacity(4096)
    var i = 0
    while i < take {
        ds.append(Double(s[i]))
        i += 4
    }
    let n = ds.count
    var num = 0.0
    var den = 0.0
    for k in 1..<(n / 2) {
        var re = 0.0
        var im = 0.0
        for j in 0..<n {
            let a = 2 * Double.pi * Double(k * j) / Double(n)
            re += ds[j] * cos(a)
            im -= ds[j] * sin(a)
        }
        let mag = re * re + im * im
        num += Double(k) * mag
        den += mag
    }
    guard den > 0 else { return 0 }
    return (num / den) * (rate / 4.0) / Double(n)
}

private let e19GUPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

private func makeEngine() -> MIDIPlayerEngine {
    // R2: empty stacks no longer load (§5.4 item 4 noSoundFont), so the
    // default engine carries the vendored GeneralUser stack.
    MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: [e19GUPath]),
        startAudio: false
    )
}

private func makeEmptyEngine() -> MIDIPlayerEngine {
    MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: []),
        startAudio: false
    )
}

/// Polls for a state (bounded; slow CI just waits longer — no fixed-sleep
/// flakiness, real hangs still fail loudly at the bound).
private func pollState(
    _ engine: MIDIPlayerEngine, _ want: MIDIPlayerState, tries: Int = 150
) async -> Bool {
    for _ in 0..<tries {
        if await engine.currentState() == want { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return await engine.currentState() == want
}

/// Background renderer (headless completions need render; production's audio
/// callback does this continuously — the test driver is the same contract).
/// Sole renderer per test (E16's synth is single-threaded; concurrent pumps
/// race — tests advance time with sleeps, never explicit pumps).
private final class PumpDriver: Sendable {
    private let running = LockIsolated(true)
    private let task: Task<Void, Never>

    init(_ engine: MIDIPlayerEngine) {
        let running = running
        task = Task {
            while running.value {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    func stop() async {
        running.setValue(false)
        await task.value
    }
}

// Serialized: pump/audio-heavy tests flake under parallel load (R3).
@Suite(.serialized) struct FacadeStateMachineTests {
    // MARK: - Illegal transitions (§2.3 matrix)

    @Test func mu2000ScorePlaybackFixture() async throws {
        guard let path = ProcessInfo.processInfo.environment["RMP_XG_SCORE_FIXTURE"],
            MU2000Backend.available
        else { return }
        let song = try await MIDIPlayerEngine.prepare(
            url: URL(fileURLWithPath: path), options: LoadOptions(), selection: .automatic,
            lockedStandard: nil, generation: 1, profile: SoundFontProfile(defaultStack: []),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil)
        let mu = try #require(song.backends.first as? MU2000Backend)
        let score = try #require(song.score.segments.first?.timeline)
        let notes = score.notesByMeasure.flatMap { $0 }
        print("XG score", score.parts.count, notes.count)
        #expect(score.parts.count > 1)
        #expect(notes.contains { $0.isDrum && $0.pitch == 49 })
        var left = [Float](repeating: 0, count: 4096)
        var right = left
        for mark in [10.0, 40.0, 15.0] {
            let note = try #require(
                notes.first {
                    !$0.isDrum && $0.startSeconds >= mark && $0.endSeconds > $0.startSeconds
                })
            let now = (note.startSeconds + note.endSeconds) / 2
            #expect(note.startSeconds <= now && now < note.endSeconds)
            mu.synchronize(seconds: now, secondsPerFrame: 1 / 48000.0)
            mu.render(left: &left, right: &right, frameCount: 4096)
            #expect(left.contains { abs($0) > 0.00001 })
        }
    }

    @Test func mu2000AutomaticRouting() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        if ProcessInfo.processInfo.environment["RMP_TEST_MU_ROM"] != nil {
            #expect(MU2000Backend.available)
        }
        let reset: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0, 0, 0x7E, 0, 0xF7]
        let url = try writeTemp(SMF.file(tracks: [SMF.sysExTrack(packet: reset)]), name: "mu-auto")
        let song = try await MIDIPlayerEngine.prepare(
            url: url, options: LoadOptions(), selection: .automatic,
            lockedStandard: nil, generation: 1,
            profile: SoundFontProfile(defaultStack: [e19GUPath]),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil)
        let score = try #require(song.score.segments.first?.timeline)
        #expect(score.parts.count == 1)
        let note = try #require(score.notesByMeasure.first?.first)
        #expect(note.pitch == 60 && note.startSeconds <= 0.15 && note.endSeconds > 0.15)
        #expect(!MU2000Backend.valid(url))
        if MU2000Backend.available {
            #expect(song.backendIDs == [.mu2000])
            let mu = try #require(song.backends.first as? MU2000Backend)
            func read(_ seconds: Double) -> [Float] {
                mu.synchronize(seconds: seconds, secondsPerFrame: 1 / 48000.0)
                var left = [Float](repeating: 0, count: 4096)
                var right = left
                mu.render(left: &left, right: &right, frameCount: 4096)
                return left + right
            }
            let first = read(0.15)
            #expect(first.contains { abs($0) > 0.00001 })
            #expect(note.endSeconds > 0.6)
            #expect(read(0.6).contains { abs($0) > 0.00001 })
            #expect(first == read(0.15))
            mu.controls(muted: 1, transpose: 0)
            let quiet = read(0.15)
            #expect(quiet.map(abs).max()! < first.map(abs).max()! * 0.2)
            mu.controls(muted: 0, transpose: 12)
            let shifted = read(0.15)
            #expect(shifted != first && shifted.contains { abs($0) > 0.00001 })
            mu.controls(muted: 0, transpose: 0)
            _ = read(0)
            mu.startStreaming()
            let core = EngineRenderCore()
            core.loadSongStopped(
                SequencerSong(
                    prepared: song.prepared, streams: song.streams,
                    loopApplies: song.loopApplies, loopNeedsPacing: song.loopNeedsPacing,
                    lyrics: song.lyrics),
                backends: [mu], engines: song.baseEngines.first ?? [],
                tracker: song.tracker, router: song.routing)
            var left = [Float](repeating: 0, count: 512)
            var right = left
            var levels = [PeakEntry](repeating: PeakEntry(), count: 4 * 16 * 16)
            func pull(_ command: AudioCommand? = nil) -> Float {
                if let command { _ = core.commands.post(command, generation: 0, timeout: 1) }
                core.render(intoLeft: &left, intoRight: &right, frameCount: 512)
                if command != nil {
                    #expect(core.commands.receiveCompletion(timeout: 1)?.payload == .done)
                }
                levels.withUnsafeMutableBufferPointer { core.readPeaks(into: $0) }
                return max(left.map(abs).max()!, right.map(abs).max()!)
            }
            #expect(pull() == 0)
            var peak: Float = 0
            var meter: Float = 0
            for block in 0..<24 {
                peak = max(peak, pull(block == 0 ? .play : nil))
                meter = max(meter, levels[0].peakL)
                #expect(levels[1].peakL == 0)
                try await Task.sleep(for: .milliseconds(11))
            }
            print("XG stream", peak, "staff", meter)
            #expect(peak > 0.00001 && meter > 0.002 && meter < 1)
            let position = core.currentTransportUpdate().position.songSeconds
            _ = pull(.pause)
            for _ in 0..<12 {
                #expect(pull() == 0)
                #expect(levels[0].peakL == 0)
                #expect(core.currentTransportUpdate().position.songSeconds == position)
            }
            #expect(pull(.play) > 0)
            _ = pull(.pause)
            let rewind = SeekPackage(
                engines: song.baseEngines.first ?? [],
                applies: [(events: [], calls: [])],
                segment: 0, eventIndex: 0, songSeconds: 0, tick: 0)
            _ = pull(.seek(package: rewind, expectPacing: false))
            #expect(core.currentTransportUpdate().position.songSeconds == 0)
            #expect(pull() == 0)
            var replay: Float = 0
            for block in 0..<24 {
                replay = max(replay, pull(block == 0 ? .play : nil))
                try await Task.sleep(for: .milliseconds(11))
            }
            #expect(replay > 0.00001)
        } else {
            #expect(song.backendIDs == [.fluidsynth])
            #expect(song.diagnostics.contains { $0.code == .mu2000ROMFallback })
        }
    }

    // Overlapping same-pitch note-ons stack chip voices: both note-offs must
    // reach the chip. Bridge used to track only one mapped pitch per
    // (part, note) and dropped the second off, leaking a sounding voice
    // (th12_ex_boss tail stayed at full level forever). Rendered continuously
    // (no mid-test seek, which would hide the leak): the sustained violin
    // must still sound between the two offs and fall to noise after the
    // second. Timeline: PPQ 480 at the parser-default 500000us tempo, so
    // 480 ticks = 0.5s; ons at 0/0.5s, offs at 1.0/1.5s.
    @Test func mu2000OverlappingSamePitchTail() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        guard MU2000Backend.available else { return }
        let reset: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0, 0, 0x7E, 0, 0xF7]
        func overlapTrack(secondOffVel0: Bool) -> [UInt8] {
            var body: [UInt8] = []
            func add(_ delta: UInt32, _ bytes: [UInt8]) { body += SMF.vlq(delta) + bytes }
            add(0, [0xF0] + SMF.vlq(UInt32(reset.count - 1)) + Array(reset.dropFirst()))
            add(0, [0xC0, 40])
            add(0, [0xB0, 7, 100])
            add(0, [0x90, 60, 100])
            add(480, [0x90, 60, 100])
            add(480, [0x80, 60, 0])
            add(480, secondOffVel0 ? [0x90, 60, 0] : [0x80, 60, 0])
            add(2880, [0xFF, 0x2F, 0x00])
            return body
        }
        for secondOffVel0 in [false, true] {
            let url = try writeTemp(
                SMF.file(tracks: [overlapTrack(secondOffVel0: secondOffVel0)]),
                name: "mu-overlap-\(secondOffVel0)")
            let song = try await MIDIPlayerEngine.prepare(
                url: url, options: LoadOptions(), selection: .automatic,
                lockedStandard: nil, generation: 1,
                profile: SoundFontProfile(defaultStack: [e19GUPath]),
                liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil)
            let mu = try #require(song.backends.first as? MU2000Backend)
            // Continuous block rendering from 0 (no synchronize in between):
            // peak per window [0.25,0.5) [0.75,1.0) [1.1,1.4) [2.0,2.5).
            func windowPeaks(from: Double, to: Double) -> [Float] {
                var peaks: [Float] = [0, 0, 0, 0]
                let windows: [(Double, Double)] = [
                    (0.25, 0.5), (0.75, 1.0), (1.1, 1.4), (2.0, 2.5),
                ]
                var frames = Int(from * 48000)
                let end = Int(to * 48000)
                var left = [Float](repeating: 0, count: 512)
                var right = left
                while frames < end {
                    mu.render(left: &left, right: &right, frameCount: 512)
                    let peak = max(
                        left.map { abs($0) }.max() ?? 0, right.map { abs($0) }.max() ?? 0)
                    let t = Double(frames) / 48000
                    for (i, w) in windows.enumerated() where t >= w.0 && t < w.1 {
                        peaks[i] = max(peaks[i], peak)
                    }
                    frames += 512
                }
                return peaks
            }
            mu.synchronize(seconds: 0, secondsPerFrame: 1 / 48000.0)
            let w = windowPeaks(from: 0, to: 2.5)
            #expect(w[0] > 0.00001)
            #expect(w[2] > w[0] * 0.3)
            #expect(w[3] < w[1] * 0.2)
            #expect(w[2] > w[3] * 3)
            // Seek between the offs (1.25s): held-restore must rebuild both
            // voices, so it still sounds there and the second off (1.5s)
            // still releases it.
            mu.synchronize(seconds: 1.25, secondsPerFrame: 1 / 48000.0)
            let seekW = windowPeaks(from: 1.25, to: 2.5)
            #expect(seekW[2] > w[0] * 0.3)
            #expect(seekW[3] < w[1] * 0.2)
        }
    }

    // Sparse ports (verdicts only on p0/p10, like Settlers II XG): the .gm1
    // fillers for verdict-less ports must not make pure XG look mixed.
    @Test func mu2000SparsePortPureXGRouting() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        let reset: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0, 0, 0x7E, 0, 0xF7]
        let url = try writeTemp(
            SMF.file(tracks: [
                SMF.portPacketTrack(port: 0, packets: [reset]),
                SMF.portPacketTrack(port: 10, packets: [reset]),
            ]), name: "mu-sparse")
        let song = try await MIDIPlayerEngine.prepare(
            url: url, options: LoadOptions(), selection: .automatic,
            lockedStandard: nil, generation: 1,
            profile: SoundFontProfile(defaultStack: [e19GUPath]),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil)
        if MU2000Backend.available {
            #expect(song.backendIDs == [.mu2000])
            #expect(!song.diagnostics.contains { $0.code == .mu2000ROMFallback })
        } else {
            #expect(song.backendIDs == [.fluidsynth])
            #expect(song.diagnostics.contains { $0.code == .mu2000ROMFallback })
        }
    }

    // Policy B: last pre-first-note reset decides (GM/GS→XG routes when the
    // verdict is XG; XG→GM, mid-song non-XG switches, and ports opening on
    // different standards stay fallback). Replaces the former expectation
    // that GM-then-XG files never route.
    @Test func mu2000OpeningResetRouting() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        func url(_ tracks: [[UInt8]], _ name: String, format: UInt16? = nil) throws -> URL {
            try writeTemp(SMF.file(tracks: tracks, format: format), name: name)
        }
        for packets in [[SMF.gmReset, SMF.xgReset], [SMF.gsReset, SMF.xgReset]] {
            let file = try url(
                [SMF.portPacketTrack(port: 0, packets: packets)], "mu-open-xg")
            expectXGRoute(try await prepareAutomaticRoute(file))
        }
        let reversed = try url(
            [SMF.portPacketTrack(port: 0, packets: [SMF.xgReset, SMF.gmReset])], "mu-open-gm")
        expectNoXGRoute(try await prepareAutomaticRoute(reversed))
        let switched = try url(
            [SMF.midResetTrack(port: 0, pre: [SMF.xgReset], mid: [SMF.gmReset, SMF.xgReset])],
            "mu-open-switch")
        expectNoXGRoute(try await prepareAutomaticRoute(switched))
        let multiPort = try url(
            [
                SMF.portPacketTrack(port: 0, packets: [SMF.xgReset]),
                SMF.portPacketTrack(port: 1, packets: [SMF.gmReset]),
            ], "mu-open-multi")
        expectNoXGRoute(try await prepareAutomaticRoute(multiPort))
    }

    // Manual lock overrides the opening in both directions.
    @Test func mu2000ManualLockOverridesOpening() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        let xgURL = try writeTemp(
            SMF.file(tracks: [SMF.portPacketTrack(port: 0, packets: [SMF.xgReset])]),
            name: "mu-lock-xg")
        expectNoXGRoute(try await prepareAutomaticRoute(xgURL, lockedStandard: .gm1))
        let gmURL = try writeTemp(
            SMF.file(tracks: [SMF.portPacketTrack(port: 0, packets: [SMF.gmReset])]),
            name: "mu-lock-gm")
        expectXGRoute(try await prepareAutomaticRoute(gmURL, lockedStandard: .xg))
    }

    // Type 2: single(i) routes on that segment alone; concatenate needs
    // every segment's opening to select XG.
    @Test func mu2000Type2SegmentOpenings() async throws {
        let restoreMUROM = installTestMUROMDirectory()
        defer { restoreMUROM() }
        let file = try writeTemp(
            SMF.file(
                tracks: [
                    SMF.portPacketTrack(port: 0, packets: [SMF.gmReset]),
                    SMF.portPacketTrack(port: 0, packets: [SMF.gmReset, SMF.xgReset]),
                ], format: 2), name: "mu-type2")
        expectXGRoute(try await prepareAutomaticRoute(file, mode: .single(1)))
        expectNoXGRoute(try await prepareAutomaticRoute(file, mode: .single(0)))
        expectNoXGRoute(try await prepareAutomaticRoute(file, mode: .concatenate))
    }
    // Lives in this .serialized suite (moved from
    // PauseResumeSoundingNotesTests): it writes the shared
    // MU2000ROMDirectory key, which raced the MU routing tests above
    // when the suites ran in parallel.
    @Test func mu2000HeldNoteResumes() async throws {
        // The app's ROM folder holds links into a download folder; if those
        // are gone, rebuild an equivalent folder from the original dumps.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appRoms = home.appendingPathComponent(
            "Library/Application Support/Retro Music Player/MU2000/rom")
        let dumps = home.appendingPathComponent("Downloads/MU-2000")
        let romDir = try makeRuntimeDir(name: "mu2000-rom")
        defer { try? FileManager.default.removeItem(at: romDir) }
        let fm = FileManager.default
        try fm.createDirectory(
            at: romDir.appendingPathComponent("dump"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(
            at: romDir.appendingPathComponent("mu2000_flash.bin"),
            withDestinationURL: appRoms.appendingPathComponent("mu2000_flash.bin"))
        for name in ["xv364a0.ic49", "xv365a0.ic50", "xw848a0.ic53", "xw849a0.ic54"] {
            try? fm.createSymbolicLink(
                at: romDir.appendingPathComponent("dump/\(name)"),
                withDestinationURL: dumps.appendingPathComponent(name))
        }
        let restore = installTestMUROMDirectory(fallback: romDir.path)
        defer { restore() }
        guard MU2000Backend.available else {
            Issue.record("no S-MU2000 ROM set on this machine, skipped", severity: .warning)
            return
        }
        let url = try longNoteSMF(program: 19)
        defer { try? FileManager.default.removeItem(at: url) }
        let m = try await measure(
            engine: makeEngine(), url: url, options: LoadOptions(backend: .fixed(.mu2000)),
            sleepNanos: 10_000_000, requireBackend: .mu2000)
        expectResumed(m, backend: "S-MU2000")
    }

    @Test func idleRejectsTransport() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        #expect(await engine.currentState() == .idle)
        await #expect(throws: EngineError.self) { try await engine.play() }
        await #expect(throws: EngineError.self) { try await engine.pause() }
        await #expect(throws: EngineError.self) { try await engine.stop() }
        await #expect(throws: EngineError.self) { try await engine.seek(to: 1) }
        await #expect(throws: EngineError.self) {
            try await engine.setMute(sourcePort: 0, sourceChannel: 0, muted: true)
        }
        #expect(await engine.currentState() == .idle)
    }

    @Test func readyPauseAndFailedStopError() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "ready")
        try await engine.load(url: url)
        #expect(await engine.currentState() == .ready)
        await #expect(throws: EngineError.self) { try await engine.pause() }
        try await engine.play()
        #expect(await engine.currentState() == .playing)
        try await engine.pause()  // playing -> paused works
        #expect(await engine.currentState() == .paused)
        try await engine.pause()  // paused -> paused no-ops
        #expect(await engine.currentState() == .paused)
        await engine.testHooks.simulateDeviceLoss()
        #expect(await engine.currentState() == .failed(.audioDeviceUnavailable))
        await #expect(throws: EngineError.self) { try await engine.stop() }
    }

    @Test func zeroTrackType2TransportOperationsDoNotTrap() async throws {
        // Zero-track Type 2 parses and loads with zero segments; transport
        // operations must surface invalidSequenceIndex, never trap.
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [], format: 2), name: "zerotrack")
        var options = LoadOptions()
        options.sequenceMode = .concatenate
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        await #expect(throws: EngineError.invalidSequenceIndex(0)) { try await engine.stop() }
        await #expect(throws: EngineError.invalidSequenceIndex(0)) { try await engine.play() }
        await #expect(throws: EngineError.invalidSequenceIndex(0)) {
            try await engine.seek(to: 1)
        }
        await #expect(throws: EngineError.invalidSequenceIndex(0)) {
            try await engine.seek(segment: 0, tick: 0)
        }
    }

    @Test func smpteZeroTicksPerFrameRejectedCleanly() async throws {
        // Batch-4 F1 regression: SMPTE division with ticksPerFrame 0 must
        // throw invalidMIDIFormat at the parse boundary, never trap in
        // TempoMap (Int of inf/NaN) via inspect or load.
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fuzz-smpte-zero-ticks-per-frame.mid")
        await #expect(throws: EngineError.invalidMIDIFormat("SMPTE ticks per frame 0")) {
            _ = try await MIDIPlayerEngine.inspectSong(url: fixture)
        }
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        await #expect(throws: EngineError.invalidMIDIFormat("SMPTE ticks per frame 0")) {
            try await engine.load(url: fixture)
        }
    }

    // MARK: - Latest-wins revocation (deterministic via the prepare gate)

    @Test func newerLoadRevokesGatedLoad() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let urlA = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "a")
        let urlB = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "b")
        let entered = LockIsolated(false)
        await engine.testHooks.setPrepareGate {
            entered.setValue(true)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let taskA = Task { try await engine.load(url: urlA) }
        // Wait until A's prepare is gated, then supersede it.
        while !entered.value {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await engine.testHooks.setPrepareGate(nil)
        try await engine.load(url: urlB)
        await #expect(throws: EngineError.cancelled) { try await taskA.value }
        #expect(await engine.currentSongMetadata()?.url == urlB)
    }

    @Test func unloadRevokesGatedLoad() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "gated")
        let entered = LockIsolated(false)
        await engine.testHooks.setPrepareGate {
            entered.setValue(true)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let task = Task { try await engine.load(url: url) }
        while !entered.value {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await engine.unload()
        await engine.testHooks.setPrepareGate(nil)
        await #expect(throws: EngineError.cancelled) { try await task.value }
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
    }

    @Test func staleCandidateCleanupKeepsNewerCandidateAfterLoadAndUnload() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let urlA = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stale-live")
        let urlB = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stale-b")
        let urlC = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stale-c")
        let urlD = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stale-d")
        let urlE = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stale-e")
        try await engine.load(url: urlA)

        let gates = (0..<4).map { _ in RuntimeGate() }
        defer { gates.forEach { $0.open() } }
        func begin(_ url: URL, gate: RuntimeGate) async throws -> Task<Void, Error> {
            await engine.testHooks.setPrepareGate { await gate.wait() }
            let task = Task { try await engine.load(url: url) }
            for _ in 0..<2000 {
                if gate.enteredCount == 1 { return task }
                try await Task.sleep(for: .milliseconds(2))
            }
            task.cancel()
            Issue.record("candidate did not reach the prepare gate")
            throw CancellationError()
        }

        // B superseded by C: B's late cleanup runs while C is the candidate.
        let taskB = try await begin(urlB, gate: gates[0])
        let taskC = try await begin(urlC, gate: gates[1])
        gates[0].open()
        await #expect(throws: EngineError.cancelled) { try await taskB.value }

        func presetFailures() async -> Int {
            let summary = await engine.diagnosticsSummary()
            return summary.diagnostics.filter { $0.code == .presetServiceFailed }.count
        }
        let failuresBefore = await presetFailures()
        await engine.testHooks.setPresetServiceFailure(true)
        // C is still the gated candidate: must no-op, not run (and fail)
        // the preset service against the live song.
        try await engine.applyPendingPresetRequests()
        await engine.testHooks.setPresetServiceFailure(false)
        #expect(await presetFailures() == failuresBefore)

        gates[1].open()
        try await taskC.value
        #expect(await engine.currentSongMetadata()?.url == urlC)

        // D cancelled by unload, then E loads: D's late cleanup must not
        // clear E's candidate or idle the loading state E owns.
        let taskD = try await begin(urlD, gate: gates[2])
        await engine.unload()
        let taskE = try await begin(urlE, gate: gates[3])
        gates[2].open()
        await #expect(throws: EngineError.cancelled) { try await taskD.value }
        #expect(await engine.currentState() == .loading)

        gates[3].open()
        try await taskE.value
        await engine.testHooks.setPrepareGate(nil)
        #expect(await engine.currentSongMetadata()?.url == urlE)
        #expect(await engine.currentState() == .ready)

        await engine.unload()
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
    }

    // MARK: - Candidate failure never disturbs the live song

    @Test func failedCandidateKeepsOldSongPlaying() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let urlA = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "live")
        try await engine.load(url: urlA)
        try await engine.play()
        let stream = await engine.playbackPositionStream()
        var firstSeconds = -1.0
        for await update in stream {
            firstSeconds = update.payload.songSeconds
            break
        }
        #expect(firstSeconds >= 0)
        // Invalid candidate (not MIDI at all).
        let badURL = try writeTemp(Data("definitely not midi".utf8), name: "bad")
        await #expect(throws: EngineError.self) { try await engine.load(url: badURL) }
        #expect(await engine.currentState() == .playing)
        #expect(await engine.currentSongMetadata()?.url == urlA)
        try await Task.sleep(nanoseconds: 100_000_000)  // driver advances meanwhile
        let stream2 = await engine.playbackPositionStream()
        for await update in stream2 {
            #expect(update.payload.songSeconds >= firstSeconds)
            break
        }
    }

    @Test func failedExplicitStackKeepsOldOutput() async throws {
        // §9.2 MT-32/換曲 bullet (candidate-failure isolation, output-strong):
        // song A sounding (piano C4) keeps its OUTPUT + cursor + timbre
        // while song B's candidate dies on an all-broken explicit stack.
        // (R2 fallback: partial stacks degrade with a diagnostic and never
        // throw — only total failure throws noSoundFont, pinned here.)
        let engine = makeEngine()
        let urlA = try writeTemp(
            SMF.file(tracks: [SMF.track(noteLength: 5760)]), name: "keepa"
        )
        let urlB = try writeTemp(
            SMF.file(tracks: [SMF.track(noteLength: 5760)]), name: "keepb"
        )
        func tapPeak() async throws -> Double {
            let tap = await engine.realtimePCMTap()
            let base = tap.totalWritten
            for _ in 0..<10 { engine.testHooks.pump(frames: 4096) }
            #expect(tap.totalWritten - base == 40_960)
            var window: [Float] = []
            tap.readLatest(&window, count: 16384)
            return mtsFundamental(window, lo: 200, hi: 600)
        }
        try await pumpUntilDone(engine) { try await engine.load(url: urlA) }
        try await pumpUntilDone(engine) { try await engine.play() }
        let before = try await tapPeak()
        print("keep-output: songA=\(before)Hz")
        #expect(before / 261.63 > 0.97 && before / 261.63 < 1.03)
        let tap = await engine.realtimePCMTap()
        let writtenBefore = tap.totalWritten
        var options = LoadOptions()
        options.soundFonts = ["/nonexistent/e25-bogus.sf2"]
        await #expect(throws: EngineError.noSoundFont) {
            try await engine.load(url: urlB, options: options)
        }
        #expect(await engine.currentState() == .playing)
        #expect(await engine.currentSongMetadata()?.url == urlA)
        engine.testHooks.pump(frames: 512)
        #expect(tap.totalWritten > writtenBefore)  // output never stopped
        let after = try await tapPeak()
        print("keep-output: stillA=\(after)Hz")
        #expect(after / 261.63 > 0.97 && after / 261.63 < 1.03)  // timbre kept
    }

    // MARK: - Ended transitions

    @Test func endedPlayReplaysAndEndedSeekPauses() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        // One 0.5 s note (480 ticks @120bpm); short enough to pump past.
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "short")
        try await engine.load(url: url)
        try await engine.play()
        // Bounded polls, not fixed sleeps (the old 2.5 s sleeps flaked once
        // under full-suite load; slow machines just poll longer).
        #expect(await pollState(engine, .ended))
        try await engine.play()  // ended -> replay from the top
        #expect(await engine.currentState() == .playing)
        #expect(await pollState(engine, .ended))
        try await engine.seek(to: 0.1)  // ended -> seek parks paused
        #expect(await engine.currentState() == .paused)
    }

    // MARK: - Failed recovery

    @Test func failedPlayRecovers() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "fail")
        try await engine.load(url: url)
        try await engine.play()
        await engine.testHooks.simulateDeviceLoss()
        #expect(await engine.currentState() == .failed(.audioDeviceUnavailable))
        // R3: recovery requires the cause to clear first (§2.3: play() retries
        // after the cause clears — commands fail fast while down).
        do {
            try await engine.play()
            Issue.record("commands must fail fast while the device is down")
        } catch let error as EngineError {
            #expect(error == .audioDeviceUnavailable)
        }
        await engine.testHooks.simulateDeviceRestored()
        try await engine.play()
        #expect(await engine.currentState() == .playing)
    }

    // MARK: - Overflow counts queryable (§2.3)

    @Test func lyricOverflowCountIsExact() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let counts = await engine.overflowCounts()
        #expect(counts == (0, 0, 0))
        // 100 lyrics burst at tick 0: the first pump past zero emits all 100
        // synchronously (no poll can interleave), so the 64-deep ring drops
        // exactly 36 — deterministic.
        let url = try writeTemp(
            SMF.file(
                tracks: [
                    SMF.track(
                        lyrics: 100, burstLyrics: true, noteTick: 2000, noteLength: 480
                    )
                ]),
            name: "lyrics"
        )
        try await engine.load(url: url)
        try await engine.play()
        // The driver's first pump past tick 0 emits all 100 synchronously —
        // the 64-deep ring drops exactly 36 (no poll can interleave a pump).
        // The count surfaces via the publisher's poll, so poll for it (a
        // fixed 500 ms sleep flakes under full-suite load — R2 caught this
        // once the suite grew GU SoundFont pressure).
        var after = await engine.overflowCounts()
        var spins = 0
        while after.lyrics != 36 && spins < 100 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            after = await engine.overflowCounts()
            spins += 1
        }
        #expect(after.lyrics == 36)
        let summary = await engine.diagnosticsSummary()
        #expect(summary.droppedNotifications >= 36)
    }

    // MARK: - Queries

    @Test func queriesReturnSongData() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        #expect(await engine.currentSongMetadata() == nil)
        #expect(await engine.currentScoreSnapshot() == nil)
        #expect(await engine.currentLyricsTimeline() == nil)
        let url = try writeTemp(
            SMF.file(tracks: [SMF.track(lyrics: 3, noteTick: 480, noteLength: 480)]),
            name: "query"
        )
        try await engine.load(url: url)
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.segmentCount == 1)
        #expect(metadata?.trackCount == 1)
        #expect((metadata?.durationSeconds ?? 0) > 0)
        let score = await engine.currentScoreSnapshot()
        #expect(score?.segments.count == 1)
        #expect((score?.segments.first?.measures.count ?? 0) >= 2)  // ≥1 bar + fencepost
        let lyrics = await engine.currentLyricsTimeline()
        #expect(lyrics?.lines.count == 3)
        // Mixer setters stick (and clamp).
        try await engine.setTranspose(100)
        try await engine.setTempoScale(99)
        try await engine.setLoopMode(.infinite)
        try await engine.setMute(sourcePort: 0, sourceChannel: 0, muted: true)
        try await engine.setMute(sourcePort: 0, sourceChannel: 0, muted: false)
        try await engine.setSolo(sourcePort: 0, sourceChannel: 0, soloed: true)
        try await engine.setSolo(sourcePort: 0, sourceChannel: 0, soloed: false)
        try await engine.setMasterGainDB(-6)
    }

    // MARK: - R2: load failure unwinds (§2.3: idle, never stuck loading)

    @Test func failedFirstLoadReturnsToIdle() async throws {
        // No pumps needed: prepare fails before anything awaits render.
        let engine = makeEngine()
        let badURL = try writeTemp(Data("definitely not midi".utf8), name: "bad")
        await #expect(throws: EngineError.self) { try await engine.load(url: badURL) }
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
        // The engine still loads afterwards (nothing wedged).
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "after")
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        try await engine.load(url: url)
        #expect(await engine.currentState() == .ready)
    }

    // MARK: - R2: stop/switch freeze the RT side (no PCM, no dispatch)

    @Test func stopFreezesPCMAndDispatch() async throws {
        // Sole-renderer test (no PumpDriver): manual 512-frame pumps are the
        // reviewer's literal repro. The tap writes iff RT `playing` is true,
        // and that same flag gates cursor advance + dispatch — a frozen tap
        // across fixed pumps proves all three stopped.
        let engine = makeEngine()
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "stop")
        try await pumpUntilDone(engine) { try await engine.load(url: url) }
        #expect(await engine.currentState() == .ready)
        try await pumpUntilDone(engine) { try await engine.play() }
        #expect(await engine.currentState() == .playing)
        for _ in 0..<10 { engine.testHooks.pump(frames: 512) }
        let tap = await engine.realtimePCMTap()
        #expect(tap.totalWritten > 0)  // playing wrote PCM
        try await pumpUntilDone(engine) { try await engine.stop() }
        #expect(await engine.currentState() == .ready)
        let frozen = tap.totalWritten
        for _ in 0..<8 { engine.testHooks.pump(frames: 512) }
        #expect(tap.totalWritten == frozen)
        // 80 more blocks (0.85 s of render) move nothing: the 0.65 s song
        // would have ended long ago if RT were still playing.
        for _ in 0..<80 { engine.testHooks.pump(frames: 512) }
        #expect(tap.totalWritten == frozen)
        try await Task.sleep(nanoseconds: 300_000_000)  // publisher chain lag
        #expect(await engine.currentState() == .ready)
    }

    @Test func switchSongWhilePlayingLandsStopped() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        let urlA = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "live")
        try await engine.load(url: urlA)
        try await engine.play()
        let urlB = try writeTemp(
            SMF.file(tracks: [SMF.track(noteTick: 480)]), name: "next"
        )
        try await engine.load(url: urlB)  // switch mid-play lands ready…
        #expect(await engine.currentState() == .ready)
        #expect(await engine.currentSongMetadata()?.url == urlB)
        await pump.stop()  // …and RT stopped too (manual pumps prove it).
        let tap = await engine.realtimePCMTap()
        let frozen = tap.totalWritten
        for _ in 0..<8 { engine.testHooks.pump(frames: 512) }
        #expect(tap.totalWritten == frozen)
    }

    // MARK: - R2: per-standard stacks + noSoundFont (§5.4 item 4)

    @Test func emptyStackThrowsNoSoundFont() async throws {
        let engine = makeEmptyEngine()
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "silent")
        do {
            try await engine.load(url: url)
            Issue.record("empty FluidSynth stack must throw noSoundFont")
        } catch let error as EngineError {
            #expect(error == .noSoundFont)
        }
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
    }

    @Test func brokenProfileFallsBackToDefault() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(
                defaultStack: [e19GUPath],
                perStandard: [.gm1: ["/nonexistent/r2-bogus.sf2"]]
            ),
            startAudio: false
        )
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "fb")
        try await engine.load(url: url)  // GM override broken → default saves it
        #expect(await engine.currentState() == .ready)
        let summary = await engine.diagnosticsSummary()
        #expect(summary.diagnostics.contains(where: { $0.code == .soundFontMissing }))
    }

    @Test func brokenProfileWithoutFallbackThrows() async throws {
        let engine = MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(
                defaultStack: [],
                perStandard: [.gm1: ["/nonexistent/r2-bogus.sf2"]]
            ),
            startAudio: false
        )
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "nofb")
        do {
            try await engine.load(url: url)
            Issue.record("nothing valid anywhere must throw noSoundFont")
        } catch let error as EngineError {
            #expect(error == .noSoundFont)
        }
        #expect(await engine.currentState() == .idle)
    }
    // MARK: - R3: MTS rewrite + tuning audio (E08/E16)

    @Test func originalDriverSeesEachDecodedGSPacketOnceEvenInPreload() throws {
        let packet: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 1, 0x30, 5, 0, 10, 0xF7]
        let unknown: [UInt8] = [0xF0, 0x41, 0x10, 0x42, 0x12, 0x50, 0, 0, 1, 47, 0xF7]
        let data = SMF.file(tracks: [SMF.portPacketTrack(port: 0, packets: [SMF.gsReset, packet, unknown])])
        var budget = MemoryBudget()
        let (file, _) = try SMFParser().parse(data, budget: &budget)
        let routing = PortRouting.build(sourcePortCount: 1, sourceStandards: [.gs], backends: [1], policy: .fold)
        let prepared = try PreparedSong.build(file: file, mode: .single(0), routing: routing,
                                              standards: [.gs], budget: &budget)
        var arena = file.arena
        let stream = try SongPreparer.buildStreams(prepared: prepared, routing: routing, arena: &arena,
                                                   budget: &budget, backendIDs: [.ymf262])[0]
        #expect(stream.filter(\.originalDriverDT1).count == 2)
        #expect(stream.allSatisfy { $0.firmwarePacket == nil })
        #expect(stream.filter { if case .sysEx(_, .effect, _) = $0.input { true } else { false } }.count == 2)
        #expect(!MU2000Backend().capabilities.contains(.xgSystemEffects))
    }

    @Test func xgEffectsSurviveSchedulingAndChase() throws {
        let packets: [[UInt8]] = [SMF.xgReset,
            [0xF0, 0x43, 0x10, 0x4C, 2, 1, 0x40, 5, 0, 0xF7],
            [0xF0, 0x43, 0x10, 0x4C, 2, 1, 0x5A, 1, 0xF7],
            [0xF0, 0x43, 0x10, 0x4C, 8, 2, 0x14, 94, 0xF7]]
        let data = SMF.file(tracks: [SMF.portPacketTrack(port: 0, packets: packets)])
        var budget = MemoryBudget()
        let (file, _) = try SMFParser().parse(data, budget: &budget)
        let routing = PortRouting.build(sourcePortCount: 1, sourceStandards: [.xg], backends: [1], policy: .fold)
        let prepared = try PreparedSong.build(file: file, mode: .single(0), routing: routing,
                                              standards: [.xg], budget: &budget)
        var arena = file.arena
        let stream = try SongPreparer.buildStreams(prepared: prepared, routing: routing, arena: &arena,
                                                   budget: &budget, backendIDs: [.fluidsynth])[0]
        let changes = stream.compactMap { item -> DecodedSysEx? in
            guard case .sysEx(_, let msg, _) = item.input else { return nil }
            return msg
        }
        #expect(changes == [.reset(.xg), .xgEffect(address: 0x40, value: 5, low: 0),
                           .xgEffect(address: 0x5A, value: 1, low: nil),
                           .xgPartEffect(channel: 2, address: 0x14, value: 94)])
        let caps = FluidSynthBackend(options: FluidSynthOptions(proFXEnabled: true)).capabilities
        let engine = CompatEngine(profiles: [(.xg, caps, [:])])
        let events = prepared.segments[0].events
        let index = try KeyframeIndex.build(events: events, tempoMap: TempoMap(events: events, division: .ppq(480),
            endTick: 960), routing: routing, arena: arena, baseEngine: engine, loop: .disabled, budget: &budget)
        let target = StateChaser.computeTargetState(atTick: 100, events: events, keyframes: index,
                                                    routing: routing, arena: arena, baseEngine: engine)
        let apply = StateChaser.applyEvents(target: target, caps: [caps])
        #expect(apply.calls.contains {
            guard case .setEffectParameters(0, let fx) = $0 else { return false }
            return fx.chaseStandard == .xg && fx.xg[0x40] == 5 && fx.xg[0x5A] == 1
        })
        #expect(apply.events.contains(.init(port: 0, channel: 2, event: .controlChange(controller: 94, value: 94))))
    }

    @Test func mtsDeviceRewriteLandsInStream() throws {
        // Direct rewrite proof: a 0x10 packet in the file must reach the
        // stream with byte 2 == 0x7F (new arena tail); an All-Call original
        // keeps its handle with zero arena growth.
        func rewrite(device: UInt8) throws -> (rewrote: Bool, grown: Int) {
            let packet = mtsPacket(device: device)
            let data = SMF.file(tracks: [SMF.sysExTrack(packet: packet)])
            var budget = MemoryBudget(limit: 1 << 20)
            let (file, _) = try SMFParser().parse(data, budget: &budget)
            let routing = PortRouting.build(
                sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold
            )
            let prepared = try PreparedSong.build(
                file: file, mode: .single(0), routing: routing, standards: [.gm1],
                budget: &budget
            )
            var arena = file.arena
            let before = arena.count
            let streams = try SongPreparer.buildStreams(
                prepared: prepared, routing: routing, arena: &arena, budget: &budget
            )
            var saw = false
            var idIsAllCall = false
            for event in streams[0] {
                if case .sysEx(_, let decoded, let handle) = event.input,
                    case .mtsPassthrough(_) = decoded
                {
                    saw = true
                    idIsAllCall = Array(arena[handle.slice])[2] == 0x7F
                }
            }
            #expect(saw)
            return (idIsAllCall, arena.count - before)
        }
        let foreign = try rewrite(device: 0x10)
        #expect(foreign.rewrote)
        #expect(foreign.grown == 12)  // exactly one rewrite append
        let allCall = try rewrite(device: 0x7F)
        #expect(allCall.rewrote)
        #expect(allCall.grown == 0)  // 7F originals reuse the handle
    }

    @Test func mtsOfflineExportRetunes() async throws {
        // Offline path (renderOffline → exporter → FluidSynth): control at
        // C4, both All-Call and rewritten 0x10 at +50 cents (≈ ×1.0293).
        func export(device: UInt8?) async throws -> Double {
            let engine = makeEngine()
            let url: URL
            if let device {
                url = try writeTemp(
                    SMF.file(tracks: [SMF.sysExTrack(packet: mtsPacket(device: device))]),
                    name: "mts")
            } else {
                url = try writeTemp(SMF.file(tracks: [SMF.track(noteLength: 960)]), name: "plain")
            }
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("e19-mts-\(UInt64.random(in: 0...UInt64.max)).wav")
            defer { try? FileManager.default.removeItem(at: out) }
            try await engine.renderOffline(
                url: url, loadOptions: LoadOptions(), to: out,
                exportOptions: ExportOptions(format: .pcm16, overwrite: true)
            )
            return mtsFundamental(try wavMono16(out))
        }
        let plain = try await export(device: nil)
        let allCall = try await export(device: 0x7F)
        let foreign = try await export(device: 0x10)
        print("MTS offline: plain=\(plain)Hz 7F=\(allCall)Hz 10=\(foreign)Hz")
        #expect(plain / 261.63 > 0.99 && plain / 261.63 < 1.01)
        #expect(allCall / plain > 1.02 && allCall / plain < 1.04)
        #expect(foreign / plain > 1.02 && foreign / plain < 1.04)
    }

    @Test func mtsRealtimePlayRetunes() async throws {
        // Realtime path (load → play → pumps → tap): a 0x10 packet retunes
        // the tap mix, proving live delivery + rewrite together.
        // Measure a full tap buffer after the attack with no concurrent writer.
        let engine = makeEngine()
        let url = try writeTemp(
            SMF.file(tracks: [SMF.sysExTrack(packet: mtsPacket(device: 0x10), noteLength: 2880)]),
            name: "mtslive")
        try await pumpUntilDone(engine) { try await engine.load(url: url) }
        let tap = await engine.realtimePCMTap()
        try await pumpUntilDone(engine) { try await engine.play() }
        let blocks = 16  // 12 warm-up blocks + the 4 that fill the window
        let before = tap.totalWritten
        for _ in 0..<blocks { engine.testHooks.pump(frames: 4096) }
        // Exact advance: the transport played every pumped block, so no
        // end/unload flatline (clearTap) hides inside the window.
        #expect(tap.totalWritten - before == blocks * 4096)
        var window: [Float] = []
        tap.readLatest(&window, count: 16384)
        let peak = mtsFundamental(window)
        print("MTS realtime 0x10: tap peak=\(peak)Hz")
        #expect(peak / 261.63 > 1.02 && peak / 261.63 < 1.04)

        // Loading a second song with the same SoundFont stack used to reuse
        // bank 0/program 0's retuned key. The new song must sound at C4.
        let plain = try writeTemp(
            SMF.file(tracks: [SMF.track(noteLength: 2880)]), name: "after-mts")
        try await pumpUntilDone(engine) { try await engine.load(url: plain) }
        try await pumpUntilDone(engine) { try await engine.play() }
        let afterBase = tap.totalWritten
        for _ in 0..<blocks { engine.testHooks.pump(frames: 4096) }
        #expect(tap.totalWritten - afterBase == blocks * 4096)
        tap.readLatest(&window, count: 16384)
        let after = mtsFundamental(window)
        print("MTS realtime reload: tap peak=\(after)Hz")
        #expect(after / 261.63 > 0.99 && after / 261.63 < 1.01)
    }

    // MARK: - R3: entry budget (E01)

    @Test func tinyBudgetRefusesAtEntry() async throws {
        // A ~300-byte file against a 64-byte budget: the entry pre-check
        // throws limitExceeded before any parse structure is allocated.
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "entry")
        do {
            _ = try await MIDIPlayerEngine.prepare(
                url: url, options: LoadOptions(), selection: .automatic,
                lockedStandard: nil, generation: 1,
                profile: SoundFontProfile(defaultStack: [e19GUPath]),
                liveBackends: nil, liveIDs: nil, liveStacks: nil,
                liveCatalogs: nil, liveDLS: nil,
                budgetLimit: 64
            )
            Issue.record("expected limitExceeded")
        } catch EngineError.limitExceeded {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    // MARK: - R3: encoding metadata (E04)

    @Test func encodingNameAndDiagnostic() async throws {
        // Auto UTF-8 (locale-proof: strict gate), auto Big5 / Shift-JIS
        // (long genuine text — statistics dominate the detector), and a
        // forced override. encodingName is always set; the .encodingDetected
        // diagnostic is retained on the song (previously dropped).
        struct Case {
            var name: String
            var texts: [[UInt8]]
            var forced: String.Encoding?
            var want: String
        }
        func bytes(_ string: String, _ encoding: String.Encoding) throws -> [UInt8] {
            guard let data = string.data(using: encoding, allowLossyConversion: false) else {
                throw NSError(domain: "enc", code: 1)
            }
            return [UInt8](data)
        }
        let big5 = EncodingDetector.cjkBig5
        let cases: [Case] = [
            Case(
                name: "utf8", texts: [Array("Hello 世界 🎵".utf8)], forced: nil,
                want: "UTF-8"
            ),
            Case(
                name: "big5",
                texts: [try bytes(String(repeating: "繁體中文測試歌詞", count: 6), big5)],
                forced: nil, want: "Big5"
            ),
            Case(
                name: "sjis",
                texts: [
                    try bytes(
                        String(repeating: "こんにちは世界テスト", count: 4), .shiftJIS
                    )
                ],
                forced: nil, want: "Shift-JIS"
            ),
            Case(
                name: "forced", texts: [Array("Hello 世界".utf8)],
                forced: String.Encoding.shiftJIS, want: "Shift-JIS"
            ),
        ]
        for c in cases {
            let engine = makeEngine()
            let pump = PumpDriver(engine)
            let url = try writeTemp(
                SMF.file(tracks: [SMF.lyricTrack(texts: c.texts)]), name: "enc-\(c.name)"
            )
            var options = LoadOptions()
            options.forcedEncoding = c.forced
            try await engine.load(url: url, options: options)
            await pump.stop()
            let metadata = await engine.currentSongMetadata()
            #expect(metadata?.encodingName == c.want, "\(c.name)")
            let summary = await engine.diagnosticsSummary()
            #expect(
                summary.diagnostics.contains(where: { $0.code == .encodingDetected }),
                "\(c.name)"
            )
        }
    }

    // MARK: - R3: backend switch + reuse gate (E10a/E19d)

    @Test func setBackendReroutesForNewCapacity() async throws {
        // Two-port song on FluidSynth (4 ports, no fold) → AU (1 port:
        // port 1 folds, exactly one .portFolded) → back to FluidSynth (no
        // second fold). Then both voices must sound through the folded
        // routing (stale routing would drop port 1 at the 1-port backend).
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let b0: [UInt8] =
            SMF.portMeta(0) + SMF.vlq(0) + [0x90, 60, 90] + SMF.vlq(19200)
            + [0x80, 60, 0] + SMF.vlq(0) + [0xFF, 0x2F, 0x00]
        let b1: [UInt8] =
            SMF.portMeta(1) + SMF.vlq(0) + [0x90, 64, 90] + SMF.vlq(19200)
            + [0x80, 64, 0] + SMF.vlq(0) + [0xFF, 0x2F, 0x00]
        // 20 s voices: the release pump outruns 1 s songs, and post-P0 ended
        // detection is reliable — the seeks below need a genuinely live song.
        let url = try writeTemp(SMF.file(tracks: [b0, b1]), name: "twoport")
        try await engine.load(url: url)
        func folds() async -> Int {
            let summary = await engine.diagnosticsSummary()
            return summary.diagnostics.filter({ $0.code == .portFolded }).count
        }
        #expect(await folds() == 0)
        try await engine.setBackend(.fixed(.audiounit))
        #expect(await folds() == 1)
        try await engine.play()
        #expect(await engine.currentState() == .playing)
        // Both voices through the 1-port backend (C4 + E4 chord).
        let tap = await engine.realtimePCMTap()
        var spins = 0
        while tap.totalWritten < 24000 && spins < 150 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            spins += 1
        }
        #expect(tap.totalWritten >= 24000)
        var window: [Float] = []
        tap.readLatest(&window, count: 16384)
        let e60 = bandEnergy(window, freq: 261.63)
        let e64 = bandEnergy(window, freq: 329.63)
        print("setBackend fold: E4/C4 = \(e64 / max(e60, 1e-9))")
        #expect(e60 > 0)
        #expect(e64 / max(e60, 1e-9) > 0.3)
        try await engine.setBackend(.fixed(.fluidsynth))
        #expect(await folds() == 1)  // re-routed to 4 ports: no new fold
        try await engine.seek(to: 0.1)  // chase coherent under new routing
        #expect(await engine.currentState() == .playing)
    }

    @Test func orphanCompletionsDoNotDesyncBackendSwitch() async throws {
        // AudioEngine posts pause/play from notification threads and never
        // reads their completions. The actor must pair every await with its
        // own command, or the handoff commits early and playback goes silent.
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let body: [UInt8] =
            SMF.vlq(0) + [0x90, 60, 90] + SMF.vlq(19200)
            + [0x80, 60, 0] + SMF.vlq(0) + [0xFF, 0x2F, 0x00]
        let url = try writeTemp(SMF.file(tracks: [body]), name: "orphan")
        try await engine.load(url: url)
        try await engine.play()
        engine.testHooks.postOrphanCommands(count: 6)
        try await engine.setBackend(.fixed(.audiounit))
        try await engine.setBackend(.fixed(.fluidsynth))
        #expect(await engine.currentState() == .playing)
        // All six orphans were skipped, none mistaken for a command's own.
        #expect(await engine.testHooks.staleCompletionsDiscardedCount() == 6)
        let tap = await engine.realtimePCMTap()
        var spins = 0
        let start = tap.totalWritten
        while tap.totalWritten < start + 24000 && spins < 150 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            spins += 1
        }
        var window: [Float] = []
        tap.readLatest(&window, count: 16384)
        #expect(bandEnergy(window, freq: 261.63) > 0)
    }

    @Test func configurationChangeReconnectsAfterDeviceLoss() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "reconnect")
        try await engine.load(url: url)
        try await engine.play()
        await engine.testHooks.simulateDeviceLoss()
        #expect(await engine.currentState() == .failed(.audioDeviceUnavailable))
        // A later successful rebuild is the device coming back: no manual
        // retry needed, commands work again and the song waits paused.
        await engine.testHooks.simulateConfigurationChange()
        #expect(await engine.currentState() == .paused)
        try await engine.play()
        #expect(await engine.currentState() == .playing)
    }

    @Test func applyFluidSynthOptionsHotSwapsLiveFluidSynth() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        #expect(await engine.currentFluidSynthOptions() == .default)
        let url = try writeTemp(SMF.file(tracks: [SMF.track(noteLength: 480)]), name: "fluidopts")
        let prepared = try await MIDIPlayerEngine.prepare(
            url: url, options: LoadOptions(), selection: .fixed(.fluidsynth),
            lockedStandard: nil, generation: 1,
            profile: SoundFontProfile(defaultStack: [e19GUPath]),
            liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil,
            fluidOptions: .native
        )
        let enrichment = prepared.telemetryEnrichment()
        #expect(enrichment.count == 1)
        var probe = ChannelTelemetry(
            backend: 0, port: 0, channel: 0, program: 0,
            bankMSB: 0, bankLSB: 0, isDrum: false, activeMaskLo: 0, activeMaskHi: 0
        )
        probe.appliedSource = PresetSourceID(rawValue: 1)
        #expect(enrichment[0].origin(for: probe) == nil)

        var options = LoadOptions()
        options.backend = .fixed(.fluidsynth)
        try await engine.load(url: url, options: options)
        let initialBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(initialBackend.options == .default)
        #expect(initialBackend.proFXEnabled)
        #expect(initialBackend.generalUserMappingEnabled)

        try await engine.applyFluidSynthOptions(.native)
        #expect(await engine.currentFluidSynthOptions() == .native)
        let nativeBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(!nativeBackend.proFXEnabled)
        #expect(!nativeBackend.generalUserMappingEnabled)

        let proFXOnly = FluidSynthOptions(proFXEnabled: true, generalUserMappingEnabled: false)
        try await engine.applyFluidSynthOptions(proFXOnly)
        #expect(await engine.currentFluidSynthOptions() == proFXOnly)
        let proFXBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(proFXBackend.proFXEnabled)
        #expect(!proFXBackend.generalUserMappingEnabled)

        let guOnly = FluidSynthOptions(proFXEnabled: false, generalUserMappingEnabled: true)
        try await engine.applyFluidSynthOptions(guOnly)
        #expect(await engine.currentFluidSynthOptions() == guOnly)
        let guBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(!guBackend.proFXEnabled)
        #expect(guBackend.generalUserMappingEnabled)

        // 一般 / 高音質 rebuilds the same way (the interpolator is fixed at
        // note-on, so a live song needs a fresh instance).
        let highQuality = FluidSynthOptions(quality: .high)
        try await engine.applyFluidSynthOptions(highQuality)
        #expect(await engine.currentFluidSynthOptions() == highQuality)
        let highBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(highBackend.options.quality == .high)

        try await engine.applyFluidSynthOptions(.default)
        #expect(await engine.currentFluidSynthOptions() == .default)
        let restoredBackend = try #require(await engine.liveFirstBackend() as? FluidSynthBackend)
        #expect(restoredBackend.proFXEnabled)
        #expect(restoredBackend.generalUserMappingEnabled)
        #expect(restoredBackend.options.quality == .normal)
    }

    @Test func fluidReuseGateMatrix() {
        // Narrow-gate decision matrix (E19d): exact backend/stack/DLS
        // match reuses; any DLS presence/bytes difference forces fresh.
        let cats: [PresetSourceID: PresetCatalog] = [
            PresetSourceID(rawValue: 1): PresetCatalog(entries: [])
        ]
        let dlsA = Data([1, 2, 3])
        let dlsB = Data([1, 2, 4])
        func gate(
            target: BackendID = .fluidsynth, liveIDs: [BackendID]? = [.fluidsynth],
            liveStacks: [String]? = ["a"], liveCatalogs: [PresetSourceID: PresetCatalog]? = cats,
            liveDLS: Data? = nil, wanted: [String] = ["a"], candidateDLS: Data? = nil,
            livePinned: Set<FluidPresetKey>? = nil,
            required: Set<FluidPresetKey>? = nil,
            liveFluidOptions: FluidSynthOptions? = nil,
            wantedFluidOptions: FluidSynthOptions = .default
        ) -> Bool {
            SongPreparer.shouldReuseFluid(
                target: target, liveIDs: liveIDs, liveStacks: liveStacks,
                liveCatalogs: liveCatalogs, liveDLS: liveDLS, wanted: wanted,
                candidateDLS: candidateDLS, liveDynamicPinned: livePinned,
                requiredPresets: required,
                liveFluidOptions: liveFluidOptions,
                wantedFluidOptions: wantedFluidOptions
            )
        }
        #expect(gate())  // exact match, no DLS either side
        #expect(gate(liveDLS: dlsA, candidateDLS: dlsA))  // identical DLS
        #expect(!gate(liveDLS: nil, candidateDLS: dlsA))  // DLS appears
        #expect(!gate(liveDLS: dlsA, candidateDLS: nil))  // DLS disappears
        #expect(!gate(liveDLS: dlsA, candidateDLS: dlsB))  // DLS differs
        #expect(!gate(liveStacks: ["b"]))  // stack differs
        #expect(!gate(liveIDs: [.ymf262]))  // backend differs
        #expect(!gate(liveIDs: nil, liveStacks: nil, liveCatalogs: nil))  // no live song
        #expect(!gate(target: .ymf262))  // non-fluid target
        // FluidSynth options gate: proFX and generalUserMapping must both match.
        let proFXOnly = FluidSynthOptions(proFXEnabled: true, generalUserMappingEnabled: false)
        let guOnly = FluidSynthOptions(proFXEnabled: false, generalUserMappingEnabled: true)
        let bothOn = FluidSynthOptions(proFXEnabled: true, generalUserMappingEnabled: true)
        #expect(gate(liveFluidOptions: .native, wantedFluidOptions: .native))
        #expect(gate(liveFluidOptions: proFXOnly, wantedFluidOptions: proFXOnly))
        #expect(gate(liveFluidOptions: guOnly, wantedFluidOptions: guOnly))
        #expect(gate(liveFluidOptions: bothOn, wantedFluidOptions: bothOn))
        #expect(!gate(liveFluidOptions: .native, wantedFluidOptions: proFXOnly))
        #expect(!gate(liveFluidOptions: .native, wantedFluidOptions: guOnly))
        #expect(!gate(liveFluidOptions: proFXOnly, wantedFluidOptions: guOnly))
        #expect(!gate(liveFluidOptions: bothOn, wantedFluidOptions: proFXOnly))
        #expect(!gate(liveFluidOptions: bothOn, wantedFluidOptions: guOnly))
        #expect(gate(liveFluidOptions: nil, wantedFluidOptions: bothOn))  // no live options recorded
        // §5 coverage gate: a dynamic live synth is reusable only when every
        // preset the new song needs is already pinned.
        let k = FluidPresetKey(sourceRaw: 1, bank: 0, program: 40)
        #expect(!gate(livePinned: [], required: [k]))
        #expect(gate(livePinned: [k], required: [k]))
        #expect(gate(livePinned: [k], required: []))
        #expect(!gate(livePinned: [k], required: nil))  // dynamic: proof required
        #expect(gate(livePinned: nil, required: [k]))  // static: structural only
    }
    @Test func type2SegmentsKeepOwnStandards() async throws {
        // E11b: seg1 = MT32 verdict (DT1 data, NO reset) + note + full bend;
        // seg2 = plain GM. Concatenate export: seg1 must bend an octave
        // (MT32 PBS ±12 via its own initial table), seg2 plain C4. Under the
        // old last-wins merge both played GM (bend = whole step).
        var dt1: [UInt8] = [0xF0, 0x41, 0x10, 0x16, 0x12, 0x03, 0x00, 0x00, 0x01, 0x02]
        dt1.append(SysExDecoder.rolandChecksum(of: dt1[5...]))
        dt1.append(0xF7)
        // Channel 1 (0-based): MT32 factory map leaves MIDI ch 1 silent like hardware.
        let seg1 = SMF.bendTrack(dt1: dt1, bendTick: 10, bendValue: 16383, channel: 1)
        let url = try writeTemp(
            SMF.file(tracks: [seg1, SMF.track(noteLength: 960)], format: 2),
            name: "type2std"
        )
        let engine = makeEngine()
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("e19-type2-\(UInt64.random(in: 0...UInt64.max)).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        var options = LoadOptions()
        options.backend = .fixed(.fluidsynth)
        options.sequenceMode = .concatenate
        try await engine.renderOffline(
            url: url, loadOptions: options, to: out,
            exportOptions: ExportOptions(format: .pcm16, overwrite: true)
        )
        // seg1 bent sustain [0.3, 0.8]s: octave (523) iff MT32 table applied.
        let bent = try wavMonoWindow(out, fromSample: 14400, count: 16384)
        let bentPeak = mtsFundamental(bent, lo: 200, hi: 600)
        // seg2 sustain [1.3, 1.8]s: plain C4 control.
        let plainSeg = try wavMonoWindow(out, fromSample: 62400, count: 16384)
        let plainPeak = mtsFundamental(plainSeg)
        print("type2: seg1bent=\(bentPeak)Hz seg2=\(plainPeak)Hz")
        #expect(bentPeak / 523.25 > 0.97 && bentPeak / 523.25 < 1.03)
        #expect(plainPeak / 261.63 > 0.97 && plainPeak / 261.63 < 1.03)
    }
    @Test func standardOverrideReachesLoopFolds() async throws {
        // E12c: XG song (SFX bank 64 + program 32 setup outside a tight
        // 0.5 s loop). Without override the folds keep chasing SFX (GeneralUser
        // bank 1, program 122); after a GM1 override the folds
        // must chase Acoustic Bass (bank ignored). Steady-state timbre well
        // after several folds distinguishes them (timing-insensitive).
        func songURL() throws -> URL {
            let xg: [UInt8] = [0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x01, 0xF7]
            let xgr: [UInt8] = [0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
            var body: [UInt8] = []
            // Real XG reset first: locks take effect through resets (E09 keeps
            // the locked profile across them; bank mapping follows active).
            body += SMF.vlq(0) + [0xF0] + SMF.vlq(UInt32(xgr.count)) + xgr
            body += SMF.vlq(0) + [0xF0] + SMF.vlq(UInt32(xg.count)) + xg
            body += SMF.vlq(0) + [0xB0, 0, 64]
            body += SMF.vlq(0) + [0xC0, 32]
            body += SMF.vlq(480) + [0xFF, 0x06] + SMF.vlq(9) + Array("LoopStart".utf8)
            body += SMF.vlq(0) + [0x90, 60, 90]
            body += SMF.vlq(240) + [0x80, 60, 0]
            body += SMF.vlq(240) + [0xFF, 0x06] + SMF.vlq(7) + Array("LoopEnd".utf8)
            body += SMF.vlq(0) + [0xFF, 0x2F, 0x00]
            return try writeTemp(SMF.file(tracks: [body]), name: "xgloop")
        }
        func steadyCentroid(overrideTo gm1: Bool) async throws -> Double {
            let engine = makeEngine()
            let pump = PumpDriver(engine)
            defer { await pump.stop() }
            var options = LoadOptions()
            options.loopMode = .infinite
            // This test compares two GeneralUser presets with a faster-than-live pump.
            try await engine.setBackend(.fixed(.fluidsynth))
            try await engine.load(url: songURL(), options: options)
            try await engine.play()
            try? await Task.sleep(nanoseconds: 700_000_000)
            if gm1 {
                try await engine.setStandardOverride(.gm1)
            }
            // Several folds in: the loop-start chase owns the bank state.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // The loop is 0.5 s with a silent half and the tap holds only
            // ~0.34 s: a single read can land in the silence (Release pumps
            // ~90x realtime, so the phase is arbitrary). Keep the loudest of
            // several reads so the timbre is judged on a sounding window.
            let tap = await engine.realtimePCMTap()
            var window: [Float] = []
            var best: [Float] = []
            var bestPeak: Float = 0
            for _ in 0..<20 {
                tap.readLatest(&window, count: 16384)
                let peak = window.reduce(Float(0)) { max($0, abs($1)) }
                if peak > bestPeak {
                    bestPeak = peak
                    best = window
                }
                try? await Task.sleep(nanoseconds: 17_000_000)
            }
            guard !best.isEmpty else { return 0 }  // silent: caller's `> 0` check fails
            return centroid(best)
        }
        let sfx = try await steadyCentroid(overrideTo: false)
        let bass = try await steadyCentroid(overrideTo: true)
        print("override-fold: sfx=\(sfx)Hz bass=\(bass)Hz")
        #expect(sfx > 0 && bass > 0)  // both runs audible
        let ratio = max(sfx, bass) / min(sfx, bass)
        #expect(ratio > 1.3)  // SFX vs bass timbres differ decisively
    }
    @Test func loopChaseFollowsOverrideContent() async throws {
        // E12c content pin: the same loop-start chase selects GeneralUser SFX
        // (XG bank 64 → bank 1, program 120) under XG and Acoustic Piano (bank ignored)
        // under a GM1 lock. Locks take effect through resets (the XG reset
        // heads the prefix); bank mapping follows the active profile.
        let xgr: [UInt8] = [0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
        let xg: [UInt8] = [0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x01, 0xF7]
        var body: [UInt8] = []
        body += SMF.vlq(0) + [0xF0] + SMF.vlq(UInt32(xgr.count)) + xgr
        body += SMF.vlq(0) + [0xF0] + SMF.vlq(UInt32(xg.count)) + xg
        body += SMF.vlq(0) + [0xB0, 0, 64]
        body += SMF.vlq(0) + [0xC0, 0]
        body += SMF.vlq(480) + [0xFF, 0x06] + SMF.vlq(9) + Array("LoopStart".utf8)
        body += SMF.vlq(0) + [0x90, 60, 90]
        body += SMF.vlq(240) + [0x80, 60, 0]
        body += SMF.vlq(240) + [0xFF, 0x06] + SMF.vlq(7) + Array("LoopEnd".utf8)
        body += SMF.vlq(0) + [0xFF, 0x2F, 0x00]
        let url = try writeTemp(SMF.file(tracks: [body]), name: "xgchase")
        func chaseSelections(locked: MIDIStandard?) async throws -> String {
            let song = try await MIDIPlayerEngine.prepare(
                url: url, options: LoadOptions(), selection: .fixed(.fluidsynth),
                lockedStandard: locked, generation: 1,
                profile: SoundFontProfile(defaultStack: [e19GUPath]),
                liveBackends: nil, liveIDs: nil, liveStacks: nil,
                liveCatalogs: nil, liveDLS: nil,
                fluidOptions: FluidSynthOptions(generalUserMappingEnabled: true)
            )
            var out: [String] = []
            // Channel 0 only: never-selected channels now chase their default
            // preset too (a backward fold must undo a later Program Change).
            for event in song.loopApplies[0][0].events where event.channel == 0 {
                if case .selectPreset(_, let bank, let program) = event.event {
                    out.append("\(bank):\(program)")
                }
            }
            return out.joined(separator: ",")
        }
        #expect(try await chaseSelections(locked: nil) == "1:120")
        #expect(try await chaseSelections(locked: .gm1) == "0:0")
    }
    @Test func loopChaseRestoresDefaultPresetOnNeverSelectedChannels() async throws {
        // Loop-start target has no Program Change on ch1/ch10: the fold must
        // return them to the default preset (GM bank 0 prog 0; drums kit 128:0),
        // while ch0 (which did select) keeps its own. CC121/CC123 never ride along.
        var body: [UInt8] = []
        body += SMF.vlq(0) + [0xC0, 40]
        body += SMF.vlq(480) + [0xFF, 0x06] + SMF.vlq(9) + Array("LoopStart".utf8)
        body += SMF.vlq(0) + [0xC1, 33]  // later part: ch1 -> program 33
        body += SMF.vlq(0) + [0x99, 36, 90]
        body += SMF.vlq(240) + [0x89, 36, 0]
        body += SMF.vlq(240) + [0xFF, 0x06] + SMF.vlq(7) + Array("LoopEnd".utf8)
        body += SMF.vlq(0) + [0xFF, 0x2F, 0x00]
        let url = try writeTemp(SMF.file(tracks: [body]), name: "defaultchase")
        let song = try await MIDIPlayerEngine.prepare(
            url: url, options: LoadOptions(), selection: .automatic,
            lockedStandard: nil, generation: 1,
            profile: SoundFontProfile(defaultStack: [e19GUPath]),
            liveBackends: nil, liveIDs: nil, liveStacks: nil,
            liveCatalogs: nil, liveDLS: nil,
            fluidOptions: FluidSynthOptions(proFXEnabled: true)
        )
        let events = song.loopApplies[0][0].events
        func selection(_ channel: UInt8) -> String? {
            for event in events where event.channel == channel {
                if case .selectPreset(_, let bank, let program) = event.event {
                    return "\(bank):\(program)"
                }
            }
            return nil
        }
        #expect(selection(0) == "0:40")
        #expect(selection(1) == "0:0")
        #expect(selection(9) == "128:0")
        #expect(
            !events.contains(where: {
                if case .controlChange(let controller, _) = $0.event {
                    return (120...127).contains(controller)
                }
                return false
            }))
        // Clear any key edits made inside the loop before restoring its initial kit.
        #expect(song.loopApplies[0][0].calls.filter { $0 == .clearDrumKeyParameters(port: 0) }.count == 1)
    }
    @Test func loopFoldRewritesMTSTablesOnlyWhenLoopBodyHasMTS() async throws {
        // P2-4 (f)：Loop 內沒有 MTS 時折回前後調律表相同，不重寫（寫表在 FluidSynth 會配置）；
        // Loop 內有 MTS 時必須把折回點的調律表寫回去（同一份 calls 先於 events 執行）。
        let mts: [UInt8] = [0x7F, 0x7F, 0x08, 0x02, 0x00, 0x01, 0x3C, 0x3C, 0x40, 0x00]
        func loopCalls(mtsBeforeLoop: Bool, name: String) async throws -> [Double]? {
            var result: [[Double]] = []
            var body: [UInt8] = []
            body += SMF.vlq(0) + [0xC0, 40]
            if mtsBeforeLoop { body += SMF.vlq(0) + [0xF0, UInt8(mts.count + 1)] + mts + [0xF7] }
            body += SMF.vlq(480) + [0xFF, 0x06] + SMF.vlq(9) + Array("LoopStart".utf8)
            if !mtsBeforeLoop { body += SMF.vlq(0) + [0xF0, UInt8(mts.count + 1)] + mts + [0xF7] }
            body += SMF.vlq(0) + [0x90, 60, 90]
            body += SMF.vlq(240) + [0x80, 60, 0]
            body += SMF.vlq(240) + [0xFF, 0x06] + SMF.vlq(7) + Array("LoopEnd".utf8)
            body += SMF.vlq(0) + [0xFF, 0x2F, 0x00]
            let url = try writeTemp(SMF.file(tracks: [body]), name: name)
            let song = try await MIDIPlayerEngine.prepare(
                url: url, options: LoadOptions(), selection: .automatic,
                lockedStandard: nil, generation: 1,
                profile: SoundFontProfile(defaultStack: [e19GUPath]),
                liveBackends: nil, liveIDs: nil, liveStacks: nil,
                liveCatalogs: nil, liveDLS: nil
            )
            for call in song.loopApplies[0][0].calls {
                if case .setTuningTable(_, _, _, let cents) = call { result.append(cents) }
            }
            return result.count == 1 ? result[0] : (result.isEmpty ? nil : [])
        }
        // Loop 外（開頭）才有 MTS：折回前後相同，不重寫。
        #expect(try await loopCalls(mtsBeforeLoop: true, name: "mtsout") == nil)
        // Loop 內有 MTS：折回點（Loop 開頭）寫回十二平均律的 0/0 表。
        let inside = try await loopCalls(mtsBeforeLoop: false, name: "mtsin")
        #expect(inside?[60] == 6000)
    }
    @Test func dlsSongThenPlainDoesNotLeakDLS() async throws {
        // E19d E2E: song A (RMI + 440 Hz sine DLS on program 0) then song B
        // (plain MIDI). B must build a FRESH synth (piano C4); reusing A's
        // synth would leak the memory DLS (B hears sine). The control leg
        // (A hears sine) proves the DLS actually loaded — without it a
        // broken fixture would false-pass.
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let dls = e19MinimalDLS()
        // The note loops and loop mode is on, so the fast pump can never
        // render past it: the tap ring always holds the sustained note
        // whenever it is read. (A finite note raced the pump; reads
        // sometimes landed on the post-note silence and the frequency
        // estimate drifted. Detection alone does not fold — `.infinite`
        // is required.)
        func loopedNote() -> Data {
            var body: [UInt8] = []
            body += SMF.vlq(0) + [0xFF, 0x06] + SMF.vlq(9) + Array("LoopStart".utf8)
            body += SMF.vlq(0) + [0x90, 60, 90]
            body += SMF.vlq(480) + [0x80, 60, 0]
            body += SMF.vlq(0) + [0xFF, 0x06] + SMF.vlq(7) + Array("LoopEnd".utf8)
            body += SMF.vlq(480)  // postlude: EOT after LoopEnd (same-tick EOT disarms the fold)
            body += SMF.vlq(0) + [0xFF, 0x2F, 0x00]
            return SMF.file(tracks: [body])
        }
        let urlA = try writeTemp(e19RMI(smf: loopedNote(), dls: dls), name: "dlsa")
        let urlB = try writeTemp(loopedNote(), name: "dlsb")
        func tapPeak() async throws -> Double {
            let tap = await engine.realtimePCMTap()
            let base = tap.totalWritten
            var spins = 0
            while tap.totalWritten - base < 40000 && spins < 150 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                spins += 1
            }
            var window: [Float] = []
            tap.readLatest(&window, count: 16384)
            return mtsFundamental(window, lo: 200, hi: 600)
        }
        try await engine.load(url: urlA)
        try await engine.setLoopMode(.infinite)  // loop playback is opt-in (default .off)
        try await engine.play()
        let sine = try await tapPeak()
        print("dls-leak: songA=\(sine)Hz")
        #expect(sine / 440.0 > 0.97 && sine / 440.0 < 1.03)
        try await engine.load(url: urlB)  // must NOT reuse A's DLS synth
        try await engine.setLoopMode(.infinite)
        #expect(await engine.currentState() == .ready)
        try await engine.play()
        let piano = try await tapPeak()
        print("dls-leak: songB=\(piano)Hz")
        #expect(piano / 261.63 > 0.97 && piano / 261.63 < 1.03)
    }

    // MARK: - R3: sleep/device sync (E17)

    @Test func sleepPausesPlaybackAndPublishes() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "sleep")
        try await engine.load(url: url)
        try await engine.play()
        #expect(await engine.currentState() == .playing)
        await engine.testHooks.simulateSleep()
        #expect(await engine.currentState() == .paused)
        // The buffered newest state change is the pause (published async).
        try? await Task.sleep(nanoseconds: 200_000_000)
        let stream = await engine.stateChangesStream()
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first?.payload == .paused)
        let summary = await engine.diagnosticsSummary()
        #expect(summary.diagnostics.contains(where: { $0.code == .audioSessionInterrupted }))
        await engine.testHooks.simulateWake()
        #expect(await engine.currentState() == .paused)  // wake stays paused
    }

    @Test func deviceDownCommandsFailFast() async throws {
        // No-callback commands resolve deterministically (error), never by
        // stalling out timeouts: three commands must all throw in well
        // under one timeout quantum.
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "down")
        try await engine.load(url: url)
        try await engine.play()
        await engine.testHooks.simulateDeviceLoss()
        #expect(await engine.currentState() == .failed(.audioDeviceUnavailable))
        let start = Date()
        do {
            try await engine.play()
            Issue.record("play must throw while down")
        } catch let error as EngineError {
            #expect(error == .audioDeviceUnavailable)
        }
        do {
            try await engine.seek(to: 0.1)
            Issue.record("seek must throw while down")
        } catch let error as EngineError {
            #expect(error == .audioDeviceUnavailable)
        }
        do {
            try await engine.setTempoScale(1.5)
            Issue.record("setTempoScale must throw while down")
        } catch let error as EngineError {
            #expect(error == .audioDeviceUnavailable)
        }
        #expect(Date().timeIntervalSince(start) < 4.0)
    }

    @Test func unloadWhileDownIsFast() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        let url = try writeTemp(SMF.file(tracks: [SMF.track()]), name: "undown")
        try await engine.load(url: url)
        await engine.testHooks.simulateDeviceLoss()
        let start = Date()
        await engine.unload()
        #expect(Date().timeIntervalSince(start) < 4.0)
        #expect(await engine.currentState() == .idle)
    }
    // MARK: - P0: a failed preset service never leaves the synth released

    /// Regression (architecture review P0 #2): the FluidSynth preset service
    /// releases slot 0 and re-acquires it; a failure in between used to be
    /// swallowed by `try?`, leaving the song playing on in silence. The engine
    /// must record a diagnostic and put the synth back: at once while the
    /// device is up, otherwise on the next device-back event.
    @Test func failedPresetServiceRestoresSynthAndRecordsDiagnostic() async throws {
        let engine = makeEngine()
        let pump = PumpDriver(engine)
        defer { await pump.stop() }
        // Long note (60 s at the default tempo) so the headless pump can
        // never reach the song end while this test measures; sampling waits
        // for the steady-state region (past the attack, where the second
        // harmonic can outweigh the fundamental and fool a peak pick).
        let url = try writeTemp(SMF.file(tracks: [SMF.track(noteLength: 57600)]), name: "svc")
        func pianoWindow() async throws -> [Float] {
            let tap = await engine.realtimePCMTap()
            let base = tap.totalWritten
            var spins = 0
            while tap.totalWritten - base < 140000 && spins < 600 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                spins += 1
            }
            var window: [Float] = []
            tap.readLatest(&window, count: 16384)
            return window
        }
        func assertPiano(_ window: [Float], _ label: String) {
            let peak = mtsFundamental(window, lo: 200, hi: 600)
            let pitch = mtsAutocorrPitch(window)
            let eFund = bandEnergy(window, freq: 261.63)
            let eOct = bandEnergy(window, freq: 523.25)
            print(
                "preset-service: \(label)=peak\(peak)Hz autocorr\(pitch)Hz "
                    + "E261=\(eFund) E523=\(eOct)")
            #expect(peak / 261.63 > 0.97 && peak / 261.63 < 1.03)
            #expect(pitch / 261.63 > 0.97 && pitch / 261.63 < 1.03)
            #expect(eFund > eOct)
        }
        try await engine.load(url: url)
        try await engine.play()
        assertPiano(try await pianoWindow(), "before")

        // Device up: the restore lands at once.
        await engine.testHooks.setPresetServiceFailure(true)
        try await engine.pause()
        await #expect(throws: EngineError.self) {
            try await engine.applyPendingPresetRequests()
        }
        let live = await engine.diagnosticsSummary()
        #expect(
            live.diagnostics.contains {
                $0.code == .presetServiceFailed && $0.message.contains("synth re-acquired")
            })
        try await engine.play()
        // Resume-from-pause continues the stream without retriggering the
        // sustained note; seek to the start so the restored synth is
        // measured on a fresh note-on instead of the decaying tail.
        try await engine.seek(to: 0)
        assertPiano(try await pianoWindow(), "after-restore")

        // Device down: the release itself is refused, so the restore is
        // deferred until the device reports back.
        await engine.testHooks.simulateDeviceLoss()
        await #expect(throws: EngineError.self) {
            try await engine.applyPendingPresetRequests()
        }
        let deferred = await engine.diagnosticsSummary()
        #expect(
            deferred.diagnostics.contains {
                $0.code == .presetServiceFailed && $0.message.contains("device is back")
            })
        await engine.testHooks.simulateConfigurationChange()
        try await engine.play()
        try await engine.seek(to: 0)
        assertPiano(try await pianoWindow(), "after-device-back")
    }
}

// MARK: - Minimal DLS + RMI fixtures (E19d; byte-identical to E16's packer)

private struct E19RIFF {
    var bytes: [UInt8] = []
    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(v & 255))
        bytes.append(UInt8(v >> 8))
    }
    mutating func u32(_ v: UInt32) {
        for i in 0..<4 { bytes.append(UInt8((v >> (i * 8)) & 255)) }
    }
    mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func tag(_ s: String) {
        precondition(s.utf8.count == 4)
        bytes += s.utf8
    }
    mutating func chunk(_ id: String, _ body: (inout E19RIFF) -> Void) {
        tag(id)
        var inner = E19RIFF()
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func list(_ type: String, _ body: (inout E19RIFF) -> Void) {
        tag("LIST")
        var inner = E19RIFF()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func riff(_ type: String, _ body: (inout E19RIFF) -> Void) {
        tag("RIFF")
        var inner = E19RIFF()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
    }
}

/// 1 sine instrument (bank 0 program 0, 440 Hz, 1 s one-shot).
private func e19MinimalDLS() -> Data {
    var b = E19RIFF()
    b.riff("DLS ") { root in
        root.chunk("colh") { $0.u32(1) }
        root.chunk("vers") {
            $0.u32(1)
            $0.u32(0)
        }
        root.chunk("ptbl") {
            $0.u32(8)
            $0.u32(1)
            $0.u32(0)
        }
        root.list("lins") { lins in
            lins.list("ins ") { ins in
                ins.chunk("insh") {
                    $0.u32(1)
                    $0.u32(0)
                    $0.u32(0)
                }
                ins.list("lrgn") { lrgn in
                    lrgn.list("rgn ") { rgn in
                        rgn.chunk("rgnh") {
                            $0.u16(0)
                            $0.u16(127)
                            $0.u16(0)
                            $0.u16(127)
                            $0.u16(0)
                            $0.u16(0)
                        }
                        rgn.chunk("wlnk") {
                            $0.u16(0)
                            $0.u16(0)
                            $0.u32(0)
                            $0.u32(0)
                        }
                        rgn.chunk("wsmp") {
                            $0.u32(20)
                            $0.u16(60)
                            $0.i16(0)
                            $0.i32(0)
                            $0.u32(0)
                            $0.u32(0)
                        }
                        rgn.list("lart") { lart in
                            lart.chunk("art1") {
                                $0.u32(8)
                                $0.u32(1)
                                $0.u16(0)
                                $0.u16(0)
                                $0.u16(1)
                                $0.u16(0)
                                $0.i32(0)
                            }
                        }
                    }
                }
            }
        }
        root.list("wvpl") { wvpl in
            wvpl.list("wave") { wave in
                wave.chunk("fmt ") {
                    $0.u16(1)
                    $0.u16(1)
                    $0.u32(44100)
                    $0.u32(44100 * 2)
                    $0.u16(2)
                    $0.u16(16)
                }
                wave.chunk("data") { data in
                    for i in 0..<44100 {
                        let v = sin(2 * Double.pi * 440 * Double(i) / 44100) * 0.8
                        data.i16(Int16((v * 32767).rounded()))
                    }
                }
            }
        }
    }
    return Data(b.bytes)
}

/// RIFF RMID: data chunk (SMF) + trailing nested-DLS chunk.
private func e19RMI(smf: Data, dls: Data) -> Data {
    var dataChunk: [UInt8] = Array("data".utf8) + SMF.le32(UInt32(smf.count)) + [UInt8](smf)
    if smf.count % 2 == 1 { dataChunk += [0] }
    let body: [UInt8] = Array("RMID".utf8) + dataChunk + [UInt8](dls)
    return Data(Array("RIFF".utf8) + SMF.le32(UInt32(body.count)) + body)
}

// MARK: - Test lock box (gated-load handshake + pump flag)

private final class LockIsolated<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        _value = value
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func setValue(_ newValue: T) {
        lock.lock()
        defer { lock.unlock() }
        _value = newValue
    }
}

@Suite struct TelemetryFinishTests {
    @Test func customPresetFollowsAppliedSourceOnly() {
        let custom = PresetSourceID(rawValue: 2)
        let info = TelemetryEnrichment(backendID: .fluidsynth, ports: [0], catalog: .init(),
                                       customFonts: [custom: "Custom.sf2"])
        var live = ChannelTelemetry(backend: 0, port: 0, channel: 0, program: 0,
                                    bankMSB: 1, bankLSB: 0, isDrum: false, activeMaskLo: 0, activeMaskHi: 0)
        #expect(info.origin(for: live) == nil)
        live.appliedSource = custom
        #expect(info.origin(for: live) == .soundFont("Custom.sf2"))
        live.appliedSource = .init(rawValue: 1)
        #expect(info.origin(for: live) == nil)
        live.appliedSource = FluidSynthBackend.memoryDLSSource
        #expect(info.origin(for: live) == .embeddedDLS)
        let mt = TelemetryEnrichment(backendID: .mt32, ports: [0], catalog: .init())
        #expect(mt.origin(for: live) == nil)
        live.customTimbre = true
        #expect(mt.origin(for: live) == .customTimbre)
    }

    /// Engine teardown finishes the telemetry streams so consumers'
    /// for-await loops terminate (previously they ran until process exit).
    @Test func streamsFinishWhenEngineDeallocates() async throws {
        var engine: MIDIPlayerEngine? = makeEngine()
        // Temporary force-unwrap: no strong reference may outlive this
        // line, or the engine would never deallocate below.
        let stream = await engine!.playbackPositionStream()
        let ended = LockIsolated(false)
        let consumer = Task {
            for await _ in stream {}
            ended.setValue(true)
        }
        engine = nil  // deinit hops to publisher.finish()
        for _ in 0..<100 where !ended.value {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ended.value)
        consumer.cancel()
    }
}
