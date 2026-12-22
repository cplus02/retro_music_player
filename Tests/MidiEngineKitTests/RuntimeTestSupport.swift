// SPDX-License-Identifier: GPL-3.0-or-later
// E26/E27 shared test support: tiny SMF/DLS builders, a deterministic async
// gate and a headless render pump (no fixtures copied from other files).

import Foundation
import MidiCompat
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Synchronization
import Testing

enum RuntimePaths {
    static let fixtureRoot: URL = {
        let here = URL(fileURLWithPath: #filePath)
        return
            here.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }()
    static var generalUser: String {
        fixtureRoot.appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2").path
    }
    static var museScoreSF3: String {
        fixtureRoot.appendingPathComponent("Vendor/SoundFonts/MuseScore_General.sf3").path
    }
    static var vintageSF2: String {
        fixtureRoot.appendingPathComponent(
            "Vendor/src/fluidsynth/sf2/VintageDreamsWaves-v2.sf2"
        ).path
    }
    static var vintageDLS: String {
        fixtureRoot.appendingPathComponent(
            "Vendor/src/fluidsynth/sf2/VintageDreamsWaves-v2.dls"
        ).path
    }
}

func writeRuntimeTemp(_ data: Data, name: String, ext: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "runtime-\(name)-\(UInt64.random(in: 0...UInt64.max)).\(ext)"
        )
    try data.write(to: url)
    return url
}

func makeRuntimeDir(name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "runtime-\(name)-\(UInt64.random(in: 0...UInt64.max))"
        )
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - SMF builder

enum RuntimeSMF {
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

    static func portMeta(_ port: UInt8) -> [UInt8] {
        [0xFF, 0x21, 0x01, port]
    }

    /// SMF SysEx event framing: F0 + VLQ(payload count) + payload minus F0.
    static func sysEx(_ bytes: [UInt8]) -> [UInt8] {
        precondition(bytes.first == 0xF0)
        return [0xF0] + vlq(UInt32(bytes.count - 1)) + Array(bytes.dropFirst())
    }

    static func gsReset() -> [UInt8] {
        [0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7]
    }

    static func xgReset() -> [UInt8] {
        [0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
    }

    static func gmReset() -> [UInt8] {
        [0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7]
    }

    static func dt1(device: UInt8, address: UInt32, data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [
            0xF0, 0x41, device, 0x16, 0x12, UInt8((address >> 16) & 0xFF),
            UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF),
        ]
        out.append(contentsOf: data)
        var sum = 0
        for byte in out[5...] { sum += Int(byte) }
        out.append(UInt8((128 - sum & 0x7F) & 0x7F))
        out.append(0xF7)
        return out
    }

    static func track(_ events: [(tick: UInt32, bytes: [UInt8])]) -> [UInt8] {
        var body: [UInt8] = []
        var last: UInt32 = 0
        for event in events.sorted(by: { $0.tick < $1.tick }) {
            body += vlq(event.tick - last)
            last = event.tick
            body += event.bytes
        }
        body += vlq(0) + [0xFF, 0x2F, 0x00]
        return body
    }

    static func file(tracks: [[UInt8]], format: UInt16? = nil) -> Data {
        var out: [UInt8] = [0x4D, 0x54, 0x68, 0x64]
        let f = format ?? (tracks.count > 1 ? 1 : 0)
        out += [0, 0, 0, 6, UInt8(f >> 8), UInt8(f & 0xFF)]
        out += [0, UInt8(tracks.count), 0x01, 0xE0]
        for body in tracks {
            out += [0x4D, 0x54, 0x72, 0x6B]
            let n = UInt32(body.count)
            out += [
                UInt8(n >> 24), UInt8((n >> 16) & 0xFF),
                UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF),
            ]
            out += body
        }
        return Data(out)
    }
}

// MARK: - Minimal DLS builder (one sine instrument, bank 0 program 0)

struct RuntimeRIFF {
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
    mutating func chunk(_ id: String, _ body: (inout RuntimeRIFF) -> Void) {
        tag(id)
        var inner = RuntimeRIFF()
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func list(_ type: String, _ body: (inout RuntimeRIFF) -> Void) {
        tag("LIST")
        var inner = RuntimeRIFF()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
        if inner.bytes.count & 1 == 1 { bytes.append(0) }
    }
    mutating func riff(_ type: String, _ body: (inout RuntimeRIFF) -> Void) {
        tag("RIFF")
        var inner = RuntimeRIFF()
        inner.tag(type)
        body(&inner)
        u32(UInt32(inner.bytes.count))
        bytes += inner.bytes
    }
}

func makeRuntimeDLS(
    unityNote: UInt16 = 60, sampleHz: Double = 440,
    drumBank: Bool = false, name: String = "Runtime Sine"
) -> Data {
    var b = RuntimeRIFF()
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
                    $0.u32(drumBank ? 0x8000_0000 : 0)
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
                            $0.u16(unityNote)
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
                ins.list("INFO") { info in
                    info.chunk("INAM") { $0.bytes += Array(name.utf8) + [0] }
                }
            }
        }
        root.list("wvpl") { wvpl in
            wvpl.list("wave") { wave in
                wave.chunk("fmt ") {
                    $0.u16(1)
                    $0.u16(1)
                    $0.u32(44_100)
                    $0.u32(88_200)
                    $0.u16(2)
                    $0.u16(16)
                }
                wave.chunk("data") {
                    for i in 0..<44_100 {
                        let s =
                            sin(2 * Double.pi * sampleHz * Double(i) / 44_100) * 0.8
                        $0.i16(Int16((s * 32767).rounded()))
                    }
                }
            }
        }
        root.list("INFO") { info in
            info.chunk("INAM") { $0.bytes += Array(name.utf8) + [0] }
            info.chunk("ICOP") { $0.bytes += Array("CC0 test fixture".utf8) + [0] }
        }
    }
    return Data(b.bytes)
}

