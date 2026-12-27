// Outage-Proof Livestream: dashboard client. Polls /api/stats and puts what format.js
// decides on the page. Every value goes in through textContent, because file names, probe
// texts and error messages come from outside this program.

(function () {
  "use strict";

  const Format = window.DashboardFormat;
  const byId = (id) => document.getElementById(id);

  const POLL_INTERVAL_MS = 1000;
  const POLL_TIMEOUT_MS = 5000;
  const RECONNECT_TIMEOUT_MS = 30000; // above the server's own 15 s ssh limit
  const HISTORY_KEY = "gapless-dashboard-speed";
  const HISTORY_SAVE_INTERVAL_SECONDS = 5;
  const GRAPH_WIDTH = 800;
  const GRAPH_HEIGHT = 170;

  // .env key -> property name in GET /api/config
  const SETTINGS = {
    RELAY_HOST: "RelayHost",
    RELAY_PORT: "RelayPort",
    RELAY_PROTOCOL: "RelayProtocol",
    DASHBOARD_PORT: "DashboardPort",
    RECORDING_FOLDER_PATH: "RecordingFolderPath",
    RECORDING_FILENAME_GLOB: "RecordingFilenameGlob",
    STREAM_ID: "StreamId",
    LATENCY_MICROSECONDS: "LatencyMicroseconds",
    AUTO_PICKUP: "AutoPickupEnabled",
  };

  const nowInSeconds = () => Date.now() / 1000;

  let latestViewModel = null;
  let latestFetchSeconds = null;
  let latestSnapshot = null;
  let latestStateId = null;
  let openAlarm = null;
  let pendingAction = null;
  let reconnectChannels = [];
  let coldStartBytesPerSecond = null;
  let samples = Format.parseSamples(readStoredSamples(), nowInSeconds());
  let samplesSavedSeconds = 0;

  // ---------- Page helpers ----------

  function createElement(tag, text, className) {
    const element = document.createElement(tag);
    if (text !== undefined) element.textContent = text;
    if (className) element.className = className;
    return element;
  }

  function createShape(tag, attributes) {
    const shape = document.createElementNS("http://www.w3.org/2000/svg", tag);
    Object.entries(attributes).forEach(([name, value]) => shape.setAttribute(name, value));
    return shape;
  }

  // Assigning an unchanged text would still make a live region speak again.
  function setText(element, text) {
    if (element.textContent !== text) element.textContent = text;
  }

  function showMessage(id, text) {
    const element = byId(id);
    setText(element, text || "");
    element.hidden = !text;
  }

  const fileNameOf = (path) => String(path).split(/[\\/]/).pop();

  // ---------- Server ----------

  // Resolves to { status, body }; body is {} when the answer is not JSON. Rejects without an answer.
  async function requestJson(url, options) {
    const response = await fetch(url, options);
    const body = await response.json().catch(() => ({}));
    return { status: response.status, body };
  }

  function postJson(url, content, timeoutMs = POLL_TIMEOUT_MS) {
    return requestJson(url, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(content),
      signal: AbortSignal.timeout(timeoutMs),
    });
  }

  // Resolves to null on success, else to the reason as text.
  async function postAndExplain(url, content) {
    try {
      const { status, body } = await postJson(url, content);
      if (status === 200) return null;
      // Write-DotEnvFile answers with "Problems", the malformed-body reply with "problems".
      const problems = [].concat(body.Problems || body.problems || body.error || []);
      return problems.length > 0 ? problems.join("; ") : `HTTP ${status}`;
    } catch {
      return "the dashboard did not answer";
    }
  }

  // ---------- Speed history ----------

  function readStoredSamples() {
    try {
      return window.localStorage.getItem(HISTORY_KEY);
    } catch {
      return null; // storage can be blocked; the page then starts with an empty graph
    }
  }

  function storeSamples(nowSeconds) {
    if (nowSeconds - samplesSavedSeconds < HISTORY_SAVE_INTERVAL_SECONDS) return;
    samplesSavedSeconds = nowSeconds;
    try {
      window.localStorage.setItem(HISTORY_KEY, JSON.stringify(samples));
    } catch {
      // Blocked or full storage only costs the graph after a reload.
    }
  }

  function recordSpeed(snapshot, nowSeconds) {
    const sample = Format.createSpeedSample(snapshot, nowSeconds);
    samples = Format.keepRecentSamples(sample ? [...samples, sample] : samples, nowSeconds);
    storeSamples(nowSeconds);
  }

  // ---------- Rendering ----------

  function renderHeadline(snapshot, state) {
    const desk = byId("desk");
    desk.dataset.tone = state.tone;
    desk.dataset.confirmed = snapshot.isConfirmed ? "yes" : "no";
    setText(byId("sign"), state.icon);
    setText(byId("headline"), state.title);
    // Titles hold no running numbers, so this speaks on a change and not every second.
    setText(byId("announcement"), state.title);
    byId("headline-detail").replaceChildren(
      ...state.detail.map((part) => (typeof part === "string" ? part : createElement("b", part.strong)))
    );
  }

  function renderTapePart(id, part) {
    const element = byId(id);
    element.style.width = `${part.percent}%`;
    setText(element.querySelector("strong"), part.showsLabel ? part.text : "");
    setText(element.querySelector("em"), part.showsLabel ? part.caption : "");
  }

  function renderBar(snapshot) {
    const bar = Format.buildBar(snapshot);
    renderTapePart("tape-safe", bar.safe);
    renderTapePart("tape-waiting", bar.waiting);
    byId("tape").setAttribute("aria-label", bar.summary);
    setText(byId("playback"), bar.playback);
    setText(byId("tape-legend"), bar.safe.showsLabel && bar.waiting.showsLabel ? "" : bar.summary);
  }

  function createPathCell({ label, value, tone }) {
    const cell = createElement("div");
    cell.append(createElement("small", label), createElement("b", value, tone));
    return cell;
  }

  function renderPath(snapshot, stateId) {
    const path = Format.buildPath(snapshot, stateId);
    byId("path-chain").replaceChildren(...path.chain.map(createPathCell));
    byId("path-channels").replaceChildren(...path.channels.map(createPathCell));
    byId("path-channels").style.setProperty("--channels", path.channels.length);
  }

  function renderAction(action) {
    const button = document.querySelector(`[data-action="${action.id}"]`);
    button.disabled = !action.enabled;
    setText(button.querySelector(".effect"), action.effect);
    setText(button.querySelector(".result"), action.result);
    const gone = button.querySelector(".gone");
    button.querySelector(".safe").style.width = `${action.bar.safePercent}%`;
    button.querySelector(".wait").style.width = `${action.bar.waitingPercent}%`;
    gone.style.width = `${action.bar.droppedPercent}%`;
    gone.classList.toggle("visible", action.bar.droppedPercent > 0);
  }

  function renderActions() {
    const actions = Format.buildActions(latestSnapshot, latestViewModel);
    actions.forEach(renderAction);
    const pending = actions.find((action) => action.id === pendingAction);
    if (!pending) return;
    setText(byId("action-confirm-text"), `${pending.effect} ${pending.result}`);
    byId("action-accept").disabled = !pending.enabled;
  }

  function toPoints(points) {
    // A single sample becomes a dot: a line onto itself with round ends.
    const drawn = points.length === 1 ? [points[0], points[0]] : points;
    return drawn.map(({ x, y }) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
  }

  function createArea(points, baseline) {
    const corners = [{ x: points[0].x, y: baseline }, ...points, { x: points[points.length - 1].x, y: baseline }];
    return createShape("polygon", { points: toPoints(corners), class: "graph-area" });
  }

  function renderGraph(snapshot, nowSeconds) {
    const graph = Format.buildSpeedGraph({ samples, nowSeconds, width: GRAPH_WIDTH, height: GRAPH_HEIGHT });
    const toLine = (name) => (points) => createShape("polyline", { points: toPoints(points), class: `graph-line ${name}` });
    byId("graph-marks").replaceChildren(
      ...graph.stripes.map(({ x, width }) => createShape("rect", { x, width, height: GRAPH_HEIGHT, fill: "url(#stripes)" })),
      ...graph.axis.map(({ y }) => createShape("path", { d: `M0 ${y}H${GRAPH_WIDTH}`, class: "graph-grid" })),
      ...graph.uploadLines.map((points) => createArea(points, graph.baseline)),
      ...graph.recordLines.map(toLine("record")),
      ...graph.uploadLines.map(toLine("upload"))
    );
    byId("graph-axis").replaceChildren(
      ...graph.axis.map(({ value, y }) => {
        const label = createElement("span", String(value));
        label.style.top = `${y}px`;
        return label;
      })
    );
    const isReporting = snapshot.hasLiveStats;
    setText(byId("upload-speed"), snapshot.isConfirmed ? Format.formatMegabits(snapshot.confirmedBytesPerSecond) : "not confirmed");
    setText(byId("record-speed"), isReporting ? Format.formatMegabits(snapshot.recordBytesPerSecond) : "unknown");
    setText(byId("graph-note"), graph.note);
  }

  function renderFacts(snapshot, viewModel) {
    const delivery = viewModel.delivery || {};
    const orDash = (value) => (value === null || value === undefined || value === "" ? "—" : String(value));
    const facts = {
      state: orDash(viewModel.ConnectionState),
      transport: orDash(viewModel.RelayProtocol),
      file: viewModel.RecordingFilePath ? fileNameOf(viewModel.RecordingFilePath) : "—",
      bytes: `${Format.formatBytes(delivery.confirmedBytes)} of ${Format.formatBytes(delivery.recordedBytes)}`,
      ack: snapshot.ackAgeSeconds === null ? "—" : `${Format.formatAge(snapshot.ackAgeSeconds)} ago`,
      "network-card": Format.formatMegabits(viewModel.NicUploadBps),
      reconnects: orDash(viewModel.CumulativeReconnectCount),
      cause: orDash(viewModel.LastClassificationCause),
      uptime: Format.formatClock(viewModel.LiveUptimeSeconds),
    };
    Object.entries(facts).forEach(([name, text]) => setText(byId(`fact-${name}`), text));
  }

  function createFact(label, value) {
    const fact = createElement("div");
    fact.append(createElement("dt", label), createElement("dd", value));
    return fact;
  }

  function createProbe(probe, isDelivering) {
    const { status, detail } = Format.describeProbe(probe, isDelivering);
    const facts = createElement("dl", undefined, "facts");
    facts.append(
      ...[].concat(probe.metrics || []).map((metric) => createFact(metric.label, `${metric.value} ${metric.unit || ""}`.trim()))
    );
    const block = createElement("div");
    block.append(createElement("h3", `${probe.title || probe.name || "Check"}: ${status}`), createElement("p", detail, "note"), facts);
    return block;
  }

  function renderMore(snapshot, stateId, viewModel) {
    renderFacts(snapshot, viewModel);
    byId("probes").replaceChildren(...(viewModel.probes || []).map((probe) => createProbe(probe, snapshot.isConfirmed)));
    showMessage("reconnect-warning", Format.describeReconnectWarning(snapshot, stateId));
    byId("reset-resume").disabled = snapshot.fetchFailed || snapshot.pusherRunning;
    renderUploadLimit();
  }

  function renderNewRecording(viewModel) {
    const path = viewModel.NewRecordingFilePath;
    showMessage("new-recording-notice", viewModel.NewRecordingDetected && path ? `New recording: ${fileNameOf(path)}. Press Start to send it.` : "");
  }

  function render(fetchFailed) {
    const nowSeconds = nowInSeconds();
    const viewModel = latestViewModel || {};
    latestSnapshot = Format.readSnapshot({
      viewModel: latestViewModel,
      fetchFailed,
      secondsSinceFetch: latestFetchSeconds === null ? null : nowSeconds - latestFetchSeconds,
      hadOutage: samples.some((sample) => sample.stopped),
      reconnectChannels,
    });
    const state = Format.describeDelivery(latestSnapshot);
    latestStateId = state.id;

    recordSpeed(latestSnapshot, nowSeconds);
    renderHeadline(latestSnapshot, state);
    renderBar(latestSnapshot);
    renderPath(latestSnapshot, state.id);
    renderActions();
    renderNewRecording(viewModel);
    renderGraph(latestSnapshot, nowSeconds);
    renderMore(latestSnapshot, state.id, viewModel);
    notifyOnAlarm(state);
  }

  // ---------- Notifications ----------

  function notifyOnAlarm(state) {
    const alarm = Format.advanceAlarm(openAlarm, state.id);
    openAlarm = alarm.openAlarm;
    if (!alarm.notify || !("Notification" in window) || Notification.permission !== "granted") return;
    new Notification(state.title, { tag: "stream-state" });
  }

  function showNotificationButton() {
    byId("enable-notifications").hidden = !("Notification" in window) || Notification.permission !== "default";
  }

  // ---------- Polling ----------

  async function refresh() {
    try {
      const { status, body } = await requestJson("/api/stats", { signal: AbortSignal.timeout(POLL_TIMEOUT_MS) });
      if (status !== 200 || !body.ConnectionState) throw new Error(`HTTP ${status}`);
      latestViewModel = body;
      latestFetchSeconds = nowInSeconds();
    } catch {
      return render(true);
    }
    render(false);
  }

  async function pollForever() {
    for (;;) {
      await refresh();
      await new Promise((resolve) => setTimeout(resolve, POLL_INTERVAL_MS));
    }
  }

  // ---------- The four buttons ----------

  async function sendAction(id) {
    const action = Format.buildActions(latestSnapshot, latestViewModel).find((candidate) => candidate.id === id);
    if (!action.enabled) return;
    const problem = await postAndExplain("/api/control", { action: action.request });
    showMessage("action-error", problem ? `The command did not go through: ${problem}.` : "");
  }

  function askForAction(button) {
    pendingAction = button.dataset.action;
    byId("action-confirm").hidden = false;
    setText(byId("action-accept"), button.querySelector("strong").lastChild.textContent);
    renderActions();
    byId("action-cancel").focus();
  }

  function closeActionQuestion() {
    const id = pendingAction;
    pendingAction = null;
    byId("action-confirm").hidden = true;
    document.querySelector(`[data-action="${id}"]`).focus();
    return id;
  }

  function wireActions() {
    document.querySelectorAll("[data-action]").forEach((button) => {
      const isStart = button.dataset.action === "start";
      button.addEventListener("click", () => (isStart ? sendAction("start") : askForAction(button)));
    });
    byId("action-cancel").addEventListener("click", closeActionQuestion);
    byId("action-accept").addEventListener("click", () => sendAction(closeActionQuestion()));
    byId("action-confirm").addEventListener("keydown", (event) => {
      if (event.key === "Escape") closeActionQuestion();
    });
  }

  // ---------- Dialog for everything under More ----------

  function ask(question, acceptLabel, onAccept) {
    setText(byId("dialog-text"), question);
    setText(byId("dialog-accept"), acceptLabel);
    byId("dialog-accept").onclick = () => {
      byId("dialog").close();
      onAccept();
    };
    byId("dialog").showModal();
  }

  // ---------- Reconnect ----------

  async function reconnectChannel(button, result, channel) {
    const name = channel.toUpperCase();
    button.disabled = true;
    setText(button, "Reconnecting…");
    const answer = await postJson("/api/youtube-reconnect", { channel }, RECONNECT_TIMEOUT_MS).catch(() => ({ status: null, body: null }));
    const outcome = Format.describeYoutubeReconnectResult(name, answer.status, answer.body, new Date().toLocaleTimeString());
    setText(result, outcome.text);
    result.classList.toggle("problem", !outcome.succeeded);
    button.disabled = false;
    setText(button, `Reconnect ${name}`);
  }

  function createReconnect(channel) {
    const name = channel.toUpperCase();
    const row = createElement("div", undefined, "reconnect");
    const button = createElement("button", `Reconnect ${name}`, "plain");
    const result = createElement("span");
    button.type = "button";
    result.setAttribute("role", "status");
    button.addEventListener("click", () => {
      const warning = Format.describeReconnectWarning(latestSnapshot, latestStateId);
      const question = Format.buildYoutubeReconnectConfirmText(name);
      ask(warning ? `${warning} ${question}` : question, `Reconnect ${name}`, () => reconnectChannel(button, result, channel));
    });
    row.append(button, result);
    return row;
  }

  // Empty when this PC has no admin connection to the VPS.
  function showReconnect(channels) {
    reconnectChannels = channels;
    byId("reconnect").hidden = channels.length === 0;
    byId("reconnect-channels").replaceChildren(...channels.map(createReconnect));
  }

  // ---------- Upload limit ----------

  function renderUploadLimit() {
    const limitMegabits = parseFloat(byId("limit-slider").value);
    const multiplier = parseFloat(byId("multiplier-slider").value);
    const limitText = limitMegabits > 0 ? `${limitMegabits.toFixed(1)} Mbit/s` : "no limit";
    setText(byId("limit-value"), limitText);
    setText(byId("multiplier-value"), multiplier.toFixed(1));
    byId("limit-slider").setAttribute("aria-valuetext", limitText);
    setText(
      byId("limit-effect"),
      Format.describeUploadLimit({
        limitMegabits,
        multiplier,
        recordBytesPerSecond: latestSnapshot ? latestSnapshot.recordBytesPerSecond : null,
        coldStartBytesPerSecond,
      })
    );
  }

  function wireUploadLimit() {
    const save = async (changes) => {
      const problem = await postAndExplain("/api/config", changes);
      showMessage("limit-error", problem ? `The limit was not saved: ${problem}.` : "");
    };
    const limit = byId("limit-slider");
    const multiplier = byId("multiplier-slider");
    limit.addEventListener("input", renderUploadLimit);
    multiplier.addEventListener("input", renderUploadLimit);
    limit.addEventListener("change", () => save({ SEND_CEILING_BYTES_PER_SECOND: String(Format.megabitsToBytesPerSecond(limit.value)) }));
    multiplier.addEventListener("change", () => save({ CATCH_UP_MULTIPLIER: multiplier.value }));
  }

  // ---------- Recordings ----------

  function createRecording(recording) {
    const row = createElement("li");
    const name = createElement("span", recording.name);
    const changed = new Date(recording.lastWriteTimeUtc).toLocaleString();
    name.append(createElement("small", `${Format.formatBytes(recording.sizeBytes)}, ${changed}`));
    row.append(name);
    if (recording.isLive) {
      row.append(createElement("small", "Newest, can't be deleted"));
      return row;
    }
    const remove = createElement("button", "Delete", "plain");
    remove.type = "button";
    remove.setAttribute("aria-label", `Delete ${recording.name}`);
    remove.addEventListener("click", () =>
      ask(`Delete ${recording.name} (${Format.formatBytes(recording.sizeBytes)})? This cannot be undone.`, "Delete file", () =>
        deleteRecording(recording.name)
      )
    );
    row.append(remove);
    return row;
  }

  async function loadRecordings() {
    const { status, body } = await requestJson("/api/recordings").catch(() => ({ status: 0, body: {} }));
    if (status !== 200 || !Array.isArray(body)) {
      return showMessage("recordings-error", `The recordings could not be loaded: ${body.error || "no answer"}.`);
    }
    showMessage("recordings-error", "");
    byId("recordings-empty").hidden = body.length > 0;
    byId("recordings-list").replaceChildren(...body.map(createRecording));
  }

  async function changeRecordings(url, content, doneText) {
    const problem = await postAndExplain(url, content);
    await loadRecordings();
    showMessage("recordings-message", problem ? "" : doneText);
    if (problem) showMessage("recordings-error", `That did not work: ${problem}.`);
  }

  const deleteRecording = (name) => changeRecordings("/api/recordings/delete", { filename: name }, `Deleted ${name}.`);
  const resetResume = () => changeRecordings("/api/control", { action: "reset-resume" }, "The saved position was forgotten.");

  function wireRecordings() {
    byId("reset-resume").addEventListener("click", () =>
      ask("Forget the saved position? The next Start begins with the newest recording. No file is deleted.", "Forget position", resetResume)
    );
  }

  // ---------- Settings ----------

  async function loadSettings() {
    const { status, body } = await requestJson("/api/config").catch(() => ({ status: 0, body: {} }));
    byId("save-settings").disabled = status !== 200;
    if (status !== 200) return showMessage("settings-error", "The settings could not be loaded. Reload the page to try again.");
    Object.entries(SETTINGS).forEach(([envKey, property]) => {
      byId(`setting-${envKey}`).value = String(body[property] ?? "");
    });
    const limitMegabits = Format.bytesPerSecondToMegabits(body.SendCeilingBytesPerSecond);
    const limit = byId("limit-slider");
    limit.max = String(Math.max(50, Math.ceil(limitMegabits)));
    limit.value = String(limitMegabits);
    byId("multiplier-slider").value = String(body.CatchUpMultiplier);
    coldStartBytesPerSecond = body.ColdStartCatchUpCeilingBytesPerSecond;
    showReconnect([].concat(body.ReconnectChannels || []));
    renderUploadLimit();
  }

  async function saveSettings(event) {
    event.preventDefault();
    const button = byId("save-settings");
    button.disabled = true;
    const changes = Object.fromEntries(Object.keys(SETTINGS).map((envKey) => [envKey, byId(`setting-${envKey}`).value]));
    const problem = await postAndExplain("/api/config", changes);
    showMessage("settings-message", problem ? "" : "Saved.");
    showMessage("settings-error", problem ? `Nothing was changed: ${problem}.` : "");
    button.disabled = false;
  }

  // ---------- Start ----------

  wireActions();
  wireUploadLimit();
  wireRecordings();
  byId("dialog-cancel").addEventListener("click", () => byId("dialog").close());
  byId("settings-form").addEventListener("submit", saveSettings);
  byId("enable-notifications").addEventListener("click", () => Notification.requestPermission().then(showNotificationButton));
  showNotificationButton();
  loadSettings();
  loadRecordings();
  pollForever();
})();
