//! What a listener can check without a pair of speakers:
//! pitch against the chip grid, envelope shape, and whether families
//! actually differ (a piano dies, an organ holds, a flute stays purer
//! than brass).

use opl3::{write_v3, Bank, BankSet, Engine, Instrument};

fn render(engine: &mut Engine, seconds: f32) -> Vec<f32> {
    let n = (engine.sample_rate() * seconds) as usize;
    let mut left = vec![0.0; n];
    let mut right = vec![0.0; n];
    engine.render(&mut left, &mut right);
    left
}

fn rms(xs: &[f32]) -> f32 {
    if xs.is_empty() {
        return 0.0;
    }
    (xs.iter().map(|s| s * s).sum::<f32>() / xs.len() as f32).sqrt()
}

fn play(program: u8, note: u8, seconds: f32) -> (Vec<f32>, f32) {
    let mut engine = Engine::new(48_000.0);
    engine.program(0, program);
    engine.note_on(0, note, 110);
    let audio = render(&mut engine, seconds);
    (audio, engine.sample_rate())
}

fn slice_rms(xs: &[f32], sr: f32, from: f32, to: f32) -> f32 {
    let a = ((from * sr) as usize).min(xs.len());
    let b = ((to * sr) as usize).min(xs.len());
    rms(&xs[a..b])
}

fn mag(xs: &[f32], hz: f32, sr: f32) -> f32 {
    let n = xs.len().max(1) as f32;
    let mut re = 0.0f32;
    let mut im = 0.0f32;
    for (i, s) in xs.iter().enumerate() {
        let window = 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / n).cos();
        let phase = std::f32::consts::TAU * hz * i as f32 / sr;
        re += s * window * phase.cos();
        im += s * window * phase.sin();
    }
    (re * re + im * im).sqrt()
}

fn bright(xs: &[f32], sr: f32, from: f32, to: f32) -> f32 {
    let a = ((from * sr) as usize).min(xs.len());
    let b = ((to * sr) as usize).min(xs.len());
    let body = &xs[a..b];
    let high = [1500.0, 2200.0, 3000.0, 4000.0].into_iter().map(|hz| mag(body, hz, sr)).sum::<f32>();
    let low = [200.0, 400.0, 700.0].into_iter().map(|hz| mag(body, hz, sr)).sum::<f32>().max(1e-9);
    high / low
}

fn loudest_near(xs: &[f32], around: f32, sr: f32) -> f32 {
    let mut best_hz = around;
    let mut best = 0.0f32;
    let mut hz = around * 0.9;
    while hz < around * 1.1 {
        let m = mag(xs, hz, sr);
        if m > best {
            best = m;
            best_hz = hz;
        }
        hz += 1.0;
    }
    best_hz
}

fn harmonic_ratio(xs: &[f32], f0: f32, sr: f32) -> f32 {
    let fund = mag(xs, f0, sr).max(1e-9);
    let over = (2..=6).map(|k| mag(xs, f0 * k as f32, sr)).sum::<f32>();
    over / fund
}

#[test]
fn flute_a4_matches_the_chip_grid() {
    let (audio, sr) = play(73, 69, 0.4);
    let body = &audio[(0.12 * sr) as usize..];
    // Deep FM adds zero crossings, so pitch is the fundamental partial, not the crossing rate.
    let hz = loudest_near(body, 440.0, sr);
    assert!((hz - 440.0).abs() < 8.0, "heard {hz}");
}

#[test]
fn piano_decays_and_organ_holds() {
    let (piano, sr) = play(0, 60, 2.0);
    let early = slice_rms(&piano, sr, 0.05, 0.20);
    let late = slice_rms(&piano, sr, 1.50, 1.80);
    assert!(late < early * 0.45, "piano early {early} late {late}");

    let (organ, sr) = play(16, 60, 2.0);
    let early = slice_rms(&organ, sr, 0.25, 0.45);
    let late = slice_rms(&organ, sr, 1.50, 1.80);
    assert!(late > early * 0.75, "organ early {early} late {late}");
}

