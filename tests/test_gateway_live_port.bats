#!/usr/bin/env bats
# F2397: the live gateway port. Kong and APISIX run side by side on two loopback ports and
# Traefik points at one of them. deploy-site.sh reads GATEWAY_LIVE_PORT (flag, else the site's
# .env, else the Kong port) so a redeploy cannot undo the cutover through its Traefik drift guard.

load 'helpers/common'

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
DEPLOY_SITE="$REPO_ROOT/deploy-site.sh"

setup() {
    ENV_FILE="$BATS_TEST_TMPDIR/.env"
}

# _resolve <kong port> [<args for parse_args>...] — prints "GATEWAY_LIVE_PORT TRAEFIK_PORT"
_resolve() {
    local kong="$1"
    shift
    bash -c "source '$DEPLOY_SITE'; parse_args --site-name s --mode development $*; KONG_PORT=$kong; \
        resolve_traefik_port '$ENV_FILE' && echo \"[\$GATEWAY_LIVE_PORT] [\$TRAEFIK_PORT]\""
}

@test "gateway live port: unset follows the Kong port, so nothing changes before the cutover" {
    echo "KONG_HTTPS_PORT=8443" > "$ENV_FILE"
    run _resolve 8443
    [ "$status" -eq 0 ]
    [ "$output" = "[] [8443]" ]
}

@test "gateway live port: no .env yet follows the Kong port" {
    run _resolve 8443
    [ "$status" -eq 0 ]
    [ "$output" = "[] [8443]" ]
}

@test "gateway live port: the site's .env value wins over the Kong port, so a redeploy keeps the cutover" {
    printf 'KONG_HTTPS_PORT=8443\nGATEWAY_LIVE_PORT="8444"\n' > "$ENV_FILE"
    run _resolve 8443
    [ "$status" -eq 0 ]
    [ "$output" = "[8444] [8444]" ]
}

@test "gateway live port: --gateway-live-port wins over the .env" {
    echo "GATEWAY_LIVE_PORT=8444" > "$ENV_FILE"
    run _resolve 8443 --gateway-live-port 9000
    [ "$status" -eq 0 ]
    [ "$output" = "[9000] [9000]" ]
}

@test "gateway live port: an empty value in the .env is the Kong port (the rollback)" {
    echo "GATEWAY_LIVE_PORT=" > "$ENV_FILE"
    run _resolve 8443
    [ "$status" -eq 0 ]
    [ "$output" = "[] [8443]" ]
}

@test "gateway live port: rejects a non-numeric port" {
    run _resolve 8443 --gateway-live-port abc
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid gateway live port"* ]]
}

@test "gateway live port: rejects ports outside 1-65535" {
    run _resolve 8443 --gateway-live-port 70000
    [ "$status" -eq 1 ]
    run _resolve 8443 --gateway-live-port 0
    [ "$status" -eq 1 ]
}

@test "gateway live port: a bad value in the .env is rejected too" {
    echo "GATEWAY_LIVE_PORT=99999" > "$ENV_FILE"
    run _resolve 8443
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid gateway live port"* ]]
}
