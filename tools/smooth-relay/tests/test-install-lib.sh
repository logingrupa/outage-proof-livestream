#!/bin/bash
# test-install-lib.sh -- what every installer of the relay shares: env files, copying, unit restarts.
# Works in a scratch directory with a stand-in systemctl, also in Git Bash.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT
SYSTEMD_DIR="$SCRATCH/systemd"
INSTALL_DIR="$SCRATCH/opt"
DRYRUN=0
# shellcheck source=../smooth-install-lib.sh
source "$TEST_DIR/../smooth-install-lib.sh"

log() { echo "$*" >> "$SCRATCH/log"; }

# systemctl -- records every change; units listed in the file `active` are active.
systemctl() {
    if [ "$1" = is-active ]; then
        grep -qx "${*: -1}" "$SCRATCH/active"
        return
    fi
    echo "$*" >> "$SCRATCH/calls"
}

fail() {
    echo "FAIL: ${FUNCNAME[1]}: $*" >&2
    exit 1
}

reset() {
    rm -rf "${SYSTEMD_DIR:?}" "${INSTALL_DIR:?}"
    mkdir -p "$SYSTEMD_DIR" "$INSTALL_DIR"
    : > "$SCRATCH/log"
    : > "$SCRATCH/calls"
    : > "$SCRATCH/active"
    CHANGED_FILES=()
    DRYRUN=0
}

test_env_values() {
    local file="$SCRATCH/env"
    printf 'A=1\nLIST="lv ru"\nURL=rtmps://x/y?a=1&b=|2' > "$file"
    [ "$(env_value A "$file")" = 1 ] || fail "plain value"
    [ "$(env_value LIST "$file")" = "lv ru" ] || fail "quotes must be removed"
    [ -z "$(env_value MISSING "$file")" ] || fail "a missing key must read as empty"
    set_env_value URL 'rtmps://new/\1&' "$file"
    set_env_value NEW 2 "$file"
    [ "$(cat "$file")" = "$(printf 'A=1\nLIST="lv ru"\nURL=rtmps://new/\\1&\nNEW=2')" ] || fail "file is now: $(cat "$file")"
}

test_missing_keys_are_added_and_existing_ones_stay() {
    printf 'A=1\nB=\n' > "$SCRATCH/env"
    printf '# text\nA=9\nB=2\nEMPTY=\n' > "$SCRATCH/template"
    add_missing_env_keys "$SCRATCH/env" "$SCRATCH/template"
    [ "$(cat "$SCRATCH/env")" = "$(printf 'A=1\nB=2')" ] || fail "file is now: $(cat "$SCRATCH/env")"
}

test_channel_lists() {
    [ "$(split_channels "lv ru" | xargs)" = "lv ru" ] || fail "two names"
    [ "$(split_channels main)" = main ] || fail "one name"
    local names
    for names in "" "LV" "lv lv" "a b c d e" "abcdefghijklm" "l-v" "*"; do
        if split_channels "$names" 2>/dev/null; then fail "'$names' must be refused"; fi
    done
}

test_incomplete_or_windows_sources_are_refused() {
    printf 'echo ok\r\n' > "$SCRATCH/a.sh"
    printf 'echo ok\n' > "$SCRATCH/b.sh"
    if ( preflight_sources "$SCRATCH" a.sh b.sh ) 2>/dev/null; then fail "CRLF must be refused"; fi
    if ( preflight_sources "$SCRATCH" b.sh c.sh ) 2>/dev/null; then fail "a missing file must be refused"; fi
    preflight_sources "$SCRATCH" b.sh
}

test_second_install_changes_nothing() {
    install_units 2 "${RELAY_UNITS[@]}"
    install_scripts "${RELAY_SCRIPTS[@]}"
    [ "${#CHANGED_FILES[@]}" -eq $((${#RELAY_UNITS[@]} + ${#RELAY_SCRIPTS[@]})) ] || fail "installed: ${CHANGED_FILES[*]}"
    grep -qx 'RestartSec=2' "$SYSTEMD_DIR/smooth-youtube@.service" || fail "the restart pause must be filled in"
    [ "$(cat "$SCRATCH/calls")" = daemon-reload ] || fail "calls: $(cat "$SCRATCH/calls")"
    CHANGED_FILES=()
    install_units 2 "${RELAY_UNITS[@]}"
    install_scripts "${RELAY_SCRIPTS[@]}"
    [ "${#CHANGED_FILES[@]}" -eq 0 ] || fail "a second run changed: ${CHANGED_FILES[*]}"
    [ "$(wc -l < "$SCRATCH/calls")" -eq 1 ] || fail "a second run must not reload systemd"
}

test_only_affected_units_restart() {
    printf '%s\n' "$RECEIVER_UNIT" smooth-youtube@main.service > "$SCRATCH/active"
    CHANGED_FILES=(smooth-segment-feed.py)
    start_units "$RECEIVER_UNIT" smooth-youtube@main.service smooth-youtube@second.service
    [ "$(grep restart "$SCRATCH/calls" | xargs)" = "restart smooth-youtube@main.service restart smooth-youtube@second.service" ] ||
        fail "calls: $(cat "$SCRATCH/calls")"
}

test_removed_channel_is_stopped() {
    mkdir -p "$SYSTEMD_DIR/multi-user.target.wants"
    touch "$SYSTEMD_DIR/multi-user.target.wants/smooth-youtube@"{main,old}.service
    stop_removed_channels main second
    [ "$(cat "$SCRATCH/calls")" = "disable --now smooth-youtube@old.service" ] || fail "calls: $(cat "$SCRATCH/calls")"
}

test_dry_run_changes_nothing() {
    DRYRUN=1
    install_units 2 "${RELAY_UNITS[@]}"
    install_scripts "${RELAY_SCRIPTS[@]}"
    start_units "$RECEIVER_UNIT"
    [ -z "$(find "$SYSTEMD_DIR" "$INSTALL_DIR" -type f)" ] || fail "files were written"
    [ ! -s "$SCRATCH/calls" ] || fail "calls: $(cat "$SCRATCH/calls")"
}

for test_name in $(compgen -A function test_); do
    reset
    "$test_name"
    echo "ok $test_name"
done
echo "PASSED"
