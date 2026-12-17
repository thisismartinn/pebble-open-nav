// Runs inside the Pebble phone app. Each Tick from the watch fetches the
// current step from the navigation app's local server on this phone (PROTOCOL.md).
var STEP_URL = 'http://127.0.0.1:8765/step';
var WS_URL = 'ws://127.0.0.1:8765/ws';
var VERSION = '0.8';  // sent to navapp for version display & protocol diagnostics
var REQUEST_TIMEOUT_MS = 2500;
var WS_TICK_TIMEOUT_MS = 1500;
var WS_RETRY_MIN_MS = 5000;
var GPS_PROBE_MS = 15000;  // start-screen GPS line: at most this often
var INSTRUCTION_MAX_BYTES = 90;  // the watch's inbox is sized for this

// State values for the watch (PROTOCOL.md §2).
var STATE_NO_TRIP = 1;
var STATE_ROUTING = 2;
var STATE_NO_PHONE = 3;

// Language of the watch texts. The nav app sends the phone's language ("lang")
// with every reply; that wins. navigator.language can't be used: the Pebble iOS
// app is English-only, so on a Vietnamese phone it reports "en_VN". Until the
// nav app answers, use the watch's own language (set by its language pack).
var navLang = null;
// Watch theme from the nav app: 1 light, 0 dark (null until it answers).
var navTheme = null;
var navThemeAuto = null;  // 1 when the phone's Watch Display setting is Automatic
var navSound = null;  // 1 when watch speaker chimes are enabled, 0 when muted

function fallbackLang() {
  var code = '';
  try {
    var info = Pebble.getActiveWatchInfo && Pebble.getActiveWatchInfo();
    code = (info && info.language) || '';
  } catch (e) {}
  return String(code).toLowerCase().indexOf('vi') === 0 ? 'vi' : 'en';
}

function lang() {
  return navLang || fallbackLang();
}
var STRINGS = {
  gpsOld: ['GPS {s}s old', 'GPS cũ {s}s'],
  gpsIn: ['GPS in {s}s', 'GPS sau {s}s'],
  gpsNone: ['GPS no answer', 'GPS không phản hồi'],
  gpsError: ['GPS error ', 'Lỗi GPS ']
};

function T(key, values) {
  var text = STRINGS[key][lang() === 'vi' ? 1 : 0];
  for (var k in values || {}) text = text.replace('{' + k + '}', values[k]);
  return text;
}

// Single-slot coalescing queue so rapid WebSocket pushes never hit APP_MSG_BUSY
// or drop the newest update while a Bluetooth transfer is in flight.
var appMsgInFlight = false;
var appMsgPending = null;
var appMsgTimer = null;

function flushAppMessage() {
  if (appMsgInFlight || !appMsgPending) return;
  var msg = appMsgPending;
  appMsgPending = null;
  appMsgInFlight = true;
  clearTimeout(appMsgTimer);
  appMsgTimer = setTimeout(function () {
    appMsgInFlight = false;
    flushAppMessage();
  }, 3000);
  Pebble.sendAppMessage(
    msg,
    function () {
      clearTimeout(appMsgTimer);
      appMsgInFlight = false;
      flushAppMessage();
    },
    function () {
      clearTimeout(appMsgTimer);
      appMsgInFlight = false;
      flushAppMessage();
    }
  );
}

// Once the nav app has told us the phone's language, every message carries it so
// the watch's own texts match. Before that the watch keeps its own language.
// poll: the nav app's suggested ms until the next Tick, from this reply only; without
// it (older nav app, or State 3) the watch keeps its own 3 s / 1 s rule.
function send(dict, poll) {
  if (navLang) dict.Lang = navLang;
  if (navTheme !== null) dict.Theme = navTheme;
  if (navThemeAuto !== null) dict.ThemeAuto = navThemeAuto;
  if (navSound !== null) dict.Sound = navSound;
  if (poll > 0) dict.Poll = poll;
  appMsgPending = dict;
  flushAppMessage();
}

// Set once a real step arrived this trip. State 3 after that keeps the step on the
// watch (Disconnected after two in a row) and skips the GPS probe.
var hadStep = false;

// The start screen shows how the Pebble app's own GPS behaves: whether it answers
// and how fresh the fix is. Only while there is no trip; the nav app does its own GPS.
var gpsLine = '';
var gpsProbeAt = 0;
var gpsProbeOff = null;  // true in the emulator, see inEmulator()

// The emulator's JS runtime (pypkjs) hangs for good on a location request, like it
// does on a refused connection; the real Pebble iOS app answers.
function inEmulator() {
  try {
    var info = Pebble.getActiveWatchInfo && Pebble.getActiveWatchInfo();
    return /^qemu/.test((info && info.model) || '');
  } catch (e) {
    return false;
  }
}

