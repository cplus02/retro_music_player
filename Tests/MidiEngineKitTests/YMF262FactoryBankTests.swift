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
