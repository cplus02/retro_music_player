// SPDX-License-Identifier: GPL-3.0-or-later
// E04: whole-file encoding detection tests (CJK overlap counterexamples,
// short-text fallback, forced override, gathering paths).

import Foundation
import Testing

@testable import MidiEngineCore  // For strictFirstMatch (chain unit tests); all else uses public API.

private struct FixtureError: Error {}

private func bytes(_ string: String, _ encoding: String.Encoding) throws -> [UInt8] {
    guard let data = string.data(using: encoding, allowLossyConversion: false) else {
        throw FixtureError()
    }
    return [UInt8](data)
}

private func utf8Invalid(_ bytes: [UInt8]) -> Bool {
    String(bytes: bytes, encoding: .utf8) == nil
}

private func fileWithTexts(_ texts: [(UInt8, [UInt8])]) -> ParsedMIDIFile {
    var arena = PayloadArena()
    var events: [RawMIDIEvent] = []
    for (i, (type, bytes)) in texts.enumerated() {
        let slice = arena.append(bytes)
        events.append(
            RawMIDIEvent(
                tick: UInt32(i * 10), kind: .meta, channel: 0, port: 0,
                data1: type, data2: 0, payload: .arena(slice)
            )
        )
    }
    return ParsedMIDIFile(
        format: .type0, timeDivision: .ppq(480),
        tracks: [ParsedMIDIFile.Track(events: events, endTick: 100)], arena: arena
    )
}

/// CJK chars whose Big5 bytes also strict-decode as Shift-JIS (to different
/// text) but never as UTF-8: the overlap counterexample generator.
private func findOverlapChars(count: Int) -> String {
    var out = ""
    var scalar = 0x4E00
    while out.count < count && scalar <= 0x9FFF {
        defer { scalar += 1 }
        guard let unicode = Unicode.Scalar(scalar),
            let big5 = String(unicode).data(
                using: EncodingDetector.cjkBig5, allowLossyConversion: false
            ),
            big5.count == 2
        else {
            continue
        }
        let bytes = [UInt8](big5)
        guard utf8Invalid(bytes),
            let sjis = String(data: big5, encoding: .shiftJIS),
            sjis != String(unicode)
        else {
            continue
        }
        out.append(Character(unicode))
    }
    return out
}

/// CJK chars valid ONLY in GB18030 (fail UTF-8/Big5/Shift-JIS/EUC-KR).
private func findGBExclusive(count: Int) -> String {
    var out = ""
    var scalar = 0x4E00
    while out.count < count && scalar <= 0x9FFF {
        defer { scalar += 1 }
        guard let unicode = Unicode.Scalar(scalar),
            let gb = String(unicode).data(
                using: EncodingDetector.cjkGB18030, allowLossyConversion: false
            )
        else {
            continue
        }
        let bytes = [UInt8](gb)
        guard utf8Invalid(bytes),
            String(data: gb, encoding: EncodingDetector.cjkBig5) == nil,
            String(data: gb, encoding: .shiftJIS) == nil,
            String(data: gb, encoding: EncodingDetector.cjkEUCKR) == nil
        else {
            continue
        }
        out.append(Character(unicode))
    }
    return out
}

@Test func detectsUTF8() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let text = "Hello 世界 🎵 Track 1"
    let encoded = try bytes(text, .utf8)
    let file = fileWithTexts([(0x03, encoded)])
    let detector = EncodingDetector(preferredRegion: .other)
    let (detection, diagnostic) = try detector.detect(file: file, budget: &detectBudget)
    #expect(detection.encoding == .utf8)
    #expect(detection.confidence == .high)
    #expect(detection.method == .utf8Strict)
    #expect(diagnostic.severity == .info)
    #expect(diagnostic.code == .encodingDetected)
    #expect(!diagnostic.message.isEmpty)
}

@Test func detectsUTF8RegardlessOfLocale() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let file = fileWithTexts([(0x03, try bytes("Hello 世界", .utf8))])
    let (detection, _) = try EncodingDetector(preferredRegion: .automatic).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == .utf8)
    #expect(detection.method == .utf8Strict)
}

