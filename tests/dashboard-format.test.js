// Unit tests for dashboard/format.js, the part of the dashboard that decides what the
// operator is told. Run with: node --test tests/dashboard-format.test.js
// tests/fixtures/delivery/<state>.json holds one /api/stats answer per delivery state.

const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const Format = require("../dashboard/format.js");
const { describeYoutubeReconnectResult } = Format;

const RATE = 3275000; // 26.2 Mbit/s
const FIXTURE_DIRECTORY = path.join(__dirname, "fixtures", "delivery");
const STATE_IDS = ["normal", "network-down", "catching-up", "buffer-empty", "channel-down", "unknown", "starting", "finished"];

const loadFixture = (name) => JSON.parse(fs.readFileSync(path.join(FIXTURE_DIRECTORY, `${name}.json`), "utf8"));

// Reads a fixture with changes on the view model and on its delivery object.
function snapshotOf(name, { view = {}, delivery = {}, channels = {}, input = {} } = {}) {
  const viewModel = { ...loadFixture(name), ...view };
  if (viewModel.delivery) {
    viewModel.delivery = { ...viewModel.delivery, ...delivery };
    const base = viewModel.delivery.channels;
    if (base) viewModel.delivery.channels = { lv: { ...base.lv, ...channels.lv }, ru: { ...base.ru, ...channels.ru } };
  }
  return Format.readSnapshot({ viewModel, fetchFailed: false, secondsSinceFetch: 0, ...input });
}

const stateOf = (name, changes) => Format.resolveDeliveryState(snapshotOf(name, changes));
const headlineOf = (name, changes) => Format.describeDelivery(snapshotOf(name, changes));
const detailText = (headline) => headline.detail.map((part) => part.strong ?? part).join("");
const actionsOf = (name, changes) => {
  const viewModel = { ...loadFixture(name), ...(changes && changes.view) };
  return Object.fromEntries(Format.buildActions(snapshotOf(name, changes), viewModel).map((action) => [action.id, action]));
};
const seconds = (count) => count * RATE;

// ---------- States ----------

for (const id of STATE_IDS) {
  test(`fixture ${id} resolves to ${id} with an icon and words`, () => {
    const headline = headlineOf(id);
    assert.strictEqual(headline.id, id);
    assert.ok(headline.icon.length > 0);
    assert.ok(headline.title.length > 0);
    assert.doesNotMatch(headline.title, /\d/, "titles are announced on change, so they hold no running numbers");
    assert.doesNotMatch(detailText(headline), /undefined|null|NaN|—/);
  });
}

test("every state has exactly one fixture", () => {
  assert.deepStrictEqual(fs.readdirSync(FIXTURE_DIRECTORY).sort(), STATE_IDS.map((id) => `${id}.json`).sort());
});

test("ACK age: 3 s is still confirmed, anything above is unknown", () => {
  assert.strictEqual(stateOf("normal", { delivery: { ackAgeSeconds: 3 } }), "normal");
  assert.strictEqual(stateOf("normal", { delivery: { ackAgeSeconds: 3.1 } }), "unknown");
  assert.strictEqual(stateOf("normal", { delivery: { ackAgeSeconds: 4 } }), "unknown");
  assert.match(detailText(headlineOf("normal", { delivery: { ackAgeSeconds: 4 } })), /Last confirmed 4 s ago/);
});

test("an old ACK allows no green tone in any state, and the page is marked unconfirmed", () => {
  for (const id of STATE_IDS) {
    const snapshot = snapshotOf(id, { delivery: { ackAgeSeconds: 4 } });
    assert.strictEqual(snapshot.isConfirmed, false, id);
    assert.notStrictEqual(Format.describeDelivery(snapshot).tone, "safe", id);
  }
});

test("missing delivery, stale stats and a failed fetch are all unknown and unconfirmed", () => {
  const cases = [
    { view: { delivery: null } },
    { view: { delivery: undefined } },
    { view: { IsStale: true } },
    { view: { IsStale: undefined } },
    { input: { fetchFailed: true, secondsSinceFetch: 18 } },
    { input: { viewModel: null } },
  ];
  for (const changes of cases) {
    const snapshot = snapshotOf("normal", changes);
    const headline = Format.describeDelivery(snapshot);
    assert.strictEqual(headline.id, "unknown", JSON.stringify(changes));
    assert.strictEqual(headline.tone, "unknown");
    assert.strictEqual(snapshot.isConfirmed, false);
  }
});

