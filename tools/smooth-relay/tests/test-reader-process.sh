#!/bin/bash
# test-reader-process.sh -- the real wrapper and reader with a stand-in ffmpeg that writes what it is
# fed to a file. Needs Linux. Uses no service, port or production path.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
WRAPPER_PID=""
CASE_DIR=""

export SMOOTH_DELAY_SECONDS=0 SMOOTH_RESTART_MARGIN_SECONDS=10 RATE_BYTES_PER_HOUR=3600000
export YT_RTMPS_URL_LV=unused YT_READER_PROBESIZE=20M YT_READER_ANALYZEDURATION=10M YT_READER_RW_TIMEOUT_US=15000000
export PATH="$SCRATCH/bin:$PATH"

cleanup() {
    if [ -n "$WRAPPER_PID" ]; then
        pkill -P "$WRAPPER_PID" 2>/dev/null || true
        kill "$WRAPPER_PID" 2>/dev/null || true
    fi
    rm -rf "${SCRATCH:?}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

make_fake_ffmpeg() {
    mkdir -p "$SCRATCH/bin"
    cat > "$SCRATCH/bin/ffmpeg" <<'FAKE'
#!/bin/bash
if [ -e "$SINK_DIR/fail-once" ]; then
    rm "$SINK_DIR/fail-once"
    head -c 1000 > /dev/null
    exit 1
fi
cat > "$SINK_DIR/$$"
FAKE
    chmod +x "$SCRATCH/bin/ffmpeg"
}

# start_case <name> -- every case works in its own directory.
start_case() {
    CASE_DIR="$SCRATCH/$1"
    export INGEST_SESSION_DIR="$CASE_DIR/sessions" READER_OFFSET_DIR="$CASE_DIR/offsets"
    export READER_STATE_DIR="$CASE_DIR/states" SINK_DIR="$CASE_DIR/sinks"
    mkdir -p "$INGEST_SESSION_DIR" "$SINK_DIR"
    FIRST="$INGEST_SESSION_DIR/session-20261227-080000-0a1b2c3d-00000000000000.ts"
    SECOND="$INGEST_SESSION_DIR/session-20261227-090000-0a1b2c3d-00000000000000.ts"
    OFFSET_FILE="$READER_OFFSET_DIR/lv.offset"
    mkdir -p "$READER_OFFSET_DIR"
    echo "$INGEST_SESSION_DIR/session-20261226-080000-0a1b2c3d-00000000000000.ts 0 0" > "$OFFSET_FILE"
}

start_wrapper() {
    "$TEST_DIR/../smooth-youtube-reader.sh" lv 2>>"$CASE_DIR/log" &
    WRAPPER_PID=$!
}

# expect_exit <code>
expect_exit() {
    local code=0
    wait "$WRAPPER_PID" || code=$?
    WRAPPER_PID=""
    [ "$code" -eq "$1" ] || fail "wrapper exited $code, expected $1: $(tail -n 5 "$CASE_DIR/log")"
}

# expect_sinks <segment...> -- one ffmpeg per segment, each fed exactly that segment.
expect_sinks() {
    local segment sink matches
    [ "$(find "$SINK_DIR" -type f | wc -l)" -eq "$#" ] || fail "expected $# ffmpeg runs, found: $(ls "$SINK_DIR")"
    for segment in "$@"; do
        matches=0
        for sink in "$SINK_DIR"/*; do
            if cmp -s "$sink" "$segment"; then
                matches=$((matches + 1))
            fi
        done
        [ "$matches" -eq 1 ] || fail "$matches ffmpeg runs were fed exactly $segment"
    done
}

test_stall_keeps_the_same_ffmpeg_and_ends_after_done() {
    head -c 300000 /dev/urandom > "$FIRST"
    start_wrapper
    sleep 8
    kill -0 "$WRAPPER_PID" || fail "the reader ended while its segment was still open"
    [ "$(cat "$READER_STATE_DIR/lv.state")" = waiting ] || fail "an empty buffer must report waiting"
    head -c 200000 /dev/urandom >> "$FIRST"
    touch "${FIRST%.ts}.done"
    expect_exit 75
    expect_sinks "$FIRST"
    [ "$(cat "$OFFSET_FILE")" = "$FIRST 500000 500000" ] || fail "not marked as played: $(cat "$OFFSET_FILE")"
}

test_next_segment_gets_its_own_ffmpeg() {
    head -c 100000 /dev/urandom > "$FIRST"
    head -c 100000 /dev/urandom > "$SECOND"
    touch "${SECOND%.ts}.done"
    start_wrapper
    expect_exit 75
    start_wrapper
    expect_exit 75
    expect_sinks "$FIRST" "$SECOND"
}

test_failed_ffmpeg_loses_nothing() {
    head -c 5000 /dev/urandom > "$FIRST"
    touch "${FIRST%.ts}.done" "$SINK_DIR/fail-once"
    start_wrapper
    expect_exit 1
    start_wrapper
    expect_exit 75
    expect_sinks "$FIRST"
}

test_dead_ffmpeg_is_noticed_without_new_video() {
    head -c 5000 /dev/urandom > "$FIRST"
    touch "$SINK_DIR/fail-once"
    start_wrapper
    local started_at="$SECONDS"
    expect_exit 1
    [ $((SECONDS - started_at)) -le 6 ] || fail "noticed only after $((SECONDS - started_at)) s"
}

# A cut only takes bytes the PC sends again: the feed must neither start over nor lose its place.
test_file_cut_back_after_a_disk_error_continues_in_place() {
    head -c 300000 /dev/urandom > "$CASE_DIR/recording"
    head -c 200000 "$CASE_DIR/recording" > "$FIRST"
    start_wrapper
    sleep 4
    truncate -s 150000 "$FIRST"
    sleep 2
    tail -c +150001 "$CASE_DIR/recording" >> "$FIRST"
    touch "${FIRST%.ts}.done"
    expect_exit 75
    expect_sinks "$CASE_DIR/recording"
}

test_stop_ends_ffmpeg_within_seconds() {
    head -c 100000 /dev/urandom > "$FIRST"
    start_wrapper
    sleep 4
    local stopped_at="$SECONDS"
    touch "${FIRST%.ts}.stopped"
    expect_exit 75
    [ $((SECONDS - stopped_at)) -le 4 ] || fail "stop took $((SECONDS - stopped_at)) s"
    [ "$(cat "$OFFSET_FILE")" = "$FIRST 100000 100000" ] || fail "position after stop: $(cat "$OFFSET_FILE")"
}

make_fake_ffmpeg
for test_name in $(compgen -A function test_); do
    start_case "$test_name"
    "$test_name"
    echo "ok $test_name"
done
echo "PASSED"
