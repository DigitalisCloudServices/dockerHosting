#!/usr/bin/env bash
# lib/update-site.sh
#
# Generic site updater — pulls the latest artifacts from GCS and restarts
# stale Docker services.  Called by the systemd timer on every poll cycle
# and by deploy-site.sh on first bootstrap.
#
# The server has no knowledge of GitHub, git, or the build process — only a
# GCS service account key.  Artifact types are declared in the GCS channel
# metadata (e.g. main-latest.json):
#
#   infra   — docker-compose.yml, nginx, Kong, scripts (extracted to project root)
#   others  — arbitrary named artifacts bind-mounted into containers as
#             /run/artifact.tar.gz.  Which services consume which artifact is
#             declared via a Docker label on the service:
#               labels:
#                 artifact: <name>
#
# Usage:
#   lib/update-site.sh <deploy-dir> [options]
#
# Options:
#   --trigger <bootstrap|update>  Lifecycle hook trigger (default: update)
#   --pull-only                   Download artifacts but do not restart containers
#   --skip-artifact-download      Use cached artifacts; skip GCS (combine with --force to restart)
#   --force                       Force-recreate all containers even if up to date
#   --dry-run                     Report staleness but make no changes
#
# Blue/green (VelaAir F2040, opt-in): with BLUE_GREEN_ENABLED=true in .env and
# infra/scripts/deploy-blue-green.sh present, services labelled
# com.velaair.bluegreen=true are never recreated in place; the script switches
# them over after the other services are up.  See lib/update-site-bluegreen.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── GCS helpers ───────────────────────────────────────────────────────────────
# shellcheck source=gcs.sh
source "${SCRIPT_DIR}/gcs.sh"
# shellcheck source=update-site-bluegreen.sh
source "${SCRIPT_DIR}/update-site-bluegreen.sh"
# shellcheck source=update-site-gateway.sh
source "${SCRIPT_DIR}/update-site-gateway.sh"

# ── Argument parsing ──────────────────────────────────────────────────────────

PROJECT_DIR="${1:?Usage: $0 <deploy-dir> [--trigger bootstrap|update] [--pull-only] [--skip-artifact-download] [--force] [--dry-run] [--always-run-hooks]}"
shift

TRIGGER="update"
PULL_ONLY=false
SKIP_DOWNLOAD=false
FORCE=false
DRY_RUN=false
ALWAYS_RUN_HOOKS=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --trigger)
            TRIGGER="${2:?--trigger requires a value: bootstrap|update}"
            shift 2
            ;;
        --pull-only)
            PULL_ONLY=true
            shift
            ;;
        --skip-artifact-download)
            SKIP_DOWNLOAD=true
            shift
            ;;
        --force)
            FORCE=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --always-run-hooks)
            ALWAYS_RUN_HOOKS=true
            shift
            ;;
        *)
            echo "ERROR: unknown option: $1" >&2
            exit 1
            ;;
    esac
done

# ── Paths ─────────────────────────────────────────────────────────────────────

ARTIFACT_CACHE="${PROJECT_DIR}/artifact-cache"
DECRYPT_SH="${SCRIPT_DIR}/decrypt.sh"
DOTENV="${PROJECT_DIR}/.env"
GCS_KEY_FILE="${PROJECT_DIR}/secrets/gcs_service_account.json"
# shellcheck disable=SC2034 # used by lib/update-site-bluegreen.sh
BLUEGREEN_SH="${PROJECT_DIR}/infra/scripts/deploy-blue-green.sh"

# Export COMPOSE_DIR so lifecycle hooks resolve relative paths against the
# deploy directory rather than their own (possibly symlinked) script location.
export COMPOSE_DIR="${PROJECT_DIR}"

