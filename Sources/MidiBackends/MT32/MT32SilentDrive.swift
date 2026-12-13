// SPDX-License-Identifier: GPL-3.0-or-later
// E23: control-side silent pacing drive (§6.3 ready/no-callback rule). E19
// uses this pre-adopt at load (the candidate is exclusive by construction)
// and the offline exporter uses it pre-roll (it owns the render loop, so no
// callback can race). Renders go to thread-local temp buffers and are
// discarded; only the pacer's sample clock matters. Bounded: returns false
// when the budget runs out (callers proceed ungated + diagnose).

import MidiCompat
import MidiEngineCore

/// Pre-play MT-32 pacing drive (load setup + export pre-roll).
public enum MT32SilentDrive {
    public static let blockFrames = 4096

    /// Every MT-32 backend idle (diff done AND wire empty); non-MT32 skipped.
    public static func drained(_ backends: [any AudioSynthBackend]) -> Bool {
        for backend in backends {
            if let mt32 = backend as? MT32PacingBackend {
                if mt32.isMT32DiffActive || mt32.pacingPendingCount > 0 {
                    return false
                }
            }
        }
        return true
    }

    /// Begins `writes[b]` (+ `chase[b]`) on every MT32PacingBackend and renders
    /// (discarded) until all drain or `maxFrames` elapse. Non-MT32 backends
    /// untouched.
    @discardableResult
    public static func drive(
        backends: [any AudioSynthBackend],
        writes: [[MT32TargetWrite]],
        chaseShorts: [[MT32ChaseShort]] = [],
        maxFrames: Int64 = MT32Backend.maxSilentDriveFrames
    ) -> Bool {
        var paced: [(pacing: MT32PacingBackend, audio: any AudioSynthBackend)] = []
        for (index, backend) in backends.enumerated() {
            if let pacing = backend as? MT32PacingBackend {
                pacing.beginMT32Diff(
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
            if paced.allSatisfy({
                $0.pacing.isMT32DiffActive == false && $0.pacing.pacingPendingCount == 0
            }) {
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
        return paced.allSatisfy {
            $0.pacing.isMT32DiffActive == false && $0.pacing.pacingPendingCount == 0
        }
    }
}
