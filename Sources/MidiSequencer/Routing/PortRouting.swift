// SPDX-License-Identifier: GPL-3.0-or-later
// (sourcePort, sourceChannel) -> destination routing (ENGINE_SPEC §7.1.1).

import MidiEngineCore

/// Overflow policy when the file has more ports than the backend.
public enum OverflowPolicy: Sendable, Equatable {
    /// Fold overflow source ports onto primary destPort 0 (same channel).
    case fold
    /// Mute overflow source ports (not even port-level events).
    case drop
    /// Map overflow source ports onto a secondary backend's ports in order;
    /// still-overflowing ports fold to the secondary's port 0.
    case routeToSecondary(backend: UInt8)
}

/// One routed destination (backend list index + dest port/channel).
public struct RouteDestination: Sendable, Equatable, Hashable {
    public var backend: UInt8
    public var port: UInt8
    public var channel: UInt8

    public init(backend: UInt8, port: UInt8, channel: UInt8) {
        self.backend = backend
        self.port = port
        self.channel = channel
    }

    /// Packed tracker key with a source key (all fields 8-bit).
    public func packed(sourceKey: UInt8) -> UInt32 {
        UInt32(backend) << 24 | UInt32(port) << 16 | UInt32(channel) << 8 | UInt32(sourceKey)
    }
}

/// Initial profile standard for one destination port.
public struct DestPortStandard: Sendable, Equatable {
    public var backend: UInt8
    public var port: UInt8
    public var standard: MIDIStandard

    public init(backend: UInt8, port: UInt8, standard: MIDIStandard) {
        self.backend = backend
        self.port = port
        self.standard = standard
    }
}

/// Dense per-(port, channel) routing table (128 x 16, direct-indexed).
/// Phase 1 policies fill it port-uniformly; the table shape already supports
/// per-channel splits (one source port fanning out), which SequencerEngine delivers by
/// repeating port-level events per distinct destination (§7.1.1).
public struct PortRouting: Sendable, Equatable {
    public static let maxSourcePorts = 128
    public static let channelsPerPort = 16
    private var table: [RouteDestination?]
    /// O(1) lookup; nil = dropped (or beyond the file's source ports).
    public subscript(_ sourcePort: UInt8, _ sourceChannel: UInt8) -> RouteDestination? {
        table[Int(sourcePort) * Self.channelsPerPort + Int(sourceChannel & 0x0F)]
    }

    /// Destination initial standards (folded ports take the smallest source
    /// port's detected standard); MIDIPlayerEngine builds CompatEngine profiles from this.
    public var initialStandards: [DestPortStandard]
    /// Load-side routing diagnostics (portFolded/portDropped).
    public var diagnostics: [Diagnostic]

    private init(
        table: [RouteDestination?], initialStandards: [DestPortStandard], diagnostics: [Diagnostic]
    ) {
        self.table = table
        self.initialStandards = initialStandards
        self.diagnostics = diagnostics
    }

    /// Builds the table. `sourceStandards` has one entry per source port
    /// (SMFParser verdicts). `backends[i]` is backend i's `supportedPortCount`;
    /// index 0 is the primary backend.
    public static func build(
        sourcePortCount: Int,
        sourceStandards: [MIDIStandard],
        backends: [Int],
        policy: OverflowPolicy
    ) -> PortRouting {
        precondition(
            sourcePortCount >= 1 && sourcePortCount <= maxSourcePorts, "source ports 1-128")
        precondition(sourceStandards.count == sourcePortCount, "one standard per source port")
        precondition(!backends.isEmpty && backends[0] >= 1, "primary backend needs >= 1 port")
        if case .routeToSecondary(let backend) = policy {
            precondition(
                Int(backend) < backends.count && backend != 0
                    && backends[Int(backend)] >= 1,
                "routeToSecondary needs a distinct secondary backend with >= 1 port"
            )
        }
        var table: [RouteDestination?] = Array(
            repeating: nil, count: maxSourcePorts * channelsPerPort
        )
        var diagnostics: [Diagnostic] = []
        let primaryPorts = backends[0]
        for sourcePort in 0..<sourcePortCount {
            if sourcePort < primaryPorts {
                setRow(&table, sourcePort: sourcePort, dest: (backend: 0, port: UInt8(sourcePort)))
                continue
            }
            switch policy {
            case .fold:
                setRow(&table, sourcePort: sourcePort, dest: (backend: 0, port: 0))
                diagnostics.append(
                    Diagnostic(
                        severity: .warning, code: .portFolded,
                        message: "Source port \(sourcePort) folded to backend 0 port 0 "
                            + "(channels share state)"
                    ))
            case .drop:
                diagnostics.append(
                    Diagnostic(
                        severity: .warning, code: .portDropped,
                        message: "Source port \(sourcePort) dropped (exceeds backend ports)"
                    ))
            case .routeToSecondary(let backend):
                let overflowIndex = sourcePort - primaryPorts
                let secondaryPorts = backends[Int(backend)]
                if overflowIndex < secondaryPorts {
                    setRow(
                        &table, sourcePort: sourcePort,
                        dest: (backend: backend, port: UInt8(overflowIndex))
                    )
                } else {
                    setRow(&table, sourcePort: sourcePort, dest: (backend: backend, port: 0))
                    diagnostics.append(
                        Diagnostic(
                            severity: .warning, code: .portFolded,
                            message:
                                "Source port \(sourcePort) folded to backend \(backend) port 0 "
                                + "(secondary ports exhausted)"
                        ))
                }
            }
        }
        return PortRouting(
            table: table,
            initialStandards: PortRouting.initialStandards(
                sourceStandards: sourceStandards, table: table
            ),
            diagnostics: diagnostics
        )
    }

    /// Destination initial standards for a source-standard table over THIS
    /// routing's destination mapping (Type 2 per-segment tables; folding is
    /// capacity-based so the mapping is standard-independent — folded
    /// destinations take the smallest source port's standard).
    public func initialStandards(for sourceStandards: [MIDIStandard]) -> [DestPortStandard] {
        Self.initialStandards(sourceStandards: sourceStandards, table: table)
    }

    private static func initialStandards(
        sourceStandards: [MIDIStandard], table: [RouteDestination?]
    ) -> [DestPortStandard] {
        var minSource: [UInt16: Int] = [:]
        for sourcePort in 0..<min(sourceStandards.count, maxSourcePorts) {
            if let dest = table[sourcePort * channelsPerPort] {
                let key = UInt16(dest.backend) << 8 | UInt16(dest.port)
                if minSource[key] == nil {
                    minSource[key] = sourcePort
                }
            }
        }
        return minSource.keys.sorted().map { key in
            DestPortStandard(
                backend: UInt8(key >> 8), port: UInt8(key & 0xFF),
                standard: sourceStandards[minSource[key]!]
            )
        }
    }

    private static func setRow(
        _ table: inout [RouteDestination?], sourcePort: Int, dest: (backend: UInt8, port: UInt8)
    ) {
        for channel in 0..<channelsPerPort {
            table[sourcePort * channelsPerPort + channel] = RouteDestination(
                backend: dest.backend, port: dest.port, channel: UInt8(channel)
            )
        }
    }
}
