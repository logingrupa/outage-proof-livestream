#!/bin/bash
# test-setup-confirmed-relay.sh -- tools/vps/setup-confirmed-relay.sh in a scratch directory. Every
# system command is a stand-in, so neither /etc, systemd, users nor sshd are touched. With OpenSSH's
# sshd installed, the last test also has the real sshd judge the generated settings.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT

readonly SETUP="$TEST_DIR/../../vps/setup-confirmed-relay.sh"
readonly PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB0000000000000000000000000000000000000000000 pc"
REAL_SSHD="$(PATH="$PATH:/usr/sbin" command -v sshd || true)"

export CASE_DIR=""
export PATH="$SCRATCH/bin:$PATH"

fail() {
    echo "FAIL: ${FUNCNAME[1]}: $*" >&2
    [ ! -f "$CASE_DIR/output" ] || tail -n 15 "$CASE_DIR/output" >&2
    exit 1
}

# stub <name> -- a stand-in command with the body from stdin.
stub() {
    { echo '#!/bin/bash'; cat; } > "$SCRATCH/bin/$1"
    chmod +x "$SCRATCH/bin/$1"
}

make_stubs() {
    local name
    mkdir -p "$SCRATCH/bin"
    for name in ffmpeg ss pgrep python3; do
        echo 'exit 0' | stub "$name"
    done
    echo 'echo 0' | stub id
    echo 'echo "apt-get $*" >> "$CASE_DIR/calls"' | stub apt-get
    stub getent <<'STUB'
grep "^$2:" "$CASE_DIR/passwd" || exit 2
STUB
    stub useradd <<'STUB'
echo "useradd $*" >> "$CASE_DIR/calls"
echo "${*: -1}:x:990:990::/nonexistent:/usr/sbin/nologin" >> "$CASE_DIR/passwd"
STUB
    stub systemctl <<'STUB'
unit="${*: -1}"
wants="$CASE_DIR/systemd/multi-user.target.wants"
if [ "$1" = is-active ]; then
    grep -qx "$unit" "$CASE_DIR/active"
    exit
fi
echo "systemctl $*" >> "$CASE_DIR/calls"
case "$1" in
    enable) mkdir -p "$wants"; touch "$wants/$unit" ;;
    restart) echo "$unit" >> "$CASE_DIR/active" ;;
    disable) rm "$wants/$unit"; sed -i "/^$unit$/d" "$CASE_DIR/active" ;;
esac
STUB
    # Follows Include lines and prints the first Match block for the user, like sshd -T would.
    stub sshd <<'STUB'
while [ "$#" -gt 0 ]; do
    case "$1" in
        -f) config="$2"; shift ;;
        -C) user="${2#user=}"; user="${user%%,*}"; shift ;;
    esac
    shift
done
expand() {
    local line
    while IFS= read -r line; do
        case "$line" in
            Include*) [ -e "$CASE_DIR/ignore-include" ] || cat ${line#Include } 2>/dev/null ;;
            *) echo "$line" ;;
        esac
    done < "$1"
}
text="$(expand "$config")"
! grep -q BROKEN <<<"$text" || exit 1
echo "permitrootlogin prohibit-password"
awk -v user="$user" '
    /^Match/ { is_match = ($3 == user && !found); if (is_match) found = 1; next }
    is_match && /^ / { sub(/^ +/, ""); print tolower($0) }' <<<"$text"
STUB
}

start_case() {
    CASE_DIR="$SCRATCH/$1"
    mkdir -p "$CASE_DIR/ssh/sshd_config.d" "$CASE_DIR/systemd" "$CASE_DIR/run"
    printf 'Include %s/ssh/sshd_config.d/*.conf\nUsePAM yes\n' "$CASE_DIR" > "$CASE_DIR/ssh/sshd_config"
    echo "root:x:0:0:root:/root:/bin/bash" > "$CASE_DIR/passwd"
    : > "$CASE_DIR/active"
    : > "$CASE_DIR/calls"
}

