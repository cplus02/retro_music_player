// SPDX-License-Identifier: GPL-3.0-or-later
// Test-only seams on `MIDIPlayerEngine`, reachable exclusively through the
// SPI import (`@_spi(Testing) import MidiEngineKit`): deterministic pump,
// prepare/swap gates, failure injection, device-event simulation and a few
// internal counters. Production code cannot see `testHooks`, so none of
// these widen the release API. Semantics match the former public
// *ForTesting entry points one-for-one (same actor isolation: `pump` and
// `postOrphanCommands` stay nonisolated/synchronous, the rest hop like
// the actor methods they wrap).

import Foundation
import MidiCompat

/// SPI-only test hooks for `MIDIPlayerEngine` (see `testHooks`).
@_spi(Testing) public struct EngineTestHooks: Sendable {
    private let engine: MIDIPlayerEngine

    init(engine: MIDIPlayerEngine) {
        self.engine = engine
    }

    /// Renders without AVAudioEngine (same render core as the callback).
    public func pump(frames: Int = 512) {
        engine.pumpRender(frames: frames)
    }

    /// Like `pump`, but returns the rendered block.
    @discardableResult
    public func pumpCapturing(frames: Int = 512) -> (left: [Float], right: [Float]) {
        engine.pumpRenderCapturing(frames: frames)
    }

    /// Posts pause commands the way AudioEngine's notification threads do.
    public func postOrphanCommands(count: Int) {
        engine.postOrphanCommands(count: count)
    }

    public func setPrepareGate(_ gate: (@Sendable () async -> Void)?) async {
        await engine.setPrepareGate(gate)
    }

    public func setSoundFontSwapGate(_ gate: (@Sendable () async -> Void)?) async {
        await engine.setSoundFontSwapGate(gate)
    }

    public func setMT32SwapGate(_ gate: (@Sendable () async -> Void)?) async {
        await engine.setMT32SwapGate(gate)
    }

    public func setSoundFontSwapBudgetLimit(_ limit: Int?) async {
        await engine.setSoundFontSwapBudgetLimit(limit)
    }

    public func setMT32HandoffFailure(_ enabled: Bool) async {
        await engine.setMT32HandoffFailure(enabled)
    }

    public func setPresetServiceFailure(_ enabled: Bool) async {
        await engine.setPresetServiceFailure(enabled)
    }

    public func simulateDeviceLoss() async {
        await engine.simulateDeviceLoss()
    }

    public func simulateConfigurationChange() async {
        await engine.simulateConfigurationChange()
    }

    public func simulateSleep() async {
        await engine.simulateSleep()
    }

    public func simulateWake() async {
        await engine.simulateWake()
    }

    public func simulateDeviceRestored() async {
        await engine.simulateDeviceRestored()
    }

    public func soundFontEditCount() async -> UInt64 {
        await engine.soundFontEditCount()
    }

    public func mt32EditCount() async -> UInt64 {
        await engine.mt32EditCount()
    }

    public func currentSoundFontProfile() async -> SoundFontProfile {
        await engine.currentSoundFontProfile()
    }

    public func savedMT32ROMSettings() async -> (directory: URL?, machineID: String?) {
        await engine.savedMT32ROMSettings()
    }

    /// The live song's first backend (cast it test-side to the concrete
    /// backend type through your own `@testable` import).
    public func liveFirstBackend() async -> (any AudioSynthBackend)? {
        await engine.liveFirstBackend()
    }

    public func staleCompletionsDiscardedCount() async -> Int {
        await engine.staleCompletionsDiscardedCount()
    }
}

extension MIDIPlayerEngine {
    /// Test hooks (SPI `Testing` only; invisible to production imports).
    @_spi(Testing) public nonisolated var testHooks: EngineTestHooks {
        EngineTestHooks(engine: self)
    }
}
