// SPDX-License-Identifier: GPL-3.0-or-later
// E27: MT-32 ROM runtime API, hot swap and the three v1.8 bug fixes.

import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore
@_spi(Testing) import MidiEngineKit
import MidiSequencer
import Synchronization
import Testing

@testable import MidiEngineKit

private func makeE27Engine(
    profile: SoundFontProfile = SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
    fake: (any MT32Emulator)? = nil,
    factory: (@Sendable () -> any MT32Emulator)? = nil
) -> MIDIPlayerEngine {
    MIDIPlayerEngine(
        soundFontProfile: profile,
        backendFactory: LiveBackendFactory(
            mt32Emulator: fake, mt32EmulatorFactory: factory),
        startAudio: false
    )
}

private func e27MT32Song() throws -> URL {
    let body = RuntimeSMF.track([
        (
            0,
            RuntimeSMF.sysEx(
                RuntimeSMF.dt1(
                    device: 0x10, address: 0x030000,
                    data: [UInt8](repeating: 7, count: 16)))
        ),
        (0, [0x91, 60, 90]),
        (9600, [0x81, 60, 0]),
    ])
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "mt32e27", ext: "mid")
}

private func e27GMSong() throws -> URL {
    let body = RuntimeSMF.track([
        (0, [0x90, 60, 90]),
        (9600, [0x80, 60, 0]),
    ])
    return try writeRuntimeTemp(RuntimeSMF.file(tracks: [body]), name: "gme27", ext: "mid")
}

private func e27Scan(
    cm32l: Bool = true, old: Bool = true
) -> MT32ROMScan {
    let directory = URL(fileURLWithPath: "/tmp/fake-roms")
    var complete: [MT32ROMSet] = []
    if cm32l {
        complete.append(
            MT32ROMSet(
                machineID: "cm32l_1_02", family: .cm32l, directory: directory,
                controlDescription: "CM-32L Control", pcmDescription: "CM-32L PCM",
                controlSHA1: String(repeating: "a", count: 40),
                pcmSHA1: String(repeating: "b", count: 40)
            ))
    }
    if old {
        complete.append(
            MT32ROMSet(
                machineID: "mt32_1_07", family: .mt32Old, directory: directory,
                controlDescription: "MT-32 Control", pcmDescription: "MT-32 PCM",
                controlSHA1: String(repeating: "c", count: 40),
                pcmSHA1: String(repeating: "d", count: 40)
            ))
    }
    return MT32ROMScan(complete: complete)
}

