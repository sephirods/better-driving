-- Better Driving 1.7.4 — VISE Luau port for GTA VI 1.0.2.1 (VODKA)
-- Ported from https://github.com/mirrox1337/better-driving (vodka branch) so it runs
-- cleanly inside VISE alongside plugins/mandy-love.asi (Mandy's ReLove) and vise-menu.
--
-- Features (identical rules to Better Driving 1.7.4 Lua):
--   * Steady launches & steady cornering (Off / Light / Strong)
--   * Optional motorcycle steadying & extra rain assistance
--   * Engine power multiplier (Game's own / x1.25 / x1.5 / x2)
--   * Road speed-limit hold on part throttle (Off / At limit / +10% / +20%)
--   * Autodrive: cruise & to the waypoint (Calm / Normal / Fast) — brake to take over
--   * Sturdy vehicle, tyres never burst, seatbelt
--
-- Menu: Open vise-menu (Insert) -> Extensions & Custom Menus -> Better Driving
--       (right beside "Mandy's RL"). All settings persist via vise.storage.
--
-- Notes vs ViceHook build:
--   * Uses VISE's verified `ENTITY::GET_ENTITY_SPEED_VECTOR` with position-delta fallback.
--   * Uses VODKA-verified `ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS` ("h,i32,v3,u64,b,b,b->").
--   * Uses VODKA-verified `TASK::TASK_VEHICLE_DRIVE_TO_COORD` ("h,h,v3,f32,i32,u64,i32,f32,f32->").
--   * Any native that fails is logged once and skipped for the rest of the session.

local MenuBridge = require("menu_bridge")

-- ---- options -----------------------------------------------------------------------------------------------
local LEVELS = { "Off", "Light", "Strong" }
local POWERS = { "Game's own", "x1.25", "x1.5", "x2" }
local PACES = { "Calm", "Normal", "Fast" }
local LIMITS = { "Off", "At the limit", "Limit +10 %", "Limit +20 %" }

local B = {
    POWER = { 1.0, 1.25, 1.5, 2.0 },
    PACE = { 15.0, 20.0, 30.0 },
    LIMIT_MULT = { 1.0, 1.0, 1.1, 1.2 },
    BIKE_SHARE = 0.5,
}

local L_RATE = { 0.0, 1.5, 3.0 }
local L_MOST = { 0.0, 4.0, 6.0 }
local C_RATE = { 0.0, 0.6, 1.2 }
local C_MOST = { 0.0, 2.5, 4.0 }

local THROTTLE_KEY = "0x00000000EA0151DC"
local HANDBRAKE_KEY = "0x00000000281E61A5"
local ZERO_U64 = "0x0000000000000000"
local ZERO_HANDLE = string.rep("\0", 16)
local CRUISE_STYLE = 786603 -- obeys lights, goes around other cars (legacy GTA V mask)
local AUTOPILOT_STYLE = 0x104083 -- Stage 1: GTA VI 1.0.2.1 default style for _TASK_VEHICLE_AUTOPILOT_MISSION_COORS_TARGET
local AUTOPILOT_MISSION = 1 -- Stage 1: drive to coord (actually reaches waypoint)
local AUTOPILOT_STOP_RANGE = 10.0
local PARK_STYLE = "0x0000000000109034" -- Stage 2: native auto-park style
local PARK_MISSION = 5 -- Stage 2: native pull-over / park mission
local PARK_TRIGGER_DIST = 28.0 -- meters from waypoint to switch from driving to parking
local PARK_SPEED = 8.0 -- m/s (~29 km/h) while parking
-- Kerosene 1.0.2.1 GPS-route cruise flag + recovery constants
local K_GPS_ROUTE = 0x4000000 -- TASK_VEHICLE_DRIVE_WANDER flag that follows the player's active GPS route
local BOAT_MISSION_GOTO = 4
local AP_BOAT_ARRIVE_DIST = 15.0
local AP_SLOW_ZONE_DIST = 80.0
local AP_SLOW_ZONE_SPEED = 11.1 -- ~40 km/h
local AP_RETARGET_DIST = 25.0
local AP_STUCK_CALM_MS = 25000.0
local AP_STUCK_FAST_MS = 15000.0 -- >9s so GTA VI's AI finishes waiting and goes around obstacles
local AP_QUEUE_MAX_MS = 45000.0
local AP_REVERSE_MS = 1500.0
local AP_MAX_RETRIES = 5
local AP_NO_PROGRESS_S = 90.0 -- extra margin for long GPS highway detours
local AP_PROGRESS_STEP = 25.0
local AP_PAST_END_DIST = 40.0
local AP_CHECK_INTERVAL_MS = 250.0
local ROAD_SEARCH_RADII = { 10.0, 22.0, 38.0, 60.0, 90.0 }
local ROAD_SEARCH_DIRS = 8

-- Hotkeys (Windows virtual key codes; edge-triggered via vise.input.is_key_down):
local VK_NUMPAD1 = 0x61 -- Autodrive: to waypoint
local VK_NUMPAD2 = 0x62 -- Toggle speed limit on / off
local VK_SUBTRACT = 0x6D -- Pause / resume steadying (Numpad -)

-- ---- pure helpers / driving rules --------------------------------------------------------------------------
local function clamp(v: number, lo: number, hi: number): number
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function is_finite(v: any): boolean
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- From 1 at `full` and below to 0 at `none` and above.
local function fade(v: number, full: number, none: number): number
    return clamp((none - v) / (none - full), 0.0, 1.0)
end

local function cycle_index(i: number, count: number): number
    return (i % count) + 1
end

-- Sideways push in m/s^2 in the vehicle's own local X frame (positive = right).
local function compute_assist(launch: number, corner: number, side: number, forward: number): number
    if not is_finite(side) or not is_finite(forward) or forward < 0.5 or side == 0.0 then
        return 0.0
    end
    local speed = math.sqrt(side * side + forward * forward)
    local slip = math.deg(math.atan2(math.abs(side), forward))
    local l = math.min(L_RATE[launch] * math.abs(side), L_MOST[launch]) * fade(speed, 8.0, 14.0) * fade(slip, 20.0, 45.0)
    local c = math.min(C_RATE[corner] * math.abs(side), C_MOST[corner]) * (1.0 - fade(speed, 8.0, 14.0)) * fade(slip, 8.0, 25.0)
    local mag = math.max(l, c)
    if mag <= 0.0 then
        return 0.0
    end
    return if side > 0.0 then -mag else mag
end

-- Vehicle speed across itself (positive = right) and along itself, from world velocity & forward vector.
local function across_along(vx: number, vy: number, vz: number, ax: number, ay: number, az: number): (number, number)
    local flat = math.max(1e-3, math.sqrt(ax * ax + ay * ay))
    return (vx * ay - vy * ax) / flat, vx * ax + vy * ay + vz * az
end

-- Checks whether a velocity vector agrees with ENTITY::GET_ENTITY_SPEED within 20%.
local function believable(vx: number, vy: number, vz: number, speed: number): boolean
    local whole = math.sqrt(vx * vx + vy * vy + vz * vz)
    return is_finite(whole) and is_finite(speed) and math.abs(whole - speed) <= 0.2 * math.max(speed, 1.0)
end

local function wet_factor(rain: number): number
    return 1.0 + 0.5 * (if is_finite(rain) then clamp(rain, 0.0, 1.0) else 0.0)
end

-- Fraction of engine power (0.05..1.0) kept to hold the road's speed limit on part throttle.
local function hold_power(setting: number, limit: number, speed: number, throttle: number): number
    if setting <= 1 or throttle >= 0.9 or not is_finite(speed) or not is_finite(limit) or limit < 5.0 or limit > 60.0 then
        return 1.0
    end
    return clamp((limit * B.LIMIT_MULT[setting] - speed) / 3.0, 0.05, 1.0)
end

-- Autodrive state machine: 0 off, 1 cruising, 2 to waypoint.
local function step_autodrive(mode: number, req: number?, in_vehicle: boolean, brake: boolean, waypoint: boolean): (number, string?)
    if req ~= nil then
        if req == mode then
            return 0, "Autodrive off"
        end
        if not in_vehicle then
            return mode, "Get in a vehicle first"
        end
        if req == 2 and not waypoint then
            return mode, "No waypoint set"
        end
        if req == 2 then
            return 2, "Autodrive: to waypoint (brake to take over)"
        end
        return 1, "Autodrive: cruising (brake to take over)"
    end
    if mode == 0 or not in_vehicle then
        return 0, nil
    end
    if brake then
        return 0, "Autodrive off: you have the wheel"
    end
    if mode == 2 and not waypoint then
        return 0, nil
    end
    return mode, nil
end

-- For persistent game switches: sends true when enabling or on a new vehicle, false once when disabling.
local function switch_step(sent: { on: boolean }, want: boolean, fresh: boolean): boolean?
    if want and (not sent.on or fresh) then
        sent.on = true
        return true
    end
    if not want and sent.on then
        sent.on = false
        return false
    end
    return nil
end

-- ---- persistent settings (vise.storage) --------------------------------------------------------------------
local function load_bool(key: string, fallback: boolean): boolean
    local v = vise.storage.get(key)
    return if type(v) == "boolean" then v else fallback
end

local function load_idx(key: string, fallback: number, max_val: number): number
    local v = vise.storage.get(key)
    if is_finite(v) then
        return clamp(math.floor(v), 1, max_val)
    end
    return fallback
end

local cfg = {
    on = load_bool("on", true),
    launch = load_idx("launch", 2, #LEVELS), -- Light
    corner = load_idx("corner", 2, #LEVELS), -- Light
    bikes = load_bool("bikes", false),
    wet = load_bool("wet", true),
    power = load_idx("power", 1, #POWERS), -- Game's own
    limit = load_idx("limit", 2, #LIMITS), -- At the limit
    pace = load_idx("pace", 2, #PACES), -- Normal
    sturdy = load_bool("sturdy", true),
    tyres = load_bool("tyres", false),
    belt = load_bool("belt", true),
}

local function save_cfg()
    vise.storage.set("on", cfg.on)
    vise.storage.set("launch", cfg.launch)
    vise.storage.set("corner", cfg.corner)
    vise.storage.set("bikes", cfg.bikes)
    vise.storage.set("wet", cfg.wet)
    vise.storage.set("power", cfg.power)
    vise.storage.set("limit", cfg.limit)
    vise.storage.set("pace", cfg.pace)
    vise.storage.set("sturdy", cfg.sturdy)
    vise.storage.set("tyres", cfg.tyres)
    vise.storage.set("belt", cfg.belt)
end

-- ---- toast notification (rendered read-only on vise.ui.on_hud) ---------------------------------------------
local toast_msg: string? = nil
local toast_until_ms = 0.0
local now_ms = 0.0

local function notify(msg: string, duration_ms: number?)
    toast_msg = msg
    toast_until_ms = now_ms + (duration_ms or 2400.0)
    vise.log("betterdriving: " .. msg)
end

-- ---- safe native wrapper (logs once and skips on failure) --------------------------------------------------
local missing: { [string]: boolean } = {}

local function try_call(name: string, sig: string, ...: any): (boolean, any, any, any)
    if missing[name] then
        return false, nil, nil, nil
    end
    local ok, r1, r2, r3 = pcall(vise.native.call, name, sig, ...)
    if ok then
        return true, r1, r2, r3
    end
    missing[name] = true
    vise.log("betterdriving: skipping " .. name .. " (" .. sig .. "): " .. tostring(r1))
    return false, nil, nil, nil
end

local out_buf = buffer.create(16)

local function read_control(veh: string, key_hex: string): number?
    if missing["VEHICLE::_TRY_GET_VEHICLE_CONTROL_INPUT_VALUE"] then
        return nil
    end
    buffer.writef32(out_buf, 0, 0.0)
    local ok, yes = try_call("VEHICLE::_TRY_GET_VEHICLE_CONTROL_INPUT_VALUE", "h,u64,buf->b", veh, key_hex, out_buf)
    if not ok or yes ~= true then
        return nil
    end
    local value = buffer.readf32(out_buf, 0)
    if not is_finite(value) then
        return nil
    end
    return clamp(value, 0.0, 1.0)
end

local function pad_axis(name: string): number
    if vise.input == nil or vise.input.pad_axis == nil then
        return 0.0
    end
    local ok, v = pcall(vise.input.pad_axis, name)
    if ok and is_finite(v) then
        return clamp(v, 0.0, 1.0)
    end
    return 0.0
end

local function pad_down(name: string): boolean
    if vise.input == nil or vise.input.pad_is_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.pad_is_down, name)
    return ok and down == true
end

local prev_pad: { [string]: boolean } = {}
local function pad_pressed(name: string): boolean
    local is_down = pad_down(name)
    local was_down = prev_pad[name] == true
    prev_pad[name] = is_down
    return is_down and not was_down
end

local function key_down(name: string): boolean
    if vise.input == nil or vise.input.is_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.is_down, name)
    return ok and down == true
end

local prev_vk: { [number]: boolean } = {}
local function vk_just_pressed(vk: number): boolean
    if vise.input == nil or vise.input.is_key_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.is_key_down, vk)
    local is_down = ok and down == true
    local was_down = prev_vk[vk] == true
    prev_vk[vk] = is_down
    return is_down and not was_down
end

-- Returns 1 = car/quad, 2 = motorcycle, 3 = boat, 0 = other (aircraft, bicycles, etc.)
local function kind_of(me: string, veh: string): number
    local ok_m, model_u64 = try_call("ENTITY::GET_ENTITY_MODEL", "h->u64", veh)
    if ok_m and type(model_u64) == "string" and #model_u64 > 2 then
        local ok_boat, is_boat = try_call("VEHICLE::IS_THIS_MODEL_A_BOAT", "u64->b", model_u64)
        if ok_boat and is_boat == true then
            return 3
        end
        local ok_car, is_car = try_call("VEHICLE::IS_THIS_MODEL_A_CAR", "u64->b", model_u64)
        if ok_car then
            if is_car == true then
                return 1
            end
            local ok_q, is_quad = try_call("VEHICLE::IS_THIS_MODEL_A_QUADBIKE", "u64->b", model_u64)
            if ok_q and is_quad == true then
                return 1
            end
            local ok_b, is_bike = try_call("VEHICLE::IS_THIS_MODEL_A_BIKE", "u64->b", model_u64)
            if ok_b and is_bike == true then
                local ok_bc, is_bicycle = try_call("VEHICLE::IS_THIS_MODEL_A_BICYCLE", "u64->b", model_u64)
                if not (ok_bc and is_bicycle == true) then
                    return 2
                end
            end
            return 0
        end
    end
    local ok_ob, on_bike = try_call("PED::IS_PED_ON_ANY_BIKE", "h->b", me)
    return if ok_ob and on_bike == true then 2 else 1
end

-- ---- runtime state -----------------------------------------------------------------------------------------
local state = {
    car = nil :: string?,
    powered = false,
    kind = 0,
    auto = 0,
    at_x = nil :: number?,
    at_y = nil :: number?,
    at_z = nil :: number?,
    helped = 0,
    peak = 0.0,
    summary_at = 60000.0,
    slow_at = 0.0,
    rest_until = 0.0,
    belt = { on = false },
    sturdy = { on = false },
    tyres = { on = false },
}

local paused = false
local was_paused = false
local ask: number? = nil
local last_menu_sync_s = 0.0
local last_active_limit = if cfg.limit > 1 then cfg.limit else 2 -- remembered when toggling speed limit off/on
local ap_check_at = 0.0 -- one-shot autopilot state log ~1s after starting
local ap_wp_x: number?, ap_wp_y: number?, ap_wp_z: number? = nil, nil, nil
local ap_dest_x: number?, ap_dest_y: number?, ap_dest_z: number? = nil, nil, nil -- road-snapped target for fallback
local ap_parking = false
local ap_park_started_at = 0.0
local ap_park_force_stop = false
local ap_pace_changed = false -- live speed/style update (or re-issue when needed)
local ap_prev_fx: number?, ap_prev_fy: number? = nil, nil -- previous forward vec for corner turn-rate detection
-- Kerosene autodrive runtime state (GPS route, stuck recovery, lost-way fallback)
local ap_gps_off = false -- true for current target after lost-way switches to road fallback
local ap_using_gps = false -- true while running TASK_VEHICLE_DRIVE_WANDER with K_GPS_ROUTE
local ap_slow_zone = false -- true once cruise speed has been lowered inside AP_SLOW_ZONE_DIST
local ap_check_next_ms = 0.0
local ap_still_since_ms = -1.0
local ap_reversing = false
local ap_reverse_until_ms = 0.0
local ap_retries = 0
local ap_closest_dist = math.huge
local ap_progress_ref = math.huge
local ap_no_progress_s = 0.0
local ap_progress_at_ms = 0.0
-- Arrival braking ramp (before handing off to parking at 28 m)
local AP_APPROACH_DIST = 120.0 -- start slowing down at 120 m from waypoint
local AP_HANDOFF_SPEED = 12.0 -- target ~43 km/h at 28 m parking trigger
-- Autodrive speed modes on Numpad 1 / LB+D-pad L/R:
--   1 = Street (exact road limit & stops at lights)
--   2 = Cruise (+25% over road limit, stops at lights, avoids cars/peds)
--   3 = Fast   (+55% over road limit, ignores lights, avoids cars)
--   4 = Race   (no limit, 60 m/s target, rushed, avoids cars)
local ap_speed_mode = 1
local AP_MODE_NAMES = { "Street (limit)", "Cruise (+25%)", "Fast (+55%)", "Race (no limit)" }
local AP_MODE_SPEEDS = { 35.0, 44.0, 54.0, 60.0 }
local AP_MODE_NO_LIMIT = { false, true, true, true }
local AP_MODE_STYLES = { 0x104083, 0x1490B7, 0x149037, 0x149037 } -- Fallback styles for _TASK_VEHICLE_AUTOPILOT_MISSION_COORS_TARGET
local AP_GPS_STYLES = { 0x104083, 0x1090B7, 0x109037, 0x109037 } -- Blind AI overtake (0x40000) OFF during normal GPS cruise; radar enables it only for approved passes
local AP_MODE_AGGR = { 0.0, 0.3, 0.65, 1.0 } -- PED::SET_DRIVER_AGGRESSIVENESS per mode
local AP_MODE_LIMIT_MULT = { 1.0, 1.25, 1.55, nil :: number? } -- multiplier over live road speed limit (nil = Race unlimited)
local AP_MODE_MIN_BASE = { 0.0, 13.4, 15.6, 0.0 } -- floor (m/s) against 10 mph parking/ramp segment glitches in Cruise/Fast
local ap_last_cruise_pace = -1.0
local ap_cruise_sync_at_ms = 0.0
local ap_light_guard_until_ms = 0.0
local ap_tl_still_since_ms = -1.0
local ap_hit_until_ms = 0.0
local ap_rev_log_at_ms = 0.0

local function ap_road_cap_for(veh: string?, mode: number): number?
    local mult = AP_MODE_LIMIT_MULT[mode]
    if mult == nil or state.kind == 3 then
        return nil
    end
    local base = 20.0 -- 45 mph fallback when road segment limit is unavailable
    if veh ~= nil then
        local ok_lim, lim = try_call("VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE", "h,b->f32", veh, false)
        if ok_lim and is_finite(lim) and lim >= 4.0 and lim <= 55.0 then
            base = math.max(lim, AP_MODE_MIN_BASE[mode] or 0.0)
        end
    end
    return clamp(base * mult, 5.5, 58.0)
end

local function ap_live_pace(veh: string?, mode: number): number
    local pace = AP_MODE_SPEEDS[mode] or 35.0
    if state.kind ~= 3 then
        local cap = ap_road_cap_for(veh, mode)
        if cap ~= nil then
            pace = clamp(cap, 8.0, 58.0)
        end
    end
    if ap_slow_zone and pace > AP_SLOW_ZONE_SPEED then
        return AP_SLOW_ZONE_SPEED
    end
    return pace
end

-- Automatic GPS-based turn signals for Cruise / Fast / Race ONLY (Street uses the game's own).
local ap_blinker = 0 -- 0 = off, 1 = left, -1 = right (tracks only blinkers set by this script)
local ap_blinker_at = 0.0 -- throttled check timestamp (ms)
local ap_blinker_hold_until = 0.0 -- minimum hold time (ms) to avoid flicker
local ap_gps_slot = -1 -- active GPS route slot for current destination (-1 if unknown)
local gps_idx_buf = buffer.create(4)
local gps_vec_buf = buffer.create(16)

local function read_gps_slot_point(slot: number, idx: number): (boolean, number, number, number)
    buffer.writei32(gps_idx_buf, 0, idx)
    local ok_pt, got = try_call("PATH::_GET_POINT_OF_ROUTE_IN_GPS_SLOT", "i32,buf,buf->b", slot, gps_idx_buf, gps_vec_buf)
    if not ok_pt or got ~= true then
        return false, 0.0, 0.0, 0.0
    end
    local x = buffer.readf32(gps_vec_buf, 0)
    local y = buffer.readf32(gps_vec_buf, 4)
    local z = buffer.readf32(gps_vec_buf, 8)
    if is_finite(x) and is_finite(y) and is_finite(z) and (x ~= 0.0 or y ~= 0.0) then
        return true, x, y, z
    end
    return false, 0.0, 0.0, 0.0
end

local function has_any_gps_route(): boolean
    for slot = 0, 5 do
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
            if ok_cnt and is_finite(cnt) and cnt > 1 then
                return true
            end
        end
    end
    return false
end

local function get_destination_coords(veh: string?): (boolean, number, number, number, number, string)
    -- Priority 1: manual waypoint set by the player on the map.
    local ok_wp, wp_active = try_call("MAP::IS_WAYPOINT_ACTIVE", "->b")
    if ok_wp and wp_active == true then
        local ok_wc, wx, wy, wz = try_call("MAP::_GET_WAYPOINT_COORDS", "->v3")
        if ok_wc and is_finite(wx) and is_finite(wy) and is_finite(wz) and (wx ~= 0.0 or wy ~= 0.0) then
            local matched_slot = -1
            local best_d2 = math.huge
            for slot = 0, 5 do
                local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
                if ok_has and has == true then
                    local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                    if ok_cnt and is_finite(cnt) and cnt > 1 then
                        local last_idx = math.min(math.floor(cnt), 450) - 1
                        local ok0, x0, y0 = read_gps_slot_point(slot, 0)
                        if ok0 then
                            local d2 = (x0 - wx) * (x0 - wx) + (y0 - wy) * (y0 - wy)
                            if d2 < best_d2 then
                                best_d2 = d2
                                matched_slot = slot
                            end
                        end
                        local okN, xN, yN = read_gps_slot_point(slot, last_idx)
                        if okN then
                            local d2 = (xN - wx) * (xN - wx) + (yN - wy) * (yN - wy)
                            if d2 < best_d2 then
                                best_d2 = d2
                                matched_slot = slot
                            end
                        end
                    end
                end
            end
            return true, wx, wy, wz, matched_slot, "waypoint"
        end
    end

    -- Priority 2: active mission / GPS route (no manual waypoint set).
    local has_car = false
    local cx, cy = 0.0, 0.0
    if veh ~= nil then
        local ok_c, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        if ok_c and is_finite(px) and is_finite(py) then
            has_car = true
            cx, cy = px, py
        end
    end
    for slot = 0, 5 do
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
            if ok_cnt and is_finite(cnt) and cnt > 1 then
                local last_idx = math.min(math.floor(cnt), 450) - 1
                local ok0, x0, y0, z0 = read_gps_slot_point(slot, 0)
                local okN, xN, yN, zN = read_gps_slot_point(slot, last_idx)
                if ok0 and okN and has_car then
                    local d0 = (x0 - cx) * (x0 - cx) + (y0 - cy) * (y0 - cy)
                    local dN = (xN - cx) * (xN - cx) + (yN - cy) * (yN - cy)
                    if d0 > dN then
                        return true, x0, y0, z0, slot, "gps_slot_" .. tostring(slot)
                    else
                        return true, xN, yN, zN, slot, "gps_slot_" .. tostring(slot)
                    end
                elseif okN then
                    return true, xN, yN, zN, slot, "gps_slot_" .. tostring(slot)
                elseif ok0 then
                    return true, x0, y0, z0, slot, "gps_slot_" .. tostring(slot)
                end
            end
        end
    end

    return false, 0.0, 0.0, 0.0, -1, "none"
end

-- Pointer-free road snapping (VISE Luau blocks GET_CLOSEST_VEHICLE_NODE_WITH_HEADING raw out-pointers).
local function snap_to_road(wx: number, wy: number, wz: number, car_z: number): (number, number, number)
    local probe_z = if math.abs(wz) > 0.05 then wz else car_z
    local ok_on, on_road = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", wx, wy, probe_z)
    if ok_on and on_road == true then
        return wx, wy, probe_z
    end
    local step_angle = (math.pi * 2.0) / ROAD_SEARCH_DIRS
    for _, radius in ipairs(ROAD_SEARCH_RADII) do
        for i = 0, ROAD_SEARCH_DIRS - 1 do
            local angle = i * step_angle
            local cx = wx + math.cos(angle) * radius
            local cy = wy + math.sin(angle) * radius
            local ok_h, approx_z = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", cx, cy)
            local cz = if ok_h and is_finite(approx_z) and approx_z > -100.0 and approx_z < 2000.0 then approx_z else probe_z
            local ok_rd, is_rd = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", cx, cy, cz)
            if ok_rd and is_rd == true then
                return cx, cy, cz + 0.5
            end
        end
    end
    local ok_nav, nx, ny, nz = try_call("PATH::_FIND_CLOSEST_NAVMESH_POINT", "v3,f32,i32->v3", wx, wy, probe_z, 120.0, 0)
    if ok_nav and is_finite(nx) and is_finite(ny) and is_finite(nz) and (math.abs(nx) > 0.01 or math.abs(ny) > 0.01) then
        return nx, ny, nz + 0.5
    end
    return wx, wy, probe_z
end

local function flat_dist(ax: number, ay: number, bx: number, by: number): number
    local dx = ax - bx
    local dy = ay - by
    return math.sqrt(dx * dx + dy * dy)
end

-- Smart overtaking powered by betterdriving-radar.asi (safe C++ vehicle pool radar).
local AP_OVERTAKE_NOTIFY = false -- temporary on-screen status notices while tuning (set false to hide)
local ap_radar: { [string]: any }? = nil
local ap_radar_at_ms = -10000.0
local ap_overtake_dir = 0 -- 0 = normal, 1 = passing left, -1 = passing right
local ap_overtake_started_ms = 0.0
local ap_overtake_clear_at_ms = 0.0
local ap_overtake_nudge_until_ms = 0.0
local ap_overtake_style_applied = false
local ap_overtake_took_task = false
local ap_overtake_goal_x: number?, ap_overtake_goal_y: number? = nil, nil
local ap_overtake_notice_at_ms = 0.0
local ap_overtake_announced = false
local ap_overtake_cooldown_until_ms = 0.0
local ap_overtake_stall_since_ms = -1.0
local ap_overtake_switches = 0
local ap_last_stalled_side = 0
local ap_last_stalled_until_ms = 0.0
local ap_exit_check_at_ms = 0.0
local ap_exit_dir = 0
local ap_exit_angle = 0.0
local ap_exit_dist = 999.0
local ap_last_oncoming_left_ms = -20000.0
local ap_last_oncoming_right_ms = -20000.0
local ap_ab_val = 0.0
local ap_ab_until_ms = 0.0
local ap_lb_val = 0.0
local ap_lb_until_ms = 0.0
local ap_rb_val = 0.0
local ap_rb_until_ms = 0.0
local ap_diag_next_ms = 0.0 -- TEMP diagnostic throttle (remove after fixing)

if vise.events ~= nil and type(vise.events.on) == "function" then
    vise.events.on("betterdriving:radar", function(payload: any)
        if type(payload) == "table" and payload.ok == true then
            ap_radar = payload
            ap_radar_at_ms = now_ms
            if (tonumber(payload.lod) or 999.0) < 105.0 and (tonumber(payload.los) or 0.0) > 1.5 then
                ap_last_oncoming_left_ms = now_ms
            end
            if (tonumber(payload.rod) or 999.0) < 105.0 and (tonumber(payload.ros) or 0.0) > 1.5 then
                ap_last_oncoming_right_ms = now_ms
            end
            -- Latch NPC turn signals for 1.5 s so the dark half of each blink doesn't wipe them out.
            local ab = tonumber(payload.ab) or 0.0
            if ab ~= 0.0 then
                ap_ab_val = ab
                ap_ab_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.ad) or 999.0) > 100.0 then
                ap_ab_until_ms = 0.0
            end
            local lb = tonumber(payload.lb) or 0.0
            if lb ~= 0.0 then
                ap_lb_val = lb
                ap_lb_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.lsb) or 0.0) < 0.5 then
                ap_lb_until_ms = 0.0
            end
            local rb = tonumber(payload.rb) or 0.0
            if rb ~= 0.0 then
                ap_rb_val = rb
                ap_rb_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.rsb) or 0.0) < 0.5 then
                ap_rb_until_ms = 0.0
            end
        end
    end)
