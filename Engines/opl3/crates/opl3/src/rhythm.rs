//! Rhythm voices.
//!
//! On a real chip, turning rhythm mode on replaces channels 6-8 for the
//! whole chip. That is selectable here with [`RhythmMode::ChipWide`], but
//! the default plays each drum on its own voice so a snare cannot mute a
//! melody. The noise is an original LFSR used as the noise ingredient the
//! drum algorithms need. It is not a copy of any emulator's bit mixer.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RhythmKind {
    Bass,
    Snare,
    Tom,
    Cymbal,
    Hat,
}

impl RhythmKind {
    pub fn from_flags(flags: u8) -> Option<Self> {
        match flags & 0x38 {
            0x08 => Some(Self::Bass),
            0x10 => Some(Self::Snare),
            0x18 => Some(Self::Tom),
            0x20 => Some(Self::Cymbal),
            0x28 => Some(Self::Hat),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RhythmMode {
    /// Each drum voice adds its own noise. Other voices are untouched.
    PerVoice,
    /// Reserved for a later chip-wide switch. Rendering still uses the
    /// per-voice shapes; allocation can refuse melodic notes while a drum
    /// holds the shared kit. See [`crate::Policies`].
    ChipWide,
}

#[derive(Clone, Debug)]
pub struct Noise {
    state: u32,
}

impl Noise {
    pub fn new() -> Self {
        Self { state: 0x1_ffff }
    }

    pub fn bit(&mut self) -> bool {
        let bit = ((self.state >> 0) ^ (self.state >> 14)) & 1;
        self.state = (self.state >> 1) | (bit << 22);
        bit == 1
    }
}

impl Default for Noise {
    fn default() -> Self {
        Self::new()
    }
}

/// Shape a carrier sample into a drum. `fm` is the plain FM sample.
pub fn shape(kind: RhythmKind, phase: f32, noise_on: bool, fm: f32) -> f32 {
    let p = phase.rem_euclid(1.0);
    let noise = if noise_on { 0.85 } else { -0.85 };
    match kind {
        RhythmKind::Bass | RhythmKind::Tom => fm,
        RhythmKind::Snare => {
            let tone = if p < 0.5 { 0.55 } else { -0.55 };
            tone * 0.35 + noise * 0.65
        }
        RhythmKind::Hat => noise * (0.35 + 0.65 * ((p * 6.0) as i32 & 1) as f32),
        RhythmKind::Cymbal => {
            let metal = if ((p * 5.0) as i32 ^ if noise_on { 1 } else { 0 }) & 1 == 0 {
                0.7
            } else {
                -0.25
            };
            metal
        }
    }
}
