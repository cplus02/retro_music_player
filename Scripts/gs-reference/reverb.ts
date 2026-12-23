// SPDX-License-Identifier: GPL-3.0-or-later
// bun Scripts/gs-reference/reverb.ts NEW_DIR /path/to/88EmuCli /path/to/rom-dir [program] [key] [send]
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { measure } from './reverbMeasure';

const [out, emulator, roms, pc = '12', key = '72', wet = '127'] = Bun.argv.slice(2);
if (!roms || ![pc, key, wet].every(x => Number.isInteger(+x) && +x >= 0 && +x <= 127) || !+wet)
    throw Error('Expected output, emulator, ROM directory and optional program, key and nonzero send');
mkdirSync(out);
const macros = [0, 1, 2, 3, 4, 5, 6, 7];
// 500 ticks/quarter at 120 BPM: one tick per ms. Same CC traffic in both renders.
function song(send: number) {
    const track: number[] = [];
    function delta(ms: number) {
        if (ms >= 128) track.push(128 | (ms >> 7));
        track.push(ms & 127);
    }
    for (const macro of macros) {
        delta(macro ? 2550 : 0);
        track.push(0xf0, 10, 0x41, 16, 0x42, 0x12, 0x40, 1, 0x30, macro, 15 - macro, 0xf7);
        track.push(80, 0xc0, +pc, 0, 0xb0, 91, send, 0, 0xb0, 93, 0, 0, 0xb0, 94, 0);
        delta(220);
        track.push(0x90, +key, 105);
        delta(150);
        track.push(0x80, +key, 0);
    }
    delta(2550);
    track.push(0xff, 47, 0);
    return new Uint8Array([77,84,104,100,0,0,0,6,0,0,0,1,1,244,77,84,114,107,0,0,track.length >> 8,track.length & 255,...track]);
}
for (const send of [0, +wet]) await Bun.write(join(out, `${send}.mid`), song(send));
for (const engine of ['fluid', 'sc88']) {
    for (const send of [0, +wet]) {
        const mid = join(out, `${send}.mid`), wav = join(out, `${engine}-${send}.wav`);
        const args = engine === 'fluid' ? ['.build/release/midi-cli', 'render', mid, '-o', wav,
            '--backend', 'fluidsynth', '--sf2', 'Vendor/SoundFonts/GeneralUser-GS.sf2',
            '--standard', 'gs', '--format', 'float32', '--raw', '--max-seconds', '25']
            : [emulator, '--device', 'sc88pro', '--rom-dir', roms, '--gain', '1', '--bits', '32', '--quiet', mid, '--output', wav];
        const result = Bun.spawnSync(args);
        if (!result.success) throw Error(result.stderr.toString());
    }
}
measure(out, +wet);
