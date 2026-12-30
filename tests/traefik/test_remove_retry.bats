#!/usr/bin/env bats
# The Traefik retry middleware is gone (VelaAir F2665): the site template does not carry it, and
# scripts/remove-traefik-retry.sh takes it out of site files written while the template had it.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/remove-traefik-retry.sh"

setup() {
    setup_mocks
    setup_traefik_dirs
    create_mock_with_body "docker" 'echo "traefik"'
}

teardown() {
    teardown_mocks
}

# A site file without the middleware.
_plain_site_file() {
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

# The same file as the template wrote it from 2026-12-20 to 2026-12-29.
_retry_site_file() {
    _plain_site_file
    awk '{
        if ($0 == "  serversTransports:") print "  middlewares:\n    shop-retry:\n      retry:\n        attempts: 8\n        initialInterval: 200ms\n"
        print
        if ($0 == "        - security-headers@file") print "        - shop-retry"
    }' "$TRAEFIK_DYNAMIC_DIR/shop.yml" > "$BATS_TEST_TMPDIR/new.yml"
    mv "$BATS_TEST_TMPDIR/new.yml" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    [ "$(grep -c 'shop-retry' "$TRAEFIK_DYNAMIC_DIR/shop.yml")" = 2 ]
}

@test "retry: a rendered site file has no retry middleware" {
    run bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 3001 shop
    [ "$status" -eq 0 ]
    [ "$(grep -ci 'retry' "$TRAEFIK_DYNAMIC_DIR/shop.yml")" = 0 ]
    yamllint -d relaxed "$TRAEFIK_DYNAMIC_DIR/shop.yml" > /dev/null
}

@test "remove-retry: usage error with no or an invalid site name" {
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Usage:"* ]]
    run bash "$SCRIPT" "../etc"
    [ "$status" -eq 1 ]
}

@test "remove-retry: fails when the site has no Traefik config" {
    run bash "$SCRIPT" shop
    [ "$status" -eq 1 ]
    [[ "$output" == *"not found"* ]]
}

@test "remove-retry: leaves exactly the file there was before the middleware, and is idempotent" {
    _plain_site_file
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/plain.yml"
    _retry_site_file
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/plain.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"no retry middleware"* ]]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/plain.yml"
}

@test "remove-retry: production's file, with no blank line before the middlewares, loses only the retry" {
    printf '%s\n' 'http:' '  routers:' '    shop:' '      middlewares:' '        - security-headers@file' \
        '        - shop-retry' '  middlewares:' '    shop-retry:' '      retry:' '        attempts: 8' \
        '        initialInterval: 200ms' '' '  serversTransports:' '    shop-transport:' > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    [ "$(cat "$TRAEFIK_DYNAMIC_DIR/shop.yml")" = "$(printf '%s\n' 'http:' '  routers:' '    shop:' '      middlewares:' \
        '        - security-headers@file' '  serversTransports:' '    shop-transport:')" ]
}

@test "remove-retry: keeps the file mode" {
    _retry_site_file
    chmod 640 "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    bash "$SCRIPT" shop
    [ "$(stat -c %a "$TRAEFIK_DYNAMIC_DIR/shop.yml" 2> /dev/null || stat -f %Lp "$TRAEFIK_DYNAMIC_DIR/shop.yml")" = "640" ]
}

@test "remove-retry: a hand-edited retry is left unchanged with exit 2 and a hint" {
    _retry_site_file
    sed 's/attempts: 8/attempts: 3/' "$TRAEFIK_DYNAMIC_DIR/shop.yml" > "$BATS_TEST_TMPDIR/before.yml"
    cp "$BATS_TEST_TMPDIR/before.yml" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 2 ]
    [[ "$output" == *"by hand"* ]]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    [ "$(ls "$TRAEFIK_DYNAMIC_DIR")" = shop.yml ]
}

@test "remove-retry: another middleware beside it means a person edits the file" {
    _retry_site_file
    awk '{ print } $0 == "        initialInterval: 200ms" { print "    shop-extra:"; print "      compress: {}" }' \
        "$TRAEFIK_DYNAMIC_DIR/shop.yml" > "$BATS_TEST_TMPDIR/before.yml"
    cp "$BATS_TEST_TMPDIR/before.yml" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    run bash "$SCRIPT" shop
    [ "$status" -eq 2 ]
    cmp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
}

@test "remove-retry: update-site.sh and install-traefik.sh both call it" {
    grep -q 'remove-traefik-retry.sh' "$REPO_ROOT/lib/update-site.sh"
    grep -q 'remove-traefik-retry.sh' "$REPO_ROOT/scripts/install-traefik.sh"
}
