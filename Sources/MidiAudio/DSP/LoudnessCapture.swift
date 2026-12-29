// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song integrated loudness (EBU R128) measured while the song plays.
//
// The render callback only copies interleaved frames into a lock-free
// overwrite ring (RT-safe, zero-alloc, never blocks). A background task drains
// the ring into SharedMixer's `sm_meter` (offline-only, uses a lock) and reads
// the integrated result when the song ends. Nothing here runs on the audio
// thread except `write`.
//
// Why measure during playback: an offline render of the whole song would
// delay the first play (a 5-minute GM song is ~10 s of CPU). Measuring the
// live mix costs one memcpy per frame and no extra render.

import SharedMixer
import Synchronization

/// Interleaved stereo overwrite ring: one RT writer, one background reader.
public final class LoudnessCapture: @unchecked Sendable {
    /// Default history: 131,072 frames (~2.7 s at 48 kHz).
    public static let defaultCapacityFrames = 1 << 17

    private let samples: UnsafeMutablePointer<Float>  // 2 floats per frame
    private let capacity: Int
    private let mask: Int
    /// Frames ever written (monotonic). The reader keeps its own cursor.
    private let written = Atomic<Int>(0)
    private var readFrame = 0

    public init(capacityFrames: Int = LoudnessCapture.defaultCapacityFrames) {
        precondition(
            capacityFrames >= 1024 && capacityFrames & (capacityFrames - 1) == 0,
            "capture capacity must be a power of 2 ≥ 1024")
        capacity = capacityFrames
        mask = capacityFrames - 1
        samples = UnsafeMutablePointer<Float>.allocate(capacity: 2 * capacityFrames)
        samples.initialize(repeating: 0, count: 2 * capacityFrames)
    }

    deinit {
        samples.deinitialize(count: 2 * capacity)
        samples.deallocate()
    }

    /// Writer only (render callback). RT-safe, zero-alloc, lock-free. Frames
    /// beyond the ring's capacity overwrite the oldest ones.
    public func write(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int
    ) {
        guard count > 0 else { return }
        var src = count
        var l = left
        var r = right
        if src > capacity {
            let skip = src - capacity
            l += skip
            r += skip
            src = capacity
        }
        var tail = written.load(ordering: .relaxed)
        for i in 0..<src {
            let slot = ((tail &+ i) & mask) * 2
            samples[slot] = l[i]
            samples[slot + 1] = r[i]
        }
        written.store(tail &+ src, ordering: .releasing)
    }

    /// Reader only (background). Copies the frames written since the last call,
    /// dropping any the writer already overwrote. Returns the frame count and
    /// leaves it as interleaved `[L, R, L, R, …]` in `out`.
    @discardableResult
    public func drain(into out: inout [Float]) -> Int {
        let tail = written.load(ordering: .acquiring)
        var start = max(readFrame, tail - capacity)
        var frames = tail - start
        guard frames > 0 else { return 0 }
        let need = 2 * frames
        if out.count < need { out = [Float](repeating: 0, count: need) }
        out.withUnsafeMutableBufferPointer { dst in
            var copied = 0
            while copied < frames {
                let at = (start & mask) * 2
                let run = min(frames - copied, capacity - (at / 2))
                let from = UnsafeBufferPointer(start: samples + at, count: 2 * run)
                let to = UnsafeMutableBufferPointer(
                    start: dst.baseAddress! + 2 * copied, count: 2 * run)
                _ = to.initialize(from: from)
                copied += run
            }
        }
        readFrame = start + frames
        return frames
    }

    /// Reader only. Total frames written so far (monotonic).
    public var totalFrames: Int { written.load(ordering: .acquiring) }

    /// Reader only, between songs: forget the history.
    public func reset() {
        readFrame = written.load(ordering: .acquiring)
    }
}

/// Integrated loudness + true peak for one song (SharedMixer meter).
public final class LoudnessMeter: @unchecked Sendable {
    private var meter: OpaquePointer?
    private var scratch: [Float] = []

    public init?(sampleRate: UInt32 = 48_000) {
        var instance: OpaquePointer?
        guard sm_meter_create(sampleRate, &instance) == SM_OK, let instance else { return nil }
        meter = instance
    }

    deinit {
        if let meter { sm_meter_destroy(meter) }
    }

    /// Adds interleaved stereo frames. Offline only — never call from the
    /// render callback.
    @discardableResult
    public func add(_ capture: LoudnessCapture) -> Int {
        guard let meter else { return 0 }
        let frames = capture.drain(into: &scratch)
        guard frames > 0 else { return 0 }
        let status = scratch.withUnsafeBufferPointer { buf in
            sm_meter_add(meter, buf.baseAddress!, UInt32(frames))
        }
        return status == SM_OK ? frames : 0
    }

    /// Everything added so far. Nil for silence or a failed read.
    public func read() -> Float? {
        guard let meter else { return nil }
        var lufs: Float = -.infinity
        var truePeak: Float = -.infinity
        guard sm_meter_read(meter, &lufs, &truePeak) == SM_OK else { return nil }
        guard lufs.isFinite, lufs >= -70 else { return nil }
        return lufs
    }
}