#[test]
fn an_eighth_note_is_still_there() {
    // Kyrandia-style lines are about 100–200 ms. The note has to last that long
    // while the key is down; dying inside the written length is what sounded too fast.
    for (program, note) in [(0u8, 60u8), (6, 68), (8, 60)] {
        let (audio, sr) = play(program, note, 0.4);
        let attack = slice_rms(&audio, sr, 0.02, 0.06);
        let held = slice_rms(&audio, sr, 0.16, 0.22);
        assert!(held > attack * 0.5, "program {program} attack {attack} held {held}");
    }
}

#[test]
fn strings_arrive_later_than_a_piano() {
    let (piano, sr) = play(0, 60, 0.12);
    let (strings, _) = play(40, 60, 0.12);
    let piano_attack = slice_rms(&piano, sr, 0.0, 0.03);
    let string_attack = slice_rms(&strings, sr, 0.0, 0.03);
    assert!(piano_attack > string_attack * 4.0, "piano {piano_attack} strings {string_attack}");
}

#[test]
fn families_do_not_share_one_spectrum() {
    let (flute, sr) = play(73, 60, 0.7);
    let (brass, _) = play(56, 60, 0.7);
    let (lead, _) = play(80, 60, 0.7);
    let f0 = 261.6;
    let a = (0.30 * sr) as usize;
    let b = (0.60 * sr) as usize;
    let flute_h = harmonic_ratio(&flute[a..b], f0, sr);
    let brass_h = harmonic_ratio(&brass[a..b], f0, sr);
    let flute_third = mag(&flute[a..b], f0 * 3.0, sr) / mag(&flute[a..b], f0, sr).max(1e-9);
    let lead_third = mag(&lead[a..b], f0 * 3.0, sr) / mag(&lead[a..b], f0, sr).max(1e-9);
    assert!(brass_h > flute_h * 1.4, "brass {brass_h} flute {flute_h}");
    assert!(brass_h > 0.25, "{brass_h}");
    // Chip-scale FM gives this pipe patch a real third. It still stays under a lead.
    assert!(flute_third < 0.55, "{flute_third}");
    assert!(lead_third > flute_third * 0.8, "lead {lead_third} flute {flute_third}");
}

#[test]
fn a_mallet_is_not_a_pure_harmonic_tone() {
    // Xylophone, not celesta: celesta is the pure mallet on purpose.
    let (bell, sr) = play(13, 76, 0.35);
    let (flute, _) = play(73, 76, 0.35);
    let body = bright(&bell, sr, 0.08, 0.22);
    let flute_body = bright(&flute, sr, 0.08, 0.22);
    assert!(body > flute_body * 1.3, "mallet {body} flute {flute_body}");
}

#[test]
fn kick_sits_low_and_the_hat_sits_high() {
    let mut engine = Engine::new(48_000.0);
    engine.note_on(9, 36, 120);
    let kick = render(&mut engine, 0.2);
    let mut engine = Engine::new(48_000.0);
    engine.note_on(9, 42, 120);
    let hat = render(&mut engine, 0.2);
    let sr = 48_000.0;
    let n = (0.12 * sr) as usize;
    let low = |xs: &[f32]| (0..4).map(|k| mag(xs, 40.0 + k as f32 * 20.0, sr)).sum::<f32>();
    let high = |xs: &[f32]| [2000.0, 3500.0, 5000.0, 7000.0].into_iter().map(|hz| mag(xs, hz, sr)).sum::<f32>();
    let kick_low = low(&kick[..n]);
    let kick_high = high(&kick[..n]).max(1e-9);
    let hat_low = low(&hat[..n]).max(1e-9);
    let hat_high = high(&hat[..n]);
    assert!(kick_low / kick_high > (hat_low / hat_high) * 2.0, "kick {kick_low}/{kick_high} hat {hat_low}/{hat_high}");
    assert!(hat_high > kick_high, "hat highs {hat_high} kick highs {kick_high}");
}