test("a failed fetch says how old the picture is", () => {
  assert.match(detailText(headlineOf("normal", { input: { fetchFailed: true, secondsSinceFetch: 18 } })), /18 s old/);
  assert.match(detailText(headlineOf("normal", { input: { viewModel: null, secondsSinceFetch: null } })), /does not answer\. Open YouTube/);
});

test("the older transports say plainly that nothing is confirmed", () => {
  for (const transport of ["tcp", "srt"]) {
    const headline = headlineOf("normal", { view: { delivery: null, RelayProtocol: transport } });
    assert.strictEqual(headline.title, "Delivery is not confirmed");
    assert.match(detailText(headline), new RegExp(`older "${transport}" connection`));
  }
  assert.doesNotMatch(detailText(headlineOf("normal", { view: { delivery: null } })), /older/);
});

test("a missing field is never read as healthy", () => {
  const missing = [
    { delivery: { phase: undefined } },
    { delivery: { networkUp: undefined } },
    { delivery: { ackAgeSeconds: null } },
    { delivery: { recordedBytes: null } },
    { delivery: { confirmedBytes: undefined } },
    { delivery: { channels: null } },
    { channels: { ru: { state: undefined } } },
    { channels: { lv: { bufferedBytes: "many" } } },
  ];
  for (const changes of missing) assert.strictEqual(stateOf("normal", changes), "unknown", JSON.stringify(changes));
});

test("without a known recording speed no invented length is shown", () => {
  const snapshot = snapshotOf("network-down", { delivery: { recordBytesPerSecond: 0 } });
  assert.strictEqual(Format.resolveDeliveryState(snapshot), "network-down");
  assert.match(detailText(Format.describeDelivery(snapshot)), /For how long is unknown/);
});

test("a pusher that is not running is unknown, unless it finished", () => {
  const stopped = { PusherProcessAlive: false, IsStale: true };
  assert.strictEqual(headlineOf("normal", { view: stopped }).title, "Nothing is being sent");
  assert.strictEqual(stateOf("finished", { view: stopped, delivery: { ackAgeSeconds: 9000 } }), "finished");
});

// ---------- Outage countdown ----------

test("the countdown is the smaller buffer minus the ACK age, whichever channel is smaller", () => {
  assert.match(detailText(headlineOf("network-down")), /about 2:41/);
  const lvSmaller = { channels: { lv: { bufferedBytes: seconds(100) } } };
  const ruSmaller = { channels: { ru: { bufferedBytes: seconds(100) } } };
  assert.match(detailText(headlineOf("network-down", lvSmaller)), /about 0:22/);
  assert.match(detailText(headlineOf("network-down", ruSmaller)), /about 0:22/);
});

test("the countdown at 0 means the buffer is empty, one second before it does not", () => {
  assert.strictEqual(stateOf("network-down", { delivery: { ackAgeSeconds: 238 } }), "network-down");
  assert.strictEqual(stateOf("network-down", { delivery: { ackAgeSeconds: 239 } }), "buffer-empty");
  assert.strictEqual(stateOf("network-down", { delivery: { ackAgeSeconds: 500 } }), "buffer-empty");
});

test("an outage before YouTube started does not claim that it plays or froze", () => {
  for (const ackAgeSeconds of [10, 500]) {
    const headline = headlineOf("starting", { delivery: { networkUp: false, ackAgeSeconds } });
    assert.strictEqual(headline.id, "network-down");
    assert.match(detailText(headline), /YouTube was not playing/);
  }
});

test("an outage while one channel was already down names it", () => {
  const headline = headlineOf("network-down", { channels: { ru: { state: "down" } } });
  assert.strictEqual(headline.title, "Internet is down. YouTube LV should keep playing.");
  assert.match(detailText(headline), /YouTube RU was already down/);
});

// ---------- Connected states ----------

test("one channel down names that channel and the healthy one", () => {
  assert.strictEqual(headlineOf("channel-down").title, "YouTube RU is down. YouTube LV is OK.");
  const lvDown = { channels: { lv: { state: "down" }, ru: { state: "sending" } } };
  assert.strictEqual(headlineOf("channel-down", lvDown).title, "YouTube LV is down. YouTube RU is OK.");
  assert.strictEqual(headlineOf("channel-down", { channels: { lv: { state: "down" } } }).title, "YouTube LV and RU are down.");
  assert.strictEqual(headlineOf("channel-down", { channels: { lv: { state: "waiting" } } }).title, "YouTube RU is down.");
});

