// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineCore
import Testing

@testable import MidiBackends

/// Tiny stand-ins keyed by the fingerprints the scanner would have recognized.
/// No Roland ROM data is included or needed to exercise selection and assembly.
struct MT32ROMInventoryTests {
    private let oldReverb = "181499301ad745424fee81ad61102588"
    private let newReverb = "46d3bb96193004181a4db38c0ba92b25"
    private let mtPCM = "f6b1eebc4b2d200ec6d3d21d51325d5b48c60252"
    private let control107 = "b083518fffb7f66b03c23b7eb4f868e62dc5a987"
    private let control207 = "47b52adefedaec475c925e54340e37673c11707c"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)

    @Test func reverbIsBoardSpecificAndMandatory() throws {
        var inventory = MT32ROMManager.Inventory(images: [
            control107: Data([1]), control207: Data([2]), mtPCM: Data([3]),
            "73683d585cd6948cc19547942ca0e14a0319456d": Data([4]),  // CM-32L 1.00
            "dc1c5b1b90a4646d00f7daf3679733c7badc7077": Data([5]),  // CM-32LN 1.00
            "3ad889fde5db5b6437cbc2eb6e305312fec3df93": Data([6]),  // CM extension
        ])
        let missing = inventory.scan(directory: directory)
        #expect(missing.complete.isEmpty)
        let old = try #require(missing.incomplete.first { $0.machineID == "mt32_1_07" })
        #expect(old.hasControl && old.hasPCM && !old.hasReverb)

        inventory.images[newReverb] = Data([7])
        let newer = inventory.scan(directory: directory)
        #expect(newer.complete.map(\.machineID) == ["cm32l_1_00", "cm32ln_1_00", "mt32_2_07"])
        #expect(newer.incomplete.first { $0.machineID == "mt32_1_07" }?.hasReverb == false)
        #expect(newer.incomplete.first { $0.machineID == "mt32_2_03" }?.hasReverb == true)
        var subset = newer
        subset.complete.removeFirst()
        #expect(subset.automaticSet?.machineID == "mt32_2_07")
        subset.complete.removeLast()
        #expect(subset.automaticSet == nil)
        let cm = try #require(newer.complete.first)
        try inventory.withROMDirectory(for: cm) { url in
            let wave = try Data(contentsOf: url.appendingPathComponent("wave.bin"))
            #expect(wave == Data([3, 6]))
        }

        inventory.images[oldReverb] = Data([8])
        let all = inventory.scan(directory: directory).complete
        #expect(
            all.map { MT32ROMManager.deviceKey(for: $0) } == [
                "cm32l", "cm32ln", "mt322x", "mt321x",
            ])
        inventory.images[newReverb] = nil
        #expect(inventory.scan(directory: directory).complete.map(\.machineID) == ["mt32_1_07"])
    }

    @Test func splitChipsRequireMatchingRevisionAndStageOnlySelectedImages() throws {
        var inventory = MT32ROMManager.Inventory(images: [
            "13f06b38f0d9e0fc050b6503ab777bb938603260": Data([0, 2]),  // 1.07 A
            "bf4f15666bc46679579498386704893b630c1171": Data([9, 9]),  // 1.06 B
            "3a1e19b0cd4036623fd1d1d11f5f25995585962b": Data([4, 5]),
            "2cadb99d21a6a4a6f5b61b6218d16e9b43f61d01": Data([6, 7]),
            oldReverb: Data([8]),
        ])
        #expect(inventory.scan(directory: directory).complete.isEmpty)
        inventory.images["c55e165487d71fa88bd8c5e9c083bc456c1a89aa"] = Data([1, 3])  // 1.07 B
        inventory.images["5a5cb5a77d7d55ee69657c2f870416daed52dea7"] = Data([9])  // 1.04
        let sets = inventory.scan(directory: directory).complete
        #expect(sets.map(\.machineID) == ["mt32_1_04", "mt32_1_07"])
        let selected = try #require(sets.last)
        #expect(selected.controlSHA1 == control107 && selected.pcmSHA1 == mtPCM)
        let staged = try inventory.withROMDirectory(for: selected) { url in
            let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
            #expect(files.sorted() == ["control.bin", "reverb.bin", "wave.bin"])
            let control = try Data(contentsOf: url.appendingPathComponent("control.bin"))
            let wave = try Data(contentsOf: url.appendingPathComponent("wave.bin"))
            let reverb = try Data(contentsOf: url.appendingPathComponent("reverb.bin"))
            #expect(control == Data([0, 1, 2, 3]))
            #expect(wave == Data([4, 5, 6, 7]))
            #expect(reverb == Data([8]))
            return url
        }
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        var failedStage: URL?
        #expect(throws: EngineError.cancelled) {
            try inventory.withROMDirectory(for: selected) { url in
                failedStage = url
                throw EngineError.cancelled
            }
        }
        let failed = try #require(failedStage)
        #expect(!FileManager.default.fileExists(atPath: failed.path))
        inventory.images[oldReverb] = nil
        #expect(throws: EngineError.romUnavailable) {
            try inventory.withROMDirectory(for: selected) { _ in Issue.record("Missing reverb") }
        }
    }

    @Test func filenameAndSizeAloneNeverAuthorizeASet() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("mt32old_reverb.bin")
        try Data(repeating: 0, count: 0x8000).write(to: file)
        #expect(MT32ROMManager.machineIDsMatching(file: file).isEmpty)
        #expect(MT32ROMManager.scan(files: [file]).invalid == [file.path])
        let inventory = MT32ROMManager.Inventory(images: [
            control107: Data([0]), mtPCM: Data([1]), oldReverb: Data([2]),
        ])
        let selected = try #require(inventory.scan(directory: directory).complete.first)
        #expect(throws: EngineError.romUnavailable) {
            try MT32ROMManager.withROMDirectory(for: selected) { _ in Issue.record("Stale set") }
        }
    }
}
