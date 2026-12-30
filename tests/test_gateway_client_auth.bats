#!/usr/bin/env bats
# The gateway check on a host whose Traefik demands a client certificate (tls.options clientAuth,
# Cloudflare Authenticated Origin Pulls): no local request gets through Traefik, so a healthy
# gateway used to look dead and the update stopped half way (VelaAir F2674, production 2026-12-30).
#
# curl is real, and so are the listeners it talks to (tests/fixtures/client_auth_rig.py). docker is
# faked: it only has to say which container publishes which port.

load 'helpers/common'

setup_file() {
    export CERTS="$BATS_FILE_TMPDIR/certs"
    mkdir -p "$CERTS"
    cd "$CERTS"
    _issue ca CA cert
    _issue other-ca CA other-cert
    mv other-cert.key other-key.pem
    mv cert.key key.pem
}

# _issue <ca name> <subject> <cert name> — a CA, and a certificate for 127.0.0.1 signed by it
_issue() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
        -keyout "$1.key" -out "$1.pem" -subj "/CN=$2" 2> /dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$3.key" -out "$3.csr" -subj "/CN=gateway" 2> /dev/null
    printf 'subjectAltName=IP:127.0.0.1\n' > ext
    openssl x509 -req -in "$3.csr" -CA "$1.pem" -CAkey "$1.key" -CAcreateserial -days 2 \
        -extfile ext -out "$3.pem" 2> /dev/null
}

