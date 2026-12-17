//! Voice pool and MIDI front end.
//!
//! A real OPL3 has 18 two-operator channels, and a four-operator voice must
//! occupy a fixed pair of them. Here the budget is the same count, but a
//! voice is not pinned to a hardware channel number. That removes the
//! pairing traps. Chip-wide rhythm mode remains available as a policy.

use crate::bank::{builtin, BankSet, VoiceKind, VoicePatch};
use crate::midi::{pan_gains, Channel, PanLaw, VolumeModel};
use crate::operator::{db_to_amp, feedback_amount, hardware_pitch, Operator};
use crate::rhythm::{shape, Noise, RhythmKind, RhythmMode};
use crate::wopl::{self, WoplError};

const MAX_CHIPS: u8 = 6;
const VOICES_PER_CHIP: usize = 18;
const MAX_SLOTS: usize = MAX_CHIPS as usize * VOICES_PER_CHIP;
/// Cycles a full-scale modulator (±1) swings the next operator.
/// The chip's linear peak is 8168. That value is halved, then added to a
/// 10-bit phase where 1024 steps are one cycle: 8168 / 2 / 1024.
const MOD_INDEX: f32 = 8168.0 / 2.0 / 1024.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PitchGrid {
    /// 10-bit f-number and 3-bit block, which is the chip.
    Hardware,
    /// Exact MIDI pitch.
    Continuous,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlankPolicy {
    /// If the selected instrument is empty, try MSB 0 LSB 0 in the same list.
    FallbackBank0,
    Silence,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OverflowPolicy {
    /// Same note retriggers. Otherwise drop a released voice, then the quietest.
    Steal,
    /// Reuse the oldest voice of the same program and slide the pitch.
    Arpeggio,
}

/// WOPL names operator 0 as the carrier. Some edited banks store the
/// modulator first. This swaps both pairs when loading a note.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpOrder {
    CarrierFirst,
    ModulatorFirst,
}

#[derive(Clone, Copy, Debug)]
pub struct Policies {
    pub pitch_grid: PitchGrid,
    pub pan_law: PanLaw,
    pub blank: BlankPolicy,
    pub overflow: OverflowPolicy,
    pub volume: VolumeModel,
    pub op_order: OpOrder,
    pub rhythm: RhythmMode,
}

impl Default for Policies {
    fn default() -> Self {
        Self {
            pitch_grid: PitchGrid::Hardware,
            pan_law: PanLaw::Continuous,
            blank: BlankPolicy::FallbackBank0,
            overflow: OverflowPolicy::Steal,
            volume: VolumeModel::native(),
            op_order: OpOrder::CarrierFirst,
            rhythm: RhythmMode::PerVoice,
        }
    }
}

struct Slot {
    active: bool,
    releasing: bool,
    sustain_hold: bool,
    sostenuto_hold: bool,
    delay_on: u32,
    delay_off: u32,
    ops: [Operator; 4],
    kind: VoiceKind,
    rhythm: Option<RhythmKind>,
    fb1: u8,
    fb2: u8,
    conn1: u8,
    conn2: u8,
    stereo: u8,
    midi_ch: u8,
    note: u8,
    program: u8,
    velocity: i16,
    age: u64,
    partner: Option<u8>,
    /// Second half of a 4-op or pseudo-4-op voice. Reserves budget only.
    budget: bool,
    glide: f32,
    target: f32,
    detune: f32,
    offset2: f32,
    pan_l: f32,
    pan_r: f32,
    last_amp: f32,
    level_db: f32,
    mod_level_db: f32,
    /// Smoothed smart-clarity scales for the two operator pairs.
    /// 1.0 is the chip amount. A live change eases over about 30 ms.
    clarity_fb: [f32; 2],
    clarity_level: [f32; 2],
}

impl Slot {
    fn empty() -> Self {
        Self {
            active: false,
            releasing: false,
            sustain_hold: false,
            sostenuto_hold: false,
            delay_on: 0,
            delay_off: 0,
            ops: [
                Operator::new(crate::operator::OpRegs::default()),
                Operator::new(crate::operator::OpRegs::default()),
                Operator::new(crate::operator::OpRegs::default()),
                Operator::new(crate::operator::OpRegs::default()),
            ],
            kind: VoiceKind::TwoOp,
            rhythm: None,
            fb1: 0,
            fb2: 0,
            conn1: 0,
            conn2: 0,
            stereo: 0x30,
            midi_ch: 0,
            note: 0,
            program: 0,
            velocity: 0,
            age: 0,
            partner: None,
            budget: false,
            glide: 60.0,
            target: 60.0,
            detune: 0.0,
            offset2: 0.0,
            pan_l: 0.707,
            pan_r: 0.707,
            last_amp: 0.0,
            level_db: 0.0,
            mod_level_db: 0.0,
            clarity_fb: [1.0, 1.0],
            clarity_level: [1.0, 1.0],
        }
    }
}

pub struct Engine {
    sample_rate: f32,
    chips: u8,
    drum_channel: u8,
    policies: Policies,
    banks: BankSet,
    channels: [Channel; 16],
    slots: Vec<Slot>,
    forced_melodic: Option<usize>,
    forced_percussion: Option<usize>,
    noise: Noise,
    vib_phase: f32,
    trem_phase: f32,
    deep_tremolo: bool,
    deep_vibrato: bool,
    age: u64,
    /// 0 is the chip render. 1 eases voices that would buzz or sit on
    /// the others. Values in between scale that ease.
    smart_clarity: f32,
    /// Honky-tonk modulator ×0.75. On keeps today's sound.
    honky_trim: bool,
    /// Modulator tremolo at half depth. On keeps today's sound.
    mod_tremolo_trim: bool,
    /// Set when a panic crossed a call. Later renders stay silent.
    failed: bool,
}

impl Engine {
    /// Control thread only. Builds the voice pool and the built-in bank.
    pub fn new(sample_rate: f32) -> Self {
        let mut slots = Vec::with_capacity(MAX_SLOTS);
        for _ in 0..MAX_SLOTS {
            slots.push(Slot::empty());
        }
        let mut engine = Self {
            sample_rate: sample_rate.max(1.0),
            chips: 4,
            drum_channel: 9,
            policies: Policies::default(),
            banks: builtin(),
            channels: std::array::from_fn(|_| Channel::new(2)),
            slots,
            forced_melodic: None,
            forced_percussion: None,
            noise: Noise::new(),
            vib_phase: 0.0,
            trem_phase: 0.0,
            deep_tremolo: false,
            deep_vibrato: false,
            age: 1,
            smart_clarity: 0.0,
            honky_trim: true,
            mod_tremolo_trim: true,
            failed: false,
        };
        engine.restore_levels();
        engine
    }

    /// Control thread only. Does not allocate, but it is not an RT call:
    /// the render thread must not change the rate mid-block.
    pub fn set_sample_rate(&mut self, sample_rate: f32) {
        self.sample_rate = sample_rate.max(1.0);
    }

    pub fn sample_rate(&self) -> f32 {
        self.sample_rate
    }

    /// Control thread only. Voices past the new budget are silenced.
    pub fn set_chips(&mut self, count: u8) {
        self.chips = count.clamp(1, MAX_CHIPS);
        let limit = self.audible();
        for (i, slot) in self.slots.iter_mut().enumerate() {
            if i >= limit && slot.active {
                kill(slot);
            }
        }
    }

    pub fn chips(&self) -> u8 {
        self.chips
    }

    /// How far the smart clarity mode is open. 0 leaves the chip render.
    /// 1 applies the full ease on voices that would buzz or cover the rest.
    /// It can change between renders. A note that is already sounding
    /// glides to the new depth in about 30 ms.
    pub fn set_smart_clarity(&mut self, amount: f32) {
        self.smart_clarity = amount.clamp(0.0, 1.0);
    }

    pub fn smart_clarity(&self) -> f32 {
        self.smart_clarity
    }

    /// Both older trims together. The default is on. Off leaves them at the
    /// chip amount, and smart clarity then judges honky-tonk too.
    pub fn set_legacy_timbre_trim(&mut self, enabled: bool) {
        self.honky_trim = enabled;
        self.mod_tremolo_trim = enabled;
    }

    pub fn legacy_timbre_trim(&self) -> bool {
        self.honky_trim && self.mod_tremolo_trim
    }

    /// Honky-tonk modulator ×0.75. Default on. Does not allocate.
    pub fn set_honky_trim(&mut self, enabled: bool) {
        self.honky_trim = enabled;
    }

    pub fn honky_trim(&self) -> bool {
        self.honky_trim
    }

    /// Modulator tremolo at half the chip depth. Default on. Does not allocate.
    pub fn set_mod_tremolo_trim(&mut self, enabled: bool) {
        self.mod_tremolo_trim = enabled;
    }

    pub fn mod_tremolo_trim(&self) -> bool {
        self.mod_tremolo_trim
    }

    pub(crate) fn is_failed(&self) -> bool {
        self.failed
    }

    pub(crate) fn mark_failed(&mut self) {
        self.failed = true;
    }

    pub fn set_policies(&mut self, policies: Policies) {
        self.policies = policies;
    }

    pub fn policies(&self) -> Policies {
        self.policies
    }

    pub fn set_drum_channel(&mut self, channel: u8) {
        if channel < 16 {
            self.drum_channel = channel;
        }
    }

    /// Control thread only. Parsing a bank allocates.
    pub fn load_wopl(&mut self, data: &[u8]) -> Result<(), WoplError> {
        let set = wopl::parse(data)?;
        self.apply_bank_set(set);
        Ok(())
    }

    pub fn load_wopl_file(&mut self, path: &std::path::Path) -> Result<(), String> {
        let data = std::fs::read(path).map_err(|e| e.to_string())?;
        self.load_wopl(&data).map_err(|e| format!("{e:?}"))
    }

    pub fn restore_builtin(&mut self) {
        self.apply_bank_set(builtin());
    }

    fn apply_bank_set(&mut self, set: BankSet) {
        self.deep_tremolo = set.deep_tremolo;
        self.deep_vibrato = set.deep_vibrato;
        self.policies.volume = VolumeModel::from_wopl_id(set.volume_model_id);
        if set.mt32_defaults {
            for ch in &mut self.channels {
                ch.bend_range = 12;
            }
        }
        self.banks = set;
        self.forced_melodic = None;
        self.forced_percussion = None;
    }

    pub fn bank_count(&self) -> usize {
        self.banks.melodic.len() + self.banks.percussion.len()
    }

    pub fn bank_name(&self, index: usize) -> Option<&str> {
        self.bank_at(index).map(|b| b.name.as_str())
    }

    pub fn select_bank(&mut self, index: usize) -> bool {
        if index < self.banks.melodic.len() {
            self.forced_melodic = Some(index);
            let bank = &self.banks.melodic[index];
            for ch in &mut self.channels {
                ch.bank_msb = bank.msb;
                ch.bank_lsb = bank.lsb;
            }
            true
        } else {
            let p = index - self.banks.melodic.len();
            if p < self.banks.percussion.len() {
                self.forced_percussion = Some(p);
                true
            } else {
                false
            }
        }
    }

    fn bank_at(&self, index: usize) -> Option<&crate::bank::Bank> {
        if index < self.banks.melodic.len() {
            self.banks.melodic.get(index)
        } else {
            self.banks.percussion.get(index - self.banks.melodic.len())
        }
    }

    pub fn reset(&mut self, bend_semitones: u8) {
        self.all_sound_off();
        for ch in &mut self.channels {
            ch.reset_controllers(bend_semitones);
        }
    }

    pub fn note_on(&mut self, ch: u8, note: u8, velocity: u8) {
        if ch >= 16 || note >= 128 {
            return;
        }
        if velocity == 0 {
            self.note_off(ch, note);
            return;
        }
        let percussion = ch == self.drum_channel;
        if self.policies.rhythm == RhythmMode::ChipWide && !percussion && self.drums_sounding() {
            return;
        }
        // GM drums pick the instrument from the note key, not the program.
        let program = if percussion { note } else { self.channels[ch as usize].program };
        let Some(inst) = self.resolve(percussion, ch, program) else {
            return;
        };
        if inst.is_blank() {
            return;
        }
        self.channels[ch as usize].held[note as usize] = true;
        if self.policies.overflow == OverflowPolicy::Arpeggio {
            if let Some(idx) = self.arpeggio_target(ch, self.channels[ch as usize].program) {
                self.retarget(idx, note);
                return;
            }
        }
        if let Some(idx) = self.find_note(ch, note) {
            self.start_slot(idx, ch, note, velocity, &inst, true);
            return;
        }
        let cost = inst.slot_cost();
        let Some(primary) = self.allocate(cost) else {
            return;
        };
        self.start_slot(primary, ch, note, velocity, &inst, false);
    }

    pub fn note_off(&mut self, ch: u8, note: u8) {
        if ch >= 16 || note >= 128 {
            return;
        }
        self.channels[ch as usize].held[note as usize] = false;
        let idx = self.find_note(ch, note);
        let Some(idx) = idx else {
            return;
        };
        let hold = self.channels[ch as usize].sustain || self.slots[idx as usize].sostenuto_hold;
        if hold {
            if self.channels[ch as usize].sustain {
                self.slots[idx as usize].sustain_hold = true;
            }
            return;
        }
        self.begin_release(idx);
    }

    pub fn control(&mut self, ch: u8, cc: u8, value: u8) {
        if ch >= 16 {
            return;
        }
        match cc {
            0 => {
                self.channels[ch as usize].bank_msb = value;
                self.forced_melodic = None;
                self.forced_percussion = None;
            }
            32 => {
                self.channels[ch as usize].bank_lsb = value;
                self.forced_melodic = None;
                self.forced_percussion = None;
            }
            1 => self.channels[ch as usize].mod_wheel = value,
            5 => self.channels[ch as usize].portamento_time = value,
            7 => self.channels[ch as usize].volume = value,
            10 => self.channels[ch as usize].pan = value,
            11 => self.channels[ch as usize].expression = value,
            64 => {
                let was = self.channels[ch as usize].sustain;
                self.channels[ch as usize].sustain = value >= 64;
                if was && value < 64 {
                    self.release_pedal(ch, true);
                }
            }
            65 => self.channels[ch as usize].portamento = value >= 64,
            66 => {
                let was = self.channels[ch as usize].sostenuto;
                let down = value >= 64;
                self.channels[ch as usize].sostenuto = down;
                if down && !was {
                    self.capture_sostenuto(ch);
                }
                if !down {
                    self.release_pedal(ch, false);
                }
            }
            67 => self.channels[ch as usize].soft = value >= 64,
            100 => self.channels[ch as usize].rpn_lsb = value,
            101 => self.channels[ch as usize].rpn_msb = value,
            6 => {
                self.channels[ch as usize].data_msb = value;
                if self.channels[ch as usize].rpn_msb == 0 && self.channels[ch as usize].rpn_lsb == 0 {
                    self.channels[ch as usize].bend_range = value;
                }
            }
            38 => {}
            120 => self.silence_channel(ch),
            121 => {
                let range = self.channels[ch as usize].bend_range;
                self.channels[ch as usize].reset_controllers(range);
            }
            123 => self.notes_off_channel(ch),
            _ => {}
        }
        self.refresh_levels(ch);
    }

    pub fn program(&mut self, ch: u8, program: u8) {
        if ch < 16 {
            self.channels[ch as usize].program = program;
        }
    }

    pub fn pitch_bend(&mut self, ch: u8, value: u16) {
        if ch < 16 {
            self.channels[ch as usize].bend = value.min(16383);
        }
    }

    pub fn channel_pressure(&mut self, ch: u8, pressure: u8) {
        if ch < 16 {
            self.channels[ch as usize].pressure = pressure;
        }
    }

    pub fn key_pressure(&mut self, ch: u8, note: u8, pressure: u8) {
        if ch < 16 && note < 128 {
            self.channels[ch as usize].key_pressure[note as usize] = pressure;
        }
    }

    pub fn all_notes_off(&mut self) {
        for ch in 0..16 {
            self.notes_off_channel(ch);
        }
    }

    /// Voices currently making sound or waiting to start. Budget partners are not counted.
    pub fn sounding_notes(&self) -> usize {
        self.slots.iter().filter(|s| s.active && !s.budget).count()
    }

    pub fn all_sound_off(&mut self) {
        for slot in &mut self.slots {
            kill(slot);
        }
    }

    pub fn render(&mut self, left: &mut [f32], right: &mut [f32]) {
        let n = left.len().min(right.len());
        for s in &mut left[..n] {
            *s = 0.0;
        }
        for s in &mut right[..n] {
            *s = 0.0;
        }
        for i in 0..n {
            let (l, r) = self.tick();
            left[i] = mix_down(l);
            right[i] = mix_down(r);
        }
    }

    fn tick(&mut self) -> (f32, f32) {
        let sr = self.sample_rate;
        self.vib_phase = (self.vib_phase + 6.1 / sr).fract();
        self.trem_phase = (self.trem_phase + 3.7 / sr).fract();
        let vib_lfo = (self.vib_phase * std::f32::consts::TAU).sin();
        let trem = (1.0 - (self.trem_phase * std::f32::consts::TAU).sin()) * 0.5;
        // YMF262: tremolo is 1 dB, or 4.8 dB when the bank asks for the deep setting.
        let trem_depth = if self.deep_tremolo { 4.8 } else { 1.0 };
        let trem_db = trem * trem_depth;
        // Published vibrato is about ±7 cents, or ±14 when the bank asks for deep.
        // 0.014 here was a frequency ratio, then shrunk again by the mod wheel,
        // so a piano with the vibrato bit sat almost still.
        let vib_depth = if self.deep_vibrato { 0.0081 } else { 0.00405 };
        let limit = self.audible();
        let mut mix_l = 0.0f32;
        let mut mix_r = 0.0f32;
        for i in 0..limit {
            if !self.slots[i].active || self.slots[i].budget {
                continue;
            }
            if self.slots[i].delay_on > 0 {
                self.slots[i].delay_on -= 1;
                if self.slots[i].delay_on == 0 {
                    key_on_ops(&mut self.slots[i]);
                }
                continue;
            }
            let ch = self.slots[i].midi_ch as usize;
            let channel = &self.channels[ch];
            let portamento = channel.portamento;
            let portamento_time = channel.portamento_time;
            let bend = channel.bend_semitones();
            let mod_wheel = channel.mod_wheel;
            let pressure = channel.pressure;
            let key_p = channel.key_pressure[self.slots[i].note as usize];
            let touch = pressure.max(key_p) as f32 / 127.0 * 6.0;
            if portamento && portamento_time > 0 {
                let seconds = (portamento_time as f32 / 127.0) * 0.8;
                let step = (1.0 / sr) / seconds.max(0.005) * 12.0;
                let slot = &mut self.slots[i];
                if slot.glide < slot.target {
                    slot.glide = (slot.glide + step).min(slot.target);
                } else {
                    slot.glide = (slot.glide - step).max(slot.target);
                }
            } else {
                self.slots[i].glide = self.slots[i].target;
            }
            let sounding = (self.slots[i].glide + bend).clamp(0.0, 127.0);
            let hz = note_hz(sounding, self.policies.pitch_grid);
            // The vibrato bit is already the chip depth. The wheel can only add.
            let vib_scale = vib_depth * (1.0 + 0.35 * (mod_wheel as f32 / 127.0));
            // About 30 ms to move most of the way when the knob moves.
            let clarity_coef = (1.0 / (sr * 0.030)).clamp(0.0, 1.0);
            let sample = render_voice(
                &mut self.slots[i],
                &mut self.noise,
                sr,
                hz,
                vib_lfo,
                vib_scale,
                trem_db,
                touch,
                self.smart_clarity,
                clarity_coef,
                sounding,
                TimbreTrim { honky: self.honky_trim, mod_trem: self.mod_tremolo_trim },
            );
            let pan_l = self.slots[i].pan_l;
            let pan_r = self.slots[i].pan_r;
            self.slots[i].last_amp = sample.abs();
            mix_l += sample * pan_l;
            mix_r += sample * pan_r;
            if self.slots[i].finished() {
                let partner = self.slots[i].partner;
                kill(&mut self.slots[i]);
                if let Some(p) = partner {
                    kill(&mut self.slots[p as usize]);
                }
            }
        }
        (mix_l, mix_r)
    }

    fn audible(&self) -> usize {
        self.chips as usize * VOICES_PER_CHIP
    }

    fn drums_sounding(&self) -> bool {
        self.slots.iter().any(|s| s.active && s.rhythm.is_some())
    }

    fn resolve(&self, percussion: bool, ch: u8, program: u8) -> Option<VoicePatch> {
        let channel = &self.channels[ch as usize];
        let list = if percussion { &self.banks.percussion } else { &self.banks.melodic };
        if list.is_empty() {
            return None;
        }
        let forced = if percussion { self.forced_percussion } else { self.forced_melodic };
        let bank = if let Some(i) = forced {
            list.get(i).or_else(|| list.first())
        } else {
            self.banks.find(percussion, channel.bank_msb, channel.bank_lsb)
        };
        let bank = bank?;
        // A program byte past the bank is silence, not a panic. Real MIDI
        // programs are 0...127, so songs are unchanged.
        let Some(inst) = bank.instruments.get(program as usize) else {
            return None;
        };
        if inst.is_blank() && self.policies.blank == BlankPolicy::FallbackBank0 {
            if let Some(fallback) = list.iter().find(|b| b.msb == 0 && b.lsb == 0) {
                let Some(alt) = fallback.instruments.get(program as usize) else {
                    return None;
                };
                if !alt.is_blank() {
                    return Some(alt.patch());
                }
            }
            return None;
        }
        if inst.is_blank() {
            None
        } else {
            Some(inst.patch())
        }
    }

    fn find_note(&self, ch: u8, note: u8) -> Option<u8> {
        let limit = self.audible();
        self.slots[..limit].iter().enumerate().find_map(|(i, s)| {
            if s.active && !s.budget && s.midi_ch == ch && s.note == note {
                Some(i as u8)
            } else {
                None
            }
        })
    }

    fn arpeggio_target(&self, ch: u8, program: u8) -> Option<u8> {
        let limit = self.audible();
        let mut best: Option<(u64, u8)> = None;
        for (i, s) in self.slots[..limit].iter().enumerate() {
            if s.active && !s.budget && s.midi_ch == ch && s.program == program {
                if best.map(|(age, _)| s.age < age).unwrap_or(true) {
                    best = Some((s.age, i as u8));
                }
            }
        }
        best.map(|(_, i)| i)
    }

    fn retarget(&mut self, idx: u8, note: u8) {
        let slot = &mut self.slots[idx as usize];
        slot.note = note;
        slot.target = note as f32 + slot.detune;
        slot.releasing = false;
    }

    fn allocate(&mut self, cost: u8) -> Option<u8> {
        let limit = self.audible();
        let mut free = [None, None];
        let mut n = 0;
        for i in 0..limit {
            if !self.slots[i].active {
                free[n] = Some(i as u8);
                n += 1;
                if n == cost as usize {
                    break;
                }
            }
        }
        if n < cost as usize {
            let need = cost as usize - n;
            // Fixed scratch. Insertion sort is stable and does not allocate,
            // so equal scores keep the same victim the old Vec sort picked.
            let mut scores = [(0i64, 0u8); MAX_SLOTS];
            let mut nscore = 0usize;
            for i in 0..limit {
                let slot = &self.slots[i];
                if slot.active && !slot.budget {
                    scores[nscore] = (victim_score(slot), i as u8);
                    nscore += 1;
                }
            }
            sort_scores_desc(&mut scores, nscore);
            let mut victims = [0u8; MAX_SLOTS];
            let mut nv = 0usize;
            for entry in scores.iter().take(nscore) {
                if nv == need {
                    break;
                }
                victims[nv] = entry.1;
                nv += 1;
            }
            if nv < need {
                return None;
            }
            for v in victims.iter().take(nv).copied() {
                let partner = self.slots[v as usize].partner;
                kill(&mut self.slots[v as usize]);
                if let Some(p) = partner {
                    kill(&mut self.slots[p as usize]);
                }
            }
            n = 0;
            free = [None, None];
            for i in 0..limit {
                if !self.slots[i].active {
                    free[n] = Some(i as u8);
                    n += 1;
                    if n == cost as usize {
                        break;
                    }
                }
            }
        }
        if n < cost as usize {
            return None;
        }
        let primary = free[0]?;
        if cost == 2 {
            let partner = free[1]?;
            self.slots[primary as usize].partner = Some(partner);
            self.slots[partner as usize].partner = Some(primary);
            self.slots[partner as usize].active = true;
            self.slots[partner as usize].budget = true;
        } else {
            self.slots[primary as usize].partner = None;
            self.slots[primary as usize].budget = false;
        }
        Some(primary)
    }

    fn start_slot(&mut self, idx: u8, ch: u8, note: u8, velocity: u8, inst: &VoicePatch, retrigger: bool) {
        let order = self.policies.op_order;
        let volume = self.policies.volume;
        let pan_law = self.policies.pan_law;
        let channel = &self.channels[ch as usize];
        let vel = (velocity as i16 + inst.velocity_offset as i16).clamp(1, 127);
        let ops = ordered(inst, order);
        let level = volume.extra_db(ops[0].ksl_tl, vel, channel.volume, channel.expression, true)
            + if channel.soft { 6.0 } else { 0.0 };
        let mod_level = volume.extra_db(
            ops[1].ksl_tl,
            vel,
            channel.volume,
            channel.expression,
            inst.fb_conn1 & 1 == 1,
        ) + if volume.scale_modulators && channel.soft { 6.0 } else { 0.0 };
        let (pan_l, pan_r) = pan_gains(channel.pan, pan_law, inst.fb_conn1);
        let play = if (ch == self.drum_channel || inst.fixed_pitch()) && inst.fixed_note > 0 {
            inst.fixed_note.min(127)
        } else {
            note
        };
        let target = play as f32 + inst.note_offset1 as f32;
        let from = if channel.portamento { channel_last_note(channel, note) } else { target };
        // The bank's two millisecond fields say how long the reference player
        // still counts the sound. They are not a wait. Waiting silenced every
        // note shorter than that time.
        let age = self.age;
        self.age = self.age.wrapping_add(1);
        let partner = self.slots[idx as usize].partner;
        let slot = &mut self.slots[idx as usize];
        slot.active = true;
        slot.releasing = false;
        slot.sustain_hold = false;
        slot.sostenuto_hold = false;
        slot.delay_on = 0;
        slot.delay_off = 0;
        slot.kind = inst.kind();
        slot.rhythm = inst.rhythm();
        slot.fb1 = (inst.fb_conn1 >> 1) & 7;
        slot.fb2 = (inst.fb_conn2 >> 1) & 7;
        slot.conn1 = inst.fb_conn1 & 1;
        slot.conn2 = inst.fb_conn2 & 1;
        slot.stereo = inst.fb_conn1;
        slot.midi_ch = ch;
        slot.note = note;
        slot.program = channel.program;
        slot.velocity = vel;
        slot.age = age;
        slot.partner = if inst.slot_cost() == 2 { partner.or(slot.partner) } else { None };
        slot.budget = false;
        slot.glide = if retrigger { slot.glide } else { from };
        slot.target = target;
        slot.detune = inst.note_offset1 as f32;
        slot.offset2 = inst.note_offset2 as f32 + inst.detune as f32 * 0.15;
        slot.pan_l = pan_l;
        slot.pan_r = pan_r;
        slot.level_db = level;
        slot.mod_level_db = mod_level;
        for (op, regs) in slot.ops.iter_mut().zip(ops.iter()) {
            op.set_regs(*regs);
            op.silence();
        }
        key_on_ops(slot);
        let sounding = slot.glide;
        let smart = self.smart_clarity;
        let honky_exempt = self.honky_trim;
        let (fb, lv) = clarity_targets(slot, 1, slot.fb1, smart, sounding, honky_exempt);
        slot.clarity_fb[0] = fb;
        slot.clarity_level[0] = lv;
        let (fb2, lv2) = clarity_targets(slot, 3, slot.fb2, smart, sounding + slot.offset2, honky_exempt);
        slot.clarity_fb[1] = fb2;
        slot.clarity_level[1] = lv2;
        let _ = ops;
    }

    fn begin_release(&mut self, idx: u8) {
        let delay = self.slots[idx as usize].delay_off;
        let slot = &mut self.slots[idx as usize];
        slot.releasing = true;
        slot.sustain_hold = false;
        if delay > 0 {
            slot.delay_off = delay;
            slot.delay_on = delay;
            // Reuse delay_on as a pre-release hold only when not already waiting to start.
        }
        if slot.delay_on == 0 {
            release_ops(slot);
        } else if slot.releasing && slot.delay_off > 0 {
            // Hold, then release. Counted down in render via a dedicated path.
        }
        // Pre-release hold: if delay_off was copied into delay_on while the note
        // is already sounding, tick() would treat it as a late key-on.
        // Keep delay_off on the slot and count it here by stashing it in delay_on
        // only when the note has not started. For a sounding note, count delay_off
        // separately in tick. See `hold_release`.
        if slot.delay_off > 0 && slot.delay_on == slot.delay_off && slot_is_sounding(slot) {
            slot.delay_on = 0;
        }
    }

    fn release_pedal(&mut self, ch: u8, sustain: bool) {
        let held = self.channels[ch as usize].held;
        let sustain_down = self.channels[ch as usize].sustain;
        let limit = self.audible();
        let mut pending = [0u8; MAX_SLOTS];
        let mut np = 0usize;
        for i in 0..limit {
            let slot = &self.slots[i];
            if !slot.active || slot.budget || slot.midi_ch != ch {
                continue;
            }
            let key_up = !held[slot.note as usize];
            if sustain && slot.sustain_hold && key_up && !slot.sostenuto_hold {
                pending[np] = i as u8;
                np += 1;
            }
            if !sustain && slot.sostenuto_hold && key_up && !sustain_down {
                pending[np] = i as u8;
                np += 1;
            }
        }
        for idx in pending.iter().take(np).copied() {
            self.slots[idx as usize].sustain_hold = false;
            self.slots[idx as usize].sostenuto_hold = false;
            self.begin_release(idx);
        }
    }

    fn capture_sostenuto(&mut self, ch: u8) {
        let held = self.channels[ch as usize].held;
        let limit = self.audible();
        for slot in &mut self.slots[..limit] {
            if slot.active && !slot.budget && slot.midi_ch == ch && held[slot.note as usize] {
                slot.sostenuto_hold = true;
            }
        }
    }

    fn silence_channel(&mut self, ch: u8) {
        for slot in &mut self.slots {
            if slot.midi_ch == ch {
                kill(slot);
            }
        }
    }

    fn notes_off_channel(&mut self, ch: u8) {
        let mut notes = [0u8; 128];
        let mut nn = 0usize;
        for note in 0..128u8 {
            if self.channels[ch as usize].held[note as usize] {
                notes[nn] = note;
                nn += 1;
            }
        }
        for note in notes.iter().take(nn).copied() {
            self.note_off(ch, note);
        }
        let limit = self.audible();
        let mut extra = [0u8; MAX_SLOTS];
        let mut ne = 0usize;
        for i in 0..limit {
            let slot = &self.slots[i];
            if slot.active && !slot.budget && slot.midi_ch == ch && !slot.releasing {
                extra[ne] = i as u8;
                ne += 1;
            }
        }
        for idx in extra.iter().take(ne).copied() {
            if !self.slots[idx as usize].sustain_hold && !self.slots[idx as usize].sostenuto_hold {
                self.begin_release(idx);
            }
        }
    }

    fn refresh_levels(&mut self, ch: u8) {
        let model = self.policies.volume;
        let law = self.policies.pan_law;
        let channel = &self.channels[ch as usize];
        let volume = channel.volume;
        let expression = channel.expression;
        let pan = channel.pan;
        let soft = channel.soft;
        let limit = self.audible();
        for slot in &mut self.slots[..limit] {
            if slot.active && slot.midi_ch == ch && !slot.budget {
                let level = model.extra_db(slot.ops[0].total_level(), slot.velocity, volume, expression, true)
                    + if soft { 6.0 } else { 0.0 };
                slot.level_db = level;
                slot.mod_level_db = model.extra_db(
                    slot.ops[1].total_level(),
                    slot.velocity,
                    volume,
                    expression,
                    slot.conn1 == 1,
                ) + if model.scale_modulators && soft { 6.0 } else { 0.0 };
                let (l, r) = pan_gains(pan, law, slot.stereo);
                slot.pan_l = l;
                slot.pan_r = r;
            }
        }
    }

    fn restore_levels(&mut self) {}
}

impl Slot {
    fn finished(&self) -> bool {
        self.releasing && self.delay_on == 0 && self.delay_off == 0 && self.ops.iter().all(|op| op.is_idle())
    }
}

fn slot_is_sounding(slot: &Slot) -> bool {
    slot.ops.iter().any(|op| !op.is_idle())
}

fn channel_last_note(channel: &Channel, note: u8) -> f32 {
    let mut last = note as f32;
    for (i, held) in channel.held.iter().enumerate() {
        if *held {
            last = i as f32;
        }
    }
    last
}

fn ordered(inst: &VoicePatch, order: OpOrder) -> [crate::operator::OpRegs; 4] {
    let mut ops = inst.ops;
    if order == OpOrder::ModulatorFirst {
        ops.swap(0, 1);
        ops.swap(2, 3);
    }
    ops
}

fn key_on_ops(slot: &mut Slot) {
    let n = match slot.kind {
        VoiceKind::TwoOp => 2,
        VoiceKind::FourOp | VoiceKind::Pseudo4Op => 4,
    };
    for op in &mut slot.ops[..n] {
        op.key_on();
    }
}

fn release_ops(slot: &mut Slot) {
    for op in &mut slot.ops {
        op.key_off();
    }
}

fn kill(slot: &mut Slot) {
    slot.active = false;
    slot.releasing = false;
    slot.sustain_hold = false;
    slot.sostenuto_hold = false;
    slot.delay_on = 0;
    slot.delay_off = 0;
    slot.partner = None;
    slot.budget = false;
    slot.last_amp = 0.0;
    for op in &mut slot.ops {
        op.silence();
    }
}

/// Higher score is stolen first. Equal scores keep the earlier slot, matching
/// the old stable sort.
fn sort_scores_desc(scores: &mut [(i64, u8)], n: usize) {
    let mut i = 1usize;
    while i < n {
        let key = scores[i];
        let mut j = i;
        while j > 0 && scores[j - 1].0 < key.0 {
            scores[j] = scores[j - 1];
            j -= 1;
        }
        scores[j] = key;
        i += 1;
    }
}

fn victim_score(slot: &Slot) -> i64 {
    let released = if slot.releasing { 1_000_000_000 } else { 0 };
    let quiet = (slot.last_amp * -1_000_000.0) as i64;
    released + quiet + slot.age as i64
}


fn note_hz(note: f32, grid: PitchGrid) -> f32 {
    let hz = 440.0 * 2f32.powf((note - 69.0) / 12.0);
    match grid {
        PitchGrid::Continuous => hz.max(0.0),
        PitchGrid::Hardware => hardware_pitch(hz.max(0.0)).0,
    }
}

fn pitch_parts(hz: f32, grid: PitchGrid) -> (f32, u8, u16) {
    match grid {
        PitchGrid::Continuous => (hz, ((hz.max(20.0).log2() - 8.0).clamp(0.0, 7.0)) as u8, 512),
        PitchGrid::Hardware => hardware_pitch(hz),
    }
}

/// The two older trims. Both on is today's sound.
#[derive(Clone, Copy)]
struct TimbreTrim {
    honky: bool,
    mod_trem: bool,
}

fn render_voice(
    slot: &mut Slot,
    noise: &mut Noise,
    sr: f32,
    hz: f32,
    vib_lfo: f32,
    vib_scale: f32,
    trem_db: f32,
    touch_db: f32,
    smart: f32,
    clarity_coef: f32,
    sounding: f32,
    trim: TimbreTrim,
) -> f32 {
    if slot.delay_off > 0 && slot.releasing {
        slot.delay_off -= 1;
        if slot.delay_off == 0 {
            release_ops(slot);
        }
    }
    let (hz_q, block, fnum) = pitch_parts(hz, PitchGrid::Hardware);
    let _ = hz_q;
    let carrier_db = (slot.level_db - touch_db).max(0.0);
    let fm = match slot.kind {
        VoiceKind::TwoOp => render_pair(slot, 0, 1, slot.conn1, slot.fb1, hz, sr, block, fnum, vib_lfo, vib_scale, trem_db, carrier_db, smart, clarity_coef, sounding, trim),
        VoiceKind::Pseudo4Op => {
            let a = render_pair(slot, 0, 1, slot.conn1, slot.fb1, hz, sr, block, fnum, vib_lfo, vib_scale, trem_db, carrier_db, smart, clarity_coef, sounding, trim);
            let hz2 = note_hz(slot.glide + slot.offset2, PitchGrid::Hardware);
            let (block2, fnum2) = {
                let p = hardware_pitch(hz2);
                (p.1, p.2)
            };
            let b = render_pair(slot, 2, 3, slot.conn2, slot.fb2, hz2, sr, block2, fnum2, vib_lfo, vib_scale, trem_db, carrier_db, smart, clarity_coef, sounding + slot.offset2, trim);
            a + b
        }
        VoiceKind::FourOp => render_four(slot, hz, sr, block, fnum, vib_lfo, vib_scale, trem_db, carrier_db, smart, clarity_coef, sounding, trim),
    };
    if let Some(kind) = slot.rhythm {
        match kind {
            RhythmKind::Bass | RhythmKind::Tom => fm,
            other => {
                let amp = db_to_amp(slot.ops[0].attenuation() + carrier_db);
                shape(other, slot.ops[0].phase(), noise.bit(), fm) * amp
            }
        }
    } else {
        fm
    }
}

/// Feedback 4–7 folds into a low buzz that covers brighter voices.
/// 0–3 stay at the chip amount, so honky-tonk (already ×0.75 at step 3)
/// and celesta, glockenspiel, marimba do not move.
fn feedback_ease(fb: u8) -> f32 {
    match fb & 7 {
        0..=3 => 1.0,
        4 => 0.75,
        5 => 0.62,
        _ => 0.50,
    }
}

/// A thick voice below E3 (feedback 4 or higher, or a loud modulator at
/// ×0.5–×4) sits on the other instruments. Each semitone under E3 takes
/// 0.35 dB off the whole voice, and the cut stops at 8 dB. Higher notes
/// and bright mallets stay at full level. Honky-tonk is skipped only while
/// the older ×0.75 trim is still on, so the two cuts do not stack.
fn low_mask_gain(slot: &Slot, modulator: usize, fb: u8, sounding: f32, honky_exempt: bool) -> f32 {
    if slot.rhythm.is_some() || (honky_exempt && slot.program == 3) || sounding >= 52.0 {
        return 1.0;
    }
    let mult = slot.ops[modulator].multiple();
    let tl = slot.ops[modulator].total_level();
    let thick = (fb & 7) >= 4 || (mult <= 4 && tl <= 20);
    if !thick {
        return 1.0;
    }
    let down_db = (52.0 - sounding) * 0.35;
    10.0f32.powf(-down_db.min(8.0) / 20.0)
}

/// Chip scales when smart is 0. Otherwise the cut grows with the knob.
fn clarity_targets(
    slot: &Slot,
    modulator: usize,
    fb: u8,
    smart: f32,
    sounding: f32,
    honky_exempt: bool,
) -> (f32, f32) {
    if smart <= 0.0 {
        return (1.0, 1.0);
    }
    let fb_ease = feedback_ease(fb);
    let level = (low_mask_gain(slot, modulator, fb, sounding, honky_exempt) * deep_feedback_bed(fb)).max(0.40);
    (
        1.0 + (fb_ease - 1.0) * smart,
        1.0 + (level - 1.0) * smart,
    )
}

fn approach(current: &mut f32, target: f32, coef: f32) {
    let d = target - *current;
    if d.abs() <= 1.0e-6 {
        *current = target;
    } else {
        *current += d * coef;
    }
}

fn smooth_clarity(
    slot: &mut Slot,
    pair: usize,
    modulator: usize,
    fb: u8,
    smart: f32,
    coef: f32,
    sounding: f32,
    honky_exempt: bool,
) -> (f32, f32) {
    let (fb_t, lv_t) = clarity_targets(slot, modulator, fb, smart, sounding, honky_exempt);
    approach(&mut slot.clarity_fb[pair], fb_t, coef);
    approach(&mut slot.clarity_level[pair], lv_t, coef);
    (slot.clarity_fb[pair], slot.clarity_level[pair])
}

/// Feedback 6 and 7 is the tubular-bell and accordion bed. Those notes
/// mostly sit above E3, so the low-note cut never reaches them. 0.71 is
/// −3 dB on the whole voice. Steps 0–5 are unchanged.
fn deep_feedback_bed(fb: u8) -> f32 {
    if (fb & 7) >= 6 { 0.71 } else { 1.0 }
}

fn render_pair(
    slot: &mut Slot,
    carrier: usize,
    modulator: usize,
    conn: u8,
    fb: u8,
    hz: f32,
    sr: f32,
    block: u8,
    fnum: u16,
    vib_lfo: f32,
    vib_scale: f32,
    trem_db: f32,
    carrier_db: f32,
    smart: f32,
    clarity_coef: f32,
    sounding: f32,
    trim: TimbreTrim,
) -> f32 {
    let pair = if carrier >= 2 { 1 } else { 0 };
    let (fb_scale, level) = smooth_clarity(slot, pair, modulator, fb, smart, clarity_coef, sounding, trim.honky);
    let fb_amt = feedback_amount(fb) * fb_scale;
    let vib_m = if slot.ops[modulator].vib_enabled() { 1.0 + vib_lfo * vib_scale } else { 1.0 };
    let vib_c = if slot.ops[carrier].vib_enabled() { 1.0 + vib_lfo * vib_scale } else { 1.0 };
    let prev = slot.ops[modulator].feedback_sample();
    // Carriers stay at the full chip depth. The modulator is halved only
    // while the older trim is on. Full depth thickened the honky bed.
    let car_trem = trem_db;
    let mod_trem = if trim.mod_trem { trem_db * 0.5 } else { trem_db };
    let m = {
        let op = &mut slot.ops[modulator];
        op.sample(prev * fb_amt, vib_m, mod_trem, slot.mod_level_db, sr, block, fnum, hz)
    };
    let op = &mut slot.ops[carrier];
    // GM program 3 is honky-tonk. On K2TEST14_03 its 2.5–4 kHz bed sat
    // about +7.5 dB over Nuked and covered the celesta. ×0.75 brings that
    // band to about −0.5 dB, with 40–500 Hz inside 1 dB. Mallets stay put.
    let m = if trim.honky && slot.rhythm.is_none() && slot.program == 3 {
        m * 0.75
    } else {
        m
    };
    let y = if conn == 0 {
        op.sample(m * MOD_INDEX, vib_c, car_trem, carrier_db, sr, block, fnum, hz)
    } else {
        op.sample(0.0, vib_c, car_trem, carrier_db, sr, block, fnum, hz) + m
    };
    y * level
}

fn render_four(
    slot: &mut Slot,
    hz: f32,
    sr: f32,
    block: u8,
    fnum: u16,
    vib_lfo: f32,
    vib_scale: f32,
    trem_db: f32,
    carrier_db: f32,
    smart: f32,
    clarity_coef: f32,
    sounding: f32,
    trim: TimbreTrim,
) -> f32 {
    // Operators: 0 carrier A, 1 modulator A, 2 carrier B, 3 modulator B.
    let conn_a = slot.conn1;
    let conn_b = slot.conn2;
    let car_trem = trem_db;
    let mod_trem = if trim.mod_trem { trem_db * 0.5 } else { trem_db };
    let (fb_a, level_a) = smooth_clarity(slot, 0, 1, slot.fb1, smart, clarity_coef, sounding, trim.honky);
    let (fb_b, level_b) = smooth_clarity(slot, 1, 3, slot.fb2, smart, clarity_coef, sounding, trim.honky);
    let m1 = one(slot, 1, slot.fb1, true, fb_a, 0.0, hz, sr, block, fnum, vib_lfo, vib_scale, mod_trem, slot.mod_level_db);
    let y = match (conn_a, conn_b) {
        (0, 0) => {
            let c1 = one(slot, 0, 0, false, 1.0, m1 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db);
            let m2 = one(slot, 3, slot.fb2, true, fb_b, c1 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, mod_trem, slot.mod_level_db);
            one(slot, 2, 0, false, 1.0, m2 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db)
        }
        (1, 0) => {
            let c1 = one(slot, 0, 0, false, 1.0, 0.0, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db);
            let m2 = one(slot, 3, slot.fb2, true, fb_b, c1 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, mod_trem, slot.mod_level_db);
            m1 + one(slot, 2, 0, false, 1.0, m2 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db)
        }
        (0, 1) => {
            let c1 = one(slot, 0, 0, false, 1.0, m1 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db);
            let m2 = one(slot, 3, slot.fb2, true, fb_b, 0.0, hz, sr, block, fnum, vib_lfo, vib_scale, mod_trem, slot.mod_level_db);
            c1 + one(slot, 2, 0, false, 1.0, m2 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db)
        }
        _ => {
            let c1 = one(slot, 0, 0, false, 1.0, 0.0, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db);
            let m2 = one(slot, 3, slot.fb2, true, fb_b, c1 * MOD_INDEX, hz, sr, block, fnum, vib_lfo, vib_scale, mod_trem, slot.mod_level_db);
            let c2 = one(slot, 2, 0, false, 1.0, 0.0, hz, sr, block, fnum, vib_lfo, vib_scale, car_trem, carrier_db);
            m1 + m2 + c2
        }
    };
    y * level_a.min(level_b)
}

fn one(
    slot: &mut Slot,
    index: usize,
    fb: u8,
    use_fb: bool,
    fb_scale: f32,
    phase_mod: f32,
    hz: f32,
    sr: f32,
    block: u8,
    fnum: u16,
    vib_lfo: f32,
    vib_scale: f32,
    trem_db: f32,
    extra_db: f32,
) -> f32 {
    let vib = if slot.ops[index].vib_enabled() { 1.0 + vib_lfo * vib_scale } else { 1.0 };
    let mod_in = if use_fb {
        slot.ops[index].feedback_sample() * feedback_amount(fb) * fb_scale + phase_mod
    } else {
        phase_mod
    };
    slot.ops[index].sample(mod_in, vib, trem_db, extra_db, sr, block, fnum, hz)
}

/// Headroom for a stack of voices. Linear through a normal arrangement:
/// a soft knee used to sit on ordinary notes, lift their quiet partials
/// into a hiss, and blur the low end. The knee only catches a pile of
/// notes that would otherwise pass full scale.
fn mix_down(x: f32) -> f32 {
    let y = x * 0.35;
    let a = y.abs();
    if a <= 0.9 {
        return y;
    }
    let over = a - 0.9;
    y.signum() * (0.9 + 0.1 * over / (0.1 + over))
}