# ── Compose overlay detection ─────────────────────────────────────────────────
# The velaair CLI's opt-in overlays (F765 mariadb-replica, F510 debug, etc.) are
# expressed as marker files under secrets/. Without honouring them here, every
# update cycle collapses the stack back to the base compose (the pause stubs)
# and the operator has to re-run `velaair mariadb enable` to reattach the
# replica. Set COMPOSE_FILE up front so every `docker compose ...` invocation
# below picks up the same overlay set the CLI would use.
_compose_files=("${PROJECT_DIR}/docker-compose.yml")
if [[ -f "${PROJECT_DIR}/secrets/mariadb-replica-enabled" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.replicas.yml")
fi
# VelaAir F787: WireGuard sidecar overlay — enabled by secrets/wireguard-enabled marker.
if [[ -f "${PROJECT_DIR}/secrets/wireguard-enabled" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.wireguard.yml")
fi
# VelaAir F1543: office DR source overlay (MariaDB on 127.0.0.1:13306) —
# enabled by secrets/dr-source-enabled. Without it an update recreates
# mariadb-primary without the port and the DR replica loses its primary.
if [[ -f "${PROJECT_DIR}/secrets/dr-source-enabled" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.dr-source.yml")
fi
# VelaAir F2394: GCP Cloud KMS seal overlay — enabled by secrets/vault-kms-enabled
# (`velaair vault seal-migrate to-kms`). Without it an update recreates vault on the
# Shamir config while its storage is KMS-sealed, and vault stays sealed.
if [[ -f "${PROJECT_DIR}/secrets/vault-kms-enabled" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.vault-kms.yml")
fi
# VelaAir F2396: OpenBao overlay — enabled by secrets/vault-openbao
# (`velaair vault to-openbao`). Without it an update recreates vault on the Vault image and
# its old data volume, and the stack loses every secret written since the cutover.
if [[ -f "${PROJECT_DIR}/secrets/vault-openbao" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.openbao.yml")
fi
# VelaAir F2397: APISIX gateway beside Kong — enabled by secrets/apisix-enabled. Without it an
# update recreates the stack without the apisix service and the gateway Traefik points at after
# the cutover disappears.
if [[ -f "${PROJECT_DIR}/secrets/apisix-enabled" ]]; then
    _compose_files+=("${PROJECT_DIR}/docker-compose.apisix.yml")
fi
# VelaAir F490 bug fix (2026-07-13): dev + devhost-inner overlays. Without these
# the devhost bootstrap's api container is created with only the base compose
# and misses the ${API_DEV_SOURCE}:/run/artifact/api bind, so artifact-loader
# FATALs with "No artifact provided" and the container never reaches healthy.
if [[ -f "${PROJECT_DIR}/secrets/devhost-enabled" ]]; then
    [[ -f "${PROJECT_DIR}/docker-compose.dev.yml" ]] &&
        _compose_files+=("${PROJECT_DIR}/docker-compose.dev.yml")
    [[ -f "${PROJECT_DIR}/docker-compose.devhost-inner.yml" ]] &&
        _compose_files+=("${PROJECT_DIR}/docker-compose.devhost-inner.yml")
fi
# Docker Compose reads COMPOSE_FILE as a colon-separated list.
_compose_file_joined=""
for _f in "${_compose_files[@]}"; do
    if [[ -z "${_compose_file_joined}" ]]; then
        _compose_file_joined="${_f}"
    else
        _compose_file_joined="${_compose_file_joined}:${_f}"
    fi
done
export COMPOSE_FILE="${_compose_file_joined}"

# ── Helpers ───────────────────────────────────────────────────────────────────

_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log() { echo "  [update] [$(_ts)] $*"; }
_warn() { echo "  [update] [$(_ts)] WARN: $*" >&2; }
_fail() {
    echo "FATAL [update]: $*" >&2
    exit 1
}

_START_TS=$(date +%s)

_dotenv_get() {
    local key="$1"
    [[ -f "${DOTENV}" ]] || return 1
    grep -E "^${key}=" "${DOTENV}" | tail -1 | cut -d= -f2- | tr -d '"' || true
}

_dotenv_set() {
    local key="$1" value="$2"
    if grep -qE "^${key}=" "${DOTENV}" 2> /dev/null; then
        sed -i "s|^${key}=.*|${key}=${value}|" "${DOTENV}"
    else
        echo "${key}=${value}" >> "${DOTENV}"
    fi
}

# ── Validate environment ──────────────────────────────────────────────────────

[[ -f "${DOTENV}" ]] || _fail ".env not found at ${DOTENV}"
[[ -f "${DECRYPT_SH}" ]] || _fail "decrypt.sh not found at ${DECRYPT_SH}"
[[ -f "${GCS_KEY_FILE}" ]] || _fail "GCS service account key not found at ${GCS_KEY_FILE}"

GCS_BUCKET="$(_dotenv_get GCS_BUCKET)"
if [[ "${SKIP_DOWNLOAD:-false}" != "true" && "${PULL_ONLY}" != "true" ]]; then
    [[ -n "${GCS_BUCKET}" ]] || _fail "GCS_BUCKET not set in ${DOTENV} — was deploy-site.sh run?"
fi

GCS_PREFIX="$(_dotenv_get GCS_PREFIX)"
GCS_PREFIX="${GCS_PREFIX#/}"
GCS_PREFIX="${GCS_PREFIX%/}"
GCS_BASE="${GCS_BUCKET}${GCS_PREFIX:+/${GCS_PREFIX}}"

RELEASE_CHANNEL="$(_dotenv_get RELEASE_CHANNEL)"
RELEASE_CHANNEL="${RELEASE_CHANNEL:-main-latest}"
CHANNEL_URL="${GCS_BASE}/channels/${RELEASE_CHANNEL}.json"

cd "${PROJECT_DIR}"

_log "Starting: trigger=${TRIGGER} force=${FORCE} dry-run=${DRY_RUN} pull-only=${PULL_ONLY}"

# ── Lifecycle hooks ───────────────────────────────────────────────────────────

HOOKS_FILE="${PROJECT_DIR}/infra/lifecycle-hooks.json"
HOOKS_SNAPSHOT="[]"
if [[ -f "${HOOKS_FILE}" ]]; then
    HOOKS_SNAPSHOT="$(python3 -c \
        "import json; d=json.load(open('${HOOKS_FILE}')); print(json.dumps(d.get('hooks', [])))" \
        2> /dev/null || echo "[]")"
fi

_run_hooks() {
    local phase="$1"
    local scripts
    scripts="$(echo "${HOOKS_SNAPSHOT}" | python3 -c "
import json, sys
for h in json.load(sys.stdin):
    if h.get('trigger') == sys.argv[1] and h.get('phase') == sys.argv[2]:
        print(h['script'])
" "${TRIGGER}" "${phase}" 2> /dev/null || true)"
    [[ -z "${scripts}" ]] && return 0
    while IFS= read -r s; do
        [[ -z "${s}" ]] && continue
        local f="${PROJECT_DIR}/${s}"
        if [[ -f "${f}" ]]; then
            _log "Hook [${TRIGGER}/${phase}]: ${s}"
            bash "${f}" < /dev/null || _fail "Hook failed: ${s}"
        else
            _warn "Hook not found (skipping): ${f}"
        fi
    done <<< "${scripts}"
}

# ── Fetch channel metadata ────────────────────────────────────────────────────

ARTIFACT_NAMES=()
ARTIFACT_FILES=()
ARTIFACT_HASHES=()
ARTIFACT_STORAGE_CONFIGS=()
ARTIFACT_SIGNED=()
ARTIFACT_ENCRYPTED=()
ARTIFACT_TARGET_DIRS=()

if [[ "${SKIP_DOWNLOAD}" != "true" ]]; then
    _log "Fetching channel metadata from GCS..."

    GCS_TOKEN="$(_gcs_access_token "${GCS_KEY_FILE}")" ||
        _fail "Failed to obtain GCS access token — check service account key at ${GCS_KEY_FILE}"

    CHANNEL_META="$(curl -fsSL \
        -H "Authorization: Bearer ${GCS_TOKEN}" \
        "$(_gcs_https_url "${CHANNEL_URL}")")"

    # Parse new structured infra metadata
    CHANNEL_INFRA_HASH="$(echo "${CHANNEL_META}" | python3 -c "import json,sys; print(json.load(sys.stdin)['infra']['git_hash'])")"
    CHANNEL_INFRA_SIGNED="$(echo "${CHANNEL_META}" | python3 -c "import json,sys; print(json.load(sys.stdin)['infra'].get('signed', True))" | tr '[:upper:]' '[:lower:]')"
    CHANNEL_INFRA_ENCRYPTED="$(echo "${CHANNEL_META}" | python3 -c "import json,sys; print(json.load(sys.stdin)['infra'].get('encrypted', True))" | tr '[:upper:]' '[:lower:]')"
    CHANNEL_INFRA_STORAGE="$(echo "${CHANNEL_META}" | python3 -c "import json,sys; d=json.load(sys.stdin)['infra']; print(json.dumps({k:v for k,v in d.items() if k in ('type','bucket','path','directory','url')}))")"

    # Extract filename from storage config
    CHANNEL_INFRA_ARTIFACT="$(
        python3 - "${CHANNEL_INFRA_STORAGE}" << 'PYEOF'
import json, sys, os
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')
if storage_type == 'local':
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
    )"

    # Parse artifacts array
    readarray -t ARTIFACT_NAMES < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(a['name']) for a in json.load(sys.stdin).get('artifacts',[])]")
    readarray -t ARTIFACT_HASHES < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(a['git_hash']) for a in json.load(sys.stdin).get('artifacts',[])]")
    readarray -t ARTIFACT_SIGNED < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(str(a.get('signed', True)).lower()) for a in json.load(sys.stdin).get('artifacts',[])]")
    readarray -t ARTIFACT_ENCRYPTED < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(str(a.get('encrypted', True)).lower()) for a in json.load(sys.stdin).get('artifacts',[])]")
    readarray -t ARTIFACT_STORAGE_CONFIGS < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(json.dumps({k:v for k,v in a.items() if k in ('type','bucket','path','directory','url')})) for a in json.load(sys.stdin).get('artifacts',[])]")
    readarray -t ARTIFACT_TARGET_DIRS < <(echo "${CHANNEL_META}" | python3 -c "import json,sys; [print(a.get('target_dir', '')) for a in json.load(sys.stdin).get('artifacts',[])]")

    # Extract filenames from storage configs
    for _storage in "${ARTIFACT_STORAGE_CONFIGS[@]}"; do
        _filename="$(
            python3 - "${_storage}" << 'PYEOF'
import json, sys, os
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')
if storage_type == 'local':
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
        )"
        ARTIFACT_FILES+=("${_filename}")
    done

    [[ -n "${CHANNEL_INFRA_ARTIFACT}" ]] ||
        _fail "channel metadata is missing infra — trigger a new CI build and re-run."

    _log "Channel: infra=${CHANNEL_INFRA_HASH:0:12} (signed=${CHANNEL_INFRA_SIGNED}, encrypted=${CHANNEL_INFRA_ENCRYPTED})  artifacts=(${ARTIFACT_NAMES[*]:-none})"
else
    CHANNEL_INFRA_HASH="$(_dotenv_get INFRA_HASH || echo '')"
    CHANNEL_INFRA_SIGNED="$(_dotenv_get INFRA_SIGNED || echo 'true')"
    CHANNEL_INFRA_ENCRYPTED="$(_dotenv_get INFRA_ENCRYPTED || echo 'true')"
    CHANNEL_INFRA_ARTIFACT="$(basename "$(_dotenv_get INFRA_ARTIFACT || echo '')")"
    _names_csv="$(_dotenv_get ARTIFACT_NAMES || echo '')"
    if [[ -n "${_names_csv}" ]]; then
        IFS=',' read -ra ARTIFACT_NAMES <<< "${_names_csv}"
        for _n in "${ARTIFACT_NAMES[@]}"; do
            ARTIFACT_HASHES+=("$(_dotenv_get "${_n^^}_GIT_HASH" || echo '')")
            ARTIFACT_SIGNED+=("$(_dotenv_get "${_n^^}_SIGNED" || echo 'true')")
            ARTIFACT_ENCRYPTED+=("$(_dotenv_get "${_n^^}_ENCRYPTED" || echo 'true')")
            ARTIFACT_TARGET_DIRS+=("$(_dotenv_get "${_n^^}_TARGET_DIR" || echo '')")
        done
    fi
    _log "Skip-download mode: using pinned data from .env"
fi

# ── Detect stale artifacts ────────────────────────────────────────────────────

INFRA_STALE=false
ARTIFACT_STALE=()

if [[ "${FORCE}" == "true" ]]; then
    INFRA_STALE=true
    for _i in "${!ARTIFACT_NAMES[@]}"; do ARTIFACT_STALE+=(true); done
else
    _running_infra="$(_dotenv_get INFRA_HASH || echo '')"
    [[ "${_running_infra}" != "${CHANNEL_INFRA_HASH}" ]] && INFRA_STALE=true
    _log "Infra:  running=${_running_infra:0:12}  channel=${CHANNEL_INFRA_HASH:0:12}  stale=${INFRA_STALE}"

    for _i in "${!ARTIFACT_NAMES[@]}"; do
        _running="$(_dotenv_get "${ARTIFACT_NAMES[$_i]^^}_GIT_HASH" || echo '')"
        _stale=false
        [[ "${_running}" != "${ARTIFACT_HASHES[$_i]}" ]] && _stale=true
        ARTIFACT_STALE+=("${_stale}")
        _log "$(printf '%-12s' "${ARTIFACT_NAMES[$_i]}"):  running=${_running:0:12}  channel=${ARTIFACT_HASHES[$_i]:0:12}  stale=${_stale}"
    done
fi

# ── Short-circuit if nothing to do ───────────────────────────────────────────

_any_stale=false
[[ "${INFRA_STALE}" == "true" ]] && _any_stale=true
for _i in "${!ARTIFACT_STALE[@]}"; do
    [[ "${ARTIFACT_STALE[$_i]}" == "true" ]] && _any_stale=true
done

# Return 0 iff every service declared in docker-compose.yml is currently 'running'.
# Used on bootstrap to recover from a prior failed attempt that left .env hashes
# matching the channel but the stack not actually up.
_stack_fully_running() {
    local compose_file="${PROJECT_DIR}/docker-compose.yml"
    [[ -f "${compose_file}" ]] || return 1
    local defined running svc
    defined=$(docker compose -f "${compose_file}" config --services 2> /dev/null)
    [[ -z "${defined}" ]] && return 1
    running=$(docker compose -f "${compose_file}" ps --services --status running 2> /dev/null)
    while IFS= read -r svc; do
        [[ -z "${svc}" ]] && continue
        grep -Fxq -- "${svc}" <<< "${running}" || return 1
    done <<< "${defined}"
    return 0
}

# Auto-detect partial/fresh deployment on bootstrap: if any defined service isn't
# running, force a full pull+up cycle even when no artifact is stale. Recovers
# from a prior bootstrap that left .env hashes current but the stack missing.
_force_full_up=false
if [[ "${TRIGGER}" == "bootstrap" ]] && ! _stack_fully_running; then
    _log "Bootstrap: stack not fully running — forcing pull and up"
    ALWAYS_RUN_HOOKS=true
    _force_full_up=true
fi

if [[ "${_any_stale}" == "false" && "${ALWAYS_RUN_HOOKS}" != "true" ]]; then
    _log "All artifacts up to date — nothing to do."
    exit 0
fi

if [[ "${_any_stale}" == "false" && "${ALWAYS_RUN_HOOKS}" == "true" && "${_force_full_up}" != "true" ]]; then
    _log "All artifacts up to date — running hooks only (--always-run-hooks)."
    _run_hooks "pre-start"
    _run_hooks "post-start"
    _sync_traefik_gateway_port
    exit 0
fi

if [[ "${DRY_RUN}" == "true" ]]; then
    _stale_names=()
    [[ "${INFRA_STALE}" == "true" ]] && _stale_names+=(infra)
    for _i in "${!ARTIFACT_NAMES[@]}"; do
        [[ "${ARTIFACT_STALE[$_i]:-false}" == "true" ]] && _stale_names+=("${ARTIFACT_NAMES[$_i]}")
    done
    _log "Dry-run: would update: ${_stale_names[*]}"
    _bluegreen_dry_run
    exit 0
fi

# ── Download stale artifacts ──────────────────────────────────────────────────

# Blue/green (no-op unless enabled): fingerprint the bind-mounted config files
# before anything is extracted, to find out which services need a restart for it.
_bluegreen_fingerprint_save

mkdir -p "${ARTIFACT_CACHE}"

_download_artifact() {
    local type="$1" storage_json="$2" signed="$3" encrypted="$4"

    # Check if this is a local directory
    local is_local
    is_local="$(
        python3 - "${storage_json}" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
print("true" if storage.get('type') == 'local' and 'directory' in storage else "false")
PYEOF
    )"

    if [[ "${is_local}" == "true" ]]; then
        # Local directory mode - create symlink in cache
        local local_dir
        local_dir="$(
            python3 - "${storage_json}" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
print(storage['directory'])
PYEOF
        )"

        local artifact_basename
        artifact_basename="$(
            python3 - "${storage_json}" << 'PYEOF'
import json, sys, os
storage = json.loads(sys.argv[1])
print(os.path.basename(storage['directory'].rstrip('/')))
PYEOF
        )"

        local symlink="${ARTIFACT_CACHE}/${type}"

        _log "${type}: using local directory ${local_dir}"

        if [[ ! -d "${local_dir}" ]]; then
            _fail "${type}: local directory does not exist: ${local_dir}"
        fi

        # Create or update symlink
        rm -f "${symlink}"
        ln -sf "${local_dir}" "${symlink}"

        _log "${type}: symlinked ${symlink} -> ${local_dir}"
        return 0
    fi

    # Construct download URL from storage config
    local download_url
    download_url="$(
        python3 - "${storage_json}" << 'PYEOF'
import json, sys
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')

if storage_type == 'gcs':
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
    )"

    # Extract filename from storage config
    local artifact_basename
    artifact_basename="$(
        python3 - "${storage_json}" << 'PYEOF'
