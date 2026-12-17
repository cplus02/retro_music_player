//! Instruments and banks. Operator 0 is the carrier and operator 1 is the
//! modulator, which is how the WOPL specification names them.

use crate::operator::OpRegs;
use crate::rhythm::RhythmKind;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceKind {
    TwoOp,
    FourOp,
    Pseudo4Op,
}

#[derive(Clone, Debug)]
pub struct Instrument {
    pub name: String,
    pub note_offset1: i16,
    pub note_offset2: i16,
    pub velocity_offset: i8,
    pub detune: i8,
    pub fixed_note: u8,
    pub flags: u8,
    pub fb_conn1: u8,
    pub fb_conn2: u8,
    pub ops: [OpRegs; 4],
    /// How long the reference player still counts this sound while the key
    /// is held. Not a delay before the note.
    pub delay_on_ms: u16,
    /// How long the reference player still counts the release. Not a delay
    /// before key-off.
    pub delay_off_ms: u16,
}

impl Default for Instrument {
    fn default() -> Self {
        Self {
            name: String::new(),
            note_offset1: 0,
            note_offset2: 0,
            velocity_offset: 0,
            detune: 0,
            fixed_note: 0,
            flags: 0x04,
            fb_conn1: 0x30,
            fb_conn2: 0x30,
            ops: [OpRegs::default(); 4],
            delay_on_ms: 0,
            delay_off_ms: 0,
        }
    }
}

impl Instrument {
    pub fn is_blank(&self) -> bool {
        self.flags & 0x04 != 0
    }

    pub fn kind(&self) -> VoiceKind {
        if self.flags & 0x01 != 0 {
            VoiceKind::FourOp
        } else if self.flags & 0x02 != 0 {
            VoiceKind::Pseudo4Op
        } else {
            VoiceKind::TwoOp
        }
    }

    pub fn rhythm(&self) -> Option<RhythmKind> {
        RhythmKind::from_flags(self.flags)
    }

    pub fn fixed_pitch(&self) -> bool {
        self.flags & 0x40 != 0
    }

    /// Slots of the 18-voice budget this instrument spends.
    pub fn slot_cost(&self) -> u8 {
        match self.kind() {
            VoiceKind::TwoOp => 1,
            VoiceKind::FourOp | VoiceKind::Pseudo4Op => 2,
        }
    }

    /// Register image without the name. Note-on copies this, not the String.
    pub(crate) fn patch(&self) -> VoicePatch {
        VoicePatch {
            note_offset1: self.note_offset1,
            note_offset2: self.note_offset2,
            velocity_offset: self.velocity_offset,
            detune: self.detune,
            fixed_note: self.fixed_note,
            flags: self.flags,
            fb_conn1: self.fb_conn1,
            fb_conn2: self.fb_conn2,
            ops: self.ops,
        }
    }
}

/// Everything a note-on needs from an instrument, and nothing it has to allocate.
#[derive(Clone, Copy, Debug)]
pub(crate) struct VoicePatch {
    pub note_offset1: i16,
    pub note_offset2: i16,
    pub velocity_offset: i8,
    pub detune: i8,
    pub fixed_note: u8,
    pub flags: u8,
    pub fb_conn1: u8,
    pub fb_conn2: u8,
    pub ops: [OpRegs; 4],
}

impl VoicePatch {
    pub(crate) fn is_blank(&self) -> bool {
        self.flags & 0x04 != 0
    }

    pub(crate) fn kind(&self) -> VoiceKind {
        if self.flags & 0x01 != 0 {
            VoiceKind::FourOp
        } else if self.flags & 0x02 != 0 {
            VoiceKind::Pseudo4Op
        } else {
            VoiceKind::TwoOp
        }
    }

    pub(crate) fn rhythm(&self) -> Option<RhythmKind> {
        RhythmKind::from_flags(self.flags)
    }

    pub(crate) fn fixed_pitch(&self) -> bool {
        self.flags & 0x40 != 0
    }

    pub(crate) fn slot_cost(&self) -> u8 {
        match self.kind() {
            VoiceKind::TwoOp => 1,
            VoiceKind::FourOp | VoiceKind::Pseudo4Op => 2,
        }
    }
}

