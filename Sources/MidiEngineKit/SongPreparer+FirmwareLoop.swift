// SPDX-License-Identifier: GPL-3.0-or-later
import MidiCompat
import MidiEngineCore
import MidiSequencer

extension SongPreparer {
    /// SC accepts the original port numbers (the factory rejects folded ports).
    /// Build the wire delta off the render thread, never the generic full chase.
    static func firmwareLoopRestore(
        start: ChaseTargetState, index: KeyframeIndex, base: CompatEngine,
        events: [MergedEvent], loop: LoopRange, arena: PayloadArena, setup: Set<UInt32>
    ) -> (events: [CompatEvent], reset: Bool) {
        // The optional end snapshot may not have fit the keyframe budget.
        let end = index.loopEndState ?? StateChaser.computeTargetState(
            atTick: loop.endTick, events: events, keyframes: index,
            routing: PortRouting.build(
                sourcePortCount: start.ports.count, sourceStandards: start.ports.map(\.activeStandard),
                backends: [start.ports.count], policy: .drop), arena: arena, baseEngine: base)
        guard let packets = firmwarePackets(events, loop: loop, arena: arena, setup: setup) else {
            let prefix = firmwarePrefix(events, loop: loop, setup: setup)
            let hasReset = prefix.contains { item in
                guard case .sysEx(let handle) = item.event else { return false }
                return ResetMarker.classify(arena[handle.slice]) != nil
            }
            return (prefix, !hasReset)
        }
        var result = packets.events
        // Only writes before the first attack supersede a restore. A PC consumes
        // the pending bank, so a later bank change cannot supersede that bank.
        let first = events.firstIndex { $0.event.tick >= loop.startTick } ?? events.endIndex
        let replay = events[first...].prefix { $0.event.tick == loop.startTick && $0.event.kind != .noteOn }
        for p in start.ports.indices {
            let port = UInt8(p)
            if replay.contains(where: { item in
                let event = item.event
                guard event.port == port, event.kind == .sysEx, let slice = event.payloadSlice,
                    !setup.contains(slice.offset) else { return false }
                return ResetMarker.classify(arena[slice]) != nil
            }) { continue }
            for c in 0..<16 {
                let channel = UInt8(c)
                let target = start.ports[p].channels[c]
                let live = end.ports[p].channels[c]
                var writes = Set<UInt8>()
                var pc = false, bend = false, pressure = false
                for item in replay where item.event.port == port && item.event.channel == channel {
                    switch item.event.kind {
                    case .controlChange:
                        let cc = item.event.data1
                        if !pc || (cc != 0 && cc != 32) { writes.insert(cc) }
                    case .programChange: pc = true
                    case .pitchBend: bend = true
                    case .channelPressure: pressure = true
                    default: break
                    }
                }
                func emit(_ event: BackendEvent) {
                    result.append(CompatEvent(port: port, channel: channel, event: event))
                }
                func cc(_ controller: UInt8, _ value: UInt8) {
                    emit(.controlChange(controller: controller, value: value))
                }
                func voice(_ state: ChannelState) -> (UInt8, UInt8, UInt8) {
                    if case .native(let msb, let lsb, let program) = state.selection {
                        return (msb ?? 0, lsb ?? 0, program)
                    }
                    return (0, 0, 0)
                }
                var msb = live.bankMSB ?? 0, lsb = live.bankLSB ?? 0
                let active = voice(target)
                if !pc && active != voice(live) {
                    if msb != active.0 { cc(0, active.0); msb = active.0 }
                    if lsb != active.1 { cc(32, active.1); lsb = active.1 }
                    emit(.programChange(active.2))
                }
                if !writes.contains(0), msb != (target.bankMSB ?? 0) { cc(0, target.bankMSB ?? 0) }
                if !writes.contains(32), lsb != (target.bankLSB ?? 0) { cc(32, target.bankLSB ?? 0) }
                for n in 1..<120 where !writes.contains(UInt8(n)) {
                    switch n {
                    case 6, 32, 38, 84, 96...101: continue // selectors, data entry and one-shot commands
                    default: break
                    }
                    // performFold parks native sustain before it applies this delta.
                    let value = n == 64 && live.controllers[n] >= 64 ? 0 : live.controllers[n]
                    if (91...94).contains(n) {
                        let key = (p * 16 + c) * 128 + n
                        if packets.partSends.contains(key) { continue }
                        let bit: UInt8 = 1 << (n - 91)
                        if target.firmwareSendCCs & bit != 0 && live.firmwareSendCCs & bit == 0 {
                            cc(UInt8(n), target.controllers[n]); continue
                        }
                    }
                    if target.controllers[n] != value { cc(UInt8(n), target.controllers[n]) }
                }
                var selectorChanged = target.selectorMode != live.selectorMode
                func rpn(_ number: UInt8, _ a: UInt8, _ b: UInt8? = nil) {
                    cc(101, 0); cc(100, number); cc(6, a)
                    if let b { cc(38, b) }
                    selectorChanged = true
                }
                if target.bendRangeSemitones != live.bendRangeSemitones || target.bendRangeCents != live.bendRangeCents {
                    rpn(0, target.bendRangeSemitones, target.bendRangeCents)
                }
                if target.fineTuning14 != live.fineTuning14 {
                    rpn(1, UInt8(target.fineTuning14 >> 7), UInt8(target.fineTuning14 & 127))
                }
                if target.coarseTuning != live.coarseTuning { rpn(2, UInt8(Int(target.coarseTuning) + 64)) }
                if target.modDepthSemitones != live.modDepthSemitones || target.modDepthCents != live.modDepthCents {
                    rpn(5, target.modDepthSemitones, target.modDepthCents)
                }
                switch target.selectorMode {
                case .none:
                    if selectorChanged { cc(101, 127); cc(100, 127) }
                case .rpn:
                    if selectorChanged || target.rpnMSB != live.rpnMSB || target.rpnLSB != live.rpnLSB {
                        cc(101, target.rpnMSB); cc(100, target.rpnLSB)
                    }
                case .nrpn:
                    if selectorChanged || target.nrpnMSB != live.nrpnMSB || target.nrpnLSB != live.nrpnLSB {
                        cc(99, target.nrpnMSB); cc(98, target.nrpnLSB)
                    }
                }
                if !bend && target.pitchBend != live.pitchBend { emit(.pitchBend(value: target.pitchBend)) }
                if !pressure && target.channelPressure != live.channelPressure { emit(.channelPressure(target.channelPressure)) }
            }
        }
        return (result, false)
    }