import json, sys, os
storage = json.loads(sys.argv[1])
storage_type = storage.get('type', 'gcs')

if storage_type == 'gcs':
    if 'path' in storage:
        print(os.path.basename(storage['path']))
    else:
        sys.exit("GCS storage requires 'path' field")
elif storage_type in ('http', 'https'):
    print(os.path.basename(storage['url']))
PYEOF
    )"

    local dest="${ARTIFACT_CACHE}/${artifact_basename}"
    local stable="${ARTIFACT_CACHE}/${type}.tar.gz"

    _log "${type}: downloading ${artifact_basename} (signed=${signed}, encrypted=${encrypted})"

    # Docker creates a directory at the bind-mount path if the file doesn't
    # exist when the container starts. Remove it so the download can proceed.
    if [[ -d "${dest}" ]]; then
        _warn "${type}: removing directory at cache path (Docker created it before artifact existed): ${dest}"
        rm -rf "${dest}"
    fi

    if [[ -f "${dest}" ]]; then
        _log "${type}: cache hit — ${artifact_basename}"
    else
        _log "${type}: downloading ${artifact_basename}..."
        local download_tmp="${dest}.download"

        curl -fsSL --retry 3 --retry-delay 5 \
            -H "Authorization: Bearer ${GCS_TOKEN}" \
            -o "${download_tmp}" \
            "${download_url}"

        _log "${type}: verifying and decrypting ${artifact_basename}..."
        local pub_key_file="${PROJECT_DIR}/secrets/artifact_signing_public_key.pem"
        local aes_key_file="${PROJECT_DIR}/secrets/artifact_aes_key.txt"

        if [[ "${encrypted}" == "true" && "${signed}" == "true" ]]; then
            if [[ -f "${pub_key_file}" && -f "${aes_key_file}" ]]; then
                ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${pub_key_file}")" \
                ARTIFACT_AES_KEY="$(cat "${aes_key_file}")" \
                SKIP_ENCRYPTION=false \
                SKIP_SIGNATURE=false \
                    bash "${DECRYPT_SH}" --bundle "${download_tmp}" --out-tar "${dest}"
            else
                _fail "${type}: artifact requires encryption and signing but keys not found"
            fi
        elif [[ "${encrypted}" == "true" ]]; then
            if [[ -f "${aes_key_file}" ]]; then
                ARTIFACT_AES_KEY="$(cat "${aes_key_file}")" \
                SKIP_ENCRYPTION=false \
                SKIP_SIGNATURE=true \
                    bash "${DECRYPT_SH}" --bundle "${download_tmp}" --out-tar "${dest}"
            else
                _fail "${type}: artifact requires encryption but AES key not found"
            fi
        elif [[ "${signed}" == "true" ]]; then
            if [[ -f "${pub_key_file}" ]]; then
                ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "${pub_key_file}")" \
                SKIP_ENCRYPTION=true \
                SKIP_SIGNATURE=false \
                    bash "${DECRYPT_SH}" --bundle "${download_tmp}" --out-tar "${dest}"
            else
                _fail "${type}: artifact requires signing but public key not found"
            fi
        else
            SKIP_ENCRYPTION=true SKIP_SIGNATURE=true \
                bash "${DECRYPT_SH}" --bundle "${download_tmp}" --out-tar "${dest}"
        fi

        rm -f "${download_tmp}"
        chmod 444 "${dest}"

        # Prune old cached versions (keep 3 per type)
        ls -1t "${ARTIFACT_CACHE}/${type}"-*.tar.gz 2> /dev/null |
            tail -n +4 | xargs rm -f 2> /dev/null || true
    fi

    # Docker may have created a directory at the stable path too (same race condition).
    if [[ -d "${stable}" ]]; then
        _warn "${type}: removing directory at stable path (Docker created it): ${stable}"
        rm -rf "${stable}"
    fi

    # Atomically update the stable cache path (used by --skip-artifact-download and legacy)
    local stable_tmp="${stable}.tmp.$$"
    cp "${dest}" "${stable_tmp}"
    mv "${stable_tmp}" "${stable}"
    chmod 444 "${stable}"
    _log "${type}: cache path updated → ${stable}"
}