test("a channel that is down outranks catching up", () => {
  assert.strictEqual(stateOf("catching-up", { channels: { lv: { state: "down" } } }), "channel-down");
});

test("catching up starts above 10 s unsent", () => {
  assert.strictEqual(stateOf("normal", { delivery: { recordedBytes: seconds(1808), confirmedBytes: seconds(1798) } }), "normal");
  assert.strictEqual(stateOf("normal", { delivery: { recordedBytes: seconds(1809), confirmedBytes: seconds(1798) } }), "catching-up");
});

test("catching up mentions a returned internet only after an outage, and warns when it can't catch up", () => {
  assert.strictEqual(headlineOf("catching-up", { input: { hadOutage: true } }).title, "Internet is back. Catching up.");
  assert.strictEqual(headlineOf("catching-up").title, "Catching up");
  assert.strictEqual(headlineOf("catching-up", { delivery: { confirmedBytesPerSecond: RATE / 2 } }).tone, "waiting");
});

test("a connected VPS with nothing left to play is an empty buffer", () => {
  const empty = { lv: { state: "waiting", bufferedBytes: 0 }, ru: { state: "waiting", bufferedBytes: 0 } };
  assert.strictEqual(stateOf("catching-up", { channels: empty }), "buffer-empty");
});

test("'Nothing is lost' appears only while confirmed, and not after Skip to live", () => {
  for (const id of STATE_IDS) {
    assert.strictEqual(/Nothing is lost/.test(detailText(headlineOf(id))), id === "normal", id);
  }
  const skipped = { delivery: { segmentId: "20261227-080000-1a2b3c4d-00000000500000" } };
  assert.doesNotMatch(detailText(headlineOf("normal", skipped)), /Nothing is lost/);
});

test("waiting for OBS needs no ACK and is a starting state", () => {
  assert.strictEqual(headlineOf("starting", { delivery: { phase: "waiting", ackAgeSeconds: null } }).title, "Waiting for the recording");
});

test("finishing plays the rest, then counts as finished", () => {
  const rest = { delivery: { phase: "finishing", recordedBytes: 100, confirmedBytes: 100 } };
  assert.match(headlineOf("normal", rest).title, /^Finishing/);
  const played = { ...rest, channels: { lv: { state: "waiting", bufferedBytes: 0 }, ru: { state: "waiting", bufferedBytes: 0 } } };
  assert.strictEqual(stateOf("normal", played), "finished");
});

test("finished is shown only at 0 buffered bytes; an early end says playback was not confirmed", () => {
  assert.match(headlineOf("finished").title, /sent and played/);
  const early = { channels: { lv: { bufferedBytes: 1 } }, delivery: { ackAgeSeconds: 400 } };
  const headline = headlineOf("finished", early);
  assert.strictEqual(headline.id, "unknown");
  assert.strictEqual(headline.title, "Everything was sent. Playback was not confirmed.");
  assert.match(Format.buildBar(snapshotOf("finished", early)).summary, /Not known/);
  assert.strictEqual(headlineOf("finished", { delivery: { queuedBytes: 5 } }).title, "Not everything is confirmed");
});

test("a finished pusher that still reports shows the real remaining time", () => {
  const live = { view: { PusherProcessAlive: true, StartEnabled: true }, channels: { lv: { state: "sending", bufferedBytes: seconds(100) }, ru: { state: "sending", bufferedBytes: seconds(90) } } };
  for (const phase of ["finishing", "finished"]) {
    const headline = headlineOf("finished", { ...live, delivery: { phase } });
    assert.strictEqual(headline.id, "normal");
    assert.match(detailText(headline), /in about 1:40/);
    assert.strictEqual(actionsOf("finished", { ...live, delivery: { phase } }).start.enabled, true);
  }
});

test("a normal Finish never flashes unknown, and is never green on an old ACK", () => {
  const finishing = (ackAgeSeconds) => ({ delivery: { phase: "finishing", recordedBytes: 100, confirmedBytes: 100, ackAgeSeconds } });
  const titles = [2, 3.5, 15, 20].map((age) => headlineOf("normal", finishing(age)));
  assert.deepStrictEqual([...new Set(titles.map((headline) => headline.title))], ["Finishing. YouTube plays the rest."]);
  assert.deepStrictEqual(titles.map((headline) => headline.tone), ["safe", "info", "info", "info"]);
  assert.strictEqual(stateOf("normal", finishing(21)), "unknown");
});

