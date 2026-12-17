//! OPL3 FM engine for the MIDI Player.
//!
//! Sound generation follows the YMF262 register model: operators, eight
//! waveforms, the f-number pitch grid, and the four published 4-operator
//! wirings. Historical exceptions (volume curves, pseudo-4-op, chip-wide
//! rhythm, three-state pan) are policies. This is not a translation of
//! libADLMIDI or Nuked OPL3.

mod bank;
mod capi;
mod engine;
mod midi;
mod operator;
mod rhythm;
mod wopl;

pub use bank::{op as op_regs, Bank, BankSet, Instrument, VoiceKind};
pub use engine::{BlankPolicy, Engine, OpOrder, OverflowPolicy, PitchGrid, Policies};
pub use midi::{PanLaw, VolumeCurve, VolumeModel};
pub use rhythm::{RhythmKind, RhythmMode};
pub use wopl::{parse, write_v3, WoplError};
