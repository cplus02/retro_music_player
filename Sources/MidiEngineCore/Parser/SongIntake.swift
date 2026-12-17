// SPDX-License-Identifier: GPL-3.0-or-later
// SongIntake shared intake: one place decides what a song file is and hands back
// a ParsedMIDIFile. Loading, library inspect and midi-cli inspect all come
// through here so their answers agree.

import Foundation

public enum SongContainer: Sendable, Equatable, Codable {
    case smf
    case rmi
    case play5
    case dk4

    /// True for PC-98 `.M` sequence formats rendered by the shared YM2203 (OPNA) backend.
    public var isOPNA: Bool { self == .play5 || self == .dk4 }
}

public struct SongIntakeResult: Sendable {
    public var file: ParsedMIDIFile
    public var container: SongContainer
    public var diagnostics: [Diagnostic]
    /// RMI INFO chunks; empty for other containers.
    public var riffInfo: [String: [UInt8]]
    public var embeddedDLS: Data?

    public init(
        file: ParsedMIDIFile, container: SongContainer, diagnostics: [Diagnostic],
        riffInfo: [String: [UInt8]], embeddedDLS: Data?
    ) {
        self.file = file
        self.container = container
        self.diagnostics = diagnostics
        self.riffInfo = riffInfo
        self.embeddedDLS = embeddedDLS
    }
}

public enum SongIntake {
    /// Container detection is by leading bytes: RIFF RMID, then the PLAY5
    /// header, else Standard MIDI. A malformed PLAY5 file is a container
    /// error, never a fall back to SMF.
    public static func parse(
        _ data: Data, budget: inout MemoryBudget, useEmbeddedDLS: Bool = true
    ) throws -> SongIntakeResult {
        if RIFFMIDIParser.isRMI(data) {
            let (rmi, diagnostics) = try RIFFMIDIParser().parse(data, budget: &budget)
            return SongIntakeResult(
                file: rmi.midi, container: .rmi, diagnostics: diagnostics,
                riffInfo: rmi.info,
                embeddedDLS: useEmbeddedDLS ? rmi.embeddedDLS : nil)
        }
        if DK4.isDK4(data) {
            let (file, diagnostics) = try DK4.convert(data, budget: &budget)
            return SongIntakeResult(
                file: file, container: .dk4, diagnostics: diagnostics, riffInfo: [:],
                embeddedDLS: nil)
        }
        if Play5.isPlay5(data) {
            let file = try Play5.convert(data, budget: &budget)
            return SongIntakeResult(
                file: file, container: .play5, diagnostics: [], riffInfo: [:],
                embeddedDLS: nil)
        }
        let (smf, diagnostics) = try SMFParser().parse(data, budget: &budget)
        return SongIntakeResult(
            file: smf, container: .smf, diagnostics: diagnostics, riffInfo: [:],
            embeddedDLS: nil)
    }
}
