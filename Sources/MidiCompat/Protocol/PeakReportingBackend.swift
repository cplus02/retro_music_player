// SPDX-License-Identifier: GPL-3.0-or-later
// Per-destination-channel peak reporting for the telemetry pipeline.
//
// Semantics (uniform): pre-master-volume peaks over the most recent render,
// (0, 0) for unconfigured / out-of-range / inactive channels. FluidSynth
// reports per-channel dry peaks; single-output backends (ADLMIDI, AU)
// report the mix peak gated by channel activity.

/// Streaming audio follows the transport across seeks and loops.
public protocol SongClockBackend: AudioSynthBackend {
    func controls(muted: UInt64, transpose: Int8)
    func synchronize(seconds: Double, secondsPerFrame: Double)
}

/// Synth backends that can report per-destination-channel peaks for the
/// telemetry pipeline (AudioEngine reads these on the render thread, post-render).
public protocol PeakReportingBackend: AudioSynthBackend {
    /// Peak of the most recent render for one destination channel.
    func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float)
}
