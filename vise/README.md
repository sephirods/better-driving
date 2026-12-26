# Better Driving — VISE Edition (`v1.9.6-vise`)

Technical reference, architecture, changelog, and build guide for the **GTA VI 1.0.2.1 (VODKA + VISE)** edition of [mirrox1337/better-driving](https://github.com/mirrox1337/better-driving).

---

## Architecture

The edition splits responsibilities across two components communicating over the VISE host event bus (`"betterdriving:radar"` at **10 Hz**):

1. **`plugins/betterdriving-radar.asi`** (C++20, read-only):
   - Zero memory writes, zero hooks.
   - Reads the live vehicle pool (`ReadProcessMemory`) using verified GTA VI `1.0.2.1` offsets.
   - Resolves real vehicle model dimensions via VISE's fault-isolated native bridge, cached by both `entity_id` and 64-bit `model_hash` (capped at `4` new lookups per scan to avoid stutters).
   - Projects oriented bounding boxes (OBBs) onto our car's 2D forward/lateral frame to compute real **bumper-to-bumper gaps**.
   - Queries live NPC turn signals (`VEHICLE::_GET_LIGHTS_STATE`) only for up to 3 relevant nearby vehicles (ahead + adjacent left/right).
2. **`scripts/betterdriving.luau`** (VISE Luau runtime):
   - Runs at the game's script tick rate (~30–60 Hz).
   - Drives GPS-route cruise, live percentage speed modes, automatic turn signals, overtaking state machine, corner push, exact kinematic queue stopping, collision safety, pause detection, clean unload, parking/arrival, boat navigation, and manual handling assists.
   - Persists settings via `vise.storage` and exposes them in `vise-menu`.

---

## Verified GTA VI `1.0.2.1` Offsets & Natives Used by Radar v1.2.1

- Vehicle pool RVA: `0xABBE8C8`
- Current player vehicle RVA: `0xAB760C8`
- Entity `ScriptHandle` helper RVA: `0x2A6520` (prologue-verified before calling)
- Entity fields: right `0x40`, forward `0x50`, packed position `0x70`, entity ID `0x9C`
- Turn signals: `VEHICLE::_GET_LIGHTS_STATE` (`0x67AB7A0838693A63`), left `0xE91D4563`, right `0xF9C8D7FC`
- Real dimensions:
  - `ENTITY::GET_ENTITY_MODEL` (`0x6DEF2C9A2589560C`)
  - `MISC::GET_MODEL_DIMENSIONS` (`0x2FAB58182347222A`)
  - Fallback: `ENTITY::_GET_ENTITY_LOCAL_BOUNDING_BOX` (`0x5BEB396E809C3855`)

### Radar Geometry & Limits (`v1.2.1`)
- Horizontal scan radius: **`205 m`** (oncoming scan up to **`200 m`** ahead).
- Slope-aware vertical tolerance: **`4.5 m`** inside `15 m` (filters overpasses/underpasses directly above/below), widening linearly at **`0.14 m/m`** up to **`22.0 m`** (keeps hills, downslopes, and tall trucks visible).
- Corridors (relative to player car center):
  - Own lane ahead: `±1.45 m` (expands up to `±2.15 m` for wide trucks/buses).
  - Adjacent lanes: `1.55 m .. 4.85 m` left/right.
  - Rear guard: `±2.85 m` (or sum of half-widths).

### Event Bus JSON Schema (`"betterdriving:radar"`)
Emitted every `0.10 s` while driving:
- Meta: `ok`, `n`, `spd` (m/s), `sz` (dims active), `ml`/`mw` (our length/width in m)
- Ahead: `ad` (center dist), `ag` (real bumper gap), `al`/`aw` (length/width), `as` (speed m/s, `-1` if first sample), `asd` (`1` same dir, `-1` oncoming, `0` crossing), `ab` (`1` L, `-1` R blinker)
- Behind: `bd` (center), `bg` (real gap)
- Left / Right (`l*` / `r*`): `sb` (side blocked), `b` (blinker), `s` (adjacent vehicle speed m/s), `od` / `og` (oncoming center/gap), `os` (oncoming speed), `c` (crossing flag), `ad` / `ag` / `as` (farther same-direction car in lane)

---

## Key Behavioral Constants in `betterdriving.luau`

- **Dynamic speed modes** (`AP_MODE_LIMIT_MULT` × `VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE`):
  - `Street`: `1.00×` (`0x104083` + `0x4000000`, obeys lights)
  - `Cruise`: `1.25×` (`0x1090B7` + `0x4000000`, floor `13.4 m/s`, obeys lights, blind AI overtake off)
  - `Fast`: `1.55×` (`0x109037` + `0x4000000`, floor `15.6 m/s`, ignores lights, blind AI overtake off)
  - `Race`: unlimited (`0x109037` + `0x4000000`, `60 m/s` pace, ignores lights, blind AI overtake off)
- **Overtake start vs. abort thresholds:**
  - Trigger capped at **`52 m`** with **`0.35 s`** sustained clear confirmation before leaving GPS.
  - Stopped/crawling min start gap: **`5.5 m`** real (moving scales `clamp(4.5 + spd * 0.45, 5.5, 13.0)`).
  - Pre-launch `collision_risk` check prevents launching inside the abort envelope.
  - Oncoming clearance (Fast/Race): start requires `max(safe_gap + 25, (my_spd + onc_spd) * 3.3)` plus real pass-time clearance (`(est_pass_spd + est_onc) * (pass_time + 1.0)`) against confirmed on-route oncoming cars; abort uses `max(57, (my_spd + onc_spd) * 2.5)` (`max(43, ... * 2.4)` slow).
  - False-oncoming filters (`≥ 40 m`): ignores hits `≥ 8.5 m` off the GPS route curve or separated by two blocked barrier LOS probes (`10 m` & `22 m` ahead at `1.0 m` height).
  - Adjacent target lane room: start adds **`+8 m`** over abort (`17–23 m`).
  - NPC blinker latch: **`1.5 s`** hold across flash dark periods, cleared immediately when the lane clears.
  - Open-lane hold after pass: turns blinker off and cruises in `free_ap` until a GPS turn/exit, a new obstacle (`< 26 m`), arrival, or `45 s` resync.
  - Oncoming scan cap in script: **`200 m`** (`130 m` if first unmeasured frame).
  - Mid-overtake acceleration hold: tapers engine power while still straight behind target (`< 32 m` real gap, closing `> 2.5 m/s`).
  - Cooldowns: `clear` `0.35 s`, `collision_risk` `1.2 s`, `gps_exit` `1.5 s`, `timeout` `2.0 s`, `lane_blocked` `2.5 s`, `oncoming` `2.8 s`, `stalled` `3.0 s`.
  - No direct mid-overtake left ↔ right whip on `oncoming` / `lane_blocked` (aborts cleanly to lane).
- **Queue stopping & following:**
  - Stopped vehicle (`r_as < 2.2 m/s`, `< 22 m` real gap): kinematic clamp `v_max = sqrt(2 * 3.8 * (r_ag - 4.0))`, holding `0 km/h` at `≤ 4.0 m` radar gap.
  - Moving vehicle: gentle power taper under `14 m` real gap (light braking under `10 m`), physical braking active down to `1.5 m/s` (`~5.4 km/h`).
- **GPS turn guard & corner push:**
  - Combines long-range (`≥ 22 m`, `get_upcoming_gps_turn`) and cached close-range (`< 22 m`, `cached_near_gps_turn`) turn detection (`≥ 20°`).
  - Fast/Race corner push triggers only when halted `< 4.3 km/h` for `1.8 s`, own lane open (`> 18 m`), turn `≥ 25°`, and turn-lane blocker confirmed stopped (`0 <= side_spd < 1.0 m/s`), capped at `~40 km/h` for up to `2.4 s`.
- **Arrival & parking:**
  - Cars/bikes trigger `PARK_MISSION = 5` at `min(d_wp, d_dest) <= 28 m` passing exact `ap_wp_x/y/z` (garage/driveway friendly) with a `35 m / 10 s` safety cap.
  - Backup arrival stop if halted `< 0.8 m/s` for **`12 s`** with clear road ahead (`> 14 m`) within `55 m` of the destination.
  - Boats use `TASK::TASK_BOAT_MISSION` and stop at `15 m`.
- **Pause & reload safety:**
  - `check_game_paused()` freezes timers, hotkeys, and physics forces when `MISC::GET_GAME_TIMER` stops advancing (keeping `vise-menu` responsive).
  - `vise.on_unload()` clears `TASK::CLEAR_PED_TASKS`, `_REQUEST_AUTOPILOT_DRIVE_FLAG(false)`, `_SET_AUTOPILOT_ACTIVE(false)`, steer bias, blinkers, and cheat power multiplier.

---

## Changelog (`v1.9.6-vise`)

- **GPS Autodrive anti-drift steadying:** enables a stronger lateral anti-drift assist exclusively while GPS Autodrive is active (not parking; cars full strength, motorcycles half strength with `bikes` option). Clamps up to `12 m/s²` (`14 m/s²` with rain assistance), stays active through `35°–60°` slip fade, requires all wheels on the road, pauses `0.5 s` after collisions, and automatically disables back to the user's manual steadying settings on arrival, parking, or takeover.
- **Open-lane hold diagnostics:** logs `holding_lane` telemetry every `0.5 s` (speed, ahead gap, distance to temporary `free_ap` goal, elapsed/stall timers, exit reason, and goal refresh events) to `vise.log` without changing driving behavior.

## Changelog (`v1.9.5-vise`)

- **Open-lane hold stall guard:** if `free_ap` halts (`< 0.8 m/s`) with an empty road ahead (`> 16 m`) for `2 s` during open-lane holding, returns immediately to normal GPS cruise instead of waiting up to `45 s`.
- **Throttle takeover:** pressing `RT` (`> 30%`) or `W` cancels Autodrive immediately alongside brake (`LT` / `S`).
- **Resume last mode & circular rotation:** starting Autodrive with either `LB + D-Pad Right` or `Left` always resumes the last used speed mode, and cycling wraps circularly (`Street ↔ Cruise ↔ Fast ↔ Race`, including while parking) instead of unexpectedly turning off.
- **Clean restart on mode switch:** switching speed modes resets previous state (blinkers, overtake, prior task) and starts fresh in the new mode toward the current destination.
- **GPS-only driving (removed fallback):** removed the `autopilot_mission (fallback)` and legacy `TASK_VEHICLE_DRIVE_TO_COORD` fallback from `give_drive_task`; `lost_way` now resets progress tracking and re-issues normal `gps_cruise` instead of switching to direct fallback, and logs silently instead of showing the `switching to direct road route` popup.

## Changelog (`v1.9.4-vise`)

- **Stronger barrier & narrow-median detection:** lowered the physical barrier LOS probe to `0.75 m` across `2.5 m`, `7.5 m`, and `16.0 m` ahead to catch low guardrails and separators, rejects any side where an entire strip column (`1.5 m`, `2.4 m`, or `3.4 m`) is off-road (blocks crossing narrow grass medians), and removed the redundant `52 m` road check in favor of returning the verified `15 m` strip point.

## Changelog (`v1.9.3-vise`)

- **Median-safe asphalt check:** restored majority real-asphalt check in `is_lane_on_road` so grass medians dividing opposite carriageways are never crossed (retains `1.0 m` barrier probe height).
- **Safer `gps_exit` return:** on gentle bends during an active pass, waits until the return side clears (or `exit_angle >= 45°` / `4.5 s`) before returning to GPS.
- **Anticipatory GPS turn braking (Fast/Race):** smoothly slows before turns `≥ 25°` within `130 m` when driving `> 19 m/s` (`~68 km/h`), paired with a high-speed emergency braking cap above `~100 km/h` (`5.2` turning with `25%` power floor, `6.8` straight) to avoid spinouts.
- **Targeted traffic-light & rear reverse guard:** blocks any reverse speed on-road in `Street`/`Cruise` during red lights (`IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS` or `≥ 1.5 s` stopped with `> 12 m` clear ahead) and the first `2.5 s` of launch, plus blocks reversing into a vehicle behind (`< 8 m`) in all modes. Keeps off-road, post-collision (`8 s`), and blocked-ahead reversing free.

## Changelog (`v1.9.2-vise`)

- **Radar-only overtaking:** disabled GTA's blind built-in overtake flag (`0x40000`) during normal GPS cruise in `Cruise`, `Fast`, and `Race` (enabled only for radar-approved passes).
- **Curve & guardrail oncoming filters:** ignores distant oncoming hits (`≥ 40 m`) off the GPS route (`≥ 8.5 m`) or behind continuous highway barriers (2 blocked LOS probes).
- **Real pass-time check:** calculates full pass time before leaving GPS mode when a confirmed on-route oncoming car is visible.
- **Sustained confirmation & lane holding:** added `0.35 s` sustained clear check, `52 m` max trigger cap, and open-lane holding after passing (blinker off, returns on turns/exits, new obstacles `< 26 m`, or `45 s`).
- **Blink-pause latching:** holds active NPC turn signals for `1.5 s` across dark flashes, clearing immediately when the lane empties.
- **Idle cinematic camera fix (`v1.9.1-vise`):** exits cinematic camera once when Autodrive starts instead of fighting the idle camera every tick.

## Changelog (`v1.9.0-vise`)

- **Radar v1.2.1:** added real vehicle model dimensions (`GET_MODEL_DIMENSIONS` + `_GET_ENTITY_LOCAL_BOUNDING_BOX` fallback), OBB bumper-to-bumper gap projections, slope-aware vertical tolerance (`4.5 m` near → up to `22 m` on hills), and `200 m` oncoming scan range.
- **Oncoming safety:** removed the `103 m` oncoming cutoff in Luau and added `+25 m / +0.8 s` start hysteresis (`+8 m` for adjacent lanes) to eliminate start-then-abort flickers.
- **Smooth overtaking:** added speed-scaled start gap (`5.5 m` stopped up to `13 m`), pre-launch acceleration hold behind target car, close-range (`< 22 m`) GPS turn guard, grass/curb-tolerant lane check (`≥ 2` asphalt samples, `1.0 m` barrier probe), removal of direct mid-pass whip switches, and calmer cooldowns (`2.5–3.0 s`).
- **Corner push (Fast/Race):** gently pushes past a confirmed-stopped corner blocker when own lane is clear.
- **Exact kinematic queue stopping:** clamps speed cleanly from `22 m` down to a rock-solid `4.0 m` radar stop gap (prevents AI creep to ~1 m).
- **Arrival handling:** checks closer of raw waypoint or road-snapped destination (`≤ 28 m`) + `12 s` clear-road stopped backup within `55 m`.
- **Runtime safety:** added game-pause detection (`GET_GAME_TIMER`) and full driving-task cleanup on script unload/reload.

---

## Building `betterdriving-radar.asi` From Source

Requires **MinGW-w64** (`g++` with C++20 support) on Windows or Linux (`x86_64-w64-mingw32-g++`):

```bash
g++ -std=c++20 -O2 -Wall -Wextra -shared -static -static-libgcc -static-libstdc++ \
  -Ivise/radar \
  vise/radar/radar.cpp \
  -o betterdriving-radar.asi \
  -Wl,--kill-at
```

Produces a self-contained `.asi` DLL with zero external runtime dependencies exporting `vise_plugin_init` and `vise_plugin_shutdown`.

---

## Known Limitations

- **Aircraft & bicycles** are intentionally ignored (`kind_of == 0`).
- **Boat mode** uses fixed mode paces (`35 / 44 / 54 / 60 m/s`) and simple go-to + stop (no radar overtaking or parking).
- Because `free_ap` hands lane-change steering to GTA VI's native autopilot, very fast relative-speed approaches in dense traffic can occasionally require emergency braking (`collision_risk`).
- Reversing freely on public roads may allow occasional minor AI micro-reverses when starting at lights.
- The radar's model bounding box includes mirrors/margins, so a `0 m` radar gap typically corresponds to roughly `1 m` visually — `4.0 m` radar gap provides a natural ~4.5–5 m stop.

---

## Credits & License

- **[mirrox1337/better-driving](https://github.com/mirrox1337/better-driving)** — Original Better Driving mod (MIT License).
- **[letilav0/VISE](https://github.com/letilav0/VISE)** — VISE host, ABI headers (`vise.h` / `vise.hpp`), and Luau runtime.
- **Kerosene** — GPS-route autodrive flag (`0x4000000`) & recovery patterns for GTA VI 1.0.2.1.
- **ViceX / GotTwoApples / FasterMP / Exanety** — Verified GTA VI 1.0.2.1 offsets & native hashes.

Licensed under the **MIT License** (see [`../LICENSE`](../LICENSE)).
