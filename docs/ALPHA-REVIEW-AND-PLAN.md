# PebbleOpenNav: `alpha-feature` Review & Watch-First Roadmap

**Date:** 2026-12-17  
**Branch reviewed:** `alpha-feature` (`c03b83d`) vs. `v0.6.1`  
**Core Principle:** **Watch first, phone as quiet companion.** On the road, using a phone on handlebars or in hand is neither legal nor safe—once you tap **Go**, the phone stays tucked in your pocket and the Pebble watch is the primary notifier by glance, light, feel, and chime.

---

## Part 1 — Watch-First Roadmap (Plain-Language Plan)

### The Core Principle: Watch First, Phone as Quiet Companion

- **On the road:** Every alert must read in under a second or be understood by vibration/chime alone—no touching the watch, no pulling out the phone, and no clutter competing with your next turn.
- **On the phone:** Its only job is getting you started in two taps, handling maps/GPS quietly in your pocket, and letting you set up personal preferences before you ride.

### Phase 1 — Make Current Alpha Features Reliable

*Fix the bugs that would cause false alarms, missed cues, or stalls on real rides.*

- **Protect turn guidance first:**
  - Never delay starting a trip or rerouting while waiting for speed-limit lookups—get the turn on your wrist immediately and fill in speed limits quietly in the background.
  - Keep the street name or roundabout exit visible right before a turn or inside a roundabout instead of replacing it with a speeding reminder.
  - Make sure the "fewer turns" route selector cannot accidentally pick a street that bans motorbikes during rush hour.
- **Calm, accurate speeding alerts:**
  - Merge broken road pieces so the 10-second patience rule actually works on long stretches instead of firing instant false alarms at intersections.
  - Add a **+4 to +5 km/h buffer** so normal GPS wobble at the exact speed limit does not nag constantly and aligns better with real-world enforcement.
  - Match speed limits to your exact position along the route rather than drifting across downsampled road lengths.
  - Clear stale speed and camera warnings if GPS drops, the watch goes to `Connecting…`, or you leave the route.
- **Clean camera alerts on every Pebble:**
  - Auto-hide ETA in the top bar on smaller 144 px watches (and `chalk`) whenever longer trip distances or Vietnamese text would collide with `[cam] distance`.
  - Fix the 2-second entry blink on black-and-white watches so it actually flashes, buzz again for back-to-back cameras, and ease off 1-second polling while stopped at red lights.
- **Clear vibration priority:**
  - Turn and reroute buzzes always fire on time and are never delayed behind advisory alerts.
  - When speeding and a camera alert trigger together, play only the speeding buzz rather than firing two back-to-back.

### Phase 2 — Upgrade the Watch With New Pebble Capabilities

*Make the wrist notifier clearer day and night—without adding screen clutter.*

- **Auto-backlight & night colors:**
  - Automatically light up the watch briefly whenever a turn, approach, reroute, camera, or speeding buzz fires (no awkward wrist flick needed on handlebars).
  - On **Pebble Time 2** (`emery`), tint the night backlight **amber** for cameras ahead and **red** for speeding or disconnects—readable in peripheral vision without adding a single pixel of screen clutter.
- **Short audible chimes:**
  - On **Pebble Time 2** (`emery`) and **Pebble 2 Duo** (`flint`), pair vibrations with tiny, distinct synthesized tones (respecting watch mute and toggleable on the phone) so turn, camera, and speeding cues stay unmistakable through jackets, gloves, and rough roads.
- **Smarter turn feel:**
  - Switch the approach buzz to a speed-aware window (~8 seconds ahead, clamped 50–150 m) instead of always 100 m.
  - Show the upcoming street name when stopped at a corner inside the ease-in (`ToCorner`) window instead of leaving the bottom band blank.
  - Shorten wordy Valhalla fallback directions and drop the redundant `"Navigation ended"` subtitle on the arrival screen.
- **Future-proof the watchapp:**
  - Upgrade to Pebble's `manifestVersion: 2` and explicit permission declarations so the watchapp stays compatible with upcoming Pebble app and SDK releases.

### Phase 3 — Make Camera Alerts Truly Useful & Speed Up Pre-Ride Setup

