//! One OPL3 operator, driven by the five register bytes of a voice.
//!
//! Rates follow the chip's rule that a higher rate nibble and a higher
//! octave shorten the stage. Durations stay in real time when the output
//! sample rate changes. This is the published register model, not a
//! cycle-by-cycle silicon trace.

const NATIVE_HZ: f32 = 49_716.0;
const ENV_STEP_DB: f32 = 0.1875;
const ENV_MAX: u16 = 511;

/// Register image of one operator. Layout matches a WOPL operator.
#[derive(Clone, Copy, Debug)]
pub struct OpRegs {
    pub avekf: u8,
    pub ksl_tl: u8,
    pub atdec: u8,
    pub susrel: u8,
    pub wave: u8,
}

impl Default for OpRegs {
    fn default() -> Self {
        Self { avekf: 0, ksl_tl: 0x3f, atdec: 0, susrel: 0, wave: 0 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Stage {
    Idle,
    Attack,
    Decay,
    Sustain,
    Release,
}

#[derive(Clone, Debug)]
pub struct Operator {
    regs: OpRegs,
    stage: Stage,
    /// Envelope counter. 0 is full level, 511 is silence (0.1875 dB per step).
    level: u16,
    /// 15-bit phase of the envelope rate counter.
    env_acc: u32,
    /// Fractional leftover of native-rate envelope clocks.
    native_acc: f32,
    /// Phase in cycles, 0..1.
    phase: f32,
    feedback: f32,
}

impl Operator {
    pub fn new(regs: OpRegs) -> Self {
        Self {
            regs,
            stage: Stage::Idle,
            level: ENV_MAX,
            env_acc: 0,
            native_acc: 0.0,
            phase: 0.0,
            feedback: 0.0,
        }
    }

    pub fn set_regs(&mut self, regs: OpRegs) {
        self.regs = regs;
    }

    pub fn key_on(&mut self) {
        self.stage = Stage::Attack;
        self.level = ENV_MAX;
        self.env_acc = 0;
        self.native_acc = 0.0;
        self.phase = 0.0;
        self.feedback = 0.0;
    }

    pub fn key_off(&mut self) {
        if self.stage != Stage::Idle {
            self.stage = Stage::Release;
        }
    }

    pub fn silence(&mut self) {
        self.stage = Stage::Idle;
        self.level = ENV_MAX;
        self.env_acc = 0;
        self.feedback = 0.0;
    }

    pub fn is_idle(&self) -> bool {
        self.stage == Stage::Idle
    }

    pub fn attenuation(&self) -> f32 {
        self.level as f32 * ENV_STEP_DB
    }

    pub fn phase(&self) -> f32 {
        self.phase
    }

    /// `phase_mod` is in cycles. `vib` is a frequency multiplier around 1.
    /// `trem_db` and `extra_db` are added attenuation. `note_hz` is the key before MULT.
    pub fn sample(
        &mut self,
        phase_mod: f32,
        vib: f32,
        trem_db: f32,
        extra_db: f32,
        sample_rate: f32,
        block: u8,
        fnum: u16,
        note_hz: f32,
    ) -> f32 {
        if self.stage == Stage::Idle {
            return 0.0;
        }
        self.advance(sample_rate, block, fnum);
        if self.stage == Stage::Idle {
            return 0.0;
        }
        let mult = multiplier(self.regs.avekf & 0x0f);
        let hz = note_hz * mult * vib;
        self.phase = (self.phase + hz / sample_rate).fract();
        if self.phase < 0.0 {
            self.phase += 1.0;
        }
        let shaped = waveform(self.regs.wave, self.phase + phase_mod);
        if self.am() {
            // Tremolo is applied as extra attenuation, matching the chip flag.
        }
        let db = self.attenuation() + tl_db(self.regs.ksl_tl) + ksl_db(self.regs.ksl_tl, block, fnum)
            + extra_db
            + if self.am() { trem_db } else { 0.0 };
        let amp = db_to_amp(db);
        let out = shaped * amp;
        self.feedback = out;
        out
    }

    pub fn feedback_sample(&self) -> f32 {
        self.feedback
    }

    fn am(&self) -> bool {
        self.regs.avekf & 0x80 != 0
    }

    pub fn vib_enabled(&self) -> bool {
        self.regs.avekf & 0x40 != 0
    }

    /// Frequency multiple, the low nibble of the register. 0 is ×0.5.
    pub fn multiple(&self) -> u8 {
        self.regs.avekf & 0x0f
    }

    /// Total level, 0 loudest through 63 silent.
    pub fn total_level(&self) -> u8 {
        self.regs.ksl_tl & 0x3f
    }

    fn egt(&self) -> bool {
        self.regs.avekf & 0x20 != 0
    }

    fn ksr(&self) -> bool {
        self.regs.avekf & 0x10 != 0
    }

    fn advance(&mut self, sample_rate: f32, block: u8, fnum: u16) {
        if self.stage == Stage::Idle || self.stage == Stage::Sustain {
            return;
        }
        let nibble = match self.stage {
            Stage::Attack => self.regs.atdec >> 4,
            Stage::Decay => self.regs.atdec & 0x0f,
            Stage::Release => self.regs.susrel & 0x0f,
            Stage::Sustain | Stage::Idle => 0,
        };
        // OPL3 treats attack rate 15 as immediate. Decay 15 stays on the clock.
        if self.stage == Stage::Attack && nibble >= 15 {
            self.level = 0;
            self.stage = Stage::Decay;
            return;
        }
        let rate = effective_rate(nibble, block, fnum, self.ksr());
        let increment = counter_increment(rate);
        self.native_acc += NATIVE_HZ / sample_rate.max(1.0);
        let mut clocks = self.native_acc.floor() as u32;
        self.native_acc -= clocks as f32;
        clocks = clocks.min(24);
        for _ in 0..clocks {
            if self.stage == Stage::Sustain || self.stage == Stage::Idle {
                break;
            }
            self.env_acc = self.env_acc.wrapping_add(increment);
            let overflow = self.env_acc >> 15;
            self.env_acc &= 0x7fff;
            match self.stage {
                Stage::Attack => {
                    if overflow == 0 {
                        continue;
                    }
                    let tau = self.level as u32;
                    let sub = tau.saturating_mul(overflow) / 8;
                    if tau <= sub + 1 {
                        self.level = 0;
                        self.stage = Stage::Decay;
                    } else {
                        self.level = (tau - sub - 1) as u16;
                    }
                }
                Stage::Decay => {
                    if overflow > 0 {
                        self.level = (self.level as u32 + overflow).min(ENV_MAX as u32) as u16;
                    }
                    let sl = sustain_units(self.regs.susrel);
                    if self.level >= sl {
                        self.level = sl;
                        self.stage = if self.egt() { Stage::Sustain } else { Stage::Release };
                    }
                }
                Stage::Release => {
                    if overflow > 0 {
                        self.level = (self.level as u32 + overflow).min(ENV_MAX as u32) as u16;
                    }
                    if self.level >= ENV_MAX {
                        self.level = ENV_MAX;
                        self.stage = Stage::Idle;
                    }
                }
                Stage::Sustain | Stage::Idle => break,
            }
        }
    }
}

pub fn multiplier(mult: u8) -> f32 {
    const TABLE: [f32; 16] = [
        0.5, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 10.0, 12.0, 12.0, 15.0, 15.0,
    ];
    TABLE[(mult & 0x0f) as usize]
}

pub fn tl_db(ksl_tl: u8) -> f32 {
    (ksl_tl & 0x3f) as f32 * 0.75
}

fn sustain_units(susrel: u8) -> u16 {
    let sl = susrel >> 4;
    if sl >= 15 {
        496
    } else {
        (sl as u16) * 16
    }
}

/// Datasheet rate: `4 * nibble + Rof`. Rof is 0 when the nibble is 0.
/// KSR off uses the top two bits of the key-scale number. KSR on uses all of it.
/// Key-scale number is `block * 2 + F-number bit 9` (note-select off).
fn effective_rate(nibble: u8, block: u8, fnum: u16, ksr: bool) -> u32 {
    if nibble == 0 {
        return 0;
    }
    let ksn = ((block.min(7) as u16) << 1) | ((fnum >> 9) & 1);
    let rof = if ksr { ksn } else { ksn >> 2 };
    (nibble as u32) * 4 + rof as u32
}

/// Envelope counter step per native sample. The 15-bit counter overflows into
/// the 9-bit envelope. This is the rate law that lines up with the published
/// attack and decay times (about 329 ms for a full decay at rate 32).
fn counter_increment(rate: u32) -> u32 {
    if rate == 0 {
        return 0;
    }
    let i = ((rate & 3) + 4) << (rate >> 2);
    i.min(4 << 15)
}

/// Key scale level from the published YMF262 curve.
///
/// The top two bits are not in size order: 0 off, 1 is 3 dB/oct,
/// 2 is 1.5 dB/oct, 3 is 6 dB/oct. The 3 dB curve is the application
/// manual's block/F-number table (block 7 row, each lower block is
/// 3 dB less, never below 0).
pub fn ksl_db(ksl_tl: u8, block: u8, fnum: u16) -> f32 {
    let ksl = ksl_tl >> 6;
    if ksl == 0 {
        return 0.0;
    }
    const BLOCK7_DB: [f32; 16] = [
        0.0, 9.0, 12.0, 14.0, 15.0, 16.0, 17.0, 18.0, 18.0, 19.0, 19.0, 20.0, 20.0, 20.0, 21.0,
        21.0,
    ];
    let idx = ((fnum >> 6) & 0x0f) as usize;
    let drop = 3.0 * (7 - block.min(7)) as f32;
    let base = (BLOCK7_DB[idx] - drop).max(0.0);
    match ksl {
        1 => base,
        2 => base * 0.5,
        _ => base * 2.0,
    }
}

pub fn db_to_amp(db: f32) -> f32 {
    if db >= 90.0 {
        0.0
    } else {
        10f32.powf(-db / 20.0)
    }
}

/// Eight OPL3 waveforms. Phase is in cycles.
pub fn waveform(ws: u8, phase: f32) -> f32 {
    let p = phase.rem_euclid(1.0);
    let sine = (p * std::f32::consts::TAU).sin();
    match ws & 7 {
        0 => sine,
        1 => sine.max(0.0),
        2 => sine.abs(),
        3 => {
            // Quarters 0 and 2 are the same rising quarter-sine (0 to 1).
            // Quarters 1 and 3 are silent. Quarter 2 is not the negative
            // half of a sine: the chip mutes on phase bit 8 and never
            // flips the sign, so the strong partial sits an octave up.
            let steps = p * 4.0;
            let quarter = steps.floor();
            if (quarter as i32) & 1 == 0 {
                let t = steps - quarter;
                (t * std::f32::consts::FRAC_PI_2).sin()
            } else {
                0.0
            }
        }
        4 => {
            if p < 0.5 {
                (p * 2.0 * std::f32::consts::TAU).sin()
            } else {
                0.0
            }
        }
        5 => {
            if p < 0.5 {
                (p * 2.0 * std::f32::consts::TAU).sin().abs()
            } else {
                0.0
            }
        }
        6 => {
            if p < 0.5 {
                1.0
            } else {
                -1.0
            }
        }
        _ => {
            let t = if p < 0.5 { p * 2.0 } else { (p - 0.5) * 2.0 };
            let mag = 10f32.powf(-1.2 * t);
            if p < 0.5 {
                mag
            } else {
                -mag
            }
        }
    }
}

/// Quantize a frequency onto the chip's F-number and block, then return
/// the frequency the chip would actually produce, plus the block and f-number
/// the envelope uses.
pub fn hardware_pitch(hz: f32) -> (f32, u8, u16) {
    if hz < 1.0 {
        return (0.0, 0, 0);
    }
    let mut fallback = (hz, 0u8, 0u16);
    for block in (0..8).rev() {
        let scale = (1u32 << (20 - block)) as f32;
        let raw = hz * scale / NATIVE_HZ;
        if (0.0..1024.0).contains(&raw) {
            let fnum = raw as u16;
            let q = fnum as f32 * NATIVE_HZ / scale;
            if raw >= 512.0 {
                return (q, block as u8, fnum);
            }
            fallback = (q, block as u8, fnum);
        }
    }
    fallback
}

pub fn feedback_amount(fb: u8) -> f32 {
    let fb = fb & 7;
    if fb == 0 {
        0.0
    } else {
        // Two full-scale samples (peak 8168) summed, shifted by (10 - fb),
        // over 1024 phase steps per cycle. One stored sample stands in for the pair.
        (16336.0 / 1024.0) * 0.5f32.powi(10 - fb as i32)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waveforms_have_their_shapes() {
        let mut neg = false;
        let mut half_neg = false;
        for i in 0..64 {
            let p = i as f32 / 64.0;
            if waveform(0, p) < 0.0 {
                neg = true;
            }
            if waveform(1, p) < -0.001 {
                half_neg = true;
            }
        }
        assert!(neg);
        assert!(!half_neg);
        assert!((waveform(6, 0.1) - 1.0).abs() < 1e-4);
        assert!((waveform(6, 0.7) + 1.0).abs() < 1e-4);
    }

    #[test]
    fn hardware_pitch_stays_near_the_requested_a4() {
        let (q, _, _) = hardware_pitch(440.0);
        assert!((q - 440.0).abs() / 440.0 < 0.02, "{q}");
    }

    #[test]
    fn waveforms_match_the_eight_register_shapes() {
        assert!(waveform(2, 0.3) > 0.0 && waveform(2, 0.8) > 0.0);
        assert!(waveform(3, 0.1) > 0.2);
        assert!(waveform(3, 0.4).abs() < 1e-5);
        assert!(waveform(3, 0.6) > 0.2);
        assert!(waveform(3, 0.8).abs() < 1e-5);
        assert!((waveform(3, 0.1) - waveform(3, 0.6)).abs() < 1e-4);
        assert!(waveform(4, 0.1).abs() > 0.2);
        assert!(waveform(4, 0.8).abs() < 1e-5);
        assert!(waveform(5, 0.1) > 0.0 && waveform(5, 0.8).abs() < 1e-5);
        assert!(waveform(7, 0.05) > waveform(7, 0.4));
    }

    #[test]
    fn key_scale_follows_the_chip_table() {
        assert_eq!(ksl_db(0x00, 7, 0x3ff), 0.0);
        let three = ksl_db(1 << 6, 7, 0x3c0);
        assert!((three - 21.0).abs() < 0.1, "{three}");
        let half = ksl_db(2 << 6, 7, 0x3c0);
        assert!((half - 10.5).abs() < 0.1, "{half}");
        let deep = ksl_db(3 << 6, 7, 0x3c0);
        assert!((deep - 42.0).abs() < 0.1, "{deep}");
        assert_eq!(ksl_db(1 << 6, 0, 0x3c0), 0.0);
    }

    #[test]
    fn envelope_follows_attack_sustain_and_release_rules() {
        let mut silent = Operator::new(OpRegs { atdec: 0x00, ..tone_regs(false) });
        silent.key_on();
        drive(&mut silent, 400);
        assert!(silent.attenuation() > 90.0, "AR 0 must stay silent");

        let mut instant = Operator::new(OpRegs { atdec: 0xF4, ..tone_regs(true) });
        instant.key_on();
        let _ = instant.sample(0.0, 1.0, 0.0, 0.0, 48_000.0, 4, 600, 440.0);
        assert!(instant.attenuation() < 0.5, "AR 15 is immediate");

        let mut held = Operator::new(OpRegs { atdec: 0xFC, susrel: 0x20, ..tone_regs(true) });
        held.key_on();
        drive(&mut held, 48_000);
        let parked = held.attenuation();
        // Sustain level 2 is 6 dB (16 envelope steps of 0.1875 dB).
        assert!((parked - 6.0).abs() < 0.5, "EGT should park at 6 dB, got {parked}");
        drive(&mut held, 48_000);
        assert!((held.attenuation() - parked).abs() < 0.5, "EGT holds at sustain, got {parked} then {}", held.attenuation());

        let mut perc = Operator::new(OpRegs { atdec: 0xFA, susrel: 0x28, ..tone_regs(false) });
        perc.key_on();
        drive(&mut perc, 8_000);
        let early = perc.attenuation();
        drive(&mut perc, 24_000);
        assert!(perc.attenuation() > early + 6.0, "EGT off keeps decaying while keyed ({early} -> {})", perc.attenuation());
    }

    #[test]
    fn decay_and_attack_match_the_published_rate_table() {
        // Rate 32 is DR 8 with key-scale offset 0 (block 0, F-number below 512).
        // Published full decay is 328.87 ms, so 48 dB is half of that.
        let decay_ms = ms_until(0xF8, 0xF0, false, false, 0, 0, |db| db >= 48.0);
        assert!((decay_ms - 164.4).abs() < 8.0, "rate 32 decay to 48 dB was {decay_ms} ms");

        // Same DR, top octave, F-number bit 9 set: key-scale number 15.
        // KSR off adds 3, KSR on adds 15, so both finish sooner than rate 32.
        let ksr_off = ms_until(0xF8, 0xF0, false, false, 7, 0x200, |db| db >= 48.0);
        let ksr_on = ms_until(0xF8, 0xF0, false, true, 7, 0x200, |db| db >= 48.0);
        assert!(ksr_off < decay_ms, "KSR off {ksr_off} should beat rate 32 {decay_ms}");
        assert!(ksr_on < ksr_off * 0.6, "KSR on {ksr_on} should beat KSR off {ksr_off}");

        // Rate 32 attack is published at about 22.5 ms. Still quiet at 5 ms.
        let early = attenuation_after(0x80, 0x00, true, 0, 0, 240);
        assert!(early > 30.0, "rate 32 attack still quiet at 5 ms, got {early}");
        let attack_ms = ms_until(0x80, 0x00, true, false, 0, 0, |db| db < 1.0);
        assert!((attack_ms - 22.5).abs() < 4.0, "rate 32 attack was {attack_ms} ms");
    }

    fn ms_until(
        atdec: u8,
        susrel: u8,
        egt: bool,
        ksr: bool,
        block: u8,
        fnum: u16,
        done: impl Fn(f32) -> bool,
    ) -> f32 {
        let mut op = Operator::new(regs(atdec, susrel, egt, ksr));
        op.key_on();
        for i in 0..48_000 {
            let _ = op.sample(0.0, 1.0, 0.0, 0.0, 48_000.0, block, fnum, 110.0);
            if done(op.attenuation()) {
                return (i + 1) as f32 * 1000.0 / 48_000.0;
            }
        }
        f32::INFINITY
    }

    fn attenuation_after(atdec: u8, susrel: u8, egt: bool, block: u8, fnum: u16, n: usize) -> f32 {
        let mut op = Operator::new(regs(atdec, susrel, egt, false));
        op.key_on();
        for _ in 0..n {
            let _ = op.sample(0.0, 1.0, 0.0, 0.0, 48_000.0, block, fnum, 110.0);
        }
        op.attenuation()
    }

    fn regs(atdec: u8, susrel: u8, egt: bool, ksr: bool) -> OpRegs {
        let mut avekf = 0x01;
        if egt {
            avekf |= 0x20;
        }
        if ksr {
            avekf |= 0x10;
        }
        OpRegs { avekf, ksl_tl: 0, atdec, susrel, wave: 0 }
    }

    fn tone_regs(egt: bool) -> OpRegs {
        OpRegs { avekf: if egt { 0x21 } else { 0x01 }, ksl_tl: 0, atdec: 0, susrel: 0, wave: 0 }
    }

    fn drive(op: &mut Operator, n: usize) {
        for _ in 0..n {
            let _ = op.sample(0.0, 1.0, 0.0, 0.0, 48_000.0, 4, 600, 440.0);
        }
    }

    #[test]
    fn published_opl_column_across_rates() {
        // Ohrendorf, "OPL3 analyzed", OPL column (3.58 MHz crystal), full 96 dB.
        let rows = [
            (48u32, 1.41f32, 20.55f32),
            (40, 5.63, 82.22),
            (36, 11.26, 164.43),
            (32, 22.53, 328.87),
            (24, 90.10, 1315.47),
            (16, 360.40, 5261.90),
        ];
        for (rate, attack_ms, decay_ms) in rows {
            let nibble = (rate / 4) as u8;
            // Sustain level 15 parks at 93 dB, so release continues at the same rate to 96 dB.
            let decay = ms_until_cap(0xF0 | nibble, 0xF0 | nibble, false, 400_000, |db| db >= 95.5);
            let attack = ms_until_cap(nibble << 4, 0x00, true, 400_000, |db| db == 0.0);
            let decay_err = (decay - decay_ms).abs() / decay_ms;
            let attack_err = (attack - attack_ms).abs() / attack_ms;
            assert!(decay_err < 0.01, "rate {rate} decay {decay:.2} vs {decay_ms}");
            assert!(attack_err < 0.01, "rate {rate} attack {attack:.2} vs {attack_ms}");
        }
    }

    fn ms_until_cap(atdec: u8, susrel: u8, egt: bool, cap: usize, done: impl Fn(f32) -> bool) -> f32 {
        let mut op = Operator::new(regs(atdec, susrel, egt, false));
        op.key_on();
        for i in 0..cap {
            let _ = op.sample(0.0, 1.0, 0.0, 0.0, 48_000.0, 0, 0, 110.0);
            if done(op.attenuation()) {
                return (i + 1) as f32 * 1000.0 / 48_000.0;
            }
        }
        f32::INFINITY
    }
}
