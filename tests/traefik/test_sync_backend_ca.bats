#!/usr/bin/env bats
# Tests for scripts/sync-traefik-backend-ca.sh — swapping a site's
# insecureSkipVerify for rootCAs once its backend certificate verifies.
# A real `openssl s_server` stands in for the backend so the verification
# step runs a genuine TLS handshake.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/sync-traefik-backend-ca.sh"

setup_file() {
    local d="$BATS_FILE_TMPDIR/pki"
    mkdir -p "$d"
    _issue() { # <name> <ca-name>
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/$1.key" \
            -out "$d/$1.csr" -subj "/CN=$1" 2> /dev/null
        printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' > "$d/$1.ext"
        openssl x509 -req -in "$d/$1.csr" -CA "$d/$2.crt" -CAkey "$d/$2.key" -CAcreateserial \
            -out "$d/$1.crt" -days 2 -extfile "$d/$1.ext" 2> /dev/null
    }
    local ca
    for ca in ca other-ca; do
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -keyout "$d/$ca.key" \
            -out "$d/$ca.crt" -days 2 -subj "/CN=$ca" 2> /dev/null
    done
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/rsa-ca.key" -out "$d/rsa-ca.crt" \
        -days 2 -subj "/CN=rsa-ca" 2> /dev/null
    _issue backend ca
    _issue rsa-backend rsa-ca
}

setup() {
    setup_mocks
    setup_traefik_dirs
    export DEPLOYED_APPS_DIR="$BATS_TEST_TMPDIR/apps"
    mkdir -p "$TRAEFIK_DYNAMIC_DIR" "$TRAEFIK_CERTS_DIR" "$DEPLOYED_APPS_DIR/shop"
    PKI="$BATS_FILE_TMPDIR/pki"
    create_mock docker # no volumes by default
    SERVER_PID=""
}

teardown() {
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2> /dev/null || true
    teardown_mocks
}

# Starts a TLS 1.3 backend with cert $1 on a free port; sets PORT.
_start_backend() {
    local cert="$1" i
    for i in 1 2 3 4 5; do
        PORT=$((20000 + RANDOM % 20000))
        openssl s_server -accept "$PORT" -cert "$PKI/$cert.crt" -key "$PKI/$cert.key" -www -quiet \
            > /dev/null 2>&1 &
        SERVER_PID=$!
        sleep 0.5
        kill -0 "$SERVER_PID" 2> /dev/null && return 0
    done
    return 1
}

# Writes a site config like add-traefik-site.sh does, upstream on $PORT.
_site_config() {
    sed -e "s|{{SITE_NAME}}|shop|g" -e "s|{{DOMAIN}}|shop.example.com|g" -e "s|{{PORT}}|${PORT:-8443}|g" \
        "$TEMPLATES_DIR/traefik/site.yml.template" > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "sync-ca: usage error with no site name" {
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Usage:"* ]]
}

@test "sync-ca: fails when the site has no Traefik config" {
    run bash "$SCRIPT" shop
    [ "$status" -eq 1 ]
    [[ "$output" == *"add the site first"* ]]
}

@test "sync-ca: no CA anywhere — warns and leaves insecureSkipVerify" {
    _site_config
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"no backend CA found"* ]]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "insecureSkipVerify: true"
}

@test "sync-ca: --ca-file with a verifying backend switches the site to rootCAs" {
    _start_backend backend
    _site_config
    run bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    [ "$status" -eq 0 ]
    [[ "$output" == *"now verifies the backend certificate"* ]]
    ! grep -q "insecureSkipVerify: true" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "- $TRAEFIK_CERTS_DIR/shop/backend-ca.pem"
    cmp -s "$PKI/ca.crt" "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem"
    [ "$(file_mode "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem")" = "644" ]
}

@test "sync-ca: the rewritten config is still valid YAML with rootCAs inside the site transport" {
    _start_backend backend
    _site_config
    bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    if command -v yamllint > /dev/null; then
        yamllint -d '{extends: relaxed, rules: {line-length: disable}}' "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    fi
    python3 -c "import yaml" 2> /dev/null || skip "PyYAML not installed (structure check)"
    python3 - "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
t = d["http"]["serversTransports"]["shop-transport"]
assert t == {"rootCAs": [sys.argv[2]]}, t
PY
}

@test "sync-ca: a CA the backend certificate does not chain to is NOT applied" {
    _start_backend backend
    _site_config
    run bash "$SCRIPT" shop --ca-file "$PKI/other-ca.crt"
    [ "$status" -eq 2 ]
    [[ "$output" == *"NOT applied"* ]]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "insecureSkipVerify: true"
    [ ! -f "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem" ]
}

@test "sync-ca: backend not reachable — CA not applied" {
    PORT=1
    _site_config
    run bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    [ "$status" -eq 2 ]
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "insecureSkipVerify: true"
}

