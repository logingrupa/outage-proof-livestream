#!/bin/bash
# smooth-youtube-reader.sh -- Stage-2 per-channel YouTube delivery wrapper
# (Phase 11, READ-01). Wires the reader core
# (smooth-reader.sh, D-02 raw-mpegts-only stdout contract) into a realtime
# ffmpeg RTMPS push. One wrapper, one pipeline (D-06): either side dying
# collapses the whole thing -> systemd sees this process end -> Restart=always
# restarts the whole unit -> the reader resumes a fixed margin before its last
# fed byte. No internal ffmpeg-respawn logic is
# added here -- that would defeat D-06's whole-unit-restart design and let
# the reader and ffmpeg drift out of sync with each other.
#
# Per-channel config resolution (D-02): the channel name arrives as argv[1]
# (the systemd template unit's `%i`), uppercased, and used to build the var
# name YT_RTMPS_URL_<CHANNEL_UPPER> -- one shared env file
# (/etc/smooth-relay/env) holds every channel's URL, resolved here via bash
# indirect expansion (`${!url_var}`) rather than two near-duplicate scripts.
#
# D-04 fail-fast: an empty/unset URL var is the EXPECTED pre-Phase-14 state
# (secrets land in Phase 14/DEP-02, never in this repo) -- this must never
# become a silent wait-loop. A loud stderr line naming the missing var, then
# a clean `exit 1`, so Restart=always retries and self-heals the instant
# Phase 14 writes the real value; it never spins hot inside this process.
#
# D-07/Pitfall 4: the input here is a clean local pipe from the Phase 10
# reader (already validated its own byte stream), NOT a lossy SRT/UDP input
# -- so this deliberately does NOT carry forward any of the INPUT-side
# loss-tolerance/error-ignoring demux flags or the oversized probe/analyze
# windows tuned for smooth-ingest.service/srt-relay.service's own lossy
# network demux. Only OUTPUT-side lessons are carried forward from
# srt-relay.service/srt-youtube-lv.service: -hide_banner -loglevel warning,
# -c copy -f flv, one clean muxer per channel (a stream-duplication utility
# would corrupt the HEVC flv codec tag, so none is used), native PTS/DTS.
#
# D-09: -rw_timeout is placed OUTPUT-scoped (after -f flv, before the URL)
# so it bounds the RTMPS write side, not the pipe:0 read side.
#
# Security (T-11-01, V6): the resolved RTMPS URL value must never appear in
# a log or echo line -- it embeds the live stream key. Only the channel name
# and non-secret tuning values are ever logged.
#
# Segment end: the reader exits with SEGMENT_END_EXIT_CODE once it has fed the
# whole segment. Only when ffmpeg then also ends cleanly has YouTube received
# all of it, so only then is the segment marked as played. Anything else leaves
# the position as it is, and the restarted reader repeats the last seconds.
# Restart=always starts the next segment with a fresh ffmpeg and RTMPS session;
# a second segment inside one ffmpeg caused robotic audio on 2026-09-06.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_TAG="smooth-youtube-reader"
# shellcheck source=./smooth-reader-lib.sh
source "$SCRIPT_DIR/smooth-reader-lib.sh"

CHANNEL="${1:?channel name required, one of YOUTUBE_CHANNELS}"
CHANNEL_UPPER="${CHANNEL^^}"
url_var="YT_RTMPS_URL_${CHANNEL_UPPER}"
YT_RTMPS_URL="${!url_var:-}"

# D-04: fail fast and loud, never a silent wait-loop. Restart=always retries;
# the unit self-heals the moment Phase 14 writes the real secret value.
if [ -z "$YT_RTMPS_URL" ]; then
    log "LOUD: ${url_var} is empty/unset -- channel=${CHANNEL} cannot start (expected pre-Phase-14 state, D-04). Restart=always will retry."
    exit 1
fi

: "${READER_OFFSET_DIR:?must be set (EnvironmentFile)}"
: "${YT_READER_PROBESIZE:?must be set (EnvironmentFile)}"
: "${YT_READER_ANALYZEDURATION:?must be set (EnvironmentFile)}"
: "${YT_READER_RW_TIMEOUT_US:?must be set (EnvironmentFile)}"

log "starting: channel=${CHANNEL} probesize=${YT_READER_PROBESIZE} analyzeduration=${YT_READER_ANALYZEDURATION} rw_timeout=${YT_READER_RW_TIMEOUT_US}"

# Both sides stay direct children of this shell: the reader and the dashboard probe find ffmpeg
# through their parent process id. The probe options belong to the input, so they stand before -i:
# behind it ffmpeg ignores them, and its 5 MB default can end before the first keyframe.
set +e
"$SCRIPT_DIR/smooth-reader.sh" "$CHANNEL" | \
    ffmpeg -hide_banner -loglevel warning \
        -probesize "$YT_READER_PROBESIZE" \
        -analyzeduration "$YT_READER_ANALYZEDURATION" \
        -re -i pipe:0 \
        -c copy -f flv \
        -rw_timeout "$YT_READER_RW_TIMEOUT_US" \
        "$YT_RTMPS_URL"
exit_codes=("${PIPESTATUS[@]}")
set -e

log "channel=${CHANNEL} ended: reader=${exit_codes[0]} ffmpeg=${exit_codes[1]}"
[ "${exit_codes[0]}" -eq "$SEGMENT_END_EXIT_CODE" ] || exit 1
[ "${exit_codes[1]}" -eq 0 ] || exit 1
mark_segment_played "$READER_OFFSET_DIR/$CHANNEL.offset"
exit "$SEGMENT_END_EXIT_CODE"
