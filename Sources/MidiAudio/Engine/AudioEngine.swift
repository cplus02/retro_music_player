// SPDX-License-Identifier: GPL-3.0-or-later
// E17: AVAudioEngine hardware shell (§7.3 output + device events).
//
// Thin by design: the RT core (`EngineRenderCore`) does everything audible;
// this class owns the AVAudioEngine graph (source node → output), device
// monitoring, and sleep/wake handling. Constructing never touches hardware
// (safe headless/CI); only `start()` builds and starts the graph.
//
// Threading: control-side API (E19 calls start/stop; notification handlers
// post commands — they never touch RT state directly). The render callback
// chunks oversized quanta (> 4096) into core-sized blocks so no path can
// precondition-crash on Apple's chosen buffer size.

import AVFoundation
import AppKit
import Foundation
import MidiEngineCore

/// Device/system events E17 reports (E19 owns the state machine — E17 reports,
/// E19 decides, e.g. `failed(.audioDeviceUnavailable)`).
public enum AudioDeviceEvent: Sendable, Equatable {
    case configurationChanged
    case willSleep
    case didWake
    case noDevice
}

public final class AudioEngine: @unchecked Sendable {
    public static let masterSampleRate = 48_000.0

    /// The RT core (E19 drives it via `core.commands`; telemetry/tap exposed).
    public let core: EngineRenderCore
    /// E19 sets this (called on notification/control threads — E19 hops).
    public var onDeviceEvent: ((AudioDeviceEvent) -> Void)?

    private let stateLock = NSLock()
    private var avEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var observers: [NSObjectProtocol] = []
    private var running = false

    public init(sampleRate: Double = AudioEngine.masterSampleRate) {
        self.core = EngineRenderCore(sampleRate: sampleRate)
        // Observe once per engine lifetime: buildGraph() runs on every
        // device-change rebuild, and re-appending here leaked N duplicate
        // observers (each future notification paid N-fold rebuilds).
        observeDeviceEvents()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Transport (control side; E19 calls)

    public var isRunning: Bool {
        stateLock.withLock { running }
    }

    /// Builds the graph (idempotent) and starts rendering. Throws
    /// `.audioDeviceUnavailable` with no usable output (E19 → failed state).
    /// Boots paused (E19 loads, then sends `.play` — never auto-sounds).
    public func start() throws {
        stateLock.withLock {
            if avEngine == nil {
                buildGraph()
            }
        }
        guard let avEngine else {
            throw EngineError.audioDeviceUnavailable
        }
        do {
            try avEngine.start()
        } catch {
            notify(.noDevice)
            throw EngineError.audioDeviceUnavailable
        }
        stateLock.withLock { running = true }
        updateLatency()
    }

    /// Stops rendering (restartable via `start()`; graph persists).
    public func stop() {
        stateLock.withLock {
            avEngine?.stop()
            running = false
        }
    }

    // MARK: - Graph (control side; built once, rebuilt on device change)

    private func buildGraph() {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(
            standardFormatWithSampleRate: Self.masterSampleRate, channels: 2
        )
        guard let format else {
            return  // unreachable (canonical format always constructs)
        }
        let core = self.core
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, outputData in
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2 else { return noErr }
            let frames = Int(frameCount)
            guard
                let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            // Chunk oversized quanta (Apple's size is not contractual).
            var rendered = 0
            while rendered < frames {
                let n = min(frames - rendered, EngineRenderCore.maxBlockFrames)
                _ = core.render(
                    intoLeft: left + rendered, intoRight: right + rendered, frameCount: n
                )
                rendered += n
            }
            return noErr
        }
        engine.attach(node)
        _ = try? engine.connectNode(node, to: engine.outputNode, format: format)
        engine.prepare()
        self.avEngine = engine
        self.sourceNode = node
    }
    private func updateLatency() {
        // Device latency + limiter delay feed the playback clock (§7.2).
        var seconds = Double(core.limiterLatencyFrames) / Self.masterSampleRate
        if let engine = stateLock.withLock({ avEngine }) {
            seconds += engine.outputNode.outputPresentationLatency
        }
        core.setOutputLatency(seconds: seconds)
    }

    // MARK: - Device & system events (notification threads → commands)

    private func observeDeviceEvents() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
            ) { [weak self] _ in
                self?.handleConfigurationChange()
            }
        )
        observers.append(
            center.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.handleWillSleep()
            }
        )
        observers.append(
            center.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.handleDidWake()
            }
        )
    }

    /// Device change (§7.3): pause → rebuild graph → resume from position.
    /// E13's cursors froze at pause, so playback continues gaplessly.
    private func handleConfigurationChange() {
        let wasPlaying = core.isPlaying
        if wasPlaying {
            _ = core.commands.post(.pause, generation: 0, timeout: 2)
        }
        stateLock.withLock {
            avEngine?.stop()
            if let node = sourceNode {
                avEngine?.detach(node)
            }
            sourceNode = nil
            avEngine = nil
            running = false
        }
        do {
            try start()
        } catch {
            notify(.noDevice)
            return
        }
        if wasPlaying {
            _ = core.commands.post(.play, generation: 0, timeout: 2)
        }
        notify(.configurationChanged)
    }

    /// Sleep (§7.3): auto-pause + release notes; wake stays paused (user
    /// resumes — never auto-sounds, matching queue-session restore).
    private func handleWillSleep() {
        if core.isPlaying {
            _ = core.commands.post(.pause, generation: 0, timeout: 2)
        }
        notify(.willSleep)
    }

    private func handleDidWake() {
        notify(.didWake)
    }

    private func notify(_ event: AudioDeviceEvent) {
        onDeviceEvent?(event)
    }
}
