// SPDX-License-Identifier: GPL-3.0-or-later
// Backends that can report how many note-ons had to be dropped because
// no voice was available. The render core polls this on the render
// thread alongside runtime-failure reports and surfaces the count as a
// diagnostic; polling must not allocate or block.
import MidiEngineCore

/// A synth backend counting dropped note-ons (voice exhaustion).
/// Unlike `RuntimeFailureReportingBackend`, the engine itself is fine:
/// playback continues, only the surplus notes are lost.
public protocol DroppedVoiceCountingBackend: AudioSynthBackend {
    /// Note-ons dropped for lack of a voice since the last call (reads
    /// and resets the counter).
    func consumeDroppedVoiceCount() -> UInt32
    /// Diagnostic the render core surfaces with the consumed count.
    var droppedVoiceDiagnostic: DiagnosticCode { get }
}