end

local function radar_fresh(): boolean
    return ap_radar ~= nil and (now_ms - ap_radar_at_ms) <= 1500.0
end

local function rnum(key: string, fallback: number): number
    if ap_radar == nil then
        return fallback
    end
    local v = tonumber(ap_radar[key])
    return if is_finite(v) then v else fallback
end

local function rgap(gap_key: string, dist_key: string, fallback_pad: number): number
    if ap_radar == nil then
        return 999.0
    end
    local g = tonumber(ap_radar[gap_key])
    if is_finite(g) then
        return g
    end
    local d = tonumber(ap_radar[dist_key])
    if is_finite(d) then
        return if d >= 900.0 then d else math.max(0.0, d - fallback_pad)
    end
    return 999.0
end

local function radar_car_ahead(max_dist: number): boolean
    return radar_fresh() and rgap("ag", "ad", 4.8) < max_dist
end

local function radar_car_behind(max_dist: number): boolean
    return radar_fresh() and rgap("bg", "bd", 4.8) < max_dist
end

local function vehicle_near_point(_veh: string, _ox: number, oy: number, _oz: number, radius: number?): boolean
    local d = if radius ~= nil then math.max(12.0, math.abs(oy) + radius) else 16.0
    if oy >= 0.0 then
        return radar_car_ahead(d)
    end
    return radar_car_behind(d)
end

local ap_road_dbg = { L = "-", R = "-" }

local function is_lane_on_road(veh: string, side: number): (boolean, number, number, number)
    local sign = if side == 1 then -1.0 else 1.0
    local ox = sign * 3.6
    local tag = if side == 1 then "L" else "R"
    local ok_c, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_c or not is_finite(cx) or not is_finite(cy) or not is_finite(cz) then
        ap_road_dbg[tag] = "no_coords"
        return false, 0.0, 0.0, 0.0
    end
    local ok_h0, base_z = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", cx, cy)
    local ref_z = if ok_h0 and is_finite(base_z) and base_z > -100.0 and base_z < 2000.0 then base_z else cz

    -- Near-field asphalt strip from our lane across the gap into the target lane (4 m, 9 m, 15 m ahead).
    -- Far samples (26-38 m) rejected real lanes on curves and wide junctions; barriers are caught by
    -- the line-of-sight probe below. A painted junction or curve must never reject the lane.
    local ys = { 4.0, 9.0, 15.0 }
    local lane_x = sign * 3.4
    local xs = { sign * 1.5, sign * 2.4, lane_x }
    local tx, ty, tz = 0.0, 0.0, 0.0
    local off_cnt, total_cnt = 0, 0
    local col_off = { 0, 0, 0 }
    local bad_h_cnt = 0
    local bits = ""
    for _, py in ipairs(ys) do
        for ci, px in ipairs(xs) do
            local ok_p, wx, wy, wz = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, px, py, 0.0)
            if not ok_p or not is_finite(wx) or not is_finite(wy) or not is_finite(wz) then
                ap_road_dbg[tag] = "offset"
                return false, 0.0, 0.0, 0.0
            end
            total_cnt += 1
            local ok_rd, on_rd = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", wx, wy, wz)
            if ok_rd and on_rd ~= true then
                off_cnt += 1
                col_off[ci] += 1
                bits = bits .. "0"
            else
                bits = bits .. (if ok_rd then "1" else "?")
            end
            -- Parallel roads/ramps at a different elevation are rejected only when MOST samples are off-level.
            -- A single odd sample (overpass deck, bridge edge, slope) must not reject a real lane.
            local ok_hz, hz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", wx, wy)
            if ok_hz and is_finite(hz) and hz > -100.0 and hz < 2000.0 and math.abs(hz - ref_z) > 1.8 then
                bad_h_cnt += 1
            end
            if py == 15.0 and px == lane_x then
                tx, ty, tz = wx, wy, wz
            end
        end
    end
    -- Reject continuous narrow grass medians (any full column off-road) AND overall off-road majority.
    if col_off[1] >= #ys or col_off[2] >= #ys or col_off[3] >= #ys then
        ap_road_dbg[tag] = string.format("median cols=%d,%d,%d bits=%s", col_off[1], col_off[2], col_off[3], bits)
        return false, 0.0, 0.0, 0.0
    end
    if total_cnt > 0 and off_cnt * 2 > total_cnt then
        ap_road_dbg[tag] = string.format("asph off=%d/%d hzoff=%d bits=%s", off_cnt, total_cnt, bad_h_cnt, bits)
        return false, 0.0, 0.0, 0.0
    end
    if total_cnt > 0 and bad_h_cnt * 2 > total_cnt then
        ap_road_dbg[tag] = string.format("hz off=%d/%d ref=%.1f bits=%s", bad_h_cnt, total_cnt, ref_z, bits)
        return false, 0.0, 0.0, 0.0
    end

    -- Physical barrier / guardrail / wall check (flags 1 = world map + 16 = objects; 0.75 m catches low guardrails).
    for _, py in ipairs({ 2.5, 7.5, 16.0 }) do
        local ok_lp, lx, ly, lz = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, ox, py, 0.75)
        if ok_lp and is_finite(lx) and is_finite(ly) and is_finite(lz) then
            local ok_los, clear_los = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, lx, ly, lz, 17)
            if ok_los and clear_los == false then
                ap_road_dbg[tag] = string.format("los py=%.1f bits=%s", py, bits)
                return false, 0.0, 0.0, 0.0
            end
        end
    end

    ap_road_dbg[tag] = "ok bits=" .. bits
    return true, tx, ty, tz
end

local ap_steer_bias_active = false

local function set_steer_bias(veh: string?, bias: number)
    if veh == nil then
        ap_steer_bias_active = false
        return
    end
    if bias == 0.0 and not ap_steer_bias_active then
        return
    end
    try_call("VEHICLE::SET_VEHICLE_STEER_BIAS", "h,f32->", veh, bias)
    ap_steer_bias_active = (bias ~= 0.0)
end

