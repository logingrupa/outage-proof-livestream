#!/bin/bash
# smooth-reader.sh <channel> -- feeds one segment to stdout for ffmpeg, then exits.
#
# Waits until a segment may be played, streams it to the end, and exits with SEGMENT_END_EXIT_CODE
# so that systemd starts a fresh ffmpeg for the next one. stdout carries video only.
#
# A restart after a failure starts SMOOTH_RESTART_MARGIN_SECONDS before the last fed byte, because
# bytes in the pipe, in ffmpeg and in its socket may never have reached YouTube. The start may fall
# inside a GOP or a TS packet: ffmpeg's demuxer resynchronises, and its stream copy drops video up
# to the first keyframe, so YouTube still receives a clean start.
#
# When starts from one position keep failing, the start moves forward in steps, up to the last fed
# byte and then back. That gets past a spot ffmpeg cannot start at or play, and never skips video that
# was not fed before.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./smooth-reader-lib.sh
source "$SCRIPT_DIR/smooth-reader-lib.sh"

readonly STATE_DIR="${READER_STATE_DIR:-/run/smooth-reader}"
readonly SENDING_WINDOW_SECONDS=5
# More than a TLS and RTMP handshake, so a rejected connection never counts as sending.
readonly YOUTUBE_PROGRESS_BYTES=65536
readonly CONNECT_SECONDS=15
readonly STARTS_PER_OFFSET=3
readonly RETRY_STEPS=5

CHANNEL=""
OFFSET_FILE=""
STATE_FILE=""
STARTS_FILE=""
RESTART_MARGIN_BYTES=0

SEGMENT=""
FED_OFFSET=0
GATED_FROM=0

FEED_PID=""
FEED_POSITION=0
FEED_STARTED_AT=0
PROGRESS_FILE=""
IS_RETRY=no

YOUTUBE_ACKED_BYTES=0
YOUTUBE_PROGRESS_AT=""

# --- position ---

load_position() {
    read -r SEGMENT FED_OFFSET GATED_FROM <<<"$(read_position "$OFFSET_FILE")" || true
    FED_OFFSET="${FED_OFFSET:-0}"
    GATED_FROM="${GATED_FROM:-0}"
    [ -n "$SEGMENT" ] || start_without_position
}

# start_without_position -- the position file is missing or unreadable. The oldest segment on disk
# may be last week's service, so only a recording that is still arriving is played.
start_without_position() {
    local newest size
    newest="$(newest_segment)"
    [ -n "$newest" ] || return 0
    size=0
    if segment_is_final "$newest" || segment_has_expired "$newest"; then
        size="$(segment_size "$newest")"
    fi
    log "LOUD: channel=$CHANNEL has no playback position, starting at $newest from $size"
    set_position "$newest" "$size" "$size"
}

# set_position <segment> <fed> <gated from> -- a full disk must not stop a channel that has video
# buffered, so a failed write is logged and the next change tries again.
set_position() {
    [ "$1 $2 $3" != "$SEGMENT $FED_OFFSET $GATED_FROM" ] || return 0
    SEGMENT="$1"
    FED_OFFSET="$2"
    GATED_FROM="$3"
    write_position "$OFFSET_FILE" "$SEGMENT" "$FED_OFFSET" "$GATED_FROM" ||
        log "LOUD: channel=$CHANNEL cannot save its position $FED_OFFSET in $SEGMENT"
}

# start_offset -- a margin before the last fed byte, but never before the gate.
start_offset() {
    local offset=$((FED_OFFSET - RESTART_MARGIN_BYTES))
    if [ "$offset" -lt "$GATED_FROM" ]; then
        offset="$GATED_FROM"
    fi
    echo "$offset"
}

# --- repeated failures ---

# failed_starts -- how many starts in a row began here without the position moving on.
failed_starts() {
    local segment="" offset="" count=""
    if [ -f "$STARTS_FILE" ]; then
        read -r segment offset count < "$STARTS_FILE" || true
    fi
    if [ "$segment $offset" = "$SEGMENT $(start_offset)" ] && [[ "$count" =~ ^[0-9]+$ ]]; then
        echo "$count"
        return 0
    fi
    echo 0
}

count_start() {
    printf '%s %s %s\n' "$SEGMENT" "$(start_offset)" "$(($(failed_starts) + 1))" > "$STARTS_FILE.tmp"
    mv -f "$STARTS_FILE.tmp" "$STARTS_FILE"
}