*Turn the phone into a fast, zero-friction companion and unlock real-world camera coverage.*

- **Personal camera pins + list import (essential before shipping Camera Ahead):**
  - Public OpenStreetMap data only maps 8 cameras in greater Hanoi (mostly outside central districts).
  - Let riders drop a personal camera pin with a **physical watch button press** at a stop, or tap the map / import a shared GeoJSON/CSV list on the phone—turning camera alerts from a demo into real coverage for daily commutes.
- **Two-tap departures & pre-ride polish:**
  - Remember your chosen transport mode across launches.
  - Show your last 3–4 recent destinations in the idle sheet.
  - Add a simple speed-margin setting on the phone and an honest data-coverage note in the ⓘ (`Map Data`) sheet.
  - Hide Pebble setup controls during active navigation so the phone sheet stays calm.
- **Auto-launch flow & optional voice controls:**
  - Use Pebble's Watch State plugin so tapping **Go** on the phone automatically opens navigation on the watch and WebSockets push urgent alerts immediately.
  - *(Optional later, while stopped)* Hold a watch button to speak `"Navigate home"`, `"Stop navigation"`, or `"Mark camera here"` using the watch mic / phone speech recognition.

### Phase 4 — Clean Up Before Shipping

- Remove third-party app reverse-engineering notes, unused prototype code, and leftover trial mockups before merging to `main`.
- Reconcile contradictory documentation and log raw speed limits + camera matches in trip logs so thresholds can be tuned after real Hanoi rides.

### Explicitly Keeping Out

- **No touchscreen controls:** Gloves, rain, and jacket sleeves make touch unreliable on a bike, and leaving the touch sensor active drains battery continuously.
- **No permanent new elements on the watch screen**, no on-watch maps, no accounts, and no backend servers.

### Suggested Rollout Order

1. **Stabilize the watch experience:** Fix speeding zone merging, speed buffer, background lookup, vibration priority, B&W flash, and small-screen top-bar spacing.
2. **Add high-impact watch cues:** Auto-backlight (+ RGB tint on Time 2), short speaker chimes (Time 2 / 2 Duo), speed-aware approach buzzes, and manifest v2 upgrade.
3. **Unlock camera alerts & two-tap starts:** Add personal camera pins (watch button + phone map/import), saved vehicle mode, recent destinations, and trip-log observability.
4. **Clean up for release:** Remove leftover research docs/prototypes and verify on real rides + all 7 watch platforms.

---

## Part 2 — New 2026 Pebble APIs Evaluation (SDK 4.9–4.44 & Mobile App 2.0–2.2)

Core Devices shipped several major PebbleOS and Mobile App capabilities in 2026 (up through **Pebble SDK 4.44** and **Mobile App 2.2**). Evaluated specifically for **watch-first motorbike riding**:

### High-Impact Additions Worth Using

1. **Auto-Backlight + RGB Backlight Tinting *(Night Riding Game-Changer)***
   - **API:** `light_enable_interaction()`, `light_set_color()`, `light_set_color_rgb888()`, `light_set_system_color()`, `BacklightService`, gated by `PBL_RGB_BACKLIGHT` (SDK 4.9.169 / 4.17).
   - **Fit:** Today the watchapp never lights up on its own—forcing an awkward handlebar wrist flick at night. Calling `light_enable_interaction()` whenever a turn, approach, reroute, camera, or speeding buzz fires wakes the display hands-free on **all Pebble models**. On **Pebble Time 2** (`emery`), tinting the backlight **amber** for camera ahead and **red** for speeding/disconnects conveys urgency in peripheral vision with zero UI clutter (resetting cleanly with `light_set_system_color()` when the state clears).