@test "sync-ca: --no-probe applies the CA without contacting the backend" {
    PORT=1
    _site_config
    run bash "$SCRIPT" shop --ca-file "$PKI/ca.crt" --no-probe
    [ "$status" -eq 0 ]
    ! grep -q "insecureSkipVerify: true" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "sync-ca: finds the CA in the <project>_tls_certs Docker volume" {
    _start_backend backend
    _site_config
    local vol="$BATS_TEST_TMPDIR/vol"
    mkdir -p "$vol/ca"
    cp "$PKI/ca.crt" "$vol/ca/ca.crt"
    echo "COMPOSE_PROJECT_NAME=shopstack" > "$DEPLOYED_APPS_DIR/shop/.env"
    create_mock_with_body docker "[[ \"\$*\" == *'volume inspect'*shopstack_tls_certs* ]] && echo '$vol' && exit 0; exit 1"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    cmp -s "$PKI/ca.crt" "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem"
}

@test "sync-ca: TRAEFIK_BACKEND_CA in .env (path relative to the deploy dir) wins" {
    _start_backend backend
    _site_config
    mkdir -p "$DEPLOYED_APPS_DIR/shop/certs"
    cp "$PKI/ca.crt" "$DEPLOYED_APPS_DIR/shop/certs/ca.pem"
    echo 'TRAEFIK_BACKEND_CA="certs/ca.pem"' > "$DEPLOYED_APPS_DIR/shop/.env"
    run bash "$SCRIPT" shop
    [ "$status" -eq 0 ]
    cmp -s "$PKI/ca.crt" "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem"
}

@test "sync-ca: re-running with the same CA is a no-op" {
    _start_backend backend
    _site_config
    bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    run bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already in place"* ]]
    cmp -s "$BATS_TEST_TMPDIR/before.yml" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "sync-ca: CA rotation — an old+new bundle replaces the CA and changes the config so Traefik reloads" {
    _start_backend backend
    _site_config
    bash "$SCRIPT" shop --ca-file "$PKI/ca.crt"
    local before
    before="$(cat "$TRAEFIK_DYNAMIC_DIR/shop.yml")"
    cat "$PKI/other-ca.crt" "$PKI/ca.crt" > "$BATS_TEST_TMPDIR/bundle.pem"
    run bash "$SCRIPT" shop --ca-file "$BATS_TEST_TMPDIR/bundle.pem"
    [ "$status" -eq 0 ]
    cmp -s "$BATS_TEST_TMPDIR/bundle.pem" "$TRAEFIK_CERTS_DIR/shop/backend-ca.pem"
    [ "$before" != "$(cat "$TRAEFIK_DYNAMIC_DIR/shop.yml")" ]
    [ "$(grep -c '^# backend-ca-sha256:' "$TRAEFIK_DYNAMIC_DIR/shop.yml")" -eq 1 ]
    [ "$(grep -c 'rootCAs:' "$TRAEFIK_DYNAMIC_DIR/shop.yml")" -eq 1 ]
}

@test "sync-ca: an RSA CA is applied but flagged as deprecated" {
    _start_backend rsa-backend
    _site_config
    run bash "$SCRIPT" shop --ca-file "$PKI/rsa-ca.crt"
    [ "$status" -eq 0 ]
    [[ "$output" == *"uses RSA — deprecated"* ]]
}

@test "sync-ca: a file holding a private key is refused" {
    _site_config
    cat "$PKI/ca.crt" "$PKI/ca.key" > "$BATS_TEST_TMPDIR/bad.pem"
    run bash "$SCRIPT" shop --ca-file "$BATS_TEST_TMPDIR/bad.pem" --no-probe
    [ "$status" -eq 2 ]
    [[ "$output" == *"contains a private key"* ]]
}

@test "sync-ca: a hand-edited config with no site transport is left alone" {
    PORT=1
    printf 'http:\n  services:\n    shop:\n      loadBalancer:\n        servers:\n          - url: "https://127.0.0.1:1"\n' \
        > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    cp "$TRAEFIK_DYNAMIC_DIR/shop.yml" "$BATS_TEST_TMPDIR/before.yml"
    run bash "$SCRIPT" shop --ca-file "$PKI/ca.crt" --no-probe
    [ "$status" -eq 2 ]
    [[ "$output" == *"by hand"* ]]
    cmp -s "$BATS_TEST_TMPDIR/before.yml" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "add-traefik-site: --backend-ca writes a verified transport" {
    run bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 8443 shop --backend-ca "$PKI/ca.crt"
    [ "$status" -eq 0 ]
    ! grep -q "insecureSkipVerify: true" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "rootCAs:"
}

@test "add-traefik-site: re-adding a site keeps its installed CA (no fall back to insecureSkipVerify)" {
    bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 8443 shop --backend-ca "$PKI/ca.crt"
    run bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 9443 shop
    [ "$status" -eq 0 ]
    ! grep -q "insecureSkipVerify: true" "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    assert_file_contains "$TRAEFIK_DYNAMIC_DIR/shop.yml" "127.0.0.1:9443"
}

@test "add-traefik-site: --backend-ca with a missing file is an error" {
    run bash "$SCRIPTS_DIR/add-traefik-site.sh" shop.example.com 8443 shop --backend-ca /nonexistent.pem
    [ "$status" -eq 1 ]
}
