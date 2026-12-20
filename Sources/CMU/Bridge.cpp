#include <pthread.h>
#include "CMU.h"
#include "mu2000.h"
#include <memory>

#include "smf.h"
#include <thread>
#include <chrono>
#include <cmath>

struct RMPMU {
    // One producer owns the emulator. The device only consumes published blocks.
    static constexpr int N = 128, capacity = 32;
    struct Block {
        uint64_t generation, start;
        float left[N], right[N], peaks[64];
    } blocks[capacity];
    std::atomic<uint64_t> head{0}, tail{0}, generation{0}, mute{0};
    std::atomic<double> target{0}, speed{1};
    std::atomic<int> shift{0};
    std::atomic<bool> stop{false};
    std::thread worker;
    ~RMPMU() { stop = true; if (worker.joinable()) worker.join(); }
    float consumedPeaks[64]{};
    uint64_t consumed = 0;
    double expected = 0, frame = 0, phase = 0, tempo = 1;
    int transpose = 0;
    int16_t keys[64][128]{};
    // One SWP30 has 64 voice slots; a single pitch never legitimately
    // stacks that many. Cap the tracked depth (and drop excess ons, which
    // would otherwise start voices no off could ever match).
    static constexpr uint16_t maxKeyDepth = 64;
    // Overlapping note-ons on one pitch stack voices in the chip, so the
    // tracked pitch needs its depth: every on must be matched by an off.
    uint16_t keyCounts[64][128]{};
    float a[2]{}, b[2]{};
    bool primed = false;
    std::vector<u8> boot;

    mu2000 chip;
    std::vector<smf::event> events;
    size_t next = 0;
    bool usb = false;
    int port = -1;
};

int rmp_mu_sequence(RMPMU *p, const uint8_t *data, long size) {
    try {
        std::string error;
        std::vector<smf::event> events;
        if (!smf::load_from_memory(data, size, events, error)) return 0;
        p->events.swap(events);
        return 1;
    } catch (...) { return 0; }
}

RMPMU *rmp_mu_open(const char *dir, int usb) {
    try {
        auto box = std::make_unique<RMPMU>();
        auto &mu = box->chip;
        std::string root(dir);
        if (!mu.load_program(root + "/mu2000_flash.bin") ||
            !mu.load_wave(root + "/dump")) return nullptr;
        mu.set_threaded(false);
        box->usb = usb != 0;
        mu.set_usb_host(box->usb);
        mu.reset();
        for (int i = 0; i < 30 * 44100; ++i) {
            if (mu.midi_ready()) { std::memset(box->keys,0xff,sizeof box->keys); std::memset(box->keyCounts,0,sizeof box->keyCounts); box->boot = mu.save_state(); return box.release(); }
            s32 l = 0, r = 0;
            mu.run_sample(l, r);
        }
    } catch (...) {}
    return nullptr;
}
void rmp_mu_close(RMPMU *p) { delete p; }

int rmp_mu_add(RMPMU *p, double time, uint8_t port, const uint8_t *data, long n) {
    try {
        if (n > 0) p->events.push_back({time, std::vector<u8>(data, data+n), port});
        return 1;
    } catch (...) { return 0; }
}

static void deliver(RMPMU &p, const smf::event &e) {
    const auto &v = e.bytes;
    if (v.size() == 2 && v[0] == 0xf5) {
        p.port = std::clamp(int(v[1])-1, 0, 3);
        return;
    }
    int port = p.port >= 0 ? p.port : smf::mu_port(e.port, true, p.usb);
    if (v.size() == 3 && v[0] >= 0x80 && v[0] < 0xb0 && v[1] < 128) {
        int part = port*16 + (v[0]&15);
        auto &key = p.keys[part][v[1]];
        auto &depth = p.keyCounts[part][v[1]];
        bool on = (v[0]&0xf0) == 0x90 && v[2];
        bool touch = (v[0]&0xf0) == 0xa0;
        if (on) {
            int mapped = v[1] + (p.chip.is_drum_part(part) ? 0 : p.transpose);
            if (mapped < 0 || mapped > 127) return;
            if (depth >= RMPMU::maxKeyDepth) return;
            if (depth == 0) key = int16_t(mapped);
            ++depth;
        } else if (depth == 0) return;
        p.chip.midi_in(v[0],port);
        p.chip.midi_in(u8(key),port);
        p.chip.midi_in(v[2],port);
        if (!on && !touch && --depth == 0) key = -1;
        return;
    }
    if (v.size() == 3 && (v[0]&0xf0) == 0xb0 && (v[1] == 120 || v[1] == 123)) {
        // All-sound-off / all-notes-off: the chip stops every voice on this
        // part, so tracked depths reset with it (later file offs then drop
        // as redundant, exactly as after a transpose kill).
        for (auto byte : v) p.chip.midi_in(byte,port);
        int part = port*16 + (v[0]&15);
        std::memset(p.keys[part],0xff,sizeof p.keys[part]);
        std::memset(p.keyCounts[part],0,sizeof p.keyCounts[part]);
        return;
    }
    for (auto byte : v) p.chip.midi_in(byte,port);
}

