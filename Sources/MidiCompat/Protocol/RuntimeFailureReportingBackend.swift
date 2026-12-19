// SPDX-License-Identifier: GPL-3.0-or-later
// Backends that can report a latched runtime engine failure to the
// render core, which surfaces it once as a diagnostic. Polling runs on
// the render thread, so implementations must not allocate or block.
import MidiEngineCore

/// A synth backend that latches an internal failure while rendering.
public protocol RuntimeFailureReportingBackend: AudioSynthBackend {
    /// True only the first time the failure is reported after it latches.
    func consumeRuntimeFailure() -> Bool
    /// Diagnostic the render core surfaces when the failure is consumed.
    var runtimeFailureDiagnostic: DiagnosticCode { get }
}

extension RuntimeFailureReportingBackend {
    /// Default keeps existing reporters (OPL3) on their historical code.
    public var runtimeFailureDiagnostic: DiagnosticCode { .oplEngineFailed }
}
