// betterdriving-radar.asi — Read-only GTA VI 1.0.2.1 vehicle radar plugin for VISE.
// Reads the live vehicle pool safely via ReadProcessMemory (never calls broken
// sphere/closest-vehicle natives, never writes game memory, zero hooks), queries
// live NPC turn-signal indicators via VISE's fault-isolated native bridge, and
// emits compact JSON snapshots on the VISE host event bus ("betterdriving:radar").

#include "include/vise.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <unordered_map>
#include <vector>

namespace {

// Verified GTA VI 1.0.2.1 offsets (corroborated by ViceX, GotTwoApples, FasterMP).
constexpr std::uint32_t kVehiclePoolRva = 0xABBE8C8u;
constexpr std::uint32_t kCurrentVehicleRva = 0xAB760C8u;
constexpr std::uint32_t kScriptHandleRva = 0x2A6520u;
constexpr std::uint8_t kScriptHandlePrologue[16] = {
    0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x38, 0xC5, 0xF8, 0x57, 0xC0, 0x48, 0x89, 0xD6};

constexpr std::uint32_t kEntityRightOff = 0x40u;
constexpr std::uint32_t kEntityForwardOff = 0x50u;
constexpr std::uint32_t kEntityPositionOff = 0x70u;
constexpr std::uint32_t kEntityIdOff = 0x9Cu;

// Verified GTA VI 1.0.2.1 VEHICLE::_GET_LIGHTS_STATE hash & indicator channel hashes.
constexpr std::uint64_t kGetLightsStateNative = 0x67AB7A0838693A63ull;
constexpr std::uint32_t kLightIndicatorLeft = 0xE91D4563u;
constexpr std::uint32_t kLightIndicatorRight = 0xF9C8D7FCu;

// Verified GTA VI 1.0.2.1 vehicle dimension natives (used to compute real bumper-to-bumper gaps).
constexpr std::uint64_t kGetEntityModelNative = 0x6DEF2C9A2589560Cull;
constexpr std::uint64_t kGetModelDimensionsNative = 0x2FAB58182347222Aull;
constexpr std::uint64_t kGetEntityLocalBBoxNative = 0x5BEB396E809C3855ull;

constexpr float kDefaultHalfLenM = 2.4f;
constexpr float kDefaultHalfWidM = 1.0f;
constexpr int kMaxDimLookupsPerScan = 4;

constexpr double kEmitIntervalSec = 0.10;  // 10 Hz while in a vehicle
constexpr double kLogIntervalSec = 3.00;   // Heartbeat in vise.log
constexpr float kMaxRadiusM = 205.0f;
constexpr float kMaxDzBaseM = 4.5f;   // Strict vertical filter near our car (ignores overpasses right above/below)
constexpr float kMaxDzSlope = 0.14f;  // Grows beyond 15 m so hills/slopes & tall trucks stay visible
constexpr float kMaxDzCapM = 22.0f;
constexpr float kFar = 999.0f;

// Tightened local lane corridor geometry (meters, relative to our car center):
//   * Own lane: ~2.9 m wide (+/-1.45 m) so curves don't grab adjacent-lane cars.
//   * Side lanes: 1.55 m .. 4.85 m so highway medians don't grab opposite carriageway traffic.
constexpr float kMyLaneHalfW = 1.45f;
constexpr float kBehindHalfW = 2.85f;
constexpr float kSideInnerW = 1.55f;
constexpr float kSideOuterW = 4.85f;

constexpr std::size_t kMinHostSize = offsetof(vise_host_api_v1, emit_event) + sizeof(void*);

using ScriptHandleFn = void (*)(void* entity, std::uint64_t out[2], int kind);

inline vise_str_view_t sv(const char* s) noexcept {
    return vise_str_view_t{s, s ? std::strlen(s) : 0u};
}

inline void log_msg(const vise_host_api_v1* host, vise_log_level_t lvl, const char* msg) noexcept {
    if (host && host->log) {
        host->log(host->ctx, lvl, sv(msg));
    }
}

inline bool read_mem(std::uintptr_t addr, void* out, std::size_t len) noexcept {
    if (addr < 0x10000u || len == 0) {
        return false;
    }
    SIZE_T got = 0;
    return ::ReadProcessMemory(::GetCurrentProcess(), reinterpret_cast<LPCVOID>(addr), out, len, &got) != FALSE &&
           got == len;
}

template <typename T>
inline bool read_val(std::uintptr_t addr, T& out) noexcept {
    return read_mem(addr, &out, sizeof(T));
}

inline bool finite3(const float v[3], float limit) noexcept {
    for (int i = 0; i < 3; ++i) {
        if (!std::isfinite(v[i]) || std::fabs(v[i]) > limit) {
            return false;
        }
    }
    return true;
}

inline bool unpack_position(std::uintptr_t entity, float out[3]) noexcept {
    std::uint32_t raw[4] = {};
    if (!read_mem(entity + kEntityPositionOff, raw, sizeof(raw))) {
        return false;
    }
    float f[3] = {};
    std::memcpy(f, raw, sizeof(f));
    const auto cell_x = static_cast<std::int16_t>(raw[3] & 0xFFFFu);
    const auto cell_y = static_cast<std::int16_t>(raw[3] >> 16);
    out[0] = f[0] + static_cast<float>(cell_x) * 32.0f;
    out[1] = f[1] + static_cast<float>(cell_y) * 32.0f;
    out[2] = f[2];
    return finite3(out, 80000.0f);
}

inline bool read_basis_2d(std::uintptr_t entity, float right2[2], float fwd2[2]) noexcept {
    float r[3] = {};
    float f[3] = {};
    if (!read_mem(entity + kEntityRightOff, r, sizeof(r)) || !read_mem(entity + kEntityForwardOff, f, sizeof(f))) {
        return false;
    }
    if (!finite3(r, 2.0f) || !finite3(f, 2.0f)) {
        return false;
    }
    const float rl = std::sqrt(r[0] * r[0] + r[1] * r[1]);
    const float fl = std::sqrt(f[0] * f[0] + f[1] * f[1]);
    if (rl < 0.05f || fl < 0.05f) {
        return false;
    }
    right2[0] = r[0] / rl;
    right2[1] = r[1] / rl;
    fwd2[0] = f[0] / fl;
    fwd2[1] = f[1] / fl;
    return true;
}

inline bool read_fwd_2d(std::uintptr_t entity, float fwd2[2]) noexcept {
    float f[3] = {};
    if (!read_mem(entity + kEntityForwardOff, f, sizeof(f)) || !finite3(f, 2.0f)) {
        return false;
    }
    const float fl = std::sqrt(f[0] * f[0] + f[1] * f[1]);
    if (fl < 0.05f) {
        return false;
    }
    fwd2[0] = f[0] / fl;
    fwd2[1] = f[1] / fl;
    return true;
}

inline bool slot_used(std::uint32_t flag, std::uint32_t mask) noexcept {
    return mask != 0u ? (flag & mask) == mask : flag != 0u;
}

struct PoolInfo {
    std::uintptr_t storage = 0;
    std::uintptr_t flags = 0;
    std::uint32_t size = 0;
    std::uint32_t count = 0;
    std::uint32_t mask = 0;
};

bool read_pool(std::uintptr_t base, std::uint32_t rva, PoolInfo& out) noexcept {
    std::uintptr_t at = 0;
    if (!read_val(base + rva, at) || at < 0x10000u) {
        return false;
    }
    std::uint8_t head[0x34] = {};
    if (!read_mem(at, head, sizeof(head))) {
        return false;
    }
    std::memcpy(&out.storage, head + 0x00, 8);
    std::memcpy(&out.size, head + 0x08, 4);
    std::memcpy(&out.count, head + 0x0C, 4);
    std::memcpy(&out.flags, head + 0x28, 8);
    std::memcpy(&out.mask, head + 0x30, 4);
    return out.storage >= 0x10000u && out.flags >= 0x10000u && out.size >= 64u && out.size <= 32768u &&
           out.count > 0u && out.count <= 32768u;
}

struct TrackedVeh {
    std::uint32_t id = 0;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float speed = -1.0f;
    std::uint32_t samples = 0;
    std::uint64_t stamp = 0;
};

struct VehDims {
    float half_len = kDefaultHalfLenM;
    float half_wid = kDefaultHalfWidM;
    bool real = false;
    std::uint64_t stamp = 0;
};

struct State {
    const vise_host_api_v1* host = nullptr;
    vise_handle_t tick_handle{};
    std::uintptr_t base = 0;
    ScriptHandleFn script_handle_fn = nullptr;
    bool has_natives = false;
    bool ready = false;
    bool logged_bad_build = false;
    bool logged_in_veh = false;
    bool dims_ok = false;
    int dims_logged = 0;
    int dims_fails = 0;
    double emit_acc = 0.0;
    double log_acc = 0.0;
    std::uint64_t frame_stamp = 0;
    std::unordered_map<std::uint32_t, TrackedVeh> prev;
    std::unordered_map<std::uint32_t, VehDims> ent_dims;
    std::unordered_map<std::uint64_t, VehDims> model_dims;
    std::vector<std::uint32_t> flags_buf;
};

State g_state{};

bool resolve_game_image(const vise_host_api_v1* host, std::uintptr_t& out_base) noexcept {
    if (!host || !host->target_image) {
        return false;
    }
    vise_target_image_info_v1 img{};
    img.size = sizeof(img);
    if (host->target_image(host->ctx, &img) != VISE_OK || img.base_address < 0x10000u) {
        return false;
    }
    if (img.build.data && img.build.len > 0) {
        if (img.build.len != 7 || std::memcmp(img.build.data, "1.0.2.1", 7) != 0) {
            if (!g_state.logged_bad_build) {
                g_state.logged_bad_build = true;
                log_msg(host, VISE_LOG_WARN, "betterdriving-radar: unsupported game build (expected 1.0.2.1); idle");
            }
            return false;
        }
    }
    out_base = static_cast<std::uintptr_t>(img.base_address);

    // Verify ScriptHandle prologue bytes before ever calling it for NPC indicator lookup.
    std::uint8_t got[sizeof(kScriptHandlePrologue)] = {};
    if (read_mem(out_base + kScriptHandleRva, got, sizeof(got)) &&
        std::memcmp(got, kScriptHandlePrologue, sizeof(got)) == 0) {
        g_state.script_handle_fn = reinterpret_cast<ScriptHandleFn>(out_base + kScriptHandleRva);
    } else {
        g_state.script_handle_fn = nullptr;
    }

    int32_t nat_cap = 0;
    g_state.has_natives = host->invoke_native != nullptr && host->query_capability != nullptr &&
                          host->query_capability(host->ctx, sv("natives"), &nat_cap) == VISE_OK && nat_cap != 0;
    return true;
}

// Queries an NPC vehicle's live turn signals via VISE's fault-isolated native bridge.
// Returns: 1 = left blinker on, -1 = right blinker on, 0 = off/unknown.
int read_npc_blinker(std::uintptr_t ent) noexcept {
    if (!g_state.host || !g_state.has_natives || !g_state.script_handle_fn || ent < 0x10000u) {
        return 0;
    }
    std::uint64_t handle[2] = {0u, 0u};
    g_state.script_handle_fn(reinterpret_cast<void*>(ent), handle, 2);
    if (handle[0] == 0u && handle[1] == 0u) {
        return 0;
    }
    auto query_channel = [&](std::uint32_t light_hash) noexcept -> bool {
        vise_native_ctx_v1 ctx{};
        ctx.size = sizeof(ctx);
        ctx.arg_count = 3u;
        ctx.args[0] = handle[0];
        ctx.args[1] = handle[1];
        ctx.args[2] = static_cast<std::uint64_t>(light_hash);
        if (g_state.host->invoke_native(g_state.host->ctx, kGetLightsStateNative, &ctx) != VISE_OK) {
            return false;
        }
        return ctx.return_count >= 1u && (ctx.returns[0] & 0xFFu) != 0u;
    };
    const bool left_on = query_channel(kLightIndicatorLeft);
    const bool right_on = query_channel(kLightIndicatorRight);
    if (left_on && !right_on) {
        return 1;
    }
    if (right_on && !left_on) {
        return -1;
    }
    return 0;
}

bool valid_dims(const float mn[3], const float mx[3], float& out_hl, float& out_hw) noexcept {
    const float w = mx[0] - mn[0];
    const float l = mx[1] - mn[1];
    const float h = mx[2] - mn[2];
    if (!std::isfinite(w) || !std::isfinite(l) || !std::isfinite(h)) {
        return false;
    }
    if (w < 0.3f || w > 12.0f || l < 0.5f || l > 35.0f || h < 0.3f || h > 20.0f) {
        return false;
    }
    out_hw = std::clamp(std::max(std::fabs(mn[0]), std::fabs(mx[0])), 0.35f, 4.5f);
    out_hl = std::clamp(std::max(std::fabs(mn[1]), std::fabs(mx[1])), 0.6f, 16.0f);
    return true;
}

// Resolves a vehicle's real length & width (half-extents), cached by entity ID and 64-bit model hash.
// Uses MISC::GET_MODEL_DIMENSIONS first, falling back to ENTITY::_GET_ENTITY_LOCAL_BOUNDING_BOX.
VehDims get_vehicle_dims(std::uint32_t eid, std::uintptr_t ent, int& lookups_left) noexcept {
    auto it = g_state.ent_dims.find(eid);
    if (it != g_state.ent_dims.end()) {
        it->second.stamp = g_state.frame_stamp;
        return it->second;
    }
    VehDims fallback{kDefaultHalfLenM, kDefaultHalfWidM, false, g_state.frame_stamp};
    if (!g_state.host || !g_state.has_natives || !g_state.script_handle_fn || ent < 0x10000u ||
        lookups_left <= 0 || g_state.dims_fails >= 12) {
        return fallback;
    }
    --lookups_left;

    std::uint64_t handle[2] = {0u, 0u};
    g_state.script_handle_fn(reinterpret_cast<void*>(ent), handle, 2);
    if (handle[0] == 0u && handle[1] == 0u) {
        return fallback;
    }

    // 1. Try ENTITY::GET_ENTITY_MODEL + cached MISC::GET_MODEL_DIMENSIONS.
    std::uint64_t model_hash = 0u;
    {
        vise_native_ctx_v1 mctx{};
        mctx.size = sizeof(mctx);
        mctx.arg_count = 2u;
        mctx.args[0] = handle[0];
        mctx.args[1] = handle[1];
        if (g_state.host->invoke_native(g_state.host->ctx, kGetEntityModelNative, &mctx) == VISE_OK &&
            mctx.return_count >= 1u) {
            model_hash = mctx.returns[0];
        }
    }
    if (model_hash != 0u) {
        auto mit = g_state.model_dims.find(model_hash);
        if (mit != g_state.model_dims.end()) {
            VehDims d = mit->second;
            d.stamp = g_state.frame_stamp;
            g_state.ent_dims[eid] = d;
            return d;
        }
    }

    float hl = 0.0f;
    float hw = 0.0f;
    bool got = false;
    const char* src = "none";

    if (model_hash != 0u) {
        alignas(16) float mn[8] = {};
        alignas(16) float mx[8] = {};
        vise_native_ctx_v1 dctx{};
        dctx.size = sizeof(dctx);
        dctx.arg_count = 3u;
        dctx.args[0] = model_hash;
        dctx.args[1] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mn));
        dctx.args[2] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mx));
        if (g_state.host->invoke_native(g_state.host->ctx, kGetModelDimensionsNative, &dctx) == VISE_OK &&
            valid_dims(mn, mx, hl, hw)) {
            got = true;
            src = "model";
        }
    }

    // 2. Fallback: ENTITY::_GET_ENTITY_LOCAL_BOUNDING_BOX(handle, &min, &max).
    if (!got) {
        alignas(16) float mn[8] = {};
        alignas(16) float mx[8] = {};
        vise_native_ctx_v1 bctx{};
        bctx.size = sizeof(bctx);
        bctx.arg_count = 4u;
        bctx.args[0] = handle[0];
        bctx.args[1] = handle[1];
        bctx.args[2] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mn));
        bctx.args[3] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mx));
        if (g_state.host->invoke_native(g_state.host->ctx, kGetEntityLocalBBoxNative, &bctx) == VISE_OK &&
            valid_dims(mn, mx, hl, hw)) {
            got = true;
            src = "bbox";
        }
    }

    if (got) {
        g_state.dims_ok = true;
        g_state.dims_fails = 0;
        VehDims d{hl, hw, true, g_state.frame_stamp};
        g_state.ent_dims[eid] = d;
        if (model_hash != 0u) {
            g_state.model_dims[model_hash] = d;
        }
        if (g_state.dims_logged < 6) {
            ++g_state.dims_logged;
            char buf[160] = {};
            std::snprintf(buf, sizeof(buf),
                          "betterdriving-radar: dims (%s) id=%u -> %.1fm x %.1fm",
                          src, eid, static_cast<double>(hl * 2.0f), static_cast<double>(hw * 2.0f));
            log_msg(g_state.host, VISE_LOG_INFO, buf);
        }
        return d;
    }

    ++g_state.dims_fails;
    g_state.ent_dims[eid] = fallback;
    return fallback;
}

