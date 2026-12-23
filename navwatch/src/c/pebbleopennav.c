#include <pebble.h>

// Polls the phone for the current navigation step (PROTOCOL.md). The watch drives
// the polling so that each request wakes the (possibly suspended) Pebble iOS app;
// the phone suggests when to ask next (Poll).
#define POLL_MS 3000            // without the phone's Poll (older nav app, State 3)
#define POLL_NEAR_MS 1000       // poll faster when the turn is close
#define POLL_NEAR_M 300
#define POLL_HINT_MIN_MS 500    // the phone's Poll is clamped to this range
#define POLL_HINT_MAX_MS 10000
#define RETRY_MS 500            // after an outbox failure or APP_MSG_BUSY
#define PREDICT_MAX_MS 20000    // stop counting down this long after the fix...
#define PREDICT_MAX_M 500       // ...or this far from it (10 s polls at highway speed)
#define CONNECTING_MS 20000     // no reply for this long during a trip: Connecting…
#define LOST_MS 40000           // ...and for this long: Disconnected
#define BT_LOST_MS 10000        // Bluetooth to the phone down for this long: Disconnected
#define END_SCREEN_MS 10000
#define SWITCH_M 10             // ToCorner phase: the next step's full screen below this
#define APPROACH_M 100          // fallback approach buzz distance when speed is 0
#define APPROACH_MIN_M 50       // speed-aware approach window lower bound
#define APPROACH_MAX_M 150      // speed-aware approach window upper bound
#define APPROACH_SEC 8          // approach buzz lead time in seconds
#define SPEED_YIELD_M 70        // keep turn caption visible instead of speeding inside this radius
#define BUZZ_GAP_MS 2000        // between the end of one buzz and the start of the next
#define BUZZ_STALE_MS 3000      // a buzz still waiting after this long is dropped

// Maneuver codes (PROTOCOL.md); each has its icon in ICONS.
enum {
  M_NONE = 0, M_STRAIGHT, M_LEFT, M_RIGHT, M_SLIGHT_LEFT, M_SLIGHT_RIGHT, M_UTURN_LEFT, M_ARRIVE,
  M_SHARP_LEFT, M_SHARP_RIGHT, M_KEEP_LEFT, M_KEEP_RIGHT, M_UTURN_RIGHT, M_ROUNDABOUT_RIGHT,
  M_ROUNDABOUT_LEFT, M_ROUNDABOUT_STRAIGHT, M_ROUNDABOUT_UTURN, M_RAMP_LEFT, M_RAMP_RIGHT,
  M_MERGE_LEFT, M_MERGE_RIGHT
};
// 64x74 on emery and gabbro, 44x52 elsewhere (1 bit on black and white): package.json.
static const uint32_t ICONS[] = {
  RESOURCE_ID_ICON_STRAIGHT, RESOURCE_ID_ICON_TURN_LEFT, RESOURCE_ID_ICON_TURN_RIGHT,
  RESOURCE_ID_ICON_SLIGHT_LEFT, RESOURCE_ID_ICON_SLIGHT_RIGHT, RESOURCE_ID_ICON_UTURN_LEFT,
  RESOURCE_ID_ICON_ARRIVE, RESOURCE_ID_ICON_SHARP_LEFT, RESOURCE_ID_ICON_SHARP_RIGHT,
  RESOURCE_ID_ICON_KEEP_LEFT, RESOURCE_ID_ICON_KEEP_RIGHT, RESOURCE_ID_ICON_UTURN_RIGHT,
  RESOURCE_ID_ICON_ROUNDABOUT_RIGHT, RESOURCE_ID_ICON_ROUNDABOUT_LEFT, RESOURCE_ID_ICON_ROUNDABOUT_STRAIGHT,
  RESOURCE_ID_ICON_ROUNDABOUT_UTURN, RESOURCE_ID_ICON_RAMP_LEFT, RESOURCE_ID_ICON_RAMP_RIGHT,
  RESOURCE_ID_ICON_MERGE_LEFT, RESOURCE_ID_ICON_MERGE_RIGHT,
};
_Static_assert(ARRAY_LENGTH(ICONS) == M_MERGE_RIGHT, "one icon per maneuver code");

enum { SCR_START, SCR_NAV, SCR_CONNECTING, SCR_DISCONNECTED, SCR_END };
// State values from the JS; ST_WAITING until the JS first answers.
enum { ST_WAITING = 0, ST_NO_TRIP = 1, ST_ROUTING = 2, ST_NO_PHONE = 3 };

static Window *s_window;
static Layer *s_layer;
static GPath *s_nav_arrow;
static GPath *s_warn_triangle, *s_warn_triangle_big, *s_warn_triangle_xl;  // speeding caption glyph (alpha-feature)
static GBitmap *s_icon;     // the icon of s_icon_code, loaded when first drawn
static int s_icon_code;
static GTextAttributes *s_band_flow;  // getafix: the band's lines follow the circle
static AppTimer *s_poll_timer, *s_second_timer, *s_switch_timer, *s_flash_timer;
static int64_t s_poll_due_ms;

// The current step, as received. Distance and remaining are at the GPS fix, which
// was s_age_ms old when the JS got it; s_rx_ms is when the watch got it.
static int32_t s_step_id;       // from the nav app; a change means a new step (0: not sent)
static int s_maneuver = M_NONE;
static int s_distance, s_remain_m, s_remain_s, s_speed_cms, s_age_ms;
static int s_speed_limit;  // SpeedLimit km/h (alpha-feature); 0: unknown/not sent
static int s_alert_kind, s_alert_dist;  // camera ahead (alpha-feature); 0: none
static int64_t s_cam_since_ms;          // when the current camera alert arrived (B/W flash)
static int s_last_moved;                // metres dead-reckoned since the fix (set by prv_predict)
static int s_to_corner = -1;    // ToCorner: metres to the corner being taken (-1: not sent)
static int64_t s_rx_ms;
static int64_t s_stopped_since_ms;  // when speed hit 0 inside a ToCorner phase
// The ToCorner phase: the next step arrived ahead of the corner being taken, so the
// screen keeps the corner's own arrow and counts down to it without text (or shows
// the corner's text if stopped >= 3 s) until under SWITCH_M, then swaps to the next step.
// Ends for good for this step: a step without ToCorner, or the local switch.
static bool s_phase;
static int s_corner_maneuver = M_NONE;
static char s_corner_instr[96] = "";
static bool s_approach;  // the approach buzz is armed for this step
static char s_instr[96] = "";
static char s_gps[48] = "";
static int s_state = ST_WAITING;
static bool s_trip = false;      // showing a step (or Connecting…/Disconnected with the last one)
static bool s_had_trip = false;  // seen a real step this session, so an "ended" is ours
static bool s_ended = false, s_arrived = false;

// Buzzes, one at a time: PebbleOS drops a vibe asked for while another one plays.
enum { BUZZ_NONE, BUZZ_STEP, BUZZ_ROUTE, BUZZ_APPROACH, BUZZ_SPEEDING, BUZZ_CAMERA };
static int s_buzz_waiting = BUZZ_NONE;  // the one waiting slot
static int64_t s_buzz_asked_ms;         // when the waiting one was asked for
static int64_t s_buzz_free_ms;          // the next buzz may start from here
static AppTimer *s_buzz_timer;

// The link to the phone during a trip (design/WATCH_LAYOUT.md, connection states). A
// reply is any message from the JS: a step, a State or an Ended.
static int64_t s_reply_ms;    // the last reply
static int64_t s_bt_down_ms;  // when Bluetooth to the phone dropped; 0 while it is up
static bool s_no_phone;       // the last reply was State 3 (the nav app not answering)
static bool s_lost;           // Disconnected, until the next good step

// Vietnamese or English. Starts from the watch's language (set by its language
// pack), then follows the phone's language, which the JS sends with every message.
static bool s_vi = false;
#define TR(en, vi) (s_vi ? (vi) : (en))

// Light theme: dark text on white is far easier to read in sunlight. The phone
// decides (automatic: sunrise to sunset). Until it answers at launch, a fixed
// Light/Dark choice is reused; with Automatic the watch guesses by the time of day.
#define PERSIST_KEY_LIGHT 1
#define PERSIST_KEY_AUTO 2
#define PERSIST_KEY_SOUND 3
static bool s_light = false;
static bool s_sound = true;
#ifdef PBL_RGB_BACKLIGHT
static int s_backlight_tint = 0;  // 0: system default, 1: amber (camera), 2: red (speeding/lost)
#endif

// fg is the top bar, distance and icon on the step screens, and the subtitle on the
// start and end screens; band and band_text are only used by the step screens.
typedef struct {
  GColor bg, fg, band, band_text, arrow, title;
} Theme;

