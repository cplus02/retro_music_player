// SPDX-License-Identifier: GPL-3.0-or-later
// bun Scripts/gs-reference/efx.ts NEW_DIR 88EmuCli ROM_DIR ED32008P.MID [GM_PROGRAM]
// Compare paired renders within each engine, never subtract different sound banks.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';

const [dir, emulator, rom, song, pc = '115'] = Bun.argv.slice(2);
if (!song || !Number.isInteger(+pc) || +pc < 0 || +pc > 127) throw Error('Expected output, emulator, ROM directory, ED32008P.MID and optional GM program');
const original = readFileSync(song);
// This fixture has single-byte level and part writes. Don't patch arbitrary SMFs.
if (createHash('sha256').update(original).digest('hex') !== 'c59e490366fd4e075ff0137b113b573bf6b6510053f300feac5c9338a3776e89')
    throw Error('Unexpected ED32008P revision');
mkdirSync(dir);
function dt1(...bytes: number[]) {
    const checksum = -bytes.reduce((a, b) => a + b) & 127;
    return [0xf0, bytes.length + 6, 0x41, 16, 0x42, 0x12, ...bytes, checksum, 0xf7];
}
function mute(...writes: number[][]) {
    const copy = Buffer.from(original);
    for (const write of writes) {
        const event = Buffer.from(dt1(...write));
        const i = copy.indexOf(event);
        if (i < 0 || i !== copy.lastIndexOf(event)) throw Error('Expected one DT1');
        copy.set(dt1(...write.slice(0, -1), 0), i);
    }
    return copy;
}
const pink = [64, 3, 10, 47], disc = [64, 3, 13, 95];
const models = ['0100', '0111', '0130', '0142', '0150', '0155', '0172', '0173'];
// 500 PPQ, default tempo: ms ticks. Match control traffic, disable system sends.
function probe(on: number) {
    const t: number[] = [];
    function event(ms: number, ...data: number[]) {
        if (ms >= 128) t.push(128 | ms >> 7);
        t.push(ms & 127, ...data);
    }
    for (const [i, id] of models.entries()) {
        event(i ? 2900 : 200, ...dt1(64, 3, 0, 1, parseInt(id.slice(2), 16)));
        event(60, ...dt1(64, 3, 23, 0, 0, 0));
        event(60, ...dt1(64, 65, 34, on));
        event(60, 0xc0, +pc);
        for (const cc of [91, 93, 94]) event(10, 0xb0, cc, 0);
        event(590, 0x90, 72, 105);
        event(300, 0x80, 72, 0);
    }
    event(2900, 255, 47, 0);
    return Buffer.from([77,84,104,100,0,0,0,6,0,0,0,1,1,244,77,84,114,107,0,0,t.length >> 8,t.length & 255,...t]);
}
const files = { original, clean: mute(pink, disc), noDisc: mute(disc), noPink: mute(pink),
    bypass: mute([64, 68, 34, 1], [64, 75, 34, 1]), off: probe(0), on: probe(1) };
for (const [name, midi] of Object.entries(files)) writeFileSync(join(dir, name + '.mid'), midi);
for (const engine of ['fluid', 'sc88']) {
    function render(name: keyof typeof files) {
        const mid = join(dir, name + '.mid'), wav = join(dir, engine + '-' + name + '.wav');
        const seconds = name === 'on' || name === 'off' ? '32' : '36';
        const args = engine === 'fluid' ? ['.build/release/midi-cli', 'render', mid, '-o', wav,
            '--backend', 'fluidsynth', '--sf2', 'Vendor/SoundFonts/GeneralUser-GS.sf2',
            '--standard', 'gs', '--format', 'float32', '--raw']
            : [emulator, '--device', 'sc88pro', '--rom-dir', rom, '--gain', '1', '--bits', '32', '--quiet', mid, '--output', wav];
        const result = Bun.spawnSync([...args, '--max-seconds', seconds]);
        if (!result.success) throw Error(result.stderr.toString());
        const b = readFileSync(wav), fmt = b.indexOf('fmt ') + 8, data = b.indexOf('data') + 8;
        if (fmt < 8 || data < 8 || b.readUInt16LE(fmt) !== 3 || b.readUInt16LE(fmt + 2) !== 2 || b.readUInt16LE(fmt + 14) !== 32)
            throw Error('Expected stereo Float32 WAV');
        return { rate: b.readUInt32LE(fmt + 4), pcm: new Float32Array(b.buffer, b.byteOffset + data, b.readUInt32LE(data - 4) / 4) };
    }
    function report(label: string, dry: ReturnType<typeof render>, wet: ReturnType<typeof render>, from: number, to: number) {
        if (dry.rate !== wet.rate) throw Error('Rate mismatch');
        const start = Math.round(from * dry.rate) * 2, end = Math.round(to * dry.rate) * 2;
        let signal = 0, output = 0, delta = 0, peak = 0;
        for (let i = start; i < end; i++) {
            const x = dry.pcm[i], y = wet.pcm[i];
            signal += x*x; output += y*y; delta += (y-x)**2; peak = Math.max(peak, Math.abs(y-x));
        }
        if (!(signal > 0) || !Number.isFinite(output + delta)) throw Error('Invalid audio: ' + label);
        const db = (power: number) => (10 * Math.log10(power)).toFixed(2);
        // Changing DT1 data can shift the emulator's sample phase even after
        // both parts leave EFX. Keep only the post-effect null as a diagnostic.
        const residual = engine === 'fluid' || label === 'after'
            ? [db(delta/signal), db(delta/(end-start)), db(peak*peak)] : ['-', '-', '-'];
        console.log(engine, label, from, to, db(output/signal), ...residual);
    }
    // No notes yet (first onset 2.824 s). Measure generators directly, without subtraction.
    function intro(label: string, {rate, pcm}: ReturnType<typeof render>) {
        const start = Math.round(rate * 1.8) * 2, end = Math.round(rate * 2.75) * 2;
        let power = 0, peak = 0;
        for (let i = start; i < end; i++) {
            power += pcm[i] ** 2;
            peak = Math.max(peak, Math.abs(pcm[i]));
        }
        if (!Number.isFinite(power)) throw Error('Invalid intro');
        console.log(engine, label, (10 * Math.log10(power / (end-start))).toFixed(2), (20 * Math.log10(peak)).toFixed(2));
    }
    const full = render('original'), clean = render('clean'), noDisc = render('noDisc'), bypass = render('bypass');
    console.log('engine intro_1.8-2.75s RMS_dBFS peak_dBFS');
    intro('clean', clean);
    intro('pink', noDisc);
    intro('disc', render('noPink'));
    intro('both', full);
    console.log('engine probe start end wet/dry_dB delta/dry_dB deltaRMS_dBFS deltaPeak_dBFS');
    report('full', bypass, full, 3, 24);
    report('clean', bypass, clean, 3, 24);
    report('noise', clean, full, 3, 24);
    report('disc', noDisc, full, 3, 24);
    report('pink', clean, noDisc, 3, 24);
    report('after', clean, full, 32, 35);
    const off = render('off'), on = render('on');
    models.forEach((id, i) => report(id, off, on, 4*i + 0.9, 4*i + 4));
}
