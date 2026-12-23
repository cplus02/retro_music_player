// SPDX-License-Identifier: GPL-3.0-or-later
// Re-analyse an existing reverb.ts output directory without rerendering.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

function wav(path: string) {
    const b = readFileSync(path);
    let rate = 0;
    for (let i = 12; i + 8 <= b.length;) {
        const tag = b.toString('ascii', i, i + 4), size = b.readUInt32LE(i + 4);
        i += 8;
        if (tag === 'fmt ' && b.readUInt16LE(i) === 3 && b.readUInt16LE(i+2) === 2 && b.readUInt16LE(i+14) === 32)
            rate = b.readUInt32LE(i + 4);
        if (tag === 'data' && rate && size % 8 === 0 && i + size <= b.length)
            return { rate, samples: new Float32Array(b.buffer.slice(b.byteOffset+i, b.byteOffset+i+size)) };
        i += size + (size & 1);
    }
    throw Error(`Expected stereo Float32 WAV: ${path}`);
}

export function measure(out: string, send = 127) {
    console.log('engine macro onset(s) wet/dry(dB) after500ms/dry(dB)');
    for (const engine of ['fluid', 'sc88']) {
        const { rate, samples: dry } = wav(join(out, `${engine}-0.wav`));
        const mix = wav(join(out, `${engine}-${send}.wav`));
        if (rate !== mix.rate || dry.length !== mix.samples.length || dry.length < 2*rate*24) throw Error('Incompatible WAV lengths');
        for (let m = 0; m < 8; m++) {
            const start = 6 * rate * m;
            let d = 0, w = 0, tail = 0, onset = -1;
            for (let i = start; i < start + 6 * rate; i++) {
                const delta = mix.samples[i] - dry[i];
                if (onset < 0 && Math.abs(dry[i]) > 0.001) onset = i;
                d += dry[i] ** 2;
                w += delta ** 2;
                if (onset >= 0 && i >= onset + rate) tail += delta ** 2;
            }
            if (onset < 0 || !Number.isFinite(w/d) || !w) throw Error(`Invalid ${engine} macro ${m}`);
            console.log(engine, m, ((onset-start)/(2*rate)).toFixed(3), (10*Math.log10(w/d)).toFixed(2), (10*Math.log10(tail/d)).toFixed(2));
        }
    }
}
if (import.meta.main) measure(Bun.argv[2], Number(Bun.argv[3] ?? 127));
