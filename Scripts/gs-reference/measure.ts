// SPDX-License-Identifier: GPL-3.0-or-later
// Offline measurement only. No upstream DSP code or data is bundled with the player.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { cases } from "./cases";

const { values } = parseArgs({
    args: Bun.argv.slice(2),
    options: { source: { type: "string" }, "raw-dir": { type: "string" } },
    allowPositionals: false,
});
if (!values.source) {
    throw new Error("Usage: bun --no-install Scripts/gs-reference/measure.ts --source <spessasynth_core> [--raw-dir <new directory>]");
}
const src = resolve(values.source, "src");
const rawDir = values["raw-dir"];
const commit = "4a6935c3fedc48eb47b378d462e4bd26529c7779";
const blockFrames = 128;
const sampleRates = [32000, 44100, 48000, 96000];

// Also works on the supplied archive extraction, which has no .git directory.
const hash = createHash("sha256");
for (const file of [...new Bun.Glob("**/*.ts").scanSync({ cwd: src })].sort()) {
    hash.update(file + "\0").update(readFileSync(join(src, file))).update("\0");
}
const sourceSHA256 = hash.digest("hex");
assert.equal(sourceSHA256, "c693ee1da7ae5a5e90e4dd8bc20a98955e6a0c6112bf543d7ca46bc93f224195",
    `Expected unmodified spessasus/spessasynth_core ${commit} in ${src}`);
const root = join(src, "synthesizer/audio_engine/effects");
const { GS_EFFECT_LIST } = await import(join(root, "gs/implementation/dsp/effect_list.ts"));
const { DelayMemory } = await import(join(root, "dsp/delay_memory.ts"));

// Inspect the pinned build's actual parameter storage: the insertion wrapper's
// snapshot records requests even if a processor rejects an illegal value.
interface Effect {
    type: number;
    parameters: Uint8Array;
    reset(): void;
    setParameter(index: number, value: number): void;
    process(l: Float32Array, r: Float32Array, outL: Float32Array, outR: Float32Array, count: number): void;
}
type Constructor = new (rate: number, memory: unknown) => Effect;
type Stereo = [Float32Array, Float32Array];
const processors = new Map<string, Constructor>();
for (const C of GS_EFFECT_LIST as Constructor[]) {
    const type = new C(48000, new DelayMemory()).type.toString(16).padStart(4, "0");
    assert(!processors.has(type), `Duplicate processor: ${type}`);
    processors.set(type, C);
}
assert.equal(cases.length, 65);
assert.deepEqual([...processors.keys()].sort(), cases.map(([type]) => type));
const effects = cases.map(([type, name, probe], number) => {
    const C = processors.get(type)!;
    assert.equal(C.name, "GS" + name, `Incorrect processor for ${type}`);
    const effect = new C(48000, new DelayMemory());
    effect.reset();
    const defaults = Array.from(effect.parameters);
    assert(defaults.length === 20 && defaults.every(v => v <= 127), type);
    assert.equal(!!probe, number !== 0, type);
    if (!probe) return { number, type, name, defaults };
    const [index, label, value] = probe;
    assert(Number.isInteger(index) && index >= 0 && index < 20, type);
    assert(Number.isInteger(value) && value >= 0 && value <= 127 && value !== defaults[index], type);
    return { number, type, name, defaults, probe: { index, label, value } };
});

function stimulus(rate: number): Stereo {
    const l = new Float32Array(2 * rate), r = new Float32Array(2 * rate);
    l[0] = 0.75;
    r[17] = -0.5;
    let seed = 0x8842;
    function noise() {
        seed ^= seed << 13;
        seed ^= seed >>> 17;
        seed ^= seed << 5;
        return seed / 2147483648;
    }
    for (let i = Math.round(rate / 40); i < rate / 2; i++) {
        const t = 2 * Math.PI * i / rate;
        l[i] = 0.25 * Math.sin(223 * t) + 0.12 * Math.sin(997 * t) + 0.05 * noise();
        r[i] = 0.18 * Math.sin(313 * t) + 0.09 * Math.sin(2309 * t) + 0.05 * noise();
    }
    return [l, r];
}

