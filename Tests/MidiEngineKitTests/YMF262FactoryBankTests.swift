// SPDX-License-Identifier: GPL-3.0-or-later
// Factory WOPL selection for ymf262. The bundled default is now
// dmxopl.wopl (DMXOPL GENMIDI(GS).wopl, byte-identical to ymfmidi
// GENMIDI.wopl: WOPL v3, 22 melodic + 3 percussion banks, flags 0,
// volume model 0). A valid user-selected multi-bank file loads, a
// damaged file falls back to that default with a notice, and an empty
// path keeps the default silently. The retired AIL fatman bank
// (Tests/Fixtures/fatman.wopl, 1+1, volume model 6) still loads when
// selected explicitly. Expected bank facts below come from the
// upstream file (sha256 f2e7fb4b…9161, 212069 bytes), not from the
// backend under test.

import Foundation
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiBackends
@testable import MidiEngineKit

/// Counts of the upstream default bank: GENMIDI.wopl header fields
/// (melodic count BE at 13..15 = 22, percussion at 15..17 = 3).
private let defaultCounts = (melodic: 22, percussion: 3)

private func fixturePath(_ name: String) -> String {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()  // MidiEngineKitTests/
    url.deleteLastPathComponent()  // Tests/
    return url.appendingPathComponent("Fixtures/\(name)").path
}

/// Locates the bundled default bank in the source tree so its bytes
/// can be checked against upstream facts without a backend seam.
private func bundledDefaultBankData() throws -> Data {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()  // repo root
    let targetDir = url.appendingPathComponent("Sources/MidiBackends/YMFM262")
    let enumerator = FileManager.default.enumerator(at: targetDir, includingPropertiesForKeys: nil)
    while let found = enumerator?.nextObject() as? URL {
        if found.lastPathComponent == "dmxopl.wopl" {
            return try Data(contentsOf: found)
        }
    }
    Issue.record("dmxopl.wopl not found under \(targetDir.path)")
    return Data()
}

/// Minimal legal v2 WOPL: `melodic + percussion` banks (128 instruments
/// each), every bank header carrying a distinct MSB in order.
private func makeMultiBankWOPL(melodic: Int, percussion: Int) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [2, 0])  // version 2 LE
    out.append(contentsOf: [0, UInt8(melodic)])  // melodic count BE
    out.append(contentsOf: [0, UInt8(percussion)])  // percussion count BE
    out.append(0)  // flags
    out.append(1)  // volume model
    let totalBanks = melodic + percussion
    for i in 0..<totalBanks {
        out.append(contentsOf: [UInt8](repeating: 0, count: 32))  // bank name
        out.append(contentsOf: [0, UInt8(i)])  // lsb, msb
    }
    for _ in 0..<(totalBanks * 128) {
        var inst = [UInt8](repeating: 0, count: 62)
        for op in 0..<4 {
            let base = 42 + op * 5
            inst[base] = 0x01  // multiple 1
            inst[base + 1] = op % 2 == 1 ? 0x3F : 0x00  // TL
            inst[base + 2] = 0xF0  // attack 15, decay 0
            inst[base + 3] = 0x77  // sustain 7, release 7
        }
        out.append(contentsOf: inst)
    }
    return out
}

@Test func factoryLoadsUserSelectedMultiBankWOPL() throws {
    let data = makeMultiBankWOPL(melodic: 11, percussion: 3)
    let parsed = try WOPLBankParser.parse(data)
    #expect(parsed.melodicBanks.map(\.msb) == (0..<11).map { UInt8($0) })
    #expect(parsed.percussionBanks.map(\.msb) == (0..<3).map { UInt8(11 + $0) })
    let path =
        NSTemporaryDirectory() + "ymf262-multibank-\(UUID().uuidString).wopl"
    try data.write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.resolvedID == .ymf262)
    #expect(built.fmNotice == nil)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 11 && counts.percussion == 3)
}

@Test func factoryLoadsExplicitFatmanAILBank() throws {
    // Retired default, still selectable explicitly: AIL fatman is
    // 1 melodic + 1 percussion bank. Loading it must stay AIL-exact,
    // not silently upgraded to the GM default.
    let path = fixturePath("fatman.wopl")
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.fmNotice == nil)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 1 && counts.percussion == 1)
}