local function get_gps_point_ahead(veh: string, look_m: number): (boolean, number, number, number)
    local ok_pos, px, py, pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_pos or not is_finite(px) or not is_finite(py) or not is_finite(pz) then
        return false, 0.0, 0.0, 0.0
    end
    local slot_found = -1
    local raw_count = 0
    if ap_gps_slot >= 0 then
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", ap_gps_slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", ap_gps_slot)
            if ok_cnt and is_finite(cnt) and cnt > 2 then
                slot_found = ap_gps_slot
                raw_count = math.min(math.floor(cnt), 450)
            end
        end
    end
    if slot_found < 0 then
        for slot = 0, 5 do
            local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
            if ok_has and has == true then
                local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                if ok_cnt and is_finite(cnt) and cnt > 2 then
                    slot_found = slot
                    raw_count = math.min(math.floor(cnt), 450)
                    break
                end
            end
        end
    end
    if slot_found >= 0 and raw_count > 2 then
        -- Find nearest index on the GPS route, then walk forward toward destination for `look_m` meters.
        local coarse_step = if raw_count > 60 then 4 else 1
        local approx_idx = 0
        local approx_d2 = math.huge
        for i = 0, raw_count - 1, coarse_step do
            local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
            if ok_pt then
                local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
                if d2 < approx_d2 then
                    approx_d2 = d2
                    approx_idx = i
                end
            end
        end
        local i_near = approx_idx
        local best_d2 = approx_d2
        for i = math.max(0, approx_idx - 6), math.min(raw_count - 1, approx_idx + 6) do
            local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
            if ok_pt then
                local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
                if d2 < best_d2 then
                    best_d2 = d2
                    i_near = i
                end
            end
        end
        local step = 1
        local limit_idx = raw_count - 1
        if ap_wp_x ~= nil and ap_wp_y ~= nil then
            local ok0, x0, y0 = read_gps_slot_point(slot_found, 0)
            local okN, xN, yN = read_gps_slot_point(slot_found, raw_count - 1)
            if ok0 and okN then
                local d0 = (x0 - ap_wp_x) * (x0 - ap_wp_x) + (y0 - ap_wp_y) * (y0 - ap_wp_y)
                local dN = (xN - ap_wp_x) * (xN - ap_wp_x) + (yN - ap_wp_y) * (yN - ap_wp_y)
                if d0 < dN then
                    step = -1
                    limit_idx = 0
                end
            end
        end
        local acc = 0.0
        local ok_prev, prev_x, prev_y, prev_z = read_gps_slot_point(slot_found, i_near)
        if ok_prev then
            local cur = i_near
            local tx, ty, tz = prev_x, prev_y, prev_z
            while (step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx) do
                local nxt = cur + step
                local ok_n, nx, ny, nz = read_gps_slot_point(slot_found, nxt)
                if ok_n then
                    acc += flat_dist(prev_x, prev_y, nx, ny)
                    prev_x, prev_y, prev_z = nx, ny, nz
                    tx, ty, tz = nx, ny, nz
                    if acc >= look_m then
                        return true, tx, ty, tz
                    end
                end
                cur = nxt
            end
            if acc >= 40.0 then
                return true, tx, ty, tz
            end
        end
    end
    return false, 0.0, 0.0, 0.0
end

-- Detects the first real upcoming turn or highway off-ramp along the active GPS route.
-- Compares the route's own near tangent against its upcoming tangent (immune to lane-change wobble).
-- Returns: (dir: 1=left, -1=right, 0=none, angle_deg, dist_m).
local function get_upcoming_gps_turn(veh: string, speed: number, min_angle_deg: number): (number, number, number)
    if now_ms < ap_exit_check_at_ms then
        return ap_exit_dir, ap_exit_angle, ap_exit_dist
    end
    ap_exit_check_at_ms = now_ms + 150.0
    ap_exit_dir, ap_exit_angle, ap_exit_dist = 0, 0.0, 999.0

    local ok_pos, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_pos or not is_finite(px) or not is_finite(py) then
        return 0, 0.0, 999.0
    end

    local slot_found = -1
    local raw_count = 0
    if ap_gps_slot >= 0 then
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", ap_gps_slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", ap_gps_slot)
            if ok_cnt and is_finite(cnt) and cnt > 3 then
                slot_found = ap_gps_slot
                raw_count = math.min(math.floor(cnt), 450)
            end
        end
    end
    if slot_found < 0 then
        for slot = 0, 5 do
            local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
            if ok_has and has == true then
                local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                if ok_cnt and is_finite(cnt) and cnt > 3 then
                    slot_found = slot
                    raw_count = math.min(math.floor(cnt), 450)
                    break
                end
            end
        end
    end
    if slot_found < 0 or raw_count <= 3 then
        return 0, 0.0, 999.0
    end

    local coarse_step = if raw_count > 60 then 4 else 1
    local approx_idx = 0
    local approx_d2 = math.huge
    for i = 0, raw_count - 1, coarse_step do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < approx_d2 then
                approx_d2 = d2
                approx_idx = i
            end
        end
    end
    local i_near = approx_idx
    local best_d2 = approx_d2
    for i = math.max(0, approx_idx - 6), math.min(raw_count - 1, approx_idx + 6) do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < best_d2 then
                best_d2 = d2
                i_near = i
            end
        end
    end

    local step = 1
    local limit_idx = raw_count - 1
    if ap_wp_x ~= nil and ap_wp_y ~= nil then
        local ok0, x0, y0 = read_gps_slot_point(slot_found, 0)
        local okN, xN, yN = read_gps_slot_point(slot_found, raw_count - 1)
        if ok0 and okN then
            local d0 = (x0 - ap_wp_x) * (x0 - ap_wp_x) + (y0 - ap_wp_y) * (y0 - ap_wp_y)
            local dN = (xN - ap_wp_x) * (xN - ap_wp_x) + (yN - ap_wp_y) * (yN - ap_wp_y)
            if d0 < dN then
                step = -1
                limit_idx = 0
            end
        end
    end

    local look_m = clamp(50.0 + speed * 2.4, 55.0, 140.0)
    local route: { { x: number, y: number, d: number } } = {}
    local ok_p0, p0x, p0y = read_gps_slot_point(slot_found, i_near)
    if not ok_p0 then
        return 0, 0.0, 999.0
    end
    table.insert(route, { x = p0x, y = p0y, d = 0.0 })
    local acc = 0.0
    local cur = i_near
    local prev_x, prev_y = p0x, p0y
    while ((step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx)) and #route < 90 do
        cur += step
        local ok_n, nx, ny = read_gps_slot_point(slot_found, cur)
        if ok_n then
            local seg = flat_dist(prev_x, prev_y, nx, ny)
            if seg >= 1.0 then
                acc += seg
                prev_x, prev_y = nx, ny
                table.insert(route, { x = nx, y = ny, d = acc })
                if acc >= look_m then
                    break
                end
            end
        end
    end
    if #route < 3 or acc < 24.0 then
        return 0, 0.0, 999.0
    end

    -- Baseline tangent over the first ~14 m of the route.
    local b_idx = #route
    for i = 2, #route do
        if route[i].d >= 14.0 then
            b_idx = i
            break
        end
    end
    local bx = route[b_idx].x - route[1].x
    local by = route[b_idx].y - route[1].y
    local blen = math.sqrt(bx * bx + by * by)
    if blen < 4.0 then
        return 0, 0.0, 999.0
    end
    local bux, buy = bx / blen, by / blen

    -- Scan ahead to find the first point whose tangent bends >= min_angle_deg from the baseline.
    for i = b_idx + 1, #route do
        local d_from_start = route[i].d
        if d_from_start >= 22.0 then
            local j = i
            while j < #route and (route[j].d - d_from_start) < 18.0 do
                j += 1
            end
            local fx = route[j].x - route[i - 1].x
            local fy = route[j].y - route[i - 1].y
            local flen = math.sqrt(fx * fx + fy * fy)
            if flen >= 6.0 then
                local fux, fuy = fx / flen, fy / flen
                local cross = bux * fuy - buy * fux
                local dot = bux * fux + buy * fuy
                local angle_deg = math.deg(math.atan2(math.abs(cross), dot))
                if angle_deg >= min_angle_deg then
                    ap_exit_dir = if cross > 0.0 then 1 else -1
                    ap_exit_angle = angle_deg
                    ap_exit_dist = d_from_start
                    return ap_exit_dir, ap_exit_angle, ap_exit_dist
                end
            end
        end
    end
    return 0, 0.0, 999.0
end

local function apply_overtake_style(me: string, veh: string, overtaking: boolean)
    if not ap_using_gps or state.kind == 3 then
        ap_overtake_style_applied = overtaking
        return
    end
    local base_style = AP_GPS_STYLES[ap_speed_mode] or CRUISE_STYLE
    local pace = ap_live_pace(veh, ap_speed_mode)
    local no_limit = AP_MODE_NO_LIMIT[ap_speed_mode]

    if overtaking then
        -- Aim ~480 m forward along our OWN GPS line so free autopilot NEVER tries to U-turn
        -- AND never reaches the temporary point and brakes to 0 in the middle of the road.
        local ok_ga, dx, dy, dz = get_gps_point_ahead(veh, 480.0)
        if not ok_ga then
            dx = ap_dest_x or ap_wp_x or 0.0
            dy = ap_dest_y or ap_wp_y or 0.0
            dz = ap_dest_z or ap_wp_z or 0.0
        end
        if dx == 0.0 and dy == 0.0 then
            ap_overtake_style_applied = false
            ap_overtake_took_task = false
            ap_overtake_goal_x, ap_overtake_goal_y = nil, nil
            return
        end
        -- Proven GTA VI overtaking style: clear ONLY 0x01 (wait behind), KEEP 0x04 (avoid cars)
        -- and 0x40000 (overtake) ON, NEVER set 0x08, and set 0x200 (oncoming lane) ONLY in Fast/Race
        -- while our C++ radar confirms wide clear oncoming space (exact 0x149236 / 0x1490B6).
        local pass_style = bit32.bor(bit32.band(base_style, bit32.bnot(0x1)), 0x40004)
        if ap_speed_mode >= 3 then
            pass_style = bit32.bor(pass_style, 0x200)
        end
        try_call("VEHICLE::_ALLOW_AUTOPILOT_FOR_VEHICLE", "h,b->", veh, true)
        local ok_ap = try_call(
            "TASK::_TASK_VEHICLE_AUTOPILOT_MISSION_COORS_TARGET",
            "h,v3,f32,i32,i32,f32->",
            veh,
            dx,
            dy,
            dz,
            pace,
            pass_style,
            AUTOPILOT_MISSION,
            AUTOPILOT_STOP_RANGE
        )
        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
        try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, no_limit)
        ap_overtake_took_task = ok_ap
        ap_overtake_style_applied = ok_ap
        if ok_ap then
            ap_overtake_goal_x, ap_overtake_goal_y = dx, dy
        else
            ap_overtake_goal_x, ap_overtake_goal_y = nil, nil
        end
        return
    end

    -- Hand control right back to exact GPS-line cruise with safe base style.
    local gps_flags = bit32.bor(base_style, K_GPS_ROUTE)
    try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
    try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, no_limit)
    if ap_overtake_took_task then
        try_call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,i32,b->", me, veh, pace, gps_flags, true)
    end
    try_call("TASK::SET_DRIVE_TASK_DRIVING_STYLE", "h,i32->", me, gps_flags)
    try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, pace)
    ap_last_cruise_pace = pace
    ap_overtake_took_task = false
    ap_overtake_style_applied = false
    ap_overtake_goal_x, ap_overtake_goal_y = nil, nil
end

local ap_overtake_holding_lane = false
local ap_hold_log_at_ms = 0.0
local ap_overtake_ready_side = 0
local ap_overtake_ready_since_ms = -1.0

local function stop_overtake(me: string?, veh: string?, reason: string?)
    if ap_overtake_dir == 0 and not ap_overtake_style_applied and not ap_steer_bias_active then
        return
    end
    set_steer_bias(veh, 0.0)
    ap_overtake_dir = 0
    ap_overtake_holding_lane = false
    ap_overtake_ready_side = 0
    ap_overtake_ready_since_ms = -1.0
    ap_overtake_nudge_until_ms = 0.0
    ap_overtake_clear_at_ms = 0.0
    ap_overtake_stall_since_ms = -1.0
    ap_overtake_switches = 0
    ap_overtake_announced = false
    if me ~= nil and veh ~= nil then
        apply_overtake_style(me, veh, false)
    else
        ap_overtake_style_applied = false
    end
    if reason ~= nil then
        if reason == "clear" then
            -- Fast zigzag chaining (e.g. right -> left -> right through traffic gaps).
            ap_overtake_cooldown_until_ms = now_ms + 350.0
        elseif reason == "lane_blocked" then
            ap_overtake_cooldown_until_ms = now_ms + 2500.0
        elseif reason == "oncoming" then
            ap_overtake_cooldown_until_ms = now_ms + 2800.0
        elseif reason == "collision_risk" then
            ap_overtake_cooldown_until_ms = now_ms + 1200.0
        elseif reason == "gps_exit" then
            ap_overtake_cooldown_until_ms = now_ms + 1500.0
        elseif reason == "stalled" then
            ap_overtake_cooldown_until_ms = now_ms + 3000.0
        elseif reason == "timeout" then
            ap_overtake_cooldown_until_ms = now_ms + 2000.0
        end
        vise.log("betterdriving: overtake ended (" .. reason .. ")")
    end
end

-- Checks if the lane-blinker NPC can safely be treated as stopped using radar data ONLY
-- (never calls GTA VI sphere natives, which can fault on half-initialized pool slots in VODKA).
local function side_lane_blinker_stopped(side_spd: number, my_speed: number, ahead_spd: number, lane_as: number): boolean
    if side_spd >= 0.0 then
        return side_spd < 1.0 -- exact adjacent vehicle speed from radar v1.2.0
    end
    if lane_as >= 0.0 and lane_as < 1.0 then
        return true
    end
    if my_speed < 1.5 and ahead_spd >= 0.0 and ahead_spd < 1.0 then
        return true
    end
    return false
end

local ap_onc_route_cache = {
    L = { at_ms = -1000.0, dist = -1.0, ok = true },
    R = { at_ms = -1000.0, dist = -1.0, ok = true },
}
local ap_onc_ignore_log_ms = 0.0

-- Filters out false "oncoming" hits caused by our straight radar box sweeping across
-- the opposite carriageway of a curving divided highway or a parallel road.
-- Fail-safe: returns true (treat as real oncoming) whenever close (< 40 m) or GPS data is unavailable.
local function is_oncoming_on_our_route(veh: string, side: number, onc_dist: number): boolean
    if onc_dist < 40.0 or onc_dist > 220.0 then
        return true
    end
    local tag = if side == 1 then "L" else "R"
    local c = ap_onc_route_cache[tag]
    if (now_ms - c.at_ms) < 150.0 and math.abs(onc_dist - c.dist) < 15.0 then
        return c.ok
    end

    local sign = if side == 1 then -1.0 else 1.0
    local ok_p, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local ok_o, ox, oy = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, sign * 3.2, onc_dist, 0.0)
    if not ok_p or not ok_o or not is_finite(px) or not is_finite(py) or not is_finite(ox) or not is_finite(oy) then
        return true
    end

    local slot_found = -1
    local raw_count = 0
    if ap_gps_slot >= 0 then
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", ap_gps_slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", ap_gps_slot)
            if ok_cnt and is_finite(cnt) and cnt > 3 then
                slot_found = ap_gps_slot
                raw_count = math.min(math.floor(cnt), 450)
            end
        end
    end
    if slot_found < 0 then
        for slot = 0, 5 do
            local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
            if ok_has and has == true then
                local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                if ok_cnt and is_finite(cnt) and cnt > 3 then
                    slot_found = slot
                    raw_count = math.min(math.floor(cnt), 450)
                    break
                end
            end
        end
    end
    if slot_found < 0 or raw_count < 3 then
        return true
    end

    local i_near = 0
    local best_d2 = math.huge
    for i = 0, raw_count - 1 do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < best_d2 then
                best_d2 = d2
                i_near = i
            end
        end
    end

    local step = 1
    local limit_idx = raw_count - 1
    if ap_wp_x ~= nil and ap_wp_y ~= nil then
        local ok0, x0, y0 = read_gps_slot_point(slot_found, 0)
        local okN, xN, yN = read_gps_slot_point(slot_found, raw_count - 1)
        if ok0 and okN then
            local d0 = (x0 - ap_wp_x) * (x0 - ap_wp_x) + (y0 - ap_wp_y) * (y0 - ap_wp_y)
            local dN = (xN - ap_wp_x) * (xN - ap_wp_x) + (yN - ap_wp_y) * (yN - ap_wp_y)
            if d0 < dN then
                step = -1
                limit_idx = 0
            end
        end
    end

    local ok_0, prev_x, prev_y = read_gps_slot_point(slot_found, i_near)
    if not ok_0 then
        return true
    end
    local min_d = flat_dist(ox, oy, prev_x, prev_y)
    local acc = 0.0
    local max_acc = onc_dist + 45.0
    local cur = i_near
    local steps = 0
    while ((step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx)) and steps < 120 do
        cur += step
        steps += 1
        local ok_n, nx, ny = read_gps_slot_point(slot_found, cur)
        if ok_n then
            local seg = flat_dist(prev_x, prev_y, nx, ny)
            if seg >= 0.5 then
                -- Distance from oncoming hit (ox, oy) to segment (prev -> next).
                local sx, sy = nx - prev_x, ny - prev_y
                local t = clamp(((ox - prev_x) * sx + (oy - prev_y) * sy) / (seg * seg), 0.0, 1.0)
                local cx, cy = prev_x + sx * t, prev_y + sy * t
                local d = flat_dist(ox, oy, cx, cy)
                if d < min_d then
                    min_d = d
                end
                acc += seg
                prev_x, prev_y = nx, ny
                if acc >= max_acc then
                    break
                end
            end
        end
    end

    -- Require the GPS route to actually extend near the hit distance before trusting off-route rejection.
    local on_route = true
    if acc >= onc_dist * 0.75 and min_d >= 8.5 then
        on_route = false
        if now_ms >= ap_onc_ignore_log_ms then
            ap_onc_ignore_log_ms = now_ms + 3000.0
            vise.log(string.format(
                "betterdriving: ignored off-route oncoming on %s (%.0fm ahead, %.1fm off GPS)",
                if side == 1 then "L" else "R",
                onc_dist,
                min_d
            ))
        end
    end
    -- Also catch straight divided highways where a continuous guardrail/median barrier sits between lanes.
    -- Require BOTH probes blocked so a single pole or signpost never hides real oncoming traffic.
    if on_route and onc_dist >= 40.0 then
        local blocked_cnt = 0
        for _, py in ipairs({ 10.0, 22.0 }) do
            local ok_bp, bx, by, bz = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, sign * 3.4, py, 1.0)
            if ok_bp and is_finite(bx) and is_finite(by) and is_finite(bz) then
                local ok_blos, clear_blos = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, bx, by, bz, 17)
                if ok_blos and clear_blos == false then
                    blocked_cnt += 1
                end
            end
        end
        if blocked_cnt >= 2 then
            on_route = false
            if now_ms >= ap_onc_ignore_log_ms then
                ap_onc_ignore_log_ms = now_ms + 3000.0
                vise.log(string.format(
                    "betterdriving: ignored barrier-separated oncoming on %s (%.0fm ahead)",
                    if side == 1 then "L" else "R",
                    onc_dist
                ))
            end
        end
    end
    c.at_ms = now_ms
    c.dist = onc_dist
    c.ok = on_route
    return on_route
