#!/usr/bin/env bash
# lib/update-site-gateway-switch.sh
#
# Replace a site's gateway without a gap (VelaAir F2674), sourced by update-site.sh.
# Defines functions only.
#
# Traefik forwards a site to one gateway container on one loopback port, so recreating that
# container in place leaves nothing listening for a few seconds. When compose is about to recreate
# it, a temporary second gateway (the twin: same service, new config, another port) takes over:
#
#   start twin -> healthy -> Traefik to the twin -> recreate the gateway -> healthy
#              -> Traefik back -> remove the twin
#
# The site ends on the port it started on, so nothing else has to know. With too little memory for
# a twin the gateway is recreated in place, with the short outage that brings (owner, 2026-12-29).
#
# When something fails, whichever gateway works keeps serving and the update stops:
#   the twin does not start or answer    Traefik stays on (or returns to) the old gateway
#   the new gateway does not come up     Traefik stays on the twin, which is left running; the next
#                                        gateway update carries on from there
#
# Tunables (environment): TRAEFIK_DYNAMIC_DIR, GATEWAY_MEMINFO, GATEWAY_HEALTH_TIMEOUT (120 s),
# GATEWAY_SETTLE_S (5 s: Traefik's file reload), GATEWAY_STOP_GRACE_S (30 s for open requests).
#
# Uses from update-site.sh: _log _warn _dotenv_get _dc_up_with_recover, PROJECT_DIR DOTENV;
# from update-site-gateway.sh: _gateway_wait_healthy.

GW_MEMORY_MARGIN_MIB=256 # head-room above the live gateway's use, as deploy-blue-green.sh keeps
# Outside 8443-8543, where sites get their own gateway ports.
GW_TWIN_FIRST_PORT=8544
GW_TWIN_LAST_PORT=8643

_gw_dc() { docker compose --project-directory "${PROJECT_DIR}" --env-file "${DOTENV}" "$@"; }

_gw_site() {
    local site
    site="$(_dotenv_get COMPOSE_PROJECT_NAME || true)"
    printf '%s' "${site:-${PROJECT_DIR##*/}}"
}

# Name of the twin of service <svc>.
_gw_twin_name() { printf '%s-%s-twin' "$(_gw_site)" "$1"; }

# "<host port> <container port>" that container <c> publishes on the loopback, or nothing.
_gw_ports() {
    docker port "$1" 2> /dev/null |
        sed -nE 's|^([0-9]+)/tcp -> 127\.0\.0\.1:([0-9]+)$|\2 \1|p' | head -1 || true
}

# The running container of <svc>, or nothing. One-off containers (the twin) are not listed.
_gw_cid() { _gw_dc ps -q "$1" 2> /dev/null | head -1 || true; }

# Succeed when compose would recreate <svc>, or <force> is set. A dry run sees a changed config and
# a changed image alike. If it cannot tell, the caller's plain `up` decides, as it always did.
_gw_would_recreate() {
    [[ -z "$2" ]] || return 0
    _gw_dc up --dry-run -d --no-deps "$1" 2>&1 | grep -E 'Recreate' > /dev/null
}

# Succeed when memory holds a second copy of container <cid>; print the figures either way.
_gw_memory_ok() {
    local avail usage need
    avail="$(awk '/^MemAvailable:/ { printf "%d", $2 / 1024 }' "${GATEWAY_MEMINFO:-/proc/meminfo}" 2> /dev/null || true)"
    usage="$(docker stats --no-stream --format '{{.MemUsage}}' "$1" 2> /dev/null | awk '{
        n = $1; u = $1; sub(/[A-Za-z]+$/, "", n); sub(/^[0-9.]+/, "", u)
        m = (u ~ /^G/) ? 1024 : (u ~ /^M/) ? 1 : (u ~ /^[kK]/) ? 1 / 1024 : 1 / 1048576
        printf "%d", n * m + 0.5 }' || true)"
    if [[ ! "${avail}" =~ ^[0-9]+$ || ! "${usage}" =~ ^[0-9]+$ ]]; then
        printf 'memory unreadable'
        return 1
    fi
    need=$((usage + GW_MEMORY_MARGIN_MIB))
    printf 'available %s MiB, needed %s MiB' "${avail}" "${need}"
    [[ "${avail}" -ge "${need}" ]]
}

