#!/usr/bin/env bash
# deploy-site.sh — Deploy a new site (production via GCS or development via local files)
#
# Two modes:
#   production  — downloads all artifacts from GCS, no git access required
#   development — creates directory skeleton only; files are SFTP'd / copied manually
#
# Both modes create the system user, Docker network, permissions, Traefik routing,
# and log rotation. Only production mode downloads artifacts or installs the updater timer.
#
# Usage:
#   Interactive:       sudo ./deploy-site.sh
#   Production (CLI):  sudo ./deploy-site.sh --site-name <name> --gcs-key-file <path> [options]
#   Development (CLI): sudo ./deploy-site.sh --site-name <name> --mode development [options]
#
# Options:
#   --site-name <name>       Site name — alphanumeric + hyphens (required)
#   --mode <production|development>  Deployment mode (default: production)
#   --site-user <user>       System user for site files (default: <site-name>)
#   --deploy-dir <path>      Deployment directory (default: /opt/apps/<site-name>)
#   --domain <hostname>      Site hostname for Traefik routing
#   --kong-port <port>       Kong internal HTTPS port (default: auto-detect from 8443)
#   --apisix-port <port>     APISIX internal HTTPS port (default: the site's APISIX_HTTPS_PORT in .env,
#                            else the first free port from 8444 that no site's Kong or APISIX uses)
#   --gateway-live-port <port>  Port Traefik sends traffic to: the Kong port or the APISIX
#                            port (default: the site's GATEWAY_LIVE_PORT in .env, else the Kong port)
#   --create-user <yes|no>   Create dedicated system user (default: yes)
#   --setup-logrotate <yes|no> Set up log rotation (default: yes)
#   --setup-timer <yes|no>   Install systemd updater timer (default: yes for production, no for development)
#   --force                  Force container recreation and run all bootstrap hooks
#   --non-interactive        Skip all prompts
#   --gcs-bucket <url>       GCS bucket URL (default: gs://example-artifacts) [production only]
#   --gcs-prefix <path>      Optional subfolder prefix inside the bucket for shared-bucket deployments [production only]
#   --gcs-key-file <path>    Path to GCS service account JSON key file [production only, required]
#   --channel <name>         Release channel — branch name + qualifier, e.g. main-latest, main-1.2.3 (default: main-latest) [production only]
#   --ar-registry <host>     Artifact Registry hostname (default: europe-west2-docker.pkg.dev) [production only]
#   --artifact-aes-key-file <path>          AES-256 key file for artifact decryption (base64) [production only]
#   --artifact-signing-pub-key-file <path>  Signing public key(s) for artifact verification (PEM; ML-DSA-87, ECDSA P-384, legacy RSA) [production only]
#   --env-file <path>        Path to a KEY=VALUE file merged into .env after deploy-site's own
#                            keys are written. Blank lines and lines starting with '#' are ignored.
#                            Values overwrite anything already present in .env.
#   --env-set KEY=VALUE      Set a single .env key. May be repeated. Wins over --env-file and any
#                            existing .env value. Useful for re-running with the same flags but a
#                            different password / one-off override.

set -euo pipefail

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/gcs.sh
source "${SCRIPT_DIR}/lib/gcs.sh"

log_info() { echo -e "${GREEN}[INFO]${NC}  $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step() { echo -e "${BLUE}[STEP]${NC}  [$(_ts)] $1"; }
log_note() { echo -e "${CYAN}[NOTE]${NC}  $1"; }

check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "Run as root: sudo $0 $*"
        exit 1
    fi
}

display_banner() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║   dockerHosting — Site Deployment                ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""
}

# ── Port helpers ──────────────────────────────────────────────────────────────

# First free loopback gateway port at or above <start>. A port is taken when any site's .env
# holds it as KONG_HTTPS_PORT or APISIX_HTTPS_PORT (F2397: Kong and APISIX each need a port per
# site), when it is in <reserved> (space-separated, e.g. the Kong port of the site being
# deployed), or when something listens on it. <exclude_env_file> is the caller's own .env: its
# own ports do not count against it, so a redeploy keeps them.
find_next_kong_port() {
    local port="${1:-8443}"
    local exclude_env_file="${2:-}"
    local reserved="${3:-}"
    local apps_dir="${APPS_DIR:-/opt/apps}"
    local used=""
    if [[ -d "$apps_dir" ]]; then
        used=$(grep -rhE "^(KONG|APISIX)_HTTPS_PORT=" "$apps_dir/" 2> /dev/null |
            cut -d= -f2 | tr -d '"' | sort -n || true)
        # Exclude the caller's own .env so a redeploy of the same site does
        # not treat its previously-assigned port as "in use by someone else".
        if [[ -n "$exclude_env_file" && -f "$exclude_env_file" ]]; then
            local own_port
            while IFS= read -r own_port; do
                [[ -n "$own_port" ]] && used=$(echo "$used" | grep -vx "$own_port" || true)
            done < <(grep -E "^(KONG|APISIX)_HTTPS_PORT=" "$exclude_env_file" 2> /dev/null |
                cut -d= -f2 | tr -d '"')
        fi
    fi
    used="$used $reserved"
    while echo "$used" | tr ' ' '\n' | grep -qx "$port" ||
        ss -tlnp 2> /dev/null | awk '{print $4}' | grep -q ":${port}$"; do
        port=$((port + 1))
    done
    echo "$port"
}

# ── .env helpers ──────────────────────────────────────────────────────────────

_env_get() {
    local key="$1" file="$2"
    grep -E "^${key}=" "$file" 2> /dev/null | tail -1 | cut -d= -f2- | tr -d '"' || true
}

_env_set() {
    local key="$1" value="$2" file="$3"
    if grep -qE "^${key}=" "$file" 2> /dev/null; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        echo "${key}=${value}" >> "$file"
    fi
}

# Live gateway port (F2397). Kong and APISIX run side by side and Traefik points at one of them.
# The site's .env carries that choice in GATEWAY_LIVE_PORT (--gateway-live-port sets it); without
# it Traefik follows the Kong port, so nothing changes until the cutover. A redeploy must keep the
# choice, or the Traefik drift guard in step 7 would send traffic back to Kong.
# Sets GATEWAY_LIVE_PORT (empty unless chosen) and TRAEFIK_PORT, which step 7 and the
# replay command use. Needs KONG_PORT.
resolve_traefik_port() {
    local env_file="$1"
    if [[ -z "$GATEWAY_LIVE_PORT" && -f "$env_file" ]]; then
        GATEWAY_LIVE_PORT=$(_env_get "GATEWAY_LIVE_PORT" "$env_file")
    fi
    if [[ -n "$GATEWAY_LIVE_PORT" ]] &&
        { ! [[ "$GATEWAY_LIVE_PORT" =~ ^[0-9]+$ ]] || [[ "$GATEWAY_LIVE_PORT" -lt 1 || "$GATEWAY_LIVE_PORT" -gt 65535 ]]; }; then
        log_error "Invalid gateway live port: $GATEWAY_LIVE_PORT (must be 1–65535)"
        return 1
    fi
    TRAEFIK_PORT="${GATEWAY_LIVE_PORT:-$KONG_PORT}"
}

