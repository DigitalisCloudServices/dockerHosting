#!/usr/bin/env bats
# F2397: _sync_traefik_gateway_port (lib/update-site-gateway.sh). After the post-start hooks the
# updater points Traefik at ${GATEWAY_LIVE_PORT:-KONG_HTTPS_PORT}. A move onto the APISIX port is
# checked through Traefik (/health and /api/v1/health) and put back on Kong's port if it fails.
#
# The real scripts/update-traefik-port.sh patches a fixture Traefik file. curl is a stub that
# answers like a gateway on $HEALTHY_PORT: 200 while the Traefik file points there, else 502.

load 'helpers/common'

GATEWAY_LIB="${REPO_ROOT}/lib/update-site-gateway.sh"

setup() {
    setup_mocks
    setup_traefik_dirs
    mkdir -p "$TRAEFIK_DYNAMIC_DIR"
    PROJECT_DIR="$BATS_TEST_TMPDIR/shop"
    mkdir -p "$PROJECT_DIR/secrets"
    export TRAEFIK_FILE="$TRAEFIK_DYNAMIC_DIR/shop.yml"
    export CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
    : > "$CURL_LOG"
    printf 'COMPOSE_PROJECT_NAME=shop\nKONG_HTTPS_PORT=8443\nAPISIX_HTTPS_PORT=8444\n' > "$PROJECT_DIR/.env"
    _traefik_on 8443
    export HEALTHY_PORT=8444 BAD_PATH="" FLAKY_FIRST=0 STATUS_API="" STATUS_HEALTH=""
    create_mock_with_body curl '
echo "$*" >> "$CURL_LOG"
port=$(grep -oE "127\.0\.0\.1:[0-9]+" "$TRAEFIK_FILE" | head -1 | cut -d: -f2)
if [[ -n "$FLAKY_FIRST" && "$FLAKY_FIRST" -gt 0 && $(wc -l < "$CURL_LOG") -le "$FLAKY_FIRST" ]]; then printf 502; exit 0; fi
case "$*" in *"/api/v1/health") [[ -n "$STATUS_API" ]] && { printf "%s" "$STATUS_API"; exit 0; } ;; esac
case "$*" in *"/api/v1/health") ;; *"/health") [[ -n "$STATUS_HEALTH" ]] && { printf "%s" "$STATUS_HEALTH"; exit 0; } ;; esac
case "$*" in *"$BAD_PATH") [[ -n "$BAD_PATH" ]] && { printf 503; exit 0; } ;; esac
[[ "$port" == "$HEALTHY_PORT" ]] && printf 200 || printf 502'
}

teardown() {
    teardown_mocks
}

_traefik_on() {
    cat > "$TRAEFIK_FILE" << YAML
http:
  routers:
    shop:
      rule: "Host(\`shop.example.com\`) || Host(\`www.example.com\`)"
  services:
    shop:
      loadBalancer:
        servers:
          - url: "https://127.0.0.1:$1"
YAML
}

_traefik_port() {
    grep -oE '127\.0\.0\.1:[0-9]+' "$TRAEFIK_FILE" | head -1 | cut -d: -f2
}

# _sync — run the step the way update-site.sh does, with its helpers stubbed
_sync() {
    run bash -c '
        _ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
        _log() { echo "LOG $*"; }
        _warn() { echo "WARN $*"; }
        PROJECT_DIR="'"$PROJECT_DIR"'"; DOTENV="$PROJECT_DIR/.env"; SCRIPT_DIR="'"$REPO_ROOT"'/lib"
        _dotenv_get() { grep -E "^$1=" "$DOTENV" | tail -1 | cut -d= -f2- | tr -d "\""; }
        source "'"$GATEWAY_LIB"'"
        _sync_traefik_gateway_port'
}

@test "gateway switch: GATEWAY_LIVE_PORT unset and Traefik on Kong changes nothing and checks nothing" {
    _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ ! -s "$CURL_LOG" ]
    [ ! -e "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "gateway switch: Traefik already on the live port changes nothing and checks nothing" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    _traefik_on 8444
    _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
    [ ! -s "$CURL_LOG" ]
}

@test "gateway switch: moves Traefik to the live port and keeps it when both checks pass" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
    grep -q '^GATEWAY_LIVE_PORT=8444$' "$PROJECT_DIR/.env"
    [ ! -e "$PROJECT_DIR/secrets/gateway/switch-failed" ]
    [[ "$output" == *"serves shop from port 8444"* ]]
}

