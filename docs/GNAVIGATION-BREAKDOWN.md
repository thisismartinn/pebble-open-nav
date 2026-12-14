# G Navigation 1.8 — complete function breakdown (from decrypted IPA)

Source: `G Navigation_1.8.ipa` (33 MB, build 555, bundle `com.gnavigation.mobile`,
team `5PXAPYJZ2Y`). Evidence was taken directly from the decrypted bundle:
`Info.plist`, `en.lproj/Localizable.strings` (1,722 keys, binary plist),
embedded asset names in `Assets.car` (164 images), the Swift filename leaks in
the binary (40 `.swift` files), linked libraries (`otool -L`), code-signature
entitlements, and the plain-English UI copy in the strings file. Where a claim
is inferred from copy rather than a manifest key, it is phrased as such.

> Companion doc: `ALPHA-FEATURE-FEASIBILITY.md` maps every item below onto
> Pebble Open Nav (phone + watch constraints, what already exists, effort).

---

## 1. Platform & stack

| Item | Value |
|---|---|
| App | G Navigation (display name), executable `GNavigation` |
| Version | 1.8 (555) |
| Min OS | iOS 16.4, iPhone only (`UIDeviceFamily = 1`), arm64 thin slice |
| UI | SwiftUI + UIKit, Combine |
| Map rendering | MapLibre Native 6.31.0 (only embedded dynamic framework, 7.7 MB) |
| Routing (on-device SDK) | Valhalla via `valhalla-mobile` (C++, statically linked; `ValhallaMobile_Valhalla.bundle` with `default.json` + `tzdata.tar`) |
| Speech | sherpa-onnx / ONNX Runtime statically linked (Whisper, Zipformer, Paraformer, FunASR-nano ASR; Kokoro TTS hints) + iOS `AVSpeechSynthesizer` fallback |
| Backend SDKs | Firebase Core/Messaging/Installations (SPM, statically linked; data collection & auto-init off), GoogleUtilities, nanopb, protobuf, Abseil, Promises |
| Xcode/SDK | Xcode 27.2 / iphoneos27.2 |
| Decrypted? | Yes — `LC_ENCRYPTION_INFO_64 cryptid 0`; no `SC_Info`, no `embedded.mobileprovision`, no `GoogleService-Info.plist` (device dump) |

Leaked Swift files (40) that name the features: `GNavigationApp`,
`NavigationHomeView`, `NavigationLocationService`, `DestinationSearchView`,
`OpenStreetMapGLView`, `GoogleMapsWebPin`, `SharedPlaceLink`,
`SharedPlaceMatcher`, `PlusCode`, `OfflineMaps`, `OfflineMapsPage`,
`OfflineMapActivity`, `GnaviMapDownloadActivity`, `GnaviMapTour`,
`SherpaOnnx`, `OfflineVoiceDownloadSheet`, `OfflineVoiceText`,
`PaywallView`, `RidePaywallSheet`, `CommunityCamera`,
`CommunitySignCatalog`, `RoadIncidentDraftView`, `RoadIncidentPreview`,
`RouteSignFeedbackView`, `BackgroundHold`, `StationDetailsView`,
`NewsFeedView`, `WatchConnectionView`, `WatchDisplayView`,
`ZeppConnection`, `GnaviOnWatchMapPage`, `GnaviFacePreview`,
`LegacyFacePreview`, `ZeppMapFacePreview`, `WristTurnNotice`,
`GnaviRoadDetails`, `ValhallaConfig`.

Extensions:

- `NavigationLiveWidget.appex` (193 KB, min iOS 16.2) — WidgetKit +
  Live Activities: navigating / arrived / simulation / waiting-for-GPS states,
  speed limit, ETA.
- `GNavigationShare.appex` (132 KB, min iOS 16.0) — share extension accepting
  text + web URLs; parses a place/map link in the shared text.

One AppIntent: `StopGnaviMapDownloadIntent` (stops an offline-map download
from Live Activity / system UI).

## 2. Core navigation

- **Turn-by-turn guidance** while navigating: maneuver arrow/icon, distance
  to next maneuver, street/road name, secondary info (next-next turn, lanes).
- **Maneuver icon taxonomy (64 PNGs at app root):** `depart`,
  `straight`, `destination{,_left,_right,_straight}`, `fork_{left,right}`,
  `keep_{left,right}`, `merge{,_left,_right}`,
  `name_change`, `turn_{slight,normal,sharp}_{left,right}`, `u_turn_{left,right}`,
  `on_ramp_*` and `off_ramp_*` (slight/normal/sharp/keep/u-turn × L/R),
  and roundabouts: `roundabout_enter_{cw,ccw}`, `roundabout_exit_{cw,ccw}`,
  `roundabout_enter_and_exit_{cw,ccw}[_{slight,normal,sharp}_{left,right} |
  _straight | _u_turn]`.
