// SPDX-License-Identifier: GPL-3.0-or-later
// E21: audio regression suite (§7.4, §9.2).
//
// Renders programmatic songs through the full production pipeline
// (SequencerEngine + CompatEngine + FluidSynthBackend + PortEffectsUnit +
// SoftLimiter via OfflineAudioExporter, GeneralUser-GS.sf2) and asserts
// RMS / peak / spectral-centroid TOLERANCES — never bit-exact compares, so
// FluidSynth upgrades and DSP retunes don't break the suite.
//
// Serialized: each test owns a private FluidSynth instance (single-threaded
// by contract), and serial execution keeps heavy renders out of each other.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// Shared E21 fixtures (internal by design — RealtimeZeroAllocTests reuses the
// tick math, GU stack loader, and programmatic song builder verbatim).

// ppq 24000 @120bpm @48kHz = exactly 1 frame per tick (E13 fixture convention).
private let e21TicksPerSecond: Double = 48000
func e21Tick(_ seconds: Double) -> UInt32 {
    UInt32((seconds * e21TicksPerSecond).rounded())
}
let e21GUPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

/// Programmatic song builder: scheduled stream + tracker scan list stay in
/// lockstep (voice events feed both; SysEx feeds the stream plus an epoch
/// marker for the scan, mirroring E19's buildStreams).
struct E21SongBuilder {
    var scheduled: [ScheduledEvent] = []
    var scan: [MergedEvent] = []
    var arena = PayloadArena()

    mutating func addVoice(
        tick: UInt32, kind: RawMIDIEvent.Kind, channel: UInt8, data1: UInt8, data2: UInt8 = 0,
        port: UInt8 = 0
    ) {
        let raw = RawMIDIEvent(
            tick: tick, kind: kind, channel: channel, port: port, data1: data1,
            data2: data2, payload: .inlineValue(value: 0, length: 0)
        )
        scheduled.append(ScheduledEvent(tick: tick, input: .voice(raw)))
        scan.append(MergedEvent(event: raw, track: 0, priority: 0))
    }

    mutating func addCC(
        tick: UInt32, channel: UInt8, controller: UInt8, value: UInt8, port: UInt8 = 0
    ) {
        addVoice(
            tick: tick, kind: .controlChange, channel: channel, data1: controller,
            data2: value, port: port
        )
    }

    mutating func addPC(tick: UInt32, channel: UInt8, program: UInt8, port: UInt8 = 0) {
        addVoice(
            tick: tick, kind: .programChange, channel: channel, data1: program, port: port
        )
    }

    mutating func addNote(
        tick: UInt32, channel: UInt8, key: UInt8, velocity: UInt8, lengthTicks: UInt32,
        port: UInt8 = 0
    ) {
        addVoice(
            tick: tick, kind: .noteOn, channel: channel, data1: key, data2: velocity,
            port: port
        )
        addVoice(
            tick: tick + lengthTicks, kind: .noteOff, channel: channel, data1: key,
            data2: 64, port: port
        )
    }

    mutating func addSysEx(tick: UInt32, port: UInt8, decoded: DecodedSysEx) {
        // E09 never dereferences handles (forwards only), so dummy bytes
        // suffice — same convention as CompatEngineTests.
        let slice = arena.append([0xF0, 0xF7] as [UInt8])
        scheduled.append(
            ScheduledEvent(
                tick: tick,
                input: .sysEx(port: port, decoded: decoded, handle: SysExHandle(slice: slice))
            ))
        let marker = RawMIDIEvent(
            tick: tick, kind: .sysEx, channel: 0, port: port, data1: 0, data2: 0,
            payload: .inlineValue(value: 0, length: 0)
        )
        scan.append(MergedEvent(event: marker, track: 0, priority: 0))
    }

    mutating func sortStreams() {
        scheduled.sort { $0.tick < $1.tick }
        scan.sort { $0.event.tick < $1.event.tick }
    }