// Colours from design/WATCH_LAYOUT.md. On black and white the band is the background.
static Theme prv_theme(int screen) {
#ifdef PBL_COLOR
  const GColor green = GColorIslamicGreen;  // #00AA00
  if (screen == SCR_START) {
    if (s_light) return (Theme){ .bg = GColorWhite, .fg = GColorBlack, .arrow = green, .title = GColorBlack };
    return (Theme){ .bg = GColorBlack, .fg = GColorWhite, .arrow = green, .title = GColorWhite };
  }
  if (screen == SCR_END) {
    if (s_light) return (Theme){ .bg = green, .fg = GColorWhite, .arrow = GColorWhite, .title = GColorWhite };
    return (Theme){ .bg = GColorBlack, .fg = GColorWhite, .arrow = green, .title = green };
  }
  // The step, Connecting… and Disconnected: on round screens the background is the whole circle.
  const GColor bg = screen == SCR_DISCONNECTED ? GColorDarkCandyAppleRed : s_light ? green : GColorBlack;
  if (s_light) return (Theme){ .bg = bg, .fg = GColorWhite, .band = GColorWhite, .band_text = GColorBlack };
  return (Theme){ .bg = bg, .fg = GColorWhite, .band = GColorBlack, .band_text = GColorLightGray };
#else
  if (s_light) return (Theme){ GColorWhite, GColorBlack, GColorWhite, GColorBlack, GColorBlack, GColorBlack };
  return (Theme){ GColorBlack, GColorWhite, GColorBlack, GColorWhite, GColorWhite, GColorWhite };
#endif
}

// A system font, its dy (see prv_text) and its line height.
typedef struct {
  GFont font;
  int8_t dy, h;
} Font;

// Screen areas (Figma: asterix for short rectangular screens, obelix for tall ones,
// getafix for round ones). Only obelix and getafix have v3's bigger fonts and icons;
// the others keep v2's sizes, and chalk gets getafix's v2 layout scaled to 180 px.
typedef struct {
  int16_t top1_y, top2_y;          // top bar text line boxes; top2_y 0: one line
  int16_t top_max_w;               // max row-2 width on 2-row top bars before step-down/drop
  int16_t mid_y;                   // distance and icon, down to the band
  int16_t band_y;                  // instruction band, to the bottom of the screen
  int16_t band_text_w, band_pad_top, band_pad_bottom;
  int16_t lost_top_y, lost_mid_y;  // Disconnected: its top bar text, and where the middle starts
  int16_t icon_w, icon_h;          // turn icons
  bool big;                        // obelix, getafix: v3/v4 large sizes
} Layout;
static Layout s_layout;

// The fonts for the layout. top_small: row-2 fallback; status: Connecting… and Disconnected
// in the top bar; band_mid / band_small: fallbacks when the band text doesn't fit in band.
typedef struct {
  Font remain, top, top_small, status, dist, band, band_mid, band_small, title, sub;
} Fonts;
static Fonts s_fonts;

// Everything on screen. The layer is only redrawn when this changes.
typedef struct {
  uint8_t screen, maneuver;
  bool light;
  bool speeding;                       // warning block currently shown in band
  uint8_t cam_flash;                   // B/W inverted camera flash state
  const char *title;                   // start and end screens
  const char *status;                  // top bar instead of the distances
  char num[12], unit[4];               // distance to the next maneuver
  char remain[16], mins[16], eta[24];  // top bar
  bool cam;                        // camera ahead (alpha-feature): top zone + status token
  int cam_m;                       // dead-reckoned metres to it
  char band[96];
  char sub[48];                        // start and end screens
} View;
static View s_view;

static int64_t prv_now_ms(void) {
  time_t s;
  uint16_t ms;
  time_ms(&s, &ms);
  return (int64_t)s * 1000 + ms;
}

// Dead reckoning since the fix: distance to the maneuver, to the corner and to the
// destination count down at the last speed, until the prediction limits.
static void prv_predict(int *dist, int *to_corner, int *remain_m, int64_t *remain_ms) {
  int64_t ms = s_age_ms + (prv_now_ms() - s_rx_ms);
  if (ms < 0) ms = 0;
  if (ms > PREDICT_MAX_MS) ms = PREDICT_MAX_MS;
  if (s_speed_cms > 0 && ms * s_speed_cms > (int64_t)PREDICT_MAX_M * 100000) {
    ms = (int64_t)PREDICT_MAX_M * 100000 / s_speed_cms;
  }
  const int moved = (int)(ms * s_speed_cms / 100000);  // cm/s × ms → m
  s_last_moved = moved;
  const int64_t spent = s_speed_cms > 0 ? ms : 0;  // standing still: the time estimate holds
  *dist = s_distance > moved ? s_distance - moved : 0;
  if (to_corner) *to_corner = s_to_corner > moved ? s_to_corner - moved : 0;
  if (remain_m) *remain_m = s_remain_m > moved ? s_remain_m - moved : 0;
  if (remain_ms) *remain_ms = (int64_t)s_remain_s * 1000 > spent ? (int64_t)s_remain_s * 1000 - spent : 0;
}

static int prv_speed_kmh(void) {
  return (s_speed_cms * 36 + 500) / 1000;
}

// Speeding (alpha-feature): avoid integer truncation mismatch against the phone by
// comparing scaled cm/s * 36 against limit * 1000 directly.
static bool prv_speeding(void) {
  return s_speed_limit > 0 && s_speed_cms > 0 && (int64_t)s_speed_cms * 36 > (int64_t)s_speed_limit * 1000;
}

static int prv_approach_m(void) {
  if (s_speed_cms <= 0) return APPROACH_M;
  int m = (s_speed_cms * APPROACH_SEC) / 100;
  if (m < APPROACH_MIN_M) return APPROACH_MIN_M;
  if (m > APPROACH_MAX_M) return APPROACH_MAX_M;
  return m;
}

static bool prv_turn_critical(int dist) {
  return (s_maneuver >= M_ROUNDABOUT_RIGHT && s_maneuver <= M_ROUNDABOUT_UTURN) || dist <= SPEED_YIELD_M;
}

static void prv_sync_backlight(const View *v) {
#ifdef PBL_RGB_BACKLIGHT
  const int want = (v->screen == SCR_DISCONNECTED || v->speeding) ? 2 : v->cam ? 1 : 0;
  if (want == s_backlight_tint) return;
  s_backlight_tint = want;
  if (want == 2) light_set_color_rgb888(0xFF1800);
  else if (want == 1) light_set_color_rgb888(0xFF8800);
  else light_set_system_color();
#else
  (void)v;
#endif
}

// Distance to the maneuver: number and unit ("800" "m", "1.2" "km"), on two lines except on round screens.
static void prv_format_distance(View *v, int m) {
  if (m < 1000) {
    snprintf(v->num, sizeof(v->num), "%d", (m < 100) ? (m / 5) * 5 : (m / 10) * 10);
    strcpy(v->unit, "m");
  } else {
    if (m < 100000) snprintf(v->num, sizeof(v->num), TR("%d.%d", "%d,%d"), m / 1000, (m % 1000) / 100);
    else snprintf(v->num, sizeof(v->num), "%d", m / 1000);
    strcpy(v->unit, "km");
  }
}

// Top bar: "3.7km  11min  ETA 19:25" (PROTOCOL.md §4).
static void prv_format_top(View *v, int remain_m, int64_t remain_ms) {
  if (remain_m < 1000) snprintf(v->remain, sizeof(v->remain), "%dm", (remain_m / 10) * 10);
  else if (remain_m < 100000) {
    snprintf(v->remain, sizeof(v->remain), TR("%d.%dkm", "%d,%dkm"), remain_m / 1000, (remain_m % 1000) / 100);
  } else snprintf(v->remain, sizeof(v->remain), "%dkm", remain_m / 1000);
  const int remain_s = (int)(remain_ms / 1000);
  const int mins = remain_s > 0 ? (remain_s + 30) / 60 : 0;
  if (mins < 60) snprintf(v->mins, sizeof(v->mins), TR("%dmin", "%d phút"), mins < 1 && remain_s > 0 ? 1 : mins);
  else snprintf(v->mins, sizeof(v->mins), "%dh%02d", mins / 60, mins % 60);
  // While counting down this is the fix time + RemainS, so it doesn't flicker.
  const time_t eta = (time_t)((prv_now_ms() + remain_ms) / 1000);
  const struct tm *t = localtime(&eta);
  snprintf(v->eta, sizeof(v->eta), TR("ETA %02d:%02d", "Đến %02d:%02d"), t->tm_hour, t->tm_min);
}

