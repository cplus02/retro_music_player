//! Per-channel MIDI state. Controllers that change an OPL voice are stored
//! here. GS and XG system exclusive stay in the player's compatibility
//! layer. This engine sees already-routed channel messages.

#[derive(Clone, Debug)]
pub struct Channel {
    pub program: u8,
    pub bank_msb: u8,
    pub bank_lsb: u8,
    pub volume: u8,
    pub expression: u8,
    pub pan: u8,
    pub bend: u16,
    pub bend_range: u8,
    pub rpn_msb: u8,
    pub rpn_lsb: u8,
    pub data_msb: u8,
    pub mod_wheel: u8,
    pub pressure: u8,
    pub sustain: bool,
    pub sostenuto: bool,
    pub soft: bool,
    pub portamento: bool,
    pub portamento_time: u8,
    pub key_pressure: [u8; 128],
    /// Note is logically down or held by a pedal.
    pub held: [bool; 128],
}

impl Channel {
    pub fn new(bend_range: u8) -> Self {
        Self {
            program: 0,
            bank_msb: 0,
            bank_lsb: 0,
            volume: 100,
            expression: 127,
            pan: 64,
            bend: 8192,
            bend_range,
            rpn_msb: 127,
            rpn_lsb: 127,
            data_msb: 0,
            mod_wheel: 0,
            pressure: 0,
            sustain: false,
            sostenuto: false,
            soft: false,
            portamento: false,
            portamento_time: 0,
            key_pressure: [0; 128],
            held: [false; 128],
        }
    }

    pub fn reset_controllers(&mut self, bend_range: u8) {
        let program = self.program;
        let msb = self.bank_msb;
        let lsb = self.bank_lsb;
        *self = Self::new(bend_range);
        self.program = program;
        self.bank_msb = msb;
        self.bank_lsb = lsb;
    }

    /// Semitone offset from the bend wheel, center 8192.
    pub fn bend_semitones(&self) -> f32 {
        let span = self.bend_range as f32;
        let norm = (self.bend as f32 - 8192.0) / 8192.0;
        norm * span
    }
}

/// How MIDI level becomes extra operator attenuation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VolumeCurve {
    /// Logarithmic, which matches TL being a dB step.
    NativeLog,
    /// Lift quiet notes so a linear MIDI value is not tiny on a log chip.
    Lifted,
    /// Apogee Sound System carrier law. Channel volume and velocity rewrite
    /// the operator's total level. On a normal FM voice only the carrier
    /// moves, so the tone stays put while the balance between channels follows
    /// the bank. An additive voice scales both operators.
    Apogee,
}

#[derive(Clone, Copy, Debug)]
pub struct VolumeModel {
    pub curve: VolumeCurve,
    /// When set, modulators lose level along with carriers. Some DOS
    /// drivers did this and later shipped a fix for additive voices.
    pub scale_modulators: bool,
}

impl VolumeModel {
    pub fn native() -> Self {
        Self { curve: VolumeCurve::NativeLog, scale_modulators: false }
    }

    /// Map a WOPL volume-model id onto a behavior class.
    /// Id 6 is the Apogee fixed law, which is what the Fat Man bank asks for.
    pub fn from_wopl_id(id: u8) -> Self {
        match id {
            0 => Self { curve: VolumeCurve::Lifted, scale_modulators: false },
            1 | 7 => Self { curve: VolumeCurve::NativeLog, scale_modulators: false },
            6 => Self { curve: VolumeCurve::Apogee, scale_modulators: false },
            // Drivers that also scaled the modulator.
            2 | 3 | 4 | 5 | 8 | 9 | 10 | 11 | 12 | 13 => {
                Self { curve: VolumeCurve::NativeLog, scale_modulators: true }
            }
            _ => Self::native(),
        }
    }

    /// Extra attenuation on top of the patch total level.
    /// `heard` is true for a carrier, and for both operators of an additive voice.
    pub fn extra_db(
        &self,
        inst_tl: u8,
        velocity: i16,
        volume: u8,
        expression: u8,
        heard: bool,
    ) -> f32 {
        if !heard && !self.scale_modulators {
            return 0.0;
        }
        match self.curve {
            VolumeCurve::Apogee => {
                let tl = inst_tl & 0x3f;
                let rewritten = apogee_tl(tl, velocity, volume, expression);
                (rewritten as f32 - tl as f32) * 0.75
            }
            VolumeCurve::NativeLog | VolumeCurve::Lifted => {
                self.carrier_db(velocity, volume, expression)
            }
        }
    }

    pub fn carrier_db(&self, velocity: i16, volume: u8, expression: u8) -> f32 {
        if let VolumeCurve::Apogee = self.curve {
            return (apogee_tl(0, velocity, volume, expression) as f32) * 0.75;
        }
        let vel = (velocity.clamp(1, 127) as f32) / 127.0;
        let vol = (volume as f32 / 127.0) * (expression as f32 / 127.0) * vel;
        let shaped = match self.curve {
            VolumeCurve::Lifted => vol.sqrt(),
            VolumeCurve::NativeLog | VolumeCurve::Apogee => vol,
        };
        if shaped <= 0.000_1 {
            96.0
        } else {
            (-20.0 * shaped.log10()).clamp(0.0, 96.0)
        }
    }
}

/// Rewrite one total-level byte the way the Apogee fixed law does.
/// Master stays at full: the player applies its own output gain later.
fn apogee_tl(inst_tl: u8, velocity: i16, volume: u8, expression: u8) -> u8 {
    let tl = (inst_tl & 0x3f) as u32;
    let vel = velocity.clamp(0, 127) as u32;
    let mixed = (volume as u32) * (expression as u32) * 127 / 16129;
    let mixed = mixed.min(127);
    let span = (63 - tl) * (vel + 0x80);
    let scaled = (mixed * span) >> 15;
    (scaled as u8) ^ 63
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PanLaw {
    /// Equal-power pan from CC10.
    Continuous,
    /// Left, center, or right, which is all the chip can do.
    ThreeState,
}

pub fn pan_gains(pan: u8, law: PanLaw, stereo_bits: u8) -> (f32, f32) {
    let (mut left, mut right) = match law {
        PanLaw::Continuous => {
            let x = (pan as f32 / 127.0).clamp(0.0, 1.0);
            let angle = x * std::f32::consts::FRAC_PI_2;
            (angle.cos(), angle.sin())
        }
        PanLaw::ThreeState => {
            if pan < 42 {
                (1.0, 0.0)
            } else if pan > 85 {
                (0.0, 1.0)
            } else {
                (0.707, 0.707)
            }
        }
    };
    // Bits 4 and 5 are the chip's right and left enables. A zero pair is
    // the OPL2 case: treat it as both, or the voice is silent.
    let enable = stereo_bits & 0x30;
    if enable != 0 {
        if enable & 0x20 == 0 {
            left = 0.0;
        }
        if enable & 0x10 == 0 {
            right = 0.0;
        }
    }
    (left, right)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apogee_rewrites_a_full_carrier_at_song_volume() {
        // Total level 0, velocity 100, channel volume 114, expression full.
        // The fixed Apogee law lands on total level 14, which is 10.5 dB down.
        assert_eq!(apogee_tl(0, 100, 114, 127), 14);
        let model = VolumeModel::from_wopl_id(6);
        let db = model.extra_db(0, 100, 114, 127, true);
        assert!((db - 10.5).abs() < 0.01, "{db}");
        // A normal FM modulator is not rewritten, so the tone does not go dull.
        assert_eq!(model.extra_db(18, 100, 114, 127, false), 0.0);
    }
}
