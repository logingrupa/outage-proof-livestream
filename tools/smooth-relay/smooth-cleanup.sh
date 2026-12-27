#!/bin/bash
# smooth-cleanup.sh -- one tick of smooth-cleanup.timer. Deletes removable segments older than
# RETENTION_HOURS, then, when the disk is low, removable segments of any age, oldest first.
# The rules live in smooth-cleanup-lib.sh.
set -euo pipefail

: "${RATE_BYTES_PER_HOUR:?RATE_BYTES_PER_HOUR must be set (EnvironmentFile)}"
: "${DISK_HEADROOM_MINUTES:?DISK_HEADROOM_MINUTES must be set (EnvironmentFile)}"
: "${DISK_EVICT_MARGIN_MINUTES:?DISK_EVICT_MARGIN_MINUTES must be set (EnvironmentFile)}"
: "${RETENTION_HOURS:?RETENTION_HOURS must be set (EnvironmentFile)}"
: "${READER_OFFSET_DIR:?READER_OFFSET_DIR must be set (EnvironmentFile)}"
: "${YOUTUBE_CHANNELS:?YOUTUBE_CHANNELS must be set (EnvironmentFile)}"
: "${INGEST_SESSION_DIR:?INGEST_SESSION_DIR must be set (EnvironmentFile)}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./smooth-cleanup-lib.sh
source "$SCRIPT_DIR/smooth-cleanup-lib.sh"

main() {
    local -a channels removable expired
    local session channel_names

    channel_names="$(split_channels "$YOUTUBE_CHANNELS")"
    mapfile -t channels <<<"$channel_names"

    mapfile -t removable < <(list_removable_sessions "$INGEST_SESSION_DIR" "$READER_OFFSET_DIR" "${channels[@]}")
    mapfile -t expired < <(list_sessions_eligible_for_age_deletion "$(date +%s)" "${removable[@]}")
    for session in "${expired[@]}"; do
        log "removing segment older than ${RETENTION_HOURS}h: $session"
        delete_session "$session"
    done

    if [ "$(free_bytes "$INGEST_SESSION_DIR")" -lt "$(threshold_bytes)" ]; then
        mapfile -t removable < <(list_removable_sessions "$INGEST_SESSION_DIR" "$READER_OFFSET_DIR" "${channels[@]}")
        evict_until_target "$INGEST_SESSION_DIR" "${removable[@]}"
    fi
    log "tick complete"
}

main "$@"
