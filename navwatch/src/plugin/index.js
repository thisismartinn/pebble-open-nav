// Runs inside the Pebble Mobile App 2.0+ plugin runtime on the phone.
// Supplements (does not replace) the watchapp's adaptive Tick wakeups: on iOS,
// the Pebble app is suspended when backgrounded while the nav companion keeps
// running with location/CoreBluetooth wakeups, so plugins answer on-demand
// status reads and actions whenever the Pebble phone app is awake.

var STEP_URL = 'http://127.0.0.1:8765/step?v=0.8';

function formatDistance(metres) {
  var m = Math.max(0, Math.round(Number(metres) || 0));
  if (m < 1000) return m + 'm';
  return (m / 1000).toFixed(1) + 'km';
}

function formatRemaining(seconds) {
  var s = Math.max(0, Math.round(Number(seconds) || 0));
  var mins = Math.max(1, Math.round(s / 60));
  if (s === 0) return '0min';
  if (mins < 60) return mins + 'min';
  var h = Math.floor(mins / 60);
  var rem = mins % 60;
  return h + 'h' + (rem < 10 ? '0' : '') + rem;
}

function statusFromStep(step) {
  if (!step) {
    return {
      active: 'offline',
      instruction: 'Companion not running',
      distance: '--',
      eta: '--'
    };
  }
  if (step.ended) {
    return {
      active: 'ended',
      instruction: step.arrived ? 'Arrived' : 'Navigation ended',
      distance: '0m',
      eta: '0min'
    };
  }
  if (step.routing) {
    return {
      active: 'routing',
      instruction: 'Finding route...',
      distance: '--',
      eta: '--'
    };
  }
  if (!step.active) {
    return {
      active: 'idle',
      instruction: 'Ready',
      distance: '--',
      eta: '--'
    };
  }
  return {
    active: 'navigating',
    instruction: String(step.instruction || 'Navigate'),
    distance: formatDistance(step.distance),
    eta: formatRemaining(step.remainS)
  };
}

function fetchStatus() {
  return fetch(STEP_URL)
    .then(function (res) {
      if (!res.ok) return null;
      return res.json();
    })
    .then(function (json) {
      return statusFromStep(json);
    })
    .catch(function () {
      return statusFromStep(null);
    });
}

Pebble.registerSourceHandler(function (request, respond) {
  fetchStatus().then(function (status) {
    respond.data({
      instances: [{
        instanceId: 'status',
        properties: {
          active: { shortText: { text: status.active } },
          instruction: { shortText: { text: status.instruction } },
          distance: { shortText: { text: status.distance } },
          eta: { shortText: { text: status.eta } }
        }
      }]
    });
  });
});

Pebble.registerActionHandler(function (request, respond) {
  if (request.action !== 'ping') {
    respond.error('INVALID_REQUEST', 'Unknown action ' + request.action);
    return;
  }
  fetchStatus().then(function (status) {
    respond.ok({
      text: status.active + ': ' + status.instruction,
      refreshed: ['navigation/status']
    });
  });
});
