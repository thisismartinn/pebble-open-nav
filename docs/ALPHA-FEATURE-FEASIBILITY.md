# Alpha-feature feasibility: G Navigation functions on PebbleOpenNav

Branch: `alpha-feature` (from `main` v0.6.1 / watchapp v0.5.1).
Inventory source: `docs/GNAVIGATION-BREAKDOWN.md` (decrypted G Navigation 1.8 IPA).
Pebble source: this repo (`PROTOCOL.md`, `navapp/`, `navwatch/`).

Verdicts: ✅ already equivalent · 🟢 portable — prototyped on this branch ·
🟡 portable with effort (mostly phone-side) · 🔴 not feasible on Pebble
hardware/protocol shape · ⚫ out of scope by design in this project.

## TL;DR

Most of G Navigation that makes sense on a wrist glance already exists here
in a leaner form (routing, time rules, rerouting, Live Activity, EN/VI).
The one GNav headline feature that ports cleanly — **speed limits along the
route, with a speeding flash/buzz on the watch** — is implemented on this
branch and verified against the free public Valhalla server.

The rest splits into: phone-side niceties that are straightforward SwiftUI
work (favourites, avoid toggles, voice announcements, link import); things
blocked by *data*, not engineering (camera/sign layers — Valhalla/OSM has no
complete Vietnam camera/sign dataset); and things blocked by *Pebble itself*
(watch maps, offline navigation without the phone, on-watch voice), or by
this project's identity (no accounts, no ads, no server of our own —
GNav's premium/community/Huawei machinery is exactly what this app refuses).

## 1. Already equivalent ✅

| G Navigation | PebbleOpenNav today |
|---|---|
| Turn-by-turn: icon, distance, street name, secondary line | 20 watch icons, distance countdown (dead-reckoned between polls), ≤90-byte instruction, remain km/min + ETA in the top bar |
| Route alternatives | Valhalla alternates fetched in parallel; auto-picks fewest turns within 5% of the reference time (GNav makes the user pick — see §4) |
| Vehicle profiles: motorbike/car/bicycle/walking, motorbike avoids expressways | `motor_scooter` / `auto` / `bicycle` / `pedestrian` costings |
| Traffic-rule (time-of-day) compliance | Depart-now reference route keeps time rules (e.g. rush-hour motorbike bans) |
| Rerouting when off route | 2 fixes >25 m off-route; refused-road exclusion; same-turns reroute suppression |
| Background guidance, phone locked | Background GPS + Live Activity (Lock Screen / Dynamic Island) |
| "Quiet when nothing changes" | Same-turns reroutes keep `stepId`s, so no spurious buzz |
| Arrival states | Arrived vs stopped-on-phone end screen |
| Search, recents (partial), tapped-place Go | Apple MapKit suggestions + PlaceCard Go; Photon for house numbers |
| Diagnostics/trip log sharing | Share Trip Log (CSV, 5 trips) + `navsim --replay`; GNav's is encrypted/server-based |

## 2. Prototyped on this branch 🟢 — speed limits + speeding alert

GNav: limits from the routing service along the route, shown on card/watch/
Lock Screen; speeding = red flash + vibration on the watch; configurable
alert margin; camera alerts Auto ≈ 15 s ahead (150–500 m).

What the branch does:

- **Phone:** `OpenMapServices.speedLimits(for:costing:)` snaps the route
  shape (sampled to ~200 points) through Valhalla `/trace_attributes`
  (`edge.speed_limit`, `edge.length`) once per route fetch, best-effort —
  failure ⇒ no limits, navigation untouched. `Route.speedLimits` →
  `GuidanceUpdate.speedLimitKmh` → `/step` JSON `speedLimit` (only when
  known) → pkjs `SpeedLimit` → watch. All in `Sources/Core/AlphaFeatures.swift`
  plus small plumbing in `Guidance.swift` / `NavigationController.swift`.
  - Verified live (2026-12, public server, no key): Hanoi route → 128
    segments, 60 km/h at 0 m and 1000 m. `/route` itself carries **no**
    limits; `/trace_attributes` is the source. Cost: one extra request per
    (re)route — a reroute-throttle/caching decision before any merge.
- **Watch (v0.6.0):** new optional `SpeedLimit` AppMessage key (appended in
  `package.json`, inbox 13→14 tuples / 234 B). Over the limit: band turns
  red (inverted on B/W) and three short buzzes fire once per speeding
  event. Absent key = unknown = never alerts, so old/new pairings degrade
  silently (`PROTOCOL.md` §6). Builds for all 7 platforms; aplite free heap
  still ~13 KB. **Not yet exercised on emulator/hardware.**
- **Alert policy models** (pure Swift, `navsim --alpha` self-check):
  `SpeedAlert.state` incl. margin (overLimit vs speeding), `CameraAlert`
  Auto-distance clamp 150–500 m matching GNav's copy.

Deliberately *not* in v1: numeric limit/speed readout on the watch (top bar
is full: remain + mins + ETA on 144 px), a margin settings UI, and any
camera positions (no data source — §4).

