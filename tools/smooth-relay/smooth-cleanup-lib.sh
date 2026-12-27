#!/bin/bash
# smooth-cleanup-lib.sh -- decides which segment files may be deleted, and deletes them.
#
# A segment may go when every configured channel has moved on to a later one, or when it has not grown for
# SEGMENT_EXPIRY_SECONDS: the readers count such a segment as played, so a dead channel must not keep
# it until the disk is full. The newest segment always stays.
#
# Order is the file name, as everywhere in this stack. Reader positions are only read, never written.
set -euo pipefail

CLEANUP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CLEANUP_LIB_DIR
LOG_TAG="smooth-cleanup"
# shellcheck source=./smooth-reader-lib.sh
source "$CLEANUP_LIB_DIR/smooth-reader-lib.sh"

# position_segment <offset file> -- the segment the channel is at, or nothing.
position_segment() {
    local path rest
    read -r path rest <<<"$(read_position "$1")"
    echo "$path"
}

# session_drained_by_channel <candidate> <segment the channel is at>
session_drained_by_channel() {
    [ -n "$2" ] || return 1
    [[ "${1##*/}" < "${2##*/}" ]]
}

# session_drained_by_all <candidate> <offset_dir> <channel...> -- a channel without a position proves
# nothing.
session_drained_by_all() {
    local candidate="$1"
    local offset_dir="$2"
    shift 2
    local channel
    for channel in "$@"; do
        session_drained_by_channel "$candidate" "$(position_segment "$offset_dir/$channel.offset")" || return 1
    done
}

newest_on_disk_session() {
    local file newest=""
    for file in "$1"/session-*.ts; do
        [ -e "$file" ] || continue
        newest="$file"
    done
    echo "$newest"
}

# session_is_current <candidate> <offset_dir> -- some channel, maybe a removed one, is at it.
session_is_current() {
    local offset_file
    for offset_file in "$2"/*.offset; do
        [ -e "$offset_file" ] || continue
        [ "$1" != "$(position_segment "$offset_file")" ] || return 0
    done
    return 1
}

# list_removable_sessions <session_dir> <offset_dir> <channel...> -- oldest first.
list_removable_sessions() {
    local session_dir="$1"
    local offset_dir="$2"
    shift 2
    local file newest
    newest="$(newest_on_disk_session "$session_dir")"
    for file in "$session_dir"/session-*.ts; do
        [ -e "$file" ] && [ "$file" != "$newest" ] || continue
        if segment_has_expired "$file"; then
            echo "$file"
            continue
        fi
        session_drained_by_all "$file" "$offset_dir" "$@" || continue
        ! session_is_current "$file" "$offset_dir" || continue
        echo "$file"
    done
}

# list_sessions_eligible_for_age_deletion <now_epoch> [removable session...]
list_sessions_eligible_for_age_deletion() {
    local now_epoch="$1"
    shift
    local candidate
    for candidate in "$@"; do
        [ "$(session_age_seconds "$candidate" "$now_epoch")" -ge $((RETENTION_HOURS * 3600)) ] || continue
        echo "$candidate"
    done
}

# delete_session <session_path> -- markers first: a crash in between must not leave a marker behind
# that no later tick would find.
delete_session() {
    rm -f "${1%.ts}.done" "${1%.ts}.stopped" "$1"
}

threshold_bytes() {
    echo $((RATE_BYTES_PER_HOUR * DISK_HEADROOM_MINUTES / 60))
}

margin_bytes() {
    echo $((RATE_BYTES_PER_HOUR * DISK_EVICT_MARGIN_MINUTES / 60))
}

free_bytes() {
    df --output=avail -B1 "$1" | tail -n 1 | tr -d ' '
}

# evict_until_target <session_dir> [removable session, oldest first...] -- frees extra space beyond the
# threshold so that eviction does not fire again on every tick. Never touches unplayed video of
# this service: a full disk only makes the receiver stop acknowledging, and the PC keeps the bytes.
evict_until_target() {
    local session_dir="$1"
    shift
    local target=$(($(threshold_bytes) + $(margin_bytes)))
    local candidate
    for candidate in "$@"; do
        [ "$(free_bytes "$session_dir")" -lt "$target" ] || return 0
        log "low disk: removing segment $candidate"
        delete_session "$candidate"
    done
    [ "$(free_bytes "$session_dir")" -lt "$target" ] || return 0
    log "LOUD: low disk and no segment left that may be removed, target=$target free bytes"
}
