#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Install Traefik as Boundary Proxy
#
# Replaces system-level nginx with a Docker-based
# reverse proxy using the file provider.
#
# On existing servers with nginx installed, prompts
# to migrate site configs and SSL certs automatically.
#
# Usage: ./install-traefik.sh [--migrate-nginx=yes|no|abort]
#############################################

set -euo pipefail

# Environment-overridable paths (used by tests to redirect to temp dirs)
TRAEFIK_VERSION="${TRAEFIK_VERSION:-v3.8.3}"
TRAEFIK_DIR="${TRAEFIK_DIR:-/etc/traefik}"
TRAEFIK_DYNAMIC_DIR="${TRAEFIK_DYNAMIC_DIR:-${TRAEFIK_DIR}/dynamic}"
TRAEFIK_CERTS_DIR="${TRAEFIK_CERTS_DIR:-${TRAEFIK_DIR}/certs}"
NGINX_SITES_DIR="${NGINX_SITES_DIR:-/etc/nginx/sites-enabled}"
DOCKERHOSTING_SSL_DIR="${DOCKERHOSTING_SSL_DIR:-/etc/ssl/dockerhosting}"
DEPLOYED_APPS_DIR="${DEPLOYED_APPS_DIR:-/opt/apps}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="${TEMPLATE_DIR:-$(dirname "$SCRIPT_DIR")/templates}"
CLOUDFLARE_IPS_FILE="${CLOUDFLARE_IPS_FILE:-$TEMPLATE_DIR/traefik/cloudflare-ips.txt}"

# Parse flags
MIGRATE_NGINX=""
FORCE=false
for arg in "$@"; do
    case "$arg" in
        --migrate-nginx=*) MIGRATE_NGINX="${arg#*=}" ;;
        --force) FORCE=true ;;
    esac
done

# Set by main() when an already-running Traefik's deployed static config has
# drifted from the template (e.g. the Cloudflare IP list was updated). A
# drift reinstall must be unattended and must not rotate the dashboard
# password — see write_configs() and main().
DRIFT_REINSTALL=false

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# ── nginx detection ─────────────────────────────────────────────────────────

_nginx_is_present() {
    dpkg -l nginx 2> /dev/null | grep -q "^ii" && return 0
    systemctl is-active --quiet nginx 2> /dev/null && return 0
    return 1
}

# ── migration helpers ────────────────────────────────────────────────────────

_backup_nginx() {
    local backup_dir
    backup_dir="/root/nginx-backup-$(date +%Y%m%d-%H%M%S)"
    local nginx_version
    nginx_version=$(dpkg -l nginx 2> /dev/null | awk '/^ii/{print $3}' | head -1 || echo "unknown")
    cp -r /etc/nginx "$backup_dir"
    log_info "Backup: $backup_dir (nginx version: $nginx_version)"
    log_warn "Rollback: apt-get install nginx=$nginx_version && cp -r $backup_dir/ /etc/nginx/"
}

_stop_nginx() {
    log_info "Stopping nginx..."
    systemctl stop nginx 2> /dev/null || true
    systemctl disable nginx 2> /dev/null || true
}

# Process one nginx conf file. Appends to global MIGRATION_WARNINGS array.
_migrate_one_site() {
    local conf="$1"
    local domain port site_name cert_src

    domain=$(grep -oE 'server_name[[:space:]]+[^;]+' "$conf" 2> /dev/null | awk '{print $2}' | head -1 || true)
    port=$(grep -oE 'proxy_pass[[:space:]]+http://(127\.0\.0\.1|localhost):[0-9]+' "$conf" 2> /dev/null |
        grep -oE '[0-9]+$' | head -1 || true)

    if [[ -z "$domain" || "$domain" == "_" ]]; then
        log_warn "Skipping $conf — no server_name found"
        return 0
    fi

    if [[ -z "$port" ]]; then
        log_warn "No proxy_pass port in $conf"
        MIGRATION_WARNINGS+=("  ⚠  $(basename "$conf") — no proxy_pass port, create Traefik config manually")
        return 0
    fi

    site_name=$(echo "$domain" | tr '.' '-' | tr -cd '[:alnum:]-')
    log_info "Migrating: $domain → port $port"

    cert_src="$DOCKERHOSTING_SSL_DIR/$site_name"
    if [[ -d "$cert_src" ]]; then
        ln -sfn "$cert_src" "$TRAEFIK_CERTS_DIR/$site_name"
        log_info "  Linked certs: $cert_src"
    fi

    if grep -qE 'location[[:space:]]' "$conf" 2> /dev/null; then
        MIGRATION_WARNINGS+=("  ⚠  $(basename "$conf") — custom location blocks; add equivalent Traefik middleware manually")
    fi

    if grep -q 'limit_req' "$conf" 2> /dev/null; then
        MIGRATION_WARNINGS+=("  ⚠  $(basename "$conf") — limit_req detected; review rate-limit middleware in $TRAEFIK_DYNAMIC_DIR/middleware.yml")
    fi

    bash "$SCRIPT_DIR/add-traefik-site.sh" "$domain" "$port" "$site_name"
}