// During a trip: Connecting… after CONNECTING_MS without a reply or as soon as Bluetooth
// drops; Disconnected (until the next good step) after LOST_MS without a reply, BT_LOST_MS
// without Bluetooth, or two State 3 in a row (prv_inbox_received).
static int prv_screen(void) {
  if (s_ended) return SCR_END;
  if (!s_trip) return SCR_START;
  const int64_t now = prv_now_ms();
  if (now - s_reply_ms >= LOST_MS || (s_bt_down_ms && now - s_bt_down_ms >= BT_LOST_MS)) s_lost = true;
  if (s_lost) return SCR_DISCONNECTED;
  return s_bt_down_ms || now - s_reply_ms >= CONNECTING_MS ? SCR_CONNECTING : SCR_NAV;
}

// --- Buzzes & Chimes ---

static void prv_play_chime(int buzz) {
#ifdef PBL_SPEAKER
  if (!s_sound || speaker_is_muted()) return;
  static const SpeakerNote step_notes[] = {
    { 84, SpeakerWaveformTriangle, 55, 0, 0 },
    { 88, SpeakerWaveformTriangle, 70, 0, 0 },
  };
  static const SpeakerNote approach_notes[] = {
    { 79, SpeakerWaveformSine, 45, 0, 0 },
    { 83, SpeakerWaveformSine, 55, 0, 0 },
  };
  static const SpeakerNote route_notes[] = {
    { 76, SpeakerWaveformTriangle, 55, 0, 0 },
    { 79, SpeakerWaveformTriangle, 55, 0, 0 },
    { 84, SpeakerWaveformTriangle, 80, 0, 0 },
  };
  static const SpeakerNote camera_notes[] = {
    { 93, SpeakerWaveformTriangle, 60, 0, 0 },
    { 0, SpeakerWaveformSine, 50, 0, 0 },
    { 93, SpeakerWaveformTriangle, 60, 0, 0 },
  };
  static const SpeakerNote speeding_notes[] = {
    { 74, SpeakerWaveformTriangle, 65, 0, 0 },
    { 0, SpeakerWaveformSine, 45, 0, 0 },
    { 74, SpeakerWaveformTriangle, 65, 0, 0 },
    { 0, SpeakerWaveformSine, 45, 0, 0 },
    { 74, SpeakerWaveformTriangle, 65, 0, 0 },
  };
  switch (buzz) {
    case BUZZ_STEP: speaker_play_notes(step_notes, ARRAY_LENGTH(step_notes), 80); break;
    case BUZZ_ROUTE: speaker_play_notes(route_notes, ARRAY_LENGTH(route_notes), 85); break;
    case BUZZ_CAMERA: speaker_play_notes(camera_notes, ARRAY_LENGTH(camera_notes), 85); break;
    case BUZZ_SPEEDING: speaker_play_notes(speeding_notes, ARRAY_LENGTH(speeding_notes), 85); break;
    default: speaker_play_notes(approach_notes, ARRAY_LENGTH(approach_notes), 70); break;
  }
#else
  (void)buzz;
#endif
}

static bool prv_buzz_is_nav(int buzz) {
  return buzz == BUZZ_ROUTE || buzz == BUZZ_STEP || buzz == BUZZ_APPROACH;
}

static void prv_buzz_play(int buzz) {
  static const uint32_t approach[] = { 100, 90, 280 };           // short-long (470 ms)
  static const uint32_t speeding[] = { 110, 80, 110, 80, 110 };  // three quick pulses (490 ms) (alpha-feature)
  static const uint32_t camera[] = { 240, 80, 100 };             // long-short (420 ms) (alpha-feature)
  int ms;
  switch (buzz) {
    case BUZZ_STEP: vibes_short_pulse(); ms = 250; break;
    case BUZZ_ROUTE: vibes_long_pulse(); ms = 500; break;
    case BUZZ_SPEEDING:
      vibes_enqueue_custom_pattern((VibePattern){ .durations = speeding, .num_segments = ARRAY_LENGTH(speeding) });
      ms = 490;
      break;
    case BUZZ_CAMERA:
      vibes_enqueue_custom_pattern((VibePattern){ .durations = camera, .num_segments = ARRAY_LENGTH(camera) });
      ms = 420;
      break;
    default:
      vibes_enqueue_custom_pattern((VibePattern){ .durations = approach, .num_segments = ARRAY_LENGTH(approach) });
      ms = 470;
      break;
  }
  light_enable_interaction();
  prv_play_chime(buzz);
  APP_LOG(APP_LOG_LEVEL_INFO, "buzz %d (%d ms)", buzz, ms);
  s_buzz_free_ms = prv_now_ms() + ms + BUZZ_GAP_MS;
}

static void prv_buzz_due(void *data) {
  s_buzz_timer = NULL;
  const int buzz = s_buzz_waiting;
  s_buzz_waiting = BUZZ_NONE;
  if (buzz == BUZZ_NONE) return;
  if (prv_now_ms() - s_buzz_asked_ms > BUZZ_STALE_MS) APP_LOG(APP_LOG_LEVEL_INFO, "buzz %d dropped", buzz);
  else prv_buzz_play(buzz);
}

// Buzzes now, or once BUZZ_GAP_MS has passed since the last one ended.
// Navigation cues (turn, reroute, approach) cannot be overwritten by waiting advisory alerts.
static void prv_buzz(int buzz) {
  const int64_t now = prv_now_ms();
  if (s_buzz_waiting == BUZZ_NONE && now >= s_buzz_free_ms) {
    prv_buzz_play(buzz);
    return;
  }
  if (prv_buzz_is_nav(s_buzz_waiting) && !prv_buzz_is_nav(buzz)) {
    APP_LOG(APP_LOG_LEVEL_INFO, "buzz %d ignored behind nav %d", buzz, s_buzz_waiting);
    return;
  }
  APP_LOG(APP_LOG_LEVEL_INFO, "buzz %d waits (replaces %d)", buzz, s_buzz_waiting);
  s_buzz_waiting = buzz;
  s_buzz_asked_ms = now;
  if (!s_buzz_timer) s_buzz_timer = app_timer_register((uint32_t)(s_buzz_free_ms - now), prv_buzz_due, NULL);
}

// --- What the screen shows ---

static void prv_update(void);

static void prv_switch_due(void *data) {
  s_switch_timer = NULL;
  prv_update();
}

#ifndef PBL_COLOR
static void prv_flash_due(void *data) {
  s_flash_timer = NULL;
  prv_update();
}
#endif

// The ToCorner count drops under SWITCH_M between two of the once-a-second updates:
// wake up for that moment.
static void prv_schedule_switch(void) {
  if (s_switch_timer) {
    app_timer_cancel(s_switch_timer);
    s_switch_timer = NULL;
  }
  if (!s_phase || s_speed_cms <= 0) return;
  const int64_t need_ms = ((int64_t)(s_to_corner - SWITCH_M + 1) * 100000 + s_speed_cms - 1) / s_speed_cms;
  const int64_t delay = need_ms - (s_age_ms + (prv_now_ms() - s_rx_ms));
  if (need_ms <= PREDICT_MAX_MS && delay > 0) s_switch_timer = app_timer_register((uint32_t)delay, prv_switch_due, NULL);
}

