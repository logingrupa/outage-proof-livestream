#!/bin/bash
# test-reader-probe.sh -- the channel starts from any position, also just after a keyframe, where the
# next one is more than ffmpeg's default 5 MB of probing away. Real wrapper, reader and ffmpeg, with a
# local RTMP listener as YouTube. Needs Linux, ffmpeg and python3. Uses no service or production path.
# Runs for about half a minute.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
readonly SEGMENT="$SCRATCH/sessions/session-20261227-080000-0a1b2c3d-00000000000000.ts"

cleanup() {
    local pids
    pids="$(jobs -p)"
    [ -z "$pids" ] || kill $pids 2>/dev/null || true
    rm -rf "${SCRATCH:?}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    tail -n 12 "$SCRATCH"/*.log >&2
    exit 1
}

template_value() {
    sed -n "s/^$1=//p" "$TEST_DIR/../env.template"
}

mkdir -p "$SCRATCH/sessions" "$SCRATCH/offsets"
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
YT_READER_PROBESIZE="$(template_value YT_READER_PROBESIZE)"
YT_READER_ANALYZEDURATION="$(template_value YT_READER_ANALYZEDURATION)"
YT_READER_RW_TIMEOUT_US="$(template_value YT_READER_RW_TIMEOUT_US)"
export YT_READER_PROBESIZE YT_READER_ANALYZEDURATION YT_READER_RW_TIMEOUT_US
export INGEST_SESSION_DIR="$SCRATCH/sessions" READER_OFFSET_DIR="$SCRATCH/offsets" READER_STATE_DIR="$SCRATCH/states"
export SMOOTH_DELAY_SECONDS=0 SMOOTH_RESTART_MARGIN_SECONDS=10 RATE_BYTES_PER_HOUR=11700000000
export YT_RTMPS_URL_LV="rtmp://127.0.0.1:$port/live/test"

# 26 Mbit/s, padded where the picture needs less, and a keyframe every 2 s (6.5 MB).
ffmpeg -loglevel error -f lavfi -i testsrc=size=640x360:rate=25 -f lavfi -i sine -t 12 \
    -c:v libx264 -preset ultrafast -g 50 -keyint_min 50 -b:v 26M -minrate 26M -maxrate 26M -bufsize 26M \
    -x264-params nal-hrd=cbr -c:a aac -f mpegts "$SEGMENT"
touch "${SEGMENT%.ts}.done"
keyframe_position="$(ffprobe -v error -select_streams v -show_entries packet=pos,flags -of csv=p=0 "$SEGMENT" |
    awk -F, '/K/ { count++ } count == 2 && !found { found = $1 } END { print found }')"
start=$((keyframe_position + 188 * 50))
echo "$SEGMENT $start $start" > "$SCRATCH/offsets/lv.offset"

ffmpeg -loglevel error -listen 1 -i "$YT_RTMPS_URL_LV" -c copy "$SCRATCH/youtube.flv" 2>"$SCRATCH/youtube.log" &
sleep 1
code=0
timeout 60 "$TEST_DIR/../smooth-youtube-reader.sh" lv 2>"$SCRATCH/reader.log" || code=$?
[ "$code" -eq 75 ] || fail "the channel exited $code when started at $start of $(stat -c %s "$SEGMENT")"
echo "PASSED"
