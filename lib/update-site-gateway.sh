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
# A Traefik that demands a client certificate (tls.options clientAuth, e.g. Cloudflare Authenticated
# Origin Pulls) ends every local handshake, so nothing on this host can go through it. The control
# stays as it is. Its own TLS alert shows that Traefik is up, and the check is then made in two
# halves (_gateway_check_around_traefik): Traefik's API must say that it forwards the site to the
# port, and the port itself must answer the same two paths with a certificate Traefik would accept.
# An API that cannot be read is logged as a WARN and does not fail the check.
#
# Files and variables (the contract with the site's hook):
#   .env  GATEWAY_LIVE_PORT        read; removed on a failed switch
#   .env  KONG_HTTPS_PORT          read; the port restored on failure
#   .env  KONG_BASIC_AUTH_ENABLED  read; the F177 gate is off only when it is exactly "false"
#   secrets/gateway/switch-failed  written on failure; two lines: "time=<UTC ISO-8601>" and
#                                  "reason=<text>".  The hook finds it, holds the site on Kong and
#                                  never retries by itself.
#   ${TRAEFIK_DIR}/dashboard-credentials  read; the API login install-traefik.sh stored there
# Tunables (environment): TRAEFIK_DIR (/etc/traefik), TRAEFIK_DYNAMIC_DIR, TRAEFIK_HTTPS_PORT (443),
# TRAEFIK_API_PORT (8080), GATEWAY_CHECK_TIMEOUT (seconds, at most 20), GATEWAY_CHECK_INTERVAL
# (seconds between rounds, 2).
#
# Also run by scripts/sync-traefik-gateway-port.sh, which deploy-site.sh calls on a fresh deploy.
#
# Uses from update-site.sh: _log _warn _dotenv_get, PROJECT_DIR DOTENV SCRIPT_DIR.

# Print the HTTP status Traefik answers for <path> on host <host>, 000 when it cannot connect, or
# client-cert when Traefik is up and refuses the handshake for want of a client certificate.
# Goes to the local websecure port with --resolve so the SNI and Host header are the site's own.
_gateway_probe() {
    local host="$1" path="$2" port="${TRAEFIK_HTTPS_PORT:-443}" out
    if out="$(curl -sSk -o /dev/null -w '%{http_code}' --max-time 3 \
        --resolve "${host}:${port}:127.0.0.1" "https://${host}:${port}${path}" 2>&1)"; then
        printf '%s' "${out}"
    elif [[ "${out}" == *"certificate required"* || "${out}" == *"reason(1116)"* ]]; then
        # TLS 1.3 alert 116, certificate_required. LibreSSL prints the number only (1000 + 116).
        printf client-cert
    else
        printf 000
    fi
}

# Print the HTTP status the gateway itself answers for <path> on loopback port <port>. Connects as
# Traefik does: by IP, so without SNI, and checking the certificate against the CA in the site's
# Traefik file <file>. A site without one has no CA to check against (insecureSkipVerify).
_gateway_probe_port() {
    local host="$1" path="$2" port="$3" file="$4" ca tls=(-k)
    ca="$(grep -A1 'rootCAs:' "${file}" | grep -oE "/[^] \"',]+" | head -1 || true)"
    [[ -z "${ca}" ]] || tls=(--cacert "${ca}")
    # On a failed connection curl prints 000 itself.
    curl -s "${tls[@]}" -o /dev/null -w '%{http_code}' --max-time 3 -H "Host: ${host}" \
        "https://127.0.0.1:${port}${path}" 2> /dev/null || true
}

