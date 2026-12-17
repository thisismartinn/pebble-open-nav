# Alpha-feature feasibility: Speed limits, camera alerts & watch-first UX on PebbleOpenNav

Branch: `alpha-feature` (from `main` v0.6.1 / watchapp v0.5.1).
Current implementation targets: iPhone app `v0.7.0` / watchapp `v0.8.0`.
Pebble source: this repo (`PROTOCOL.md`, `navapp/`, `navwatch/`).

Verdicts: ✅ already equivalent · 🟢 implemented/prototyped on this branch ·
🟡 portable with effort (mostly phone-side) · 🔴 not feasible on Pebble
hardware/protocol shape · ⚫ out of scope by design in this project.

## TL;DR

Most turn-by-turn essentials for a wrist glance already exist here in a lean
form (routing, time rules, rerouting, Live Activity, EN/VI). The headline
safety additions — **speed limits along the route with sustained overspeed
captions/buzzes/chimes, plus camera-ahead top-zone cues and hands-free backlight
tinting** — are implemented on this branch against public Valhalla + OSM data.

The rest splits into: phone-side niceties that are straightforward SwiftUI
work (recents, persisted options, avoid toggles, voice announcements, link
import); things limited by *data* rather than engineering (OSM `maxspeed` and
`speed_camera` completeness in Vietnam); and things out of scope for Pebble
hardware or this project's privacy-first design (no accounts, no ads, no backend
servers).

## 1. Already equivalent ✅

| Feature | PebbleOpenNav today |
|---|---|
| Turn-by-turn: icon, distance, street name, secondary line | 20 watch icons, distance countdown (dead-reckoned between polls), ≤90-byte instruction, remain km/min + ETA in the top bar |
| Route alternatives | Valhalla alternates fetched in parallel; auto-picks fewest turns within 5% of a rush-hour-aware reference route |
| Vehicle profiles: motorbike/car/bicycle/walking, motorbike avoids expressways | `motor_scooter` / `auto` / `bicycle` / `pedestrian` costings (persisted) |
| Traffic-rule (time-of-day) compliance | Depart-now reference route keeps time rules (e.g. rush-hour motorbike bans) |
| Rerouting when off route | 2 fixes >25 m off-route; refused-road exclusion; same-turns reroute suppression; race-safe request tracking |
| Background guidance, phone locked | Background GPS + Live Activity (Lock Screen / Dynamic Island) |
| "Quiet when nothing changes" | Same-turns reroutes keep `stepId`s, so no spurious buzz |
| Arrival states | Clean centered arrival screen vs stopped-on-phone end screen |
| Search, recents, tapped-place Go | Apple MapKit suggestions + recent destinations + PlaceCard Go; Photon for house numbers |
| Diagnostics/trip log sharing | Share Trip Log (CSV with speed limit + camera distance columns, last 5 trips) + `navsim --replay` |

## 2. Implemented on this branch 🟢 — speed limits, camera alerts & watch cues

What the branch does (`navapp/` v0.7.0 + `navwatch/` v0.8.0):

- **Phone (`navapp`):** `OpenMapServices.speedLimits(for:costing:)` runs
  asynchronously after route start (never blocking routing or reroutes) using
  Valhalla `/trace_attributes` (`edge_walk` + shape indices onto
  `route.cumulative`, with sampled `map_snap` fallback), merging adjacent equal
  limits and filtering `255` sentinels. `Guidance` defaults to a **+5 km/h**
  margin (selectable on the phone: Exact / +5 / +10 km/h), precomputes directional
  camera matches on the route, clears stale alerts when holding off-route, and
  exposes live state via both `GET /step` and RFC 6455 `WS /ws` (`StepServer`).
- **Watch (`navwatch` v0.8.0):** uses `manifestVersion: 2` (`LocalNetwork`
  permission) and bundles `src/plugin/index.js` alongside hybrid WS+HTTP PKJS.
  Sustained speeding buzzes three times (with speaker chimes on `emery`/`flint`)
  and swaps the bottom caption to `▲ current km/h` / `Limit N` (yielding back
  to the turn instruction within 70 m of turns/roundabouts). Camera ahead tints
  the top bar amber (B/W flash timer on 1-bit watches), swaps minutes for
  `[cam] 290m`, and drops ETA on collision. `light_enable_interaction()` wakes
  the screen on alerts (`emery` also tints night backlight amber/red).
  Inbox size is 17 tuples / 274 bytes (`Sound` key included).
