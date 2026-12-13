// SPDX-License-Identifier: GPL-3.0-or-later
// E23: ROM-free MT32Emulator for tests (no copyrighted bytes, ever). Stamps
// every received message with the sample clock (pacing-frame assertions),
// tracks sounding notes (audible-output assertions), and renders a quiet
// sine while any note sounds (mute-gate + peak assertions). Single-threaded
// test use only (same thread-affinity contract as the real engine).

import Foundation

/// Test-only MT32Emulator: frame-stamped recording + audible sine render.
public final class MT32FakeEmulator: MT32Emulator, @unchecked Sendable {
    public var isOpen = false
    public private(set) var sampleClock: Int64 = 0
    public private(set) var loadedSets: [MT32ROMSet] = []
    public private(set) var openedWith: (sampleRate: Double, partials: Int, dac: Int)?
    /// (frame, packed msg) in arrival order.
    public private(set) var messages: [(frame: Int64, packed: UInt32)] = []
    /// (frame, bytes) in arrival order.
    public private(set) var sysex: [(frame: Int64, bytes: [UInt8])] = []
    public private(set) var soundingCount = 0

    private var phase = 0.0

    public init() {}

    public var actualSampleRate: Double { 48_000 }

    public func loadROMs(_ set: MT32ROMSet) throws {
        loadedSets.append(set)
    }

    public func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws {
        openedWith = (sampleRate, partials, dacGeneration)
        isOpen = true
    }

    public func close() {
        isOpen = false
        soundingCount = 0
    }

    public func playMessage(_ packed: UInt32) {
        guard isOpen else { return }
        messages.append((sampleClock, packed))
        let status = UInt8(packed & 0xFF)
        switch status & 0xF0 {
        case 0x90:
            if UInt8((packed >> 16) & 0xFF) == 0 {
                soundingCount = max(0, soundingCount - 1)
            } else {
                soundingCount += 1
            }
        case 0x80:
            soundingCount = max(0, soundingCount - 1)
        default:
            break
        }
    }

    public func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard isOpen else { return }
        sysex.append((sampleClock, Array(bytes)))
    }

    public func renderFloat(
        interleavedInto stream: UnsafeMutablePointer<Float>, frameCount: Int
    ) {
        guard isOpen, frameCount > 0 else { return }
        let audible = soundingCount > 0
        for i in 0..<frameCount {
            let sample: Float
            if audible {
                phase += 2 * Double.pi * 440 / 48_000
                sample = Float(sin(phase)) * 0.3
            } else {
                sample = 0
            }
            stream[i * 2] = sample
            stream[i * 2 + 1] = sample * 0.5
        }
        sampleClock += Int64(frameCount)
    }
}
