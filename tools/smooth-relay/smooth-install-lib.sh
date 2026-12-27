#!/bin/bash
# smooth-install-lib.sh -- what every installer of the confirmed relay does the same way. Functions
# only; nothing here is installed on the VPS.
#
# The caller sets SYSTEMD_DIR, INSTALL_DIR and DRYRUN, and defines log().
set -euo pipefail

RELAY_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RELAY_SOURCE_DIR
# shellcheck source=./smooth-reader-lib.sh
source "$RELAY_SOURCE_DIR/smooth-reader-lib.sh"

readonly RECEIVER_UNIT="smooth-ingest-tcp.service"
readonly RELAY_UNITS=(
    "$RECEIVER_UNIT"
    "smooth-youtube@.service"
    smooth-cleanup.service
    smooth-cleanup.timer
    smooth-watchdog-ingest.service
    smooth-watchdog-ingest.timer
)
readonly RELAY_TIMERS=(smooth-cleanup.timer smooth-watchdog-ingest.timer)
readonly READER_SCRIPTS=(
    smooth-youtube-reader.sh
    smooth-reader.sh
    smooth-reader-lib.sh
    smooth-video-duration.py
    smooth-segment-feed.py
)
readonly RELAY_SCRIPTS=(
    smooth-receiver.py
    "${READER_SCRIPTS[@]}"
    smooth-cleanup.sh
    smooth-cleanup-lib.sh
    smooth-watchdog-ingest.sh
)

# Names of the files this run has replaced. Decides which units restart.
CHANGED_FILES=()

# run <command...> -- the only way an installer changes anything.
run() {
    if [ "$DRYRUN" = "1" ]; then
        log "DRYRUN: $*"
        return 0
    fi
    "$@"
}

preflight_failure() {
    echo "PREFLIGHT FAIL: $*" >&2
    exit 1
}

# preflight_python -- 3.10 is the oldest version the tests have passed on.
preflight_python() {
    python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null ||
        preflight_failure "python3 3.10 or newer is required (smooth-receiver.py)"
}

# preflight_sources <directory> <file...> -- the copy to install is complete and has LF line endings.
preflight_sources() {
    local directory="$1"
    shift
    local file
    for file in "$@"; do
        [ -s "$directory/$file" ] || preflight_failure "$directory/$file is missing or empty"
        # -U: Git Bash would hide the carriage return.
        ! grep -qU $'\r' "$directory/$file" || preflight_failure "$directory/$file has Windows line endings"
    done
}

# --- env file ---

# env_value <name> <file> -- the value without surrounding quotes, or nothing for a missing key.
# Unlike grep in a pipeline, a missing key is not a failure.
env_value() {
    awk -v prefix="$1=" 'index($0, prefix) == 1 {
        value = substr($0, length(prefix) + 1)
        if (value ~ /^".*"$/) value = substr(value, 2, length(value) - 2)
        print value
        exit
    }' "$2"
}

# set_env_value <name> <value> <file> -- replaces the key in place or appends it. The value goes
# through the environment, because arguments are visible in ps and it may be a stream key.
set_env_value() {
    local replacement
    replacement="$(mktemp "$3.XXXXXX")"
    NEW_VALUE="$2" awk -v name="$1" '
        index($0, name "=") == 1 { if (!is_written) print name "=" ENVIRON["NEW_VALUE"]; is_written = 1; next }
        { print }
        END { if (!is_written) print name "=" ENVIRON["NEW_VALUE"] }' "$3" > "$replacement"
    chmod 600 "$replacement"
    mv -f "$replacement" "$3"
}

# add_missing_env_keys <env file> <template> -- existing values always stay.
add_missing_env_keys() {
    local pair name
    while IFS= read -r pair; do
        name="${pair%%=*}"
        if [ -n "$(env_value "$name" "$1")" ] || [ -z "${pair#*=}" ]; then
            continue
        fi
        log "adding $pair to the env file"
        set_env_value "$name" "${pair#*=}" "$1"
    done < <(grep -E '^[A-Z_]+=' "$2")
}

# --- files ---

# install_if_changed <source> <target> <mode> -- install(1) gives the target a new inode, so a running
# bash script does not continue in the replaced text.
install_if_changed() {
    local name="${2##*/}"
    if cmp -s "$1" "$2"; then
        log "$name unchanged -- skipping"
        return 0
    fi
    log "installing/updating $name"
    run install -D -m "$3" "$1" "$2"
    CHANGED_FILES+=("$name")
}

# install_units <reader restart seconds> <unit...> -- systemd does not expand env values in
# RestartSec=, so the value goes into the unit file here.
install_units() {
    local restart_seconds="$1"
    shift
    local unit rendered
    local changed_before="${#CHANGED_FILES[@]}"
    rendered="$(mktemp)"
    for unit in "$@"; do
        sed "s/__RESTART_SEC__/$restart_seconds/" "$RELAY_SOURCE_DIR/$unit" > "$rendered"
        install_if_changed "$rendered" "$SYSTEMD_DIR/$unit" 644
    done
    rm -f "$rendered"
    [ "${#CHANGED_FILES[@]}" -eq "$changed_before" ] || run systemctl daemon-reload
}

# install_scripts <script...>
install_scripts() {
    local script
    for script in "$@"; do
        install_if_changed "$RELAY_SOURCE_DIR/$script" "$INSTALL_DIR/$script" 755
    done
}

# --- units ---

# unit_inputs <unit> -- the installed files a running unit has loaded. Timers and their oneshot
# services read their scripts again on every tick.
unit_inputs() {
    case "$1" in
        "$RECEIVER_UNIT") echo "$1 smooth-receiver.py env" ;;
        smooth-youtube@*.service) echo "smooth-youtube@.service ${READER_SCRIPTS[*]} env" ;;
        *) echo "$1" ;;
    esac
}

unit_inputs_changed() {
    local input changed
    for input in $(unit_inputs "$1"); do
        for changed in "${CHANGED_FILES[@]}"; do
            [ "$input" != "$changed" ] || return 0
        done
    done
    return 1
}

# start_units <unit...> -- restarts a unit when it is down or when a file it has loaded was replaced
# in this run. An unchanged, active unit keeps running.
start_units() {
    local unit
    for unit in "$@"; do
        run systemctl enable "$unit"
        if systemctl is-active --quiet "$unit" && ! unit_inputs_changed "$unit"; then
            log "$unit already active and unchanged -- not restarting"
            continue
        fi
        run systemctl reset-failed "$unit" 2>/dev/null || true
        log "starting/restarting $unit"
        run systemctl restart "$unit"
    done
}

# stop_removed_channels <channel...> -- a channel that is no longer configured must not keep its
# YouTube connection.
stop_removed_channels() {
    local link unit channel
    for link in "$SYSTEMD_DIR"/multi-user.target.wants/smooth-youtube@*.service; do
        # The link points to the template, which a scratch directory may lack: -L sees it anyway.
        [ -e "$link" ] || [ -L "$link" ] || continue
        unit="${link##*/}"
        channel="${unit#smooth-youtube@}"
        channel="${channel%.service}"
        [[ " $* " != *" $channel "* ]] || continue
        log "$unit is no longer configured -- stopping it"
        run systemctl disable --now "$unit"
    done
}