    /// A device reset erases all settings. Reconstruct them in source order,
    /// including preloaded packets (but not the live loop-start tick twice).
    private static func firmwarePrefix(
        _ events: [MergedEvent], loop: LoopRange, setup: Set<UInt32>
    ) -> [CompatEvent] {
        var result: [CompatEvent] = []
        for item in events {
            let e = item.event
            if e.tick >= loop.startTick && !(e.payloadSlice.map { setup.contains($0.offset) } ?? false) {
                if e.kind == .meta { continue }
                break
            }
            let event: BackendEvent
            switch e.kind {
            case .controlChange: event = .controlChange(controller: e.data1, value: e.data2)
            case .programChange: event = .programChange(e.data1)
            case .pitchBend: event = .pitchBend(value: UInt16(e.data1) | UInt16(e.data2) << 7)
            case .channelPressure: event = .channelPressure(e.data1)
            case .polyPressure: event = .polyPressure(note: e.data1, pressure: e.data2)
            case .sysEx:
                guard let slice = e.payloadSlice else { continue }
                event = .sysEx(SysExHandle(slice: slice))
            case .noteOn, .noteOff, .meta, .escape: continue
            }
            result.append(CompatEvent(port: e.port, channel: e.channel, event: event))
        }
        return result
    }

    /// Recover the last original packet for each changed GS address, including
    /// overlapping blocks. Preloaded packets never replay, even at tick zero.
    private static func firmwarePackets(
        _ events: [MergedEvent], loop: LoopRange, arena: PayloadArena, setup: Set<UInt32>
    ) -> (events: [CompatEvent], partSends: Set<Int>)? {
        struct Address: Hashable { let port: UInt8; let device: UInt8; let offset: Int }
        typealias Write = (index: Int, value: UInt8)
        var before: [Address: Write] = [:], body: [Address: Write] = [:]
        var replay = Set<Address>(), replayReset = Set<UInt8>()
        var overwritten = Set<Int>(), nrpn = Set<Int>()
        var sendAddresses: [Int: Address] = [:]
        var ccWrites: [Int: Int] = [:], bodyCC = Set<Int>()
        var attacked = false
        for (i, item) in events.enumerated() {
            let e = item.event
            if e.tick >= loop.endTick { break }
            let prefix = e.tick < loop.startTick
            if !prefix && e.kind == .noteOn { attacked = true }
            let immediate = e.tick == loop.startTick && !attacked
            if e.kind == .controlChange {
                let channel = Int(e.port) * 16 + Int(e.channel)
                switch e.data1 {
                case 98, 99: nrpn.insert(channel)
                case 100, 101, 121: nrpn.remove(channel)
                case 6, 38, 96, 97:
                    if !prefix && nrpn.contains(channel) && !replayReset.contains(e.port) { return nil }
                default: break
                }
            }
            if e.kind == .controlChange && (91...94).contains(e.data1) {
                let key = (Int(e.port) * 16 + Int(e.channel)) * 128 + Int(e.data1)
                if prefix { ccWrites[key] = i } else { bodyCC.insert(key) }
            }
            guard e.kind == .sysEx, let slice = e.payloadSlice else { continue }
            let bytes = arena[slice]
            let pre = prefix || setup.contains(slice.offset)
            if ResetMarker.classify(bytes) != nil {
                if pre {
                    before = before.filter { $0.key.port != e.port }
                } else if immediate { replayReset.insert(e.port) }
                else if !replayReset.contains(e.port) { return nil }
                continue
            }
            let b = bytes.startIndex
            let address: Int, data: ArraySlice<UInt8>
            if bytes.count >= 11 && ResetMarker.isGSSysEx(bytes) {
                address = Int(bytes[b + 5]) * 16384 + Int(bytes[b + 6]) * 128 + Int(bytes[b + 7])
                data = bytes.dropFirst(8).dropLast(2)
            } else if bytes.count >= 7 && bytes[b + 1] == 0x7F && bytes[b + 3] == 4 {
                address = 0x400000 + Int(bytes[b + 4]) * 128
                data = bytes.dropFirst(5).dropLast()
            } else { continue }
            for (offset, value) in data.enumerated() {
                let a = Address(port: e.port, device: bytes[b + 2], offset: address + offset)
                if pre {
                    if let old = before[a] { overwritten.insert(old.index) }
                    before[a] = (i, value)
                } else {
                    body[a] = (i, value)
                    if immediate { replay.insert(a) }
                }
                if a.offset >> 11 == 0x401 {
                    let part = (a.offset >> 7) & 15
                    let channel = part == 0 ? 9 : (part <= 9 ? part - 1 : part)
                    let cc: Int
                    switch a.offset & 127 {
                    case 0x21: cc = 93
                    case 0x22: cc = 91
                    case 0x2C: cc = 94
                    default: continue
                    }
                    sendAddresses[(Int(e.port) * 16 + channel) * 128 + cc] = a
                }
            }
        }
        // No original value to replay: only a real reset can recover the ROM default.
        for a in body.keys where before[a] == nil && !replay.contains(a) && !replayReset.contains(a.port) {
            return nil
        }
        var chosen = Set<Int>(), sends = Set<Int>()
        for (key, address) in sendAddresses {
            guard let write = before[address] else { continue }
            if let cc = ccWrites[key], cc > write.index {
                overwritten.insert(write.index)
                before[address] = nil
                continue
            }
            sends.insert(key)
            if bodyCC.contains(key), !replay.contains(address), !replayReset.contains(address.port) {
                chosen.insert(write.index)
            }
        }
        for (a, write) in before where !replay.contains(a) && !replayReset.contains(a.port) {
            if let last = body[a] {
                if last.value != write.value { chosen.insert(write.index) }
            }
        }
        // A whole original DT1 could overwrite a later, narrower prefix write.
        guard chosen.isDisjoint(with: overwritten) else { return nil }
        let packets = chosen.sorted().compactMap { i -> CompatEvent? in
            let event = events[i].event
            guard let slice = event.payloadSlice else { return nil }
            return CompatEvent(port: event.port, channel: 0, event: .sysEx(SysExHandle(slice: slice)))
        }
        return (packets, sends)
    }
}
