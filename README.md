# Better Driving — VISE Edition (GTA VI 1.0.2.1 / VODKA)

> **Looking for the GTA VI VODKA + VISE Luau + Smart Radar Autodrive fork?**
> See **[`vise/README.md`](vise/README.md)** for installation, controls, features, and C++ radar build instructions.
>
> Ready-to-install packages (`betterdriving.luau` + precompiled `betterdriving-radar.asi`) are published under **[Releases](https://github.com/sephirods/better-driving/releases)**.

---

# Better Driving for PengVIn

A native [PengVIn](https://radicle.network/nodes/iris.radicle.network/rad:z2K8fticzSEZb5PF9YDFk2GHY3V3b) mod for
GTA VI (title 1.0.2.1) for the vehicle you drive.

Everything applies only to a vehicle you drive yourself: as a passenger nothing is touched.

Settings are under Pause → Settings → PengVIn → Mods.

| Setting | What it does | Default |
|---|---|---|
| Steady launches | Catches the tail when you pull away hard: a push against the sideways speed, whole up to 29 km/h and gone by 50 | Light |
| Steady cornering | Takes the snap out of small slides in fast corners (up to 8 degrees, gone by 25). A slide you provoke with the handbrake or by lifting off is left alone | Light |
| Steady motorcycles too | Half the push of a car, for motorcycles; pedal bicycles are left alone | Off |
| More help in the rain | Up to half as much again on a wet road | On |
| Engine power | More pull from the engine: x1.25, x1.5 or x2 | Game's own |
| Sturdy vehicle | Axles hold, wheels stay on and the engine does not wear out | On |
| Tyres never burst | Bullets and kerbs leave the tyres whole | Off |
| Seatbelt | You are never thrown off a bike or out through the windscreen | On |

## Autodrive

Two actions, unbound until you bind them (Settings → PengVIn → Controls):

- **Autodrive: cruise**: the game's own driver takes the wheel and drives you around.
- **Autodrive: to the waypoint**: it drives you to the map waypoint and says when you have arrived.
  While autodrive drives, steadying, the speed limit and the Sport gearbox are off: the game's driver is left alone.

It obeys the lights and goes round other cars, at the pace you set (Calm, Normal or Fast: about 55, 70 or 110 km/h).
Press the action again, **brake** (left trigger), or leave the vehicle to take over.

## Sport gearbox

**Gearbox** (Game's own, Sport; default Sport): the game's automatic gearbox shifts up early on part throttle. Sport
keeps the gear until the revs reach a mark that rises with the throttle: 35 % of the redline with the throttle just
open, 85 % floored. First gear, reverse, coasting and shifts under way are left to the game. Cars only.

It works by lowering the "highest gear allowed" in the car's gearbox to the gear engaged while a gear is held, and
putting the game's own value back afterwards. The gearbox's fields are facts learnt from Driving Overhaul's source.

## Following the speed limit

**Follow the speed limit** (Off, At the limit, +10 %, +20 %; default At the limit): on part throttle the engine is
eased off as you near the speed limit of the road you are on, so the vehicle settles at it. Floor the throttle (the
last tenth of its travel) and it lets go, like a kickdown. Only the engine is eased, never the brakes: over the
limit, or downhill, the vehicle coasts. Off roads, or where the game gives no believable limit, nothing is held.
Works with a controller and a keyboard.

## Known in 1.7.4

- **The Sport gearbox is not yet confirmed in the game.** 1.7.4 moves its fields to where a test drive showed them.
  The mod checks that what it reads looks like a gearbox before it writes, and otherwise leaves it to the game and
  logs what it read. Set *Gearbox* to *Game's own* if shifting feels wrong.

## For HUD mods

With **Tell HUD mods** on (the default), Better Driving writes what it is doing to
`<mods>/.pengvin/data/better-driving/hud-state.txt`: when something changes, and every two seconds as a sign of life.
Pulse Dash (a ViceHook speedometer) shows it. Version 1 of the file, one `key=value` a line (the
format is `shared_text` in `src/logic.rs`, with a test that pins it):

| Key | Values |
|---|---|
| `v` | `1` |
| `beat` | rises with every write: a file whose beat stands still is left over |
| `driving` | `1` while you drive a vehicle the mod works on |
| `gearbox`, `holding` | `game` or `sport`; `1` while Sport holds a gear |
| `limit`, `limit_ms`, `limiting` | `on`/`off`; the road's limit in m/s (`0.0`: none here); `1` while the engine is eased off |
| `steady`, `steadying` | `on`/`off`; `1` if it pushed within the last half second |
| `auto` | `0` off, `1` cruising, `2` to the waypoint |
| `power` | the engine power chosen, `1.00` for the game's own |

Keys are only ever added; a reader should skip what it does not know.

## Steadying

This is not a "GTA V feel" mod. The car keeps the game's own weight, body roll, power, gearing and top speed, and it
still slides. The steadying only ever works against the sideways speed, in proportion to it and under a ceiling
(Light: at most 4 m/s² pulling away and 2.5 in corners), so it takes the snap out of a slide, not the slide.

One action, unbound until you bind it: **Steadying on or off**, to feel the difference against the game's own
handling. Once a minute of driving the mod's log says how many frames it steadied and the strongest push.

A pulled handbrake always gets the slide it asks for. It applies to cars and quads (and motorcycles if you turn that on), while all wheels are on the road. It stays out of jumps, reverse and big slides, and
rests for half a second after the vehicle hits something.

## State

Passes its unit tests; **not yet proven in the game**: the sideways push, the speed-limit reading and the gearbox
fields are taken from other mods' findings and have not been seen working here. The Sport gearbox writes one value
in the game's memory, after checking the place looks like a gearbox. Everything runs inside PengVIn's fault guard: a fault turns
the mod off for that run and is written to the mod's log. Switches set on a vehicle stay on it after you leave it.

## Build and install

With PengVIn's source in a folder named `PengVIn` beside this one (or its path set in `Cargo.toml`):

```bash
cargo test
cargo build --release
```

Put `mod.toml` and `target/release/libbetter_driving.so` in `~/.local/share/PengVIn/mods/better-driving/`.

The steadying follows what the Vikings Handling mod's page describes doing; the numbers are this mod's own and
none of its code or files were used. How to read the driver's throttle and handbrake, and that engine power
below 1 cuts the engine, are facts learnt from [Driving Overhaul](https://github.com/atef1995/gta6-driving-overhaul)'s
source (GPL-3.0); none of its code is here.

MIT licence for the source; a built library links PengVIn's GPL-3.0-or-later `pengvin-mod` crate.