// Recomputes what the screen shows; redraws only if that changed.
static void prv_update(void) {
  View v;
  memset(&v, 0, sizeof(v));  // padding too, for the memcmp below
  v.screen = prv_screen();
  v.light = s_light;
  if (v.screen == SCR_START) {
    // The line break is the designer's (Figma "Start navigation on the\nmobile app").
    v.title = s_state == ST_ROUTING ? TR("Finding route...", "Đang tìm đường...")
                                    : TR("Start navigation on the\nmobile app", "Bắt đầu chỉ đường\ntrên điện thoại");
    strncpy(v.sub, s_gps[0] ? s_gps : TR("Waiting for phone…", "Đang chờ điện thoại…"), sizeof(v.sub) - 1);
  } else if (v.screen == SCR_END) {
    v.title = s_arrived ? TR("You have arrived", "Bạn đã tới nơi") : TR("Navigation ended", "Đã kết thúc chỉ đường");
    if (!s_arrived) strncpy(v.sub, TR("Stopped on phone", "Đã dừng trên điện thoại"), sizeof(v.sub) - 1);
  } else {
    int dist, to_corner, remain_m;
    int64_t remain_ms;
    prv_predict(&dist, &to_corner, &remain_m, &remain_ms);
    // Camera ahead (alpha-feature): dead-reckon like the maneuver distance.
    v.cam_m = s_alert_dist > s_last_moved ? s_alert_dist - s_last_moved : 0;
    v.cam = v.screen == SCR_NAV && s_alert_kind > 0 && v.cam_m > 0;
#ifndef PBL_COLOR
    if (v.cam) {
      const int64_t since = prv_now_ms() - s_cam_since_ms;
      v.cam_flash = (since >= 2000 || ((since / 500) % 2) == 0) ? 1 : 0;
      if (since >= 0 && since < 2000 && !s_flash_timer) {
        s_flash_timer = app_timer_register((uint32_t)(500 - (since % 500)), prv_flash_due, NULL);
      }
    } else if (s_flash_timer) {
      app_timer_cancel(s_flash_timer);
      s_flash_timer = NULL;
    }
#endif
    // The local switch to the step's full screen, silent: the step's buzz was the cue.
    if (s_phase && to_corner < SWITCH_M) {
      s_phase = false;
      s_corner_maneuver = M_NONE;
      s_corner_instr[0] = '\0';
      s_stopped_since_ms = 0;
      APP_LOG(APP_LOG_LEVEL_INFO, "switch %d at %d m to the corner, %d m to go", (int)s_step_id, to_corner, dist);
    }
    prv_schedule_switch();
    const int am = prv_approach_m();
    if (s_approach && dist <= am) {
      s_approach = false;
      APP_LOG(APP_LOG_LEVEL_INFO, "approach at %d m", dist);
      prv_buzz(BUZZ_APPROACH);
    }
    v.maneuver = (s_phase && s_corner_maneuver != M_NONE) ? s_corner_maneuver : s_maneuver;
    prv_format_distance(&v, s_phase ? to_corner : dist);
    if (v.screen == SCR_NAV) prv_format_top(&v, remain_m, remain_ms);
    else if (v.screen == SCR_CONNECTING) v.status = TR("Connecting…", "Đang kết nối…");
    else v.status = TR("Disconnected", "Kết nối bị ngắt");

    if (s_phase) {
      if (s_speed_cms == 0) {
        if (!s_stopped_since_ms) s_stopped_since_ms = prv_now_ms();
      } else {
        s_stopped_since_ms = 0;
      }
    } else {
      s_stopped_since_ms = 0;
    }
    const bool show_corner_instr =
        s_phase && s_stopped_since_ms > 0 && prv_now_ms() - s_stopped_since_ms >= 3000;
    v.speeding = v.screen == SCR_NAV && !s_phase && prv_speeding() && !prv_turn_critical(dist);

    if (v.screen == SCR_DISCONNECTED) {
      strncpy(v.band, TR("Connection lost", "Đã mất kết nối"), sizeof(v.band) - 1);
    } else if (s_phase && !show_corner_instr) {
      v.band[0] = '\0';
    } else if (s_phase && show_corner_instr) {
      strncpy(v.band, s_corner_instr[0] ? s_corner_instr : s_instr, sizeof(v.band) - 1);
    } else if (v.speeding) {
      int kmh = prv_speed_kmh();
      if (kmh <= s_speed_limit) kmh = s_speed_limit + 1;
      snprintf(v.band, sizeof(v.band), s_vi ? "%d km/h\nGiới hạn %d" : "%d km/h\nLimit %d",
               kmh, s_speed_limit);
    } else {
      strncpy(v.band, s_instr, sizeof(v.band) - 1);
    }
  }
  if (memcmp(&v, &s_view, sizeof(v)) != 0) {
    s_view = v;
    prv_sync_backlight(&v);
    layer_mark_dirty(s_layer);
  }
}

// --- Drawing ---

static int prv_text_w(const char *text, GFont font) {
  return graphics_text_layout_get_content_size(text, font, GRect(0, 0, 400, 60), GTextOverflowModeWordWrap,
                                               GTextAlignmentLeft).w;
}

// Pebble fonts sit lower in their line than the Figma fonts: y here is the Figma line
// box top, and dy moves the Pebble text so the capitals are centred in that box.
static void prv_text(GContext *ctx, const char *text, Font f, GRect box, GTextAlignment align) {
  box.origin.y += f.dy;
  graphics_draw_text(ctx, text, f.font, box, GTextOverflowModeTrailingEllipsis, align, NULL);
}
#define DY14 (-2)   // Gothic 14: capitals at 5..13 of the 14 px line
#define DY18 (-3)   // Gothic 18 and 18 Bold: 7..17 of 18
#define DY24 (-4)   // Gothic 24 Bold: 10..23 of 24
#define DY28 (-5)   // Gothic 28 Bold: capitals at 10..27 of 28
#define DY30 (-4)   // Bitham 30 Black: 9..29 of 30
#define DY42 (-6)   // Bitham 42 Bold: 13..41 of 42 (digits 12..41)

// Pebble's polygon fill leaves out pixels along the edges, which eats the arrow's sharp
// tips, and a 1 px outline leaves gaps on black and white. So the points are 1 px inside
// the Figma shape and a 3 px outline adds it back.
static void prv_draw_arrow(GContext *ctx, GPath *path, GColor color) {
  graphics_context_set_fill_color(ctx, color);
  graphics_context_set_stroke_color(ctx, color);
  graphics_context_set_stroke_width(ctx, 3);
  gpath_draw_filled(ctx, path);
  gpath_draw_outline(ctx, path);
}

// The icon for the maneuver, centred in the area; none for an unknown code. Only the
// current icon is loaded (aplite has little RAM).
static void prv_draw_icon(GContext *ctx, GRect area, int maneuver, GColor fg) {
  if (maneuver < 1 || maneuver > (int)ARRAY_LENGTH(ICONS)) return;
  if (maneuver != s_icon_code) {
    if (s_icon) gbitmap_destroy(s_icon);
    s_icon = gbitmap_create_with_resource(ICONS[maneuver - 1]);
    s_icon_code = maneuver;
    APP_LOG(APP_LOG_LEVEL_INFO, "icon %d loaded (%s), heap free %d", maneuver, s_icon ? "ok" : "failed",
            (int)heap_bytes_free());
  }
  if (!s_icon) return;
#ifdef PBL_COLOR
  // White with 2-bit alpha: recolour the palette, keeping each entry's alpha.
  GColor *palette = gbitmap_get_palette(s_icon);
  const GBitmapFormat format = gbitmap_get_format(s_icon);
  const int n = format == GBitmapFormat1BitPalette ? 2 : format == GBitmapFormat2BitPalette ? 4
              : format == GBitmapFormat4BitPalette ? 16 : 0;
  for (int i = 0; i < n; i++) {
    const uint8_t alpha = palette[i].a;
    palette[i] = fg;
    palette[i].a = alpha;
  }
  graphics_context_set_compositing_mode(ctx, GCompOpSet);
#else
  // 1 bit, white where the icon is: Or draws it white, Clear black.
  graphics_context_set_compositing_mode(ctx, gcolor_equal(fg, GColorWhite) ? GCompOpOr : GCompOpClear);
#endif
  const Layout *L = &s_layout;
  graphics_draw_bitmap_in_rect(ctx, s_icon, GRect(area.origin.x + (area.size.w - L->icon_w) / 2,
                                                  area.origin.y + (area.size.h - L->icon_h) / 2, L->icon_w, L->icon_h));
  graphics_context_set_compositing_mode(ctx, GCompOpAssign);
}

// Start and end screens: navigation arrow, title and subtitle, centred with 10 px padding.
static int prv_title_h(const char *title, int w) {
  return graphics_text_layout_get_content_size(title, s_fonts.title.font, GRect(0, 0, w, 200),
                                               GTextOverflowModeWordWrap, GTextAlignmentCenter).h;
}

static void prv_draw_message(GContext *ctx, GRect b, const View *v, Theme th) {
  const Fonts *F = &s_fonts;
  const int w = b.size.w - 20;
  // Keep the designer's line break unless the title takes fewer lines without it
  // (chalk: "Start navigation on / the / mobile app").
  const char *title = v->title;
  int title_h = prv_title_h(title, w);
  static char unbroken[64];
  const char *nl = strchr(title, '\n');
  if (nl && strlen(title) < sizeof(unbroken)) {
    strcpy(unbroken, title);
    unbroken[nl - title] = ' ';
    const int h = prv_title_h(unbroken, w);
    if (h < title_h) {
      title = unbroken;
      title_h = h;
    }
  }
  const int sub_h = v->sub[0]
      ? graphics_text_layout_get_content_size(v->sub, F->sub.font, GRect(0, 0, w, 100),
                                              GTextOverflowModeWordWrap, GTextAlignmentCenter).h + 1
      : 0;
  const int gap = v->sub[0] ? 10 : 0;
  const int arrow_h = 46;  // Figma lays out the rotated arrow in its 45.5x45.9 bounding box
  int y = (b.size.h - (arrow_h + 2 + title_h + gap + sub_h)) / 2;
  gpath_move_to(s_nav_arrow, GPoint(b.size.w / 2, y + arrow_h / 2));
  prv_draw_arrow(ctx, s_nav_arrow, th.arrow);
  y += arrow_h + 2;
  graphics_context_set_text_color(ctx, th.title);
  prv_text(ctx, title, F->title, GRect(10, y, w, title_h + 8), GTextAlignmentCenter);
  if (v->sub[0]) {
    y += title_h + gap;
    graphics_context_set_text_color(ctx, th.fg);
    prv_text(ctx, v->sub, F->sub, GRect(10, y, w, sub_h + 8), GTextAlignmentCenter);
  }
}