#[derive(Clone, Debug)]
pub struct Bank {
    pub name: String,
    pub msb: u8,
    pub lsb: u8,
    pub percussion: bool,
    pub instruments: Vec<Instrument>,
}

impl Bank {
    pub fn program(&self, program: u8) -> &Instrument {
        &self.instruments[program as usize]
    }
}

#[derive(Clone, Debug)]
pub struct BankSet {
    pub melodic: Vec<Bank>,
    pub percussion: Vec<Bank>,
    pub deep_tremolo: bool,
    pub deep_vibrato: bool,
    pub mt32_defaults: bool,
    pub volume_model_id: u8,
}

impl BankSet {
    pub fn empty() -> Self {
        Self {
            melodic: Vec::new(),
            percussion: Vec::new(),
            deep_tremolo: false,
            deep_vibrato: false,
            mt32_defaults: false,
            volume_model_id: 1,
        }
    }

    pub fn find(&self, percussion: bool, msb: u8, lsb: u8) -> Option<&Bank> {
        let list = if percussion { &self.percussion } else { &self.melodic };
        list.iter()
            .find(|b| b.msb == msb && b.lsb == lsb)
            .or_else(|| list.iter().find(|b| b.msb == 0 && b.lsb == 0))
            .or_else(|| list.first())
    }
}

pub fn builtin() -> BankSet {
    let mut melodic = Bank {
        name: "Built-in".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments: vec![blank(); 128],
    };
    for program in 0..128 {
        melodic.instruments[program] = melodic_program(program as u8);
    }

    let mut drums = Bank {
        name: "Built-in Drums".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![blank(); 128],
    };
    // GM key map. Each hit is an original patch, grouped by how it should read.
    for key in [35, 36] {
        drums.instruments[key] = kick();
    }
    drums.instruments[37] = hit(RhythmKind::Tom, "Stick", 1, 10, 8, 12, 0);
    for key in [38, 40] {
        drums.instruments[key] = hit(RhythmKind::Snare, "Snare", 2, 8, 4, 9, 0);
    }
    drums.instruments[39] = hit(RhythmKind::Snare, "Clap", 3, 12, 2, 10, 0);
    for key in [41, 43, 45, 47, 48, 50, 60, 61, 62, 63, 64, 65, 78, 79] {
        drums.instruments[key] = hit(RhythmKind::Tom, "Tom", 1, 6, 8, 6, 0);
    }
    for key in [42, 44, 69, 70, 80] {
        drums.instruments[key] = hit(RhythmKind::Hat, "Hat", 6, 4, 0, 12, 0);
    }
    drums.instruments[46] = hit(RhythmKind::Hat, "Open Hat", 4, 8, 2, 6, 0);
    drums.instruments[54] = hit(RhythmKind::Hat, "Tambourine", 5, 6, 2, 8, 0);
    for key in [49, 57] {
        drums.instruments[key] = hit(RhythmKind::Cymbal, "Crash", 5, 10, 2, 4, 0);
    }
    for key in [51, 59] {
        drums.instruments[key] = hit(RhythmKind::Cymbal, "Ride", 4, 12, 4, 5, 0);
    }
    drums.instruments[52] = hit(RhythmKind::Cymbal, "China", 6, 8, 0, 7, 0);
    drums.instruments[55] = hit(RhythmKind::Cymbal, "Splash", 7, 6, 0, 9, 0);
    drums.instruments[53] = hit(RhythmKind::Tom, "Ride Bell", 3, 2, 6, 8, 12);
    drums.instruments[56] = hit(RhythmKind::Tom, "Cowbell", 2, 1, 4, 9, 12);
    drums.instruments[58] = hit(RhythmKind::Tom, "Vibraslap", 4, 8, 4, 11, 0);
    for key in [66, 67] {
        drums.instruments[key] = hit(RhythmKind::Tom, "Agogo", 2, 2, 6, 10, 7);
    }
    for key in [71, 72] {
        drums.instruments[key] = hit(RhythmKind::Tom, "Whistle", 1, 14, 18, 8, 12);
    }
    for key in [73, 74, 75, 76, 77] {
        drums.instruments[key] = hit(RhythmKind::Tom, "Wood", 1, 4, 6, 11, 5);
    }
    drums.instruments[81] = hit(RhythmKind::Cymbal, "Triangle", 8, 4, 8, 5, 12);

    BankSet {
        melodic: vec![melodic],
        percussion: vec![drums],
        deep_tremolo: false,
        deep_vibrato: false,
        mt32_defaults: false,
        volume_model_id: 1,
    }
}

