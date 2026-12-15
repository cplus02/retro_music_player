// SPDX-License-Identifier: GPL-3.0-or-later
// Song-aware MT-32 instrument names follow the song's own patch/timbre SysEx.

import MidiCompat
import Testing

@Test func mt32NamingDefaultsToRomNames() {
    let naming = MT32PatchNaming()
    #expect(naming.name(program: 111) == PresetTables.mt32Name(program: 111))
    #expect(naming.name(program: 111) == "Breathpipe")
    #expect(naming.name(program: 0) == PresetTables.mt32Name(program: 0))
}

@Test func mt32NamingFollowsPatchAndTimbreMemory() {
    var naming = MT32PatchNaming()
    // Timbre memory #8 name "HiHat-----" (DT1 08 10 00 = 2*8 in padded form).
    naming.apply(address: 0x08_10_00, data: Array("HiHat-----".utf8))
    // Patch 111 -> group M (2), number 8 (DT1 05 (111*8>>7) (111*8&0x7F)).
    let off = 111 * 8
    naming.apply(
        address: UInt32(0x05) << 16 | UInt32(off >> 7) << 8 | UInt32(off & 0x7F),
        data: [2, 8, 24, 50, 12, 0, 0, 0])
    #expect(naming.name(program: 111) == "HiHat-----")
    // Untouched neighbour keeps its ROM-default name.
    #expect(naming.name(program: 110) == PresetTables.mt32Name(program: 110))
    // Reset returns to ROM defaults.
    naming.apply(address: 0x7F_00_00, data: [1])
    #expect(naming.name(program: 111) == "Breathpipe")
}

@Test func mt32NamingMemoryTimbreWithoutNameIsPlaceholder() {
    var naming = MT32PatchNaming()
    let off = 5 * 8
    naming.apply(
        address: UInt32(0x05) << 16 | UInt32(off >> 7) << 8 | UInt32(off & 0x7F), data: [2, 3])
    #expect(naming.name(program: 5) == "Memory 4")
}
