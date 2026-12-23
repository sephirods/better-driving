# Better Driving — VISE Edition (GTA VI 1.0.2.1 / VODKA)

A heavily expanded **VISE Luau + C++20 Radar** fork of [mirrox1337/better-driving](https://github.com/mirrox1337/better-driving), built and live-tested on **GTA VI 1.0.2.1 (VODKA + VISE)**.

It preserves Better Driving's manual handling assists (steadying, road speed-limit hold, sturdy vehicle, bulletproof tyres, seatbelt, engine power multiplier) and replaces basic autodrive with a complete **GPS-route Autodrive + read-only C++20 vehicle radar (`betterdriving-radar.asi` v1.2.1)** featuring real vehicle model dimensions, bumper-to-bumper gap math, slope-aware oncoming detection, NPC turn-signal awareness, smart overtaking, kinematic queue stopping, automatic turn signals, garage-friendly parking, and boat navigation.

---

## Quick Install (Precompiled Release)

1. Download **`BetterDriving-VISE-v1.9.5-vise.zip`** from **[Releases](https://github.com/sephirods/better-driving/releases)**.
2. Extract it directly into your **VODKA** directory so the files land at:
   - `VODKA/scripts/betterdriving.luau`
   - `VODKA/plugins/betterdriving-radar.asi`
3. Launch GTA VI via VODKA with **VISE** (and `vise-menu` if you want the in-game settings menu via `Insert`).

> `betterdriving.luau` still loads without `betterdriving-radar.asi`, but smart overtaking, real vehicle-size gap math, NPC blinker awareness, oncoming detection, and radar collision braking require `betterdriving-radar.asi`.

---

## Controls

### Controller *(active in vehicles only — never affects `LB` on foot)*
| Input | Action |
|---|---|
| `LB + D-Pad Right` | Start Autodrive (last used mode) / wrap up (`Street → Cruise → Fast → Race → Street`) |
| `LB + D-Pad Left` | Start Autodrive (last used mode) / wrap down (`Race → Fast → Cruise → Street → Race`) |
| `LB + D-Pad Up` | Toggle manual steadying on / off |
| `LB + D-Pad Down` | Toggle manual road speed-limit hold on / off |
| `LT` / `RT` (Brake or Throttle) | Immediately cancel Autodrive and take back the wheel |

### Keyboard
| Key | Action |
|---|---|
| `Numpad 1` | Start / cycle Autodrive modes |
| `Numpad 2` | Toggle manual speed-limit hold |
| `Numpad -` | Pause / resume manual steadying |
| `S` (Brake) | Immediately cancel Autodrive |
| `Insert` | Open `vise-menu` → *Extensions & Custom Menus* → *Better Driving* |

---

## What Changed vs. Original Better Driving (Summary of Modifications)

### 1. Dynamic 4-Mode GPS Autodrive
Uses GTA VI's GPS-route cruise flag (`0x4000000`) to follow both manual map waypoints and active mission routes, updating live as speed limits change between city streets and highways:

| Mode | Speed Target | Traffic Lights | Overtaking Rules |
|---|---|---|---|
| **Street** | `100%` of live road limit | Obeys lights | Legal same-direction moving traffic only |
| **Cruise** | `+25%` over live road limit | Obeys lights | Legal same-direction moving traffic only |
| **Fast** | `+55%` over live road limit | Ignores lights | Can use oncoming lane when radar confirms wide clearance |
| **Race** | Unlimited (`60 m/s` AI pace) | Ignores lights | Can use oncoming lane when radar confirms wide clearance |

- **Live mode switching:** change modes on the fly without restarting the route.
- **Smooth power taper** near the mode speed ceiling.
- **Automatic turn signals** in `Cruise`, `Fast`, and `Race` ahead of upcoming GPS turns and during overtakes (`Street` leaves signals to the game).

### 2. Read-Only C++20 Vehicle Radar (`betterdriving-radar.asi` v1.2.1)
Built because GTA VI's sphere/closest-vehicle natives can fault on half-initialized pool slots in VODKA. The plugin performs **zero memory writes and zero hooks**:

- **Live vehicle pool scan at 10 Hz** via `ReadProcessMemory`.
- **Real vehicle dimensions (v1.2.0):** queries `ENTITY::GET_ENTITY_MODEL` + cached `MISC::GET_MODEL_DIMENSIONS` (falling back to `ENTITY::_GET_ENTITY_LOCAL_BOUNDING_BOX`) to measure exact vehicle length & width for cars, vans, motorcycles (~2 m), and semi trucks (~12–13 m). Projects oriented bounding boxes (OBBs) onto our car's forward/lateral axes so **every distance check uses real bumper-to-bumper gaps** instead of center-to-center guesses.
- **Slope-aware 200 m oncoming radar (v1.2.1):** vertical tolerance stays tight (`4.5 m`) inside `15 m` to ignore overpasses directly above/below, then opens with distance (`+0.14 * (|fwd| - 15)`, capped at `22 m`) so vehicles and tall trucks on hills/downslopes stay visible up to **`200 m`** ahead.
- **Live NPC turn-signal awareness:** reads indicator channels via `VEHICLE::_GET_LIGHTS_STATE` for the nearest vehicle ahead and adjacent lane cars, latching active signals for `1.5 s` across blink pauses (cleared immediately when the lane empties, and ignoring blinkers on confirmed-stopped cars so red-light queues don't falsely block passing).

### 3. Smart Overtaking & Safety Refinements
- **Radar-controlled overtaking only:** disables GTA's blind built-in overtake/weave flag during normal GPS cruise in `Cruise`, `Fast`, and `Race` so every lane change goes through the radar.
- **Sustained confirmation & hysteresis at start:** requires `0.35 s` of continuous clear radar readings before leaving GPS (trigger capped at `52 m`), plus extra margin over abort thresholds (`+25 m` / `~0.8 s` more oncoming closing distance, `+8 m` extra adjacent lane room, and `5.5 m` min stopped gap) and real pass-time math against visible on-route oncoming cars.
- **False-oncoming filters (curves & guardrails):** discards distant oncoming hits (`≥ 40 m`) that fall off the GPS curve (`≥ 8.5 m` lateral offset) or behind a continuous highway median/guardrail, keeping curved and divided multi-lane highways free of false aborts.
- **Open-lane hold after passing:** once a pass clears, turns the signal off and holds the open lane instead of immediately dropping back behind traffic on the GPS line — returning to normal GPS on upcoming turns/exits, new obstacles (`< 26 m`), arrival, or every `45 s`.
- **Pre-launch acceleration hold:** while still lined up directly behind the target car (`< 32 m`) and closing faster, engine power tapers gently until the nose pulls out into the clear lane.
- **No sudden mid-overtake whip:** if a pass lane becomes blocked or oncoming traffic enters, it aborts cleanly back into lane and respects calmer cooldowns (`lane_blocked`: `2.5 s`, `oncoming`: `2.8 s`, `stalled`: `3.0 s`).
- **Close-range & far-range GPS turn guard:** combines long-range (`≥ 22 m`) and cached close-range (`< 22 m`) turn detectors to block starting/switching overtakes and abort early (`gps_exit`) before corners and highway exits; on gentle bends during an active pass, waits for the return lane to clear (or `≥ 45°` / `4.5 s`) so the car isn't dropped back to GPS in the opposite lane.
- **Median-safe asphalt check + barrier LOS probe:** checks both overall asphalt majority and each lane column across the near strip so narrow grass medians dividing opposite carriageways are never crossed, while probing physical walls/low guardrails at `0.75 m` height (`2.5 m`, `7.5 m`, and `16.0 m` ahead).
- **Corner push (Fast/Race only):** when stopped (`< 4.3 km/h` for `1.8 s`) with your own lane clear right before a GPS turn (`≥ 25°`) blocked only by a **confirmed-stopped** (`< 3.6 km/h`) vehicle in the turn lane, gently pushes forward (`≤ 40 km/h`) around it to complete the turn.
- **Anticipatory GPS turn braking & high-speed stability (Fast/Race):** smoothly eases off and brakes in a straight line before upcoming GPS turns (`≥ 25°` within `130 m`, above `~68 km/h`), and caps emergency braking above `~100 km/h` (`5.2` while turning with a `25%` power floor, `6.8` straight) to prevent spinouts.
- **Targeted traffic-light & rear reverse guard:** in `Street` and `Cruise`, blocks reversing on-road during red lights and the first `2.5 s` of green-light launch when the lane ahead is clear (`> 12 m`) with no recent collision (`8 s`); in all modes, blocks reversing toward a vehicle behind (`< 8 m`). Real reversing off-road (garages/parking), after collisions, or when blocked ahead stays free.

### 4. Exact Kinematic Queue Stopping & Arrival Fixes
- **Distance-based stopping behind stopped traffic:** replaces soft force-only braking with a kinematic speed clamp (`v_max = sqrt(2 * 3.8 * rem)`) active from `22 m` down to **`4.0 m` radar gap** (~4.5–5 m visually). Holds `0 km/h` while the vehicle ahead stays stopped so GTA's AI can never creep forward into its bumper, and releases immediately once it moves.
- **Comfortable moving cushion:** eases throttle from `14 m` real gap (light braking below `10 m`) behind moving traffic, with low-speed physical braking active down to `~5.4 km/h`.
- **Reliable garage/curb arrival:** uses the closer of the raw waypoint pin or snapped road destination (`≤ 28 m`) to enter parking mode (still passes exact waypoint coords so driveways/garages work cleanly, with a `35 m / 10 s` safety cap), plus a **`12 s` backup** if halted with open road within `55 m` of the destination pin.

### 5. Runtime Safety (Pause & Hot-Reload)
- **Game pause detection:** monitors `MISC::GET_GAME_TIMER`; when frozen, holds script timers, controller/keyboard hotkeys, and physics forces (preventing queued forces or mode changes while paused, while keeping the `Insert` menu responsive).
- **Clean unload cleanup:** clears `TASK::CLEAR_PED_TASKS`, disables `_REQUEST_AUTOPILOT_DRIVE_FLAG`, turns off `_SET_AUTOPILOT_ACTIVE`, zeroes steer bias, clears blinkers, and resets engine power on script reload/unload so the AI never keeps driving unchecked after an edit.

---

## Vehicle Support Matrix

| Vehicle Type | Autodrive | Radar / Overtake / Braking | Turn Signals | Parking | Manual Steadying |
|---|---|---|---|---|---|
| **Cars & Quads** | Yes (4 GPS modes) | Yes | Yes (`Cruise+`) | Yes | On by default |
| **Motorcycles** | Yes (4 GPS modes) | Yes | Yes (`Cruise+`) | Yes | Off by default (toggle in menu) |
| **Boats** | Yes (`TASK_BOAT_MISSION`, fixed mode pace) | No | No | Stops at `15 m` | No |
| **Aircraft & Bicycles** | No (left to game) | No | No | No | No |

---

## Manual Assists & In-Game Menu

Open `vise-menu` (`Insert` → *Extensions & Custom Menus* → *Better Driving*) to configure and persist:
- **Steady launches & cornering** (`Off` / `Light` / `Strong`), plus optional **motorcycle steadying** (half strength) and **`+50%` rain boost**.
- **Part-throttle road speed-limit hold** (`Off` / `At the limit` / `+10%` / `+20%`) with full-throttle kickdown.
- **Engine power multiplier** (`Game's own` / `x1.25` / `x1.5` / `x2`).
- **Sturdy vehicle**, **bulletproof tyres**, and **seatbelt**.

---

## Deep Dive & Building From Source

See **[`vise/README.md`](vise/README.md)** for full technical documentation, radar JSON schema, verified GTA VI 1.0.2.1 natives/offsets, and MinGW-w64 compilation commands.

This repository also retains the original upstream Rust/PengVIn source under `src/` (`Cargo.toml`, `mod.toml`) from **[mirrox1337/better-driving](https://github.com/mirrox1337/better-driving)** for reference.

---

## License & Credits

- **[mirrox1337/better-driving](https://github.com/mirrox1337/better-driving)** — Original Better Driving mod & handling assist design (MIT License).
- **[letilav0/VISE](https://github.com/letilav0/VISE)** — VISE plugin host, ABI headers, and Luau runtime.
- **Kerosene** — GPS-route autodrive flag (`0x4000000`) & recovery patterns for GTA VI 1.0.2.1.
- **ViceX / GotTwoApples / FasterMP / Exanety** — Verified GTA VI 1.0.2.1 vehicle pool offsets, light-channel hashes, and dimension natives.

Licensed under the **MIT License** (see [`LICENSE`](LICENSE)).
