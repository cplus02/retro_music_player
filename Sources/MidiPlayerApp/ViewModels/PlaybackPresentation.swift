// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit

// MARK: - Pure helpers (unit-tested without an engine)

/// Fixed vocab (p.13): GM / GM2 / GS / XG / MT-32.
public func displayName(for standard: MIDIStandard) -> String {
    switch standard {
    case .gm1: "GM"
    case .gm2: "GM2"
    case .gs: "GS"
    case .xg: "XG"
    case .mt32: "MT-32"
    }
}

/// Plain-language sound-source names (GM/GS 音源、FM 音源…).
/// The names themselves live in `BackendDescriptor` (MidiEngineKit);
/// engine/library names never reach the UI from here.
public func displayName(for backend: BackendID) -> String {
    backend.descriptor.displayName
}

/// Resolve each distinct backend once per refresh, in the current language.
/// Keep the first destination on ties, as in the original minimum-by-name rule.
func primaryBackend(in keys: some Sequence<DestinationKey>) -> (id: BackendID, name: String)? {
    var seen = Set<BackendID>()
    var result: (id: BackendID, name: String)?
    for key in keys where seen.insert(key.backend).inserted {
        let name = displayName(for: key.backend)
        if let result, result.name <= name { continue }
        result = (key.backend, name)
    }
    return result
}

/// Plain-language toast text for an engine error. Payloads are dropped
/// on purpose: they can contain internal engine/library strings that
/// must never reach the user.
public func userFacingMessage(for error: EngineError) -> String {
    switch error {
    case .fileReadFailed: L10n.tr("PlayerViewModel.fileReadFailed")
    case .invalidMIDIFormat: L10n.tr("PlayerViewModel.invalidMIDIFormat")
    case .limitExceeded: L10n.tr("PlayerViewModel.limitExceeded")
    case .noSoundFont: L10n.tr("PlayerViewModel.noSoundFont")
    case .romUnavailable: L10n.tr("PlayerViewModel.romUnavailable")
    case .mu2000ROMUnavailable: L10n.tr("PlayerViewModel.mu2000ROMUnavailable")
    case .cancelled: L10n.tr("PlayerViewModel.cancelled")
    case .invalidSequenceIndex: L10n.tr("PlayerViewModel.invalidSequenceIndex")
    case .invalidStateTransition: L10n.tr("PlayerViewModel.invalidStateTransition")
    case .backendInitFailed: L10n.tr("PlayerViewModel.backendInitFailed")
    case .audioDeviceUnavailable: L10n.tr("PlayerViewModel.audioDeviceUnavailable")
    case .exportFailed: L10n.tr("PlayerViewModel.exportFailed")
    }
}

/// Interpolated 1.0x song seconds between 30 Hz corrections.
public func interpolatedSeconds(
    base: Double, baseDate: Date, now: Date, tempoScale: Double, duration: Double?
) -> Double {
    let advanced = base + now.timeIntervalSince(baseDate) * tempoScale
    if let duration, duration > 0 {
        return min(max(advanced, 0), duration)
    }
    return max(advanced, 0)
}

/// One displayTick correction of the playhead toward a fresh engine poll.
/// Small errors slew: only 35% of the remaining error is applied this frame
/// (repeated per frame, the residual decays by ×0.65 and converges without
/// a visible jump). Errors past the threshold are not poll jitter — seek,
/// loop, segment change — and snap to the target at once.
public func blendedPosition(predicted: Double, target: Double) -> (value: Double, blended: Bool) {
    let error = target - predicted
    if abs(error) <= 0.25 {
        return (predicted + error * 0.35, true)
    }
    return (target, false)
}

/// Predicted playhead at `now`: interpolated from the poll base while
/// playing (a hidden window stops the display clock, so the mirrored
/// stale value falls behind plain linear progress), else the stale value.
public func expectedPlayhead(
    state: MIDIPlayerState, baseSeconds: Double, baseDate: Date, now: Date,
    tempoScale: Double, duration: Double?, staleSeconds: Double
) -> Double {
    guard state == .playing else { return staleSeconds }
    return interpolatedSeconds(
        base: baseSeconds, baseDate: baseDate, now: now,
        tempoScale: tempoScale, duration: duration)
}

/// True when a fresh engine poll is far from the predicted playhead —
/// an A-B loop rewind or a segment jump, not plain linear progress.
public func isNonLinearJump(predicted: Double, polled: Double) -> Bool {
    abs(polled - predicted) > 0.5
}

/// Merges a telemetry table, reporting whether anything actually changed
/// (the VM skips assignment — and thus redraws — when nothing did).
public func mergedTelemetry(
    current: [DestinationKey: ChannelTelemetrySnapshot],
    incoming: [ChannelTelemetrySnapshot]
) -> (merged: [DestinationKey: ChannelTelemetrySnapshot], changed: Bool) {
    var merged = current
    var changed = current.count != incoming.count
    var seen = Set<DestinationKey>()
    for snap in incoming {
        seen.insert(snap.key)
        if merged[snap.key] != snap {
            merged[snap.key] = snap
            changed = true
        }
    }
    for key in merged.keys where !seen.contains(key) {
        merged.removeValue(forKey: key)
        changed = true
    }
    return (merged, changed)
}

/// Bar number + meter at a tick from the score snapshot (nil without one).
public func barAndMeter(
    tick: Int64, snapshot: ScoreTimelineSnapshot?, segment: Int
) -> (bar: Int?, meter: String?) {
    guard let seg = snapshot?.segments.first(where: { $0.index == segment }) else {
        return (nil, nil)
    }
    let measures = seg.measures
    guard !measures.isEmpty else { return (nil, nil) }
    // Binary searches keep the 30 Hz transport poll independent of song length.
    func upperBound(_ count: Int, includes: (Int) -> Bool) -> Int {
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if includes(mid) { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    let bar = max(1, upperBound(measures.count) { Int64(measures[$0].tick) <= tick })
    let changes = seg.timeline.timeSigChanges
    let end = upperBound(changes.count) { changes[$0].measure <= bar }
    guard end > 0 else { return (bar, nil) }
    let change = changes[end - 1]
    let meter = "\(change.numerator)/\(change.denominator)"
    return (bar, meter)
}

/// Song-tempo BPM (1.0x) at a segment-local tick from the score snapshot
/// (nil without a snapshot / segment / tempo map). O(log N) like
/// `barAndMeter`, so the 30 Hz transport poll is independent of song length.
public func bpmAt(tick: Int64, snapshot: ScoreTimelineSnapshot?, segment: Int) -> Double? {
    guard let seg = snapshot?.segments.first(where: { $0.index == segment }) else { return nil }
    let tempos = seg.tempoSegments
    guard !tempos.isEmpty else { return nil }
    var lo = 0
    var hi = tempos.count
    while lo < hi {
        let mid = (lo + hi) / 2
        if Int64(tempos[mid].startTick) <= tick { lo = mid + 1 } else { hi = mid }
    }
    let active = tempos[max(0, lo - 1)]
    guard active.microsPerQuarter > 0 else { return nil }
    return 60_000_000.0 / Double(active.microsPerQuarter)
}