test("an outage after everything was sent never claims a freeze", () => {
  const changes = { delivery: { phase: "finishing", recordedBytes: 100, confirmedBytes: 100, ackAgeSeconds: 500 } };
  assert.match(detailText(headlineOf("network-down", changes)), /play it to the end/);
});

test("Stop now shows 'Stopping YouTube' from the click to the answer", () => {
  const requested = { StopNowRequested: true };
  const steps = [
    { view: requested },
    { view: requested, delivery: { phase: "finishing", ackAgeSeconds: 40 } },
    { view: requested, delivery: { phase: "finishing", networkUp: false, ackAgeSeconds: null } },
    { view: requested, delivery: { phase: "finishing", networkUp: false, ackAgeSeconds: 40 } },
  ];
  for (const step of steps) {
    const headline = headlineOf("normal", step);
    assert.strictEqual(headline.title, "Stopping YouTube");
    assert.notStrictEqual(headline.tone, "safe");
    assert.strictEqual(actionsOf("normal", step)["stop-now"].enabled, false);
  }
  assert.match(detailText(headlineOf("normal", steps[3])), /still plays/);
});

test("queued recordings count as on this PC and as lost by Skip and Stop now", () => {
  const queued = { delivery: { queuedBytes: seconds(60) } };
  assert.strictEqual(Format.buildBar(snapshotOf("catching-up", queued)).waiting.text, "2:37");
  assert.strictEqual(actionsOf("catching-up", queued).skip.result, "Viewers miss 2:37.");
  assert.strictEqual(actionsOf("catching-up", queued)["stop-now"].result, "Viewers miss 4:59.");
  assert.strictEqual(stateOf("normal", queued), "catching-up");
});

test("Stop now counts as stopped only when the VPS answered", () => {
  const stopped = { delivery: { phase: "stopped" } };
  assert.strictEqual(headlineOf("finished", stopped).title, "Stopped");
  const unanswered = headlineOf("finished", { ...stopped, view: { LastClassificationCause: "StopNotConfirmed" } });
  assert.strictEqual(unanswered.title, "The stop was not confirmed");
  assert.strictEqual(unanswered.tone, "alarm");
});

test("before the first ACK the connection is new, not lost", () => {
  const headline = headlineOf("starting", { delivery: { networkUp: false, ackAgeSeconds: null } });
  assert.strictEqual(headline.title, "No connection to the VPS yet");
});

test("placeholder channels before the first ACK never count as played or frozen", () => {
  const placeholder = { lv: { state: "waiting", bufferedBytes: 0 }, ru: { state: "waiting", bufferedBytes: 0 } };
  assert.strictEqual(stateOf("finished", { delivery: { ackAgeSeconds: null }, channels: placeholder }), "unknown");
  assert.strictEqual(stateOf("network-down", { delivery: { ackAgeSeconds: null }, channels: placeholder }), "network-down");
});

test("the recording counts as running only while the file grows", () => {
  const ended = snapshotOf("normal", { view: { RecordBytesPerSecond: 0, RecordingFileGrowing: false } });
  assert.strictEqual(Format.buildPath(ended, "normal").chain[0].value, "! Not recording");
  assert.strictEqual(Format.createSpeedSample(ended, 5).record, 0);
  assert.strictEqual(Format.buildBar(ended).safe.text, "3:56");
});

// ---------- Path row ----------

test("the path has the chain and one cell per channel, each with words", () => {
  for (const id of STATE_IDS) {
    const { chain, channels } = Format.buildPath(snapshotOf(id), id);
    assert.deepStrictEqual(chain.map((cell) => cell.label), ["This PC", "Internet", "VPS"]);
    assert.deepStrictEqual(channels.map((cell) => cell.label), ["YouTube LV", "YouTube RU"]);
    [...chain, ...channels].forEach((cell) => assert.match(cell.value, /[A-Za-z]/));
  }
});

function withChannels(names, delivery = {}) {
  const fixture = loadFixture("normal");
  const channels = Object.fromEntries(names.map((name) => [name, { bufferedBytes: seconds(236), state: "sending" }]));
  return Format.readSnapshot({ viewModel: { ...fixture, delivery: { ...fixture.delivery, channels, ...delivery } }, fetchFailed: false, secondsSinceFetch: 0 });
}

