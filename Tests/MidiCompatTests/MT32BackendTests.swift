// SPDX-License-Identifier: GPL-3.0-or-later
// E23: MT-32 backend acceptance (§7.2 item 3, §9.2).
//
// Part 1: ROM discovery, shadow images + differ, SysEx pacer — all without
// any copyrighted ROM bytes (BYOR: identification is exercised against
// garbage/empty inputs; valid-ROM paths guard-skip when absent).

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

// MARK: - Shared helpers

/// Minimal DT1 framer for feeding the differ/pacer (device + address + data).
private func mt32DT1(device: UInt8, address: UInt32, data: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [
        0xF0, 0x41, device, 0x16, 0x12, UInt8((address >> 16) & 0xFF),
        UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF),
    ]
    out.append(contentsOf: data)
    out.append(SysExDecoder.rolandChecksum(of: out[5...]))
    out.append(0xF7)
    return out
}

private struct MT32ParsedDT1 {
    var device: UInt8
    var address: UInt32
    var data: [UInt8]
}

/// Strict DT1 parser for asserting differ/pacer output (framing + checksum).
private func mt32Parse(_ bytes: [UInt8]) -> MT32ParsedDT1? {
    guard
        bytes.count >= 10, bytes[0] == 0xF0, bytes[1] == 0x41,
        bytes[3] == 0x16, bytes[4] == 0x12, bytes.last == 0xF7
    else { return nil }
    let address = UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
    let data = Array(bytes[8..<(bytes.count - 2)])
    guard SysExDecoder.rolandChecksum(of: bytes[5..<(bytes.count - 2)]) == bytes[bytes.count - 2]
    else { return nil }
    return MT32ParsedDT1(device: bytes[2], address: address, data: data)
}

private func mt32MakeWrite(
    address: UInt32, device: UInt8 = 0x10, data: [UInt8]
) -> MT32TargetWrite {
    MT32TargetWrite(device: device, address: address, data: data)
}

/// Drives a differ to completion, collecting emitted messages.
private func mt32RunDiff(
    live: MT32ShadowMemory, writes: [MT32TargetWrite], maxSteps: Int = 10_000
) -> (messages: [[UInt8]], steps: Int) {
    var differ = MT32ShadowDiffer()
    differ.begin(writes: writes)
    var messages: [[UInt8]] = []
    var steps = 0
    while steps < maxSteps {
        steps += 1
        let done = differ.step(live: live) { bytes in
            messages.append(Array(bytes))
            return true
        }
        if done { break }
    }
    return (messages, steps)
}

@Suite(.serialized) struct MT32ROMManagerTests {
    @Test func machineIDsAndFamilies() {
        let ids = MT32ROMManager.machineIDs()
        print("E23 machines=\(ids)")
        // Pinned to libmt32emu 2.8.6: ROM handling must be re-verified
        // loudly on library upgrades, never silently drift.
        #expect(
            ids.sorted() == [
                "cm32l_1_00", "cm32l_1_02", "cm32ln_1_00", "mt32_1_04",
                "mt32_1_05", "mt32_1_06", "mt32_1_07", "mt32_2_03", "mt32_2_04",
                "mt32_2_06", "mt32_2_07", "mt32_bluer",
            ])
        for id in ids {
            let family = MT32ROMManager.family(forMachineID: id)
            if id.hasPrefix("cm32l") {
                #expect(family == .cm32l)
            } else if id.hasPrefix("mt32_2") {
                #expect(family == .mt32New)
            } else {
                #expect(family == .mt32Old)
            }
        }
        #expect(MT32ROMManager.family(forMachineID: "wat") == .unknown)
    }

    @Test func scanHandlesEmptyAndGarbage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "e23-rom-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Empty dir: nothing found, no crash.
        var scan = MT32ROMManager.scan(directory: dir)
        #expect(scan.complete.isEmpty && scan.incomplete.isEmpty && scan.invalid.isEmpty)
        #expect(MT32ROMManager.bestSet(in: dir) == nil)
        // Garbage files: reported invalid, never identified.
        try Data("not-a-rom-at-all".utf8).write(to: dir.appendingPathComponent("a.bin"))
        try Data(repeating: 0xFF, count: 65536).write(
            to: dir.appendingPathComponent("b.rom")
        )
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("subdir"), withIntermediateDirectories: true
        )
        scan = MT32ROMManager.scan(directory: dir)
        print("E23 invalid=\(scan.invalid)")
        #expect(scan.complete.isEmpty && scan.incomplete.isEmpty)
        #expect(scan.invalid.count == 2)  // subdir skipped, files flagged
        #expect(MT32ROMManager.bestSet(in: dir) == nil)
        // Missing directory: empty result, no throw.
        let missing = dir.appendingPathComponent("nope")
        #expect(MT32ROMManager.scan(directory: missing).complete.isEmpty)
    }

    @Test func realROMsIfPresent() throws {
        // BYOR guard-skip: only runs where the user actually has ROMs.
        let candidates = [
            ProcessInfo.processInfo.environment["MIDI_PLAYER_MT32_ROM"].map {
                URL(fileURLWithPath: $0)
            }
        ].compactMap { $0 }
        guard let dir = candidates.first else {
            print("E23 no MIDI_PLAYER_MT32_ROM set; skipping real-ROM assertions")
            return
        }
        let scan = MT32ROMManager.scan(directory: dir)
        print(
            "E23 complete=\(scan.complete.map(\.machineID)) incomplete=\(scan.incomplete.map(\.machineID)) invalid=\(scan.invalid)"
        )
        guard let best = scan.complete.first else {
            print("E23 no complete set in \(dir.path); skipping")
            return
        }
        #expect(!best.controlSHA1.isEmpty && !best.pcmSHA1.isEmpty)
        #expect(!best.controlDescription.isEmpty && !best.pcmDescription.isEmpty)
        // Priority order holds across the complete list.
        let ranks = scan.complete.map {
            ["cm32l": 0, "mt32New": 1, "mt32Old": 2, "unknown": 3][$0.family.rawValue]!
        }
        #expect(ranks == ranks.sorted())
    }
}

@Suite(.serialized) struct MT32ShadowMemoryTests {
    @Test func addressNormalizationRoundtrips() {
        // Padded -> linear -> padded is the identity (lib macro parity).
        for padded: UInt32 in [
            0x030000, 0x03007F, 0x040000, 0x050000, 0x080000, 0x100000,
            0x100016, 0x200000, 0x7F0000, 0x000000, 0x010203,
        ] {
            let linear = MT32ShadowMemory.linearAddress(padded)
            #expect(MT32ShadowMemory.paddedAddress(linear) == padded)
        }
        // Spot values against the macro definitions.
        #expect(MT32ShadowMemory.linearAddress(0x030000) == 0x0C000)
        #expect(MT32ShadowMemory.linearAddress(0x100000) == 0x40000)
        #expect(MT32ShadowMemory.isResetAddress(0x7F0000))
        #expect(MT32ShadowMemory.isResetAddress(0x7F1234))  // lib checks first byte
        #expect(!MT32ShadowMemory.isResetAddress(0x030000))
        #expect(MT32ShadowMemory.isDisplayAddress(0x200000))
        #expect(MT32ShadowMemory.isDisplayAddress(0x200013))
        #expect(!MT32ShadowMemory.isDisplayAddress(0x100000))
    }

    @Test func recordLookupResetAndSticky() {
        var shadow = MT32ShadowMemory()
        #expect(shadow.isEmpty)
        // Global writes tracked at normalized addresses.
        shadow.noteSent(address: 0x030000, device: 0x10, bytes: [1, 2, 3])
        let base = MT32ShadowMemory.linearAddress(0x030000)
        #expect(shadow.image.value(atLinear: base) == 1)
        #expect(shadow.image.value(atLinear: base + 2) == 3)
        #expect(shadow.image.value(atLinear: base + 3) == nil)
        #expect(!shadow.isEmpty)
        // Display writes pass through untracked.
        shadow.noteSent(address: 0x200000, device: 0x10, bytes: [65, 66])
        #expect(shadow.image.value(atLinear: MT32ShadowMemory.linearAddress(0x200000)) == nil)
        // Channel-specific writes set the sticky (untrackable target).
        shadow.noteSent(address: 0x030000, device: 0x05, bytes: [9])
        #expect(shadow.channelSpecificSticky)
        #expect(shadow.image.value(atLinear: base) == 1)  // untouched
        // Reset clears everything, sticky included.
        shadow.noteSent(address: 0x7F0000, device: 0x10, bytes: [0x01])
        #expect(shadow.isEmpty)
        #expect(shadow.image.value(atLinear: base) == nil)
        #expect(!shadow.channelSpecificSticky)
    }

    @Test func overflowFlagsInsteadOfGrowing() {
        var shadow = MT32ShadowMemory()
        // 300 disjoint single bytes (valid 7-bit-padded, distinct linears)
        // exhaust the 256-segment table.
        for i in 0..<300 {
            let step = i * 2  // gap 1: disjoint, never abutting/coalescing
            let padded = UInt32(0x030000 + (step / 128) * 0x100 + (step % 128))
            shadow.noteSent(
                address: padded, device: 0x10, bytes: [UInt8(i & 0xFF)]
            )
        }
        #expect(shadow.image.overflowed)
        #expect(shadow.image.segmentCount <= MT32MemoryImage.maxSegments)
    }