- **Alert policy models** (pure Swift, checked in `navsim --alpha`):
  `SpeedAlert.state` incl. configurable margin, `SustainedSpeedingTracker`,
  `CameraAlert`, `GuidanceUpdate.holding`, `Polyline.encode`, `fewestTurns`,
  and `valhallaText`.

## 3. Maneuver taxonomy ✅

Valhalla maneuvers map directly onto PebbleOpenNav's 20 watch icons (`WatchManeuver`),
preserving roundabout turn-angle calculation (`Route.turn`) for right-hand traffic.
The temporary exploratory maneuver mapper (`GNavManeuverMap`) was removed once
Valhalla's native taxonomy proved sufficient.

## 4. Portable with effort 🟡 (phone-side unless noted)

| Feature | Sketch | Effort |
|---|---|---|
| Avoid toggles (ferries, expressways for car, tolled roads) | Valhalla costing options in `routeRequest` + settings toggles | S |
| Personal camera pins & GeoJSON/CSV import | Local pin persistence + watch button or phone map tap | M |
| Current-limit HUD without a route | Periodic `/trace_attributes` around the GPS position when idle (battery/server-load throttle needed) | M |
| Phone voice announcements | `AVSpeechSynthesizer` reading the already-parsed `verbal*Instruction` fields | M |
| Route-choice picker | Surface the alternates PebbleOpenNav already fetches instead of only auto-picking; Live Activity unchanged | M |
| In-app test ride / simulation | Reuse navsim's simulated-drive loop in-app | M |
| Google Maps link / coordinates / Plus Code import + share extension | Pure-Swift parsers phone-side; share appex via XcodeGen (like the Widget) | M |

## 5. Blocked by data 🔴 (engineering is done; the dataset isn't)

- **Camera alerts** (speed, red-light, bus-lane, phone-use, …): alert
  *policy* and watch display are implemented, and `tools/camera-dataset/`
  extracts OSM nodes cleanly, but public OSM coverage in Vietnam is still
  incomplete (8 mapped cameras in greater Hanoi). `Map Data` (ⓘ) discloses this
  limitation explicitly.
- **Road-sign layer** (community catalog + spoken bans): OSM `traffic_sign`
  coverage in Vietnam is far from route-complete.
- **Traffic-aware routing/ETA:** MapKit traffic shows on the phone map but
  no free routing source here consumes it; noted as a limitation in README.

## 6. Not feasible on Pebble 🔴

- **Map pictures / junction renderings on the watch:** the protocol
  intentionally carries only scalars/text (≤274 B AppMessage inbox, coordinates
  never leave the phone), watch RAM is tight (one icon in memory on aplite),
  and seven display families would each need layouts. Text+icon+buzz is
  Pebble's equivalent.
- **Offline maps & navigation without the phone:** Pebble has no GPS and
  cannot run Valhalla.
- **On-watch voice models:** bundling heavy offline TTS voice models into a
  sideloaded app bundle is disproportionate; phone-side TTS (§4) or built-in
  speaker chimes cover alerts cleanly.
- **16 languages:** non-Latin scripts without watch system font packs are not
  available; EN/VI is the practical baseline.

## 7. Out of scope by design ⚫

