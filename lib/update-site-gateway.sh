#!/usr/bin/env bash
# lib/update-site-gateway.sh
#
# Kong to APISIX gateway switch for update-site.sh (VelaAir F2397), sourced by it.
# Defines functions only.
#
# Kong and APISIX run side by side on two loopback ports and Traefik forwards to one of them.
# The site's .env says which: GATEWAY_LIVE_PORT (written by the site's gateway hook once the
# APISIX parity run passed), else KONG_HTTPS_PORT.  After the post-start hooks,
# _sync_traefik_gateway_port points Traefik at that port.  When the target is APISIX it then
# checks /health and /api/v1/health THROUGH Traefik (200; 401 allowed on /api/v1/health when the
# F177 basic-auth gate is on) and, if either fails, puts Kong's port back,
# so a bad switch never costs the site its gateway.
#
# Files and variables (the contract with the site's hook):
#   .env  GATEWAY_LIVE_PORT        read; removed on a failed switch
#   .env  KONG_HTTPS_PORT          read; the port restored on failure
#   .env  KONG_BASIC_AUTH_ENABLED  read; the F177 gate is off only when it is exactly "false"
#   secrets/gateway/switch-failed  written on failure; two lines: "time=<UTC ISO-8601>" and
#                                  "reason=<text>".  The hook finds it, holds the site on Kong and
#                                  never retries by itself.
# Tunables (environment): TRAEFIK_DYNAMIC_DIR, TRAEFIK_HTTPS_PORT (443), GATEWAY_CHECK_TIMEOUT
# (seconds, at most 20), GATEWAY_CHECK_INTERVAL (seconds between rounds, 2).
#
# Also run by scripts/sync-traefik-gateway-port.sh, which deploy-site.sh calls on a fresh deploy.
#
# Uses from update-site.sh: _log _warn _dotenv_get, PROJECT_DIR DOTENV SCRIPT_DIR.

# Print the HTTP status Traefik answers for <path> on host <host>, or 000 when it cannot connect.
# Goes to the local websecure port with --resolve so the SNI and Host header are the site's own.
_gateway_probe() {
    local host="$1" path="$2" port="${TRAEFIK_HTTPS_PORT:-443}"
    curl -sk -o /dev/null -w '%{http_code}' --max-time 3 \
        --resolve "${host}:${port}:127.0.0.1" "https://${host}:${port}${path}" 2> /dev/null || echo 000
}

# Succeed when <status> is acceptable for <path> through Traefik.  /health is outside the F177
# basic-auth gate on APISIX, so it must answer 200 gate on or off.  /api/v1/health answers 200
# with the gate off and 200 or 401 with it on (a gated host answers 401 on both gateways).
# Anything else (5xx, 000, 404) is a gateway that is not serving.  <gate> is "on" or "off".
_gateway_status_ok() {
    local path="$1" status="$2" gate="$3"
    [[ "${status}" == 200 ]] && return 0
    [[ "${path}" == /api/v1/health && "${gate}" == on && "${status}" == 401 ]]
}

# Succeed once /health and /api/v1/health both answer acceptably (_gateway_status_ok) through
# Traefik for <host>.  The gate is off only when KONG_BASIC_AUTH_ENABLED is exactly "false" in
# the .env (the compose file gives APISIX the same value).  Retries every GATEWAY_CHECK_INTERVAL
# seconds for at most GATEWAY_CHECK_TIMEOUT (capped at 20) so the whole step stays under 30 s even
# when each probe waits out its own 3 s limit.
_gateway_wait_healthy() {
    local host="$1" timeout="${GATEWAY_CHECK_TIMEOUT:-20}" gate=on end
    [[ "$(_dotenv_get KONG_BASIC_AUTH_ENABLED || true)" != false ]] || gate=off
    [[ "${timeout}" -le 20 ]] || timeout=20
    end=$((SECONDS + timeout))
    while :; do
        if _gateway_status_ok /health "$(_gateway_probe "$host" /health)" "${gate}" &&
            _gateway_status_ok /api/v1/health "$(_gateway_probe "$host" /api/v1/health)" "${gate}"; then
            return 0
        fi
        [[ "${SECONDS}" -lt "${end}" ]] || return 1
        sleep "${GATEWAY_CHECK_INTERVAL:-2}"
    done
}