    @Test func diffEmitsMinimalValidDT1s() {
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x100000, device: 0x10, bytes: [10, 20, 30, 40])
        // Target: first two bytes identical, last two changed + 2 new.
        let writes = [mt32MakeWrite(address: 0x100000, data: [10, 20, 99, 98, 97, 96])]
        let (messages, _) = mt32RunDiff(live: live, writes: writes)
        // Exactly one run ([99, 98, 97, 96] at +2), valid framing+checksum.
        #expect(messages.count == 1)
        let parsed = mt32Parse(messages[0])
        #expect(parsed != nil)
        #expect(parsed?.device == 0x10)
        #expect(parsed?.address == 0x100002)
        #expect(parsed?.data == [99, 98, 97, 96])
    }

    @Test func identicalStateEmitsNothing() {
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x030000, device: 0x10, bytes: [1, 2, 3])
        live.noteSent(address: 0x100000, device: 0x10, bytes: [4, 5])
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [1, 2, 3]),
            mt32MakeWrite(address: 0x100000, data: [4, 5]),
        ]
        let (messages, _) = mt32RunDiff(live: live, writes: writes)
        #expect(messages.isEmpty)  // §6.4: no-diff folds play straight through
    }

    @Test func resetInTargetResetsThenResends() {
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x030000, device: 0x10, bytes: [1, 2, 3])
        // Target history: stale write, reset, then fresh setup.
        let writes = [
            mt32MakeWrite(address: 0x050000, data: [9, 9]),
            mt32MakeWrite(address: 0x7F0000, data: [0x01]),
            mt32MakeWrite(address: 0x100000, data: [7, 7]),
        ]
        let (messages, _) = mt32RunDiff(live: live, writes: writes)
        #expect(messages.count == 2)
        let first = mt32Parse(messages[0])
        let second = mt32Parse(messages[1])
        #expect(first?.address == 0x7F0000)  // reset leads
        #expect(second?.address == 0x100000 && second?.data == [7, 7])
        // Pre-reset history is NOT resent (wiped by the reset).
        #expect(!messages.contains { mt32Parse($0)?.address == 0x050000 })
    }

    @Test func sameTargetDifferentPriorsDiffer() {
        let writes = [mt32MakeWrite(address: 0x100000, data: [1, 2, 3, 4])]
        // Prior A: empty → full upload.
        let (messagesA, _) = mt32RunDiff(live: MT32ShadowMemory(), writes: writes)
        #expect(messagesA.count == 1)
        #expect(mt32Parse(messagesA[0])?.data == [1, 2, 3, 4])
        // Prior B: first half already live → only the rest.
        var liveB = MT32ShadowMemory()
        liveB.noteSent(address: 0x100000, device: 0x10, bytes: [1, 2])
        let (messagesB, _) = mt32RunDiff(live: liveB, writes: writes)
        #expect(messagesB.count == 1)
        #expect(mt32Parse(messagesB[0])?.address == 0x100002)
        #expect(mt32Parse(messagesB[0])?.data == [3, 4])
    }

    @Test func coalescedLiveCoveredBySplitTargetEmitsNothing() {
        // Regression (seek replayed all 135 SysEx every time): live holds one
        // coalesced run, the target describes the same bytes as two abutting
        // writes (higher address first). Identical memory must not reset.
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x100000, device: 0x10, bytes: [1, 2, 3, 4])
        let writes = [
            mt32MakeWrite(address: 0x100002, data: [3, 4]),
            mt32MakeWrite(address: 0x100000, data: [1, 2]),
        ]
        let (messages, _) = mt32RunDiff(live: live, writes: writes)
        #expect(messages.isEmpty)
        // A real difference inside the split target is still patched, no reset.
        let changed = [
            mt32MakeWrite(address: 0x100002, data: [3, 9]),
            mt32MakeWrite(address: 0x100000, data: [1, 2]),
        ]
        let (patched, _) = mt32RunDiff(live: live, writes: changed)
        #expect(patched.count == 1)
        #expect(mt32Parse(patched[0])?.address == 0x100003)
        #expect(mt32Parse(patched[0])?.data == [9])
    }

    @Test func liveSegmentNotFullyCoveredStillResets() {
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x100000, device: 0x10, bytes: [1, 2, 3, 4])
        // Target covers only the first two bytes → live byte 2..3 has no
        // target value, only a reset can restore them.
        let (messages, _) = mt32RunDiff(
            live: live, writes: [mt32MakeWrite(address: 0x100000, data: [1, 2])])
        #expect(mt32Parse(messages.first ?? [])?.address == 0x7F0000)
    }

    @Test func midiShortsInvalidateSetupImageAndForceResend() {
        // Program Change / CC7 / CC10 change patch-temp behind the SysEx image.
        // The diff must re-send the setup values instead of trusting the image.
        let setup = [UInt8](repeating: 0x11, count: 16)
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x030000, device: 0x10, bytes: setup)  // part 1 patch temp
        let target = [mt32MakeWrite(address: 0x030000, data: setup)]
        #expect(mt32RunDiff(live: live, writes: target).messages.isEmpty)

        live.noteShort(status: 0xC1, data1: 5)  // PC on channel 2 → part 1
        let (afterPC, _) = mt32RunDiff(live: live, writes: target)
        #expect(afterPC.first.flatMap(mt32Parse)?.address != 0x7F0000)
        #expect(afterPC.contains { mt32Parse($0)?.address == 0x030000 })
        // Once re-sent the byte is clean again.
        var resent = live
        for m in afterPC {
            if let p = mt32Parse(m) {
                resent.noteSent(address: p.address, device: p.device, bytes: p.data)
            }
        }
        #expect(mt32RunDiff(live: resent, writes: target).messages.isEmpty)

        var vol = MT32ShadowMemory()
        vol.noteSent(address: 0x030000, device: 0x10, bytes: setup)
        vol.noteShort(status: 0xB1, data1: 7)  // CC7 → outputLevel (patch byte 8)
        let (afterVol, _) = mt32RunDiff(live: vol, writes: target)
        #expect(afterVol.contains { mt32Parse($0)?.address == 0x030008 })
    }

    @Test func midiDirtyByteWithoutTargetValueForcesReset() {
        // The target never wrote the patch byte the song's CC10 changed:
        // only All-Parameters-Reset restores the default.
        var live = MT32ShadowMemory()
        live.noteShort(status: 0xB2, data1: 10)  // channel 3 → part 2 panpot
        let (messages, _) = mt32RunDiff(
            live: live, writes: [mt32MakeWrite(address: 0x100000, data: [1])])
        #expect(mt32Parse(messages.first ?? [])?.address == 0x7F0000)
        // A reset clears the dirty state.
        var clean = live
        clean.resetToDefaults()
        #expect(mt32RunDiff(live: clean, writes: []).messages.isEmpty)
    }

    @Test func liveBeyondTargetForcesReset() {
        // Live touched an address the target never mentions: only a reset
        // can restore defaults there (no "unsend" exists).
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x050000, device: 0x10, bytes: [1])
        let writes = [mt32MakeWrite(address: 0x100000, data: [2])]
        let (messages, _) = mt32RunDiff(live: live, writes: writes)
        #expect(messages.count == 2)
        #expect(mt32Parse(messages[0])?.address == 0x7F0000)
        #expect(mt32Parse(messages[1])?.address == 0x100000)
    }

    @Test func emptyTargetResetsDirtyLive() {
        var live = MT32ShadowMemory()
        live.noteSent(address: 0x100000, device: 0x10, bytes: [1])
        let (messages, _) = mt32RunDiff(live: live, writes: [])
        #expect(messages.count == 1)
        #expect(mt32Parse(messages[0])?.address == 0x7F0000)
        // …but stays silent on an already-default device.
        let (quiet, _) = mt32RunDiff(live: MT32ShadowMemory(), writes: [])
        #expect(quiet.isEmpty)
    }

    @Test func channelSpecificFallsBackToRawReplay() {
        let writes = [
            mt32MakeWrite(address: 0x030000, device: 0x10, data: [1, 2]),
            mt32MakeWrite(address: 0x000010, device: 0x05, data: [3, 4]),
        ]
        let (messages, _) = mt32RunDiff(live: MT32ShadowMemory(), writes: writes)
        // Channel-specific forces reset + raw replay: reset leads, then the
        // original writes in order with devices preserved.
        #expect(messages.count == 3)
        #expect(mt32Parse(messages[0])?.address == 0x7F0000)
        #expect(mt32Parse(messages[1])?.device == 0x10)
        #expect(mt32Parse(messages[1])?.data == [1, 2])
        #expect(mt32Parse(messages[2])?.device == 0x05)
        #expect(mt32Parse(messages[2])?.address == 0x000010)
        #expect(mt32Parse(messages[2])?.data == [3, 4])
    }

    @Test func diffRespectsPerStepBudgets() {
        // 2500 writes: scan takes ceil(2500/1024) = 3 steps; streaming
        // spreads hundreds of runs over many more (16 msgs/step max).
        // Addresses cycle valid regions (03/04/05) so most writes stick.
        var writes: [MT32TargetWrite] = []
        for i in 0..<2500 {
            let region = UInt32(0x03 + (i % 3)) << 16
            let offset = UInt32((i / 3) * 8)
            writes.append(
                mt32MakeWrite(
                    address: region | (offset & 0x7F7F),
                    data: [UInt8](repeating: 1, count: 8)
                ))
        }
        var differ = MT32ShadowDiffer()
        differ.begin(writes: writes)
        let live = MT32ShadowMemory()
        var steps = 0
        var maxMsgs = 0
        var done = false
        while !done, steps < 1000 {
            steps += 1
            var msgs = 0
            done = differ.step(live: live) { _ in
                msgs += 1
                return true
            }
            maxMsgs = max(maxMsgs, msgs)
            #expect(msgs <= MT32ShadowDiffer.streamMsgsPerStep)
        }
        #expect(done)
        #expect(steps >= 4)  // streaming really spreads the work
        print("E23 diffSteps=\(steps) maxMsgsPerStep=\(maxMsgs)")
    }

    @Test func overlappingWritesLastWins() {
        // Review repro: overlapping writes must read back the newest
        // (the third write to an address wins over the second).
        var image = MT32MemoryImage()
        image.record(linearAddress: 0x100, bytes: [1, 2, 3, 4])
        image.record(linearAddress: 0x102, bytes: [9, 9])
        #expect(image.value(atLinear: 0x100) == 1)
        #expect(image.value(atLinear: 0x101) == 2)
        #expect(image.value(atLinear: 0x102) == 9)
        #expect(image.value(atLinear: 0x103) == 9)
        image.record(linearAddress: 0x100, bytes: [7, 7, 7, 7])
        #expect(image.value(atLinear: 0x100) == 7)
        #expect(image.value(atLinear: 0x103) == 7)
        // Straddle split: middle overwritten, edges intact.
        var split = MT32MemoryImage()
        split.record(linearAddress: 0, bytes: [UInt8](repeating: 1, count: 16))
        split.record(linearAddress: 4, bytes: [UInt8](repeating: 2, count: 4))
        for address in [0, 1, 2, 3, 8, 9, 15] as [UInt32] {
            #expect(split.value(atLinear: address) == 1)
        }
        for address in [4, 5, 6, 7] as [UInt32] {
            #expect(split.value(atLinear: address) == 2)
        }
    }

    @Test func identicalResendSkipsArena() {
        var image = MT32MemoryImage()
        let bytes = [UInt8](repeating: 5, count: 64)
        image.record(linearAddress: 0x100, bytes: bytes)
        let used = image.usedBytes
        image.record(linearAddress: 0x100, bytes: bytes)  // idempotent live re-send
        image.record(linearAddress: 0x100, bytes: bytes)
        #expect(image.usedBytes == used)
        #expect(image.value(atLinear: 0x13F) == 5)
    }

    @Test func diffEmitsLastOverlappingWrite() {
        // End-to-end version: overlapping target writes diff to the newest.
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [1, 1, 1, 1]),
            mt32MakeWrite(address: 0x030002, data: [2, 2]),
        ]
        let (messages, _) = mt32RunDiff(live: MT32ShadowMemory(), writes: writes)
        // Two segments (abutting but arena-split): newest bytes win in each.
        #expect(messages.count == 2)
        #expect(mt32Parse(messages[0])?.data == [1, 1])
        #expect(mt32Parse(messages[1])?.data == [2, 2])
    }

    @Test func reviewCounterexamplesVerbatim() {
        // Review gap ①, verbatim: partial-head overlap keeps the tail,
        // same-address repeats keep the newest.
        var image = MT32MemoryImage()
        image.record(linearAddress: 100, bytes: [1, 2, 3, 4, 5])
        image.record(linearAddress: 101, bytes: [9])
        let got = ((100 as UInt32)...(104 as UInt32)).map { image.value(atLinear: $0) }
        #expect(got == [1, 9, 3, 4, 5])
        var triple = MT32MemoryImage()
        triple.record(linearAddress: 50, bytes: [1])
        triple.record(linearAddress: 50, bytes: [9])
        triple.record(linearAddress: 50, bytes: [7])
        #expect(triple.value(atLinear: 50) == 7)
    }

    @Test func overlapSpanningManySegments() {
        // One write straddling three disjoint segments wins everywhere.
        var image = MT32MemoryImage()
        image.record(linearAddress: 0, bytes: [1, 1])
        image.record(linearAddress: 10, bytes: [2, 2])
        image.record(linearAddress: 20, bytes: [3, 3])
        image.record(linearAddress: 1, bytes: [UInt8](repeating: 9, count: 21))
        #expect(image.value(atLinear: 0) == 1)
        for address in (1 as UInt32)...(21 as UInt32) {
            #expect(image.value(atLinear: address) == 9)
        }
        // Invariant: segments mutually exclusive and strictly ascending.
        let ranges = image.ranges()
        for i in 1..<ranges.count {
            #expect(ranges[i - 1].start + UInt32(ranges[i - 1].length) <= ranges[i].start)
        }
    }

    @Test func diffEmitsMultiOverlapNewest() {
        // Diff-level: overlapping target writes resolve to newest bytes.
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [1, 1, 1, 1, 1, 1]),
            mt32MakeWrite(address: 0x030002, data: [8, 8, 8, 8]),
        ]
        let (messages, _) = mt32RunDiff(live: MT32ShadowMemory(), writes: writes)
        let parsed = messages.compactMap(mt32Parse)
        #expect(parsed.count == 2)
        #expect(parsed[0].data == [1, 1])
        #expect(parsed[1].data == [8, 8, 8, 8])
    }
}