# The first twin port nothing listens on.
_gw_free_port() {
    local p busy
    busy=" $({ ss -tln 2> /dev/null || true; } | awk 'NR > 1 { n = split($4, a, ":"); print a[n] }' | tr '\n' ' ') "
    for ((p = GW_TWIN_FIRST_PORT; p <= GW_TWIN_LAST_PORT; p++)); do
        [[ "${busy}" == *" ${p} "* ]] || { printf '%s' "${p}" && return 0; }
    done
    return 1
}

# Wait until Docker reports container <c> healthy (or running, when it has no health check).
_gw_wait_container() {
    local end st
    end=$((SECONDS + ${GATEWAY_HEALTH_TIMEOUT:-120}))
    while :; do
        st="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2> /dev/null || echo missing)"
        case "${st}" in
            "running healthy" | "running none") return 0 ;;
            exited* | dead* | missing)
                _warn "Gateway: container $1 is ${st}"
                return 1
                ;;
        esac
        if [[ "${SECONDS}" -ge "${end}" ]]; then
            _warn "Gateway: container $1 is not healthy in time (last state: ${st})"
            return 1
        fi
        sleep 2
    done
}

# Traefik files that forward to loopback port <port>. A site can have several (one per host name).
_gw_traefik_files() {
    grep -lE "127\.0\.0\.1:$1([^0-9]|\$)" "${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"/*.yml 2> /dev/null || true
}

# Point every Traefik file that forwards to port <from> at port <to>, then give Traefik time to
# reload. Each file is replaced in one step, so Traefik never reads half of one.
_gw_move_traefik() {
    local from="$1" to="$2" file tmp
    while IFS= read -r file; do
        [[ -n "${file}" ]] || continue
        tmp="$(mktemp "${file}.XXXXXX")" || return 1
        if ! cp -p "${file}" "${tmp}" ||
            ! sed -E "s/127\.0\.0\.1:${from}([^0-9]|\$)/127.0.0.1:${to}\1/g" "${file}" > "${tmp}" ||
            ! mv "${tmp}" "${file}"; then
            rm -f "${tmp}"
            return 1
        fi
        _log "Gateway: ${file##*/} now forwards to port ${to} (was ${from})"
    done <<< "$(_gw_traefik_files "${from}")"
    sleep "${GATEWAY_SETTLE_S:-5}"
}

# The gateway behind port <port> answers through Traefik (or around it, when Traefik demands a client
# certificate: _gateway_wait_healthy), for the first host of the site's own file
# (an extra file's host, api. or tiles., need not serve /api/v1/health).
_gw_answers() {
    local file host
    file="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}/$(_gw_site).yml"
    [[ $'\n'"$(_gw_traefik_files "$1")"$'\n' == *$'\n'"${file}"$'\n'* ]] || return 1
    # shellcheck disable=SC2016 # the backquotes are Traefik's
    host="$(grep -oE 'Host\(`[^`]+`\)' "${file}" | head -1 | sed -E 's/Host\(`([^`]+)`\)/\1/' || true)"
    [[ -n "${host}" ]] && _gateway_wait_healthy "${host}" "$1" "${file}"
}

_gw_remove_twin() {
    docker stop -t "${GATEWAY_STOP_GRACE_S:-30}" "$1" > /dev/null 2>&1 || true
    docker rm -f "$1" > /dev/null 2>&1 || _warn "Gateway: could not remove $1"
}

# Start the twin of <svc> on a free port, publishing container port <target>. On failure nothing of
# it is left and the live gateway has not been touched.
_gw_start_twin() {
    local svc="$1" target="$2" twin port
    twin="$(_gw_twin_name "${svc}")"
    port="$(_gw_free_port)" || { _warn "Gateway: no free port for a second gateway" && return 1; }
    if _gw_dc run -d --no-deps --name "${twin}" -p "127.0.0.1:${port}:${target}" "${svc}" > /dev/null &&
        docker update --restart unless-stopped "${twin}" > /dev/null && _gw_wait_container "${twin}"; then
        return 0
    fi
    _gw_remove_twin "${twin}"
    return 1
}

# Move Traefik from <from> to the twin on <to>; back again, and no twin, when it does not answer.
_gw_to_twin() {
    local twin="$1" from="$2" to="$3"
    if _gw_move_traefik "${from}" "${to}" && _gw_answers "${to}"; then return 0; fi
    _warn "Gateway: ${twin} does not answer through Traefik; the live gateway keeps serving"
    _gw_move_traefik "${to}" "${from}" || _warn "Gateway: a Traefik file still names port ${to}; set it to ${from} by hand"
    _gw_remove_twin "${twin}"
    return 1
}