end

local function lane_is_safe(side: number, my_speed: number, ahead_spd: number, allow_oncoming: boolean, veh: string, is_starting: boolean?): (boolean, boolean)
    -- side: 1 = left, -1 = right. Returns (safe_to_pass, blocked_by_oncoming).
    local is_left = side == 1
    local side_blocked = rnum(if is_left then "lsb" else "rsb", 1.0) >= 0.5
    local cross = rnum(if is_left then "lc" else "rc", 1.0) >= 0.5
    local onc_gap = rgap(if is_left then "log" else "rog", if is_left then "lod" else "rod", 5.0)
    local onc_spd = rnum(if is_left then "los" else "ros", -1.0)
    local lane_ag = rgap(if is_left then "lag" else "rag", if is_left then "lad" else "rad", 5.0)
    local lane_as = rnum(if is_left then "las" else "ras", -1.0)
    local ahead_blinker = rnum("ab", 0.0) -- 1 = car ahead signaling left, -1 = signaling right
    if ahead_blinker == 0.0 and now_ms < ap_ab_until_ms then
        ahead_blinker = ap_ab_val
    end
    local side_blinker = rnum(if is_left then "lb" else "rb", 0.0)
    if side_blinker == 0.0 and now_ms < (if is_left then ap_lb_until_ms else ap_rb_until_ms) then
        side_blinker = if is_left then ap_lb_val else ap_rb_val
    end
    local side_spd = rnum(if is_left then "ls" else "rs", -1.0)

    -- Ignore turn signals of cars that are standing still (e.g. waiting at a red light),
    -- so stopped cars do not block overtaking at traffic lights.
    if ahead_spd >= 0.0 and ahead_spd < 1.0 then
        ahead_blinker = 0.0
    end
    if side_blinker ~= 0.0 and side_lane_blinker_stopped(side_spd, my_speed, ahead_spd, lane_as) then
        side_blinker = 0.0
    end

    if side_blocked or cross then
        return false, false
    end
    -- NPC turn-signal awareness:
    --   * Never overtake on the side the car ahead is signaling to turn/merge into.
    --   * Never enter a side lane whose NPC is signaling to merge into our lane.
    if (is_left and ahead_blinker >= 0.5) or ((not is_left) and ahead_blinker <= -0.5) then
        return false, false
    end
    if (is_left and side_blinker <= -0.5) or ((not is_left) and side_blinker >= 0.5) then
        return false, false
    end
    -- Require clear real bumper-to-bumper room ahead in the target lane (+8 m hysteresis when starting).
    local need_gap = if lane_as >= 0.0 and lane_as < math.max(ahead_spd, 0.0) + 1.5 then 23.0 else 17.0
    if is_starting == true then
        need_gap += 8.0
    end
    if lane_ag <= need_gap and (lane_as < 0.0 or lane_as <= math.max(ahead_spd, 0.0) + 2.5) then
        return false, false
    end
    local onc_dist = rnum(if is_left then "lod" else "rod", 999.0)
    local onc_moving = onc_gap < 200.0 and (onc_spd > 1.5 or (onc_spd < 0.0 and onc_gap < 130.0))
    if onc_moving and not is_oncoming_on_our_route(veh, side, onc_dist) then
        onc_moving = false
    end
    local seen_onc_recently = (now_ms - (if is_left then ap_last_oncoming_left_ms else ap_last_oncoming_right_ms)) < 6000.0

    if not allow_oncoming then
        -- Street & Cruise: strictly legal (same-direction lanes only, never oncoming).
        if onc_moving or seen_onc_recently then
            return false, true
        end
        return true, false
    end

    -- Fast & Race: speed-based oncoming clearance using real bumper-to-bumper gap
    -- (+25 m / +0.8 s hysteresis when STARTING so borderline oncoming traffic never causes start-then-abort).
    if onc_moving then
        local est_onc = if onc_spd >= 0.0 then onc_spd else 18.0
        local safe_gap = if onc_spd >= 0.0 and onc_spd < 8.0
            then math.max(43.0, (my_speed + est_onc) * 2.4)
            else math.max(57.0, (my_speed + est_onc) * 2.5)
        if is_starting == true then
            safe_gap = if onc_spd >= 0.0 and onc_spd < 8.0
                then math.max(safe_gap + 20.0, (my_speed + est_onc) * 3.1)
                else math.max(safe_gap + 25.0, (my_speed + est_onc) * 3.3)
            -- Real pass-time check before leaving GPS mode when a real on-route oncoming car is visible.
            local ag_ahead = rgap("ag", "ad", 4.8)
            local ahead_len = rnum("al", 4.8)
            local my_len = rnum("ml", 4.8)
            local pass_dist = math.max(ag_ahead, 0.0) + ahead_len + my_len + 10.0
            local est_pass_spd = math.max(my_speed + 4.0, ahead_spd + 6.0)
            local rel_pass_spd = math.max(est_pass_spd - math.max(ahead_spd, 0.0), 3.0)
            local pass_time = clamp(pass_dist / rel_pass_spd, 2.8, 7.5)
            local need_onc_gap = (est_pass_spd + est_onc) * (pass_time + 1.0)
            safe_gap = math.max(safe_gap, need_onc_gap)
        end
        if onc_gap < safe_gap then
            return false, true
        end
    end
    return true, false
end

local function smooth_overtake_bias(elapsed_ms: number, my_speed: number, dir: number, allow_oncoming: boolean): number
    -- Speed-sensitive gentle lane-change curve (no sudden jerk at highway speeds).
    -- Positive bias = left, negative = right.
    local spd_scale = clamp(18.0 / math.max(my_speed, 10.0), 0.45, 1.0)
    local mag = (if allow_oncoming then 0.15 else 0.12) * spd_scale
    local env = 0.0
    if elapsed_ms < 180.0 then
        env = elapsed_ms / 180.0
    elseif elapsed_ms < 550.0 then
        env = 1.0
    elseif elapsed_ms < 720.0 then
        env = 1.0 - (elapsed_ms - 550.0) / 170.0
    elseif elapsed_ms < 920.0 then
        local t = (elapsed_ms - 720.0) / 200.0
        env = -0.45 * math.sin(t * math.pi)
    else
        env = 0.0
    end
    return (if dir == 1 then mag else -mag) * env
end

local detect_gps_turn: (veh: string, speed: number) -> (number, number)

local ap_corner_push_active = false
local ap_corner_push_since_ms = -1.0
local ap_corner_push_until_ms = 0.0
local ap_corner_push_cd_ms = 0.0

local function stop_corner_push(me: string?, veh: string?, reason: string?)
    if not ap_corner_push_active then
        ap_corner_push_since_ms = -1.0
        return
    end
    ap_corner_push_active = false
    ap_corner_push_since_ms = -1.0
    ap_corner_push_until_ms = 0.0
    ap_corner_push_cd_ms = now_ms + 4500.0
    if me ~= nil and veh ~= nil then
        apply_overtake_style(me, veh, false)
    else
        ap_overtake_took_task = false
        ap_overtake_style_applied = false
    end
    if reason ~= nil then
        vise.log("betterdriving: corner push ended (" .. reason .. ")")
    end
end

local function update_corner_push(me: string, veh: string, speed: number): boolean
    if not radar_fresh() or not ap_using_gps or state.kind == 3 or ap_parking or ap_reversing or not cfg.on then
        stop_corner_push(me, veh, nil)
        return false
    end
    local my_speed = rnum("spd", speed)
    local r_ag = rgap("ag", "ad", 4.8)

    if ap_corner_push_active then
        if r_ag < 7.0 then
            stop_corner_push(me, veh, "ahead_blocked")
            return false
        end
        if my_speed > 7.5 then
            stop_corner_push(me, veh, "rolling")
            return false
        end
        if now_ms >= ap_corner_push_until_ms then
            stop_corner_push(me, veh, "done")
            return false
        end
        return true
    end

    if ap_speed_mode < 3 or ap_overtake_dir ~= 0 or now_ms < ap_corner_push_cd_ms then
        ap_corner_push_since_ms = -1.0
        return false
    end
    if my_speed >= 1.2 or r_ag <= 18.0 then
        ap_corner_push_since_ms = -1.0
        return false
    end

    local turn_dir, turn_angle = detect_gps_turn(veh, speed)
    if turn_dir == 0 or turn_angle < 25.0 then
        ap_corner_push_since_ms = -1.0
        return false
    end

    local is_left = turn_dir == 1
    local side_blk = rnum(if is_left then "lsb" else "rsb", 0.0) >= 0.5
    local side_spd = rnum(if is_left then "ls" else "rs", -1.0)
    local cross = rnum(if is_left then "lc" else "rc", 0.0) >= 0.5
    -- Only push past a corner blocker that is strictly confirmed STOPPED (< 3.6 km/h).
    if not side_blk or side_spd < 0.0 or side_spd >= 1.0 or cross then
        ap_corner_push_since_ms = -1.0
        return false
    end
    if is_left then
        local onc_gap = rgap("log", "lod", 5.0)
        local onc_spd = rnum("los", -1.0)
        if onc_gap <= 35.0 and (onc_spd < 0.0 or onc_spd >= 1.0) then
            ap_corner_push_since_ms = -1.0
            return false
        end
    end

    if ap_corner_push_since_ms < 0.0 then
        ap_corner_push_since_ms = now_ms
        return false
    end
    if (now_ms - ap_corner_push_since_ms) < 1800.0 then
        return false
    end

    local ok_ga, dx, dy, dz = get_gps_point_ahead(veh, 120.0)
    if not ok_ga then
        dx = ap_dest_x or ap_wp_x or 0.0
        dy = ap_dest_y or ap_wp_y or 0.0
        dz = ap_dest_z or ap_wp_z or 0.0
    end
    if dx == 0.0 and dy == 0.0 then
        ap_corner_push_since_ms = -1.0
        return false
    end

    local base_style = AP_GPS_STYLES[ap_speed_mode] or CRUISE_STYLE
    local pass_style = bit32.bor(bit32.band(base_style, bit32.bnot(0x1)), 0x40004)
    local pace = math.min(ap_live_pace(veh, ap_speed_mode), 11.1)
    try_call("VEHICLE::_ALLOW_AUTOPILOT_FOR_VEHICLE", "h,b->", veh, true)
    local ok_ap = try_call(
        "TASK::_TASK_VEHICLE_AUTOPILOT_MISSION_COORS_TARGET",
        "h,v3,f32,i32,i32,f32->",
        veh,
        dx,
        dy,
        dz,
        pace,
        pass_style,
        AUTOPILOT_MISSION,
        AUTOPILOT_STOP_RANGE
    )
    try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
    try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, AP_MODE_NO_LIMIT[ap_speed_mode])
    if ok_ap then
        ap_overtake_took_task = true
        ap_corner_push_active = true
        ap_corner_push_since_ms = -1.0
        ap_corner_push_until_ms = now_ms + 2400.0
        vise.log(string.format(
            "betterdriving: corner push -> %s (%.0f deg, stopped car %.1f km/h)",
            if is_left then "izquierda" else "derecha",
            turn_angle,
            side_spd * 3.6
        ))
        return true
    end
    ap_corner_push_cd_ms = now_ms + 2000.0
    ap_corner_push_since_ms = -1.0
    return false
end

local ap_near_turn_at_ms = 0.0
local ap_near_turn_dir = 0
local ap_near_turn_angle = 0.0

local function cached_near_gps_turn(veh: string, speed: number): (number, number)
    if now_ms < ap_near_turn_at_ms then
        return ap_near_turn_dir, ap_near_turn_angle
    end
    ap_near_turn_at_ms = now_ms + 150.0
    ap_near_turn_dir, ap_near_turn_angle = detect_gps_turn(veh, speed)
    return ap_near_turn_dir, ap_near_turn_angle
end

