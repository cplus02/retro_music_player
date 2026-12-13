// SPDX-License-Identifier: GPL-3.0-or-later
// E16: FluidSynth backend acceptance (§7.2 item 1, §9.2).
//
// Fixtures: GeneralUser GS (Vendor/SoundFonts, S01-vendored; missing = setup
// bug, tests precondition) + a programmatically packed minimal DLS (no binary
// fixture needed).

import CFluidSynth
import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore
import Testing

private let guPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

private func makeBackend() throws -> FluidSynthBackend {
    precondition(
        FileManager.default.fileExists(atPath: guPath),
        "GeneralUser-GS.sf2 missing (S01 vendors it; fetch-deps.sh bug?)"
    )
    let backend = FluidSynthBackend()
    try backend.configure(sampleRate: 48_000)
    return backend
}

private func timed(
    _ event: BackendEvent, port: UInt8 = 0, channel: UInt8 = 0
) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: port, channel: channel, event: event)
}

private func send(_ backend: FluidSynthBackend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func select(
    _ backend: FluidSynthBackend, source: PresetSourceID, bank: UInt16, program: UInt8,
    port: UInt8 = 0, channel: UInt8 = 0
) {
    send(
        backend,
        [
            timed(
                .selectPreset(source: source, bank: bank, program: program), port: port,
                channel: channel)
        ])
}

private func render(
    _ backend: FluidSynthBackend, seconds: Double, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    var l: [Float] = []
    var r: [Float] = []
    l.reserveCapacity(Int(seconds * 48_000))
    r.reserveCapacity(Int(seconds * 48_000))
    var bl = [Float](repeating: 0, count: blockSize)
    var br = [Float](repeating: 0, count: blockSize)
    var remaining = Int(seconds * 48_000)
    while remaining > 0 {
        let n = min(blockSize, remaining)
        bl.withUnsafeMutableBufferPointer { blp in
            br.withUnsafeMutableBufferPointer { brp in
                backend.render(
                    left: blp.baseAddress!, right: brp.baseAddress!, frameCount: n
                )
            }
        }
        l.append(contentsOf: bl.prefix(n))
        r.append(contentsOf: br.prefix(n))
        remaining -= n
    }
    return (l, r)
}

private func rms(_ s: [Float]) -> Float {
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(max(1, s.count))).squareRoot()
}

private func maxAbs(_ s: [Float]) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

/// Peak-bin frequency over the first 4096 frames (Hann + naive DFT; test-only,
/// ~0.1 s, zero API risk — mirrors the S02 spike's spectrum()).
/// Returns (peakHz, centroidHz): centroid is robust when inharmonic partials
/// (kicks!) shift the max bin.
private func spectrum(_ s: [Float]) -> (peak: Double, centroid: Double) {
    let n = 4096
    var windowed = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
        windowed[i] = (i < s.count ? Double(s[i]) : 0) * w
    }
    var best = 1
    var bestMag = 0.0
    var num = 0.0
    var den = 0.0
    for k in 1..<(n / 2) {
        var re = 0.0
        var im = 0.0
        for i in 0..<n {
            let a = 2 * Double.pi * Double(k * i) / Double(n)
            re += windowed[i] * cos(a)
            im -= windowed[i] * sin(a)
        }
        let mag = re * re + im * im
        num += Double(k) * mag
        den += mag
        if mag > bestMag {
            bestMag = mag
            best = k
        }
    }
    let binHz = 48_000.0 / Double(n)
    return (Double(best) * binHz, den > 0 ? (num / den) * binHz : 0)
}

// MARK: - Minimal DLS packer (1 sine instrument, bank 0 program 0)

