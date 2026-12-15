// SPDX-License-Identifier: GPL-3.0-or-later
// Live, backend-specific parameters behind one generic entry point, so
// the render core never names a concrete backend to set a knob. The
// meaning of `key` is owned by the conforming backend (unknown keys are
// ignored); `value` is a plain scalar, with 0/1 for switches.

/// A synth backend whose live parameters can be set generically.
/// Called by the exclusive owner (render thread for live knobs), so
/// implementations must not allocate, lock, or block.
public protocol BackendParameterConfigurable: AudioSynthBackend {
    func setBackendParameter(key: UInt8, value: Float)
}