    func buildPayload(
        endTick: UInt32, sourceStandards: [MIDIStandard], backend: FluidSynthBackend,
        catalog: PresetCatalog
    ) throws -> CommitSongPayload {
        let routing = PortRouting.build(
            sourcePortCount: sourceStandards.count, sourceStandards: sourceStandards,
            backends: [backend.supportedPortCount], policy: .fold
        )
        let tempoMap = TempoMap(events: [], division: .ppq(24000), endTick: endTick)
        let score = ScoreTimelineBuilder.build(
            events: [], tempoMap: tempoMap, routing: routing, standards: sourceStandards,
            arena: PayloadArena(), endTick: endTick
        )
        let segment = PreparedSegment(
            index: 0, events: [], endTick: endTick, tempoMap: tempoMap,
            loop: .disabled, loopDiagnostics: [], score: score,
            durationSeconds: tempoMap.durationSeconds, startSeconds: 0
        )
        let prepared = PreparedSong(
            segments: [segment], mode: .concatenate,
            totalSeconds: segment.durationSeconds
        )
        let empty = LoopApply(events: [], calls: [])
        let song = SequencerSong(
            prepared: prepared, streams: [scheduled], loopApplies: [[empty]],
            loopNeedsPacing: [false], lyrics: [[]]
        )
        var budget = MemoryBudget()
        let tracker = try ActiveNoteTracker.scan(
            events: scan, routing: routing, budget: &budget
        )
        let all: [MIDIStandard: PresetCatalog] = [
            .gm1: catalog, .gm2: catalog, .gs: catalog, .xg: catalog, .mt32: catalog,
        ]
        let engine = CompatEngine(
            profiles: sourceStandards.map {
                (standard: $0, caps: backend.capabilities, catalogs: all)
            })
        return CommitSongPayload(
            song: song, midiBackends: [backend], engines: [engine], tracker: tracker,
            router: routing
        )
    }
}

/// Fresh FluidSynth + GeneralUser stack (one per test; never shared).
func e21Fluid() throws -> (backend: FluidSynthBackend, catalog: PresetCatalog) {
    precondition(
        FileManager.default.fileExists(atPath: e21GUPath),
        "GeneralUser-GS.sf2 missing (S01 vendors it; fetch-deps.sh bug?)"
    )
    let backend = FluidSynthBackend()
    try backend.configure(sampleRate: 48_000)
    let catalogs = try backend.loadSoundFontStack([e21GUPath])
    return (backend, catalogs.values.first!)
}

/// Renders a payload to float32 WAV and decodes the stereo frames.
private func e21Render(_ payload: CommitSongPayload) throws -> (l: [Float], r: [Float]) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "e21-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("out.wav")
    try OfflineAudioExporter.export(
        payload: payload, to: url, options: ExportOptions(format: .float32)
    )
    return try e21DecodeFloat32WAV(url)
}

private func e21DecodeFloat32WAV(_ url: URL) throws -> (l: [Float], r: [Float]) {
    let data = try Data(contentsOf: url)
    precondition(data.count >= 44, "WAV too short")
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
    precondition(tag(0) == "RIFF" && tag(8) == "WAVE" && tag(36) == "data", "bad WAV tags")
    precondition(u16(20) == 3 && u16(22) == 2 && u16(34) == 32, "want stereo float32")
    let frames = Int(u32(40)) / 8
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    data.withUnsafeBytes { raw in
        let floats = raw.bindMemory(to: Float.self)
        for i in 0..<frames {
            l[i] = floats[44 / 4 + i * 2]
            r[i] = floats[44 / 4 + i * 2 + 1]
        }
    }
    return (l, r)
}

// MARK: - Analysis (tolerance metrics; NEVER bit-exact)

private func e21RMS(_ s: [Float]) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func e21Peak(_ s: [Float]) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

/// RMS over a time window (seconds); out-of-range edges clamp.
private func e21WindowRMS(_ s: [Float], from: Double, to: Double) -> Float {
    let rate = 48000.0
    let lo = max(0, min(s.count, Int((from * rate).rounded())))
    let hi = max(lo, min(s.count, Int((to * rate).rounded())))
    guard hi > lo else { return 0 }
    var sum: Float = 0
    for i in lo..<hi { sum += s[i] * s[i] }
    return (sum / Float(hi - lo)).squareRoot()
}