@Suite(.serialized) struct MT32SysExPacerTests {
    @Test func wireTimingMath() {
        // 10 bytes @ 3125 B/s, 48 kHz: ceil(10 * 15.36) = 154 frames.
        #expect(MT32SysExPacer.transmitFrames(byteCount: 10) == 154)
        #expect(MT32SysExPacer.transmitFrames(byteCount: 1) == 16)
        #expect(MT32SysExPacer.transmitFrames(byteCount: 0) == 0)
        #expect(MT32SysExPacer.gapFrames == 1920)  // 40 ms @ 48 kHz
    }

    @Test func invalidationCancelsQueuedPacketsButNotFirmwareTransmission() {
        var pacer = MT32SysExPacer(waitsForWire: true)
        let upload = mt32DT1(device: 0x10, address: 0x080000, data: .init(repeating: 0, count: 246))
        upload.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        upload.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        #expect(pacer.popDue { _ in } == 1)
        pacer.advance(frames: 128)
        pacer.invalidate()
        let remaining = MT32SysExPacer.transmitFrames(byteCount: 256) + MT32SysExPacer.gapFrames - 128
        #expect(pacer.framesRemaining() == remaining)
        #expect(pacer.isPacing)
        [UInt8(0xC1), 2].withUnsafeBufferPointer { _ = pacer.tryEnqueue($0, acceleratedRestore: true) }
        #expect(pacer.framesUntilNextDue() == remaining)
        pacer.advance(frames: Int(remaining))
        #expect(pacer.popDue { _ in } == 1)
        pacer.advance(frames: Int(MT32SysExPacer.transmitFrames(byteCount: 2)))
        #expect(!pacer.isPacing)
    }

    @Test func readyTimesChainDeterministically() {
        var pacer = MT32SysExPacer()
        let first = [UInt8](repeating: 0xF0, count: 10) + [0xF7]
        let second = [UInt8](repeating: 0x41, count: 20) + [0xF7]
        first.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        // Not due until advanced: nothing pops at t=0 for a fresh second…
        var popped: [[UInt8]] = []
        pacer.advance(frames: 0)
        _ = pacer.popDue { popped.append(Array($0)) }
        #expect(popped.count == 1 && popped[0] == first)  // first is immediate
        second.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        // …while the second waits out wire time + the 40 ms guard gap.
        let expectReady =
            MT32SysExPacer.transmitFrames(byteCount: first.count)
            + MT32SysExPacer.gapFrames
        #expect(pacer.framesRemaining() == expectReady)
        pacer.advance(frames: Int(expectReady - 1))
        popped.removeAll()
        _ = pacer.popDue { popped.append(Array($0)) }
        #expect(popped.isEmpty)
        pacer.advance(frames: 1)
        _ = pacer.popDue { popped.append(Array($0)) }
        #expect(popped == [second])
        #expect(!pacer.isPacing && pacer.framesRemaining() == 0)
    }

    @Test func popCapAndInvalidate() {
        var pacer = MT32SysExPacer()
        for _ in 0..<20 {
            [UInt8](repeating: 0xF0, count: 12).withUnsafeBufferPointer {
                _ = pacer.enqueue($0)
            }
        }
        #expect(pacer.pendingCount == 20)
        pacer.advance(frames: 1_000_000)  // everything due
        var total = 0
        _ = pacer.popDue(max: 8) { _ in total += 1 }
        #expect(total == 8)  // fixed per-block work cap honored
        #expect(pacer.pendingCount == 12)
        pacer.invalidate()  // seek/fold: stale packets die
        #expect(pacer.pendingCount == 0 && !pacer.isPacing)
        #expect(pacer.framesRemaining() == 0)
    }

    @Test func shortsChainWithoutGap() {
        // The 40 ms gap models SysEx processing (Rev.0 safety); shorts chain
        // at wire speed — otherwise a 200-short chase would stall 8 s.
        var pacer = MT32SysExPacer()
        let sysex = mt32DT1(device: 0x10, address: 0x030000, data: [1])
        let short: [UInt8] = [0xB0, 7, 100]
        sysex.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        for _ in 0..<3 {
            short.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        sysex.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        // Ready math: m0@0; s1@2089 (11B wire + gap); s2/s3/m4 chain at
        // 47 frames/short (3B wire, no gap). 512-blocks deliver [0,2048×4];
        // with gaps the shorts would spread over [2048,4096,6144,8192].
        var frames: [Int] = []
        var frame = 0
        while pacer.isPacing, frame < 200_000 {
            pacer.advance(frames: 512)
            frame += 512
            _ = pacer.popDue { _ in frames.append(frame - 512) }
        }
        #expect(frames == [0, 2048, 2048, 2048, 2048])
    }

    @Test func overflowFlagsWithoutCrashing() {
        var pacer = MT32SysExPacer()
        var accepted = 0
        for _ in 0..<(MT32SysExPacer.maxMessages + 50) {
            let ok = [UInt8](repeating: 0xF0, count: 12).withUnsafeBufferPointer {
                pacer.enqueue($0)
            }
            if ok { accepted += 1 }
        }
        #expect(accepted == MT32SysExPacer.maxMessages)
        #expect(pacer.droppedCount == 50)
        #expect(pacer.pendingCount == MT32SysExPacer.maxMessages)
    }

    @Test func pacingIsSampleDeterministic() {
        // Same bytes + same frame advances ⇒ identical pop schedule,
        // twice in a row (no wall clock anywhere in the pacer).
        func run() -> [Int] {
            var pacer = MT32SysExPacer()
            for i in 0..<5 {
                [UInt8](repeating: UInt8(i), count: 30 + i * 10).withUnsafeBufferPointer {
                    _ = pacer.enqueue($0)
                }
            }
            var schedule: [Int] = []
            var frame = 0
            while pacer.isPacing, frame < 200_000 {
                pacer.advance(frames: 512)
                frame += 512
                _ = pacer.popDue { _ in schedule.append(frame) }
            }
            return schedule
        }
        let first = run()
        let second = run()
        #expect(first == second && first.count == 5)
        print("E23 pacing schedule=\(first)")
    }

    @Test func sustainedNonEmptyNeverGrowsOrDrops() {
        // R4 gap ② repro (verbatim): hold 2 queued 2-byte shorts, then pop
        // 1 + enqueue 1, 4096 times. Pre-fix the header Array grew
        // (capacity 2729 → 5460) and the arena bump topped out (drops);
        // post-fix both are rings: constant capacity, zero drops, exact
        // data and a strictly-chained schedule.
        var pacer = MT32SysExPacer()
        let headCap = pacer.headerCapacityForTesting()
        let arenaCap = pacer.arenaCapacityForTesting()
        let msg: [UInt8] = [0xC0, 5]
        for _ in 0..<2 {
            msg.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        var lastFrame = -1
        var cycles = 0
        var clock = 0
        while cycles < 4096 {
            pacer.advance(frames: 512)
            clock += 512
            let popped = pacer.popDue(max: 1) { bytes in
                #expect(Array(bytes) == msg)
            }
            if popped == 1 {
                cycles += 1
                lastFrame = clock - 512
                let ok = msg.withUnsafeBufferPointer { pacer.enqueue($0) }
                #expect(ok)
                #expect(pacer.pendingCount == 2)
            }
            #expect(pacer.droppedCount == 0)
        }
        #expect(cycles == 4096 && lastFrame >= 0)
        // One pop per 512-advance throttles the observed schedule to the
        // block grid (pop #k at 512k): shorts must chain at wire speed
        // (31 f each) to stay under it — a wrongly-added 40 ms gap would
        // blow past the grid and fail this pin.
        #expect(lastFrame == 4095 * 512)
        #expect(pacer.headerCapacityForTesting() == headCap)
        #expect(pacer.arenaCapacityForTesting() == arenaCap)
        #expect(pacer.pendingCount == 2 && pacer.droppedCount == 0)
        print("R4 sustained cycles=4096 lastFrame=\(lastFrame)")
    }

    @Test func sustainedSysexHalfDrainedNeverDrops() {
        // R4 gap ②, half-drained flavor: hold half the header ring while
        // rolling 4× its depth through (cumulative flow ≫ live bytes) —
        // consumed bytes must recycle (never expand, never falsely drop).
        // (Cumulative flow here stays under arenaBytes; the wrap/ straddle
        // path gets its own test below.)
        var pacer = MT32SysExPacer()
        let headCap = pacer.headerCapacityForTesting()
        let arenaCap = pacer.arenaCapacityForTesting()
        let msg = mt32DT1(device: 0x10, address: 0x030000, data: [1])  // 11 B
        // Fill half the header ring (bytes << arenaBytes — space is free).
        let held = MT32SysExPacer.maxMessages / 2
        for _ in 0..<held {
            msg.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        #expect(pacer.pendingCount == held && pacer.droppedCount == 0)
        // Roll: drain one full pass, refilling as we go — cumulative flow
        // crosses arenaBytes several times over while never fully empty.
        var refilled = 0
        var clock = 0
        while refilled < held * 4, clock < 20_000_000 {
            pacer.advance(frames: 2048)
            clock += 2048
            let popped = pacer.popDue { bytes in
                #expect(bytes.count == 11 && bytes[0] == 0xF0)
            }
            for _ in 0..<popped {
                let ok = msg.withUnsafeBufferPointer { pacer.enqueue($0) }
                #expect(ok)
                refilled += 1
            }
            #expect(pacer.pendingCount == held)
        }
        #expect(refilled == held * 4)
        #expect(pacer.headerCapacityForTesting() == headCap)
        #expect(pacer.arenaCapacityForTesting() == arenaCap)
        #expect(pacer.droppedCount == 0)
        print("R4 arena flow=\(refilled)×11B held=\(held)")
    }

    @Test func arenaWrapStraddleReassemblesExactly() {
        // R4 gap ②, wrap flavor: fill the arena near-full with LIVE bytes,
        // pop half (frees front bytes while writePos stays near the end),
        // refill (new messages straddle the wrap and reassemble through
        // the fixed scratch on pop). Every byte must come back EXACT.
        var pacer = MT32SysExPacer()
        let headCap = pacer.headerCapacityForTesting()
        let arenaCap = pacer.arenaCapacityForTesting()
        var big = (0..<500).map { UInt8($0 & 0xFF) }
        big[0] = 0xF0  // SysEx-style (wire + gap chaining)
        // 2000 × 500 B = 1,000,000 live of 1,048,576 (header-capped: the
        // ring's max live bytes; must ALL fit — no false drops).
        for _ in 0..<2000 {
            big.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        #expect(pacer.pendingCount == 2000 && pacer.droppedCount == 0)
        // Jump the clock past every chained readyTime, pop half.
        pacer.advance(frames: 40_000_000)
        var first: [[UInt8]] = []
        let half = pacer.popDue(max: 1000) { first.append(Array($0)) }
        #expect(half == 1000 && first.allSatisfy { $0 == big })
        #expect(pacer.pendingCount == 1000)
        // Refill: writePos sat at 1,000,000, so these wrap to 0 — the
        // boundary message straddles (tail + head legs).
        for _ in 0..<1000 {
            big.withUnsafeBufferPointer { _ = pacer.enqueue($0) }
        }
        #expect(pacer.pendingCount == 2000 && pacer.droppedCount == 0)
        pacer.advance(frames: 40_000_000)
        var rest: [[UInt8]] = []
        while pacer.isPacing {
            _ = pacer.popDue { rest.append(Array($0)) }
        }
        #expect(rest.count == 2000 && rest.allSatisfy { $0 == big })
        #expect(pacer.headerCapacityForTesting() == headCap)
        #expect(pacer.arenaCapacityForTesting() == arenaCap)
        #expect(pacer.droppedCount == 0)
        print("R4 wrap straddled=ok live=2000×500B")
    }
}

// MARK: - Part 2: backend (fake emulator, zero ROM bytes)

/// Backend + fake pair, configured at 48 kHz.
private func mt32Backend(
    partials: Int = 32, dac: MT32DACMode = .accurate
) -> (MT32Backend, MT32FakeEmulator) {
    let fake = MT32FakeEmulator()
    let backend = MT32Backend(
        emulator: fake, partialCount: partials, dacMode: dac
    )
    try! backend.configure(sampleRate: 48_000)
    return (backend, fake)
}

private func mt32Send(
    _ backend: MT32Backend, _ events: [BackendEvent], channel: UInt8 = 0
) {
    let timed = events.map {
        TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: $0)
    }
    timed.withUnsafeBufferPointer { backend.send($0) }
}

/// Renders frames, returning per-block RMS (mono mix of both channels).
private func mt32RenderRMS(_ backend: MT32Backend, blocks: Int, frames: Int = 512) -> [Float] {
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    return (0..<blocks).map { _ in
        left.withUnsafeMutableBufferPointer { lp in
            right.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress!, right: rp.baseAddress!,
                    frameCount: frames
                )
            }
        }
        var sum: Float = 0
        for i in 0..<frames {
            sum += left[i] * left[i] + right[i] * right[i]
        }
        return (sum / Float(frames * 2)).squareRoot()
    }
}

/// Renders until the backend idles (diff done + wire empty), bounded.
private func mt32DriveIdle(
    _ backend: MT32Backend, frames: Int = 512, maxBlocks: Int = 10_000
) -> Int {
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    var blocks = 0
    while blocks < maxBlocks {
        if !backend.isDiffActive, backend.pacingPendingCount == 0 {
            return blocks
        }
        blocks += 1
        left.withUnsafeMutableBufferPointer { lp in
            right.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress!, right: rp.baseAddress!,
                    frameCount: frames
                )
            }
        }
    }
    return blocks
}

