#!/usr/bin/env bats
# Tests for find_next_kong_port and same-site sticky-port behaviour.
#
# Regression: on prod rebuild we observed KONG_HTTPS_PORT oscillating between
# 8443 and 8444 across successive redeploys of the same site because
# find_next_kong_port scanned /opt/apps/*/.env indiscriminately and treated
# the site's own port as "in use by someone else". The Traefik dynamic config
# — only rewritten when the operator opts in — was then left pointing at the
# stale port, producing site-wide 502s.

load 'helpers/common'

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
DEPLOY_SITE="$REPO_ROOT/deploy-site.sh"

setup() {
    setup_mocks
    APPS_DIR="$BATS_TEST_TMPDIR/apps"
    mkdir -p "$APPS_DIR"
    export APPS_DIR
    # Mock `ss` so port detection doesn't consult the real host.
    create_mock_with_body "ss" 'exit 0'  # empty output → no listeners
}

teardown() {
    teardown_mocks
}

# ── baseline behaviour ────────────────────────────────────────────────────────

@test "find_next_kong_port: returns 8443 when no other site has claimed it" {
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443"
    [ "$status" -eq 0 ]
    [ "$output" = "8443" ]
}

@test "find_next_kong_port: skips ports already claimed by other sites" {
    mkdir -p "$APPS_DIR/other-site"
    echo "KONG_HTTPS_PORT=8443" > "$APPS_DIR/other-site/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443"
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

@test "find_next_kong_port: skips ports occupied by a live listener" {
    # Mock `ss` to report something listening on :8443.
    create_mock_with_body "ss" 'echo "LISTEN 0 128 0.0.0.0:8443 0.0.0.0:*"'
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443"
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

# ── the bug — same-site redeploy must be idempotent ──────────────────────────

@test "find_next_kong_port: does NOT count the caller's own .env against itself" {
    # Simulate a redeploy of "velaair": its .env already records the port
    # it was previously assigned. find_next_kong_port must let the caller
    # exclude that file so the port stays sticky.
    mkdir -p "$APPS_DIR/velaair"
    echo "KONG_HTTPS_PORT=8443" > "$APPS_DIR/velaair/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443 '$APPS_DIR/velaair/.env'"
    [ "$status" -eq 0 ]
    [ "$output" = "8443" ]
}

@test "find_next_kong_port: still avoids other sites even when self-excluded" {
    mkdir -p "$APPS_DIR/velaair" "$APPS_DIR/othersite"
    echo "KONG_HTTPS_PORT=8443" > "$APPS_DIR/velaair/.env"
    echo "KONG_HTTPS_PORT=8444" > "$APPS_DIR/othersite/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443 '$APPS_DIR/velaair/.env'"
    [ "$status" -eq 0 ]
    # 8443 is free (self-excluded), 8444 is used by othersite → picks 8443.
    [ "$output" = "8443" ]
}

@test "find_next_kong_port: exclude-file argument is optional (back-compat)" {
    mkdir -p "$APPS_DIR/othersite"
    echo "KONG_HTTPS_PORT=8443" > "$APPS_DIR/othersite/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443"
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

# ── F2397: every site's APISIX port is taken too, and each new site gets its own ──────────────

# _apisix <env file> [<args for parse_args>...] — prints the APISIX port resolve_apisix_port picks
_apisix() {
    local env="$1" kong="$2"
    shift 2
    bash -c "source '$DEPLOY_SITE'; parse_args --site-name s --mode development $*; KONG_PORT=$kong; \
        resolve_apisix_port '$env' && echo \"\$APISIX_PORT\""
}

@test "find_next_kong_port: skips ports another site uses as its APISIX port" {
    mkdir -p "$APPS_DIR/other-site"
    printf 'KONG_HTTPS_PORT=8450\nAPISIX_HTTPS_PORT=8443\n' > "$APPS_DIR/other-site/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443"
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

@test "find_next_kong_port: skips the ports in its reserved argument" {
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8444 '' '8443 8444 8445'"
    [ "$status" -eq 0 ]
    [ "$output" = "8446" ]
}

@test "find_next_kong_port: the caller's own Kong and APISIX ports do not count against it" {
    mkdir -p "$APPS_DIR/velaair"
    printf 'KONG_HTTPS_PORT=8443\nAPISIX_HTTPS_PORT=8444\n' > "$APPS_DIR/velaair/.env"
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8444 '$APPS_DIR/velaair/.env'"
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

@test "resolve_apisix_port: a single-site host gets 8444 next to Kong's 8443" {
    run _apisix "$APPS_DIR/shop/.env" 8443
    [ "$status" -eq 0 ]
    [ "$output" = "8444" ]
}

@test "resolve_apisix_port: two sites get four different ports" {
    mkdir -p "$APPS_DIR/site-a" "$APPS_DIR/site-b"
    # site-a deployed first: Kong 8443, APISIX 8444.
    run _apisix "$APPS_DIR/site-a/.env" 8443
    [ "$output" = "8444" ]
    printf 'KONG_HTTPS_PORT=8443\nAPISIX_HTTPS_PORT=8444\n' > "$APPS_DIR/site-a/.env"
    # site-b is new: its Kong port skips both of site-a's, and its APISIX port skips all three.
    run bash -c "source '$DEPLOY_SITE'; find_next_kong_port 8443 '$APPS_DIR/site-b/.env'"
    [ "$output" = "8445" ]
    run _apisix "$APPS_DIR/site-b/.env" 8445
    [ "$status" -eq 0 ]
    [ "$output" = "8446" ]
}

@test "resolve_apisix_port: a redeploy keeps the site's APISIX port" {
    mkdir -p "$APPS_DIR/site-a" "$APPS_DIR/site-b"
    printf 'KONG_HTTPS_PORT=8443\nAPISIX_HTTPS_PORT=8444\n' > "$APPS_DIR/site-a/.env"
    printf 'KONG_HTTPS_PORT=8445\nAPISIX_HTTPS_PORT=8446\n' > "$APPS_DIR/site-b/.env"
    run _apisix "$APPS_DIR/site-b/.env" 8445
    [ "$status" -eq 0 ]
    [ "$output" = "8446" ]
}

@test "resolve_apisix_port: an existing multi-site host's second site skips the Kong port that holds 8444" {
    mkdir -p "$APPS_DIR/site-a" "$APPS_DIR/site-b"
    printf 'KONG_HTTPS_PORT=8443\n' > "$APPS_DIR/site-a/.env"
    printf 'KONG_HTTPS_PORT=8444\n' > "$APPS_DIR/site-b/.env"
    run _apisix "$APPS_DIR/site-b/.env" 8444
    [ "$status" -eq 0 ]
    [ "$output" = "8445" ]
}

@test "resolve_apisix_port: --apisix-port wins" {
    run _apisix "$APPS_DIR/shop/.env" 8443 --apisix-port 9100
    [ "$status" -eq 0 ]
    [ "$output" = "9100" ]
}

@test "resolve_apisix_port: rejects a bad port" {
    run _apisix "$APPS_DIR/shop/.env" 8443 --apisix-port abc
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid APISIX port"* ]]
    run _apisix "$APPS_DIR/shop/.env" 8443 --apisix-port 70000
    [ "$status" -eq 1 ]
}
