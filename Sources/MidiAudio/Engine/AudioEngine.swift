// SPDX-License-Identifier: GPL-3.0-or-later
// AVAudioEngine hardware shell (§7.3 output + device events).
//
// Thin by design: the RT core (`EngineRenderCore`) does everything audible;
// this class owns the AVAudioEngine graph (source node → output), device
// monitoring, and sleep/wake handling. Constructing never touches hardware
// (safe headless/CI); only `start()` builds and starts the graph.
//
// Threading: control-side API (MIDIPlayerEngine calls start/stop; notification handlers
// post commands — they never touch RT state directly). The render callback
// chunks oversized quanta (> 4096) into core-sized blocks so no path can
// precondition-crash on Apple's chosen buffer size.

import AVFoundation
import AppKit
import Foundation
import MidiEngineCore

/// Device/system events AudioEngine reports (MIDIPlayerEngine owns the state machine — AudioEngine reports,
/// MIDIPlayerEngine decides, e.g. `failed(.audioDeviceUnavailable)`).
public enum AudioDeviceEvent: Sendable, Equatable {
    case configurationChanged
    case willSleep
    case didWake
    case noDevice
}

public final class AudioEngine: @unchecked Sendable {
    public static let masterSampleRate = 48_000.0

    /// The RT core (MIDIPlayerEngine drives it via `core.commands`; telemetry/tap exposed).
    public let core: EngineRenderCore
    /// MIDIPlayerEngine sets this (called on notification/control threads — MIDIPlayerEngine hops).
    public var onDeviceEvent: ((AudioDeviceEvent) -> Void)?

    private let stateLock = NSLock()
    /// Serializes start/rebuild: a device-change notification fires on its own
    /// thread, often right after the first `start()`, and must not tear the
    /// graph down under a concurrent control-side start.
    private let startLock = NSRecursiveLock()
    private var avEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var observers: [NSObjectProtocol] = []
    /// Configuration-change observer, rebound to each new `avEngine` in
    /// `buildGraph` (object: engine) so other engines in the process can
    /// never trigger this instance's rebuild.
    private var configurationObserver: NSObjectProtocol?
    private var running = false
    private var lastStartError: String?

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
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    // MARK: - Transport (control side; MIDIPlayerEngine calls)

    public var isRunning: Bool {
        stateLock.withLock { running }
    }

    /// Builds the graph (idempotent) and starts rendering. Throws
    /// `.audioDeviceUnavailable` with no usable output (MIDIPlayerEngine → failed state).
    /// Boots paused (MIDIPlayerEngine loads, then sends `.play` — never auto-sounds).
    public func start() throws {
        guard !core.mixerFailed else { throw EngineError.backendInitFailed("SharedMixer") }
        startLock.lock()
        defer { startLock.unlock() }
        // Output devices can be briefly unavailable right after launch or a
        // device switch (Bluetooth/USB negotiating, HAL reconfiguring): retry
        // with a fresh graph before declaring the device gone.
        // Back-off 0.15/0.3/0.6/1.0 s (~2 s total): slow devices (Bluetooth,
        // USB, a HAL still switching sample rate) need longer than a blip.
        let backoff: [TimeInterval] = [0.15, 0.3, 0.6, 1.0]
        let attempts = backoff.count + 1
        for attempt in 1...attempts {
            if startOnce() {
                updateLatency()
                return
            }
            if attempt < attempts {
                resetGraph()
                Thread.sleep(forTimeInterval: backoff[attempt - 1])
            }
        }
        NSLog(
            "AudioEngine: giving up after %d start attempts; last error: %@",
            attempts, lastStartError ?? "none (graph missing)")
        notify(.noDevice)
        throw EngineError.audioDeviceUnavailable
    }

    /// One build+start attempt; the engine is captured under the lock (a
    /// concurrent rebuild nil-ing `avEngine` used to read back as "no device").
    private func startOnce() -> Bool {
        let engine: AVAudioEngine? = stateLock.withLock {
            if avEngine == nil {
                buildGraph()
            }
            return avEngine
        }
        guard let engine else {
            lastStartError = "graph could not be built"
            return false
        }
        do {
            try engine.start()
        } catch {
            lastStartError = "\(error)"
            NSLog("AudioEngine: engine.start() failed: %@", "\(error)")
            return false
        }
        stateLock.withLock { running = true }
        return true
    }

    private func resetGraph() {
        stateLock.withLock {
            avEngine?.stop()
            if let node = sourceNode {
                avEngine?.detach(node)
            }
            sourceNode = nil
            avEngine = nil
            running = false
        }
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
        // Source → mainMixer (our fixed 48 kHz format) → output (device
        // format, nil): the mixer owns sample-rate/channel conversion, so a
        // 44.1 kHz / 96 kHz / Bluetooth-HFP device no longer makes start()
        // fail on a format mismatch (a direct source→output connect did).
        let mixer = engine.mainMixerNode
        engine.connect(node, to: mixer, format: format)
        engine.connect(mixer, to: engine.outputNode, format: nil)
        engine.prepare()
        self.avEngine = engine
        self.sourceNode = node
        // Bind the configuration-change observer to THIS engine instance
        // (rebuilt on every device change): remove the previous binding first.
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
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
        // Sleep/wake are process-wide (object: nil). The configuration-change
        // observer binds to the live engine instance in `buildGraph`.
        let center = NotificationCenter.default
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
    /// SequencerEngine's cursors froze at pause, so playback continues gaplessly.
    private func handleConfigurationChange() {
        startLock.lock()
        defer { startLock.unlock() }
        let wasPlaying = core.isPlaying
        if wasPlaying {
            _ = core.commands.post(.pause, generation: 0, timeout: 2)
        }
        resetGraph()
        // start() retries and reports `.noDevice` itself when it gives up.
        do {
            try start()
        } catch {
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
