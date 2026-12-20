#include "BridgeWorkGate.h"
#include <stdatomic.h>
#include <stdlib.h>

_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2, "Work validity must be lock-free on supported targets");
struct WMBWorkGate { atomic_bool valid; };
WMBWorkGate *WMBWorkGateCreate(void) {
    WMBWorkGate *gate = malloc(sizeof(*gate));
    if (gate) { atomic_init(&gate->valid, true); }
    return gate;
}
void WMBWorkGateDestroy(WMBWorkGate *gate) { free(gate); }
bool WMBWorkGateIsCurrent(const WMBWorkGate *gate) {
    return atomic_load_explicit(&gate->valid, memory_order_acquire);
}
void WMBWorkGateInvalidate(WMBWorkGate *gate) {
    atomic_store_explicit(&gate->valid, false, memory_order_release);
}

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Input callback state must be lock-free");
// Publish the signal and reserve its drain in the same operation. Invalidation
// clears the payload while leaving any already-enqueued drain responsible.
struct WMBDeferredSignals { atomic_ullong state; };
static const unsigned long long drainScheduled = 1ULL << 32;
WMBDeferredSignals *WMBDeferredSignalsCreate(void) {
    WMBDeferredSignals *signals = malloc(sizeof(*signals));
    if (signals) { atomic_init(&signals->state, 0); }
    return signals;
}
void WMBDeferredSignalsDestroy(WMBDeferredSignals *signals) { free(signals); }
bool WMBDeferredSignalsOffer(WMBDeferredSignals *signals, uint32_t bits) {
    unsigned long long previous = atomic_fetch_or_explicit(&signals->state, drainScheduled | bits, memory_order_acq_rel);
    return (previous & drainScheduled) == 0;
}
bool WMBDeferredSignalsPending(const WMBDeferredSignals *signals) {
    return (uint32_t)atomic_load_explicit(&signals->state, memory_order_acquire) != 0;
}
uint32_t WMBDeferredSignalsTake(WMBDeferredSignals *signals) {
    return (uint32_t)atomic_exchange_explicit(&signals->state, 0, memory_order_acq_rel);
}
uint32_t WMBDeferredSignalsInvalidate(WMBDeferredSignals *signals) {
    return (uint32_t)atomic_fetch_and_explicit(&signals->state, drainScheduled, memory_order_acq_rel);
}

// The low bit arms the current revision. Copy/finish clear it without reusing
// a ticket, so an older writer cannot overwrite a newer cut in a second store.
struct WMBClipboardIntent { atomic_ullong state; };
WMBClipboardIntent *WMBClipboardIntentCreate(void) {
    WMBClipboardIntent *intent = malloc(sizeof(*intent));
    if (intent) { atomic_init(&intent->state, 0); }
    return intent;
}
void WMBClipboardIntentDestroy(WMBClipboardIntent *intent) { free(intent); }
void WMBClipboardIntentCopy(WMBClipboardIntent *intent) {
    atomic_fetch_and_explicit(&intent->state, ~1ULL, memory_order_acq_rel);
}
uint64_t WMBClipboardIntentCut(WMBClipboardIntent *intent) {
    unsigned long long previous = atomic_load_explicit(&intent->state, memory_order_acquire);
    unsigned long long ticket;
    do {
        ticket = (previous | 1ULL) + 2ULL;
    } while (!atomic_compare_exchange_weak_explicit(&intent->state, &previous, ticket,
                                                    memory_order_acq_rel, memory_order_acquire));
    return ticket;
}
bool WMBClipboardIntentIsCurrent(const WMBClipboardIntent *intent, uint64_t ticket) {
    return (ticket & 1ULL) && atomic_load_explicit(&intent->state, memory_order_acquire) == ticket;
}
uint64_t WMBClipboardIntentPending(const WMBClipboardIntent *intent) {
    uint64_t ticket = atomic_load_explicit(&intent->state, memory_order_acquire);
    return (ticket & 1ULL) ? ticket : 0;
}
bool WMBClipboardIntentFinish(WMBClipboardIntent *intent, uint64_t ticket) {
    if (!(ticket & 1ULL)) return false;
    unsigned long long expected = ticket;
    return atomic_compare_exchange_strong_explicit(&intent->state, &expected, ticket & ~1ULL,
                                           memory_order_acq_rel, memory_order_acquire);
}
