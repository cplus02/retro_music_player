//! Reader for the WOPL bank layout.
//!
//! The on-disk arrangement is the one published with Wohlstand's bank
//! format (MIT). This parser is a separate implementation of that layout.
//!
//! File shape, version 2 and 3:
//! magic `WOPL3-BANK\\0` (11), version u16 LE, melodic count u16 BE,
//! percussion count u16 BE, flags u8, volume model u8,
//! then for version >= 2 each bank has 32-byte name + LSB + MSB,
//! then 128 instruments of 62 bytes (v2) or 66 bytes (v3).

use crate::bank::{Bank, BankSet, Instrument};
use crate::operator::OpRegs;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WoplError {
    Truncated,
    BadMagic,
    NewerVersion,
    Empty,
}

pub fn parse(data: &[u8]) -> Result<BankSet, WoplError> {
    if data.len() < 11 {
        return Err(WoplError::Truncated);
    }
    if &data[0..11] != b"WOPL3-BANK\0" {
        return Err(WoplError::BadMagic);
    }
    let mut at = 11;
    let version = read_u16_le(data, &mut at)?;
    if version > 3 {
        return Err(WoplError::NewerVersion);
    }
    if data.len() < at + 6 {
        return Err(WoplError::Truncated);
    }
    let melodic_n = u16::from_be_bytes([data[at], data[at + 1]]) as usize;
    let perc_n = u16::from_be_bytes([data[at + 2], data[at + 3]]) as usize;
    let flags = data[at + 4];
    let volume_model_id = data[at + 5];
    at += 6;
    if melodic_n == 0 && perc_n == 0 {
        return Err(WoplError::Empty);
    }
    let inst_size: usize = if version > 2 { 66 } else { 62 };
    let mut melodic = Vec::with_capacity(melodic_n);
    let mut percussion = Vec::with_capacity(perc_n);
    if version >= 2 {
        for percussion_bank in [false, true] {
            let n = if percussion_bank { perc_n } else { melodic_n };
            for _ in 0..n {
                if data.len() < at + 34 {
                    return Err(WoplError::Truncated);
                }
                let name = cstr(&data[at..at + 32]);
                let lsb = data[at + 32];
                let msb = data[at + 33];
                at += 34;
                let bank = Bank {
                    name,
                    msb,
                    lsb,
                    percussion: percussion_bank,
                    instruments: Vec::new(),
                };
                if percussion_bank {
                    percussion.push(bank);
                } else {
                    melodic.push(bank);
                }
            }
        }
    } else {
        for _ in 0..melodic_n {
            melodic.push(Bank {
                name: String::new(),
                msb: 0,
                lsb: 0,
                percussion: false,
                instruments: Vec::new(),
            });
        }
        for _ in 0..perc_n {
            percussion.push(Bank {
                name: String::new(),
                msb: 0,
                lsb: 0,
                percussion: true,
                instruments: Vec::new(),
            });
        }
    }
    for bank in melodic.iter_mut().chain(percussion.iter_mut()) {
        let mut instruments = Vec::with_capacity(128);
        for _ in 0..128 {
            if data.len() < at + inst_size {
                return Err(WoplError::Truncated);
            }
            instruments.push(parse_instrument(&data[at..at + inst_size], version));
            at += inst_size;
        }
        bank.instruments = instruments;
    }
    Ok(BankSet {
        melodic,
        percussion,
        deep_tremolo: flags & 0x01 != 0,
        deep_vibrato: flags & 0x02 != 0,
        mt32_defaults: flags & 0x04 != 0,
        volume_model_id,
    })
}

fn parse_instrument(raw: &[u8], version: u16) -> Instrument {
    let mut ops = [OpRegs::default(); 4];
    for (i, op) in ops.iter_mut().enumerate() {
        let off = 42 + i * 5;
        *op = OpRegs {
            avekf: raw[off],
            ksl_tl: raw[off + 1],
            atdec: raw[off + 2],
            susrel: raw[off + 3],
            wave: raw[off + 4],
        };
    }
    let (delay_on_ms, delay_off_ms) = if version >= 3 && raw.len() >= 66 {
        (u16::from_be_bytes([raw[62], raw[63]]), u16::from_be_bytes([raw[64], raw[65]]))
    } else {
        (0, 0)
    };
    Instrument {
        name: cstr(&raw[0..32]),
        note_offset1: i16::from_be_bytes([raw[32], raw[33]]),
        note_offset2: i16::from_be_bytes([raw[34], raw[35]]),
        velocity_offset: raw[36] as i8,
        detune: raw[37] as i8,
        fixed_note: raw[38],
        flags: raw[39],
        fb_conn1: raw[40],
        fb_conn2: raw[41],
        ops,
        delay_on_ms,
        delay_off_ms,
    }
}

fn read_u16_le(data: &[u8], at: &mut usize) -> Result<u16, WoplError> {
    if data.len() < *at + 2 {
        return Err(WoplError::Truncated);
    }
    let v = u16::from_le_bytes([data[*at], data[*at + 1]]);
    *at += 2;
    Ok(v)
}

fn cstr(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end]).into_owned()
}

/// Build a version-3 bank file. Used by tests and by anyone embedding a bank.
pub fn write_v3(set: &BankSet) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(b"WOPL3-BANK\0");
    out.extend_from_slice(&3u16.to_le_bytes());
    out.extend_from_slice(&(set.melodic.len() as u16).to_be_bytes());
    out.extend_from_slice(&(set.percussion.len() as u16).to_be_bytes());
    let mut flags = 0u8;
    if set.deep_tremolo {
        flags |= 0x01;
    }
    if set.deep_vibrato {
        flags |= 0x02;
    }
    if set.mt32_defaults {
        flags |= 0x04;
    }
    out.push(flags);
    out.push(set.volume_model_id);
    for bank in set.melodic.iter().chain(set.percussion.iter()) {
        let mut name = [0u8; 32];
        let bytes = bank.name.as_bytes();
        let n = bytes.len().min(32);
        name[..n].copy_from_slice(&bytes[..n]);
        out.extend_from_slice(&name);
        out.push(bank.lsb);
        out.push(bank.msb);
    }
    for bank in set.melodic.iter().chain(set.percussion.iter()) {
        for inst in &bank.instruments {
            out.extend_from_slice(&write_instrument(inst));
        }
    }
    out
}

fn write_instrument(inst: &Instrument) -> [u8; 66] {
    let mut raw = [0u8; 66];
    let bytes = inst.name.as_bytes();
    let n = bytes.len().min(31);
    raw[..n].copy_from_slice(&bytes[..n]);
    raw[32..34].copy_from_slice(&inst.note_offset1.to_be_bytes());
    raw[34..36].copy_from_slice(&inst.note_offset2.to_be_bytes());
    raw[36] = inst.velocity_offset as u8;
    raw[37] = inst.detune as u8;
    raw[38] = inst.fixed_note;
    raw[39] = inst.flags;
    raw[40] = inst.fb_conn1;
    raw[41] = inst.fb_conn2;
    for (i, op) in inst.ops.iter().enumerate() {
        let off = 42 + i * 5;
        raw[off] = op.avekf;
        raw[off + 1] = op.ksl_tl;
        raw[off + 2] = op.atdec;
        raw[off + 3] = op.susrel;
        raw[off + 4] = op.wave;
    }
    raw[62..64].copy_from_slice(&inst.delay_on_ms.to_be_bytes());
    raw[64..66].copy_from_slice(&inst.delay_off_ms.to_be_bytes());
    raw
}
