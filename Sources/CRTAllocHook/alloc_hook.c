// SPDX-License-Identifier: GPL-3.0-or-later
// Thread-local allocation counter for real-time zero-allocation tests.
//
// Why GOT patching (fishhook-style), surgically scoped: the textbook hooks
// all fail on macOS 27 for a test bundle — `__DATA,__interpose` is ignored
// for dlopen'd images, the legacy `malloc_logger` global is dead, and
// malloc no longer dispatches through the default zone's function pointers
// (all three verified empirically). System images additionally use arm64e
// PAC-signed binds that a raw scan cannot touch — so instead of fighting
// that, this hook patches only the two images that can allocate inside
// the measurement window: our own test image (Swift engine + harness:
// C family + swift_slowAlloc/swift_allocObject entries) and the FluidSynth
// dylib (C family; arm64, plain binds).
//
// Thread isolation: each thread keeps its own `(count << 1) | armed` value
// inside a single `pthread_key_t` TSD slot (inline in `struct _pthread` on
// Darwin, zero heap allocations, no `_Thread_local` TLV allocation risk).
// Multiple threads can measure concurrently with zero mutex contention.

#include "CRTAllocHook.h"

#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

// MARK: - Thread-local state & stats

// Encoded inside a single pthread TSD slot: bit 0 = armed, bits 63..1 = count.
static pthread_key_t g_tlsKey;
static atomic_uint g_armedThreads = 0;

// Cumulative debug stats across ensure_patched passes (test eyes only).
static atomic_ullong g_patched = 0;
static atomic_ullong g_protFail = 0;
static atomic_ullong g_images = 0;

uint64_t RTAllocHook_patchedSlots(void) {
    return atomic_load_explicit(&g_patched, memory_order_relaxed);
}
uint64_t RTAllocHook_protectFailures(void) {
    return atomic_load_explicit(&g_protFail, memory_order_relaxed);
}
uint64_t RTAllocHook_imageCount(void) {
    return atomic_load_explicit(&g_images, memory_order_relaxed);
}

static inline void note_alloc(void) {
    if (atomic_load_explicit(&g_armedThreads, memory_order_relaxed) == 0) {
        return;
    }
    uintptr_t state = (uintptr_t)pthread_getspecific(g_tlsKey);
    if (state & 1u) {
        pthread_setspecific(g_tlsKey, (const void *)(state + 2u));
    }
}

// MARK: - Originals (contiguous struct for exact exclusion) + counting shims

static struct {
    void *(*malloc_fn)(size_t);
    void *(*calloc_fn)(size_t, size_t);
    void *(*realloc_fn)(void *, size_t);
    void *(*reallocf_fn)(void *, size_t);
    void *(*valloc_fn)(size_t);
    int (*posix_memalign_fn)(void **, size_t, size_t);
    void *(*aligned_alloc_fn)(size_t, size_t);
    void *(*zone_malloc_fn)(malloc_zone_t *, size_t);
    void *(*zone_calloc_fn)(malloc_zone_t *, size_t, size_t);
    void *(*zone_realloc_fn)(malloc_zone_t *, void *, size_t);
    void *(*zone_valloc_fn)(malloc_zone_t *, size_t);
    void *(*zone_memalign_fn)(malloc_zone_t *, size_t, size_t);
    void *(*tmalloc_fn)(size_t, malloc_type_id_t);
    void *(*tcalloc_fn)(size_t, size_t, malloc_type_id_t);
    void *(*trealloc_fn)(void *, size_t, malloc_type_id_t);
    void *(*tvalloc_fn)(size_t, malloc_type_id_t);
    int (*tposix_memalign_fn)(void **, size_t, size_t, malloc_type_id_t);
    void *(*tzone_malloc_fn)(malloc_zone_t *, size_t, malloc_type_id_t);
    void *(*tzone_memalign_fn)(malloc_zone_t *, size_t, size_t, malloc_type_id_t);
    void *(*swift_slowAlloc_fn)(size_t, size_t);
    void *(*swift_allocObject_fn)(const void *, size_t, size_t);
} g_orig;