@Suite(.serialized) struct MT32BackendCoreTests {
    @Test func identityAndCapabilities() {
        let (backend, _) = mt32Backend()
        #expect(backend.id == "mt32")
        #expect(backend.listeningTrimDB == 0) // Uncalibrated test emulator.
        #expect(MT32Backend().listeningTrimDB == -7.7) // MT-32 board calibration.
        #expect(backend.supportedPortCount == 1)
        #expect(backend.capabilities.contains(.masterVolume))
        #expect(backend.capabilities.contains(.rawSysEx))
        #expect(!backend.capabilities.contains(.presetSelection))
        #expect(backend.sampleRate == 48_000)
    }

    @Test func customTimbreFollowsAssignedPartsAndDeliveredPrograms() throws {
        let fake = MT32OrderingFakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        let sink: any MIDISinkBackend = backend
        // Two parts on channel 0, only the second uses a memory patch.
        fake.assignments = [0, 0, 16, 4, 5, 6, 7, 8, 9]
        fake.memoryPart = 1
        mt32Send(backend, [.programChange(62)], channel: 0)
        #expect(sink.usesCustomTimbre(port: 0, channel: 0))
        #expect(!sink.usesCustomTimbre(port: 0, channel: 2))
        #expect(!sink.usesCustomTimbre(port: 1, channel: 0))
        #expect(!sink.usesCustomTimbre(port: 0, channel: 16))
        mt32Send(backend, [.programChange(1)], channel: 0)
        #expect(!sink.usesCustomTimbre(port: 0, channel: 0))
        mt32Send(backend, [.programChange(62)], channel: 0)
        backend.reset(port: 0, standard: .mt32)
        #expect(sink.usesCustomTimbre(port: 0, channel: 0))
        _ = mt32DriveIdle(backend)
        #expect(!sink.usesCustomTimbre(port: 0, channel: 0))
    }

    @Test func groupMWithoutBoardMemoryReads() {
        let (backend, _) = mt32Backend()
        let writes = [
            mt32MakeWrite(address: 0x10000D, data: [0, 0]),
            mt32MakeWrite(address: 0x030010, data: [2]),
            mt32MakeWrite(address: 0x050008, data: [2]),
        ]
        #expect(MT32SilentDrive.drive(backends: [backend], writes: [writes]))
        #expect(backend.usesCustomTimbre(port: 0, channel: 0))
        #expect(!backend.usesCustomTimbre(port: 0, channel: 2))
        mt32Send(backend, [.programChange(0)])
        #expect(!backend.usesCustomTimbre(port: 0, channel: 0))
        mt32Send(backend, [.programChange(1)])
        #expect(backend.usesCustomTimbre(port: 0, channel: 0))
        backend.reset(port: 0, standard: .mt32)
        _ = mt32DriveIdle(backend)
        #expect(!backend.usesCustomTimbre(port: 0, channel: 0))
    }

    @Test func firmwareDrainsHOFShapedSetupAndSeekThroughLastPacket() throws {
        // K2TEST1_03: 135 tick-zero DT1s, including separate timbre bodies/names.
        // Reproduce lengths and addresses, not the song's patch contents.
        var system = [UInt8](repeating: 0, count: 23)
        system[1...3] = [1, 2, 4]  // reverb mode, time, level
        var writes = [
            mt32MakeWrite(address: 0x030000, data: .init(repeating: 0, count: 128)),
            mt32MakeWrite(address: 0x030110, data: .init(repeating: 0, count: 256)),
        ]
        for i in 0..<4 {
            writes.append(mt32MakeWrite(address: 0x050000 + UInt32(i * 512), data: .init(repeating: 0, count: 256)))
        }
        writes.append(mt32MakeWrite(address: 0x100000, data: system))
        for size in [236, 10] {
            for i in 0..<64 {
                let address: UInt32 = 0x080000 + UInt32(i * 512) + (size == 236 ? 10 : 0)
                writes.append(mt32MakeWrite(address: address, data: .init(repeating: 0, count: size)))
            }
        }
        let fake = MT32OrderingFakeEmulator()
        fake.waitsForWire = true
        let backend = MT32Backend(emulator: fake)
        try backend.configure(sampleRate: 48_000)
        #expect(MT32SilentDrive.drive(backends: [backend], writes: [writes]))
        #expect(fake.timeline.count == 135)
        #expect(fake.timbreMemory[0x100000] == system)
        #expect(fake.sampleClock >= MT32SysExPacer.transmitFrames(byteCount: 18_525) + 135 * MT32SysExPacer.gapFrames)

        let last = mt32MakeWrite(address: 0x080000, data: .init(repeating: 1, count: 246))
        backend.beginSeekRestore(writes: [last], chaseShorts: [])
        _ = mt32DriveIdle(backend, frames: 128)
        let packet = try #require(fake.timeline.last)
        #expect(packet.entry == .sysex(address: last.address, data: last.data))
        #expect(fake.sampleClock - packet.frame >= MT32SysExPacer.transmitFrames(byteCount: 256) + MT32SysExPacer.gapFrames)
        #expect(backend.isDrained)
    }

    @Test func dacModeAndPartialCount() {
        let (_, clean) = mt32Backend(partials: 64, dac: .clean)
        #expect(clean.openedWith?.partials == 64)
        #expect(clean.openedWith?.dac == 0)  // NICE
        let (_, accurate) = mt32Backend(partials: 256, dac: .accurate)
        #expect(accurate.openedWith?.partials == 256)
        #expect(accurate.openedWith?.dac == 2)  // GEN2 (unknown family)
        let (_, lo) = mt32Backend(partials: 0)
        #expect(lo.openedWith?.partials == 1)
        let (_, hi) = mt32Backend(partials: 999)
        #expect(hi.openedWith?.partials == 256)
        print("E23 dac clean=\(clean.openedWith!) accurate=\(accurate.openedWith!)")
    }

    @Test func liveVoiceAndSysExFlow() {
        let (backend, fake) = mt32Backend()
        var arena = PayloadArena()
        let bytes = mt32DT1(device: 0x10, address: 0x030000, data: [9, 8, 7])
        let handle = SysExHandle(slice: arena.append(bytes))
        backend.setActiveArena(arena)
        mt32Send(backend, [.noteOn(note: 60, velocity: 90)], channel: 3)
        mt32Send(backend, [.sysEx(handle)])
        _ = mt32RenderRMS(backend, blocks: 4)
        mt32Send(backend, [.noteOff(note: 60, velocity: 64)], channel: 3)
        let on = fake.messages.first {
            $0.packed == 0x5A_3C_93
        }
        #expect(on != nil)
        #expect(fake.messages.contains { $0.packed == 0x40_3C_83 })
        #expect(fake.sysex.count == 1)
        #expect(fake.sysex.first?.bytes == bytes)
        #expect(backend.checksumFixCount == 0)
        #expect(backend.droppedLiveSysExCount == 0)
    }

    @Test func badChecksumFixedLeniently() {
        let (backend, fake) = mt32Backend()
        var arena = PayloadArena()
        var bytes = mt32DT1(device: 0x10, address: 0x040000, data: [1, 2, 3])
        bytes[bytes.count - 2] ^= 0x40  // corrupt the checksum byte
        let pristine = bytes
        let handle = SysExHandle(slice: arena.append(bytes))
        backend.setActiveArena(arena)
        mt32Send(backend, [.sysEx(handle)])
        _ = mt32DriveIdle(backend)
        #expect(backend.checksumFixCount == 1)
        #expect(fake.sysex.count == 1)
        let sent = fake.sysex.first!.bytes
        #expect(mt32Parse(sent)?.data == [1, 2, 3])  // valid again
        #expect(arena[handle.slice].elementsEqual(pristine))  // arena pristine
    }