function render(effect: Effect, [l, r]: Stereo): Stereo {
    // Detect processors failing to overwrite the whole block, including short final blocks.
    const outL = new Float32Array(l.length).fill(NaN), outR = new Float32Array(l.length).fill(NaN);
    for (let i = 0; i < l.length; i += blockFrames) {
        const end = Math.min(i + blockFrames, l.length);
        effect.process(l.subarray(i, end), r.subarray(i, end),
            outL.subarray(i, end), outR.subarray(i, end), end - i);
    }
    return [outL, outR];
}

function measure(audio: Stereo, rate: number, file?: string) {
    const frames = audio[0].length, startTail = rate / 2;
    const raw = Buffer.allocUnsafe(frames * 8);
    const channels = audio.map((samples, c) => {
        let peak = 0, peakFrame = 0, energy = 0, tail = 0;
        for (let i = 0; i < frames; i++) {
            const x = samples[i];
            raw.writeFloatLE(x, i * 8 + c * 4);
            if (Math.abs(x) > peak) { peak = Math.abs(x); peakFrame = i; }
            energy += x * x;
            if (i >= startTail) tail += x * x;
        }
        assert(Number.isFinite(energy), `${rate} Hz: non-finite output (${file ?? "probe"}, channel ${c})`);
        return { peak, peakFrame, rms: Math.sqrt(energy / frames), tailRMS: Math.sqrt(tail / (frames - startTail)) };
    });
    assert(channels.some(c => c.peak > 0), `${rate} Hz: silence (${file ?? "probe"})`);
    if (rawDir && file) writeFileSync(join(rawDir, file), raw, { flag: "wx" });
    return { channels, sha256: createHash("sha256").update(raw).digest("hex") };
}

function run(sampleRate: number) {
    const input = stimulus(sampleRate);
    const source = measure(input, sampleRate, `input-${sampleRate}.f32le`);
    const unique = new Set<string>();
    const results = effects.map(({ type, defaults, probe }) => {
        const C = processors.get(type)!;
        function fresh() {
            const effect = new C(sampleRate, new DelayMemory());
            effect.reset();
            assert.equal(effect.type, parseInt(type, 16));
            assert.deepEqual(Array.from(effect.parameters), defaults, `${type}: defaults at ${sampleRate} Hz`);
            return effect;
        }
        const audio = render(fresh(), input);
        const preset = measure(audio, sampleRate, `output-${sampleRate}-${type}.f32le`);
        assert(!unique.has(preset.sha256), `${type}: duplicate default output at ${sampleRate} Hz`);
        unique.add(preset.sha256);
        if (!probe) {
            // Thru still includes the GS output stage.
            assert(audio.every((ch, c) => ch.every((x, i) => x === Math.fround(input[c][i] * (127 / 128) ** 4))));
            return { type, preset };
        }
        const effect = fresh();
        effect.setParameter(probe.index, probe.value);
        assert.equal(effect.parameters[probe.index], probe.value, `${type}: rejected ${probe.label}`);
        const modified = render(effect, input);
        const changed = measure(modified, sampleRate, `changed-${sampleRate}-${type}.f32le`);
        let squaredError = 0;
        for (const c of [0, 1]) {
            for (let i = 0; i < audio[c].length; i++) squaredError += (modified[c][i] - audio[c][i]) ** 2;
        }
        const deltaRMS = Math.sqrt(squaredError / (2 * audio[0].length));
        assert(deltaRMS > 0, `${type}: ineffective ${probe.label} at ${sampleRate} Hz`);
        return { type, preset, changed, deltaRMS };
    });
    assert.equal(measure(input, sampleRate).sha256, source.sha256, "Processor modified shared input");
    return { sampleRate, frames: input[0].length, tailStart: sampleRate / 2, input: source, results };
}

if (rawDir !== undefined) mkdirSync(rawDir);
const report = { commit, sourceSHA256, bun: Bun.version, blockFrames, effects, rates: sampleRates.map(run) };
console.log(JSON.stringify(report, null, 2));