_migrate_nginx_sites() {
    [[ -d "$NGINX_SITES_DIR" ]] || return 0
    log_info "Migrating nginx site configs..."
    local conf
    while IFS= read -r -d '' conf; do
        _migrate_one_site "$conf"
    done < <(find "$NGINX_SITES_DIR" -maxdepth 1 -type f -print0 2> /dev/null || true)
}

_handle_certbot_cron() {
    [[ -f /etc/cron.d/certbot ]] || return 0
    MIGRATION_WARNINGS+=("  ⚠  /etc/cron.d/certbot — disable if using Traefik ACME: rm /etc/cron.d/certbot")
}

_remove_deployed_helpers() {
    [[ -d "$DEPLOYED_APPS_DIR" ]] || return 0
    log_info "Removing nginx helper scripts from deployed sites..."
    find "$DEPLOYED_APPS_DIR" -maxdepth 3 \( -name "nginx-reload" -o -name "nginx-status" \) \
        -print0 2> /dev/null |
        while IFS= read -r -d '' f; do
            rm -f "$f"
            log_info "  Removed: $f"
        done
}

_purge_nginx() {
    log_info "Uninstalling nginx..."
    apt-get purge nginx nginx-common -y
    apt-get autoremove -y
}

_print_migration_warnings() {
    [[ "${#MIGRATION_WARNINGS[@]}" -eq 0 ]] && return 0
    echo ""
    log_warn "══════════════════════════════════════════"
    log_warn "MANUAL ACTIONS REQUIRED after migration:"
    log_warn "══════════════════════════════════════════"
    local w
    for w in "${MIGRATION_WARNINGS[@]}"; do
        echo "$w"
    done
    echo ""
}

# ── migration orchestrator ───────────────────────────────────────────────────

migrate_from_nginx() {
    MIGRATION_WARNINGS=()
    log_info "Starting nginx → Traefik migration..."

    _backup_nginx
    _stop_nginx
    mkdir -p "$TRAEFIK_DYNAMIC_DIR" "$TRAEFIK_CERTS_DIR"
    _migrate_nginx_sites
    _handle_certbot_cron
    _remove_deployed_helpers
    _purge_nginx
    _print_migration_warnings

    log_info "Migration complete. nginx removed."
}

# ── prompt ───────────────────────────────────────────────────────────────────

check_nginx_migration() {
    _nginx_is_present || return 0

    echo ""
    log_warn "Existing nginx installation detected."
    echo "  Options:"
    echo "    1) Migrate to Traefik (stop nginx, migrate site configs + SSL certs, uninstall nginx)"
    echo "    2) Skip (leave nginx in place, do not install Traefik)"
    echo "    3) Abort"
    echo ""

    local choice="${MIGRATE_NGINX:-${DH_TRAEFIK_MIGRATE_NGINX:-}}"
    if [[ -z "$choice" && "${DH_NONINTERACTIVE:-}" == 1 ]]; then
        log_error "Non-interactive: nginx is installed — set DH_TRAEFIK_MIGRATE_NGINX=1 (migrate), 2 (skip) or 3 (abort)"
        exit 1
    fi
    if [[ -z "$choice" ]]; then
        read -r -p "Choice [1/2/3]: " choice
    fi

    case "$choice" in
        1 | yes) migrate_from_nginx ;;
        2 | no)
            log_info "Leaving nginx in place. Exiting."
            exit 0
            ;;
        3 | abort)
            log_error "Aborting."
            exit 1
            ;;
        *)
            log_error "Invalid choice '$choice'. Aborting."
            exit 1
            ;;
    esac
}

# ── install ──────────────────────────────────────────────────────────────────