- **Route preview & alternatives:** preview a route before starting, "find
  more routes", choose among alternatives, "no suitable alternative route"
  handling. Sources: own routing server (signed-in) with a backup service
  (guest/random account on device) for motorbike/car; walking routes via own
  server; **15-second fallback replacement route** if no answer arrives.
  Server receives start, destination, vehicle type, avoidance choices.
- **Traffic-rule compliance check:** "No route found that complies with
  current traffic rules" — routes are filtered/checked against time-of-day /
  turn restrictions ("time rules") along the route.
- **Vehicle profiles:** motorbike (always avoids expressways), car, bicycle,
  walking. Avoidances: expressways, ferries (and server-side surfaces/polygons
  via Valhalla costing options: `avoid_bad_surfaces`, `avoid_polygons`,
  `use_truck_route`).
- **Route simulation / test ride:** simulated navigation at 30 km/h without
  moving; can pause/resume, reaches end-of-route state; also used to test the
  watch link end-to-end.
- **Rerouting / off-route recovery** (implied by "Finding a route…",
  "No route to simulate", destination kept across app termination).
- **Trip persistence:** destination of the trip in progress is stored so the
  trip can resume if iOS kills the app; deleted at trip end.
- **Arrival handling:** "Arrived at the gate; your destination is inside,
  about %lld m away", arrived state in Live Activity.

## 3. Map & rendering (phone)

- MapLibre GL map with OSM-based styles served from
  `tiles.gnavigation.men` and OpenFreeMap
  (`tiles.openfreemap.org/planet`, styles `liberty`/`fiord`, fonts, sprites),
  Overture Maps places/transportation attribution, ESRI ArcGIS satellite
  imagery layer, S3 Terrarium elevation tiles.
- Map follows user; tap location button to recenter; initial view is a sample
  area of Ho Chi Minh City until location is granted.
- Settings: map style/type, zoom, sharpness (px), details level, 3D buildings,
  POI sprite (`osm-carto-poi@3x`).
- Guidance panel position (top/bottom), size (80–150%), presets; panel tap
  expands full instruction (also on watch).