_write_to_artifact_volume() {
    local type="$1"
    local stable="${ARTIFACT_CACHE}/${type}.tar.gz"
    local compose_project
    compose_project="$(_dotenv_get COMPOSE_PROJECT_NAME || echo "${PROJECT_DIR##*/}")"
    local vol="${compose_project}_${type}_artifact"

    if [[ -d "${stable}" ]]; then
        _warn "${type}: removing directory at stable path (Docker created it): ${stable}"
        rm -rf "${stable}"
    fi
    [[ -f "${stable}" ]] || _fail "${type}: stable artifact not found at ${stable}"

    _log "${type}: writing artifact into isolated volume ${vol}..."
    docker run --rm \
        -v "${vol}:/dst" \
        -v "${stable}:/src:ro" \
        alpine sh -c 'cp /src /dst/artifact.tar.gz && chmod 444 /dst/artifact.tar.gz' ||
        _fail "${type}: failed to write artifact to volume ${vol}"
    _log "${type}: volume ${vol} updated"
}

_extract_to_directory() {
    local type="$1"
    local target_dir="$2"
    local stable="${ARTIFACT_CACHE}/${type}.tar.gz"

    # Strip leading/trailing slashes and ensure relative path
    target_dir="${target_dir#/}"
    target_dir="${target_dir%/}"

    local extract_path="${PROJECT_DIR}/${target_dir}"

    if [[ -d "${stable}" ]]; then
        _warn "${type}: removing directory at stable path (Docker created it): ${stable}"
        rm -rf "${stable}"
    fi
    [[ -f "${stable}" ]] || _fail "${type}: stable artifact not found at ${stable}"

    _log "${type}: extracting to ${extract_path}..."
    mkdir -p "${extract_path}"
    tar -xzf "${stable}" -C "${extract_path}"
    _log "${type}: extracted to ${target_dir}/"
}

if [[ "${SKIP_DOWNLOAD}" != "true" ]]; then
    [[ "${INFRA_STALE}" == "true" ]] && _download_artifact infra "${CHANNEL_INFRA_STORAGE}" "${CHANNEL_INFRA_SIGNED}" "${CHANNEL_INFRA_ENCRYPTED}"
    for _i in "${!ARTIFACT_NAMES[@]}"; do
        if [[ "${ARTIFACT_STALE[$_i]:-false}" == "true" ]]; then
            _download_artifact "${ARTIFACT_NAMES[$_i]}" "${ARTIFACT_STORAGE_CONFIGS[$_i]}" "${ARTIFACT_SIGNED[$_i]}" "${ARTIFACT_ENCRYPTED[$_i]}"

            # Extract to directory if target_dir is specified, otherwise write to volume
            if [[ -n "${ARTIFACT_TARGET_DIRS[$_i]:-}" ]]; then
                _extract_to_directory "${ARTIFACT_NAMES[$_i]}" "${ARTIFACT_TARGET_DIRS[$_i]}"
            else
                _write_to_artifact_volume "${ARTIFACT_NAMES[$_i]}"
            fi
        fi
    done
else
    # --skip-artifact-download --force: restore from local cache into volumes
    if [[ "${FORCE}" == "true" ]]; then
        for _i in "${!ARTIFACT_NAMES[@]}"; do
            # Only write to volume if no target_dir (volumes only)
            if [[ -z "${ARTIFACT_TARGET_DIRS[$_i]:-}" ]]; then
                _write_to_artifact_volume "${ARTIFACT_NAMES[$_i]}"
            fi
        done
    fi
fi

# ── Extract infra artifact if stale ──────────────────────────────────────────

# A development-mode deploy pins no infra artifact (infra is symlinked from the
# source tree), so --skip-artifact-download --force has nothing to extract.
# INFRA_STALE stays true so the force-recreate below still runs.
if [[ "${INFRA_STALE}" == "true" && -z "${CHANNEL_INFRA_ARTIFACT}" ]]; then
    _log "No infra artifact pinned (development mode) — skipping extraction"
elif [[ "${INFRA_STALE}" == "true" ]]; then
    _log "Extracting infra artifact to ${PROJECT_DIR}..."
    tar -xzf "${ARTIFACT_CACHE}/${CHANNEL_INFRA_ARTIFACT}" -C "${PROJECT_DIR}"
    _dotenv_set INFRA_HASH "${CHANNEL_INFRA_HASH}"
    _dotenv_set INFRA_SIGNED "${CHANNEL_INFRA_SIGNED}"
    _dotenv_set INFRA_ENCRYPTED "${CHANNEL_INFRA_ENCRYPTED}"
    _dotenv_set INFRA_ARTIFACT "./artifact-cache/${CHANNEL_INFRA_ARTIFACT}"
fi

# ── Update .env ───────────────────────────────────────────────────────────────

for _i in "${!ARTIFACT_NAMES[@]}"; do
    if [[ "${ARTIFACT_STALE[$_i]:-false}" == "true" ]]; then
        _dotenv_set "${ARTIFACT_NAMES[$_i]^^}_GIT_HASH" "${ARTIFACT_HASHES[$_i]}"
        _dotenv_set "${ARTIFACT_NAMES[$_i]^^}_SIGNED" "${ARTIFACT_SIGNED[$_i]}"
        _dotenv_set "${ARTIFACT_NAMES[$_i]^^}_ENCRYPTED" "${ARTIFACT_ENCRYPTED[$_i]}"
        _dotenv_set "${ARTIFACT_NAMES[$_i]^^}_TARGET_DIR" "${ARTIFACT_TARGET_DIRS[$_i]:-}"
    fi
done

# Persist artifact names so --skip-artifact-download works offline
_names_csv="$(
    IFS=','
    echo "${ARTIFACT_NAMES[*]:-}"
)"
[[ -n "${_names_csv}" ]] && _dotenv_set ARTIFACT_NAMES "${_names_csv}"