test("one to four channels of any valid name work, in the order given", () => {
  for (const names of [["main"], ["lv", "ru", "en"], ["b2", "a", "channel12345", "x"]]) {
    const snapshot = withChannels(names);
    assert.strictEqual(Format.resolveDeliveryState(snapshot), "normal");
    assert.deepStrictEqual(Format.buildPath(snapshot, "normal").channels.map((cell) => cell.label), names.map((name) => `YouTube ${name.toUpperCase()}`));
  }
});

test("no, too many or malformed channels are unknown, never healthy or finished", () => {
  for (const names of [[], ["a", "b", "c", "d", "e"], ["LV"], ["too-long-name"], ["a b"]]) {
    assert.strictEqual(Format.resolveDeliveryState(withChannels(names)), "unknown", names.join());
    assert.strictEqual(Format.resolveDeliveryState(withChannels(names, { phase: "finished", recordedBytes: 1, confirmedBytes: 1 })), "unknown", names.join());
  }
  assert.deepStrictEqual(Format.buildPath(withChannels([]), "unknown").channels.map((cell) => cell.label), ["YouTube"]);
});

test("several channels read as a sentence", () => {
  const channels = { lv: { state: "down", bufferedBytes: 5 }, ru: { state: "down", bufferedBytes: 5 }, en: { state: "sending", bufferedBytes: 5 }, de: { state: "sending", bufferedBytes: 5 } };
  assert.strictEqual(Format.describeDelivery(withChannels([], { channels })).title, "YouTube LV and RU are down. YouTube EN and DE are OK.");
});

test("a reconnect is suggested only when it is possible", () => {
  assert.match(detailText(headlineOf("channel-down", { input: { reconnectChannels: ["lv", "ru"] } })), /use Reconnect RU under More/);
  assert.match(detailText(headlineOf("channel-down")), /YouTube Studio/);
});

test("the path shows the broken place", () => {
  const values = (id) => {
    const { chain, channels } = Format.buildPath(snapshotOf(id), id);
    return [...chain, ...channels].map((cell) => cell.value);
  };
  assert.deepStrictEqual(values("network-down").slice(1), ["✕ Down", "! Not visible", "Was sending", "Was sending"]);
  assert.strictEqual(values("channel-down")[4], "✕ Not sending");
  assert.deepStrictEqual(values("unknown").slice(2), ["? No answer", "? Unknown", "? Unknown"]);
  assert.strictEqual(values("buffer-empty")[3], "! Probably frozen");
});

// ---------- Bar ----------

test("the bar holds both parts, labels only the wide one and describes both", () => {
  const bar = Format.buildBar(snapshotOf("normal"));
  assert.strictEqual(bar.safe.text, "3:56");
  assert.strictEqual(bar.safe.showsLabel, true);
  assert.strictEqual(bar.waiting.showsLabel, false);
  assert.strictEqual(bar.summary, "3:56 safe on the VPS, 0:02 on this PC");
  assert.strictEqual(bar.playback, "YouTube is 3:58 behind live");
});

test("the bar never exceeds its track", () => {
  const long = Format.buildBar(snapshotOf("catching-up", { delivery: { confirmedBytes: 0 } }));
  assert.ok(Math.abs(long.safe.percent + long.waiting.percent - 100) < 1e-9);
});

test("the bar says so when the lengths are not known", () => {
  const bar = Format.buildBar(snapshotOf("normal", { view: { delivery: null } }));
  assert.match(bar.summary, /Not known/);
  assert.strictEqual(bar.playback, "");
  assert.strictEqual(bar.safe.percent, 0);
});

// ---------- Buttons ----------

test("the buttons state their live cost", () => {
  const actions = actionsOf("catching-up");
  assert.strictEqual(actions.finish.result, "Ends in about 3:59. Viewers miss nothing.");
  assert.strictEqual(actions.skip.result, "Viewers miss 1:37.");
  assert.strictEqual(actions["stop-now"].result, "Viewers miss 3:59.");
  assert.deepStrictEqual(
    Object.values(actions).map((action) => action.request),
    ["start", "stop", "cut", "stop-now"]
  );
});