// Height of the band text laid out with its first line box at y. On getafix the lines
// follow the circle, so the height depends on where the text is.
static int prv_band_h(const char *text, Font f, GRect area, int y, int screen_h) {
  return graphics_text_layout_get_content_size_with_attributes(
      text, f.font, GRect(area.origin.x, y + f.dy, area.size.w, screen_h - y - f.dy), GTextOverflowModeWordWrap,
      GTextAlignmentCenter, s_band_flow).h;
}

// Camera glyph for the status bar (alpha-feature), drawn procedurally so it
// tints with the top-bar foreground and stays crisp at 1-bit: body, top bump,
// lens punched out in the top-zone colour.
static void prv_draw_camera_glyph(GContext *ctx, int x, int y, int gw, int gh, GColor fg, GColor bg) {
  graphics_context_set_fill_color(ctx, fg);
  graphics_fill_rect(ctx, GRect(x, y + gh / 4, gw, gh - gh / 4), 2, GCornerNone);
  graphics_fill_rect(ctx, GRect(x + gw / 3, y, gw / 3 + 1, gh / 3), 1, GCornerNone);
  graphics_context_set_fill_color(ctx, bg);
  const int r = gh / 4 > 1 ? gh / 4 : 1;
  graphics_fill_circle(ctx, GPoint(x + gw / 2, y + gh / 4 + (gh - gh / 4) / 2), (uint16_t)r);
}

static void prv_draw(Layer *layer, GContext *ctx) {
  const View *v = &s_view;
  const Layout *L = &s_layout;
  const Fonts *F = &s_fonts;
  const GRect b = layer_get_bounds(layer);
  const int w = b.size.w, h = b.size.h;
  Theme th = prv_theme(v->screen);
  // Camera ahead (alpha-feature): the top zone is the sign — amber on colour
  // watches; on B/W it flashes inverted for 2 s on entry, then stays inverted.
  if (v->cam) {
#ifdef PBL_COLOR
    th.bg = GColorChromeYellow;  // #FFAA00 true amber: between normal green and alert red
    th.fg = GColorBlack;
#else
    if (v->cam_flash) {
      const GColor t = th.bg;
      th.bg = th.fg;
      th.fg = t;
    }
#endif
  }
  graphics_context_set_fill_color(ctx, th.bg);
  graphics_fill_rect(ctx, b, 0, GCornerNone);
  if (v->screen == SCR_START || v->screen == SCR_END) {
    prv_draw_message(ctx, b, v, th);
    return;
  }

  // Top bar: remaining distance left, minutes and ETA right (two centred lines on round).
  // Connecting… (centred in the bar) and Disconnected replace them.
  graphics_context_set_text_color(ctx, th.fg);
  if (v->status) {
    const int y = v->screen == SCR_DISCONNECTED ? L->lost_top_y : (L->mid_y - F->status.h) / 2;
    prv_text(ctx, v->status, F->status, GRect(4, y, w - 8, F->status.h + 2), GTextAlignmentCenter);
  } else {
    // Camera ahead (alpha-feature): the minutes token swaps for [glyph] + distance;
    // remaining and ETA stay unless ETA would collide on narrow screens.
    char cam_text[16] = "";
    if (v->cam) {
      const int cm = v->cam_m;
      if (cm < 100) snprintf(cam_text, sizeof(cam_text), "%dm", (cm / 5) * 5);
      else if (cm < 1000) snprintf(cam_text, sizeof(cam_text), "%dm", (cm / 10) * 10);
      else if (cm < 100000) snprintf(cam_text, sizeof(cam_text), TR("%d.%dkm", "%d,%dkm"), cm / 1000, (cm % 1000) / 100);
      else snprintf(cam_text, sizeof(cam_text), "%dkm", cm / 1000);
    }
    Font top_font = F->top;
    int glyph_w = top_font.h >= 24 ? 20 : top_font.h >= 18 ? 17 : 13;
    int glyph_h = top_font.h >= 24 ? 15 : top_font.h >= 18 ? 13 : 10;
    int mins_w = prv_text_w(v->mins, top_font.font), eta_w = prv_text_w(v->eta, top_font.font);
    int tok_w = v->cam ? (glyph_w + 3 + prv_text_w(cam_text, top_font.font)) : mins_w;
    bool show_eta;
    int x, y = L->top1_y;
    if (L->top2_y) {
      if ((tok_w + 8 + eta_w) > L->top_max_w && F->top_small.font != F->top.font) {
        top_font = F->top_small;
        glyph_w = top_font.h >= 24 ? 20 : top_font.h >= 18 ? 17 : 13;
        glyph_h = top_font.h >= 24 ? 15 : top_font.h >= 18 ? 13 : 10;
        mins_w = prv_text_w(v->mins, top_font.font);
        eta_w = prv_text_w(v->eta, top_font.font);
        tok_w = v->cam ? (glyph_w + 3 + prv_text_w(cam_text, top_font.font)) : mins_w;
      }
      prv_text(ctx, v->remain, F->remain, GRect(0, y, w, F->remain.h + 2), GTextAlignmentCenter);
      show_eta = (tok_w + 8 + eta_w) <= L->top_max_w;
      x = show_eta ? (w - (tok_w + 8 + eta_w)) / 2 : (w - tok_w) / 2;
      y = L->top2_y + (F->top.h - top_font.h) / 2;
    } else {
      const int remain_w = prv_text_w(v->remain, F->remain.font);
      show_eta = (4 + remain_w + 6 + tok_w + 8 + eta_w + 4) <= w;
      prv_text(ctx, v->remain, F->remain, GRect(4, y, remain_w + 2, F->remain.h + 2), GTextAlignmentLeft);
      x = show_eta ? (w - 4 - eta_w - 8 - tok_w) : (w - 4 - tok_w);
    }
    if (v->cam) {
      prv_draw_camera_glyph(ctx, x, y + top_font.dy + top_font.h - glyph_h, glyph_w, glyph_h, th.fg, th.bg);
      prv_text(ctx, cam_text, top_font, GRect(x + glyph_w + 3, y, tok_w - glyph_w - 3 + 2, top_font.h + 2),
               GTextAlignmentLeft);
    } else {
      prv_text(ctx, v->mins, top_font, GRect(x, y, mins_w + 2, top_font.h + 2), GTextAlignmentLeft);
    }
    if (show_eta) prv_text(ctx, v->eta, top_font, GRect(x + tok_w + 8, y, eta_w + 2, top_font.h + 2), GTextAlignmentLeft);
  }

  // Middle: the distance block (82 px on big watches, 64 px on small, right-aligned), a gap
  // (14 px big, 20 px small) and the icon box, centred as a group. Figma: the number's line box
  // starts 2.5 px into the block (v3: 3.5 px above it), the unit's line is centred on a 20 px box
  // 32.5 (v3: 38.5) px into it.
  const int mid_y = v->screen == SCR_DISCONNECTED ? L->lost_mid_y : L->mid_y, mid_h = L->band_y - mid_y;
  const int icon_w = L->icon_w;
  const int gap = L->big ? 14 : 20;
#ifdef PBL_ROUND
  // Round screens are wide enough for the distance on one line ("800m", "1.2km"); the
  // group (text, gap, icon) stays centred. Falls back to two lines if needed.
  char one[sizeof(v->num) + sizeof(v->unit)];
  snprintf(one, sizeof(one), "%.11s%.3s", v->num, v->unit);  // num[12], unit[4]
  const int one_w = prv_text_w(one, F->dist.font);
  if (one_w + gap + icon_w <= (L->big ? w - 44 : w - 40)) {
    const int x = (w - (one_w + gap + icon_w)) / 2;
    prv_text(ctx, one, F->dist, GRect(x, mid_y + (mid_h - F->dist.h) / 2, one_w + 4, F->dist.h + 4),
             GTextAlignmentLeft);
    prv_draw_icon(ctx, GRect(x + one_w + gap, mid_y, icon_w, mid_h), v->maneuver, th.fg);
  } else
#endif
  {
    const int dist_w = L->big ? 82 : 64;
    const int gx = (w - (dist_w + gap + icon_w)) / 2;
    const int y2 = 2 * mid_y + mid_h - 55;  // block top, in half pixels
    GRect num = GRect(gx - 40, (y2 + 5) / 2, dist_w + 40, F->dist.h + 4);
    int unit_y = (y2 + 55) / 2;
    if (L->big) {
      // Bitham 42 Bold sits lower in its line than the Figma's Metropolis, so the Figma's
      // line boxes put the text 6 px below the icon. Centre what is drawn instead, from the
      // digits' tops (row 12) to the unit's baseline (row 41), lines 31 px apart, like the icon.
      const int line_gap = 31, ink_h = line_gap + 41 - 12 + 1;
      num.origin.y = mid_y + (mid_h - ink_h) / 2 - F->dist.dy - 12;
      unit_y = num.origin.y + line_gap;
    }
    prv_text(ctx, v->num, F->dist, num, GTextAlignmentRight);
    prv_text(ctx, v->unit, F->dist, GRect(num.origin.x, unit_y, num.size.w, num.size.h), GTextAlignmentRight);
    prv_draw_icon(ctx, GRect(gx + dist_w + gap, mid_y, icon_w, mid_h), v->maneuver, th.fg);
  }

  // Band: the instruction centred both ways in the text box, at most band_text_w wide (the
  // odd pixel of the side padding goes left, as in the Figma). Speeding changes only
  // the caption text (see prv_update); colours never change for it — the buzz is
  // the alarm, the caption just explains it.
  if (!gcolor_equal(th.band, th.bg)) {
    graphics_context_set_fill_color(ctx, th.band);
    graphics_fill_rect(ctx, GRect(0, L->band_y, w, h - L->band_y), 0, GCornerNone);
  }
  const GRect area = GRect((w - L->band_text_w + 1) / 2, L->band_y + L->band_pad_top, L->band_text_w,
                           h - L->band_y - L->band_pad_top - L->band_pad_bottom);
  // A long Vietnamese instruction may not fit in the band font; step down through smaller ones.
  const Font band_fonts[] = { F->band, F->band_mid, F->band_small };
  Font font = band_fonts[0];
  int text_h = prv_band_h(v->band, font, area, area.origin.y, h);
  for (int i = 1; i < 3 && text_h > area.size.h; i++) {
    if (band_fonts[i].font == font.font) continue;
    font = band_fonts[i];
    text_h = prv_band_h(v->band, font, area, area.origin.y, h);
  }
  if (text_h > area.size.h) text_h = area.size.h;
  int y = area.origin.y + (area.size.h - text_h) / 2;
  if (s_band_flow && y > area.origin.y) {
    // getafix: the circle is narrower lower down, so lay the text out again where it lands.
    const int moved_h = prv_band_h(v->band, font, area, y, h);
    if (moved_h > text_h) {
      text_h = moved_h < area.size.h ? moved_h : area.size.h;
      y = area.origin.y + (area.size.h - text_h) / 2;
    }
  }
  graphics_context_set_text_color(ctx, th.band_text);
  // Speeding caption (alpha-feature): drawn line by line with each line horizontally
  // centred (triangle + speed on line 1, limit on line 2). Triangle: GPath shape
  // (no guaranteed ▲ glyph in the system fonts), centred on the digits' cap height
  // (the line centre sits high — measured on emulator — so drop by h/6).
  if (v->speeding) {
    char first[24], second[64];
    int n = 0;
    while (v->band[n] && v->band[n] != '\n' && n < (int)sizeof(first) - 1) {
      first[n] = v->band[n];
      n++;
    }
    first[n] = '\0';
    const char *src = v->band[n] == '\n' ? v->band + n + 1 : "";
    strncpy(second, src, sizeof(second) - 1);
    second[sizeof(second) - 1] = '\0';
    const int w1 = prv_text_w(first, font.font);
    GPath *tri = font.h >= 28 ? s_warn_triangle_xl : font.h >= 24 ? s_warn_triangle_big : s_warn_triangle;
    const int tri_half = font.h >= 28 ? 10 : font.h >= 24 ? 9 : 7;
    const int tri_total = tri_half * 2 + 4;
    const int line1_w = tri_total + w1;
    const int line1_x = area.origin.x + (area.size.w - line1_w) / 2;
    const int line_step = text_h / 2;
    if (tri) {
      const GPoint centre = { (int16_t)(line1_x + tri_half),
                              (int16_t)(y + font.dy + font.h / 2 + font.h / 6) };
      graphics_context_set_fill_color(ctx, th.band_text);
      gpath_move_to(tri, centre);
      gpath_draw_filled(ctx, tri);
      graphics_context_set_text_color(ctx, th.band_text);
    }
    prv_text(ctx, first, font, GRect(line1_x + tri_total, y, w1 + 2, font.h + 8), GTextAlignmentLeft);
    prv_text(ctx, second, font, GRect(area.origin.x, y + line_step, area.size.w, font.h + 8), GTextAlignmentCenter);
  } else {
    // The box is a little taller than the lines: Pebble only draws a line whose glyphs fit.
    graphics_draw_text(ctx, v->band, font.font, GRect(area.origin.x, y + font.dy, area.size.w, text_h + 8),
                       GTextOverflowModeTrailingEllipsis, GTextAlignmentCenter, s_band_flow);
  }
}

