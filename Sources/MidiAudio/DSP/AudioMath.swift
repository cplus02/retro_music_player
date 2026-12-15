// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Shared decibel conversions for the DSP layer.
public enum AudioMath {
    /// Amplitude gain for a decibel value: 10^(db/20).
    public static func linearGain(fromDB db: Double) -> Double {
        pow(10, db / 20)
    }

    /// Float overload (single-precision path).
    public static func linearGain(fromDB db: Float) -> Float {
        pow(10, db / 20)
    }
}
