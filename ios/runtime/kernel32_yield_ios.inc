// Prepended to kernel32.c by ios/Makefile. Counts of the engine's wait loops (SwitchToThread, Sleep(0)) and of the
// naps they turned into, for the [perf] log line (boot_ios.m): per-thread counts, added to the totals every 256 calls.
#include <stdatomic.h>
static _Atomic unsigned long long ios_yields, ios_sleep0, ios_nap_us;
static inline void ios_count(_Atomic unsigned long long *total, unsigned long long n) {
    atomic_fetch_add_explicit(total, n, memory_order_relaxed);
}
#define IOS_TALLY(total, amount) do { static __thread unsigned long long acc_, k_; acc_ += (amount); \
    if (++k_ >= 256) { ios_count(&(total), acc_); acc_ = 0; k_ = 0; } } while (0)
// [perf]: yields and Sleep(0) calls, and microseconds napped, since the last call
void rt_ios_yield_take(unsigned long long *yields, unsigned long long *sleep0, unsigned long long *nap_us) {
    *yields = atomic_exchange(&ios_yields, 0); *sleep0 = atomic_exchange(&ios_sleep0, 0); *nap_us = atomic_exchange(&ios_nap_us, 0);
}
