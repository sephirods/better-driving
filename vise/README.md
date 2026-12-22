# Better Driving — VISE Edition (GTA VI 1.0.2.1 / VODKA)

A full **VISE Luau + C++20 Radar** port and overhaul of [mirrox1337/better-driving](https://github.com/mirrox1337/better-driving) built and live-tested on **GTA VI 1.0.2.1 (VODKA + VISE)**.

It keeps all of Better Driving's signature manual handling improvements (steadier launches & corners, rain assistance, speed-limit hold, sturdy vehicle, bulletproof tyres, seatbelt, engine power multiplier) and adds a complete **GPS-route Autodrive system with a read-only C++ vehicle radar** for smart overtaking, NPC turn-signal awareness, collision safety, automatic turn signals, garage/curb parking, and boat navigation.

---

## Features

### 1. Dynamic 4-Mode GPS Autodrive
Follows both **manual map waypoints** and **active mission GPS routes**, adapting dynamically to the live speed limit of every city street and highway:

| Mode | Speed | Traffic Lights | Overtaking Rules |
|---|---|---|---|
| **Street** | Exact road speed limit (`100%`) | Obeys lights | Legal same-direction moving traffic only |
| **Cruise** | `+25%` over current road limit | Obeys lights | Legal same-direction moving traffic only |
| **Fast** | `+55%` over current road limit | Ignores lights | Can use oncoming lane when radar confirms wide clearance |
| **Race** | Unlimited | Ignores lights | Can use oncoming lane when radar confirms wide clearance |

- **Live mode switching:** switch between `Street`, `Cruise`, `Fast`, and `Race` on the fly without restarting your route.
- **Automatic turn signals** in `Cruise`, `Fast`, and `Race` ahead of upcoming GPS turns and during overtakes (`Street` uses the game's own).
- **Smooth arrival & bounded parking:** slows smoothly on approach, pulls cleanly into driveways/garages at the exact waypoint, and includes a **35 m / 10 s safety cap** so unreachable downtown buildings never make the car wander away.
- **Boat support:** automatically switches to boat navigation and stops smoothly at the destination.

### 2. Smart Overtaking + Read-Only C++ Vehicle Radar (`betterdriving-radar.asi`)
Because GTA VI's built-in proximity natives (`GET_CLOSEST_VEHICLE`, `GET_RANDOM_VEHICLE_IN_SPHERE`) can crash on half-initialized pool slots in VODKA, this edition includes a lightweight, read-only C++20 VISE plugin (`betterdriving-radar.asi`) that:

- Safely scans the live vehicle pool at **10 Hz** via `ReadProcessMemory` (zero memory writes, zero hooks).
- Tracks relative lane corridors (own lane `±1.45 m`, adjacent left/right lanes `1.55–4.85 m`, rear guard `±2.85 m`).
- Reads **live NPC turn signals** (`VEHICLE::_GET_LIGHTS_STATE`) so autodrive avoids overtaking on the side a car ahead is signaling to turn into, and avoids entering a side lane whose NPC is signaling to merge in.
- **Instant abort** on oncoming traffic, blocked lanes, or mid-overtake collision risk.
- **Emergency collision braking** for same-direction, oncoming, and crossing traffic + comfortable ~2.5–3 m stopping gap behind stopped traffic at red lights.
- **Smart reverse guard:** stops unwanted AI micro-reversing at red lights on public roads while still allowing free reversing in parking lots, garages, driveways, or after a collision (unless a vehicle is behind you).

### 3. Manual Driving Assists (Better Driving 1.7.4)
- **Steady launches & steady cornering** (`Off` / `Light` / `Strong`), with optional motorcycle support and `+50%` rain boost.
- **Part-throttle road speed-limit hold** (`Off` / `At limit` / `+10%` / `+20%`), with full-throttle kickdown.
- **Engine power multiplier** (`Game's own` / `x1.25` / `x1.5` / `x2`).
- **Sturdy vehicle**, **bulletproof tyres**, and **seatbelt**.
- Full **vise-menu** integration (`Insert` → *Extensions & Custom Menus* → *Better Driving*), persisted via `vise.storage`.

---

## Installation

### Quick Install (Precompiled Release)
1. Download the latest `BetterDriving-VISE-*.zip` from the **[Releases](https://github.com/sephirods/better-driving/releases)** page.
2. Extract it into your **VODKA** folder so the files land at:
   - `VODKA/scripts/betterdriving.luau`
   - `VODKA/plugins/betterdriving-radar.asi`
3. Launch GTA VI via VODKA with **VISE** (and `vise-menu` for the in-game settings menu).

> **Note:** `betterdriving.luau` still works on its own if `betterdriving-radar.asi` is omitted, but smart overtaking, NPC blinker awareness, rear-collision reverse guard, and radar emergency braking require `betterdriving-radar.asi`.

---

## Controls

### Controller (in vehicle only — never interferes with `LB` on foot)
- **`LB + D-Pad Right`** — Start Autodrive (`Street`) / step speed up (`Street → Cruise → Fast → Race → Off`)
- **`LB + D-Pad Left`** — Start Autodrive (`Race`) / step speed down (`Race → Fast → Cruise → Street → Off`)
- **`LB + D-Pad Up`** — Toggle steadying on / off
- **`LB + D-Pad Down`** — Toggle manual road speed-limit hold on / off
- **`LT` (Brake)** — Immediately cancel Autodrive and take back the wheel

### Keyboard
- **`Numpad 1`** — Start / cycle Autodrive modes
- **`Numpad 2`** — Toggle manual speed-limit hold
- **`Numpad -`** — Pause / resume steadying
- **`S` (Brake)** — Cancel Autodrive
- **`Insert`** — Open `vise-menu` → *Extensions & Custom Menus* → *Better Driving*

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

## Credits & License

- **[mirrox1337/better-driving](https://github.com/mirrox1337/better-driving)** — Original Better Driving mod & handling assist design (MIT License).
- **[letilav0/VISE](https://github.com/letilav0/VISE)** — VISE plugin host, ABI headers (`vise.h` / `vise.hpp`), and Luau runtime.
- **Kerosene** — GPS-route autodrive flag (`0x4000000`) & recovery patterns for GTA VI 1.0.2.1.
- **ViceX / GotTwoApples / FasterMP** — Verified GTA VI 1.0.2.1 vehicle pool offsets & light-channel hashes.

Licensed under the **MIT License** (see [`LICENSE`](../LICENSE)).
