# UX review: helpful without clutter (watch first)

Guide (owner, 2026-12-15): this app should **not** try to replace the stock
Maps app. Features only count if they make the app feel more helpful while
keeping it efficient, simple and easy to use — especially on the watch,
which is what the rider actually uses.

Hardware ground truth (from `design/WATCH_LAYOUT.md` + `README.md`): the
app ships for 7 Pebbles in 3 layout families selected at runtime —

| Family | Platforms | Screen | Notes |
|---|---|---|---|
| asterix (v2 layout) | aplite, diorite, flint, basalt | 144×168 | aplite/diorite/flint are **1-bit B/W**; basalt colour |
| obelix (v3, big) | emery | 200×228 colour | big fonts/icons |
| getafix (v3, big, round) | gabbro 260×260, chalk 180×180 (scaled) | round colour | circle-aware text flow |

**Design ceiling = 144×168, 1-bit, system fonts only** (Gothic/Bitham — no
custom fonts, no grey: grey is a checkerboard). RAM is tight enough that
the watch keeps exactly one icon loaded; the AppMessage inbox is 230–234
bytes. The watch has no registered input at all: screen + vibration are
the only outputs, all positioning is phone-side, and polls arrive every
1 s near a turn, up to 10 s on a long straight (the watch dead-reckons
between them). Anything that doesn't read in <1 s on the smallest screen,
in sunlight, through a glove's worth of attention, doesn't belong.

## What the watch does right today — protect these

1. **Three zones, three questions.** Top bar = whole trip (remaining,
   minutes, ETA); middle = next action (huge distance + icon); band =
   street instruction. Nothing else competes. This is the anti-clutter
   template every addition should have to pass.
2. **Staged disclosure at corners (ToCorner).** 25–45 m out, only the icon
   changes; the band stays empty; below 10 m the full next screen lands.
   One change at a time, exactly when the rider's eyes are on the turn.
3. **Buzz grammar.** Step (250 ms), new route (500 ms), approach at 100 m
   (150-100-150), arrival tap — distinct, queued, never overlapping. The
   rider navigates by feel; the next pattern must be distinguishable from
   all four by ear-to-wrist alone.
4. **Silent no-op reroutes.** A reroute that returns the same turns keeps
   the same `stepId`s: no buzz, no screen change, and the watch keeps
   showing the last step while the new route fetches (verified in
   `NavigationController`/`StepServer` — no start-screen flash mid-ride).
   This invisibility is a feature; don't "improve" it with indicators.
5. **Connection states degrade loudly but calmly.** Connecting… keeps the
   step; Disconnected goes red and freezes; countdowns stop at their caps
   instead of lying. Correct behaviour under failure, zero decoration.
6. **Phone sections appear only when relevant** — the Precise-Location
   warning exists only when precision is off (`ContentView.swift`
   `precisionSection`). Copy this pattern everywhere.

## Watch tweaks worth doing (helpful, zero new elements)

1. **Time-based approach buzz instead of fixed 100 m.** At city crawl
   (15 km/h) 100 m is ~24 s of warning — feels like nagging; at 50 km/h
   it's ~7 s. Buzz when predicted distance ≤ clamp(speed × 8 s, 50 m,
   150 m). The watch already has speed + dead reckoning; same buzz, better
   timing. *Effort: S, watch C only.*
2. **ToCorner while stopped.** If the rider is held at a junction inside
   the ease-in window (speed ≈ 0 for a few seconds), the big icon +
   frozen countdown + empty band can read as "lost". Show the next
   instruction in the band only in that stopped state — at speed, keep the
   empty band (staged disclosure above). *Effort: S.*
3. **Shorten Valhalla-fallback instructions.** Own phrases are already
   tight ("Turn left onto Kim Ma"), but fallback text reaches the watch
   long: the shipped screenshot shows *"Make a left U-turn at Pho Lieu
   Giai to stay in Pho Lieu Giai"* wrapping 3 lines. Phone-side fix in
   `InstructionText.valhallaText`: drop trailing clauses ("to stay on…",
   "Continue on…") and clip at word boundaries before the 90-byte cut.
   Fewer lines = faster glance, no watch change. *Effort: S–M.*
4. **Drop the redundant arrived subtitle.** End screen currently reads
   "You have arrived" / "Navigation ended" — the subtitle adds nothing in
   the arrived case (keep it for "Stopped on phone", which informs).
   One line less, calmer screen. *Effort: S.*