#[test]
fn key_scale_makes_the_high_note_quieter() {
    let mut set = BankSet::empty();
    let mut instruments = vec![Instrument::default(); 128];
    instruments[0] = Instrument {
        name: "Scaled".into(),
        flags: 0,
        fb_conn1: 0x30,
        ops: [
            {
                let mut regs = opl3::op_regs(1, true, 0, 15, 2, 0, 5, 0);
                regs.ksl_tl |= 1 << 6;
                regs
            },
            opl3::op_regs(1, true, 63, 15, 2, 0, 5, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
        ],
        ..Instrument::default()
    };
    set.melodic.push(Bank {
        name: "KSL".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments,
    });
    set.percussion.push(Bank {
        name: "None".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![Instrument::default(); 128],
    });
    let bytes = write_v3(&set);
    let tone = |note: u8| {
        let mut engine = Engine::new(48_000.0);
        engine.load_wopl(&bytes).unwrap();
        engine.note_on(0, note, 110);
        let audio = render(&mut engine, 0.4);
        slice_rms(&audio, 48_000.0, 0.15, 0.35)
    };
    let low = tone(48);
    let high = tone(84);
    assert!(low > high * 1.6, "low {low} high {high}");
}

#[test]
fn decay_time_stays_put_when_the_sample_rate_changes() {
    let ratio = |sr: f32| {
        let mut engine = Engine::new(sr);
        engine.note_on(0, 60, 110);
        let n = (sr * 1.0) as usize;
        let mut left = vec![0.0; n];
        let mut right = vec![0.0; n];
        engine.render(&mut left, &mut right);
        let mid = n / 2;
        rms(&left[mid..]) / rms(&left[..mid]).max(1e-9)
    };
    let slow = ratio(22_050.0);
    let fast = ratio(48_000.0);
    assert!((slow - fast).abs() < 0.08, "22050 {slow} 48000 {fast}");
}

#[test]
fn four_op_pad_sustains() {
    let (pad, sr) = play(90, 60, 1.6);
    let early = slice_rms(&pad, sr, 0.6, 0.8);
    let late = slice_rms(&pad, sr, 1.2, 1.4);
    assert!(early > 0.01, "{early}");
    assert!(late > early * 0.7, "early {early} late {late}");
}

#[test]
fn four_operator_wirings_follow_the_programmers_guide() {
    // Index order is WOPL: 0 carrier A (op2), 1 modulator A (op1),
    // 2 carrier B (op4), 3 modulator B (op3).
    // (conn A, conn B) and which of those four is summed to the output:
    // (0,0) serial, only op4; (1,0) op1 + chain; (0,1) two pairs; (1,1) op1 + op3 + op4.
    let cases = [
        (0u8, 0u8, [false, false, true, false]),
        (1, 0, [false, true, true, false]),
        (0, 1, [true, false, true, false]),
        (1, 1, [false, true, true, true]),
    ];
    let f0 = 261.6f32;
    let partial = [f0 * 2.0, f0, f0 * 4.0, f0 * 3.0];
    for (conn_a, conn_b, heard) in cases {
        for solo in 0..4 {
            let audio = render_instrument(wiring(conn_a, conn_b, solo), 60, 0.22);
            let sr = 48_000.0;
            let a = (0.05 * sr) as usize;
            let b = (0.18 * sr) as usize;
            let body = &audio[a..b];
            let level = rms(body);
            let own = mag(body, partial[solo], sr);
            let others = (0..4).filter(|i| *i != solo).map(|i| mag(body, partial[i], sr)).fold(0.0f32, f32::max);
            if heard[solo] {
                assert!(level > 0.02, "conn {conn_a},{conn_b} op {solo} should be heard, rms {level}");
                assert!(own > others * 4.0, "conn {conn_a},{conn_b} op {solo} peak {own} vs {others}");
            } else {
                assert!(level < 0.008, "conn {conn_a},{conn_b} op {solo} should stay quiet, rms {level}");
            }
        }
    }
}

fn wiring(conn_a: u8, conn_b: u8, solo: usize) -> Instrument {
    let mult = [2u8, 1, 4, 3];
    let mut ops = [opl3::op_regs(1, true, 63, 15, 0, 0, 0, 0); 4];
    for i in 0..4 {
        let tl = if i == solo { 0 } else { 63 };
        ops[i] = opl3::op_regs(mult[i], true, tl, 15, 0, 0, 0, 0);
    }
    Instrument {
        name: "Wire".into(),
        flags: 0x01,
        fb_conn1: 0x30 | (conn_a & 1),
        fb_conn2: 0x30 | (conn_b & 1),
        ops,
        ..Instrument::default()
    }
}

#[test]
fn full_modulation_reaches_the_chip_harmonic_spread() {
    // Feedback off, both operators at total level 0, same multiple.
    // A published chip measurement keeps about 33 partials above 1% of
    // the fundamental. The old 0.12-cycle index stopped at the 4th.
    let inst = fm_probe(0);
    let audio = render_instrument(inst, 60, 0.45);
    let sr = 48_000.0;
    let f0 = 261.6256;
    let a = (0.12 * sr) as usize;
    let b = (0.40 * sr) as usize;
    let body = &audio[a..b];
    let fund = mag(body, f0, sr).max(1e-9);
    let strong: Vec<u32> = (2..48)
        .filter(|k| mag(body, f0 * *k as f32, sr) > fund * 0.01)
        .collect();
    let highest = *strong.iter().max().unwrap_or(&0);
    assert!(
        strong.len() >= 24 && highest >= 28,
        "partials {} highest {highest}, expected the chip's wide spread",
        strong.len()
    );
}

fn fm_probe(fb: u8) -> Instrument {
    let tone = opl3::op_regs(1, true, 0, 15, 0, 0, 4, 0);
    Instrument {
        name: "Probe".into(),
        flags: 0,
        fb_conn1: 0x30 | ((fb & 7) << 1),
        ops: [tone, tone, opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0), opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0)],
        ..Instrument::default()
    }
}