2. **Built-in Watch Speaker *(Audio Chimes Alongside Vibrations)***
   - **API:** `PBL_SPEAKER`, `speaker_play_tone()`, `speaker_play_notes()`, `speaker_is_muted()`, `SPEAKER_MAX_NOTES` (SDK 4.9.169 / 4.17) on **Pebble 2 Duo** (`flint`) and **Pebble Time 2** (`emery`). (`gabbro` and legacy watches have no speaker and stay vibration-only.)
   - **Fit:** Through thick jackets, gloves, and bumpy streets, subtle vibration patterns (e.g., 2 short vs. 3 short buzzes) can blur together. Pairing vibrations with tiny, unmistakable synthesized chimes (respecting `speaker_is_muted()`, toggleable on the phone)—for example, a crisp two-note turn cue, a high double-beep for camera ahead, and a low triple-beep for speeding—makes eyes-free cues far clearer with negligible battery impact compared to PCM streaming.

3. **Auto-Launch Watchapp & Instant Push *(Pebble Plugins, WebSockets & AppGlance)***
   - **API:** Pebble Mobile App 2.0+ **Plugins** (including the built-in **Watch State plugin** with `launch_app` / `launch_previous_app`), **WebSockets** in PebbleKit JS & plugins, and **AppGlance** (`app_glance_reload()`).
   - **Fit:** Tapping **Go** on the phone can automatically launch PebbleOpenNav on the watch and switch back when the trip ends—removing the pre-ride step of hunting for the watchapp. WebSockets allow urgent changes (reroute, camera entry, speeding start) to push immediately instead of waiting for the next poll interval while keeping long straight-road polling quiet. AppGlance can keep trip ETA visible in the launcher if the rider switches away briefly.

4. **Wrist Voice Commands & Quick-Pinning *(Microphone API + Dictation)***
   - **API:** SDK 4.44 **Microphone API** (`mic_stream_to_phone_start()` / `mic_capture_start()`, `WatchMicrophone` permission) on `emery`, `flint`, and `gabbro` (with dual-mic ENC on `emery` and `gabbro`), plus classic **Dictation** on all watches except `aplite`.
   - **Fit (optional, while stopped):** Hold a watch button at a light to say `"Navigate home"`, `"Stop navigation"`, or `"Mark camera here"`. Because `mic_stream_to_phone_start()` sends 16 kHz mono PCM to the phone, the iOS companion can run Apple's on-device Vietnamese speech recognition for street names where standard Pebble dictation may struggle. Respect battery and stop streaming immediately on completion or focus loss.

5. **Tactile Physical Button Shortcuts & Quick Launch *(Zero-Look, Glove-Friendly)***
   - **API:** `click_config_provider` plus SDK 4.17 `launch_button()` / `launch_get_quick_launch_action()`.
   - **Fit (strictly optional, never required while moving):** Quick Launch into a preset favorite ("Go Home") or a route-free **Speed/Camera HUD mode**, plus a single tactile button press (e.g., `SELECT`) to drop a **personal camera pin** at the current GPS position or acknowledge/dismiss an active alert.

6. **Larger Memory Headroom & LRA Haptics *(Hardware Advantages on New Pebbles)***
   - **Specs (SDK 4.44):** `emery` and `gabbro` now get **128 KiB** app memory (code + heap) on a 240 MHz Star-MC1 MCU, and `flint`, `emery`, and `gabbro` use crisp **LRA** (linear resonant actuator) motors rather than slower ERM buzzers.
   - **Fit:** Gives sharper vibration separation between turn, approach, camera, and speeding cues, and opens future headroom (on `emery`/`gabbro`) for caching icons or testing a minimal vector junction sketch on complex multi-branch roundabouts/intersections if ever desired.

### Important Compatibility Note: Manifest v2 & Permissions

- **SDK 4.44** makes `manifestVersion: 2` the default and deprecates `manifestVersion: 1` (which may stop building in future SDKs and cannot use new permissions like `WatchMicrophone`).
- Migrating `navwatch/package.json` early—explicitly declaring `usesPermissions` (such as loopback/network access and optional `WatchMicrophone`) with short, plain-language `reason` strings—future-proofs the watchapp on the modern Pebble app.

### New Pebble APIs to Skip

- **Touchscreen API (`TouchService` / `app_touch_navigation_enable` on `emery`/`gabbro`):** Unreliable through riding gloves and rain, triggers accidental taps against sleeves, and draws extra power whenever `touch_service_subscribe()` is active. Keep the app hands-free and button-only for optional actions.
- **Alloy (JavaScript on watch):** Only runs on `emery` and `gabbro` (excludes `flint` and all legacy Pebbles). The existing C watchapp is leaner, faster, and supports all 7 platforms.
- **Heart Rate Monitor / Barometer:** Not meaningfully useful for city motorbike navigation (compass is only mildly useful in walking mode while stationary).