# The site's own APISIX loopback port (F2397), set in APISIX_PORT: --apisix-port, else the one
# already in the site's .env (a redeploy keeps it), else the first free port from 8444, never one
# that is another site's Kong or APISIX port or this site's Kong port. A host with one site gets
# 8444, which is what the compose overlay defaults to. Needs KONG_PORT.
resolve_apisix_port() {
    local env_file="$1"
    if [[ -z "$APISIX_PORT" && -f "$env_file" ]]; then
        APISIX_PORT=$(_env_get "APISIX_HTTPS_PORT" "$env_file")
    fi
    if [[ -z "$APISIX_PORT" ]]; then
        APISIX_PORT=$(find_next_kong_port 8444 "$env_file" "$KONG_PORT")
    fi
    if ! [[ "$APISIX_PORT" =~ ^[0-9]+$ ]] || [[ "$APISIX_PORT" -lt 1 || "$APISIX_PORT" -gt 65535 ]]; then
        log_error "Invalid APISIX port: $APISIX_PORT (must be 1–65535)"
        return 1
    fi
}

# Validate a .env key: letters/digits/underscore, leading non-digit.
_env_key_valid() {
    [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
}

# Merge a KEY=VALUE file into env_file via _env_set.
# Blank lines and '#' comments ignored. Surrounding "..." or '...' on the value
# is stripped. Invalid lines log a warning and are skipped.
_apply_env_file() {
    local file="$1" env_file="$2"
    [[ -f "$file" ]] || {
        log_error "--env-file not found: $file"
        exit 1
    }
    local line key value lineno=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            log_warn "--env-file ${file}:${lineno}: skipping line without '=' — '${line}'"
            continue
        fi
        key="${line%%=*}"
        value="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        if [[ "${#value}" -ge 2 ]]; then
            if [[ "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
                value="${value:1:${#value}-2}"
            elif [[ "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
                value="${value:1:${#value}-2}"
            fi
        fi
        if ! _env_key_valid "$key"; then
            log_warn "--env-file ${file}:${lineno}: skipping invalid key '${key}'"
            continue
        fi
        _env_set "$key" "$value" "$env_file"
    done < "$file"
}

# Apply --env-set KEY=VALUE pairs from EXTRA_ENV_SETS to env_file.
_apply_env_sets() {
    local env_file="$1" kv key value
    for kv in "${EXTRA_ENV_SETS[@]}"; do
        if [[ "$kv" != *=* ]]; then
            log_error "--env-set requires KEY=VALUE, got: '${kv}'"
            exit 1
        fi
        key="${kv%%=*}"
        value="${kv#*=}"
        if ! _env_key_valid "$key"; then
            log_error "--env-set: invalid key '${key}'"
            exit 1
        fi
        _env_set "$key" "$value" "$env_file"
    done
}

# Apply --env-file then --env-set so that CLI overrides win over file overrides,
# which both win over what deploy-site wrote earlier in step 6.
_apply_extra_envs() {
    local env_file="$1"
    if [[ -n "${EXTRA_ENV_FILE}" ]]; then
        log_info "Merging --env-file: ${EXTRA_ENV_FILE}"
        _apply_env_file "${EXTRA_ENV_FILE}" "${env_file}"
    fi
    if [[ "${#EXTRA_ENV_SETS[@]}" -gt 0 ]]; then
        log_info "Applying ${#EXTRA_ENV_SETS[@]} --env-set override(s)"
        _apply_env_sets "${env_file}"
    fi
}

# ── Artifact helpers ──────────────────────────────────────────────────────────

# Construct download URL from artifact storage config (JSON string)
_artifact_download_url() {
    local storage_json="$1" gcs_token="$2"
    python3 - "$storage_json" "$gcs_token" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')

if storage_type == 'local':
    # Local directory - no download needed
    print("LOCAL_DIRECTORY")
elif storage_type == 'gcs':
    bucket = storage['bucket'].lstrip('gs://')
    if 'path' in storage:
        path = storage['path']
    else:
        sys.exit("GCS storage requires 'path' field")
    print(f"https://storage.googleapis.com/{bucket}/{path}")
elif storage_type in ('http', 'https'):
    print(storage['url'])
else:
    sys.exit(f"Unsupported storage type: {storage_type}")
PYEOF
}

# Extract filename from artifact storage config (JSON string)
_artifact_filename() {
    local storage_json="$1"
    python3 - "$storage_json" << 'PYEOF'
import json, sys, os
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')

if storage_type == 'local':
    # For local directories, use the directory basename
    dir_path = storage['directory'].rstrip('/')
    print(os.path.basename(dir_path))
elif storage_type == 'gcs':
    if 'path' in storage:
        print(os.path.basename(storage['path']))
    else:
        sys.exit("GCS storage requires 'path' field")
elif storage_type in ('http', 'https'):
    print(os.path.basename(storage['url']))
PYEOF
}

# Check if storage config is a local directory
_artifact_is_local_directory() {
    local storage_json="$1"
    python3 - "$storage_json" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
if storage.get('type', 'gcs') == 'local' and 'directory' in storage:
    print("true")
else:
    print("false")
PYEOF
}

# Get local directory path from storage config
_artifact_local_path() {
    local storage_json="$1"
    python3 - "$storage_json" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
if storage.get('type') == 'local' and 'directory' in storage:
    print(storage['directory'])
else:
    sys.exit("Not a local directory storage config")
PYEOF
}

decrypt_artifact() {
    local bundle="$1" dest="$2" decrypt_sh="$3" secrets_dir="$4" signed="$5" encrypted="$6"
    local pub_key_file="${secrets_dir}/artifact_signing_public_key.pem"
    local aes_key_file="${secrets_dir}/artifact_aes_key.txt"

    if [[ "${encrypted}" == "true" && "${signed}" == "true" ]]; then
        if [[ -f "${pub_key_file}" && -f "${aes_key_file}" ]]; then
            ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${pub_key_file}")" \
            ARTIFACT_AES_KEY="$(cat "${aes_key_file}")" \
            SKIP_ENCRYPTION=false \
            SKIP_SIGNATURE=false \
                bash "${decrypt_sh}" --bundle "${bundle}" --out-tar "${dest}"
        else
            log_error "Artifact requires encryption and signing but keys not found"
            exit 1
        fi
    elif [[ "${encrypted}" == "true" ]]; then
        if [[ -f "${aes_key_file}" ]]; then
            ARTIFACT_AES_KEY="$(cat "${aes_key_file}")" \
            SKIP_ENCRYPTION=false \
            SKIP_SIGNATURE=true \
                bash "${decrypt_sh}" --bundle "${bundle}" --out-tar "${dest}"
        else
            log_error "Artifact requires encryption but AES key not found"
            exit 1
        fi
    elif [[ "${signed}" == "true" ]]; then
        if [[ -f "${pub_key_file}" ]]; then
            ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${pub_key_file}")" \
            SKIP_ENCRYPTION=true \
            SKIP_SIGNATURE=false \
                bash "${decrypt_sh}" --bundle "${bundle}" --out-tar "${dest}"
        else
            log_error "Artifact requires signing but public key not found"
            exit 1
        fi
    else
        SKIP_ENCRYPTION=true SKIP_SIGNATURE=true \
            bash "${decrypt_sh}" --bundle "${bundle}" --out-tar "${dest}"
    fi
}

# ── Systemd timer ─────────────────────────────────────────────────────────────

install_updater_timer() {
    local site_name="$1"
    local deploy_dir="$2"
    local svc_name="${site_name}-updater"
    local update_site="${SCRIPT_DIR}/lib/update-site.sh"

    cat > "/etc/systemd/system/${svc_name}.service" << EOF
[Unit]
Description=${site_name} — artifact updater
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${deploy_dir}
ExecStart=/bin/bash ${update_site} ${deploy_dir}
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${svc_name}
EOF

    # 15-minute poll with ±5 min random jitter (10-minute window)
    cat > "/etc/systemd/system/${svc_name}.timer" << EOF
[Unit]
Description=${site_name} — check for artifact updates every 15 minutes

[Timer]
OnBootSec=2min
OnCalendar=*:0/15
RandomizedDelaySec=300
AccuracySec=10
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now "${svc_name}.timer"
    log_info "Timer enabled: ${svc_name}.timer (every 15 min, ±5 min jitter)"
}

install_maintenance_timer() {
    local site_name="$1"
    local deploy_dir="$2"
    local svc_name="${site_name}-maintenance"
    local update_site="${SCRIPT_DIR}/lib/update-site.sh"

    cat > "/etc/systemd/system/${svc_name}.service" << EOF
[Unit]
Description=${site_name} — daily maintenance hooks (cert renewal, health checks)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${deploy_dir}
ExecStart=/bin/bash ${update_site} ${deploy_dir} --trigger update --skip-artifact-download --always-run-hooks
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${svc_name}
EOF

    cat > "/etc/systemd/system/${svc_name}.timer" << EOF
[Unit]
Description=${site_name} — run maintenance hooks daily

[Timer]
OnCalendar=*-*-* 03:05:00
RandomizedDelaySec=300
AccuracySec=60
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now "${svc_name}.timer"
    log_info "Timer enabled: ${svc_name}.timer (daily at 03:05)"
}

add_update_now_sudoers() {
    local site_user="$1" site_name="$2"
    local sudoers_file="/etc/sudoers.d/updater-${site_user}"
    cat > "$sudoers_file" << EOF
${site_user} ALL=(root) NOPASSWD: /usr/bin/systemctl start ${site_name}-updater.service
EOF
    chmod 0440 "$sudoers_file"
    chown root:root "$sudoers_file"
    visudo -c -f "$sudoers_file" 2> /dev/null || {
        rm -f "$sudoers_file"
        log_warn "sudoers validation failed"
    }
}

create_update_now_helper() {
    local site_name="$1" helpers_dir="$2" site_user="$3"
    mkdir -p "$helpers_dir"
    cat > "${helpers_dir}/update-now" << HELPER
#!/bin/bash
echo "[${site_name}] Triggering update check..."
sudo systemctl start ${site_name}-updater.service
echo "[${site_name}] Job started — follow logs:"
echo "  journalctl -fu ${site_name}-updater.service"
HELPER
    chmod +x "${helpers_dir}/update-now"
    chown "${site_user}:${site_user}" "${helpers_dir}/update-now"
}

# ── Argument parsing ──────────────────────────────────────────────────────────

parse_args() {
    NON_INTERACTIVE=false
    DEPLOY_MODE="production"
    SITE_NAME=""
    SITE_USER=""
    DEPLOY_DIR=""
    DOMAIN=""
    KONG_PORT=""
    APISIX_PORT=""
    GATEWAY_LIVE_PORT=""
    GCS_BUCKET="gs://example-artifacts"
    GCS_PREFIX=""
    GCS_KEY_FILE=""
    RELEASE_CHANNEL="main-latest"
    AR_REGISTRY="europe-west2-docker.pkg.dev"
    ARTIFACT_AES_KEY_FILE=""
    ARTIFACT_SIGNING_PUB_KEY_FILE=""
    CREATE_USER="yes"
    ADD_DOCKER_GROUP="no"
    SETUP_LOGROTATE="yes"
    SETUP_TIMER="" # defaulted in apply_defaults based on mode
    FORCE_BOOTSTRAP=false
    EXTRA_ENV_FILE=""
    EXTRA_ENV_SETS=()

    if [[ $# -eq 0 ]]; then return 0; fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --site-name)
                SITE_NAME="$2"
                shift 2
                ;;
            --mode)
                DEPLOY_MODE="$2"
                shift 2
                ;;
            --site-user)
                SITE_USER="$2"
                shift 2
                ;;
            --deploy-dir)
                DEPLOY_DIR="$2"
                shift 2
                ;;
            --domain)
                DOMAIN="$2"
                shift 2
                ;;
            --kong-port)
                KONG_PORT="$2"
                shift 2
                ;;
            --apisix-port)
                APISIX_PORT="$2"
                shift 2
                ;;
            --gateway-live-port)
                GATEWAY_LIVE_PORT="$2"
                shift 2
                ;;
            --gcs-bucket)
                GCS_BUCKET="$2"
                shift 2
                ;;
            --gcs-prefix)
                GCS_PREFIX="$2"
                shift 2
                ;;
            --gcs-key-file)
                GCS_KEY_FILE="$2"
                shift 2
                ;;
            --channel)
                RELEASE_CHANNEL="$2"
                shift 2
                ;;
            --ar-registry)
                AR_REGISTRY="$2"
                shift 2
                ;;
            --artifact-aes-key-file)
                ARTIFACT_AES_KEY_FILE="$2"
                shift 2
                ;;
            --artifact-signing-pub-key-file)
                ARTIFACT_SIGNING_PUB_KEY_FILE="$2"
                shift 2
                ;;
            --create-user)
                CREATE_USER="$2"
                shift 2
                ;;
            --setup-logrotate)
                SETUP_LOGROTATE="$2"
                shift 2
                ;;
            --setup-timer)
                SETUP_TIMER="$2"
                shift 2
                ;;
            --force)
                FORCE_BOOTSTRAP=true
                shift
                ;;
            --env-file)
                if [[ -z "${2:-}" ]]; then
                    log_error "--env-file requires a path argument"
                    exit 1
                fi
                EXTRA_ENV_FILE="$2"
                shift 2
                ;;
            --env-set)
                if [[ -z "${2:-}" || "$2" != *=* ]]; then
                    log_error "--env-set requires KEY=VALUE, got: '${2:-}'"
                    exit 1
                fi
                EXTRA_ENV_SETS+=("$2")
                shift 2
                ;;
            --non-interactive)
                NON_INTERACTIVE=true
                shift
                ;;
            --help | -h)
                grep '^#   ' "$0" | sed 's/^#   //'
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                echo "Run with --help for usage."
                exit 1
                ;;
        esac
    done

    [[ "$DEPLOY_MODE" == "production" || "$DEPLOY_MODE" == "development" ]] ||
        {
            log_error "--mode must be 'production' or 'development'"
            exit 1
        }

    # Auto non-interactive: production needs site-name + gcs-key-file; dev needs just site-name
    if [[ -n "$SITE_NAME" && "$DEPLOY_MODE" == "development" ]]; then NON_INTERACTIVE=true; fi
    if [[ -n "$SITE_NAME" && -n "$GCS_KEY_FILE" ]]; then NON_INTERACTIVE=true; fi

    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        [[ -n "$SITE_NAME" ]] || {
            log_error "--site-name required"
            exit 1
        }
        if [[ "$DEPLOY_MODE" == "production" ]]; then
            [[ -n "$GCS_KEY_FILE" ]] || {
                log_error "--gcs-key-file required in production mode"
                exit 1
            }
        fi
    fi
}

