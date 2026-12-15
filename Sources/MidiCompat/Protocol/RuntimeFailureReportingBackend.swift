// SPDX-License-Identifier: GPL-3.0-or-later
// Backends that can report a latched runtime engine failure to the
// render core, which surfaces it once as a diagnostic. Polling runs on
// the render thread, so implementations must not allocate or block.

/// A synth backend that latches an internal failure while rendering.
public protocol RuntimeFailureReportingBackend: AudioSynthBackend {
    /// True only the first time the failure is reported after it latches.
    func consumeRuntimeFailure() -> Bool
}
