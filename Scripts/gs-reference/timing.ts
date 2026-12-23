// SPDX-License-Identifier: GPL-3.0-or-later
// bun Scripts/gs-reference/timing.ts ROOT > metrics.json. See README.md for paired WAV layout.
import {readFileSync} from 'node:fs';
const root = Bun.argv[2];
if (!root) throw Error('Provide a directory containing the paired renders');
function wav(path: string) {
    const b = readFileSync(path);
    let rate = 0;
    for (let k = 12; k + 8 <= b.length;) {
        const tag = b.toString('ascii', k, k+4), n = b.readUInt32LE(k+4);
        k += 8;
        if (tag === 'fmt ' && n >= 16 && b.readUInt16LE(k) === 3 && b.readUInt16LE(k+2) === 2 && b.readUInt16LE(k+14) === 32)
            rate = b.readUInt32LE(k+4);
        if (tag === 'data' && rate && n % 8 === 0 && k+n <= b.length) {
            const start = b.byteOffset+k;
            return {rate, pcm: new Float32Array(start % 4 ? b.buffer.slice(start,start+n) : b.buffer,start%4 ? 0 : start,n/4)};
        }
        k += n + (n & 1);
    }
    throw Error('Expected stereo float32 WAV: '+path);
}
function batch(name: string, n: number, count: number, seconds: number, skip: number, wet: boolean) {
    const {rate,pcm:a} = wav(`${root}/${name}/0.wav`), {rate:r,pcm:b} = wav(`${root}/${name}/${n}.wav`);
    if (rate !== r || Math.min(a.length,b.length) < 2*rate*seconds*count) throw Error('Incompatible WAV pair '+name);
    return Array.from({length:count}, (_,i) => {
        const first = Math.round((i*seconds+skip)*rate)*2, end = (i+1)*seconds*rate*2;
        let dry = 0, output = 0;
        const lag = [], onset = [];
        for (let c = 0; c < 2; c++) {
            let p = 0, q = 0, ap = 0, bp = 0;
            for (let j = first+c; j < end; j+=2) {
                const x = a[j], y = wet ? b[j]-x : b[j];
                dry += x*x; output += y*y;
                if (Math.abs(x)>p) { p=Math.abs(x); ap=j; }
                if (Math.abs(y)>q) { q=Math.abs(y); bp=j; }
            }
            if (!(p && q)) throw Error(`Silent lane ${name}/${i}/${c}`);
            // A peak lag can jump by a whole echo or change with timbre. Also measure
            // first crossing of -30 dB relative to the lane's own peak.
            let u=first+c;
            while (Math.abs(a[u]) < p*0.0316227766) u+=2;
            // A preceding one-second tap can ring into the next three-second
            // slot. It is not the next preset's attack. Leave energy untouched.
            let v=wet ? u : first+c;
            while (Math.abs(wet ? b[v]-a[v] : b[v]) < q*0.0316227766) v+=2;
            lag.push((bp-ap)*500/rate);
            onset.push([(u-c)*500/rate-i*seconds*1000,(v-c)*500/rate-i*seconds*1000]);
        }
        if (!Number.isFinite(dry+output)) throw Error('Nonfinite samples');
        return {name,i,gain:10*Math.log10(output/dry),lag,onset};
    });
}
const data = [...batch('level',1,24,2,0.73,false),...batch('drums',1,33,2,0.73,false),
    ...batch('keys',1,47,2,0.73,false),...batch('efx',1,64,4,0.9,false)];
for (const n of [32,64,127,12]) data.push(...batch('c'+n,n===12 ? 64 : n,18,3,0,true));
for (const p of ['p0','repeat','p13','p75','p115','k0','k12','k115'])
    data.push(...batch(p,p.startsWith('k')?40:127,8,3,0,true));
console.log(JSON.stringify(data));