### New API Priority Summary

| Feature | Watches Supported | Value for Riding | Effort |
|---|---|---|---|
| **Auto-backlight on alerts + RGB tint** | All (RGB on `emery`) | Huge (night riding) | Small |
| **Short speaker chimes alongside buzzes** | `flint`, `emery` | Huge (gloves/traffic) | Small |
| **Manifest v2 permissions upgrade** | All (new Pebble app) | Important (future-proofing) | Small |
| **Button shortcut (drop camera pin / HUD)** | All | High (solves camera data) | Small–Med |
| **Auto-launch watchapp via Plugin + WebSocket** | All (Mobile App 2.0+) | High (true pocket flow) | Medium |
| **Wrist voice commands (Mic API / Dictation)** | `flint`, `emery`, `gabbro` | Nice-to-have (at stops) | Medium–Large |

---

## Part 3 — Technical Code Review & Audit (`alpha-feature` & Base Repo)

### Core Repository (`v0.6.1`) Assessment

The base architecture is unusually clean and disciplined:
- Phone owns GPS, map-matching, routing, and guidance policy; `navwatch/src/pkjs/index.js` is a thin HTTP↔AppMessage bridge (including `XMLHttpRequest._instances.delete` leak mitigation); `navwatch/src/c/pebbleopennav.c` is a tight state machine with dead reckoning across all 7 Pebble platforms (`aplite`, `basalt`, `chalk`, `diorite`, `flint`, `emery`, `gabbro`).
- Strong motorbike UX fundamentals: `ToCorner` staged disclosure, heading-aware reroutes, refused-road exclusion, silent no-op reroutes, anti-jump snapping + `held` fixes, non-overlapping vibe queueing, plus `TripLog` CSV capture and `navsim --replay` for deterministic debugging.

**Two subtle bugs spotted in the base repo:**
1. **Time-rule compliance can be bypassed by `fewestTurns` (`navapp/Sources/Core/OpenMapServices.swift:33-58`):** `route(from:to:costing:language:heading:avoiding:)` sends `date_time` on `reference` (respecting rush-hour motorbike bans), while `others` (`alternatives: true`) omits `date_time`. `fewestTurns(_:among:)` accepts any alternative within `totalTime <= best.totalTime * 1.05`—so it can pick a banned rush-hour road that `reference` specifically avoided.
2. **Concurrent reroute race (`navapp/Sources/App/NavigationController.swift:289-298`):** If a reroute takes longer than `rerouteInterval` (15 s)—more likely when `/trace_attributes` runs serially—a second `fetchRoute` task starts under the same `tripID`, and the older slower task can finish last and overwrite the newer route.

### Suitability of `alpha-feature` Additions

| Feature | Verdict | Notes |
|---|---|---|
| **Speeding caption** (`SpeedLimit`) | **Suitable after fixes** | Solves a real pocketed-phone gap; emulator captures are crisp and readable across `emery`, `flint`, and `gabbro`. However, OSM `maxspeed` covers only ~7% of Hanoi highway ways (mostly car limits rather than motorbike limits), and implementation bugs currently break the sustained-speeding gate and stall routing. |
| **Camera ahead** (`AlertKind` / `AlertDistM`) | **Watch UI great; phone side premature** | Amber/inverted top zone + `[cam] 294m` swap works well in peripheral vision. However, `Route.cameraPins` is never populated in the app (`NavigationController`), and 8 OSM nodes in greater Hanoi provide negligible real-world coverage until personal pins or file imports are wired up. |

### Concrete Bugs to Fix (10 Findings)

#### Critical / High