# ── Interactive gathering ─────────────────────────────────────────────────────

gather_interactive() {
    log_info "Please provide the following information:"
    echo ""

    while [[ -z "$SITE_NAME" ]]; do
        read -rp "Site name (alphanumeric + hyphens): " SITE_NAME
    done

    read -rp "System user for site [${SITE_NAME}]: " input
    SITE_USER="${input:-}"

    local default_dir="/opt/apps/${SITE_NAME}"
    read -rp "Deployment directory [${default_dir}]: " input
    DEPLOY_DIR="${input:-$default_dir}"

    read -rp "Site hostname for Traefik (e.g. example.com, optional): " DOMAIN

    echo ""
    log_info "Deployment mode:"
    echo "  [P] Production  — download artifacts from GCS (production server)"
    echo "  [D] Development — create skeleton only; copy files via SFTP (no GCS)"
    read -rp "Mode [P/d]: " input
    if [[ "${input,,}" == "d" ]]; then
        DEPLOY_MODE="development"
        log_info "Development mode selected"
    else
        DEPLOY_MODE="production"
        log_info "Production mode selected"
    fi

    if [[ "$DEPLOY_MODE" == "production" ]]; then
        echo ""
        log_info "GCS configuration:"
        read -rp "GCS bucket URL [${GCS_BUCKET}]: " input
        GCS_BUCKET="${input:-$GCS_BUCKET}"

        read -rp "GCS path prefix (optional, leave blank for bucket root) [${GCS_PREFIX}]: " input
        GCS_PREFIX="${input:-$GCS_PREFIX}"

        read -rp "Release channel [${RELEASE_CHANNEL}]: " input
        RELEASE_CHANNEL="${input:-$RELEASE_CHANNEL}"

        while [[ -z "$GCS_KEY_FILE" || ! -f "$GCS_KEY_FILE" ]]; do
            read -rp "Path to GCS service account JSON key file: " GCS_KEY_FILE
            [[ -f "$GCS_KEY_FILE" ]] || log_warn "File not found: $GCS_KEY_FILE"
        done

        echo ""
        log_info "Artifact decryption keys (required if artifacts are encrypted):"
        local input_key
        read -rp "Path to AES-256 key file (base64) [blank to skip]: " input_key
        if [[ -n "$input_key" ]]; then
            [[ -f "$input_key" ]] &&
                ARTIFACT_AES_KEY_FILE="$input_key" ||
                log_warn "File not found: $input_key — skipping"
        fi
        read -rp "Path to signing public key file (PEM) [blank to skip]: " input_key
        if [[ -n "$input_key" ]]; then
            [[ -f "$input_key" ]] &&
                ARTIFACT_SIGNING_PUB_KEY_FILE="$input_key" ||
                log_warn "File not found: $input_key — skipping"
        fi
    fi

    echo ""
    log_info "User setup:"
    read -rp "Create system user '${SITE_USER:-$SITE_NAME}' with nologin shell? [Y/n]: " input
    if [[ "${input,,}" == "n" ]]; then CREATE_USER="no"; fi

    if [[ "$CREATE_USER" == "yes" ]]; then
        echo ""
        log_warn "The docker group grants root-equivalent container access."
        log_note "Sudoers-based restricted access will be set up instead (recommended)."
        read -rp "Add user to docker group anyway? [y/N]: " input
        if [[ "${input,,}" == "y" ]]; then ADD_DOCKER_GROUP="yes"; fi
    fi
    return 0
}