@Test func factoryFallsBackToDefaultGMOnDamagedBankFile() throws {
    let path =
        NSTemporaryDirectory() + "ymf262-damaged-\(UUID().uuidString).wopl"
    try Data([0x00, 0x01, 0x02, 0x03]).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == defaultCounts.melodic
            && counts.percussion == defaultCounts.percussion,
        "damaged user bank must fall back to bundled dmxopl (22+3), got \(counts)")
    #expect(built.fmNotice == .bankUnreadable(path))
}

@Test func factoryFallsBackToDefaultGMOnTruncatedExplicitBank() throws {
    // A truncated copy of a real bank (AIL fatman fixture, first
    // 1000 bytes) is rejected by the parser's exact-length rule and
    // must fall back to the GM default — never to fatman.
    let fatman = try Data(contentsOf: URL(fileURLWithPath: fixturePath("fatman.wopl")))
    let path =
        NSTemporaryDirectory() + "ymf262-truncated-\(UUID().uuidString).wopl"
    try Data(fatman.prefix(1000)).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == defaultCounts.melodic && counts.percussion == defaultCounts.percussion)
    #expect(built.fmNotice == .bankUnreadable(path))
}

@Test func factoryMissingExplicitBankFallsBackToDefaultGM() throws {
    let path = NSTemporaryDirectory() + "ymf262-missing-\(UUID().uuidString).wopl"
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == defaultCounts.melodic && counts.percussion == defaultCounts.percussion)
    #expect(built.fmNotice == .bankUnreadable(path))
}
// Bank selections resolve exactly as upstream keyed them.
@Test func factoryUsesDefaultGMWhenNoBankPathConfigured() throws {
    for path: String? in [nil, ""] {
        let built = try LiveBackendFactory().build(
            .ymf262, context: BackendBuildContext(oplBankPath: path))
        let backend = try #require(built.backend as? YMF262Backend)
        let counts = backend.bankCountsForTesting()
        #expect(
            counts.melodic == defaultCounts.melodic
                && counts.percussion == defaultCounts.percussion,
            "no user bank must keep bundled dmxopl (22+3), got \(counts)")
        #expect(built.fmNotice == nil)
        #expect(backend.numChipsForTesting() == YMF262Backend.defaultNumChips)
    }
}

