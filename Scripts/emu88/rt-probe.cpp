// Run via check-rt.sh. Measure only allocations on the calling audio thread,
// not ROM scanning, boot, UI snapshots or asynchronous JIT compilation.
#include "c_interface.h"
#include "88lib/boards/laBoard.h"
#include "synthLib/midiBufferParser.h"
#include "synthLib/midiRateLimiter.h"
#include "synthLib/midiTranslator.h"
extern "C" {
#include "CRTAllocHook.h"
}
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <new>

// Calls internal to the system libc++ may bypass CRTAllocHook's import slots.
// Route new through this probe's hooked imports; never link this into the app.
static thread_local bool failNextNew;
__attribute__((noinline)) void* operator new(size_t n) {
    if (failNextNew) { failNextNew = false; throw std::bad_alloc(); }
    if (auto p = std::malloc(n ? n : 1)) return p;
    throw std::bad_alloc();
}
void operator delete(void* p) noexcept { std::free(p); }
void operator delete(void* p, size_t) noexcept { std::free(p); }
void* operator new(size_t n, std::align_val_t alignment) {
    void* p = nullptr;
    if (posix_memalign(&p, std::max(sizeof(void*), size_t(alignment)), n ? n : 1)) throw std::bad_alloc();
    return p;
}
void operator delete(void* p, std::align_val_t) noexcept { std::free(p); }
void operator delete(void* p, size_t, std::align_val_t) noexcept { std::free(p); }

static void require(bool ok, const char* what) {
    if (!ok) { std::fprintf(stderr, "FAIL: %s\n", what); std::exit(1); }
}

// The C ABI has no MIDI output. Check the linked parser -> translator -> UART
// separately, including a dump larger than the prewarmed working set.
static void checkLaDac() {
    using emu88Lib::LaBoard;
    require(LaBoard::rotateNewBoardBus(16384) == 1 && LaBoard::rotateNewBoardBus(-16385) == -2,
            "accurate mode must retain the hardware fold");
    for (int word = -32768; word <= 32767; ++word) {
        // In range, bit 14 matches the sign and becomes the low output bit.
        const int expected = std::clamp(2 * word + (word < 0), -32768, 32767);
        require(LaBoard::cleanNewBoardBus(word) == expected, "new-board clean DAC transfer");
        if (word >= -16384 && word <= 16383)
            require(LaBoard::rotateNewBoardBus(word) == expected, "normal DAC bits changed");
    }
}

static void checkSysexBytes() {
    using namespace synthLib;
    std::pmr::unsynchronized_pool_resource pool;
    MidiBufferParser parser(MidiEventSource::Host);
    parser.prepareSysex(pool, 8192);
    MidiTranslator translator;
    std::vector<SMidiEvent> parsed, translated;
    std::vector<uint8_t> expected, wire;
    MidiRateLimiter uart([&](uint8_t byte) { wire.push_back(byte); });
    uart.setPreserveEventOrder(true);
    uart.disableRateLimit();
    for (unsigned len : {160, 161, 266, 2048, 8192, 8193, 65537}) {
        std::vector<uint8_t> bytes = {0xf0, 0x41, 0x10, 0x16, 0x12, 0x03, 0, 0};
        unsigned sum = bytes[5];
        while (bytes.size() < len - 2) {
            bytes.push_back((bytes.size() + len) & 127);
            sum += bytes.back();
        }
        bytes.push_back((-sum) & 127);
        bytes.push_back(0xf7);
        expected.insert(expected.end(), bytes.begin(), bytes.end());
        parser.write(bytes);
        parser.getEvents(parsed);
        require(parsed.size() == 1, "SysEx must stay one event");
        translator.process(translated, parsed.front());
        require(translated.size() == 1 && translated.front().sysex.get_allocator().resource() == &pool,
                "translated SysEx must keep its context pool");
        uart.write(SMidiEvent(translated.front()));
        parsed.clear();
        translated.clear();
    }
    uart.processSample();
    require(wire == expected, "queued SysEx must reach the wire byte-for-byte");
}

