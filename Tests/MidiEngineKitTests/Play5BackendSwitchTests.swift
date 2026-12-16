// SPDX-License-Identifier: GPL-3.0-or-later
// PLAY5 (.M) backend resolution on switch: a song loaded under a fixed
// non-OPNA backend must move to the OPNA (PLAY5) backend when the user
// switches the sound source back to automatic.

import Foundation
import MidiEngineKit
import Testing

@testable import MidiEngineKit

/// Minimal PLAY5 container (header + one FM voice + one short track),
/// byte-built locally so no fixture files are needed.
private enum Play5Minimal {
    static let fmVoice: [UInt8] = [
        0x34, 0x12, 0x00, 0x01, 0x01, 0x0A, 0x1E, 0x28, 0x00,
        0x31, 0x31, 0x31, 0x31, 0x03, 0x03, 0x07, 0x08,
        0x00, 0x00, 0x0A, 0x0A, 0xF5, 0xF7, 0xF9, 0xA9,
        0xF0, 0x09, 15, 24, 0x00, 31, 63,
    ]
    static let ssgVoice: [UInt8] = [8, 2, 0, 0, 0, 0, 0x10, 0]

    static func fileData() -> Data {
        let tracks: [[UInt8]] = [
            [0x86, 0xA8, 0xB0, 0xCE, 0x30, 0xE0, 0x34, 0x0E, 0xF1],
            [0xF0], [0xF0], [0xF0], [0xF0], [0xF0],
        ]
        var bytes: [UInt8] = []
        func u16(_ value: Int) { bytes += [UInt8(value & 0xFF), UInt8(value >> 8)] }
        u16(6)
        u16(38)
        u16(46)
        bytes += fmVoice + ssgVoice + [16, 4, 2, 0, 0, 0, 0, 0]
        var offset = 20
        for track in tracks {
            u16(offset)
            offset += track.count
        }
        for track in tracks { bytes += track }
        return Data(bytes)
    }
}

@Suite(.serialized) struct Play5BackendSwitchTests {
    private func makeEngine() -> MIDIPlayerEngine {
        MIDIPlayerEngine(
            soundFontProfile: SoundFontProfile(defaultStack: [RuntimePaths.generalUser]),
            startAudio: false)
    }

    private func writePlay5File() throws -> URL {
        let dir = try makeRuntimeDir(name: "play5-switch")
        let url = dir.appendingPathComponent("TEST.M")
        try Play5Minimal.fileData().write(to: url)
        return url
    }

    @Test func automaticLoadPicksOPNA() async throws {
        let url = try writePlay5File()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let engine = makeEngine()
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }
        try await engine.load(url: url, options: LoadOptions(backend: .automatic))
        #expect(await engine.currentState() == .ready)
        #expect(await engine.liveBackendID() == .opna)
    }

    @Test func switchingBackToAutomaticPicksOPNA() async throws {
        let url = try writePlay5File()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let engine = makeEngine()
        let pump = RuntimePump(engine)
        defer { Task { await pump.stop() } }

        // Loaded under a previously fixed non-OPNA backend (the
        // converted notes play there, as before).
        try await engine.load(url: url, options: LoadOptions(backend: .fixed(.fluidsynth)))
        #expect(await engine.currentState() == .ready)
        #expect(await engine.liveBackendID() == .fluidsynth)

        // Manual switch back to automatic must resolve PLAY5 again.
        try await engine.setBackend(.automatic)
        #expect(await engine.liveBackendID() == .opna)
        #expect(await engine.currentState() == .ready)
    }
}
