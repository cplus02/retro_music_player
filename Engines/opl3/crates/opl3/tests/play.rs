use opl3::{
    write_v3, BlankPolicy, Engine, OverflowPolicy, PanLaw, PitchGrid, Policies, RhythmMode,
    VolumeCurve,
};

fn render_secs(engine: &mut Engine, seconds: f32) -> (Vec<f32>, Vec<f32>) {
    let n = (engine.sample_rate() * seconds) as usize;
    let mut left = vec![0.0; n];
    let mut right = vec![0.0; n];
    engine.render(&mut left, &mut right);
    (left, right)
}

fn rms(xs: &[f32]) -> f32 {
    if xs.is_empty() {
        return 0.0;
    }
    (xs.iter().map(|s| s * s).sum::<f32>() / xs.len() as f32).sqrt()
}

fn peak(xs: &[f32]) -> f32 {
    xs.iter().map(|s| s.abs()).fold(0.0, f32::max)
}

fn crossings(xs: &[f32]) -> usize {
    xs.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count()
}

fn mag_at(xs: &[f32], hz: f32, sr: f32) -> f32 {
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

fn loudest_near(xs: &[f32], around: f32, sr: f32) -> f32 {
    let mut best_hz = around;
    let mut best = 0.0f32;
    let mut hz = around * 0.9;
    while hz < around * 1.1 {
        let m = mag_at(xs, hz, sr);
        if m > best {
            best = m;
            best_hz = hz;
        }
        hz += 1.0;
    }
    best_hz
}

#[test]
fn piano_sounds_and_stays_in_range() {
    let mut engine = Engine::new(48_000.0);
    assert_eq!(engine.chips(), 4);
    assert!(engine.bank_count() >= 2);
    engine.note_on(0, 60, 100);
    let (left, right) = render_secs(&mut engine, 0.25);
    assert!(rms(&left) > 0.01, "rms {}", rms(&left));
    assert!(peak(&left) > 0.02);
    assert!(peak(&left) <= 1.0);
    assert!(peak(&right) <= 1.0);
    engine.note_off(0, 60);
}

#[test]
fn chip_count_clamps() {
    let mut engine = Engine::new(48_000.0);
    engine.set_chips(0);
    assert_eq!(engine.chips(), 1);
    engine.set_chips(9);
    assert_eq!(engine.chips(), 6);
    engine.set_chips(2);
    engine.note_on(0, 60, 100);
    let (left, _) = render_secs(&mut engine, 0.1);
    assert!(rms(&left) > 0.005);
}

#[test]
fn panic_is_silent_immediately() {
    let mut engine = Engine::new(48_000.0);
    engine.note_on(0, 60, 110);
    let _ = render_secs(&mut engine, 0.05);
    engine.all_sound_off();
    let (left, _) = render_secs(&mut engine, 0.05);
    assert!(peak(&left) < 1e-5, "{}", peak(&left));
}

#[test]
fn sustain_holds_the_note() {
    let mut held = Engine::new(48_000.0);
    held.control(0, 64, 127);
    held.note_on(0, 60, 110);
    let _ = render_secs(&mut held, 0.05);
    held.note_off(0, 60);
    let (left, _) = render_secs(&mut held, 1.0);

    let mut free = Engine::new(48_000.0);
    free.note_on(0, 60, 110);
    let _ = render_secs(&mut free, 0.05);
    free.note_off(0, 60);
    let (gone, _) = render_secs(&mut free, 1.0);
    let tail = |xs: &[f32]| rms(&xs[xs.len() * 3 / 4..]);
    assert!(tail(&left) > tail(&gone) * 1.5, "held {} free {}", tail(&left), tail(&gone));
}

#[test]
fn hard_left_pan_is_quiet_on_the_right() {
    let mut engine = Engine::new(48_000.0);
    engine.control(0, 10, 0);
    engine.note_on(0, 64, 110);
    let (left, right) = render_secs(&mut engine, 0.15);
    assert!(rms(&left) > 0.01);
    assert!(rms(&right) < rms(&left) * 0.05, "L {} R {}", rms(&left), rms(&right));
}

#[test]
fn three_state_pan_is_selectable() {
    let mut engine = Engine::new(48_000.0);
    let mut policies = Policies::default();
    policies.pan_law = PanLaw::ThreeState;
    engine.set_policies(policies);
    engine.control(0, 10, 127);
    engine.note_on(0, 64, 110);
    let (left, right) = render_secs(&mut engine, 0.1);
    assert!(rms(&left) < 1e-4);
    assert!(rms(&right) > 0.01);
}

#[test]
fn drums_and_melody_share_the_pool() {
    let mut engine = Engine::new(48_000.0);
    engine.note_on(9, 38, 120);
    engine.note_on(0, 60, 100);
    let (left, _) = render_secs(&mut engine, 0.2);
    assert!(rms(&left) > 0.01);
    assert!(crossings(&left) > 40);
}

#[test]
fn chip_wide_rhythm_blocks_a_new_melody() {
    let mut engine = Engine::new(48_000.0);
    let mut policies = Policies::default();
    policies.rhythm = RhythmMode::ChipWide;
    engine.set_policies(policies);
    engine.note_on(9, 38, 120);
    engine.note_on(0, 67, 120);
    assert_eq!(engine.sounding_notes(), 1);
    let mut both = Engine::new(48_000.0);
    both.note_on(9, 38, 120);
    both.note_on(0, 67, 120);
    assert_eq!(both.sounding_notes(), 2);
}

#[test]
fn blank_instrument_is_silent_when_asked() {
    let mut engine = Engine::new(48_000.0);
    let mut policies = Policies::default();
    policies.blank = BlankPolicy::Silence;
    engine.set_policies(policies);
    engine.program(0, 127);
    // Built-in program 127 is a generic voice, not blank. Load a bank of blanks.
    let set = opl3::parse(&write_v3(&{
        let mut banks = opl3::BankSet::empty();
        let mut bank = opl3::Bank {
            name: "Empty".into(),
            msb: 0,
            lsb: 0,
            percussion: false,
            instruments: vec![opl3::Instrument::default(); 128],
        };
        bank.instruments[0].flags = 0x04;
        banks.melodic.push(bank);
        banks.percussion.push(opl3::Bank {
            name: "NoDrums".into(),
            msb: 0,
            lsb: 0,
            percussion: true,
            instruments: vec![opl3::Instrument::default(); 128],
        });
        banks
    }))
    .unwrap();
    let bytes = write_v3(&set);
    engine.load_wopl(&bytes).unwrap();
    engine.note_on(0, 60, 127);
    let (left, _) = render_secs(&mut engine, 0.1);
    assert!(peak(&left) < 1e-6);
    let _ = set;
}

#[test]
fn wopl_file_loads_and_selects_a_bank() {
    let built = hand_built_wopl();
    let parsed = opl3::parse(&built).unwrap();
    assert_eq!(parsed.melodic.len(), 1);
    assert_eq!(parsed.melodic[0].name, "Test");
    assert!(parsed.deep_vibrato);
    assert_eq!(parsed.melodic[0].instruments[0].note_offset1, -12);
    let mut engine = Engine::new(48_000.0);
    engine.load_wopl(&built).unwrap();
    assert!(engine.select_bank(0));
    engine.note_on(0, 60, 110);
    let (left, _) = render_secs(&mut engine, 0.12);
    assert!(rms(&left) > 0.005, "{}", rms(&left));
}

#[test]
fn bank_time_does_not_postpone_the_note() {
    let mut parsed = opl3::parse(&hand_built_wopl()).unwrap();
    let inst = &mut parsed.melodic[0].instruments[0];
    inst.delay_on_ms = 8000;
    inst.delay_off_ms = 4000;
    let bytes = write_v3(&parsed);
    let mut engine = Engine::new(48_000.0);
    engine.load_wopl(&bytes).unwrap();
    engine.note_on(0, 60, 110);
    let (left, _) = render_secs(&mut engine, 0.05);
    assert!(rms(&left) > 0.005, "note was silent: {}", rms(&left));
}

#[test]
fn pitch_bend_changes_the_rate() {
    let mut low = Engine::new(48_000.0);
    low.program(0, 73);
    low.pitch_bend(0, 0);
    low.note_on(0, 69, 110);
    let (left, _) = render_secs(&mut low, 0.25);
    let mut high = Engine::new(48_000.0);
    high.program(0, 73);
    high.pitch_bend(0, 16383);
    high.note_on(0, 69, 110);
    let (up, _) = render_secs(&mut high, 0.25);
    let a = crossings(&left[2000..]) as f32;
    let b = crossings(&up[2000..]) as f32;
    assert!(b > a * 1.05, "low {a} high {b}");
}

#[test]
fn continuous_pitch_is_available() {
    let mut engine = Engine::new(48_000.0);
    let mut policies = Policies::default();
    policies.pitch_grid = PitchGrid::Continuous;
    engine.set_policies(policies);
    engine.program(0, 73);
    engine.note_on(0, 69, 100);
    let (left, _) = render_secs(&mut engine, 0.2);
    let body = &left[1000..];
    let hz = loudest_near(body, 440.0, engine.sample_rate());
    assert!((hz - 440.0).abs() < 15.0, "{hz}");
}

#[test]
fn many_notes_do_not_explode() {
    let mut engine = Engine::new(48_000.0);
    for n in 0..40 {
        engine.note_on(n % 16, 48 + (n % 24) as u8, 120);
    }
    let (left, _) = render_secs(&mut engine, 0.2);
    assert!(peak(&left) <= 1.0, "{}", peak(&left));
    assert!(left.iter().all(|s| s.is_finite()));
}

#[test]
fn reset_keeps_the_program() {
    let mut engine = Engine::new(48_000.0);
    engine.program(0, 32);
    engine.control(0, 7, 40);
    engine.reset(2);
    engine.note_on(0, 36, 120);
    let (left, _) = render_secs(&mut engine, 0.1);
    assert!(rms(&left) > 0.005);
}

#[test]
fn lifted_curve_is_a_policy() {
    let mut engine = Engine::new(48_000.0);
    let mut policies = Policies::default();
    policies.volume.curve = VolumeCurve::Lifted;
    policies.overflow = OverflowPolicy::Steal;
    engine.set_policies(policies);
    engine.control(0, 7, 20);
    engine.note_on(0, 60, 40);
    let (left, _) = render_secs(&mut engine, 0.1);
    assert!(rms(&left) > 0.0);
}

fn hand_built_wopl() -> Vec<u8> {
    let mut set = opl3::BankSet::empty();
    set.deep_vibrato = true;
    set.volume_model_id = 1;
    let mut instruments = vec![opl3::Instrument::default(); 128];
    instruments[0] = opl3::Instrument {
        name: "Lead".into(),
        flags: 0,
        fb_conn1: 0x30 | (3 << 1),
        fb_conn2: 0x30,
        note_offset1: -12,
        ops: [
            opl3::op_regs(1, true, 0, 15, 4, 2, 6, 0),
            opl3::op_regs(1, true, 12, 15, 4, 2, 6, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
            opl3::op_regs(0, false, 63, 0, 0, 0, 0, 0),
        ],
        ..opl3::Instrument::default()
    };
    set.melodic.push(opl3::Bank {
        name: "Test".into(),
        msb: 0,
        lsb: 0,
        percussion: false,
        instruments,
    });
    set.percussion.push(opl3::Bank {
        name: "Drums".into(),
        msb: 0,
        lsb: 0,
        percussion: true,
        instruments: vec![opl3::Instrument::default(); 128],
    });
    write_v3(&set)
}
