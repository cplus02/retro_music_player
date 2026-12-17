// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit

/// Pure mapping from per-destination channel telemetry to the 16 MIDI part
/// level targets (dB) of the SC-88 style part-meter matrix. Index = MIDI
/// channel 0…15; several ports/destinations on one channel → max.
///
/// Backend honesty:
/// - FluidSynth reports a real per-channel peak → used directly.
/// - MT-32 / ADLMIDI / AudioUnit only have a mixed peak, so it is gated and
///   weighted by the channel's activity (volume, polyphony). It is a
///   *visual estimate*, not a per-part measurement.
/// - CoreMIDI sends events to an external synth (no audio): level is the
///   channel volume while notes are held.
public enum ChannelPartMeter {
    public static let channelCount = 16
    /// dB that maps to 0 cells on the part meter (0 dB = 16 cells).
    public static let floorDB: Float = -48
    /// Lowest level shown (≈2 cells) while a channel has notes sounding.
    public static let activeMinimumDB: Float = -42
    /// CoreMIDI volume 0…127 maps to this range.
    public static let coreMIDIRangeDB: ClosedRange<Float> = -42 ... -6

    public static func targetDb(snapshots: [ChannelTelemetrySnapshot]) -> [Float] {
        var out = [Float](repeating: -.infinity, count: channelCount)
        for snapshot in snapshots {
            let index = Int(snapshot.key.destChannel)
            guard index < channelCount else { continue }
            out[index] = max(out[index], targetDb(for: snapshot))
        }
        return out
    }

    public static func targetDb(for snapshot: ChannelTelemetrySnapshot) -> Float {
        let hasNotes = snapshot.activeMaskLo != 0 || snapshot.activeMaskHi != 0
        let peak = max(snapshot.peakL, snapshot.peakR)
        switch snapshot.key.backend.descriptor.channelPeakKind {
        case .perChannelPeak:
            guard hasNotes else { return -.infinity }
            return max(db(peak), activeMinimumDB)
        case .mixedPeak:
            guard hasNotes || peak > 0 else { return -.infinity }
            let active = Float(
                snapshot.activeMaskLo.nonzeroBitCount
                    + snapshot.activeMaskHi.nonzeroBitCount)
            let volumeGain = max(0.25, Float(snapshot.volume) / 127.0)
            let activityGain = min(1.0, 0.55 + 0.15 * active)
            let weighted = db(peak * volumeGain * activityGain)
            return hasNotes ? max(weighted, activeMinimumDB) : weighted
        case .volumeOnly:
            guard hasNotes else { return -.infinity }
            let t = Float(min(snapshot.volume, 127)) / 127.0
            return coreMIDIRangeDB.lowerBound
                + t * (coreMIDIRangeDB.upperBound - coreMIDIRangeDB.lowerBound)
        }
    }

    private static func db(_ linear: Float) -> Float {
        guard linear > 0, linear.isFinite else { return -.infinity }
        return 20 * log10(linear)
    }
}
