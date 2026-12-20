// SPDX-License-Identifier: GPL-3.0-or-later
// WP3-1: factory WOPL selection for ymf262 — a valid multi-bank file
// loads, a damaged file falls back to bundled fatman with a notice,
// and an empty path keeps fatman silently.

import Foundation
import Testing

@testable import MidiBackends
@testable import MidiEngineKit

private func dmxBankPath() -> String {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    return
        url
        .appendingPathComponent(
            "Vendor/src/adlmidi/fm_banks/wopl_files/DMXOPL3-by-sneakernets-GS.wopl"
        )
        .path
}

@Test func factoryLoadsUserSelectedMultiBankWOPL() throws {
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: dmxBankPath()))
    let backend = try #require(built.backend as? YMF262Backend)
    #expect(built.resolvedID == .ymf262)
    #expect(built.fmNotice == nil)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 11 && counts.percussion == 3)
}

@Test func factoryFallsBackToFatmanOnDamagedBankFile() throws {
    let path =
        NSTemporaryDirectory() + "ymf262-damaged-\(UUID().uuidString).wopl"
    try Data([0x00, 0x01, 0x02, 0x03]).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let built = try LiveBackendFactory().build(
        .ymf262, context: BackendBuildContext(oplBankPath: path))
    let backend = try #require(built.backend as? YMF262Backend)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 1 && counts.percussion == 1)  // bundled fatman
    #expect(built.fmNotice == .bankUnreadable(path))
}

@Test func factoryUsesFatmanWhenNoBankPathConfigured() throws {
    for path: String? in [nil, ""] {
        let built = try LiveBackendFactory().build(
            .ymf262, context: BackendBuildContext(oplBankPath: path))
        let backend = try #require(built.backend as? YMF262Backend)
        let counts = backend.bankCountsForTesting()
        #expect(counts.melodic == 1 && counts.percussion == 1)
        #expect(built.fmNotice == nil)
    }
}
