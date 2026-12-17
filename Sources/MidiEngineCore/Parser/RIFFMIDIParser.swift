// SPDX-License-Identifier: GPL-3.0-or-later
// RIFF RMID container (SMF + LIST INFO + embedded DLS).
// Hands the `data` chunk to SMFParser; keeps INFO raw bytes for RIFFMIDIParser;
// extracts the nested `RIFF .... DLS ` chunk (budget-counted) for FluidSynthBackend.

import Foundation

/// Parsed `.rmi` file: music plus container metadata.
public struct RMIFile: Sendable, Equatable {
    public var midi: ParsedMIDIFile
    /// RIFF LIST INFO entries: fourCC → raw bytes (trailing NULs stripped).
    /// Decoded as a whole by RIFFMIDIParser together with SMF texts.
    public var info: [String: [UInt8]]
    /// Complete nested RIFF DLS form (header included), owned copy.
    public var embeddedDLS: Data?

    public init(
        midi: ParsedMIDIFile, info: [String: [UInt8]] = [:], embeddedDLS: Data? = nil
    ) {
        self.midi = midi
        self.info = info
        self.embeddedDLS = embeddedDLS
    }
}

public struct RIFFMIDIParser: Sendable {
    public var limits: ParserLimits
    public var lenientRunningStatus: Bool

    public init(
        limits: ParserLimits = ParserLimits(), lenientRunningStatus: Bool = true
    ) {
        self.limits = limits
        self.lenientRunningStatus = lenientRunningStatus
    }

    /// Leading bytes say RIFF RMID (`RIFF` at 0, `RMID` at 8).
    public static func isRMI(_ data: Data) -> Bool {
        data.count >= 12 && data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46
            && data[3] == 0x46 && data[8] == 0x52 && data[9] == 0x4D && data[10] == 0x49
            && data[11] == 0x44
    }

    /// Parse RIFF RMID bytes. Throws `invalidMIDIFormat` for non-RMID input
    /// or a missing `data` chunk; truncations degrade to diagnostics.
    public func parse(
        _ data: Data, budget: inout MemoryBudget
    ) throws -> (rmi: RMIFile, diagnostics: [Diagnostic]) {
        var diagnostics: [Diagnostic] = []
        guard data.count >= 12,
            data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
            data[8] == 0x52, data[9] == 0x4D, data[10] == 0x49, data[11] == 0x44
        else {
            throw EngineError.invalidMIDIFormat("not RIFF RMID")
        }
        let declared = Int(le32(data, 4))
        let bodyEnd = min(8 + declared, data.count)
        var pos = 12
        var smfRange: Range<Int>?
        var dlsRange: Range<Int>?
        var info: [String: [UInt8]] = [:]
        while pos + 8 <= bodyEnd {
            let id0 = data[pos]
            let id1 = data[pos + 1]
            let id2 = data[pos + 2]
            let id3 = data[pos + 3]
            let length = Int(le32(data, pos + 4))
            let contentStart = pos + 8
            let contentEnd = min(contentStart + length, bodyEnd)
            let cut = contentStart + length > bodyEnd
            if id0 == 0x64, id1 == 0x61, id2 == 0x74, id3 == 0x61 {  // "data"
                if smfRange == nil {
                    smfRange = contentStart..<contentEnd
                }
                if cut {
                    try recordDiagnostic(
                        .truncatedTrack, at: pos, "data chunk cut short",
                        diagnostics: &diagnostics, budget: &budget
                    )
                }
            } else if id0 == 0x4C, id1 == 0x49, id2 == 0x53, id3 == 0x54 {  // "LIST"
                if contentEnd - contentStart >= 4,
                    data[contentStart] == 0x49, data[contentStart + 1] == 0x4E,
                    data[contentStart + 2] == 0x46, data[contentStart + 3] == 0x4F
                {
                    try parseINFO(
                        data, listStart: contentStart + 4, listEnd: contentEnd,
                        info: &info, diagnostics: &diagnostics, budget: &budget
                    )
                }
                if cut {
                    try recordDiagnostic(
                        .truncatedTrack, at: pos, "LIST chunk cut short",
                        diagnostics: &diagnostics, budget: &budget
                    )
                }
            } else if id0 == 0x52, id1 == 0x49, id2 == 0x46, id3 == 0x46 {  // nested "RIFF"
                if contentEnd - contentStart >= 4,
                    data[contentStart] == 0x44, data[contentStart + 1] == 0x4C,
                    data[contentStart + 2] == 0x53, data[contentStart + 3] == 0x20
                {
                    if dlsRange == nil {
                        // Complete chunk bytes (header + content + alignment
                        // pad when present), matching builder output exactly.
                        dlsRange = pos..<min(contentEnd + (length % 2), bodyEnd)
                    }
                }
                if cut {
                    try recordDiagnostic(
                        .truncatedTrack, at: pos, "nested RIFF cut short",
                        diagnostics: &diagnostics, budget: &budget
                    )
                }
            }
            // Step by DECLARED length (positional scan); always advances ≥ 8.
            pos = contentStart + length + (length % 2)
        }
        guard let smfRange else {
            throw EngineError.invalidMIDIFormat("RMID without data chunk")
        }
        var embeddedDLS: Data?
        if let dlsRange {
            // Owned copy (a CoW slice would pin the whole input for the song).
            let bytes = [UInt8](data[dlsRange])
            try budget.reserve(bytes.count, context: "embedded DLS")
            embeddedDLS = Data(bytes)
        }
        // The SMF subdata copy lives alongside the input (peak counts both).
        try budget.reserve(smfRange.count, context: "RMI SMF subdata")
        let smf = try SMFParser(limits: limits, lenientRunningStatus: lenientRunningStatus)
            .parse(data.subdata(in: smfRange), budget: &budget)
        return (
            RMIFile(midi: smf.file, info: info, embeddedDLS: embeddedDLS),
            diagnostics + smf.diagnostics
        )
    }