    @Test func missingArenaDropsCounted() {
        let (backend, fake) = mt32Backend()
        var scratch = PayloadArena()
        let handle = SysExHandle(slice: scratch.append([0xF0, 0xF7] as [UInt8]))
        mt32Send(backend, [.sysEx(handle)])  // no arena adopted: drop, no crash
        #expect(backend.droppedLiveSysExCount == 1)
        #expect(fake.sysex.isEmpty)
    }

    @Test func seekRestoreKeepsWirePayloadAndOrderWithoutHardwareDelays() throws {
        let writes = [mt32MakeWrite(address: 0x7F0000, data: [0])] + (0..<135).map {
            mt32MakeWrite(address: 0x080000 + UInt32($0 * 256), data: [1, 2, 3])
        }
        let chase = [MT32ChaseShort(status: 0xC1, data1: 5, data2: 0)]
        let (normal, reference) = mt32Backend()
        normal.beginDiff(writes: writes, chaseShorts: chase)
        let wireBlocks = mt32DriveIdle(normal)
        #expect(wireBlocks > 450)
        for frames in [128, 512, 4096] {
            let (backend, fake) = mt32Backend()
            backend.beginSeekRestore(writes: writes, chaseShorts: chase)
            let blocks = mt32DriveIdle(backend, frames: frames)
            #expect(blocks * frames <= 12_288)
            #expect(backend.isDrained)
            #expect(fake.sysex.map(\.bytes) == reference.sysex.map(\.bytes))
            #expect(fake.messages.map(\.packed) == reference.messages.map(\.packed))
            let last = try #require(fake.sysex.last)
            let first = try #require(fake.messages.first)
            #expect(first.frame > last.frame)
            #expect(fake.sysex.filter { $0.frame < 512 }.count <= 16)
            // Switching back to ordinary setup must restore hardware timing.
            backend.beginDiff(writes: writes, chaseShorts: chase)
            #expect(mt32DriveIdle(backend) == wireBlocks)
        }
    }

    @Test func seekRestoreRetriesChaseWhenPacerIsFull() {
        let (backend, fake) = mt32Backend()
        let chase = (0..<MT32Backend.maxChaseShorts).map {
            MT32ChaseShort(status: 0xC1, data1: UInt8($0 % 128), data2: 0)
        }
        backend.beginSeekRestore(writes: [], chaseShorts: chase)
        _ = mt32DriveIdle(backend)
        #expect(backend.isDrained)
        #expect(fake.messages.map(\.packed) == chase.map { 0xC1 | UInt32($0.data1) << 8 })
        #expect(backend.droppedChaseShortCount == 0)
    }