/// Spectral centroid (Hz) over up to 4096 frames from `start` (Hann + naive
/// DFT, test-only — mirrors the E16 spectrum helper).
private func e21Centroid(_ s: [Float], start: Double) -> Double {
    let rate = 48000.0
    let lo = max(0, min(s.count - 1, Int((start * rate).rounded())))
    let n = min(4096, s.count - lo)
    guard n >= 1024 else { return 0 }
    var magSum = 0.0
    var weighted = 0.0
    for k in 1..<n / 2 {
        var re = 0.0
        var im = 0.0
        for i in 0..<n {
            let w = 0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1)))
            let sample = Double(s[lo + i]) * w
            let phase = 2 * Double.pi * Double(k) * Double(i) / Double(n)
            re += sample * cos(phase)
            im -= sample * sin(phase)
        }
        let mag = (re * re + im * im).squareRoot()
        magSum += mag
        weighted += mag * Double(k) * rate / Double(n)
    }
    guard magSum > 0 else { return 0 }
    return weighted / magSum
}

@Suite(.serialized) struct AudioRegressionTests {
    @Test(arguments: [false, true])
    func chorusReturnDefaultsOnButRespectsSendAndExplicitOff(afterReset: Bool) throws {
        func note(send: UInt8?, disableChorus: Bool = false) throws -> [Float] {
            let (backend, catalog) = try e21Fluid()
            var song = E21SongBuilder()
            if afterReset {
                // A previous section explicitly disabled Chorus. Reset must restore it.
                song.addSysEx(tick: 0, port: 0, decoded: .effect(.xgChorusReturn(0)))
                song.addSysEx(tick: e21Tick(0.025), port: 0, decoded: .reset(.xg))
            }
            let setup = e21Tick(0.05)
            if disableChorus {
                song.addSysEx(tick: setup, port: 0, decoded: .effect(.xgChorusReturn(0)))
            }
            song.addCC(tick: setup, channel: 0, controller: 91, value: 0)
            if let send {
                song.addCC(tick: setup, channel: 0, controller: 93, value: send)
            }
            song.addPC(tick: setup, channel: 0, program: 0)
            song.addNote(
                tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
                lengthTicks: e21Tick(0.25))
            song.sortStreams()
            let payload = try song.buildPayload(
                endTick: e21Tick(0.45), sourceStandards: [.xg], backend: backend, catalog: catalog)
            return try e21Render(payload).l
        }
        func maxDifference(_ a: [Float], _ b: [Float]) -> Float {
            zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) }
        }
        let noSend = try note(send: nil)
        let sends = try note(send: 127)
        let disabled = try note(send: 127, disableChorus: true)
        #expect(e21Peak(noSend) > 0.01)
        #expect(maxDifference(noSend, sends) > 0.001)
        #expect(maxDifference(noSend, disabled) < 0.000001)
    }

    // (a) §9.2: single melodic note — audible, sane level, piano-ish spectrum.
    @Test func singleNoteAudible() throws {
        let (backend, catalog) = try e21Fluid()
        var song = E21SongBuilder()
        song.addSysEx(tick: 0, port: 0, decoded: .reset(.gm1))
        song.addPC(tick: 0, channel: 0, program: 0)
        song.addNote(
            tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
            lengthTicks: e21Tick(1.0)
        )
        song.sortStreams()
        let payload = try song.buildPayload(
            endTick: e21Tick(2.5), sourceStandards: [.gm1], backend: backend,
            catalog: catalog
        )
        let out = try e21Render(payload)
        let body = e21WindowRMS(out.l, from: 0.15, to: 1.0)
        let tail = e21WindowRMS(out.l, from: 1.6, to: 2.2)
        let centroid = e21Centroid(out.l, start: 0.3)
        print("E21(a) body=\(body) tail=\(tail) peak=\(e21Peak(out.l)) centroid=\(centroid)")
        #expect(e21Peak(out.l) > 0.02)  // clearly audible (measured 0.030)
        #expect(body > 0.005 && body < 0.5)  // E16 anchor: GU piano ≈ 0.009
        #expect(tail < body * 0.5)  // note-off + reverb decay, not stuck
        #expect(centroid > 150 && centroid < 6000)  // harmonic piano, not DC/noise
    }

    // (b) §9.2: GS multi-drum — Ch10 + a second drum part (Ch1) both sound
    // with drum character (kick darker than snare).
    @Test func gsMultiDrumParts() throws {
        let (backend, catalog) = try e21Fluid()
        var song = E21SongBuilder()
        song.addSysEx(tick: 0, port: 0, decoded: .reset(.gs))
        song.addSysEx(
            tick: 0, port: 0, decoded: .gsRhythmPart(channel: 9, isDrum: true, map: 1)
        )
        song.addSysEx(
            tick: 0, port: 0, decoded: .gsRhythmPart(channel: 0, isDrum: true, map: 1)
        )
        song.addPC(tick: 0, channel: 9, program: 0)  // standard kit
        song.addPC(tick: 0, channel: 0, program: 0)  // standard kit on Ch1
        song.addNote(
            tick: e21Tick(0.1), channel: 9, key: 36, velocity: 110,
            lengthTicks: e21Tick(0.25)
        )
        song.addNote(
            tick: e21Tick(0.8), channel: 0, key: 38, velocity: 110,
            lengthTicks: e21Tick(0.25)
        )
        song.sortStreams()
        let payload = try song.buildPayload(
            endTick: e21Tick(2.0), sourceStandards: [.gs], backend: backend,
            catalog: catalog
        )
        let out = try e21Render(payload)
        let kick = e21WindowRMS(out.l, from: 0.1, to: 0.35)
        let snare = e21WindowRMS(out.l, from: 0.8, to: 1.05)
        let silence = e21WindowRMS(out.l, from: 0.0, to: 0.05)
        let kickCent = e21Centroid(out.l, start: 0.1)
        let snareCent = e21Centroid(out.l, start: 0.8)
        print(
            "E21(b) kick=\(kick) snare=\(snare) pre=\(silence) kickCent=\(kickCent) snareCent=\(snareCent)"
        )
        #expect(silence < 0.002)  // nothing before the first hit
        #expect(kick > 0.01)  // Ch10 kit sounds (unresolved would mute)
        #expect(snare > 0.01)  // second drum part sounds too
        #expect(kickCent < snareCent)  // kick darker than snare = real kit
        #expect(kickCent > 50 && snareCent < 12000)  // sane drum spectra
    }

    // (c) §9.2: XG variants resolve per the catalog — audio must match the
    // resolver's prediction (variant tone differs, SFX maps, fallback equals).
    @Test func xgVariantConsistent() throws {
        let catalog = try e21Fluid().catalog
        let resolver = PresetResolver()
        // Pick the first variant bank GU actually carries for program 0.
        var variantLSB: UInt8 = 1
        for lsb in UInt8(1)...UInt8(8) {
            if catalog.lookup(bank: lsb, program: 0) != nil {
                variantLSB = lsb
                break
            }
        }

        let baseSel = resolver.select(
            PresetQuery(standard: .xg, cc0: 0, cc32: 0, program: 0), in: catalog
        )
        let varSel = resolver.select(
            PresetQuery(standard: .xg, cc0: 0, cc32: variantLSB, program: 0), in: catalog
        )
        #expect(baseSel.unresolved == nil && varSel.unresolved == nil)

        func noteSong(
            cc0: UInt8?, cc32: UInt8?, program: UInt8, standard: MIDIStandard = .xg
        ) throws -> [Float] {
            let (backend, catalog) = try e21Fluid()
            var song = E21SongBuilder()
            let marker: ResetMarker =
                switch standard {
                case .gm1: .gm1
                case .gm2: .gm2
                case .gs: .gs
                case .xg: .xg
                case .mt32: .mt32
                }
            song.addSysEx(tick: 0, port: 0, decoded: .reset(marker))
            if let cc0 { song.addCC(tick: 0, channel: 0, controller: 0, value: cc0) }
            if let cc32 { song.addCC(tick: 0, channel: 0, controller: 32, value: cc32) }
            song.addPC(tick: 0, channel: 0, program: program)
            song.addNote(
                tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
                lengthTicks: e21Tick(0.8)
            )
            song.sortStreams()
            let payload = try song.buildPayload(
                endTick: e21Tick(2.0), sourceStandards: [standard], backend: backend,
                catalog: catalog
            )
            return try e21Render(payload).l
        }
        let base = try noteSong(cc0: 0, cc32: 0, program: 0)
        let variant = try noteSong(cc0: 0, cc32: variantLSB, program: 0)
        let baseRMS = e21WindowRMS(base, from: 0.15, to: 0.8)
        let varRMS = e21WindowRMS(variant, from: 0.15, to: 0.8)
        let baseCent = e21Centroid(base, start: 0.3)
        let varCent = e21Centroid(variant, start: 0.3)
        print(
            "E21(c) lsb=\(variantLSB) base=(bank:\(baseSel.bank),prog:\(baseSel.program)) "
                + "var=(bank:\(varSel.bank),prog:\(varSel.program)) baseRMS=\(baseRMS) "
                + "varRMS=\(varRMS) baseCent=\(baseCent) varCent=\(varCent)"
        )
        #expect(baseRMS > 0.005 && varRMS > 0.005)  // both resolve to sound
        if (varSel.bank, varSel.program) != (baseSel.bank, baseSel.program) {
            // Real variant on disk: renders must differ beyond tolerance.
            let rmsDiff = abs(baseRMS - varRMS) / max(baseRMS, varRMS)
            let centDiff = abs(baseCent - varCent)
            #expect(rmsDiff > 0.05 || centDiff > 50)
        } else {
            // Fallback to the capital tone: renders must (near-)match.
            let rmsDiff = abs(baseRMS - varRMS) / max(baseRMS, varRMS)
            #expect(rmsDiff < 0.02)
            #expect(abs(baseCent - varCent) < max(baseCent, 1) * 0.05)
        }

        // XG SFX bank (CC0=64) must map to a sounding GM approximation,
        // never to unresolved silence.
        let sfxSel = resolver.select(
            PresetQuery(standard: .xg, cc0: 64, cc32: 0, program: 0), in: catalog
        )
        let sfx = try noteSong(cc0: 64, cc32: 0, program: 0)
        let sfxRMS = e21WindowRMS(sfx, from: 0.15, to: 0.8)
        let sfxPeak = e21Peak(sfx)
        print("E21(c) sfxRMS=\(sfxRMS) sfxPeak=\(sfxPeak)")
        if sfxSel.unresolved == nil {
            // Resolved: the attack transient proves it sounded (fret-noise
            // class presets are short — windowed RMS understates them).
            #expect(sfxPeak > 0.005)
            // Render the exact resolved bank via GS. GM1 would discard the SFX bank.
            let predicted = try noteSong(
                cc0: sfxSel.bank, cc32: 0, program: sfxSel.program, standard: .gs
            )
            let predRMS = e21WindowRMS(predicted, from: 0.15, to: 0.8)
            let matchDiff = abs(sfxRMS - predRMS) / max(sfxRMS, predRMS, 1e-9)
            print("E21(c) predRMS=\(predRMS) matchDiff=\(matchDiff)")
            #expect(matchDiff < 0.05)
            // And differ from the piano base (mapping is real, not all-piano).
            let vsBase = abs(sfxRMS - baseRMS) / max(sfxRMS, baseRMS)
            #expect(vsBase > 0.2)
        } else {
            // Empty-slot SFX stays silent by contract (§5.4: suppress, no piano).
            #expect(sfxRMS < 0.002)
        }
    }

    // (d) §9.2: dual-port reverb — per-port macros shape their own tails and
    // never contaminate the other port.
    @Test func dualPortReverbIndependent() throws {
        func reverbSong(port1Level: UInt8?, port1Macro: UInt8) throws -> [Float] {
            let (backend, catalog) = try e21Fluid()
            var song = E21SongBuilder()
            song.addSysEx(tick: 0, port: 0, decoded: .reset(.gs))
            song.addSysEx(tick: 0, port: 1, decoded: .reset(.gs))
            song.addSysEx(
                tick: 0, port: 0, decoded: .effect(.gsReverbMacro(4))  // Hall 2
            )
            song.addSysEx(
                tick: 0, port: 1, decoded: .effect(.gsReverbMacro(port1Macro))
            )
            if let port1Level {
                song.addSysEx(
                    tick: 0, port: 1, decoded: .effect(.gsReverbLevel(port1Level))
                )
            }
            song.addCC(tick: 0, channel: 0, controller: 91, value: 110, port: 0)
            song.addCC(tick: 0, channel: 0, controller: 91, value: 110, port: 1)
            song.addPC(tick: 0, channel: 0, program: 0, port: 0)
            song.addPC(tick: 0, channel: 0, program: 0, port: 1)
            song.addNote(
                tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
                lengthTicks: e21Tick(0.5), port: 0
            )
            song.addNote(
                tick: e21Tick(2.0), channel: 0, key: 60, velocity: 100,
                lengthTicks: e21Tick(0.5), port: 1
            )
            song.sortStreams()
            let payload = try song.buildPayload(
                endTick: e21Tick(4.5), sourceStandards: [.gs, .gs], backend: backend,
                catalog: catalog
            )
            return try e21Render(payload).l
        }

        // A: port0 Hall 2 vs port1 Room 1 — tails must differ.
        let a = try reverbSong(port1Level: nil, port1Macro: 0)
        let hallTail = e21WindowRMS(a, from: 0.9, to: 1.4)
        let roomTail = e21WindowRMS(a, from: 2.8, to: 3.3)
        let hallBody = e21WindowRMS(a, from: 0.15, to: 0.55)
        let roomBody = e21WindowRMS(a, from: 2.05, to: 2.45)
        print(
            "E21(d) hallBody=\(hallBody) roomBody=\(roomBody) hallTail=\(hallTail) roomTail=\(roomTail)"
        )
        #expect(hallBody > 0.005 && roomBody > 0.005)  // both ports sound
        #expect(hallTail > 0.001 && roomTail > 0.001)  // both tails present
        #expect(hallTail / max(roomTail, 1e-9) > 1.3)  // Hall 2 outlasts Room 1

        // B: port1 return killed — port0 must not notice (no contamination),
        // while port1's own tail collapses.
        let b = try reverbSong(port1Level: 0, port1Macro: 0)
        let hallBodyB = e21WindowRMS(b, from: 0.15, to: 0.55)
        let roomTailB = e21WindowRMS(b, from: 2.8, to: 3.3)
        let drift = abs(hallBody - hallBodyB) / max(hallBody, 1e-9)
        print("E21(d) drift=\(drift) roomTailB=\(roomTailB)")
        #expect(drift < 0.005)
        #expect(roomTailB < roomTail * 0.65)  // measured 0.54 (piano release floor)
        #expect(roomTailB < 0.001)  // return killed: reverb effectively off
    }

    // (e) §9.2: CC94 System Delay — only the sending channel echoes.
    @Test func cc94DelayIsolated() throws {
        let (backend, catalog) = try e21Fluid()
        var song = E21SongBuilder()
        song.addSysEx(tick: 0, port: 0, decoded: .reset(.xg))
        // System connection first (insertion degrades by contract).
        song.addSysEx(tick: 0, port: 0, decoded: .xgVariationConnection(system: true))
        song.addSysEx(
            tick: 0, port: 0, decoded: .effect(.xgVariationType(msb: 6, lsb: nil))
        )  // Delay L,R, 280 ms
        song.addSysEx(tick: 0, port: 0, decoded: .effect(.xgVariationReturn(64)))
        song.addSysEx(tick: 0, port: 0, decoded: .effect(.xgReverbReturn(0)))  // dry lab
        song.addCC(tick: 0, channel: 0, controller: 94, value: 100)  // sends
        song.addCC(tick: 0, channel: 1, controller: 94, value: 0)  // dry
        song.addPC(tick: 0, channel: 0, program: 0)
        song.addPC(tick: 0, channel: 1, program: 0)
        song.addNote(
            tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
            lengthTicks: e21Tick(0.3)
        )
        song.addNote(
            tick: e21Tick(2.0), channel: 1, key: 64, velocity: 100,
            lengthTicks: e21Tick(0.3)
        )
        song.sortStreams()
        let payload = try song.buildPayload(
            endTick: e21Tick(4.0), sourceStandards: [.xg], backend: backend,
            catalog: catalog
        )
        let out = try e21Render(payload)
        let dry = e21WindowRMS(out.l, from: 0.15, to: 0.35)
        let echo1 = e21WindowRMS(out.l, from: 0.68, to: 0.96)  // +280 ms repeat
        let echo2 = e21WindowRMS(out.l, from: 1.24, to: 1.52)  // second repeat
        let dry1 = e21WindowRMS(out.l, from: 2.05, to: 2.25)
        let noEcho = e21WindowRMS(out.l, from: 2.58, to: 2.86)  // ch1: no delay
        print(
            "E21(e) dry=\(dry) echo1=\(echo1) echo2=\(echo2) dry1=\(dry1) noEcho=\(noEcho)"
        )
        #expect(dry > 0.005 && dry1 > 0.005)
        #expect(echo1 > dry * 0.12)  // first repeat clearly audible
        #expect(echo2 < echo1)  // feedback < 1: repeats decay
        #expect(noEcho < dry1 * 0.06)  // non-sending channel stays dry
    }

    // (f) §9.2: Master Volume fade — smooth decay to silence, no jumps.
    @Test func masterVolumeFade() throws {
        let (backend, catalog) = try e21Fluid()
        var song = E21SongBuilder()
        song.addSysEx(tick: 0, port: 0, decoded: .reset(.gm1))
        song.addPC(tick: 0, channel: 0, program: 0)
        song.addNote(
            tick: e21Tick(0.1), channel: 0, key: 60, velocity: 100,
            lengthTicks: e21Tick(3.3)
        )
        let steps: [(Double, Float)] = [
            (0.1, 1.0), (0.6, 0.8), (1.1, 0.6), (1.6, 0.4), (2.1, 0.2), (2.6, 0.0),
        ]
        for (time, level) in steps {
            song.addSysEx(
                tick: e21Tick(time), port: 0, decoded: .masterVolume(level: level)
            )
        }
        song.sortStreams()
        let payload = try song.buildPayload(
            endTick: e21Tick(4.0), sourceStandards: [.gm1], backend: backend,
            catalog: catalog
        )
        let out = try e21Render(payload)
        // 100 ms windows from 0.3 s (attack settled) to the end.
        var windows: [Float] = []
        var t = 0.3
        while t < 3.9 {
            windows.append(e21WindowRMS(out.l, from: t, to: t + 0.1))
            t += 0.1
        }
        print("E21(f) windows=\(windows)")
        #expect(windows.first! > 0.005)  // starts audible
        #expect(windows.last! < 0.002)  // ends silent
        // Monotone within 3% (5 ms ramps: no cliffs, no upward jumps).
        for i in 1..<windows.count {
            #expect(windows[i] <= windows[i - 1] * 1.03 + 0.0005)
        }
        // Mid-fade sits between start and end (real decay, not a gate).
        let mid = e21WindowRMS(out.l, from: 1.55, to: 1.65)
        #expect(mid < windows.first! * 0.75 && mid > windows.last! + 0.001)
    }
}
