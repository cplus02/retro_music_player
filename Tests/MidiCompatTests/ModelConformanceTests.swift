// SPDX-License-Identifier: GPL-3.0-or-later
// E06: compile-time Sendable/Equatable pins + audio-safety size bounds.
// A heap payload here (e.g. String) would refcount on the RT path; the
// stride bounds tripwire against that.

import MidiCompat
import Testing

private func assertSendable<T: Sendable>(_: T.Type) {}
private func assertEquatable<T: Equatable>(_: T.Type) {}

@Test func modelConformances() {
    assertSendable(BackendEvent.self)
    assertSendable(TimedBackendEvent.self)
    assertSendable(BackendCapabilities.self)
    assertSendable(PresetSourceID.self)
    assertSendable(VoiceShapingParameter.self)
    assertSendable(DrumKeyParameter.self)
    assertSendable(EffectParameters.self)
    assertSendable(OctaveTuning.self)
    assertSendable(RecordingBackend.RecordedCall.self)
    assertEquatable(BackendEvent.self)
    assertEquatable(TimedBackendEvent.self)
    assertEquatable(BackendCapabilities.self)
    assertEquatable(PresetSourceID.self)
    assertEquatable(VoiceShapingParameter.self)
    assertEquatable(DrumKeyParameter.self)
    assertEquatable(EffectParameters.self)
    assertEquatable(OctaveTuning.self)
    assertEquatable(RecordingBackend.RecordedCall.self)
    #expect(MemoryLayout<BackendEvent>.stride <= 64)
    #expect(MemoryLayout<TimedBackendEvent>.stride <= 64)
}

@Test func recordingBackendRecordsInOrder() throws {
    let backend = RecordingBackend(supportedPortCount: 2, capabilities: .all)
    try backend.configure(sampleRate: 48_000)
    #expect(backend.sampleRate == 48_000)
    let event = TimedBackendEvent(
        sampleOffset: 7, port: 1, channel: 2,
        event: .noteOn(note: 60, velocity: 100)
    )
    [event].withUnsafeBufferPointer { backend.send($0) }
    backend.reset(port: 0, standard: .gs)
    backend.setMasterVolume(port: 1, 0.5)
    var left: [Float] = [9, 9]
    var right: [Float] = [9, 9]
    left.withUnsafeMutableBufferPointer { l in
        right.withUnsafeMutableBufferPointer { r in
            backend.render(
                left: l.baseAddress!, right: r.baseAddress!, frameCount: 2
            )
        }
    }
    #expect(left == [9, 9] && right == [9, 9])  // Untouched (mixer pre-zeros).
    #expect(
        backend.calls == [
            .events([event]),
            .reset(port: 0, standard: .gs),
            .masterVolume(port: 1, gain: 0.5),
            .render(frameCount: 2),
        ]
    )
    #expect(backend.events == [event])
    backend.resetRecording()
    #expect(backend.calls.isEmpty)
}
