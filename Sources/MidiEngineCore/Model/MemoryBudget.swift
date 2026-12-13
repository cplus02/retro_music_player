// SPDX-License-Identifier: GPL-3.0-or-later
// E01: monotonic load-time memory budget (ENGINE_SPEC §4.1 item 8).
//
// Covers Swift-side live bytes only (input buffers incl. embedded DLS,
// events + payload, sort scratch, indices, snapshots, note-tracking
// tables). Native backend + soundfont memory is budgeted separately.
// Monotonic by design: sparse/omitted snapshots are decided BEFORE
// reserving, so no release API exists.

/// Monotonic byte budget with overflow-safe accounting. Never traps on
/// hostile input: over-limit and arithmetic overflow both throw
/// `limitExceeded`.
public struct MemoryBudget: Sendable, Equatable {
    /// Hard ceiling in bytes.
    public var limit: Int
    /// Bytes reserved so far (invariant: 0 ≤ used ≤ limit after any throw).
    public private(set) var used: Int

    public init(limit: Int = 1 << 30) {
        self.limit = limit
        self.used = 0
    }

    /// Bytes still available.
    public var remaining: Int {
        limit - used
    }

    /// Reserve `bytes` (labeled with `context`) or throw `limitExceeded`.
    /// Failed reserves leave `used` unchanged.
    public mutating func reserve(_ bytes: Int, context: String) throws {
        precondition(bytes >= 0, "reserve takes non-negative byte counts")
        let (next, overflow) = used.addingReportingOverflow(bytes)
        guard !overflow, next <= limit else {
            throw EngineError.limitExceeded(
                "\(context): need \(bytes) bytes, budget \(used)/\(limit)"
            )
        }
        used = next
    }
}
