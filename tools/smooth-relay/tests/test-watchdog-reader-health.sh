#!/bin/bash
# test-watchdog-reader-health.sh -- the two counters the dashboard probe reads once a minute: ffmpeg
# timestamp discontinuities and new recordings within the service. Sources the real script and replaces
# the journal, so it needs no service, also in Git Bash.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT

export WATCHDOG_STATE_DIR="$SCRATCH/state" INGEST_SESSION_DIR="$SCRATCH/sessions" EXPECTED_SERVICE_HOURS=4
# shellcheck source=../smooth-watchdog-ingest.sh
source "$TEST_DIR/../smooth-watchdog-ingest.sh"

read_reader_journal_lines() {
    cat "$SCRATCH/journal"
}

fail() {
    echo "FAIL: ${FUNCNAME[-2]}: $*" >&2
    exit 1
}

# recording <number> <age> -- a segment file last written that long ago.
recording() {
    touch -d "$2" "$INGEST_SESSION_DIR/session-20260906-0$10000-0a1b2c3d-00000000000000.ts"
}

expect_health() {
    check_reader_health 2>"$SCRATCH/log"
    [ "$(cat "$READER_HEALTH_FILE")" = "$(printf 'discontinuities=%s\nrotations=%s' "$1" "$2")" ] ||
        fail "found $(xargs < "$READER_HEALTH_FILE"), expected $1 and $2"
}

test_quiet_service() {
    echo 'smooth-youtube@main[1]: starting: channel=main' > "$SCRATCH/journal"
    recording 1 now
    expect_health 0 0
    ! grep -q LOUD "$SCRATCH/log" || fail "a normal service must not be logged loudly"
}

test_discontinuities_and_new_recordings_are_counted_and_logged() {
    printf '%s\n' '[mpegts] timestamp discontinuity for stream 0' 'something else' '[flv] DTS Discontinuity in stream 1' > "$SCRATCH/journal"
    recording 1 "2 hours ago"
    recording 2 "1 hour ago"
    recording 3 now
    expect_health 2 2
    grep -q 'READER-DISCONTINUITY count=2' "$SCRATCH/log" || fail "discontinuities must be logged"
    grep -q 'MID-SERVICE-ROTATION files=3 rotations=2' "$SCRATCH/log" || fail "new recordings must be logged"
}

test_recordings_of_an_earlier_service_do_not_count() {
    recording 1 "30 hours ago"
    recording 2 now
    expect_health 0 0
}

test_missing_session_directory_counts_as_none() {
    rmdir "$INGEST_SESSION_DIR"
    expect_health 0 0
}

for test_name in $(compgen -A function test_); do
    rm -rf "${INGEST_SESSION_DIR:?}"
    mkdir -p "$INGEST_SESSION_DIR"
    : > "$SCRATCH/journal"
    "$test_name"
    echo "ok $test_name"
done
echo "PASSED"