DASHBOARD_PASSWORD=""
DASHBOARD_HASH=""

# mkpasswd (Debian package whois) produces bcrypt hashes; Traefik's
# basicAuth accepts them. bcrypt replaces apr1, an MD5-based scheme.
_ensure_mkpasswd() {
    command -v mkpasswd &> /dev/null && return 0
    log_info "Installing whois (provides mkpasswd for bcrypt password hashes)..."
    apt-get install -y whois > /dev/null || true
    command -v mkpasswd &> /dev/null || {
        log_error "mkpasswd not available — install the whois package"
        return 1
    }
}

# bcrypt hash of $1. The password reaches mkpasswd on stdin (printf is a
# shell builtin), never on a command line.
_bcrypt_hash() {
    printf '%s' "$1" | mkpasswd -m bcrypt -R 12 -s
}

generate_dashboard_password() {
    # openssl rand avoids the tr|head SIGPIPE that breaks set -euo pipefail
    DASHBOARD_PASSWORD=$(openssl rand -hex 20)
    DASHBOARD_HASH=$(_bcrypt_hash "$DASHBOARD_PASSWORD")
}

# Password from an existing credentials file; empty when there is none.
_existing_dashboard_password() {
    [[ -f "$TRAEFIK_DIR/dashboard-credentials" ]] || return 0
    grep "^password:" "$TRAEFIK_DIR/dashboard-credentials" | awk '{print $2}'
}

# Re-hashes the existing dashboard password with bcrypt when dashboard.yml
# still holds an apr1 hash — no password rotation, nothing for the operator
# to do.
upgrade_dashboard_hash() {
    [[ -f "$TRAEFIK_DYNAMIC_DIR/dashboard.yml" ]] || return 0
    # shellcheck disable=SC2016 # a literal "$apr1$", not an expansion
    grep -qF '$apr1$' "$TRAEFIK_DYNAMIC_DIR/dashboard.yml" || return 0
    _ensure_mkpasswd || return 1
    DASHBOARD_PASSWORD="$(_existing_dashboard_password)"
    if [[ -z "$DASHBOARD_PASSWORD" ]]; then
        log_warn "Dashboard uses an apr1 (MD5) hash but $TRAEFIK_DIR/dashboard-credentials has no password — re-run with --force to issue a new one"
        return 0
    fi
    DASHBOARD_HASH=$(_bcrypt_hash "$DASHBOARD_PASSWORD")
    write_dashboard_config
    log_info "Dashboard password re-hashed with bcrypt (password unchanged)"
}

write_dashboard_config() {
    local creds_file="$TRAEFIK_DIR/dashboard-credentials"

    # Write dynamic config with BasicAuth router for the dashboard
    cat > "$TRAEFIK_DYNAMIC_DIR/dashboard.yml" << EOF
---
# Traefik Dashboard - BasicAuth Protected
# Managed by dockerHosting - do not edit by hand
http:
  middlewares:
    dashboard-auth:
      basicAuth:
        users:
          - "admin:${DASHBOARD_HASH}"
  routers:
    dashboard:
      rule: "PathPrefix(\`/\`)"
      service: api@internal
      middlewares:
        - dashboard-auth
      entryPoints:
        - traefik
EOF
    chmod 640 "$TRAEFIK_DYNAMIC_DIR/dashboard.yml"

    # Store plaintext credentials for operator reference (root-only)
    cat > "$creds_file" << EOF
# Traefik Dashboard Credentials
# Generated: $(date)
# URL: http://<server-ip>:8080/dashboard/
username: admin
password: ${DASHBOARD_PASSWORD}
EOF
    chmod 600 "$creds_file"
    log_info "Dashboard credentials saved to $creds_file (root-readable only)"
}