[[ "${PULL_ONLY}" == "true" ]] && {
    _log "Pull-only mode — skipping container restart."
    exit 0
}

# ── Restart stale services ────────────────────────────────────────────────────

# Bug #7 (2026-06-28): re-snapshot the hook list after infra extraction so any
# new hooks shipped in this release take effect on the tick that ships them,
# not from the next tick. The early snapshot at line 147 is the fallback for
# the case where extraction failed or the file was deleted.
if [[ -f "${HOOKS_FILE}" ]]; then
    _refreshed_hooks="$(python3 -c \
        "import json; d=json.load(open('${HOOKS_FILE}')); print(json.dumps(d.get('hooks', [])))" \
        2> /dev/null || echo "")"
    if [[ -n "${_refreshed_hooks}" ]] && [[ "${_refreshed_hooks}" != "[]" ]]; then
        HOOKS_SNAPSHOT="${_refreshed_hooks}"
    fi
fi

# Run pre-start lifecycle hooks (re-snapshotted from extracted infra so newly-added hooks run on the ticket that ships them)
_run_hooks "pre-start"

_log "Authenticating Docker to Artifact Registry..."
AR_REGISTRY="$(_dotenv_get AR_REGISTRY)"
AR_REGISTRY="${AR_REGISTRY:-europe-docker.pkg.dev}"
if cat "${GCS_KEY_FILE}" | docker login "${AR_REGISTRY}" \
    --username _json_key \
    --password-stdin > /dev/null 2>&1; then
    _log "Docker registry auth OK (${AR_REGISTRY})"
