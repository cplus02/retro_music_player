// SPDX-License-Identifier: GPL-3.0-or-later
// E22: per-destination-channel peak reporting (anticipated by E17's
// copyPeaks, which hardcoded FluidSynthBackend until now).
//
// Semantics (uniform): pre-master-volume peaks over the most recent render,
// (0, 0) for unconfigured / out-of-range / inactive channels. FluidSynth
// reports per-channel dry peaks; single-output backends (ADLMIDI, AU)
// report the mix peak gated by channel activity.
import MidiCompat

/// Synth backends that can report per-destination-channel peaks for the
/// telemetry pipeline (E17 reads these on the render thread, post-render).
public protocol PeakReportingBackend: AudioSynthBackend {
    /// Peak of the most recent render for one destination channel.
    func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float)
}
