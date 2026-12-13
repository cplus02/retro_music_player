// SPDX-License-Identifier: GPL-3.0-or-later
// E03: RMI container + KAR lyric selection tests.

import Foundation
import MidiEngineCore
import Testing

private func karTrack() -> SMFBuilder.Track {
    var t = SMFBuilder.Track()
    t.noteOn(channel: 0, key: 60, velocity: 100)
    t.endOfTrack()
    return t
}

@Test func rmiRoundTrip() throws {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let rmi = SMFBuilder.rmi(
        smf: smf,
        info: [
            ("INAM", Array("Test Song".utf8)),
            ("IART", Array("Tester".utf8)),
        ],
        dlsContent: [0x01, 0x02, 0x03, 0x04]
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, diags) = try RIFFMIDIParser().parse(rmi, budget: &budget)
    #expect(file.midi.tracks.count == 1)
    #expect(file.midi.tracks[0].events.count == 1)
    #expect(file.info["INAM"] == Array("Test Song".utf8))
    #expect(file.info["IART"] == Array("Tester".utf8))
    #expect(file.embeddedDLS == Data(SMFBuilder.dlsChunk(content: [0x01, 0x02, 0x03, 0x04])))
    #expect(diags.isEmpty)
}

@Test func rmiStripsInfoNULAndCountsDLSBudget() throws {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let dls = [UInt8](repeating: 0xAA, count: 1000)
    let rmi = SMFBuilder.rmi(
        smf: smf, info: [("INAM", Array("Test Song\u{0}".utf8))], dlsContent: dls
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let usedBefore = budget.used
    let (file, _) = try RIFFMIDIParser().parse(rmi, budget: &budget)
    #expect(file.info["INAM"] == Array("Test Song".utf8))
    #expect(budget.used - usedBefore >= 1000)  // DLS bytes are budgeted.
    // And a budget too small for the DLS must fail loudly.
    var tiny = MemoryBudget(limit: 100)
    var threw = false
    do {
        _ = try RIFFMIDIParser().parse(rmi, budget: &tiny)
    } catch {
        threw = true
    }
    #expect(threw)
}

@Test func rmiWithoutDLS() throws {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try RIFFMIDIParser().parse(SMFBuilder.rmi(smf: smf), budget: &budget)
    #expect(file.embeddedDLS == nil)
    #expect(file.midi.tracks.count == 1)
}

@Test func rmiSubdataBudgetedBeforeCopy() throws {
    // Clean RMI (no INFO/DLS/diagnostics): the SMF subdata reserve is the
    // parser's FIRST reserve, so a budget one byte short must throw
    // limitExceeded before the subdata copy is allocated.
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let rmi = SMFBuilder.rmi(smf: smf)
    var tiny = MemoryBudget(limit: smf.count - 1)
    do {
        _ = try RIFFMIDIParser().parse(rmi, budget: &tiny)
        Issue.record("expected limitExceeded")
    } catch EngineError.limitExceeded {
    } catch {
        Issue.record("wrong error: \(error)")
    }
    // Control: room for the subdata plus parse slack succeeds.
    var ample = MemoryBudget(limit: smf.count + 65536)
    let (file, diags) = try RIFFMIDIParser().parse(rmi, budget: &ample)
    #expect(file.midi.tracks.count == 1)
    #expect(diags.isEmpty)
}

@Test func rmiRejectsNonRMID() {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let wave = Data(
        Array("RIFF".utf8) + SMFBuilder.le32(4) + Array("WAVE".utf8)
    )
    for data in [smf, wave] {
        var budget = MemoryBudget(limit: 1 << 20)
        var threwInvalid = false
        do {
            _ = try RIFFMIDIParser().parse(data, budget: &budget)
        } catch let e as EngineError {
            threwInvalid = (e == .invalidMIDIFormat("not RIFF RMID"))
        } catch {}
        #expect(threwInvalid)
    }
}

@Test func rmiTruncatedIsLenient() throws {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let full = SMFBuilder.rmi(smf: smf)
    // Cut inside track 1's first note (SMF needs 30 bytes, gets 25).
    let cut = full.prefix(12 + 8 + 25)
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, diags) = try RIFFMIDIParser().parse(Data(cut), budget: &budget)
    #expect(file.midi.tracks.count == 1)
    #expect(diags.contains(where: { $0.code == .truncatedTrack }))
    #expect(diags.contains(where: { $0.code == .missingEndOfTrack }))
}