prompt_firewall_8080() {
    command -v ufw &> /dev/null || return 0
    ufw status 2> /dev/null | grep -q "Status: active" || return 0

    echo ""
    log_warn "Traefik dashboard is bound to all interfaces on port 8080."
    log_warn "UFW is active — port 8080 is currently blocked from external access."
    echo "  Options:"
    echo "    1) Allow from a specific IP only (recommended)"
    echo "    2) Allow from anywhere (not recommended)"
    echo "    3) Leave blocked (access via SSH tunnel: ssh -L 8080:localhost:8080 user@server)"
    echo ""
    # DH_TRAEFIK_DASHBOARD_ACCESS answers up front: blocked | any | <IPv4[/cidr]>.
    # Non-interactive default: blocked.
    local choice src_ip=""
    case "${DH_TRAEFIK_DASHBOARD_ACCESS:-}" in
        any) choice=2 ;;
        blocked) choice=3 ;;
        "")
            if [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
                choice=3
            else
                read -r -p "Choice [1/2/3]: " choice
                echo
            fi
            ;;
        *)
            if [[ ! "$DH_TRAEFIK_DASHBOARD_ACCESS" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then
                log_error "DH_TRAEFIK_DASHBOARD_ACCESS must be blocked, any or an IPv4 address/CIDR"
                exit 1
            fi
            choice=1
            src_ip="$DH_TRAEFIK_DASHBOARD_ACCESS"
            ;;
    esac
    case "$choice" in
        1)
            if [[ -z "$src_ip" ]]; then
                read -r -p "Source IP address to allow: " src_ip
                echo
            fi
            if [[ -z "$src_ip" ]]; then
                log_warn "No IP entered — leaving port 8080 blocked."
            else
                ufw allow from "$src_ip" to any port 8080 proto tcp comment 'Traefik dashboard'
                log_info "Firewall: port 8080 allowed from $src_ip"
            fi
            ;;
        2)
            ufw allow 8080/tcp comment 'Traefik dashboard'
            log_warn "Firewall: port 8080 open to all — ensure dashboard credentials are strong!"
            ;;
        3 | *)
            log_info "Port 8080 remains blocked. SSH tunnel: ssh -L 8080:localhost:8080 user@server"
            ;;
    esac
}

# ── Cloudflare trusted IPs (static config, no file-provider hot-reload) ──────
#
# Traefik's forwardedHeaders.trustedIPs lives in the STATIC config, which
# Traefik only reads at startup — unlike the dynamic file provider, it can't
# be dropped into $TRAEFIK_DYNAMIC_DIR and picked up live. So the Cloudflare
# CIDR list is spliced into templates/traefik/traefik.yml at write_configs
# time, replacing the "# __CLOUDFLARE_TRUSTED_IPS__" marker under each
# entryPoint's trustedIPs: key.

# Emits one "- <cidr>" line per non-comment, non-blank line of
# $CLOUDFLARE_IPS_FILE, at the given indent.
_render_trusted_ips_block() {
    local indent="$1" ip
    while IFS= read -r ip; do
        [[ -z "$ip" || "$ip" == \#* ]] && continue
        printf '%s- %s\n' "$indent" "$ip"
    done < "$CLOUDFLARE_IPS_FILE"
}

# Renders the full static config to stdout: the traefik.yml template with
# every "# __CLOUDFLARE_TRUSTED_IPS__" marker line (one per entryPoint)
# expanded to the Cloudflare CIDR list. Used both to write the deployed
# config and, by config_drifted(), to detect when it needs rewriting.
render_traefik_config() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == *"__CLOUDFLARE_TRUSTED_IPS__"* ]]; then
            _render_trusted_ips_block "        "
        else
            printf '%s\n' "$line"
        fi
    done < "$TEMPLATE_DIR/traefik/traefik.yml"
}

# True (0) if the deployed traefik.yml differs from what the current
# template + Cloudflare IP file would render — e.g. after the IP list is
# re-vendored, or the template changes. main() uses this so a config change
# on an already-running host doesn't get stuck behind the image-tag check
# forever (the deploy-drift flaw: matching image tag alone used to mean
# "skip", even when the static config on disk was stale).
config_drifted() {
    [[ -f "$TRAEFIK_DIR/traefik.yml" ]] || return 0
    local expected actual
    expected="$(render_traefik_config)"
    actual="$(cat "$TRAEFIK_DIR/traefik.yml" 2> /dev/null || true)"
    [[ "$expected" == "$actual" ]] && return 1
    return 0
}

write_configs() {
    log_info "Writing Traefik static config..."
    render_traefik_config > "$TRAEFIK_DIR/traefik.yml"
    chmod 644 "$TRAEFIK_DIR/traefik.yml"

    sync_dynamic_configs

    # A drift-triggered reinstall re-renders the static config but must not
    # rotate the operator's existing dashboard password; it is re-hashed with
    # bcrypt so an old apr1 hash does not survive.
    if [[ "$DRIFT_REINSTALL" == true ]] && [[ -n "$(_existing_dashboard_password)" ]]; then
        log_info "Preserving existing dashboard credentials"
        DASHBOARD_PASSWORD="$(_existing_dashboard_password)"
        DASHBOARD_HASH=$(_bcrypt_hash "$DASHBOARD_PASSWORD")
        write_dashboard_config
    else
        generate_dashboard_password
        write_dashboard_config
    fi
}