// Returns speed in m/s once at least 2 position samples exist, or -1.0f on the very first
// frame a vehicle enters radar range (so newly-spotted highway cars never read as 0 km/h).
float update_speed(std::uint32_t id, const float pos[3], float dt) noexcept {
    auto it = g_state.prev.find(id);
    if (it == g_state.prev.end() || it->second.id != id || dt < 0.01f || dt > 1.0f) {
        g_state.prev[id] = TrackedVeh{id, pos[0], pos[1], pos[2], -1.0f, 1u, g_state.frame_stamp};
        return -1.0f;
    }
    const float dx = pos[0] - it->second.x;
    const float dy = pos[1] - it->second.y;
    const float dz = pos[2] - it->second.z;
    const float raw_spd = std::sqrt(dx * dx + dy * dy + dz * dz) / dt;
    float next_spd = it->second.speed;
    if (std::isfinite(raw_spd) && raw_spd >= 0.0f && raw_spd <= 140.0f) {
        if (it->second.samples < 2u || next_spd < 0.0f) {
            next_spd = raw_spd;
        } else {
            next_spd = it->second.speed * 0.45f + raw_spd * 0.55f;
        }
    }
    it->second.x = pos[0];
    it->second.y = pos[1];
    it->second.z = pos[2];
    it->second.speed = next_spd;
    it->second.samples = std::min<std::uint32_t>(it->second.samples + 1u, 100u);
    it->second.stamp = g_state.frame_stamp;
    return next_spd;
}