local function update_smart_overtake(me: string, veh: string, _wheel_speed: number): number
    if not radar_fresh() or not ap_using_gps or state.kind == 3 or ap_parking or ap_reversing or ap_slow_zone then
        stop_overtake(me, veh, nil)
        return 0.0
    end

    -- Use real ground speed & bumper-to-bumper gap from the radar (auto-scales for bikes, cars, and long trucks).
    local my_speed = rnum("spd", 0.0)
    local ad = rgap("ag", "ad", 4.8) -- real bumper-to-bumper gap ahead (m)
    local as = rnum("as", 0.0)
    local mode = ap_speed_mode
    local allow_oncoming = mode >= 3 -- Fast & Race may use oncoming lane when generously clear
    -- Stopped/crawling: 5.5 m real gap (above the 4.2 m collision_risk abort); moving: scale up to ~10-13 m.
    local min_safe_dist = if my_speed < 2.0 then 5.5 else clamp(4.5 + my_speed * 0.45, 5.5, 13.0)
    local mode_pace = AP_MODE_SPEEDS[mode]
    local exit_dir, exit_angle, exit_dist = get_upcoming_gps_turn(veh, my_speed, 20.0)
    -- Also catch turns already closer than 22 m (using the close-range GPS turn detector).
    local near_turn_dir, near_turn_angle = cached_near_gps_turn(veh, my_speed)
    if exit_dir == 0 and near_turn_dir ~= 0 and near_turn_angle >= 20.0 then
        exit_dir = near_turn_dir
        exit_angle = near_turn_angle
        exit_dist = 0.0
    end
    local close_exit_m = clamp(32.0 + my_speed * 1.4, 38.0, 82.0)

    -- If currently overtaking, keep passing until clear, switch lanes smoothly if needed,
    -- exit early before upcoming GPS off-ramps/turns, or exit cleanly if stalled behind the bumper.
    if ap_overtake_dir ~= 0 then
        local elapsed_ms = now_ms - ap_overtake_started_ms

        -- Abort cleanly if approaching a highway exit / turn so the car aligns early.
        -- On gentle bends during an active pass, wait until the return side clears (or 4.5 s) so the car
        -- isn't dropped back to GPS mid-pass in the opposite lane.
        if exit_dir ~= 0 and exit_dist <= close_exit_m then
            local return_side_clear = rnum(if ap_overtake_dir == 1 then "rsb" else "lsb", 0.0) < 0.5
            if ap_overtake_holding_lane or return_side_clear or exit_angle >= 45.0 or elapsed_ms >= 4500.0 then
                stop_overtake(me, veh, "gps_exit")
                return 0.0
            end
        end

        if ap_overtake_holding_lane then
            -- Stay smoothly in the clear lane after passing instead of bouncing straight back into traffic.
            -- Return to normal GPS only on a turn/exit, a new obstacle ahead in this lane, or a 45 s resync.
            local goal_d = -1.0
            if ap_overtake_goal_x ~= nil and ap_overtake_goal_y ~= nil then
                local ok_gp, gx, gy = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                if ok_gp and is_finite(gx) and is_finite(gy) then
                    goal_d = flat_dist(gx, gy, ap_overtake_goal_x, ap_overtake_goal_y)
                end
            end
            if ad < 26.0 then
                vise.log(string.format("betterdriving: holding_lane exit (obstacle ad=%.1fm spd=%.1fkmh goal_d=%.1fm elapsed=%.1fs)", ad, my_speed * 3.6, goal_d, elapsed_ms / 1000.0))
                stop_overtake(me, veh, "clear")
                return 0.0
            end
            if elapsed_ms > 45000.0 then
                vise.log(string.format("betterdriving: holding_lane exit (timeout spd=%.1fkmh goal_d=%.1fm)", my_speed * 3.6, goal_d))
                stop_overtake(me, veh, "timeout")
                return 0.0
            end
            if my_speed < 0.8 and ad > 16.0 then
                if ap_overtake_stall_since_ms < 0.0 then
                    ap_overtake_stall_since_ms = now_ms
                elseif (now_ms - ap_overtake_stall_since_ms) >= 2000.0 then
                    vise.log(string.format("betterdriving: holding_lane exit (stall 2s spd=%.1fkmh ad=%.1fm goal_d=%.1fm elapsed=%.1fs)", my_speed * 3.6, ad, goal_d, elapsed_ms / 1000.0))
                    stop_overtake(me, veh, "clear")
                    return 0.0
                end
            else
                ap_overtake_stall_since_ms = -1.0
            end
            if now_ms >= ap_hold_log_at_ms then
                ap_hold_log_at_ms = now_ms + 500.0
                local stall_s = if ap_overtake_stall_since_ms >= 0.0 then (now_ms - ap_overtake_stall_since_ms) / 1000.0 else 0.0
                vise.log(string.format(
                    "betterdriving: holding_lane spd=%.1fkmh ad=%.1fm goal_d=%.1fm elapsed=%.1fs stall=%.1fs exit=%d/%.0fm took=%s",
                    my_speed * 3.6,
                    ad,
                    goal_d,
                    elapsed_ms / 1000.0,
                    stall_s,
                    exit_dir,
                    exit_dist,
                    tostring(ap_overtake_took_task)
                ))
            end
            if goal_d >= 0.0 and goal_d < 160.0 then
                apply_overtake_style(me, veh, true)
                vise.log(string.format("betterdriving: holding_lane refresh goal (prev_d=%.1fm)", goal_d))
            end
            set_steer_bias(veh, 0.0)
            return 0.0
        end

        local safe_now, onc_block = lane_is_safe(ap_overtake_dir, my_speed, as, allow_oncoming, veh)
        if not safe_now then
            -- Abort cleanly back to the lane (no sudden left <-> right whip at speed).
            stop_overtake(me, veh, if onc_block then "oncoming" else "lane_blocked")
            if onc_block and AP_OVERTAKE_NOTIFY and (now_ms - ap_overtake_notice_at_ms) >= 3500.0 then
                ap_overtake_notice_at_ms = now_ms
                notify("Esperando tráfico de frente", 1500)
            end
            return 0.0
        end

        -- Anti-spasm stall guard: if GTA's free autopilot hesitates straight behind the same car
        -- (matching its speed at <= 22 m for ~3.8 s, pulsing throttle/brake), switch or exit cleanly.
        if as >= 0.0 and ad <= 22.0 and (my_speed - as) < 2.5 then
            if ap_overtake_stall_since_ms < 0.0 then
                ap_overtake_stall_since_ms = now_ms
            elseif (now_ms - ap_overtake_stall_since_ms) >= 3800.0 then
                ap_last_stalled_side = ap_overtake_dir
                ap_last_stalled_until_ms = now_ms + 8000.0
                local alt_side = -ap_overtake_dir
                if ap_overtake_switches < 1 and exit_dir == 0 then
                    local alt_safe = lane_is_safe(alt_side, my_speed, as, allow_oncoming, veh)
                    if alt_safe and is_lane_on_road(veh, alt_side) then
                        ap_overtake_dir = alt_side
                        ap_overtake_switches += 1
                        ap_overtake_stall_since_ms = -1.0
                        ap_overtake_clear_at_ms = 0.0
                        ap_overtake_announced = false
                        apply_overtake_style(me, veh, true)
                        local side_txt = if alt_side == 1 then "izquierda" else "derecha"
                        vise.log("betterdriving: overtake switch -> " .. side_txt .. " (stalled)")
                        return 0.0
                    end
                end
                stop_overtake(me, veh, "stalled")
                return 0.0
            end
        else
            ap_overtake_stall_since_ms = -1.0
        end

        -- Show the on-screen notice only after the maneuver holds steady (no brief false flashes).
        if not ap_overtake_announced and elapsed_ms >= 350.0 then
            ap_overtake_announced = true
            local side_txt = if ap_overtake_dir == 1 then "izquierda" else "derecha"
            if AP_OVERTAKE_NOTIFY then
                notify("Adelantando (" .. side_txt .. ")", 1500)
            end
        end
        local pass_side_clear = rnum(if ap_overtake_dir == 1 then "rsb" else "lsb", 0.0) < 0.5
        local clear_now = elapsed_ms >= 2500.0 and ad > 28.0 and pass_side_clear
        if clear_now then
            if ap_overtake_clear_at_ms <= 0.0 then
                ap_overtake_clear_at_ms = now_ms + 800.0
            elseif now_ms >= ap_overtake_clear_at_ms then
                ap_overtake_holding_lane = true
                ap_hold_log_at_ms = 0.0
                ap_overtake_clear_at_ms = 0.0
                vise.log("betterdriving: overtake clear -> holding lane")
                return 0.0
            end
        else
            ap_overtake_clear_at_ms = 0.0
        end
        if elapsed_ms > 12000.0 then
            stop_overtake(me, veh, "timeout")
            return 0.0
        end
        -- Extend temporary GPS target well before reaching it (never brake to 0 mid-road!).
        if ap_overtake_goal_x ~= nil and ap_overtake_goal_y ~= nil then
            local ok_gp, gx, gy = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
            if ok_gp and is_finite(gx) and is_finite(gy) and flat_dist(gx, gy, ap_overtake_goal_x, ap_overtake_goal_y) < 160.0 then
                apply_overtake_style(me, veh, true)
            end
        end
        -- Free native autopilot handles the smooth pass while radar guards safety at 10 Hz.
        set_steer_bias(veh, 0.0)
        return 0.0
    end

    if now_ms < ap_overtake_cooldown_until_ms then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end

    -- Never start a new overtake right before a highway exit or turn (prevents free_ap from passing on the wrong side).
    if exit_dir ~= 0 then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end

    -- Require the vehicle ahead to be aligned in our same direction (asd == 1) and have a real
    -- measured speed (as >= 0, ignoring first-frame radar entries so highway cars never look stopped).
    local asd = rnum("asd", 0.0)
    if as < 0.0 then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end
    local closing = my_speed - as
    local base_trigger = if allow_oncoming
        then clamp(26.0 + my_speed * 0.70, 28.0, 48.0)
        else clamp(20.0 + my_speed * 0.55, 22.0, 34.0)
    -- Keep trigger capped at 52 m (avoids launching dubious overtakes from 65-72 m away at high speed).
    local max_trigger = if allow_oncoming and closing > 12.0
        then clamp(closing * 1.9, base_trigger, 52.0)
        else base_trigger
    local is_obstacle = if allow_oncoming
        then (
            asd >= 0.5
            and ad >= min_safe_dist
            and ad <= max_trigger
            and (
                as < 4.5
                or closing > 1.5
                or (ad <= 22.0 and as < mode_pace * 0.88 and as <= my_speed + 2.0)
            )
        )
        else (
            -- Street/Cruise obey lights & stay in legal lanes: only overtake slow MOVING traffic
            -- (never try to pass 0 km/h stopped trucks/queues on 2-lane streets where oncoming is forbidden).
            asd >= 0.5
            and ad >= min_safe_dist
            and ad <= max_trigger
            and as >= 2.8
            and as < my_speed * 0.70
            and closing > 2.0
        )

    if not is_obstacle then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end

    -- Never launch while already inside the collision_risk closing envelope (prevents instant same-tick abort).
    local start_gap = math.max(ad, 0.3)
    local start_ttc = if closing > 0.5 then (start_gap / closing) else 99.0
    if (ad < 7.5 and closing > 3.5)
        or (ad < 13.0 and closing > 6.0 and start_ttc < 1.15)
        or (as < 1.5 and ad < 6.5 and my_speed > 4.0)
        or (ad <= 5.0 and closing > 0.3)
    then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end

    -- Normally try LEFT first, then RIGHT; if a side recently stalled, try the OPPOSITE side first.
    local first_side = if now_ms < ap_last_stalled_until_ms and ap_last_stalled_side ~= 0 then -ap_last_stalled_side else 1
    local second_side = -first_side
    local first_ok, first_onc = lane_is_safe(first_side, my_speed, as, allow_oncoming, veh, true)
    local chosen = 0
    if first_ok then
        local on_rd = is_lane_on_road(veh, first_side)
        if on_rd then
            chosen = first_side
        end
    end
    if chosen == 0 then
        local second_ok, second_onc = lane_is_safe(second_side, my_speed, as, allow_oncoming, veh, true)
        if second_ok then
            local on_rd = is_lane_on_road(veh, second_side)
            if on_rd then
                chosen = second_side
            end
        elseif (first_onc or second_onc) and AP_OVERTAKE_NOTIFY and (now_ms - ap_overtake_notice_at_ms) >= 4000.0 then
            ap_overtake_notice_at_ms = now_ms
            notify("Esperando tráfico de frente", 1600)
        end
    end

    if chosen == 0 then
        ap_overtake_ready_side = 0
        ap_overtake_ready_since_ms = -1.0
        return 0.0
    end

    -- Require sustained clear confirmation (0.35 s) so a single lucky 0.1 s radar frame never causes a wobble.
    if ap_overtake_ready_side ~= chosen then
        ap_overtake_ready_side = chosen
        ap_overtake_ready_since_ms = now_ms
        return 0.0
    end
    if (now_ms - ap_overtake_ready_since_ms) < 350.0 then
        return 0.0
    end
    ap_overtake_ready_side = 0
    ap_overtake_ready_since_ms = -1.0

    ap_overtake_dir = chosen
    ap_overtake_holding_lane = false
    ap_overtake_started_ms = now_ms
    ap_overtake_clear_at_ms = 0.0
    ap_overtake_stall_since_ms = -1.0
    ap_overtake_switches = 0
    ap_overtake_announced = false
    ap_overtake_nudge_until_ms = 0.0
    apply_overtake_style(me, veh, true)
    if not ap_overtake_took_task then
        ap_overtake_dir = 0
        return 0.0
    end
    set_steer_bias(veh, 0.0)
    local side_txt = if chosen == 1 then "izquierda" else "derecha"
    vise.log(string.format(
        "betterdriving: overtake %s [free_ap] (mode=%s oncoming_ok=%s ahead=%.0fm/%.0fkmh me=%.0fkmh)",
        side_txt,
        AP_MODE_NAMES[mode],
        tostring(allow_oncoming),
        ad,
        as * 3.6,
        my_speed * 3.6
    ))
    return 0.0
end

local function reset_ap_tracking(car_x: number, car_y: number, wp_x: number, wp_y: number, dest_x: number, dest_y: number)
    local d = math.min(flat_dist(car_x, car_y, wp_x, wp_y), flat_dist(car_x, car_y, dest_x, dest_y))
    ap_closest_dist = d
    ap_progress_ref = d
    ap_no_progress_s = 0.0
    ap_progress_at_ms = 0.0
    ap_still_since_ms = -1.0
    ap_reversing = false
    ap_reverse_until_ms = 0.0
    ap_slow_zone = false
end

local ap_near_stop_since_ms = -1.0

local function reset_ap_state()
    ap_near_stop_since_ms = -1.0
    ap_check_at = 0.0
    ap_parking = false
    ap_park_force_stop = false
    ap_wp_x, ap_wp_y, ap_wp_z = nil, nil, nil
    ap_dest_x, ap_dest_y, ap_dest_z = nil, nil, nil
    ap_gps_slot = -1
    ap_gps_off = false
    ap_using_gps = false
    ap_slow_zone = false
    ap_check_next_ms = 0.0
    ap_still_since_ms = -1.0
    ap_reversing = false
    ap_reverse_until_ms = 0.0
    ap_retries = 0
    ap_closest_dist = math.huge
    ap_progress_ref = math.huge
    ap_no_progress_s = 0.0
    ap_progress_at_ms = 0.0
    ap_prev_fx, ap_prev_fy = nil, nil
    ap_overtake_dir = 0
    ap_overtake_started_ms = 0.0
    ap_overtake_clear_at_ms = 0.0
    ap_overtake_nudge_until_ms = 0.0
    ap_overtake_style_applied = false
    ap_overtake_took_task = false
    ap_overtake_goal_x, ap_overtake_goal_y = nil, nil
    ap_overtake_announced = false
    ap_overtake_cooldown_until_ms = 0.0
    ap_overtake_stall_since_ms = -1.0
    ap_overtake_switches = 0
    ap_last_stalled_side = 0
    ap_last_stalled_until_ms = 0.0
    ap_exit_check_at_ms = 0.0
    ap_exit_dir = 0
    ap_exit_angle = 0.0
    ap_exit_dist = 999.0
    ap_last_cruise_pace = -1.0
    ap_cruise_sync_at_ms = 0.0
    ap_light_guard_until_ms = 0.0
    ap_tl_still_since_ms = -1.0
    ap_hit_until_ms = 0.0
    ap_rev_log_at_ms = 0.0
end

local function lost_way(left: number, speed: number): boolean
    local dt_s = if ap_progress_at_ms > 0.0 then math.min((now_ms - ap_progress_at_ms) / 1000.0, 1.0) else 0.0
    ap_progress_at_ms = now_ms
    if left < ap_closest_dist then
        ap_closest_dist = left
    end
    if left < ap_progress_ref - AP_PROGRESS_STEP then
        ap_progress_ref = left
        ap_no_progress_s = 0.0
    elseif speed >= 3.0 then
        ap_no_progress_s += dt_s
    end
    if ap_no_progress_s >= AP_NO_PROGRESS_S then
        vise.log(string.format("betterdriving: %.0fs driving without getting closer (%.0fm left, %.0fm best)", ap_no_progress_s, left, ap_closest_dist))
        return true
    end
    if ap_closest_dist < AP_SLOW_ZONE_DIST and left > ap_closest_dist + AP_PAST_END_DIST then
        vise.log(string.format("betterdriving: drove past destination end (%.0fm left, %.0fm best)", left, ap_closest_dist))
        return true
    end
    return false
end

local function ap_target_speed(veh: string?): number
    return ap_live_pace(veh, ap_speed_mode)
end

local function apply_driver_stats(me: string, mode: number)
    try_call("PED::SET_DRIVER_ABILITY", "h,f32->", me, 1.0)
    try_call("PED::SET_DRIVER_AGGRESSIVENESS", "h,f32->", me, AP_MODE_AGGR[mode] or 0.0)
end

local function give_drive_task(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, mode: number, use_gps: boolean, dest_src: string?): boolean
    local pace = ap_live_pace(veh, mode)
    local no_limit = AP_MODE_NO_LIMIT[mode]
    apply_driver_stats(me, mode)

    if state.kind == 3 then
        ap_using_gps = false
        try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        local boat_style = AP_GPS_STYLES[mode] or CRUISE_STYLE
        local ok_bm = try_call(
            "TASK::TASK_BOAT_MISSION",
            "h,h,h,h,v3,i32,f32,i32,f32,i32->",
            me,
            veh,
            ZERO_HANDLE,
            ZERO_HANDLE,
            dest_x,
            dest_y,
            dest_z,
            BOAT_MISSION_GOTO,
            pace,
            boat_style,
            AP_BOAT_ARRIVE_DIST * 0.5,
            0
        )
        vise.log(string.format(
            "betterdriving: boat_mission -> (%.1f, %.1f, %.1f) src=%s mode=%s pace=%.1f style=0x%X ok=%s",
            dest_x,
            dest_y,
            dest_z,
            dest_src or "reissue",
            AP_MODE_NAMES[mode],
            pace,
            boat_style,
            tostring(ok_bm)
        ))
        return ok_bm
    end

    if use_gps then
        local gps_flags = bit32.bor(AP_GPS_STYLES[mode] or CRUISE_STYLE, K_GPS_ROUTE)
        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
        try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, no_limit)
        local ok_w = try_call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,i32,b->", me, veh, pace, gps_flags, true)
        if ok_w then
            try_call("TASK::SET_DRIVE_TASK_DRIVING_STYLE", "h,i32->", me, gps_flags)
            try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, pace)
            ap_last_cruise_pace = pace
            ap_using_gps = true
            vise.log(string.format(
                "betterdriving: gps_cruise -> (%.1f, %.1f, %.1f) src=%s mode=%s pace=%.1f flags=0x%X aggr=%.2f",
                dest_x,
                dest_y,
                dest_z,
                dest_src or "reissue",
                AP_MODE_NAMES[mode],
                pace,
                gps_flags,
                AP_MODE_AGGR[mode] or 0.0
            ))
            return true
        end
    end

    ap_using_gps = false
    vise.log(string.format(
        "betterdriving: gps_cruise unavailable/failed (use_gps=%s src=%s mode=%s) — fallback disabled",
        tostring(use_gps),
        dest_src or "reissue",
        AP_MODE_NAMES[mode]
    ))
    return false
end

-- Verified GTA VI 1.0.2.1 light-channel hashes for VEHICLE::_SET_LIGHTS_STATE / _GET_LIGHTS_STATE
local LIGHT_HASH_INDICATOR_LEFT = 0xE91D4563
local LIGHT_HASH_INDICATOR_RIGHT = 0xF9C8D7FC
local LIGHT_HASH_HAZARD = 0x45497C0D

local function set_ap_blinker(veh: string?, dir: number, reason: string?)
    if dir == ap_blinker then
        return
    end
    local live_l: any = "n/a"
    local live_r: any = "n/a"
    if veh ~= nil then
        -- Match FasterMP's verified write_indicators order: clear mutually-exclusive channels first.
        if dir == 1 then
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, true, 0, 0)
        elseif dir == -1 then
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, true, 0, 0)
        else
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
        end
        local ok_l, vl = try_call("VEHICLE::_GET_LIGHTS_STATE", "h,u32->b", veh, LIGHT_HASH_INDICATOR_LEFT)
        local ok_r, vr = try_call("VEHICLE::_GET_LIGHTS_STATE", "h,u32->b", veh, LIGHT_HASH_INDICATOR_RIGHT)
        if ok_l then
            live_l = tostring(vl)
        end
        if ok_r then
            live_r = tostring(vr)
        end
    end
    ap_blinker = dir
    if dir ~= 0 then
        ap_blinker_hold_until = now_ms + 1200.0
    end
    vise.log(string.format(
        "betterdriving: blinker %s%s [live L=%s R=%s]",
        if dir == 1 then "LEFT" elseif dir == -1 then "RIGHT" else "OFF",
        if reason ~= nil then (" (" .. reason .. ")") else "",
        live_l,
        live_r
    ))
end