test("the buttons follow the server and the buffer", () => {
  const enabled = (name, changes) => Object.values(actionsOf(name, changes)).map((action) => action.enabled);
  assert.deepStrictEqual(enabled("normal"), [false, true, false, true]);
  assert.deepStrictEqual(enabled("catching-up"), [false, true, true, true]);
  assert.deepStrictEqual(enabled("finished"), [true, false, false, false]);
  assert.deepStrictEqual(enabled("normal", { input: { fetchFailed: true } }), [false, false, false, false]);
});

test("Stop now stays available until YouTube has played everything", () => {
  const isEnabled = (changes) => actionsOf("finished", { ...changes, view: { StopNowEnabled: true, ...changes.view } })["stop-now"].enabled;
  const buffered = { lv: { bufferedBytes: seconds(200) }, ru: { bufferedBytes: seconds(230) } };
  assert.strictEqual(isEnabled({}), false);
  assert.strictEqual(isEnabled({ channels: buffered }), true);
  assert.strictEqual(isEnabled({ delivery: { phase: "stopped" } }), false);
  assert.strictEqual(isEnabled({ delivery: { phase: "stopped" }, view: { LastClassificationCause: "StopNotConfirmed" } }), true);
});

test("without confirmed delivery Skip and Stop now explain why they are off", () => {
  const actions = actionsOf("normal", { view: { delivery: null, RelayProtocol: "tcp" } });
  for (const id of ["skip", "stop-now"]) {
    assert.strictEqual(actions[id].enabled, false);
    assert.match(actions[id].result, /confirms delivery/);
  }
  assert.strictEqual(actions.finish.enabled, true);
});

test("during an outage Finish waits for the internet", () => {
  assert.match(actionsOf("network-down").finish.result, /Waits for the internet/);
  assert.match(actionsOf("network-down")["stop-now"].result, /when the internet is back/);
});

// ---------- Speed graph ----------

const NOW = 100000;
const samplesFor = (from, to, change = () => ({})) =>
  Array.from({ length: to - from + 1 }, (_, index) => {
    const t = NOW + from + index;
    return { t, upload: RATE, record: RATE, stopped: false, ...change(t - NOW) };
  });
const graphOf = (samples) => Format.buildSpeedGraph({ samples, nowSeconds: NOW, width: 800, height: 170 });

test("createSpeedSample: an outage reads 0, no report gives no sample", () => {
  assert.deepStrictEqual(Format.createSpeedSample(snapshotOf("normal"), 5), { t: 5, upload: RATE, record: RATE, stopped: false });
  const stale = snapshotOf("normal", { delivery: { ackAgeSeconds: 9 } });
  assert.deepStrictEqual(Format.createSpeedSample(stale, 5), { t: 5, upload: 0, record: RATE, stopped: true });
  assert.strictEqual(Format.createSpeedSample(snapshotOf("normal", { view: { IsStale: true } }), 5), null);
  assert.strictEqual(Format.createSpeedSample(snapshotOf("finished"), 5), null);
});

test("one outage becomes one stripe and one sentence", () => {
  const graph = graphOf(samplesFor(-599, 0, (t) => (t >= -200 && t < -100 ? { stopped: true, upload: 0 } : {})));
  assert.strictEqual(graph.stripes.length, 1);
  assert.ok(Math.abs(graph.stripes[0].width - (100 / 600) * 800) < 0.01);
  assert.strictEqual(graph.note, "Striped: no upload was confirmed for 1:40. Recording continued.");
});

test("several outages are added up, and a paused recording is not called continued", () => {
  const graph = graphOf(
    samplesFor(-599, 0, (t) => ((t >= -200 && t < -190) || (t >= -100 && t < -80) ? { stopped: true, upload: 0, record: 0 } : {}))
  );
  assert.strictEqual(graph.stripes.length, 2);
  assert.strictEqual(graph.note, "Striped: no upload was confirmed for 0:30 (2 times).");
});

test("time without data is a gap in the line, and the note does not cover it", () => {
  const graph = graphOf([...samplesFor(-599, -400), ...samplesFor(-100, 0)]);
  assert.strictEqual(graph.uploadLines.length, 2);
  assert.strictEqual(graph.note, "No interruption in the time this page was watching.");
});

test("the note claims only the time it covers", () => {
  assert.strictEqual(graphOf([]).note, "Collecting data.");
  assert.strictEqual(graphOf(samplesFor(-2, 0)).note, "Collecting data.");
  assert.strictEqual(graphOf(samplesFor(-60, 0)).note, "No interruption in the last 1:00.");
  assert.strictEqual(graphOf(samplesFor(-599, 0)).note, "No interruption in the last 10 minutes.");
});