5. **Alpha speed-limit: stay signal-only.** The band-flash + triple buzz
   passes the no-clutter test precisely because it adds no number and no
   icon. If a numeric limit is ever shown, only as a *swap* while speeding
   (replace the minutes in the top bar), never as a fourth permanent
   element. *Effort: M, layout-per-family — defer until emulator pass.*

## Phone tweaks worth doing (setup quality, zero watch cost)

1. **Hide the Pebble section's controls while navigating.** Today
   `watchSection` (link status, Watch Display picker, Share Trip Log)
   renders in all three phases. Mid-ride the sheet should be: guidance
   card + End Route (+ the link *warning* footer, which already appears
   only when there's a problem). Theme-picker mid-ride is not a riding
   need. *Effort: S, `ContentView.swift`.*
2. **Persist the transport mode.** Watch theme persists
   (`UserDefaults "watchTheme"`), costing resets to motorbike every
   launch (`NavigationController.swift:50`). One key, removes a
   pre-ride fiddle for non-motorbike riders. *Effort: S.*
3. **PlaceCard distance honesty.** The card subtitle shows straight-line
   distance ("Cafe · 1.2 km"), which in a river/bridge city understates
   the ride and sets a wrong expectation. Either compute routed
   distance+time on the card (one Valhalla call, reused by Go) or drop
   the number from the subtitle. Recommend routed time+distance —
   it's the one figure a rider wants before committing, still one screen.
   *Effort: M.*
4. **Traffic layer expectation.** The map shows Apple traffic
   (`showsTraffic: true`) but routes/ETAs ignore it. Riders will read
   that as "the app knows about this jam and chose it anyway". Either
   turn the layer off or accept the confusion deliberately — pick one
   consciously. *Effort: S.*
5. **Recents in the idle sheet (the one additive feature recommended).**
   Last 3–4 destinations as rows under the search field, idle phase only.
   Daily trips (home/work/market) become two taps; nothing changes while
   riding or on the watch. Favourites beyond that = stock-Maps territory;
   stop at recents. *Effort: M.*

## Explicitly do not add (guardrails)

- Permanent speedometer or speed-limit number beside the top bar's three
  numbers — the top bar is full by design (remaining/minutes/ETA already
  answer "how far / how long / when", the three trip questions).
- Camera/sign icons in the middle zone, POI categories, lane graphics,
  route lists on the watch — each steals the distance+icon hero area.
- Watch input beyond, at most, a SELECT acknowledge — gloves + motion make
  watch interaction while riding a safety negative; the watch must never
  *require* a tap.
- Destination name, clock, battery or connectivity icons on the nav
  screen — the band is for the next action, not status (status already
  has its dedicated screens: Connecting…/Disconnected).
- Route-choice picker, traffic colours, or turn-by-turn verbosity on the
  watch. Phone-only, and only before the ride starts.
- Accounts, sync, push, premium gates (see ALPHA-FEATURE-FEASIBILITY §7).

## Priority order

| # | Change | Where | Effort |
|---|---|---|---|
| 1 | Time-based approach buzz (clamp 50–150 m @ ~8 s) | watch | S |
| 2 | ToCorner band text only when stopped | watch | S |
| 3 | Shorten Valhalla-fallback instructions | phone → watch | S–M |
| 4 | Drop redundant arrived subtitle | watch | S |
| 5 | Hide Pebble controls while navigating | phone | S |
| 6 | Persist transport mode | phone | S |
| 7 | PlaceCard routed time/distance (or drop straight-line) | phone | M |
| 8 | Traffic layer on/off decision | phone | S |
| 9 | Recents (idle sheet only) | phone | M |
| 10 | Numeric limit swap while speeding (only after alpha emulator pass) | watch | M |

## Two guardrail exceptions worth having on Vietnamese roads

Mockups: `docs/mockups/guardrail-mockups.png` (generator:
`docs/mockups/generate_mockups.py`), drawn at native sizes for flint
(144×168 B/W), emery (200×228) and gabbro (260×260 round) — normal /
speeding / camera-ahead.

![Guardrail-exception mockups: normal, speeding, camera ahead, on flint, emery and gabbro](mockups/guardrail-mockups.png)

**Why these two, here:** speeding and penalty-camera fines (speed, red
light, phone use) are among the largest traffic penalties relative to
income, the camera network in Hanoi/HCMC keeps growing, and with the
phone pocketed the watch is the rider's *only* speedometer — today it
shows no speed at all. That is a genuine gap stock Maps doesn't fill
either, so it earns space a generic feature wouldn't. Everything else in
the guardrails list stays out.

**Design rules that keep them non-distracting:**

1. **No new permanent element; each state owns one zone.** Camera-ahead
   recolours the **top zone** (amber with black text on colour watches;
   inverted flash on entry, then steady inverted, on B/W) — the big
   coloured area is the sign, readable in peripheral vision. Speeding
   changes **no colours anywhere**: the buzz is the alarm (owner's call —
   a colour flash on top of it was two alarms for one event), and the
   bottom caption **swaps entirely** for two plain lines —
   `▲ 54 km/h` / `Limit 50` (VI: `Giới hạn 50`) — while sustained. The
   triangle is drawn as a `GPath` shape (system fonts have no guaranteed
   `▲` glyph); it beat the original dot and seven other candidates
   (`docs/mockups/speed-glyph-candidates.png`): warning semantics that
   match Vietnam's triangular road signs, and legible at 13 px in 1-bit
   where outline+`!` goes muddy and text glyphs (`•`, `!`) read too light.
   turn still reads from the middle distance + icon, and the direction
   caption returns the moment the rider is back under the limit. The
   top bar is identical in every state, and the moment the state clears
   the screen is pixel-identical to today.
2. **Colour is never the only channel.** Camera has its top-zone change
   *and* a double-short buzz; speeding has its caption *and* a triple-
   short buzz — distinct from step (1×250 ms), route (500 ms) and
   approach (150-100-150). If both fire together, speeding wins (its
   buzz; the camera buzz is suppressed, not queued behind it).
3. **Phone computes, watch reacts — and speeding must be sustained.**
   `SustainedSpeedingTracker` (`AlphaFeatures.swift`) only lets the
   bottom-band flash fire after **10 s continuously over the limit**
   (owner's 10–15 s range; dip tolerance 2 s so a flutter doesn't reset,
   sample gaps capped at 5 s). This applies on *long* limit segments
   (≥1 km remaining in the current segment — the "long distance route"
   case); on short segments the flash is immediate, since a 10 s delay
   could outlast the segment. Implementation: `Guidance` sends the
   limit to the watch only while flashing, so the watch's existing
   speed-vs-limit comparison inherits the delay unchanged. Camera state
   needs the §10 dataset plus an appended `AlertKind` key; the top-zone
   recolour (and B/W entry flash on the existing 1 s tick) is watch-side
   work at implementation time.
   While flashing, the phone should also suggest a 1 s poll so the
   speed caption never goes stale on a 10 s stretch. Verified on the
   Pebble emulator (QEMU screenshots `docs/mockups/emu-speeding-*.png`:
   emery/flint/gabbro all render the swapped caption correctly, no
   overflow at 144 px). Vietnamese caption glyphs come from the
   Vietnamese language pack, not stock emulator fonts.
4. **Data honesty for cameras.** Per ALPHA-FEATURE-FEASIBILITY §10 the
   dataset starts as personal pins + OSM extract (8 mapped cameras in
   greater Hanoi today) — the amber flash must only fire for alerts
   actually in the dataset, and the ⓘ screen states coverage plainly.
   An alert that cries wolf on incomplete data would train riders to
   ignore the one signal that matters here.

**Status-bar camera token (how the icon fits, mockups v5).** While a
camera is inside its alert window, the top bar's *minutes* token swaps
to `[camera glyph] 300m` — remaining distance and ETA stay, so the bar
still answers the trip questions and the camera token is the only
addition, only for seconds. Minutes is the right sacrifice: it's the
most redundant token (remaining km + ETA clock already bracket it).
If a platform's measured widths ever overflow, drop ETA next — never
overlap, never shrink below the layout's font sizes.

- **Glyph:** drawn procedurally in `prv_draw` (filled body rect +
  top bump + lens circle punched in the top-zone colour), ~13×10 px on
  small watches, ~16×12 on big ones. No bitmap resources or icon
  pipeline, tints with the top-bar foreground automatically (black on
  amber, white on inverted B/W), and crisp at 1-bit. A bitmap camera
  from `build_icons.py` is the fallback if the drawn glyph reads poorly
  on hardware.
- **Distance:** phone sends `AlertKind` + `AlertDistM` (appended keys,
  §10); the watch dead-reckons the distance down with the last speed
  exactly like the maneuver distance, and the phone suggests 1 s polls
  while an alert is active. Buzz: double-short once on entering the
  window; speeding's triple-short suppresses it if both fire.
- **Zones stay independent:** camera owns the top zone + status token;
  sustained speeding owns the bottom caption. Both can show at once;
  neither borrows the other's space.
