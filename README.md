# PebbleOpenNav

Turn-by-turn navigation on your Pebble watch, driven by your iPhone. The iPhone app plans
the route on OpenStreetMap data and follows you by GPS, even with the phone locked in a
pocket. The watch shows the next turn, how far away it is and when you'll arrive, and buzzes
before each turn.

It is built for riding a motorbike in a city like Hanoi, where a glance at the wrist beats a
phone on the handlebars. It works by car, bicycle or on foot too.

![PebbleOpenNav on Pebble Time 2, Pebble Round 2 and Pebble 2 Duo, light theme](docs/screenshots/watches-light.png)
![The same screens in the dark theme](docs/screenshots/watches-dark.png)

## Features

### On the watch
- **The next turn at a glance:** one of 20 turn icons, the distance to the turn, a short
  instruction, the distance and minutes left, and your ETA.
  Between updates the watch counts the distance down itself from your speed.
- **Ease-in to the next turn:** 25–45 m before a corner the icon changes to the next turn
  while the distance counts down to the corner, then the next turn's full screen takes over.
  At a standstill the current turn stays up.
- **Buzzes:** a short one for a new turn, a double nudge 100 m before it, a long one after a
  reroute, and a light tap on arrival. Never overlapping.
- **Light and dark themes**, switching at sunrise and sunset, and layouts made for each watch.

![Pebble Round 2: start, Connecting…, Disconnected and arrival screens](docs/screenshots/round-states.png)

### On the iPhone
- **Search with Apple Maps:** suggestions as you type, tappable places with a **Go** button,
  and house-number addresses from OpenStreetMap (Photon).
- **Routes for motorbike, car, bicycle or walking** from Valhalla:
  - follows time rules on roads (e.g. no motorbikes at rush hour);
  - picks the route with the fewest turns among those at most 5% slower;
  - on a reroute, keeps you off the road you just turned down;
  - goes quiet when a reroute brings back the same turns.
- **Works in your pocket:** background GPS keeps guiding with the phone locked. A Live
  Activity shows on the Lock Screen and in the Dynamic Island.
- **Pebble section:** the watch's connection, the watch theme, **Share Trip Log** (a CSV of
  the last five trips), and both apps' versions, with a note when the watchapp is too old.

### Alpha-feature branch (`alpha-feature`, not on `main`)

Watch-first upgrades designed around keeping the phone pocketed — see `docs/UX-REVIEW.md`,
`docs/ALPHA-FEATURE-FEASIBILITY.md`, and `docs/ALPHA-REVIEW-AND-PLAN.md`:

- **Speeding caption:** speed limits load asynchronously via Valhalla `/trace_attributes`
  (`edge_walk` + merged zones) without blocking trip starts or reroutes. With a configurable
  tolerance (default **+5 km/h**), sustained overspeed (10 s on long zones, immediate on short
  ones) triggers a triple-short buzz + speaker chime and swaps the bottom caption to
  `▲ 54 km/h` / `Limit 50` (VI: `Giới hạn 50`) — automatically yielding back to the street or
  roundabout exit name within 70 m of a maneuver.
- **Camera ahead:** when a mapped camera is inside its ~15 s alert window, the top zone turns
  amber (`emery` also tints the night backlight amber, fading to red for speeding or link loss)
  and swaps minutes for `[camera] 290m` (auto-hiding ETA on narrow screens when needed).
- **Hands-free wrist hardware cues:** automatic backlight wake (`light_enable_interaction`) on
  alerts across all 7 watches, RGB backlight tinting on **Pebble Time 2**, short synthesized
  chimes on **Pebble Time 2** & **Pebble 2 Duo** (toggleable on phone), speed-aware approach
  buzzes (50–150 m), and corner text after 3 s stopped in `ToCorner`.
- **Two-tap companion:** remembers transport mode, speaker chimes, speed margin, and last 4
  recent destinations, hides setup controls during navigation, and streams instant updates over
  local WebSocket (`/ws`) while preserving Bluetooth `Tick` wakeups for iOS background resilience
  and bundling a Pebble Mobile App 2.0+ plugin (`src/plugin/index.js`, Manifest v2).

The screenshots below are real QEMU emulator captures (the mock server serving a
54 km/h step in a 50 limit, then a camera 300 m ahead):

![Speeding caption on Pebble Time 2 (emery)](docs/mockups/emu-speeding-emery.png)
![Speeding caption on Pebble 2 Duo (flint, black and white)](docs/mockups/emu-speeding-flint.png)
![Speeding caption on Pebble Round 2 (gabbro)](docs/mockups/emu-speeding-gabbro.png)
![Camera ahead on Pebble Time 2 (emery): amber top zone, camera token in the status bar](docs/mockups/emu-camera-emery.png)
![Camera ahead on Pebble 2 Duo (flint, black and white): inverted top zone, camera token](docs/mockups/emu-camera-flint.png)
![Camera ahead on Pebble Round 2 (gabbro)](docs/mockups/emu-camera-gabbro.png)

## How it works

```
 iPhone                                                                            Pebble
┌───────────────────────────┐   127.0.0.1:8765      ┌─────────────────────────┐  BT  ┌──────────┐
│ PebbleOpenNav             │ ◀─ WS /ws & /step ──  │ Pebble iPhone app       │ ◀── │ watchapp │
│ GPS · route · guidance    │ ── next step / push ─▶ │ (PKJS + Plugin)         │ ──▶ │          │
└───────────────────────────┘                       └─────────────────────────┘     └──────────┘
```