# ── Apply defaults ────────────────────────────────────────────────────────────

apply_defaults() {
    SITE_NAME=$(echo "$SITE_NAME" | tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]-')
    SITE_USER="${SITE_USER:-$SITE_NAME}"
    DEPLOY_DIR="${DEPLOY_DIR:-/opt/apps/$SITE_NAME}"
    CREATE_USER="${CREATE_USER:-yes}"
    SETUP_LOGROTATE="${SETUP_LOGROTATE:-yes}"
    # Timer default: on for production (polls GCS), off for development (nothing to poll)
    if [[ -z "$SETUP_TIMER" ]]; then
        if [[ "$DEPLOY_MODE" == "development" ]]; then SETUP_TIMER="no"; else SETUP_TIMER="yes"; fi
    fi
    GCS_PREFIX="${GCS_PREFIX#/}"
    GCS_PREFIX="${GCS_PREFIX%/}"
    GCS_BASE="${GCS_BUCKET}${GCS_PREFIX:+/${GCS_PREFIX}}"
}

# ── Main ──────────────────────────────────────────────────────────────────────

main() {
    _DEPLOY_START=$(date +%s)
    display_banner
    check_root "$@"
    parse_args "$@"

    if [[ "$NON_INTERACTIVE" != "true" ]]; then
        gather_interactive
    fi
    apply_defaults

    [[ -n "$SITE_NAME" ]] || {
        log_error "Site name is required"
        exit 1
    }
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        [[ -n "$GCS_KEY_FILE" ]] || {
            log_error "GCS service account key required in production mode"
            exit 1
        }
        [[ -f "$GCS_KEY_FILE" ]] || {
            log_error "GCS key file not found: $GCS_KEY_FILE"
            exit 1
        }
    fi

    if [[ -n "$EXTRA_ENV_FILE" && ! -f "$EXTRA_ENV_FILE" ]]; then
        log_error "--env-file not found: $EXTRA_ENV_FILE"
        exit 1
    fi

    # Kong port. A redeploy of the same site must keep its previously
    # assigned port — otherwise .env drifts away from the (potentially
    # hand-customised) Traefik dynamic config and traffic 502s.
    local existing_env_file="$DEPLOY_DIR/.env"
    local existing_port=""
    if [[ -f "$existing_env_file" ]]; then
        existing_port=$(_env_get "KONG_HTTPS_PORT" "$existing_env_file")
    fi

    local suggested_port
    if [[ -n "$existing_port" && "$existing_port" =~ ^[0-9]+$ ]]; then
        suggested_port="$existing_port"
    else
        suggested_port=$(find_next_kong_port 8443 "$existing_env_file")
    fi

    if [[ -z "$KONG_PORT" ]]; then
        if [[ "$NON_INTERACTIVE" != "true" ]]; then
            echo ""
            if [[ -n "$existing_port" ]]; then
                log_info "Kong internal HTTPS port (existing assignment for this site):"
            else
                log_info "Kong internal HTTPS port (loopback only, Traefik proxies to this):"
            fi
            read -rp "Port [${suggested_port}]: " input
            KONG_PORT="${input:-$suggested_port}"
        else
            KONG_PORT="$suggested_port"
        fi
    fi

    resolve_traefik_port "$existing_env_file" || exit 1
    resolve_apisix_port "$existing_env_file" || exit 1

    # ── Deployment summary ────────────────────────────────────────────────────
    echo ""
    log_info "════════════════════════════════════════════"
    log_info "Deployment plan:"
    log_info "════════════════════════════════════════════"
    printf "  %-20s %s\n" "Mode:" "$DEPLOY_MODE"
    printf "  %-20s %s\n" "Site name:" "$SITE_NAME"
    printf "  %-20s %s\n" "Deploy dir:" "$DEPLOY_DIR"
    printf "  %-20s %s\n" "System user:" "$SITE_USER (nologin)"
    printf "  %-20s %s\n" "Kong port:" "$KONG_PORT"
    printf "  %-20s %s\n" "APISIX port:" "$APISIX_PORT"
    printf "  %-20s %s\n" "Traefik port:" "$TRAEFIK_PORT"
    printf "  %-20s %s\n" "Domain:" "${DOMAIN:-(not set)}"
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        printf "  %-20s %s\n" "GCS bucket:" "$GCS_BUCKET"
        [[ -n "$GCS_PREFIX" ]] && printf "  %-20s %s\n" "GCS prefix:" "$GCS_PREFIX"
        printf "  %-20s %s\n" "Channel:" "$RELEASE_CHANNEL"
        printf "  %-20s %s\n" "GCS key:" "$GCS_KEY_FILE"
        printf "  %-20s %s\n" "AES key:" "${ARTIFACT_AES_KEY_FILE:-(not set — encrypted artifacts will fail)}"
        printf "  %-20s %s\n" "Signing key:" "${ARTIFACT_SIGNING_PUB_KEY_FILE:-(not set — encrypted artifacts will fail)}"
        printf "  %-20s %s\n" "Updater timer:" "$SETUP_TIMER (15 min ±5)"
    fi
    printf "  %-20s %s\n" "Logrotate:" "$SETUP_LOGROTATE"
    log_info "════════════════════════════════════════════"
    echo ""

    if [[ "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "Proceed? [Y/n]: " input
        if [[ "${input,,}" == "n" ]]; then
            log_warn "Deployment cancelled"
            exit 0
        fi
    fi

    # ── Replay command ────────────────────────────────────────────────────────
    echo ""
    log_note "Replay command (save for disaster recovery):"
    echo ""
    printf "  sudo %s/deploy-site.sh \\\\\n" "$SCRIPT_DIR"
    printf "    --site-name '%s' \\\\\n" "$SITE_NAME"
    printf "    --mode '%s' \\\\\n" "$DEPLOY_MODE"
    if [[ "$SITE_USER" != "$SITE_NAME" ]]; then printf "    --site-user '%s' \\\\\n" "$SITE_USER"; fi
    printf "    --deploy-dir '%s' \\\\\n" "$DEPLOY_DIR"
    if [[ -n "$DOMAIN" ]]; then printf "    --domain '%s' \\\\\n" "$DOMAIN"; fi
    printf "    --kong-port '%s' \\\\\n" "$KONG_PORT"
    printf "    --apisix-port '%s' \\\\\n" "$APISIX_PORT"
    if [[ -n "$GATEWAY_LIVE_PORT" ]]; then printf "    --gateway-live-port '%s' \\\\\n" "$GATEWAY_LIVE_PORT"; fi
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        printf "    --gcs-bucket '%s' \\\\\n" "$GCS_BUCKET"
        if [[ -n "$GCS_PREFIX" ]]; then printf "    --gcs-prefix '%s' \\\\\n" "$GCS_PREFIX"; fi
        printf "    --channel '%s' \\\\\n" "$RELEASE_CHANNEL"
        printf "    --gcs-key-file '%s' \\\\\n" "$GCS_KEY_FILE"
        if [[ -n "$ARTIFACT_AES_KEY_FILE" ]]; then printf "    --artifact-aes-key-file '%s' \\\\\n" "$ARTIFACT_AES_KEY_FILE"; fi
        if [[ -n "$ARTIFACT_SIGNING_PUB_KEY_FILE" ]]; then printf "    --artifact-signing-pub-key-file '%s' \\\\\n" "$ARTIFACT_SIGNING_PUB_KEY_FILE"; fi
        if [[ -n "$EXTRA_ENV_FILE" ]]; then printf "    --env-file '%s' \\\\\n" "$EXTRA_ENV_FILE"; fi
        for _kv in "${EXTRA_ENV_SETS[@]}"; do printf "    --env-set '%s' \\\\\n" "$_kv"; done
        printf "    --setup-timer '%s'\n" "$SETUP_TIMER"
    else
        if [[ -n "$EXTRA_ENV_FILE" ]]; then printf "    --env-file '%s' \\\\\n" "$EXTRA_ENV_FILE"; fi
        for _kv in "${EXTRA_ENV_SETS[@]}"; do printf "    --env-set '%s' \\\\\n" "$_kv"; done
        printf "    --setup-logrotate '%s'\n" "$SETUP_LOGROTATE"
    fi
    echo ""

    # ════════════════════════════════════════════════════════════════════════
    # STEP 1: User management
    # ════════════════════════════════════════════════════════════════════════
    log_step "1/8  User management"

    if [[ "$CREATE_USER" == "yes" ]]; then
        if id "$SITE_USER" &> /dev/null; then
            log_info "User '$SITE_USER' already exists"
        else
            useradd -r -M -d "$DEPLOY_DIR" -s /usr/sbin/nologin "$SITE_USER"
            log_info "Created system user: $SITE_USER (nologin)"
        fi
        if [[ "$ADD_DOCKER_GROUP" == "yes" ]]; then
            usermod -aG docker "$SITE_USER"
            log_warn "Added $SITE_USER to docker group"
        fi
    else
        id "$SITE_USER" &> /dev/null ||
            {
                log_error "User '$SITE_USER' does not exist"
                exit 1
            }
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 2: Authenticate to GCS + fetch channel metadata (production only)
    # ════════════════════════════════════════════════════════════════════════
    local GCS_TOKEN=""
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        log_step "2/8  Authenticating to GCS and fetching channel metadata"

        log_info "Obtaining GCS access token..."
        GCS_TOKEN="$(_gcs_access_token "${GCS_KEY_FILE}")" ||
            {
                log_error "Failed to obtain GCS access token — check service account key"
                exit 1
            }

        log_info "Fetching ${GCS_BASE}/channels/${RELEASE_CHANNEL}.json..."
        CHANNEL_META="$(curl -fsSL \
            -H "Authorization: Bearer ${GCS_TOKEN}" \
            "$(_gcs_https_url "${GCS_BASE}/channels/${RELEASE_CHANNEL}.json")")"

        # Parse new structured infra metadata
        INFRA_JSON="$(echo "${CHANNEL_META}" | python3 -c "import json,sys; print(json.dumps(json.load(sys.stdin)['infra']))")"
        INFRA_HASH="$(echo "${INFRA_JSON}" | python3 -c "import json,sys; print(json.load(sys.stdin)['git_hash'])")"
        INFRA_SIGNED="$(echo "${INFRA_JSON}" | python3 -c "import json,sys; print(json.load(sys.stdin).get('signed', True))" | tr '[:upper:]' '[:lower:]')"
        INFRA_ENCRYPTED="$(echo "${INFRA_JSON}" | python3 -c "import json,sys; print(json.load(sys.stdin).get('encrypted', True))" | tr '[:upper:]' '[:lower:]')"
        INFRA_STORAGE="$(echo "${INFRA_JSON}" | python3 -c "import json,sys; d=json.load(sys.stdin); print(json.dumps({k:v for k,v in d.items() if k in ('type','bucket','path','directory','url')}))")"

        INFRA_ARTIFACT="$(_artifact_filename "${INFRA_STORAGE}")"
        INFRA_IS_LOCAL="$(_artifact_is_local_directory "${INFRA_STORAGE}")"
        INFRA_DOWNLOAD_URL="$(_artifact_download_url "${INFRA_STORAGE}" "${GCS_TOKEN}")"

        if [[ "${INFRA_IS_LOCAL}" == "true" ]]; then
            INFRA_LOCAL_PATH="$(_artifact_local_path "${INFRA_STORAGE}")"
            log_info "Channel metadata: infra=local directory at ${INFRA_LOCAL_PATH} (git_hash=${INFRA_HASH:0:12})"
        else
            log_info "Channel metadata: infra=${INFRA_ARTIFACT} (git_hash=${INFRA_HASH:0:12}, signed=${INFRA_SIGNED}, encrypted=${INFRA_ENCRYPTED})"
        fi
    else
        log_step "2/8  GCS channel metadata (skipped — development mode)"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 3: Deploy directory + infra setup
    # ════════════════════════════════════════════════════════════════════════
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        log_step "3/8  Deploy directory + infra artifact"

        mkdir -p "${DEPLOY_DIR}"
        mkdir -p "${DEPLOY_DIR}/artifact-cache"
        mkdir -p "${DEPLOY_DIR}/secrets"

        if [[ "${INFRA_IS_LOCAL}" == "true" ]]; then
            # Local directory mode - copy from existing filesystem location
            log_info "Using local infra directory: ${INFRA_LOCAL_PATH}"

            if [[ ! -d "${INFRA_LOCAL_PATH}" ]]; then
                log_error "Local infra directory does not exist: ${INFRA_LOCAL_PATH}"
                exit 1
            fi

            log_info "Copying infra from ${INFRA_LOCAL_PATH} to ${DEPLOY_DIR}..."
            cp -r "${INFRA_LOCAL_PATH}"/* "${DEPLOY_DIR}/"
            log_info "Infra copied from local directory"
        else
            # Download and extract infra artifact
            log_info "Downloading infra artifact..."
            local infra_tmp
            infra_tmp=$(mktemp /tmp/infra-XXXXXX.tar.gz.download)

            curl -fsSL --retry 3 --retry-delay 5 \
                -H "Authorization: Bearer ${GCS_TOKEN}" \
                -o "${infra_tmp}" \
                "${INFRA_DOWNLOAD_URL}"

            local decrypt_bootstrap="${SCRIPT_DIR}/lib/decrypt.sh"
            [[ -f "${decrypt_bootstrap}" ]] || {
                log_error "Bundled decrypt.sh missing: ${decrypt_bootstrap}"
                exit 1
            }

            if [[ "${INFRA_ENCRYPTED}" == "true" || "${INFRA_SIGNED}" == "true" ]]; then
                if [[ "${INFRA_ENCRYPTED}" == "true" && (-z "${ARTIFACT_AES_KEY_FILE}" || ! -f "${ARTIFACT_AES_KEY_FILE}") ]]; then
                    log_error "Infra artifact requires encryption but no AES key provided."
                    log_error "Re-run with: --artifact-aes-key-file <path>"
                    rm -f "${infra_tmp}"
                    exit 1
                fi
                if [[ "${INFRA_SIGNED}" == "true" && (-z "${ARTIFACT_SIGNING_PUB_KEY_FILE}" || ! -f "${ARTIFACT_SIGNING_PUB_KEY_FILE}") ]]; then
                    log_error "Infra artifact requires signing but no public key provided."
                    log_error "Re-run with: --artifact-signing-pub-key-file <path>"
                    rm -f "${infra_tmp}"
                    exit 1
                fi

                # Copy crypto keys to secrets directory before decryption
                if [[ -n "${ARTIFACT_AES_KEY_FILE}" && -f "${ARTIFACT_AES_KEY_FILE}" ]]; then
                    cp "${ARTIFACT_AES_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                    chmod 600 "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                    chown root:root "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                fi
                if [[ -n "${ARTIFACT_SIGNING_PUB_KEY_FILE}" && -f "${ARTIFACT_SIGNING_PUB_KEY_FILE}" ]]; then
                    cp "${ARTIFACT_SIGNING_PUB_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                    chmod 644 "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                    chown root:root "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                fi

                log_info "Verifying and decrypting infra artifact..."
                decrypt_artifact "${infra_tmp}" "${DEPLOY_DIR}/artifact-cache/${INFRA_ARTIFACT}" \
                    "${decrypt_bootstrap}" "${DEPLOY_DIR}/secrets" "${INFRA_SIGNED}" "${INFRA_ENCRYPTED}"
            else
                log_info "Staging infra artifact (unsigned, unencrypted)..."
                decrypt_artifact "${infra_tmp}" "${DEPLOY_DIR}/artifact-cache/${INFRA_ARTIFACT}" \
                    "${decrypt_bootstrap}" "${DEPLOY_DIR}/secrets" "false" "false"
            fi

            log_info "Extracting infra artifact to ${DEPLOY_DIR}..."
            tar -xzf "${DEPLOY_DIR}/artifact-cache/${INFRA_ARTIFACT}" -C "${DEPLOY_DIR}"
            rm -f "${infra_tmp}"
            log_info "Infra extracted"
        fi

        local gen_env="${DEPLOY_DIR}/infra/scripts/generate-env.sh"
        if [[ -f "${gen_env}" ]]; then
            log_info "Generating application secrets..."
            DEPLOY_DIR="${DEPLOY_DIR}" bash "${gen_env}"
        else
            log_warn "generate-env.sh not found at ${gen_env} — run it manually before starting the stack"
        fi
    else
        log_step "3/8  Deploy directory skeleton (development mode)"

        mkdir -p "${DEPLOY_DIR}"
        mkdir -p "${DEPLOY_DIR}/artifact-cache"
        mkdir -p "${DEPLOY_DIR}/infra"
        mkdir -p "${DEPLOY_DIR}/secrets"
        mkdir -p "${DEPLOY_DIR}/bin"

        # F491: Copy artifact crypto keys to secrets/ unconditionally — this must
        # happen in all modes (including development) so secrets-provision.sh can read
        # them directly from files rather than requiring .env embedding.  The copy inside
        # the INFRA_ENCRYPTED block above is retained for the pre-decryption ordering
        # requirement in production mode; this copy covers development mode.
        if [[ -n "${ARTIFACT_AES_KEY_FILE}" && -f "${ARTIFACT_AES_KEY_FILE}" ]]; then
            cp "${ARTIFACT_AES_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
            chmod 600 "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
            log_info "AES key      → secrets/artifact_aes_key.txt"
        fi
        if [[ -n "${ARTIFACT_SIGNING_PUB_KEY_FILE}" && -f "${ARTIFACT_SIGNING_PUB_KEY_FILE}" ]]; then
            cp "${ARTIFACT_SIGNING_PUB_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
            chmod 644 "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
            log_info "Signing key  → secrets/artifact_signing_public_key.pem"
        fi

        log_info "Skeleton created at ${DEPLOY_DIR}"
        log_note "Copy your docker-compose.yml and config directories into ${DEPLOY_DIR}/"
        log_note "Then run: sudo ${SCRIPT_DIR}/lib/update-site.sh ${DEPLOY_DIR} --trigger bootstrap"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 4: Ownership + permissions
    # ════════════════════════════════════════════════════════════════════════
    log_step "4/8  Ownership and permissions"

    chown -R "${SITE_USER}:${SITE_USER}" "$DEPLOY_DIR"

    chown root:root "${DEPLOY_DIR}/artifact-cache"
    chmod 755 "${DEPLOY_DIR}/artifact-cache"
    chown root:root "${DEPLOY_DIR}/secrets"
    chmod 700 "${DEPLOY_DIR}/secrets"

    log_info "artifact-cache: 755 root:root"
    log_info "secrets:  700 root:root"

    if [[ -f "$SCRIPT_DIR/scripts/setup-docker-permissions.sh" ]]; then
        bash "$SCRIPT_DIR/scripts/setup-docker-permissions.sh" "$SITE_USER" "$DEPLOY_DIR"
    fi
    if [[ -f "$SCRIPT_DIR/scripts/setup-docker-network.sh" ]]; then
        bash "$SCRIPT_DIR/scripts/setup-docker-network.sh" "$SITE_NAME"
    fi

    local log_dir="/var/log/${SITE_NAME}"
    mkdir -p "$log_dir"
    chown "${SITE_USER}:${SITE_USER}" "$log_dir"

    # ════════════════════════════════════════════════════════════════════════
    # STEP 5: Provision secrets (production only)
    # ════════════════════════════════════════════════════════════════════════
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        log_step "5/8  GCS service account key + crypto keys"

        local gcs_dest="${DEPLOY_DIR}/secrets/gcs_service_account.json"
        cp "$GCS_KEY_FILE" "$gcs_dest"
        chmod 600 "$gcs_dest"
        chown root:root "$gcs_dest"
        log_info "GCS key → secrets/gcs_service_account.json"

        # Crypto keys already copied in Step 3 for infra decryption; ensure they're in place
        if [[ -n "${ARTIFACT_AES_KEY_FILE}" && -f "${ARTIFACT_AES_KEY_FILE}" ]]; then
            if [[ ! -f "${DEPLOY_DIR}/secrets/artifact_aes_key.txt" ]]; then
                cp "${ARTIFACT_AES_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                chmod 600 "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                chown root:root "${DEPLOY_DIR}/secrets/artifact_aes_key.txt"
                log_info "AES key      → secrets/artifact_aes_key.txt"
            fi
        fi
        if [[ -n "${ARTIFACT_SIGNING_PUB_KEY_FILE}" && -f "${ARTIFACT_SIGNING_PUB_KEY_FILE}" ]]; then
            if [[ ! -f "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem" ]]; then
                cp "${ARTIFACT_SIGNING_PUB_KEY_FILE}" "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                chmod 644 "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                chown root:root "${DEPLOY_DIR}/secrets/artifact_signing_public_key.pem"
                log_info "Signing key  → secrets/artifact_signing_public_key.pem"
            fi
        fi

        log_info "Authenticating Docker to ${AR_REGISTRY}..."
        cat "${GCS_KEY_FILE}" | docker login "${AR_REGISTRY}" \
            --username _json_key \
            --password-stdin &&
            log_info "Docker registry auth OK" ||
            log_warn "Docker registry auth failed — check service account has Artifact Registry Reader role"
    else
        log_step "5/8  Secrets (skipped — development mode)"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 6: .env setup + artifact download (download is production only)
    # ════════════════════════════════════════════════════════════════════════
    if [[ "$DEPLOY_MODE" == "production" ]]; then
        log_step "6/8  Environment (.env) + artifact download"
    else
        log_step "6/8  Environment (.env)"
    fi

    local env_file="${DEPLOY_DIR}/.env"
    if [[ ! -f "$env_file" ]]; then touch "$env_file"; fi

    _env_set "COMPOSE_PROJECT_NAME" "$SITE_NAME" "$env_file"
    _env_set "KONG_HTTPS_PORT" "$KONG_PORT" "$env_file"
    _env_set "APISIX_HTTPS_PORT" "$APISIX_PORT" "$env_file"
    if [[ -n "$GATEWAY_LIVE_PORT" ]]; then _env_set "GATEWAY_LIVE_PORT" "$GATEWAY_LIVE_PORT" "$env_file"; fi
    _env_set "DEPLOY_MODE" "$DEPLOY_MODE" "$env_file"
    if [[ -n "$DOMAIN" ]]; then _env_set "SITE_HOSTNAME" "$DOMAIN" "$env_file"; fi
    if [[ "$DEPLOY_MODE" == "production" ]]; then _env_set "AR_REGISTRY" "$AR_REGISTRY" "$env_file"; fi

    chmod 600 "$env_file"
    chown root:root "$env_file"

    if [[ "$DEPLOY_MODE" == "production" ]]; then
        _env_set "GCS_BUCKET" "$GCS_BUCKET" "$env_file"
        _env_set "GCS_PREFIX" "$GCS_PREFIX" "$env_file"
        _env_set "RELEASE_CHANNEL" "$RELEASE_CHANNEL" "$env_file"
        _env_set "INFRA_HASH" "$INFRA_HASH" "$env_file"
        _env_set "INFRA_SIGNED" "$INFRA_SIGNED" "$env_file"
        _env_set "INFRA_ENCRYPTED" "$INFRA_ENCRYPTED" "$env_file"
        _env_set "INFRA_ARTIFACT" "./artifact-cache/${INFRA_ARTIFACT}" "$env_file"

        _apply_extra_envs "$env_file"

        log_info "Running initial artifact download and stack start..."
        local update_site="${SCRIPT_DIR}/lib/update-site.sh"
        [[ -f "${update_site}" ]] || {
            log_error "update-site.sh not found at ${update_site}"
            exit 1
        }

        local update_args="--trigger bootstrap --always-run-hooks"
        [[ "${FORCE_BOOTSTRAP}" == "true" ]] && update_args="${update_args} --force"

        bash "${update_site}" "${DEPLOY_DIR}" ${update_args} ||
            {
                log_error "update-site.sh failed — check logs above"
                exit 1
            }

        _defined_n=$(docker compose -f "${DEPLOY_DIR}/docker-compose.yml" config --services 2> /dev/null | grep -c . || true)
        _running_n=$(docker compose -f "${DEPLOY_DIR}/docker-compose.yml" ps --services --status running 2> /dev/null | grep -c . || true)
        _bad=$(docker compose -f "${DEPLOY_DIR}/docker-compose.yml" ps --format json 2> /dev/null |
            python3 -c "
import json, sys
bad = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        s = json.loads(line)
        n = s.get('Name') or s.get('Service', '')
        if s.get('State') != 'running' or s.get('Health') == 'unhealthy':
            bad.append(n)
    except: pass
print(' '.join(bad))
" 2> /dev/null || true)
        DEPLOY_STACK_OK=true
        if [[ "${_defined_n}" == "0" ]]; then
            log_error "Post-deploy health check: docker-compose.yml defines no services — stack not verifiable"
            DEPLOY_STACK_OK=false
        elif [[ "${_running_n}" == "0" ]]; then
            log_error "Post-deploy health check: NO services are running (expected ${_defined_n}) — stack failed to start"
            DEPLOY_STACK_OK=false
        elif [[ -n "${_bad}" ]]; then
            log_error "Post-deploy health check: unhealthy/failed services: ${_bad}"
            DEPLOY_STACK_OK=false
        elif [[ "${_running_n}" -lt "${_defined_n}" ]]; then
            # Some defined services are not running but none are unhealthy —
            # these are ephemeral/periodic jobs (cert-gen, rclone-sync, etc.)
            # that ran and exited cleanly.  Treat as informational.
            log_info "Post-deploy health check: ${_running_n}/${_defined_n} long-running services up (remainder are ephemeral jobs)"
        fi
    else
        _apply_extra_envs "$env_file"
        log_info ".env written with infrastructure settings"
        log_note "Copy site files to ${DEPLOY_DIR}/, then run: sudo ${SCRIPT_DIR}/lib/update-site.sh ${DEPLOY_DIR} --trigger bootstrap"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 7: Traefik routing
    # ════════════════════════════════════════════════════════════════════════
    log_step "7/8  Traefik routing"

    local traefik_script="$SCRIPT_DIR/scripts/add-traefik-site.sh"
    local traefik_port_script="$SCRIPT_DIR/scripts/update-traefik-port.sh"
    local traefik_dynamic_dir="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"
    local existing_traefik_config="$traefik_dynamic_dir/${SITE_NAME}.yml"

    # Drift guard: if a site config already exists but its upstream port
    # does not match TRAEFIK_PORT (GATEWAY_LIVE_PORT, else the Kong port; e.g. .env was
    # overridden, or the site was redeployed with --kong-port), surgically patch the port line before
    # offering the full rewrite prompt. Preserves hand customisations
    # (multi-host router rules, extra middlewares, TLS blocks).
    if [[ -n "$DOMAIN" && -f "$existing_traefik_config" && -x "$traefik_port_script" ]]; then
        local existing_traefik_port
        existing_traefik_port=$(grep -oE '127\.0\.0\.1:[0-9]+' "$existing_traefik_config" 2> /dev/null |
            head -1 | cut -d: -f2)
        if [[ -n "$existing_traefik_port" && "$existing_traefik_port" != "$TRAEFIK_PORT" ]]; then
            log_warn "Traefik config port (${existing_traefik_port}) differs from the live gateway port (${TRAEFIK_PORT})"
            log_info "Reconciling in place — customisations preserved"
            TRAEFIK_DYNAMIC_DIR="$traefik_dynamic_dir" \
                bash "$traefik_port_script" "$SITE_NAME" "$TRAEFIK_PORT" || true
        fi
    fi

    if [[ -n "$DOMAIN" ]]; then
        local traefik_cmd="sudo ${traefik_script} ${DOMAIN} ${TRAEFIK_PORT} ${SITE_NAME}"
        log_info "Suggested Traefik command:"
        echo ""
        echo "    $traefik_cmd"
        echo ""
        if [[ "$NON_INTERACTIVE" != "true" ]]; then
            read -rp "  [Y] Run now  [e] Edit  [n] Skip  [Y/e/n]: " input
            case "${input,,}" in
                "" | y)
                    [[ -f "$traefik_script" ]] && bash "$traefik_script" "$DOMAIN" "$TRAEFIK_PORT" "$SITE_NAME" ||
                        log_warn "add-traefik-site.sh not found"
                    ;;
                e)
                    read -rp "  Domain [${DOMAIN}]: " ed
                    DOMAIN="${ed:-$DOMAIN}"
                    read -rp "  Port   [${TRAEFIK_PORT}]: " ep
                    TRAEFIK_PORT="${ep:-$TRAEFIK_PORT}"
                    if [[ -f "$traefik_script" ]]; then
                        bash "$traefik_script" "$DOMAIN" "$TRAEFIK_PORT" "$SITE_NAME"
                    else log_warn "add-traefik-site.sh not found"; fi
                    ;;
                n) log_note "Skipping Traefik — run manually: $traefik_cmd" ;;
            esac
        else
            log_note "Non-interactive: run Traefik manually: $traefik_cmd"
        fi
    else
        log_note "No domain set — Traefik routing skipped"
    fi

    # Verified backend TLS: when the site has its own CA, Traefik checks the
    # backend certificate against it instead of skipping verification.
    local sync_ca_script="$SCRIPT_DIR/scripts/sync-traefik-backend-ca.sh"
    if [[ -f "$traefik_dynamic_dir/${SITE_NAME}.yml" && -f "$sync_ca_script" ]]; then
        TRAEFIK_DYNAMIC_DIR="$traefik_dynamic_dir" \
            bash "$sync_ca_script" "$SITE_NAME" --deploy-dir "$DEPLOY_DIR" ||
            log_note "Backend CA not applied yet — it is retried on every update-site.sh run"
    fi

    # Live gateway (F2397): update-site.sh ran the site's post-start hook before the Traefik file
    # above existed, and that hook may have switched the site to APISIX (GATEWAY_LIVE_PORT in the
    # .env). Point Traefik at the live port now; the same check and revert as on every update.
    local sync_gateway_script="$SCRIPT_DIR/scripts/sync-traefik-gateway-port.sh"
    if [[ -f "$traefik_dynamic_dir/${SITE_NAME}.yml" && -f "$sync_gateway_script" && -f "$env_file" ]]; then
        TRAEFIK_DYNAMIC_DIR="$traefik_dynamic_dir" bash "$sync_gateway_script" "$DEPLOY_DIR" ||
            log_note "Gateway port not applied yet — it is retried on every update-site.sh run"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # STEP 8: Log rotation + systemd updater timer
    # ════════════════════════════════════════════════════════════════════════
    log_step "8/8  Log rotation + systemd updater timer"

    if [[ "$SETUP_LOGROTATE" == "yes" && -f "$SCRIPT_DIR/scripts/setup-logrotate.sh" ]]; then
        bash "$SCRIPT_DIR/scripts/setup-logrotate.sh" "$SITE_NAME" "$DEPLOY_DIR" "$SITE_USER"
    fi

    if [[ "$SETUP_TIMER" == "yes" ]]; then
        install_updater_timer "$SITE_NAME" "$DEPLOY_DIR"
        install_maintenance_timer "$SITE_NAME" "$DEPLOY_DIR"
        add_update_now_sudoers "$SITE_USER" "$SITE_NAME" || true
        create_update_now_helper "$SITE_NAME" "${DEPLOY_DIR}/bin" "$SITE_USER"
        log_info "Immediate check: ${DEPLOY_DIR}/bin/update-now"
    fi

    # ════════════════════════════════════════════════════════════════════════
    # Summary
    # ════════════════════════════════════════════════════════════════════════
    echo ""
    log_info "════════════════════════════════════════════"
    log_info "Deployment complete!"
    log_info "════════════════════════════════════════════"
    echo ""
    printf "  %-20s %s\n" "Mode:" "$DEPLOY_MODE"
    printf "  %-20s %s\n" "Site:" "$SITE_NAME"
    printf "  %-20s %s\n" "Directory:" "$DEPLOY_DIR"
    printf "  %-20s %s\n" "System user:" "$SITE_USER (nologin)"
    if [[ -n "$DOMAIN" ]]; then
        printf "  %-20s %s\n" "Domain:" "$DOMAIN"
    fi
    printf "  %-20s %s\n" "Kong port:" "$KONG_PORT"
    printf "  %-20s %s\n" "Elapsed:" "$(($(date +%s) - _DEPLOY_START))s"
    echo ""
    log_info "Next steps:"
    if [[ "$DEPLOY_MODE" == "development" ]]; then
        echo "  1. Copy files:  scp/sftp docker-compose.yml + infra/ → ${DEPLOY_DIR}/"
        echo "  2. Edit .env:   ${DEPLOY_DIR}/.env  (add app secrets as needed)"
        echo "  3. Start:       sudo ${SCRIPT_DIR}/lib/update-site.sh ${DEPLOY_DIR} --trigger bootstrap"
    else
        if [[ "${DEPLOY_STACK_OK:-true}" == "true" ]]; then
            echo "  1. Stack is running — update-site.sh downloaded artifacts and started services"
        else
            echo "  1. *** Stack is NOT fully running — review the health-check errors above and"
            echo "         run: sudo ${SCRIPT_DIR}/lib/update-site.sh ${DEPLOY_DIR} --trigger bootstrap --force"
        fi
        echo "  2. Review .env: ${DEPLOY_DIR}/.env"
        if [[ "$SETUP_TIMER" == "yes" ]]; then
            echo "  3. Updates:     ${DEPLOY_DIR}/bin/update-now  (timer also runs every 15 min)"
        fi
    fi
    echo ""
    [[ "${DEPLOY_STACK_OK:-true}" == "true" ]] || exit 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