else
    _warn "Docker registry auth failed — images may be stale"
fi

_log "Pulling container images..."
docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" pull --quiet --ignore-pull-failures

# F474: wrap `docker compose up` invocations in a detect+recover loop.
# Docker rejects a network with "Pool overlaps with other one on this address
# space" when the requested /24 collides with an existing pool. Before F474
# this hard-failed the install and forced a wizard re-entry; now we parse
# the failing network name out of stderr, invoke the site's recover hook
# (rewrites the offending DOCKER_SUBNET_* key in .env and clears half-created
# project networks), and retry. Capped at 3 attempts so a genuinely bad host
# state still surfaces.
_dc_up_with_recover() {
    local _max=3 _attempt=0 _rc _outfile _hook
    _outfile="$(mktemp)"
    _hook="${PROJECT_DIR}/infra/hooks/network-recover.sh"
    while :; do
        _attempt=$((_attempt + 1))
        # tee preserves operator visibility; PIPESTATUS captures compose's rc.
        set +e
        docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" up "$@" 2>&1 |
            tee "${_outfile}"
        _rc=${PIPESTATUS[0]}
        set -e
        if [[ "${_rc}" -eq 0 ]]; then
            rm -f "${_outfile}"
            return 0
        fi
        # Transient service_healthy race (F513): container reported unhealthy at the
        # healthcheck start_period boundary but is already healthy by the next poll.
        # Retry once after a short wait — all containers will be running on retry.
        if grep -qE 'dependency failed to start: container .* is unhealthy' "${_outfile}" &&
            [[ "${_attempt}" -eq 1 ]]; then
            _warn "Transient health dependency failure detected — waiting 20 s and retrying compose up once (F513)"
            sleep 20
            : > "${_outfile}"
            continue
        fi
        # Look for the recoverable failure pattern.
        local _failed_net
        _failed_net="$(grep -Eo 'failed to create network [^ :]+' "${_outfile}" |
            head -n1 | awk '{print $NF}')"
        if [[ -z "${_failed_net}" ]] || ! grep -qE 'Pool overlaps' "${_outfile}"; then
            rm -f "${_outfile}"
            return "${_rc}"
        fi
        if [[ "${_attempt}" -ge "${_max}" ]]; then
            _warn "Network overlap retry cap reached (${_max}) — surfacing failure"
            rm -f "${_outfile}"
            return "${_rc}"
        fi
        if [[ ! -x "${_hook}" ]] && [[ ! -f "${_hook}" ]]; then
            _warn "Recoverable overlap on '${_failed_net}' but ${_hook} missing — surfacing failure"
            rm -f "${_outfile}"
            return "${_rc}"
        fi
        _log "Recoverable network overlap on '${_failed_net}' (attempt ${_attempt}/${_max}) — invoking network-recover.sh"
        bash "${_hook}" "${_failed_net}" ||
            _fail "network-recover.sh failed for '${_failed_net}' — manual intervention required"
        # Loop back and retry `docker compose up` with the same arguments.
        : > "${_outfile}"
    done
}