struct RadarSnapshot {
    int count = 0;
    float my_speed = 0.0f;
    float my_len = kDefaultHalfLenM * 2.0f;
    float my_wid = kDefaultHalfWidM * 2.0f;
    int dims_ok = 0;

    std::uintptr_t ahead_ent = 0;
    float ahead_dist = kFar;
    float ahead_gap = kFar;  // real bumper-to-bumper gap ahead
    float ahead_len = kDefaultHalfLenM * 2.0f;
    float ahead_wid = kDefaultHalfWidM * 2.0f;
    float ahead_speed = -1.0f;
    int ahead_dir = 0;  // 1=same, -1=oncoming, 0=cross/none
    int ahead_blinker = 0;  // 1=left, -1=right, 0=off

    float behind_dist = kFar;
    float behind_gap = kFar;  // real bumper-to-bumper gap behind

    std::uintptr_t left_ent = 0;
    float left_ent_dist = kFar;
    float left_ent_speed = -1.0f;
    int left_side_blocked = 0;
    int left_blinker = 0;  // -1 = signaling right (merging into our lane!)
    float left_oncoming_dist = kFar;
    float left_oncoming_gap = kFar;
    float left_oncoming_speed = -1.0f;
    int left_cross = 0;
    float left_ahead_dist = kFar;
    float left_ahead_gap = kFar;
    float left_ahead_speed = -1.0f;