@Test func bundledDefaultBankMatchesUpstreamGENMIDI() throws {
    // Upstream facts (ymfmidi GENMIDI.wopl ≡ DMXOPL GENMIDI(GS).wopl):
    // v3, 22+3 banks, file flags 0x00, volume model 0; bank 0 is the
    // GM (0,0) bank, GS banks key by MSB, XG banks by LSB (header
    // layout: 32-byte name, LSB byte, MSB byte — wopl_file.h).
    let data = try bundledDefaultBankData()
    #expect(data.count == 212_069)
    let set = try WOPLBankParser.parse(data)
    #expect(set.version == 3)
    #expect(set.melodicBanks.count == 22)
    #expect(set.percussionBanks.count == 3)
    #expect(!set.deepTremolo && !set.deepVibrato && !set.mt32Defaults)
    #expect(set.volumeModelId == 0)
    #expect(set.melodicBanks[0].msb == 0 && set.melodicBanks[0].lsb == 0)
    #expect(set.melodicBanks[1].name == "Bank No. 8")
    #expect(set.melodicBanks[1].msb == 8 && set.melodicBanks[1].lsb == 0)
    #expect(set.melodicBanks[2].msb == 16)  // Bank No. 16
    #expect(set.melodicBanks[11].name == "XG Bank 64")
    #expect(set.melodicBanks[11].lsb == 64 && set.melodicBanks[11].msb == 0)
    // Bank selections resolve exactly as upstream keyed them.
    #expect(set.melodicBank(msb: 8, lsb: 0)?.name == "Bank No. 8")
    #expect(set.melodicBank(msb: 0, lsb: 64)?.name == "XG Bank 64")
    #expect(set.percussionBanks[1].name == "Power Kit (Bank 16)")
    #expect(set.percussionBanks[1].lsb == 16)
    #expect(set.percussionBanks[2].name == "TR-808 Kit (Bank 25)")
    // Program 0 of the GM bank, upstream bytes: "Acoustic Grand
    // Piano", pseudo-4op (flags 0x03), fbConn 6/6, first operator
    // avekf 0x31 / kslTl 0x09.
    let piano = set.melodicBanks[0].instruments[0]
    #expect(piano.name == "Acoustic Grand Piano")
    #expect(piano.kind == .pseudoFourOperator)
    #expect(piano.fbConn1 == 6 && piano.fbConn2 == 6)
    #expect(
        piano.ops[0] == WOPLOpRegs(avekf: 0x31, kslTl: 0x09, atdec: 0xF1, susrel: 0xF4, wave: 0x04))
    #expect(set.melodicBanks[0].instruments[60].name == "French Horn")
    // GS Bank No. 8 program 0 is a real 4-op patch (flags 0x01).
    let gsPiano = set.melodicBanks[1].instruments[0]
    #expect(gsPiano.name == "Piano 1w")
    #expect(gsPiano.kind == .fourOperator)
    // XG Bank 64 program 0 is blank (flags & 0x04): upstream skips it.
    let xgBlank = set.melodicBanks[11].instruments[0]
    #expect(xgBlank.isBlank)
    // Drum bank 0, key 36 "Electric Bass Drum": fixedNote 25,
    // noteOffset1 +12, pseudo-4op, no rhythm-mode bits (GENMIDI
    // drums are fixed-pitch melodic voices, not OPL rhythm hits).
    let bassDrum = set.percussionBanks[0].instruments[36]
    #expect(bassDrum.name == "Electric Bass Drum")
    #expect(bassDrum.fixedNote == 25)
    #expect(bassDrum.noteOffset1 == 12)
    #expect(bassDrum.kind == .pseudoFourOperator)
    #expect(bassDrum.rhythmKind == nil)
    // No GENMIDI drum uses rhythm-mode bits at all.
    let anyRhythm = set.percussionBanks.contains {
        $0.instruments.contains { $0.rhythmKind != nil }
    }
    #expect(!anyRhythm)
}

// MARK: - Consumer-level bank behavior

/// RMS over both channels rendered for `seconds` (max-size blocks).
private func fbSoundingRMS(_ backend: YMF262Backend, seconds: Double) -> Double {
    let total = Int(seconds * 48_000)
    var sum = 0.0
    var done = 0
    while done < total {
        let frames = min(YMF262Backend.maxBlockFrames, total - done)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        left.withUnsafeMutableBufferPointer { lp in
            right.withUnsafeMutableBufferPointer { rp in
                backend.render(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: frames)
            }
        }
        for i in 0..<frames {
            sum += Double(left[i] * left[i] + right[i] * right[i])
        }
        done += frames
    }
    return (sum / Double(max(1, total))).squareRoot()
}

private func fbSendEvents(_ backend: YMF262Backend, channel: UInt8, _ events: [BackendEvent]) {
    let timed = events.map {
        TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: $0)
    }
    timed.withUnsafeBufferPointer { backend.send($0) }
}

@Test func bundledDefaultBankSoundsThroughBackend() throws {
    // Consumer-level counterpart to bundledDefaultBankMatchesUpstreamGENMIDI
    // above: the bundled DMXOPL bank must actually sound through the
    // public backend — GM bank (0,0), GS bank 8 (a real 4-op piano),
    // and the drum channel.
    func freshBackend() throws -> YMF262Backend {
        let backend = YMF262Backend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        return backend
    }
    // GM bank (0,0), program 0.
    let gm = try freshBackend()
    fbSendEvents(gm, channel: 0, [.programChange(0), .noteOn(note: 69, velocity: 100)])
    #expect(fbSoundingRMS(gm, seconds: 0.3) > 0)
    // GS bank (MSB 8), program 0.
    let gs = try freshBackend()
    fbSendEvents(
        gs, channel: 0,
        [
            .controlChange(controller: 0, value: 8), .programChange(0),
            .noteOn(note: 69, velocity: 100),
        ])
    #expect(fbSoundingRMS(gs, seconds: 0.3) > 0)
    // Drum channel key 36 (Electric Bass Drum).
    let drums = try freshBackend()
    fbSendEvents(drums, channel: 9, [.noteOn(note: 36, velocity: 120)])
    #expect(fbSoundingRMS(drums, seconds: 0.3) > 0)
}