fn blank() -> Instrument {
    let mut inst = Instrument::default();
    inst.flags = 0x04;
    inst
}

/// Original two-operator designs, one behavior per GM family.
/// These are not taken from a shipped AdLib or WOPL bank.
fn melodic_program(program: u8) -> Instrument {
    let group = program / 8;
    let var = program % 8;
    let names = [
        "Piano", "Mallet", "Organ", "Guitar", "Bass", "Strings", "Ensemble", "Brass", "Reed",
        "Pipe", "Lead", "Pad", "Effect", "Ethnic", "Percussive", "Sound FX",
    ];
    let name = names[group as usize];
    match group {
        // Decay nibbles are for the real 49716 Hz clock. A written eighth note
        // (about 150–200 ms) has to stay up until note-off; the tail is the release.
        // This song is pianos and mallets. Chip-scale FM made the old
        // multiples (up to 14) a metallic hiss, so the modulator sits a
        // couple of octaves up and fades before the carrier does.
        0 | 1 => tuned_hammer(name, var, group == 1),
        2 if var < 5 => organ(name, 1, 2 + (var % 3), 2, 8, 0),
        2 => sustained(name, 1, 2, 2, 6, 13, 4, 1, 6, 6, 0, 0, 0),
        3 => percussive(name, 1, 1 + (var % 3), 0, 6, 15, 3, 15, 8, 5, 0),
        4 if var < 6 => {
            let mut bass = percussive(name, 0, 1, 0, 12 + var.min(4), 15, 3, 15, 7, 3, -12);
            bass.ops[0].ksl_tl |= 1 << 6;
            bass
        }
        4 => sustained(name, 0, 1, 0, 8, 13, 4, 2, 5, 4, -12, 0, 0),
        5 if var == 5 => percussive(name, 1, 2, 2, 8, 15, 4, 15, 9, 3, 0),
        5 => {
            // AR 5 is a slow swell on the published rate clock (audible near 30 ms).
            let mut strings = sustained(name, 1, 1, 4, 16, 5, 3, 2, 6, 2, 0, 0, 0);
            strings.ops[0].avekf |= 0x40;
            strings
        }
        6 if var < 3 => ensemble(name),
        6 => sustained(name, 1, 1, 4, 14, 10, 3, 2, 6, 2, 0, 0, 0),
        // Sustain level 0 keeps the modulator bright after the attack. A non-zero
        // level ducks it within a few hundred milliseconds on the real rate clock.
        7 => sustained(name, 1, 1, 0, 4 + (var % 3), 12, 4, 0, 6, 6, 0, 0, 0),
        8 => sustained(name, 1, 2, 2, 3, 12, 4, 2, 6, 7, 0, 1, 0),
        9 => sustained(name, 1, 1, 2, 34, 12, 3, 0, 7, 1, 0, 0, 0),
        10 => sustained(name, 1, 1, 0, 10, 14, 3, 1, 5, 4, 0, 6, 0),
        11 if var == 2 => pad_four(name),
        11 => sustained(name, 1, 1, 6, 18, 6, 2, 1, 4, 3, 0, 0, 0),
        12 => percussive(name, 1, 7, 0, 4, 12, 2, 15, 6, 4, (var as i16 - 3) * 3),
        13 => percussive(name, 1, 2, 0, 8, 15, 3, 15, 8, 4, 0),
        14 => percussive(name, 1, 4, 0, 6, 15, 4, 15, 10, 3, 0),
        _ => percussive(name, 1, 3 + (var % 4), 0, 8, 15, 4, 15, 12, 5, var as i16 * 2),
    }
}

