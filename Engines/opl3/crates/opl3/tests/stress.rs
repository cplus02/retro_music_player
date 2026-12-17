//! FFI stress: random MIDI, sample rates, block sizes, and a 10 minute soak.
//! Prints the numbers the integration report needs.

use opl3::Engine;
use std::time::Instant;

fn xorshift(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    x
}

fn bad_sample(sample: f32) -> bool {
    if !sample.is_finite() || sample.abs() > 1.0 {
        return true;
    }
    let bits = sample.to_bits();
    let exp = (bits >> 23) & 0xff;
    let frac = bits & 0x007f_ffff;
    exp == 0 && frac != 0
}

fn scan(left: &[f32], right: &[f32]) -> usize {
    left.iter().chain(right.iter()).filter(|sample| bad_sample(**sample)).count()
}

fn push_event(engine: &mut Engine, kind: u64, ch: u8, a: u8, b: u8) {
    match kind % 10 {
        0 => engine.note_on(ch, a & 127, b & 127),
        1 => engine.note_off(ch, a & 127),
        2 => engine.control(ch, a, b & 127),
        3 => engine.program(ch, a & 127),
        4 => engine.pitch_bend(ch, (a as u16) << 7 | (b as u16 & 127)),
        5 => engine.channel_pressure(ch, b & 127),
        6 => engine.key_pressure(ch, a & 127, b & 127),
        7 => engine.set_smart_clarity((b as f32) / 127.0),
        8 => engine.all_sound_off(),
        _ => engine.reset(2),
    }
}

#[test]
fn random_midi_stays_finite_across_rates_and_blocks() {
    let mut left = [0f32; 4096];
    let mut right = [0f32; 4096];
    let mut bad = 0usize;
    let mut events = 0u64;
    let started = Instant::now();
    let mut engine = Engine::new(48_000.0);
    engine.set_chips(4);
    let mut rng = 0x00C0_FFEE_u64;
    for n in 0..2_000_000u64 {
        let roll = xorshift(&mut rng);
        let ch = (roll & 15) as u8;
        let extreme = roll & 0x3000_0000 != 0;
        let a = if extreme { if roll & 1 == 0 { 0 } else { 127 } } else { (roll >> 8) as u8 };
        let b = if extreme { if roll & 2 == 0 { 0 } else { 127 } } else { (roll >> 16) as u8 };
        push_event(&mut engine, roll >> 32, ch, a, b);
        events += 1;
        if n % 16 == 0 {
            engine.render(&mut left[..32], &mut right[..32]);
            bad += scan(&left[..32], &right[..32]);
        }
    }
    let rates = [8_000.0_f32, 22_050.0, 44_100.0, 48_000.0, 96_000.0, 192_000.0];
    let blocks = [1usize, 2, 63, 512, 4096, 0];
    for rate in rates {
        engine.set_sample_rate(rate);
        engine.note_on(0, 60, 100);
        engine.note_on(0, 64, 90);
        for block in blocks {
            engine.render(&mut left[..block], &mut right[..block]);
            bad += scan(&left[..block], &right[..block]);
        }
        engine.all_sound_off();
    }
    eprintln!(
        "stress events={events} bad_samples={bad} seconds={:.2}",
        started.elapsed().as_secs_f64()
    );
    assert_eq!(bad, 0, "non-finite, out of range, or denormal samples: {bad}");
    assert!(events >= 2_000_000);
}

#[repr(C)]
struct TimeValue {
    sec: i32,
    usec: i32,
}

#[repr(C)]
struct MachTaskBasicInfo {
    virtual_size: u64,
    resident_size: u64,
    resident_size_max: u64,
    user_time: TimeValue,
    system_time: TimeValue,
    policy: i32,
    suspend_count: i32,
}

extern "C" {
    fn mach_task_self() -> u32;
    fn task_info(task: u32, flavor: u32, info: *mut MachTaskBasicInfo, count: *mut u32) -> i32;
}

fn rss_bytes() -> u64 {
    let mut info = MachTaskBasicInfo {
        virtual_size: 0,
        resident_size: 0,
        resident_size_max: 0,
        user_time: TimeValue { sec: 0, usec: 0 },
        system_time: TimeValue { sec: 0, usec: 0 },
        policy: 0,
        suspend_count: 0,
    };
    let mut count = (std::mem::size_of::<MachTaskBasicInfo>() / 4) as u32;
    let rc = unsafe { task_info(mach_task_self(), 20, &mut info, &mut count) };
    assert_eq!(rc, 0, "task_info failed: {rc}");
    info.resident_size
}

#[test]
fn soak_ten_minutes_of_audio_stays_bounded() {
    let mut engine = Engine::new(48_000.0);
    engine.set_chips(4);
    let mut left = [0f32; 512];
    let mut right = [0f32; 512];
    let mut rng = 0x0005_0A0A_u64;
    for _ in 0..1000 {
        let roll = xorshift(&mut rng);
        engine.note_on((roll & 15) as u8, ((roll >> 4) & 127) as u8, 96);
        engine.render(&mut left, &mut right);
    }
    let start_rss = rss_bytes();
    let started = Instant::now();
    let mut frames = 0u64;
    let mut bad = 0usize;
    let mut peak = 0f32;
    let target = 48_000u64 * 60 * 10;
    while frames < target {
        let roll = xorshift(&mut rng);
        if roll & 7 == 0 {
            engine.note_on((roll & 15) as u8, ((roll >> 4) & 127) as u8, ((roll >> 12) & 127) as u8);
        } else if roll & 7 == 1 {
            engine.note_off((roll & 15) as u8, ((roll >> 4) & 127) as u8);
        } else if roll & 31 == 2 {
            engine.set_smart_clarity(((roll >> 8) & 255) as f32 / 255.0);
        }
        engine.render(&mut left, &mut right);
        bad += scan(&left, &right);
        for sample in left.iter().chain(right.iter()) {
            peak = peak.max(sample.abs());
        }
        frames += left.len() as u64;
    }
    let end_rss = rss_bytes();
    let cpu = started.elapsed().as_secs_f64();
    eprintln!(
        "soak frames={frames} audio_seconds={:.1} cpu_seconds={cpu:.2} peak={peak:.5} bad={bad} rss_start={start_rss} rss_end={end_rss}",
        frames as f64 / 48_000.0
    );
    assert_eq!(bad, 0);
    assert!(peak <= 1.0);
    assert!(peak > 0.0, "soak rendered silence");
    let growth = end_rss.saturating_sub(start_rss);
    assert!(
        growth <= 1_048_576,
        "RSS grew by {growth} bytes ({start_rss} -> {end_rss})"
    );
}