detect_gps_turn = function(veh: string, speed: number): (number, number)
    local ok_pos, px, py, _pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local ok_fwd, rfx, rfy, _rfz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if not ok_pos or not ok_fwd or not is_finite(px) or not is_finite(py) or not is_finite(rfx) or not is_finite(rfy) then
        return 0, 0.0
    end
    local flen = math.sqrt(rfx * rfx + rfy * rfy)
    if flen < 1e-3 then
        return 0, 0.0
    end
    local fx, fy = rfx / flen, rfy / flen

    local slot_found = -1
    local raw_count = 0
    if ap_gps_slot >= 0 then
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", ap_gps_slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", ap_gps_slot)
            if ok_cnt and is_finite(cnt) and cnt > 2 then
                slot_found = ap_gps_slot
                raw_count = math.min(math.floor(cnt), 450)
            end
        end
    end
    if slot_found < 0 then
        for slot = 0, 5 do
            local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
            if ok_has and has == true then
                local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                if ok_cnt and is_finite(cnt) and cnt > 2 then
                    slot_found = slot
                    raw_count = math.min(math.floor(cnt), 450)
                    break
                end
            end
        end
    end
    if slot_found < 0 or raw_count <= 2 then
        return 0, 0.0
    end

    -- Locate the closest route index first (coarse pass for long routes so we never miss the car).
    local coarse_step = if raw_count > 60 then 4 else 1
    local approx_idx = 0
    local approx_d2 = math.huge
    for i = 0, raw_count - 1, coarse_step do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < approx_d2 then
                approx_d2 = d2
                approx_idx = i
            end
        end
    end
    local start_idx = math.max(0, approx_idx - 12)
    local end_idx = math.min(raw_count - 1, approx_idx + 40)

    local pts: { { x: number, y: number } } = {}
    for i = start_idx, end_idx do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            table.insert(pts, { x = rx, y = ry })
        end
    end
    if #pts < 2 then
        return 0, 0.0
    end

    local i_near = 1
    local best_d2 = math.huge
    for i = 1, #pts do
        local dx = pts[i].x - px
        local dy = pts[i].y - py
        local d2 = dx * dx + dy * dy
        if d2 < best_d2 then
            best_d2 = d2
            i_near = i
        end
    end

    -- Walk toward the destination (handles GPS slots stored in reverse order).
    local step = 1
    local limit_idx = #pts
    if ap_wp_x ~= nil and ap_wp_y ~= nil then
        local ok0, x0, y0 = read_gps_slot_point(slot_found, 0)
        local okN, xN, yN = read_gps_slot_point(slot_found, raw_count - 1)
        if ok0 and okN then
            local d0 = (x0 - ap_wp_x) * (x0 - ap_wp_x) + (y0 - ap_wp_y) * (y0 - ap_wp_y)
            local dN = (xN - ap_wp_x) * (xN - ap_wp_x) + (yN - ap_wp_y) * (yN - ap_wp_y)
            if d0 < dN then
                step = -1
                limit_idx = 1
            end
        end
    end

    local look_dist = clamp(26.0 + speed * 1.15, 26.0, 68.0)
    local mid_dist = math.min(12.0, look_dist * 0.35)
    local p_mid = pts[i_near]
    local p_far = pts[limit_idx]
    local got_mid = false
    local acc = 0.0
    local cur = i_near
    while (step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx) do
        local nxt = cur + step
        local seg_x = pts[nxt].x - pts[cur].x
        local seg_y = pts[nxt].y - pts[cur].y
        acc += math.sqrt(seg_x * seg_x + seg_y * seg_y)
        if not got_mid and acc >= mid_dist then
            p_mid = pts[nxt]
            got_mid = true
        end
        if acc >= look_dist then
            p_far = pts[nxt]
            break
        end
        cur = nxt
    end

    local dx = p_far.x - p_mid.x
    local dy = p_far.y - p_mid.y
    if (dx * dx + dy * dy) < 16.0 then
        dx = p_far.x - px
        dy = p_far.y - py
        if (dx * dx + dy * dy) < 16.0 then
            return 0, 0.0
        end
    end

    local dlen = math.sqrt(dx * dx + dy * dy)
    local ux, uy = dx / dlen, dy / dlen
    local cross = fx * uy - fy * ux
    local dot = fx * ux + fy * uy
    local angle_deg = math.deg(math.atan2(math.abs(cross), dot))
    if angle_deg >= 20.0 then
        return (if cross > 0.0 then 1 else -1), angle_deg
    elseif angle_deg < 10.0 then
        return 0, angle_deg
    end
    return ap_blinker, angle_deg
end

-- ---- vise-menu integration (`Insert` -> Extensions & Custom Menus -> Better Driving) -----------------------
local bridge = MenuBridge.new()
local page = bridge:add_menu(
    "better_driving",
    "Better Driving",
    "Steadier launches & corners, speed-limit hold, autodrive, sturdy vehicle, seatbelt."
)

local function sync_labels()
    page:set_toggle("on", cfg.on)
    page:set_toggle("bikes", cfg.bikes)
    page:set_toggle("wet", cfg.wet)
    page:set_toggle("sturdy", cfg.sturdy)
    page:set_toggle("tyres", cfg.tyres)
    page:set_toggle("belt", cfg.belt)
    page:set_label("pause_toggle", "Steadying: " .. (if paused then "PAUSED" else "ACTIVE"))
    page:set_label("launch", "Steady launches: " .. LEVELS[cfg.launch])
    page:set_label("corner", "Steady cornering: " .. LEVELS[cfg.corner])
    page:set_label("power", "Engine power: " .. POWERS[cfg.power])
    page:set_label("limit", "Speed limit: " .. LIMITS[cfg.limit])
    page:set_label("pace", "Autodrive pace: " .. PACES[cfg.pace])
end

page:add_toggle("on", "Better Driving", "Master enable for Better Driving.", cfg.on, function(v: boolean)
    cfg.on = v
    save_cfg()
    notify(if v then "Better Driving ON" else "Better Driving OFF", 1600)
end)

page:add_action("pause_toggle", "Steadying: ACTIVE", "Pause or resume steadying without touching other options.", function()
    paused = not paused
    sync_labels()
end)

