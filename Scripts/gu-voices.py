#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the RMP GeneralUser variant. Requires NumPy, ffmpeg and the vendored FluidSynth.
Only GU is sampled. The original bank, ROMs and user files are never modified.
"""
import ctypes as ct
import hashlib
import struct
import subprocess
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
GU = ROOT / 'Vendor/SoundFonts/GeneralUser-GS.sf2'
RATE = 48000
PRIVATE = 129  # FluidSynth bank, outside all incoming MIDI and SF2 drum addresses.
NAMES = ['B.Slide', 'Triangle', 'Cough', 'CalcOrg1', 'Sodium', 'Vein +', 'RandmRun',
         'Oof', 'Cough +', 'Doubt', 'Vodou', 'TnglCaos', 'CalcOrg3', 'Lust', 'Refusal+',
         'DoubtDbl', 'Scud', 'Satya', 'Ping', 'Veld', 'ChoCalcO', 'Ruin St', 'Xe +']
# Keep the source instruments, their velocity zones, modulators and loops for pitch-only edits.
SHIFT = {0:(0,120,-12), 1:(0,112,39), 3:(0,16,12), 8:(0,19,12), 9:(0,86,-12),
         13:(0,103,12), 15:(0,86,-12), 17:(0,9,12), 19:(0,75,12), 20:(8,17,12), 21:(0,18,12)}


class Sampler:
    def __init__(self):
        lib = next((ROOT/'Vendor/Frameworks/FluidSynth.xcframework/macos-arm64').glob('libfluidsynth*.dylib'))
        self.fs = f = ct.CDLL(str(lib))
        f.new_fluid_settings.restype = f.new_fluid_synth.restype = ct.c_void_p
        self.settings = st = ct.c_void_p(f.new_fluid_settings())
        f.fluid_settings_setnum(st, b'synth.sample-rate', ct.c_double(RATE))
        for name in (b'synth.reverb.active', b'synth.chorus.active'):
            f.fluid_settings_setint(st, name, 0)
        self.synth = s = ct.c_void_p(f.new_fluid_synth(st))
        if not s:
            raise RuntimeError('FluidSynth init failed')
        self.font = f.fluid_synth_sfload(s, bytes(GU), 0)
        if self.font < 0:
            raise RuntimeError('GU load failed')
        f.fluid_synth_set_gain(s, ct.c_float(1))
        f.fluid_synth_cc(s, 0, 7, 127)
        f.fluid_synth_cc(s, 0, 91, 0)

    def close(self):
        self.fs.delete_fluid_synth(self.synth)
        self.fs.delete_fluid_settings(self.settings)

    def note(self, pc, key, length, bank=0, velocity=100):
        f, s = self.fs, self.synth
        f.fluid_synth_all_sounds_off(s, 0)
        if f.fluid_synth_program_select(s, 0, self.font, bank, pc):
            raise ValueError((bank, pc))
        key = min(127, max(0, key))
        if f.fluid_synth_noteon(s, 0, key, velocity):
            raise ValueError((bank, pc, key))
        frames = round(length*RATE)
        data = np.empty(((frames+63)//64*64, 2), dtype='<f4')
        ptr = ct.c_void_p(data.ctypes.data)
        if f.fluid_synth_write_float(s, len(data), ptr, 0, 2, ptr, 1, 2):
            raise RuntimeError('offline render failed')
        # Remove center-pan and velocity attenuation: the destination voice applies them again.
        return data[:frames].mean(axis=1, dtype=float) * (2**.5 * (127/100)**2)


def norm(x, ref):
    return x * (np.linalg.norm(ref) / max(1e-10, np.linalg.norm(x)))


def bright(x, db):
    freq = np.fft.rfftfreq(len(x), 1/RATE)
    gain = 10**(db/20*freq**2/(freq**2+1600**2))
    return np.fft.irfft(np.fft.rfft(x)*gain, len(x))


def gate(x, ms, fade):
    return x * np.clip((ms+fade-np.arange(len(x))/48)/fade, 0, 1)**2


def recipe(note, pc, key):
    if pc in (2, 5, 18):
        src, shift, vel, ms, fade, gain = {
            2:(17,0,100,190,35,1), 5:(48,0,127,230,65,1.18), 18:(5,12,100,110,18,1)
        }[pc]
        return gate(note(src, key+shift, (ms+fade)/1000, velocity=vel), ms, fade)*gain
    if pc == 6:  # six 100 ms steps, chosen deterministically per key
        seq = ((0,4,-1,1,-5,6), (0,-2,-4,-2,0,5), (0,0,-4,2,7,-8), (0,9,-3,-6,-3,6))
        steps = seq[(key//12+key%12) % 4]
        return np.concatenate([gate(note(80,key+12+n,.1,1),87,13) for n in steps])
    if pc == 7:  # square lead, down one octave over 600 ms
        x = note(80, key-3, .61, 1)
        offsets = np.cumsum(2**(-np.arange(28800)/28800)) - 1
        return np.interp(offsets, np.arange(len(x)), x)
    if pc in (10, 16):
        if pc == 10:
            y = gate(note(113,key-12,.1),44,56)
            taps, decay = [172,280,354,402,437,460], .78
        else:
            y = gate(note(127,key,.154),82,72)
            taps, decay = [171,322,492], .59
        out = np.pad(y,(0,taps[-1]*48))
        for n, ms in enumerate(taps):
            echo = y if pc == 10 else bright(y, -5-3*n)*.825
            out[ms*48:ms*48+len(y)] += echo*decay**(n+1)
        return out
    if pc in (4,11):
        x = note(80,key+(12 if pc==4 else 0),.8,1)
        y = bright(x, 3 if pc==4 else 11)
        if pc == 11:
            y *= 1 + .9*np.clip(1-np.arange(len(x))/(RATE*.16),0,1)
        return norm(y,x)
    if pc == 22:
        x = note(19,key,.8)
        return norm(np.tanh(x*12/max(1e-9,abs(x).max())),x)
    if pc == 12:  # stationary organ: no rotary modulation
        x = note(18,key,.8)
        freq = 440*2**((key-69)/12)*np.array([.5,1,1.5,2,3,4,5,6,8,10,12])
        freq = freq[freq<19000]
        w = x[2880:18720]
        p = abs(np.fft.rfft(w*np.hanning(len(w)), RATE))**2
        amps = np.array([np.sqrt(p[round(f*.975):round(f*1.025)+1].sum()) for f in freq])
        amps *= 10**(7/20*freq**2/(freq**2+1600**2))
        t = np.arange(len(x))/RATE
        y = sum(a*np.sin(2*np.pi*f*t+.49*j*j) for j,(f,a) in enumerate(zip(freq,amps)))
        return norm(np.tanh(y*2.2/max(abs(y).max(),1e-10))*np.minimum(t/.008,1), x)
    raise ValueError(pc)


def chunk(name, data):
    return name + struct.pack('<I', len(data)) + data + bytes(len(data)%2)


def chunks(data):
    pos = 0
    while pos < len(data):
        name, size = struct.unpack_from('<4sI',data,pos)
        yield name, data[pos+8:pos+8+size]
        pos += 8 + size + size%2


class Bank:
    formats = {'phdr':'20sHHHIII','pbag':'HH','pmod':'HHhHH','pgen':'HH',
               'inst':'20sH','ibag':'HH','igen':'HH','shdr':'20sIIIIIBbHH'}

    def __init__(self):
        raw = GU.read_bytes()
        if hashlib.sha256(raw).hexdigest() != '9575028c7a1f589f5770fccc8cff2734566af40cd26ed836944e9a5152688cfe':
            raise ValueError('unexpected GeneralUser revision')
        self.lists = {v[:4]:v[4:] for _,v in chunks(raw[12:])}
        self.pcm = bytearray(dict(chunks(self.lists[b'sdta']))[b'smpl'])
        self.pdta = dict(chunks(self.lists[b'pdta']))
        for name, fmt in self.formats.items():
            setattr(self,name,list(struct.iter_unpack('<'+fmt,self.pdta[name.encode()]))[:-1])
        self.imod_count = len(self.pdta[b'imod'])//10-1
        self.ph_end = len(self.pbag)
        self.gen_end = len(self.pgen)
        self.mod_end = len(self.pmod)

    def preset(self, pc, name):
        self.phdr.append((name.encode(),pc,PRIVATE,len(self.pbag),0,0,0))

    def copy(self, bank, program, shift=0, delay=0, atten=0):
        # Flatten the preset's global zone only when stacking several copies.
        idx = next(i for i,row in enumerate(self.phdr) if row[1:3]==(program,bank))
        global_zone = {}
        for j in range(self.phdr[idx][3],self.phdr[idx+1][3]):
            g,m = self.pbag[j]
            ge,me = self.pbag[j+1] if j+1<self.ph_end else (self.gen_end,self.mod_end)
            zone = dict(self.pgen[g:ge])
            if delay or atten:
                if 41 not in zone:
                    global_zone = zone
                    continue
                zone = {**global_zone, **zone}
                zone[48] = zone.get(48,0)+atten
                if delay:
                    zone[33] = (round(1200*np.log2(delay/1000))+12000) & 65535
            if 41 in zone and shift:
                zone[51] = (zone.get(51,0)+shift) & 65535
            self.pbag.append((len(self.pgen),len(self.pmod)))
            self.pmod.extend(self.pmod[m:me])
            self.pgen.extend(sorted(zone.items(),key=lambda pair:{43:-2,44:-1,41:100}.get(pair[0],pair[0])))

    def instrument(self, name):
        self.pbag.append((len(self.pgen),len(self.pmod)))
        self.pgen.append((41,len(self.inst)))
        self.inst.append((name.encode(),len(self.ibag)))

    def zone(self, key, low, high, wave, sustain=False):
        if not np.isfinite(wave).all() or abs(wave).max()<1e-7:
            raise ValueError(('bad sample',key,self.inst[-1]))
        start = len(self.pcm)//2
        end = start+len(wave)
        gain = min(1.,.96/abs(wave).max())
        wave = wave*gain
        wave[-240:] *= np.linspace(1,0,240)
        a,b = start+32,end-32
        if sustain:
            # Equal-amplitude crossfade into the loop. Keep the original attack.
            a,b = start+24000,start+36000
            n = 2400
            w = np.linspace(0,1,n)
            wave[b-start-n:b-start] = (1-w)*wave[b-start-n:b-start]+w*wave[a-start-n:a-start]
        self.ibag.append((len(self.igen),self.imod_count))
        self.igen.extend([(43,low+256*high),(38,(-3900 if sustain else -2400)&65535),
                          (54,int(sustain)),(53,len(self.shdr))])
        self.shdr.append((self.inst[-1][0],start,end,a,b,RATE,key,0,0,1))
        self.pcm.extend(np.rint(wave*32767).astype('<i2').tobytes()+bytes(92))

    def write(self, path):
        self.phdr.append((b'EOP',0,0,len(self.pbag),0,0,0))
        self.inst.append((b'EOI',len(self.ibag)))
        self.shdr.append((b'EOS',0,0,0,0,0,0,0,0,0))
        self.pbag.append((len(self.pgen),len(self.pmod)))
        self.ibag.append((len(self.igen),self.imod_count))
        self.pmod.append((0,0,0,0,0))
        self.pgen.append((0,0))
        self.igen.append((0,0))
        for name,fmt in self.formats.items():
            self.pdta[name.encode()] = b''.join(struct.pack('<'+fmt,*r) for r in getattr(self,name))
        self.lists[b'pdta'] = b''.join(chunk(k,v) for k,v in self.pdta.items())
        self.lists[b'sdta'] = chunk(b'smpl',self.pcm)
        path.write_bytes(chunk(b'RIFF',b'sfbk'+b''.join(chunk(b'LIST',k+v) for k,v in self.lists.items())))


def build(path):
    if path.resolve()==GU.resolve():
        raise ValueError('refusing to overwrite the source SoundFont')
    sf = Bank()
    sampler = Sampler()
    try:
        for pc,name in enumerate(NAMES):
            sf.preset(pc,name)
            if pc in SHIFT:
                sf.copy(*SHIFT[pc])
            elif pc==14:
                for shift,delay,atten in [(0,0,16),(-12,21,85),(12,47,60)]:
                    sf.copy(0,14,shift,delay,atten)
            else:
                sf.instrument(name)
                step = 1 if pc in (6,7,10,16) else 3
                for k in range(24,109,step):
                    key = min(96,k) if pc==6 else k
                    y = recipe(sampler.note,pc,key)
                    sf.zone(k,0 if k==24 else k-step//2,127 if k==108 else k+step//2,y,pc in (4,11,12,22))
        sf.preset(120,'XG SFX GU')
        sf.copy(128,56)
        sf.instrument('XG SFX edits')
        raw = sampler.note(56,41,.52,128)
        stretched = subprocess.run(['ffmpeg','-v','error','-f','f32le','-ar','48000','-ac','1',
            '-i','pipe:0','-af','atempo=0.5,atempo=0.5','-f','f32le','pipe:1'],
            input=raw.astype('<f4').tobytes(),capture_output=True,check=True).stdout
        for k,y in [(90,np.frombuffer(stretched,'<f4')[:48000]),(91,sampler.note(127,60,1.6,11)*10**(.3)),
                    (92,sampler.note(125,48,1.6,8))]:
            # Compensate GU's global SFX kit attenuation (50 centibels).
            sf.zone(k,k,k,y*10**(.25))
        sf.write(path)
    finally:
        sampler.close()
    print(hashlib.sha256(path.read_bytes()).hexdigest(),path)


if __name__=='__main__':
    build(Path(sys.argv[1]))
