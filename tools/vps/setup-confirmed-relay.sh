#!/bin/bash
# setup-confirmed-relay.sh
#
# Installs the confirmed-delivery relay (RELAY_PROTOCOL=confirmed) on a fresh Debian 12+ or Ubuntu
# 22.04+ VPS. Run as root, from a complete copy of this repository's tools/ directory:
#
#   TUNNEL_PUBLIC_KEY="$(cat relay-key.pub)" YOUTUBE_CHANNELS="main second" bash setup-confirmed-relay.sh
#
# The recording PC reaches the relay only through an ssh tunnel, so no port has to be opened. The
# tunnel logs in as a user of its own that can do nothing but forward to the relay's loopback port.
#
# Safe to run again: it replaces only what differs and restarts only what that affects, and it keeps
# every existing setting. DRYRUN=1 reports every action and changes nothing.
#
# Environment (all but the first optional):
#   TUNNEL_PUBLIC_KEY   the PC's public ssh key, one line. Needed on the first run only.
#   YOUTUBE_CHANNELS    one to four names of a-z and 0-9, default "main".
#   RELAY_PORT          the relay's loopback port, default 8891.
#   TUNNEL_USER         default "relay-tunnel".
#   DRYRUN              default 0.
#
# Secrets: this script never asks for, writes or prints a stream key. It creates the env file with
# mode 600 and says which lines to fill in.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../smooth-relay/smooth-install-lib.sh
source "$SCRIPT_DIR/../smooth-relay/smooth-install-lib.sh"

DRYRUN="${DRYRUN:-0}"
TUNNEL_USER="${TUNNEL_USER:-relay-tunnel}"
TUNNEL_PUBLIC_KEY="${TUNNEL_PUBLIC_KEY:-}"

# Test seams. A real VPS uses the defaults.
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
INSTALL_DIR="${INSTALL_DIR:-/opt/smooth-relay}"
ENV_FILE="${ENV_FILE:-/etc/smooth-relay/env}"
SSH_DIR="${SSH_DIR:-/etc/ssh}"
SSHD_RUN_DIR="${SSHD_RUN_DIR:-/run/sshd}"

readonly AUTHORIZED_KEYS_FILE="$SSH_DIR/$TUNNEL_USER.authorized_keys"
# sshd uses the first value it finds, so this file has to sort before the others.
readonly SSHD_SNIPPET_FILE="$SSH_DIR/sshd_config.d/00-$TUNNEL_USER.conf"
readonly PUBLIC_KEY_PATTERN='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/]+=*( [^[:cntrl:]]*)?$'

WORK_DIR=""
RELAY_PORT_IN_USE=""
CHANNELS=()

log() {
    echo "[setup-confirmed-relay] $*"
}

# --- preconditions ---

