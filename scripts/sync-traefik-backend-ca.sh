#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Make Traefik verify a site's backend certificate against the site's CA.
#
# Traefik reaches each site over https://127.0.0.1:<port>. Without the
# site's CA it cannot check that certificate, so the site config carries
# insecureSkipVerify. This script finds the CA, proves the backend
# certificate verifies against it, installs it for Traefik and swaps
# insecureSkipVerify for rootCAs in the site's transport. Run again after a
# CA rotation: the new CA (or old+new bundle) replaces the old one.
#
# Where the CA comes from, first match wins:
#   1. --ca-file <path>
#   2. TRAEFIK_BACKEND_CA in <deploy-dir>/.env — a file path (relative to the
#      deploy dir) or volume:<docker-volume>/<path-inside-volume>
#   3. the Docker volume <project>_tls_certs, file ca/ca.crt, where <project>
#      is COMPOSE_PROJECT_NAME from .env or the deploy dir's name
#   4. a CA installed earlier at certs/<site>/backend-ca.pem
#
# Usage: ./sync-traefik-backend-ca.sh <site-name> [--deploy-dir <dir>]
#                                     [--ca-file <path>] [--no-probe]
#
# Exit codes:
#   0  CA installed, already in sync, or the site has no CA (warned)
#   1  usage error or missing site config
#   2  CA found but not applied: the backend certificate did not verify
#      against it, or the site config has no transport this script can edit
#############################################

set -euo pipefail

TRAEFIK_DYNAMIC_DIR="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"
TRAEFIK_CERTS_DIR="${TRAEFIK_CERTS_DIR:-/etc/traefik/certs}"
DEPLOYED_APPS_DIR="${DEPLOYED_APPS_DIR:-/opt/apps}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

SITE_NAME=""
DEPLOY_DIR=""
CA_FILE=""
PROBE=true
WORK_DIR=""

_usage() {
    echo "Usage: $0 <site-name> [--deploy-dir <dir>] [--ca-file <path>] [--no-probe]"
}

_parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --deploy-dir)
                DEPLOY_DIR="${2:-}"
                shift 2
                ;;
            --ca-file)
                CA_FILE="${2:-}"
                shift 2
                ;;
            --no-probe)
                PROBE=false
                shift
                ;;
            -*)
                log_error "Unknown option: $1"
                _usage
                return 1
                ;;
            *)
                if [[ -n "$SITE_NAME" ]]; then
                    log_error "Unexpected argument: $1"
                    _usage
                    return 1
                fi
                SITE_NAME="$1"
                shift
                ;;
        esac
    done
    if [[ -z "$SITE_NAME" ]]; then
        _usage
        return 1
    fi
    if [[ ! "$SITE_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
        log_error "Invalid site name: $SITE_NAME"
        return 1
    fi
    DEPLOY_DIR="${DEPLOY_DIR:-$DEPLOYED_APPS_DIR/$SITE_NAME}"
}

# Value of KEY in the deploy dir's .env, quotes stripped; empty if absent.
_dotenv_get() {
    local key="$1" env_file="$DEPLOY_DIR/.env"
    [[ -f "$env_file" ]] || return 0
    grep -E "^${key}=" "$env_file" 2> /dev/null | tail -1 | cut -d= -f2- |
        sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Prints the host path of <path> inside Docker volume <name>; fails if absent.
_volume_file() {
    local volume="$1" inner="$2" mountpoint
    mountpoint="$(docker volume inspect -f '{{.Mountpoint}}' "$volume" 2> /dev/null)" || return 1
    [[ -n "$mountpoint" && -f "$mountpoint/$inner" ]] || return 1
    echo "$mountpoint/$inner"
}

# Prints the path of the site's CA file; returns 1 when the site has none.
# Messages go to stderr: stdout is the result.
_find_ca() {
    local spec project
    if [[ -n "$CA_FILE" ]]; then
        [[ -f "$CA_FILE" ]] || {
            log_error "CA file not found: $CA_FILE" >&2
            return 1
        }
        echo "$CA_FILE"
        return 0
    fi

    spec="$(_dotenv_get TRAEFIK_BACKEND_CA)"
    if [[ -n "$spec" ]]; then
        if [[ "$spec" == volume:* ]]; then
            spec="${spec#volume:}"
            _volume_file "${spec%%/*}" "${spec#*/}" && return 0
        else
            [[ "$spec" == /* ]] || spec="$DEPLOY_DIR/$spec"
            [[ -f "$spec" ]] && echo "$spec" && return 0
        fi
        log_warn "TRAEFIK_BACKEND_CA is set but nothing was found at it" >&2
        return 1
    fi

    project="$(_dotenv_get COMPOSE_PROJECT_NAME)"
    project="${project:-${DEPLOY_DIR##*/}}"
    _volume_file "${project}_tls_certs" "ca/ca.crt" && return 0

    [[ -f "$TRAEFIK_CERTS_DIR/$SITE_NAME/backend-ca.pem" ]] &&
        echo "$TRAEFIK_CERTS_DIR/$SITE_NAME/backend-ca.pem" && return 0
    return 1
}

# Checks that $1 holds only PEM certificates and warns about RSA ones.
_check_ca_file() {
    local ca="$1" n i
    n="$(grep -c -- '-----BEGIN CERTIFICATE-----' "$ca" || true)"
    if [[ "$n" -eq 0 ]] || grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$ca"; then
        log_error "$ca is not a PEM certificate file (or contains a private key)"
        return 1
    fi
    awk -v dir="$WORK_DIR" '/-----BEGIN CERTIFICATE-----/ { f = dir "/ca." ++n ".pem" } f { print > f }
        /-----END CERTIFICATE-----/ { close(f); f = "" }' "$ca"
    for ((i = 1; i <= n; i++)); do
        openssl x509 -in "$WORK_DIR/ca.$i.pem" -noout 2> /dev/null || {
            log_error "$ca: certificate $i does not parse"
            return 1
        }
        if openssl x509 -in "$WORK_DIR/ca.$i.pem" -noout -text 2> /dev/null | grep -q "Public Key Algorithm: rsaEncryption"; then
            log_warn "CA certificate '$(openssl x509 -in "$WORK_DIR/ca.$i.pem" -noout -subject 2> /dev/null)' uses RSA — deprecated, reissue it as ECDSA P-384"
        fi
    done
}

# Upstream port from the site config (first https://127.0.0.1:<port>).
_backend_port() {
    grep -oE '127\.0\.0\.1:[0-9]+' "$1" 2> /dev/null | head -1 | cut -d: -f2
}

# Proves the backend certificate verifies against CA $2 on port $1.
_probe_backend() {
    local port="$1" ca="$2"
    if ! openssl s_client -connect "127.0.0.1:$port" -CAfile "$ca" -verify_return_error \
        -verify_ip 127.0.0.1 < /dev/null > "$WORK_DIR/probe.log" 2>&1; then
        log_warn "Backend 127.0.0.1:$port does not present a certificate that verifies against this CA:"
        grep -E "verify error|errno|Connection refused|error:" "$WORK_DIR/probe.log" | head -3 | sed 's/^/        /' || true
        return 1
    fi
    if ! openssl s_client -connect "127.0.0.1:$port" -tls1_3 < /dev/null > /dev/null 2>&1; then
        log_warn "Backend 127.0.0.1:$port does not accept TLS 1.3 — raise its minimum TLS version"
    fi
}

# Rewrites the <site>-transport block of config $1 to trust CA path $2 and
# records the CA fingerprint $3 (any content change makes Traefik reload the
# file — it does not watch the certificate files themselves).
_apply_root_ca() {
    local config="$1" ca_path="$2" fp="$3" tmp
    tmp="$(mktemp "${config}.XXXXXX")"
    if ! awk -v transport="${SITE_NAME}-transport:" -v ca="$ca_path" -v fp="$fp" '
        function indent(s) { match(s, /^ */); return RLENGTH }
        /^# backend-ca-sha256: / { next }
        {
            line = $0; stripped = line; sub(/^ +/, "", stripped)
            if (in_t && stripped != "" && indent(line) <= t_indent) in_t = 0
            if (stripped == transport) { in_t = 1; t_indent = indent(line); print; next }
            if (in_t && stripped ~ /^insecureSkipVerify:/) {
                pad = substr(line, 1, indent(line))
                print pad "rootCAs:"; print pad "  - " ca; done = 1; next
            }
            if (in_t && stripped ~ /^rootCAs:/) { has_roots = 1 }
            print
        }
        END { print "# backend-ca-sha256: " fp; exit (done || has_roots) ? 0 : 3 }
    ' "$config" > "$tmp"; then
        rm -f "$tmp"
        log_warn "$config has no '${SITE_NAME}-transport' with insecureSkipVerify or rootCAs — add rootCAs: [$ca_path] to its serversTransport by hand"
        return 1
    fi
    chmod 644 "$tmp"
    mv "$tmp" "$config"
}

main() {
    _parse_args "$@" || exit 1

    local config="$TRAEFIK_DYNAMIC_DIR/${SITE_NAME}.yml"
    if [[ ! -f "$config" ]]; then
        log_error "Traefik config not found: $config — add the site first (add-traefik-site.sh)"
        exit 1
    fi

    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT

    local ca
    if ! ca="$(_find_ca)"; then
        if grep -q "insecureSkipVerify: true" "$config"; then
            log_warn "$SITE_NAME: no backend CA found — Traefik does not verify this site's backend certificate."
            log_warn "  Provide one with --ca-file, or TRAEFIK_BACKEND_CA in $DEPLOY_DIR/.env"
        fi
        exit 0
    fi
    _check_ca_file "$ca" || exit 2

    local port
    port="$(_backend_port "$config")"
    if [[ "$PROBE" == true ]]; then
        if [[ -z "$port" ]]; then
            log_warn "$SITE_NAME: no 127.0.0.1:<port> upstream in $config — cannot check the backend"
            exit 2
        fi
        _probe_backend "$port" "$ca" || {
            log_warn "$SITE_NAME: backend CA NOT applied; the site keeps its current backend TLS settings"
            exit 2
        }
    fi

    local dest="$TRAEFIK_CERTS_DIR/$SITE_NAME/backend-ca.pem" fp
    fp="$(openssl dgst -sha256 -r "$ca" | awk '{print $1}')"
    if [[ -f "$dest" ]] && cmp -s "$ca" "$dest" &&
        grep -q "^# backend-ca-sha256: $fp$" "$config" && ! grep -q "insecureSkipVerify: true" "$config"; then
        log_info "$SITE_NAME: backend CA already in place and verified"
        exit 0
    fi

    mkdir -p "$TRAEFIK_CERTS_DIR/$SITE_NAME"
    if [[ "$ca" != "$dest" ]]; then
        cp "$ca" "$dest.tmp"
        chmod 644 "$dest.tmp"
        mv "$dest.tmp" "$dest"
    fi
    _apply_root_ca "$config" "$dest" "$fp" || exit 2
    log_info "$SITE_NAME: Traefik now verifies the backend certificate against $dest"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