# Blue/green (no-op unless enabled): labelled services are left out of every
# recreate below and switched over after the mariadb-sync check.
_bluegreen_prepare

if [[ "${INFRA_STALE}" == "true" && -n "${BG_SERVICES}" ]]; then
    # Blue/green: only artifact services are force-recreated (see lib/update-site-bluegreen.sh).
    _bluegreen_infra_up
elif [[ "${INFRA_STALE}" == "true" ]]; then
    # Bug #7 (2026-06-28): previously this branch passed --force-recreate
    # with no service list, which recreated EVERY container — including
    # vault — on every infra-hash change. Recreating vault routinely turned
    # out to be unsafe (chaos cycle left the in-memory token store desynced
    # from raft, and the following compose-up brought up every consumer
    # holding pre-recreate tokens against a vault that no longer knew them).
    #
    # Artifact-loader services (api / web / worker-* / admin) still need
    # --force-recreate to pick up new artifact contents — their compose
    # config doesn't change when a fresh artifact ships, so compose's
    # own config-hash detection sees no diff. The surgical fix: enumerate
    # the project's services and force-recreate everything *except* vault.
    # Vault is recreated only when its own compose config actually changes
    # (image bump, mount edit, env-var change) — same trigger that pre-Bug-7
    # behaviour used, but no longer driven by every unrelated update.
    _all_services="$(docker compose --project-directory "${PROJECT_DIR}" \
        --env-file "${DOTENV}" config --services 2> /dev/null |
        grep -vE '^(vault)$' | tr '\n' ' ')"
    if [[ -n "${_all_services}" ]]; then
        _log "Infra updated — force-recreating all services except vault"
        # shellcheck disable=SC2086
        _dc_up_with_recover -d --force-recreate ${_all_services}
    else
        _warn "Could not enumerate compose services — falling back to default up -d"
        _dc_up_with_recover -d
    fi
elif [[ "${_force_full_up}" == "true" ]]; then
    _log "Bootstrap recovery — bringing up all services"
    if [[ -n "${BG_SERVICES}" ]]; then
        _bluegreen_up_others
    else
        _dc_up_with_recover -d
    fi