static void *hook_malloc(size_t s) {
    note_alloc();
    return g_orig.malloc_fn(s);
}
static void *hook_calloc(size_t n, size_t s) {
    note_alloc();
    return g_orig.calloc_fn(n, s);
}
static void *hook_realloc(void *p, size_t s) {
    note_alloc();
    return g_orig.realloc_fn(p, s);
}
static void *hook_reallocf(void *p, size_t s) {
    note_alloc();
    return g_orig.reallocf_fn(p, s);
}
static void *hook_valloc(size_t s) {
    note_alloc();
    return g_orig.valloc_fn(s);
}
static int hook_posix_memalign(void **p, size_t a, size_t s) {
    note_alloc();
    return g_orig.posix_memalign_fn(p, a, s);
}
static void *hook_aligned_alloc(size_t a, size_t s) {
    note_alloc();
    return g_orig.aligned_alloc_fn(a, s);
}

static void *hook_zone_malloc(malloc_zone_t *z, size_t s) {
    note_alloc();
    return g_orig.zone_malloc_fn(z, s);
}
static void *hook_zone_calloc(malloc_zone_t *z, size_t n, size_t s) {
    note_alloc();
    return g_orig.zone_calloc_fn(z, n, s);
}
static void *hook_zone_realloc(malloc_zone_t *z, void *p, size_t s) {
    note_alloc();
    return g_orig.zone_realloc_fn(z, p, s);
}
static void *hook_zone_valloc(malloc_zone_t *z, size_t s) {
    note_alloc();
    return g_orig.zone_valloc_fn(z, s);
}
static void *hook_zone_memalign(malloc_zone_t *z, size_t a, size_t s) {
    note_alloc();
    return g_orig.zone_memalign_fn(z, a, s);
}

static void *hook_tmalloc(size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.tmalloc_fn(s, t);
}
static void *hook_tcalloc(size_t n, size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.tcalloc_fn(n, s, t);
}
static void *hook_trealloc(void *p, size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.trealloc_fn(p, s, t);
}
static void *hook_tvalloc(size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.tvalloc_fn(s, t);
}
static int hook_tposix_memalign(void **p, size_t a, size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.tposix_memalign_fn(p, a, s, t);
}
static void *hook_tzone_malloc(malloc_zone_t *z, size_t s, malloc_type_id_t t) {
    note_alloc();
    return g_orig.tzone_malloc_fn(z, s, t);
}
static void *hook_tzone_memalign(
    malloc_zone_t *z, size_t a, size_t s, malloc_type_id_t t
) {
    note_alloc();
    return g_orig.tzone_memalign_fn(z, a, s, t);
}

static void *hook_swift_slowAlloc(size_t s, size_t alignMask) {
    note_alloc();
    return g_orig.swift_slowAlloc_fn(s, alignMask);
}
static void *hook_swift_allocObject(const void *md, size_t s, size_t alignMask) {
    note_alloc();
    return g_orig.swift_allocObject_fn(md, s, alignMask);
}

