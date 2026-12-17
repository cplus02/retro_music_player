//! C ABI for MIDI Player's OPL3 backend.
//!
//! Every exported function catches a panic so it cannot cross into C.
//! A panic marks that engine failed. Later `opl_render` calls write silence.
//!
//! Control thread only (these may allocate): `opl_new`, `opl_free`,
//! `opl_set_sample_rate`, `opl_set_chips`, `opl_load_wopl`.
//! The rest are safe on the render thread and do not allocate on the
//! success path. `catch_unwind` allocates only when a panic actually happens.

use crate::engine::Engine;
use std::os::raw::{c_char, c_float, c_int};
use std::panic::{catch_unwind, AssertUnwindSafe};

fn with_engine(engine: *mut Engine, body: impl FnOnce(&mut Engine)) {
    if engine.is_null() {
        return;
    }
    let panicked = catch_unwind(AssertUnwindSafe(|| {
        let engine = unsafe { &mut *engine };
        if engine.is_failed() {
            return;
        }
        body(engine);
    }))
    .is_err();
    if panicked {
        unsafe { (*engine).mark_failed() }
    }
}

fn zero(left: &mut [f32], right: &mut [f32]) {
    for sample in left.iter_mut() {
        *sample = 0.0;
    }
    for sample in right.iter_mut() {
        *sample = 0.0;
    }
}

/// Control thread only. Returns null if the engine cannot be built.
#[no_mangle]
pub extern "C" fn opl_new(sample_rate: c_float) -> *mut Engine {
    match catch_unwind(|| Box::into_raw(Box::new(Engine::new(sample_rate)))) {
        Ok(engine) => engine,
        Err(_) => std::ptr::null_mut(),
    }
}

/// Control thread only.
#[no_mangle]
pub unsafe extern "C" fn opl_free(engine: *mut Engine) {
    if engine.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(Box::from_raw(engine));
    }));
}

/// Control thread only. Not an RT call: do not change the rate mid-block.
#[no_mangle]
pub unsafe extern "C" fn opl_set_sample_rate(engine: *mut Engine, sample_rate: c_float) {
    with_engine(engine, |engine| engine.set_sample_rate(sample_rate));
}

/// Control thread only. Voices past the new budget are silenced.
#[no_mangle]
pub unsafe extern "C" fn opl_set_chips(engine: *mut Engine, count: c_int) {
    with_engine(engine, |engine| engine.set_chips(count.max(0) as u8));
}

#[no_mangle]
pub unsafe extern "C" fn opl_chips(engine: *const Engine) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| e.chips() as c_int).unwrap_or(0)
    }));
    result.unwrap_or(0)
}

/// 1 after a panic. Later renders are silence until the engine is freed.
#[no_mangle]
pub unsafe extern "C" fn opl_failed(engine: *const Engine) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| if e.is_failed() { 1 } else { 0 }).unwrap_or(1)
    }));
    result.unwrap_or(1)
}

/// 0 is the chip render. 1 opens smart clarity all the way.
/// Safe between renders. A sounding note eases over about 30 ms.
#[no_mangle]
pub unsafe extern "C" fn opl_set_smart_clarity(engine: *mut Engine, amount: c_float) {
    with_engine(engine, |engine| engine.set_smart_clarity(amount));
}

#[no_mangle]
pub unsafe extern "C" fn opl_smart_clarity(engine: *const Engine) -> c_float {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| e.smart_clarity()).unwrap_or(0.0)
    }));
    result.unwrap_or(0.0)
}

/// Honky-tonk modulator ×0.75. Default on (1). Does not allocate.
#[no_mangle]
pub unsafe extern "C" fn opl_set_honky_trim(engine: *mut Engine, enabled: c_int) {
    with_engine(engine, |engine| engine.set_honky_trim(enabled != 0));
}

#[no_mangle]
pub unsafe extern "C" fn opl_honky_trim(engine: *const Engine) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| if e.honky_trim() { 1 } else { 0 }).unwrap_or(1)
    }));
    result.unwrap_or(1)
}

/// Modulator tremolo at half the chip depth. Default on (1). Does not allocate.
#[no_mangle]
pub unsafe extern "C" fn opl_set_mod_tremolo_trim(engine: *mut Engine, enabled: c_int) {
    with_engine(engine, |engine| engine.set_mod_tremolo_trim(enabled != 0));
}

#[no_mangle]
pub unsafe extern "C" fn opl_mod_tremolo_trim(engine: *const Engine) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| if e.mod_tremolo_trim() { 1 } else { 0 }).unwrap_or(1)
    }));
    result.unwrap_or(1)
}

/// Control thread only. Parsing a bank allocates.
#[no_mangle]
pub unsafe extern "C" fn opl_load_wopl(engine: *mut Engine, data: *const u8, len: usize) -> c_int {
    if engine.is_null() {
        return -1;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let engine = &mut *engine;
        if engine.is_failed() {
            return -1;
        }
        if data.is_null() || len == 0 {
            return -1;
        }
        let bytes = std::slice::from_raw_parts(data, len);
        match engine.load_wopl(bytes) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }));
    match result {
        Ok(code) => code,
        Err(_) => {
            (*engine).mark_failed();
            -1
        }
    }
}

