// SPDX-License-Identifier: GPL-3.0-or-later
// E23: the MT-32 pacing contract (E14's control surface). E13 drives diffs
// from SeekPackage/LoopApply on RT; E19 polls drain state control-side; the
// backend behind this is the only writer, so polling is race-free.
/// An MT-32 backend with sample-count SysEx pacing (ENGINE_SPEC §7.2 item 3)
/// and shadow-diff state restore (§6.3/§6.4).
public protocol MT32PacingBackend: MIDISinkBackend {
    /// Frames until every queued byte lands (0 = wire idle). Progress and
    /// telemetry; the drain predicate also needs `pacingPendingCount`
    /// (a message due now reads 0 frames but still needs a render).
    var pacingFramesRemaining: Int64 { get }
    /// Messages still queued (0 = wire empty). Drained ⟺ !isMT32DiffActive
    /// && pacingPendingCount == 0.
    var pacingPendingCount: Int { get }
    /// A diff begun via `beginMT32Diff` is still scanning/streaming (or its
    /// chase shorts are still held). The gate waits for both this false AND
    /// `pacingPendingCount == 0`: an early diff may hold nothing queued yet.
    var isMT32DiffActive: Bool { get }
    /// Begins a bounded diff toward `writes` (E12 prefix order, last reset
    /// wins): invalidates the pacer, scans on later renders, and streams
    /// minimal SysEx through the pacer — then releases `chaseShorts`
    /// (E19's chase application, packed shorts) strictly after the last
    /// diff byte, so chase state always lands on restored memory, never
    /// under a reset. RT-safe (pre-reserved storage).
    func beginMT32Diff(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    )
    /// Fold fast path: like `beginMT32Diff`, but runs scan + decide + one
    /// stream step inline and reports whether pacing work remains. Clean
    /// folds return false (E13 folds immediately, no freeze, no pause);
    /// anything outstanding returns true (E13 freezes until drained).
    /// RT-safe (bounded inline work, pre-reserved storage).
    func beginMT32Fold(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    ) -> Bool
}

/// One packed chase short (status + 2 data bytes; 2-byte messages zero-pad
/// data2). E19 packs E12 chase applications; the backend paces them after
/// its diff and prunes device-ignored entries.
public struct MT32ChaseShort: Sendable, Equatable {
    public var status: UInt8
    public var data1: UInt8
    public var data2: UInt8

    public init(status: UInt8, data1: UInt8, data2: UInt8) {
        self.status = status
        self.data1 = data1
        self.data2 = data2
    }
}