page:add_action("launch", "Steady launches: " .. LEVELS[cfg.launch], "Cycle launch steadying: Off -> Light -> Strong.", function()
    cfg.launch = cycle_index(cfg.launch, #LEVELS)
    save_cfg()
    sync_labels()
    notify("Steady launches: " .. LEVELS[cfg.launch], 1500)
end)

page:add_action("corner", "Steady cornering: " .. LEVELS[cfg.corner], "Cycle cornering steadying: Off -> Light -> Strong.", function()
    cfg.corner = cycle_index(cfg.corner, #LEVELS)
    save_cfg()
    sync_labels()
    notify("Steady cornering: " .. LEVELS[cfg.corner], 1500)
end)

page:add_toggle("bikes", "Steady motorcycles too", "Apply half-strength steadying to motorcycles.", cfg.bikes, function(v: boolean)
    cfg.bikes = v
    save_cfg()
end)

page:add_toggle("wet", "More help in the rain", "Up to +50% steadying during heavy rain.", cfg.wet, function(v: boolean)
    cfg.wet = v
    save_cfg()
end)

page:add_action("power", "Engine power: " .. POWERS[cfg.power], "Cycle engine power: Game's own -> x1.25 -> x1.5 -> x2.", function()
    cfg.power = cycle_index(cfg.power, #POWERS)
    save_cfg()
    sync_labels()
    notify("Engine power: " .. POWERS[cfg.power], 1500)
end)

page:add_action("limit", "Speed limit: " .. LIMITS[cfg.limit], "Cycle road speed-limit hold on part throttle.", function()
    cfg.limit = cycle_index(cfg.limit, #LIMITS)
    if cfg.limit > 1 then
        last_active_limit = cfg.limit
    end
    save_cfg()
    sync_labels()
    notify("Speed limit: " .. LIMITS[cfg.limit], 1500)
end)

page:add_action("pace", "Autodrive pace: " .. PACES[cfg.pace], "Cycle autodrive speed: Calm -> Normal -> Fast.", function()
    cfg.pace = cycle_index(cfg.pace, #PACES)
    save_cfg()
    sync_labels()
    notify("Autodrive pace: " .. PACES[cfg.pace], 1500)
end)

page:add_toggle("sturdy", "Sturdy vehicle", "Strong axles; wheels and engine resist breaking.", cfg.sturdy, function(v: boolean)
    cfg.sturdy = v
    save_cfg()
end)

page:add_toggle("tyres", "Tyres never burst", "Bulletproof tyres on the vehicle you drive.", cfg.tyres, function(v: boolean)
    cfg.tyres = v
    save_cfg()
end)

page:add_toggle("belt", "Seatbelt", "Prevent being knocked off the vehicle.", cfg.belt, function(v: boolean)
    cfg.belt = v
    save_cfg()
end)

page:add_action("auto_waypoint", "Autodrive: to waypoint", "Drive to your map waypoint; press brake to take over.", function()
    ask = 2
end)

sync_labels()
bridge:sync(true)

-- ---- main tick ---------------------------------------------------------------------------------------------
local function drive(dt: number)
    local on = cfg.on

    local ok_me, me = try_call("PLAYER::PLAYER_PED_ID", "->h")
    if not ok_me or not vise.native.handle_valid(me) then
        return
    end

    local veh: string? = nil
    local ok_v, raw_v = try_call("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", me, false)
    if ok_v and vise.native.handle_valid(raw_v) then
        local ok_ex, exists = try_call("ENTITY::DOES_ENTITY_EXIST", "h->b", raw_v)
        if ok_ex and exists == true then
            -- Only manage a vehicle the player is driving (empty driver seat counts as driving).
            local ok_d, driver = try_call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", raw_v, -1)
            if ok_d and vise.native.handle_valid(driver) and driver ~= me then
                veh = nil
            else
                veh = raw_v
            end
        end
    end

    local fresh = veh ~= state.car
    if fresh then
        if state.car ~= nil and ap_steer_bias_active then
            set_steer_bias(state.car, 0.0)
        end
        if state.car ~= nil and ap_blinker ~= 0 then
            set_ap_blinker(state.car, 0)
        end
        if state.car ~= nil and state.powered then
            try_call("VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", state.car, 1.0)
        end
        state.car = veh
        state.powered = false
        state.at_x, state.at_y, state.at_z = nil, nil, nil
        state.kind = if veh ~= nil then kind_of(me, veh) else 0
        if veh ~= nil then
            local labels = {
                [0] = "vehicle: not a car, motorbike, or boat; left to the game",
                [1] = "vehicle: a car/quad",
                [2] = "vehicle: a motorbike",
                [3] = "vehicle: a boat",
            }
            vise.log("betterdriving: " .. (labels[state.kind] or "vehicle: unknown"))
        end
    end

    local slow = fresh or now_ms >= state.slow_at
    if slow then
        state.slow_at = now_ms + 500.0
        local belt_cmd = switch_step(state.belt, on and cfg.belt, true)
        if belt_cmd ~= nil then
            try_call("PED::SET_PED_CAN_BE_KNOCKED_OFF_VEHICLE", "h,i32->", me, if belt_cmd then 1 else 0)
        end
    end

    -- Autodrive: Kerosene GPS-route cruise (with road-node fallback, stuck reverse, lost-way recovery, and boats).
    if ask ~= nil or state.auto ~= 0 or ap_pace_changed then
        local braking = (pad_axis("LT") > 0.3) or key_down("S")
        local accelerating = (pad_axis("RT") > 0.3) or key_down("W")
        local ok_wp, wp_active = try_call("MAP::IS_WAYPOINT_ACTIVE", "->b")
        local has_dest = (ok_wp and wp_active == true) or has_any_gps_route()
        local next_mode, say = step_autodrive(state.auto, ask, veh ~= nil, braking or accelerating, has_dest)
        local mode_switched = ap_pace_changed and next_mode == 2 and not ap_parking
        ap_pace_changed = false

        if veh ~= nil and next_mode ~= 0 and (next_mode ~= state.auto or fresh) then
            if next_mode == 2 then
                local ok_wc, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
                if ok_wc and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                    local ok_pos, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                    local car_x = if ok_pos and is_finite(cx) then cx else wx
                    local car_y = if ok_pos and is_finite(cy) then cy else wy
                    local car_z = if ok_pos and is_finite(cz) then cz else wz
                    local dx, dy, dz = wx, wy, wz
                    if state.kind ~= 3 then
                        dx, dy, dz = snap_to_road(wx, wy, wz, car_z)
                    end
                    ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                    ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                    ap_gps_slot = dest_slot
                    ap_gps_off = false
                    ap_parking = false
                    ap_park_force_stop = false
                    ap_retries = 0
                    reset_ap_tracking(car_x, car_y, wx, wy, dx, dy)
                    local want_gps = (state.kind ~= 3) and (not ap_gps_off) and has_any_gps_route()
                    local ok_task = give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                    if ok_task then
                        ap_check_at = now_ms + 1000.0
                        if say ~= nil then
                            say = "Autodrive: " .. AP_MODE_NAMES[ap_speed_mode] .. " (brake to take over)"
                        end
                    end
                else
                    next_mode = 0
                    say = "Autodrive: could not read waypoint coords"
                end
            else
                local pace = AP_MODE_SPEEDS[ap_speed_mode]
                try_call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,i32,b->", me, veh, pace, CRUISE_STYLE, false)
                try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, pace)
            end
        elseif veh ~= nil and mode_switched then
            -- Clean restart on mode switch (same as quick off -> on) so nothing carries over from the previous mode.
            reset_ap_state()
            set_ap_blinker(veh, 0)
            try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
            local ok_wc, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
            if ok_wc and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                local ok_pos, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                local car_x = if ok_pos and is_finite(cx) then cx else wx
                local car_y = if ok_pos and is_finite(cy) then cy else wy
                local car_z = if ok_pos and is_finite(cz) then cz else wz
                local dx, dy, dz = wx, wy, wz
                if state.kind ~= 3 then
                    dx, dy, dz = snap_to_road(wx, wy, wz, car_z)
                end
                ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                ap_gps_slot = dest_slot
                ap_gps_off = false
                ap_parking = false
                ap_park_force_stop = false
                ap_retries = 0
                reset_ap_tracking(car_x, car_y, wx, wy, dx, dy)
                local want_gps = (state.kind ~= 3) and (not ap_gps_off) and has_any_gps_route()
                give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                ap_check_at = now_ms + 1000.0
                vise.log("betterdriving: mode switch restart -> " .. AP_MODE_NAMES[ap_speed_mode])
            end
        elseif next_mode == 0 and state.auto ~= 0 and veh ~= nil then
            reset_ap_state()
            set_ap_blinker(veh, 0)
            try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
        end

        -- Periodic checks while driving: retarget moved waypoint, arrival/parking, lost-way recovery, slow zone.
        if next_mode == 2 and veh ~= nil and not ap_parking and now_ms >= ap_check_next_ms then
            ap_check_next_ms = now_ms + AP_CHECK_INTERVAL_MS
            local ok_s, spd_r = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
            local spd = if ok_s and is_finite(spd_r) then spd_r else 0.0

            do
                local ok_pos, px, py, pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                if ok_pos and is_finite(px) and is_finite(py) and is_finite(pz) then
                    local ok_d, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
                    if ok_d and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                        if ap_wp_x ~= nil and ap_wp_y ~= nil and flat_dist(wx, wy, ap_wp_x, ap_wp_y) > AP_RETARGET_DIST then
                            local dx, dy, dz = wx, wy, wz
                            if state.kind ~= 3 then
                                dx, dy, dz = snap_to_road(wx, wy, wz, pz)
                            end
                            ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                            ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                            ap_gps_slot = dest_slot
                            ap_gps_off = false
                            ap_retries = 0
                            reset_ap_tracking(px, py, wx, wy, dx, dy)
                            local want_gps = (state.kind ~= 3) and has_any_gps_route()
                            give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                            notify("Autodrive: new destination", 1800)
                        end
                    end

                    if ap_wp_x ~= nil and ap_wp_y ~= nil and ap_wp_z ~= nil then
                        local d_wp = flat_dist(px, py, ap_wp_x, ap_wp_y)
                        local d_dest = if ap_dest_x ~= nil and ap_dest_y ~= nil then flat_dist(px, py, ap_dest_x, ap_dest_y) else d_wp
                        local left = math.min(d_wp, d_dest)

                        -- Boats: stop smoothly on arrival (no car parking mission=5).
                        if state.kind == 3 and left <= AP_BOAT_ARRIVE_DIST then
                            ap_parking = true
                            ap_park_started_at = now_ms
                            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                            vise.log(string.format("betterdriving: Autodrive: stopping (%.0f m)", left))
                        elseif state.kind ~= 3 and left <= PARK_TRIGGER_DIST then
                            -- Two-stage handoff for cars/bikes: check the closer of raw waypoint or road-snapped point
                            -- (still passes exact waypoint to parking so driveways/garages work cleanly).
                            ap_near_stop_since_ms = -1.0
                            ap_parking = true
                            ap_park_force_stop = false
                            ap_using_gps = false
                            set_ap_blinker(veh, 0)
                            ap_check_at = now_ms + 1000.0
                            try_call("VEHICLE::_ALLOW_AUTOPILOT_FOR_VEHICLE", "h,b->", veh, true)
                            local ok_pk = try_call(
                                "TASK::_TASK_VEHICLE_AUTOPILOT_TO_COORD",
                                "h,i32,v3,f32,u64->",
                                veh,
                                PARK_MISSION,
                                ap_wp_x,
                                ap_wp_y,
                                ap_wp_z,
                                PARK_SPEED,
                                PARK_STYLE
                            )
                            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
                            if ok_pk then
                                ap_park_started_at = now_ms
                                vise.log(string.format("betterdriving: Autodrive: parking (%.0f m)", left))
                            else
                                vise.log("betterdriving: park handoff failed")
                            end
                        elseif state.kind ~= 3 and left <= 55.0 and spd < 0.8 and not radar_car_ahead(14.0) then
                            -- Backup: if halted with an open road right beside the destination pin for 12 s, wrap up cleanly.
                            if ap_near_stop_since_ms < 0.0 then
                                ap_near_stop_since_ms = now_ms
                            elseif (now_ms - ap_near_stop_since_ms) >= 12000.0 then
                                reset_ap_state()
                                set_ap_blinker(veh, 0)
                                try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
                                try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                                try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                                next_mode = 0
                                vise.log(string.format("betterdriving: Autodrive: arrived (stopped near dest, %.0f m)", left))
                            end
                        else
                            ap_near_stop_since_ms = -1.0
                            -- Lost-way recovery while following GPS route: re-issue normal GPS cruise instead of fallback.
                            if state.kind ~= 3 and ap_using_gps and lost_way(left, spd) then
                                local dx = ap_dest_x or ap_wp_x
                                local dy = ap_dest_y or ap_wp_y
                                local dz = ap_dest_z or ap_wp_z
                                reset_ap_tracking(px, py, ap_wp_x, ap_wp_y, dx, dy)
                                local want_gps = has_any_gps_route()
                                if want_gps then
                                    give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, true, "lost_way_reissue")
                                    vise.log("betterdriving: lost way -> re-issued gps_cruise")
                                else
                                    vise.log("betterdriving: lost way -> no GPS route active")
                                end
                            elseif not ap_slow_zone and left < AP_SLOW_ZONE_DIST and AP_MODE_SPEEDS[ap_speed_mode] > AP_SLOW_ZONE_SPEED then
                                ap_slow_zone = true
                                if ap_using_gps then
                                    try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, AP_SLOW_ZONE_SPEED)
                                end
                            end
                        end
                    end
                end
            end
        elseif next_mode == 2 and veh ~= nil and ap_parking then
            -- Auto-disable once the vehicle has come to a stop at the destination (or parking task ended).
            local elapsed_park = now_ms - ap_park_started_at
            if state.kind == 3 then
                local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
                local cur_spd = if ok_s and is_finite(spd) then spd else 0.0
                if cur_spd < 1.0 or elapsed_park >= 4000.0 then
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                    next_mode = 0
                    vise.log("betterdriving: Autodrive: arrived")
                    reset_ap_state()
                else
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, cur_spd * 0.75, false)
                end
            else
                local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
                local cur_spd = if ok_s and is_finite(spd) then spd else 0.0
                local park_dist = 0.0
                local tgt_x = ap_wp_x or ap_dest_x
                local tgt_y = ap_wp_y or ap_dest_y
                if tgt_x ~= nil and tgt_y ~= nil then
                    local ok_pp, ppx, ppy, _ppz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                    if ok_pp and is_finite(ppx) and is_finite(ppy) then
                        park_dist = flat_dist(ppx, ppy, tgt_x, tgt_y)
                    end
                end

                -- Safety cap: never let native parking wander > 35 m away or > 10 s searching for another curb.
                if not ap_park_force_stop and (elapsed_park >= 10000.0 or (elapsed_park >= 2500.0 and park_dist > 35.0)) then
                    ap_park_force_stop = true
                    try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                    try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    vise.log(string.format(
                        "betterdriving: parking cap reached (%.0fm, %.1fs), stopping smoothly",
                        park_dist,
                        elapsed_park / 1000.0
                    ))
                end

                if ap_park_force_stop then
                    if cur_spd <= 0.6 or elapsed_park >= 14000.0 then
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                        next_mode = 0
                        vise.log("betterdriving: Autodrive: arrived")
                        reset_ap_state()
                        set_ap_blinker(veh, 0)
                        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                        try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    else
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(0.0, cur_spd - 5.5 * dt), false)
                    end
                elseif elapsed_park >= 2500.0 then
                    local ok_act, ap_active = try_call("TASK::_TASK_VEHICLE_IS_AUTOPILOT_ACTIVE", "h->b", veh)
                    local stopped = ok_s and is_finite(spd) and spd <= 0.6
                    local task_done = ok_act and ap_active == false
                    if stopped or task_done then
                        next_mode = 0
                        vise.log("betterdriving: Autodrive: arrived")
                        reset_ap_state()
                        set_ap_blinker(veh, 0)
                        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                        try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    end
                end
            end
        end

        if next_mode == 2 and veh ~= nil and ap_check_at > 0.0 and now_ms >= ap_check_at then
            ap_check_at = 0.0
            local ok_act, ap_active = try_call("TASK::_TASK_VEHICLE_IS_AUTOPILOT_ACTIVE", "h->b", veh)
            local ok_st, ap_state = try_call("TASK::_GET_CAR_AUTOPILOT_STATE", "h->i32", veh)
            local ok_va, veh_ap = try_call("VEHICLE::_GET_AUTOPILOT_ACTIVE", "h->b", veh)
            local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
            local ok_l, lim = try_call("VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE", "h,b->f32", veh, false)
            vise.log(string.format(
                "betterdriving: autopilot +1s check: gps=%s task_active=%s state=%s veh_flag=%s speed=%.1fkm/h limit=%.1fkm/h kind=%d",
                tostring(ap_using_gps),
                if ok_act then tostring(ap_active) else "n/a",
                if ok_st then tostring(ap_state) else "n/a",
                if ok_va then tostring(veh_ap) else "n/a",
                if ok_s and is_finite(spd) then spd * 3.6 else -1.0,
                if ok_l and is_finite(lim) then lim * 3.6 else -1.0,
                state.kind
            ))
        end

        -- Exit cinematic camera once when Autodrive starts (never fight GTA's idle cinematic camera every tick).
        if state.auto == 0 and next_mode ~= 0 then
            local ok_cin, is_cin = try_call("CAMERA::IS_CINEMATIC_CAM_RENDERING", "->b")
            if ok_cin and is_cin == true then
                try_call("CAMERA::_TRIGGER_CINEMATIC_CAM_EXIT", "->")
            end
        end

        state.auto = next_mode
        ask = nil
        if say ~= nil then
            notify(say)
        end
    end

    if veh == nil then
        return
    end

    local ok_spd, speed_raw = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
    local speed = if ok_spd and is_finite(speed_raw) then speed_raw else 0.0

    -- Smart overtaking powered by betterdriving-radar.asi (runs for all 4 modes with each mode's rules).
    local overtake_nudge_x = 0.0
    if state.auto == 2 and not ap_parking and on and state.kind ~= 3 then
        local pushing_corner = update_corner_push(me, veh, speed)
        if not pushing_corner then
            overtake_nudge_x = update_smart_overtake(me, veh, speed)
        end
        if overtake_nudge_x ~= 0.0 then
            local ok_ow, on_ground = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
            if ok_ow and on_ground == true then
                try_call(
                    "ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS",
                    "h,i32,v3,u64,b,b,b->",
                    veh,
                    0,
                    overtake_nudge_x,
                    0.0,
                    0.0,
                    ZERO_U64,
                    true,
                    true,
                    true
                )
            end
        end
    elseif ap_overtake_dir ~= 0 or ap_overtake_style_applied or ap_corner_push_active then
        stop_corner_push(me, veh, nil)
        stop_overtake(me, veh, nil)
    end

    -- Automatic turn signals for Cruise / Fast / Race only (Street uses the game's own; skip boats).
    if state.auto == 2 and not ap_parking and ap_speed_mode >= 2 and on and state.kind ~= 3 then
        if ap_overtake_dir ~= 0 and not ap_overtake_holding_lane then
            if ap_blinker ~= ap_overtake_dir then
                set_ap_blinker(veh, ap_overtake_dir, "overtake")
            end
        elseif now_ms >= ap_blinker_at then
            ap_blinker_at = now_ms + 250.0
            local want, angle_deg = detect_gps_turn(veh, speed)
            if want ~= ap_blinker then
                if want ~= 0 or now_ms >= ap_blinker_hold_until then
                    set_ap_blinker(veh, want, string.format("%.0f deg", angle_deg))
                end
            end
        end
    elseif ap_blinker ~= 0 then
        set_ap_blinker(veh, 0)
    end

    -- Speed limit hold on part throttle; floored (>= 0.9) is free.
    -- Autodrive modes adapt dynamically to each road's live speed limit:
    --   Street = exact limit, Cruise = +25%, Fast = +55%, Race = unlimited (skip boats).
    local share = 1.0
    local is_land = state.kind ~= 0 and state.kind ~= 3
    local ap_cap: number? = nil
    if state.auto == 2 and not ap_parking and on and is_land then
        ap_cap = ap_road_cap_for(veh, ap_speed_mode)
        if ap_cap ~= nil then
            -- Gentle power taper (never hard-chops throttle at the ceiling -> no exhaust backfire spasms).
            share = clamp((ap_cap + 1.0 - speed) / 6.0, 0.25, 1.0)
        end
        -- Sync AI cruise speed as the road limit changes between city streets and highways.
        if ap_using_gps and not ap_slow_zone and not ap_reversing and not ap_overtake_took_task and now_ms >= ap_cruise_sync_at_ms then
            ap_cruise_sync_at_ms = now_ms + 500.0
            local want_pace = ap_live_pace(veh, ap_speed_mode)
            if ap_last_cruise_pace < 0.0 or math.abs(want_pace - ap_last_cruise_pace) >= 1.5 then
                try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, want_pace)
                ap_last_cruise_pace = want_pace
            end
        end
    elseif on and is_land and state.auto == 0 and cfg.limit > 1 then
        local ok_lim, limit = try_call("VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE", "h,b->f32", veh, false)
        if ok_lim and is_finite(limit) then
            local throttle = math.max(read_control(veh, THROTTLE_KEY) or 0.0, pad_axis("RT"))
            share = hold_power(cfg.limit, limit, speed, throttle)
        end
    end

    -- Targeted traffic-light reverse guard (Street/Cruise) + rear-collision guard (all modes):
    --   * Never blocks real reversing off-road (garages/parking), within 8 s of a collision, or when blocked ahead (< 12 m).
    --   * Blocks ANY reverse speed during red light and the first 2.5 s of green-light launch (free road ahead).
    --   * Blocks reversing into a vehicle detected behind us (< 8 m real bumper gap).
    if state.auto == 2 and not ap_parking and on and is_land then
        local ok_hit, did_hit = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
        if ok_hit and did_hit == true then
            ap_hit_until_ms = now_ms + 8000.0
            ap_light_guard_until_ms = 0.0
            ap_tl_still_since_ms = -1.0
        end

        if ap_speed_mode <= 2 and now_ms > ap_hit_until_ms and not radar_car_ahead(12.0) then
            local ok_tl, at_light = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
            local is_at_light = ok_tl and at_light == true
            if speed < 0.25 then
                if ap_tl_still_since_ms < 0.0 then
                    ap_tl_still_since_ms = now_ms
                end
                if is_at_light or (now_ms - ap_tl_still_since_ms) >= 1500.0 then
                    local ok_rp, rpx, rpy, rpz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                    if ok_rp and is_finite(rpx) and is_finite(rpy) and is_finite(rpz) then
                        local ok_rd, on_road = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", rpx, rpy, rpz)
                        if ok_rd and on_road == true then
                            ap_light_guard_until_ms = now_ms + 2500.0
                        end
                    end
                end
            elseif is_at_light then
                ap_light_guard_until_ms = now_ms + 2500.0
            elseif speed > 2.5 then
                ap_tl_still_since_ms = -1.0
            end
        elseif speed > 2.5 or ap_speed_mode > 2 then
            ap_tl_still_since_ms = -1.0
        end

        if speed > 0.01 then
            local ok_rv, rvx, rvy, rvz = try_call("ENTITY::GET_ENTITY_SPEED_VECTOR", "h,b->v3", veh, false)
            local ok_rf, rfx, rfy, rfz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
            if ok_rv and ok_rf and is_finite(rvx) and is_finite(rvy) and is_finite(rvz) and is_finite(rfx) and is_finite(rfy) and is_finite(rfz) then
                local fwd_spd = rvx * rfx + rvy * rfy + rvz * rfz
                if fwd_spd < -0.02 then
                    local behind = radar_car_behind(8.0)
                    local light_guard = (ap_speed_mode <= 2) and (now_ms > ap_hit_until_ms) and (now_ms < ap_light_guard_until_ms)
                    if behind or light_guard then
                        share = 0.0
                        try_call("ENTITY::SET_ENTITY_VELOCITY", "h,v3->", veh, 0.0, 0.0, rvz)
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                        if now_ms >= ap_rev_log_at_ms then
                            ap_rev_log_at_ms = now_ms + 3000.0
                            vise.log(string.format(
                                "betterdriving: blocked %s reverse (%.1f km/h, behind=%s)",
                                if light_guard then "traffic-light" else "rear-guard",
                                -fwd_spd * 3.6,
                                tostring(behind)
                            ))
                        end
                    end
                elseif fwd_spd > 2.5 and now_ms >= ap_light_guard_until_ms then
                    ap_tl_still_since_ms = -1.0
                end
            end
        end
    end

    -- Fast/Race autodrive assist: smooth arrival braking ramp + cornering throttle/brake + lateral damping (land only).
    local ap_brake_decel = 0.0
    local ap_turn_rate = 0.0
    if state.auto == 2 and not ap_parking and on and is_land then
        local ok_ac, acx, acy, _acz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        -- 1. Arrival ramp: smoothly drop from current cruise/race speed down to ~43 km/h at the 28 m park handoff.
        if ok_ac and is_finite(acx) and is_finite(acy) and ap_wp_x ~= nil and ap_wp_y ~= nil then
            local dist = math.sqrt((acx - ap_wp_x) * (acx - ap_wp_x) + (acy - ap_wp_y) * (acy - ap_wp_y))
            if dist < AP_APPROACH_DIST then
                local t = clamp((dist - PARK_TRIGGER_DIST) / (AP_APPROACH_DIST - PARK_TRIGGER_DIST), 0.0, 1.0)
                local max_approach = if ap_cap ~= nil then ap_cap else 38.0
                local target_spd = AP_HANDOFF_SPEED + t * (max_approach - AP_HANDOFF_SPEED)
                share = math.min(share, hold_power(2, target_spd, speed, 0.0))
                if speed > target_spd + 3.0 then
                    ap_brake_decel = math.max(ap_brake_decel, clamp((speed - target_spd) * 0.65, 0.0, 6.5))
                end
            end
        end
        -- 2. Anticipatory GPS turn braking + cornering assist (Fast/Race only, prevents 150+ km/h spinouts into turns).
        if ap_speed_mode >= 3 then
            if speed > 19.0 then
                local t_dir, t_ang, t_dist = get_upcoming_gps_turn(veh, speed, 20.0)
                if t_dir ~= 0 and t_ang >= 25.0 and t_dist < 130.0 then
                    local corner_target = clamp(32.0 - (t_ang - 15.0) * 0.45, 11.0, 29.0)
                    if speed > corner_target + 2.0 then
                        local rem_t = math.max(t_dist - 12.0, 0.0)
                        local v_allow = math.sqrt(corner_target * corner_target + 2.0 * 3.6 * rem_t)
                        if speed > v_allow then
                            share = math.min(share, clamp((v_allow - speed + 6.0) / 8.0, 0.12, 0.85))
                            ap_brake_decel = math.max(ap_brake_decel, clamp((speed - v_allow) * 0.55, 0.8, 4.2))
                        end
                    end
                end
            end
            local ok_fv, fvx, fvy, _fvz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
            if ok_fv and is_finite(fvx) and is_finite(fvy) then
                local flen = math.sqrt(fvx * fvx + fvy * fvy)
                if flen > 0.001 then
                    local nx, ny = fvx / flen, fvy / flen
                    if ap_prev_fx ~= nil and ap_prev_fy ~= nil and dt >= 0.004 and dt <= 0.1 then
                        local dot = clamp(nx * ap_prev_fx + ny * ap_prev_fy, -1.0, 1.0)
                        local turn_rate = math.acos(dot) / dt -- rad/s
                        ap_turn_rate = turn_rate
                        if speed > 18.0 and turn_rate > 0.62 then
                            -- Act only on genuinely tight corners (never gentle highway bends).
                            local severity = clamp((turn_rate - 0.62) / 0.80, 0.0, 1.0)
                            share = math.min(share, clamp(1.0 - 0.5 * severity, 0.45, 1.0))
                            local excess = math.max(0.0, speed - (34.0 - 12.0 * severity))
                            if excess > 0.5 then
                                ap_brake_decel = math.max(ap_brake_decel, clamp(excess * 0.35 * severity + 1.0 * severity, 0.0, 3.5))
                            end
                        end
                    end
                    ap_prev_fx, ap_prev_fy = nx, ny
                end
            end
        else
            ap_prev_fx, ap_prev_fy = nil, nil
        end
        -- 3. Emergency collision braking (active BOTH in cruise and as a last-second safety net during overtakes)
        --    + comfortable stopped-queue gap using REAL bumper-to-bumper distance (adapts to bikes, cars & long trucks).
        if radar_fresh() then
            local r_ag = rgap("ag", "ad", 4.8)
            local r_as = rnum("as", -1.0)
            local r_asd = rnum("asd", 0.0)
            local r_spd = rnum("spd", speed)
            if ap_overtake_dir ~= 0 then
                -- Mid-overtake collision safety net: only fires if an obstacle stays straight in front of our nose.
                if r_as >= 0.0 then
                    local r_closing = if r_asd >= 0.5
                        then (r_spd - r_as)
                        elseif r_asd <= -0.5 then (r_spd + r_as)
                        else r_spd
                    local gap = math.max(r_ag, 0.3)
                    local ttc = if r_closing > 0.5 then (gap / r_closing) else 99.0
                    if (r_ag < 7.5 and r_closing > 3.5)
                        or (r_ag < 13.0 and r_closing > 6.0 and ttc < 1.05)
                        or (r_as < 1.5 and r_ag < 6.0 and r_spd > 4.0)
                        or (r_asd >= 0.5 and r_ag <= 4.2 and r_closing > 0.3)
                    then
                        stop_overtake(me, veh, "collision_risk")
                        share = math.min(share, 0.05)
                        ap_brake_decel = math.max(ap_brake_decel, 8.5)
                        if r_ag < 5.0 and speed > 2.5 then
                            try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(0.0, speed - 9.0 * dt), false)
                        end
                    elseif r_asd >= 0.5 and r_ag < 32.0 and r_closing > 2.5 then
                        -- Hold back acceleration while still lined up directly behind the target car
                        -- (prevents rocketing straight into its tail before the AI finishes steering into the pass lane).
                        local open_t = clamp((r_ag - 10.0) / 18.0, 0.15, 0.65)
                        share = math.min(share, open_t)
                        if r_closing > 5.0 and r_ag < 22.0 then
                            ap_brake_decel = math.max(ap_brake_decel, clamp(r_closing * 0.65, 2.0, 6.5))
                        end
                    elseif r_asd >= 0.5 and r_as >= 2.0 and r_ag < 9.5 and r_spd > 5.0 and r_spd >= (r_as - 1.2) then
                        -- Open a clean ~10-12 m real gap when launching too close so the AI has angle to pull out.
                        local open_t = clamp((r_ag - 4.5) / 5.0, 0.18, 0.65)
                        share = math.min(share, open_t)
                        if r_ag < 7.0 and r_spd >= (r_as - 0.5) then
                            ap_brake_decel = math.max(ap_brake_decel, 1.5)
                        end
                    end
                elseif r_ag < 6.0 and r_spd > 6.0 then
                    stop_overtake(me, veh, "collision_risk")
                    share = math.min(share, 0.05)
                    ap_brake_decel = math.max(ap_brake_decel, 7.5)
                end
            elseif r_as >= 0.0 then
                -- Same direction: subtract speeds. Oncoming: ADD speeds. Crossing: use full speed.
                local r_closing = if r_asd >= 0.5
                    then (r_spd - r_as)
                    elseif r_asd <= -0.5 then (r_spd + r_as)
                    else r_spd
                if r_ag < 38.0 and r_closing > 7.5 then
                    local gap = math.max(r_ag, 0.3)
                    local ttc = gap / r_closing
                    if ttc < 1.65 or (r_ag < 9.0 and r_closing > 5.0) then
                        local urg = clamp((1.70 - ttc) / 1.10, 0.30, 1.0)
                        share = math.min(share, 0.05)
                        ap_brake_decel = math.max(ap_brake_decel, clamp(4.0 + 5.5 * urg, 4.0, 9.5))
                    end
                elseif r_asd >= 0.5 and r_ag <= 6.0 and r_closing > 0.3 then
                    -- Real bumper tail-gap guard (works identically behind a bike, sedan, or 14 m semi trailer).
                    share = math.min(share, 0.08)
                    ap_brake_decel = math.max(ap_brake_decel, clamp(2.8 + r_closing * 1.6, 2.8, 8.0))
                elseif r_asd >= 0.5 and r_as < 2.2 and r_ag < 22.0 then
                    -- Distance-based kinematic stop: smoothly clamp speed so the car always halts at ~4.0 m radar gap
                    -- (prevents GTA's AI from creeping forward past our target gap to ~1 m at lights/queues).
                    local stop_gap = 4.0
                    local rem = r_ag - stop_gap
                    if rem <= 0.0 then
                        share = 0.0
                        local next_s = if speed <= 0.35 then 0.0 else math.max(0.0, speed - 9.0 * dt)
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, next_s, false)
                        if speed > 0.5 then
                            ap_brake_decel = math.max(ap_brake_decel, 8.0)
                        end
                    else
                        local v_max = math.sqrt(2.0 * 3.8 * rem)
                        share = math.min(share, clamp(rem / 12.0, 0.02, 1.0))
                        if speed > v_max then
                            local next_s = math.max(v_max, speed - 9.0 * dt)
                            try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, next_s, false)
                            if speed > v_max + 0.5 then
                                ap_brake_decel = math.max(ap_brake_decel, clamp((speed - v_max) * 1.6, 2.0, 9.0))
                            end
                        end
                    end
                elseif r_asd >= 0.5 and r_as >= 2.2 and r_ag < 14.0 and r_spd > 5.0 and r_spd >= (r_as - 1.2) then
                    -- Keep a comfortable ~14 m real cushion behind moving traffic.
                    local open_t = clamp((r_ag - 5.5) / 8.5, 0.18, 0.75)
                    share = math.min(share, open_t)
                    if r_ag < 10.0 and r_spd >= (r_as - 0.3) then
                        ap_brake_decel = math.max(ap_brake_decel, 2.2)
                    end
                end
            elseif r_ag < 9.0 and r_spd > 8.0 then
                -- Brand-new obstacle suddenly appearing right in front (< 9 m real gap).
                share = math.min(share, 0.15)
                ap_brake_decel = math.max(ap_brake_decel, 5.0)
            end
        end
        -- Smooth high-speed braking cap so emergency stops above ~100 km/h (especially in corners)
        -- decelerate firmly without locking the tail into a spinout.
        if speed > 27.8 and ap_brake_decel > 0.1 then
            if ap_turn_rate > 0.25 then
                ap_brake_decel = math.min(ap_brake_decel, 5.2)
                share = math.max(share, 0.25)
            else
                ap_brake_decel = math.min(ap_brake_decel, 6.8)
            end
        end
        -- Apply gentle longitudinal braking only when all wheels are grounded (active down to ~5 km/h for clean queue stops).
        if ap_brake_decel > 0.1 and speed > 1.5 then
            local ok_aw, on_ground = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
            if ok_aw and on_ground == true then
                try_call(
                    "ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS",
                    "h,i32,v3,u64,b,b,b->",
                    veh,
                    0,
                    0.0,
                    -ap_brake_decel,
                    0.0,
                    ZERO_U64,
                    true,
                    true,
                    true
                )
            end
        end
    else
        ap_prev_fx, ap_prev_fy = nil, nil
    end

    -- Engine power multiplier.
    local power = share * (if on then B.POWER[cfg.power] else 1.0)
    if power ~= 1.0 or state.powered then
        try_call("VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", veh, power)
        state.powered = (power ~= 1.0)
    end

    -- Steadying force against sideways slip while all wheels are on the road.
    -- During active GPS Autodrive (cars/bikes, not parking), run a stronger anti-drift assist that
    -- automatically turns off the moment Autodrive ends, parks, or is cancelled.
    local land_ok = (state.kind == 1 or (state.kind == 2 and cfg.bikes))
    local steadied = on and not paused and state.auto == 0 and land_ok
    local ap_steady = on and state.auto == 2 and not ap_parking and land_ok
    local launch = if steadied then cfg.launch else 1
    local corner = if steadied then cfg.corner else 1

    local ok_at, ax, ay, az = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local was_x, was_y, was_z = state.at_x, state.at_y, state.at_z
    if ok_at and is_finite(ax) and is_finite(ay) and is_finite(az) then
        state.at_x, state.at_y, state.at_z = ax, ay, az
    else
        state.at_x, state.at_y, state.at_z = nil, nil, nil
    end

    if ap_steady or (launch + corner) > 2 then
        local ok_col, hit = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
        if ok_col and hit == true then
            state.rest_until = now_ms + 500.0
        end

        -- Prefer GTA VI's native world velocity vector; fall back to position delta if unavailable/implausible.
        local vx: number?, vy: number?, vz: number? = nil, nil, nil
        local ok_vel, svx, svy, svz = try_call("ENTITY::GET_ENTITY_SPEED_VECTOR", "h,b->v3", veh, false)
        if ok_vel and is_finite(svx) and is_finite(svy) and is_finite(svz) and believable(svx, svy, svz, speed) then
            vx, vy, vz = svx, svy, svz
        elseif ok_at and was_x ~= nil and was_y ~= nil and was_z ~= nil and dt >= 0.004 and dt <= 0.1 then
            local dvx = (ax - was_x) / dt
            local dvy = (ay - was_y) / dt
            local dvz = (az - was_z) / dt
            if believable(dvx, dvy, dvz, speed) then
                vx, vy, vz = dvx, dvy, dvz
            end
        end

        local ok_fwd, fx, fy, fz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
        local handbraking = ((read_control(veh, HANDBRAKE_KEY) or 0.0) > 0.1) or key_down("SPACE")

        if vx ~= nil and vy ~= nil and vz ~= nil and ok_fwd and is_finite(fx) and is_finite(fy) and is_finite(fz)
            and speed > 2.0 and now_ms >= state.rest_until and not handbraking
        then
            local side, forward = across_along(vx, vy, vz, fx, fy, fz)
            local push = 0.0
            if ap_steady then
                if is_finite(side) and is_finite(forward) and forward >= 0.5 and side ~= 0.0 then
                    local slip = math.deg(math.atan2(math.abs(side), forward))
                    local mag = math.min(5.0 * math.abs(side), 12.0) * fade(slip, 35.0, 60.0)
                    push = if side > 0.0 then -mag else mag
                end
            else
                push = compute_assist(launch, corner, side, forward)
            end
            if push ~= 0.0 and cfg.wet then
                local ok_rain, rain = try_call("MISC::GET_RAIN_LEVEL", "->f32")
                if ok_rain and is_finite(rain) then
                    push *= wet_factor(rain)
                end
            end
            if state.kind == 2 then
                push *= B.BIKE_SHARE
            end
            -- Safety clamp: 9 m/s^2 manual ceiling (original), 14 m/s^2 during GPS Autodrive anti-drift.
            local push_lim = if ap_steady then 14.0 else 9.0
            push = clamp(push, -push_lim, push_lim)
            if push ~= 0.0 then
                local ok_w, all_wheels = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
                if ok_w and all_wheels == true then
                    state.helped += 1
                    state.peak = math.max(state.peak, math.abs(push))
                    try_call(
                        "ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS",
                        "h,i32,v3,u64,b,b,b->",
                        veh,
                        0,
                        push,
                        0.0,
                        0.0,
                        ZERO_U64,
                        true,
                        true,
                        true
                    )
                end
            end
        end
    end

    if now_ms >= state.summary_at then
        state.summary_at = now_ms + 60000.0
        if state.helped > 0 then
            vise.log(string.format("betterdriving: steadied %d ticks in last minute, peak %.1f m/s^2", state.helped, state.peak))
        end
        state.helped = 0
        state.peak = 0.0
    end

    if slow then
        local sturdy_cmd = switch_step(state.sturdy, on and cfg.sturdy, fresh)
        if sturdy_cmd ~= nil then
            try_call("VEHICLE::SET_VEHICLE_HAS_STRONG_AXLES", "h,b->", veh, sturdy_cmd)
            try_call("VEHICLE::SET_VEHICLE_WHEELS_CAN_BREAK", "h,b->", veh, not sturdy_cmd)
            try_call("VEHICLE::SET_VEHICLE_ENGINE_CAN_DEGRADE", "h,b->", veh, not sturdy_cmd)
        end
        local tyres_cmd = switch_step(state.tyres, on and cfg.tyres, fresh)
        if tyres_cmd ~= nil then
            try_call("VEHICLE::SET_VEHICLE_TYRES_CAN_BURST", "h,b->", veh, not tyres_cmd)
        end
    end