function probeGps() {
  if (gpsProbeOff === null) gpsProbeOff = inEmulator();
  var askedAt = Date.now();
  if (gpsProbeOff || (gpsProbeAt && askedAt - gpsProbeAt < GPS_PROBE_MS)) return;
  gpsProbeAt = askedAt;
  var reported = false;
  function reportOnce(text) {
    if (reported) return;
    reported = true;
    gpsLine = text;
  }
  // Some runtimes never call back when location is unavailable.
  setTimeout(function () { reportOnce(T('gpsNone')); }, REQUEST_TIMEOUT_MS + 500);
  navigator.geolocation.getCurrentPosition(
    function (pos) {
      // The Pebble iOS app gives no timestamp; then report how long the answer took.
      var gps = typeof pos.timestamp === 'number'
        ? T('gpsOld', { s: Math.max(0, Math.round((Date.now() - pos.timestamp) / 1000)) })
        : T('gpsIn', { s: ((Date.now() - askedAt) / 1000).toFixed(1) });
      reportOnce(gps + ', ±' + Math.round(pos.coords.accuracy) + 'm');
    },
    function (err) {
      reportOnce(T('gpsError') + err.code);
    },
    { enableHighAccuracy: true, maximumAge: 0, timeout: REQUEST_TIMEOUT_MS }
  );
}

function sendState(state, poll) {
  if (!hadStep) probeGps();
  var dict = { State: state };
  if (gpsLine) dict.Gps = gpsLine;
  send(dict, poll);
}

// The nav app already cuts the instruction to 90 UTF-8 bytes on a character
// boundary; cut again so a longer one can't overflow the watch's inbox.
function clipUtf8(text, maxBytes) {
  var bytes = 0;
  for (var i = 0; i < text.length; i++) {
    var c = text.charCodeAt(i);
    var n = c < 0x80 ? 1 : c < 0x800 ? 2 : (c >= 0xd800 && c < 0xdc00) ? 4 : 3;
    if (bytes + n > maxBytes) return text.substring(0, i);
    bytes += n;
    if (n === 4) i++;  // the low surrogate
  }
  return text;
}

// The Pebble iOS runtime keeps every XMLHttpRequest in a static map and never
// removes it; drop ours when done so a long trip doesn't slowly fill memory.
function release(xhr) {
  xhr.onload = xhr.onerror = xhr.ontimeout = null;
  try {
    if (XMLHttpRequest._instances) XMLHttpRequest._instances.delete(xhr._instanceID);
  } catch (e) {}
}

function handleStep(s, receivedAt) {
  if (s.lang === 'vi' || s.lang === 'en') navLang = s.lang;
  if (s.theme === 'light' || s.theme === 'dark') navTheme = s.theme === 'light' ? 1 : 0;
  if (typeof s.themeAuto === 'boolean') navThemeAuto = s.themeAuto ? 1 : 0;
  if (typeof s.sound === 'boolean') navSound = s.sound ? 1 : 0;
  var poll = Math.round(Number(s.poll));  // NaN when missing: no Poll
  if (s.ended) {
    hadStep = false;
    // The nav app keeps answering "ended" until the next trip, so a watchapp opened
    // now shows its start screen: give it the GPS line too.
    probeGps();
    var ended = { Ended: 1, Arrived: s.arrived ? 1 : 0 };
    if (gpsLine) ended.Gps = gpsLine;
    send(ended, poll);
  } else if (s.routing) {
    hadStep = false;
    sendState(STATE_ROUTING, poll);
  } else if (!s.active) {
    hadStep = false;
    sendState(STATE_NO_TRIP, poll);
  } else {
    hadStep = true;
    var fixTime = Number(s.fixTime);
    var step = {
      StepId: s.stepId | 0,
      Maneuver: s.maneuver | 0,
      Distance: Math.round(s.distance),
      Instruction: clipUtf8(String(s.instruction || ''), INSTRUCTION_MAX_BYTES),
      RemainM: Math.round(s.remainM),
      RemainS: Math.round(s.remainS),
      Speed: Math.max(0, Math.round((Number(s.speed) || 0) * 100)),
      // How old the fix was when we got it; the watch adds its own time since receipt.
      Age: fixTime > 0 ? Math.min(Math.max(0, receivedAt - fixTime), 3600000) : 0
    };
    // Only while the shown step is ahead of the corner being taken (the ToCorner phase).
    var toCorner = s.toCorner == null ? NaN : Number(s.toCorner);
    if (isFinite(toCorner)) step.ToCorner = Math.max(0, Math.round(toCorner));
    // Alpha-feature: speed limit in km/h, only when the nav app knows one.
    var speedLimit = s.speedLimit == null ? NaN : Number(s.speedLimit);
    if (isFinite(speedLimit) && speedLimit > 0) step.SpeedLimit = Math.round(speedLimit);
    // Alpha-feature: camera ahead — kind (1 = camera) and metres to it.
    var alertKind = s.alertKind == null ? NaN : Number(s.alertKind);
    var alertDist = s.alertDistM == null ? NaN : Number(s.alertDistM);
    if (isFinite(alertKind) && alertKind > 0 && isFinite(alertDist) && alertDist > 0) {
      step.AlertKind = Math.round(alertKind);
      step.AlertDistM = Math.round(alertDist);
    }
    send(step, poll);
  }
}

