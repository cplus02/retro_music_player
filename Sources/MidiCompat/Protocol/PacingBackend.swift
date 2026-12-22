// SPDX-License-Identifier: GPL-3.0-or-later
// Sample-count pacing contract: the sequencer drives restore diffs from
// seek/loop packages on the render thread; the facade polls drain state
// control-side. The backend behind this is the only writer, so polling
// is race-free.
/// A backend with sample-count SysEx pacing and shadow-diff state restore.
public protocol PacingBackend: MIDISinkBackend {
    /// Frames until every queued byte lands (0 = wire idle). Progress and
    /// telemetry; the drain predicate also needs `pacingPendingCount`
    /// (a message due now reads 0 frames but still needs a render).
    var pacingFramesRemaining: Int64 { get }
    /// Messages still queued (0 = wire empty). Drained ⟺ !isDiffActive
    /// && pacingPendingCount == 0.
    var pacingPendingCount: Int { get }
    /// A diff begun via `beginDiff` is still scanning/streaming (or its
    /// chase shorts are still held). The gate waits for both this false AND
    /// `pacingPendingCount == 0`: an early diff may hold nothing queued yet.
    var isDiffActive: Bool { get }
    /// Begins a bounded diff toward `writes` (prefix order, last reset
    /// wins): invalidates the pacer, scans on later renders, and streams
    /// minimal SysEx through the pacer — then releases `chaseShorts`
    /// (the facade's chase application, packed shorts) strictly after the
    /// last diff byte, so chase state always lands on restored memory,
    /// never under a reset. RT-safe (pre-reserved storage).
    func beginDiff(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    )
    /// Restore a discontinuous seek while the transport is muted. A software
    /// synth may use its own bounded processing rate instead of wire time.
    func beginSeekRestore(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort])
    /// Fold fast path: like `beginDiff`, but runs scan + decide + one
    /// stream step inline and reports whether pacing work remains. Clean
    /// folds return false (the fold proceeds immediately, no freeze, no
    /// pause); anything outstanding returns true (the fold freezes until
    /// drained). RT-safe (bounded inline work, pre-reserved storage).
    func beginFold(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]
    ) -> Bool
}

extension PacingBackend {
    public func beginSeekRestore(writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort]) {
        beginDiff(writes: writes, chaseShorts: chaseShorts)
    }

    /// Drained when no restore diff is active and no paced message is
    /// queued. Backend-neutral, so any caller holding the backend list
    /// can poll it without naming a concrete backend.
    public var isDrained: Bool { !isDiffActive && pacingPendingCount == 0 }
}

/// One packed chase short (status + 2 data bytes; 2-byte messages zero-pad
/// data2). The facade packs chase applications; the backend paces them
/// after its diff and prunes device-ignored entries.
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