@test "gateway switch: checks both paths through Traefik with the site's own Host and SNI" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    GATEWAY_CHECK_INTERVAL=0 TRAEFIK_HTTPS_PORT=9443 _sync
    [ "$status" -eq 0 ]
    grep -q -- '--resolve shop.example.com:9443:127.0.0.1 https://shop.example.com:9443/health' "$CURL_LOG"
    grep -q -- 'https://shop.example.com:9443/api/v1/health' "$CURL_LOG"
}

@test "gateway switch: retries while the new gateway warms up, then keeps the switch" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    FLAKY_FIRST=3 GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
    [ ! -e "$PROJECT_DIR/secrets/gateway/switch-failed" ]
    [ "$(wc -l < "$CURL_LOG")" -gt 3 ]
}

@test "gateway switch: a failing health check puts Kong back, drops the .env line, writes switch-failed" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    HEALTHY_PORT=none GATEWAY_CHECK_TIMEOUT=0 GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    ! grep -q '^GATEWAY_LIVE_PORT=' "$PROJECT_DIR/.env"
    grep -q '^KONG_HTTPS_PORT=8443$' "$PROJECT_DIR/.env"
    grep -q '^APISIX_HTTPS_PORT=8444$' "$PROJECT_DIR/.env"
    f="$PROJECT_DIR/secrets/gateway/switch-failed"
    [ -f "$f" ]
    grep -qE '^time=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$' "$f"
    grep -q '^reason=.*did not answer 200 through Traefik on port 8444' "$f"
    [[ "$output" == *"WARN Gateway switch for shop FAILED"* ]]
}

@test "gateway switch: /api/v1/health alone failing is a failed switch" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    BAD_PATH=/api/v1/health GATEWAY_CHECK_TIMEOUT=0 GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ -f "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "gateway switch: Kong's port is never checked, so a revert cannot loop" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    HEALTHY_PORT=none GATEWAY_CHECK_TIMEOUT=0 GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    local probes
    probes=$(wc -l < "$CURL_LOG")
    # The failed run left Traefik on Kong and no GATEWAY_LIVE_PORT: the next run is a no-op.
    GATEWAY_CHECK_INTERVAL=0 _sync
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$CURL_LOG")" -eq "$probes" ]
    [ "$(_traefik_port)" = "8443" ]
}

@test "gateway switch: a rollback by hand (line removed, Traefik still on APISIX) moves to Kong without a check" {
    _traefik_on 8444
    _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ ! -s "$CURL_LOG" ]
    [ ! -e "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "gateway switch: the check is bounded by 20 s however large the timeout is set" {
    # A clock that jumps by the sleep, so the loop ends without waiting.
    run bash -c '
        _ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }; _log() { :; }; _warn() { :; }
        PROJECT_DIR="'"$PROJECT_DIR"'"; DOTENV="$PROJECT_DIR/.env"; SCRIPT_DIR="'"$REPO_ROOT"'/lib"
        _dotenv_get() { grep -E "^$1=" "$DOTENV" | tail -1 | cut -d= -f2- | tr -d "\""; }
        source "'"$GATEWAY_LIB"'"
        SECONDS=0
        _gateway_probe() { echo 502; }
        sleep() { SECONDS=$((SECONDS + $1)); }
        GATEWAY_CHECK_TIMEOUT=600 GATEWAY_CHECK_INTERVAL=7
        _gateway_wait_healthy shop.example.com || echo "gave up at ${SECONDS}s"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"gave up at 21s"* ]]
}

@test "gateway switch: a site file with no Host() rule cannot be checked, so Kong is restored" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    printf 'http:\n  services:\n    shop:\n      loadBalancer:\n        servers:\n          - url: "https://127.0.0.1:8443"\n' > "$TRAEFIK_FILE"
    _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    grep -q 'no Host() rule' "$PROJECT_DIR/secrets/gateway/switch-failed"
    ! grep -q '^GATEWAY_LIVE_PORT=' "$PROJECT_DIR/.env"
}

@test "gateway switch: update-traefik-port.sh failing for the APISIX port is a failed switch too" {
    echo "GATEWAY_LIVE_PORT=99999" >> "$PROJECT_DIR/.env"
    _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    grep -q 'update-traefik-port.sh failed for port 99999' "$PROJECT_DIR/secrets/gateway/switch-failed"
    ! grep -q '^GATEWAY_LIVE_PORT=' "$PROJECT_DIR/.env"
}

