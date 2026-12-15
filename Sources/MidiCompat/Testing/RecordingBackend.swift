// SPDX-License-Identifier: GPL-3.0-or-later
// E06: recording fake backend for Compat/Sequencer tests. Lives in the
// shipped module (not a test target) so every test bundle can import it.

import MidiEngineCore
import Synchronization

/// Test double implementing `AudioSynthBackend`: records every call in
/// arrival order (assertable), renders silence (buffers untouched).
public final class RecordingBackend: AudioSynthBackend {
    /// One recorded call, in arrival order.
    public enum RecordedCall: Sendable, Equatable {
        case events([TimedBackendEvent])
        case reset(port: UInt8, standard: MIDIStandard)
        case masterVolume(port: UInt8, gain: Float)
        case masterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float)
        case effectParameters(port: UInt8, params: EffectParameters)
        case octaveTuning(port: UInt8, channel: UInt8, tuning: OctaveTuning)
        case clearDrumKeyParameters(port: UInt8)
        case tuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double])
        case allNotesOff(port: UInt8?)
        case allSoundOff(port: UInt8?)
        case render(frameCount: Int)
    }

    private struct State: Sendable {
        var calls: [RecordedCall] = []
        var sampleRate: Double = 48_000
    }

    public let id: String
    public let displayName: String
    public let supportedPortCount: Int
    public let capabilities: BackendCapabilities
    private let state: Mutex<State>

    /// - Note: multi-backend tests must assign distinct ids.
    public init(
        id: String = "recording",
        displayName: String = "Recording",
        supportedPortCount: Int,
        capabilities: BackendCapabilities
    ) {
        self.id = id
        self.displayName = displayName
        self.supportedPortCount = supportedPortCount
        self.capabilities = capabilities
        state = Mutex(State())
    }

    public var sampleRate: Double {
        state.withLock { $0.sampleRate }
    }

    public func configure(sampleRate: Double) throws {
        state.withLock { $0.sampleRate = sampleRate }
    }

    public func reset(port: UInt8, standard: MIDIStandard) {
        record(.reset(port: port, standard: standard))
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        record(.events(Array(events)))
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        record(.masterVolume(port: port, gain: linearGain))
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        record(
            .masterTuning(
                port: port, coarseSemitones: coarseSemitones, fineCents: fineCents
            )
        )
    }

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        record(.effectParameters(port: port, params: params))
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        record(.octaveTuning(port: port, channel: channel, tuning: tuning))
    }

    public func clearDrumKeyParameters(port: UInt8) {
        record(.clearDrumKeyParameters(port: port))
    }

    public func setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double]) {
        record(.tuningTable(port: port, bank: bank, program: program, cents: cents))
    }

    public func allNotesOff(port: UInt8?) {
        record(.allNotesOff(port: port))
    }

    public func allSoundOff(port: UInt8?) {
        record(.allSoundOff(port: port))
    }

    /// Records the call; writes nothing (mixer buffers stay as the caller
    /// left them — the mixer pre-zeros, so silence is exact).
    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        record(.render(frameCount: frameCount))
    }

    /// Ordered snapshot of every recorded call.
    public var calls: [RecordedCall] {
        state.withLock { $0.calls }
    }

    /// All timed events across every `send`, in arrival order.
    public var events: [TimedBackendEvent] {
        calls.flatMap { call -> [TimedBackendEvent] in
            guard case .events(let batch) = call else { return [] }
            return batch
        }
    }

    /// Clear the recording (multi-phase tests).
    public func resetRecording() {
        state.withLock { $0.calls = [] }
    }

    private func record(_ call: RecordedCall) {
        state.withLock { $0.calls.append(call) }
    }
}