static struct {
    const char *name;
    void *hook;
    void **orig;
} g_binds[] = {
    {"malloc", hook_malloc, (void **)&g_orig.malloc_fn},
    {"calloc", hook_calloc, (void **)&g_orig.calloc_fn},
    {"realloc", hook_realloc, (void **)&g_orig.realloc_fn},
    {"reallocf", hook_reallocf, (void **)&g_orig.reallocf_fn},
    {"valloc", hook_valloc, (void **)&g_orig.valloc_fn},
    {"posix_memalign", hook_posix_memalign, (void **)&g_orig.posix_memalign_fn},
    {"aligned_alloc", hook_aligned_alloc, (void **)&g_orig.aligned_alloc_fn},
    {"malloc_zone_malloc", hook_zone_malloc, (void **)&g_orig.zone_malloc_fn},
    {"malloc_zone_calloc", hook_zone_calloc, (void **)&g_orig.zone_calloc_fn},
    {"malloc_zone_realloc", hook_zone_realloc, (void **)&g_orig.zone_realloc_fn},
    {"malloc_zone_valloc", hook_zone_valloc, (void **)&g_orig.zone_valloc_fn},
    {"malloc_zone_memalign", hook_zone_memalign, (void **)&g_orig.zone_memalign_fn},
    {"malloc_type_malloc", hook_tmalloc, (void **)&g_orig.tmalloc_fn},
    {"malloc_type_calloc", hook_tcalloc, (void **)&g_orig.tcalloc_fn},
    {"malloc_type_realloc", hook_trealloc, (void **)&g_orig.trealloc_fn},
    {"malloc_type_valloc", hook_tvalloc, (void **)&g_orig.tvalloc_fn},
    {"malloc_type_posix_memalign", hook_tposix_memalign, (void **)&g_orig.tposix_memalign_fn},
    {"malloc_type_zone_malloc", hook_tzone_malloc, (void **)&g_orig.tzone_malloc_fn},
    {"malloc_type_zone_memalign", hook_tzone_memalign, (void **)&g_orig.tzone_memalign_fn},
    {"swift_slowAlloc", hook_swift_slowAlloc, (void **)&g_orig.swift_slowAlloc_fn},
    {"swift_allocObject", hook_swift_allocObject, (void **)&g_orig.swift_allocObject_fn},
};
static const size_t g_bindCount = sizeof(g_binds) / sizeof(g_binds[0]);

// MARK: - One-time init & serialized per-image GOT patching

static pthread_once_t g_initOnce = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_patchMutex = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint g_seenImageCount = 0;

#define MAX_PATCHED_HEADERS 64
static const struct mach_header *g_patchedHeaders[MAX_PATCHED_HEADERS];
static size_t g_patchedHeaderCount = 0;

static uintptr_t g_exclLo = 0;
static uintptr_t g_exclHi = 0;

static void init_once(void) {
    pthread_key_create(&g_tlsKey, NULL);
    for (size_t b = 0; b < g_bindCount; b++) {
        *g_binds[b].orig = dlsym(RTLD_DEFAULT, g_binds[b].name);
    }
    g_exclLo = (uintptr_t)&g_orig;
    g_exclHi = g_exclLo + sizeof(g_orig);
}

static bool header_already_patched(const struct mach_header *header) {
    for (size_t i = 0; i < g_patchedHeaderCount; i++) {
        if (g_patchedHeaders[i] == header) {
            return true;
        }
    }
    return false;
}

static void record_patched_header(const struct mach_header *header) {
    if (g_patchedHeaderCount < MAX_PATCHED_HEADERS) {
        g_patchedHeaders[g_patchedHeaderCount++] = header;
    } else {
        fprintf(stderr, "CRTAllocHook: patched header table full (%d)\n", MAX_PATCHED_HEADERS);
    }
}

static void patch_range(void **start, void **end) {
    for (void **slot = start; slot < end; slot++) {
        if ((uintptr_t)slot >= g_exclLo && (uintptr_t)slot < g_exclHi) {
            continue;
        }
        void *current = *slot;
        for (size_t b = 0; b < g_bindCount; b++) {
            if (*g_binds[b].orig && current == *g_binds[b].orig) {
                *slot = g_binds[b].hook;
                atomic_fetch_add_explicit(&g_patched, 1, memory_order_relaxed);
                break;
            }
        }
    }
}

static bool patchable_segment(const char *segname) {
    return !strcmp(segname, SEG_DATA) || !strcmp(segname, "__DATA_CONST")
        || !strcmp(segname, "__DATA_DIRTY") || !strcmp(segname, "__AUTH")
        || !strcmp(segname, "__AUTH_CONST");
}