@Test func rmiIgnoresUnknownChunks() throws {
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let junk: [UInt8] = Array("JUNK".utf8) + SMFBuilder.le32(6) + [1, 2, 3, 4, 5, 6]
    var body: [UInt8] = Array("RMID".utf8) + junk
    body += Array("data".utf8) + SMFBuilder.le32(UInt32(smf.count)) + [UInt8](smf)
    let raw: [UInt8] = Array("RIFF".utf8) + SMFBuilder.le32(UInt32(body.count)) + body
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, diags) = try RIFFMIDIParser().parse(Data(raw), budget: &budget)
    #expect(file.midi.tracks.count == 1)
    #expect(file.midi.tracks[0].events.count == 1)
    #expect(diags.isEmpty)
}

@Test func rmiInfoBeforeData() throws {
    // Reviewer case (a): LIST INFO preceding data must parse identically.
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    for infoFirst in [false, true] {
        let rmi = SMFBuilder.rmi(
            smf: smf, info: [("INAM", Array("Order".utf8))], infoFirst: infoFirst
        )
        var budget = MemoryBudget(limit: 1 << 20)
        let (file, diags) = try RIFFMIDIParser().parse(rmi, budget: &budget)
        #expect(file.midi.tracks.count == 1, "infoFirst=\(infoFirst)")
        #expect(file.info["INAM"] == Array("Order".utf8), "infoFirst=\(infoFirst)")
        #expect(diags.isEmpty, "infoFirst=\(infoFirst)")
    }
}

@Test func rmiOddLengthPaddingSkips() throws {
    // Reviewer case (b): odd-length subchunk/chunk pad bytes must be
    // skipped — followers still parse (5-byte INAM, 3-byte DLS content).
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let rmi = SMFBuilder.rmi(
        smf: smf, info: [("INAM", Array("Hello".utf8))], dlsContent: [9, 9, 9]
    )
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, diags) = try RIFFMIDIParser().parse(rmi, budget: &budget)
    #expect(file.info["INAM"] == Array("Hello".utf8))
    #expect(file.midi.tracks.count == 1)
    #expect(file.embeddedDLS == Data(SMFBuilder.dlsChunk(content: [9, 9, 9])))
    #expect(diags.isEmpty)
}

@Test func rmiTrailingDLSBudgetedExactly() throws {
    // Reviewer case (c): trailing valid DLS extracts byte-exact and its
    // owned copy charges the budget (over-limit fails loudly, no partial).
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let dls = [UInt8](repeating: 0x5A, count: 500)
    let rmi = SMFBuilder.rmi(smf: smf, dlsContent: dls)
    var budget = MemoryBudget(limit: 1 << 20)
    let usedBefore = budget.used
    let (file, diags) = try RIFFMIDIParser().parse(rmi, budget: &budget)
    #expect(file.embeddedDLS == Data(SMFBuilder.dlsChunk(content: dls)))
    #expect(diags.isEmpty)
    let expected = SMFBuilder.dlsChunk(content: dls).count
    #expect(budget.used - usedBefore >= expected)
    var tiny = MemoryBudget(limit: 64)
    var threw = false
    do {
        _ = try RIFFMIDIParser().parse(rmi, budget: &tiny)
    } catch {
        threw = true
    }
    #expect(threw)
}

@Test func rmiTruncatedInfoDegradesGracefully() throws {
    // Reviewer case (d): truncation inside LIST INFO degrades to a
    // diagnostic (SMF music still parses); never traps, never throws.
    let smf = SMFBuilder.file(
        format: 0, division: SMFBuilder.ppq(480), tracks: [karTrack().build()]
    )
    let full = [UInt8](
        SMFBuilder.rmi(smf: smf, info: [("INAM", Array("TruncatedTitle".utf8))])
    )
    // Cut mid-title: data chunk (8 + smf + pad) + LIST head (8) + "INFO" (4)
    // + INAM head (8), then 4 bytes into the 14-byte value. SMF intact.
    let dataLen = 8 + smf.count + (smf.count % 2)
    let cutAt = 12 + dataLen + 8 + 4 + 8 + 4
    #expect(cutAt < full.count)
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, diags) = try RIFFMIDIParser().parse(
        Data(full.prefix(cutAt)), budget: &budget
    )
    #expect(file.midi.tracks.count == 1)
    #expect(diags.contains(where: { $0.code == .truncatedTrack }))
}

