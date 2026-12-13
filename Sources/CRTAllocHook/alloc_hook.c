// SPDX-License-Identifier: GPL-3.0-or-later
// E21: thread-filtered allocation counter for the real-time zero-alloc test.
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
// dylib (C family; arm64, plain binds). Every Swift heap allocation
// funnels through one of the hooked entries; every C allocation in
// FluidSynth goes through its own image binds. Validated positively by
// the hook self-test (C malloc + Swift Array + Swift class + FluidSynth
// configure MUST all count).
//
// Mechanism: RTAllocHook_begin() scans those images' data segments and
// replaces slots matching the real allocator addresses with counting
// shims (pointer scan — no symbol tables needed, works stripped). Only
// the calling thread counts while armed, so parallel test activity never
// pollutes the result. Shims forward to the dlsym'd originals; disarmed
// overhead is one relaxed atomic load per allocation.

#include "CRTAllocHook.h"

#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <stdbool.h>
#include <strings.h>

static atomic_bool g_enabled = false;
static atomic_ullong g_count = 0;
static pthread_t g_thread;

static void *(*orig_zone_malloc)(malloc_zone_t *, size_t) = 0;
static void *(*orig_zone_calloc)(malloc_zone_t *, size_t, size_t) = 0;
static void *(*orig_zone_realloc)(malloc_zone_t *, void *, size_t) = 0;
static void *(*orig_zone_valloc)(malloc_zone_t *, size_t) = 0;
// Debug stats (last ensure_patched pass; test eyes only).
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
static void *(*orig_zone_memalign)(malloc_zone_t *, size_t, size_t) = 0;
static inline void note_alloc(void) {
    if (atomic_load_explicit(&g_enabled, memory_order_relaxed)
        && pthread_equal(pthread_self(), g_thread)) {
        atomic_fetch_add_explicit(&g_count, 1, memory_order_relaxed);
    }
}

// MARK: - Originals (resolved once via dlsym) + counting shims

static void *(*orig_malloc)(size_t) = 0;
static void *(*orig_calloc)(size_t, size_t) = 0;
static void *(*orig_realloc)(void *, size_t) = 0;
static void *(*orig_reallocf)(void *, size_t) = 0;
static void *(*orig_valloc)(size_t) = 0;
static void *(*orig_memalign)(size_t, size_t) = 0;
static int (*orig_posix_memalign)(void **, size_t, size_t) = 0;
static void *(*orig_aligned_alloc)(size_t, size_t) = 0;
static void *(*orig_tmalloc)(size_t, malloc_type_id_t) = 0;
static void *(*orig_tcalloc)(size_t, size_t, malloc_type_id_t) = 0;
static void *(*orig_trealloc)(void *, size_t, malloc_type_id_t) = 0;
static void *(*orig_tvalloc)(size_t, malloc_type_id_t) = 0;
static int (*orig_tposix_memalign)(void **, size_t, size_t, malloc_type_id_t) = 0;
static void *(*orig_tzone_malloc)(malloc_zone_t *, size_t, malloc_type_id_t) = 0;
static void *(*orig_tzone_memalign)(malloc_zone_t *, size_t, size_t, malloc_type_id_t) = 0;
static void *(*orig_swift_slowAlloc)(size_t, size_t) = 0;
static void *(*orig_swift_allocObject)(const void *, size_t, size_t) = 0;

static void *hook_malloc(size_t s) {
    note_alloc();
    return orig_malloc(s);
}
static void *hook_calloc(size_t n, size_t s) {
    note_alloc();
    return orig_calloc(n, s);
}
static void *hook_realloc(void *p, size_t s) {
    note_alloc();
    return orig_realloc(p, s);
}
static void *hook_reallocf(void *p, size_t s) {
    note_alloc();
    return orig_reallocf(p, s);
}
static void *hook_valloc(size_t s) {
    note_alloc();
    return orig_valloc(s);
}
static void *hook_memalign(size_t a, size_t s) {
    note_alloc();
    return orig_memalign(a, s);
}
static int hook_posix_memalign(void **p, size_t a, size_t s) {
    note_alloc();
    return orig_posix_memalign(p, a, s);
}
static void *hook_aligned_alloc(size_t a, size_t s) {
    note_alloc();
    return orig_aligned_alloc(a, s);
}