// State 3 only when the nav app answers wrongly or refuses the connection. A request
// that times out sends the watch nothing: it counts the silence itself (Connecting…,
// then Disconnected), because a slow phone isn't a closed nav app.
function fetchStep() {
  var xhr = new XMLHttpRequest();
  var finished = false;
  // True for the first outcome only (answer, error or timeout).
  function finish() {
    if (finished) return false;
    finished = true;
    clearTimeout(watchdog);
    return true;
  }
  // Our own timeout: not every JS runtime reports a refused connection. It runs before
  // xhr.timeout, so a slow answer is always silence: some runtimes report their own
  // timeout through onerror, which would send State 3 (nav app gone).
  var watchdog = setTimeout(function () {
    if (!finish()) return;
    try { xhr.abort(); } catch (e) {}
    setTimeout(function () { release(xhr); }, 1000);  // let a late response find its instance
  }, REQUEST_TIMEOUT_MS);

  xhr.open('GET', STEP_URL + '?t=' + Date.now() + '&v=' + VERSION, true);
  xhr.timeout = REQUEST_TIMEOUT_MS + 1000;
  xhr.onload = function () {
    if (!finish()) return;
    var receivedAt = Date.now();
    release(xhr);
    var step = null;
    if (xhr.status === 200) {
      try {
        step = JSON.parse(xhr.responseText);
      } catch (e) {}
    }
    if (step) {
      handleStep(step, receivedAt);
    } else {
      sendState(STATE_NO_PHONE);  // error status or bad data: the nav app isn't answering properly
    }
  };
  xhr.onerror = function () {
    if (!finish()) return;
    release(xhr);
    sendState(STATE_NO_PHONE);  // e.g. connection refused: the nav app isn't running
  };
  xhr.ontimeout = function () {
    if (finish()) release(xhr);  // no answer in time: send nothing
  };
  xhr.send();
}

// Hybrid push transport for urgent events while PKJS is awake; iOS still relies on
// the watch's Tick messages to wake a suspended Pebble app and fall back to HTTP.
var ws = null;
var wsLastAttemptAt = 0;
var wsTickWatchdog = null;

function clearWsWatchdog() {
  if (wsTickWatchdog) {
    clearTimeout(wsTickWatchdog);
    wsTickWatchdog = null;
  }
}

function connectWebSocket() {
  if (typeof WebSocket === 'undefined') return;
  if (ws && (ws.readyState === 0 || ws.readyState === 1)) return;
  var now = Date.now();
  if (now - wsLastAttemptAt < WS_RETRY_MIN_MS) return;
  wsLastAttemptAt = now;
  try {
    var socket = new WebSocket(WS_URL + '?v=' + VERSION);
    ws = socket;
    socket.onmessage = function (ev) {
      clearWsWatchdog();
      var receivedAt = Date.now();
      var step = null;
      try { step = JSON.parse(ev.data); } catch (e) {}
      if (step) handleStep(step, receivedAt);
    };
    socket.onerror = function () {
      if (ws === socket) {
        try { socket.close(); } catch (e) {}
        ws = null;
      }
    };
    socket.onclose = function () {
      if (ws === socket) ws = null;
    };
  } catch (e) {
    ws = null;
  }
}

function onTick() {
  if (ws && ws.readyState === 1) {
    try {
      clearWsWatchdog();
      wsTickWatchdog = setTimeout(function () {
        wsTickWatchdog = null;
        fetchStep();
      }, WS_TICK_TIMEOUT_MS);
      ws.send(JSON.stringify({ type: 'tick', v: VERSION }));
      return;
    } catch (e) {
      clearWsWatchdog();
      try { ws.close(); } catch (_) {}
      ws = null;
    }
  }
  connectWebSocket();
  fetchStep();
}

Pebble.addEventListener('ready', function () {
  connectWebSocket();
  fetchStep();
});
Pebble.addEventListener('appmessage', function (e) {
  if (e.payload && e.payload.Tick) onTick();
});