1. **Sustained-speeding gate broken by unmerged Valhalla edges**
   - *Where:* `navapp/Sources/Core/AlphaFeatures.swift:46-54`, `navapp/Sources/Core/AlphaFeatures.swift:334-346`, `navapp/Sources/Core/Guidance.swift:400-401`.
   - *Issue:* `SpeedLimitSegment.parse(traceAttributes:)` emits one segment per graph edge without coalescing consecutive edges sharing the same `limitKmh`. In dense urban OSM graphs (50–250 m blocks), `segmentRemainingM(atAlongM:)` is almost always `< 1000 m`, forcing `speedingTracker.requiredSeconds = 0` everywhere and defeating the 10 s sustained check.
   - *Fix:* Merge adjacent edges with equal `limitKmh` when parsing, and evaluate `SpeedAlert.longSegmentMinM` against the merged zone's total length (`endM - startM`) rather than only remaining distance.

2. **`/trace_attributes` blocks trip start and reroutes synchronously (up to 20 s)**
   - *Where:* `navapp/Sources/App/NavigationController.swift:213`, `navapp/Sources/Core/AlphaFeatures.swift:297-320`, `navapp/Sources/Core/Guidance.swift:173`.
   - *Issue:* `fetchRoute` `await`s `OpenMapServices.speedLimits(for:costing:)` (20 s timeout) before assigning `self.route`, `guidance`, and transitioning `phase = .navigating`. Public Valhalla lag stalls initial routing and off-route recovery.
   - *Fix:* Start navigation immediately on `/route` completion, fetch `/trace_attributes` asynchronously in the background (guarded by `tripID` + route generation), make `speedLimits` safely updatable on the active route/guidance, and skip the lookup for `.walk` (and consider skipping `.bicycle`).

3. **Speed-limit segment distances drift from `route.cumulative`**
   - *Where:* `navapp/Sources/Core/AlphaFeatures.swift:300-313`.
   - *Issue:* Sampling `shape` to ~200 points with `shape_match: "map_snap"` and summing `edge.length * 1000` from `0` ignores that Valhalla's first edge length covers the entire OSM edge (not trimmed to the origin) and downsampled map-snapping can diverge slightly from the chosen route edges.
   - *Fix:* Send the full route geometry (or encoded polyline) with `shape_match: "edge_walk"` (falling back to `"map_snap"`), request `edge.begin_shape_index` and `edge.end_shape_index` (plus explicit `"units": "kilometers"`), map segments onto `route.cumulative[begin...end]`, and guard against Valhalla's unlimited sentinel (`255`).

4. **Camera dataset builder emits invalid `CameraKind` strings that fail decoding**
   - *Where:* `tools/camera-dataset/build_camera_dataset.py:72-87`, `navapp/Sources/Core/AlphaFeatures.swift:146-149`.
   - *Issue:* `kind_for(tags)` returns raw `enforcement` values (e.g. `maxspeed`, `traffic_signals`, `average_speed`), which are not cases in Swift's `CameraKind` enum—causing `JSONDecoder().decode(CameraDataset.self, ...)` to throw and discard the whole dataset if any non-matching OSM relation is present. Also, `dir_deg(tags)` only accepts plain floats and drops cardinal directions (`N`, `NE`) or semicolon-separated bearings.
   - *Fix:* Map standard OSM `enforcement` tags onto valid `CameraKind` raw values (`other` fallback), make `CameraKind` decode unknown strings defensively as `.other`, and parse cardinal / multi-value `direction` tags.

5. **Watch buzz priority contradicts the spec**
   - *Where:* `navwatch/src/c/pebbleopennav.c:758-780` vs. `docs/UX-REVIEW.md:181-182` and `PROTOCOL.md:315-316`.
   - *Issue:* In `prv_take_step`, `prv_buzz(BUZZ_CAMERA)` runs first and immediately triggers the vibe motor if idle. If speeding triggers in the same update, `prv_buzz(BUZZ_SPEEDING)` is delayed 2.24 s in `s_buzz_waiting`—and if a new `StepId` also arrives in that packet, `prv_buzz(BUZZ_STEP)` overwrites `s_buzz_waiting`, dropping `BUZZ_SPEEDING` and delaying turn/reroute cues behind an advisory camera buzz.
   - *Fix:* Select at most one alert buzz per step (suppressing `BUZZ_CAMERA` whenever `BUZZ_SPEEDING` fires), and never let advisory alerts (`BUZZ_CAMERA` / `BUZZ_SPEEDING`) preempt or delay `BUZZ_ROUTE` or `BUZZ_STEP`.