# ── TLS policy (dynamic config, hot-reloaded) ────────────────────────────────

TLS_POLICY_CHANGED=false
TLS_POLICY_BACKUP="${TRAEFIK_DIR}/tls.yml.previous"
TLS_RELOAD_WAIT="${TLS_RELOAD_WAIT:-3}"

# Copies $1 over $2 when they differ (mode 644). Returns 1 when unchanged.
_install_if_changed() {
    local src="$1" dest="$2"
    [[ -f "$dest" ]] && cmp -s "$src" "$dest" && return 1
    cp "$src" "$dest.tmp"
    chmod 644 "$dest.tmp"
    mv "$dest.tmp" "$dest"
}

# DH_TRAEFIK_SNI_STRICT=yes turns strict SNI on (default off: it also
# refuses sites that use Traefik's built-in certificate).
_sni_strict() {
    case "${DH_TRAEFIK_SNI_STRICT:-no}" in
        yes | true | 1) echo true ;;
        *) echo false ;;
    esac
}

# The TLS policy template with sniStrict set from DH_TRAEFIK_SNI_STRICT.
render_tls_policy() {
    sed -E "s/^( *sniStrict:) .*/\1 $(_sni_strict)/" "$TEMPLATE_DIR/traefik/tls.yml"
}

# Brings the managed dynamic files (TLS policy, shared middleware) in line
# with the templates. Traefik hot-reloads them: no restart. The previous TLS
# policy is kept outside the watched directory so it can be restored.
sync_dynamic_configs() {
    local tls_dest="$TRAEFIK_DYNAMIC_DIR/tls.yml" rendered="$TRAEFIK_DIR/tls.yml.rendered"
    rm -f "$TLS_POLICY_BACKUP"
    [[ -f "$tls_dest" ]] && cp "$tls_dest" "$TLS_POLICY_BACKUP"
    render_tls_policy > "$rendered"
    if _install_if_changed "$rendered" "$tls_dest"; then
        TLS_POLICY_CHANGED=true
        log_info "TLS policy written: TLS 1.3 only, ML-KEM hybrid key exchange$([[ "$(_sni_strict)" == true ]] && echo ", strict SNI")"
    fi
    rm -f "$rendered"
    if _install_if_changed "$TEMPLATE_DIR/traefik/middleware.yml" "$TRAEFIK_DYNAMIC_DIR/middleware.yml"; then
        log_info "Shared middleware config updated"
    fi
}