@test "gateway switch: a site with no Traefik file is left alone" {
    rm "$TRAEFIK_FILE"
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    _sync
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    grep -q '^GATEWAY_LIVE_PORT=8444$' "$PROJECT_DIR/.env"
}

# ── wiring: update-site.sh runs the step after the post-start hooks ──────────────────────────────

# A post-start hook that does what the site's gateway hook does once parity passed.
_install_cutover_hook() {
    mkdir -p "$PROJECT_DIR/infra/hooks" "$PROJECT_DIR/artifact-cache"
    printf '{"version":"1","hooks":[{"script":"infra/hooks/cutover.sh","trigger":"%s","phase":"post-start"}]}\n' "$1" \
        > "$PROJECT_DIR/infra/lifecycle-hooks.json"
    printf '#!/bin/bash\necho "GATEWAY_LIVE_PORT=8444" >> "%s/.env"\n' "$PROJECT_DIR" > "$PROJECT_DIR/infra/hooks/cutover.sh"
    printf 'GCS_BUCKET=gs://fake\nINFRA_HASH=aabbccdd1122\nINFRA_ARTIFACT=./artifact-cache/infra-aabbccdd1122.tar.gz\n' >> "$PROJECT_DIR/.env"
    echo '{}' > "$PROJECT_DIR/secrets/gcs_service_account.json"
    export GATEWAY_CHECK_INTERVAL=0
}

@test "update-site: a hook that sets GATEWAY_LIVE_PORT moves Traefik in the hooks-only run" {
    _install_cutover_hook update
    run bash "$REPO_ROOT/lib/update-site.sh" "$PROJECT_DIR" --skip-artifact-download --always-run-hooks
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
}

@test "update-site: the same hook moves Traefik in the full update run, and a failed check keeps Kong" {
    create_mock docker
    _install_cutover_hook bootstrap
    HEALTHY_PORT=none GATEWAY_CHECK_TIMEOUT=0 run bash "$REPO_ROOT/lib/update-site.sh" "$PROJECT_DIR" \
        --skip-artifact-download --trigger bootstrap
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ -f "$PROJECT_DIR/secrets/gateway/switch-failed" ]
    [[ "$output" == *"Update complete"* ]]
}

# ── the F177 gate: a gated host answers 401 on /api/v1/health through either gateway ──────────────

# _status_ok <path> <status> <gate> — runs the pure decision
_status_ok() {
    run bash -c 'source "'"$GATEWAY_LIB"'"; _gateway_status_ok "$1" "$2" "$3"' _ "$1" "$2" "$3"
}

# MC/DC over (status is 200, path is /api/v1/health, gate is on, status is 401): each pair below
# differs in one condition and flips the outcome.
@test "gateway status: 200 is fine on both paths, gate on or off" {
    local path gate
    for path in /health /api/v1/health; do
        for gate in on off; do
            _status_ok "$path" 200 "$gate"
            [ "$status" -eq 0 ]
        done
    done
}

@test "gateway status: 401 on /api/v1/health passes with the gate on" {
    _status_ok /api/v1/health 401 on
    [ "$status" -eq 0 ]
}

@test "gateway status: 401 on /api/v1/health fails with the gate off (gate decides)" {
    _status_ok /api/v1/health 401 off
    [ "$status" -ne 0 ]
}

@test "gateway status: 401 on /health fails even with the gate on (path decides)" {
    _status_ok /health 401 on
    [ "$status" -ne 0 ]
}

@test "gateway status: 5xx, 404 and 000 fail everywhere (status decides)" {
    local code
    for code in 000 404 500 502 503; do
        _status_ok /api/v1/health "$code" on
        [ "$status" -ne 0 ]
        _status_ok /health "$code" off
        [ "$status" -ne 0 ]
    done
}

@test "gateway switch: gated host (KONG_BASIC_AUTH_ENABLED unset) keeps the switch on 200 and 401" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    STATUS_API=401 GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
    [ ! -e "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "gateway switch: KONG_BASIC_AUTH_ENABLED=true is gated too" {
    printf 'GATEWAY_LIVE_PORT=8444\nKONG_BASIC_AUTH_ENABLED=true\n' >> "$PROJECT_DIR/.env"
    STATUS_API=401 GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$(_traefik_port)" = "8444" ]
}

