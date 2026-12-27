// Outage-Proof Livestream: the dashboard's decisions and wording.
// Pure functions only: no DOM, no storage, no clock. app.js passes everything in, so
// `node --test tests/dashboard-format.test.js` covers what the operator is told.
// Loaded as a plain <script> before app.js; the CommonJS tail is inert in the browser.

(function () {
  "use strict";

  const MAX_ACK_AGE_SECONDS = 3;
  const END_ACK_AGE_SECONDS = 20; // FINISH runs on its own connection for up to 15 s, without ACKs
  const BUFFER_TARGET_SECONDS = 240; // SMOOTH_DELAY_SECONDS on the VPS
  const BEHIND_THRESHOLD_SECONDS = 10; // the normal send rhythm stays well below this
  const BAR_FULL_SECONDS = 270;
  const BAR_LABEL_MINIMUM_PERCENT = 22;
  const GRAPH_WINDOW_SECONDS = 600;
  const GRAPH_MAXIMUM_GAP_SECONDS = 5;
  const GRAPH_AXIS_STEPS = [10, 20, 50, 100];
  const BYTES_PER_MEGABIT = 125000;

  const CHANNEL_NAME_PATTERN = /^[a-z0-9]{1,12}$/;
  const MAXIMUM_CHANNELS = 4;
  const CHANNEL_STATES = ["sending", "waiting", "down"];
  const OLDER_TRANSPORTS = ["tcp", "srt"];
  const PHASES = ["waiting", "streaming", "finishing", "finished", "stopped"];

  // ---------- Values ----------

  function isNumber(value) {
    return typeof value === "number" && Number.isFinite(value);
  }

  function numberOrNull(value) {
    return isNumber(value) ? value : null;
  }

  function isNonEmptyString(value) {
    return typeof value === "string" && value.length > 0;
  }

  function formatClock(seconds) {
    if (!isNumber(seconds)) return "—";
    const total = Math.max(0, Math.floor(seconds));
    const hours = Math.floor(total / 3600);
    const minutes = Math.floor((total % 3600) / 60);
    const rest = String(total % 60).padStart(2, "0");
    return hours > 0 ? `${hours}:${String(minutes).padStart(2, "0")}:${rest}` : `${minutes}:${rest}`;
  }

  function formatAge(seconds) {
    if (!isNumber(seconds)) return "—";
    return seconds < 60 ? `${Math.max(0, Math.floor(seconds))} s` : formatClock(seconds);
  }

  function formatMegabits(bytesPerSecond) {
    return isNumber(bytesPerSecond) ? `${(bytesPerSecond / BYTES_PER_MEGABIT).toFixed(1)} Mbit/s` : "unknown";
  }

  function formatBytes(bytes) {
    if (!isNumber(bytes)) return "—";
    const units = ["B", "KB", "MB", "GB", "TB"];
    const exponent = Math.min(units.length - 1, Math.floor(Math.log2(Math.max(1, Math.abs(bytes))) / 10));
    return `${(bytes / 1024 ** exponent).toFixed(exponent === 0 ? 0 : 1)} ${units[exponent]}`;
  }

  function megabitsToBytesPerSecond(megabits) {
    const value = parseFloat(megabits);
    return Number.isFinite(value) && value > 0 ? Math.round(value * BYTES_PER_MEGABIT) : 0;
  }

  function bytesPerSecondToMegabits(bytesPerSecond) {
    return isNumber(bytesPerSecond) ? Math.round((bytesPerSecond / BYTES_PER_MEGABIT) * 10) / 10 : 0;
  }

  // ---------- Delivery snapshot ----------

  function readChannels(delivery, bytesPerSecond) {
    const reported = Object.entries((delivery && delivery.channels) || {});
    const isValid = reported.length <= MAXIMUM_CHANNELS && reported.every(([id]) => CHANNEL_NAME_PATTERN.test(id));
    return isValid ? reported.map(([id, report]) => readChannel(id, report || {}, bytesPerSecond)) : [];
  }

  function readChannel(id, report, bytesPerSecond) {
    const bufferedBytes = numberOrNull(report.bufferedBytes);
    return {
      id,
      name: id.toUpperCase(),
      label: `YouTube ${id.toUpperCase()}`,
      state: CHANNEL_STATES.includes(report.state) ? report.state : null,
      bufferedBytes,
      bufferedSeconds: toSeconds(bufferedBytes, bytesPerSecond),
    };
  }

  function toSeconds(bytes, bytesPerSecond) {
    return isNumber(bytes) && isNumber(bytesPerSecond) && bytesPerSecond > 0 ? bytes / bytesPerSecond : null;
  }

  // Everything the VPS does not have yet: the rest of this segment and all later ones.
  function countUnsentBytes(delivery) {
    if (!delivery || !isNumber(delivery.recordedBytes) || !isNumber(delivery.confirmedBytes)) return null;
    return Math.max(0, delivery.recordedBytes - delivery.confirmedBytes) + (numberOrNull(delivery.queuedBytes) || 0);
  }

  function findPlayableSeconds(channels, { isOver, isPlayingOut, isOffline, ackAgeSeconds }) {
    if (channels.length === 0 || channels.some((channel) => channel.bufferedSeconds === null)) return null;
    const lengths = channels.map((channel) => channel.bufferedSeconds);
    // The channel that runs dry first decides; once everything is sent, the last one to finish does.
    const length = isPlayingOut ? Math.max(...lengths) : Math.min(...lengths);
    // After the last report nobody knows how far playback got.
    if (isOver) return length === 0 ? 0 : null;
    // No ACK can arrive, so the time YouTube has played since the last one is subtracted here.
    return isOffline ? Math.max(0, length - ackAgeSeconds) : length;
  }

  // input: { viewModel, fetchFailed, secondsSinceFetch, hadOutage, reconnectChannels }
  function readSnapshot(input) {
    const viewModel = input.viewModel || {};
    const delivery = viewModel.delivery || null;
    const fetchFailed = input.fetchFailed === true || !input.viewModel;
    const pusherRunning = viewModel.PusherProcessAlive === true;
    const hasLiveStats = !fetchFailed && pusherRunning && viewModel.IsStale === false;
    // The pusher keeps the last speed it saw while the file grew, so lengths stay right after
    // OBS stops. RecordBytesPerSecond is the current growth and falls to 0.
    const bytesPerSecond = delivery ? delivery.recordBytesPerSecond : null;
    const phase = delivery && PHASES.includes(delivery.phase) ? delivery.phase : null;
    // The pusher exits after its last report, so these two phases outlive fresh stats.
    const isOver = !fetchFailed && (hasLiveStats || !pusherRunning) && (phase === "finished" || phase === "stopped");
    const networkUp = delivery && typeof delivery.networkUp === "boolean" ? delivery.networkUp : null;
    const reportedAckAge = delivery ? numberOrNull(delivery.ackAgeSeconds) : null;
    const ackAgeSeconds = reportedAckAge === null ? null : reportedAckAge + (fetchFailed ? input.secondsSinceFetch || 0 : 0);
    // Before the first ACK the pusher publishes placeholder channels, which say nothing.
    const channelSource = ackAgeSeconds === null ? null : delivery;
    const channels = readChannels(channelSource, bytesPerSecond);
    const unsentBytes = countUnsentBytes(delivery);
    const isStopping = hasLiveStats && viewModel.StopNowRequested === true && phase !== "stopped";
    const isPlayingOut = (phase === "finishing" || phase === "finished") && unsentBytes === 0;
    const isConfirmed = (hasLiveStats || isOver) && networkUp === true && ackAgeSeconds !== null && ackAgeSeconds <= MAX_ACK_AGE_SECONDS;
    const isAwaitingEnd = isPlayingOut && hasLiveStats && networkUp === true && !isConfirmed && ackAgeSeconds !== null && ackAgeSeconds <= END_ACK_AGE_SECONDS;

    return {
      fetchFailed,
      secondsSinceFetch: numberOrNull(input.secondsSinceFetch),
      secondsSinceUpdate: numberOrNull(viewModel.SecondsSinceUpdate),
      pusherRunning,
      hasLiveStats,
      hasDelivery: phase !== null,
      transport: isNonEmptyString(viewModel.RelayProtocol) ? viewModel.RelayProtocol : null,
      phase,
      isOver,
      networkUp,
      ackAgeSeconds,
      isConfirmed,
      isStopping,
      isPlayingOut,
      isAwaitingEnd,
      stopWasNotConfirmed: viewModel.LastClassificationCause === "StopNotConfirmed",
      recordBytesPerSecond: numberOrNull(viewModel.RecordBytesPerSecond),
      confirmedBytesPerSecond: delivery ? numberOrNull(delivery.confirmedBytesPerSecond) : null,
      isRecording: viewModel.RecordingFileGrowing === true,
      hadOutage: input.hadOutage === true,
      reconnectChannels: input.reconnectChannels || [],
      unsentBytes,
      unsentSeconds: toSeconds(unsentBytes, bytesPerSecond),
      confirmedSeconds: delivery ? toSeconds(delivery.confirmedBytes, bytesPerSecond) : null,
      startsAtBeginning: delivery !== null && /-0{14}$/.test(delivery.segmentId),
      channels,
      playableSeconds: findPlayableSeconds(channels, { isOver: isOver && !hasLiveStats, isPlayingOut, isOffline: networkUp === false, ackAgeSeconds }),
    };
  }

  // ---------- The eight states ----------

  function hasPlayedAll(snapshot, channel) {
    return snapshot.isPlayingOut && channel.bufferedBytes === 0;
  }

  function hasPlayedEverything(snapshot) {
    return snapshot.channels.length > 0 && snapshot.channels.every((channel) => hasPlayedAll(snapshot, channel));
  }

  function hasPassedGate(snapshot) {
    return snapshot.confirmedSeconds !== null && snapshot.confirmedSeconds >= BUFFER_TARGET_SECONDS;
  }

  function isStarved(snapshot, channel) {
    return (
      channel.state === "waiting" &&
      channel.bufferedBytes === 0 &&
      hasPassedGate(snapshot) &&
      !hasPlayedAll(snapshot, channel)
    );
  }

  function isBehind(snapshot) {
    return snapshot.unsentSeconds === null ? snapshot.unsentBytes > 0 : snapshot.unsentSeconds > BEHIND_THRESHOLD_SECONDS;
  }

  function isIncomplete(snapshot) {
    return snapshot.unsentBytes === null || snapshot.channels.length === 0 || snapshot.channels.some((channel) => channel.state === null || channel.bufferedBytes === null);
  }

  function hasRunDryOffline(snapshot) {
    const wasPlaying = snapshot.channels.some((channel) => channel.state === "sending");
    return wasPlaying && !snapshot.isPlayingOut && snapshot.playableSeconds === 0;
  }

  // First match wins; the order is the priority.
  const STATE_RULES = [
    { id: "unknown", applies: (s) => s.fetchFailed || !s.hasDelivery },
    { id: "finished", applies: (s) => s.isOver && (s.phase === "stopped" || hasPlayedEverything(s)) },
    { id: "unknown", applies: (s) => !s.hasLiveStats },
    { id: "catching-up", applies: (s) => s.isStopping },
    { id: "starting", applies: (s) => s.phase === "waiting" },
    { id: "unknown", applies: (s) => s.networkUp === null },
    {
      id: "buffer-empty",
      applies: (s) => !s.networkUp && (hasRunDryOffline(s) || s.channels.some((channel) => isStarved(s, channel))),
    },
    { id: "network-down", applies: (s) => !s.networkUp },
    { id: "catching-up", applies: (s) => s.isAwaitingEnd },
    { id: "unknown", applies: (s) => !s.isConfirmed || isIncomplete(s) },
    { id: "finished", applies: hasPlayedEverything },
    { id: "channel-down", applies: (s) => s.channels.some((channel) => channel.state === "down") },
    { id: "buffer-empty", applies: (s) => s.channels.some((channel) => isStarved(s, channel)) },
    { id: "starting", applies: (s) => s.channels.some((channel) => channel.state === "waiting" && !hasPlayedAll(s, channel)) },
    { id: "catching-up", applies: isBehind },
    { id: "normal", applies: () => true },
  ];

  function resolveDeliveryState(snapshot) {
    return STATE_RULES.find((rule) => rule.applies(snapshot)).id;
  }

  // ---------- Headline ----------
  // `detail` is a list of plain strings and { strong } parts, so app.js can write it as text.

  const strong = (text) => ({ strong: text });

  function joinLabels(channels) {
    const names = channels.map((channel) => channel.name);
    const last = names.pop();
    return `YouTube ${names.length > 0 ? `${names.join(", ")} and ${last}` : last}`;
  }

  const isOrAre = (channels) => (channels.length === 1 ? "is" : "are");

  function describeNormal(snapshot) {
    if (snapshot.isPlayingOut) {
      return {
        tone: "safe",
        icon: "✓",
        title: "Finishing. YouTube plays the rest.",
        detail: ["Everything is on the VPS. YouTube stops by itself in about ", strong(formatClock(snapshot.playableSeconds)), "."],
      };
    }
    const nothingLost = snapshot.startsAtBeginning ? "Nothing is lost. " : "";
    return {
      tone: "safe",
      icon: "✓",
      title: "YouTube is OK",
      detail: [`${nothingLost}If the internet drops now, viewers notice nothing for `, strong(formatClock(snapshot.playableSeconds)), "."],
    };
  }

  function describeRecordingSafety(snapshot) {
    return snapshot.isRecording ? "The recording continues on this PC." : "The recording is safe on this PC.";
  }

  function describeNetworkDown(snapshot) {
    const playing = snapshot.channels.filter((channel) => channel.state === "sending");
    const down = snapshot.channels.filter((channel) => channel.state === "down");
    const safety = `${describeRecordingSafety(snapshot)} Check the router and its cable.`;
    const alreadyDown = down.length > 0 ? `${joinLabels(down)} ${down.length === 1 ? "was" : "were"} already down. ` : "";
    const headline = { tone: "waiting", icon: "!" };

    if (snapshot.channels.length === 0) {
      return { ...headline, title: "No connection to the VPS yet", detail: [`Nothing is confirmed yet. ${describeRecordingSafety(snapshot)} If this stays, check the router and its cable.`] };
    }
    if (snapshot.isPlayingOut) {
      return { ...headline, title: "Internet is down", detail: ["Everything is already on the VPS, so YouTube should play it to the end. That can't be confirmed now."] };
    }
    if (playing.length === 0) {
      return { ...headline, title: "Internet is down", detail: [`${alreadyDown}YouTube was not playing. ${safety}`] };
    }
    const title = `Internet is down. ${down.length > 0 ? joinLabels(playing) : "YouTube"} should keep playing.`;
    if (snapshot.playableSeconds === null) {
      return { ...headline, title, detail: [`${alreadyDown}For how long is unknown. ${safety}`] };
    }
    return {
      ...headline,
      title,
      detail: [`${alreadyDown}Viewers notice in about `, strong(formatClock(snapshot.playableSeconds)), `. ${safety}`],
    };
  }

  function describeStopping(snapshot) {
    const isUnreachable = snapshot.networkUp === false && snapshot.ackAgeSeconds !== null;
    return {
      tone: isUnreachable ? "waiting" : "info",
      icon: isUnreachable ? "!" : "■",
      title: "Stopping YouTube",
      detail: [
        isUnreachable ? "The VPS can't be reached, so YouTube still plays. " : "Waiting for the VPS to confirm. ",
        "If this takes longer than ",
        strong("30 seconds"),
        ", end the stream in YouTube Studio.",
      ],
    };
  }

  function describeCatchingUp(snapshot) {
    if (snapshot.isStopping) return describeStopping(snapshot);
    if (snapshot.isAwaitingEnd) {
      return { tone: "info", icon: "↑", title: "Finishing. YouTube plays the rest.", detail: ["Everything was sent. Waiting for the VPS to confirm the end."] };
    }
    const amount = strong(formatClock(snapshot.unsentSeconds));
    if (snapshot.phase === "finishing") {
      return { tone: "info", icon: "↑", title: "Finishing. Sending the rest.", detail: [amount, " still has to be sent. There is nothing to do."] };
    }
    if (snapshot.confirmedBytesPerSecond > snapshot.recordBytesPerSecond) {
      const title = snapshot.hadOutage ? "Internet is back. Catching up." : "Catching up";
      return { tone: "info", icon: "↑", title, detail: [amount, " still has to be sent. There is nothing to do."] };
    }
    return {
      tone: "waiting",
      icon: "!",
      title: "Upload is too slow to catch up",
      detail: [amount, " still has to be sent, and the upload is not faster than the recording. Check the upload limit under More."],
    };
  }

  function describeBufferEmpty(snapshot) {
    const amount = strong(formatClock(snapshot.unsentSeconds));
    const next = snapshot.networkUp ? " still has to be sent. YouTube continues when it arrives." : " will be sent when the internet returns.";
    return {
      tone: "alarm",
      icon: "■",
      title: "YouTube has probably frozen",
      detail: [`${describeRecordingSafety(snapshot)} `, amount, next],
    };
  }

  function describeRepair(snapshot, down) {
    if (!down.every((channel) => snapshot.reconnectChannels.includes(channel.id))) return "look at the stream in YouTube Studio.";
    return `use ${down.length === 1 ? `Reconnect ${down[0].name}` : "the Reconnect buttons"} under More.`;
  }

  function describeChannelDown(snapshot) {
    const down = snapshot.channels.filter((channel) => channel.state === "down");
    const sending = snapshot.channels.filter((channel) => channel.state === "sending");
    const healthy = sending.length > 0 ? ` ${joinLabels(sending)} ${isOrAre(sending)} OK.` : "";
    return {
      tone: "alarm",
      icon: "✕",
      title: `${joinLabels(down)} ${isOrAre(down)} down.${healthy}`,
      detail: ["It restarts by itself. If it is still down after ", strong("30 seconds"), `, ${describeRepair(snapshot, down)}`],
    };
  }

  function describeUnknown(snapshot) {
    const headline = { tone: "unknown", icon: "?", title: "Can't check the VPS" };
    if (snapshot.fetchFailed) {
      const age = snapshot.secondsSinceFetch;
      const picture = age === null ? [] : [" This picture is ", strong(formatAge(age)), " old."];
      return { ...headline, detail: ["The dashboard program does not answer.", ...picture, " Open YouTube to check."] };
    }
    if (snapshot.isOver && snapshot.unsentBytes === 0) {
      return { ...headline, title: "Everything was sent. Playback was not confirmed.", detail: ["The VPS has the whole recording. Open YouTube to check that it played to the end."] };
    }
    if (snapshot.isOver) {
      return { ...headline, title: "Not everything is confirmed", detail: ["The recording is safe on this PC. Press Start to send the rest."] };
    }
    if (!snapshot.pusherRunning) {
      return { ...headline, title: "Nothing is being sent", detail: ["The pusher is not running. Press Start to send the current recording."] };
    }
    if (!snapshot.hasLiveStats) {
      return { ...headline, detail: ["The pusher last reported ", strong(formatAge(snapshot.secondsSinceUpdate)), " ago. Open YouTube to check."] };
    }
    if (!snapshot.hasDelivery) {
      const reason = OLDER_TRANSPORTS.includes(snapshot.transport)
        ? `The pusher uses the older "${snapshot.transport}" connection, which can't confirm what reached the VPS.`
        : "The pusher does not report what reached the VPS.";
      return { ...headline, title: "Delivery is not confirmed", detail: [`${reason} Open YouTube to check.`] };
    }
    if (snapshot.ackAgeSeconds === null) {
      return { ...headline, detail: ["The VPS has not confirmed anything yet. Open YouTube to check."] };
    }
    return { ...headline, detail: ["Last confirmed ", strong(formatAge(snapshot.ackAgeSeconds)), " ago. Open YouTube to check."] };
  }

  function describeStarting(snapshot) {
    const headline = { tone: "info", icon: "◔" };
    if (snapshot.phase === "waiting") {
      return { ...headline, title: "Waiting for the recording", detail: ["Start recording in OBS. Sending begins by itself."] };
    }
    const waiting = snapshot.channels.filter((channel) => channel.state === "waiting");
    if (waiting.length < snapshot.channels.length) {
      return { ...headline, title: `${joinLabels(waiting)} ${isOrAre(waiting)} not playing yet`, detail: ["It starts by itself."] };
    }
    if (snapshot.confirmedSeconds === null) {
      return { ...headline, title: "Filling the safety buffer", detail: ["YouTube has not started. It starts by itself."] };
    }
    if (hasPassedGate(snapshot) || snapshot.phase === "finishing") {
      return { ...headline, title: "YouTube is about to start", detail: ["The safety buffer is ready. YouTube starts by itself."] };
    }
    return {
      ...headline,
      title: "Filling the safety buffer",
      detail: [strong(formatClock(snapshot.confirmedSeconds)), ` of ${formatClock(BUFFER_TARGET_SECONDS)} is ready. YouTube has not started. It starts by itself.`],
    };
  }

  function describeFinished(snapshot) {
    const headline = { tone: "info", icon: "✓" };
    if (snapshot.phase === "stopped" && snapshot.stopWasNotConfirmed) {
      return { tone: "alarm", icon: "!", title: "The stop was not confirmed", detail: ["YouTube may still be playing. End the stream in YouTube Studio."] };
    }
    if (snapshot.phase === "stopped") {
      return { ...headline, icon: "■", title: "Stopped", detail: ["The VPS was told to stop YouTube. What was not played yet is not shown."] };
    }
    return {
      ...headline,
      tone: snapshot.isConfirmed ? "safe" : "info",
      title: "Finished. Everything was sent and played.",
      detail: ["The VPS confirmed the whole recording and gave it all to YouTube."],
    };
  }

  const DESCRIBE_STATE = {
    normal: describeNormal,
    "network-down": describeNetworkDown,
    "catching-up": describeCatchingUp,
    "buffer-empty": describeBufferEmpty,
    "channel-down": describeChannelDown,
    unknown: describeUnknown,
    starting: describeStarting,
    finished: describeFinished,
  };

  // The one entry point for the headline: { id, tone, icon, title, detail }.
  // Titles hold no running numbers, so a screen reader can announce them on change.
  function describeDelivery(snapshot) {
    const id = resolveDeliveryState(snapshot);
    return { id, ...DESCRIBE_STATE[id](snapshot) };
  }

  // ---------- Path row ----------

  const cell = (label, value, tone) => ({ label, value, tone });

  function describeRecorderCell(snapshot) {
    if (snapshot.isOver || snapshot.isStopping) return cell("This PC", "Not sending", "off");
    if (!snapshot.hasLiveStats) return cell("This PC", snapshot.fetchFailed ? "? Unknown" : "Not sending", "off");
    if (snapshot.phase === "waiting") return cell("This PC", "Waiting for OBS", "off");
    if (snapshot.isRecording) return cell("This PC", "✓ Recording", "good");
    return cell("This PC", snapshot.phase === "finishing" ? "Recording ended" : "! Not recording", snapshot.phase === "finishing" ? "off" : "warn");
  }

  function describeInternetCell(snapshot) {
    if (!snapshot.hasLiveStats || snapshot.networkUp === null) return cell("Internet", "? Unknown", "off");
    if (!snapshot.networkUp) return cell("Internet", "✕ Down", "bad");
    return snapshot.isConfirmed ? cell("Internet", "✓ Connected", "good") : cell("Internet", "? Not confirmed", "off");
  }

  function describeVpsCell(snapshot, stateId) {
    if (snapshot.phase === "stopped" && snapshot.stopWasNotConfirmed) return cell("VPS", "✕ No answer", "bad");
    if (snapshot.isOver && snapshot.phase === "stopped") return cell("VPS", "Stopped", "off");
    if (snapshot.isOver && snapshot.unsentBytes === 0) return cell("VPS", "✓ All confirmed", "good");
    if (snapshot.isStopping || snapshot.isAwaitingEnd) return cell("VPS", "Answer pending", "off");
    if (snapshot.hasLiveStats && snapshot.networkUp === false) return cell("VPS", "! Not visible", "warn");
    if (!snapshot.isConfirmed) return cell("VPS", "? No answer", "off");
    return cell("VPS", stateId === "starting" ? "✓ Filling" : "✓ Confirming", "good");
  }

  const LIVE_CHANNEL_CELLS = { sending: ["✓ Sending", "good"], waiting: ["Waiting", "off"], down: ["✕ Not sending", "bad"] };
  const PAST_CHANNEL_TEXTS = { sending: "Was sending", waiting: "Was waiting", down: "Was down" };

  function describeChannelCell(snapshot, stateId, channel) {
    if (snapshot.phase === "stopped" && snapshot.stopWasNotConfirmed) return cell(channel.label, "! May still play", "warn");
    if (snapshot.isOver && snapshot.phase === "stopped") return cell(channel.label, "Told to stop", "off");
    if ((snapshot.isOver || snapshot.isConfirmed) && hasPlayedAll(snapshot, channel)) return cell(channel.label, "✓ Finished", "good");
    if (snapshot.isOver && !snapshot.hasLiveStats) return cell(channel.label, "? Not confirmed", "off");
    if (channel.state === null || !snapshot.hasLiveStats) return cell(channel.label, "? Unknown", "off");
    if (snapshot.isConfirmed && isStarved(snapshot, channel)) return cell(channel.label, "✕ Nothing to play", "bad");
    if (snapshot.isConfirmed) return cell(channel.label, ...LIVE_CHANNEL_CELLS[channel.state]);
    if (snapshot.isStopping || snapshot.isAwaitingEnd) return cell(channel.label, PAST_CHANNEL_TEXTS[channel.state], "off");
    if (snapshot.networkUp) return cell(channel.label, "? Unknown", "off");
    if (stateId === "buffer-empty") return cell(channel.label, "! Probably frozen", "bad");
    return cell(channel.label, PAST_CHANNEL_TEXTS[channel.state], "warn");
  }

  // Two groups, so that the page can put the channels on their own line.
  function buildPath(snapshot, stateId) {
    const channels = snapshot.channels.map((channel) => describeChannelCell(snapshot, stateId, channel));
    return {
      chain: [describeRecorderCell(snapshot), describeInternetCell(snapshot), describeVpsCell(snapshot, stateId)],
      channels: channels.length > 0 ? channels : [cell("YouTube", "? Unknown", "off")],
    };
  }

  // ---------- Delivery bar ----------

  function toPercents(lengths) {
    const total = lengths.reduce((sum, length) => sum + length, 0);
    const scale = 100 / Math.max(BAR_FULL_SECONDS, total);
    return lengths.map((length) => length * scale);
  }

  function describePlayback(snapshot, behindSeconds) {
    const isPlaying = snapshot.channels.some((channel) => channel.state === "sending");
    if (snapshot.isOver || behindSeconds === null) return "";
    if (!snapshot.isConfirmed && snapshot.networkUp !== false) return "Last known picture";
    return isPlaying ? `YouTube is ${formatClock(behindSeconds)} behind live` : "YouTube is not playing";
  }

  function buildBar(snapshot) {
    const parts = [
      { seconds: snapshot.playableSeconds, caption: "safe on the VPS" },
      { seconds: snapshot.unsentSeconds, caption: "on this PC" },
    ];
    const percents = toPercents(parts.map((part) => part.seconds || 0));
    const [safe, waiting] = parts.map((part, index) => ({
      percent: percents[index],
      text: formatClock(part.seconds),
      caption: part.caption,
      showsLabel: percents[index] >= BAR_LABEL_MINIMUM_PERCENT,
    }));
    const isKnown = parts.every((part) => part.seconds !== null);
    const summary = [safe, waiting].map((part) => `${part.text} ${part.caption}`).join(", ");
    return {
      safe,
      waiting,
      summary: isKnown ? summary : "Not known how much is on the VPS and on this PC",
      playback: describePlayback(snapshot, isKnown ? snapshot.playableSeconds + snapshot.unsentSeconds : null),
    };
  }

  // ---------- Buttons ----------

  function describeLoss(seconds) {
    return seconds === null ? "Viewers miss an unknown amount." : `Viewers miss ${formatClock(seconds)}.`;
  }

  function addSeconds(first, second) {
    return first === null || second === null ? null : first + second;
  }

  function describeFinishResult(snapshot, remainingSeconds) {
    if (snapshot.networkUp === false) return "Waits for the internet, then sends the rest.";
    if (remainingSeconds === null) return "Viewers miss nothing.";
    return `Ends in about ${formatClock(remainingSeconds)}. Viewers miss nothing.`;
  }

  // One entry per button: what it does, what it costs right now, and the buffer it leaves behind.
  function buildActions(snapshot, viewModel) {
    const allowed = snapshot.fetchFailed ? {} : viewModel;
    const safe = snapshot.playableSeconds;
    const waiting = snapshot.unsentSeconds;
    const remaining = addSeconds(safe, waiting);
    const canSkip = allowed.CutEnabled === true && isBehind(snapshot);

    return [
      {
        id: "start",
        request: "start",
        enabled: allowed.StartEnabled === true,
        effect: "Sends the current recording.",
        result: `YouTube starts when ${formatClock(BUFFER_TARGET_SECONDS)} is on the VPS.`,
        bar: toMiniBar(BUFFER_TARGET_SECONDS, 0, 0),
      },
      {
        id: "finish",
        request: "stop",
        enabled: allowed.StopEnabled === true,
        effect: "Sends everything, lets YouTube play it all, then stops.",
        result: describeFinishResult(snapshot, remaining),
        bar: toMiniBar(safe, waiting, 0),
      },
      {
        id: "skip",
        request: "cut",
        enabled: canSkip,
        effect: "Drops what is not sent yet and continues from now.",
        result: describeSkipResult(snapshot, canSkip),
        bar: toMiniBar(safe, 0, canSkip ? waiting : 0),
      },
      {
        id: "stop-now",
        request: "stop-now",
        enabled: allowed.StopNowEnabled === true && canStillStop(snapshot),
        effect: "Ends YouTube within seconds. OBS keeps recording.",
        result: describeStopNowResult(snapshot, remaining),
        bar: toMiniBar(0, 0, remaining),
      },
    ];
  }

  const NEEDS_CONFIRMATION = "Needs a pusher that confirms delivery.";

  function describeSkipResult(snapshot, canSkip) {
    if (!snapshot.hasDelivery) return NEEDS_CONFIRMATION;
    return canSkip ? describeLoss(snapshot.unsentSeconds) : "Nothing to skip.";
  }

  function canStillStop(snapshot) {
    if (!snapshot.hasDelivery || snapshot.isStopping) return false;
    return snapshot.phase === "stopped" ? snapshot.stopWasNotConfirmed : !hasPlayedEverything(snapshot);
  }

  function describeStopNowResult(snapshot, remainingSeconds) {
    if (!snapshot.hasDelivery) return NEEDS_CONFIRMATION;
    if (snapshot.isStopping) return "Already requested.";
    if (!canStillStop(snapshot)) return "Nothing is playing.";
    const delay = snapshot.networkUp === false ? " It takes effect when the internet is back." : "";
    return describeLoss(remainingSeconds) + delay;
  }

  function toMiniBar(safe, waiting, dropped) {
    const [safePercent, waitingPercent, droppedPercent] = toPercents([safe || 0, waiting || 0, dropped || 0]);
    return { safePercent, waitingPercent, droppedPercent };
  }

  // ---------- Speed graph ----------
  // Sample: { t, upload, record, stopped } with bytes per second and wall-clock seconds.

  function createSpeedSample(snapshot, nowSeconds) {
    const isUploading = ["streaming", "finishing"].includes(snapshot.phase) && !snapshot.isPlayingOut && !snapshot.isStopping;
    if (!snapshot.hasLiveStats || !isUploading) return null;
    const stopped = snapshot.networkUp === false || (snapshot.ackAgeSeconds !== null && !snapshot.isConfirmed);
    return {
      t: nowSeconds,
      upload: stopped ? 0 : snapshot.confirmedBytesPerSecond,
      record: snapshot.recordBytesPerSecond,
      stopped,
    };
  }

  function isSpeedSample(sample) {
    const isSpeed = (value) => value === null || isNumber(value);
    return Boolean(sample) && isNumber(sample.t) && isSpeed(sample.upload) && isSpeed(sample.record) && typeof sample.stopped === "boolean";
  }

  function keepRecentSamples(samples, nowSeconds) {
    return samples.filter((sample) => sample.t > nowSeconds - GRAPH_WINDOW_SECONDS && sample.t <= nowSeconds);
  }

  // Splits wherever the page has no data, so a gap is never drawn as a line.
  function splitRuns(samples, belongs) {
    const runs = [];
    let previous = null;
    for (const sample of samples) {
      const isMember = belongs(sample);
      const continues = isMember && previous !== null && sample.t - previous.t <= GRAPH_MAXIMUM_GAP_SECONDS;
      if (continues) runs[runs.length - 1].push(sample);
      if (isMember && !continues) runs.push([sample]);
      previous = isMember ? sample : null;
    }
    return runs;
  }

  function findOutages(samples) {
    return splitRuns(samples, (sample) => sample.stopped).map((run) => {
      const last = run[run.length - 1];
      const next = samples[samples.indexOf(last) + 1];
      const endsAtNext = next !== undefined && next.t - last.t <= GRAPH_MAXIMUM_GAP_SECONDS;
      return { start: run[0].t, end: endsAtNext ? next.t : last.t, recorded: run.every((sample) => sample.record > 0) };
    });
  }

  function describeOutages(samples, outages, nowSeconds) {
    if (samples.length === 0) return "Collecting data.";
    if (outages.length > 0) {
      const total = outages.reduce((sum, outage) => sum + outage.end - outage.start, 0);
      const times = outages.length > 1 ? ` (${outages.length} times)` : "";
      const recording = outages.every((outage) => outage.recorded) ? " Recording continued." : "";
      return `Striped: no upload was confirmed for ${formatClock(total)}${times}.${recording}`;
    }
    const isUnbroken = splitRuns(samples, () => true).length === 1;
    const covered = nowSeconds - samples[0].t;
    if (covered < 10) return "Collecting data.";
    if (!isUnbroken) return "No interruption in the time this page was watching.";
    if (covered < GRAPH_WINDOW_SECONDS - GRAPH_MAXIMUM_GAP_SECONDS) return `No interruption in the last ${formatClock(covered)}.`;
    return "No interruption in the last 10 minutes.";
  }

  function buildSpeedGraph({ samples, nowSeconds, width, height }) {
    const recent = keepRecentSamples(samples, nowSeconds);
    const outages = findOutages(recent);
    const megabits = recent.flatMap((sample) => [sample.upload, sample.record]).map((speed) => (speed || 0) / BYTES_PER_MEGABIT);
    const fastest = Math.max(0, ...megabits);
    const axisMaximum = GRAPH_AXIS_STEPS.find((step) => step >= fastest) || Math.ceil(fastest / 100) * 100;
    const inset = 10;
    const toX = (t) => ((t - nowSeconds + GRAPH_WINDOW_SECONDS) / GRAPH_WINDOW_SECONDS) * width;
    const toY = (value) => height - inset - (value / axisMaximum) * (height - 2 * inset);
    const toLines = (key) =>
      splitRuns(recent, (sample) => sample[key] !== null).map((run) =>
        run.map((sample) => ({ x: toX(sample.t), y: toY(sample[key] / BYTES_PER_MEGABIT) }))
      );

    return {
      uploadLines: toLines("upload"),
      recordLines: toLines("record"),
      stripes: outages.map((outage) => ({ x: toX(outage.start), width: Math.max(2, toX(outage.end) - toX(outage.start)) })),
      axis: [axisMaximum, axisMaximum / 2, 0].map((value) => ({ value, y: toY(value) })),
      baseline: toY(0),
      note: describeOutages(recent, outages, nowSeconds),
    };
  }

  // The page keeps its samples in localStorage; anything unreadable counts as no history.
  function parseSamples(text, nowSeconds) {
    try {
      const stored = JSON.parse(text);
      return Array.isArray(stored) ? keepRecentSamples(stored.filter(isSpeedSample), nowSeconds) : [];
    } catch {
      return [];
    }
  }

  // ---------- Browser notifications ----------

  const ALARM_STATES = ["network-down", "buffer-empty", "channel-down"];

  // Keeps the alarm open through "unknown" and "catching up"; only "normal" closes it.
  function advanceAlarm(openAlarm, stateId) {
    if (ALARM_STATES.includes(stateId)) return { openAlarm: stateId, notify: stateId !== openAlarm };
    if (stateId === "normal") return { openAlarm: null, notify: openAlarm !== null };
    return { openAlarm, notify: false };
  }

  // ---------- More ----------

  // Mirrors Get-CatchUpSendCeiling (lib/Pacer.psm1): a limit above 0 replaces the multiplier.
  function describeUploadLimit({ limitMegabits, multiplier, recordBytesPerSecond, coldStartBytesPerSecond }) {
    if (limitMegabits > 0) return `Now: at most ${limitMegabits.toFixed(1)} Mbit/s.`;
    if (isNumber(multiplier) && recordBytesPerSecond > 0) {
      return `Now: at most ${multiplier.toFixed(1)} times the recording speed, ${formatMegabits(multiplier * recordBytesPerSecond)}.`;
    }
    if (coldStartBytesPerSecond > 0) {
      return `Now: at most ${formatMegabits(coldStartBytesPerSecond)} until the recording speed is known.`;
    }
    return "Now: follows the recording speed.";
  }

  function describeProbe(probe, isDelivering) {
    const status = isNonEmptyString(probe.status) ? probe.status : "unknown";
    const detail = isNonEmptyString(probe.detail) ? probe.detail : "";
    if (isNumber(probe.lastUpdateAgeSeconds)) {
      return { status: "unknown", detail: `Last update ${formatAge(probe.lastUpdateAgeSeconds)} ago.` };
    }
    if (status === "down" && isDelivering) {
      return { status: "unverified", detail: `The check can't reach the VPS, but the VPS confirms the stream. ${detail}`.trim() };
    }
    return { status, detail };
  }

  function describeReconnectWarning(snapshot, stateId) {
    if (snapshot.hasLiveStats && snapshot.networkUp === false) {
      return "The internet is down. A reconnect does not help now, and the command may not reach the VPS.";
    }
    if (stateId === "starting") {
      return "The safety buffer is still filling. YouTube starts by itself; a reconnect does not help now.";
    }
    return null;
  }

  function buildYoutubeReconnectConfirmText(channelName) {
    return (
      `Reconnect YouTube ${channelName}? ${channelName} viewers see the stream stall for about 5–15 seconds while the VPS ` +
      "restarts that channel's YouTube connection. Then it continues, possibly with a short repeat. " +
      "Other channels are not touched. " +
      `Use this when the ${channelName} audio sounds robotic or jerky, or the ${channelName} picture is frozen.`
    );
  }

  // httpStatus is null when no answer arrived; the VPS may still have restarted the channel.
  // Server strings are used only when they really are strings.
  function describeYoutubeReconnectResult(channelLabel, httpStatus, responseBody, localTimeText) {
    const channelName = `YouTube ${channelLabel}`;
    if (!isNumber(httpStatus)) {
      return {
        succeeded: false,
        text: `${channelName}: no answer from the dashboard — the restart may still have happened; check the ${channelName} status above before trying again.`,
      };
    }

    const body = responseBody !== null && typeof responseBody === "object" ? responseBody : {};
    if (httpStatus === 200 && body.success === true) {
      return { succeeded: true, text: `${channelName} reconnected at ${localTimeText}.` };
    }

    const reason = isNonEmptyString(body.error) ? body.error : `unknown error (HTTP ${httpStatus})`;
    const detail = isNonEmptyString(body.detail) ? ` (${body.detail})` : "";
    const wait = isNumber(body.secondsRemaining) ? `; try again in ${Math.ceil(body.secondsRemaining)} s` : "";
    return { succeeded: false, text: `${channelName} not reconnected — ${reason}${detail}${wait}.` };
  }

  const DashboardFormat = {
    formatClock,
    formatAge,
    formatMegabits,
    formatBytes,
    megabitsToBytesPerSecond,
    bytesPerSecondToMegabits,
    readSnapshot,
    resolveDeliveryState,
    describeDelivery,
    buildPath,
    buildBar,
    buildActions,
    createSpeedSample,
    keepRecentSamples,
    buildSpeedGraph,
    parseSamples,
    advanceAlarm,
    describeUploadLimit,
    describeProbe,
    describeReconnectWarning,
    buildYoutubeReconnectConfirmText,
    describeYoutubeReconnectResult,
  };

  if (typeof window !== "undefined") {
    window.DashboardFormat = DashboardFormat;
  }

  if (typeof module !== "undefined" && module.exports) {
    module.exports = DashboardFormat;
  }
})();
