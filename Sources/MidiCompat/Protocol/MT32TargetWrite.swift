// SPDX-License-Identifier: GPL-3.0-or-later
// one MT-32 DT1 write in command channel's target language (lives in MidiCompat so
// StateChaser/SequencerEngine/MIDIPlayerEngine and MidiBackends share it without a dependency cycle).
//
// StateChaser stores 7-bit-padded 24-bit DT1 addresses (StateChaser log form); the shadow
// normalizes to linear (MT32EMU_MEMADDR) and converts back (SEXMEMMAPADDR)
// when emitting, mirroring libmt32emu's own writeSysex routing.

/// One MT-32 DT1 target write: SysEx device byte + 7-bit-padded 24-bit
/// DT1 address (StateChaser log form) + content bytes.
public struct MT32TargetWrite: Sendable, Equatable {
    public var device: UInt8
    public var address: UInt32
    public var data: [UInt8]

    public init(device: UInt8, address: UInt32, data: [UInt8]) {
        self.device = device
        self.address = address
        self.data = data
    }
}