end

-- ---- lifecycle ---------------------------------------------------------------------------------------------
vise.log("betterdriving: 1.7.4 VISE Luau port loaded (LB+D-pad: L/R Street/Cruise/Fast/Race, Up steadying, Down limit | Numpad 1/2/-)")

local function cycle_autodrive(dir: number)
    if state.auto == 0 then
        -- Always resume the last used speed mode regardless of Left/Right.
        ask = 2
    elseif state.auto == 2 then
        local nxt = ap_speed_mode + dir
        if nxt > #AP_MODE_NAMES then
            nxt = 1
        elseif nxt < 1 then
            nxt = #AP_MODE_NAMES
        end
        ap_speed_mode = nxt
        ap_pace_changed = true
        notify("Autodrive: " .. AP_MODE_NAMES[ap_speed_mode], 1500)
    else
        ask = 2 -- while parking -> turn off
    end
end

local function toggle_speed_limit()
    if cfg.limit > 1 then
        last_active_limit = cfg.limit
        cfg.limit = 1
    else
        cfg.limit = last_active_limit
    end
    save_cfg()
    sync_labels()
    notify("Speed limit: " .. LIMITS[cfg.limit], 1500)
end

local function toggle_steadying()
    paused = not paused
    sync_labels()
end

local last_game_timer_ms: number? = nil
local same_game_timer_s = 0.0
local game_paused = false
local was_game_paused = false

local function check_game_paused(step_dt: number): boolean
    if not vise.native.available() then
        game_paused = false
        same_game_timer_s = 0.0
        return false
    end
    local ok_gt, gt = try_call("MISC::GET_GAME_TIMER", "->i32")
    if ok_gt and is_finite(gt) then
        if last_game_timer_ms ~= nil and gt == last_game_timer_ms then
            same_game_timer_s += step_dt
            if same_game_timer_s >= 0.08 then
                game_paused = true
            end
        else
            last_game_timer_ms = gt
            same_game_timer_s = 0.0
            game_paused = false
        end
    else
        game_paused = false
        same_game_timer_s = 0.0
    end
    if game_paused ~= was_game_paused then
        was_game_paused = game_paused
        vise.log(if game_paused then "betterdriving: game paused (holding ticks)" else "betterdriving: game resumed")
    end
    return game_paused
end

vise.on_tick(function(dt: number)
    local step_dt = clamp(if is_finite(dt) and dt > 0.0 then dt else (1.0 / 60.0), 0.001, 0.1)

    bridge:poll()
    last_menu_sync_s += step_dt
    if bridge:is_dirty() and last_menu_sync_s >= 0.25 then
        last_menu_sync_s = 0.0
        bridge:sync(false)
    elseif last_menu_sync_s >= 5.0 then
        -- Re-ensure registration if vise-menu started slightly after this script.
        last_menu_sync_s = 0.0
        bridge:sync(false)
    end

    if check_game_paused(step_dt) then
        return
    end

    now_ms += step_dt * 1000.0

    -- Pad combos (vehicle only so LB on foot is never affected):
    --   LB + D-pad Right/Left : Autodrive Street <-> Fast <-> Off
    --   LB + D-pad Up         : Steadying on / off
    --   LB + D-pad Down       : Speed limit on / off
    local pad_right = pad_pressed("DPAD_RIGHT")
    local pad_left = pad_pressed("DPAD_LEFT")
    local pad_up = pad_pressed("DPAD_UP")
    local pad_down_btn = pad_pressed("DPAD_DOWN")
    if state.car ~= nil and pad_down("LB") then
        if pad_right then
            cycle_autodrive(1)
        elseif pad_left then
            cycle_autodrive(-1)
        elseif pad_up then
            toggle_steadying()
        elseif pad_down_btn then
            toggle_speed_limit()
        end
    end

    if vk_just_pressed(VK_NUMPAD1) then
        cycle_autodrive(1)
    end
    if vk_just_pressed(VK_NUMPAD2) then
        toggle_speed_limit()
    end
    if vk_just_pressed(VK_SUBTRACT) then
        toggle_steadying()
    end

    if paused ~= was_paused then
        was_paused = paused
        notify(if paused then "Steadying off: game's own handling" else "Steadying on", 1800)
    end

    if not vise.native.available() then
        return
    end
    drive(step_dt)
end)

vise.ui.on_hud(function()
    if toast_msg == nil or now_ms >= toast_until_ms then
        toast_msg = nil
        return
    end
    local w, h = vise.ui.viewport_size()
    if not is_finite(w) or not is_finite(h) or w <= 0 or h <= 0 then
        return
    end
    local text = toast_msg :: string
    local tw, th = vise.ui.measure_text(text)
    local pad_x, pad_y = 14, 8
    local box_w = (if is_finite(tw) and tw > 0 then tw else #text * 8) + pad_x * 2
    local box_h = (if is_finite(th) and th > 0 then th else 18) + pad_y * 2
    local x = (w - box_w) * 0.5
    local y = h * 0.14
    vise.ui.draw_rect(x, y, box_w, box_h, 0.06, 0.08, 0.10, 0.86, 6.0)
    vise.ui.draw_rect_outline(x, y, box_w, box_h, 0.28, 0.86, 0.58, 0.90, 6.0, 1.5)
    vise.ui.draw_text(x + pad_x, y + pad_y, text, 0.96, 0.98, 0.97, 1.0)
end)

vise.on_unload(function()
    if vise.native.available() and state.car ~= nil then
        if ap_steer_bias_active then
            pcall(vise.native.call, "VEHICLE::SET_VEHICLE_STEER_BIAS", "h,f32->", state.car, 0.0)
            ap_steer_bias_active = false
        end
        if ap_blinker ~= 0 then
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_HAZARD, false, 0, 0)
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
            ap_blinker = 0
        end
        if state.auto ~= 0 then
            pcall(vise.native.call, "TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", state.car, false)
            pcall(vise.native.call, "VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", state.car, false)
            local ok_me, me = pcall(vise.native.call, "PLAYER::PLAYER_PED_ID", "->h")
            if ok_me and vise.native.handle_valid(me) then
                pcall(vise.native.call, "TASK::CLEAR_PED_TASKS", "h,b->", me, true)
            end
        end
        if state.powered then
            pcall(vise.native.call, "VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", state.car, 1.0)
        end
    end
    state.car = nil
    state.powered = false
    state.auto = 0
    vise.log("betterdriving: unloaded")
end)