@Test func loadBankRejectsDamagedFileAndKeepsPreviousBank() throws {
    let backend = YMF262Backend()
    let initial = backend.bankCountsForTesting()
    #expect(
        initial.melodic == defaultCounts.melodic && initial.percussion == defaultCounts.percussion)

    var threw = false
    do {
        try backend.loadBank(Data([0x00, 0x01, 0x02, 0x03]))
    } catch {
        threw = true
    }
    #expect(threw)
    var counts = backend.bankCountsForTesting()
    #expect(counts.melodic == initial.melodic && counts.percussion == initial.percussion)

    try backend.loadBank(makeMultiBankWOPL(melodic: 11, percussion: 3))
    counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 11 && counts.percussion == 3)

    threw = false
    do {
        try backend.loadBank(Data(repeating: 0, count: 1000))
    } catch {
        threw = true
    }
    #expect(threw)
    counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 11 && counts.percussion == 3)
}

@Test func loadBankMutationSweepNeverTraps() throws {
    // Facade-level counterpart to the parser mutation sweep in
    // OPL3DataLayerTests: random corruptions either load or throw —
    // never trap — and a rejected load keeps the previously loaded bank.
    let original = makeMultiBankWOPL(melodic: 2, percussion: 1)
    let backend = YMF262Backend()
    try backend.loadBank(original)
    var rng = fbSplitMix64(seed: 0x5EED_2026)
    var bytes = [UInt8](original)
    for _ in 0..<128 {
        for _ in 0..<(1 + Int(rng.next() % 4)) {
            bytes[Int(rng.next() % UInt64(bytes.count))] ^= UInt8(rng.next() % 256)
        }
        let before = backend.bankCountsForTesting()
        do {
            try backend.loadBank(Data(bytes))
        } catch {
            let after = backend.bankCountsForTesting()
            #expect(after.melodic == before.melodic && after.percussion == before.percussion)
        }
        bytes = [UInt8](original)
    }
    try backend.loadBank(original)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 2 && counts.percussion == 1)
}

/// Minimal legal v1 WOPL: version 1 carries no per-bank headers
/// (62-byte instruments follow the file header directly).
private func makeV1WOPL(melodic: Int, percussion: Int) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [1, 0])  // version 1 LE
    out.append(contentsOf: [0, UInt8(melodic)])
    out.append(contentsOf: [0, UInt8(percussion)])
    out.append(0)
    out.append(1)
    for _ in 0..<((melodic + percussion) * 128) {
        out.append(contentsOf: [UInt8](repeating: 0, count: 62))
    }
    return out
}

@Test func factoryLoadsV1BankWithoutHeaders() throws {
    // Regression guard: the parser must skip zero header bytes for
    // v1 so the instruments (and thus the bank counts) line up.
    let path =
        NSTemporaryDirectory() + "ymf262-v1bank-\(UUID().uuidString).wopl"
    try makeV1WOPL(melodic: 2, percussion: 1).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.fmNotice == nil)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 2 && counts.percussion == 1)
}

// MARK: - OPL3 mode (original vs professional)

// The original model is a single chip; the professional model keeps the
// multi-chip default. The mode must not disturb the WOPL path.
@Test func factoryOriginalModeUsesSingleChipWithDefaultBank() throws {
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplMode: .original))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.resolvedID == .ymf262)
    #expect(built.fmNotice == nil)
    #expect(backend.numChipsForTesting() == 1)
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == defaultCounts.melodic
            && counts.percussion == defaultCounts.percussion)
}

@Test func factoryProfessionalModeUsesDefaultChipCount() throws {
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplMode: .professional))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.fmNotice == nil)
    #expect(backend.numChipsForTesting() == YMF262Backend.defaultNumChips)
}