    std::uintptr_t right_ent = 0;
    float right_ent_dist = kFar;
    float right_ent_speed = -1.0f;
    int right_side_blocked = 0;
    int right_blinker = 0;  // +1 = signaling left (merging into our lane!)
    float right_oncoming_dist = kFar;
    float right_oncoming_gap = kFar;
    float right_oncoming_speed = -1.0f;
    int right_cross = 0;
    float right_ahead_dist = kFar;
    float right_ahead_gap = kFar;
    float right_ahead_speed = -1.0f;
};

void scan_vehicles(double dt) noexcept {
    if (!g_state.ready) {
        if (!resolve_game_image(g_state.host, g_state.base)) {
            return;
        }
        g_state.ready = true;
        char buf[192] = {};
        std::snprintf(buf, sizeof(buf),
                      "betterdriving-radar: ready (build 1.0.2.1, base=0x%llX, npc_blinkers=%s)",
                      static_cast<unsigned long long>(g_state.base),
                      (g_state.script_handle_fn && g_state.has_natives) ? "yes" : "no");
        log_msg(g_state.host, VISE_LOG_INFO, buf);
    }

    std::uintptr_t my_veh = 0;
    if (!read_val(g_state.base + kCurrentVehicleRva, my_veh) || my_veh < 0x10000u) {
        if (g_state.logged_in_veh) {
            g_state.logged_in_veh = false;
            g_state.prev.clear();
            g_state.ent_dims.clear();
        }
        return;
    }

    PoolInfo pool{};
    if (!read_pool(g_state.base, kVehiclePoolRva, pool)) {
        return;
    }
    if (my_veh < pool.storage) {
        return;
    }
    const std::uintptr_t my_off = my_veh - pool.storage;
    if ((my_off % pool.size) != 0 || (my_off / pool.size) >= pool.count) {
        return;
    }

    std::uintptr_t my_vt = 0;
    float my_pos[3] = {};
    float my_right[2] = {};
    float my_fwd[2] = {};
    std::uint32_t my_id = 0;
    if (!read_val(my_veh, my_vt) || my_vt < 0x10000u || !unpack_position(my_veh, my_pos) ||
        !read_basis_2d(my_veh, my_right, my_fwd) || !read_val(my_veh + kEntityIdOff, my_id)) {
        return;
    }

    if (!g_state.logged_in_veh) {
        g_state.logged_in_veh = true;
        char buf[160] = {};
        std::snprintf(buf, sizeof(buf), "betterdriving-radar: tracking active (pool count=%u size=%u)", pool.count,
                      pool.size);
        log_msg(g_state.host, VISE_LOG_INFO, buf);
    }

    g_state.flags_buf.resize(pool.count);
    if (!read_mem(pool.flags, g_state.flags_buf.data(), static_cast<std::size_t>(pool.count) * 4u)) {
        return;
    }

    ++g_state.frame_stamp;
    const float fdt = static_cast<float>(dt);
    int dim_lookups_left = kMaxDimLookupsPerScan;
    RadarSnapshot snap{};
    const float my_spd_raw = update_speed(my_id, my_pos, fdt);
    snap.my_speed = my_spd_raw >= 0.0f ? my_spd_raw : 0.0f;
    const VehDims my_dims = get_vehicle_dims(my_id, my_veh, dim_lookups_left);
    snap.my_len = my_dims.half_len * 2.0f;
    snap.my_wid = my_dims.half_wid * 2.0f;
    snap.dims_ok = g_state.dims_ok ? 1 : 0;

    const float max_r2 = kMaxRadiusM * kMaxRadiusM;
    for (std::uint32_t i = 0; i < pool.count; ++i) {
        if (!slot_used(g_state.flags_buf[i], pool.mask)) {
            continue;
        }
        const std::uintptr_t ent = pool.storage + static_cast<std::uintptr_t>(i) * pool.size;
        if (ent == my_veh) {
            continue;
        }
        std::uintptr_t vt = 0;
        if (!read_val(ent, vt) || vt < 0x10000u) {
            continue;
        }
        float pos[3] = {};
        if (!unpack_position(ent, pos)) {
            continue;
        }
        const float dx = pos[0] - my_pos[0];
        const float dy = pos[1] - my_pos[1];
        const float dz = pos[2] - my_pos[2];
        const float d2 = dx * dx + dy * dy;
        if (d2 > max_r2 || d2 < 0.25f) {
            continue;
        }
        // Project into our car's 2D frame: +fwd ahead, +lat right, -lat left.
        const float fwd = dx * my_fwd[0] + dy * my_fwd[1];
        const float lat = dx * my_right[0] + dy * my_right[1];
        // Slope-aware vertical tolerance: strict close by (bridges/overpasses), wider down/up hills.
        const float max_dz = std::clamp(kMaxDzBaseM + std::max(0.0f, std::fabs(fwd) - 15.0f) * kMaxDzSlope,
                                        kMaxDzBaseM, kMaxDzCapM);
        if (std::fabs(dz) > max_dz) {
            continue;
        }
        std::uint32_t eid = 0;
        if (!read_val(ent + kEntityIdOff, eid) || eid == 0u) {
            continue;
        }

        const float spd = update_speed(eid, pos, fdt);

        float other_fwd[2] = {};
        int dir = 0;
        float dot_f = 1.0f;
        float dot_r = 0.0f;
        if (read_fwd_2d(ent, other_fwd)) {
            const float dot = other_fwd[0] * my_fwd[0] + other_fwd[1] * my_fwd[1];
            dot_f = std::fabs(dot);
            dot_r = std::fabs(other_fwd[0] * my_right[0] + other_fwd[1] * my_right[1]);
            if (dot >= 0.35f) {
                dir = 1;
            } else if (dot <= -0.35f) {
                dir = -1;
            }
        }
        ++snap.count;

        // Only look up real dimensions for vehicles near our longitudinal/lateral corridor.
        VehDims o_dims{kDefaultHalfLenM, kDefaultHalfWidM, false, g_state.frame_stamp};
        if (std::fabs(lat) <= 6.0f && fwd >= -20.0f && fwd <= 200.0f) {
            o_dims = get_vehicle_dims(eid, ent, dim_lookups_left);
        }
        // Oriented bounding box projection onto our forward and lateral axes.
        const float o_hl_proj = o_dims.half_len * dot_f + o_dims.half_wid * dot_r;
        const float o_hw_proj = o_dims.half_wid * dot_f + o_dims.half_len * dot_r;
        const float my_lane_w = (dir != 0)
            ? std::clamp(my_dims.half_wid + std::min(o_hw_proj, 1.85f) - 0.55f, kMyLaneHalfW, 2.15f)
            : kMyLaneHalfW;
        const float rear_gap = std::max(0.0f, -fwd - my_dims.half_len - o_hl_proj);
        const float front_gap = std::max(0.0f, fwd - my_dims.half_len - o_hl_proj);

        // Our own lane ahead (widens slightly for wide trucks/buses while avoiding adjacent cars).
        if (std::fabs(lat) <= my_lane_w && fwd >= 2.0f && fwd <= 75.0f) {
            if (front_gap < snap.ahead_gap) {
                snap.ahead_ent = ent;
                snap.ahead_dist = fwd;
                snap.ahead_gap = front_gap;
                snap.ahead_len = o_dims.half_len * 2.0f;
                snap.ahead_wid = o_dims.half_wid * 2.0f;
                snap.ahead_speed = spd;
                snap.ahead_dir = dir;
            }
        }

        // Directly behind (blocks auto-reverse using real bumper-to-bumper gap).
        if (std::fabs(lat) <= std::max(kBehindHalfW, my_dims.half_wid + o_dims.half_wid) && fwd <= -1.2f && rear_gap <= 14.0f) {
            if (rear_gap < snap.behind_gap) {
                snap.behind_dist = -fwd;
                snap.behind_gap = rear_gap;
            }
        }

        // Adjacent left lane (starts just outside our lane boundary, includes vehicle length overlap).
        if (lat >= -kSideOuterW && lat <= -kSideInnerW) {
            if ((fwd + o_hl_proj) >= -(my_dims.half_len + 4.0f) && (fwd - o_hl_proj) <= (my_dims.half_len + 18.0f)) {
                snap.left_side_blocked = 1;
            }
            if (dir == 1 && fwd >= -6.0f && fwd <= 48.0f) {
                const float ad = std::fabs(fwd);
                if (ad < snap.left_ent_dist) {
                    snap.left_ent_dist = ad;
                    snap.left_ent = ent;
                    snap.left_ent_speed = spd;
                }
            }
            if (dir == -1 && fwd >= 0.0f && fwd <= 200.0f) {
                if (front_gap < snap.left_oncoming_gap) {
                    snap.left_oncoming_dist = fwd;
                    snap.left_oncoming_gap = front_gap;
                    snap.left_oncoming_speed = spd;
                }
            } else if (dir == 0 && fwd >= -4.0f && fwd <= 35.0f) {
                snap.left_cross = 1;
            } else if (dir == 1 && (fwd - o_hl_proj) > (my_dims.half_len + 18.0f) && fwd <= 64.0f) {
                if (front_gap < snap.left_ahead_gap) {
                    snap.left_ahead_dist = fwd;
                    snap.left_ahead_gap = front_gap;
                    snap.left_ahead_speed = spd;
                }
            }
        }

        // Adjacent right lane.
        if (lat >= kSideInnerW && lat <= kSideOuterW) {
            if ((fwd + o_hl_proj) >= -(my_dims.half_len + 4.0f) && (fwd - o_hl_proj) <= (my_dims.half_len + 18.0f)) {
                snap.right_side_blocked = 1;
            }
            if (dir == 1 && fwd >= -6.0f && fwd <= 48.0f) {
                const float ad = std::fabs(fwd);
                if (ad < snap.right_ent_dist) {
                    snap.right_ent_dist = ad;
                    snap.right_ent = ent;
                    snap.right_ent_speed = spd;
                }
            }
            if (dir == -1 && fwd >= 0.0f && fwd <= 200.0f) {
                if (front_gap < snap.right_oncoming_gap) {
                    snap.right_oncoming_dist = fwd;
                    snap.right_oncoming_gap = front_gap;
                    snap.right_oncoming_speed = spd;
                }
            } else if (dir == 0 && fwd >= -4.0f && fwd <= 35.0f) {
                snap.right_cross = 1;
            } else if (dir == 1 && (fwd - o_hl_proj) > (my_dims.half_len + 18.0f) && fwd <= 64.0f) {
                if (front_gap < snap.right_ahead_gap) {
                    snap.right_ahead_dist = fwd;
                    snap.right_ahead_gap = front_gap;
                    snap.right_ahead_speed = spd;
                }
            }
        }
    }

    // Query live NPC turn signals ONLY for the up to 3 relevant nearby vehicles.
    if (snap.ahead_ent != 0u && snap.ahead_dir == 1) {
        snap.ahead_blinker = read_npc_blinker(snap.ahead_ent);
    }
    if (snap.left_ent != 0u) {
        snap.left_blinker = read_npc_blinker(snap.left_ent);
    }
    if (snap.right_ent != 0u) {
        snap.right_blinker = read_npc_blinker(snap.right_ent);
    }

    // Prune stale velocity and per-entity dimension entries periodically.
    if ((g_state.frame_stamp % 30u) == 0u) {
        for (auto it = g_state.prev.begin(); it != g_state.prev.end();) {
            if (g_state.frame_stamp - it->second.stamp > 20u) {
                it = g_state.prev.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = g_state.ent_dims.begin(); it != g_state.ent_dims.end();) {
            if (g_state.frame_stamp - it->second.stamp > 60u) {
                it = g_state.ent_dims.erase(it);
            } else {
                ++it;
            }
        }
    }

    // Emit compact JSON payload onto the VISE host event bus (includes real bumper-to-bumper gaps & sizes).
    char json[640] = {};
    const int n = std::snprintf(
        json, sizeof(json),
        "{\"ok\":true,\"n\":%d,\"spd\":%.1f,\"sz\":%d,\"ml\":%.1f,\"mw\":%.1f,"
        "\"ad\":%.1f,\"ag\":%.1f,\"al\":%.1f,\"aw\":%.1f,\"as\":%.1f,\"asd\":%d,\"ab\":%d,"
        "\"bd\":%.1f,\"bg\":%.1f,"
        "\"lsb\":%d,\"lb\":%d,\"ls\":%.1f,\"lod\":%.1f,\"log\":%.1f,\"los\":%.1f,\"lc\":%d,\"lad\":%.1f,\"lag\":%.1f,\"las\":%.1f,"
        "\"rsb\":%d,\"rb\":%d,\"rs\":%.1f,\"rod\":%.1f,\"rog\":%.1f,\"ros\":%.1f,\"rc\":%d,\"rad\":%.1f,\"rag\":%.1f,\"ras\":%.1f}",
        snap.count, static_cast<double>(snap.my_speed), snap.dims_ok, static_cast<double>(snap.my_len),
        static_cast<double>(snap.my_wid), static_cast<double>(snap.ahead_dist), static_cast<double>(snap.ahead_gap),
        static_cast<double>(snap.ahead_len), static_cast<double>(snap.ahead_wid), static_cast<double>(snap.ahead_speed),
        snap.ahead_dir, snap.ahead_blinker, static_cast<double>(snap.behind_dist), static_cast<double>(snap.behind_gap),
        snap.left_side_blocked, snap.left_blinker, static_cast<double>(snap.left_ent_speed),
        static_cast<double>(snap.left_oncoming_dist), static_cast<double>(snap.left_oncoming_gap),
        static_cast<double>(snap.left_oncoming_speed), snap.left_cross, static_cast<double>(snap.left_ahead_dist),
        static_cast<double>(snap.left_ahead_gap), static_cast<double>(snap.left_ahead_speed),
        snap.right_side_blocked, snap.right_blinker, static_cast<double>(snap.right_ent_speed),
        static_cast<double>(snap.right_oncoming_dist), static_cast<double>(snap.right_oncoming_gap),
        static_cast<double>(snap.right_oncoming_speed), snap.right_cross, static_cast<double>(snap.right_ahead_dist),
        static_cast<double>(snap.right_ahead_gap), static_cast<double>(snap.right_ahead_speed));

    if (n > 0 && static_cast<std::size_t>(n) < sizeof(json) && g_state.host && g_state.host->emit_event) {
        g_state.host->emit_event(g_state.host->ctx, sv("betterdriving:radar"),
                                 vise_str_view_t{json, static_cast<std::size_t>(n)}, VISE_EVENT_EMIT_NONE);
    }

    if (g_state.log_acc >= kLogIntervalSec) {
        g_state.log_acc = 0.0;
        char logbuf[320] = {};
        std::snprintf(
            logbuf, sizeof(logbuf),
            "betterdriving-radar: n=%d me=%.0fkmh(%.1fm) | ahead=%.0fg/%.0fc/%.0fkmh(L=%.1fm,d%d,b%d) behind=%.0fg | L(blk=%d b=%d onc=%.0fg) R(blk=%d b=%d onc=%.0fg)",
            snap.count, static_cast<double>(snap.my_speed * 3.6f), static_cast<double>(snap.my_len),
            static_cast<double>(snap.ahead_gap), static_cast<double>(snap.ahead_dist),
            static_cast<double>(snap.ahead_speed >= 0.0f ? snap.ahead_speed * 3.6f : -1.0f),
            static_cast<double>(snap.ahead_len), snap.ahead_dir, snap.ahead_blinker,
            static_cast<double>(snap.behind_gap), snap.left_side_blocked, snap.left_blinker,
            static_cast<double>(snap.left_oncoming_gap), snap.right_side_blocked, snap.right_blinker,
            static_cast<double>(snap.right_oncoming_gap));
        log_msg(g_state.host, VISE_LOG_INFO, logbuf);
    }
}

void VISE_CALL on_tick(void* /*user*/, double dt_seconds) noexcept {
    try {
        if (!g_state.host || !std::isfinite(dt_seconds) || dt_seconds <= 0.0) {
            return;
        }
        g_state.emit_acc += dt_seconds;
        g_state.log_acc += dt_seconds;
        if (g_state.emit_acc < kEmitIntervalSec) {
            return;
        }
        const double scan_dt = g_state.emit_acc;
        g_state.emit_acc = 0.0;
        scan_vehicles(scan_dt);
    } catch (...) {
        // Never allow C++ exceptions to cross the C ABI boundary.
    }
}

}  // namespace