# setup [NAME=value...] -- runs the script, output in $CASE_DIR/output.
setup() {
    env -u SUDO_USER SYSTEMD_DIR="$CASE_DIR/systemd" INSTALL_DIR="$CASE_DIR/opt" ENV_FILE="$CASE_DIR/etc/env" \
        SSH_DIR="$CASE_DIR/ssh" SSHD_RUN_DIR="$CASE_DIR/run" "$@" bash "$SETUP" > "$CASE_DIR/output" 2>&1
}

# installed_state -- every file with its content, and every system change so far.
installed_state() {
    find "$CASE_DIR" -type f ! -name output -exec md5sum {} + | sort
}

snippet_file() {
    echo "$CASE_DIR/ssh/sshd_config.d/00-relay-tunnel.conf"
}

test_dry_run_changes_nothing() {
    local before
    before="$(installed_state)"
    setup DRYRUN=1 TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" || fail "dry run failed"
    [ "$(installed_state)" = "$before" ] || fail "changed: $(installed_state)"
    grep -q 'DRYRUN: .*useradd' "$CASE_DIR/output" || fail "the plan must name every action"
}

test_fresh_install() {
    setup TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" YOUTUBE_CHANNELS="main second" || fail "setup failed"
    grep -qx 'YOUTUBE_CHANNELS="main second"' "$CASE_DIR/etc/env" || fail "channels are not in the env file"
    grep -qx 'YT_RTMPS_URL_SECOND=' "$CASE_DIR/etc/env" || fail "the env file must have an empty line per channel"
    [ "$(uname -o)" = Msys ] || [ "$(stat -c %a "$CASE_DIR/etc/env")" = 600 ] || fail "the env file must be mode 600"
    grep -q 'TO DO: fill in YT_RTMPS_URL_MAIN=' "$CASE_DIR/output" || fail "must say which line to fill in"
    grep -q 'TO DO: fill in YT_RTMPS_URL_SECOND=' "$CASE_DIR/output" || fail "must say which line to fill in"
    [ "$(sort -u "$CASE_DIR/active" | xargs)" = "smooth-cleanup.timer smooth-ingest-tcp.service smooth-watchdog-ingest.timer" ] ||
        fail "active: $(xargs < "$CASE_DIR/active")"
    grep -qx "restrict,port-forwarding,permitopen=\"127.0.0.1:8891\" $PUBLIC_KEY" "$CASE_DIR/ssh/relay-tunnel.authorized_keys" ||
        fail "the key must be limited to the relay port"
    grep -q 'ClientAliveInterval 5' "$(snippet_file)" || fail "dead tunnels must be detected"
    [ "$(tail -n +2 "$CASE_DIR/ssh/sshd_config")" = "UsePAM yes" ] || fail "sshd_config itself must not change"
    grep -qx 'systemctl try-reload-or-restart ssh.service' "$CASE_DIR/calls" || fail "sshd must be reloaded"
}

test_second_run_changes_nothing() {
    local before
    setup TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" || fail "setup failed"
    : > "$CASE_DIR/calls"
    before="$(installed_state)"
    setup || fail "a second run needs no settings"
    if grep -v ' enable ' "$CASE_DIR/calls"; then fail "a second run changed the system"; fi
    : > "$CASE_DIR/calls"
    [ "$(installed_state)" = "$before" ] || fail "a second run changed files"
}