// Same build source, mode mutated between builds: the rebuild must really
// switch models (not reuse the first backend).
@Test func factorySameSourceRebuildSwitchesMode() throws {
    var context = BackendBuildContext()
    let professional = try LiveBackendFactory().build(.ymf262, context: context)
    let professionalBackend = try #require(professional.backend as? YMF262Backend)
    #expect(professionalBackend.numChipsForTesting() == YMF262Backend.defaultNumChips)
    context.oplMode = .original
    let original = try LiveBackendFactory().build(.ymf262, context: context)
    let originalBackend = try #require(original.backend as? YMF262Backend)
    #expect(originalBackend.numChipsForTesting() == 1)
    context.oplMode = .professional
    let restored = try LiveBackendFactory().build(.ymf262, context: context)
    let restoredBackend = try #require(restored.backend as? YMF262Backend)
    #expect(restoredBackend.numChipsForTesting() == YMF262Backend.defaultNumChips)
}

@Test func factoryOriginalModeKeepsUserSelectedWOPL() throws {
    let data = makeMultiBankWOPL(melodic: 11, percussion: 3)
    let path =
        NSTemporaryDirectory() + "ymf262-original-multibank-\(UUID().uuidString).wopl"
    try data.write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path, oplMode: .original))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.fmNotice == nil)
    #expect(backend.numChipsForTesting() == 1)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 11 && counts.percussion == 3)
}

@Test func factoryOriginalModeDamagedBankFallsBackToDefault() throws {
    let path =
        NSTemporaryDirectory() + "ymf262-original-damaged-\(UUID().uuidString).wopl"
    try Data([0x00, 0x01, 0x02, 0x03]).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path, oplMode: .original))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(backend.numChipsForTesting() == 1)
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == defaultCounts.melodic
            && counts.percussion == defaultCounts.percussion)
    #expect(built.fmNotice == .bankUnreadable(path))
}

// Load path: `prepare` must thread the mode into the built backend.
@Test func prepareThreadsOplModeToYMF262Backend() async throws {
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    let expectations: [(OPL3Mode, Int)] = [
        (.original, 1),
        (.professional, YMF262Backend.defaultNumChips),
    ]
    for (mode, expectedChips) in expectations {
        let song = try await MIDIPlayerEngine.prepare(
            url: url, options: LoadOptions(backend: .fixed(.ymf262)),
            selection: .fixed(.ymf262), lockedStandard: nil, generation: 1,
            profile: SoundFontProfile(defaultStack: []),
            liveBackends: nil, liveIDs: nil, liveStacks: nil, liveCatalogs: nil,
            liveDLS: nil, oplMode: mode)
        #expect(song.backendIDs == [.ymf262])
        let backend = try #require(song.backends.first as? YMF262Backend)
        #expect(
            backend.numChipsForTesting() == expectedChips,
            "mode \(mode) must build \(expectedChips) chip(s), got \(backend.numChipsForTesting())")
    }
}

// MARK: - applyOplMode (live rebuild / rollback / in-flight load)

/// The live backend captured through the SPI hook, cast test-side.
private func fbLiveYMF262(_ engine: MIDIPlayerEngine) async -> YMF262Backend? {
    await engine.testHooks.liveFirstBackend() as? YMF262Backend
}

/// Factory that fails the next ymf262 build on demand (rollback tests).
private final class fbFlakyFactory: BackendFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var failNextYMF262 = false

    var hasInjectedMT32Emulator: Bool { false }

    func armFailure() {
        lock.withLock { failNextYMF262 = true }
    }

    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend {
        if target == .ymf262 {
            let fail = lock.withLock { () -> Bool in
                let value = failNextYMF262
                failNextYMF262 = false
                return value
            }
            if fail { throw EngineError.backendInitFailed("fbFlakyFactory injected") }
        }
        return try LiveBackendFactory().build(target, context: context)
    }
}