# Put Kong's port back after a failed switch: Traefik first, then drop GATEWAY_LIVE_PORT from the
# .env, then leave secrets/gateway/switch-failed for the site's hook.  Never fails the update.
_gateway_switch_failed() {
    local site="$1" kong="$2" reason="$3" file="$4" dir="${PROJECT_DIR}/secrets/gateway" tmp
    TRAEFIK_DYNAMIC_DIR="${file%/*}" bash "${SCRIPT_DIR}/../scripts/update-traefik-port.sh" "${site}" "${kong}" ||
        _warn "Traefik for ${site} could not be put back on Kong port ${kong} — fix ${file} by hand"
    tmp="$(mktemp)"
    grep -v '^GATEWAY_LIVE_PORT=' "${DOTENV}" > "${tmp}" || true
    cat "${tmp}" > "${DOTENV}"
    rm -f "${tmp}"
    mkdir -p "${dir}"
    printf 'time=%s\nreason=%s\n' "$(_ts)" "${reason}" > "${dir}/switch-failed"
    chmod 600 "${dir}/switch-failed"
    _warn "Gateway switch for ${site} FAILED (${reason}); Traefik is back on Kong port ${kong}, GATEWAY_LIVE_PORT removed, ${dir}/switch-failed written"
}

# Check the gateway on <target> through Traefik, using the Host() rule of the site's file <file>,
# and put Kong's port <kong> back when it does not answer.
_gateway_verify_or_revert() {
    local site="$1" kong="$2" target="$3" file="$4" host
    host="$(grep -oE 'Host\(`[^`]+`\)' "${file}" | head -1 | sed -E 's/Host\(`([^`]+)`\)/\1/' || true)"
    if [[ -z "${host}" ]]; then
        _gateway_switch_failed "${site}" "${kong}" "no Host() rule in ${file} to check through Traefik" "${file}"
    elif _gateway_wait_healthy "${host}"; then
        _log "Gateway: Traefik now serves ${site} from port ${target}; /health and /api/v1/health answer 200"
    else
        _gateway_switch_failed "${site}" "${kong}" "/health or /api/v1/health did not answer 200 through Traefik on port ${target}" "${file}"
    fi
}

# Point the site's Traefik file at ${GATEWAY_LIVE_PORT:-KONG_HTTPS_PORT}.  No change when it
# already points there.  A move onto the Kong port (the default, or a rollback) is applied and
# not checked: Kong is the fallback, so there is nothing to revert to.  A move onto another port
# is checked through Traefik and reverted to Kong on failure.  Never fails the update.
_sync_traefik_gateway_port() {
    local site kong target file script current
    site="$(_dotenv_get COMPOSE_PROJECT_NAME || echo "${PROJECT_DIR##*/}")"
    site="${site:-${PROJECT_DIR##*/}}"
    kong="$(_dotenv_get KONG_HTTPS_PORT || true)"
    target="$(_dotenv_get GATEWAY_LIVE_PORT || true)"
    target="${target:-${kong}}"
    file="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}/${site}.yml"
    script="${SCRIPT_DIR}/../scripts/update-traefik-port.sh"
    [[ -n "${target}" && -f "${script}" && -f "${file}" ]] || return 0
    current="$(grep -oE '127\.0\.0\.1:[0-9]+' "${file}" | head -1 | cut -d: -f2 || true)"
    [[ "${current}" != "${target}" ]] || return 0
    if _gateway_twin_serving; then
        _warn "Gateway: a second gateway serves ${site} on port ${current} since a failed update; Traefik stays on it"
        return 0
    fi

    _log "Gateway: Traefik for ${site} is on port ${current:-?}, moving it to ${target}"
    if ! TRAEFIK_DYNAMIC_DIR="${file%/*}" bash "${script}" "${site}" "${target}"; then
        if [[ "${target}" == "${kong}" ]]; then
            _warn "Traefik for ${site} could not be moved to Kong port ${kong}"
        else
            _gateway_switch_failed "${site}" "${kong}" "update-traefik-port.sh failed for port ${target}" "${file}"
        fi
    elif [[ "${target}" != "${kong}" ]]; then
        _gateway_verify_or_revert "${site}" "${kong}" "${target}" "${file}"
    fi
    return 0
}