PebbleOpenNav places each GPS fix on the route and serves the next step on a loopback server
only the phone can reach (`http://127.0.0.1:8765`). The watchapp's JavaScript upgrades to a
local WebSocket for instant pushes while awake and relies on the watch's adaptive `Tick`
messages to wake iOS backgrounded JS cleanly via `/step`. Your coordinates never reach the
watch. The full contract is in [PROTOCOL.md](PROTOCOL.md).

## Install

You need an iPhone with iOS 17+, a Pebble paired with the Pebble app, and a Mac or PC to
sideload with.

1. Download **PebbleOpenNav.ipa** and **navwatch.pbw** from the latest release or GitHub
   Actions artifacts ([`build-ipa.yml`](.github/workflows/build-ipa.yml) &
   [`build-watch.yml`](.github/workflows/build-watch.yml)).
2. Sideload `PebbleOpenNav.ipa` with [Sideloadly](https://sideloadly.io) or [AltStore](https://altstore.io).
   Turn on **Settings → Privacy & Security → Developer Mode**. With a free Apple ID the app
   must be re-signed every 7 days.
3. Allow location, with **Precise Location** on.
4. Install `navwatch.pbw` by opening it with the Pebble app.
5. Search for a place, tap **Go**, open **PebbleOpenNav** on the watch, and pocket the phone.

Current versions on this branch: iPhone app **v0.7.0**, watchapp **v0.8.0** (alpha; `main`
is v0.5.1). Each app is released on its
own; the footer asks for a watchapp update only when the iPhone app needs a newer one.

## Build it yourself

**iPhone app:** pushing changes under `navapp/` runs `navsim --alpha`, `typecheck.sh`, and
builds an unsigned `.ipa` on GitHub Actions
([`build-ipa.yml`](.github/workflows/build-ipa.yml), Xcode 26). Locally, with Xcode 26 and
XcodeGen:

```bash
navapp/scripts/build-ipa.sh
```

**Watchapp:** changes under `navwatch/` build `navwatch.pbw` automatically in
[`build-watch.yml`](.github/workflows/build-watch.yml), or locally with the
[Pebble SDK](https://developer.repebble.com) (`4.44`):

```bash
cd navwatch && pebble build
```

The turn icons are drawn in `design/icons/`. After changing them, regenerate the bitmaps:

```bash
python3 navwatch/tools/build_icons.py
```

**Testing without a ride:**
- [`navwatch/mock_server.py`](navwatch/mock_server.py) plays a scripted trip to the watch
  emulator (see [`navwatch/README.md`](navwatch/README.md)).
- [`navsim`](navapp/Tools/navsim/main.swift) runs the app's guidance on a Mac against real
  Valhalla routes, and `--replay` feeds a shared trip log back through it.

## Supported watches

| Watch | Platform | Layout |
|---|---|---|
| Pebble Time 2 | `emery` | colour, large text |
| Pebble Round 2 | `gabbro` | colour, round, large text |
| Pebble 2 Duo | `flint` | black and white |
| Pebble Time, Time Steel | `basalt` | colour |
| Pebble Time Round | `chalk` | colour, round |
| Pebble 2 | `diorite` | black and white |
| Pebble, Pebble Steel | `aplite` | black and white |

## Project layout

| Path | What it is |
|---|---|
| `navapp/Sources/Core/` | Routing, guidance, turn texts, the local server, trip logs (shared with `navsim`) |
| `navapp/Sources/App/` | The iPhone app (SwiftUI, MapKit) |
| `navapp/Sources/Widget/` | The Live Activity |
| `navwatch/src/c/`, `navwatch/src/pkjs/` | The watchapp, and its JavaScript |
| `design/` | Watch layout spec and icon designs |
| `docs/` | Feature studies, UI mockups and emulator screenshots |
| `tools/camera-dataset/` | Camera dataset builder (OpenStreetMap → JSON) |
| `PROTOCOL.md` | The phone ↔ JavaScript ↔ watch contract |

A version of the iPhone app with Google Maps as a second map source (needs your own API key
on a Google Cloud project with billing) is kept on the `google-maps` branch. Its builds are
labelled with `-a`, e.g. v0.7-a.

## Privacy

No accounts, analytics or servers of our own. Apple receives searches (MapKit),
[Photon](https://photon.komoot.io) receives house-number searches, and the public Valhalla
server receives your position and destination when a route is calculated. GPS runs only
during a trip. Trip logs stay on the phone until you share them.

## Limitations
- iPhone only, and sideloaded rather than on the App Store.
- Routing needs internet and uses a free public server without guarantees.
- No traffic data in routing: traffic shows on the map, but routes and ETAs don't use it.
- Alpha branch only: speed limits depend on the public Valhalla server answering
  `/trace_attributes`; where it has no limit, the watch simply stays quiet. Camera data is
  a spike (8 mapped cameras in greater Hanoi), not enforcement coverage.

## Credits
Map data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors (ODbL).
Routing by [Valhalla](https://github.com/valhalla/valhalla) on the [FOSSGIS](https://www.fossgis.de)
server, address search by [Photon](https://github.com/komoot/photon), map and place search by
Apple MapKit. Built on [PebbleOS](https://github.com/coredevices/pebbleos) and the Pebble SDK.
The map's ⓘ button in the app lists these with their terms.

## License

[MIT](LICENSE)