test("the axis grows with the speed", () => {
  assert.deepStrictEqual(graphOf(samplesFor(-10, 0)).axis.map(({ value }) => value), [50, 25, 0]);
  const maximumFor = (megabits) => graphOf(samplesFor(-10, 0, () => ({ upload: megabits * 125000, record: 0 }))).axis[0].value;
  assert.deepStrictEqual([0, 4, 10, 11, 100, 101].map(maximumFor), [10, 10, 10, 20, 100, 200]);
  const fast = samplesFor(-10, 0, () => ({ upload: 60 * 125000 }));
  assert.deepStrictEqual(graphOf(fast).axis.map(({ value }) => value), [100, 50, 0]);
});

test("parseSamples keeps recent valid samples and rejects everything else", () => {
  const good = samplesFor(-5, 0);
  const stored = JSON.stringify([{ t: NOW - 700, upload: 1, record: 1, stopped: false }, { t: "x" }, null, ...good]);
  assert.deepStrictEqual(Format.parseSamples(stored, NOW), good);
  for (const text of [null, "", "{", "null", "[]", '{"samples":5}']) {
    assert.deepStrictEqual(Format.parseSamples(text, NOW), []);
  }
});

// ---------- Notifications ----------

test("advanceAlarm notifies once per problem and once when it is over", () => {
  const walk = ["normal", "network-down", "network-down", "buffer-empty", "unknown", "catching-up", "normal", "normal"];
  let openAlarm = null;
  const notified = walk.filter((stateId) => {
    const alarm = Format.advanceAlarm(openAlarm, stateId);
    openAlarm = alarm.openAlarm;
    return alarm.notify;
  });
  assert.deepStrictEqual(notified, ["network-down", "buffer-empty", "normal"]);
});

// ---------- Formatting ----------

test("formatClock", () => {
  assert.deepStrictEqual([0, 59.9, 60, 238, 3723, -5].map(Format.formatClock), ["0:00", "0:59", "1:00", "3:58", "1:02:03", "0:00"]);
  assert.deepStrictEqual([null, undefined, NaN, Infinity, "5"].map(Format.formatClock), ["—", "—", "—", "—", "—"]);
});

test("formatAge, formatBytes and formatMegabits", () => {
  assert.deepStrictEqual([14.7, 60, null].map(Format.formatAge), ["14 s", "1:00", "—"]);
  assert.deepStrictEqual([0, 1023, 1024, 4400000000, null].map(Format.formatBytes), ["0 B", "1023 B", "1.0 KB", "4.1 GB", "—"]);
  assert.deepStrictEqual([RATE, 0, null].map(Format.formatMegabits), ["26.2 Mbit/s", "0.0 Mbit/s", "unknown"]);
});

test("the upload limit converts both ways, and blank or negative means off", () => {
  assert.strictEqual(Format.megabitsToBytesPerSecond("40"), 5000000);
  assert.deepStrictEqual(["", "-3", "x"].map(Format.megabitsToBytesPerSecond), [0, 0, 0]);
  assert.strictEqual(Format.bytesPerSecondToMegabits(5000000), 40);
  assert.strictEqual(Format.bytesPerSecondToMegabits(null), 0);
});

// ---------- More ----------

test("describeUploadLimit names what governs", () => {
  const base = { limitMegabits: 0, multiplier: 1.5, recordBytesPerSecond: RATE, coldStartBytesPerSecond: 2500000 };
  assert.match(Format.describeUploadLimit({ ...base, limitMegabits: 40 }), /at most 40\.0 Mbit\/s/);
  assert.match(Format.describeUploadLimit(base), /1\.5 times the recording speed, 39\.3 Mbit\/s/);
  assert.match(Format.describeUploadLimit({ ...base, recordBytesPerSecond: 0 }), /20\.0 Mbit\/s until/);
});

test("describeProbe: old results are unknown, and a failed check does not contradict a confirmed stream", () => {
  assert.strictEqual(Format.describeProbe({ status: "ok", lastUpdateAgeSeconds: 90 }, true).status, "unknown");
  assert.strictEqual(Format.describeProbe({ status: "down", detail: "timeout" }, true).status, "unverified");
  assert.deepStrictEqual(Format.describeProbe({ status: "down", detail: "timeout" }, false), { status: "down", detail: "timeout" });
  assert.deepStrictEqual(Format.describeProbe({}, false), { status: "unknown", detail: "" });
});

