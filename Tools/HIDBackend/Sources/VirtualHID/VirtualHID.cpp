#include "VirtualHID.h"
#include <IOKit/hid/IOHIDValue.h>
#include <pqrs/karabiner/driverkit/virtual_hid_device_service.hpp>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <memory>
#include <mutex>
#include <unistd.h>

namespace service = pqrs::karabiner::driverkit::virtual_hid_device_service;
namespace report = pqrs::karabiner::driverkit::virtual_hid_device_driver::hid_report;
namespace {
std::mutex lifecycle;
bool occupied = false;
int64_t now_ns() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

report::keyboard_input keyboard(const WMBHIDState& state) {
    report::keyboard_input result;
    for (unsigned i = 0; i < 8; ++i) {
        if (state.modifiers & (1u << i)) result.modifiers.insert(static_cast<report::modifier>(1u << i));
    }
    for (size_t i = 0; i < state.key_count; ++i) result.keys.insert(state.keys[i]);
    return result;
}
report::apple_vendor_top_case_input fn(const WMBHIDState& state) {
    report::apple_vendor_top_case_input result;
    if (state.fn) result.keys.insert(type_safe::get(pqrs::hid::usage::apple_vendor_top_case::keyboard_fn));
    for (size_t i = 0; i < state.top_case_count; ++i) result.keys.insert(state.top_case_keys[i]);
    return result;
}
report::consumer_input consumer(const WMBHIDState& state) {
    report::consumer_input result;
    for (size_t i = 0; i < state.consumer_count; ++i) result.keys.insert(state.consumer_keys[i]);
    return result;
}
report::apple_vendor_keyboard_input vendor(const WMBHIDState& state) {
    report::apple_vendor_keyboard_input result;
    for (size_t i = 0; i < state.vendor_count; ++i) result.keys.insert(state.vendor_keys[i]);
    return result;
}
report::generic_desktop_input desktop(const WMBHIDState& state) {
    report::generic_desktop_input result;
    for (size_t i = 0; i < state.desktop_count; ++i) result.keys.insert(state.desktop_keys[i]);
    return result;
}
report::pointing_input pointing(const WMBPointingState& state) {
    report::pointing_input result;
    for (unsigned i = 0; i < 32; ++i) if (state.buttons & (1u << i)) result.buttons.insert(i + 1);
    result.x = static_cast<uint8_t>(state.x); result.y = static_cast<uint8_t>(state.y);
    result.vertical_wheel = static_cast<uint8_t>(state.wheel); result.horizontal_wheel = static_cast<uint8_t>(state.pan);
    return result;
}
template <class Report> size_t encode(const Report& value, uint8_t* output, size_t capacity) {
    if (!output || capacity < sizeof(value)) return 0;
    std::memcpy(output, &value, sizeof(value));
    return sizeof(value);
}
}

struct WMBVirtualHID {
    std::mutex callback_lock;
    WMBStatusCallback callback = nullptr;
    void* callback_context = nullptr;
    void notify() {
        std::lock_guard<std::mutex> guard(callback_lock);
        if (callback) callback(callback_context);
    }
    std::atomic<uint32_t> status{0};
    std::atomic<bool> needs_full_report{true};
    std::atomic<unsigned> outstanding{0};
    std::atomic<int64_t> progress{0};
    // Caller owns serialization; the official service callbacks only touch status.
    WMBHIDState last{};
    bool has_last = false;
    std::atomic<bool> pointing_enabled{false};
    // Declared last so it is destroyed first: ~client() waits for a running
    // service callback while every member that callback reads is still alive.
    std::unique_ptr<service::client> client;
};

extern "C" size_t wmb_plan_pointing_motion(uint32_t buttons, int16_t x, int16_t y, int16_t wheel, int16_t pan,
                                           WMBPointingState* reports, size_t capacity) {
    const int maximum = std::max({std::abs(int(x)), std::abs(int(y)), std::abs(int(wheel)), std::abs(int(pan))});
    const size_t count = std::max(1, (maximum + 126) / 127);
    if (!reports || maximum > 1023 || capacity < count) return 0;
    auto take = [](int16_t& remaining) { const int part = std::clamp(int(remaining), -127, 127); remaining -= part; return int16_t(part); };
    for (size_t i = 0; i < count; ++i) reports[i] = {buttons, take(x), take(y), take(wheel), take(pan)};
    return count;
}
extern "C" size_t wmb_encode_pointing(const WMBPointingState* state, uint8_t* buffer, size_t capacity) {
    if (!state || std::max({std::abs(int(state->x)), std::abs(int(state->y)), std::abs(int(state->wheel)), std::abs(int(state->pan))}) > 127) return 0;
    return encode(pointing(*state), buffer, capacity);
}