## 3. Maneuver taxonomy: GNav's 64 icons → Pebble's 20 ✅🟢

`GNavManeuverMap.watchManeuver(gnavIconName:)` maps every GNav PNG name onto
the existing 20 watch icons; `navsim --alpha` asserts all 64 names map to a
real icon and spot-checks the tricky families. Rules:

- `destination_*` → arrive; `depart`/`name_change`/`straight` → straight.
- `turn_{slight,normal,sharp}_{left,right}`, `u_turn_*` → the matching
  slight/turn/sharp/U-turn icons; `keep_*`, `fork_*` → keep L/R.
- `merge{,_left,_right}` → merge L/R (bare merge → straight).
- `on_ramp_*` / `off_ramp_*` (slight/normal/sharp/keep/side) → ramp L/R,
  ramp U-turns → U-turn icons.
- `roundabout_enter_and_exit_{cw,ccw}_…` → by **exit** direction
  (straight/u-turn/left/right suffix); enter/exit-only icons → first-exit
  direction for right-hand traffic, matching PebbleOpenNav's existing
  roundabout assumption (Vietnam). No new watch icons needed.

## 4. Portable with effort 🟡 (phone-side unless noted)

| Feature | Sketch | Effort |
|---|---|---|
| Avoid toggles (ferries, expressways for car, tolled roads) | Valhalla costing options in `routeRequest` + settings toggles | S |
| Alert margin setting (+km/h) | Phone setting → `SpeedAlert` margin → watch needs only the effective limit, or a `Margin` key later | S |
| Numeric limit (+ current speed) on watch | New top-bar element: needs per-family layout work (`design/WATCH_LAYOUT.md`), likely replaces mins text when speeding | M |
| Current-limit HUD without a route | Periodic `/trace_attributes` around the GPS position when idle (battery/server-load throttle needed) | M |
| Phone voice announcements | `AVSpeechSynthesizer` reading the already-parsed `verbal*Instruction` fields; screen-locked via existing audio background mode | M |
| Favourites / recents / Home | SwiftUI + on-device storage, like GNav's; no server | S–M |
| Route-choice picker | Surface the alternates PebbleOpenNav already fetches instead of only auto-picking; Live Activity unchanged | M |
| In-app test ride / simulation | Reuse navsim's simulated-drive loop in-app | M |
| Google Maps link / coordinates / Plus Code import + share extension | Pure-Swift parsers phone-side; share appex via XcodeGen (like the Widget) | M |
| VinFast chargers/showrooms | Phone-side list/detail from the same public locators GNav uses; brand-specific and ToS-fragile — low priority | M |
| Watch-face settings pushed from phone (band invert, text size presets) | Reuse the Lang/Theme push pattern with 1–2 new keys; watch has no input/config page of its own | M |

## 5. Blocked by data 🔴 (engineering is easy; the dataset isn't)

- **Camera alerts** (speed, red-light, bus-lane, phone-use, …): alert
  *policy* is modeled (`CameraAlert`) but neither Valhalla nor OSM carries a
  complete camera layer for Vietnam. OSM `highway=speed_camera` nodes exist
  but are sparse; accuracy/liability caveats apply. A future step would be
  a bundled/phone-fetched dataset matched against the route shape on the
  phone — new key for kind+distance to the watch.
- **Road-sign layer** (GNav's 75-code community catalog + spoken bans):
  same dataset problem, squared. OSM `traffic_sign` coverage in Vietnam is
  far from route-complete.
- **Traffic-aware routing/ETA:** MapKit traffic shows on the phone map but
  no free routing source here consumes it; noted as a limitation in README.

## 6. Not feasible on Pebble 🔴

- **Map pictures / junction renderings on the watch** (GNav streams rendered
  MapLibre frames): the protocol intentionally carries only scalars/text
  (≤234 B messages, coordinates never leave the phone), watch RAM is tight
  (one icon in memory on aplite), and seven display families would each
  need layouts. Text+icon+buzz is Pebble's equivalent; a compressed
  junction polyline would be a protocol redesign, not an alpha feature.
  GNav's "battery saver: text-only beyond 1 km" is likewise moot — Pebble
  is already text-only.
- **Offline maps & navigation without the phone:** Pebble has no GPS and
  cannot run Valhalla; watching-side offline province maps/search are
  impossible in this architecture. Phone-side PMTiles+MapLibre offline is
  possible in principle but replaces the MapKit stack and sideload profile —
  a different product decision, not an alpha add-on.
- **On-watch voice / offline-voice downloads** (GNav's sherpa-onnx Mai Anh):
  no speaker/mic path to the watch; phone-side TTS (§4) covers the benefit.
  Bundling sherpa-onnx + voice models into a sideloaded IPA is disproportionate.
- **16 languages:** Apple-system-font scripts (zh/ja/ko/th/hi) are not
  available on the watch; EN/VI is the realistic ceiling, Latin-script
  additions would need strings in Swift, C `TR()` and pkjs alike.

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
