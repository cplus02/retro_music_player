// SPDX-License-Identifier: GPL-3.0-or-later
// E05: deterministic parser fuzzing (fixed seed). Feeds ≥2000 random and
// mutated inputs through SMFParser, RIFFMIDIParser, and PreScanner:
// no crash/hang, budget always respected, prescan structure sane.

import Foundation
import MidiEngineCore
import Testing

/// SplitMix64-style deterministic RNG (reproducible failures).
private struct FuzzRNG: Sendable {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ upper: Int) -> Int {
        Int(next() % UInt64(max(upper, 1)))
    }

    mutating func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8(next() & 0xFF) }
    }
}

private func fuzzCorpus() -> [Data] {
    var t0 = SMFBuilder.Track()
    t0.tempo(usPerQuarter: 500_000)
    t0.text(type: 0x03, bytes: Array("Piano".utf8))
    t0.noteOn(channel: 0, key: 60, velocity: 100)
    t0.cc(channel: 0, controller: 0, value: 8)
    t0.noteOff(delta: 480, channel: 0, key: 60)
    t0.sysExStart(bytes: [0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7])
    t0.endOfTrack()
    var t1 = SMFBuilder.Track()
    t1.port(1)
    t1.noteOn(channel: 9, key: 36, velocity: 100)
    t1.endOfTrack()
    let smf0 = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t0.build()])
    let smf1 = SMFBuilder.file(
        format: 1, division: SMFBuilder.ppq(480), tracks: [t0.build(), t1.build()]
    )
    let rmi = SMFBuilder.rmi(
        smf: smf0, info: [("INAM", Array("Fuzz".utf8))], dlsContent: [1, 2, 3, 4]
    )
    return [smf0, smf1, rmi]
}

private func mutateOne(_ rng: inout FuzzRNG, _ corpus: [Data]) -> Data {
    switch rng.int(8) {
    case 0:  // Pure random, usually small, sometimes big.
        let roll = rng.int(100)
        let length =
            roll < 75
            ? 1 + rng.int(512) : (roll < 95 ? 513 + rng.int(8 * 1024) : 65537 + rng.int(256 * 1024))
        return Data(rng.bytes(length))
    case 1:  // Byte flips in a valid file.
        var bytes = [UInt8](corpus[rng.int(corpus.count)])
        for _ in 0..<(1 + rng.int(8)) {
            bytes[rng.int(bytes.count)] = UInt8(rng.int(256))
        }
        return Data(bytes)
    case 2:  // Truncation at a random point.
        let base = corpus[rng.int(corpus.count)]
        return base.prefix(rng.int(base.count + 1))
    case 3:  // Random splice into a valid file.
        var bytes = [UInt8](corpus[rng.int(corpus.count)])
        let at = rng.int(bytes.count + 1)
        bytes.insert(contentsOf: rng.bytes(1 + rng.int(64)), at: at)
        return Data(bytes)
    case 4:  // Concatenation of two files (or a file plus garbage).
        return corpus[rng.int(corpus.count)] + Data(rng.bytes(rng.int(256)))
    case 5:  // Structured evil: MThd + wild header + MTrk + VLQ/sysex soup.
        var out: [UInt8] =
            Array("MThd".utf8) + SMFBuilder.be32(UInt32(rng.int(40)))
            + [UInt8](repeating: UInt8(rng.int(256)), count: 6)
        out += Array("MTrk".utf8) + SMFBuilder.be32(UInt32(rng.int(300)))
        out += rng.bytes(rng.int(300))
        return Data(out)
    case 6:  // "MTrk" sprinkles over random bytes.
        var bytes = rng.bytes(64 + rng.int(256))
        for _ in 0..<(1 + rng.int(4)) {
            let at = rng.int(max(bytes.count - 8, 1))
            bytes[at] = 0x4D
            bytes[at + 1] = 0x54
            bytes[at + 2] = 0x72
            bytes[at + 3] = 0x6B
        }
        return Data(bytes)
    default:  // F0/F7/FF soup with random lengths.
        var bytes: [UInt8] = []
        for _ in 0..<(4 + rng.int(32)) {
            bytes.append([0xF0, 0xF7, 0xFF, 0x90, 0x00][rng.int(5)])
            bytes += rng.bytes(rng.int(12))
        }
        return Data(bytes)
    }
}

private func checkOne(_ input: Data) {
    let limit = 64 * 1024
    var smfBudget = MemoryBudget(limit: limit)
    do {
        let (file, _) = try SMFParser().parse(input, budget: &smfBudget)
        #expect(smfBudget.used <= limit)
        var pbudget = MemoryBudget(limit: limit)
        let result = try PreScanner().scan(file, budget: &pbudget)
        #expect(pbudget.used <= limit)
        let expected = file.format == .type2 ? file.tracks.count : 1
        #expect(result.segments.count == expected)
    } catch is EngineError {
        #expect(smfBudget.used <= limit)
    } catch {
        Issue.record("unexpected error type: \(error)")
    }
    var rmiBudget = MemoryBudget(limit: limit)
    do {
        let (rmi, _) = try RIFFMIDIParser().parse(input, budget: &rmiBudget)
        #expect(rmiBudget.used <= limit)
        var pbudget = MemoryBudget(limit: limit)
        _ = try PreScanner().scan(rmi.midi, budget: &pbudget)
        #expect(pbudget.used <= limit)
    } catch is EngineError {
        #expect(rmiBudget.used <= limit)
    } catch {
        Issue.record("unexpected error type: \(error)")
    }
}

@Test func parserFuzz() {
    // Fixed degenerate cases first (empty, bare headers, solid patterns).
    let fixed: [Data] = [
        Data(),
        Data([0x4D, 0x54, 0x68, 0x64]),
        Data(repeating: 0xFF, count: 1024),
        Data(repeating: 0x00, count: 1024),
        Data(Array("MTrk".utf8) + [UInt8](repeating: 0x41, count: 256)),
        Data(Array("RIFF".utf8) + [UInt8](repeating: 0x00, count: 64)),
    ]
    for input in fixed {
        checkOne(input)
    }
    var rng = FuzzRNG(state: 0x5EED42)
    let corpus = fuzzCorpus()
    for i in 0..<2000 {
        if i % 500 == 0 {
            print("fuzz \(i)/2000")
        }
        checkOne(mutateOne(&rng, corpus))
    }
}

/// Long-run gate (batch 4): RMP_PARSER_FUZZ=1 runs 200k deterministic
/// iterations (same seed stream as `parserFuzz`, continued). Normal test
/// runs return immediately.
@Test func parserFuzzLongRun() {
    guard ProcessInfo.processInfo.environment["RMP_PARSER_FUZZ"] != nil else { return }
    var rng = FuzzRNG(state: 0x5EED42)
    let corpus = fuzzCorpus()
    // Skip the base 2000 so the long run covers fresh inputs beyond it.
    for _ in 0..<2000 {
        _ = mutateOne(&rng, corpus)
    }
    for i in 0..<200_000 {
        if i % 20_000 == 0 {
            print("parserFuzzLongRun \(i)/200000")
        }
        checkOne(mutateOne(&rng, corpus))
    }
}