6. **B/W camera entry flash (2 s inverted blink) does not animate**
   - *Where:* `navwatch/src/c/pebbleopennav.c:161-172`, `navwatch/src/c/pebbleopennav.c:514-519`, `navwatch/src/c/pebbleopennav.c:856-860`.
   - *Issue:* `prv_draw` checks `((since / 500) % 2) == 0`, while `prv_second` runs every `1000` ms (`since / 500` always evaluates to `0, 2, 4...`). Additionally, flash phase is not stored in `View`, so while stationary (`cam_m` unchanged), `memcmp(&v, &s_view, sizeof(v))` prevents redraws.
   - *Fix:* Track flash phase in `View` and either use a 1 s toggle (`(since / 1000) % 2`) or run a brief 500 ms timer during the 2 s entry window.

7. **Camera top-bar token can overflow/collide on 144 px screens (and `chalk`)**
   - *Where:* `navwatch/src/c/pebbleopennav.c:536-563`, `docs/UX-REVIEW.md:215-216`, `docs/mockups/emu-camera-flint.png`.
   - *Issue:* On `flint` (`144 px`), `2.1km` and `[cam] 294m ETA 05:15` only have ~4 px gap. Larger remaining distances (`12.5km`) or Vietnamese `Đến 05:15` overlap the camera icon. `prv_draw` does not yet implement the `UX-REVIEW.md` fallback to hide ETA when measured widths collide.
   - *Fix:* Measure `v->remain` width alongside `tok_w` and `eta_w` (respecting single-line vs. two-line `L->top2_y` layouts) and drop `v->eta` whenever space is insufficient.

#### Medium

8. **`O(N_pins × N_segments)` per-fix camera matching + opposite-carriageway rejection**
   - *Where:* `navapp/Sources/Core/Guidance.swift:406`, `navapp/Sources/Core/AlphaFeatures.swift:208-230`.
   - *Issue:* `route.cameraPins.alerts(on: route)` recomputes full-route snapping on every 1 Hz fix. Also, `alerts(on:)` finds the single globally closest route segment *before* testing `dirDeg`, so on divided highways or overpasses a closer opposite-lane segment rejects a valid camera matching the rider's direction slightly further away.
   - *Fix:* Precompute matched alerts once per route and filter segment candidates by bearing tolerance *during* nearest-segment selection.

