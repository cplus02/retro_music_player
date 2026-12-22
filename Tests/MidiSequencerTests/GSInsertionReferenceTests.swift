// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MidiCompat
import Testing

@testable import MidiBackends

/// Offline native vs. upstream comparison. Full-size PCM fixtures are not part of the app or repo.
/// Run Scripts/gs-reference/measure.ts and point RMP_GS_REFERENCE at the directory containing
/// metrics.json and raw/. The ordinary regression suite stays independent of Bun and the network.
@Suite struct GSInsertionReferenceTests {
    static let codes: [UInt16] = [
        0x0100, 0x0101, 0x0102, 0x0103, 0x0110, 0x0111, 0x0120, 0x0121, 0x0122,
        0x0123, 0x0124, 0x0125, 0x0126, 0x0130, 0x0131, 0x0140, 0x0141, 0x0142, 0x0143,
        0x0144, 0x0150, 0x0151, 0x0152, 0x0153, 0x0154, 0x0155, 0x0156, 0x0157,
        0x0160, 0x0161, 0x0170, 0x0171, 0x0172, 0x0173,
        0x0200, 0x0201, 0x0202, 0x0203, 0x0204, 0x0205, 0x0206, 0x0207, 0x0208, 0x0209, 0x020A, 0x020B,
        0x0300, 0x0400, 0x0401, 0x0402, 0x0403, 0x0404, 0x0405, 0x0406, 0x0500,
        0x1100, 0x1101, 0x1102, 0x1103, 0x1104, 0x1105, 0x1106, 0x1107, 0x1108,
    ]

    @Test func scoreNamesMatchSupportedPrograms() {
        let supported = (UInt16.min...UInt16.max).filter(GSInsertionProgram.isSupported)
        #expect(supported == Self.codes)
        #expect(Set(supported.compactMap(GSInsertionProgram.name)).count == 64)
        #expect(GSInsertionProgram.name(0) == nil)
    }

    /// Reuse a port across patches, including same-family transitions. A reset
    /// must remove the previous program's history, not just mute the return.
    @Test func resetAndReselect() throws {
        let port = GSInsertion()
        port.configure(sampleRate: 44_100)
        let count = 4096
        let buffers = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: count) }
        defer { for b in buffers { b.deallocate() } }
        func render() -> [Float] {
            for b in buffers { b.initialize(repeating: 0, count: count) }
            buffers[0][0] = 0.75
            buffers[1][17] = -0.5
            port.process(dry: buffers, first: 0, count: count)
            return buffers.flatMap { Array(UnsafeBufferPointer(start: $0, count: count)) }
        }
        for code in Self.codes {
            var fx = EffectParameters.fluidSynthDefault
            fx.insertionParts = 1
            fx.insertionType = code
            port.update(fx)
            try #require(port.parts == 1, "Missing EFX \(code)")
            let initial = render()
            #expect(initial.allSatisfy { $0.isFinite })
            fx.insertionValues[3] = 0
            port.update(fx)
            _ = render()
            port.reset()
            fx.insertionValues[3] = 0xff
            port.update(fx)
            let identical = initial == render()
            #expect(identical, "Stale EFX history for \(code)")
        }
    }

    @Test func parameterExtremesStayFinite() {
        let port = GSInsertion()
        port.configure(sampleRate: 48_000)
        let count = 128
        let buffers = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: count) }
        defer { for b in buffers { b.deallocate() } }
        for code in Self.codes {
            var fx = EffectParameters.fluidSynthDefault
            fx.insertionParts = 1
            fx.insertionType = code
            port.update(fx)
            for value: UInt8 in [0, 1, 64, 127] {
                for index in 3...22 { fx.insertionValues[index] = value }
                port.update(fx)
                for b in buffers { b.initialize(repeating: 0.125, count: count) }
                port.process(dry: buffers, first: 0, count: count)
                let finite = buffers.allSatisfy { b in
                    UnsafeBufferPointer(start: b, count: count).allSatisfy { $0.isFinite }
                }
                #expect(finite, "EFX \(code), parameter byte \(value)")
            }
        }
    }

    private struct Report: Decodable {
        struct Effect: Decodable {
            struct Probe: Decodable { let index: Int; let value: UInt8 }
            let type: String
            let probe: Probe?
        }
        let commit: String
        let effects: [Effect]
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RMP_GS_REFERENCE"] != nil))
    func comparePCM() throws {
        let directory = try #require(ProcessInfo.processInfo.environment["RMP_GS_REFERENCE"])
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: root.appendingPathComponent("metrics.json")))
        try #require(report.commit == "4a6935c3fedc48eb47b378d462e4bd26529c7779")
        try #require(report.effects.count == 65 && Self.codes.count == 64)
        let referenceCodes = Set(report.effects.compactMap { UInt16($0.type, radix: 16) })
        try #require(referenceCodes == Set(Self.codes + [0]))
        var comparisons = 0
        for rate in [32_000, 44_100, 48_000, 96_000] {
            let count = rate * 2
            func read(_ name: String) throws -> [Float] {
                let data = try Data(contentsOf: root.appendingPathComponent("raw/\(name).f32le"))
                try #require(data.count == count * 2 * MemoryLayout<Float>.stride)
                var samples = [Float](repeating: 0, count: count * 2)
                _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                return samples
            }
            let input = try read("input-\(rate)")
            let buffers = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: count) }
            defer { for buffer in buffers { buffer.deallocate() } }
            let processor = GSInsertion()
            processor.configure(sampleRate: Double(rate))
            for effect in report.effects {
                let code = try #require(UInt16(effect.type, radix: 16))
                var params = EffectParameters.fluidSynthDefault
                params.insertionType = code
                params.insertionParts = 1
                processor.update(params)
                if code == 0 {
                    try #require(processor.parts == 0)
                    continue
                }
                try #require(processor.parts == 1)
                for variant in ["output", "changed"] {
                    if variant == "changed" {
                        let probe = try #require(effect.probe)
                        try #require((0..<20).contains(probe.index))
                        params.insertionValues[3 + probe.index] = probe.value
                    }
                    let name = "\(variant)-\(rate)-\(effect.type)"
                    let reference = try read(name)
                    processor.reset()
                    processor.update(params)
                    for i in 0..<count {
                        buffers[0][i] = input[i * 2]
                        buffers[1][i] = input[i * 2 + 1]
                    }
                    processor.process(dry: buffers, first: 0, count: count)
                    var maxAbs: Float = 0
                    var squared = 0.0
                    for i in 0..<count {
                        for c in 0..<2 {
                            let error = buffers[c][i] - reference[i * 2 + c]
                            maxAbs = max(maxAbs, abs(error))
                            squared += Double(error) * Double(error)
                        }
                    }
                    let rms = sqrt(squared / Double(count * 2))
                    print("GS-AB \(name) max=\(maxAbs) rms=\(rms)")
                    #expect(maxAbs <= 0.00001 && rms <= 0.000001, "\(name)")
                    comparisons += 1
                }
            }
        }
        #expect(comparisons == Self.codes.count * 2 * 4) // EFX × two patches × four rates.
    }
}