# Every Host(`...`) served by the site configs, one per line.
_site_domains() {
    # shellcheck disable=SC2016 # backticks are literal Traefik rule syntax
    grep -ohE 'Host\(`[^`]+`\)' "$TRAEFIK_DYNAMIC_DIR"/*.yml 2> /dev/null |
        sed -E 's/Host\(`([^`]+)`\)/\1/' | sort -u || true
}

# One handshake against :443 with server name $1 (empty: no SNI); prints
# the openssl output.
_handshake() {
    local sni=(-noservername)
    [[ -n "$1" ]] && sni=(-servername "$1")
    shift
    openssl s_client -connect 127.0.0.1:443 "${sni[@]}" "$@" < /dev/null 2>&1 || true
}

# True when openssl output $1 shows a completed TLS 1.3 handshake. Note
# "Protocol: TLSv1.3" alone proves nothing: openssl prints it for a refused
# handshake too.
_tls13_ok() { grep -qE '^New, TLSv1\.3, Cipher is TLS_' <<< "$1"; }

# Checks the live TLS policy on :443. Returns 1 when Traefik could not build
# it (every handshake then fails) or, with strict SNI, when any site is
# refused; callers treat that as a broken policy and restore the old one.
verify_tls_policy() {
    local out domain domains
    domains="$(_site_domains)"
    domain="$(head -1 <<< "$domains")"

    out="$(_handshake "$domain" -tls1_3)"
    if ! _tls13_ok "$out"; then
        if [[ -z "$domain" && "$(_sni_strict)" == true ]] && grep -q "unrecognized name" <<< "$out"; then
            log_info "TLS policy loaded (strict SNI refuses a handshake with no server name). No site yet"
            return 0
        fi
        log_error "TLS policy check failed: no TLS 1.3 handshake${domain:+ for $domain}"
        return 1
    fi
    if grep -q "Negotiated TLS1.3 group: X25519MLKEM768" <<< "$out"; then
        log_info "TLS check${domain:+ ($domain)}: TLS 1.3 with X25519MLKEM768 (post-quantum hybrid)"
    else
        log_warn "TLS check${domain:+ ($domain)}: TLS 1.3 works but X25519MLKEM768 was not negotiated (this host's OpenSSL may predate 3.5)"
    fi
    out="$(_handshake "$domain" -tls1_2)"
    if grep -qE '^New, TLSv1\.2, Cipher is ' <<< "$out"; then
        log_warn "TLS check: TLS 1.2 is still accepted"
    fi

    # Strict SNI refuses any site without a certificate file of its own.
    if [[ "$(_sni_strict)" == true ]]; then
        local refused=()
        while IFS= read -r domain; do
            [[ -n "$domain" ]] || continue
            _tls13_ok "$(_handshake "$domain" -tls1_3)" || refused+=("$domain")
        done <<< "$domains"
        if [[ ${#refused[@]} -gt 0 ]]; then
            log_error "Strict SNI refuses: ${refused[*]} — give each a certificate file (certs/<site>/fullchain.pem + privkey.pem) or set DH_TRAEFIK_SNI_STRICT=no"
            return 1
        fi
    fi
    return 0
}

# After Traefik has reloaded a changed policy: verify it, and restore the
# previous one if Traefik could not build it.
check_tls_policy() {
    [[ "$TLS_POLICY_CHANGED" == true ]] && sleep "$TLS_RELOAD_WAIT"
    verify_tls_policy && return 0
    [[ "$TLS_POLICY_CHANGED" == true ]] || return 0
    if [[ -f "$TLS_POLICY_BACKUP" ]]; then
        cp "$TLS_POLICY_BACKUP" "$TRAEFIK_DYNAMIC_DIR/tls.yml"
        log_error "Restored the previous TLS policy — check: docker logs traefik"
    else
        rm -f "$TRAEFIK_DYNAMIC_DIR/tls.yml"
        log_error "Removed the new TLS policy (Traefik defaults apply) — check: docker logs traefik"
    fi
    return 1
}

# ── backend certificate verification (per site) ──────────────────────────────

# For every site config whose app lives in $DEPLOYED_APPS_DIR/<site>, find
# the site's CA and switch its backend from insecureSkipVerify to verified, and take the retry
# middleware out of a site file written while the template had it.
# Never fatal: a site whose certificate does not verify keeps its settings.
sync_backend_cas() {
    local config site
    for config in "$TRAEFIK_DYNAMIC_DIR"/*.yml; do
        [[ -f "$config" ]] || continue
        site="$(basename "$config" .yml)"
        case "$site" in middleware | dashboard | tls) continue ;; esac
        [[ -d "$DEPLOYED_APPS_DIR/$site" ]] || continue
        TRAEFIK_DYNAMIC_DIR="$TRAEFIK_DYNAMIC_DIR" TRAEFIK_CERTS_DIR="$TRAEFIK_CERTS_DIR" \
            DEPLOYED_APPS_DIR="$DEPLOYED_APPS_DIR" \
            bash "$SCRIPT_DIR/sync-traefik-backend-ca.sh" "$site" || true
        TRAEFIK_DYNAMIC_DIR="$TRAEFIK_DYNAMIC_DIR" bash "$SCRIPT_DIR/remove-traefik-retry.sh" "$site" || true
    done
}

# Upgrade an already-running, current Traefik in place: no restart.
upgrade_in_place() {
    log_info "Bringing the running Traefik's dynamic config up to date..."
    sync_dynamic_configs
    upgrade_dashboard_hash
    sync_backend_cas
    check_tls_policy
}

start_traefik() {
    log_info "Pulling traefik:${TRAEFIK_VERSION}..."
    docker pull "traefik:${TRAEFIK_VERSION}"
    docker rm -f traefik 2> /dev/null || true

    log_info "Starting Traefik container..."
    # --network host: required so that 127.0.0.1:PORT in site configs resolves
    # to the host's loopback where backend site containers expose their ports.
    # --userns=host: required because the Linux kernel forbids combining
    # userns-remap (daemon.json: "userns-remap":"default") with --network host.
    # Traefik is a trusted infra component; all tenant containers keep userns protection.
    docker run -d \
        --name traefik \
        --restart always \
        --network host \
        --userns=host \
        --cap-drop ALL \
        --cap-add NET_BIND_SERVICE \
        --security-opt no-new-privileges:true \
        -v /etc/traefik:/etc/traefik:ro \
        "traefik:${TRAEFIK_VERSION}"
}

verify_traefik() {
    log_info "Waiting for Traefik API..."
    local retries=15
    while [[ $retries -gt 0 ]]; do
        if curl -sf -u "admin:${DASHBOARD_PASSWORD}" http://127.0.0.1:8080/api/version > /dev/null 2>&1; then
            local ver
            ver=$(curl -sf -u "admin:${DASHBOARD_PASSWORD}" http://127.0.0.1:8080/api/version 2> /dev/null |
                grep -oP '"Version":"\K[^"]+' || echo "unknown")
            log_info "Traefik is running (version: $ver)"
            return 0
        fi
        retries=$((retries - 1))
        sleep 1
    done
    log_warn "Traefik API not responding after 15s — check: docker logs traefik"
}

main() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "This script must be run as root"
        exit 1
    fi

    local running_image already_running=false
    running_image=$(docker inspect traefik --format '{{.Config.Image}}' 2> /dev/null || true)
    if [[ "$running_image" == "traefik:${TRAEFIK_VERSION}" ]] &&
        docker inspect traefik --format '{{.State.Running}}' 2> /dev/null | grep -q "true"; then
        already_running=true
    fi

    if [[ "$FORCE" == false ]] && [[ "$already_running" == true ]]; then
        if config_drifted; then
            log_warn "Traefik ${TRAEFIK_VERSION} is running but its static config has drifted from the template — reinstalling non-interactively"
            DRIFT_REINSTALL=true
        else
            log_info "Traefik ${TRAEFIK_VERSION} is already running — no reinstall needed (use --force to reinstall)"
            upgrade_in_place || exit 1
            exit 0
        fi
    elif [[ "$FORCE" == false ]] && [[ "$running_image" == traefik:* ]]; then
        # Another version: replace the container, keep the dashboard password, ask nothing.
        log_info "Changing Traefik from ${running_image#traefik:} to ${TRAEFIK_VERSION} (the sites are offline for a few seconds)"
        DRIFT_REINSTALL=true
    fi

    log_info "Installing Traefik ${TRAEFIK_VERSION}..."
    if [[ "$DRIFT_REINSTALL" == true ]]; then
        log_info "Existing Traefik host — skipping nginx-migration check"
    else
        check_nginx_migration
    fi

    mkdir -p "$TRAEFIK_DYNAMIC_DIR" "$TRAEFIK_CERTS_DIR"
    chmod 750 "$TRAEFIK_DIR"

    _ensure_mkpasswd || exit 1
    write_configs
    start_traefik
    verify_traefik
    sync_backend_cas
    TLS_POLICY_CHANGED=true
    check_tls_policy || log_warn "Traefik is running without the dockerHosting TLS policy — fix it and re-run this script"
    if [[ "$DRIFT_REINSTALL" == true ]]; then
        log_info "Existing Traefik host — skipping firewall prompt (re-run with --force interactively to review firewall rules)"
    else
        prompt_firewall_8080
    fi

    echo ""
    log_info "════════════════════════════════════════════"
    log_info "Traefik ${TRAEFIK_VERSION} installation complete!"
    log_info "════════════════════════════════════════════"
    echo ""
    echo "  Dashboard: http://<server-ip>:8080/dashboard/"
    echo "  Username:  admin"
    echo "  Password:  ${DASHBOARD_PASSWORD}"
    echo ""
    log_warn "Save these credentials — the password is stored at:"
    log_warn "  ${TRAEFIK_DIR}/dashboard-credentials  (root-readable only)"
    echo ""
    echo "  Dynamic configs: $TRAEFIK_DYNAMIC_DIR/"
    echo "  SSL certs:       $TRAEFIK_CERTS_DIR/"
    echo ""
    echo "  Add a site:    /opt/dockerHosting/scripts/add-traefik-site.sh <domain> <port>"
    echo "  Remove a site: /opt/dockerHosting/scripts/remove-traefik-site.sh <domain>"
    echo ""
}

# Allow sourcing without running main (enables unit testing of individual functions)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