extern "C" uint64_t wmb_driver_version() {
    return type_safe::get(pqrs::karabiner::driverkit::driver_version::embedded_driver_version);
}
extern "C" bool wmb_hid_element_is_neutral(IOHIDDeviceRef device, IOHIDElementRef element) {
    IOHIDValueRef value = nullptr;
    return IOHIDDeviceGetValueWithOptions(device, element, &value, kIOHIDDeviceGetValueWithoutUpdate) == kIOReturnSuccess &&
           value && IOHIDValueGetIntegerValue(value) == 0;
}
extern "C" uint64_t wmb_hid_neutral_timestamp(IOHIDDeviceRef device, IOHIDElementRef element) {
    IOHIDValueRef value = nullptr;
    if (IOHIDDeviceGetValueWithOptions(device, element, &value, kIOHIDDeviceGetValueWithoutUpdate) != kIOReturnSuccess ||
        !value || IOHIDValueGetLength(value) > 8 || IOHIDValueGetIntegerValue(value) != 0) return 0;
    return IOHIDValueGetTimeStamp(value);
}
extern "C" uint16_t wmb_client_protocol_version() {
    return type_safe::get(pqrs::karabiner::driverkit::client_protocol_version::embedded_client_protocol_version);
}
extern "C" bool wmb_validate_state(const WMBHIDState* state) {
    if (!state || state->key_count > 32 || state->consumer_count > 32 || state->top_case_count > 32 || state->vendor_count > 32 || state->desktop_count > 32) return false;
    for (size_t i = 0; i < state->key_count; ++i) {
        // Modifier usages belong exclusively in the modifier byte.
        if (state->keys[i] < 4 || state->keys[i] >= 0xe0) return false;
        for (size_t j = 0; j < i; ++j) if (state->keys[j] == state->keys[i]) return false;
    }
    for (size_t i = 0; i < state->consumer_count; ++i) {
        if (state->consumer_keys[i] == 0) return false;
        for (size_t j = 0; j < i; ++j) if (state->consumer_keys[j] == state->consumer_keys[i]) return false;
    }
    const auto valid = [](const uint16_t* keys, unsigned count) {
        for (unsigned i = 0; i < count; ++i) {
            if (!keys[i]) return false;
            for (unsigned j = 0; j < i; ++j) if (keys[i] == keys[j]) return false;
        }
        return true;
    };
    if (!valid(state->top_case_keys, state->top_case_count) || !valid(state->vendor_keys, state->vendor_count) ||
        !valid(state->desktop_keys, state->desktop_count)) return false;
    if (state->fn) for (unsigned i = 0; i < state->top_case_count; ++i) if (state->top_case_keys[i] == 3) return false;
    return true;
}
extern "C" size_t wmb_encode_keyboard(const WMBHIDState* state, uint8_t* buffer, size_t capacity) {
    return wmb_validate_state(state) ? encode(keyboard(*state), buffer, capacity) : 0;
}
extern "C" size_t wmb_encode_fn(const WMBHIDState* state, uint8_t* buffer, size_t capacity) {
    return wmb_validate_state(state) ? encode(fn(*state), buffer, capacity) : 0;
}
extern "C" size_t wmb_encode_consumer(const WMBHIDState* state, uint8_t* buffer, size_t capacity) {
    return wmb_validate_state(state) ? encode(consumer(*state), buffer, capacity) : 0;
}
extern "C" size_t wmb_encode_vendor(const WMBHIDState* state, uint8_t* buffer, size_t capacity) {
    return wmb_validate_state(state) ? encode(vendor(*state), buffer, capacity) : 0;
}
extern "C" size_t wmb_encode_desktop(const WMBHIDState* state, uint8_t* buffer, size_t capacity) {
    return wmb_validate_state(state) ? encode(desktop(*state), buffer, capacity) : 0;
}
extern "C" size_t wmb_plan_state_transition(const WMBHIDState* previous, const WMBHIDState* next, WMBHIDState* reports, size_t capacity) {
    if (!reports || !wmb_validate_state(next) || (previous && !wmb_validate_state(previous))) return 0;
    const bool rollover = previous && (previous->modifiers != next->modifiers || previous->fn != next->fn) &&
        (previous->key_count || previous->consumer_count || previous->top_case_count || previous->vendor_count || previous->desktop_count);
    if (!capacity) return 0;
    if (!rollover) { reports[0] = *next; return 1; }

    // Preserve every key which is still physically held. An intermediate
    // empty report would turn Ctrl-up, V-up into a second V-down.
    WMBHIDState common{};
    auto intersect = [](const uint16_t* oldKeys, uint8_t oldCount, const uint16_t* newKeys,
                        uint8_t newCount, uint16_t* keys, uint8_t& count) {
        for (unsigned i = 0; i < oldCount; ++i) {
            for (unsigned j = 0; j < newCount; ++j) {
                if (oldKeys[i] == newKeys[j]) { keys[count++] = oldKeys[i]; break; }
            }
        }
    };
    intersect(previous->keys, previous->key_count, next->keys, next->key_count, common.keys, common.key_count);
    intersect(previous->consumer_keys, previous->consumer_count, next->consumer_keys, next->consumer_count,
              common.consumer_keys, common.consumer_count);
    intersect(previous->top_case_keys, previous->top_case_count, next->top_case_keys, next->top_case_count,
              common.top_case_keys, common.top_case_count);
    intersect(previous->vendor_keys, previous->vendor_count, next->vendor_keys, next->vendor_count,
              common.vendor_keys, common.vendor_count);
    intersect(previous->desktop_keys, previous->desktop_count, next->desktop_keys, next->desktop_count,
              common.desktop_keys, common.desktop_count);
    const bool retained = common.key_count || common.consumer_count || common.top_case_count ||
        common.vendor_count || common.desktop_count;
    const bool removed = previous->key_count != common.key_count || previous->consumer_count != common.consumer_count ||
        previous->top_case_count != common.top_case_count || previous->vendor_count != common.vendor_count ||
        previous->desktop_count != common.desktop_count;
    const size_t count = !retained ? 3 : removed ? 2 : 1;
    if (capacity < count) return 0;
    if (removed) {
        common.modifiers = previous->modifiers; common.fn = previous->fn;
        reports[0] = common;
    }
    if (!retained) {
        // Release only outgoing modifiers before pressing the incoming ones.
        reports[1] = {};
        reports[1].modifiers = previous->modifiers & next->modifiers;
        reports[1].fn = previous->fn && next->fn;
    }
    reports[count - 1] = *next;
    return count;
}
extern "C" WMBVirtualHID* wmb_virtual_hid_create() {
    if (geteuid() != 0) return nullptr;
    std::lock_guard<std::mutex> guard(lifecycle);
    if (occupied) return nullptr;
    occupied = true;
    std::unique_ptr<WMBVirtualHID> result;
    try {
        pqrs::dispatcher::extra::initialize_shared_dispatcher();
        result = std::make_unique<WMBVirtualHID>();
        auto* state = result.get();
        state->client = std::make_unique<service::client>();
        // libc++ nulls unique_ptr storage before running ~client(); a callback
        // still executing during teardown must not reload state->client.
        auto* service_client = state->client.get();
        state->client->output_request_completed.connect([state] {
            state->outstanding.fetch_sub(1);
            state->progress.store(now_ns());
        });
        state->client->connected.connect([state, service_client] {
            state->needs_full_report.store(true);
            state->status.fetch_and(~WMB_CONNECTION_FAULT);
            service::virtual_hid_keyboard_parameters parameters;
            parameters.set_country_code(pqrs::hid::country_code::us);
            service_client->async_virtual_hid_keyboard_initialize(parameters);
            if (state->pointing_enabled) service_client->async_virtual_hid_pointing_initialize();
        });
        state->client->driver_connected.connect([state](bool ready) {
            if (ready) state->status.fetch_or(WMB_DRIVER_CONNECTED);
            else state->status.fetch_and(~(WMB_DRIVER_CONNECTED | WMB_KEYBOARD_READY | WMB_POINTING_READY));
            state->notify();
        });
        state->client->virtual_hid_keyboard_ready.connect([state](bool ready) {
            if (ready) state->status.fetch_or(WMB_KEYBOARD_READY);
            else {
                state->status.fetch_and(~WMB_KEYBOARD_READY);
                state->needs_full_report.store(true);
            }
            state->notify();
        });
        state->client->driver_version_mismatched.connect([state](bool mismatch) {
            if (mismatch) state->status.fetch_or(WMB_DRIVER_MISMATCH);
            else state->status.fetch_and(~WMB_DRIVER_MISMATCH);
            state->notify();
        });
        state->client->virtual_hid_pointing_ready.connect([state](bool ready) {
            if (ready) state->status.fetch_or(WMB_POINTING_READY);
            else state->status.fetch_and(~WMB_POINTING_READY);
            state->notify();
        });
        auto fault = [state] {
            state->status.store(WMB_CONNECTION_FAULT);
            state->needs_full_report.store(true);
            state->notify();
        };
        state->client->closed.connect(fault);
        state->client->connect_failed.connect([fault](auto&&) { fault(); });
        state->client->error_occurred.connect([fault](auto&&) { fault(); });
        state->client->warning_reported.connect([fault](auto&&) { fault(); });
        state->client->async_start();
        return result.release();
    } catch (...) {
        result.reset();
        pqrs::dispatcher::extra::terminate_shared_dispatcher();
        occupied = false;
        return nullptr;
    }
}
extern "C" bool wmb_output_stalled(uint32_t outstanding, int64_t last_progress_ns, int64_t now_ns) {
    return outstanding > 0 && now_ns - last_progress_ns > 500000000;
}
extern "C" uint32_t wmb_virtual_hid_status(const WMBVirtualHID* client) {
    if (!client) return WMB_CONNECTION_FAULT;
    // Never keep a physical keyboard seized while output service replies are stalled.
    if (wmb_output_stalled(client->outstanding.load(), client->progress.load(), now_ns())) return WMB_CONNECTION_FAULT;
    return client->status.load();
}
extern "C" uint32_t wmb_virtual_hid_outstanding(const WMBVirtualHID* client) {
    return client ? client->outstanding.load() : 0;
}
extern "C" void wmb_virtual_hid_enable_pointing(WMBVirtualHID* client) {
    if (!client || client->pointing_enabled.exchange(true)) return;
    try { client->client->async_virtual_hid_pointing_initialize(); }
    catch (...) { client->status.store(WMB_CONNECTION_FAULT); }
}
extern "C" bool wmb_virtual_hid_post_pointing(WMBVirtualHID* client, uint32_t buttons, int16_t x, int16_t y, int16_t wheel, int16_t pan) {
    if (!client) return false;
    const auto status = wmb_virtual_hid_status(client);
    if (!(status & WMB_POINTING_READY) || (status & (WMB_DRIVER_MISMATCH | WMB_CONNECTION_FAULT))) return false;
    WMBPointingState sequence[9];
    const auto count = wmb_plan_pointing_motion(buttons, x, y, wheel, pan, sequence, 9);
    if (!count || client->outstanding.load() + count > 256) return false;
    try {
        for (size_t i = 0; i < count; ++i) {
            if (client->outstanding.fetch_add(1) == 0) client->progress.store(now_ns());
            client->client->async_post_report(pointing(sequence[i]));
        }
        return true;
    } catch (...) { client->status.store(WMB_CONNECTION_FAULT); return false; }
}
extern "C" bool wmb_virtual_hid_post(WMBVirtualHID* client, const WMBHIDState* state) {
    if (!client || !wmb_validate_state(state)) return false;
    const auto status = wmb_virtual_hid_status(client);
    if (!(status & WMB_KEYBOARD_READY) || (status & (WMB_DRIVER_MISMATCH | WMB_CONNECTION_FAULT))) return false;
    try {
        if (client->needs_full_report.exchange(false)) client->has_last = false;
        // One reservation per changed report, decremented only on an official service reply.
        auto post = [client](const auto& report) {
            if (client->outstanding.load() >= 256) throw std::runtime_error("output backlog");
            if (client->outstanding.fetch_add(1) == 0) client->progress.store(now_ns());
            client->client->async_post_report(report);
        };
        WMBHIDState sequence[3];
        const size_t count = wmb_plan_state_transition(client->has_last ? &client->last : nullptr, state, sequence, 3);
        if (!count) return false;
        for (size_t index = 0; index < count; ++index) {
            const auto& next = sequence[index];
            if (!client->has_last || fn(client->last) != fn(next)) post(fn(next));
            if (!client->has_last || keyboard(client->last) != keyboard(next)) post(keyboard(next));
            if (!client->has_last || consumer(client->last) != consumer(next)) post(consumer(next));
            if (!client->has_last || vendor(client->last) != vendor(next)) post(vendor(next));
            if (!client->has_last || desktop(client->last) != desktop(next)) post(desktop(next));
            client->last = next; client->has_last = true;
        }
        return true; // Enqueued, not a driver delivery acknowledgement.
    } catch (...) { client->status.store(WMB_CONNECTION_FAULT); return false; }
}
extern "C" void wmb_virtual_hid_reset(WMBVirtualHID* client) {
    if (!client) return;
    try {
        client->client->async_virtual_hid_keyboard_reset();
        if (client->pointing_enabled) client->client->async_virtual_hid_pointing_reset();
        client->has_last = false;
    } catch (...) { client->status.store(WMB_CONNECTION_FAULT); }
}
extern "C" void wmb_virtual_hid_set_status_callback(WMBVirtualHID* client, WMBStatusCallback callback, void* context) {
    if (!client) return;
    std::lock_guard<std::mutex> guard(client->callback_lock);
    client->callback = callback; client->callback_context = context;
}
extern "C" void wmb_virtual_hid_destroy(WMBVirtualHID* client) {
    if (!client) return;
    std::lock_guard<std::mutex> guard(lifecycle);
    wmb_virtual_hid_reset(client);
    // Called on the bounded teardown worker, never the capture RunLoop.
    delete client;
    pqrs::dispatcher::extra::terminate_shared_dispatcher();
    occupied = false;
}
