// SPDX-License-Identifier: GPL-3.0-or-later
// Loose MT-32 .syx patch banks beside a song: candidate selection,
// parsing, embedded-DT1 dedup, and end-to-end injection through the
// load-time silent-drive preload (fake MT-32 emulator, no audio).

import Foundation
import MidiBackends
import MidiEngineKit
import Synchronization
import Testing

@testable import MidiEngineKit

// MARK: - Pure selection / parsing

@Suite struct MT32SyxBankPureTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("syx-pure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func preferredSkipsParenthesisedAnnotation() {
        let plain = URL(fileURLWithPath: "/x/CNI.SYX")
        let annotated = URL(fileURLWithPath: "/x/CNI (2026-12-14 Sierra批).SYX")
        #expect(MT32SyxBank.preferred([annotated, plain]) == plain)
        #expect(MT32SyxBank.preferred([plain, annotated]) == plain)
    }

    @Test func preferredShorterNameWinsOtherwise() {
        let short = URL(fileURLWithPath: "/x/KQ5.SYX")
        let long = URL(fileURLWithPath: "/x/KingsQuest5PatchBank.SYX")
        #expect(MT32SyxBank.preferred([long, short]) == short)
        #expect(MT32SyxBank.preferred([]) == nil)
    }

    @Test func candidatesAreCaseInsensitiveAndIncludeSubfolder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("01 - Opening.mid")
        try Data().write(to: song)
        try Data([0xF0, 0xF7]).write(to: dir.appendingPathComponent("KQ5.SYX"))
        try Data([0xF0, 0xF7]).write(to: dir.appendingPathComponent("lower.syx"))
        let sub = dir.appendingPathComponent("original-syx", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data([0xF0, 0xF7]).write(to: sub.appendingPathComponent("HBG1.SYX"))
        try Data().write(to: dir.appendingPathComponent("notes.txt"))

        let found = MT32SyxBank.candidates(forSongAt: song).map(\.lastPathComponent)
        #expect(Set(found) == ["KQ5.SYX", "lower.syx", "HBG1.SYX"])
    }

    @Test func parseConcatenatedMessages() {
        let m1 = RuntimeSMF.dt1(device: 0x10, address: 0x030000, data: [1, 2, 3])
        let m2 = RuntimeSMF.dt1(device: 0x10, address: 0x040000, data: [4, 5])
        #expect(MT32SyxBank.parse(data: Data(m1 + m2)) == [m1, m2])
        #expect(MT32SyxBank.parse(data: Data(m1)) == [m1])
    }

    @Test func preferredSameStemBeatsShorterSharedName() {
        let song = URL(fileURLWithPath: "/x/01 - Opening.mid")
        let sameStem = URL(fileURLWithPath: "/x/01 - Opening.SYX")
        let shorter = URL(fileURLWithPath: "/x/A.SYX")
        #expect(MT32SyxBank.preferred([shorter, sameStem], songURL: song) == sameStem)
        // Without the song context the shorter shared name still wins.
        #expect(MT32SyxBank.preferred([shorter, sameStem]) == shorter)
    }

    @Test func parseSMFFramedMessagesStripsVarlen() {
        // HOF_SYX.syx ships SMF framing (F0 <varlen> … F7); RuntimeSMF.sysEx
        // produces exactly that shape. Parsing must normalise it away.
        let m1 = RuntimeSMF.dt1(device: 0x10, address: 0x030000, data: [1, 2, 3])
        let m2 = RuntimeSMF.dt1(device: 0x10, address: 0x200000, data: [4, 5])
        let framed = RuntimeSMF.sysEx(m1) + RuntimeSMF.sysEx(m2)
        #expect(MT32SyxBank.parse(data: Data(framed)) == [m1, m2])
    }

    @Test func parseMixedRawAndSMFFramedMessages() {
        let raw = RuntimeSMF.dt1(device: 0x10, address: 0x030000, data: [9])
        let framedMsg = RuntimeSMF.dt1(device: 0x10, address: 0x040000, data: [8, 8])
        let mixed = raw + RuntimeSMF.sysEx(framedMsg) + raw
        #expect(MT32SyxBank.parse(data: Data(mixed)) == [raw, framedMsg, raw])
    }

    @Test func parseRejectsTruncatedVarlen() {
        // Varlen announces 10 payload bytes but the file ends early.
        #expect(MT32SyxBank.parse(data: Data([0xF0, 0x8A, 0x41, 0x10])) == nil)
    }

    @Test func parseRejectsMalformedInput() {
        #expect(MT32SyxBank.parse(data: Data()) == nil)
        #expect(MT32SyxBank.parse(data: Data([0x41, 0x10, 0xF7])) == nil)  // no F0 start
        #expect(MT32SyxBank.parse(data: Data([0xF0, 0x41, 0x10])) == nil)  // unterminated
        #expect(MT32SyxBank.parse(data: Data([0xF0, 0xF7, 0x00])) == nil)  // trailing garbage
        let oversize = Data(count: MT32SyxBank.maxFileBytes + 1)
        #expect(MT32SyxBank.parse(data: oversize) == nil)
    }
}