- Screen keep-on during trip is optional ("Let the screen sleep; raise your
  wrist… / keeps the screen on during the trip").

## 4. Place search & destinations

- Text search ("Search for a place or address") with location-biased ranking;
  backup search service first, own server when signed in and backup empty.
- Tap-on-map reverse geocode (own server, signed-in only).
- Recents, recent searches, favourites (Home/Work-style named favourites),
  recent places — all stored on-device only.
- **Place import:** share extension + paste handling for Google Maps links
  (place links and Directions links; place-ID-only links rejected with
  guidance), raw coordinates, and **Plus Codes** (short codes need city or
  location context), `gnavigation://` URL scheme, universal link
  `gnavigation.men/p/…`.
- VinFast locators: showroom/charging-station catalog from
  `vinfastauto.com` locators + `static-cms-prod.vinfastauto.com`, with live
  port availability (`%lld/%lld charging ports available`) requiring sign-in;
  scooter-charging depot data from S3. Station details view included.

## 5. Speed limits, cameras & road signs (the differentiator)

- **Speed limits along route** from the routing service, shown on the
  guidance card, watch face, and Lock Screen Live Activity; "Speed limit",
  "Upcoming speed limit", "Lower speed limit ahead".
- **Speed-window/section grouping:** may send (signed-in, HTTPS) only
  distances-along-route + speed values + vehicle type + break positions to
  group repeated limit symbols/alerts; no coordinates stored server-side.
- **Camera alerts:** speed, red-light + speed, bus-lane, HOV/priority-lane,
  phone-use, following-distance, noise, dummy, enforcement, other. Alert
  distance (Auto ≈ 15 s ahead, 150–500 m), spoken repeat when speeding,
  screen flash + vibration on the watch (center 2 s → edge; red flash 4 s
  when speeding).
- **Speeding alerts:** margin setting ("Alert above the limit by +X km/h"),
  watch speedometer calibration offset (correct watch speed to match vehicle
  speedometer), stale-GPS guard (no vibration on stale fix).
- **Road-sign layer:** prohibition and information signs shown on map + sign
  card, optionally spoken per category: no stopping/parking/turn/U-turn/
  overtaking, etc. **HUD mode without a route:** reads signs 1 km ahead on
  the current road and shows limit + signs + cameras + speed on the watch.
- **Community sign catalog (75 sign codes):** prohibitions (no entry, no
  vehicles/cars/motorcycles/mopeds/bicycles/pedestrians/tractors/trailers/
  buses-and-trucks/dangerous goods, no left/right/straight/U-turn variants,
  no overtaking/truck overtaking, end-of-prohibition signs), limits
  (speed 5–130 in steps, weight, axle load, height, width, length),
  information (crosswalk, school, curves, intersection, merge, fork, exit,
  traffic light, railroad, tunnel, toll booth/ETC, fuel, EV charging,
  parking, residential start/end, lane/shoulder ends, speed bump).
  Assets in `Assets.car` include `community_sign_*`, speed roundels
  (`community_speed_5`…`_130`), and warn-roundels for the watch faces.

## 6. Voice guidance

- Spoken turns, street names, speed limits and cameras, works with screen
  locked (background `audio` mode).
- Default: iOS system voice (Enhanced voices via iOS Accessibility).
- Downloadable offline Vietnamese voice **"Mai Anh"** (VieNeu-TTS based,
  sherpa-onnx runtime in-bundle): downloads once over Wi-Fi (size shown,
  mobile-data warning), current voice keeps speaking until the new one
  finishes; Vietnamese guidance omits road names (shown on card/watch).
- Offline-voice system background-download identifiers:
  `com.gnavigation.offline-voice.{engine,wifi,cellular,install}`.
- Voice preview, per-language voice choice, voice on/off.

## 7. Offline maps (phone)

- Downloadable province maps (Vietnam, Thailand, Indonesia currently):
  province-level units using bundled locator blobs
  (`vietnam-province-locator-v1.bin` — 34 provinces, 403 polygon components,
  derived from the thanglequoc Vietnamese-provinces database;
  `abroad-province-locator-v1.bin`), PMTiles bundles
  (`vn-roads`, `vn-map…buildings`, `gnavi-extra-20261115.pmtiles`).
- Download states: downloading / paused / finished / failed; Live Activity
  shows progress; can be stopped from system UI (AppIntent above).
- "Offline directions" states (ready / not downloaded / not enough storage /
  not available here) — routing inside downloaded areas is computed on-device.
- Watch-side offline map: whole province sent over Bluetooth; far-from-user
  parts reduced to main roads if watch storage is tight.

## 8. Watch companion (the other half of the product)

Two watch ecosystems, both driven over Bluetooth through the maker's phone
app — **not** Apple Watch:

- **Huawei** via Huawei Health / Wear Engine (`huaweischeme`,
  `huaweihealthwearengine` query schemes; `NSBluetoothAlwaysUsageDescription`
  explains it). Watch app "Gnavi" installed from AppGallery; phone sends
  directions, map frames, and a full offline province map as files.
- **Amazfit/Zepp OS** via the Zepp app (`zepp`, `amazfit`, `huamiwatch`
  schemes): Zepp app must be running; G Navigation asks the watch to open
  its app; watch app installed from the Zepp App Store ("G Navigation").
  Supported models listed in copy (Bip, Active, Balance, Cheetah, T-Rex,
  GTR/GTS, Falcon, Active 2/3 variants, Watch GT/FIT families for Huawei).

Watch features:

- **Two display modes:** (a) full-screen **text guidance** (arrow, distance,
  street name, secondary number) and (b) **map mode**: phone renders MapLibre
  frames along the route and streams them to the watch (map panel + guidance
  plate), with zoom/sharpness/rotation-to-heading options, full-screen and
  ETA-at-top layouts for round faces, sideways-worn (handlebar) mode.
- **Battery saver:** beyond 1 km from the next turn, phone stops sending map
  frames and the watch falls back to text/HUD; map resumes ~500 m before the
  turn. "Map only near turns" variant.
- **HUD styles:** multiple HUD styles (speed, limit sign, signs ahead,
  cameras) on the watch face; HUD without a route (see §5).
- **Watch-face customisation from the phone:** text size (80–150%+ presets),
  colours (separate for map panel vs text screen), dark background, guidance
  panel position (top/bottom), ETA placement, vibration patterns (1–5 short
  pulses per turn; distinct speeding/camera patterns), watch language
  (independent of phone language, needs watch ≥ 2.1.0), wrist orientation.
- **Speed display** with user calibration offset; speeding flash/vibration.
- **Map transfer tuning:** file vs message transport (file = fast but fills
  watch memory, may auto-restart; message = slower ~5–6 s/frame, no fill);
  frame size/sharpness trade-offs; auto-restart after many frames to clear
  image memory; link-quality ("slow mode") detection and recovery.
- **Offline-on-watch:** search places and navigate on the watch without the
  phone once the province map + guidance data are sent (newer Gnavi).
- **Connection UX:** pairing flow per ecosystem, connection test (45 test
  packets + 1 test file with byte/packet-loss stats, KB/s estimates),
  "test ride", encrypted trip/connection log (90 days, no account/coords)
  shareable to Telegram support, 5-minute silent notification while
  navigating to keep Huawei Health/Zepp connected.

## 9. Community contributions (Waze-like, moderated)

Policy in `CommunityPolicy.json` (vi/en/… manuals). Requires sign-in and a
recent Apple App Attest attestation on iOS.

- **Report a road sign:** photograph the sign (camera + compass heading +
  GPS accuracy ≤ 30 m required, speed captured), or move the pin on the map;
  choose sign type/value/unit from the catalog, direction of travel the sign
  applies to, optional photo (faces/plates warning), private description
  (≤200 chars, admin-only). Can be done standing still without a trip.
- **Report an incident:** accident, broken-down vehicle, jam, obstacle,
  road works, flooding, heavy rain — with photo; visible to nearby users on
  the map; auto-expires after ~1 hour; can be confirmed ("still right?") or
  reported as not real; photo visible only on tap; reporter can be blocked.
- **Report cameras** (fixed): position source (GPS point vs map-pinned),
  direction, vehicle type.
- **Queue & upload rules:** on-device queue ≤200 items / 7 days; uploads only
  after trip ends / when idle, never during guidance; raw reports, descriptions
  and photos deleted after 60 days; contributions reviewed by admins before
  going live; deleting the account deletes reputation, keeps contributions
  anonymously.
- **Acknowledgement flow:** "You can only report a sign you have just passed,
  within 15 minutes of passing it" for drive-by reports from guidance.

## 10. Accounts, premium, notifications

- **Account (contribution identity):** Sign in with Apple or Google
  (OAuth client ID in plist; Google sign-in button noted as "not set up for
  iOS yet" in one string). Browsing, search and route preview need no account;
  **starting navigation and contributing require sign-in**. One account per
  device at a time; account deletion in Settings → Account; pending
  sign-out/deletion retry queue.
- **Premium (one-time lifetime IAP):** `gnav_premium_lifetime`, StoreKit,
  "Buy once, keep it for good, no renewal", gift codes via App Store sheet,
  restore purchases, `PremiumStore`/`PaywallView`/`RidePaywallSheet`.
  Premium gates **starting navigation** ("Your route is ready. Premium is
  needed to start navigating") and some watch features ("enhanced" tier
  naming in strings). Flag `GNavPaywall = YES` in plist.
- **Push notifications (FCM):** opt-in on first launch; in-app inbox (last 100,
  swipe to delete); used for announcements and to keep the watch companion
  app connected during trips. No ads, no analytics, no tracking
  (privacy manifest: tracking = false; data collection defaults off).

## 11. Extras

- **News feed** (`NewsFeedView`) in-app.
- **Diagnostics:** shareable encrypted log file; diagnostics upload endpoint
  (`get.gnavigation.men/api/diagnostics`); remote notices config for Huawei
  (`…workers.dev/api/notices?platform=ios`).
- **Update checks:** `get.gnavigation.men/api/ios-release`;
  TestFlight-ended handling ("Get G Navigation from the App Store").
- **WhatsNew / install-guide assets** in `Assets.car` (watch install steps
  per ecosystem, in vi/en/zh).
- **16 app localizations:** vi (source), en, zh-Hans, zh-Hant, de, es, fr, hi,
  id, it, ja, ko, pt-BR, ru, th, tr. (`CFBundleLocalizations` lists only
  vi/zh-Hans/zh-Hant; the rest ship anyway.)
- **Permissions copy** covers: location while-in-use + precise-navigation
  temporary purpose, camera, motion (compass for sign reports), Bluetooth.

## 12. Backend surface (from strings)

| Host | Purpose |
|---|---|
| `api.gnavigation.men` | account / contributions / routing-when-signed-in |
| `get.gnavigation.men/api/{services,diagnostics,ios-release}` | config, diagnostics, release check |
| `map.gnavigation.men/v1/route` | routing (signed-in) |
| `tiles.gnavigation.men/…` | `vn-roads.pmtiles`, `vn-map`, `gnavi-extra-20261115.pmtiles`, `watch-squares` |
| `tiles.openfreemap.org` | planet tiles, liberty/fiord styles, fonts, sprites |
| `s3.amazonaws.com/elevation-tiles-prod` | Terrarium elevation |
| `server.arcgisonline.com` | satellite imagery |
| `vinfastauto.com` / `static-cms-prod.vinfastauto.com` | VinFast locator catalog |
| `g-navigation-*.gg-huawei.workers.dev` | Huawei watch notices/tiles |
| `t.me/gnavigation` | support group |
| Firebase (`g-navigation-a542d`) | push (FCM) only in practice |

Note: `FirebaseAPIKey`, `MapStyleLightURL`, `MapStyleDarkURL` and
`DarkMapArchiveURL` are **empty** in the dumped plist — values are injected
at build/run time or scrubbed in this dump. Huawei Wear Engine secrets are
present in plaintext in `Info.plist` (not reproduced here).