# With Traefik on the twin: recreate <svc>, check it, move Traefik back to port <port>.
_gw_replace_behind_twin() {
    local svc="$1" twin="$2" port="$3" twin_port="$4" cid
    cid="$(_gw_cid "${svc}")"
    # Requests still open on the old gateway get time to finish; compose would allow only 10 s.
    [[ -z "${cid}" ]] || docker stop -t "${GATEWAY_STOP_GRACE_S:-30}" "${cid}" > /dev/null 2>&1 || true
    if _dc_up_with_recover -d --force-recreate --no-deps "${svc}" &&
        cid="$(_gw_cid "${svc}")" && [[ -n "${cid}" ]] && _gw_wait_container "${cid}" &&
        _gw_move_traefik "${twin_port}" "${port}"; then
        if _gw_answers "${port}"; then
            _gw_remove_twin "${twin}"
            _log "Gateway: ${svc} replaced without a gap; Traefik is back on port ${port}"
            return 0
        fi
    fi
    _gw_move_traefik "${port}" "${twin_port}" || _warn "Gateway: a Traefik file still names port ${port}; set it to ${twin_port} by hand"
    _warn "Gateway: the new ${svc} did not come up; ${twin} keeps serving on port ${twin_port}. Fix ${svc} and run the update again with --force (this one has already recorded its hashes, so a plain run finds nothing to do)."
    return 1
}

# Bring gateway <svc> up; <force> is "" or "--force-recreate". The only entry point.
_gateway_up() {
    local svc="$1" force="$2" twin cid ports port target twin_port figures
    twin="$(_gw_twin_name "${svc}")"
    port="$(_dotenv_get GATEWAY_LIVE_PORT || true)"
    port="${port:-$(_dotenv_get APISIX_HTTPS_PORT || true)}"

    # A twin an earlier run left behind: serving (carry on from there) or idle (remove it).
    twin_port="$(_gw_ports "${twin}" | cut -d' ' -f1)"
    if [[ -n "${twin_port}" && -n "${port}" && -n "$(_gw_traefik_files "${twin_port}")" ]]; then
        _log "Gateway: ${twin} is serving since an earlier update; replacing ${svc} behind it"
        _gw_replace_behind_twin "${svc}" "${twin}" "${port}" "${twin_port}"
        return
    fi
    if docker inspect "${twin}" > /dev/null 2>&1; then _gw_remove_twin "${twin}"; fi

    cid="$(_gw_cid "${svc}")"
    ports=""
    [[ -z "${cid}" ]] || ports="$(_gw_ports "${cid}")"
    port="${ports%% *}"
    target="${ports##* }"
    # Nothing live to protect, nothing to replace, or not behind Traefik: compose alone.
    if [[ -z "${ports}" || -z "$(_gw_traefik_files "${port}")" ]] || ! _gw_would_recreate "${svc}" "${force}"; then
        # shellcheck disable=SC2086
        _dc_up_with_recover -d ${force} --no-deps "${svc}"
        return
    fi
    if ! figures="$(_gw_memory_ok "${cid}")"; then
        _warn "Gateway: no room for a second ${svc} (${figures}); replacing it in place, with a short outage"
        # shellcheck disable=SC2086
        _dc_up_with_recover -d ${force} --no-deps "${svc}"
        return
    fi
    _log "Gateway: replacing ${svc} behind a second one (${figures})"
    if ! _gw_start_twin "${svc}" "${target}"; then
        _warn "Gateway: the new ${svc} does not start; the live one keeps serving on port ${port}"
        return 1
    fi
    twin_port="$(_gw_ports "${twin}" | cut -d' ' -f1)"
    _gw_to_twin "${twin}" "${port}" "${twin_port}" || return 1
    _gw_replace_behind_twin "${svc}" "${twin}" "${port}" "${twin_port}"
}

# Succeed while a twin serves the site: Traefik must then stay where it is.
_gateway_twin_serving() {
    local port
    port="$(docker ps --filter "name=^$(_gw_site)-.*-twin\$" --format '{{.Names}}' 2> /dev/null | while IFS= read -r c; do _gw_ports "${c}"; done | head -1 | cut -d' ' -f1 || true)"
    [[ -n "${port}" && -n "$(_gw_traefik_files "${port}")" ]]
}
