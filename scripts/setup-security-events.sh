#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Send selected host security events to an OTLP endpoint
#
# SSH logins and failures, sudo, fail2ban bans and a few auditd events, each reduced to the
# fields an investigation needs. Off unless this script is run (setup.sh runs it when
# DH_SECURITY_EVENTS_ENDPOINT is set). It runs beside the observability agent, whichever
# provider that is, in a small container of its own.
#
# Why not the opentelemetry provider: a host has one provider, so it would replace New Relic's
# agent; it needs the Docker socket and the whole filesystem; and its image has no journalctl,
# which its journald receiver runs. Fluent Bit reads the journal itself.
#
# Usage:
#   setup-security-events.sh --endpoint=<url> --key-file=<file> [--protocol=http|grpc]
#
# --endpoint=URL    OTLP base URL, https only, for example https://otlp.example.com or
#                   https://otlp.example.com:4317. With http, /v1/logs is added to it.
# --key-file=FILE   The first line of FILE is the header that authenticates to the endpoint,
#                   "Name: value", for example "Authorization: Bearer xxx" or "api-key: xxx".
#                   FILE must be a regular file owned by root, mode 600.
# --protocol=P      http (default, protobuf over HTTP) or grpc.
#
# Safe to run again: the container is recreated only when something changed.
#############################################

set -euo pipefail

OBS_ETC_DIR="${OBS_ETC_DIR:-/etc/observability}"
OBS_OPT_DIR="${OBS_OPT_DIR:-/opt/observability}"
JOURNAL_DIR="${JOURNAL_DIR:-/var/log/journal}"
CA_FILE="${CA_FILE:-/etc/ssl/certs/ca-certificates.crt}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="${TEMPLATE_DIR:-$(dirname "$SCRIPT_DIR")/templates}"
OBS_TEMPLATE_DIR="$TEMPLATE_DIR/observability"
DEST="$OBS_OPT_DIR/security-events"
CONTAINER=security-events
CONTAINER_UID=65532 # user: in security-events.compose.template

# shellcheck source=lib/secret-file.sh
source "$(dirname "$SCRIPT_DIR")/lib/secret-file.sh"

ENDPOINT=""
KEY_FILE=""
PROTOCOL="http"
for arg in "$@"; do
    case "$arg" in
        --endpoint=*) ENDPOINT="${arg#*=}" ;;
        --key-file=*) KEY_FILE="${arg#*=}" ;;
        --protocol=*) PROTOCOL="${arg#*=}" ;;
        *)
            echo "[ERROR] Unknown argument: ${arg%%=*}" >&2
            exit 1
            ;;
    esac
done

log_info() { echo "[INFO] $1"; }
log_warn() { echo "[WARN] $1"; }
log_error() { echo "[ERROR] $1" >&2; }
die() {
    log_error "$1"
    exit 1
}