private func lyricBytes(_ file: ParsedMIDIFile, _ line: KaraokeLyricExtractor.Line) -> [UInt8] {
    Array(file.arena[line.slice])
}

@Test func karWithAtKUsesFF01Only() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x01, bytes: Array("@KMIDI KARAOKE FILE".utf8))
    t.text(type: 0x01, bytes: Array("/Hel-".utf8))
    t.text(type: 0x01, bytes: Array("\\World".utf8))
    t.text(type: 0x01, bytes: Array("plain".utf8))
    t.text(type: 0x05, bytes: Array("DECOY".utf8))
    t.endOfTrack()
    let smf = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try SMFParser().parse(smf, budget: &budget)
    let result = KaraokeLyricExtractor().extract(from: file)
    #expect(result.lines.count == 3)
    #expect(lyricBytes(file, result.lines[0]) == Array("Hel-".utf8))
    #expect(result.lines[0].breakBefore == .newLine)
    #expect(lyricBytes(file, result.lines[1]) == Array("World".utf8))
    #expect(result.lines[1].breakBefore == .newParagraph)
    #expect(lyricBytes(file, result.lines[2]) == Array("plain".utf8))
    #expect(result.lines[2].breakBefore == .none)
    #expect(result.headers.count == 1)  // The @K detector itself.
    // No FF05 content anywhere in the output.
    for line in result.lines + result.headers {
        #expect(!lyricBytes(file, line).starts(with: Array("DECOY".utf8)))
    }
}

@Test func karWithoutAtKUsesFF05Only() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x03, bytes: Array("Piano".utf8))
    t.text(type: 0x01, bytes: Array("notes".utf8))
    t.text(type: 0x05, bytes: Array("Hello".utf8))
    t.endOfTrack()
    let smf = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try SMFParser().parse(smf, budget: &budget)
    let result = KaraokeLyricExtractor().extract(from: file)
    #expect(result.lines.count == 1)
    #expect(lyricBytes(file, result.lines[0]) == Array("Hello".utf8))
    #expect(result.lines[0].breakBefore == .none)
    #expect(result.headers.isEmpty)
}

@Test func karHeadersStoredSeparately() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x01, bytes: Array("@KMIDI KARAOKE FILE".utf8))
    t.text(type: 0x01, bytes: Array("@TMy Title".utf8))
    t.text(type: 0x01, bytes: Array("@LLanguage".utf8))
    t.text(type: 0x01, bytes: Array("Lyric".utf8))
    t.endOfTrack()
    let smf = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try SMFParser().parse(smf, budget: &budget)
    let result = KaraokeLyricExtractor().extract(from: file)
    #expect(result.headers.count == 3)
    #expect(result.lines.count == 1)
    #expect(lyricBytes(file, result.lines[0]) == Array("Lyric".utf8))
}

@Test func karBreakOnlyAndEmptyLines() throws {
    var t = SMFBuilder.Track()
    t.text(type: 0x01, bytes: Array("@K".utf8))
    t.text(type: 0x01, bytes: Array("/".utf8))
    t.text(type: 0x01, bytes: [])
    t.text(type: 0x01, bytes: Array("x".utf8))
    t.endOfTrack()
    let smf = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try SMFParser().parse(smf, budget: &budget)
    let result = KaraokeLyricExtractor().extract(from: file)
    #expect(result.lines.count == 2)  // "/" (break, empty) + "x"; "" skipped.
    #expect(result.lines[0].breakBefore == .newLine)
    #expect(lyricBytes(file, result.lines[0]).isEmpty)
}

@Test func karDetectionIsPrefixMatch() throws {
    // "@K" buried mid-text must NOT trigger KAR mode.
    var t = SMFBuilder.Track()
    t.text(type: 0x01, bytes: Array("a@K".utf8))
    t.text(type: 0x05, bytes: Array("Hello".utf8))
    t.endOfTrack()
    let smf = SMFBuilder.file(format: 0, division: SMFBuilder.ppq(480), tracks: [t.build()])
    var budget = MemoryBudget(limit: 1 << 20)
    let (file, _) = try SMFParser().parse(smf, budget: &budget)
    let result = KaraokeLyricExtractor().extract(from: file)
    #expect(result.lines.count == 1)
    #expect(lyricBytes(file, result.lines[0]) == Array("Hello".utf8))
}
