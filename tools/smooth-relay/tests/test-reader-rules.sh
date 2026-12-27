#!/bin/bash
# test-reader-rules.sh -- which bytes the reader plays next. Drives the functions of smooth-reader.sh
# on small files: no ffmpeg, no service, safe anywhere, also in Git Bash.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT

export INGEST_SESSION_DIR="$SCRATCH/sessions"
export READER_OFFSET_DIR="$SCRATCH/offsets"
export READER_STATE_DIR="$SCRATCH/states"
export SMOOTH_DELAY_SECONDS=240
# shellcheck source=../smooth-reader.sh
source "$TEST_DIR/../smooth-reader.sh"

readonly FIRST="$INGEST_SESSION_DIR/session-20261227-080000-0a1b2c3d-00000000000000.ts"
readonly SECOND="$INGEST_SESSION_DIR/session-20261227-090000-0a1b2c3d-00000000000000.ts"
readonly THIRD="$INGEST_SESSION_DIR/session-20261227-090000-0a1b2c3d-00000000005000.ts"
RECEIVED_SECONDS=0

segment_seconds_from() {
    echo "$RECEIVED_SECONDS"
}

# Git Bash cannot sync a single file.
case "$(uname -s)" in
    MINGW* | MSYS*) sync() { :; } ;;
esac

fail() {
    echo "FAIL: ${FUNCNAME[-2]}: $*" >&2
    exit 1
}

