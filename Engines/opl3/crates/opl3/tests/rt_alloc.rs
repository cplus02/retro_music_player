//! Counts heap allocations on the render-thread paths.
//! new / load_wopl / set_chips / set_sample_rate may allocate.
//! Everything else, including catch_unwind on the success path, must not.

use opl3::Engine;
use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};

struct CountAlloc;

static ALLOCS: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for CountAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCS.fetch_add(1, Ordering::Relaxed);
        System.alloc(layout)
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        ALLOCS.fetch_add(1, Ordering::Relaxed);
        System.alloc_zeroed(layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        ALLOCS.fetch_add(1, Ordering::Relaxed);
        System.realloc(ptr, layout, new_size)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        System.dealloc(ptr, layout)
    }
}

#[global_allocator]
static GLOBAL: CountAlloc = CountAlloc;

extern "C" {
    fn opl_note_on(engine: *mut Engine, ch: u8, note: u8, velocity: u8);
    fn opl_note_off(engine: *mut Engine, ch: u8, note: u8);
    fn opl_cc(engine: *mut Engine, ch: u8, cc: u8, value: u8);
    fn opl_program(engine: *mut Engine, ch: u8, program: u8);
    fn opl_pitch_bend(engine: *mut Engine, ch: u8, value: u16);
    fn opl_channel_pressure(engine: *mut Engine, ch: u8, pressure: u8);
    fn opl_key_pressure(engine: *mut Engine, ch: u8, note: u8, pressure: u8);
    fn opl_reset(engine: *mut Engine, bend: u8);
    fn opl_panic(engine: *mut Engine);
    fn opl_set_smart_clarity(engine: *mut Engine, amount: f32);
    fn opl_set_honky_trim(engine: *mut Engine, enabled: i32);
    fn opl_set_mod_tremolo_trim(engine: *mut Engine, enabled: i32);
    fn opl_render(engine: *mut Engine, left: *mut f32, right: *mut f32, frames: usize);
}

fn allocs_during(body: impl FnOnce()) -> usize {
    let before = ALLOCS.load(Ordering::SeqCst);
    body();
    ALLOCS.load(Ordering::SeqCst) - before
}

fn expect_zero(name: &str, body: impl FnOnce()) {
    let count = allocs_during(body);
    assert_eq!(count, 0, "{name} allocated {count} times");
}

#[test]
fn realtime_paths_allocate_nothing() {
    let mut engine = Engine::new(48_000.0);
    engine.set_sample_rate(48_000.0);
    engine.set_chips(4);
    let mut left = [0f32; 64];
    let mut right = [0f32; 64];
    // First catch_unwind on this thread may build its panic slot. That
    // belongs to setup, not to the measured calls.
    unsafe { opl_set_smart_clarity(&mut engine, 0.0) };
    engine.render(&mut left, &mut right);

    expect_zero("note_on", || engine.note_on(0, 60, 100));
    expect_zero("note_off", || engine.note_off(0, 60));
    expect_zero("mod", || engine.control(0, 1, 40));
    expect_zero("volume", || engine.control(0, 7, 90));
    expect_zero("pan", || engine.control(0, 10, 20));
    expect_zero("expression", || engine.control(0, 11, 80));
    expect_zero("program", || engine.program(0, 14));
    expect_zero("bend", || engine.pitch_bend(0, 10000));
    expect_zero("channel pressure", || engine.channel_pressure(0, 30));
    expect_zero("key pressure", || engine.key_pressure(0, 60, 20));
    expect_zero("smart", || engine.set_smart_clarity(0.4));
    expect_zero("honky trim", || engine.set_honky_trim(true));
    expect_zero("trem trim", || engine.set_mod_tremolo_trim(true));
    expect_zero("render", || engine.render(&mut left, &mut right));

    engine.note_on(0, 60, 110);
    engine.control(0, 64, 127);
    engine.note_off(0, 60);
    expect_zero("sustain release", || engine.control(0, 64, 0));

    engine.note_on(1, 64, 100);
    engine.control(1, 66, 127);
    engine.note_off(1, 64);
    expect_zero("sostenuto release", || engine.control(1, 66, 0));

    expect_zero("all notes off", || engine.control(0, 123, 0));
    expect_zero("panic", || engine.all_sound_off());
    expect_zero("reset", || engine.reset(2));

    // 4 chips × 18 voices. 90 notes force the steal path.
    expect_zero("voice steal", || {
        for n in 0..90u8 {
            let ch = n % 15;
            engine.note_on(ch, 24 + (n % 70), 100);
        }
    });
    expect_zero("render after steal", || engine.render(&mut left, &mut right));

    let ptr = &mut engine as *mut Engine;
    expect_zero("c note_on", || unsafe { opl_note_on(ptr, 2, 67, 90) });
    expect_zero("c note_off", || unsafe { opl_note_off(ptr, 2, 67) });
    expect_zero("c cc", || unsafe { opl_cc(ptr, 2, 7, 100) });
    expect_zero("c program", || unsafe { opl_program(ptr, 2, 3) });
    expect_zero("c bend", || unsafe { opl_pitch_bend(ptr, 2, 8192) });
    expect_zero("c pressure", || unsafe { opl_channel_pressure(ptr, 2, 0) });
    expect_zero("c key pressure", || unsafe { opl_key_pressure(ptr, 2, 67, 0) });
    expect_zero("c smart", || unsafe { opl_set_smart_clarity(ptr, 0.0) });
    expect_zero("c honky", || unsafe { opl_set_honky_trim(ptr, 1) });
    expect_zero("c trem", || unsafe { opl_set_mod_tremolo_trim(ptr, 1) });
    expect_zero("c panic", || unsafe { opl_panic(ptr) });
    expect_zero("c reset", || unsafe { opl_reset(ptr, 2) });
    expect_zero("c render", || unsafe {
        opl_render(ptr, left.as_mut_ptr(), right.as_mut_ptr(), left.len())
    });
}