    @Test func diffDeliversMinimalThenSilent() {
        let (backend, fake) = mt32Backend()
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [1, 2]),
            mt32MakeWrite(address: 0x030010, data: [3, 4]),
        ]
        backend.beginDiff(writes: writes, chaseShorts: [])
        #expect(backend.isDiffActive)
        let blocks = mt32DriveIdle(backend)
        #expect(!backend.isDiffActive)
        #expect(backend.pacingFramesRemaining == 0)
        #expect(fake.sysex.count == 2)  // two non-contiguous runs
        #expect(mt32Parse(fake.sysex[0].bytes)?.data == [1, 2])
        #expect(mt32Parse(fake.sysex[1].bytes)?.data == [3, 4])
        backend.beginDiff(writes: writes, chaseShorts: [])  // same target: shadowed, silent
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 2)
        print("E23 diffBlocks=\(blocks)")
    }

    @Test func sameTargetDifferentPriorStates() {
        let target = [
            mt32MakeWrite(address: 0x030000, data: [1, 2]),
            mt32MakeWrite(address: 0x030010, data: [3, 4]),
        ]
        let (fresh, freshFake) = mt32Backend()
        fresh.beginDiff(writes: target, chaseShorts: [])
        _ = mt32DriveIdle(fresh)
        let (primed, primedFake) = mt32Backend()
        var arena = PayloadArena()  // live-send A first: shadows it
        let liveA = mt32DT1(device: 0x10, address: 0x030000, data: [1, 2])
        let handleA = SysExHandle(slice: arena.append(liveA))
        primed.setActiveArena(arena)
        mt32Send(primed, [.sysEx(handleA)])
        _ = mt32DriveIdle(primed)  // live A lands + shadows before the diff
        primed.beginDiff(writes: target, chaseShorts: [])
        _ = mt32DriveIdle(primed)
        #expect(freshFake.sysex.count == 2)
        #expect(primedFake.sysex.count == 2)  // live A + diffed B only
    }

    @Test func resetOrdersLevelRestoreWithoutOverwritingLiveExpressionOrBend() {
        let (backend, fake) = mt32Backend()
        backend.beginDiff(
            writes: [mt32MakeWrite(address: 0x030000, data: [7])], chaseShorts: [])
        _ = mt32DriveIdle(backend, frames: 4096)  // clear the prior DT1's guard gap
        #expect(fake.sysex.count == 1)
        backend.reset(port: 0, standard: .mt32)
        // With the wire idle, send() delivers the reset before these live
        // controls. The remaining paced defaults must not overwrite them.
        mt32Send(
            backend, [.controlChange(controller: 11, value: 42), .pitchBend(value: 12_288)],
            channel: 1
        )
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 2)
        let reset = mt32Parse(fake.sysex[1].bytes)
        #expect(reset?.device == 0x10 && reset?.address == 0x7F0000)
        #expect(reset?.data == [1])
        let messages = fake.messages.map(\.packed)
        #expect(messages.filter { $0 & 0xFFFF == 0x0B_B1 } == [0x2A_0B_B1])
        #expect(messages.filter { $0 & 0xFF == 0xE1 } == [0x60_00_E1])
        let resetFrame = fake.sysex[1].frame
        let levelMessages = fake.messages.filter {
            $0.packed & 0xFF00 == 0x0700
                || $0.packed & 0xFF00 == 0x0A00
        }
        #expect(levelMessages.allSatisfy { $0.frame > resetFrame })
        #expect(levelMessages.contains { $0.packed == 0x64_07_B1 })
        #expect(levelMessages.contains { $0.packed == 0x40_0A_B1 })
        // Shadow cleared: the same write sends again in full. The reset's
        // own CC7/CC10 shorts changed patch-temp behind the image (dirty,
        // no target value), so the diff first restores true defaults with
        // one more All-Parameters-Reset, then re-sends the write.
        backend.beginDiff(
            writes: [mt32MakeWrite(address: 0x030000, data: [7])], chaseShorts: [])
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 4)
        #expect(mt32Parse(fake.sysex[2].bytes)?.address == 0x7F0000)
        #expect(mt32Parse(fake.sysex[3].bytes)?.address == 0x030000)
        // …and that settles it: the next identical diff is silent.
        backend.beginDiff(
            writes: [mt32MakeWrite(address: 0x030000, data: [7])], chaseShorts: [])
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 4)
    }

    @Test(arguments: [MIDIStandard.gm1, .gm2, .gs, .xg])
    func nonMT32ResetIsDroppedLikeUpstream(standard: MIDIStandard) {
        // munt ignores GM/GS/XG resets (only the MT-32 7F 00 00 DT1 resets):
        // no reset DT1, no CC/pitch-bend restore, shadow memory untouched.
        let (backend, fake) = mt32Backend()
        let write = mt32MakeWrite(address: 0x030000, data: [7])
        backend.beginDiff(writes: [write], chaseShorts: [])
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)
        backend.reset(port: 0, standard: standard)
        _ = mt32DriveIdle(backend)
        #expect(backend.pacingPendingCount == 0)
        #expect(fake.sysex.count == 1)
        #expect(fake.messages.isEmpty)
        // Shadow intact: the identical target stays silent (no re-send).
        backend.beginDiff(writes: [write], chaseShorts: [])
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)
        #expect(fake.messages.isEmpty)
    }

    @Test func diffDeterministicAcrossRuns() {
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [UInt8](repeating: 5, count: 40)),
            mt32MakeWrite(address: 0x7F0000, data: [1]),  // reset mid-target
            mt32MakeWrite(address: 0x040000, data: [6, 7, 8]),
            mt32MakeWrite(address: 0x000010, device: 0x05, data: [3, 4]),
        ]
        func run() -> [(frame: Int64, bytes: [UInt8])] {
            let (backend, fake) = mt32Backend()
            backend.beginDiff(writes: writes, chaseShorts: [])
            _ = mt32DriveIdle(backend, frames: 4096)
            return fake.sysex.map { ($0.frame, $0.bytes) }
        }
        let first = run()
        let second = run()
        // Reset + raw replay of all four writes (channel forces raw mode).
        #expect(first.count == 5 && second.count == 5)
        #expect(first.map(\.frame) == second.map(\.frame))
        #expect(first.map(\.bytes) == second.map(\.bytes))
        print("E23 pacing frames=\(first.map(\.frame))")
    }

    @Test func pacingIdenticalAcrossBlockSizes() {
        // Review fix (gap ②): sub-block rendering delivers at exact
        // readyTimes — 512-frame (realtime) and 4096-frame (offline) runs
        // produce IDENTICAL absolute delivery frames with the 40 ms guard
        // intact (three 11-byte packets: wire 169 + gap 1920 each step).
        let dt1 = mt32DT1(device: 0x10, address: 0x030000, data: [1])
        #expect(dt1.count == 11)
        func run(frames: Int) -> [Int64] {
            let (backend, fake) = mt32Backend()
            var arena = PayloadArena()
            let h0 = SysExHandle(slice: arena.append(dt1))
            let h1 = SysExHandle(slice: arena.append(dt1))
            let h2 = SysExHandle(slice: arena.append(dt1))
            backend.setActiveArena(arena)
            for handle in [h0, h1, h2] {
                mt32Send(backend, [.sysEx(handle)])
            }
            _ = mt32DriveIdle(backend, frames: frames)
            return fake.sysex.map(\.frame)
        }
        let small = run(frames: 512)
        let large = run(frames: 4096)
        #expect(small == large)
        #expect(small.count == 3)
        #expect(small == [0, 2089, 4178])
        let wire = MT32SysExPacer.transmitFrames(byteCount: 11)
        #expect(wire == 169)
        for i in 1..<small.count {
            #expect(small[i] - small[i - 1] == wire + MT32SysExPacer.gapFrames)
        }
        print("E23 xblock frames=\(small)")
    }

    @Test func diffChaseBlockSizeParity() {
        // R4 gap ① repro (verbatim): ONE 11-byte DT1 (0x030000, [1]) plus
        // ONE PC (C0 05) through beginDiff — not pre-enqueued. Both
        // block sizes must deliver at identical absolute frames ([0, 2089]:
        // 11B wire 169 + 40 ms gap 1920, then the 3-byte PC). Pre-fix this
        // read [512, 2601] vs [4096, 8192] (outer-block quantization).
        func run(frames: Int) -> (sysex: [(Int64, [UInt8])], msgs: [(Int64, UInt32)]) {
            let (backend, fake) = mt32Backend()
            backend.beginDiff(
                writes: [mt32MakeWrite(address: 0x030000, data: [1])],
                chaseShorts: [MT32ChaseShort(status: 0xC0, data1: 5, data2: 0)]
            )
            _ = mt32DriveIdle(backend, frames: frames)
            return (
                fake.sysex.map { ($0.frame, $0.bytes) },
                fake.messages.map { ($0.frame, $0.packed) }
            )
        }
        let small = run(frames: 512)
        let large = run(frames: 4096)
        #expect(small.sysex.map(\.0) == large.sysex.map(\.0))
        #expect(small.sysex.map(\.1) == large.sysex.map(\.1))
        #expect(small.msgs.map(\.0) == large.msgs.map(\.0))
        #expect(small.msgs.map(\.1) == large.msgs.map(\.1))
        #expect(small.sysex.count == 1 && small.msgs.count == 1)
        #expect(small.sysex.map(\.0) == [0])
        #expect(small.msgs.map(\.0) == [2089])
        #expect(small.msgs.map(\.1) == [0xC0 | UInt32(5) << 8])
        let parsed = mt32Parse(small.sysex[0].1)
        #expect(parsed?.address == 0x030000 && parsed?.data == [1])
        print("R4 diff512=\(small.sysex.map(\.0) + small.msgs.map(\.0))")
    }

    @Test func diffResetChaseBlockSizeParity() {
        // R4 gap ①, reset flavor: dirty the shadow first, then diff a
        // disjoint target (forces All-Parameters-Reset) plus PC/CC chase.
        // Order must be Reset → DT1 → Chase on both block sizes with
        // identical absolute frames throughout.
        func run(frames: Int) -> (sysex: [(Int64, [UInt8])], msgs: [(Int64, UInt32)]) {
            let (backend, fake) = mt32Backend()
            backend.beginDiff(
                writes: [mt32MakeWrite(address: 0x030000, data: [9, 9, 9, 9])],
                chaseShorts: []
            )
            _ = mt32DriveIdle(backend, frames: frames)
            // Normalize by the second diff's start clock: the first diff
            // consumed 512 vs 4096 frames, so only RELATIVE arrival offsets
            // are comparable across block sizes.
            let t0 = fake.sampleClock
            let sysexBase = fake.sysex.count
            let msgBase = fake.messages.count
            backend.beginDiff(
                writes: [mt32MakeWrite(address: 0x040000, data: [7, 7])],
                chaseShorts: [
                    MT32ChaseShort(status: 0xC0, data1: 5, data2: 0),
                    MT32ChaseShort(status: 0xB0, data1: 7, data2: 80),
                ]
            )
            _ = mt32DriveIdle(backend, frames: frames)
            return (
                fake.sysex.dropFirst(sysexBase).map { ($0.frame - t0, $0.bytes) },
                fake.messages.dropFirst(msgBase).map { ($0.frame - t0, $0.packed) }
            )
        }
        let small = run(frames: 512)
        let large = run(frames: 4096)
        #expect(small.sysex.map(\.0) == large.sysex.map(\.0))
        #expect(small.sysex.map(\.1) == large.sysex.map(\.1))
        #expect(small.msgs.map(\.0) == large.msgs.map(\.0))
        #expect(small.msgs.map(\.1) == large.msgs.map(\.1))
        // Reset (7F 00 00) first at relative 0, then DT1, then PC/CC chase.
        #expect(small.sysex.count == 2 && small.msgs.count == 2)
        #expect(small.sysex[0].0 == 0)
        #expect(mt32Parse(small.sysex[0].1)?.address == 0x7F0000)
        #expect(mt32Parse(small.sysex[1].1)?.address == 0x040000)
        let wire11 = MT32SysExPacer.transmitFrames(byteCount: 11)
        #expect(small.sysex[1].0 == wire11 + MT32SysExPacer.gapFrames)
        let lastSysex = small.sysex[1].0
        let firstMsg = small.msgs[0].0
        #expect(lastSysex < firstMsg)
        let (pc, cc) = (small.msgs[0].1, small.msgs[1].1)
        #expect(pc == 0xC0 | UInt32(5) << 8)
        #expect(cc == 0xB0 | UInt32(7) << 8 | UInt32(80) << 16)
        print("R4 reset512 sysex=\(small.sysex.map(\.0)) msgs=\(small.msgs.map(\.0))")
    }

    @Test func masterVolumeFadeAndPeakGating() {
        let (backend, _) = mt32Backend()
        mt32Send(backend, [.noteOn(note: 64, velocity: 100)], channel: 5)
        let steady = mt32RenderRMS(backend, blocks: 4)
        #expect(steady.allSatisfy { $0 > 0.01 })
        let (peakL, _) = backend.peak(port: 0, channel: 5)
        #expect(peakL > 0.01)
        #expect(backend.peak(port: 0, channel: 6) == (0, 0))  // idle gated
        backend.setMasterVolume(port: 0, 0)
        let faded = mt32RenderRMS(backend, blocks: 8)
        #expect(faded.last! < 0.001)
        #expect(faded.first! < steady.last!)  // decaying from the first block
        backend.allSoundOff(port: nil)
        _ = mt32RenderRMS(backend, blocks: 2)
        #expect(backend.peak(port: 0, channel: 5) == (0, 0))
        print("E23 fade steady=\(steady) faded=\(faded)")
    }

    @Test func notesOffControls() {
        let (backend, fake) = mt32Backend()
        mt32Send(backend, [.noteOn(note: 60, velocity: 90)], channel: 0)
        mt32Send(backend, [.noteOn(note: 64, velocity: 90)], channel: 0)
        mt32Send(backend, [.noteOn(note: 67, velocity: 90)], channel: 1)
        backend.allNotesOff(port: nil)
        #expect(fake.messages.filter { $0.packed & 0xFF_FF == 0x7B_B0 }.count == 1)
        #expect(fake.messages.filter { ($0.packed & 0xF0) == 0xB0 }.count == 16)
        #expect(backend.peak(port: 0, channel: 0) == (0, 0))
        mt32Send(backend, [.noteOn(note: 60, velocity: 90)], channel: 0)
        mt32Send(backend, [.noteOn(note: 64, velocity: 90)], channel: 0)
        let before = fake.messages.count
        backend.allSoundOff(port: 0)
        let added = fake.messages.dropFirst(before)
        #expect(added.filter { ($0.packed & 0xF0) == 0x80 }.count == 2)
        #expect(added.filter { ($0.packed & 0xF0) == 0xB0 }.count == 16)
        backend.allSoundOff(port: 5)  // out-of-range port: ignored
        #expect(fake.messages.count == before + 18)
    }

    @Test func chaseShortsLandAfterDiff() {
        // Review fix (c-ii): chase shorts must never land under a reset —
        // the backend holds them until the diff idles, then paces them.
        let (backend, fake) = mt32Backend()
        let writes = [
            mt32MakeWrite(address: 0x030000, data: [1, 2]),
            mt32MakeWrite(address: 0x000010, device: 0x05, data: [3, 4]),
        ]
        let chase = [
            MT32ChaseShort(status: 0xB0, data1: 7, data2: 80),
            MT32ChaseShort(status: 0xC0, data1: 5, data2: 0),
        ]
        backend.beginDiff(writes: writes, chaseShorts: chase)
        _ = mt32DriveIdle(backend)
        // Raw mode: reset + 2 replayed writes, then the 2 chase shorts.
        #expect(fake.sysex.count == 3)
        #expect(fake.messages.count == 2)
        let lastSysex = fake.sysex.map(\.frame).max()!
        #expect(fake.messages.allSatisfy { $0.frame > lastSysex })
        #expect(fake.messages[0].packed == 0x50_07_B0)
        #expect(fake.messages[1].packed == 0x00_05_C0)
    }

    @Test func chasePruneRules() {
        let (backend, fake) = mt32Backend()
        let chase: [MT32ChaseShort] = [
            .init(status: 0xB0, data1: 7, data2: 80),  // keep (honored)
            .init(status: 0xB0, data1: 91, data2: 40),  // prune (ignored)
            .init(status: 0xB0, data1: 0, data2: 5),  // prune (no banks)
            .init(status: 0xC0, data1: 3, data2: 0),  // keep
            .init(status: 0xE0, data1: 0, data2: 64),  // keep
            .init(status: 0xB0, data1: 101, data2: 0),  // keep (selector sync)
            .init(status: 0xB0, data1: 100, data2: 0),  // keep
            .init(status: 0xB0, data1: 6, data2: 7),  // keep (bend != 12)
            .init(status: 0xB0, data1: 101, data2: 0),  // keep
            .init(status: 0xB0, data1: 100, data2: 0),  // keep
            .init(status: 0xB0, data1: 6, data2: 12),  // prune (timbre default)
            .init(status: 0xB0, data1: 100, data2: 1),  // keep
            .init(status: 0xB0, data1: 6, data2: 64),  // prune (RPN1 unsupported)
            .init(status: 0xB0, data1: 99, data2: 0x18),  // keep
            .init(status: 0xB0, data1: 98, data2: 60),  // keep
            .init(status: 0xB0, data1: 6, data2: 100),  // prune (NRPN)
            .init(status: 0xB0, data1: 120, data2: 0),  // prune (ignored)
            .init(status: 0xB0, data1: 121, data2: 0),  // prune (destructive)
            .init(status: 0xB0, data1: 123, data2: 0),  // prune (kills notes)
            .init(status: 0xB0, data1: 38, data2: 9),  // prune (ignored)
            .init(status: 0xB0, data1: 96, data2: 1),  // prune (ignored)
        ]
        backend.beginDiff(
            writes: [mt32MakeWrite(address: 0x030000, data: [1])],
            chaseShorts: chase
        )
        _ = mt32DriveIdle(backend)
        let got = fake.messages.map(\.packed)
        let want: [UInt32] = [
            0x50_07_B0, 0x00_03_C0, 0x40_00_E0,
            0x00_65_B0, 0x00_64_B0, 0x07_06_B0,
            0x00_65_B0, 0x00_64_B0,
            0x01_64_B0,
            0x18_63_B0, 0x3C_62_B0,
        ]
        #expect(got == want)
        print("E23 chase kept=\(got.count)/\(chase.count)")
    }

    @Test func foldVerdictSkipsCleanFolds() {
        // Review fix (d-i): a fold whose target already matches live skips
        // the freeze entirely (no pause, no mute, immediate foldback).
        let (backend, fake) = mt32Backend()
        var arena = PayloadArena()
        let liveA = mt32DT1(device: 0x10, address: 0x030000, data: [1, 2])
        let handleA = SysExHandle(slice: arena.append(liveA))
        backend.setActiveArena(arena)
        mt32Send(backend, [.sysEx(handleA)])
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)
        let freeze = backend.beginFold(
            writes: [mt32MakeWrite(address: 0x030000, data: [1, 2])],
            chaseShorts: []
        )
        #expect(!freeze)
        #expect(!backend.isDiffActive)
        #expect(backend.pacingPendingCount == 0)
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)  // silent
    }

    @Test func foldVerdictFreezesDirtyFolds() {
        let (backend, fake) = mt32Backend()
        let freeze = backend.beginFold(
            writes: [mt32MakeWrite(address: 0x030000, data: [1])],
            chaseShorts: []
        )
        #expect(freeze)
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)
    }

    @Test func foldVerdictChaseForcesFreeze() {
        let (backend, fake) = mt32Backend()
        var arena = PayloadArena()
        let liveA = mt32DT1(device: 0x10, address: 0x030000, data: [1, 2])
        let handleA = SysExHandle(slice: arena.append(liveA))
        backend.setActiveArena(arena)
        mt32Send(backend, [.sysEx(handleA)])
        _ = mt32DriveIdle(backend)
        // Silent diff, but held chase still needs the freeze + delivery.
        let freeze = backend.beginFold(
            writes: [mt32MakeWrite(address: 0x030000, data: [1, 2])],
            chaseShorts: [MT32ChaseShort(status: 0xB0, data1: 7, data2: 80)]
        )
        #expect(freeze)
        _ = mt32DriveIdle(backend)
        #expect(fake.sysex.count == 1)
        #expect(fake.messages.count == 1)
        #expect(fake.messages[0].packed == 0x50_07_B0)
    }

    // MARK: - P1 Event Ordering (Reset CC7/CC10 race + mid-song SysEx overtake)

    /// Stateful test emulator that records unified SysEx/short arrival order,
    /// models MT-32 timbre memory (`08 xx 00`) + PC timbre snapshot + CC7/CC10
    /// level/pan, and renders a pitch tied to the active timbre's marker byte.
    private final class MT32OrderingFakeEmulator: MT32Emulator, @unchecked Sendable {
        enum Entry: Equatable {
            case sysex(address: UInt32, data: [UInt8])
            case short(UInt32)
        }

        struct CapturedNoteOn: Equatable {
            var frame: Int64
            var channel: UInt8
            var note: UInt8
            var velocity: UInt8
            var program: UInt8
            var timbreMarker: UInt8
            var volume: UInt8
            var pan: UInt8
        }

        var waitsForWire = false
        var isOpen = false
        var actualSampleRate: Double { 48_000 }
        private(set) var sampleClock: Int64 = 0
        private(set) var timeline: [(frame: Int64, entry: Entry)] = []
        private(set) var timbreMemory: [UInt32: [UInt8]] = [:]
        private(set) var volume = [UInt8](repeating: 100, count: 16)
        private(set) var pan = [UInt8](repeating: 64, count: 16)
        private(set) var program = [UInt8](repeating: 0, count: 16)
        private(set) var activeTimbreMarker = [UInt8](repeating: 0, count: 16)
        private(set) var capturedNotes: [CapturedNoteOn] = []
        private(set) var soundingCount = 0
        /// Maps program number → timbre memory padded address (e.g. PC 62 → slot 25 at 0x083200).
        var programToTimbreAddress: [UInt8: UInt32] = [62: 0x083200]
        var assignments: [UInt8] = Array(1...9)
        var memoryPart = 0

        func memoryByte(atLinear address: UInt32) -> UInt8? {
            if (0x4000D...0x40015).contains(address) {
                return assignments[Int(address - 0x4000D)]
            }
            guard address == 0xC000 + UInt32(memoryPart) * 16 else { return 0 }
            let channel = Int(assignments[memoryPart])
            guard channel < 16 else { return nil }
            return programToTimbreAddress[program[channel]] == nil ? 0 : 2
        }
        private var phase = 0.0
        private var currentFreq = 440.0

        func loadROMs(_ set: MT32ROMSet) throws {}
        func open(sampleRate: Double, partials: Int, dacGeneration: Int) throws { isOpen = true }
        func close() { isOpen = false }

        func playSysexNow(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard isOpen, let parsed = mt32Parse(Array(bytes)) else { return }
            timeline.append((sampleClock, .sysex(address: parsed.address, data: parsed.data)))
            if parsed.address == 0x7F0000 {
                // Device reset restores patch-temp level/pan to ROM defaults (80/7 in hardware,
                // modeled as 80/64 here so the backend's CC7=100/CC10=64 restore is observable).
                for ch in 0..<16 {
                    volume[ch] = 80
                    pan[ch] = 56
                    program[ch] = 0
                    activeTimbreMarker[ch] = 0
                }
                timbreMemory.removeAll()
                soundingCount = 0
            } else {
                timbreMemory[parsed.address] = parsed.data
            }
        }

        func playMessage(_ packed: UInt32) {
            guard isOpen else { return }
            timeline.append((sampleClock, .short(packed)))
            let status = UInt8(packed & 0xFF)
            let d1 = UInt8((packed >> 8) & 0xFF)
            let d2 = UInt8((packed >> 16) & 0xFF)
            let ch = Int(status & 0x0F)
            switch status & 0xF0 {
            case 0xB0:
                if d1 == 7 {
                    volume[ch] = d2
                } else if d1 == 10 {
                    pan[ch] = d2
                } else if d1 == 123 {
                    soundingCount = 0
                }
            case 0xC0:
                program[ch] = d1
                if let addr = programToTimbreAddress[d1], let data = timbreMemory[addr],
                    let marker = data.first
                {
                    activeTimbreMarker[ch] = marker
                } else {
                    activeTimbreMarker[ch] = 0
                }
            case 0x90:
                if d2 == 0 {
                    soundingCount = max(0, soundingCount - 1)
                } else {
                    soundingCount += 1
                    currentFreq = activeTimbreMarker[ch] == 0x55 ? 880.0 : 220.0
                    capturedNotes.append(
                        CapturedNoteOn(
                            frame: sampleClock, channel: UInt8(ch), note: d1, velocity: d2,
                            program: program[ch], timbreMarker: activeTimbreMarker[ch],
                            volume: volume[ch], pan: pan[ch]
                        ))
                }
            case 0x80:
                soundingCount = max(0, soundingCount - 1)
            default:
                break
            }
        }

        func renderFloat(interleavedInto stream: UnsafeMutablePointer<Float>, frameCount: Int) {
            guard isOpen, frameCount > 0 else { return }
            let audible = soundingCount > 0
            for i in 0..<frameCount {
                let sample: Float
                if audible {
                    phase += 2 * Double.pi * currentFreq / 48_000
                    sample = Float(sin(phase)) * 0.25
                } else {
                    sample = 0
                }
                stream[i * 2] = sample
                stream[i * 2 + 1] = sample
            }
            sampleClock += Int64(frameCount)
        }
    }

    @Test func resetDefaultsNeverOverwriteSongCC7AndCC10() {
        // P1: Reset DT1 → 32 × CC7=100/CC10=64 defaults → song CC7/CC10/PC/NoteOn.
        // Song volume/pan sent right after reset (or mid-pacing) must never be
        // overwritten by late reset defaults.
        let fake = MT32OrderingFakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try! backend.configure(sampleRate: 48_000)

        backend.reset(port: 0, standard: .mt32)
        // Song sends CC7=40, CC10=20, PC 62, NoteOn immediately after reset.
        mt32Send(
            backend,
            [
                .controlChange(controller: 7, value: 40),
                .controlChange(controller: 10, value: 20),
                .programChange(62),
                .noteOn(note: 60, velocity: 100),
            ],
            channel: 1
        )
        // Also send mid-pacing volume/pan on channel 2 after 1024 frames (~21 ms,
        // while reset defaults are still queued in the pacer).
        _ = mt32RenderRMS(backend, blocks: 2, frames: 512)
        mt32Send(
            backend,
            [
                .controlChange(controller: 7, value: 33),
                .controlChange(controller: 10, value: 99),
            ],
            channel: 2
        )
        _ = mt32DriveIdle(backend)

        // Strict order: resetDT1 → all 32 defaults → song messages.
        let resetIdx = fake.timeline.firstIndex {
            if case .sysex(let addr, _) = $0.entry { return addr == 0x7F0000 }
            return false
        }
        let defaultIndices = fake.timeline.indices.filter { idx in
            guard case .short(let p) = fake.timeline[idx].entry else { return false }
            let d1 = (p >> 8) & 0xFF
            let d2 = (p >> 16) & 0xFF
            return (d1 == 7 && d2 == 100) || (d1 == 10 && d2 == 64)
        }
        let songCh1CC7Idx = fake.timeline.firstIndex { $0.entry == .short(0x28_07_B1) }
        let songCh1CC10Idx = fake.timeline.firstIndex { $0.entry == .short(0x14_0A_B1) }
        let songCh2CC7Idx = fake.timeline.firstIndex { $0.entry == .short(0x21_07_B2) }
        let songCh2CC10Idx = fake.timeline.firstIndex { $0.entry == .short(0x63_0A_B2) }

        #expect(resetIdx == 0)
        #expect(defaultIndices.count == 32)
        let firstDefault = defaultIndices.min()!
        let lastDefault = defaultIndices.max()!
        #expect(resetIdx! < firstDefault)
        #expect(fake.timeline[firstDefault].frame > fake.timeline[resetIdx!].frame)
        #expect(lastDefault < songCh1CC7Idx!)
        #expect(songCh1CC7Idx! < songCh1CC10Idx!)
        #expect(songCh1CC10Idx! < songCh2CC7Idx!)
        #expect(songCh2CC7Idx! < songCh2CC10Idx!)

        // Final emulator state + captured note reflect the song's values, never 100/64.
        #expect(fake.volume[1] == 40 && fake.pan[1] == 20)
        #expect(fake.volume[2] == 33 && fake.pan[2] == 99)
        #expect(fake.capturedNotes.count == 1)
        #expect(fake.capturedNotes[0].volume == 40)
        #expect(fake.capturedNotes[0].pan == 20)
    }

    @Test func busyWireResetStillOrdersResetBeforeDefaultsBeforeSong() {
        // Even when a prior SysEx leaves the wire busy, reset DT1 itself is
        // paced, and song shorts must wait behind reset DT1 + all 32 defaults.
        let fake = MT32OrderingFakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try! backend.configure(sampleRate: 48_000)
        var arena = PayloadArena()
        let prior = mt32DT1(device: 0x10, address: 0x030000, data: [UInt8](repeating: 1, count: 64))
        let handle = SysExHandle(slice: arena.append(prior))
        backend.setActiveArena(arena)

        mt32Send(backend, [.sysEx(handle)])
        _ = mt32RenderRMS(backend, blocks: 1, frames: 512)  // pops prior at 0; wire busy for >2800f
        backend.reset(port: 0, standard: .mt32)
        mt32Send(
            backend,
            [.controlChange(controller: 7, value: 45), .controlChange(controller: 10, value: 12)],
            channel: 3
        )
        _ = mt32DriveIdle(backend)

        let resetIdx = fake.timeline.firstIndex {
            if case .sysex(let addr, _) = $0.entry { return addr == 0x7F0000 }
            return false
        }!
        let songCC7Idx = fake.timeline.firstIndex { $0.entry == .short(0x2D_07_B3) }!
        let songCC10Idx = fake.timeline.firstIndex { $0.entry == .short(0x0C_0A_B3) }!
        #expect(resetIdx == 1)
        #expect(
            fake.timeline[resetIdx].frame == MT32SysExPacer.transmitFrames(byteCount: prior.count)
                + MT32SysExPacer.gapFrames)
        #expect(songCC7Idx > resetIdx + 32)
        #expect(songCC10Idx == songCC7Idx + 1)
        #expect(fake.volume[3] == 45 && fake.pan[3] == 12)
    }

    @Test func midSongTimbreUploadPrecedesProgramChangeAndNoteOnWithNewTimbre() {
        // P1 (King's Quest V shape, with DIFFERENT old vs new timbre bytes):
        // Old timbre [0x11...] in slot 25, then mid-song multi-packet DT1 upload
        // replacing slot 25 with new timbre [0x55...], followed by PC 62 + NoteOn.
        // Both 512-frame (realtime) and 4096-frame (offline) runs must deliver
        // identical absolute frames in strict DT1 → PC 62 → NoteOn → NoteOff order,
        // and the second note must capture the NEW timbre (0x55), not the old (0x11).
        func run(blockFrames: Int) -> (
            timeline: [(frame: Int64, entry: MT32OrderingFakeEmulator.Entry)],
            notes: [MT32OrderingFakeEmulator.CapturedNoteOn]
        ) {
            let fake = MT32OrderingFakeEmulator()
            let backend = MT32Backend(emulator: fake)
            try! backend.configure(sampleRate: 48_000)

            // 1. Preload OLD timbre [0x11...] into slot 25 (0x083200), then
            // advance both block sizes to the same song frame (4096) so the
            // prior DT1's 40 ms guard gap is identical before the mid-song burst.
            let oldTimbre = [UInt8](repeating: 0x11, count: 64)
            backend.beginDiff(
                writes: [mt32MakeWrite(address: 0x083200, data: oldTimbre)],
                chaseShorts: []
            )
            _ = mt32DriveIdle(backend, frames: blockFrames)
            while fake.sampleClock < 4096 {
                _ = mt32RenderRMS(backend, blocks: 1, frames: blockFrames)
            }

            // Play note 1 with OLD timbre.
            mt32Send(
                backend,
                [
                    .programChange(62), .noteOn(note: 60, velocity: 90),
                    .noteOff(note: 60, velocity: 0),
                ],
                channel: 1
            )

            // 2. Mid-song burst: 3 filler DT1s + 4th DT1 writing NEW timbre [0x55...]
            // to slot 25, then PC 62 + NoteOn + NoteOff (same tick, KQV-shaped).
            var arena = PayloadArena()
            let filler0 = mt32DT1(
                device: 0x10, address: 0x082C00, data: [UInt8](repeating: 0x22, count: 128))
            let filler1 = mt32DT1(
                device: 0x10, address: 0x082E00, data: [UInt8](repeating: 0x33, count: 128))
            let filler2 = mt32DT1(
                device: 0x10, address: 0x083000, data: [UInt8](repeating: 0x44, count: 128))
            let newTimbre = mt32DT1(
                device: 0x10, address: 0x083200, data: [UInt8](repeating: 0x55, count: 128))
            let h0 = SysExHandle(slice: arena.append(filler0))
            let h1 = SysExHandle(slice: arena.append(filler1))
            let h2 = SysExHandle(slice: arena.append(filler2))
            let h3 = SysExHandle(slice: arena.append(newTimbre))
            backend.setActiveArena(arena)

            // Anchor relative clock after the first drive (block counts differ across 512 vs 4096).
            let t0 = fake.sampleClock
            let base = fake.timeline.count
            mt32Send(
                backend,
                [
                    .sysEx(h0), .sysEx(h1), .sysEx(h2), .sysEx(h3),
                    .programChange(62),
                    .noteOn(note: 64, velocity: 100),
                    .noteOff(note: 64, velocity: 0),
                ],
                channel: 1
            )
            _ = mt32DriveIdle(backend, frames: blockFrames)

            let relative = fake.timeline.dropFirst(base).map { ($0.frame - t0, $0.entry) }
            return (relative, fake.capturedNotes)
        }

        let small = run(blockFrames: 512)
        let large = run(blockFrames: 4096)

        // Realtime (512) and offline (4096) parity: identical relative frames and entries.
        #expect(small.timeline.map(\.frame) == large.timeline.map(\.frame))
        #expect(small.timeline.map(\.entry) == large.timeline.map(\.entry))

        // Note 1 used OLD timbre (0x11); Note 2 used NEW timbre (0x55).
        #expect(small.notes.count == 2)
        #expect(small.notes[0].timbreMarker == 0x11)
        #expect(small.notes[1].timbreMarker == 0x55)

        // Verify strict arrival order + Rev.0 guard gaps between DT1s.
        #expect(small.timeline.count == 7)
        let wire138 = MT32SysExPacer.transmitFrames(byteCount: 138)
        let step = wire138 + MT32SysExPacer.gapFrames
        #expect(small.timeline[0].frame == 0)
        #expect(small.timeline[1].frame == step)
        #expect(small.timeline[2].frame == step * 2)
        #expect(small.timeline[3].frame == step * 3)  // slot 25 NEW timbre
        #expect(small.timeline[4].frame == step * 4)  // PC 62 strictly after NEW timbre + gap
        #expect(small.timeline[4].entry == .short(0x00_3E_C1))
        #expect(small.timeline[5].frame == step * 4 + MT32SysExPacer.transmitFrames(byteCount: 3))
        #expect(small.timeline[5].entry == .short(0x64_40_91))
        #expect(
            small.timeline[6].frame == step * 4 + MT32SysExPacer.transmitFrames(byteCount: 3) * 2)
        #expect(small.timeline[6].entry == .short(0x00_40_81))
    }

    @Test func allSoundOffSuppressesQueuedNoteOnsWithoutDroppingState() {
        let fake = MT32OrderingFakeEmulator()
        let backend = MT32Backend(emulator: fake)
        try! backend.configure(sampleRate: 48_000)
        var arena = PayloadArena()
        let dt0 = mt32DT1(
            device: 0x10, address: 0x083000, data: [UInt8](repeating: 0x22, count: 32))
        let dt1 = mt32DT1(
            device: 0x10, address: 0x083200, data: [UInt8](repeating: 0x55, count: 32))
        let h0 = SysExHandle(slice: arena.append(dt0))
        let h1 = SysExHandle(slice: arena.append(dt1))
        backend.setActiveArena(arena)

        mt32Send(
            backend,
            [.sysEx(h0), .sysEx(h1), .programChange(62), .noteOn(note: 60, velocity: 100)],
            channel: 1
        )
        // Panic/stop before the queued NoteOn matures.
        backend.allSoundOff(port: 0)
        _ = mt32DriveIdle(backend)

        // State-changing DT1 and PC still landed, while the queued NoteOn was suppressed.
        #expect(fake.timbreMemory[0x083200]?.first == 0x55)
        #expect(fake.program[1] == 62)
        #expect(fake.activeTimbreMarker[1] == 0x55)
        #expect(fake.capturedNotes.isEmpty)
        #expect(fake.soundingCount == 0)
    }

    @Test func sustainKeepsPeakLitAndAllSoundOffReleasesHoldPedalBeforeCC123() {
        let (backend, fake) = mt32Backend()
        mt32Send(
            backend,
            [
                .controlChange(controller: 64, value: 127),
                .noteOn(note: 60, velocity: 100),
            ],
            channel: 2
        )
        _ = mt32RenderRMS(backend, blocks: 2)
        #expect(backend.peak(port: 0, channel: 2).l > 0.01)

        // Finger lifts while CC64 is down: note is still sustaining in hardware (POLY_Held),
        // so peak gating stays non-zero until CC64 releases or allSoundOff cuts it.
        mt32Send(backend, [.noteOff(note: 60, velocity: 0)], channel: 2)
        #expect(backend.peak(port: 0, channel: 2).l > 0.01)

        // allSoundOff must release active CC64 BEFORE CC123 (munt's CC123 respects holdpedal).
        let before = fake.messages.count
        backend.allSoundOff(port: 0)
        let added = fake.messages.dropFirst(before).map(\.packed)
        let cc64Off = added.firstIndex(of: 0x00_40_B2)
        let cc123 = added.firstIndex(of: 0x00_7B_B2)
        #expect(cc64Off != nil && cc123 != nil)
        #expect(cc64Off! < cc123!)
        #expect(backend.peak(port: 0, channel: 2) == (0, 0))

        // Normal CC64=0 pedal lift also clears sustain-held peak gating.
        mt32Send(
            backend,
            [
                .controlChange(controller: 64, value: 127),
                .noteOn(note: 64, velocity: 100),
            ],
            channel: 3
        )
        _ = mt32RenderRMS(backend, blocks: 2)
        mt32Send(backend, [.noteOff(note: 64, velocity: 0)], channel: 3)
        #expect(backend.peak(port: 0, channel: 3).l > 0.01)
        mt32Send(backend, [.controlChange(controller: 64, value: 0)], channel: 3)
        #expect(backend.peak(port: 0, channel: 3) == (0, 0))
    }
}