@test "gateway switch: ungated host (false) reverts on a 401 from /api/v1/health" {
    printf 'GATEWAY_LIVE_PORT=8444\nKONG_BASIC_AUTH_ENABLED=false\n' >> "$PROJECT_DIR/.env"
    STATUS_API=401 GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ -f "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "gateway switch: ungated host keeps the switch on 200" {
    printf 'GATEWAY_LIVE_PORT=8444\nKONG_BASIC_AUTH_ENABLED=false\n' >> "$PROJECT_DIR/.env"
    GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$(_traefik_port)" = "8444" ]
}

@test "gateway switch: only the exact text false turns the gate off (FALSE is still gated)" {
    printf 'GATEWAY_LIVE_PORT=8444\nKONG_BASIC_AUTH_ENABLED=FALSE\n' >> "$PROJECT_DIR/.env"
    STATUS_API=401 GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$(_traefik_port)" = "8444" ]
}

@test "gateway switch: a 401 on /health reverts, gate on or off" {
    local gate
    for gate in true false; do
        printf 'GATEWAY_LIVE_PORT=8444\nKONG_BASIC_AUTH_ENABLED=%s\n' "$gate" > "$BATS_TEST_TMPDIR/add"
        grep -v '^KONG_BASIC\|^GATEWAY_LIVE' "$PROJECT_DIR/.env" > "$BATS_TEST_TMPDIR/base"
        cat "$BATS_TEST_TMPDIR/base" "$BATS_TEST_TMPDIR/add" > "$PROJECT_DIR/.env"
        _traefik_on 8443
        rm -f "$PROJECT_DIR/secrets/gateway/switch-failed"
        STATUS_HEALTH=401 GATEWAY_CHECK_TIMEOUT=0 _sync
        [ "$(_traefik_port)" = "8443" ]
        [ -f "$PROJECT_DIR/secrets/gateway/switch-failed" ]
    done
}

@test "gateway switch: a 404 or 5xx from /api/v1/health reverts even on a gated host" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    STATUS_API=404 GATEWAY_CHECK_TIMEOUT=0 _sync
    [ "$(_traefik_port)" = "8443" ]
}

# ── fresh deploy: deploy-site.sh runs the step after it writes the Traefik file ──────────────────

@test "sync-traefik-gateway-port.sh: moves a freshly written Traefik file to the live port" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    GATEWAY_CHECK_INTERVAL=0 run bash "$SCRIPTS_DIR/sync-traefik-gateway-port.sh" "$PROJECT_DIR"
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8444" ]
}

@test "sync-traefik-gateway-port.sh: a failed check puts Kong back and still exits 0" {
    echo "GATEWAY_LIVE_PORT=8444" >> "$PROJECT_DIR/.env"
    HEALTHY_PORT=none GATEWAY_CHECK_TIMEOUT=0 run bash "$SCRIPTS_DIR/sync-traefik-gateway-port.sh" "$PROJECT_DIR"
    [ "$status" -eq 0 ]
    [ "$(_traefik_port)" = "8443" ]
    [ -f "$PROJECT_DIR/secrets/gateway/switch-failed" ]
}

@test "sync-traefik-gateway-port.sh: rejects a missing deploy dir or .env" {
    run bash "$SCRIPTS_DIR/sync-traefik-gateway-port.sh"
    [ "$status" -eq 1 ]
    run bash "$SCRIPTS_DIR/sync-traefik-gateway-port.sh" "$BATS_TEST_TMPDIR/nope"
    [ "$status" -eq 1 ]
}

@test "deploy-site.sh runs the gateway sync after the Traefik file and the backend CA step, before step 8" {
    local deploy="$REPO_ROOT/deploy-site.sh" ca sync step8
    ca=$(grep -n 'sync-traefik-backend-ca.sh"$' "$deploy" | head -1 | cut -d: -f1)
    sync=$(grep -n 'sync-traefik-gateway-port.sh"$' "$deploy" | head -1 | cut -d: -f1)
    step8=$(grep -n 'STEP 8:' "$deploy" | head -1 | cut -d: -f1)
    [ -n "$ca" ] && [ -n "$sync" ] && [ -n "$step8" ]
    [ "$ca" -lt "$sync" ]
    [ "$sync" -lt "$step8" ]
}
