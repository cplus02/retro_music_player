// SPDX-License-Identifier: GPL-3.0-or-later
// End-to-end check: GS SysEx -> sequencer -> FluidSynth -> raw Float32 WAV.
// Run at repo root after building the release midi-cli; use a new output directory.
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { cases } from './cases';

const out = Bun.argv[2];
if (!out) throw new Error('Expected a new output directory');
mkdirSync(out);

type Probe = {
    standard?: 'gs' | 'gm';
    cc91?: number;
    resetAfterZero?: boolean;
    hall?: boolean;
    type?: number;
    enabled?: boolean;
    insertionSend?: number;
};

function song({ cc91, resetAfterZero, hall, type, enabled, insertionSend }: Probe) {
    const track: number[] = [];
    function dt1(delta: number, ...body: number[]) {
        const checksum = -body.reduce((a, b) => a + b, 0) & 127;
        track.push(delta, 0xf0, body.length + 6, 0x41, 16, 0x42, 0x12, ...body, checksum, 0xf7);
    }
    // Keep program and notes at identical ticks. Standard-only probes have no SysEx.
    let tick = 0;
    if (resetAfterZero) {
        track.push(0, 0xb0, 91, 0);
        dt1(48, 0x40, 0, 0x7f, 0);
        tick = 48;
    }
    if (hall) {
        dt1(0, 0x40, 1, 0x30, 4); // Hall 2
    }
    if (type !== undefined) {
        dt1(0, 0x40, 3, 0, type >> 8, type & 255);
        dt1(2, 0x40, 0x41, 0x22, Number(enabled ?? true));
        tick += 2;
        if (insertionSend !== undefined) dt1(0, 0x40, 3, 0x17, insertionSend);
    }
    track.push(96 - tick, 0xc0, 12);
    if (cc91 !== undefined) track.push(0, 0xb0, 91, cc91);
    for (const key of [60, 67, 72]) track.push(96, 0x90, key, 90, 48, 0x80, key, 0);
    track.push(0x83, 0x60, 0xff, 47, 0);
    return new Uint8Array([77,84,104,100,0,0,0,6,0,0,0,1,1,224,77,84,114,107,0,0,0,track.length,...track]);
}

async function render(name: string, options: Probe = {}) {
    const mid = join(out, name + '.mid'), wav = join(out, name + '.wav');
    await Bun.write(mid, song(options));
    const result = Bun.spawnSync(['.build/release/midi-cli', 'render', mid, '-o', wav,
        '--backend', 'fluidsynth', '--sf2', 'Vendor/SoundFonts/GeneralUser-GS.sf2',
        '--standard', options.standard ?? 'gs', '--format', 'float32', '--raw', '--max-seconds', '3']);
    if (!result.success) throw new Error(result.stderr.toString());
    const bytes = Buffer.from(await Bun.file(wav).arrayBuffer());
    let start = 12;
    while (start + 8 <= bytes.length && bytes.toString('ascii', start, start + 4) !== 'data') {
        const length = bytes.readUInt32LE(start + 4);
        start += 8 + length + (length & 1);
    }
    const size = bytes.readUInt32LE(start + 4);
    const pcm = bytes.subarray(start + 8, start + 8 + size);
    if (!size || size !== pcm.length || size % 8) throw new Error(`Bad WAV: ${name}`);
    let peak = 0;
    for (let i = 0; i < pcm.length; i += 4) peak = Math.max(peak, Math.abs(pcm.readFloatLE(i)));
    if (!Number.isFinite(peak) || peak === 0) throw new Error(`Invalid or silent: ${name}`);
    return new Bun.CryptoHasher('sha256').update(pcm).digest('hex');
}

const gs = await render('gs');
const zero = await render('gs-zero', { cc91: 0 });
const high = await render('gs-80', { cc91: 80 });
if (gs !== await render('gs-40', { cc91: 40 }) || new Set([zero, gs, high]).size !== 3)
    throw new Error('GS CC91 default/0/40/80 failed');
if (await render('gs-reset', { resetAfterZero: true }) !== gs)
    throw new Error('GS Reset did not restore CC91=40');
const hall = await render('hall', { hall: true });
if (hall !== await render('hall-40', { hall: true, cc91: 40 }) ||
    hall === await render('hall-zero', { hall: true, cc91: 0 }))
    throw new Error('Hall 2 did not preserve CC91=40');
if (await render('gm', { standard: 'gm' }) !== await render('gm-zero', { standard: 'gm', cc91: 0 }))
    throw new Error('GS default leaked into GM');

// An unknown type must retain the original part send, not the insertion send.
for (const [name, cc91, expected] of [['default', undefined, gs], ['zero', 0, zero]] as const) {
    const probe = { type: 0x7f7f, cc91 };
    if (await render(`unknown-off-${name}`, { ...probe, enabled: false }) !== expected ||
        await render(`unknown-on-${name}`, probe) !== expected)
        throw new Error(`Unknown EFX changed ${name} routing`);
}
const insert = { type: 0x0111, cc91: 0 };
const factory = await render('insert', insert);
if (factory !== await render('insert-40', { ...insert, insertionSend: 40 }) ||
    factory === await render('insert-zero', { ...insert, insertionSend: 0 }))
    throw new Error('Insertion reverb send 40 03 17 failed');

const seen = new Set([gs]);
for (const [hex, name] of cases) {
    if (hex === '0000' || !hex.startsWith(Bun.argv[3] ?? '')) continue;
    const digest = await render(hex, { type: parseInt(hex, 16) });
    if (seen.has(digest)) throw new Error(`Duplicate or bypassed EFX: ${hex} ${name}`);
    seen.add(digest);
    console.log(hex, name, digest);
}
console.log(`Verified ${seen.size - 1} distinct EFX renders, GS/GM CC91, Reset, Hall, insertion send and unknown-type bypass`);