// MARK: - End-to-end through load (fake MT-32 emulator)

private final class SyxFakeBox: @unchecked Sendable {
    private let storage = Mutex<[MT32FakeEmulator]>([])

    func make() -> any MT32Emulator {
        let fake = MT32FakeEmulator()
        storage.withLock { $0.append(fake) }
        return fake
    }

    var allSysEx: [[UInt8]] {
        storage.withLock { $0.flatMap { $0.sysex.map(\.bytes) } }
    }
}

@Suite(.serialized) struct MT32SyxPatchBankTests {
    private func makeEngine(box: SyxFakeBox) -> MIDIPlayerEngine {
        MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
            backendFactory: LiveBackendFactory(mt32EmulatorFactory: { box.make() }),
            startAudio: false)
    }

    private func songData(embeddedDT1: [UInt8]? = nil) -> Data {
        var events: [(tick: UInt32, bytes: [UInt8])] = []
        if let embeddedDT1 {
            events.append((0, RuntimeSMF.sysEx(embeddedDT1)))
        }
        events.append((480, [0x91, 60, 90]))
        events.append((9600, [0x81, 60, 0]))
        return RuntimeSMF.file(tracks: [RuntimeSMF.track(events)])
    }

    private func writeSong(
        in dir: URL, embeddedDT1: [UInt8]? = nil, name: String = "01 - Opening.mid"
    ) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try songData(embeddedDT1: embeddedDT1).write(to: url)
        return url
    }

    private func dt1(_ address: UInt32, _ fill: UInt8) -> [UInt8] {
        RuntimeSMF.dt1(device: 0x10, address: address, data: [fill, fill, fill, fill])
    }

    @Test(arguments: [false, true])
    func setupOnlyDoesNotBadgeCustomTimbres(embedded: Bool) async throws {
        let dir = try makeRuntimeDir(name: "syx-setup")
        defer { try? FileManager.default.removeItem(at: dir) }
        // SimCity 2000: reset, channel assignment, partial reserve and reverb.
        let setup = [
            RuntimeSMF.dt1(device: 0x10, address: 0x7F0000, data: [1]),
            RuntimeSMF.dt1(device: 0x10, address: 0x10000D, data: Array(1...9)),
            RuntimeSMF.dt1(device: 0x10, address: 0x100004, data: [3,4,3,4,3,4,3,4,4]),
            RuntimeSMF.dt1(device: 0x10, address: 0x100001, data: [0,3,2]),
        ]
        try Data(setup.joined()).write(to: dir.appendingPathComponent("Setup.syx"))
        let url = try writeSong(in: dir)
        if embedded {
            var events: [(tick: UInt32, bytes: [UInt8])] = setup.map { (0, RuntimeSMF.sysEx($0)) }
            events.append((480, [0x91, 60, 90]))
            events.append((9600, [0x81, 60, 0]))
            try RuntimeSMF.file(tracks: [RuntimeSMF.track(events)]).write(to: url)
        }
        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.mt32CustomTimbres == false)
        #expect(metadata?.mt32SyxBankName == (embedded ? nil : "Setup.syx"))
        #expect(box.allSysEx.contains(setup[3]))
    }

    @Test func onlyTimbreRegionsCount() {
        for address: UInt32 in [0x030000, 0x050000, 0x100001, 0x200000, 0x7F0000] {
            #expect(!MT32SyxBank.writesTimbre(dt1(address, 1)[...]))
        }
        let channelWrite = RuntimeSMF.dt1(device: 1, address: 0x02000A, data: [2])
        #expect(MT32SyxBank.writesTimbre(channelWrite[...]))
        #expect(MT32SyxBank.writesTimbre(dt1(0x087E0A, 1)[...]))
    }

    @Test func siblingBankIsPreloadedForMT32Target() async throws {
        let dir = try makeRuntimeDir(name: "syx-kq5like")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bankMsg = dt1(0x080000, 7)
        try Data(bankMsg).write(to: dir.appendingPathComponent("KQ5.SYX"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        #expect(await engine.currentState() == .ready)
        #expect(box.allSysEx.contains(bankMsg))
        let diagnostics = await engine.diagnosticsSummary()
        #expect(
            diagnostics.diagnostics.contains {
                $0.code == .mt32SyxPatchBank && $0.engineMessage == .bankApplied("KQ5.SYX", count: 1)
            })
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.mt32CustomTimbres == true)
        #expect(metadata?.mt32SyxBankName == "KQ5.SYX")
    }

    @Test func smfFramedBankIsNormalisedBeforeSending() async throws {
        let dir = try makeRuntimeDir(name: "syx-vlq")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bankMsg = dt1(0x030000, 7)
        // Write the bank SMF-framed (F0 <varlen> … F7), like HOF_SYX.syx.
        try Data(RuntimeSMF.sysEx(bankMsg))
            .write(to: dir.appendingPathComponent("HOF_SYX.syx"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        // The emulator must see the normalised message, never the varlen.
        #expect(box.allSysEx.contains(bankMsg))
    }

    @Test func embeddedBankWinsOverSiblingFile() async throws {
        let dir = try makeRuntimeDir(name: "syx-embedded")
        defer { try? FileManager.default.removeItem(at: dir) }
        let embedded = dt1(0x040000, 3)
        let sibling = dt1(0x030000, 7)
        try Data(sibling).write(to: dir.appendingPathComponent("HOF_SYX.syx"))
        let url = try writeSong(in: dir, embeddedDT1: embedded)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        #expect(box.allSysEx.contains(embedded))
        #expect(!box.allSysEx.contains(sibling))
        let diagnostics = await engine.diagnosticsSummary()
        #expect(
            diagnostics.diagnostics.contains {
                $0.code == .mt32SyxPatchBank && $0.engineMessage == .bankEmbedded("HOF_SYX.syx")
            })
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.mt32CustomTimbres == true)
        #expect(metadata?.mt32SyxBankName == nil)
    }

    @Test func duplicateBanksApplyOnlyThePreferredOne() async throws {
        let dir = try makeRuntimeDir(name: "syx-iceman")
        defer { try? FileManager.default.removeItem(at: dir) }
        let preferredMsg = dt1(0x030000, 9)
        let annotatedMsg = dt1(0x040000, 8)
        try Data(preferredMsg).write(to: dir.appendingPathComponent("CNI.SYX"))
        try Data(annotatedMsg)
            .write(to: dir.appendingPathComponent("CNI (2026-12-14 Sierra批).SYX"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        #expect(box.allSysEx.contains(preferredMsg))
        #expect(!box.allSysEx.contains(annotatedMsg))
        let diagnostics = await engine.diagnosticsSummary()
        #expect(
            diagnostics.diagnostics.contains {
                $0.code == .mt32SyxPatchBank && $0.engineMessage == .banksIgnored("CNI.SYX", count: 1)
            })
    }

    @Test func bankInOriginalSyxSubfolderIsFound() async throws {
        let dir = try makeRuntimeDir(name: "syx-hoyle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("original-syx", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let bankMsg = dt1(0x030000, 5)
        try Data(bankMsg).write(to: sub.appendingPathComponent("HBG1.SYX"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        #expect(box.allSysEx.contains(bankMsg))
    }

    @Test func malformedBankIsSkippedWithoutBlockingPlayback() async throws {
        let dir = try makeRuntimeDir(name: "syx-broken")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00, 0x01, 0x02]).write(to: dir.appendingPathComponent("BROKEN.SYX"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        #expect(await engine.currentState() == .ready)
        let diagnostics = await engine.diagnosticsSummary()
        #expect(
            diagnostics.diagnostics.contains {
                $0.code == .mt32SyxPatchBank && $0.severity == .warning
            })
    }

    /// Injection is target-independent (so a later manual switch to
    /// MT-32 can still apply the bank), but a non-MT-32 load never
    /// sends it anywhere: no MT-32 emulator is even built.
    @Test func nonMT32TargetPreparesButNeverSendsTheBank() async throws {
        let dir = try makeRuntimeDir(name: "syx-gm")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(dt1(0x080000, 7)).write(to: dir.appendingPathComponent("KQ5.SYX"))
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
        #expect(await engine.currentState() == .ready)
        #expect(box.allSysEx.isEmpty)
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.mt32CustomTimbres == true)
        #expect(metadata?.mt32SyxBankName == "KQ5.SYX")
    }

    /// Regression: a song the prescan misidentifies (loads as GM/GS)
    /// keeps its sibling bank in the prepared events, so switching
    /// the sound source to MT-32 afterwards applies the custom
    /// timbres through the handoff preload.
    @Test func misidentifiedSongAppliesBankAfterBackendSwitch() async throws {
        let dir = try makeRuntimeDir(name: "syx-switch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bankMsg = dt1(0x080000, 7)
        try Data(bankMsg).write(to: dir.appendingPathComponent("KQ5.SYX"))
        // Notes-only song: prescan reads GM, automatic picks FluidSynth.
        let url = try writeSong(in: dir)

        let box = SyxFakeBox()
        let engine = makeEngine(box: box)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .automatic))
        #expect(await engine.currentState() == .ready)
        #expect(box.allSysEx.isEmpty)  // nothing sent while on GM/GS

        try await engine.setBackend(.fixed(.mt32))
        #expect(box.allSysEx.contains(bankMsg))  // handoff preload sent it
        let metadata = await engine.currentSongMetadata()
        #expect(metadata?.mt32CustomTimbres == true)
        #expect(metadata?.mt32SyxBankName == "KQ5.SYX")
    }
}