setup() {
    setup_mocks
    export RIG="$BATS_TEST_TMPDIR/rig" ST="$BATS_TEST_TMPDIR/state" PROJ="$BATS_TEST_TMPDIR/velaair"
    export TRAEFIK_DIR="$BATS_TEST_TMPDIR/traefik" LOG="$BATS_TEST_TMPDIR/log"
    export TRAEFIK_DYNAMIC_DIR="$TRAEFIK_DIR/dynamic" SITE="$TRAEFIK_DIR/dynamic/velaair.yml"
    export GATEWAY_SETTLE_S=0 GATEWAY_CHECK_TIMEOUT=1 GATEWAY_CHECK_INTERVAL=0.2 GATEWAY_HEALTH_TIMEOUT=0
    export GATEWAY_MEMINFO="$BATS_TEST_TMPDIR/meminfo"
    mkdir -p "$RIG" "$ST" "$PROJ" "$TRAEFIK_DYNAMIC_DIR"
    cp "$CERTS"/*.pem "$RIG/"
    echo 'MemAvailable: 9999999 kB' > "$GATEWAY_MEMINFO"
    printf 'username: admin\npassword: pa55\n' > "$TRAEFIK_DIR/dashboard-credentials"
    : > "$RIG/requests"
    : > "$LOG"
    _site_on 1
    python3 "$REPO_ROOT/tests/fixtures/client_auth_rig.py" "$RIG" "$SITE" 3>&- 2> "$BATS_TEST_TMPDIR/rig.err" &
    RIG_PID=$!
    for _ in $(seq 100); do [ ! -f "$RIG/port-ready" ] || break; sleep 0.1; done
    LIVE="$(cat "$RIG/port-live")"
    export LIVE TWIN="$(cat "$RIG/port-twin")" DEAD="$(cat "$RIG/port-dead")"
    export TRAEFIK_API_PORT="$(cat "$RIG/port-api")"
    _traefik demand
    _site_on "$LIVE"
    printf 'APISIX_HTTPS_PORT=%s\nGATEWAY_LIVE_PORT=%s\nKONG_BASIC_AUTH_ENABLED=false\n' "$LIVE" "$LIVE" > "$PROJ/.env"
    echo "$LIVE" > "$ST/main"
    create_mock ss
    create_mock_with_body docker '
echo "$(grep -oE "127.0.0.1:[0-9]+" "$SITE" | cut -d: -f2) $*" >> "$LOG"
last="${@: -1}"
case "$*" in
    port\ *) [ -f "$ST/$2" ] || exit 1; echo "9443/tcp -> 127.0.0.1:$(cat "$ST/$2")" ;;
    stats\ *) echo "1MiB / 768MiB" ;;
    inspect\ -f\ *) [ -f "$ST/$last" ] || exit 1; echo "running healthy" ;;
    inspect\ *) [ -f "$ST/$last" ] ;;
    rm\ *) rm -f "${ST:?}/${last:?}" ;;
    *" ps -q "*) echo main ;;
    *"--dry-run"*) echo " Container velaair-apisix-1 Recreate" ;;
    *" run -d "*) echo "$GW_TWIN_FIRST_PORT" > "$ST/velaair-apisix-twin" ;;
esac
exit $?'
}

teardown() {
    kill "$RIG_PID" 2> /dev/null || true
    wait "$RIG_PID" 2> /dev/null || true
    teardown_mocks
}

# The Traefik that serves this test: demand (clientAuth), open (no clientAuth) or dead (no process).
_traefik() { TRAEFIK_HTTPS_PORT="$(cat "$RIG/port-$1")" && export TRAEFIK_HTTPS_PORT; }

# The site's Traefik file, forwarding to port $1 and trusting the CA $2 (default: the right one).
_site_on() {
    cat > "$SITE" << YAML
http:
  routers:
    velaair:
      rule: "Host(\`uat.example.com\`)"
  serversTransports:
    velaair-transport:
      rootCAs:
        - ${2:-$RIG/ca.pem}
  services:
    velaair:
      loadBalancer:
        servers:
          - url: "https://127.0.0.1:$1"
YAML
}

_site_port() { grep -oE '127\.0\.0\.1:[0-9]+' "$SITE" | cut -d: -f2; }

# _run <code> [<port the twin gets>] — run <code> with the two libraries and update-site.sh's helpers
_run() {
    : > "$LOG"
    GW_TWIN_TEST_PORT="${2:-$TWIN}" run bash -c '
        set -euo pipefail
        _ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
        _log() { echo "LOG $*"; }; _warn() { echo "WARN $*"; }
        PROJECT_DIR="$PROJ"; DOTENV="$PROJ/.env"; SCRIPT_DIR="'"$REPO_ROOT"'/lib"
        _dotenv_get() { grep -E "^$1=" "$DOTENV" | cut -d= -f2- || true; }
        _dc_up_with_recover() { docker compose --project-directory p up "$@"; }
        source "$SCRIPT_DIR/update-site-gateway.sh"
        source "$SCRIPT_DIR/update-site-gateway-switch.sh"
        export GW_TWIN_FIRST_PORT="$GW_TWIN_TEST_PORT"; GW_TWIN_LAST_PORT="$GW_TWIN_TEST_PORT"
        '"$1"
}

_replace() { _run '_gateway_up apisix ""' "$@"; }

# Fail unless the output holds $1.
_says() { [[ "$output" == *"$1"* ]] || { echo "no '$1' in: $output"; return 1; }; }

# Fail when a request reached listener $1.
_unasked() { [ "$(grep -c "^$1 " "$RIG/requests")" = 0 ]; }

# The live gateway was never stopped, the twin is gone and Traefik is back where it was.
_refused_and_restored() {
    [ "$status" -ne 0 ] || return 1
    [ "$(grep -cE 'stop .*main$| up -d ' "$LOG")" = 0 ] || return 1
    [ ! -f "$ST/velaair-apisix-twin" ] || return 1
    [ "$(_site_port)" = "$LIVE" ]
}

@test "client auth: a healthy gateway is replaced although no local request gets through Traefik" {
    _replace
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _says "replaced without a gap"
    _says "uat.example.com goes to port $TWIN"
    _says "uat.example.com goes to port $LIVE"
    [ "$(_site_port)" = "$LIVE" ]
    _unasked demand
    grep -qx 'twin /health' "$RIG/requests"
    grep -qx 'live /api/v1/health' "$RIG/requests"
}

@test "client auth: a second gateway that does not listen is refused and the live one keeps serving" {
    _replace "$DEAD"
    _refused_and_restored
    _says "port $DEAD itself answers 000 on /health"
}

@test "client auth: a second gateway that fails either health path is refused" {
    local path
    for path in _health _api_v1_health; do
        echo 503 > "$RIG/status-twin-$path"
        _replace
        _refused_and_restored || { echo "$path: $output"; return 1; }
        rm "$RIG/status-twin-$path"
    done
    _says "200 on /health and 503 on /api/v1/health"
}

@test "client auth: a gateway whose certificate Traefik would reject is refused" {
    touch "$RIG/badcert-twin"
    _replace
    _refused_and_restored
}

@test "client auth: Traefik still forwarding to the old port is refused, however healthy the new one" {
    echo "$LIVE" > "$RIG/api-port"
    _replace
    _refused_and_restored
    _says "forwards uat.example.com to port $LIVE, not $TWIN"
    _unasked twin
}

@test "client auth: a router Traefik has disabled does not count as forwarding" {
    echo disabled > "$RIG/router-status"
    _replace
    _refused_and_restored
    _says "forwards uat.example.com to port none, not $TWIN"
}

@test "client auth: an API that cannot be read is said aloud, and the port still decides" {
    printf 'username: admin\npassword: wrong\n' > "$TRAEFIK_DIR/dashboard-credentials"
    _replace
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _says "WARN Gateway: NOT VERIFIED that Traefik forwards uat.example.com to port $LIVE"
    _site_on "$LIVE"
    _replace "$DEAD"
    _refused_and_restored
}

@test "client auth: a host without dashboard credentials is the same case" {
    rm "$TRAEFIK_DIR/dashboard-credentials"
    _replace
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _says "WARN Gateway: NOT VERIFIED"
    _unasked api
}

@test "client auth: a dead Traefik is refused, and never taken for one that wants a certificate" {
    _traefik dead
    _replace
    _refused_and_restored
    _unasked twin
    _unasked api
}

@test "client auth: a site without a backend CA is checked without one, as Traefik does" {
    grep -v -e 'rootCAs:' -e 'ca.pem' "$SITE" > "$SITE.new"
    mv "$SITE.new" "$SITE"
    touch "$RIG/badcert-twin"
    _replace
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "no client auth: the check goes through Traefik only, not to the API and not to the port" {
    _traefik open
    _replace
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(sort "$RIG/requests" | uniq -c | awk '{ print $1, $2, $3 }')" = "$(printf '%s\n' \
        '1 live /api/v1/health' '1 live /health' '2 open /api/v1/health' '2 open /health' \
        '1 twin /api/v1/health' '1 twin /health')" ] || { cat "$RIG/requests"; return 1; }
    [[ "$output" != *"client certificate"* ]]
}

@test "no client auth: a dead gateway is refused as before" {
    _traefik open
    _replace "$DEAD"
    _refused_and_restored
    [[ "$output" != *"client certificate"* ]]
}

# ── the Kong to APISIX switch uses the same check ─────────────────────────────

@test "client auth: the switch to APISIX is kept when the gateway answers" {
    echo "KONG_HTTPS_PORT=$DEAD" >> "$PROJ/.env"
    _site_on "$DEAD"
    _run _sync_traefik_gateway_port
    [ "$status" -eq 0 ]
    [ "$(_site_port)" = "$LIVE" ]
    [ ! -e "$PROJ/secrets/gateway/switch-failed" ]
}

@test "client auth: the switch to an APISIX that does not answer goes back to Kong" {
    printf 'KONG_HTTPS_PORT=%s\nGATEWAY_LIVE_PORT=%s\n' "$LIVE" "$DEAD" > "$PROJ/.env"
    _run _sync_traefik_gateway_port
    [ "$status" -eq 0 ]
    [ "$(_site_port)" = "$LIVE" ]
    [ -f "$PROJ/secrets/gateway/switch-failed" ]
}

@test "client auth: 401 on /api/v1/health passes with the basic-auth gate on, and fails with it off" {
    echo 401 > "$RIG/status-live-_api_v1_health"
    _run "_gateway_wait_healthy uat.example.com $LIVE $SITE"
    [ "$status" -ne 0 ]
    echo 'KONG_BASIC_AUTH_ENABLED=true' > "$PROJ/.env"
    _run "_gateway_wait_healthy uat.example.com $LIVE $SITE"
    [ "$status" -eq 0 ]
}
