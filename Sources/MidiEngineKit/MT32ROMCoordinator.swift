// SPDX-License-Identifier: GPL-3.0-or-later
// MT-32 ROM resolution and song-start setup planning, extracted from the
// engine facade. Stateless synchronous helpers: the actor keeps the saved
// ROM directory/machine, edit generation, swap lock and gates, and the
// whole apply/swap sequence (including every await) stays with it.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// Stateless MT-32 namespace (ROM set resolution + setup/fold planning).
enum MT32ROMCoordinator {
    /// Synchronous core of the engine's async `inspectMT32ROMs` wrapper.
    static func inspectROMs(at urls: [URL]) -> MT32ROMInspection {
        MT32ROMInspector.inspect(urls: urls)
    }

    static func syntheticMT32Set(directory: URL?, machineID: String?) -> MT32ROMSet {
        MT32ROMSet(
            machineID: machineID ?? "test",
            family: MidiBackends.MT32ROMFamily.unknown,
            directory: directory ?? URL(fileURLWithPath: "/"),
            controlDescription: "Test Control",
            pcmDescription: "Test PCM",
            controlSHA1: String(repeating: "0", count: 40),
            pcmSHA1: String(repeating: "0", count: 40)
        )
    }

    static func mt32SetInfo(_ set: MT32ROMSet) -> MT32ROMSetInfo {
        MT32ROMSetInfo(
            machineID: set.machineID,
            family: mt32Family(set.family),
            controlDescription: set.controlDescription,
            pcmDescription: set.pcmDescription,
            controlSHA1: set.controlSHA1,
            pcmSHA1: set.pcmSHA1
        )
    }

    static func mt32Family(_ family: MidiBackends.MT32ROMFamily) -> MT32ROMFamily {
        switch family {
        case .cm32l: return .cm32l
        case .mt32New: return .mt32New
        case .mt32Old: return .mt32Old
        case .unknown: return .unknown
        }
    }

    /// Whether a loadable set resolves for this directory + manual machine.
    /// Bug 3 (v1.8): a missing manually selected machine is unavailable even
    /// when the directory contains some other complete set.
    static func mt32ROMsAvailable(directory: URL?, machineID: String?) -> Bool {
        (try? resolveMT32ROMSet(directory: directory, machineID: machineID)) != nil
    }

    /// Resolves one loadable ROM set: explicit/manual choice, else priority
    /// best (CM-32L > MT-32 New > MT-32 Old). Directory: explicit > saved >
    /// MIDI_PLAYER_MT32_ROM (the saved leg is folded in by callers).
    static func resolveMT32ROMSet(
        directory: URL?, machineID: String?
    ) throws -> MT32ROMSet {
        guard let directory = directory ?? mt32ROMDirectoryFromEnvironment() else {
            throw EngineError.romUnavailable
        }
        return try resolveMT32ROMSet(
            scan: MT32ROMManager.scan(directory: directory), machineID: machineID
        )
    }

    /// Pure scan resolution (unit-testable without any Roland ROM files).
    static func resolveMT32ROMSet(
        scan: MT32ROMScan, machineID: String?
    ) throws -> MT32ROMSet {
        if let machineID {
            if let set = scan.complete.first(where: { $0.machineID == machineID }) {
                return set
            }
            throw EngineError.romUnavailable
        }
        if let best = scan.automaticSet {
            return best
        }
        throw EngineError.romUnavailable
    }