reset() {
    rm -rf "${SCRATCH:?}"/*
    mkdir -p "$INGEST_SESSION_DIR" "$READER_OFFSET_DIR" "$READER_STATE_DIR"
    CHANNEL=lv
    OFFSET_FILE="$READER_OFFSET_DIR/lv.offset"
    STATE_FILE="$READER_STATE_DIR/lv.state"
    STARTS_FILE="$READER_STATE_DIR/lv.starts"
    RESTART_MARGIN_BYTES=10
    RECEIVED_SECONDS=0
    SEGMENT=""
    FED_OFFSET=0
    GATED_FROM=0
    load_position
}

write_segment() {
    head -c "$2" /dev/zero > "$1"
}

mark() {
    touch "${1%.ts}.$2"
}

# stop_growing <segment> -- the last byte arrived seven hours ago.
stop_growing() {
    touch -d "7 hours ago" "$1"
}

# restart_at <segment> <fed> <gated from> -- as if a new reader process found this position.
restart_at() {
    write_position "$OFFSET_FILE" "$@"
    load_position
}

# choose -- one round of wait_for_playable_segment.
choose() {
    skip_stopped_video
    advance_to_next_segment
}

expect_position() {
    [ "$SEGMENT $FED_OFFSET $GATED_FROM" = "$1 $2 $3" ] || fail "at $SEGMENT $FED_OFFSET $GATED_FROM, expected $1 $2 $3"
    [ "$(read_position "$OFFSET_FILE")" = "$1 $2 $3" ] || fail "saved position is $(read_position "$OFFSET_FILE")"
}

expect_playable_from() {
    segment_is_playable || fail "$SEGMENT should be playable"
    [ "$(start_offset)" = "$1" ] || fail "starts at $(start_offset), expected $1"
}

expect_waiting() {
    if segment_is_playable; then
        fail "$SEGMENT should wait"
    fi
}

test_gate_counts_received_video() {
    write_segment "$FIRST" 100
    choose
    RECEIVED_SECONDS=239
    expect_waiting
    RECEIVED_SECONDS=240
    expect_playable_from 0
}

test_gate_opens_when_the_recording_ended() {
    write_segment "$FIRST" 100
    choose
    expect_waiting
    mark "$FIRST" done
    expect_playable_from 0
}

# Skip bug 1: the gate followed the newest file and never played the one it had been waiting for.
test_new_segment_during_the_gate_does_not_skip_the_first() {
    write_segment "$FIRST" 100
    choose
    expect_waiting
    write_segment "$SECOND" 100
    choose
    expect_position "$FIRST" 0 0
    expect_playable_from 0
}

# Skip bug 2: an offset beyond the file size fell back to a cold start on the newest file.
test_offset_beyond_the_file_waits() {
    write_segment "$FIRST" 100
    restart_at "$FIRST" 200 0
    choose
    expect_position "$FIRST" 200 0
    expect_waiting
    write_segment "$FIRST" 195
    expect_playable_from 190
}

# Skip bug 3: a pipeline that died before the end of the old file still moved on to the next one.
test_failure_before_the_end_stays_on_the_segment() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 100
    restart_at "$FIRST" 70 0
    choose
    expect_position "$FIRST" 70 0
    expect_playable_from 60
}

test_failure_at_the_end_repeats_the_tail_until_it_is_played() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 100
    restart_at "$FIRST" 100 0
    choose
    expect_playable_from 90
    mark_segment_played "$OFFSET_FILE"
    load_position
    choose
    expect_position "$SECOND" 0 0
}

test_downtime_over_several_segments_skips_none() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 100
    write_segment "$THIRD" 100
    choose
    expect_position "$FIRST" 0 0
    restart_at "$FIRST" 100 100
    choose
    expect_position "$SECOND" 0 0
}

test_played_but_unfinished_segment_waits_for_more() {
    write_segment "$FIRST" 100
    restart_at "$FIRST" 100 100
    choose
    expect_position "$FIRST" 100 100
    expect_waiting
}

test_repeated_failures_do_not_creep_back() {
    write_segment "$FIRST" 100
    restart_at "$FIRST" 70 0
    FEED_POSITION=62
    save_progress
    expect_position "$FIRST" 70 0
    FEED_POSITION=75
    save_progress
    expect_position "$FIRST" 75 0
}

test_stop_skips_everything_received_and_start_fills_the_buffer_again() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 50
    restart_at "$FIRST" 30 0
    mark "$SECOND" stopped
    choose
    expect_position "$SECOND" 50 50
    expect_waiting
    write_segment "$SECOND" 80
    choose
    expect_position "$SECOND" 80 80
    rm "${SECOND%.ts}.stopped"
    write_segment "$SECOND" 200
    choose
    expect_waiting
    RECEIVED_SECONDS=240
    expect_playable_from 80
}

test_stop_of_an_older_segment_does_not_touch_a_later_one() {
    write_segment "$FIRST" 100
    mark "$FIRST" stopped
    write_segment "$SECOND" 100
    restart_at "$SECOND" 40 0
    choose
    expect_position "$SECOND" 40 0
}

test_lost_position_never_replays_a_finished_service() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 50
    mark "$SECOND" done
    echo garbage > "$OFFSET_FILE"
    load_position 2>/dev/null
    expect_position "$SECOND" 50 50
}

test_lost_position_still_plays_the_recording_that_is_arriving() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 50
    rm -f "$OFFSET_FILE"
    load_position 2>/dev/null
    expect_position "$SECOND" 0 0
}

# Both a segment that never got its FINISH and one whose tail was never played.
test_segments_of_an_earlier_service_are_not_played() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 100
    write_segment "$THIRD" 100
    stop_growing "$FIRST"
    stop_growing "$SECOND"
    restart_at "$FIRST" 70 0
    choose 2>"$SCRATCH/log"
    expect_position "$SECOND" 0 0
    grep -q "LOUD.*$FIRST" "$SCRATCH/log" || fail "skipping unplayed video must be logged"
    choose 2>/dev/null
    expect_position "$THIRD" 0 0
}

test_finished_segment_of_an_earlier_service_is_not_played() {
    write_segment "$FIRST" 100
    mark "$FIRST" done
    stop_growing "$FIRST"
    restart_at "$FIRST" 100 0
    choose 2>/dev/null
    expect_position "$FIRST" 100 100
    expect_waiting
}

test_unfinished_recording_of_an_earlier_service_waits_until_its_upload_resumes() {
    write_segment "$FIRST" 100
    stop_growing "$FIRST"
    restart_at "$FIRST" 70 0
    choose
    expect_position "$FIRST" 70 0
    expect_waiting
    touch "$FIRST"
    expect_playable_from 60
}

test_lost_position_does_not_play_an_abandoned_recording() {
    write_segment "$FIRST" 100
    stop_growing "$FIRST"
    rm -f "$OFFSET_FILE"
    load_position 2>/dev/null
    expect_position "$FIRST" 100 100
}

# expect_starts_at <offset...> -- where the next starts would begin when each one fails.
expect_starts_at() {
    local expected
    for expected in "$@"; do
        [ "$(next_start_offset)" = "$expected" ] || fail "start $(failed_starts) at $(next_start_offset), expected $expected"
        count_start
    done
}

test_repeated_failures_move_the_start_within_the_margin() {
    write_segment "$FIRST" 200
    restart_at "$FIRST" 100 0
    expect_starts_at 90 90 90 92 92 92 94 94 94 96 96 96 98 98 98 100 100 100 90
    FEED_POSITION=150
    save_progress
    expect_starts_at 140 140
}

test_repeated_failures_never_skip_unfed_video() {
    write_segment "$FIRST" 200
    restart_at "$FIRST" 0 0
    expect_starts_at 0 0 0 0 0 0 0 0
    rm "$STARTS_FILE"
    restart_at "$FIRST" 3 0
    expect_starts_at 0 0 0 2 2 2 3 3 3 3
}

test_tail_that_always_fails_does_not_block_the_next_segment() {
    write_segment "$FIRST" 100
    write_segment "$SECOND" 100
    restart_at "$FIRST" 100 0
    local start
    for start in $(seq 15); do
        choose
        expect_position "$FIRST" 100 0
        count_start
    done
    choose 2>"$SCRATCH/log"
    expect_position "$SECOND" 0 0
    grep -q "LOUD.*$FIRST" "$SCRATCH/log" || fail "giving up must be logged"
}

test_full_disk_does_not_stop_the_reader() {
    write_segment "$FIRST" 100
    restart_at "$FIRST" 10 0
    printf() { return 1; }
    FEED_POSITION=50
    save_progress 2>/dev/null
    unset -f printf
    [ "$FED_OFFSET" = 50 ] || fail "the reader must keep its position in memory"
    [ "$(read_position "$OFFSET_FILE")" = "$FIRST 10 0" ] || fail "the last saved position must survive, found: $(cat "$OFFSET_FILE")"
}

test_position_in_the_older_naming_scheme_counts_as_none() {
    write_segment "$FIRST" 100
    echo "$INGEST_SESSION_DIR/session-20261227-235959.123456789Z.ts 60" > "$OFFSET_FILE"
    load_position 2>/dev/null
    choose
    expect_position "$FIRST" 0 0
}

test_older_naming_scheme_is_left_behind() {
    local old_file="$INGEST_SESSION_DIR/session-20261220-100000.123456789Z.ts"
    write_segment "$old_file" 100
    echo "$old_file 60" > "$OFFSET_FILE"
    load_position
    choose
    expect_waiting
    write_segment "$FIRST" 100
    choose
    expect_position "$FIRST" 0 0
}

test_channel_state() {
    FEED_POSITION=50
    YOUTUBE_PROGRESS_AT=""
    FEED_STARTED_AT="$SECONDS"
    IS_RETRY=no
    [ "$(playing_state 100)" = waiting ] || fail "a first start must be waiting while ffmpeg connects"
    IS_RETRY=yes
    [ "$(playing_state 100)" = down ] || fail "a retry must not hide a dead channel"
    IS_RETRY=no
    FEED_STARTED_AT=$((SECONDS - 16))
    [ "$(playing_state 100)" = down ] || fail "unsent video without YouTube progress must be down"
    [ "$(playing_state 50)" = waiting ] || fail "an empty buffer must be waiting"
    YOUTUBE_PROGRESS_AT="$SECONDS"
    [ "$(playing_state 100)" = sending ] || fail "recent YouTube progress must be sending"
}

for test_name in $(compgen -A function test_); do
    reset
    "$test_name"
    echo "ok $test_name"
done
echo "PASSED"