@Test func detectsShiftJIS() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let text = "こんにちは世界テスト"
    let encoded = try bytes(text, .shiftJIS)
    #expect(utf8Invalid(encoded))  // Premise: must reach past the UTF-8 gate.
    let file = fileWithTexts([(0x01, encoded)])
    let (detection, _) = try EncodingDetector(preferredRegion: .japanese).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == .shiftJIS)
}

@Test func big5OverlapCounterexample() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let text = findOverlapChars(count: 16)
    #expect(text.count == 16)
    let encoded = try bytes(text, EncodingDetector.cjkBig5)
    let file = fileWithTexts([(0x01, encoded)])
    // Same bytes, Traditional Chinese prior: must read as Big5, not Japanese.
    // (Genuine Big5 text reads as Big5 under every prior: statistics dominate
    // long text. The prior flips only short/weak signals; see below.)
    let (zh, _) = try EncodingDetector(preferredRegion: .traditionalChinese).detect(
        file: file, budget: &detectBudget)
    #expect(zh.encoding == EncodingDetector.cjkBig5)
    #expect(EncodingDetector.decode(encoded, as: zh.encoding) == text)
}

@Test func strictChainRespectsRegionOrder() throws {
    // Direct chain tests (deterministic): first strict win in region order.
    let text = findOverlapChars(count: 8)
    #expect(text.count == 8)
    let encoded = try bytes(text, EncodingDetector.cjkBig5)
    let detector = EncodingDetector()
    #expect(
        detector.strictFirstMatch(
            sample: encoded,
            order: [EncodingDetector.cjkBig5, .shiftJIS, EncodingDetector.cjkGB18030]
        ) == EncodingDetector.cjkBig5
    )
    #expect(
        detector.strictFirstMatch(
            sample: encoded,
            order: [.shiftJIS, EncodingDetector.cjkBig5, EncodingDetector.cjkGB18030]
        ) == .shiftJIS
    )
    #expect(detector.strictFirstMatch(sample: [0x81], order: [.shiftJIS]) == nil)
}

@Test func shortTextHintFlipsVerdict() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    // Single char "中" (Big5 A4 A4): genuinely ambiguous (SJIS katakana),
    // so the region hint flips the verdict. Pins documented behavior.
    let encoded = try bytes("中", EncodingDetector.cjkBig5)
    let file = fileWithTexts([(0x01, encoded)])
    let (zh, _) = try EncodingDetector(preferredRegion: .traditionalChinese).detect(
        file: file, budget: &detectBudget)
    #expect(zh.encoding == EncodingDetector.cjkBig5)
    let (ja, _) = try EncodingDetector(preferredRegion: .japanese).detect(
        file: file, budget: &detectBudget)
    #expect(ja.encoding == .shiftJIS)
}

@Test func detectsGBK() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let text = findGBExclusive(count: 8)
    #expect(text.count == 8)
    let encoded = try bytes(text, EncodingDetector.cjkGB18030)
    let file = fileWithTexts([(0x01, encoded)])
    let (detection, _) = try EncodingDetector(preferredRegion: .simplifiedChinese).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == EncodingDetector.cjkGB18030)
}

@Test func detectsEUCKR() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let text = "가나 다라 마바 사아 자차 카타 파하"
    let encoded = try bytes(text, EncodingDetector.cjkEUCKR)
    #expect(utf8Invalid(encoded))
    let file = fileWithTexts([(0x01, encoded)])
    let (detection, _) = try EncodingDetector(preferredRegion: .korean).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == EncodingDetector.cjkEUCKR)
}

@Test func shortBig5() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let encoded = try bytes("中文測試", EncodingDetector.cjkBig5)
    #expect(utf8Invalid(encoded))
    let file = fileWithTexts([(0x05, encoded)])
    let (detection, _) = try EncodingDetector(preferredRegion: .traditionalChinese).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == EncodingDetector.cjkBig5)
}