// MARK: - Minimal SF2 header-only builder (large-file preflight test)

func makeRuntimeSF2HeaderOnlyFile(
    payloadBytes: Int, name: String = "Header Only"
) throws -> URL {
    func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8(v >> 24)]
    }
    func chunk(_ id: String, _ body: [UInt8]) -> [UInt8] {
        var out = Array(id.utf8) + le32(UInt32(body.count)) + body
        if body.count & 1 == 1 { out.append(0) }
        return out
    }
    var infoBody = chunk("INAM", Array(name.utf8) + [0])
    infoBody += chunk("ICOP", Array("Test license".utf8) + [0])
    var sfInfo: [UInt8] = Array("INFO".utf8) + infoBody
    sfInfo = Array("LIST".utf8) + le32(UInt32(sfInfo.count)) + sfInfo
    // sdta's declared size includes the sparse sample payload; the bytes we
    // physically write stop after the smpl header.
    let samplePad = payloadBytes & 1
    let sdtaBody = Array("smpl".utf8) + le32(UInt32(payloadBytes))
    var sdta: [UInt8] = Array("sdta".utf8) + sdtaBody
    sdta =
        Array("LIST".utf8)
        + le32(UInt32(sdta.count + payloadBytes + samplePad)) + sdta
    var phdr: [UInt8] = []
    var preset = [UInt8](repeating: 0, count: 38)
    let presetName = Array("Header Preset".utf8)
    preset.replaceSubrange(0..<presetName.count, with: presetName)
    phdr += preset
    phdr += [UInt8](repeating: 0, count: 38)
    var pdtaBody = Array("pdta".utf8)
    pdtaBody += chunk("phdr", phdr)
    let pdta = Array("LIST".utf8) + le32(UInt32(pdtaBody.count)) + pdtaBody
    var header = Array("RIFF".utf8) + le32(0) + Array("sfbk".utf8)
    header += sfInfo
    header += sdta
    let pdtaOffset = header.count + payloadBytes + samplePad
    let total = pdtaOffset + pdta.count
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "runtime-large-\(UInt64.random(in: 0...UInt64.max)).sf2"
        )
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    var riffHeader = header
    riffHeader.replaceSubrange(4..<8, with: Data(le32(UInt32(total - 8))))
    try handle.write(contentsOf: Data(riffHeader))
    try handle.seek(toOffset: UInt64(pdtaOffset))
    try handle.write(contentsOf: Data(pdta))
    return url
}

// MARK: - Deterministic async gate

final class RuntimeGate: @unchecked Sendable {
    private struct State {
        var entered = 0
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { state -> Bool in
                state.entered += 1
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    var enteredCount: Int { state.withLock { $0.entered } }
}

// MARK: - Headless pump

/// Drive only while a command is pending. Do not combine with a free-running pump.
func pumpUntilDone<T: Sendable>(
    _ engine: MIDIPlayerEngine, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let done = Mutex(false)
    let task = Task {
        defer { done.withLock { $0 = true } }
        return try await work()
    }
    defer { task.cancel() }
    for _ in 0..<20_000 {
        if done.withLock({ $0 }) { return try await task.value }
        engine.testHooks.pump(frames: 512)
        try await Task.sleep(nanoseconds: 500_000)
    }
    Issue.record("pumpUntilDone timed out")
    throw CancellationError()
}

final class RuntimePump: Sendable {
    private final class Flag: @unchecked Sendable {
        let running = Atomic<Bool>(true)
    }
    private let flag = Flag()
    private let task: Task<Void, Never>

    init(_ engine: MIDIPlayerEngine) {
        let flag = flag
        task = Task {
            while flag.running.load(ordering: .relaxed) {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
    }

    func stop() async {
        flag.running.store(false, ordering: .relaxed)
        await task.value
    }
}

// MARK: - Minimal RMI wrapper (embedded DLS)

func makeRuntimeRMI(smf: Data, dls: Data) -> Data {
    var dataChunk: [UInt8] =
        Array("data".utf8) + RuntimeSMF.le32(UInt32(smf.count)) + [UInt8](smf)
    if smf.count % 2 == 1 { dataChunk += [0] }
    let body: [UInt8] = Array("RMID".utf8) + dataChunk + [UInt8](dls)
    return Data(
        Array("RIFF".utf8) + RuntimeSMF.le32(UInt32(body.count)) + body
    )
}

// MARK: - Compat selection probe

func selectedSources(
    engine: CompatEngine, port: UInt8, program: UInt8 = 0, channel: UInt8 = 0,
    reset: ResetMarker? = nil
) -> [PresetSourceID] {
    var engine = engine
    var output = CompatOutput()
    if let reset {
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7]))
        engine.process(
            .sysEx(port: port, decoded: .reset(reset), handle: handle),
            into: &output
        )
    }
    engine.process(
        .voice(
            RawMIDIEvent(
                tick: 0, kind: .programChange, channel: channel, port: port,
                data1: program, data2: 0, payload: .inlineValue(value: 0, length: 0)
            )),
        into: &output
    )
    var sources: [PresetSourceID] = []
    for index in 0..<output.eventCount {
        guard let event = output.events[index] else { continue }
        if case .selectPreset(let source, _, _) = event.event {
            sources.append(source)
        }
    }
    return sources
}
