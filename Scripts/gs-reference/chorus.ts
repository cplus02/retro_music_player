// SPDX-License-Identifier: GPL-3.0-or-later
// bun Scripts/gs-reference/chorus.ts NEW_DIR /path/to/88EmuCli /path/to/rom-dir [program] [send]
// bun Scripts/gs-reference/chorus.ts EXISTING_DIR --measure [send]
// Compare RMS(sent - dry) / RMS(dry) inside each engine, never across sound banks.
// Peak lag is descriptive, not an onset detector. Use short sounds and moderate sends
// to reduce tail overlap and avoid saturation (defaults: woodblock, CC 64).
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';

const [out, emulator, roms, pc = '115', cc] = Bun.argv.slice(2);
const render = emulator !== '--measure';
const level = Number((render ? cc : roms) ?? 64);
if (!out || (render && !roms) || !Number.isInteger(+pc) || +pc < 0 || +pc > 127 ||
    !Number.isInteger(level) || level < 1 || level > 127) {
    throw Error('Expected output, emulator, ROM directory, optional GM program and send');
}
if (render) mkdirSync(out);
const probes = Array.from({ length: 18 }, (_, i) => ({
    address: i < 8 ? 0x38 : 0x50, macro: i < 8 ? i : i - 8,
}));
// 500 ticks/quarter at 120 BPM: one tick per ms. Same CC traffic in both renders.
function song(send: number) {
    const track: number[] = [];
    function delta(ms: number) {
        if (ms >= 128) track.push(128 | (ms >> 7));
        track.push(ms & 127);
    }
    for (const [i, {address, macro}] of probes.entries()) {
        delta(i ? 2150 : 200);
        const checksum = -(0x40 + 1 + address + macro) & 127;
        track.push(0xf0, 10, 0x41, 16, 0x42, 0x12, 0x40, 1, address, macro, checksum, 0xf7);
        const controls = [0xb0, 91, 0, 0, 0xb0, 93, address === 0x38 ? send : 0,
                          0, 0xb0, 94, address === 0x50 ? send : 0];
        track.push(80, 0xc0, +pc, 0, ...controls);
        delta(200);
        track.push(...controls);
        delta(420);
        track.push(0x90, 72, 105);
        delta(150);
        track.push(0x80, 72, 0);
    }
    delta(2350);
    track.push(0xff, 47, 0);
    return new Uint8Array([77,84,104,100,0,0,0,6,0,0,0,1,1,244,77,84,114,107,0,0,track.length >> 8,track.length & 255,...track]);
}
if (render) for (const send of [0, +level]) await Bun.write(join(out, `${send}.mid`), song(send));
for (const engine of ['fluid', 'sc88']) {
    if (render) for (const send of [0, +level]) {
        const mid = join(out, `${send}.mid`), wav = join(out, `${engine}-${send}.wav`);
        const args = engine === 'fluid' ? ['.build/release/midi-cli', 'render', mid, '-o', wav,
            '--backend', 'fluidsynth', '--sf2', 'Vendor/SoundFonts/GeneralUser-GS.sf2',
            '--standard', 'gs', '--format', 'float32', '--raw', '--max-seconds', '55']
            : [emulator, '--device', 'sc88pro', '--rom-dir', roms, '--gain', '1', '--bits', '32', '--quiet', mid, '--output', wav];
        const result = Bun.spawnSync(args);
        if (!result.success) throw Error(result.stderr.toString());
    }
    async function read(send: number) {
        const bytes = Buffer.from(await Bun.file(join(out, `${engine}-${send}.wav`)).arrayBuffer());
        const fmt = bytes.indexOf('fmt ') + 8, data = bytes.indexOf('data') + 8;
        if (fmt < 8 || data < 8 || bytes.readUInt16LE(fmt) !== 3 || bytes.readUInt16LE(fmt + 2) !== 2 ||
            bytes.readUInt16LE(fmt + 14) !== 32) throw Error('Expected stereo Float32 WAV');
        return { rate: bytes.readUInt32LE(fmt + 4), pcm: new Float32Array(bytes.buffer, bytes.byteOffset + data, bytes.readUInt32LE(data - 4) / 4) };
    }
    const dry = await read(0), sent = await read(+level);
    if (dry.rate !== sent.rate) throw Error('Sample rates differ');
    for (const [i, {address, macro}] of probes.entries()) {
        let signal = 0, wet = 0, dryPeak = 0, wetPeak = 0, dryAt = 0, wetAt = 0;
        const start = 6 * i * dry.rate;
        for (let j = start; j < start + 6 * dry.rate; j++) {
            const x = dry.pcm[j], y = sent.pcm[j] - x;
            signal += x * x;
            wet += y * y;
            if (Math.abs(x) > dryPeak) { dryPeak = Math.abs(x); dryAt = j; }
            if (Math.abs(y) > wetPeak) { wetPeak = Math.abs(y); wetAt = j; }
        }
        const db = 10 * Math.log10(wet / signal);
        if (!Number.isFinite(db)) throw Error(`Invalid ${engine} probe ${i}`);
        console.log(engine, address === 0x38 ? 'chorus' : 'delay', macro, db.toFixed(2), 'dB',
            ((wetAt - dryAt) * 500 / dry.rate).toFixed(2), 'ms peak lag');
    }
}