/// Control thread only. Selects a bank already loaded by `opl_load_wopl`.
/// Does not allocate. Returns 1 on success, 0 when the index is missing.
#[no_mangle]
pub unsafe extern "C" fn opl_select_bank(engine: *mut Engine, index: usize) -> c_int {
    if engine.is_null() {
        return 0;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let engine = &mut *engine;
        if engine.is_failed() {
            return 0;
        }
        if engine.select_bank(index) { 1 } else { 0 }
    }));
    match result {
        Ok(code) => code,
        Err(_) => {
            (*engine).mark_failed();
            0
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn opl_note_on(engine: *mut Engine, ch: u8, note: u8, velocity: u8) {
    with_engine(engine, |engine| engine.note_on(ch, note, velocity));
}

#[no_mangle]
pub unsafe extern "C" fn opl_note_off(engine: *mut Engine, ch: u8, note: u8) {
    with_engine(engine, |engine| engine.note_off(ch, note));
}

#[no_mangle]
pub unsafe extern "C" fn opl_cc(engine: *mut Engine, ch: u8, cc: u8, value: u8) {
    with_engine(engine, |engine| engine.control(ch, cc, value));
}

#[no_mangle]
pub unsafe extern "C" fn opl_program(engine: *mut Engine, ch: u8, program: u8) {
    with_engine(engine, |engine| engine.program(ch, program));
}

#[no_mangle]
pub unsafe extern "C" fn opl_pitch_bend(engine: *mut Engine, ch: u8, value: u16) {
    with_engine(engine, |engine| engine.pitch_bend(ch, value));
}

#[no_mangle]
pub unsafe extern "C" fn opl_channel_pressure(engine: *mut Engine, ch: u8, pressure: u8) {
    with_engine(engine, |engine| engine.channel_pressure(ch, pressure));
}

#[no_mangle]
pub unsafe extern "C" fn opl_key_pressure(engine: *mut Engine, ch: u8, note: u8, pressure: u8) {
    with_engine(engine, |engine| engine.key_pressure(ch, note, pressure));
}

#[no_mangle]
pub unsafe extern "C" fn opl_reset(engine: *mut Engine, bend_semitones: u8) {
    with_engine(engine, |engine| engine.reset(bend_semitones));
}

#[no_mangle]
pub unsafe extern "C" fn opl_all_notes_off(engine: *mut Engine) {
    with_engine(engine, |engine| engine.all_notes_off());
}

#[no_mangle]
pub unsafe extern "C" fn opl_panic(engine: *mut Engine) {
    with_engine(engine, |engine| engine.all_sound_off());
}

#[no_mangle]
pub unsafe extern "C" fn opl_render(
    engine: *mut Engine,
    left: *mut c_float,
    right: *mut c_float,
    frames: usize,
) {
    if left.is_null() || right.is_null() || frames == 0 {
        return;
    }
    let left = std::slice::from_raw_parts_mut(left, frames);
    let right = std::slice::from_raw_parts_mut(right, frames);
    if engine.is_null() {
        zero(left, right);
        return;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let engine = &mut *engine;
        if engine.is_failed() {
            return false;
        }
        engine.render(left, right);
        true
    }));
    match result {
        Ok(true) => {}
        Ok(false) => zero(left, right),
        Err(_) => {
            (*engine).mark_failed();
            zero(left, right);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn opl_bank_count(engine: *const Engine) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        engine.as_ref().map(|e| e.bank_count() as c_int).unwrap_or(0)
    }));
    result.unwrap_or(0)
}

/// Copy a bank name into `out`, including the trailing NUL. Returns the
/// number of bytes written, or -1 when the index is missing.
/// Control thread only: the name is copied, and a missing engine returns -1.
#[no_mangle]
pub unsafe extern "C" fn opl_bank_name(
    engine: *const Engine,
    index: c_int,
    out: *mut c_char,
    out_len: usize,
) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let Some(engine) = engine.as_ref() else {
            return -1;
        };
        if index < 0 || out.is_null() || out_len == 0 {
            return -1;
        }
        let Some(name) = engine.bank_name(index as usize) else {
            return -1;
        };
        let bytes = name.as_bytes();
        let n = bytes.len().min(out_len - 1);
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out.cast(), n);
        *out.add(n) = 0;
        n as c_int
    }));
    result.unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn panic_marks_the_engine_and_later_renders_are_silent() {
        let mut engine = Engine::new(48_000.0);
        engine.note_on(0, 60, 100);
        let ptr = &mut engine as *mut Engine;
        with_engine(ptr, |_| panic!("boundary test"));
        assert!(engine.is_failed());
        let mut left = [0.25f32; 8];
        let mut right = [0.25f32; 8];
        unsafe { opl_render(ptr, left.as_mut_ptr(), right.as_mut_ptr(), left.len()) }
        assert!(left.iter().all(|sample| *sample == 0.0));
        assert!(right.iter().all(|sample| *sample == 0.0));
        assert_eq!(unsafe { opl_failed(ptr) }, 1);
    }
}