@Test func forcedOverride() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let encoded = try bytes("中文測試", EncodingDetector.cjkBig5)
    let file = fileWithTexts([(0x05, encoded)])
    let detector = EncodingDetector(
        preferredRegion: .traditionalChinese, forcedEncoding: .shiftJIS
    )
    let (detection, _) = try detector.detect(file: file, budget: &detectBudget)
    #expect(detection.encoding == .shiftJIS)
    #expect(detection.confidence == .high)
    #expect(detection.method == .forced)
}

@Test func gathersAcrossTracksAndSkipsASCII() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let big5 = try bytes("中文測試", EncodingDetector.cjkBig5)
    var arena = PayloadArena()
    let s1 = arena.append(big5)
    let s2 = arena.append(Array("Track 1".utf8))
    let e1 = RawMIDIEvent(
        tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x03, data2: 0,
        payload: .arena(s1)
    )
    let e2 = RawMIDIEvent(
        tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x03, data2: 0,
        payload: .arena(s2)
    )
    let file = ParsedMIDIFile(
        format: .type1, timeDivision: .ppq(480),
        tracks: [
            ParsedMIDIFile.Track(events: [e1], endTick: 0),
            ParsedMIDIFile.Track(events: [e2], endTick: 0),
        ],
        arena: arena
    )
    let (detection, _) = try EncodingDetector(preferredRegion: .traditionalChinese).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == EncodingDetector.cjkBig5)
}

@Test func riffInfoFeedsSample() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let ascii = fileWithTexts([(0x03, Array("Piano".utf8))])
    let info = ["INAM": try bytes("中文測試", EncodingDetector.cjkBig5)]
    let (detection, _) = try EncodingDetector(preferredRegion: .traditionalChinese)
        .detect(file: ascii, riffInfo: info, budget: &detectBudget)
    #expect(detection.encoding == EncodingDetector.cjkBig5)
}

@Test func emptySampleDefaultsUTF8() throws {
    var detectBudget = MemoryBudget(limit: 1 << 20)
    let file = fileWithTexts([(0x03, Array("Piano".utf8))])
    let (detection, diagnostic) = try EncodingDetector(preferredRegion: .other).detect(
        file: file, budget: &detectBudget)
    #expect(detection.encoding == .utf8)
    #expect(detection.method == .utf8Strict)
    #expect(diagnostic.code == .encodingDetected)
}

@Test func decodeHelper() throws {
    #expect(EncodingDetector.decode(Array("abc".utf8), as: .utf8) == "abc")
    // Undecodable bytes in the claimed encoding fall back to lossy UTF-8
    // (degrades, never traps).
    let bad: [UInt8] = [0xFF, 0xFE, 0xFD]
    #expect(EncodingDetector.decode(bad, as: .utf8) == String(decoding: bad, as: UTF8.self))
}

@Test func sampleBudgetedBeforeCopy() throws {
    // A non-ASCII lyric part bigger than the budget: the part reserve
    // throws before any sample bytes are duplicated.
    let text = String(repeating: "中文測試", count: 8)  // 96 Big5 bytes
    let encoded = try bytes(text, EncodingDetector.cjkBig5)
    #expect(utf8Invalid(encoded))
    let file = fileWithTexts([(0x01, encoded)])
    var tiny = MemoryBudget(limit: 16)
    do {
        _ = try EncodingDetector(preferredRegion: .traditionalChinese)
            .detect(file: file, budget: &tiny)
        Issue.record("expected limitExceeded")
    } catch EngineError.limitExceeded {
    } catch {
        Issue.record("wrong error: \(error)")
    }
    // Control: ample budget detects Big5.
    var ample = MemoryBudget(limit: 1 << 20)
    let (detection, _) = try EncodingDetector(preferredRegion: .traditionalChinese)
        .detect(file: file, budget: &ample)
    #expect(detection.encoding == EncodingDetector.cjkBig5)
}
