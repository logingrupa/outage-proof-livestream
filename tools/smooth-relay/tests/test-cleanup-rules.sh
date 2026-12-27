#!/bin/bash
# test-cleanup-rules.sh -- which segment files the cleanup job deletes. Runs the real smooth-cleanup.sh
# on small files with a replaced `df`. No service or production path, also in Git Bash.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT

readonly GIGABYTE=1000000000
export INGEST_SESSION_DIR="$SCRATCH/sessions" READER_OFFSET_DIR="$SCRATCH/offsets"
export YOUTUBE_CHANNELS="lv ru"
export RATE_BYTES_PER_HOUR=$((12 * GIGABYTE)) DISK_HEADROOM_MINUTES=60 DISK_EVICT_MARGIN_MINUTES=30 RETENTION_HOURS=24
export FREE_BYTES_FILE="$SCRATCH/free" PATH="$SCRATCH/bin:$PATH"

fail() {
    echo "FAIL: ${FUNCNAME[-2]}: $*" >&2
    exit 1
}

# Every segment that is gone has freed 6 GB.
make_fake_df() {
    mkdir -p "$SCRATCH/bin"
    cat > "$SCRATCH/bin/df" <<'FAKE'
#!/bin/bash
read -r free all < "$FREE_BYTES_FILE"
left="$(find "$INGEST_SESSION_DIR" -name '*.ts' | wc -l)"
echo Avail
echo $((free + (all - left) * 6000000000))
FAKE
    chmod +x "$SCRATCH/bin/df"
}

reset() {
    rm -rf "${INGEST_SESSION_DIR:?}" "${READER_OFFSET_DIR:?}"
    mkdir -p "$INGEST_SESSION_DIR" "$READER_OFFSET_DIR"
}

segment_path() {
    echo "$INGEST_SESSION_DIR/session-202612$1-080000-0a1b2c3d-00000000000000.ts"
}

# segment <day> <hours since the last byte>
segment() {
    touch -d "$2 hours ago" "$(segment_path "$1")"
}

# channel_at <channel> <day>
channel_at() {
    echo "$(segment_path "$2") 100 0" > "$READER_OFFSET_DIR/$1.offset"
}

# clean_with_free_gigabytes <gigabytes>
clean_with_free_gigabytes() {
    echo "$(($1 * GIGABYTE)) $(find "$INGEST_SESSION_DIR" -name '*.ts' | wc -l)" > "$FREE_BYTES_FILE"
    bash "$TEST_DIR/../smooth-cleanup.sh" 2>"$SCRATCH/log" || fail "cleanup failed: $(cat "$SCRATCH/log")"
}

# expect_left <day...>
expect_left() {
    local left
    left="$(find "$INGEST_SESSION_DIR" -name '*.ts' | sed -E 's/.*session-202612([0-9]{2}).*/\1/' | sort | xargs)"
    [ "$left" = "$*" ] || fail "left: '$left', expected: '$*'"
}

test_played_segments_go_after_the_retention_time() {
    segment 20 30
    segment 21 23
    segment 22 1
    touch "$(segment_path 20 | sed 's/ts$/done/')"
    channel_at lv 22
    channel_at ru 22
    clean_with_free_gigabytes 100
    expect_left 21 22
    [ -z "$(find "$INGEST_SESSION_DIR" -name '*1220*')" ] || fail "the marker of a deleted segment must go too"
}

test_low_disk_removes_played_segments_oldest_first_until_the_target() {
    segment 20 3
    segment 21 2
    segment 22 1
    segment 23 0
    channel_at lv 23
    channel_at ru 23
    clean_with_free_gigabytes 11
    expect_left 22 23
}

test_unplayed_segments_of_this_service_stay_even_on_a_full_disk() {
    segment 20 3
    segment 21 2
    segment 22 0
    channel_at lv 22
    channel_at ru 20
    clean_with_free_gigabytes 1
    expect_left 20 21 22
    grep -q LOUD "$SCRATCH/log" || fail "a disk that cannot be cleaned must be logged loudly"
}

test_dead_channel_does_not_keep_earlier_services() {
    segment 13 170
    segment 14 160
    segment 20 8
    segment 21 1
    channel_at lv 21
    channel_at ru 13
    clean_with_free_gigabytes 100
    expect_left 20 21
    clean_with_free_gigabytes 5
    expect_left 21
}

test_channel_without_a_position_keeps_this_service_only() {
    segment 13 170
    segment 20 2
    segment 21 0
    : > "$READER_OFFSET_DIR/ru.offset"
    channel_at lv 21
    clean_with_free_gigabytes 1
    expect_left 20 21
}

test_newest_segment_always_stays() {
    segment 13 170
    channel_at lv 13
    channel_at ru 13
    clean_with_free_gigabytes 1
    expect_left 13
}

test_one_channel_is_enough() {
    segment 20 2
    segment 21 0
    channel_at main 21
    YOUTUBE_CHANNELS=main clean_with_free_gigabytes 1
    expect_left 21
}

test_invalid_channel_list_deletes_nothing() {
    segment 20 30
    segment 21 0
    echo "0 2" > "$FREE_BYTES_FILE"
    if YOUTUBE_CHANNELS="lv LV" bash "$TEST_DIR/../smooth-cleanup.sh" 2>/dev/null; then
        fail "an invalid channel list must stop the cleanup"
    fi
    expect_left 20 21
}

make_fake_df
for test_name in $(compgen -A function test_); do
    reset
    ("$test_name")
    echo "ok $test_name"
done
echo "PASSED"
