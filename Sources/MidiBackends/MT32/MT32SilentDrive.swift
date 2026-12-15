// SPDX-License-Identifier: GPL-3.0-or-later
// Control-side silent pacing drive for load-time setup: the facade uses
// this pre-adopt (the candidate is exclusive by construction). Renders go
// to temp buffers and are discarded; only the pacer's sample clock
// matters. Bounded: returns false when the budget runs out (callers
// proceed ungated + diagnose).

import MidiCompat
import MidiEngineCore

/// Pre-play MT-32 pacing drive (load setup + export pre-roll).
public enum MT32SilentDrive {
    public static let blockFrames = 4096

    /// Every pacing backend idle (diff done AND wire empty); others skipped.
    public static func drained(_ backends: [any AudioSynthBackend]) -> Bool {
        for backend in backends {
            if let pacing = backend as? PacingBackend, !pacing.isDrained {
                return false
            }
        }
        return true
    }

    /// Begins `writes[b]` (+ `chase[b]`) on every PacingBackend and renders
    /// (discarded) until all drain or `maxFrames` elapse. Other backends
    /// untouched.
    @discardableResult
    public static func drive(
        backends: [any AudioSynthBackend],
        writes: [[MT32TargetWrite]],
        chaseShorts: [[MT32ChaseShort]] = [],
        maxFrames: Int64 = MT32Backend.maxSilentDriveFrames
    ) -> Bool {
        var paced: [(pacing: PacingBackend, audio: any AudioSynthBackend)] = []
        for (index, backend) in backends.enumerated() {
            if let pacing = backend as? PacingBackend {
                pacing.beginDiff(
                    writes: index < writes.count ? writes[index] : [],
                    chaseShorts: index < chaseShorts.count ? chaseShorts[index] : []
                )
                paced.append((pacing, backend))
            }
        }
        guard !paced.isEmpty else { return true }
        var left = [Float](repeating: 0, count: blockFrames)
        var right = [Float](repeating: 0, count: blockFrames)
        var frames: Int64 = 0
        while frames < maxFrames {
            if paced.allSatisfy({ $0.pacing.isDrained }) {
                return true
            }
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    for entry in paced {
                        entry.audio.render(
                            left: lp.baseAddress!, right: rp.baseAddress!,
                            frameCount: blockFrames
                        )
                    }
                }
            }
            frames += Int64(blockFrames)
        }
        return paced.allSatisfy { $0.pacing.isDrained }
    }
}