static void sample(RMPMU &p, float *out) {
    while (p.next < p.events.size() && p.events[p.next].time <= p.frame/44100)
        deliver(p,p.events[p.next++]);
    s32 l=0,r=0;
    p.chip.run_sample(l,r);
    out[0]=float(l)/mu2000::DAC_FULL_SCALE;
    out[1]=float(r)/mu2000::DAC_FULL_SCALE;
    p.frame += p.tempo;
}

static void controls(RMPMU &p) {
    p.chip.set_part_mute(p.mute.load());
    int shift=p.shift.load();
    if (shift != p.transpose) {
        for (int part=0; part<(p.usb?64:32); ++part) {
            if (p.chip.is_drum_part(part)) continue;
            for (int k=0; k<128; ++k) {
                auto &key = p.keys[part][k];
                auto &depth = p.keyCounts[part][k];
                if (key>=0 && key<128) {
                    // Kill every stacked voice on this pitch, not just one.
                    for (int reps = depth; reps > 0; --reps) {
                        p.chip.midi_in(0x80|(part&15),part/16);
                        p.chip.midi_in(u8(key),part/16);
                        p.chip.midi_in(0,part/16);
                    }
                }
                key=-1;
                depth=0;
            }
        }
        p.transpose=shift;
    }
}

static void seek(RMPMU &p,double seconds) {
    std::string error;
    p.chip.load_state(p.boot.data(),p.boot.size(),error);
    p.next=0;
    p.port=-1;
    p.frame=p.phase=0;
    p.primed=false;
    std::memset(p.keys,0xff,sizeof p.keys);
    std::memset(p.keyCounts,0,sizeof p.keyCounts);
    p.transpose=p.shift.load();
    controls(p);
    // Chase distant controller history without synthesizing minutes of audio.
    double start=std::max(0.,seconds-0.25*p.tempo);
    if (start>0) {
        for (const auto &e:smf::chase(p.events,start)) deliver(p,e);
        // Restore held melodic keys across the seek boundary. Do not re-strike drums.
        // Track overlap depth too: seeking between the two offs of a doubled
        // pitch must restore both voices, or the first off would clear the
        // slot and drop the second (leaking the restored voice forever).
        u8 held[64][128]{};
        uint16_t heldDepth[64][128]{};
        int route=-1;
        while (p.next<p.events.size() && p.events[p.next].time<start) {
            const auto &e=p.events[p.next++];
            const auto &v=e.bytes;
            if (v.size()==2 && v[0]==0xf5) route=std::clamp(int(v[1])-1,0,3);
            if (v.size()!=3 || v[1]>=128) continue;
            int part=(route>=0 ? route : smf::mu_port(e.port,true,p.usb))*16+(v[0]&15);
            switch (v[0]&0xf0) {
            case 0x80:
                if (heldDepth[part][v[1]] && --heldDepth[part][v[1]] == 0) held[part][v[1]]=0;
                break;
            case 0x90:
                if (v[2]) {
                    if (heldDepth[part][v[1]] < RMPMU::maxKeyDepth) ++heldDepth[part][v[1]];
                    held[part][v[1]]=v[2];
                } else if (heldDepth[part][v[1]] && --heldDepth[part][v[1]] == 0) held[part][v[1]]=0;
                break;
            case 0xb0:
                if (v[1]==120 || v[1]>=123) {
                    std::fill_n(held[part],128,0);
                    std::fill_n(heldDepth[part],128,0);
                }
                break;
            }
        }
        p.port=-1;
        for (int part=0;part<(p.usb?64:32);++part) {
            if (p.chip.is_drum_part(part)) continue;
            for (int k=0;k<128;++k)
                for (int reps = heldDepth[part][k]; reps > 0; --reps)
                    deliver(p,{0.,{u8(0x90|(part&15)),u8(k),held[part][k]},u8(part/16)});
        }
        p.port=route;
        p.frame=start*44100;
    }
    while (p.frame<seconds*44100 && !p.stop) sample(p,p.a);
}