static void *hook_zone_malloc(malloc_zone_t *z, size_t s) {
    note_alloc();
    return orig_zone_malloc(z, s);
}
static void *hook_zone_calloc(malloc_zone_t *z, size_t n, size_t s) {
    note_alloc();
    return orig_zone_calloc(z, n, s);
}
static void *hook_zone_realloc(malloc_zone_t *z, void *p, size_t s) {
    note_alloc();
    return orig_zone_realloc(z, p, s);
}
static void *hook_zone_valloc(malloc_zone_t *z, size_t s) {
    note_alloc();
    return orig_zone_valloc(z, s);
}
static void *hook_zone_memalign(malloc_zone_t *z, size_t a, size_t s) {
    note_alloc();
    return orig_zone_memalign(z, a, s);
}

static void *hook_tmalloc(size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_tmalloc(s, t);
}
static void *hook_tcalloc(size_t n, size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_tcalloc(n, s, t);
}
static void *hook_trealloc(void *p, size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_trealloc(p, s, t);
}
static void *hook_tvalloc(size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_tvalloc(s, t);
}
static int hook_tposix_memalign(void **p, size_t a, size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_tposix_memalign(p, a, s, t);
}
static void *hook_tzone_malloc(malloc_zone_t *z, size_t s, malloc_type_id_t t) {
    note_alloc();
    return orig_tzone_malloc(z, s, t);
}
static void *hook_tzone_memalign(
    malloc_zone_t *z, size_t a, size_t s, malloc_type_id_t t
) {
    note_alloc();
    return orig_tzone_memalign(z, a, s, t);
}

// Swift heap entries (libswiftCore cannot be patched — arm64e PAC-signed
// binds — so hook the CALLER side in our own image; every Swift heap
// allocation funnels through one of these).
static void *hook_swift_slowAlloc(size_t s, size_t alignMask) {
    note_alloc();
    return orig_swift_slowAlloc(s, alignMask);
}
static void *hook_swift_allocObject(const void *md, size_t s, size_t alignMask) {
    note_alloc();
    return orig_swift_allocObject(md, s, alignMask);
}

// (name, hook, original-slot).
static struct {
    const char *name;
    void *hook;
    void **orig;
} g_binds[] = {
    {"malloc", hook_malloc, (void **)&orig_malloc},
    {"calloc", hook_calloc, (void **)&orig_calloc},
    {"realloc", hook_realloc, (void **)&orig_realloc},
    {"reallocf", hook_reallocf, (void **)&orig_reallocf},
    {"valloc", hook_valloc, (void **)&orig_valloc},
    {"posix_memalign", hook_posix_memalign, (void **)&orig_posix_memalign},
    {"aligned_alloc", hook_aligned_alloc, (void **)&orig_aligned_alloc},
    {"malloc_zone_malloc", hook_zone_malloc, (void **)&orig_zone_malloc},
    {"malloc_zone_calloc", hook_zone_calloc, (void **)&orig_zone_calloc},
    {"malloc_zone_realloc", hook_zone_realloc, (void **)&orig_zone_realloc},
    {"malloc_zone_valloc", hook_zone_valloc, (void **)&orig_zone_valloc},
    {"malloc_zone_memalign", hook_zone_memalign, (void **)&orig_zone_memalign},
    {"malloc_type_malloc", hook_tmalloc, (void **)&orig_tmalloc},
    {"malloc_type_calloc", hook_tcalloc, (void **)&orig_tcalloc},
    {"malloc_type_realloc", hook_trealloc, (void **)&orig_trealloc},
    {"malloc_type_valloc", hook_tvalloc, (void **)&orig_tvalloc},
    {"malloc_type_posix_memalign", hook_tposix_memalign, (void **)&orig_tposix_memalign},
    {"malloc_type_zone_malloc", hook_tzone_malloc, (void **)&orig_tzone_malloc},
    {"malloc_type_zone_memalign", hook_tzone_memalign, (void **)&orig_tzone_memalign},
    {"swift_slowAlloc", hook_swift_slowAlloc, (void **)&orig_swift_slowAlloc},
    {"swift_allocObject", hook_swift_allocObject, (void **)&orig_swift_allocObject},
};
static const size_t g_bindCount = sizeof(g_binds) / sizeof(g_binds[0]);