fn render_instrument(inst: Instrument, note: u8, seconds: f32) -> Vec<f32> {
    let mut set = BankSet::empty();
    let mut instruments = vec![Instrument::default(); 128];
    instruments[0] = inst;
    set.melodic.push(Bank {
        name: "Wire".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments,
    });
    set.percussion.push(Bank {
        name: "None".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![Instrument::default(); 128],
    });
    let bytes = write_v3(&set);
    let mut engine = Engine::new(48_000.0);
    engine.load_wopl(&bytes).unwrap();
    engine.note_on(0, note, 110);
    render(&mut engine, seconds)
}

fn wired(fb: u8, mod_mult: u8, mod_tl: u8) -> Instrument {
    Instrument {
        name: "Wire".into(),
        flags: 0,
        fb_conn1: 0x30 | ((fb & 7) << 1),
        ops: [
            opl3::op_regs(1, true, 0, 15, 0, 0, 4, 0),
            opl3::op_regs(mod_mult, true, mod_tl, 15, 0, 0, 4, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
        ],
        ..Instrument::default()
    }
}

fn engine_with(inst: Instrument) -> Engine {
    let mut set = BankSet::empty();
    let mut instruments = vec![Instrument::default(); 128];
    instruments[0] = inst;
    set.melodic.push(Bank {
        name: "Wire".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments,
    });
    set.percussion.push(Bank {
        name: "None".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![Instrument::default(); 128],
    });
    let mut engine = Engine::new(48_000.0);
    engine.load_wopl(&write_v3(&set)).unwrap();
    engine
}

fn mean_abs(a: &[f32], b: &[f32]) -> f32 {
    let n = a.len().min(b.len()).max(1);
    a.iter().zip(b.iter()).take(n).map(|(x, y)| (x - y).abs()).sum::<f32>() / n as f32
}

#[test]
fn smart_clarity_starts_closed_and_clamps() {
    let mut engine = Engine::new(48_000.0);
    assert_eq!(engine.smart_clarity(), 0.0);
    engine.set_smart_clarity(2.0);
    assert_eq!(engine.smart_clarity(), 1.0);
    engine.set_smart_clarity(-0.2);
    assert_eq!(engine.smart_clarity(), 0.0);
}

#[test]
fn smart_clarity_leaves_a_clean_voice_and_eases_a_buzz() {
    let clean_off = render_instrument(wired(0, 12, 28), 72, 0.35);
    let mut clean = engine_with(wired(0, 12, 28));
    clean.set_smart_clarity(1.0);
    clean.note_on(0, 72, 110);
    let clean_on = render(&mut clean, 0.35);
    let drift = clean_off
        .iter()
        .zip(clean_on.iter())
        .map(|(a, b)| (a - b).abs())
        .fold(0.0f32, f32::max);
    assert!(drift < 1.0e-5, "clean mallet moved by {drift}");

    let buzz_off = render_instrument(wired(6, 1, 0), 36, 0.40);
    let mut buzz = engine_with(wired(6, 1, 0));
    buzz.set_smart_clarity(1.0);
    buzz.note_on(0, 36, 110);
    let buzz_on = render(&mut buzz, 0.40);
    let sr = 48_000.0;
    let off = slice_rms(&buzz_off, sr, 0.12, 0.35);
    let on = slice_rms(&buzz_on, sr, 0.12, 0.35);
    assert!(on < off * 0.80, "buzz rms off {off} on {on}");
}

#[test]
fn smart_clarity_glides_instead_of_stepping() {
    let hold = 0.15f32;
    let tail = 0.25f32;
    let sr = 48_000.0;
    // Feedback stays at the chip amount. Only the level eases, so the
    // waveform shape does not jump when the knob opens.
    let mut off = engine_with(wired(2, 1, 0));
    off.note_on(0, 36, 110);
    let off_audio = render(&mut off, hold + tail);

    let mut on = engine_with(wired(2, 1, 0));
    on.set_smart_clarity(1.0);
    on.note_on(0, 36, 110);
    let on_audio = render(&mut on, hold + tail);

    let mut live = engine_with(wired(2, 1, 0));
    live.note_on(0, 36, 110);
    let mut switched = render(&mut live, hold);
    live.set_smart_clarity(1.0);
    switched.extend(render(&mut live, tail));

    let early = (hold * sr) as usize;
    let early_end = early + (0.008 * sr) as usize;
    let late = early + (0.10 * sr) as usize;
    let late_end = late + (0.04 * sr) as usize;
    let near_off = mean_abs(&switched[early..early_end], &off_audio[early..early_end]);
    let near_on = mean_abs(&switched[early..early_end], &on_audio[early..early_end]);
    let settled_on = mean_abs(&switched[late..late_end], &on_audio[late..late_end]);
    let settled_off = mean_abs(&switched[late..late_end], &off_audio[late..late_end]);
    assert!(
        near_off < near_on * 0.5,
        "switch stepped: early off {near_off} on {near_on}"
    );
    assert!(
        settled_on < settled_off * 0.5,
        "switch did not arrive: late on {settled_on} off {settled_off}"
    );
    let step_live = (switched[early] - switched[early - 1]).abs();
    let step_off = (off_audio[early] - off_audio[early - 1]).abs();
    assert!(
        step_live < step_off * 1.5 + 0.002,
        "switch clicked: live step {step_live} chip step {step_off}"
    );
}

fn engine_at(inst: Instrument, program: usize) -> Engine {
    let mut set = BankSet::empty();
    let mut instruments = vec![Instrument::default(); 128];
    instruments[program] = inst;
    set.melodic.push(Bank {
        name: "Wire".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments,
    });
    set.percussion.push(Bank {
        name: "None".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![Instrument::default(); 128],
    });
    let mut engine = Engine::new(48_000.0);
    engine.load_wopl(&write_v3(&set)).unwrap();
    engine
}

#[test]
fn legacy_trim_defaults_on_and_smart_can_take_a_low_honky() {
    let mut on = engine_at(wired(3, 1, 0), 3);
    assert!(on.legacy_timbre_trim());
    on.program(0, 3);
    on.note_on(0, 60, 110);
    let trimmed = render(&mut on, 0.25);

    let mut bare = engine_at(wired(3, 1, 0), 3);
    bare.set_legacy_timbre_trim(false);
    bare.program(0, 3);
    bare.note_on(0, 60, 110);
    let open = render(&mut bare, 0.25);
    // The ×0.75 changes the modulation, so the wave moves even when the
    // carrier keeps the overall loudness almost the same.
    let drift = mean_abs(&trimmed, &open);
    assert!(
        drift > 0.01,
        "removing the honky scale did not move the wave: drift {drift}"
    );

    let mut chip = engine_at(wired(6, 1, 0), 3);
    chip.set_legacy_timbre_trim(false);
    chip.program(0, 3);
    chip.note_on(0, 36, 110);
    let chip_rms = rms(&render(&mut chip, 0.25));

    let mut smart = engine_at(wired(6, 1, 0), 3);
    smart.set_legacy_timbre_trim(false);
    smart.set_smart_clarity(1.0);
    smart.program(0, 3);
    smart.note_on(0, 36, 110);
    let smart_rms = rms(&render(&mut smart, 0.25));
    assert!(
        smart_rms < chip_rms * 0.80,
        "smart did not take the low honky: smart {smart_rms} chip {chip_rms}"
    );
}
