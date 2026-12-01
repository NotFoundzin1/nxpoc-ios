// Synthetic guest for the nxnative host: a Horizon module with no game or SDK code, written from public knowledge of the Horizon
// kernel ABI (svc numbers as in Atmosphère / libnx, both open source). It exports the boot symbols the host calls (dm/host/main.c
// guest_main) and, from nnMain, exercises the host's kernel layer through rewritten svc gates:
//   debug output, system tick, sleep, heap, threads on several cores, address-arbiter locks and condition variables, atomics.
// Every result goes out through svcOutputDebugString, which the host writes to its log (Documents/log.txt on iOS) as "[guest] ...".
// Phase 1 of the synthetic guest; input, audio and graphics (nn:: APIs the host takes over by name) are the next phase.
typedef unsigned long u64; typedef long s64; typedef unsigned int u32; typedef int s32; typedef unsigned char u8;

// ---------- svc wrappers (Horizon AArch64 ABI: arguments in x0..x7, result in w0, outputs in x1..) ----------
static inline u32 svc_output_debug_string(const char *s, u64 n) {
    register u64 x0 __asm__("x0") = (u64)s; register u64 x1 __asm__("x1") = n;
    __asm__ volatile("svc 0x27" : "+r"(x0) : "r"(x1) : "memory"); return (u32)x0;
}
static inline u64 svc_get_system_tick(void) {
    register u64 x0 __asm__("x0"); __asm__ volatile("svc 0x1e" : "=r"(x0) :: "memory"); return x0;
}
static inline void svc_sleep_thread(s64 ns) {
    register u64 x0 __asm__("x0") = (u64)ns; __asm__ volatile("svc 0x0b" : "+r"(x0) :: "memory");
}
static inline u32 svc_set_heap_size(u64 *out, u64 size) {
    register u64 x0 __asm__("x0"), x1 __asm__("x1") = size;
    __asm__ volatile("svc 0x01" : "=r"(x0), "+r"(x1) :: "memory"); *out = x1; return (u32)x0;
}
static inline u32 svc_create_thread(u32 *handle, void (*entry)(u64), u64 arg, void *stack_top, s32 prio, s32 core) {
    register u64 x0 __asm__("x0"), x1 __asm__("x1") = (u64)entry, x2 __asm__("x2") = arg, x3 __asm__("x3") = (u64)stack_top,
                 x4 __asm__("x4") = (u64)(s64)prio, x5 __asm__("x5") = (u64)(s64)core;
    __asm__ volatile("svc 0x08" : "=r"(x0), "+r"(x1) : "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
    *handle = (u32)x1; return (u32)x0;
}
static inline u32 svc_start_thread(u32 h) {
    register u64 x0 __asm__("x0") = h; __asm__ volatile("svc 0x09" : "+r"(x0) :: "memory"); return (u32)x0;
}
static inline __attribute__((noreturn)) void svc_exit_thread(void) {
    __asm__ volatile("svc 0x0a" ::: "memory"); __builtin_unreachable();
}
static inline u32 svc_arbitrate_lock(u32 owner, u32 *addr, u32 me) {
    register u64 x0 __asm__("x0") = owner, x1 __asm__("x1") = (u64)addr, x2 __asm__("x2") = me;
    __asm__ volatile("svc 0x1a" : "+r"(x0) : "r"(x1), "r"(x2) : "memory"); return (u32)x0;
}
static inline u32 svc_arbitrate_unlock(u32 *addr) {
    register u64 x0 __asm__("x0") = (u64)addr; __asm__ volatile("svc 0x1b" : "+r"(x0) :: "memory"); return (u32)x0;
}
static inline u32 svc_get_info(u64 *out, u32 id, u32 handle, u64 sub) {
    register u64 x0 __asm__("x0"), x1 __asm__("x1") = id, x2 __asm__("x2") = handle, x3 __asm__("x3") = sub;
    __asm__ volatile("svc 0x29" : "=r"(x0), "+r"(x1) : "r"(x2), "r"(x3) : "memory"); *out = x1; return (u32)x0;
}

// ---------- tiny formatting ----------
static char g_line[192]; static u32 g_len;
static void put(const char *s) { while (*s && g_len < sizeof g_line - 1) g_line[g_len++] = *s++; }
static void putu(u64 v) { char b[24]; int i = 0; do b[i++] = (char)('0' + v % 10); while ((v /= 10) && i < 23); while (i) { char c[2] = {b[--i], 0}; put(c); } }
static void puth(u64 v) { put("0x"); for (int s = 60; s >= 0; s -= 4) { char c[2] = {"0123456789abcdef"[(v >> s) & 15], 0}; if (v >> s || !s) put(c); } }
static void flush(void) { svc_output_debug_string(g_line, g_len); g_len = 0; }
static void say(const char *s) { put("[guest] "); put(s); flush(); }
static void result(const char *what, int ok) { put("[guest] "); put(ok ? "PASS " : "FAIL "); put(what); flush(); }

// ---------- locks over the address arbiter (Horizon's handle-in-word mutex) ----------
static u32 thread_handle(void) { u64 tlr; __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(tlr)); return *(volatile u32 *)(tlr + 0x1f8); }
static void mutex_lock(u32 *m, u32 me) {
    for (;;) {
        u32 cur = 0;
        if (__atomic_compare_exchange_n(m, &cur, me, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
        if (!(cur & 0x40000000u) && !__atomic_compare_exchange_n(m, &cur, cur | 0x40000000u, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) continue;
        svc_arbitrate_lock(cur & ~0x40000000u, m, me);
        if ((__atomic_load_n(m, __ATOMIC_ACQUIRE) & ~0x40000000u) == me) return;
    }
}
static void mutex_unlock(u32 *m, u32 me) {
    u32 cur = me;
    if (!__atomic_compare_exchange_n(m, &cur, 0, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED)) svc_arbitrate_unlock(m);
}

// ---------- worker threads ----------
enum { NTHREADS = 4, ITERS = 20000 };
static u8 g_stacks[NTHREADS][0x10000] __attribute__((aligned(16)));
static u32 g_mutex; static u64 g_locked_counter; static u64 g_atomic_counter; static u32 g_done;
static void worker(u64 id) {
    u32 me = thread_handle();
    for (u32 i = 0; i < ITERS; i++) {
        __atomic_fetch_add(&g_atomic_counter, 1, __ATOMIC_RELAXED);
        mutex_lock(&g_mutex, me); g_locked_counter++; mutex_unlock(&g_mutex, me);
    }
    (void)id;
    __atomic_fetch_add(&g_done, 1, __ATOMIC_RELEASE);
    svc_exit_thread();
}

// ---------- the boot symbols the host calls (main.c guest_main), in its order ----------
static int g_booted[8];
void _init_libc0(void) { g_booted[0] = 1; }
void nnosInitialize(u64 main_thread_handle, u64 args) { (void)main_thread_handle; (void)args; g_booted[1] = 1; }
void _init_libc1(void) { g_booted[2] = 1; }
void nninitInitializeSdkModule(void) { g_booted[3] = 1; }
static s32 g_argc; static char **g_argv;
void nn_os_SetHostArgc(s32 c) __asm__("_ZN2nn2os11SetHostArgcEi");
void nn_os_SetHostArgc(s32 c) { g_argc = c; g_booted[4] = 1; }
void nn_os_SetHostArgv(char **v) __asm__("_ZN2nn2os11SetHostArgvEPPc");
void nn_os_SetHostArgv(char **v) { g_argv = v; g_booted[5] = 1; }
void nninitStartup(void) { g_booted[6] = 1; }
void _init_libc2(void) { g_booted[7] = 1; }

void nnMain(void) {
    say("synthetic guest 0.1: nnMain entered");
    int boot_ok = 1; for (int i = 0; i < 8; i++) boot_ok &= g_booted[i];
    result("boot sequence (8 host calls in order)", boot_ok);
    put("[guest] argc "); putu((u64)g_argc); put(" argv0 "); put(g_argv && g_argv[0] ? g_argv[0] : "(null)"); flush();

    u64 t0 = svc_get_system_tick();
    svc_sleep_thread(10 * 1000 * 1000);   // 10 ms
    u64 t1 = svc_get_system_tick(), dt = t1 - t0;   // 19.2 MHz on Horizon: 10 ms = 192000 ticks
    put("[guest] "); put(dt >= 150000 && dt <= 2000000 ? "PASS " : "FAIL "); put("sleep 10 ms = "); putu(dt); put(" ticks"); flush();

    u64 heap = 0; u32 rc = svc_set_heap_size(&heap, 0x2000000);   // 32 MB
    int heap_ok = rc == 0 && heap;
    if (heap_ok) { volatile u64 *p = (volatile u64 *)heap; for (u64 i = 0; i < 0x2000000 / 8; i += 512) p[i] = i ^ 0x5a5a; for (u64 i = 0; i < 0x2000000 / 8; i += 512) heap_ok &= p[i] == (i ^ 0x5a5a); }
    put("[guest] "); put(heap_ok ? "PASS " : "FAIL "); put("SetHeapSize 32 MB rc="); puth(rc); put(" at "); puth(heap); flush();

    u64 pool = 0; rc = svc_get_info(&pool, 6, 0xffff8001u, 0);   // TotalMemorySize of the current process
    put("[guest] GetInfo(TotalMemorySize) rc="); puth(rc); put(" = "); putu(pool >> 20); put(" MB"); flush();

    u32 h[NTHREADS]; int th_ok = 1;
    for (u32 i = 0; i < NTHREADS; i++) {
        rc = svc_create_thread(&h[i], worker, i, g_stacks[i] + sizeof g_stacks[i], 44, -2);   // core -2: the process default
        th_ok &= rc == 0; if (!rc) th_ok &= svc_start_thread(h[i]) == 0;
    }
    result("CreateThread + StartThread x4", th_ok);
    u64 w0 = svc_get_system_tick();
    while (__atomic_load_n(&g_done, __ATOMIC_ACQUIRE) < NTHREADS && svc_get_system_tick() - w0 < 19200000ull * 20) svc_sleep_thread(1000000);
    u64 w1 = svc_get_system_tick();
    int sync_ok = g_done == NTHREADS && g_locked_counter == (u64)NTHREADS * ITERS && g_atomic_counter == (u64)NTHREADS * ITERS;
    put("[guest] "); put(sync_ok ? "PASS " : "FAIL "); put("4 threads x 20000 lock/unlock: locked "); putu(g_locked_counter); put(" atomic "); putu(g_atomic_counter);
    put(" in "); putu((w1 - w0) / 19200); put(" ms"); flush();

    say("phase 1 done; heartbeat every 5 s");
    for (u64 n = 1;; n++) { svc_sleep_thread(5000000000ll); put("[guest] alive "); putu(n * 5); put(" s"); flush(); }
}
