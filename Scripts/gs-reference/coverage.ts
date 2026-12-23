// SPDX-License-Identifier: GPL-3.0-or-later
// bun Scripts/gs-reference/coverage.ts NEW_DIR 88EmuCli ROM_DIR efx|drums|keys|level
// Paired measurements: compare on/off ratios within a device, not waveform differences between banks.
import {mkdirSync,readFileSync,writeFileSync} from 'node:fs';
const [out,emu,rom,mode] = Bun.argv.slice(2);
if (!out || !emu || !rom || !['efx','drums','keys','level'].includes(mode)) throw Error('Expected NEW_DIR 88EmuCli ROM_DIR efx|drums|keys|level');
mkdirSync(out);
const defs=readFileSync('Sources/MidiCompat/State/GSInsertionProgram.swift','utf8');
const codes=[...defs.matchAll(/0x([\dA-F]{4}): "([^"]+)"/g)];
if(new Set(codes.map(m=>m[1])).size!==64) throw Error('Expected 64 programs');
const drums=mode!=='efx', seconds=drums?2:4;
const controls = [0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1c,0x1d,0x1e,0x1f];
const probes=mode==='keys' ? Array.from({length:47},(_,i)=>({key:35+i,nrpn:0,code:0,name:'velocity',lo:64,hi:112})) :
    mode==='level' ? [16,32,48,64,80,96,112,127].flatMap(hi=>[36,38,42].map(key=>({key,nrpn:26,code:0,name:'level',lo:127,hi}))) :
    drums ? controls.flatMap((nrpn,i)=>[36,38,42].map(key=>({key,nrpn,code:0,name:nrpn.toString(16),lo:[64,64,64,64,64,64,127,64,0,0,0][i],hi:[32,96,96,32,76,96,64,32,127,127,127][i]}))) : codes.map(m=>({key:72,nrpn:0,code:parseInt(m[1],16),name:m[2],lo:0,hi:1}));
function track(high:boolean) {
    const bytes:number[]=[];
    function event(ms:number,...data:number[]) {
        if(ms>=128)bytes.push(128|(ms>>7));
        bytes.push(ms&127,...data);
    }
    function dt1(ms:number,...data:number[]) {
        event(ms,240,data.length+6,65,16,66,18,...data,(-data.reduce((a,b)=>a+b,0))&127,247);
    }
    for(const [i,p] of probes.entries()) {
        const v=high?p.hi:p.lo;
        if(drums) {
            dt1(i?900:0,64,0,127,0);
            event(500,201,0);
            for(let j=0;j<3;j++)event(10,185,[91,93,94][j],p.nrpn===29+j?100:0);
            if (p.nrpn) {
                event(10,185,99,p.nrpn); event(10,185,98,p.key); event(10,185,6,v);
            }
            event(p.nrpn?240:270,153,p.key,p.nrpn?105:v); event(300,137,p.key,0);
        } else {
            dt1(i?2900:200,64,3,0,p.code>>8,p.code&127);
            dt1(60,64,3,23,0,0,0);dt1(60,64,65,34,v);
            event(60,192,115);for(const cc of [91,93,94])event(10,176,cc,0);
            event(590,144,p.key,105);event(300,128,p.key,0);
        }
    }
    event(drums?900:2900,255,47,0);
    return Buffer.from([77,84,104,100,0,0,0,6,0,0,0,1,1,244,77,84,114,107,0,0,bytes.length>>8,bytes.length&255,...bytes]);
}
for(const v of [0,1])writeFileSync(`${out}/${v}.mid`,track(!!v));
function render(sc:boolean,v:number) {
    const mid=`${out}/${v}.mid`, wav=`${out}/${sc?'sc':'fluid'}-${v}.wav`;
    const args=sc?[emu,'--device','sc88pro','--rom-dir',rom,'--gain','1','--bits','32','--quiet',mid,'--output',wav]:['.build/release/midi-cli','render',mid,'-o',wav,'--backend','fluidsynth','--sf2','Vendor/SoundFonts/GeneralUser-GS.sf2','--standard','gs','--format','float32','--raw'];
    const job=Bun.spawnSync([...args,'--max-seconds',String(seconds*probes.length)]);
    if(!job.success)throw Error(job.stderr.toString().slice(-500));
    const b=readFileSync(wav),fmt=b.indexOf('fmt ')+8,data=b.indexOf('data')+8;
    if(fmt<8||data<8||b.readUInt16LE(fmt)!==3||b.readUInt16LE(fmt+2)!==2||b.readUInt16LE(fmt+14)!==32)throw Error('Expected stereo float WAV');
    return {rate:b.readUInt32LE(fmt+4),samples:new Float32Array(b.buffer,b.byteOffset+data,b.readUInt32LE(data-4)/4)};
}
function measure(sc:boolean) {
    const {rate,samples:a}=render(sc,0), {rate:r,samples:b}=render(sc,1);
    if(rate!==r || Math.min(a.length,b.length)<rate*2*seconds*probes.length)throw Error('Short WAV');
    return probes.map((p,i)=>{
        const start=Math.round(rate*(i*seconds+(drums?0.73:0.9)))*2, end=rate*(i+1)*seconds*2;
        let al=0,ar=0,bl=0,br=0,d=0;
        for(let j=start;j<end;j+=2){al+=a[j]**2;ar+=a[j+1]**2;bl+=b[j]**2;br+=b[j+1]**2;d+=(b[j]-a[j])**2+(b[j+1]-a[j+1])**2;}
        if(!(al+ar>0&&bl+br>0))throw Error(`Silent probe ${i}`);
        const db=(n:number)=>10*Math.log10(n);
        return {gain:db((bl+br)/(al+ar)),balance:db(bl/br)-db(al/ar),difference:d?db(d/(al+ar)):null,
            lowRMS:db((al+ar)/(end-start)),highRMS:db((bl+br)/(end-start))};
    });
}
const fluid=measure(false), sc=measure(true);
writeFileSync(`${out}/results.json`,JSON.stringify(probes.map((p,i)=>({...p,sc:sc[i],fluid:fluid[i]})),null,2));
console.log(mode,probes.length,'paired probes');