/// Pianos (group 0) and mallets (group 1).
/// Carrier total-level is louder at 0. The modulator number is before the
/// builtin pad. Mallets in one family used to share a single recipe, so a
/// glockenspiel on the same note as a celesta came out as a second, harsher bell.
fn tuned_hammer(name: &str, var: u8, mallet: bool) -> Instrument {
    if mallet {
        return mallet_voice(name, var);
    }
    // Feedback in the upper half gives the hammer a stack of partials.
    // The modulator still fades first, so the held note does not stay a hiss.
    let (mult_m, tl_m, tl_c, fb, dr_c, dr_m, rr) = if var < 4 {
        (2, 2, 0, 6, 3, 7, 7)
    } else if var < 6 {
        (3, 8, 2, 5, 2, 6, 6)
    } else if var == 6 {
        // Harpsichord is a quiet pluck under the piano, not another lead.
        (2, 0, 16, 7, 4, 8, 8)
    } else {
        (2, 4, 2, 6, 4, 7, 8)
    };
    voice(name, 0, fb, 0, 1, false, tl_c, 15, dr_c, 15, rr, 0, mult_m, false, tl_m, 15, dr_m, 15, rr, 0, 0, 0)
}

fn mallet_voice(name: &str, var: u8) -> Instrument {
    match var {
        // Celesta: nearly pure, just under a piano. This tune repeats it on one pitch.
        0 => voice(name, 0, 0, 0, 1, false, 2, 15, 3, 15, 6, 0, 1, false, 40, 15, 8, 15, 8, 0, 0, 0),
        // Glockenspiel: quieter than the celesta, one high partial, not a second lead.
        1 => voice(name, 0, 2, 0, 1, false, 8, 15, 4, 15, 8, 0, 6, false, 12, 15, 9, 10, 10, 0, 0, 0),
        // Music box: close to the celesta, a little smaller.
        2 => voice(name, 0, 2, 0, 1, false, 4, 15, 4, 14, 7, 0, 5, false, 16, 15, 8, 12, 8, 0, 0, 0),
        // Vibraphone: round, and it holds the low notes.
        3 => voice(name, 0, 1, 0, 1, false, 4, 15, 2, 10, 5, 0, 1, false, 24, 15, 6, 10, 6, 0, 0, 0),
        // Marimba: the body is the fundamental.
        4 => voice(name, 0, 0, 0, 1, false, 8, 15, 4, 14, 7, 0, 2, false, 30, 15, 8, 12, 8, 0, 0, 0),
        // Xylophone: a brighter strike that thins out.
        5 => voice(name, 0, 3, 0, 1, false, 4, 15, 5, 12, 8, 0, 5, false, 8, 15, 10, 8, 10, 0, 0, 0),
        // Tubular bells: darker ring, under the mallets above it.
        6 => voice(name, 0, 4, 0, 1, false, 4, 15, 3, 8, 5, 0, 1, false, 14, 15, 6, 6, 6, 0, 0, 0),
        _ => voice(name, 0, 2, 0, 1, false, 10, 15, 4, 12, 7, 0, 2, false, 22, 15, 8, 12, 8, 0, 0, 0),
    }
}

fn percussive(
    name: &str,
    mult_c: u8,
    mult_m: u8,
    tl_c: u8,
    tl_m: u8,
    ar: u8,
    dr_c: u8,
    sl: u8,
    rr: u8,
    fb: u8,
    note_offset: i16,
) -> Instrument {
    voice(name, 0, fb, 0, mult_c, false, tl_c, ar, dr_c, sl, rr, 0, mult_m, false, tl_m, ar, dr_c.saturating_add(1), sl, rr, 0, note_offset, 0)
}

fn sustained(
    name: &str,
    mult_c: u8,
    mult_m: u8,
    tl_c: u8,
    tl_m: u8,
    ar: u8,
    dr: u8,
    sl: u8,
    rr: u8,
    fb: u8,
    note_offset: i16,
    wave_c: u8,
    wave_m: u8,
) -> Instrument {
    voice(name, 0, fb, 0, mult_c, true, tl_c, ar, dr, sl, rr, wave_c, mult_m, true, tl_m, ar, dr, sl, rr, wave_m, note_offset, 0)
}