// The mode must really switch the sounding instance (same source, new
// backend), and re-applying the sounding mode must not churn.
@Test func applyOplModeRebuildsLiveFMBackendSameSource() async throws {
    let engine = MIDIPlayerEngine(startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
    let professional = try #require(await fbLiveYMF262(engine))
    #expect(professional.numChipsForTesting() == YMF262Backend.defaultNumChips)

    try await engine.applyOplMode(.original)
    #expect(await engine.liveBackendID() == .ymf262)
    let original = try #require(await fbLiveYMF262(engine))
    #expect(original.numChipsForTesting() == 1)
    #expect(ObjectIdentifier(original) != ObjectIdentifier(professional))

    // Already sounding the requested mode: no rebuild churn.
    try await engine.applyOplMode(.original)
    let unchanged = try #require(await fbLiveYMF262(engine))
    #expect(ObjectIdentifier(unchanged) == ObjectIdentifier(original))

    try await engine.applyOplMode(.professional)
    let restored = try #require(await fbLiveYMF262(engine))
    #expect(restored.numChipsForTesting() == YMF262Backend.defaultNumChips)
    #expect(ObjectIdentifier(restored) != ObjectIdentifier(original))
}

// A failed rebuild keeps the old instance sounding and rolls the stored
// mode back (proven by the next load building the old mode again).
@Test func applyOplModeFailureRollsBackAndKeepsLiveInstance() async throws {
    let factory = fbFlakyFactory()
    let engine = MIDIPlayerEngine(backendFactory: factory, startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
    let before = try #require(await fbLiveYMF262(engine))
    #expect(before.numChipsForTesting() == YMF262Backend.defaultNumChips)

    factory.armFailure()
    var threw = false
    do {
        try await engine.applyOplMode(.original)
    } catch {
        threw = true
    }
    #expect(threw)
    let after = try #require(await fbLiveYMF262(engine))
    #expect(ObjectIdentifier(after) == ObjectIdentifier(before))
    #expect(after.numChipsForTesting() == YMF262Backend.defaultNumChips)

    // Rollback proof: a fresh FM load builds with the pre-failure mode.
    try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
    let reloaded = try #require(await fbLiveYMF262(engine))
    #expect(reloaded.numChipsForTesting() == YMF262Backend.defaultNumChips)
}

// A mode change landing while the first FM candidate is still preparing
// must not commit the stale build: the load re-prepares with the new mode.
@Test func applyOplModeDuringGatedLoadCommitsLatestMode() async throws {
    let engine = MIDIPlayerEngine(startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    let gate = RuntimeGate()
    await engine.testHooks.setPrepareGate { await gate.wait() }
    let task = Task {
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
    }
    while gate.enteredCount == 0 {
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    try await engine.applyOplMode(.original)
    gate.open()
    await engine.testHooks.setPrepareGate(nil)
    try await task.value
    let backend = try #require(await fbLiveYMF262(engine))
    #expect(backend.numChipsForTesting() == 1)
}

// Non-FM live songs are untouched (same instance, same selection); the
// stored mode applies on the next FM load.
@Test func applyOplModeLeavesNonFMUntouched() async throws {
    let engine = MIDIPlayerEngine(
        soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
        startAudio: false)
    let pump = RuntimePump(engine)
    defer { Task { await pump.stop() } }
    let url = try longNoteSMF(program: 0)
    defer { try? FileManager.default.removeItem(at: url) }
    try await engine.load(url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
    #expect(await engine.liveBackendID() == .fluidsynth)
    let before = try #require(await engine.testHooks.liveFirstBackend())

    let path = NSTemporaryDirectory() + "fm-tab-\(UUID().uuidString).wopl"
    try makeMultiBankWOPL(melodic: 11, percussion: 3).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    try await engine.applyOplBankPath(path)
    try await engine.applyOplMode(.original)
    #expect(await engine.liveBackendID() == .fluidsynth)
    let after = try #require(await engine.testHooks.liveFirstBackend())
    #expect(ObjectIdentifier(after as AnyObject) == ObjectIdentifier(before as AnyObject))

    try await engine.load(url: url, options: LoadOptions(backend: .fixed(.ymf262)))
    let fm = try #require(await fbLiveYMF262(engine))
    #expect(fm.numChipsForTesting() == 1)
    #expect(fm.bankCountsForTesting().melodic == 11)
    try await engine.applyOplBankPath(nil)
    let bundled = try #require(await fbLiveYMF262(engine))
    #expect(bundled.bankCountsForTesting().melodic == 22)
    #expect(bundled.numChipsForTesting() == 1)
    try await engine.applyOplBankPath(path)
    let custom = try #require(await fbLiveYMF262(engine))
    #expect(custom.bankCountsForTesting().melodic == 11)
}

private struct fbSplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