test_channel_starts_once_its_key_is_there() {
    setup TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" || fail "setup failed"
    sed -i 's|^YT_RTMPS_URL_MAIN=.*|YT_RTMPS_URL_MAIN=rtmps://secret/key|' "$CASE_DIR/etc/env"
    sed -i 's|^RETENTION_HOURS=.*|RETENTION_HOURS=48|' "$CASE_DIR/etc/env"
    : > "$CASE_DIR/calls"
    setup || fail "second run failed"
    [ "$(grep ' restart ' "$CASE_DIR/calls")" = "systemctl restart smooth-youtube@main.service" ] || fail "calls: $(cat "$CASE_DIR/calls")"
    grep -qx 'RETENTION_HOURS=48' "$CASE_DIR/etc/env" || fail "the operator's settings must stay"
    ! grep -q 'secret' "$CASE_DIR/output" || fail "a stream key was printed"

    setup YOUTUBE_CHANNELS=other RELAY_PORT=9000 || fail "changing settings failed"
    grep -qx 'systemctl disable --now smooth-youtube@main.service' "$CASE_DIR/calls" || fail "a removed channel must stop"
    grep -q 'PermitOpen 127.0.0.1:9000' "$(snippet_file)" || fail "the tunnel must follow the port"
    grep -q 'permitopen="127.0.0.1:9000" ssh-ed25519' "$CASE_DIR/ssh/relay-tunnel.authorized_keys" || fail "the key must follow the port"
    grep -qx 'YT_RTMPS_URL_MAIN=rtmps://secret/key' "$CASE_DIR/etc/env" || fail "a key must never be removed"
}

# expect_refusal <words> [NAME=value...] -- fails with this message and changes nothing.
expect_refusal() {
    local words="$1" before
    shift
    before="$(installed_state)"
    if setup "$@"; then fail "'$words' must be refused"; fi
    grep -q "$words" "$CASE_DIR/output" || fail "expected the message '$words'"
    [ "$(installed_state)" = "$before" ] || fail "changed something before refusing '$words'"
}

test_wrong_input_changes_nothing() {
    expect_refusal "TUNNEL_PUBLIC_KEY is needed"
    expect_refusal "never paste the private key" TUNNEL_PUBLIC_KEY="-----BEGIN OPENSSH PRIVATE KEY-----"
    expect_refusal "never paste the private key" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY"$'\n'"$PUBLIC_KEY"
    expect_refusal "YOUTUBE_CHANNELS is not valid" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" YOUTUBE_CHANNELS="Main"
    expect_refusal "is not a port number" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" RELAY_PORT=70000
    expect_refusal "can log in" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" TUNNEL_USER=root
}

test_unsuitable_sshd_changes_nothing() {
    echo "UsePAM yes" > "$CASE_DIR/ssh/sshd_config"
    expect_refusal "does not include" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY"
    printf 'Include %s/ssh/sshd_config.d/*.conf\nBROKEN\n' "$CASE_DIR" > "$CASE_DIR/ssh/sshd_config"
    expect_refusal "not valid" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY"
    printf 'Include %s/ssh/sshd_config.d/*.conf\n' "$CASE_DIR" > "$CASE_DIR/ssh/sshd_config"
    touch "$CASE_DIR/ignore-include"
    expect_refusal "limits would not apply" TUNNEL_PUBLIC_KEY="$PUBLIC_KEY"
}

test_real_sshd_accepts_the_limits_and_keeps_the_admin_login() {
    if [ -z "$REAL_SSHD" ] || [ "$(uname -s)" != Linux ]; then
        echo "   (skipped: no Linux sshd here)"
        return 0
    fi
    # sshd refuses to work without host keys, so the scratch configuration gets its own.
    ssh-keygen -q -t ed25519 -N '' -f "$CASE_DIR/ssh/host_key"
    echo "HostKey $CASE_DIR/ssh/host_key" >> "$CASE_DIR/ssh/sshd_config"
    printf '#!/bin/bash\nexec %q "$@"\n' "$REAL_SSHD" > "$SCRATCH/bin/sshd"
    [ -d /run/sshd ] || { echo "   (skipped: /run/sshd is missing)"; return 0; }
    setup TUNNEL_PUBLIC_KEY="$PUBLIC_KEY" || fail "the real sshd refused the settings"
}

for test_name in $(compgen -A function test_); do
    make_stubs
    start_case "$test_name"
    "$test_name"
    echo "ok $test_name"
done
echo "PASSED"
