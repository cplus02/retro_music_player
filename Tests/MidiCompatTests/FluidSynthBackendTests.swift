// SPDX-License-Identifier: GPL-3.0-or-later
// E16: FluidSynth backend acceptance (§7.2 item 1, §9.2).
//
// Fixtures: GeneralUser GS (Vendor/SoundFonts, S01-vendored; missing = setup
// bug, tests precondition) + a programmatically packed minimal DLS (no binary
// fixture needed).

import CFluidSynth
import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private let guPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
}()

private func makeBackend(options: FluidSynthOptions = .default) throws -> FluidSynthBackend {
    precondition(
        FileManager.default.fileExists(atPath: guPath),
        "GeneralUser-GS.sf2 missing (S01 vendors it; fetch-deps.sh bug?)"
    )
    let backend = FluidSynthBackend(options: options)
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

    /// 一般 / 高音質 wiring: `.normal` must reproduce the historical
    /// 4th-order PCM (an explicit `.normal` equals `.default`), and `.high`
    /// must actually reach the voice interpolator (same input, different PCM).
    /// This asserts wiring and the untouched default path — not that HIGH
    /// sounds better.
    @Test func fluidQualitySelectsTheInterpolator() throws {
        func renderNote(_ options: FluidSynthOptions) throws -> [Float] {
            let backend = try makeBackend(options: options)
            let catalogs = try backend.loadSoundFontStack([guPath])
            let gu = try #require(catalogs.keys.first)
            select(backend, source: gu, bank: 0, program: 0)
            // Far transposition is the case interpolation order is about.
            send(backend, [timed(.noteOn(note: 84, velocity: 110))])
            let out = render(backend, seconds: 0.25)
            send(backend, [timed(.noteOff(note: 84, velocity: 64))])
            return out.l
        }
        let normal = try renderNote(.default)
        let explicitNormal = try renderNote(FluidSynthOptions(quality: .normal))
        let high = try renderNote(FluidSynthOptions(quality: .high))

        #expect(normal == explicitNormal)
        #expect(normal != high)
        #expect(maxAbs(normal) > 0.001)
        #expect(maxAbs(high) > 0.001)
        #expect(high.allSatisfy { $0.isFinite })
    }

    /// Block size must not change the signal: the device asks for 64…4096 frame
    /// chunks while the decimator keeps state across calls.
    @Test func highQualityIsBlockSizeInvariant() throws {
        func run(_ block: Int) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(quality: .high))
            let catalogs = try backend.loadSoundFontStack([guPath])
            let gu = try #require(catalogs.keys.first)
            select(backend, source: gu, bank: 0, program: 0)
            send(backend, [timed(.noteOn(note: 60, velocity: 100))])
            let out = render(backend, seconds: 0.4, blockSize: block)
            send(backend, [timed(.noteOff(note: 60, velocity: 64))])
            return out.l
        }
        let small = try run(64)
        let big = try run(4096)
        #expect(small.count == big.count)
        let n = min(small.count, big.count)
        var maxDiff: Float = 0
        for i in 0..<n { maxDiff = max(maxDiff, abs(small[i] - big[i])) }
        #expect(maxDiff < 0.05, "block 64 vs 4096 diverged by \(maxDiff)")
    }

    /// The GS host effects receive one full internal block. In `.high` that is
    /// 2× the device block, so their scratch buffers must cover it — a 4096-only
    /// buffer crashed on GS songs with 4096-frame blocks (memory trap).
    @Test func gsSystemEffectsCoverTheWholeInternalBlock() {
        // Guard for the 2026-12-29 crash: the host effects must be able to hold
        // whatever block the backend hands them. If a future tier renders more
        // than one device block per call, bufferFrames grows and this fails.
        #expect(FluidSynthBackend.bufferFrames >= FluidSynthBackend.maxBlockFrames)
        let effects = GSSystemEffects()
        effects.configure(sampleRate: 96_000)
        #expect(effects.bufferCapacity >= FluidSynthBackend.bufferFrames)
    }

    /// High quality runs at the device rate: full-size blocks must fit, the
    /// reported rate must stay 48 kHz, and the output must stay finite and audible.
    @Test func highQualityRunsAtTheDeviceRate() throws {
        let backend = try makeBackend(options: FluidSynthOptions(quality: .high))
        #expect(backend.sampleRate == 48_000)
        let catalogs = try backend.loadSoundFontStack([guPath])
        let gu = try #require(catalogs.keys.first)
        select(backend, source: gu, bank: 0, program: 0)
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        // 4096-frame blocks are the engine's contract maximum.
        let out = render(backend, seconds: 0.5, blockSize: 4096)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        #expect(out.l.count == 24_000)
        #expect(out.l.allSatisfy { $0.isFinite })
        #expect(out.r.allSatisfy { $0.isFinite })
        #expect(maxAbs(out.l) > 0.001)
        #expect(rms(Array(out.l[4_096...])) > 0.001)
    }

    @Test func guAcousticRecipesResolveOnlyInPureStacks() throws {
        let backend = try makeBackend(options: FluidSynthOptions(generalUserMappingEnabled: true))
        let catalogs = try backend.loadSoundFontStack([guPath])
        let catalog = try #require(catalogs.values.first)
        let repeated = try backend.loadSoundFontStack([guPath])
        #expect(repeated.values.first?.entries.count == catalog.entries.count)
        let resolver = PresetResolver()
        let recipes = GeneralUserRecipe.all
        #expect(recipes.count == 11)
        var mixed = catalog
        mixed.append(PresetEntry(source: .init(rawValue: 2), bank: 0, program: 0, name: "Custom"))
        for (i, recipe) in recipes.enumerated() {
            let drum = recipe.drum
            let query = PresetQuery(standard: recipe.standard, cc0: recipe.msb,
                                    program: recipe.pc, isDrumPart: drum)
            let hit = resolver.select(query, in: catalog)
            #expect(hit.bank == recipe.bank)
            #expect(Int(hit.program) == (drum ? Int(recipe.pc) : i))
            #expect(hit.isDrum == drum)
            #expect(resolver.select(query, in: mixed).bank < 130)
        }
        #expect(resolver.select(.init(standard: .mt32, program: 0), in: catalog).bank == 0)
        #expect(resolver.select(.init(standard: .xg, cc0: 127, program: 56), in: catalog).bank == 128)
        #expect(resolver.select(.init(standard: .gs, cc0: 127, program: 0), in: catalog).bank != 151)
    }

    @Test func guAcousticPreservesNativeInstrumentsAndTelephone() throws {
        let backend = try makeBackend(options: FluidSynthOptions(generalUserMappingEnabled: true))
        let catalogs = try backend.loadSoundFontStack([guPath])
        let catalog = try #require(catalogs.values.first)
        let resolver = PresetResolver()
        for pc in UInt8(0)...127 {
            for standard: MIDIStandard in [.gm1, .gs, .gm2, .xg] {
                let q = PresetQuery(standard: standard, cc0: standard == .gm2 ? 121 : 0, program: pc)
                let hit = resolver.select(q, in: catalog)
                #expect(hit.bank == 0 && hit.program == pc)
            }
        }
        let scratch = resolver.select(.init(standard: .gs, cc0: 7, program: 124), in: catalog)
        #expect(scratch.bank == 4 && scratch.program == 124)
        let phones: [(MIDIStandard, UInt8, UInt8, UInt8, UInt8)] = [
            (.gs, 1, 0, 124, 1), (.gm2, 121, 1, 124, 1), (.gs, 127, 0, 123, 0),
            (.xg, 64, 0, 64, 1), (.xg, 64, 0, 70, 1),
        ]
        for (standard, msb, lsb, pc, bank) in phones {
            let hit = resolver.select(.init(standard: standard, cc0: msb, cc32: lsb, program: pc), in: catalog)
            #expect(hit.bank == bank && hit.program == 124)
        }
    }

    @Test func guAcousticLayersSurviveDynamicLoading() throws {
        for (bank, pc, channel, note) in [(130, 0, 0, 60), (151, 1, 9, 36), (151, 1, 9, 41), (151, 0, 9, 29)] {
            func play(dynamic: Bool) throws -> [Float] {
                let backend = FluidSynthBackend(options: FluidSynthOptions(generalUserMappingEnabled: true))
                try backend.configure(sampleRate: 48_000, dynamicSampleLoading: dynamic)
                let catalogs = try backend.loadSoundFontStack([guPath])
                let source = try #require(catalogs.keys.first)
                let key = FluidPresetKey(source: source, bank: UInt16(bank), program: UInt8(pc))
                if dynamic { #expect(backend.pinPresets([key]) == 1) }
                select(backend, source: source, bank: key.bank, program: key.program, channel: UInt8(channel))
                send(backend, [timed(.noteOn(note: UInt8(note), velocity: 100), channel: UInt8(channel))])
                let result = render(backend, seconds: 0.25)
                #expect(rms(result.l) + rms(result.r) > 0.00001)
                #expect(backend.drainPendingPresetRequests().isEmpty)
                return result.l + result.r
            }
            let full = try play(dynamic: false)
            let pinned = try play(dynamic: true)
            #expect(full.elementsEqual(pinned))
        }
    }

    @Test func guUpgradedRecipesPinAndStayHeadroomSafe() throws {
        let drumKeys: [(bank: UInt16, pc: UInt8, note: UInt8)] = [
            (151, 0, 29), (151, 0, 91), (151, 1, 62), (151, 1, 63),
        ]
        for target in drumKeys {
            let recipe = try #require(
                GeneralUserRecipe.all.first { $0.bank == target.bank && $0.pc == target.pc }
            )
            let base = Int(target.note) * 26
            #expect(abs(recipe.values[base + 5]) <= 64)
            #expect(abs(recipe.values[base + 11]) <= 64)
        }

        for idx in 2...8 {
            let recipe = GeneralUserRecipe.all[idx]
            #expect(abs(recipe.values[5]) <= 64)
            #expect(abs(recipe.values[11]) <= 64)
        }
        let targets: [(bank: UInt16, pc: UInt8, channel: UInt8, note: UInt8)] =
            (2...8).map { (130, UInt8($0), 0, 60) }
            + drumKeys.map { ($0.bank, $0.pc, 9, $0.note) }

        for target in targets {
            func play(dynamic: Bool) throws -> (l: [Float], r: [Float]) {
                let backend = FluidSynthBackend(options: FluidSynthOptions(generalUserMappingEnabled: true))
                try backend.configure(sampleRate: 48_000, dynamicSampleLoading: dynamic)
                let catalogs = try backend.loadSoundFontStack([guPath])
                let source = try #require(catalogs.keys.first)
                let key = FluidPresetKey(source: source, bank: target.bank, program: target.pc)
                if dynamic { #expect(backend.pinPresets([key]) == 1) }
                select(backend, source: source, bank: key.bank, program: key.program, channel: target.channel)
                send(backend, [timed(.noteOn(note: target.note, velocity: 127), channel: target.channel)])
                let result = render(backend, seconds: 0.6)
                #expect(backend.drainPendingPresetRequests().isEmpty)
                return result
            }
            let full = try play(dynamic: false)
            let pinned = try play(dynamic: true)
            let fullFlat = full.l + full.r
            let pinnedFlat = pinned.l + pinned.r
            let peak = max(maxAbs(full.l), maxAbs(full.r))
            let totalRMS = rms(full.l) + rms(full.r)
            #expect(fullFlat.elementsEqual(pinnedFlat))
            #expect(totalRMS > 0.0005)
            #expect(peak < 0.98)
        }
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
            // Reset leaves the send closed. Request an unambiguous tail.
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

    @Test func nativeReverbPreLPFIsWetOnlyAndLocalToOnePort() throws {
        func note(filterPort: UInt8?, sendLevel: UInt8) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            for port: UInt8 in 0...1 {
                backend.reset(port: port, standard: .gs)
                var fx = EffectParameters.fluidSynthDefault
                fx.chorusLevel = 0
                fx.gsReverbPreLPF = filterPort == port ? 7 : 0
                backend.setEffectParameters(port: port, fx)
            }
            select(backend, source: source, bank: 0, program: 0)
            send(backend, [timed(.controlChange(controller: 91, value: sendLevel)),
                           timed(.noteOn(note: 84, velocity: 110))])
            return render(backend, seconds: 0.4).l
        }
        let dry = try note(filterPort: nil, sendLevel: 0)
        let filteredDry = try note(filterPort: 0, sendLevel: 0)
        #expect(maxDiff(dry, filteredDry) == 0)
        let plain = try note(filterPort: nil, sendLevel: 127)
        let other = try note(filterPort: 1, sendLevel: 127)
        #expect(maxDiff(plain, other) == 0)
        let filtered = try note(filterPort: 0, sendLevel: 127)
        #expect(maxDiff(plain, filtered) > 0.00001)
        // Subtract identical dry audio to compare only the hall's return.
        #expect(rms(zip(filtered, dry).map(-)) < rms(zip(plain, dry).map(-)))
    }

    @Test func nativeCC91GatesSF2SendsWithoutCuttingTheTail() throws {
        func tail(sendLevel: UInt8?, stopVoice: Bool = false) throws -> [Float] {
            let backend = try makeBackend()
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: .gs)
            var hall = EffectParameters.fluidSynthDefault
            hall.chorusLevel = 0
            backend.setEffectParameters(port: 0, hall)
            select(backend, source: source, bank: 0, program: 0)
            // Force a nonzero SF2 reverb generator independently of the preset.
            send(backend, [timed(.sf2Generator(gen: 16, data: 8192 + 500))])
            if let sendLevel {
                send(backend, [timed(.controlChange(controller: 91, value: sendLevel))])
            }
            send(backend, [timed(.noteOn(note: 60, velocity: 100))])
            #expect(rms(render(backend, seconds: 0.2).l) > 0.001)
            // At a 64-frame boundary, closing the send on a held voice must
            // leave exactly the same hall tail as stopping the voice here.
            if stopVoice {
                backend.allSoundOff(port: 0)
            } else {
                send(backend, [timed(.controlChange(controller: 91, value: 0))])
            }
            _ = render(backend, seconds: 0.2)
            backend.allSoundOff(port: 0)
            return render(backend, seconds: 0.2).l
        }
        let unsent = try tail(sendLevel: nil)
        let zero = try tail(sendLevel: 0)
        #expect(maxAbs(zero) < 1e-6)
        let wet = try tail(sendLevel: 40, stopVoice: true)
        let stopped = try tail(sendLevel: 40)
        #expect(rms(wet) > 0.0001)
        #expect(maxDiff(unsent, stopped) < 1e-6)
        #expect(maxDiff(stopped, wet) < 1e-6)
    }

    @Test func xgFluidWetOnlyAndPortIsolation() throws {
        func note(_ fx: EffectParameters, sendLevel: UInt8, port: UInt8 = 0,
                  standard: MIDIStandard = .xg, controller: UInt8 = 94) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: standard)
            backend.reset(port: 1, standard: .xg)
            backend.setEffectParameters(port: port, fx)
            select(backend, source: source, bank: 0, program: 0)
            send(backend, [timed(.controlChange(controller: controller, value: sendLevel)),
                           timed(.noteOn(note: 60, velocity: 100))])
            return render(backend, seconds: 0.55).l
        }
        var fx = EffectParameters.fluidSynthDefault
        let dry = try note(fx, sendLevel: 0)
        fx.xg[0x5A] = 1
        fx.xg[0x40] = 5; fx.xg[0x41] = 0
        let wet = try note(fx, sendLevel: 100)
        #expect(maxDiff(dry, wet) > 0.0001)
        #expect(wet.prefix(4800).elementsEqual(dry.prefix(4800)))
        #expect(try note(fx, sendLevel: 0) == dry)
        #expect(try note(fx, sendLevel: 100, port: 1) == dry)
        #expect(try note(fx, sendLevel: 100, standard: .gm1) == dry)
        fx.xg[0x56] = 0
        #expect(try note(fx, sendLevel: 100) == dry)
        for (base, cc, type): (Int, UInt8, UInt8) in [(0, 91, 1), (0x20, 93, 0x41)] {
            fx = .fluidSynthDefault
            fx.xg[base] = type; fx.xg[base + 1] = 0
            #expect(try note(fx, sendLevel: 0, controller: cc) == dry)
            let on = try note(fx, sendLevel: 100, controller: cc)
            #expect(maxDiff(dry, on) > 0.0001)
            fx.xg[base] = 0
            #expect(try note(fx, sendLevel: 100, controller: cc) == dry)
        }
    }

    @Test func nativeSendsAndGSSystemEffects() throws {
        func note(_ events: [TimedBackendEvent], _ standard: MIDIStandard = .gs,
                  _ effects: EffectParameters = .fluidSynthDefault) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            #expect(!backend.capabilities.contains(.variationEffect))
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: standard)
            backend.setEffectParameters(port: 0, effects)
            select(backend, source: source, bank: 0, program: 0)
            send(backend, events)
            send(backend, [timed(.noteOn(note: 60, velocity: 100))])
            return render(backend, seconds: 0.5).l
        }
        let plain = try note([])
        #expect(rms(plain) > 0.001)
        let zero = try note([timed(.controlChange(controller: 91, value: 0))])
        #expect(maxDiff(plain, zero) > 0.0001)
        let forty = try note([timed(.controlChange(controller: 91, value: 40))])
        let eighty = try note([timed(.controlChange(controller: 91, value: 80))])
        #expect(maxDiff(plain, forty) == 0)
        #expect(maxDiff(eighty, zero) > maxDiff(forty, zero))
        let delay = try note([timed(.controlChange(controller: 94, value: 127))])
        #expect(maxDiff(plain, delay) > 0.0001)
        let xg = try note([timed(.controlChange(controller: 94, value: 127))], .xg)
        #expect(maxDiff(zero, xg) == 0)
        // Chase restores the rack before the controller replay. Only GS routes CC94 to Delay.
        let sends = [timed(.controlChange(controller: 91, value: 0)),
                     timed(.controlChange(controller: 94, value: 127))]
        var chase = EffectParameters.fluidSynthDefault
        chase.chaseStandard = .gs
        let enteredGS = try note(sends, .gm1, chase)
        #expect(maxDiff(enteredGS, zero) > 0.0001)
        #expect(try maxDiff(enteredGS, note(sends, .gs)) == 0)
        chase.chaseStandard = .gm1
        #expect(try maxDiff(zero, note(sends, .gs, chase)) == 0)
        var fx = EffectParameters.fluidSynthDefault
        fx.gsEQ[1] = 76
        let boosted = try note([], .gs, fx)
        #expect(maxDiff(plain, boosted) > 0.0001)
        fx.gsEQParts = 0xFFFE
        let bypass = try note([], .gs, fx)
        #expect(maxDiff(plain, bypass) == 0)
        fx.chorusProgram = 7
        let noSend = try note([], .gs, fx)
        let short = try note([timed(.controlChange(controller: 93, value: 127))], .gs, fx)
        #expect(maxDiff(short, noSend) > 0.0001)
        let other = try note([timed(.controlChange(controller: 93, value: 127), channel: 1)], .gs, fx)
        #expect(maxDiff(other, noSend) == 0)
        let wet = try note([timed(.controlChange(controller: 91, value: 127))])
        #expect(maxDiff(plain, wet) > 0.001)
    }

    @Test(arguments: [EffectParameters.ReverbType.plate, .delay])
    func fallbackReplacesNativeReverbAndHonorsGSDefaultCC91(type: EffectParameters.ReverbType) throws {
        var params = EffectParameters.fluidSynthDefault
        params.reverbType = type
        params.reverbDelayTimeMs = 125  // not the 280 ms default or the CC94 delay
        params.chorusLevel = 0
        var off = params
        off.reverbType = .off

        func note(
            _ fx: EffectParameters, beforeReset: [TimedBackendEvent] = [],
            before: [TimedBackendEvent] = [], after: [TimedBackendEvent] = []
        ) throws -> (l: [Float], r: [Float]) {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            send(backend, beforeReset)
            backend.reset(port: 0, standard: .gs)
            select(backend, source: source, bank: 0, program: 0)
            send(backend, before)
            backend.setEffectParameters(port: 0, fx)
            send(backend, after + [timed(.noteOn(note: 60, velocity: 100))])
            return render(backend, seconds: 0.4)
        }

        let dry = try note(off)
        let mute = [timed(.controlChange(controller: 91, value: 0))]
        let initial = try note(params, beforeReset: mute)
        let forty = try note(params, after: [timed(.controlChange(controller: 91, value: 40))])
        let zero = try note(params, after: mute)
        #expect(rms(dry.l) > 0.001)
        #expect(maxDiff(initial.l, dry.l) > 0.0001)
        #expect(maxDiff(initial.l, forty.l) == 0 && maxDiff(initial.r, forty.r) == 0)
        #expect(maxDiff(zero.l, dry.l) == 0 && maxDiff(zero.r, dry.r) == 0)
        let cc91 = [timed(.controlChange(controller: 91, value: 127))]
        // Neither a previous song's send nor the same channel on another port can feed this note.
        let isolated = try note(
            params, beforeReset: cc91,
            before: mute + [timed(.controlChange(controller: 91, value: 127), port: 1)],
            after: [timed(.controlChange(controller: 94, value: 127))])
        // The GS system delay must still sound, but it must not leak into CC91.
        let onlyDelay = try note(off, after: [timed(.controlChange(controller: 94, value: 127))])
        #expect(maxDiff(onlyDelay.l, dry.l) > 0.0001)
        #expect(maxDiff(isolated.l, onlyDelay.l) == 0 && maxDiff(isolated.r, onlyDelay.r) == 0)
        let early = try note(params, before: cc91)
        let wet = try note(params, after: cc91)
        #expect(maxDiff(early.l, wet.l) == 0 && maxDiff(early.r, wet.r) == 0)
        #expect(maxDiff(wet.l, dry.l) > 0.001)
        if type == .delay {
            let onset = Int(params.reverbDelayTimeMs) * 48
            #expect(wet.l.prefix(onset) == dry.l.prefix(onset))
            #expect(wet.r.prefix(onset) == dry.r.prefix(onset))
            let firstEcho = onset..<(onset + 2400)
            #expect(maxDiff(Array(wet.l[firstEcho]), Array(dry.l[firstEcho])) > 0.001)
        }

        // The entire return must be the unit's, not a native hall layered on top.
        let unit = PortEffectsUnit()
        let count = dry.l.count
        unit.configure(sampleRate: 48_000, maxBlockFrames: count)
        unit.snapParameters(params)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        unit.addChannelDry(channel: 0, left: dry.l, right: dry.r, count: count)
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        unit.mix(intoLeft: &left, intoRight: &right, count: count)
        #expect(maxDiff(wet.l, left) < 0.000001)
        #expect(maxDiff(wet.r, right) < 0.000001)

        // CC93 still feeds exactly one native chorus, even with a fallback selected.
        params.chorusLevel = 1
        off.chorusLevel = 1
        let cc93 = [timed(.controlChange(controller: 93, value: 127))]
        let native = try note(off, after: cc93)
        let chorus = try note(params, after: mute + cc93)
        #expect(maxDiff(native.l, dry.l) > 0.001)
        #expect(maxDiff(chorus.l, native.l) == 0 && maxDiff(chorus.r, native.r) == 0)
    }

    @Test func nativeResetClearsOnlyItsOwnTail() throws {
        try checkPortReset()
    }

    @Test(arguments: [EffectParameters.ReverbType.plate, .delay])
    func fallbackResetClearsOnlyItsOwnTail(type: EffectParameters.ReverbType) throws {
        var params = EffectParameters.fluidSynthDefault
        params.reverbType = type
        params.chorusLevel = 0
        try checkPortReset(fallback: params)
    }

    private func checkPortReset(fallback: EffectParameters? = nil) throws {
        func tail(reset: UInt8?, chase: MIDIStandard? = nil) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 3, standard: .gs)
            if let fallback { backend.setEffectParameters(port: 3, fallback) }
            select(backend, source: source, bank: 0, program: 0, port: 3, channel: 6)
            send(backend, [
                timed(.controlChange(controller: 91, value: 127), port: 3, channel: 6),
                timed(.noteOn(note: 60, velocity: 100), port: 3, channel: 6),
            ])
            _ = render(backend, seconds: 0.5)
            backend.allSoundOff(port: 3)
            _ = render(backend, seconds: 0.051)  // partial 64-frame quantum
            if let reset { backend.reset(port: reset, standard: .gs) }
            if let chase {
                var fx = fallback ?? .fluidSynthDefault
                fx.chaseStandard = chase
                backend.setEffectParameters(port: 3, fx)
            }
            // Re-enter the same algorithm so bypass alone cannot hide a stale tail.
            if reset == 3, let fallback { backend.setEffectParameters(port: 3, fallback) }
            return render(backend, seconds: 0.3).l
        }
        let untouched = try tail(reset: nil)
        let other = try tail(reset: 2)
        let own = try tail(reset: 3)
        #expect(rms(untouched) > 0.0001)
        #expect(maxDiff(other, untouched) == 0)
        #expect(maxAbs(own) < 0.000001)
        // A same-mode loop keeps its tail; crossing GS → GM resets the rack even for the same program.
        #expect(try maxDiff(tail(reset: nil, chase: .gs), untouched) == 0)
        #expect(try maxAbs(tail(reset: nil, chase: .gm1)) < 0.000001)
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

    /// Dry one-second render of a piano C4 on channel 0 after `prelude`
    /// (reverb/chorus/delay sends off so only the voice itself is compared).
    private func pianoNote(
        prelude: [TimedBackendEvent], resetFirst: Bool = true
    ) throws -> [Float] {
        let backend = try makeBackend()
        let gu = try backend.loadSoundFontStack([guPath]).keys.first!
        if resetFirst { backend.reset(port: 0, standard: .gm1) }
        select(backend, source: gu, bank: 0, program: 0)
        send(
            backend,
            [
                timed(.controlChange(controller: 91, value: 0)),
                timed(.controlChange(controller: 93, value: 0)),
                timed(.controlChange(controller: 94, value: 0)),
            ] + prelude + [timed(.noteOn(note: 60, velocity: 100))])
        let out = render(backend, seconds: 1.0)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        return zip(out.l, out.r).map(+)
    }

    private func maxDiff(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    /// CC76–78（顫音）仍原樣當一般 CC 送入：上游預設調變器不使用它們，聲音位元不變。
    @Test func cc76to78RawDoNotChangeSound() throws {
        let plain = try pianoNote(prelude: [])
        var cmds: [TimedBackendEvent] = []
        for c: UInt8 in 76...78 {
            cmds.append(timed(.controlChange(controller: c, value: 0)))
            cmds.append(timed(.controlChange(controller: c, value: 127)))
        }
        let touched = try pianoNote(prelude: cmds)
        #expect(rms(plain) > 0.001)
        #expect(maxDiff(plain, touched) == 0)
    }

    /// CC71–75 換成 generator 偏移：CC73 起音（GS／XG 原機會縮短短音起音）。
    /// 值 64 為中心＝無偏移；37 → 起音縮短（−1519 timecent）；CC121 風格重設後歸零。
    @Test func cc71to75MapToGenerators() throws {
        let backend = try makeBackend()
        _ = try backend.loadSoundFontStack([guPath])
        let table: [(cc: UInt8, gen: UInt32, scale: Float)] = [
            (71, GEN_FILTERQ.rawValue, 200), (72, GEN_VOLENVRELEASE.rawValue, 3600),
            (73, GEN_VOLENVATTACK.rawValue, 3600), (74, GEN_FILTERFC.rawValue, 9600),
            (75, GEN_VOLENVDECAY.rawValue, 3600),
        ]
        for row in table {
            let gen = Int32(bitPattern: row.gen)
            send(backend, [timed(.controlChange(controller: row.cc, value: 64))])
            #expect(backend.channelGenForTesting(channel: 0, param: gen) == 0)
            send(backend, [timed(.controlChange(controller: row.cc, value: 37))])
            #expect(
                backend.channelGenForTesting(channel: 0, param: gen)
                    == Float(37 - 64) / 64 * row.scale)
            send(backend, [timed(.controlChange(controller: row.cc, value: 127))])
            #expect(
                backend.channelGenForTesting(channel: 0, param: gen)
                    == Float(127 - 64) / 64 * row.scale)
        }
        backend.reset(port: 0, standard: .xg)
        for row in table {
            #expect(
                backend.channelGenForTesting(channel: 0, param: Int32(bitPattern: row.gen)) == 0)
        }
    }

    /// CC73 縮短起音後，短音在 100 ms 內的能量增加（馬蹄般的悶音變成清楚的起音）。
    @Test func shortAttackCC73RaisesEarlyEnergy() throws {
        func early(_ cc73: UInt8) throws -> Float {
            let backend = try makeBackend()
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            select(backend, source: gu, bank: 0, program: 49)
            send(
                backend,
                [
                    timed(.controlChange(controller: 91, value: 0)),
                    timed(.controlChange(controller: 93, value: 0)),
                    timed(.controlChange(controller: 73, value: cc73)),
                    timed(.noteOn(note: 65, velocity: 100)),
                ])
            let out = render(backend, seconds: 0.1)
            return rms(zip(out.l, out.r).map(+))
        }
        let slow = try early(64)
        let fast = try early(37)
        let slower = try early(100)
        #expect(fast > slow * 1.3)
        #expect(slower < slow)
    }

    /// RPN 00 05 預設＝50 音分（0 半音 + LSB 64）：reset 後 CC1 調變輪必須有顫音
    /// （舊版 reset 寫 0/0 → 深度 0 → CC1 完全失效）。
    @Test func modWheelVibratoWorksAfterReset() throws {
        let cc1Off = try pianoNote(prelude: [timed(.controlChange(controller: 1, value: 0))])
        let cc1On = try pianoNote(prelude: [timed(.controlChange(controller: 1, value: 127))])
        #expect(rms(cc1Off) > 0.001)
        // 預設深度 50 音分 → 波形明顯偏離無顫音版本。
        #expect(maxDiff(cc1Off, cc1On) > 0.05 * maxAbs(cc1Off))
        // 前提對照：深度明確設 0/0 時 CC1=127 與 CC1=0 位元相同（舊 bug 的狀態）。
        let zeroDepth = try pianoNote(prelude: [
            timed(.modDepthRange(semitones: 0, cents: 0)),
            timed(.controlChange(controller: 1, value: 127)),
        ])
        #expect(maxDiff(cc1Off, zeroDepth) == 0)
        // Chase/狀態重送 (0, 64) 與 reset 預設等價。
        let explicitDefault = try pianoNote(prelude: [
            timed(.modDepthRange(semitones: 0, cents: 64)),
            timed(.controlChange(controller: 1, value: 127)),
        ])
        #expect(maxDiff(cc1On, explicitDefault) == 0)
        // 汙染後再 reset 回到預設深度。
        let backend = try makeBackend()
        let gu = try backend.loadSoundFontStack([guPath]).keys.first!
        send(backend, [timed(.modDepthRange(semitones: 0, cents: 0))])
        backend.reset(port: 0, standard: .gm1)
        select(backend, source: gu, bank: 0, program: 0)
        send(
            backend,
            [
                timed(.controlChange(controller: 91, value: 0)),
                timed(.controlChange(controller: 93, value: 0)),
                timed(.controlChange(controller: 94, value: 0)),
                timed(.controlChange(controller: 1, value: 127)),
                timed(.noteOn(note: 60, velocity: 100)),
            ])
        let out = render(backend, seconds: 1.0)
        let afterReset = zip(out.l, out.r).map(+)
        #expect(maxDiff(cc1On, afterReset) == 0)
    }

    /// Each port is its own 16-channel basic-channel group: Mono/Omni CCs (124–127)
    /// on one port must not reach the others, and must work on ports 1–3 too.
    /// (Upstream default = ONE group of 64 channels at channel 0.)
    @Test func basicChannelGroupsArePerPort() throws {
        func chord(port: UInt8, prelude: [TimedBackendEvent]) throws -> [Float] {
            let backend = try makeBackend()
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            for p: UInt8 in 0..<4 { backend.reset(port: p, standard: .gm1) }
            select(backend, source: gu, bank: 0, program: 0, port: port)
            send(
                backend,
                [
                    timed(.controlChange(controller: 91, value: 0), port: port),
                    timed(.controlChange(controller: 93, value: 0), port: port),
                ])
            send(backend, prelude)
            send(
                backend,
                [
                    timed(.noteOn(note: 60, velocity: 100), port: port),
                    timed(.noteOn(note: 67, velocity: 100), port: port),
                ])
            let out = render(backend, seconds: 0.5)
            return zip(out.l, out.r).map(+)
        }
        func monoOn(port: UInt8) -> [TimedBackendEvent] {
            [
                timed(.controlChange(controller: 124, value: 0), port: port),
                timed(.controlChange(controller: 126, value: 0), port: port),
            ]
        }
        let poly = try chord(port: 1, prelude: [])
        #expect(rms(poly) > 0.001)
        // Port 0 goes Mono: port 1 stays polyphonic (bit-identical chord).
        let afterPort0Mono = try chord(port: 1, prelude: monoOn(port: 0))
        #expect(maxDiff(poly, afterPort0Mono) == 0)
        // Port 1 itself goes Mono: its chord now collapses (its own group answers).
        let port1Mono = try chord(port: 1, prelude: monoOn(port: 1))
        #expect(maxDiff(poly, port1Mono) > 0.01 * maxAbs(poly))
    }

    // 0xx: GS defaults, 1xx: GS alternate programs, 2xx: XG system buses.
    @Test func mappedDrumUsesSourceKeyForNRPN() throws {
        func hit(_ source: UInt8?) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: .xg)
            send(backend, [timed(.setDrumChannel(true), channel: 9)])
            select(backend, source: gu, bank: 128, program: 0, channel: 9)
            var note = timed(.noteOn(note: 38, velocity: 110), channel: 9)
            note.sourceDrumKey = source
            send(backend, [timed(.drumKeyParameter(key: 29, parameter: .level, value: 0), channel: 9), note])
            return render(backend, seconds: 0.2).l
        }
        let reference = try hit(nil)
        #expect(rms(reference) > 0.0001)
        #expect(try rms(hit(29)) < rms(reference) * 0.001)
    }

    @Test(arguments: [91, 93, 94, 191, 193, 291, 293, 294, 391, 393])
    func drumSendOnlyChangesTheAddressedKey(_ mode: Int) throws {
        let cc = UInt8(mode % 100)
        let sendParameter: DrumKeyParameter = cc == 91 ? .reverbSend : cc == 93 ? .chorusSend : .delaySend
        let xg = mode >= 200
        func snare(_ part: UInt8, key: UInt8? = nil, amount: UInt8 = 0) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: xg ? .xg : .gs)
            var fx = EffectParameters.fluidSynthDefault
            if xg {
                fx.xg[0] = 1; fx.xg[1] = 0
                fx.xg[0x20] = 0x41; fx.xg[0x21] = 0
                fx.xg[0x40] = 5; fx.xg[0x41] = 0; fx.xg[0x5A] = 1
                if mode >= 300 {
                    fx.xg[0x5A] = 0; fx.xg[0x5B] = 9
                    fx.xg[0x54] = 0; fx.xg[0x55] = 127
                }
            }
            if mode == 191 { fx.reverbType = .plate }
            if mode == 193 { fx.chorusProgram = 7 }
            backend.setEffectParameters(port: 0, fx)
            send(backend, [timed(.setDrumChannel(true), channel: 9)])
            select(backend, source: gu, bank: 128, program: 0, channel: 9)
            if let key {
                send(backend, [timed(.drumKeyParameter(key: key, parameter: sendParameter, value: amount), channel: 9)])
            }
            send(backend, [timed(.controlChange(controller: 91, value: 0), channel: 9),
                           timed(.controlChange(controller: cc, value: part), channel: 9),
                           timed(.noteOn(note: 38, velocity: 110), channel: 9)])
            return render(backend, seconds: 0.6).l
        }
        let dry = try snare(0)
        let wet = try snare(127)
        #expect(maxDiff(dry, wet) > 0.00001)
        #expect(try maxDiff(dry, snare(127, key: 38)) < 0.000001)
        #expect(try maxDiff(wet, snare(127, key: 36)) < 0.000001)
        if xg {
            // Native tap includes the part CC: do not apply it a second time.
            #expect(try maxDiff(snare(64), snare(64, key: 38, amount: 127)) < 0.000001)
        }
    }

    @Test func gsDrumLevelTracksSC88CurveAndResets() throws {
        let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
        let source = try backend.loadSoundFontStack([guPath]).keys.first!
        func hit(_ standard: MIDIStandard, _ level: UInt8?, chase: MIDIStandard? = nil) -> Float {
            backend.reset(port: 0, standard: standard)
            if let chase {
                var fx = EffectParameters.fluidSynthDefault
                fx.chaseStandard = chase
                backend.setEffectParameters(port: 0, fx)
            }
            send(backend, [timed(.setDrumChannel(true), channel: 9)])
            select(backend, source: source, bank: 128, program: 0, channel: 9)
            send(backend, [timed(.controlChange(controller: 91, value: 0), channel: 9)])
            if let level {
                send(backend, [timed(.drumKeyParameter(key: 38, parameter: .level, value: level), channel: 9)])
            }
            send(backend, [timed(.noteOn(note: 38, velocity: 105), channel: 9)])
            return rms(render(backend, seconds: 0.6).l)
        }
        let full = hit(.gs, 127)
        #expect(full > 0.0001)
        #expect(abs(hit(.gs, nil) / full - 1) < 0.001)
        #expect(hit(.gs, 0) < 0.000001)
        for level: UInt8 in [16, 32, 64, 96, 112] {
            let ratio = Float(level) / 127
            #expect(abs(hit(.gs, level) / full - ratio * ratio) < 0.001)
        }
        let gm = hit(.gm1, 127)
        #expect(abs(hit(.gm1, 64) / gm - 64.0 / 127) < 0.001)
        let half: Float = 64.0 / 127
        for other: MIDIStandard in [.gm1, .xg] {
            #expect(abs(hit(other, 64, chase: .gs) / full - half * half) < 0.001)
            #expect(abs(hit(.gs, 64, chase: other) / gm - half) < 0.001)
        }
    }

    @Test func fluidDrumOverridesAreKeyLocalAndClearable() throws {
        func kick(overrides: Bool, key: UInt8 = 36, clear: Bool = false) throws -> [Float] {
            let backend = try makeBackend(options: FluidSynthOptions(proFXEnabled: true))
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: .gm1)
            send(backend, [timed(.setDrumChannel(true), channel: 9)])
            select(backend, source: gu, bank: 128, program: 0, channel: 9)
            send(
                backend,
                [
                    timed(.controlChange(controller: 91, value: 0), channel: 9),
                    timed(.controlChange(controller: 93, value: 0), channel: 9),
                ])
            if overrides {
                send(
                    backend,
                    [
                        timed(
                            .drumKeyParameter(key: key, parameter: .pitchCoarse, value: 76),
                            channel: 9),
                        timed(
                            .drumKeyParameter(key: key, parameter: .level, value: 20), channel: 9),
                        timed(.drumKeyParameter(key: key, parameter: .pan, value: 1), channel: 9),
                    ])
                if clear { backend.clearDrumKeyParameters(port: 0) }
            }
            send(backend, [timed(.noteOn(note: 36, velocity: 100), channel: 9)])
            let out = render(backend, seconds: 0.6)
            send(backend, [timed(.noteOff(note: 36, velocity: 64), channel: 9)])
            return zip(out.l, out.r).map(+)
        }
        let plain = try kick(overrides: false)
        let withParams = try kick(overrides: true)
        #expect(rms(plain) > 0.001)
        #expect(rms(withParams) < rms(plain) * 0.5)
        #expect(try maxDiff(plain, kick(overrides: true, key: 37)) == 0)
        #expect(try maxDiff(plain, kick(overrides: true, clear: true)) == 0)
    }

    /// Right/left RMS ratio in dB of a centre-panned (CC10 = 64) piano note.
    private func pianoRightMinusLeftDB(
        _ backend: FluidSynthBackend, gu: PresetSourceID
    ) -> (db: Double, left: Float, right: Float) {
        select(backend, source: gu, bank: 0, program: 0)
        // Isolate dry channel balance, including presets with their own chorus send.
        var dry = EffectParameters.fluidSynthDefault
        dry.reverbLevel = 0
        dry.chorusLevel = 0
        backend.setEffectParameters(port: 0, dry)
        send(
            backend,
            [
                timed(.controlChange(controller: 91, value: 0)),
                timed(.controlChange(controller: 93, value: 0)),
                timed(.controlChange(controller: 94, value: 0)),
                timed(.controlChange(controller: 10, value: 64)),
                timed(.noteOn(note: 60, velocity: 100)),
            ])
        let out = render(backend, seconds: 0.6)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        let l = rms(out.l)
        let r = rms(out.r)
        return (20 * log10(Double(max(r, 1e-9)) / Double(max(l, 1e-9))), l, r)
    }

    /// Balance regression: StateChaser used to replay CC8 = 0 (hard left) into
    /// every channel, which removed the right channel of every dry voice
    /// (−96 dB). The chase defaults (CC8 = 64, CC43 = 127, CC70/79 = 64) keep
    /// a centre-panned note balanced; CC8 = 0 is the broken premise.
    @Test func balanceDefaultsKeepCentrePannedNoteBalanced() throws {
        let backend = try makeBackend()
        let gu = try backend.loadSoundFontStack([guPath]).keys.first!
        backend.reset(port: 0, standard: .gm1)
        // Premise: hard-left balance silences the right channel.
        send(backend, [timed(.controlChange(controller: 8, value: 0))])
        let broken = pianoRightMinusLeftDB(backend, gu: gu)
        #expect(broken.left > 0.003)
        #expect(broken.db < -40, "premise: CC8=0 must kill the right channel")
        // What the chase now sends for an untouched channel.
        backend.reset(port: 0, standard: .gm1)
        send(
            backend,
            [
                timed(.controlChange(controller: 8, value: 64)),
                timed(.controlChange(controller: 43, value: 127)),
                timed(.controlChange(controller: 70, value: 64)),
                timed(.controlChange(controller: 79, value: 64)),
            ])
        let ok = pianoRightMinusLeftDB(backend, gu: gu)
        #expect(ok.left > 0.003 && ok.right > 0.003)
        #expect(abs(ok.db) < 3, "centre note must be balanced, got \(ok.db) dB")
    }

    /// The synth instance is reused across songs: `reset` must recover from a
    /// leftover CC8 = 0 (and the other LSB / sound-controller leftovers).
    @Test func resetRestoresBalanceAfterHardLeft() throws {
        let backend = try makeBackend()
        let gu = try backend.loadSoundFontStack([guPath]).keys.first!
        backend.reset(port: 0, standard: .gm1)
        let dirty: [TimedBackendEvent] = [
            timed(.controlChange(controller: 8, value: 0)),
            timed(.controlChange(controller: 43, value: 0)),
            timed(.controlChange(controller: 70, value: 0)),
            timed(.controlChange(controller: 79, value: 0)),
        ]
        send(backend, dirty)
        #expect(pianoRightMinusLeftDB(backend, gu: gu).db < -40)
        backend.reset(port: 0, standard: .gm1)
        let after = pianoRightMinusLeftDB(backend, gu: gu)
        #expect(abs(after.db) < 3, "reset left CC8 hard-left: \(after.db) dB")
        // Reset is per port and per channel: channel 7 was dirtied too.
        backend.reset(port: 0, standard: .gm1)
        send(backend, [timed(.controlChange(controller: 8, value: 0), channel: 7)])
        backend.reset(port: 0, standard: .gm1)
        select(backend, source: gu, bank: 0, program: 0, channel: 7)
        send(
            backend,
            [
                timed(.controlChange(controller: 91, value: 0), channel: 7),
                timed(.controlChange(controller: 93, value: 0), channel: 7),
                timed(.noteOn(note: 60, velocity: 100), channel: 7),
            ])
        let out = render(backend, seconds: 0.6)
        send(backend, [timed(.noteOff(note: 60, velocity: 64), channel: 7)])
        #expect(abs(20 * log10(Double(rms(out.r)) / Double(rms(out.l)))) < 3)
    }

    @Test func resetClearsChannelPressureOnlyOnTheTargetPort() throws {
        func note(port: UInt8, pressured: Bool, resetPort: UInt8?) throws -> [Float] {
            let backend = try makeBackend()
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            for p: UInt8 in 0...1 { backend.reset(port: p, standard: .gm1) }
            select(backend, source: source, bank: 0, program: 80, port: port)
            if pressured { send(backend, [timed(.channelPressure(127), port: port)]) }
            if let resetPort { backend.reset(port: resetPort, standard: .gm1) }
            send(
                backend,
                [
                    timed(.controlChange(controller: 91, value: 0), port: port),
                    timed(.noteOn(note: 60, velocity: 100), port: port),
                ])
            return render(backend, seconds: 0.2).l
        }
        let clean = try note(port: 0, pressured: false, resetPort: nil)
        let pressured = try note(port: 0, pressured: true, resetPort: nil)
        #expect(maxDiff(clean, pressured) > 0.001, "fixture must respond to channel pressure")
        let resetTarget = try note(port: 0, pressured: true, resetPort: 0)
        let resetNeighbor = try note(port: 0, pressured: true, resetPort: 1)
        #expect(maxDiff(clean, resetTarget) == 0)
        #expect(maxDiff(pressured, resetNeighbor) == 0)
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

    /// Piano C4 fundamental after an MTS edit of tuning 0/5 (+50 cents on key 60) and
    /// optional extra events (RPN 00 03 style `tuningSelect`, port reset ...).
    private func pianoC4Tuning5(
        _ extra: [TimedBackendEvent], resetPort0: Bool = false
    ) throws -> Double {
        let backend = try makeBackend()
        let gu = try backend.loadSoundFontStack([guPath]).keys.first!
        select(backend, source: gu, bank: 0, program: 0)
        var arena = PayloadArena()
        let packet: [UInt8] = [
            0xF0, 0x7F, 0x7F, 0x08, 0x02, 0x05, 0x01, 0x3C, 0x3C, 0x40, 0x00, 0xF7,
        ]
        let handle = SysExHandle(slice: arena.append(packet))
        backend.setActiveArena(arena)
        send(backend, [timed(.sysEx(handle))] + extra)
        if resetPort0 {
            backend.reset(port: 0, standard: .gm1)
            select(backend, source: gu, bank: 0, program: 0)
        }
        send(backend, [timed(.noteOn(note: 60, velocity: 100))])
        let out = render(backend, seconds: 1.0)
        send(backend, [timed(.noteOff(note: 60, velocity: 64))])
        #expect(rms(out.l) > 0.005)
        return fundamental(zip(out.l, out.r).map(+))
    }

    /// RPN 00 03 (`tuningSelect`) attaches the edited tuning; a port reset detaches it
    /// again (back to 0/0) without touching the shared table.
    @Test func tuningSelectActivatesAndPortResetDetaches() throws {
        let plain = try pianoC4(device: nil)
        let notSelected = try pianoC4Tuning5([])
        let selected = try pianoC4Tuning5([timed(.tuningSelect(bank: 0, program: 5))])
        let reset = try pianoC4Tuning5(
            [timed(.tuningSelect(bank: 0, program: 5))], resetPort0: true)
        #expect(abs(notSelected / plain - 1) < 0.01)  // table edited, channel still on 0/0
        #expect(selected / plain > 1.02 && selected / plain < 1.04)
        #expect(abs(reset / plain - 1) < 0.01)
        // Undefined table: stays equal temperament (RT must not create tables).
        let undefined = try pianoC4Tuning5([timed(.tuningSelect(bank: 0, program: 6))])
        #expect(abs(undefined / plain - 1) < 0.01)
    }

    /// Chase 順序（Seek／Fold）：先 `setTuningTable` 建好表，再 `tuningSelect` 才接得上；
    /// 線性播放時若 RPN 選表早於 MTS 定義該表，後端依 (c) 維持十二平均律（兩者在此情形不同，
    /// 見 ENGINE_SPEC「已知缺口」）。
    @Test func tuningTableThenSelectAttachesButSelectBeforeDefinitionDoesNot() throws {
        func c4(_ steps: (FluidSynthBackend) -> Void) throws -> Double {
            let backend = try makeBackend()
            let gu = try backend.loadSoundFontStack([guPath]).keys.first!
            select(backend, source: gu, bank: 0, program: 0)
            steps(backend)
            send(backend, [timed(.noteOn(note: 60, velocity: 100))])
            let out = render(backend, seconds: 1.0)
            return fundamental(zip(out.l, out.r).map(+))
        }
        let plain = try pianoC4(device: nil)
        var cents = (0..<128).map { Double($0) * 100 }
        cents[60] += 50
        let chase = try c4 { backend in
            backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)  // calls 先
            send(backend, [timed(.tuningSelect(bank: 0, program: 5))])  // events 後
        }
        #expect(chase / plain > 1.02 && chase / plain < 1.04)
        let selectFirst = try c4 { backend in
            send(backend, [timed(.tuningSelect(bank: 0, program: 5))])  // 表尚未存在
            backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
        }
        #expect(abs(selectFirst / plain - 1) < 0.01)
        // 寫回十二平均律即可撤銷。
        let undone = try c4 { backend in
            backend.setTuningTable(port: 0, bank: 0, program: 5, cents: cents)
            backend.setTuningTable(
                port: 0, bank: 0, program: 5, cents: (0..<128).map { Double($0) * 100 })
            send(backend, [timed(.tuningSelect(bank: 0, program: 5))])
        }
        #expect(abs(undone / plain - 1) < 0.01)
    }

    /// SF2 NRPN (MSB 120): FILTERFC (gen 8) moves; `nativeParametersClear` wipes it;
    /// CC74 shaping and the NRPN offset add up in either arrival order.
    @Test func sf2GeneratorAddsToShapingAndClears() throws {
        let backend = try makeBackend()
        _ = try backend.loadSoundFontStack([guPath])
        let fc = Int32(bitPattern: GEN_FILTERFC.rawValue)
        func gen() -> Float { backend.channelGenForTesting(channel: 0, param: fc) }
        send(backend, [timed(.sf2Generator(gen: 8, data: 8192 + 2000))])
        let nrpnOnly = gen()
        #expect(nrpnOnly > 0)
        send(backend, [timed(.controlChange(controller: 74, value: 37))])
        let shaping = Float(37 - 64) / 64 * 9600
        #expect(abs(gen() - (nrpnOnly + shaping)) < 0.01)
        // Opposite order: shaping first, then NRPN again.
        send(backend, [timed(.sf2Generator(gen: 8, data: 8192 + 2000))])
        #expect(abs(gen() - (nrpnOnly + shaping)) < 0.01)
        send(backend, [timed(.nativeParametersClear)])
        #expect(gen() == 0)
        // Clearing forgets the shaping shadow too: CC74 alone is the plain shaping value.
        send(backend, [timed(.controlChange(controller: 74, value: 37))])
        #expect(abs(gen() - shaping) < 0.01)
    }

    /// AWE32 NRPN (MSB 127) replaces a generator's *default* (upstream
    /// `override_gen_default`, not the NRPN offset): effect 21 = initial filter cutoff.
    /// A low cutoff darkens the piano; `nativeParametersClear` brings the original sound back.
    @Test func awe32ParameterChangesSoundAndClears() throws {
        let plain = try pianoNote(prelude: [])
        let dark = try pianoNote(prelude: [timed(.awe32Parameter(gen: 21, data: 0))])
        let bright = try pianoNote(prelude: [timed(.awe32Parameter(gen: 21, data: 0x7F))])
        let cleared = try pianoNote(
            prelude: [timed(.awe32Parameter(gen: 21, data: 0)), timed(.nativeParametersClear)])
        #expect(rms(plain) > 0.001)
        #expect(maxDiff(plain, dark) > 0.001)
        #expect(maxDiff(dark, bright) > 0.001)
        #expect(maxDiff(plain, cleared) == 0)
    }

    // MARK: - §5 dynamic sample loading

    @Test func dynamicUnpinnedSelectQueuesWithoutProgramSelect() throws {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48_000, dynamicSampleLoading: true)
        let catalog = try backend.loadSoundFontStack([guPath])
        let gu = catalog.keys.first!
        let before = backend.programSelectCallCount
        select(backend, source: gu, bank: 0, program: 40, channel: 0)
        // The RT path must NOT touch program_select (disk I/O on that thread).
        #expect(backend.programSelectCallCount == before)
        #expect(backend.pendingApproxCount == 1)
        let requests = backend.drainPendingPresetRequests()
        #expect(requests.count == 1)
        #expect(requests.first?.fluidChannel == 0)
        #expect(requests.first?.key == FluidPresetKey(source: gu, bank: 0, program: 40))
    }

    @Test func pinnedSelectCallsProgramSelectWithoutPending() throws {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48_000, dynamicSampleLoading: true)
        let catalog = try backend.loadSoundFontStack([guPath])
        let gu = catalog.keys.first!
        let key = FluidPresetKey(source: gu, bank: 0, program: 40)
        #expect(backend.pinPresets([key]) == 1)
        let before = backend.programSelectCallCount
        select(backend, source: gu, bank: 0, program: 40, channel: 0)
        #expect(backend.programSelectCallCount == before + 1)
        #expect(backend.pendingApproxCount == 0)
    }

    @Test func servicePendingPinsThenApplies() throws {
        let backend = FluidSynthBackend()
        try backend.configure(sampleRate: 48_000, dynamicSampleLoading: true)
        let catalog = try backend.loadSoundFontStack([guPath])
        let gu = catalog.keys.first!
        let key = FluidPresetKey(source: gu, bank: 0, program: 40)
        select(backend, source: gu, bank: 0, program: 40, channel: 0)
        #expect(backend.pendingApproxCount == 1)
        let before = backend.programSelectCallCount
        let result = backend.servicePendingPresetRequests()
        #expect(result.pinned == 1)
        #expect(result.applied == 1)
        #expect(backend.programSelectCallCount == before + 1)
        #expect(backend.pinnedPresetKeys().contains(key))
        #expect(backend.pendingApproxCount == 0)
    }

    @Test func dynamicPinnedRenderingIsBitIdenticalToStatic() throws {
        let staticBackend = FluidSynthBackend()
        try staticBackend.configure(sampleRate: 48_000, dynamicSampleLoading: false)
        let staticCatalog = try staticBackend.loadSoundFontStack([guPath])
        let gu = staticCatalog.keys.first!
        let dynamicBackend = FluidSynthBackend()
        try dynamicBackend.configure(sampleRate: 48_000, dynamicSampleLoading: true)
        _ = try dynamicBackend.loadSoundFontStack([guPath])
        let keys: Set<FluidPresetKey> = [
            FluidPresetKey(source: gu, bank: 0, program: 0),
            FluidPresetKey(source: gu, bank: 0, program: 40),
            FluidPresetKey(source: gu, bank: 128, program: 0),
        ]
        #expect(dynamicBackend.pinPresets(keys) == keys.count)

        func drive(_ backend: FluidSynthBackend) {
            backend.reset(port: 0, standard: .gm1)
            select(backend, source: gu, bank: 0, program: 0, channel: 0)
            select(backend, source: gu, bank: 0, program: 40, channel: 1)
            select(backend, source: gu, bank: 128, program: 0, channel: 9)
            send(
                backend,
                [
                    timed(.noteOn(note: 60, velocity: 100), channel: 0),
                    timed(.noteOn(note: 64, velocity: 100), channel: 1),
                    timed(.noteOn(note: 36, velocity: 100), channel: 9),
                ])
            send(
                backend,
                [
                    timed(.controlChange(controller: 7, value: 90), channel: 0),
                    timed(.controlChange(controller: 10, value: 40), channel: 1),
                ])
        }
        drive(staticBackend)
        drive(dynamicBackend)
        let a = render(staticBackend, seconds: 1.0)
        let b = render(dynamicBackend, seconds: 1.0)
        #expect(a.l == b.l)
        #expect(a.r == b.r)
    }

    // MARK: - Independent FluidSynth options (default on)

    @Test func defaultOptionsEnableProFXAndGeneralUserMapping() {
        let backend = FluidSynthBackend()
        #expect(backend.options == .default)
        #expect(backend.proFXEnabled == true)
        #expect(backend.generalUserMappingEnabled == true)
        let caps = backend.capabilities
        #expect(caps.contains(.supplementalReverb))
        #expect(caps.contains(.gsSystemEffects))
        #expect(caps.contains(.xgSystemEffects))
        #expect(caps.contains(.drumKeyParameters))
        let expected: [BackendCapabilities] = [
            .presetSelection, .masterVolume, .reverb, .chorus,
            .mtsTuning, .sampleAccurate, .masterTuning, .nativeSynthParameters,
        ]
        for cap in expected {
            #expect(caps.contains(cap))
        }
    }

    @Test func nativeOptionsArePureNative() {
        let backend = FluidSynthBackend(options: .native)
        #expect(backend.options == .native)
        #expect(backend.proFXEnabled == false)
        #expect(backend.generalUserMappingEnabled == false)
        let caps = backend.capabilities
        #expect(!caps.contains(.supplementalReverb))
        #expect(!caps.contains(.gsSystemEffects))
        #expect(!caps.contains(.xgSystemEffects))
        #expect(!caps.contains(.drumKeyParameters))
        let expected: [BackendCapabilities] = [
            .presetSelection, .masterVolume, .reverb, .chorus,
            .mtsTuning, .sampleAccurate, .masterTuning, .nativeSynthParameters,
        ]
        for cap in expected {
            #expect(caps.contains(cap))
        }
    }

    @Test func proFXOffBypassesHostEffectsAndMatchesNative() throws {
        func renderNote(
            standard: MIDIStandard,
            effects: EffectParameters = .fluidSynthDefault,
            events: [TimedBackendEvent] = [],
            drum: Bool = false
        ) throws -> (l: [Float], r: [Float]) {
            let backend = try makeBackend(options: .native)
            let source = try backend.loadSoundFontStack([guPath]).keys.first!
            backend.reset(port: 0, standard: standard)
            backend.setEffectParameters(port: 0, effects)
            let channel: UInt8 = drum ? 9 : 0
            if drum {
                send(backend, [timed(.setDrumChannel(true), channel: channel)])
                select(backend, source: source, bank: 128, program: 0, channel: channel)
            } else {
                select(backend, source: source, bank: 0, program: 0, channel: channel)
            }
            send(backend, events + [timed(.noteOn(note: drum ? 38 : 60, velocity: 100), channel: channel)])
            return render(backend, seconds: 0.4)
        }

        // GS host effects bypassed: EFX insertion, System Delay (CC94), Pre-LPF, Plate/Delay reverb.
        // Include CC93 = 127 in both runs so native FluidSynth chorus matches identically.
        let gsBase = try renderNote(
            standard: .gs,
            events: [timed(.controlChange(controller: 93, value: 127))]
        )
        #expect(rms(gsBase.l) > 0.001)
        var gsEFX = EffectParameters.fluidSynthDefault
        gsEFX.gsEQ[1] = 76
        gsEFX.chorusProgram = 7
        gsEFX.gsReverbPreLPF = 7
        let gsHost = try renderNote(
            standard: .gs,
            effects: gsEFX,
            events: [
                timed(.controlChange(controller: 93, value: 127)),
                timed(.controlChange(controller: 94, value: 127)),
            ]
        )
        #expect(maxDiff(gsBase.l, gsHost.l) == 0)
        #expect(maxDiff(gsBase.r, gsHost.r) == 0)

        for type: EffectParameters.ReverbType in [.plate, .delay] {
            var supplemental = EffectParameters.fluidSynthDefault
            supplemental.reverbType = type
            supplemental.reverbDelayTimeMs = 125
            let rendered = try renderNote(
                standard: .gs,
                effects: supplemental,
                events: [timed(.controlChange(controller: 93, value: 127))]
            )
            #expect(maxDiff(gsBase.l, rendered.l) == 0)
            #expect(maxDiff(gsBase.r, rendered.r) == 0)
        }

        // XG host effects bypassed: system variation & insert variation.
        let xgBase = try renderNote(
            standard: .xg,
            events: [timed(.controlChange(controller: 94, value: 100))]
        )
        var xgSystem = EffectParameters.fluidSynthDefault
        xgSystem.xg[0x5A] = 1
        xgSystem.xg[0x40] = 5
        xgSystem.xg[0x41] = 0
        let xgSystemOut = try renderNote(
            standard: .xg,
            effects: xgSystem,
            events: [timed(.controlChange(controller: 94, value: 100))]
        )
        #expect(maxDiff(xgBase.l, xgSystemOut.l) == 0)
        #expect(maxDiff(xgBase.r, xgSystemOut.r) == 0)

        var xgInsert = EffectParameters.fluidSynthDefault
        xgInsert.xg[0x5A] = 0
        xgInsert.xg[0x5B] = 9
        xgInsert.xg[0x54] = 0
        xgInsert.xg[0x55] = 127
        let xgInsertOut = try renderNote(
            standard: .xg,
            effects: xgInsert,
            events: [timed(.controlChange(controller: 94, value: 100))]
        )
        #expect(maxDiff(xgBase.l, xgInsertOut.l) == 0)
        #expect(maxDiff(xgBase.r, xgInsertOut.r) == 0)

        // Drum-key NRPN bypassed.
        let drumBase = try renderNote(standard: .gs, drum: true)
        #expect(rms(drumBase.l) > 0.0001)
        let drumNRPN = try renderNote(
            standard: .gs,
            events: [timed(.drumKeyParameter(key: 38, parameter: .level, value: 0), channel: 9)],
            drum: true
        )
        #expect(maxDiff(drumBase.l, drumNRPN.l) == 0)
        #expect(maxDiff(drumBase.r, drumNRPN.r) == 0)
    }

    @Test func generalUserMappingOffMatchesGenericSoundFont() throws {
        let backend = try makeBackend(options: .native)
        let catalogs = try backend.loadSoundFontStack([guPath])
        let catalog = try #require(catalogs.values.first)
        #expect(catalog.generalUserOnly == false)
        #expect(catalog.bundledGeneralUserOnly == true)
        #expect(catalog.lookup(bank: 130, program: 0) == nil)
        #expect(catalog.lookup(bank: 151, program: 0) == nil)

        let generic = PresetCatalog(
            entries: catalog.entries.map {
                PresetEntry(
                    source: $0.source, bank: $0.bank, program: $0.program,
                    name: $0.name, isGeneralUser: false, isBundledGeneralUser: false
                )
            }
        )
        let resolver = PresetResolver()
        let queries: [PresetQuery] = [
            PresetQuery(standard: .gs, cc0: 127, program: 56),
            PresetQuery(standard: .gm2, cc0: 121, cc32: 1, program: 31),
            PresetQuery(standard: .xg, cc0: 64, program: 53),
            PresetQuery(standard: .xg, cc0: 126, program: 0),
        ]
        for query in queries {
            #expect(resolver.select(query, in: catalog) == resolver.select(query, in: generic))
        }

        // CompatEngine must not remap XG drum keys when generalUserMappingEnabled is false.
        var engine = CompatEngine(profiles: [
            (standard: .xg, caps: backend.capabilities, catalogs: [.xg: catalog])
        ])
        var output = CompatOutput()
        engine.process(
            .voice(
                RawMIDIEvent(
                    tick: 0, kind: .programChange, channel: 9, port: 0, data1: 0,
                    data2: 0, payload: .inlineValue(value: 0, length: 0)
                )),
            into: &output
        )
        #expect(engine.generalUserDrumKey(port: 0, channel: 9, note: 36) == nil)
    }

    @Test func proFXAndGUMappingAreIndependent() throws {
        for proFX in [false, true] {
            for guMap in [false, true] {
                let backend = try makeBackend(
                    options: FluidSynthOptions(
                        proFXEnabled: proFX, generalUserMappingEnabled: guMap
                    )
                )
                let caps = backend.capabilities
                #expect(caps.contains(.supplementalReverb) == proFX)
                #expect(caps.contains(.gsSystemEffects) == proFX)
                #expect(caps.contains(.xgSystemEffects) == proFX)
                #expect(caps.contains(.drumKeyParameters) == proFX)

                let catalogs = try backend.loadSoundFontStack([guPath])
                let catalog = try #require(catalogs.values.first)
                #expect(catalog.generalUserOnly == guMap)
                #expect((catalog.lookup(bank: 130, program: 0) != nil) == guMap)
            }
        }
    }
}