# Print the loopback ports that Traefik's own API says it forwards <host> to, one per line. This is
# the configuration it is serving, not the file on disk. Fail when the API cannot be read.
_gateway_traefik_ports() {
    local password
    password="$(sed -n 's/^password: *//p' "${TRAEFIK_DIR:-/etc/traefik}/dashboard-credentials" 2> /dev/null || true)"
    [[ -n "${password}" ]] || return 1
    # The password goes in on stdin, so that it never shows in the process list.
    printf 'user = "admin:%s"\n' "${password}" |
        curl -sf --max-time 3 -K - "http://127.0.0.1:${TRAEFIK_API_PORT:-8080}/api/rawdata" 2> /dev/null |
        python3 -c '
import json, sys
raw = json.load(sys.stdin)
for name, router in raw["routers"].items():
    if "Host(`" + sys.argv[1] + "`)" not in router.get("rule", ""):
        continue
    ref = router.get("service", "")
    service = raw["services"].get(ref if "@" in ref else ref + "@" + name.rsplit("@", 1)[-1], {})
    if "disabled" in (router.get("status"), service.get("status")):
        continue
    for server in service.get("loadBalancer", {}).get("servers", []):
        print(server["url"].rsplit(":", 1)[-1])
' "$1" 2> /dev/null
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

# One round of the check for a Traefik that demands a client certificate: its API must name <port>
# for <host>, and the port itself must answer. On failure say why in <why>, the caller's variable.
_gateway_check_around_traefik() {
    local host="$1" port="$2" file="$3" gate="$4" ports known=true health api
    ports="$(_gateway_traefik_ports "${host}")" || known=false
    ports="${ports//$'\n'/ }"
    if [[ "${known}" == true && " ${ports} " != *" ${port} "* ]]; then
        why="Traefik's API says it forwards ${host} to port ${ports:-none}, not ${port}"
        return 1
    fi
    health="$(_gateway_probe_port "${host}" /health "${port}" "${file}")"
    api="$(_gateway_probe_port "${host}" /api/v1/health "${port}" "${file}")"
    if ! _gateway_status_ok /health "${health}" "${gate}" || ! _gateway_status_ok /api/v1/health "${api}" "${gate}"; then
        why="port ${port} itself answers ${health} on /health and ${api} on /api/v1/health"
        return 1
    fi
    if [[ "${known}" == true ]]; then
        _log "Gateway: Traefik demands a client certificate, so its API was read (${host} goes to port ${port}) and port ${port} was checked directly"
    else
        _warn "Gateway: NOT VERIFIED that Traefik forwards ${host} to port ${port}: it demands a client certificate and its API cannot be read. Port ${port} itself answers; check the site from outside."
    fi
}

# Succeed once /health and /api/v1/health both answer acceptably (_gateway_status_ok) for <host>,
# through Traefik; or, when Traefik demands a client certificate, around it, for the gateway on
# <port> and the site's Traefik file <file>.  The gate is off only when KONG_BASIC_AUTH_ENABLED is
# exactly "false" in the .env (the compose file gives APISIX the same value).  Retries every
# GATEWAY_CHECK_INTERVAL seconds for at most GATEWAY_CHECK_TIMEOUT (capped at 20) so the whole step
# stays around 30 s even when each probe waits out its own 3 s limit.
_gateway_wait_healthy() {
    local host="$1" port="$2" file="$3" timeout="${GATEWAY_CHECK_TIMEOUT:-20}" gate=on end health why=""
    [[ "$(_dotenv_get KONG_BASIC_AUTH_ENABLED || true)" != false ]] || gate=off
    [[ "${timeout}" -le 20 ]] || timeout=20
    end=$((SECONDS + timeout))
    while :; do
        health="$(_gateway_probe "$host" /health)"
        if [[ "${health}" == client-cert ]]; then
            if _gateway_check_around_traefik "${host}" "${port}" "${file}" "${gate}"; then return 0; fi
        elif _gateway_status_ok /health "${health}" "${gate}" &&
            _gateway_status_ok /api/v1/health "$(_gateway_probe "$host" /api/v1/health)" "${gate}"; then
            return 0
        fi
        [[ "${SECONDS}" -lt "${end}" ]] || break
        sleep "${GATEWAY_CHECK_INTERVAL:-2}"
    done
    [[ -z "${why}" ]] || _warn "Gateway: Traefik demands a client certificate, so it was checked from beside it: ${why}"
    return 1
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
    elif _gateway_wait_healthy "${host}" "${target}" "${file}"; then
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