// --- Phone link ---

static void prv_send_tick(void *data);

static void prv_schedule_poll(uint32_t ms) {
  if (s_poll_timer) app_timer_cancel(s_poll_timer);
  s_poll_timer = app_timer_register(ms, prv_send_tick, NULL);
  s_poll_due_ms = prv_now_ms() + ms;
}

static bool prv_near(void) {
  if (!s_trip) return false;
  int dist, to_corner;
  prv_predict(&dist, &to_corner, NULL, NULL);
  return dist < POLL_NEAR_M || (s_to_corner >= 0 && to_corner < POLL_NEAR_M);
}

static void prv_send_tick(void *data) {
  s_poll_timer = NULL;
  if (s_ended) return;
  DictionaryIterator *out;
  AppMessageResult result = app_message_outbox_begin(&out);
  if (result == APP_MSG_OK) {
    dict_write_uint8(out, MESSAGE_KEY_Tick, 1);
    result = app_message_outbox_send();
  }
  if (result != APP_MSG_OK) APP_LOG(APP_LOG_LEVEL_INFO, "tick not sent (%d), retry", (int)result);
  // The reply's Poll replaces this; without one (or without a reply) it stands.
  prv_schedule_poll(result == APP_MSG_OK ? (prv_near() ? POLL_NEAR_MS : POLL_MS) : RETRY_MS);
}

static void prv_outbox_sent(DictionaryIterator *iter, void *context) {
  // Nothing to do: the next Tick is already scheduled.
}

static void prv_outbox_failed(DictionaryIterator *iter, AppMessageResult reason, void *context) {
  if (s_ended) return;
  APP_LOG(APP_LOG_LEVEL_INFO, "tick failed (%d), retry", (int)reason);
  prv_schedule_poll(RETRY_MS);
}

static void prv_quit(void *data) {
  window_stack_pop_all(true);  // empty window stack: the app exits
}

static void prv_show_ended(bool arrived) {
  s_ended = true;
  s_arrived = arrived;
  if (s_poll_timer) {
    app_timer_cancel(s_poll_timer);
    s_poll_timer = NULL;
  }
  if (s_flash_timer) {
    app_timer_cancel(s_flash_timer);
    s_flash_timer = NULL;
  }
  s_buzz_waiting = BUZZ_NONE;  // it would come after the end tap
  // One light tap: the end screen says it all, and the system long pulse (500 ms) is too strong.
  static const uint32_t ended_vibe[] = { 120 };
  vibes_enqueue_custom_pattern((VibePattern){ .durations = ended_vibe, .num_segments = ARRAY_LENGTH(ended_vibe) });
  light_enable_interaction();
#ifdef PBL_RGB_BACKLIGHT
  if (s_backlight_tint != 0) {
    s_backlight_tint = 0;
    light_set_system_color();
  }
#endif
#ifdef PBL_SPEAKER
  if (arrived && s_sound && !speaker_is_muted()) {
    static const SpeakerNote arrived_notes[] = {
      { 84, SpeakerWaveformTriangle, 70, 0, 0 },
      { 91, SpeakerWaveformTriangle, 110, 0, 0 },
    };
    speaker_play_notes(arrived_notes, ARRAY_LENGTH(arrived_notes), 75);
  }
#endif
  app_timer_register(END_SCREEN_MS, prv_quit, NULL);
}