@Suite(.serialized) struct MT32CompatForwardTests {
    @Test func channelAssignmentForwardsRaw() {
        // E23: the device needs the actual DT1 (its own channel map), so
        // rawSysEx backends get the original bytes; preset backends keep
        // state-only behavior (fluid cannot use the bytes).
        var arena = PayloadArena()
        let handle = SysExHandle(slice: arena.append([0xF0, 0xF7] as [UInt8]))
        let decoded = DecodedSysEx.mt32ChannelAssignment(
            MT32ChannelAssignment([0, 1, 2, 3, 4, 5, 6, 7, 9])
        )
        var raw = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        var output = CompatOutput()
        raw.process(
            .sysEx(port: 0, decoded: decoded, handle: handle), into: &output
        )
        let forwarded = (0..<output.eventCount).compactMap { output.events[$0] }
        #expect(
            forwarded.contains {
                if case .sysEx = $0.event { return true } else { return false }
            })
        var preset = CompatEngine(
            profiles: [
                (
                    standard: MIDIStandard.mt32,
                    caps: [.presetSelection, .masterVolume], catalogs: [:]
                )
            ]
        )
        var output2 = CompatOutput()
        preset.process(
            .sysEx(port: 0, decoded: decoded, handle: handle), into: &output2
        )
        let stateOnly = (0..<output2.eventCount).compactMap { output2.events[$0] }
        #expect(
            !stateOnly.contains {
                if case .sysEx = $0.event { return true } else { return false }
            })
    }
}

