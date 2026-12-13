// SPDX-License-Identifier: GPL-3.0-or-later
// E06: sequencer time source (ENGINE_SPEC §7.1, verbatim).

/// Sequencer 的時間來源，讓排程不綁死音訊 render callback
public protocol PlaybackClock: AnyObject, Sendable {
    var sampleRate: Double { get }
    var outputLatencySeconds: Double { get }
    /// 由唯一驅動端呼叫；從目前輸出幀開始，取得並推進 frameCount 幀。
    func nextWindow(frameCount: Int) -> Range<Int64>
}

/// Clock that maps output frames onto a host timebase (E25: the Phase 2
/// hardware path; Phase 1 ships the contract + mocks only, no CoreMIDI).
///
/// The sequencer calls this once per sub-block cut for hardware backends
/// (all sends in a sub-block share offset 0, so the cut frame carries the
/// time); software backends never touch it (plain `send` instead).
public protocol HostTimeClock: PlaybackClock {
    /// Absolute output frame → host-time ticks. The implementation folds in
    /// output-latency compensation (and any lookahead), so callers pass the
    /// value through untouched. Must be monotonic non-decreasing in frame
    /// and a pure function of frame (same frame → same ticks: pause/seek
    /// never rewind the output clock, so scheduled times stay stable).
    func hostTime(forOutputFrame frame: Int64) -> UInt64
}