VISE_PLUGIN_ENTRY(const vise_host_api_v1* host, vise_plugin_info_v1* info) {
    try {
        if (!host || !info || host->abi_major != VISE_ABI_MAJOR || host->abi_minor < 3 ||
            host->size < kMinHostSize) {
            return VISE_ERR_ABI_MISMATCH;
        }
        if (g_state.host != nullptr) {
            return VISE_ERR_ALREADY_REGISTERED;
        }
        int32_t has_tick = 0;
        if (!host->query_capability ||
            host->query_capability(host->ctx, sv("script_tick"), &has_tick) != VISE_OK || !has_tick) {
            return VISE_ERR_NOT_SUPPORTED;
        }

        info->size = sizeof(vise_plugin_info_v1);
        info->abi_major = VISE_ABI_MAJOR;
        info->abi_minor = 3;
        info->name = sv("betterdriving-radar");
        info->version = sv("1.2.0");
        info->author = sv("betterdriving");

        g_state = State{};
        g_state.host = host;

        vise_handle_t handle{};
        const vise_status_t st = host->register_tick(host->ctx, &on_tick, nullptr, &handle);
        if (st != VISE_OK) {
            g_state = State{};
            return st;
        }
        g_state.tick_handle = handle;
        log_msg(host, VISE_LOG_INFO, "betterdriving-radar: v1.2.1 loaded (real sizes + slope-aware 200m oncoming radar)");
        return VISE_OK;
    } catch (...) {
        g_state = State{};
        return VISE_ERR_INTERNAL;
    }
}

VISE_PLUGIN_SHUTDOWN(const vise_host_api_v1* host) {
    try {
        if (!g_state.host || g_state.host != host) {
            return;
        }
        if ((g_state.tick_handle.id != 0u || g_state.tick_handle.generation != 0u) && host->unregister_tick) {
            host->unregister_tick(host->ctx, g_state.tick_handle);
        }
        log_msg(host, VISE_LOG_INFO, "betterdriving-radar: unloaded");
        g_state = State{};
    } catch (...) {
        g_state = State{};
    }
}