fn organ(name: &str, mult_c: u8, mult_m: u8, tl_c: u8, tl_m: u8, fb: u8) -> Instrument {
    voice(name, 0, fb, 1, mult_c, true, tl_c, 14, 2, 0, 5, 0, mult_m, true, tl_m, 14, 2, 0, 5, 0, 0, 0)
}

fn ensemble(name: &str) -> Instrument {
    let mut inst = voice(name, 0x02, 2, 0, 1, true, 4, 10, 3, 2, 6, 0, 1, true, 14, 10, 3, 2, 6, 0, 0, 1);
    inst.fb_conn2 = 0x30 | (2 << 1);
    inst.ops[2] = inst.ops[0];
    inst.ops[3] = inst.ops[1];
    inst
}

fn pad_four(name: &str) -> Instrument {
    let mut inst = voice(name, 0x01, 3, 0, 1, true, 2, 11, 2, 1, 5, 0, 1, true, 12, 11, 2, 1, 5, 0, 0, 0);
    inst.fb_conn2 = 0x30 | (2 << 1);
    inst.ops[2] = op(1, true, 2, 11, 2, 1, 5, 0);
    inst.ops[3] = op(2, true, tame(14), 11, 2, 1, 5, 0);
    inst
}

fn kick() -> Instrument {
    let mut inst = hit(RhythmKind::Bass, "Kick", 1, 3, 8, 8, -7);
    inst.ops[1] = op(4, false, tame(6), 15, 12, 15, 12, 0);
    inst
}

fn hit(kind: RhythmKind, name: &str, mult_c: u8, mult_m: u8, tl_m: u8, rr: u8, note_offset: i16) -> Instrument {
    let flags = match kind {
        RhythmKind::Bass => 0x08,
        RhythmKind::Snare => 0x10,
        RhythmKind::Tom => 0x18,
        RhythmKind::Cymbal => 0x20,
        RhythmKind::Hat => 0x28,
    };
    voice(name, flags, 2, 0, mult_c, false, 0, 15, 4, 0, rr, 0, mult_m, false, tl_m, 15, 8, 0, rr, 0, note_offset, 0)
}

/// Extra total-level steps on builtin modulators only (0.75 dB each).
/// The recipes were written when FM was far too shallow. Chip-scale depth
/// needs this pad, or the same numbers turn into hiss. Loaded WOPL is untouched.
const BUILTIN_MOD_TL: u8 = 12;

fn tame(tl: u8) -> u8 {
    tl.saturating_add(BUILTIN_MOD_TL)
}

fn voice(
    name: &str,
    flags: u8,
    fb: u8,
    conn: u8,
    mult_c: u8,
    egt_c: bool,
    tl_c: u8,
    ar_c: u8,
    dr_c: u8,
    sl_c: u8,
    rr_c: u8,
    wave_c: u8,
    mult_m: u8,
    egt_m: bool,
    tl_m: u8,
    ar_m: u8,
    dr_m: u8,
    sl_m: u8,
    rr_m: u8,
    wave_m: u8,
    note_offset: i16,
    detune: i8,
) -> Instrument {
    Instrument {
        name: name.into(),
        flags,
        fb_conn1: 0x30 | ((fb & 7) << 1) | (conn & 1),
        fb_conn2: 0x30,
        ops: [
            op(mult_c, egt_c, tl_c, ar_c, dr_c, sl_c, rr_c, wave_c),
            op(mult_m, egt_m, tame(tl_m), ar_m, dr_m, sl_m, rr_m, wave_m),
            OpRegs::default(),
            OpRegs::default(),
        ],
        note_offset1: note_offset,
        detune,
        ..Instrument::default()
    }
}

pub fn op(mult: u8, egt: bool, tl: u8, ar: u8, dr: u8, sl: u8, rr: u8, wave: u8) -> OpRegs {
    let mut avekf = mult & 0x0f;
    if egt {
        avekf |= 0x20;
    }
    OpRegs {
        avekf,
        ksl_tl: tl & 0x3f,
        atdec: ((ar & 0x0f) << 4) | (dr & 0x0f),
        susrel: ((sl & 0x0f) << 4) | (rr & 0x0f),
        wave: wave & 7,
    }
}