private func waitUntilE27(
    timeout: Double = 8, _ condition: @Sendable () async -> Bool
) async -> Bool {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

private final class E27FakeBox: @unchecked Sendable {
    private let storage = Mutex<[MT32FakeEmulator]>([])
    func make() -> any MT32Emulator {
        let fake = MT32FakeEmulator()
        storage.withLock { $0.append(fake) }
        return fake
    }
    var count: Int { storage.withLock { $0.count } }
}

@Suite(.serialized) struct MT32ROMRuntimeTests {
    // MARK: - Bug 1

    @Test func loadOptionsKeepsMT32MachineID() {
        let options = LoadOptions(mt32MachineID: "mt32_1_07")
        #expect(options.mt32MachineID == "mt32_1_07")
        #expect(options.mt32ROMDirectory == nil)
    }

    // MARK: - Bug 3 / pure resolution

    @Test func resolveSetHonoursManualMachine() throws {
        let scan = e27Scan()
        #expect(
            try MT32ROMCoordinator.resolveMT32ROMSet(scan: scan, machineID: nil).machineID
                == "cm32l_1_02")
        #expect(
            try MT32ROMCoordinator.resolveMT32ROMSet(
                scan: scan, machineID: "mt32_1_07"
            ).machineID == "mt32_1_07")
        // Missing manual machine: never silently picks CM-32L.
        #expect(throws: EngineError.romUnavailable) {
            try MT32ROMCoordinator.resolveMT32ROMSet(
                scan: scan, machineID: "mt32_2_07")
        }
        #expect(throws: EngineError.romUnavailable) {
            try MT32ROMCoordinator.resolveMT32ROMSet(
                scan: MT32ROMScan(), machineID: nil)
        }
    }

    @Test func automaticFallsBackWhenManualMachineMissing() async throws {
        let engine = makeE27Engine()
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let empty = try makeRuntimeDir(name: "norom-e27")
        defer { try? FileManager.default.removeItem(at: empty) }
        await engine.setMT32ROM(directory: empty, machineID: "mt32_1_07")
        var options = LoadOptions()
        options.backend = .automatic
        try await engine.load(url: url, options: options)
        #expect(await engine.currentState() == .ready)
        #expect(await engine.currentSongMetadata()?.standards == [.mt32])
        #expect(
            await engine.activeMT32ROMReport()
                == .fallbackMapping(requestedMachineID: "mt32_1_07"))
        let diagnostics = await engine.diagnosticsSummary()
        #expect(diagnostics.diagnostics.contains(where: { $0.code == .mt32ROMFallback }))
        await #expect(throws: EngineError.romUnavailable) {
            try await engine.load(url: url, options: LoadOptions(backend: .fixed(.mt32)))
        }
    }

    // MARK: - Pure save + Bug 2

    @Test func setMT32ROMIsSaveOnlyThenSetBackendReadsLatest() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeE27Engine(fake: fake)
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let firstDir = try makeRuntimeDir(name: "roms-e27a")
        let secondDir = try makeRuntimeDir(name: "roms-e27b")
        defer {
            try? FileManager.default.removeItem(at: firstDir)
            try? FileManager.default.removeItem(at: secondDir)
        }
        await engine.setMT32ROM(directory: firstDir, machineID: "cm32l_1_02")
        try await pumpUntilDone(engine) { try await engine.load(url: url) }
        #expect(await engine.activeMT32ROMReport() != .notInUse)
        try await pumpUntilDone(engine) { try await engine.play() }
        // No fixed sleep: with no renders in flight the song cannot race to
        // its end, so .playing is stable here.
        let before = await engine.currentSongMetadata()

        // Pure save: never rebuilds or switches the live backend.
        await engine.setMT32ROM(directory: secondDir, machineID: "mt32_1_07")
        #expect(await engine.currentState() == .playing)
        guard case .active(let info) = await engine.activeMT32ROMReport() else {
            Issue.record("expected active MT-32 report")
            return
        }
        #expect(info.machineID == "cm32l_1_02")
        #expect(await engine.currentSongMetadata() == before)

        // Bug 2: setBackend must read the latest saved ROM settings.
        try await pumpUntilDone(engine) { try await engine.setBackend(.fixed(.mt32)) }
        guard case .active(let after) = await engine.activeMT32ROMReport() else {
            Issue.record("expected active report after setBackend")
            return
        }
        #expect(after.machineID == "mt32_1_07")
        #expect(await engine.currentState() == .playing)
    }

    // MARK: - Explicit hot swap

    @Test func applyMT32ROMSelectionHotSwapsAndReportsUnchanged() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeE27Engine(fake: fake)
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = try makeRuntimeDir(name: "roms-e27c")
        defer { try? FileManager.default.removeItem(at: dir) }
        await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")
        try await pumpUntilDone(engine) { try await engine.load(url: url) }
        try await pumpUntilDone(engine) { try await engine.play() }
        // Command-scoped pause (no fixed sleep): the accelerated free pump
        // used to run the song to .ended before pause was issued.
        try await pumpUntilDone(engine) { try await engine.pause() }
        let before = await engine.currentSongMetadata()

        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_07")
        let result = try await pumpUntilDone(engine) {
            try await engine.applyMT32ROMSelection()
        }
        guard case .applied(let info) = result else {
            Issue.record("expected .applied, got \(result)")
            return
        }
        #expect(info.machineID == "mt32_1_07")
        #expect(await engine.currentState() == .paused)
        #expect(await engine.currentSongMetadata() == before)

        let again = try await pumpUntilDone(engine) {
            try await engine.applyMT32ROMSelection()
        }
        guard case .unchanged(let same) = again else {
            Issue.record("expected .unchanged, got \(again)")
            return
        }
        #expect(same.machineID == "mt32_1_07")
    }

    @Test func applyOnNonMT32OrExplicitOverrideIsNotUsing() async throws {
        let engine = makeE27Engine()
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let gm = try e27GMSong()
        let mt32 = try e27MT32Song()
        defer {
            try? FileManager.default.removeItem(at: gm)
            try? FileManager.default.removeItem(at: mt32)
        }
        try await engine.load(url: gm)
        #expect(try await engine.applyMT32ROMSelection() == .notUsingMT32)

        let fake = MT32FakeEmulator()
        let explicitEngine = makeE27Engine(fake: fake)
        let explicitPump = RuntimePump(explicitEngine)
        defer { Task { await explicitPump.stop() } }
        let dir = try makeRuntimeDir(name: "roms-e27d")
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = LoadOptions()
        options.backend = .fixed(.mt32)
        options.mt32ROMDirectory = dir
        try await explicitEngine.load(url: mt32, options: options)
        #expect(try await explicitEngine.applyMT32ROMSelection() == .notUsingMT32)
    }

    @Test func applyFailureRollsBackToOldMachine() async throws {
        let box = E27FakeBox()
        let engine = makeE27Engine(factory: { box.make() })
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = try makeRuntimeDir(name: "roms-e27e")
        defer { try? FileManager.default.removeItem(at: dir) }
        await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")
        try await pumpUntilDone(engine) { try await engine.load(url: url) }
        try await pumpUntilDone(engine) { try await engine.play() }
        guard case .active(let before) = await engine.activeMT32ROMReport() else {
            Issue.record("expected active before failure")
            return
        }
        #expect(before.machineID == "cm32l_1_02")
        #expect(box.count >= 1)

        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_07")
        await engine.testHooks.setMT32HandoffFailure(true)
        await #expect(throws: EngineError.self) {
            try await pumpUntilDone(engine) { try await engine.applyMT32ROMSelection() }
        }
        #expect(await engine.currentState() == .playing)
        guard case .active(let afterFailure) = await engine.activeMT32ROMReport() else {
            Issue.record("expected active after rollback")
            return
        }
        #expect(afterFailure.machineID == "cm32l_1_02")

        await engine.testHooks.setMT32HandoffFailure(false)
        let retried = try await pumpUntilDone(engine) { try await engine.applyMT32ROMSelection() }
        guard case .applied(let applied) = retried else {
            Issue.record("expected retry .applied, got \(retried)")
            return
        }
        #expect(applied.machineID == "mt32_1_07")
    }

    // MARK: - Preflight

    @Test func inspectMT32ROMsKeepsUnrecognizedOut() async throws {
        let dir = try makeRuntimeDir(name: "roms-e27f")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 0xAB, count: 64).write(
            to: dir.appendingPathComponent("random-a.bin"))
        try Data(repeating: 0xCD, count: 128).write(
            to: dir.appendingPathComponent("random-b.bin"))
        let inspection = await MIDIPlayerEngine.inspectMT32ROMs(at: [dir])
        #expect(inspection.complete.isEmpty)
        #expect(inspection.incomplete.isEmpty)
        #expect(inspection.identifiedFiles.isEmpty)
        #expect(inspection.unrecognized.count == 2)

        // Optional BYOR library: verify SHA-1 shape when the user has ROMs.
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/MIDIPlayer/MT32ROMs")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: library.path, isDirectory: &isDir),
            isDir.boolValue
        {
            let real = await MIDIPlayerEngine.inspectMT32ROMs(at: [library])
            for file in real.identifiedFiles {
                #expect(file.sha1.count == 40)
                #expect(!file.matchedMachineIDs.isEmpty)
            }
            if !real.complete.isEmpty {
                #expect(real.complete.first?.controlSHA1.count == 40)
            }
        }
    }

    // MARK: - Concurrency gates

    @Test func applyLatestWinsUnderGate() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeE27Engine(fake: fake)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = try makeRuntimeDir(name: "roms-e27g")
        defer { try? FileManager.default.removeItem(at: dir) }
        await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")
        try await engine.load(url: url)
        let gate = RuntimeGate()
        await engine.testHooks.setMT32SwapGate { await gate.wait() }
        let baseline = await engine.testHooks.mt32EditCount()

        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_04")
        let first = Task { try await engine.applyMT32ROMSelection() }
        let gated = await waitUntilE27 { gate.enteredCount >= 1 }
        #expect(gated)
        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_05")
        let second = Task { try await engine.applyMT32ROMSelection() }
        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_07")
        let third = Task { try await engine.applyMT32ROMSelection() }
        let allEntered = await waitUntilE27 {
            await engine.testHooks.mt32EditCount() >= baseline + 3
        }
        #expect(allEntered)
        gate.open()
        var cancelled = 0
        var applied: MT32ROMApplyResult?
        for task in [first, second, third] {
            do {
                let result = try await task.value
                if case .applied = result { applied = result }
            } catch EngineError.cancelled {
                cancelled += 1
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
        #expect(cancelled == 2)
        guard case .applied(let info)? = applied else {
            Issue.record("expected one applied result")
            return
        }
        #expect(info.machineID == "mt32_1_07")
        await engine.testHooks.setMT32SwapGate(nil)
    }

    @Test func loadDuringGatedApplyCancelsBySongChange() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeE27Engine(fake: fake)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let mt32 = try e27MT32Song()
        let gm = try e27GMSong()
        defer {
            try? FileManager.default.removeItem(at: mt32)
            try? FileManager.default.removeItem(at: gm)
        }
        let dir = try makeRuntimeDir(name: "roms-e27h")
        defer { try? FileManager.default.removeItem(at: dir) }
        await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")
        try await engine.load(url: mt32)
        let gate = RuntimeGate()
        await engine.testHooks.setMT32SwapGate { await gate.wait() }
        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_07")
        let apply = Task { try await engine.applyMT32ROMSelection() }
        let gated = await waitUntilE27 { gate.enteredCount >= 1 }
        #expect(gated)
        try await engine.load(url: gm)
        gate.open()
        let result = try await apply.value
        #expect(result == .cancelledBySongChange)
        #expect(await engine.currentSongMetadata()?.url == gm)
        await engine.testHooks.setMT32SwapGate(nil)
    }

    @Test func unloadDuringGatedApplyCancels() async throws {
        let fake = MT32FakeEmulator()
        let engine = makeE27Engine(fake: fake)
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        let url = try e27MT32Song()
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = try makeRuntimeDir(name: "roms-e27i")
        defer { try? FileManager.default.removeItem(at: dir) }
        await engine.setMT32ROM(directory: dir, machineID: "cm32l_1_02")
        try await engine.load(url: url)
        let gate = RuntimeGate()
        await engine.testHooks.setMT32SwapGate { await gate.wait() }
        await engine.setMT32ROM(directory: dir, machineID: "mt32_1_07")
        let apply = Task { try await engine.applyMT32ROMSelection() }
        let gated = await waitUntilE27 { gate.enteredCount >= 1 }
        #expect(gated)
        await engine.unload()
        gate.open()
        await #expect(throws: EngineError.cancelled) { try await apply.value }
        #expect(await engine.currentState() == .idle)
        #expect(await engine.currentSongMetadata() == nil)
        await engine.testHooks.setMT32SwapGate(nil)
    }
}