GNav's account/premium/community stack — Sign in with Apple/Google accounts,
lifetime StoreKit paywall gating navigation, FCM announcements, moderated
sign/camera/incident contributions with App Attest, Huawei Wear Engine /
Zepp companion apps — conflicts with this project's stated stance (README:
*"No accounts, analytics or servers of our own"*; sideloaded, free Apple ID).
Recommend keeping it that way regardless of feasibility. (Pebble *is* the
watch here; Huawei/Zepp support answers a question this repo doesn't ask.)

## 8. Suggested order after alpha

1. Emulator/hardware pass on the speeding flash+buzz; decide numeric limit
   display (§4) and margin UI; throttle/cache the limits fetch per reroute.
2. Avoid toggles + voice announcements (both small, phone-only).
3. Favourites/recents, route picker, link import.
4. Camera dataset spike (measure OSM `speed_camera` coverage on real Hanoi
   routes before writing any watch code).

## 9. Full catalogue: every feature that is possible here

Effort: S ≈ hours–a day, M ≈ days, L ≈ a week+. "Key" = a new optional
AppMessage key (append-only, like `SpeedLimit`).

### A. Navigation core (phone-side, no protocol change)

| Feature | Note | Effort |
|---|---|---|
| Avoid ferries / expressways / tolls toggles | Valhalla costing options in `routeRequest` | S |
| Alert-margin setting (+km/h) | Phone setting feeding `SpeedAlert` | S |
| Favourites, recents list, Home/Work pins | On-device only, SwiftUI | S–M |
| Trip history (past routes, re-Go) | TripLog already records trips | S |
| Scheduled departure (arrive-by / leave-at) | Valhalla `date_time` types beyond depart-now; time rules follow | M |
| Multi-stop routes / waypoints | Valhalla `locations[]` already; UI + leg switching in Guidance | M–L |
| Route-choice picker | Alternates already fetched; surface them instead of auto-pick only | M |
| Keep-screen-on toggle during trip | One `UIApplication.isIdleTimerDisabled` switch | S |
| Test-ride simulation mode in-app | Reuses navsim's simulated-drive loop | M |

### B. Watch display (small new keys, layout work is the cost)

| Feature | Note | Effort |
|---|---|---|
| Numeric speed-limit badge | Data now arrives; top bar needs a spot per display family | M |
| Current-speed readout | `Speed` already sent every step; watch just doesn't draw it | M |
| Next-next turn preview | New keys `NextManeuver`/`NextDistM`; distinct from ToCorner ease-in | M |
| Camera alert (kind + distance) | Keys `AlertKind`/`AlertDistM` + dataset (§10) + optional camera icon via `build_icons.py` | M* |
| Sign-ahead warning (e.g. no-entry, speed limit drops) | Same keys, dataset (§10) | M* |
| Button interaction (SELECT = acknowledge/dismiss alert, DOWN = repeat instruction) | Watch currently registers no click handlers; all Pebbles have buttons | S–M |
| Sketched junction mini-map | Phone sends ~10–20 relative points of the route ahead; watch draws lines. Protocol redesign + RAM care on aplite; poor man's version of GNav's map frames | L |
| Buzz-pattern / band-invert settings | Phone setting pushed as a key, like Theme | S |

### C. Phone experience (no watch change)

| Feature | Note | Effort |
|---|---|---|
| Voice announcements (turns, limits, alerts) | `AVSpeechSynthesizer`; `verbal*Instruction` already parsed | M |
| Google Maps link / Plus Code / coordinates import | Pure-Swift parsers | M |
| Share extension (share a place/link into the app) | Second appex target via XcodeGen, like the Widget | M |
| POI categories along route (fuel, charging, food) | MapKit/Photon category search biased to the route corridor | M |
| VinFast showrooms/chargers with live port counts | Public locator endpoints GNav uses; fragile, brand-specific | M |
| Offline map tiles on the phone | MapLibre + PMTiles replaces MapKit stack — architectural, conflicts with sideload simplicity | L |
| Dark/light map follows watch theme | Cosmetic sync | S |

### D. Dataset-dependent (engineering easy, data is the work) — see §10

| Feature | Data source reality |
|---|---|
| Speed-camera / red-light alerts | OSM: **8** `highway=speed_camera` nodes in greater Hanoi (measured 2026-12-15) — essentially empty; needs §10 |
| Road-sign warnings (prohibitions, limits, hazards) | OSM `traffic_sign` nodes: **284** in the same bbox, also sparse. GNav's 75-code catalog needs its own collection |
| `maxspeed` fallback where Valhalla has none | OSM ways with `maxspeed`: 12,917 of 193,110 highway ways (~7%) — explains the 0-limit stretches in §2 |
| Traffic-aware ETA/routing | No free source in this stack; MapKit traffic is display-only here |
| Lane guidance | Not in Valhalla `/route` maneuvers — data-blocked |

### E. Possible technically, against this project's identity

Shared camera/incident database with a server, user accounts with synced
favourites, push announcements, in-app purchases (needs paid distribution).
All doable in the abstract; all contradict README's *"No accounts,
analytics or servers of our own"*. Listed for completeness, not recommended.

### F. Impossible on Pebble hardware

Watch map *images* at usable fidelity, offline/on-watch navigation (no GPS,
no routing engine on-watch), watch voice output, touch gestures, >2
watch languages with system fonts, on-watch search.

## 10. Camera dataset design (the §9D item, concretely)

### Measured starting point (greater Hanoi bbox 20.9–21.25, 105.6–106.1)

| OSM object | Count |
|---|---|
| `highway=speed_camera` nodes | **8** |
| `traffic_sign` nodes | 284 |
| highway ways | 193,110 |
| ways with `maxspeed` | 12,917 (~7%) |

Conclusion: an OSM-only camera layer would alert on almost nothing in
Hanoi today. The dataset has to be *built*, in layers:

### Layer 1 — personal pins (ship first, zero data risk, no server)

- Long-press / tap on the phone map → "Add camera" (kind picker) → stored
  on-device (SwiftData/UserDefaults + a JSON file).
- Alerts on future trips where the route passes within ~50 m, direction
  honoured if the user sets it. This alone covers a commuter's regular roads.

### Layer 2 — OSM extract pipeline (repo tooling, bundled snapshot)

- `tools/build_camera_dataset.py`: fetch the Geofabrik Vietnam PBF →
  `osmium tags-filter` for `highway=speed_camera`, `type=enforcement`
  relations (red-light devices + their `traffic_signals` member),
  `traffic_sign`, `maxspeed` → emit one compact `cameras.json`
  (`{lat, lon, kind, dir_deg?, source}`) bundled in app Resources.
- Sparse today, but free, licensed ODbL, and improves as mappers add data;
  re-run the script to refresh. Expect KBs, not MBs.

### Layer 3 — import (user-supplied opens the door to community data)

- Accept GeoJSON/KML/CSV shared into the app (same import path as §9C link
  import) and merge into the on-device store, `source: "import"` tagged.
  Any public community list can be used without hosting anything.

### Matching + delivery (phone computes, watch only displays — the house rule)

1. Per route: snap each camera to the `Route` shape (same distance math as
   `Guidance` snapping), compute distance-along; keep alerts ahead of the
   rider, sorted. Check direction: route bearing at that point (see
   `Route.turn(at:)`) vs camera `dir_deg` within ±45° when known.
2. `GuidanceUpdate` gains `nextAlertKind` / `nextAlertDistM` (nearest ahead);
   `WatchStep` emits them only when present.
3. pkjs forwards two appended keys, `AlertKind` (int32, §2 `CameraKind`
   order) and `AlertDistM` (int32) — same pattern as `SpeedLimit`.
4. Watch: distinct triple-buzz (reuse `BUZZ_SPEEDING` shape or add one),
   band flash amber on colour / inverted on B/W while inside the
   `CameraAlert` Auto distance (15 s, 150–500 m, repeat-if-speeding),
   optional generated camera icon. All layout-free: no top-bar surgery.
5. HUD/no-route mode: without a route, match cameras within ~600 m ahead
   of the current bearing instead, throttled with the §2 limits fetch.

### Honesty requirements

- UI must say the layer is incomplete ("mapped cameras only — OSM has 8 in
  greater Hanoi"), never imply enforcement coverage.
- Every alert carries its `source` for debugging via the trip log.
- Freshness: Layer 2 is a snapshot; show its build date in the ⓘ screen.

### Spike results (2026-12-15, alpha-feature branch)

- `tools/camera-dataset/build_camera_dataset.py` (Overpass fetch with
  mirror retries; PBF/osmium noted as the production path) →
  `tools/camera-dataset/cameras-hanoi.json`: **8 unique cameras** in the
  greater-Hanoi bbox (8 `speed_camera` nodes + 1 enforcement relation
  duplicating its device node, deduped), 7 of 8 with a `dir_deg` direction.
  All kind `speed`; no red-light enforcement relations mapped there yet.
- Phone-side matching implemented in `AlphaFeatures.swift` (`CameraPin`,
  `CameraDataset`, `alerts(on:)`: snap to route ≤50 m, direction within
  ±45° when known, sorted by distance along) with `navsim --alpha` tests.
  Note: pins carry explicit `CodingKeys` (`dir_deg`) — a default-strategy
  decoder silently drops the direction and disables the direction check.
- Emulator pass for speeding (see UX-REVIEW): caption verified on
  emery/flint/gabbro QEMU screenshots (`docs/mockups/emu-speeding-*.png`).
- Still open: personal-pin UI, import path, `AlertKind`/`AlertDistM` keys
  and watch top-zone/status-token rendering, dataset refresh via PBF.
