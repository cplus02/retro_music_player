// SPDX-License-Identifier: GPL-3.0-or-later
// ROM-free MT32Emulator for tests (no copyrighted bytes, ever). Stamps
// every received message with the sample clock (pacing-frame assertions),
// tracks sounding notes (audible-output assertions), and renders a quiet
// sine while any note sounds (mute-gate + peak assertions). Single-threaded
// test use only (same thread-affinity contract as the real engine).

import Foundation

/// Test-only MT32Emulator: frame-stamped recording + audible sine render.
public final class MT32FakeEmulator: MT32Emulator, @unchecked Sendable {
    // Tests drive the fake from the control thread (configure/messages)
    // and the render thread (renderFloat) concurrently — the lock mirrors
    // the real emulator's internal thread safety so TSan runs stay clean.
    private let lock = NSLock()
    private var _isOpen = false
    private var _sampleClock: Int64 = 0
    private var _loadedSets: [MT32ROMSet] = []
    private var _openedWith: (sampleRate: Double, partials: Int, dac: Int)?
    private var _messages: [(frame: Int64, packed: UInt32)] = []
    private var _sysex: [(frame: Int64, bytes: [UInt8])] = []
    private var _soundingCount = 0

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isOpen
    }
    public var sampleClock: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _sampleClock
    }
    public var loadedSets: [MT32ROMSet] {
        lock.lock()
        defer { lock.unlock() }
        return _loadedSets
    }
    public var openedWith: (sampleRate: Double, partials: Int, dac: Int)? {
        lock.lock()
        defer { lock.unlock() }
        return _openedWith
    }
    /// (frame, packed msg) in arrival order.
    public var messages: [(frame: Int64, packed: UInt32)] {
        lock.lock()
        defer { lock.unlock() }
        return _messages
    }
    /// (frame, bytes) in arrival order.
    public var sysex: [(frame: Int64, bytes: [UInt8])] {
        lock.lock()
        defer { lock.unlock() }
        return _sysex
    }
    public var soundingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _soundingCount
    }

    private var phase = 0.0

    public init() {}

    public var actualSampleRate: Double { 48_000 }

    public func loadROMs(_ set: MT32ROMSet) throws {
        lock.lock()
        defer { lock.unlock() }
        _loadedSets.append(set)
    }

    public func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        _openedWith = (sampleRate, partials, dacGeneration)
        _isOpen = true
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        _isOpen = false
        _soundingCount = 0
    }

    public func playMessage(_ packed: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        guard _isOpen else { return }
        _messages.append((_sampleClock, packed))
        let status = UInt8(packed & 0xFF)
        switch status & 0xF0 {
        case 0x90:
            if UInt8((packed >> 16) & 0xFF) == 0 {
                _soundingCount = max(0, _soundingCount - 1)
            } else {
                _soundingCount += 1
            }
        case 0x80:
            _soundingCount = max(0, _soundingCount - 1)
        default:
            break
        }
    }

    public func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>) {
        lock.lock()
        defer { lock.unlock() }
        guard _isOpen else { return }
        _sysex.append((_sampleClock, Array(bytes)))
    }

    public func renderFloat(
        interleavedInto stream: UnsafeMutablePointer<Float>, frameCount: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard _isOpen, frameCount > 0 else { return }
        let audible = _soundingCount > 0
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
        _sampleClock += Int64(frameCount)
    }
}