preflight_input() {
    [ "$DRYRUN" = "1" ] || [ "$(id -u)" = "0" ] || preflight_failure "run this as root"
    [[ "$TUNNEL_USER" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || preflight_failure "TUNNEL_USER '$TUNNEL_USER' is not a simple user name"
    if [ -z "$TUNNEL_PUBLIC_KEY" ] && [ ! -s "$AUTHORIZED_KEYS_FILE" ]; then
        preflight_failure "TUNNEL_PUBLIC_KEY is needed: the content of the .pub file made on the recording PC"
    fi
    if [ -n "$TUNNEL_PUBLIC_KEY" ] && ! [[ "$TUNNEL_PUBLIC_KEY" =~ $PUBLIC_KEY_PATTERN ]]; then
        preflight_failure "TUNNEL_PUBLIC_KEY is not one line of an ssh public key (never paste the private key)"
    fi
    preflight_sources "$RELAY_SOURCE_DIR" env.template "${RELAY_UNITS[@]}" "${RELAY_SCRIPTS[@]}"
}

# preflight_tunnel_user -- an account people log in with would be locked down by this script.
preflight_tunnel_user() {
    local shell
    shell="$(getent passwd "$TUNNEL_USER" | cut -d: -f7)" || return 0
    [[ "$shell" == */nologin ]] || preflight_failure "user $TUNNEL_USER exists and can log in: choose another TUNNEL_USER"
}

ensure_packages() {
    local pair
    local missing=()
    for pair in ffmpeg:ffmpeg python3:python3 ss:iproute2 pgrep:procps sshd:openssh-server; do
        command -v "${pair%%:*}" >/dev/null || missing+=("${pair#*:}")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        log "all packages present -- not installing anything"
        return 0
    fi
    log "installing: ${missing[*]}"
    run apt-get update
    run apt-get install -y "${missing[@]}"
    if [ "$DRYRUN" = "1" ]; then
        log "DRYRUN: stopping here, the remaining checks need these packages. Nothing was changed."
        exit 0
    fi
}

# --- env file ---

# prepare_env <candidate> -- the env file as it should be: the existing one, or the template.
prepare_env() {
    local candidate="$1"
    local requested_channels="${YOUTUBE_CHANNELS:-}"
    local names channel
    cp "$RELAY_SOURCE_DIR/env.template" "$candidate"
    if [ -f "$ENV_FILE" ]; then
        cp "$ENV_FILE" "$candidate"
        add_missing_env_keys "$candidate" "$RELAY_SOURCE_DIR/env.template"
    fi
    if [ -n "${RELAY_PORT:-}" ]; then
        set_env_value INGEST_TCP_LISTEN_PORT "$RELAY_PORT" "$candidate"
    fi
    if [ -n "$requested_channels" ]; then
        set_env_value YOUTUBE_CHANNELS "\"$requested_channels\"" "$candidate"
    fi

    RELAY_PORT_IN_USE="$(env_value INGEST_TCP_LISTEN_PORT "$candidate")"
    [[ "$RELAY_PORT_IN_USE" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$RELAY_PORT_IN_USE" -le 65535 ] ||
        preflight_failure "RELAY_PORT '$RELAY_PORT_IN_USE' is not a port number"
    names="$(split_channels "$(env_value YOUTUBE_CHANNELS "$candidate")")" || preflight_failure "YOUTUBE_CHANNELS is not valid"
    mapfile -t CHANNELS <<<"$names"
    for channel in "${CHANNELS[@]}"; do
        grep -q "^YT_RTMPS_URL_${channel^^}=" "$candidate" || set_env_value "YT_RTMPS_URL_${channel^^}" "" "$candidate"
    done
}

# --- sshd ---

write_sshd_snippet() {
    cat > "$1" <<SNIPPET
# Written by setup-confirmed-relay.sh. Applies to the relay tunnel only.
Match User $TUNNEL_USER
    AllowUsers $TUNNEL_USER
    AuthenticationMethods publickey
    PubkeyAuthentication yes
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AuthorizedKeysFile $AUTHORIZED_KEYS_FILE
    ClientAliveInterval 5
    ClientAliveCountMax 3
    AllowTcpForwarding local
    PermitOpen 127.0.0.1:$RELAY_PORT_IN_USE
    PermitListen none
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    ForceCommand /bin/false
SNIPPET
}

# effective_sshd_settings <config file> <user> -- what sshd would really apply to this user.
effective_sshd_settings() {
    sshd -T -f "$1" -C "user=$2,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22"
}

# expect_tunnel_settings <config file> -- fails unless the limits really apply to the tunnel user.
expect_tunnel_settings() {
    local settings expected
    settings="$(effective_sshd_settings "$1" "$TUNNEL_USER")" || return 1
    for expected in "clientaliveinterval 5" "clientalivecountmax 3" "allowtcpforwarding local" \
        "permitopen 127.0.0.1:$RELAY_PORT_IN_USE" "permittty no" "passwordauthentication no" "forcecommand /bin/false"; do
        grep -qix "$expected" <<<"$settings" || { log "sshd would not apply '$expected' to $TUNNEL_USER"; return 1; }
    done
}

# admin_settings <config file> -- for root and for the account that called sudo.
admin_settings() {
    local user
    for user in root ${SUDO_USER:-}; do
        effective_sshd_settings "$1" "$user" || return 1
    done
}

# preflight_sshd <snippet> -- everything is checked on a copy of the configuration, before any change.
preflight_sshd() {
    local config="$SSH_DIR/sshd_config"
    local candidate="$WORK_DIR/sshd_config"
    local before after
    [ -d "$SSHD_RUN_DIR" ] || run mkdir -m 755 -p "$SSHD_RUN_DIR"
    grep -Eiq '^[[:space:]]*Include[[:space:]].*sshd_config\.d/\*\.conf' "$config" ||
        preflight_failure "$config does not include sshd_config.d/*.conf: add 'Include $SSH_DIR/sshd_config.d/*.conf' as its first line"
    # Included, as in the real place: a Match block ends with the file it is in.
    { echo "Include $1"; cat "$config"; } > "$candidate"
    before="$(admin_settings "$config")" || preflight_failure "the present sshd configuration is not valid"
    after="$(admin_settings "$candidate")" || preflight_failure "sshd refuses the new settings"
    [ "$before" = "$after" ] || preflight_failure "the new sshd settings would also change the admin login"
    expect_tunnel_settings "$candidate" || preflight_failure "the tunnel limits would not apply"
    if effective_sshd_settings "$candidate" "$TUNNEL_USER" | grep -qi '^allowgroups '; then
        log "ACTION NEEDED: this sshd only admits the groups in AllowGroups: add $TUNNEL_USER to one of them"
    fi
}

ensure_tunnel_user() {
    if getent passwd "$TUNNEL_USER" >/dev/null; then
        log "user $TUNNEL_USER already exists"
        return 0
    fi
    log "creating user $TUNNEL_USER"
    # The password '*' never matches; useradd's default '!' would also block key logins without PAM.
    run useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin \
        --password '*' "$TUNNEL_USER"
}

install_tunnel_key() {
    local candidate="$WORK_DIR/authorized_keys"
    [ -n "$TUNNEL_PUBLIC_KEY" ] || TUNNEL_PUBLIC_KEY="$(sed 's/^restrict,[^ ]* //' "$AUTHORIZED_KEYS_FILE")"
    echo "restrict,port-forwarding,permitopen=\"127.0.0.1:$RELAY_PORT_IN_USE\" $TUNNEL_PUBLIC_KEY" > "$candidate"
    # Owned by root, so the tunnel user cannot change it.
    install_if_changed "$candidate" "$AUTHORIZED_KEYS_FILE" 644
}

# install_sshd_snippet <snippet> -- reloads sshd only after the real configuration has proven valid.
install_sshd_snippet() {
    local previous="$WORK_DIR/previous-snippet"
    if cmp -s "$1" "$SSHD_SNIPPET_FILE"; then
        log "${SSHD_SNIPPET_FILE##*/} unchanged -- skipping"
        return 0
    fi
    [ ! -f "$SSHD_SNIPPET_FILE" ] || cp "$SSHD_SNIPPET_FILE" "$previous"
    install_if_changed "$1" "$SSHD_SNIPPET_FILE" 644
    if [ "$DRYRUN" != "1" ] && ! expect_tunnel_settings "$SSH_DIR/sshd_config"; then
        rm -f "$SSHD_SNIPPET_FILE"
        [ ! -f "$previous" ] || cp "$previous" "$SSHD_SNIPPET_FILE"
        log "ERROR: sshd does not use $SSHD_SNIPPET_FILE. It was put back and sshd was not reloaded."
        return 1
    fi
    # Does nothing where systemd starts sshd on demand: that reads the new file by itself.
    run systemctl try-reload-or-restart ssh.service
}

# --- result ---

# channels_with_key <candidate env> -- a channel without its stream URL is not started.
channels_with_key() {
    local channel
    for channel in "${CHANNELS[@]}"; do
        [ -z "$(env_value "YT_RTMPS_URL_${channel^^}" "$1")" ] || echo "$channel"
    done
}

print_next_steps() {
    local channel
    for channel in "${CHANNELS[@]}"; do
        [[ " $1 " != *" $channel "* ]] || continue
        log "TO DO: fill in YT_RTMPS_URL_${channel^^}=rtmps://... in $ENV_FILE, then run this script again"
    done
    log "PC: RELAY_PROTOCOL=confirmed, ssh user $TUNNEL_USER, forward to 127.0.0.1:$RELAY_PORT_IN_USE"
}

main() {
    set -E
    trap 'echo "SETUP FAILED at setup-confirmed-relay.sh line $LINENO. Fix the cause and run it again." >&2' ERR
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "${WORK_DIR:?}"' EXIT

    local env_candidate="$WORK_DIR/env"
    local snippet="$WORK_DIR/sshd-snippet"
    local ready channel
    local units=("$RECEIVER_UNIT")

    preflight_input
    preflight_tunnel_user
    ensure_packages
    preflight_python
    prepare_env "$env_candidate"
    write_sshd_snippet "$snippet"
    preflight_sshd "$snippet"

    install_if_changed "$env_candidate" "$ENV_FILE" 600
    install_scripts "${RELAY_SCRIPTS[@]}"
    install_units "$(env_value YT_READER_RESTART_SEC "$env_candidate")" "${RELAY_UNITS[@]}"
    ensure_tunnel_user
    install_tunnel_key
    install_sshd_snippet "$snippet"

    ready="$(channels_with_key "$env_candidate" | xargs)"
    for channel in $ready; do
        units+=("smooth-youtube@$channel.service")
    done
    stop_removed_channels "${CHANNELS[@]}"
    start_units "${units[@]}" "${RELAY_TIMERS[@]}"
    print_next_steps "$ready"
    log "done"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
