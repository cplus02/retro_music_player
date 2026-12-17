// SPDX-License-Identifier: GPL-3.0-or-later
// master-output mono PCM tap for the LCD spectrum (contract A2).
//
// Data source: post-master-gain, post-soft-limiter, 48 kHz Float32. The writer
// (render callback) mixes stereo to mono and never blocks — when the ring is
// full it overwrites the oldest frames. Readers take the newest N contiguous
// samples for FFT. Spectrum data is approximate by nature: a reader stalled
// longer than the ring's history sees torn data (documented, never crashes).
//
// Tearing note: the writer is sample-rate-bound (~48k frames/s); a reader
// copying 2048 floats (~2 µs) cannot be lapped mid-copy in real-time play,
// so no seqlock is needed. Offline export renders faster than real time —
// viz during export may tear (accepted; MIDIPlayerEngine doesn't viz exports).

import Synchronization

/// Mono Float32 overwrite ring (single RT writer, any-thread readers).
public final class RealtimePCMTap: @unchecked Sendable {
    /// Default history: 16384 frames (~340 ms @48 kHz; contract minimum 8192).
    public static let defaultCapacity = 16384

    private let samples: UnsafeMutablePointer<Float>
    private let mask: Int
    /// Monotonic total frames written.
    private let cursor: Atomic<Int>

    /// - Parameter capacity: power of 2, ≥ 8192 (contract A2 minimum).
    public init(capacity: Int = RealtimePCMTap.defaultCapacity) {
        precondition(
            capacity >= 8192 && capacity & (capacity - 1) == 0,
            "tap capacity must be a power of 2 ≥ 8192")
        self.samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
        self.mask = capacity - 1
        self.cursor = Atomic(0)
    }

    deinit {
        samples.deinitialize(count: mask + 1)
        samples.deallocate()
    }

    public var capacity: Int { mask + 1 }

    /// Writer only (render callback). RT-safe, zero-alloc, lock-free, never
    /// blocks. Mixes `count` stereo frames to mono; overflows overwrite.
    public func writeMono(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var src = count
        var l = left
        var r = right
        if src > capacity {
            // Degenerate (never in practice: blocks are ≤ 4096): keep the tail.
            let skip = src - capacity
            l += skip
            r += skip
            src = capacity
        }
        var tail = cursor.load(ordering: .relaxed)
        for i in 0..<src {
            samples[(tail &+ i) & mask] = (l[i] + r[i]) * 0.5
        }
        tail &+= src
        cursor.store(tail, ordering: .releasing)
    }

    /// Reader only (any thread). Copies the newest `dst.count` samples
    /// (contiguous in time, two segments across the wrap) and zero-pads the
    /// front when fewer were ever written (startup → deterministic FFT).
    public func readLatest(into dst: UnsafeMutableBufferPointer<Float>) {
        let want = dst.count
        guard want > 0 else { return }
        let tail = cursor.load(ordering: .acquiring)
        let have = min(tail, capacity)
        let n = min(want, have)
        let pad = want - n
        if pad > 0 {
            dst.baseAddress?.initialize(repeating: 0, count: pad)
        }
        // [tail - n, tail), oldest first, across at most one wrap.
        var copied = 0
        while copied < n {
            let at = (tail - n + copied) & mask
            let run = min(n - copied, capacity - at)
            let src = UnsafeBufferPointer(start: samples + at, count: run)
            let target = UnsafeMutableBufferPointer(
                start: dst.baseAddress! + pad + copied, count: run
            )
            _ = target.initialize(from: src)
            copied += run
        }
    }

    /// Reader only (non-RT). Ticket-literal convenience: fills `dst` with the
    /// newest `count` samples (resizes when short; reader-side alloc is fine).
    public func readLatest(_ dst: inout [Float], count: Int) {
        precondition(count >= 0, "count must be non-negative")
        if dst.count != count {
            dst = [Float](repeating: 0, count: count)
        }
        dst.withUnsafeMutableBufferPointer { readLatest(into: $0) }
    }

    /// Total frames ever written (monotonic; either side).
    public var totalWritten: Int { cursor.load(ordering: .relaxed) }
}