    static func mt32ROMDirectoryFromEnvironment() -> URL? {
        guard let path = ProcessInfo.processInfo.environment["MIDI_PLAYER_MT32_ROM"],
            !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Tick-0 setup DT1 predicate (K2TEST10_10): an MT-32 DT1
    /// (`F0 41 <dev> 16 12 ... F7`) whose top address byte is not `0x20`.
    /// `0x20xxxx` LCD display writes are tiny and flow live; everything else
    /// at/below the first note rides the silent drive. Load-side only.
    static func isPreloadedSetupDT1(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard ResetMarker.isMT32Data(bytes), bytes.count >= 8 else { return false }
        return bytes[bytes.startIndex + 5] != 0x20
    }

    /// Song-start MT-32 setup target: every DT1 at or before the start
    /// segment's first note-on (tick-ascending, devices preserved), per
    /// backend. Setup co-timed with the first note (the usual tick-0 case)
    /// belongs to the upload; strictly-later DT1s flow live mid-song.
    /// Uploading setup before play() keeps timbres ahead of notes in both
    /// realtime and offline paths (identical pacing frames by construction).
    static func mt32SetupWrites(
        keyframes: [KeyframeIndex], segments: [PreparedSegment],
        segmentIndex: Int = 0, backendCount: Int
    ) -> [[MT32TargetWrite]] {
        let empty = [[MT32TargetWrite]](
            repeating: [], count: max(1, backendCount)
        )
        guard backendCount > 0, segmentIndex < segments.count else {
            return empty
        }
        var firstNote = UInt32.max
        for event in segments[segmentIndex].events {
            if event.event.kind == .noteOn {
                firstNote = event.event.tick
                break
            }
        }
        return (0..<backendCount).map { backendIndex in
            guard backendIndex < keyframes.count else { return [] }
            return keyframes[backendIndex].pacingLog.filter { $0.tick <= firstNote }.map {
                MT32TargetWrite(device: $0.device, address: $0.address, data: $0.data)
            }
        }
    }

    /// Both sets are prefixes of the same ordered pacingLog. Concatenating
    /// them replays setup twice for channel-specific (raw) writes.
    static func restoreWrites(setup: [MT32TargetWrite], target: ChaseTargetState) -> [MT32TargetWrite] {
        guard target.pacingWrites.count > setup.count else { return setup }
        return target.pacingWrites.map {
            MT32TargetWrite(device: $0.device, address: $0.address, data: $0.data)
        }
    }

    /// Splits an MT-32 chase application: shorts pack for the pacer (the
    /// backend releases them strictly after its diff); everything else
    /// (drum flags + defensive others) stays immediate. Ports collapse:
    /// MT32Backend is single-port and MIDIPlayerEngine only ever emits port 0 for it.
    /// Channels (as `channel << 8 | controller`) for which the song itself
    /// sent CC7 or CC10 before `tick`. On MT-32 those two controllers write
    /// the part's patch-temp output level / panpot, so the chase must not
    /// invent them: the seek chaser describes untouched channels with the
    /// GM defaults (100 / 64), and replaying those would overwrite the
    /// levels and pans the song's own setup SysEx established — a cold
    /// start never sends them.
    static func explicitMT32LevelControllers(
        events: [MergedEvent], beforeTick tick: UInt32
    ) -> Set<UInt16> {
        var found = Set<UInt16>()
        for merged in events {
            let event = merged.event
            if event.tick >= tick { break }
            guard event.kind == .controlChange,
                event.data1 == 7 || event.data1 == 10
            else { continue }
            found.insert(UInt16(event.channel) << 8 | UInt16(event.data1))
        }
        return found
    }

    /// Controllers the MT-32 ignores (the old chase pruned them too): their
    /// loop-end value may differ without affecting the device.
    private static let mt32IgnoredControllers: Set<Int> = {
        var set: Set<Int> = [66, 67, 69, 91, 93, 94]
        for cc in 71...78 { set.insert(cc) }
        return set
    }()

    /// Mirrors `isPreloadedSetupDT1` for a logged DT1 (device + padded address).
    static func isPreloadedSetupLogEntry(device: UInt8, address: UInt32) -> Bool {
        let high = UInt8(truncatingIfNeeded: address >> 16)
        switch high {
        case 0x20: return false  // display: handled (cosmetic) by the caller
        case 0x03, 0x04, 0x05, 0x08, 0x10, 0x7F: return true
        case 0x00, 0x01, 0x02: return device < 0x10
        default: return false
        }
    }

    /// Load-time proof that an MT-32 loop folds without any memory work.
    /// Returns nil (= keep the full reset + diff + chase + freeze path,
    /// untouched) unless EVERYTHING holds:
    /// - one port, and loop-start/loop-end states both known;
    /// - no SysEx in the loop body except LCD text and the tick-0 setup that
    ///   rides the preload (those bytes persist on the device across folds);
    /// - every program/selection, bank, RPN/bend-range, port-level state and
    ///   all non-listed controllers identical at loop ENTRY (state after the
    ///   start tick's own events, which replay every pass) and loop end —
    ///   a different program would reload timbre-temp, so it stays on the
    ///   full path;
    /// - sustain/sostenuto up at both ends (pedals are parked by the fold);
    /// - CC7/CC10 that differ were set explicitly by the loop entry (the
    ///   untouched GM default is deliberately never invented on MT-32).
    /// What may differ — CC1/7/10/11 and pitch bend — is returned as the
    /// loop-entry values to send as ordinary shorts.
    static func mt32CleanFoldPlan(
        entry start: ChaseTargetState?, end: ChaseTargetState?, segment: PreparedSegment,
        segmentPosition: Int, pacingLog: [KeyframeIndex.PacingLogEntry]
    ) -> (needsPreload: Bool, events: [CompatEvent])? {
        guard let start, let end, start.ports.count == 1, end.ports.count == 1 else {
            return nil
        }
        let loop = segment.loop
        guard loop.enabled else { return nil }
        // 1. SysEx in the loop body.
        var firstNoteTick = UInt32.max
        for merged in segment.events where merged.event.kind == .noteOn {
            firstNoteTick = merged.event.tick
            break
        }
        var bodySysEx = 0
        for merged in segment.events {
            let tick = merged.event.tick
            if tick >= loop.endTick { break }
            if tick >= loop.startTick, merged.event.kind == .sysEx { bodySysEx += 1 }
        }
        var accounted = 0
        var needsPreload = false
        for entry in pacingLog where entry.tick >= loop.startTick && entry.tick < loop.endTick {
            accounted += 1
            if MT32ShadowMemory.isDisplayAddress(entry.address) { continue }
            guard segmentPosition == 0, entry.tick <= firstNoteTick,
                isPreloadedSetupLogEntry(device: entry.device, address: entry.address)
            else { return nil }
            needsPreload = true
        }
        guard accounted == bodySysEx else { return nil }  // unlogged SysEx in body
        // 2. Port-level state (assignment, master volume, effects, ...).
        var startPort = start.ports[0]
        var endPort = end.ports[0]
        startPort.channels = []
        endPort.channels = []
        endPort.diagnosedCaps = startPort.diagnosedCaps
        guard startPort == endPort else { return nil }
        // 3. Per channel.
        let explicitLevels = explicitMT32LevelControllers(
            events: segment.events, beforeTick: loop.startTick + 1
        )
        var events: [CompatEvent] = []
        for channel in 0..<16 {
            let a = start.ports[0].channels[channel]
            var b = end.ports[0].channels[channel]
            for pedal in [64, 66, 69] {
                guard a.controllers[pedal] < 64, b.controllers[pedal] < 64 else { return nil }
                b.controllers[pedal] = a.controllers[pedal]
            }
            for cc in mt32IgnoredControllers { b.controllers[cc] = a.controllers[cc] }
            var changed: [(controller: UInt8, value: UInt8)] = []
            for cc in [1, 7, 10, 11] where a.controllers[cc] != b.controllers[cc] {
                if cc == 7 || cc == 10 {
                    let key = UInt16(channel) << 8 | UInt16(cc)
                    guard explicitLevels.contains(key) else { return nil }
                }
                changed.append((UInt8(cc), a.controllers[cc]))
                b.controllers[cc] = a.controllers[cc]
            }
            let bendChanged = a.pitchBend != b.pitchBend
            b.pitchBend = a.pitchBend
            b.lastFallback = a.lastFallback
            guard a == b else { return nil }
            for item in changed {
                events.append(
                    CompatEvent(
                        port: 0, channel: UInt8(channel),
                        event: .controlChange(controller: item.controller, value: item.value)
                    ))
            }
            if bendChanged {
                events.append(
                    CompatEvent(
                        port: 0, channel: UInt8(channel), event: .pitchBend(value: a.pitchBend)
                    ))
            }
        }
        return (needsPreload, events)
    }

    static func splitMT32Chase(
        _ events: [CompatEvent], explicitLevels: Set<UInt16>
    ) -> (immediate: [CompatEvent], chase: [MT32ChaseShort]) {
        var immediate: [CompatEvent] = []
        var chase: [MT32ChaseShort] = []
        for event in events {
            switch event.event {
            case .controlChange(let controller, let value):
                if controller == 7 || controller == 10 {
                    let key = UInt16(event.channel) << 8 | UInt16(controller)
                    let isDefault = controller == 7 ? value == 100 : value == 64
                    // Untouched default: leave the setup-written level/pan.
                    if isDefault, !explicitLevels.contains(key) { continue }
                }
                chase.append(
                    MT32ChaseShort(status: 0xB0 | event.channel, data1: controller, data2: value)
                )
            case .programChange(let program):
                chase.append(
                    MT32ChaseShort(status: 0xC0 | event.channel, data1: program, data2: 0)
                )
            case .pitchBend(let value):
                chase.append(
                    MT32ChaseShort(
                        status: 0xE0 | event.channel, data1: UInt8(value & 0x7F),
                        data2: UInt8((value >> 7) & 0x7F)
                    ))
            case .channelPressure(let pressure):
                chase.append(
                    MT32ChaseShort(status: 0xD0 | event.channel, data1: pressure, data2: 0)
                )
            case .polyPressure(let note, let pressure):
                chase.append(
                    MT32ChaseShort(status: 0xA0 | event.channel, data1: note, data2: pressure)
                )
            default:
                immediate.append(event)
            }
        }
        return (immediate, chase)
    }
}
