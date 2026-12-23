// SPDX-License-Identifier: GPL-3.0-or-later
// Compare missing GS variations to their sub-capital, capital and previous program.
// Build midi-cli first. MIDI_PLAYER_ROLAND_ROM must point to private ROMs; keep output local.
import {mkdirSync,readFileSync,writeFileSync} from 'node:fs';
const out = Bun.argv[2];
if (!out || !process.env.MIDI_PLAYER_ROLAND_ROM) throw Error('Provide a new output path and MIDI_PLAYER_ROLAND_ROM');
mkdirSync(out);
const tr:number[] = [0,240,10,65,16,66,18,64,0,127,0,65,247];
// 500 ticks/s. Each one-second slot first selects a known instrument as a sentinel.
const previous = Number(Bun.argv[3] ?? 73);
if (!Number.isInteger(previous) || previous < 0 || previous > 127) throw Error('Invalid sentinel program');
const banks = [0,8,9,15,63,0];
const notes = [[48,72],[60,100],[72,114]];
const programs = [0,40,80];
console.log("model pc note velocity capital bank8 bank9 bank15 bank63 previous");
for (const pc of programs) for (const [note,v] of notes) for (const [i,bank] of banks.entries()) {
    tr.push(0,176,91,0,0,176,93,0,0,176,0,0,0,192,previous,
        24,176,0,bank,0,176,32,0,0,192,i===5?previous:pc,26,144,note,v,
        0x81,72,128,note,0,100,176,120,0);
    tr.push(0x81,22,176,64,0); // 150 ticks
}
tr.push(0,255,47,0);
const file=out+'/variation.mid';
writeFileSync(file,Buffer.from([77,84,104,100,0,0,0,6,0,0,0,1,0,250,77,84,114,107,0,0,tr.length>>8,tr.length&255,...tr]));
for(const model of ['sc88pro','sc55mkii','fluidsynth']) {
    const wav=out+'/'+model+'.wav';
    const job=Bun.spawnSync(['.build/release/midi-cli','render',file,'--standard','gs','--backend',model==='fluidsynth'?model:'emu88','--format','float32','--raw','-o',wav],{env:{...process.env,MIDI_PLAYER_ROLAND_MODEL:model}});
    if(!job.success) throw Error(job.stderr.toString());
    const bytes=readFileSync(wav), start=bytes.indexOf('data')+8;
    if(start<8 || bytes.readUInt32LE(24)!==48000 || bytes.readUInt16LE(34)!==32) throw Error('Expected Float32 stereo 48kHz');
    let slot=0;
    for (const pc of programs) for(const [note,v] of notes) {
        const levels=banks.map(()=>{
            let energy=0;
            for(let i=0;i<38400;i++) energy+=bytes.readFloatLE(start+(slot*96000+14400+i)*4)**2;
            slot++; return (10*Math.log10(energy/38400)).toFixed(1);
        });
        console.log(model,pc,note,v,...levels);
    }
}
