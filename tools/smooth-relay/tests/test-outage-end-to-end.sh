#!/bin/bash
# test-outage-end-to-end.sh -- a network outage shorter than the buffer must not reach YouTube.
#
# Real receiver, reader, wrapper and ffmpeg; a local RTMP listener stands in for YouTube. The upload
# is cut for OUTAGE_SECONDS while the channel is playing. Passes when the same ffmpeg process ran
# throughout, and the RTMP side received every frame and never waited for one. Timestamps alone cannot
# show a freeze, so arrival is also measured on the wall clock. Needs Linux, ffmpeg and
# python3. RECORDING_FILE replaces the generated video with a real MPEG-TS file of VIDEO_SECONDS
# that starts at a keyframe. Uses no service or production path. Runs for about two minutes.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
readonly VIDEO_SECONDS=90 OUTAGE_AT_SECONDS=45 OUTAGE_SECONDS="${OUTAGE_SECONDS:-30}"
readonly FRAMES_PER_SECOND=25
readonly SEGMENT_ID="20261227-080000-0a1b2c3d-00000000000000"

export SMOOTH_DELAY_SECONDS=40 SMOOTH_RESTART_MARGIN_SECONDS=2 RATE_BYTES_PER_HOUR=180000000
export INGEST_SESSION_DIR="$SCRATCH/sessions" READER_OFFSET_DIR="$SCRATCH/offsets" READER_STATE_DIR="$SCRATCH/states"
export INGEST_TCP_LISTEN_HOST=127.0.0.1 YOUTUBE_CHANNELS=lv
export YT_READER_PROBESIZE=20M YT_READER_ANALYZEDURATION=10M YT_READER_RW_TIMEOUT_US=15000000

cleanup() {
    local pids
    pids="$(jobs -p)"
    [ -z "$pids" ] || kill $pids 2>/dev/null || true
    rm -rf "${SCRATCH:?}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    tail -n 8 "$SCRATCH"/*.log >&2
    exit 1
}

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

upload() {
    python3 - "$SCRATCH/recording.ts" "$INGEST_TCP_LISTEN_PORT" "$SEGMENT_ID" \
        "$VIDEO_SECONDS" "$OUTAGE_AT_SECONDS" "$OUTAGE_SECONDS" <<'PYTHON'
import socket, sys, time

path, port, segment_id = sys.argv[1], int(sys.argv[2]), sys.argv[3]
video_seconds, outage_at, outage = map(int, sys.argv[4:])
data = open(path, "rb").read()
started = time.monotonic()


def recorded_bytes():
    return min(len(data), int(len(data) * (time.monotonic() - started) / video_seconds))


def connect(request):
    client = socket.create_connection(("127.0.0.1", port))
    client.sendall(f"{request}\n".encode())
    return client, client.makefile("rb").readline().decode().split()


def send_until(is_over):
    client, (_, offset) = connect(f"HELLO 1 {segment_id}")
    position = int(offset)
    while not is_over(position):
        end = recorded_bytes()
        client.sendall(data[position:end])
        position = end
        time.sleep(0.2)
    return client


dropped = send_until(lambda _: time.monotonic() - started >= outage_at)
time.sleep(outage)  # the old connection stays half open, as after a silent link loss
send_until(lambda position: position == len(data))
while connect(f"FINISH 1 {segment_id} {len(data)}")[1] != ["OK"]:
    time.sleep(0.5)
PYTHON
}

# measure_longest_freeze -- the longest time, in tenths of a second, without new video arriving.
measure_longest_freeze() {
    local size=0 last_size=0 still=0 longest=0
    while kill -0 "$YOUTUBE_PID" 2>/dev/null; do
        size="$(stat -c %s "$SCRATCH/youtube.flv" 2>/dev/null || echo 0)"
        still=$((size == last_size && size > 0 ? still + 1 : 0))
        longest=$((still > longest ? still : longest))
        last_size="$size"
        echo "$longest" > "$SCRATCH/freeze"
        sleep 0.1
    done
}

mkdir -p "$INGEST_SESSION_DIR" "$READER_OFFSET_DIR" "$READER_STATE_DIR"
INGEST_TCP_LISTEN_PORT="$(free_port)"
RTMP_PORT="$(free_port)"
export INGEST_TCP_LISTEN_PORT YT_RTMPS_URL_LV="rtmp://127.0.0.1:$RTMP_PORT/live/test"

if [ -n "${RECORDING_FILE:-}" ]; then
    cp "$RECORDING_FILE" "$SCRATCH/recording.ts"
else
    ffmpeg -loglevel error -f lavfi -i "testsrc=size=320x180:rate=$FRAMES_PER_SECOND" -f lavfi -i sine \
        -t "$VIDEO_SECONDS" -c:v libx264 -preset ultrafast -b:v 400k -g 50 -c:a aac -f mpegts "$SCRATCH/recording.ts"
fi
ffmpeg -loglevel error -listen 1 -i "$YT_RTMPS_URL_LV" -c copy -flush_packets 1 "$SCRATCH/youtube.flv" 2>"$SCRATCH/youtube.log" &
YOUTUBE_PID=$!
measure_longest_freeze &
python3 "$TEST_DIR/../smooth-receiver.py" 2>"$SCRATCH/receiver.log" &
"$TEST_DIR/../smooth-youtube-reader.sh" lv 2>"$SCRATCH/reader.log" &
READER_PID=$!
sleep 1
upload

code=0
wait "$READER_PID" || code=$?
[ "$code" -eq 75 ] || fail "the reader exited $code instead of finishing the segment in one run"
wait "$YOUTUBE_PID" || true

cmp "$SCRATCH/recording.ts" "$INGEST_SESSION_DIR/session-$SEGMENT_ID.ts" || fail "the stored file differs"
video_times() {
    ffprobe -v error -select_streams v -show_entries packet=dts_time -of csv=p=0 "$1" | tr -d ,
}
expected_frames="$(video_times "$SCRATCH/recording.ts" | grep -c .)"
video_times "$SCRATCH/youtube.flv" > "$SCRATCH/times"
frames="$(wc -l < "$SCRATCH/times")"
longest_gap="$(awk 'NR > 1 && $1 - last > gap { gap = $1 - last } { last = $1 } END { print gap + 0 }' "$SCRATCH/times")"
echo "frames=$frames of $expected_frames, longest gap between frames=${longest_gap}s, longest freeze=$(cat "$SCRATCH/freeze") tenths of a second, outage=${OUTAGE_SECONDS}s"
[ "$frames" -eq $expected_frames ] || fail "frames are missing"
awk -v gap="$longest_gap" 'BEGIN { exit !(gap <= 0.1) }' || fail "the output has a gap"
[ "$(cat "$SCRATCH/freeze")" -le 20 ] || fail "viewers would have seen a freeze"
echo "PASSED"