static void prv_take_step(DictionaryIterator *iter) {
  Tuple *t;
  const bool had_step = s_trip;  // false for the trip's first step
  const int old_maneuver = s_maneuver;
  const int32_t old_step_id = s_step_id;
  char old_instr[sizeof(s_instr)];
  strncpy(old_instr, s_instr, sizeof(old_instr));

  s_step_id = (t = dict_find(iter, MESSAGE_KEY_StepId)) ? t->value->int32 : 0;
  if ((t = dict_find(iter, MESSAGE_KEY_Maneuver))) s_maneuver = t->value->int32;
  if ((t = dict_find(iter, MESSAGE_KEY_Distance))) s_distance = t->value->int32;
  if ((t = dict_find(iter, MESSAGE_KEY_Instruction))) {
    strncpy(s_instr, t->value->cstring, sizeof(s_instr) - 1);
    s_instr[sizeof(s_instr) - 1] = '\0';
  }
  if ((t = dict_find(iter, MESSAGE_KEY_RemainM))) s_remain_m = t->value->int32;
  if ((t = dict_find(iter, MESSAGE_KEY_RemainS))) s_remain_s = t->value->int32;
  s_to_corner = (t = dict_find(iter, MESSAGE_KEY_ToCorner)) ? (t->value->int32 > 0 ? t->value->int32 : 0) : -1;
  const bool was_speeding = prv_speeding();  // before this step's speed/limit land
  s_speed_cms = (t = dict_find(iter, MESSAGE_KEY_Speed)) && t->value->int32 > 0 ? t->value->int32 : 0;
  s_age_ms = (t = dict_find(iter, MESSAGE_KEY_Age)) && t->value->int32 > 0 ? t->value->int32 : 0;
  // Alpha-feature: absent (older nav app/watchapp) reads as unknown, like ToCorner.
  s_speed_limit = (t = dict_find(iter, MESSAGE_KEY_SpeedLimit)) && t->value->int32 > 0 ? t->value->int32 : 0;
  // Camera ahead (alpha-feature): absent reads as no alert, like SpeedLimit.
  const bool was_cam = s_alert_kind > 0 && s_alert_dist > 0;
  const int prev_alert_dist = s_alert_dist;
  s_alert_kind = (t = dict_find(iter, MESSAGE_KEY_AlertKind)) && t->value->int32 > 0 ? t->value->int32 : 0;
  s_alert_dist = (t = dict_find(iter, MESSAGE_KEY_AlertDistM)) && t->value->int32 > 0 ? t->value->int32 : 0;
  s_rx_ms = prv_now_ms();
  const bool new_cam = s_alert_kind > 0 && s_alert_dist > 0 && (!was_cam || s_alert_dist > prev_alert_dist + 30);
  if (new_cam) {
    s_cam_since_ms = s_rx_ms;  // B/W entry flash runs from here
#ifndef PBL_COLOR
    if (s_flash_timer) {
      app_timer_cancel(s_flash_timer);
      s_flash_timer = NULL;
    }
#endif
  }
  const bool new_speeding = !was_speeding && prv_speeding();
  s_lost = false;  // a good step ends Disconnected

  s_had_trip = s_trip = true;
  // Two turns in a row can have the same maneuver and text ("Turn right" into
  // unnamed alleys); the step id tells them apart. Without ids (an older nav app)
  // a new maneuver or text is a new step.
  const bool new_step = !had_step || s_step_id != old_step_id ||
                        (s_step_id == 0 && (s_maneuver != old_maneuver || strcmp(old_instr, s_instr) != 0));
  if (new_step) {
    // New step: the ToCorner phase if the corner being taken is still ahead, the
    // approach buzz only if still ahead (in the phase: only past that corner), and a
    // buzz (not for the trip's first step; the long one for a new route).
    int dist;
    prv_predict(&dist, NULL, NULL, NULL);
    const bool same_route = s_step_id == 0 || old_step_id == 0 || s_step_id / 1000 == old_step_id / 1000;
    s_phase = s_to_corner >= 0;
    if (s_phase && had_step && same_route && old_maneuver != M_NONE) {
      s_corner_maneuver = old_maneuver;
      strncpy(s_corner_instr, old_instr, sizeof(s_corner_instr) - 1);
      s_corner_instr[sizeof(s_corner_instr) - 1] = '\0';
    } else {
      s_corner_maneuver = M_NONE;
      s_corner_instr[0] = '\0';
    }
    s_stopped_since_ms = 0;
    const int am = prv_approach_m();
    s_approach = dist > am && (!s_phase || s_distance - s_to_corner > am);
    APP_LOG(APP_LOG_LEVEL_INFO, "new step %d (%d) at %d m, corner %d m", (int)s_step_id, s_maneuver, dist,
            s_to_corner);
  } else if (s_to_corner < 0) {
    s_phase = false;  // the phone has passed the corner
    s_corner_maneuver = M_NONE;
    s_corner_instr[0] = '\0';
    s_stopped_since_ms = 0;
  }
  // Priority: navigation cues (route/step) never wait behind advisory alerts,
  // and speeding suppresses a simultaneous camera buzz.
  if (had_step) {
    if (new_step) prv_buzz(s_step_id / 1000 != old_step_id / 1000 ? BUZZ_ROUTE : BUZZ_STEP);
    else if (new_speeding) prv_buzz(BUZZ_SPEEDING);
    else if (new_cam) prv_buzz(BUZZ_CAMERA);
  }
  // Close to the turn: don't wait out a 3 s poll (an older nav app sends no Poll).
  if (!dict_find(iter, MESSAGE_KEY_Poll) && prv_near() && s_poll_timer &&
      s_poll_due_ms - prv_now_ms() > POLL_NEAR_MS) {
    prv_schedule_poll(POLL_NEAR_MS);
  }
}

static void prv_inbox_received(DictionaryIterator *iter, void *context) {
  Tuple *t;
  if (s_ended) return;
  // Any message is a reply, and it came over Bluetooth.
  s_reply_ms = prv_now_ms();
  s_bt_down_ms = 0;
  if ((t = dict_find(iter, MESSAGE_KEY_Lang))) s_vi = strcmp(t->value->cstring, "vi") == 0;
  if ((t = dict_find(iter, MESSAGE_KEY_Theme))) {
    const bool light = t->value->int32 != 0;
    // Saved even when the launch guess already matched, so a fixed Light/Dark
    // setting is what the next launch starts with.
    if (!persist_exists(PERSIST_KEY_LIGHT) || persist_read_bool(PERSIST_KEY_LIGHT) != light) {
      persist_write_bool(PERSIST_KEY_LIGHT, light);
    }
    if (light != s_light) {
      s_light = light;
      window_set_background_color(s_window, prv_theme(SCR_START).bg);
    }
  }
  if ((t = dict_find(iter, MESSAGE_KEY_ThemeAuto))) {
    const bool automatic = t->value->int32 != 0;
    if (!persist_exists(PERSIST_KEY_AUTO) || persist_read_bool(PERSIST_KEY_AUTO) != automatic) {
      persist_write_bool(PERSIST_KEY_AUTO, automatic);
    }
  }
  if ((t = dict_find(iter, MESSAGE_KEY_Sound))) {
    const bool sound = t->value->int32 != 0;
    if (!persist_exists(PERSIST_KEY_SOUND) || persist_read_bool(PERSIST_KEY_SOUND) != sound) {
      persist_write_bool(PERSIST_KEY_SOUND, sound);
    }
    s_sound = sound;
  }
  if ((t = dict_find(iter, MESSAGE_KEY_Gps))) {
    strncpy(s_gps, t->value->cstring, sizeof(s_gps) - 1);
    s_gps[sizeof(s_gps) - 1] = '\0';
  }
  const bool no_phone = (t = dict_find(iter, MESSAGE_KEY_State)) && t->value->int32 == ST_NO_PHONE;
  if (dict_find(iter, MESSAGE_KEY_Ended)) {
    if (s_had_trip) {
      t = dict_find(iter, MESSAGE_KEY_Arrived);
      prv_show_ended(t && t->value->int32 != 0);
    } else {
      // Left over from an earlier trip; wait for a new one instead of quitting.
      s_state = ST_NO_TRIP;
    }
  } else if ((t = dict_find(iter, MESSAGE_KEY_State))) {
    s_state = t->value->int32;
    // The nav app not answering during a trip keeps the step; twice in a row is
    // Disconnected. Otherwise there is no trip (any more).
    if (s_state != ST_NO_PHONE) s_trip = false;
    else if (s_no_phone) s_lost = true;
  } else if (dict_find(iter, MESSAGE_KEY_Maneuver)) {
    prv_take_step(iter);
  }
  s_no_phone = no_phone;
  // The phone's suggested time until the next Tick; without it the Tick scheduled when
  // the last one went out stands.
  if (!s_ended && (t = dict_find(iter, MESSAGE_KEY_Poll))) {
    const int32_t ms = t->value->int32;
    prv_schedule_poll(ms < POLL_HINT_MIN_MS ? POLL_HINT_MIN_MS : ms > POLL_HINT_MAX_MS ? POLL_HINT_MAX_MS : ms);
  }
  prv_update();
}