static void render(RMPMU &p,float *left,float *right,int count,double rate) {
    controls(p);
    if (!p.primed) {
        sample(p,p.a);
        sample(p,p.b);
        p.primed=true;
    }
    for (int i=0;i<count;++i) {
        while (p.phase>=1) {
            p.phase-=1;
            std::copy_n(p.b,2,p.a);
            sample(p,p.b);
        }
        left[i]=p.a[0]+(p.b[0]-p.a[0])*float(p.phase);
        right[i]=p.a[1]+(p.b[1]-p.a[1])*float(p.phase);
        p.phase+=44100/rate;
    }
}

void rmp_mu_start(RMPMU *p,double rate) {
    if (p->worker.joinable()) return;
    p->worker=std::thread([p,rate] {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
        p->chip.set_part_scopes(true);
        uint64_t gen=0, produced=0;
        while (!p->stop) {
            auto h=p->head.load();
            if (h-p->tail.load()>=RMPMU::capacity) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
                continue;
            }
            auto &block=p->blocks[h%RMPMU::capacity];
            p->tempo=p->speed.load();
            if (gen!=p->generation.load()) {
                gen=p->generation.load();
                seek(*p,p->target.load());
                produced=0;
            }
            block.generation=gen;
            block.start=produced;
            render(*p,block.left,block.right,RMPMU::N,rate);
            // Publish mono dry levels alongside PCM, never from the lookahead
            // position on the device thread. The scope uses the native 44.1 kHz clock.
            float samples[mu2000::PSCOPE_N];
            const int count=std::clamp(int(std::ceil(RMPMU::N*44100./rate)),1,int(mu2000::PSCOPE_N));
            for (int part=0;part<64;++part) {
                float peak=0;
                if (part<(p->usb?64:32) && !(p->chip.part_mute() & (uint64_t(1)<<part))) {
                    p->chip.part_scope_read(part,samples,count);
                    for (int i=0;i<count;++i) peak=std::max(peak,std::abs(samples[i]));
                }
                // SWP30 voices are signed 24-bit samples before the DAC mixer.
                block.peaks[part]=peak/float(1<<23);
            }
            produced+=RMPMU::N;
            p->head.store(h+1);
        }
    });
    while (p->head.load()<RMPMU::capacity)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
}

void rmp_mu_sync(RMPMU *p,double seconds,double speed,uint64_t mute,int transpose) {
    p->mute=mute;
    p->shift=transpose;
    p->speed=speed;
    bool live=p->worker.joinable();
    if (!live) p->tempo=speed;
    if (std::abs(seconds-p->expected)>0.0001) {
        p->consumed=0;
        if (live) {
            p->target=seconds;
            ++p->generation;
        } else seek(*p,seconds);
    }
    p->expected=seconds;
}

void rmp_mu_read(RMPMU *p,float *l,float *r,int n,double rate) {
    std::fill_n(p->consumedPeaks,64,0.f);
    p->expected+=n*p->speed.load()/rate;
    if (!p->worker.joinable()) {
        render(*p,l,r,n,rate);
        return;
    }
    auto end=p->head.load();
    while (n && p->tail.load()<end) {
        auto t=p->tail.load();
        auto &block=p->blocks[t%RMPMU::capacity];
        if (block.generation!=p->generation.load() || block.start+RMPMU::N<=p->consumed) {
            p->tail.store(t+1);
            continue;
        }
        int offset=int(p->consumed-block.start);
        int take=std::min(n,RMPMU::N-offset);
        std::copy_n(block.left+offset,take,l);
        std::copy_n(block.right+offset,take,r);
        for (int part=0;part<64;++part)
            p->consumedPeaks[part]=std::max(p->consumedPeaks[part],block.peaks[part]);
        l+=take; r+=take; n-=take; p->consumed+=take;
        if (offset+take==RMPMU::N) p->tail.store(t+1);
    }
    std::fill_n(l,n,0);
    std::fill_n(r,n,0);
    p->consumed+=n;
}

float rmp_mu_peak(const RMPMU *p,int part) {
    return part>=0 && part<64 ? p->consumedPeaks[part] : 0.f;
}
