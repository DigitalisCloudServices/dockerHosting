#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Point a site's Traefik file at its live gateway port (F2397).
#
# The same step lib/update-site.sh runs after its post-start hooks: Traefik is moved to
# ${GATEWAY_LIVE_PORT:-KONG_HTTPS_PORT} from the site's .env, a move onto the APISIX port is
# checked through Traefik, and a failed check puts Kong's port back (see
# lib/update-site-gateway.sh). deploy-site.sh runs it after step 7, because on a fresh host the
# Traefik file does not exist yet when update-site.sh's own run finishes, while the site's
# post-start hook may already have set GATEWAY_LIVE_PORT.
#
# Usage: ./sync-traefik-gateway-port.sh <deploy-dir>
# Always exits 0 for a usable deploy dir: Kong keeps serving when a switch fails.
# Exits 1 on a missing deploy dir or .env.
#############################################

set -euo pipefail

_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log() { echo "  [gateway] [$(_ts)] $*"; }
_warn() { echo "  [gateway] [$(_ts)] WARN: $*" >&2; }
_dotenv_get() {
    [[ -f "${DOTENV}" ]] || return 1
    grep -E "^$1=" "${DOTENV}" | tail -1 | cut -d= -f2- | tr -d '"' || true
}

main() {
    PROJECT_DIR="${1:-}"
    if [[ -z "${PROJECT_DIR}" || ! -f "${PROJECT_DIR}/.env" ]]; then
        echo "Usage: $0 <deploy-dir> (with a .env)" >&2
        exit 1
    fi
    DOTENV="${PROJECT_DIR}/.env"
    # The library finds update-traefik-port.sh as ${SCRIPT_DIR}/../scripts/.
    # shellcheck disable=SC2034 # read by the sourced library
    SCRIPT_DIR="${_here}/../lib"
    # shellcheck source=../lib/update-site-gateway.sh
    source "${_here}/../lib/update-site-gateway.sh"
    # shellcheck source=../lib/update-site-gateway-switch.sh
    source "${_here}/../lib/update-site-gateway-switch.sh"
    _sync_traefik_gateway_port
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