private struct RIFFBuilder {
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
    mutating func chunk(_ id: String, _ body: (inout RIFFBuilder) -> Void) {
        tag(id)
        var inner = RIFFBuilder()
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func list(_ type: String, _ body: (inout RIFFBuilder) -> Void) {
        tag("LIST")
        var inner = RIFFBuilder()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func riff(_ type: String, _ body: (inout RIFFBuilder) -> Void) {
        tag("RIFF")
        var inner = RIFFBuilder()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
    }
}

private func minimalDLS() -> Data {
    var b = RIFFBuilder()
    b.riff("DLS ") { root in
        root.chunk("colh") { $0.u32(1) }
        root.chunk("vers") {
            $0.u32(1)
            $0.u32(0)
        }
        // NOTE: FluidSynth reads ptbl at TOP level (not inside wvpl);
        // offsets stay relative to the wvpl LIST data start.
        root.chunk("ptbl") {
            $0.u32(8)  // cbSize
            $0.u32(1)  // cCues
            $0.u32(0)  // wave LIST is first (only) in wvpl data
        }
        root.list("lins") { lins in
            lins.list("ins ") { ins in
                ins.chunk("insh") {
                    $0.u32(1)  // cRegions
                    $0.u32(0)  // ulBank
                    $0.u32(0)  // ulInstrument
                }
                ins.list("lrgn") { lrgn in
                    lrgn.list("rgn ") { rgn in
                        rgn.chunk("rgnh") {
                            $0.u16(0)
                            $0.u16(127)
                            $0.u16(0)
                            $0.u16(127)
                            $0.u16(0)  // fusOptions
                            $0.u16(0)  // keyGroup
                        }
                        rgn.chunk("wlnk") {
                            $0.u16(0)  // fusOptions (ignored by FluidSynth)
                            $0.u16(0)  // phaseGroup
                            $0.u32(0)  // channel
                            $0.u32(0)  // tableIndex
                        }
                        rgn.chunk("wsmp") {
                            $0.u32(20)  // cbSize
                            $0.u16(60)  // unity note
                            $0.i16(0)
                            $0.i32(0)
                            $0.u32(0)
                            $0.u32(0)
                        }
                        rgn.list("lart") { lart in
                            lart.chunk("art1") {
                                $0.u32(8)  // cbSize
                                $0.u32(1)  // one connection
                                $0.u16(0)  // src NONE
                                $0.u16(0)  // ctrl NONE
                                $0.u16(1)  // dst GAIN
                                $0.u16(0)  // transform NONE
                                $0.i32(0)  // scale (no-op)
                            }
                        }
                    }
                }
            }
        }
        root.list("wvpl") { wvpl in
            wvpl.list("wave") { wave in
                wave.chunk("fmt ") {
                    $0.u16(1)  // PCM
                    $0.u16(1)  // mono
                    $0.u32(44100)
                    $0.u32(44100 * 2)
                    $0.u16(2)
                    $0.u16(16)
                }
                wave.chunk("data") { data in
                    for i in 0..<44100 {
                        let s = sin(2 * Double.pi * 440 * Double(i) / 44100) * 0.8
                        data.i16(Int16((s * 32767).rounded()))
                    }
                }
            }
        }
    }
    return Data(b.bytes)
}

@Suite struct FluidSynthBackendTests {
    @Test func generalUserLoadsAndSounds() throws {
        let backend = try makeBackend()
        let catalogs = try backend.loadSoundFontStack([guPath])
        #expect(!backend.isStackEmpty)
        let gu = catalogs.keys.first
        #expect(gu != nil)
        // The builder sees real presets (bank 0 program 0 = piano).
        let first = catalogs.values.first
        #expect(first != nil && !first!.isEmpty)
        select(backend, source: gu!, bank: 0, program: 0)
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        let out = render(backend, seconds: 0.5)
        // GU piano note 60 @100 renders ≈ -40 dBFS RMS (measured 0.0093);
        // threshold with 2× margin (deterministic: same SF, same output).
        #expect(rms(out.l) > 0.005)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
    }

    @Test func emptyStackIsSilent() throws {
        let backend = try makeBackend()
        #expect(backend.isStackEmpty)
        // Unknown source + notes on an empty synth: silent, no crash.
        select(backend, source: PresetSourceID(rawValue: 1), bank: 0, program: 0)
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        let out = render(backend, seconds: 0.1)
        #expect(maxAbs(out.l) < 1e-9)
        #expect(maxAbs(out.r) < 1e-9)
    }

    @Test func peaksArePerChannel() throws {
        let backend = try makeBackend()
        let catalogs = try backend.loadSoundFontStack([guPath])
        let gu = catalogs.keys.first!
        select(backend, source: gu, bank: 0, program: 0, channel: 0)
        select(backend, source: gu, bank: 0, program: 0, channel: 5)
        send(
            backend,
            [
                timed(.noteOn(note: 60, velocity: 100), channel: 0),
                timed(.noteOn(note: 64, velocity: 100), channel: 5),
            ]
        )
        _ = render(backend, seconds: 0.2)
        #expect(backend.peak(port: 0, channel: 0).l > 0)
        #expect(backend.peak(port: 0, channel: 5).l > 0)
        #expect(backend.peak(port: 0, channel: 1).l == 0)
        #expect(backend.peak(port: 1, channel: 0).l == 0)
    }

    /// §9.2: port 1's impulse never enters port 0's hall (late tail ≈ digital
    /// silence), while port 0's own impulse rings audibly (contrast run).
    @Test func portReverbIsolation() throws {
        func run(impulsePort: UInt8) throws -> Float {
            let backend = try makeBackend()
            _ = try backend.loadSoundFontStack([guPath])
            backend.reset(port: 0, standard: .gm1)
            backend.reset(port: 1, standard: .gm1)
            backend.setEffectParameters(
                port: 0,
                EffectParameters(
                    reverbType: .hall, reverbLevel: 1.0, reverbTime: 0.7,
                    chorusLevel: 0, chorusRateHz: 0.9, chorusDepthMs: 1.8,
                    delayLevel: 0, delayTimeMs: 300, delayFeedback: 0.35
                )
            )
            backend.setEffectParameters(
                port: 1,
                EffectParameters(
                    reverbType: .off, reverbLevel: 0, reverbTime: 0.7,
                    chorusLevel: 0, chorusRateHz: 0.9, chorusDepthMs: 1.8,
                    delayLevel: 0, delayTimeMs: 300, delayFeedback: 0.35
                ))
            let src = PresetSourceID(rawValue: 1)
            select(backend, source: src, bank: 0, program: 0, port: impulsePort)
            // Full reverb send (reset leaves the §5.5 default 40; the test
            // wants a loud, unambiguous tail either way).
            send(
                backend,
                [timed(.controlChange(controller: 91, value: 127), port: impulsePort)]
            )
            send(
                backend,
                [timed(.noteOn(note: 60, velocity: 100), port: impulsePort)]
            )
            _ = render(backend, seconds: 0.5)
            send(
                backend,
                [timed(.noteOff(note: 60, velocity: 64), port: impulsePort)]
            )
            let tail = render(backend, seconds: 1.5)
            // Late window [1.2, 1.5 s]: dry long dead (0.7 s post-off), hall
            // still alive (RT60 ≈ 2.5 s).
            return rms(Array(tail.l[57600..<72000]))
        }
        let leaked = try run(impulsePort: 1)
        let direct = try run(impulsePort: 0)
        // Measured (deterministic): leaked ≈ 1e-16, direct ≈ 0.00125 —
        // infinite separation; thresholds hold wide margins either way.
        #expect(leaked < 0.00025)  // ≈ -72 dBFS: nothing entered port 0's hall
        #expect(direct > 0.0005)  // hall tail genuinely rings (contrast)
    }

    /// §9.2: CC94 delay is per-port — port 0's 100 ms window carries the echo
    /// on top of the dry tail, port 1 (send 0) carries dry tail only. Same
    /// note/config/fresh backend (deterministic), so the echo dominates the
    /// ratio iff the send gate works.
    @Test func cc94DelayIsolation() throws {
        func echoAt100ms(port: UInt8, sendLevel: UInt8) throws -> Float {
            let backend = try makeBackend()
            _ = try backend.loadSoundFontStack([guPath])
            backend.reset(port: 0, standard: .gm1)
            backend.reset(port: 1, standard: .gm1)
            for p in [UInt8(0), UInt8(1)] {
                backend.setEffectParameters(
                    port: p,
                    EffectParameters(
                        reverbType: .off, reverbLevel: 0, reverbTime: 0.7,
                        chorusLevel: 0, chorusRateHz: 0.9, chorusDepthMs: 1.8,
                        delayLevel: 1.0, delayTimeMs: 100, delayFeedback: 0
                    ))
            }
            send(
                backend,
                [timed(.controlChange(controller: 94, value: sendLevel), port: port)]
            )
            let src = PresetSourceID(rawValue: 1)
            select(backend, source: src, bank: 0, program: 0, port: port)
            send(backend, [timed(.noteOn(note: 60, velocity: 100), port: port)])
            _ = render(backend, seconds: 0.01)
            send(backend, [timed(.noteOff(note: 60, velocity: 64), port: port)])
            let out = render(backend, seconds: 0.3)
            // Echo lands at 0.01 s + 100 ms ≈ sample 5280; measure ±5 ms.
            return rms(Array(out.l[5040..<5520]))
        }
        let withEcho = try echoAt100ms(port: 0, sendLevel: 127)
        let dryOnly = try echoAt100ms(port: 1, sendLevel: 0)
        #expect(withEcho > dryOnly * 3)  // echo dominates; a dead gate ≈ 1.0×
        #expect(withEcho > 0.003)  // echo genuinely present
    }
    /// §9.2: RMI-embedded DLS loads from memory (no temp files), sounds, and
    /// unloads back to silence.
    @Test func memoryDLSLoadUnload() throws {
        let backend = try makeBackend()
        let dls = minimalDLS()
        #expect(dls.count > 80000)
        let loaded = try backend.loadMemoryDLS(dls)
        #expect(loaded != nil)
        #expect(!backend.isStackEmpty)
        select(backend, source: FluidSynthBackend.memoryDLSSource, bank: 0, program: 0)
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        #expect(rms(render(backend, seconds: 0.3).l) > 0.01)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        // FluidSynth defers sfunload while voices still reference the font;
        // kill + drain first (E19 does the same at song change).
        backend.allSoundOff(port: nil)
        _ = render(backend, seconds: 0.5)
        backend.unloadMemoryDLS()
        #expect(backend.isStackEmpty)
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        #expect(maxAbs(render(backend, seconds: 0.1).l) < 1e-6)
    }

    /// §9.2: piano-only catalog + drum note → `missingDrumPreset`, no sound
    /// (E09 suppresses unresolved channels; E16 never invents notes).
    @Test func pianoOnlyDrumsStaySilent() throws {
        let backend = try makeBackend()
        _ = try backend.loadSoundFontStack([guPath])
        let piano = PresetCatalog(entries: [
            PresetEntry(source: PresetSourceID(rawValue: 1), bank: 0, program: 0, name: "Piano")
        ])
        var engine = CompatEngine(profiles: [
            (standard: .gm1, caps: backend.capabilities, catalogs: [.gm1: piano])
        ])
        var output = CompatOutput()
        // Real files send setup first: the PC triggers E09's drum query (bank
        // 128 absent → unresolved + missingDrumPreset), then notes suppress.
        engine.process(
            .voice(
                RawMIDIEvent(
                    tick: 0, kind: .programChange, channel: 9, port: 0, data1: 0,
                    data2: 0, payload: .inlineValue(value: 0, length: 0)
                )), into: &output
        )
        #expect(output.diagnostic == .missingDrumPreset)
        engine.process(
            .voice(
                RawMIDIEvent(
                    tick: 0, kind: .noteOn, channel: 9, port: 0, data1: 36, data2: 100,
                    payload: .inlineValue(value: 0, length: 0)
                )), into: &output
        )
        #expect(output.eventCount == 0)  // suppressed: nothing reaches E16
        let out = render(backend, seconds: 0.1)
        #expect(maxAbs(out.l) < 1e-9)
    }

    /// set_gen semantics lock: channel gens read back as offsets (reset to 0
    /// restores the default — the behavior `reset()` relies on).
    @Test func voiceShapingGenSemantics() throws {
        let backend = try makeBackend()
        _ = try backend.loadSoundFontStack([guPath])
        let genFC = Int32(bitPattern: GEN_FILTERFC.rawValue)
        let d0 = backend.channelGenForTesting(channel: 0, param: genFC)
        send(backend, [timed(.voiceShaping(.filterCutoff, value: 0.5))])
        let r1 = backend.channelGenForTesting(channel: 0, param: genFC)
        #expect(abs(r1 - d0 - 4800) < 0.01)  // 0.5 × 9600 offset (§5.5)
        backend.reset(port: 0, standard: .gm1)
        let r2 = backend.channelGenForTesting(channel: 0, param: genFC)
        #expect(abs(r2 - d0) < 0.01)  // reset restores the default
    }

    /// Drum-key override retunes one key (S02 mechanism through E16 wiring):
    /// kick +12 semitones renders at ×2.00 pitch, others untouched.
    @Test func drumKeyOverrideRetunesOneKey() throws {
        func kickSpectrum(withOverride: Bool) throws -> (peak: Double, centroid: Double) {
            let backend = try makeBackend()
            let catalogs = try backend.loadSoundFontStack([guPath])
            let gu = catalogs.keys.first!
            backend.reset(port: 0, standard: .gm1)
            send(backend, [timed(.setDrumChannel(true), channel: 9)])
            select(backend, source: gu, bank: 128, program: 0, channel: 9)
            if withOverride {
                send(
                    backend,
                    [
                        timed(
                            .drumKeyParameter(key: 36, parameter: .pitchCoarse, value: 76),
                            channel: 9
                        )
                    ]
                )
            }
            send(backend, [timed(.noteOn(note: 36, velocity: 100), channel: 9)])
            let out = render(backend, seconds: 1.0)
            send(backend, [timed(.noteOff(note: 36, velocity: 64), channel: 9)])
            let mono = zip(out.l, out.r).map(+)
            return spectrum(mono)
        }
        let plain = try kickSpectrum(withOverride: false)
        let tuned = try kickSpectrum(withOverride: true)
        // Spike reference: peak ×2.00, centroid ×1.92. Centroid carries the
        // verdict (robust to inharmonic peak-picks); peak is informational.
        #expect(plain.peak > 20)
        #expect(tuned.centroid / plain.centroid > 1.8 && tuned.centroid / plain.centroid < 2.1)
    }
    // MARK: - MTS tuning (E08/E16: stripped delivery + All-Call rewrite)

    /// Reviewer's exact single-note packet (+50 cents on key 60), device ID
    /// parameterized: F0 7F dev 08 02 00 01 3C 3C 40 00 F7.
    private func mtsPacket(device: UInt8) -> [UInt8] {
        [0xF0, 0x7F, device, 0x08, 0x02, 0x00, 0x01, 0x3C, 0x3C, 0x40, 0x00, 0xF7]
    }

    /// Fundamental peak over the first 16384 frames (Hann + 65536
    /// zero-padded DFT, 150..400 Hz zone = C4 ± a semitone; test-only).
    private func fundamental(_ s: [Float]) -> Double {
        let take = min(16384, s.count)
        var windowed = [Double](repeating: 0, count: take)
        for i in 0..<take {
            let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(take - 1))
            windowed[i] = Double(s[i]) * w
        }
        let n = 65536.0
        let klo = Int(150.0 / (48_000.0 / n))
        let khi = Int(400.0 / (48_000.0 / n))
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

    private func pianoC4(device: UInt8?) throws -> Double {
        let backend = try makeBackend()
        let catalogs = try backend.loadSoundFontStack([guPath])
        let gu = catalogs.keys.first!
        select(backend, source: gu, bank: 0, program: 0)
        if let device {
            var arena = PayloadArena()
            let handle = SysExHandle(slice: arena.append(mtsPacket(device: device)))
            backend.setActiveArena(arena)
            send(backend, [timed(.sysEx(handle))])
        }
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        let out = render(backend, seconds: 1.0)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        #expect(rms(out.l) > 0.005)  // audible, like generalUserLoadsAndSounds
        return fundamental(zip(out.l, out.r).map(+))
    }

    @Test func mtsAllCallRetunesAudibly() throws {
        // Stripped F0/F7 delivery end to end: +50 cents = ×2^(1/24) ≈ 1.0293.
        // (Unstripped, fluid_synth_sysex returns handled=0 and nothing moves.)
        let plain = try pianoC4(device: nil)
        let tuned = try pianoC4(device: 0x7F)
        print("MTS all-call: plain=\(plain)Hz tuned=\(tuned)Hz")
        #expect(plain / 261.63 > 0.99 && plain / 261.63 < 1.01)
        #expect(tuned / plain > 1.02 && tuned / plain < 1.04)
    }

    @Test func mtsAnyDeviceIdHonoredRaw() throws {
        // Vendored-FluidSynth behavior, pinned: the synth itself honors any
        // Device ID (no filtering), so a raw 0x10 packet retunes too. The
        // E19 arena rewrite to All Call is therefore contract compliance
        // (BackendEvent promises mtsTuning backends only see 0x7F), proved
        // directly by the Kit buildStreams test — not by audio contrast.
        let plain = try pianoC4(device: nil)
        let raw = try pianoC4(device: 0x10)
        print("MTS raw 0x10: plain=\(plain)Hz raw=\(raw)Hz")
        #expect(raw / plain > 1.02 && raw / plain < 1.04)
    }
}