next_start_offset() {
    local step=$(($(failed_starts) / STARTS_PER_OFFSET % (RETRY_STEPS + 1)))
    local offset=$(($(start_offset) + step * RESTART_MARGIN_BYTES / RETRY_STEPS))
    if [ "$offset" -gt "$FED_OFFSET" ]; then
        offset="$FED_OFFSET"
    fi
    echo "$offset"
}

# --- state file for the receiver's ACK line ---

publish_state() {
    printf '%s\n' "$1" > "$STATE_FILE.tmp"
    mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

# find_ffmpeg -- the process id of this channel's ffmpeg, the reader's sibling in the wrapper's
# pipeline. Fails when it is gone.
find_ffmpeg() {
    pgrep -P "$PPID" -x ffmpeg
}

# youtube_acked_bytes -- bytes YouTube's TCP stack has acknowledged to this channel's ffmpeg.
youtube_acked_bytes() {
    ss -Htinp state established 2>/dev/null | awk -v owner="pid=$(find_ffmpeg)," '
        is_owner && match($0, /bytes_acked:[0-9]+/) { bytes = substr($0, RSTART + 12, RLENGTH - 12) }
        { is_owner = index($0, owner) > 0 }
        END { print bytes + 0 }' || true
}

update_youtube_progress() {
    local acked_bytes
    acked_bytes="$(youtube_acked_bytes)"
    [ "$((acked_bytes - YOUTUBE_ACKED_BYTES))" -ge "$YOUTUBE_PROGRESS_BYTES" ] || return 0
    YOUTUBE_ACKED_BYTES="$acked_bytes"
    YOUTUBE_PROGRESS_AT="$SECONDS"
}

# playing_state <segment size>
playing_state() {
    if [ -n "$YOUTUBE_PROGRESS_AT" ] && [ "$((SECONDS - YOUTUBE_PROGRESS_AT))" -le "$SENDING_WINDOW_SECONDS" ]; then
        echo sending
        return 0
    fi
    # ffmpeg is still connecting. Not on a retry: that would hide a channel that never connects.
    if [ "$IS_RETRY" = no ] && [ "$((SECONDS - FEED_STARTED_AT))" -lt "$CONNECT_SECONDS" ]; then
        echo waiting
        return 0
    fi
    if [ "$FEED_POSITION" -ge "$1" ]; then
        echo waiting
        return 0
    fi
    echo down
}

# --- choosing what to play ---

# skip_stopped_video -- "Stop now": everything received up to the stop counts as played.
skip_stopped_video() {
    local stopped size
    stopped="$(stopped_segment_from "$SEGMENT")"
    [ -n "$stopped" ] || return 0
    size="$(segment_size "$stopped")"
    set_position "$stopped" "$size" "$size"
}

has_unplayed_video() {
    [ "$(segment_size "$SEGMENT")" -gt "$(start_offset)" ]
}

# give_up_reason -- why the rest of a final segment is not worth playing, or nothing.
give_up_reason() {
    if segment_has_expired "$SEGMENT"; then
        echo "it belongs to an earlier service"
        return 0
    fi
    # Everything was fed at least once and only the repeated tail keeps failing.
    if [ "$FED_OFFSET" -ge "$(segment_size "$SEGMENT")" ] && [ "$(failed_starts)" -ge $((STARTS_PER_OFFSET * RETRY_STEPS)) ]; then
        echo "its last seconds failed $(failed_starts) times"
    fi
}

give_up_on_unplayable_video() {
    local reason size
    has_unplayed_video || return 0
    reason="$(give_up_reason)"
    [ -n "$reason" ] || return 0
    size="$(segment_size "$SEGMENT")"
    log "LOUD: channel=$CHANNEL counts $SEGMENT as played from $(start_offset) to $size: $reason"
    set_position "$SEGMENT" "$size" "$size"
}

advance_to_next_segment() {
    local next
    if is_segment "$SEGMENT"; then
        # Final first: a size read before that check could miss the last bytes.
        segment_is_final "$SEGMENT" || return 0
        give_up_on_unplayable_video
        ! has_unplayed_video || return 0
    fi
    next="$(next_segment_after "$SEGMENT")"
    [ -n "$next" ] || return 0
    log "channel=$CHANNEL next segment: $next (after: ${SEGMENT:-none})"
    set_position "$next" 0 0
}

# segment_is_playable -- data is available and the safety buffer has been filled once. An offset
# beyond the file size (VPS crash before fsync) waits here until the PC has sent the bytes again.
segment_is_playable() {
    is_segment "$SEGMENT" || return 1
    [ ! -e "${SEGMENT%.ts}.stopped" ] || return 1
    has_unplayed_video || return 1
    # An unfinished recording of an earlier service. A resumed upload makes it current again.
    ! segment_has_expired "$SEGMENT" || return 1
    [ "$FED_OFFSET" -eq "$GATED_FROM" ] || return 0
    segment_is_final "$SEGMENT" && return 0
    [ "$(segment_seconds_from "$SEGMENT" "$GATED_FROM")" -ge "$SMOOTH_DELAY_SECONDS" ]
}

wait_for_playable_segment() {
    while :; do
        skip_stopped_video
        advance_to_next_segment
        if segment_is_playable; then
            return 0
        fi
        publish_state waiting
        sleep 1
    done
}

# --- playing it ---

start_feed() {
    local failures
    failures="$(failed_starts)"
    if [ "$failures" -gt 0 ]; then
        IS_RETRY=yes
    fi
    FEED_POSITION="$(next_start_offset)"
    count_start
    FEED_STARTED_AT="$SECONDS"
    PROGRESS_FILE="$STATE_DIR/$CHANNEL.fed"
    python3 -I -S "$SCRIPT_DIR/smooth-segment-feed.py" "$SEGMENT" "$FEED_POSITION" 2>"$PROGRESS_FILE" &
    FEED_PID=$!
    log "channel=$CHANNEL playing $SEGMENT from $FEED_POSITION (fed before: $FED_OFFSET, failed starts: $failures)"
}

stop_feed() {
    [ -n "$FEED_PID" ] || return 0
    kill "$FEED_PID" 2>/dev/null || true
    wait "$FEED_PID" 2>/dev/null || true
    rm -f "$PROGRESS_FILE"
    FEED_PID=""
}

update_feed_position() {
    local position
    position="$(tail -n 1 "$PROGRESS_FILE")"
    [[ "$position" =~ ^[0-9]+$ ]] || return 0
    FEED_POSITION="$position"
}

save_progress() {
    [ "$FEED_POSITION" -gt "$FED_OFFSET" ] || return 0
    set_position "$SEGMENT" "$FEED_POSITION" "$GATED_FROM"
}

end_segment() {
    log "channel=$CHANNEL $1: $SEGMENT at $FEED_POSITION"
    stop_feed
    exit "$SEGMENT_END_EXIT_CODE"
}

follow_segment() {
    local is_final size
    # The feed alone is not enough: it notices a dead ffmpeg only on its next write, which never
    # comes while no new video arrives.
    while kill -0 "$FEED_PID" 2>/dev/null && find_ffmpeg >/dev/null; do
        if [ -n "$(stopped_segment_from "$SEGMENT")" ]; then
            skip_stopped_video
            end_segment "stopped by the operator"
        fi
        # Final first: only then is the size read below the last one.
        is_final=no
        if segment_is_final "$SEGMENT"; then
            is_final=yes
        fi
        update_feed_position
        size="$(segment_size "$SEGMENT")"
        save_progress
        if [ "$is_final" = yes ] && [ "$FEED_POSITION" -ge "$size" ]; then
            end_segment "everything fed"
        fi
        update_youtube_progress
        publish_state "$(playing_state "$size")"
        sleep 1
    done
    log "LOUD: channel=$CHANNEL ffmpeg or the feed went away while playing $SEGMENT at $FEED_POSITION: $(tail -n 1 "$PROGRESS_FILE")"
    exit 1
}

main() {
    CHANNEL="${1:?channel name required, one of YOUTUBE_CHANNELS}"
    : "${SMOOTH_DELAY_SECONDS:?must be set (EnvironmentFile)}"
    : "${SMOOTH_RESTART_MARGIN_SECONDS:?must be set (EnvironmentFile)}"
    : "${RATE_BYTES_PER_HOUR:?must be set (EnvironmentFile)}"
    : "${READER_OFFSET_DIR:?must be set (EnvironmentFile)}"
    : "${INGEST_SESSION_DIR:?must be set (EnvironmentFile)}"
    OFFSET_FILE="$READER_OFFSET_DIR/$CHANNEL.offset"
    STATE_FILE="$STATE_DIR/$CHANNEL.state"
    STARTS_FILE="$STATE_DIR/$CHANNEL.starts"
    RESTART_MARGIN_BYTES=$((RATE_BYTES_PER_HOUR / 3600 * SMOOTH_RESTART_MARGIN_SECONDS))
    mkdir -p "$READER_OFFSET_DIR" "$STATE_DIR"

    trap stop_feed EXIT
    trap 'exit 143' TERM INT

    load_position
    wait_for_playable_segment
    start_feed
    follow_segment
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