// Bluetooth to the phone (the Pebble app): Connecting… at once when it drops.
static void prv_app_connection(bool connected) {
  APP_LOG(APP_LOG_LEVEL_INFO, "phone %s", connected ? "connected" : "disconnected");
  s_bt_down_ms = connected ? 0 : prv_now_ms();
  prv_update();
}

// Once a second: count down, switch to Connecting… or Disconnected, and redraw if anything changed.
static void prv_second(void *data) {
  s_second_timer = NULL;
  prv_update();
  if (!s_ended) s_second_timer = app_timer_register(1000, prv_second, NULL);
}

// --- Window ---

static void prv_window_load(Window *window) {
  Layer *root = window_get_root_layer(window);
  const GRect b = layer_get_bounds(root);
#ifdef PBL_ROUND
  if (b.size.w >= 260) s_layout = (Layout){ 4, 26, 158, 52, 152, 232, 4, 12, 14, 44, 64, 74, true };  // getafix
  else s_layout = (Layout){ 9, 25, 132, 40, 112, 112, 3, 14, 14, 40, 44, 52, false };               // chalk
#else
  if (b.size.h < 200) s_layout = (Layout){ 3, 0, 0, 20, 85, 140, 3, 8, 3, 20, 44, 52, false };       // asterix
  else s_layout = (Layout){ 0, 22, 192, 44, 136, 192, 4, 4, 4, 32, 64, 74, true };                  // obelix
#endif
  const Font f14 = { fonts_get_system_font(FONT_KEY_GOTHIC_14), DY14, 14 };
  const Font f14b = { fonts_get_system_font(FONT_KEY_GOTHIC_14_BOLD), DY14, 14 };
  const Font f18 = { fonts_get_system_font(FONT_KEY_GOTHIC_18), DY18, 18 };
  const Font f18b = { fonts_get_system_font(FONT_KEY_GOTHIC_18_BOLD), DY18, 18 };
  const Font f24 = { fonts_get_system_font(FONT_KEY_GOTHIC_24), DY24, 24 };
  const Font f24b = { fonts_get_system_font(FONT_KEY_GOTHIC_24_BOLD), DY24, 24 };
  const Font f28b = { fonts_get_system_font(FONT_KEY_GOTHIC_28_BOLD), DY28, 28 };
  if (s_layout.big) {
    const Font f42 = { fonts_get_system_font(FONT_KEY_BITHAM_42_BOLD), DY42, 42 };
    s_fonts = (Fonts){ f24b, f24, f18, f24b, f42, f28b, f24b, f18b, f28b, f24 };
  } else {
    const Font f30 = { fonts_get_system_font(FONT_KEY_BITHAM_30_BLACK), DY30, 30 };
    s_fonts = (Fonts){ f14b, f14, f14, f14, f30, f18b, f14b, f14b, f24b, f14 };
  }
#ifdef PBL_ROUND
  if (s_layout.big) {
    // getafix: each band line fits inside the circle, 4 px in like the band's side padding.
    s_band_flow = graphics_text_attributes_create();
    graphics_text_attributes_enable_screen_text_flow(s_band_flow, 4);
  }
#endif

  // Figma "Polygon 1" (31.2x33.8) rotated 39.6° clockwise, around its bounding box centre:
  // 33.5x35.9, 34x36 px with the outline (prv_draw_arrow).
  static GPoint arrow_points[] = { { 9, -12 }, { 1, 21 }, { -4, 5 }, { -22, 3 } };
  static const GPathInfo arrow_info = { .num_points = 4, .points = arrow_points };
  s_nav_arrow = gpath_create(&arrow_info);

  // Warning triangle for the speeding caption (alpha-feature), around its centre:
  // 14x12 for 18pt, 18x15 for 24pt, 20x17 for 28pt (emery/gabbro).
  static GPoint warn_points[] = { { 0, -6 }, { -7, 6 }, { 7, 6 } };
  static const GPathInfo warn_info = { .num_points = 3, .points = warn_points };
  s_warn_triangle = gpath_create(&warn_info);
  static GPoint warn_big_points[] = { { 0, -7 }, { -9, 8 }, { 9, 8 } };
  static const GPathInfo warn_big_info = { .num_points = 3, .points = warn_big_points };
  s_warn_triangle_big = gpath_create(&warn_big_info);
  static GPoint warn_xl_points[] = { { 0, -8 }, { -10, 9 }, { 10, 9 } };
  static const GPathInfo warn_xl_info = { .num_points = 3, .points = warn_xl_points };
  s_warn_triangle_xl = gpath_create(&warn_xl_info);

  s_layer = layer_create(b);
  layer_set_update_proc(s_layer, prv_draw);
  layer_add_child(root, s_layer);
  prv_update();
}

static void prv_window_unload(Window *window) {
  layer_destroy(s_layer);
  gpath_destroy(s_nav_arrow);
  gpath_destroy(s_warn_triangle);
  gpath_destroy(s_warn_triangle_big);
  gpath_destroy(s_warn_triangle_xl);
  if (s_icon) gbitmap_destroy(s_icon);
  s_icon = NULL;
  s_icon_code = M_NONE;
  if (s_band_flow) graphics_text_attributes_destroy(s_band_flow);
}

static void prv_init(void) {
  s_vi = strncmp(i18n_get_system_locale(), "vi", 2) == 0;
  s_sound = !persist_exists(PERSIST_KEY_SOUND) || persist_read_bool(PERSIST_KEY_SOUND);
  const bool automatic = !persist_exists(PERSIST_KEY_AUTO) || persist_read_bool(PERSIST_KEY_AUTO);
  if (!automatic && persist_exists(PERSIST_KEY_LIGHT)) {
    s_light = persist_read_bool(PERSIST_KEY_LIGHT);  // fixed Light or Dark on the phone
  } else {
    const time_t now = time(NULL);
    const int hour = localtime(&now)->tm_hour;
    s_light = hour >= 6 && hour < 18;  // daytime guess until the phone answers
  }

  s_window = window_create();
  window_set_background_color(s_window, prv_theme(SCR_START).bg);
  window_set_window_handlers(s_window, (WindowHandlers) {
    .load = prv_window_load,
    .unload = prv_window_unload,
  });
  window_stack_push(s_window, true);

  app_message_register_inbox_received(prv_inbox_received);
  app_message_register_outbox_sent(prv_outbox_sent);
  app_message_register_outbox_failed(prv_outbox_failed);
  // Worst case: a step with a 90-byte Vietnamese instruction, Lang "vi" and every
  // other key as int32, SpeedLimit + AlertKind/AlertDistM + Sound included (274 bytes).
  // State/Gps and Ended messages are smaller.
  const uint32_t inbox = dict_calc_buffer_size(17, 4, 4, 4, 91, 4, 4, 4, 4, 3, 4, 4, 4, 4, 4, 4, 4, 4);
  app_message_open(inbox, dict_calc_buffer_size(1, 1));
  connection_service_subscribe((ConnectionHandlers){ .pebble_app_connection_handler = prv_app_connection });
  s_bt_down_ms = connection_service_peek_pebble_app_connection() ? 0 : prv_now_ms();
  prv_schedule_poll(POLL_MS);
  s_second_timer = app_timer_register(1000, prv_second, NULL);
}

static void prv_deinit(void) {
  if (s_poll_timer) app_timer_cancel(s_poll_timer);
  if (s_second_timer) app_timer_cancel(s_second_timer);
  if (s_switch_timer) app_timer_cancel(s_switch_timer);
  if (s_flash_timer) app_timer_cancel(s_flash_timer);
  if (s_buzz_timer) app_timer_cancel(s_buzz_timer);
#ifdef PBL_RGB_BACKLIGHT
  if (s_backlight_tint != 0) light_set_system_color();
#endif
  connection_service_unsubscribe();
  window_destroy(s_window);
}

int main(void) {
  prv_init();
  app_event_loop();
  prv_deinit();
}
