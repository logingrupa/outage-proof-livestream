#!/bin/bash
# smooth-watchdog-ingest.sh -- one tick of smooth-watchdog-ingest.timer. Publishes the reader-health
# counters for the dashboard probe. It restarts nothing: smooth-receiver.py is guarded by systemd's
# own watchdog (WatchdogSec= in smooth-ingest-tcp.service).
set -euo pipefail

log() {
    echo "[smooth-watchdog-ingest] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >&2
}

# READER_HEALTH_FILE -- the dashboard probe (probes/vps.psm1) reads ONE fixed path
# over ssh in a non-login shell where WATCHDOG_STATE_DIR does not exist, so
# the path has to be a stable literal on that side. Its default must stay in
# step with $script:VpsReaderHealthRemotePath in probes/vps.psm1.
readonly READER_HEALTH_FILE="${WATCHDOG_STATE_DIR:-/run/smooth-watchdog}/reader-health"

# read_reader_journal_lines <window_hours> -- redefined by the test after sourcing. Echoes the
# YouTube reader instances' journal for the last <window_hours>. stderr is
# discarded and `|| true` swallows a non-zero status, so an absent journal,
# a missing unit or a journalctl this user cannot read all degrade to EMPTY
# OUTPUT rather than aborting the driver under set -euo pipefail.
#
# Bounded by --since and --no-pager, read once per 1-minute tick,
# single streaming consumer downstream, no retry loop -- this can never
# become a load source on the VPS.
read_reader_journal_lines() {
    local window_hours="$1"
    journalctl -u 'smooth-youtube@*.service' --since "${window_hours} hours ago" --no-pager 2>/dev/null || true
}

# count_reader_discontinuities <window_hours> -- echoes how many
# journal lines inside the window carry ffmpeg's discontinuity warning.
# Always an integer (awk prints c+0, so a zero-match run prints 0), always
# exit status 0.
#
# `grep -c` is deliberately NOT used here: it exits 1 on zero matches, and
# a zero count is the NORMAL, healthy case -- under the driver's own
# set -euo pipefail that healthy case would abort the whole tick.
#
# The match is the substring "discontinuity", case-insensitive, rather than
# one exact ffmpeg sentence: the 2026-09-06 journal carried mpegts
# "timestamp discontinuity" lines, but ffmpeg words the same event as "DTS
# discontinuity" elsewhere and has reworded such warnings between releases.
# Nothing else this subsystem logs contains the word, so a substring match
# is both sufficient and version-proof.
count_reader_discontinuities() {
    local window_hours="$1"
    read_reader_journal_lines "$window_hours" \
        | awk 'tolower($0) ~ /discontinuity/ { c++ } END { print c+0 }'
}

# count_recent_session_files <session_dir> <window_hours> -- echoes
# how many session-*.ts files in <session_dir> have an mtime at or after
# now - window_hours. A missing directory, an empty directory and a
# directory holding only older files all echo 0.
#
# The explicit `[ -e "$f" ] || continue` guard is load-bearing, not
# defensive noise: an UNMATCHED glob expands to the literal pattern string,
# and the stat below would then fail on a path that does not exist. That
# exact shape has crashed scripts in this repo before under set -e. The stat is guarded the same
# way session_age_seconds guards its own in smooth-reader-lib.sh: a file
# that rotated away between the glob and the stat is skipped, never counted
# as mtime 0.
count_recent_session_files() {
    local session_dir="$1"
    local window_hours="$2"
    local now_epoch cutoff_epoch file_mtime session_file
    local count=0

    now_epoch="$(date -u +%s)"
    cutoff_epoch=$((now_epoch - window_hours * 3600))

    for session_file in "$session_dir"/session-*.ts; do
        [ -e "$session_file" ] || continue
        file_mtime="$(stat -c %Y "$session_file" 2>/dev/null || true)"
        [ -n "$file_mtime" ] || continue
        [ "$file_mtime" -ge "$cutoff_epoch" ] || continue
        count=$((count + 1))
    done

    echo "$count"
}

# rotations_from_session_count <file_count> -- N session files
# inside the window means N-1 rotations happened between them, floored at 0.
# 0 -> 0, 1 -> 0 (one file is the normal single-session service, not a
# rotation), 2 -> 1, 5 -> 4.
rotations_from_session_count() {
    local file_count="$1"
    if [ "$file_count" -le 1 ]; then
        echo 0
        return 0
    fi
    echo $((file_count - 1))
}

# write_reader_health <health_file> <discontinuities> <rotations> --
# leaves <health_file> containing exactly two lines,
# `discontinuities=<N>` and `rotations=<M>`, and no leftover temp sibling.
#
# Written beside the target and renamed: the dashboard probe reads this file on a 60s
# cadence with no coordination whatsoever, so a reader must never be able to
# observe a half-written file. mv within one directory is atomic; a
# plain `printf > "$health_file"` is truncate-then-write and is not.
write_reader_health() {
    local health_file="$1"
    local discontinuities="$2"
    local rotations="$3"
    local health_dir tmp_file

    health_dir="$(dirname "$health_file")"
    mkdir -p "$health_dir"
    tmp_file="${health_dir}/.$(basename "$health_file").tmp"

    printf 'discontinuities=%s\nrotations=%s\n' "$discontinuities" "$rotations" > "$tmp_file"
    mv -f "$tmp_file" "$health_file"
}

# check_reader_health -- publishes the two counters that would
# have made the 2026-09-06 robotic-audio incident visible within 60s:
#   discontinuities -- ffmpeg timestamp-discontinuity warnings from the
#     YouTube reader instances inside the service window. Non-zero means a
#     reader fed something into ffmpeg that broke its timestamp base, which
#     is what scrambles the audio YouTube receives.
#   rotations -- in-window session files minus one. Non-zero means a new
#     recording or a Skip to live, each of which restarts the YouTube
#     connection. A network outage no longer does.
# Both are LOUD-logged only when above zero, so a normal service leaves no
# noise in the journal at all. The file itself is written on EVERY tick
# regardless, because a stale reader-health file would show the dashboard a
# frozen count with no indication it had stopped updating.
check_reader_health() {
    local window_hours="${EXPECTED_SERVICE_HOURS:-4}"
    local session_dir="${INGEST_SESSION_DIR:-/var/lib/smooth-relay/sessions}"
    local discontinuities session_files rotations

    discontinuities="$(count_reader_discontinuities "$window_hours")"
    session_files="$(count_recent_session_files "$session_dir" "$window_hours")"
    rotations="$(rotations_from_session_count "$session_files")"

    # Written as full `if ... fi` blocks, never as a trailing
    # `[ ... ] && log ...`: a FALSE test as a function's last statement
    # returns non-zero, which under this script's own set -euo pipefail
    # would abort the entire tick on the HEALTHY path.
    if [ "$discontinuities" -gt 0 ]; then
        log "LOUD: READER-DISCONTINUITY count=${discontinuities} window_hours=${window_hours} -- ffmpeg reported timestamp discontinuities on a smooth-youtube reader; YouTube audio may be scrambled"
    fi
    if [ "$rotations" -gt 0 ]; then
        log "LOUD: MID-SERVICE-ROTATION files=${session_files} rotations=${rotations} window_hours=${window_hours} -- a new recording or a Skip to live started inside the service window"
    fi

    write_reader_health "$READER_HEALTH_FILE" "$discontinuities" "$rotations"
}

# Sourced by its test, which replaces the journal reader first.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    check_reader_health
fi