// clean=true opts the context into the RMP LA-DAC saturation boot flag before
// open; it only affects the new-type LA boards and leaves other paths untouched.
static bool probe(emu88_device_id id, bool clean = false) {
    const char* mode = clean ? "clean" : "stock";
    auto ctx = emu88_create_context();
    require(ctx && emu88_select_device(ctx, id) == EMU88_RC_OK, "select device");
    emu88_set_stereo_output_samplerate(ctx, 48000);
    if (clean) emu88_set_boot_flags(ctx, EMU88_BOOT_DEFAULT | EMU88_BOOT_CLEAN_LA_DAC);
    require(emu88_open_synth(ctx) == EMU88_RC_OK, emu88_get_device_key(id));
    const auto ch = emu88_get_device_first_midi_channel(id);
    const bool la = id == EMU88_DEVICE_CM32L || id == EMU88_DEVICE_MT32_OLD || id == EMU88_DEVICE_MT32_NEW;
    const uint8_t gsVolume[] = {0xf0,0x41,0x10,0x42,0x12,0x40,0x00,0x04,0x64,0x58,0xf7};
    const uint8_t laVolume[] = {0xf0,0x41,0x10,0x16,0x12,0x10,0x00,0x16,0x50,0x0a,0xf7};
    // Total wire lengths: old inline boundary, 256 data bytes + DT1 framing, long dumps.
    constexpr unsigned lengths[] = {138, 159, 160, 161, 266, 512, 1024, 2048, 4096, 8192};
    uint8_t bulk[8192] = {0xf0,0x41,0x10,0x42,0x12,0x48};
    if (la) { bulk[3] = 0x16; bulk[5] = 0x03; }

    constexpr int sizes[] = {1,32,64,127,128,256,512,1024,2048,4096};
    float stereo[4097 * 2];
    float peak = 0;
    uint64_t msg = 0, sysex = 0, render = 0;
    for (int i = 0; i < 64 * int(std::size(lengths)); ++i) {
        RTAllocHook_begin();
        if (i == 0) {
            for (int j = 0; j < 128; ++j)
                require(emu88_play_msg_on_port(ctx, j % 2, 0x0040b0 | (j & 15)) == EMU88_RC_OK, "CC burst");
        }
        require(emu88_play_msg_on_port(ctx, i % 2, 0x4001b0 | ch) == EMU88_RC_OK, "CC");
        if (i % 64 == 0) require(emu88_play_msg(ctx, 0x643c90 | ch) == EMU88_RC_OK, "note on");
        if (i % 64 == 32) require(emu88_play_msg(ctx, 0x003c80 | ch) == EMU88_RC_OK, "note off");
        if (i == 96) require(emu88_play_silence(ctx) == EMU88_RC_OK, "silence");
        msg += RTAllocHook_end();

        RTAllocHook_begin();
        if (i % 4 == 0) require(emu88_play_sysex_on_port(ctx, (i / 4) % 2, la ? laVolume : gsVolume,
                                                         sizeof(gsVolume)) == EMU88_RC_OK, "volume");
        if (i % 64 == 48) {
            const auto len = lengths[i / 64];
            bulk[len - 2] = (128 - bulk[5]) & 127;
            bulk[len - 1] = 0xf7;
            require(emu88_play_sysex_on_port(ctx, (i / 64) % 2, bulk, len) == EMU88_RC_OK, "bulk");
            bulk[len - 2] = bulk[len - 1] = 0; // caller storage can be reused before render
        }
        sysex += RTAllocHook_end();

        const auto n = sizes[i % 10];
        RTAllocHook_begin();
        emu88_render_float(ctx, stereo, n);
        render += RTAllocHook_end();
        for (int k = 0; k < 2 * n; ++k) peak = std::max(peak, std::abs(stereo[k]));
    }
    // At MIDI wire speed the final dump may still be queued at the end of the loop.
    RTAllocHook_begin();
    for (int i = 0; i < 48; ++i) emu88_render_float(ctx, stereo, 4096);
    render += RTAllocHook_end();
    // Inject an allocation failure outside the normal block-size contract.
    std::fill_n(stereo, 4097 * 2, 1.0f);
    failNextNew = true;
    emu88_render_float(ctx, stereo, 4097);
    require(!failNextNew && std::all_of(stereo, stereo + 4097 * 2, [](float v){return v == 0;}), "render failure must silence output");
    emu88_free_context(ctx);
    std::printf("%s[%s]: msg=%llu sysex=%llu render=%llu peak=%.5f\n", emu88_get_device_key(id), mode, msg, sysex, render, peak);
    return !(msg || sysex || render) && peak > 0.001f && std::isfinite(peak);
}

int main(int argc, char** argv) {
    RTAllocHook_begin();
    auto p = ::operator new(153);
    const auto count = RTAllocHook_end();
    ::operator delete(p);
    require(count > 0, "allocation hook positive control");
    auto* upstream = std::pmr::new_delete_resource();
    RTAllocHook_begin();
    auto* block = upstream->allocate(266);
    const auto pmrCount = RTAllocHook_end();
    upstream->deallocate(block, 266);
    require(pmrCount > 0, "allocation hook must also see PMR upstream allocations");
    checkLaDac();
    checkSysexBytes();
    failNextNew = true;
    require(!emu88_create_context() && !failNextNew, "C boundary must catch allocation failure");
    require(argc > 1 && emu88_set_rom_path(argv[1]) == EMU88_RC_OK, "ROM directory");
    for (int i = 2; i < argc; ++i) require(emu88_add_rom_path(argv[i]) == EMU88_RC_OK, argv[i]);
    bool ran = false, ok = true;
    for (auto id : {EMU88_DEVICE_CM32L, EMU88_DEVICE_MT32_OLD, EMU88_DEVICE_MT32_NEW, EMU88_DEVICE_SC88PRO,
                    EMU88_DEVICE_SC88, EMU88_DEVICE_SC55MK2, EMU88_DEVICE_SC8850}) {
        if (!emu88_is_device_available(id)) { std::printf("SKIP %s (ROMs)\n", emu88_get_device_key(id)); continue; }
        ran = true;
        if (!probe(id)) ok = false;
        // Only the LA boards consume the clean-DAC boot flag; re-test them with it.
        if (id == EMU88_DEVICE_CM32L || id == EMU88_DEVICE_MT32_NEW || id == EMU88_DEVICE_MT32_OLD) {
            if (!probe(id, true)) ok = false;
        }
    }
    require(ran, "no supported ROM sets found");
    return ok ? 0 : 1;
}