// MARK: - Listening calibration (v2, 2026-12-29)

/// Pins the measured per-board trims so a silent change cannot ship. Values come
/// from `output_level.mid` rendered with `--raw` on 48 kHz, 34 s window, target
/// −27 LUFS; see `TestData/Licensed/README.md` §音源電平基準 v2.
@Suite(.serialized) struct MT32ListeningTrimTests {
    @Test func trimsFollowTheMeasuredBoardFamilies() {
        // MT-32 1.04/1.05/1.06/1.07/BlueRidge: −19.0 … −19.1 LUFS.
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "mt321x") == -7.9)
        // MT-32 2.04/2.06/2.07: −19.2 … −19.3 LUFS.
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "mt322x") == -7.7)
        // CM-32L 1.00/1.02: −19.2 LUFS.
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "cm32l") == -7.8)
    }

    @Test func unmeasuredDevicesStayAtUnity() {
        // CM-32LN boots but was silent in the measurement; the trim is not a fix for that.
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "cm32ln") == 0)
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "") == 0)
        #expect(MT32Backend.listeningTrimDB(forDeviceKey: "unknown") == 0)
    }

    @Test func trimsNeverBoost() {
        for key in ["mt321x", "mt322x", "cm32l", "cm32ln", ""] {
            #expect(MT32Backend.listeningTrimDB(forDeviceKey: key) <= 0)
        }
    }
}