9. **Zero speeding margin (`marginKmh = 0`) + integer truncation mismatch**
   - *Where:* `navapp/Sources/Core/Guidance.swift:402`, `navwatch/src/c/pebbleopennav.c:202-204`.
   - *Issue:* `Guidance.update` passes default `marginKmh: 0`, causing Doppler GPS noise around exact limits (e.g., 50.5 km/h in a 50 zone) to nag continuously. Meanwhile, the watch checks `s_speed_cms * 36 / 1000 > s_speed_limit` with integer truncation—so between 50.01 and 50.99 km/h, the phone switches to 1 s polling while the watch evaluates `50 > 50` as false. Passing projected `routeSpeed` (which zeroes when `>15 m` off-route or momentarily angled) can also clear and re-buzz `BUZZ_SPEEDING` on GPS wobble.
   - *Fix:* Default to a +4 or +5 km/h margin (and make the phone's sustained-overspeed state authoritative so phone and watch never disagree).

10. **Watch & Guidance edge cases**
    - **Stale speeding caption during `Connecting…` (`navwatch/src/c/pebbleopennav.c:365-367`, `635`):** `prv_update` fills `v.band` with `"54 km/h\nLimit 50"` during `SCR_CONNECTING`, while `prv_draw` only draws the triangle in `SCR_NAV`, leaving a triangle-less stale speeding block for up to 20 s. Gate speeding display on `v.screen == SCR_NAV` and store `bool speeding` in `View`.
    - **`GuidanceUpdate.holding` retains stale alerts (`navapp/Sources/Core/Guidance.swift:160-168`):** When off-route (`held == true`), `holding` zeroes `speed` but keeps `speedLimitKmh`, `alertKind`, and `alertDistM` alive. Clear alerts when holding off-route.
    - **Back-to-back cameras do not re-buzz (`navwatch/src/c/pebbleopennav.c:758`):** Moving directly from Camera A's window into Camera B's keeps `was_cam == true`, skipping `BUZZ_CAMERA` and the B/W flash for Camera B. Trigger on `!was_cam || s_alert_dist > prev_alert_dist + 30`.
    - **1 s polling while stationary at a red-light camera (`navapp/Sources/Core/Guidance.swift:541`):** `WatchStep.poll` returns `1000` even when `countdownSpeed(u) == 0`; allow backing off to `3000` while stationary.
    - **Decimal formatting & rounding (`navwatch/src/c/pebbleopennav.c:543-544`):** `prv_draw` hardcodes `"%d.%dkm"` instead of `TR("%d.%dkm", "%d,%dkm")` and does not round `v->cam_m` to 5 m/10 m steps like maneuver distance.
    - **Turn-critical priority (`docs/mockups/emu-speeding-emery.png`):** Speeding replaces the street caption even 30 m before a turn. Yield the band back to the street/roundabout instruction whenever within ~60–80 m of a maneuver or inside a roundabout.

### What to Add (Technical Checklist)

- **Default +4 or +5 km/h speeding margin** + phone UI toggle.
- **Personal camera pins + GeoJSON/CSV import:** Persist on-device pins (watch button / phone long-press / file import) and wire them into `Route.cameraPins` in `NavigationController`.
- **Alpha observability & honesty:** Log `rawLimit`, `effectiveLimit`, and matched camera `id`/`source` in `TripLog`; add the dataset coverage disclaimer to `MapDataSheet` (`navapp/Sources/App/ContentView.swift:494-526`).
- **CI checks:** Run `navsim --alpha` (plus unit tests for edge merging, sustained speeding, and camera matching) and `pebble build` in GitHub Actions.
- **High-ROI `UX-REVIEW.md` wins:**
  - Time-based approach buzz (`clamp(speed * 8 s, 50 m, 150 m)`).
  - Show next instruction in the band during `ToCorner` when stopped at a corner.
  - Shorten Valhalla fallback texts and drop redundant arrived subtitle.
  - Hide `watchSection` controls mid-ride (`navapp/Sources/App/ContentView.swift:305-345`), persist `costing` in `UserDefaults`, and add 3–4 recent destinations in the idle sheet.

### What to Remove / Clean Up

- **Remove third-party app reverse-engineering artifacts:** Delete `docs/GNAVIGATION-BREAKDOWN.md` (and decrypted-IPA specifics in `docs/ALPHA-FEATURE-FEASIBILITY.md`) before merging or distributing publicly.
- **Remove dead prototype code:**
  - `GNavManeuverMap` in `navapp/Sources/Core/AlphaFeatures.swift:242-284` and its test block in `navapp/Tools/navsim/main.swift:262-308` (unused by Valhalla routing).
  - Unreachable `return speeding && distanceM <= 150` branch in `CameraAlert.isDue` (`navapp/Sources/Core/AlphaFeatures.swift:164`), since `alertDistanceM` already clamps its minimum to `150`.
- **Prune exploratory mockups & reconcile docs:**
  - Drop intermediate trial files (`docs/mockups/amber-compare.png`, `speed-glyph-candidates.png`, `guardrail-mockups.png`, `generate_mockups.py`, `generate_speed_glyphs.py`) before merging to `main`, keeping final emulator screenshots.
  - Reconcile stale text in `docs/ALPHA-FEATURE-FEASIBILITY.md:61-73` (old red-band flash), `docs/UX-REVIEW.md:74-78` ("stay signal-only"), and `PROTOCOL.md:287-308` (inbox buffer math is `241`/`263` bytes with 7-byte tuple headers rather than `234`/`242`, plus mixed watchapp versions `0.5.1`/`0.6.0`/`0.7.0` and `VERSION = '0.7.0'` in `navwatch/src/pkjs/index.js:4`).
  - Avoid committing rebuilt `navwatch/build/navwatch.pbw` binaries on intermediate commits; attach builds to releases or CI artifacts instead.