// MARK: - GOT scan (address match; idempotent)

// The orig_* slots themselves hold allocator addresses: exclude their span
// or the scan rewrites them into hooks and every allocation recurses.
static uintptr_t g_exclLo = 0;
static uintptr_t g_exclHi = 0;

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
// Chained fixups scatter binds across __DATA/__DATA_CONST (classic GOT
// sections are near-empty), so scan whole data segments for slots holding
// allocator addresses. A 64-bit ASLR address match is never accidental;
// any call through such a slot IS an allocation and must count.
static bool patchable_segment(const char *segname) {
    return !strcmp(segname, SEG_DATA) || !strcmp(segname, "__DATA_CONST")
        || !strcmp(segname, "__DATA_DIRTY") || !strcmp(segname, "__AUTH")
        || !strcmp(segname, "__AUTH_CONST");
}

static void patch_region(vm_address_t addr, vm_size_t size) {
    // Region-by-region: preserve each region's own protection (never leave
    // a writable segment read-only or vice versa).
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
            fprintf(stderr, "E21 hook region FAIL addr=%llx kr=%d\n", a, kr);
            break;
        }
        if (ra > a) {
            // Leading hole before the next region: skip it.
            mach_vm_size_t gap = ra - a;
            if (gap > remaining) {
                gap = remaining;
            }
            a += gap;
            remaining -= gap;
            continue;
        }
        // rs measures from ra (<= a): clamp the usable tail.
        mach_vm_size_t avail = ra + rs - a;
        vm_size_t chunk = (vm_size_t)(avail < remaining ? avail : remaining);
        if (!(info.protection & VM_PROT_READ)) {
            // Write-only / inaccessible shared-cache residue: skip, never touch.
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
                "E21 hook protect FAIL a=%llx ra=%llx rs=%llx chunk=%lx prot=%x kr=%d\n",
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
    static bool resolved = false;
    if (!resolved) {
        for (size_t b = 0; b < g_bindCount; b++) {
            *g_binds[b].orig = dlsym(RTLD_DEFAULT, g_binds[b].name);
        }
        g_exclLo = (uintptr_t)g_binds[0].orig;
        g_exclHi = g_exclLo;
        for (size_t b = 0; b < g_bindCount; b++) {
            uintptr_t slot = (uintptr_t)g_binds[b].orig;
            if (slot < g_exclLo) {
                g_exclLo = slot;
            }
            if (slot + sizeof(void *) > g_exclHi) {
                g_exclHi = slot + sizeof(void *);
            }
        }
        resolved = true;
    }
    uint32_t count = _dyld_image_count();
    atomic_store_explicit(&g_images, count, memory_order_relaxed);
    atomic_store_explicit(&g_patched, 0, memory_order_relaxed);
    atomic_store_explicit(&g_protFail, 0, memory_order_relaxed);
    // Surgical scope: only our own image (Swift engine + harness: C family
    // + swift_slowAlloc entries) and the FluidSynth dylib (C family) can
    // allocate in-window. System images use arm64e PAC-signed binds that a
    // raw scan cannot (and must not) touch; nothing in-window routes
    // through them except via the hooked entries above.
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
        bool own = selfPath[0] && !strcmp(name, selfPath);
        bool fluid = strcasestr(name, "fluidsynth") != 0;
        if (!own && !fluid) {
            continue;
        }
        patch_image(
            (const struct mach_header_64 *)header,
            _dyld_get_image_vmaddr_slide(i));
    }
}

// MARK: - Public API

void RTAllocHook_begin(void) {
    ensure_patched();  // idempotent: late-loaded images get patched too
    g_thread = pthread_self();
    atomic_store_explicit(&g_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_enabled, true, memory_order_relaxed);
}

uint64_t RTAllocHook_end(void) {
    atomic_store_explicit(&g_enabled, false, memory_order_relaxed);
    return atomic_load_explicit(&g_count, memory_order_relaxed);
}