# Checks the arguments and reads the header; exits 1 on the first problem. Sets HEADER.
validate_args() {
    [[ -n "$ENDPOINT" ]] || die "Missing --endpoint=<https url>"
    [[ -n "$KEY_FILE" ]] || die "Missing --key-file=<file> (the endpoint's auth header, \"Name: value\")"
    [[ "$PROTOCOL" == http || "$PROTOCOL" == grpc ]] || die "--protocol must be http or grpc (got '$PROTOCOL')"
    dh_read_secret_file "$KEY_FILE" HEADER "security events key" || exit 1
    # The single quote would end the quoted value in the env file.
    [[ "$HEADER" =~ ^[A-Za-z0-9-]+:\ *[^\ \'][^\']*$ ]] ||
        die "The first line of $KEY_FILE must be \"Header-Name: value\", without a single quote"
    printf '%s' "$HEADER" | bash "$OBS_TEMPLATE_DIR/opentelemetry.validate.sh" "$ENDPOINT" || exit 1
}

# Checks what the container needs from the host. Sets ADM_GID and JOURNAL_GID.
check_host() {
    [[ -d "$JOURNAL_DIR" ]] ||
        die "$JOURNAL_DIR does not exist: the journal is not kept across reboots. Create it and restart systemd-journald"
    [[ -f "$CA_FILE" ]] || die "$CA_FILE not found: install ca-certificates"
    ADM_GID="$(getent group adm | cut -d: -f3)"
    JOURNAL_GID="$(getent group systemd-journal | cut -d: -f3)"
    [[ -n "$ADM_GID" && -n "$JOURNAL_GID" ]] || die "Groups adm and systemd-journal are needed to read the logs"
}

changed=false

# Writes CONTENT to FILE with MODE if it differs, and notes the change.
# Usage: write_if_changed MODE FILE CONTENT
write_if_changed() {
    local tmp
    tmp="$(umask 077 && mktemp "$2.XXXXXX")"
    printf '%s\n' "$3" > "$tmp"
    if cmp -s "$tmp" "$2"; then
        rm -f "$tmp"
        return 0
    fi
    chmod "$1" "$tmp"
    mv -f "$tmp" "$2"
    changed=true
    log_info "Wrote $2"
}

# Splits ENDPOINT into HOST, PORT and BASE_PATH.
split_endpoint() {
    local authority="${ENDPOINT#https://}"
    BASE_PATH=""
    [[ "$authority" == */* ]] && BASE_PATH="/${authority#*/}"
    BASE_PATH="${BASE_PATH%/}"
    authority="${authority%%/*}"
    HOST="${authority%%:*}"
    PORT=443
    [[ "$authority" == *:* ]] && PORT="${authority##*:}"
    return 0
}

# The container's environment: the only place under /etc or /opt that holds the header.
render_env() {
    local value="${HEADER#*:}" grpc=off
    [[ "$PROTOCOL" == grpc ]] && grpc=on
    printf 'OTLP_HOST=%s\nOTLP_PORT=%s\nOTLP_LOGS_URI=%s/v1/logs\nOTLP_GRPC=%s\n' "$HOST" "$PORT" "$BASE_PATH" "$grpc"
    printf "OTLP_HEADER='%s %s'\n" "${HEADER%%:*}" "${value#"${value%%[! ]*}"}"
    printf 'HOST_NAME=%s\n' "$(hostname -f 2> /dev/null || hostname)"
}

# Writes the container's files, its environment and the egress name; only what changed.
write_files() {
    local name
    install -d -m 700 -o root -g root "$OBS_ETC_DIR"
    install -d -m 755 -o root -g root "$OBS_OPT_DIR" "$DEST" "$DEST/conf"
    install -d -m 700 -o "$CONTAINER_UID" -g "$CONTAINER_UID" "$DEST/state"
    for name in security-events.fluent-bit.conf security-events.lua; do
        write_if_changed 644 "$DEST/conf/$name" "$(cat "$OBS_TEMPLATE_DIR/$name")"
    done
    write_if_changed 644 "$DEST/docker-compose.yml" "$(sed -e "s|{{ADM_GID}}|$ADM_GID|" \
        -e "s|{{JOURNAL_GID}}|$JOURNAL_GID|" "$OBS_TEMPLATE_DIR/security-events.compose.template")"
    write_if_changed 600 "$OBS_ETC_DIR/security-events.env" "$(render_env)"
    write_if_changed 644 "$OBS_ETC_DIR/security-events.egress" "$HOST"
}

# Adds the endpoint to the host's egress allowlist.
configure_egress() {
    bash "$SCRIPT_DIR/configure-observability-egress.sh" --provider=security-events
    if [[ "$PORT" != 443 ]]; then
        log_warn "The egress allowlist opens 443/tcp only. For port $PORT on a public address, add tcp:<ip>:$PORT to DH_FIREWALL_EXTRA_EGRESS and run configure-firewall.sh --force"
    fi
}

# Starts the container, or recreates it when a file changed, and checks that it stays up.
start_container() {
    local -a args=(up -d)
    # A changed config file is not a change Compose can see.
    [[ "$changed" == true ]] && args+=(--force-recreate)
    docker compose -f "$DEST/docker-compose.yml" "${args[@]}"
    # A bad configuration ends the container within a second or two of its start.
    sleep 5
    [[ "$(docker inspect "$CONTAINER" --format '{{.State.Status}}' 2> /dev/null)" == running ]] ||
        die "$CONTAINER is not running - check: docker logs $CONTAINER"
}

main() {
    [[ "$EUID" -eq 0 ]] || die "This script must be run as root"
    validate_args
    check_host
    split_endpoint
    write_files
    configure_egress
    start_container
    log_info "Security events: $HOST:$PORT over $PROTOCOL, as host.name '$(hostname -f 2> /dev/null || hostname)'"
    log_info "Logs: docker logs $CONTAINER. Turn off: docker compose -f $DEST/docker-compose.yml down"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