    private func recordDiagnostic(
        _ code: DiagnosticCode, at byteOffset: Int, _ message: String,
        diagnostics: inout [Diagnostic], budget: inout MemoryBudget
    ) throws {
        try budget.reserve(128, context: "diagnostic")
        diagnostics.append(
            Diagnostic(
                severity: .warning, code: code,
                location: DiagnosticLocation(byteOffset: byteOffset),
                message: message
            )
        )
    }

    private func parseINFO(
        _ data: Data, listStart: Int, listEnd: Int,
        info: inout [String: [UInt8]], diagnostics: inout [Diagnostic],
        budget: inout MemoryBudget
    ) throws {
        var p = listStart
        while p + 8 <= listEnd {
            let idBytes = [data[p], data[p + 1], data[p + 2], data[p + 3]]
            let length = Int(le32(data, p + 4))
            let valueEnd = min(p + 8 + length, listEnd)
            if p + 8 + length > listEnd {
                try recordDiagnostic(
                    .truncatedTrack, at: p, "INFO entry cut short",
                    diagnostics: &diagnostics, budget: &budget
                )
            }
            // Non-ASCII ids fall through (skipped by declared length).
            if let key = infoKey(idBytes), info[key] == nil {
                var value = [UInt8](data[(p + 8)..<valueEnd])
                while value.last == 0x00 {
                    value.removeLast()
                }
                try budget.reserve(value.count, context: "RIFF INFO")
                info[key] = value
            }
            p = p + 8 + length + (length % 2)
        }
    }

    private func le32(_ data: Data, _ at: Int) -> UInt32 {
        UInt32(data[at]) | UInt32(data[at + 1]) << 8 | UInt32(data[at + 2]) << 16
            | UInt32(data[at + 3]) << 24
    }

    private func infoKey(_ idBytes: [UInt8]) -> String? {
        guard idBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return String(bytes: idBytes, encoding: .ascii)
    }
}
