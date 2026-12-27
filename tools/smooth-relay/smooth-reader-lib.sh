#!/bin/bash
# smooth-reader-lib.sh -- segment files and playback position, shared by the reader, the YouTube
# wrapper and the cleanup job. Functions only. File names and markers: smooth-receiver.py.
#
# Playback position (<channel>.offset), one line: <segment path> <fed bytes> <gated from>
#   fed bytes   furthest byte handed to ffmpeg; never moves back, also not during a repeat
#   gated from  byte the safety buffer was (or must be) filled from
# fed == gated from: nothing played since the gate, so a restart gates again.
# fed >  gated from: playing, so a restart resumes a margin before the fed byte.
set -euo pipefail

# Segments are ordered by name, so comparisons must not depend on the locale.
export LC_ALL=C

readonly SEGMENT_NAME_PATTERN='^session-[0-9]{8}-[0-9]{6}-[0-9a-f]{8}-[0-9]{14}\.ts$'

# EX_TEMPFAIL. The reader ended on purpose and wants a fresh ffmpeg: a second segment inside one
# ffmpeg caused the robotic YouTube audio of 2026-09-06.
readonly SEGMENT_END_EXIT_CODE=75

# A segment that has not grown for this long belongs to an earlier service.
readonly SEGMENT_EXPIRY_SECONDS=$((6 * 3600))

log() {
    echo "[${LOG_TAG:-smooth-reader}] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >&2
}

# split_channels <names> -- the configured channels, one per line. Fails loudly on anything but one to
# four different valid names.
split_channels() {
    local -a channels
    local channel
    read -r -a channels <<<"$1"
    for channel in "${channels[@]}"; do
        if ! [[ "$channel" =~ ^[a-z0-9]{1,12}$ ]]; then
            log "LOUD: YOUTUBE_CHANNELS: '$channel' is not a name of up to 12 characters of a-z and 0-9"
            return 1
        fi
    done
    if [ "${#channels[@]}" -lt 1 ] || [ "${#channels[@]}" -gt 4 ] ||
        [ "$(printf '%s\n' "${channels[@]}" | sort -u | wc -l)" -ne "${#channels[@]}" ]; then
        log "LOUD: YOUTUBE_CHANNELS needs one to four different names, found '$1'"
        return 1
    fi
    printf '%s\n' "${channels[@]}"
}

# --- segments ---

has_segment_name() {
    [[ "${1##*/}" =~ $SEGMENT_NAME_PATTERN ]]
}

is_segment() {
    has_segment_name "$1" && [ -e "$1" ]
}

# next_segment_after <path> -- the next segment by name; the oldest one for an empty path.
next_segment_after() {
    local current_name="${1##*/}"
    local file
    for file in "$INGEST_SESSION_DIR"/session-*.ts; do
        is_segment "$file" || continue
        [[ "${file##*/}" > "$current_name" ]] || continue
        echo "$file"
        return 0
    done
}

newest_segment() {
    local file newest=""
    for file in "$INGEST_SESSION_DIR"/session-*.ts; do
        is_segment "$file" || continue
        newest="$file"
    done
    echo "$newest"
}

segment_size() {
    stat -c %s "$1" 2>/dev/null || echo 0
}

# segment_is_final <path> -- no more bytes can arrive. The receiver refuses uploads for every
# segment but the newest, so a successor is as final as FINISH. Without that rule, a recording that
# never got its FINISH (PC power cut, Skip to live) would block the channel for good.
segment_is_final() {
    [ -e "${1%.ts}.done" ] || [ -n "$(next_segment_after "$1")" ]
}

# session_age_seconds <session_path> <now_epoch> -- since the last byte was written.
session_age_seconds() {
    local modified
    modified="$(stat -c %Y "$1" 2>/dev/null)" || modified="$2"
    echo $(($2 - modified))
}

segment_has_expired() {
    [ "$(session_age_seconds "$1" "$(date +%s)")" -gt "$SEGMENT_EXPIRY_SECONDS" ]
}

# stopped_segment_from <path> -- the newest stopped segment that is not older than <path>.
# A stop also covers everything before it that is still waiting to be played.
stopped_segment_from() {
    local current_name="${1##*/}"
    local file stopped=""
    for file in "$INGEST_SESSION_DIR"/session-*.ts; do
        is_segment "$file" || continue
        [[ "${file##*/}" < "$current_name" ]] && continue
        if [ -e "${file%.ts}.stopped" ]; then
            stopped="$file"
        fi
    done
    echo "$stopped"
}

# segment_seconds_from <path> <offset> -- seconds of video received behind <offset>.
segment_seconds_from() {
    python3 -I -S "$READER_LIB_DIR/smooth-video-duration.py" "$1" "$2" || echo 0
}

# --- playback position ---

# read_position <offset file> -- "<path> <fed> <gated from>", or nothing when there is none. A
# position in the older naming scheme counts as none: it could sort after every new segment.
read_position() {
    local path="" fed="" gated_from=""
    [ -f "$1" ] || return 0
    read -r path fed gated_from < "$1" || true
    has_segment_name "$path" || return 0
    [[ "$fed" =~ ^[0-9]+$ && "$gated_from" =~ ^[0-9]+$ ]] || return 0
    echo "$path $fed $gated_from"
}

# write_position <offset file> <path> <fed> <gated from> -- the rename keeps the old or the new
# line after a crash or on a full disk, never a torn or empty one.
write_position() {
    local temporary_file="$1.tmp"
    printf '%s %s %s\n' "$2" "$3" "$4" > "$temporary_file" &&
        sync --data "$temporary_file" &&
        mv -f "$temporary_file" "$1"
}

# mark_segment_played <offset file> -- called once ffmpeg has delivered everything it was fed.
mark_segment_played() {
    local path fed gated_from
    read -r path fed gated_from <<<"$(read_position "$1")"
    write_position "$1" "$path" "$fed" "$fed"
}

READER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly READER_LIB_DIR
