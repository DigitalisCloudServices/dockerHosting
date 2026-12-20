#!/usr/bin/env bats
# Tests for the Traefik retry middleware: the site template carries it, and
# scripts/sync-traefik-retry.sh adds it to site files written before it existed.
# Port and backend-CA rewrites must keep it.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/sync-traefik-retry.sh"

setup() {
    setup_mocks
    setup_traefik_dirs
    create_mock_with_body "docker" 'echo "traefik"'
}

teardown() {
    teardown_mocks
}

# A site file as written before the retry middleware existed.
_old_site_file() {
    cat > "$TRAEFIK_DYNAMIC_DIR/shop.yml" << 'YAML'
http:
  routers:
    shop:
      rule: "Host(`shop.example.com`) || Host(`www.shop.example.com`)"
      entryPoints:
        - websecure
      service: shop
      tls: {}
      middlewares:
        - security-headers@file

  serversTransports:
    shop-transport:
      insecureSkipVerify: true

  services:
    shop:
      loadBalancer:
        serversTransport: shop-transport
        passHostHeader: true
        servers:
          - url: "https://127.0.0.1:8443"
YAML
}

# The router lists the middleware and http.middlewares defines it (exact indentation, so the
# lines sit under the right keys).
_assert_retry_wired() {
    local f="$1"
    grep -qxE '        - security-headers@file' "$f"
    grep -qxE '        - shop-retry' "$f"
    grep -qxE '  middlewares:' "$f"
    grep -qxE '    shop-retry:' "$f"
    grep -qxE '      retry:' "$f"
    grep -qxE '        attempts: 8' "$f"
    grep -qxE '        initialInterval: 200ms' "$f"
    yamllint -d relaxed "$f" > /dev/null
}

# ── template ─────────────────────────────────────────────────────────────────

@test "retry: rendered site file lists the retry middleware on the router and defines it" {
    run bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    [ "$status" -eq 0 ]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "- shop-retry"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "attempts: 8"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "initialInterval: 200ms"
    _assert_retry_wired "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "retry: the retry middleware comes after security-headers, so only the backend call is retried" {
    bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    local sec retry
    sec=$(grep -n "security-headers@file" "$TRAEFIK_DYNAMIC_DIR/shop.yml" | head -1 | cut -d: -f1)
    retry=$(grep -n -- "- shop-retry" "$TRAEFIK_DYNAMIC_DIR/shop.yml" | head -1 | cut -d: -f1)
    [ "$sec" -lt "$retry" ]
}

# ── rewrite paths keep it ────────────────────────────────────────────────────

@test "retry: update-traefik-port.sh keeps the retry middleware" {
    bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    run bash "$SCRIPTS_DIR/update-traefik-port.sh" shop 3002
    [ "$status" -eq 0 ]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "127.0.0.1:3002"
    _assert_retry_wired "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "retry: sync-traefik-backend-ca.sh keeps the retry middleware" {
    bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
        -keyout "$BATS_TEST_TMPDIR/ca.key" -out "$BATS_TEST_TMPDIR/ca.crt" -days 2 -subj "/CN=ca" 2> /dev/null
    run bash "$SCRIPTS_DIR/sync-traefik-backend-ca.sh" shop --ca-file "$BATS_TEST_TMPDIR/ca.crt" --no-probe
    [ "$status" -eq 0 ]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "rootCAs:"
    _assert_retry_wired "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

# ── sync-traefik-retry.sh: existing site files ───────────────────────────────

@test "sync-retry: usage error with no or an invalid site name" {
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Usage:"* ]]
    run bash "$SCRIPT" "../etc"
    [ "$status" -eq 1 ]
}

@test "sync-retry: fails when the site has no Traefik config" {
    run bash "$SCRIPT" shop
    [ "$status" -eq 1 ]
    [[ "$output" == *"not found"* ]]
}

@test "sync-retry: adds the middleware to an old site file and keeps its hand-made parts" {
    _old_site_file
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    _assert_retry_wired "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "www.shop.example.com"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "insecureSkipVerify: true"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "127.0.0.1:8443"
}

@test "sync-retry: is idempotent" {
    _old_site_file
    bash "$SCRIPT" shop
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/after-first.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"already in place"* ]]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/after-first.yml"
}

@test "sync-retry: leaves a file made from the current template unchanged" {
    bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
}

@test "sync-retry: keeps the file mode" {
    _old_site_file
    chmod 640 "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    bash "$SCRIPT" shop
    [ "$(stat -c %a "$TRAEFIK_DYNAMIC_DIR/shop.yml" 2> /dev/null || stat -f %Lp "$TRAEFIK_DYNAMIC_DIR/shop.yml")" = "640" ]
}

@test "sync-retry: a file of another shape is left unchanged with exit 2 and a hint" {
    printf 'http:\n  services:\n    shop:\n      loadBalancer:\n        servers:\n          - url: "https://127.0.0.1:8443"\n' \
        > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 2 ]
    [[ "$output" == *"by hand"* ]]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    [ -z "$(ls "$TRAEFIK_DYNAMIC_DIR" | grep -v '^shop.yml$')" ]
}

@test "sync-retry: update-site.sh and install-traefik.sh both call it" {
    grep -q 'sync-traefik-retry.sh' "$REPO_ROOT/lib/update-site.sh"
    grep -q 'sync-traefik-retry.sh' "$REPO_ROOT/scripts/install-traefik.sh"
}
