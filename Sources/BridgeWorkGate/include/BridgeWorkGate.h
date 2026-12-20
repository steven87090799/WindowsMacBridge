#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct WMBWorkGate WMBWorkGate;
WMBWorkGate *WMBWorkGateCreate(void);
void WMBWorkGateDestroy(WMBWorkGate *gate);
bool WMBWorkGateIsCurrent(const WMBWorkGate *gate);
void WMBWorkGateInvalidate(WMBWorkGate *gate);

typedef struct WMBDeferredSignals WMBDeferredSignals;
WMBDeferredSignals *WMBDeferredSignalsCreate(void);
void WMBDeferredSignalsDestroy(WMBDeferredSignals *signals);
bool WMBDeferredSignalsOffer(WMBDeferredSignals *signals, uint32_t bits);
bool WMBDeferredSignalsPending(const WMBDeferredSignals *signals);
uint32_t WMBDeferredSignalsTake(WMBDeferredSignals *signals);
uint32_t WMBDeferredSignalsInvalidate(WMBDeferredSignals *signals);

typedef struct WMBClipboardIntent WMBClipboardIntent;
WMBClipboardIntent *WMBClipboardIntentCreate(void);
void WMBClipboardIntentDestroy(WMBClipboardIntent *intent);
void WMBClipboardIntentCopy(WMBClipboardIntent *intent);
uint64_t WMBClipboardIntentCut(WMBClipboardIntent *intent);
bool WMBClipboardIntentIsCurrent(const WMBClipboardIntent *intent, uint64_t ticket);
uint64_t WMBClipboardIntentPending(const WMBClipboardIntent *intent);
bool WMBClipboardIntentFinish(WMBClipboardIntent *intent, uint64_t ticket);
