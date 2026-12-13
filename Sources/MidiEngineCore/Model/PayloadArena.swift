// SPDX-License-Identifier: GPL-3.0-or-later
// E01: single contiguous store for SysEx + text payload bytes.
//
// Contract: the arena is appendable during load (parser, compat prepare)
// and frozen before handoff. Events and SysExHandles reference it by plain
// (offset, length) indices, so audio-thread resolution is a bounds-safe
// slice with zero allocation. Callers charge `MemoryBudget` BEFORE
// appending (reserve-then-commit); the arena itself never exceeds UInt32.

/// Immutable byte range inside a `PayloadArena`.
public struct PayloadSlice: Sendable, Equatable {
    public var offset: UInt32
    public var length: UInt32

    /// Internal: slices are minted only by `PayloadArena.append`, which
    /// keeps every slice in-bounds by construction.
    internal init(offset: UInt32, length: UInt32) {
        self.offset = offset
        self.length = length
    }
}

/// Immutable reference to one complete SysEx message (F0..F7, delimiters
/// included; standalone escapes exclude F0 by parser rule).
public struct SysExHandle: Sendable, Equatable {
    public var slice: PayloadSlice

    public init(slice: PayloadSlice) {
        self.slice = slice
    }
}

/// Single contiguous `[UInt8]` backing all variable-length payloads.
public struct PayloadArena: Sendable, Equatable {
    private var bytes: [UInt8]

    public init() {
        self.bytes = []
    }

    /// Live byte count (charge this delta to `MemoryBudget` before appending).
    public var count: Int {
        bytes.count
    }

    /// Append bytes, returning their slice. Load-phase only.
    public mutating func append<S: Sequence>(_ newBytes: S) -> PayloadSlice
    where S.Element == UInt8 {
        let offset = bytes.count
        bytes.append(contentsOf: newBytes)
        precondition(bytes.count <= UInt32.max, "PayloadArena exceeds 4 GiB")
        return PayloadSlice(
            offset: UInt32(offset), length: UInt32(bytes.count - offset)
        )
    }

    /// Zero-copy resolution. Total: slices are minted only by `append`.
    public subscript(slice: PayloadSlice) -> ArraySlice<UInt8> {
        let lo = Int(slice.offset)
        return bytes[lo..<(lo + Int(slice.length))]
    }
}