test("reconnect warns while the buffer fills and while the internet is down, not otherwise", () => {
  const warningFor = (id) => Format.describeReconnectWarning(snapshotOf(id), id);
  assert.match(warningFor("starting"), /still filling/);
  assert.match(warningFor("network-down"), /internet is down/);
  assert.match(warningFor("buffer-empty"), /internet is down/);
  assert.strictEqual(warningFor("channel-down"), null);
  assert.strictEqual(warningFor("normal"), null);
});

test("buildYoutubeReconnectConfirmText names the channel, the stall and the untouched channel", () => {
  const text = Format.buildYoutubeReconnectConfirmText("LV");
  assert.match(text, /Reconnect YouTube LV\?/);
  assert.match(text, /5–15 seconds/);
  assert.match(text, /Other channels are not touched/);
  assert.match(text, /robotic or jerky/);
});

test("describeYoutubeReconnectResult: 200 with success:true -> succeeded, names the channel and the local time", () => {
  const result = describeYoutubeReconnectResult("LV", 200, { success: true, channel: "lv", unitState: "active" }, "10:42:13");
  assert.strictEqual(result.succeeded, true);
  assert.strictEqual(result.text, "YouTube LV reconnected at 10:42:13.");
});

test("describeYoutubeReconnectResult: 200 without success:true is NOT reported as a success", () => {
  const result = describeYoutubeReconnectResult("LV", 200, {}, "10:42:13");
  assert.strictEqual(result.succeeded, false);
  assert.match(result.text, /not reconnected/);
});

test("describeYoutubeReconnectResult: 429 carries the server error and the seconds to wait", () => {
  const result = describeYoutubeReconnectResult(
    "RU",
    429,
    { error: "a reconnect of YouTube RU was already attempted less than 30 s ago", secondsRemaining: 18 },
    "10:42:13"
  );
  assert.strictEqual(result.succeeded, false);
  assert.strictEqual(
    result.text,
    "YouTube RU not reconnected — a reconnect of YouTube RU was already attempted less than 30 s ago; try again in 18 s."
  );
});

test("describeYoutubeReconnectResult: 502 shows the server error with its detail", () => {
  const result = describeYoutubeReconnectResult(
    "LV",
    502,
    { error: "the YouTube reader was restarted but is not active", detail: "ssh exit code 3; unit state: failed" },
    "10:42:13"
  );
  assert.strictEqual(result.succeeded, false);
  assert.strictEqual(
    result.text,
    "YouTube LV not reconnected — the YouTube reader was restarted but is not active (ssh exit code 3; unit state: failed)."
  );
});

test("describeYoutubeReconnectResult: 503 with an error and no detail has no empty parentheses", () => {
  const result = describeYoutubeReconnectResult(
    "LV",
    503,
    { error: "VPS ssh access is not configured -- set PROBE_VPS_SSH_HOST in .env" },
    "10:42:13"
  );
  assert.strictEqual(result.succeeded, false);
  assert.doesNotMatch(result.text, /\(\)/);
  assert.match(result.text, /PROBE_VPS_SSH_HOST/);
});

test("describeYoutubeReconnectResult: a non-JSON answer (e.g. an older server's 404) names the HTTP status", () => {
  const result = describeYoutubeReconnectResult("RU", 404, {}, "10:42:13");
  assert.strictEqual(result.succeeded, false);
  assert.strictEqual(result.text, "YouTube RU not reconnected — unknown error (HTTP 404).");
});

test("describeYoutubeReconnectResult: a non-string error/detail is ignored, never rendered as [object Object]", () => {
  const result = describeYoutubeReconnectResult("LV", 502, { error: { nested: true }, detail: 42 }, "10:42:13");
  assert.doesNotMatch(result.text, /object Object|42/);
  assert.match(result.text, /unknown error \(HTTP 502\)/);
});

test("describeYoutubeReconnectResult: no HTTP answer at all says the restart may still have happened", () => {
  const result = describeYoutubeReconnectResult("LV", null, null, "10:42:13");
  assert.strictEqual(result.succeeded, false);
  assert.match(result.text, /^YouTube LV: no answer from the dashboard/);
  assert.match(result.text, /may still have happened/);
});