else
    STALE_SERVICES=()
    for _i in "${!ARTIFACT_NAMES[@]}"; do
        if [[ "${ARTIFACT_STALE[$_i]:-false}" == "true" ]]; then
            while IFS= read -r _svc; do
                [[ -n "${_svc}" ]] || continue
                _is_bluegreen_service "${_svc}" || STALE_SERVICES+=("${_svc}")
            done < <(_services_for_artifact "${ARTIFACT_NAMES[$_i]}")
        fi
    done
    if [[ ${#STALE_SERVICES[@]} -gt 0 ]]; then
        _log "Restarting stale services: ${STALE_SERVICES[*]}"
        # shellcheck disable=SC2086
        _dc_up_with_recover -d --force-recreate ${BG_NO_DEPS} "${STALE_SERVICES[@]}"
    elif [[ -z "${BG_SWITCH}" ]]; then
        _warn "No labeled services found for stale artifacts — check 'artifact:' labels in docker-compose.yml"
    fi
fi

# F727: hard-abort the deploy if mariadb-sync exited non-zero. The container
# uses `restart: "no"` so a single failure leaves it in `exited(1)` silently.
# Historically `docker compose up -d` returned success regardless and the
# stale schema only surfaced when the API's `_wait_for_schema()` gate
# tripped (whichever cycle bumped `_MINIMUM_SCHEMA_VERSION`). Surface the
# failure NOW, before post-start hooks and before declaring the deploy
# complete. mariadb-sync is optional: skip the check if the project does
# not define it.
_assert_mariadb_sync_succeeded() {
    local _svc=mariadb-sync _cid _state _ec _attempts=0 _max_attempts=30
    _cid="$(docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" ps -q "${_svc}" 2> /dev/null || true)"
    if [[ -z "${_cid}" ]]; then
        return 0 # no mariadb-sync defined; nothing to check
    fi
    # mariadb-sync runs and exits; tolerate up to ~30 s before assuming it is
    # stuck (it should normally finish in under 10 s).
    while :; do
        _state="$(docker inspect --format '{{.State.Status}}' "${_cid}" 2> /dev/null || echo missing)"
        if [[ "${_state}" == "exited" ]]; then
            break
        fi
        if [[ "${_attempts}" -ge "${_max_attempts}" ]]; then
            _warn "F727 mariadb-sync did not exit within 30 s (state=${_state}); proceeding without check"
            return 0
        fi
        _attempts=$((_attempts + 1))
        sleep 1
    done
    _ec="$(docker inspect --format '{{.State.ExitCode}}' "${_cid}")"
    if [[ "${_ec}" -ne 0 ]]; then
        printf '\n========================================================================\n' >&2
        printf 'F727 DEPLOY ABORT - mariadb-sync exited with code %s\n' "${_ec}" >&2
        printf 'Schema migrations did NOT run. New API code that requires the latest\n' >&2
        printf 'schema would crash-loop on _wait_for_schema(). Last 50 log lines:\n' >&2
        printf '------------------------------------------------------------------------\n' >&2
        docker logs --tail 50 "${_cid}" 2>&1 | sed 's/^/  /' >&2 || true
        printf '========================================================================\n' >&2
        _fail "mariadb-sync failed - see logs above. Common causes: cap_add list missing CAP_CHOWN/CAP_FOWNER/CAP_DAC_OVERRIDE/CAP_SETUID/CAP_SETGID on the mariadb-sync service (re-introduces the 2026-06-24 incident), or a SQL migration script error."
    fi
    _log "F727 mariadb-sync ok (exit 0)"
}
_assert_mariadb_sync_succeeded

# Blue/green: switch the labelled services over now that their dependencies are up.
_bluegreen_switch

# Run post-start lifecycle hooks
_run_hooks "post-start"

# Keep Traefik's copy of the site's backend CA current (covers CA rotation):
# Traefik verifies the backend certificate against it. Never fails the update.
_sync_traefik_backend_ca() {
    local sync_script="${SCRIPT_DIR}/../scripts/sync-traefik-backend-ca.sh" site
    site="$(_dotenv_get COMPOSE_PROJECT_NAME || echo "${PROJECT_DIR##*/}")"
    site="${site:-${PROJECT_DIR##*/}}"
    [[ -f "${sync_script}" && -f "${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}/${site}.yml" ]] || return 0
    bash "${sync_script}" "${site}" --deploy-dir "${PROJECT_DIR}" ||
        _warn "Traefik backend CA for ${site} not applied — see the messages above"
}
_sync_traefik_backend_ca

# Site files written before the template had the retry middleware get it here (idempotent).
# Traefik then retries a request that never reached a backend being recreated. Never fails the update.
_sync_traefik_retry() {
    local sync_script="${SCRIPT_DIR}/../scripts/sync-traefik-retry.sh" site
    site="$(_dotenv_get COMPOSE_PROJECT_NAME || echo "${PROJECT_DIR##*/}")"
    site="${site:-${PROJECT_DIR##*/}}"
    [[ -f "${sync_script}" && -f "${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}/${site}.yml" ]] || return 0
    bash "${sync_script}" "${site}" ||
        _warn "Traefik retry middleware for ${site} not added — see the messages above"
}
_sync_traefik_retry

# Point Traefik at the gateway the post-start hook chose (GATEWAY_LIVE_PORT, else Kong) and check
# it through Traefik; put Kong back if the check fails. Never fails the update.
_sync_traefik_gateway_port

_log "Update complete in $(($(date +%s) - _START_TS))s."
docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" ps

_unhealthy=$(docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" ps --format json 2> /dev/null |
    python3 -c "
import json, sys
bad = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        s = json.loads(line)
        state  = s.get('State', '')
        health = s.get('Health', '')
        name   = s.get('Name') or s.get('Service', '')
        if state != 'running' or health == 'unhealthy':
            bad.append(f'{name}({state}/{health})')
    except: pass
print(' '.join(bad))
" 2> /dev/null || true)
[[ -n "${_unhealthy}" ]] && _warn "Unhealthy/exited services: ${_unhealthy}" || true