static void patch_region(vm_address_t addr, vm_size_t size) {
    mach_vm_address_t a = addr;
    mach_vm_size_t remaining = size;
    while (remaining > 0) {
        mach_vm_address_t ra = a;
        mach_vm_size_t rs = remaining;
        struct vm_region_basic_info_64 info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(
            mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64,
            (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS) {
            atomic_fetch_add_explicit(&g_protFail, 1, memory_order_relaxed);
            fprintf(stderr, "CRTAllocHook region FAIL addr=%llx kr=%d\n", a, kr);
            break;
        }
        if (ra > a) {
            mach_vm_size_t gap = ra - a;
            if (gap > remaining) {
                gap = remaining;
            }
            a += gap;
            remaining -= gap;
            continue;
        }
        mach_vm_size_t avail = ra + rs - a;
        vm_size_t chunk = (vm_size_t)(avail < remaining ? avail : remaining);
        if (!(info.protection & VM_PROT_READ)) {
            a += chunk;
            remaining -= chunk;
            continue;
        }
        bool needProt = !(info.protection & VM_PROT_WRITE);
        kern_return_t pkr = KERN_SUCCESS;
        if (needProt) {
            pkr = vm_protect(
                mach_task_self(), a, chunk, 0,
                info.protection | VM_PROT_WRITE | VM_PROT_COPY);
        }
        if (pkr != KERN_SUCCESS) {
            atomic_fetch_add_explicit(&g_protFail, 1, memory_order_relaxed);
            fprintf(
                stderr,
                "CRTAllocHook protect FAIL a=%llx ra=%llx rs=%llx chunk=%lx prot=%x kr=%d\n",
                a, ra, rs, (unsigned long)chunk, info.protection, pkr);
        } else {
            patch_range((void **)(uintptr_t)a, (void **)(uintptr_t)(a + chunk));
            if (needProt) {
                vm_protect(mach_task_self(), a, chunk, 0, info.protection);
            }
        }
        a += chunk;
        remaining -= chunk;
    }
}

static void patch_image(
    const struct mach_header_64 *header, intptr_t slide
) {
    const struct load_command *lc = (const struct load_command *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg =
                (const struct segment_command_64 *)lc;
            if (patchable_segment(seg->segname) && seg->vmsize >= sizeof(void *)) {
                patch_region(
                    (vm_address_t)(seg->vmaddr + (uint64_t)slide),
                    (vm_size_t)seg->vmsize);
            }
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
}

static void ensure_patched(void) {
    pthread_once(&g_initOnce, init_once);
    uint32_t currentCount = _dyld_image_count();
    if (currentCount == atomic_load_explicit(&g_seenImageCount, memory_order_acquire)) {
        return;
    }
    pthread_mutex_lock(&g_patchMutex);
    uint32_t count = _dyld_image_count();
    if (count != atomic_load_explicit(&g_seenImageCount, memory_order_relaxed)) {
        atomic_store_explicit(&g_images, count, memory_order_relaxed);
        Dl_info self;
        const char *selfPath =
            (dladdr((const void *)hook_malloc, &self) && self.dli_fname)
            ? self.dli_fname
            : "";
        for (uint32_t i = 0; i < count; i++) {
            const struct mach_header *header = _dyld_get_image_header(i);
            const char *name = _dyld_get_image_name(i);
            if (!header || header->magic != MH_MAGIC_64 || !name) {
                continue;
            }
            if (header_already_patched(header)) {
                continue;
            }
            bool own = selfPath[0] && !strcmp(name, selfPath);
            bool fluid = strcasestr(name, "fluidsynth") != 0;
            if (!own && !fluid) {
                continue;
            }
            patch_image(
                (const struct mach_header_64 *)header,
                _dyld_get_image_vmaddr_slide(i));
            record_patched_header(header);
        }
        atomic_store_explicit(&g_seenImageCount, count, memory_order_release);
    }
    pthread_mutex_unlock(&g_patchMutex);
}

// MARK: - Public API

void RTAllocHook_begin(void) {
    ensure_patched();
    uintptr_t prev = (uintptr_t)pthread_getspecific(g_tlsKey);
    if (!(prev & 1u)) {
        atomic_fetch_add_explicit(&g_armedThreads, 1, memory_order_relaxed);
    }
    pthread_setspecific(g_tlsKey, (const void *)1u);
}

uint64_t RTAllocHook_end(void) {
    uintptr_t state = (uintptr_t)pthread_getspecific(g_tlsKey);
    if (!(state & 1u)) {
        return 0;
    }
    pthread_setspecific(g_tlsKey, (const void *)0u);
    atomic_fetch_sub_explicit(&g_armedThreads, 1, memory_order_relaxed);
    return (uint64_t)(state >> 1);
}
