#!/usr/bin/env bats
# Tests for scripts/setup-ssl.sh — ECDSA certificates, RSA replacement,
# handing certificates to Traefik, and the certbot renewal hook.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/setup-ssl.sh"

setup() {
    setup_mocks
    export DOCKERHOSTING_SSL_DIR="$BATS_TEST_TMPDIR/ssl"
    export TRAEFIK_CERTS_DIR="$BATS_TEST_TMPDIR/traefik/certs"
    export TRAEFIK_DYNAMIC_DIR="$BATS_TEST_TMPDIR/traefik/dynamic"
    export LETSENCRYPT_DIR="$BATS_TEST_TMPDIR/letsencrypt"
    export DH_NONINTERACTIVE=1
    mkdir -p "$TRAEFIK_CERTS_DIR" "$TRAEFIK_DYNAMIC_DIR"
    create_mock chown
    CRONTAB="$BATS_TEST_TMPDIR/crontab"
    : > "$CRONTAB"
    create_mock_with_body crontab "if [[ \"\$1\" == -l ]]; then cat '$CRONTAB'; else cat > '$CRONTAB'; fi"
    create_mock_with_body systemctl 'exit 1' # no certbot.timer
}

teardown() {
    teardown_mocks
}

_key_alg() { openssl x509 -in "$1" -noout -text | grep -m1 "Public Key Algorithm" | awk '{print $NF}'; }

@test "setup-ssl: self-signed certificate is ECDSA P-256 with the hostname as CN and SAN" {
    run bash "$SCRIPT" shop shop.example.com
    [ "$status" -eq 0 ]
    local crt="$DOCKERHOSTING_SSL_DIR/shop/fullchain.pem"
    [ "$(_key_alg "$crt")" = "id-ecPublicKey" ]
    openssl x509 -in "$crt" -noout -text | grep -q "NIST CURVE: P-256"
    openssl x509 -in "$crt" -noout -subject | grep -q "CN *= *shop.example.com"
    openssl x509 -in "$crt" -noout -ext subjectAltName | grep -q "DNS:shop.example.com"
    ! openssl x509 -in "$crt" -noout -subject | grep -q "C *= *US"
}

@test "setup-ssl: private key is mode 600" {
    bash "$SCRIPT" shop shop.example.com
    [ "$(file_mode "$DOCKERHOSTING_SSL_DIR/shop/privkey.pem")" = "600" ]
}

@test "setup-ssl: an existing RSA certificate is replaced with ECDSA, even unattended" {
    mkdir -p "$DOCKERHOSTING_SSL_DIR/shop"
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$DOCKERHOSTING_SSL_DIR/shop/privkey.pem" \
        -out "$DOCKERHOSTING_SSL_DIR/shop/fullchain.pem" -days 1 -subj "/CN=old" 2> /dev/null
    run bash "$SCRIPT" shop shop.example.com
    [ "$status" -eq 0 ]
    [[ "$output" == *"uses RSA (deprecated)"* ]]
    [ "$(_key_alg "$DOCKERHOSTING_SSL_DIR/shop/fullchain.pem")" = "id-ecPublicKey" ]
}

@test "setup-ssl: an existing ECDSA certificate is kept when unattended" {
    bash "$SCRIPT" shop shop.example.com
    local before
    before="$(openssl x509 -in "$DOCKERHOSTING_SSL_DIR/shop/fullchain.pem" -noout -fingerprint)"
    run bash "$SCRIPT" shop shop.example.com
    [ "$status" -eq 0 ]
    [[ "$output" == *"Using existing certificates"* ]]
    [ "$before" = "$(openssl x509 -in "$DOCKERHOSTING_SSL_DIR/shop/fullchain.pem" -noout -fingerprint)" ]
}

@test "setup-ssl: the certificate is copied into Traefik's certs dir (not symlinked)" {
    bash "$SCRIPT" shop shop.example.com
    [ -f "$TRAEFIK_CERTS_DIR/shop/fullchain.pem" ] && [ ! -L "$TRAEFIK_CERTS_DIR/shop/fullchain.pem" ]
    cmp -s "$DOCKERHOSTING_SSL_DIR/shop/privkey.pem" "$TRAEFIK_CERTS_DIR/shop/privkey.pem"
    [ "$(file_mode "$TRAEFIK_CERTS_DIR/shop/privkey.pem")" = "600" ]
}

@test "setup-ssl: a site config that uses the certificate is changed so Traefik reloads it" {
    printf 'tls:\n  certificates:\n    - certFile: %s/shop/fullchain.pem\n' "$TRAEFIK_CERTS_DIR" > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    bash "$SCRIPT" shop shop.example.com
    bash "$SCRIPT" shop shop.example.com
    [ "$(grep -c '^# cert-updated: ' "$TRAEFIK_DYNAMIC_DIR/shop.yml")" -eq 1 ]
}

@test "setup-ssl: --letsencrypt asks certbot for an ECDSA P-256 key" {
    local log="$BATS_TEST_TMPDIR/certbot.log"
    create_call_log_mock certbot "$log"
    mkdir -p "$LETSENCRYPT_DIR/live/shop"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$LETSENCRYPT_DIR/live/shop/privkey.pem" \
        -out "$LETSENCRYPT_DIR/live/shop/fullchain.pem" -days 1 -subj "/CN=shop" 2> /dev/null
    cp "$LETSENCRYPT_DIR/live/shop/fullchain.pem" "$LETSENCRYPT_DIR/live/shop/chain.pem"
    # The prompt is answered y on stdin (not unattended)
    DH_NONINTERACTIVE=0 run bash -c "echo y | bash '$SCRIPT' shop shop.example.com --letsencrypt"
    [ "$status" -eq 0 ]
    grep -q -- "--key-type ecdsa --elliptic-curve secp256r1" "$log"
    [ -x "$LETSENCRYPT_DIR/renewal-hooks/deploy/dockerhosting-traefik.sh" ]
}

@test "setup-ssl: renewal removes the old nginx-reload cron entry and adds a plain one" {
    create_mock certbot
    mkdir -p "$LETSENCRYPT_DIR/live/shop"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$LETSENCRYPT_DIR/live/shop/privkey.pem" \
        -out "$LETSENCRYPT_DIR/live/shop/fullchain.pem" -days 1 -subj "/CN=shop" 2> /dev/null
    echo "0 3 * * * /usr/bin/certbot renew --quiet --post-hook 'systemctl reload nginx'" > "$CRONTAB"
    DH_NONINTERACTIVE=0 run bash -c "echo y | bash '$SCRIPT' shop shop.example.com --letsencrypt"
    [ "$status" -eq 0 ]
    ! grep -q nginx "$CRONTAB"
    grep -qx "0 3 \* \* \* /usr/bin/certbot renew --quiet" "$CRONTAB"
}

@test "setup-ssl: the deploy hook copies a renewed certificate to Traefik and bumps the config" {
    create_mock certbot
    mkdir -p "$LETSENCRYPT_DIR/live/shop" "$TRAEFIK_CERTS_DIR/shop"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$LETSENCRYPT_DIR/live/shop/privkey.pem" \
        -out "$LETSENCRYPT_DIR/live/shop/fullchain.pem" -days 1 -subj "/CN=renewed" 2> /dev/null
    DH_NONINTERACTIVE=0 bash -c "echo y | bash '$SCRIPT' shop shop.example.com --letsencrypt" > /dev/null
    rm -f "$TRAEFIK_CERTS_DIR/shop/fullchain.pem"
    echo "x: 1" > "$TRAEFIK_DYNAMIC_DIR/shop.yml"
    RENEWED_LINEAGE="$LETSENCRYPT_DIR/live/shop" run bash "$LETSENCRYPT_DIR/renewal-hooks/deploy/dockerhosting-traefik.sh"
    [ "$status" -eq 0 ]
    cmp -s "$LETSENCRYPT_DIR/live/shop/fullchain.pem" "$TRAEFIK_CERTS_DIR/shop/fullchain.pem"
    grep -q '^# cert-updated: ' "$TRAEFIK_DYNAMIC_DIR/shop.yml"
}

@test "setup-ssl: --letsencrypt unattended does not request a certificate" {
    local log="$BATS_TEST_TMPDIR/certbot.log"
    create_call_log_mock certbot "$log"
    run bash "$SCRIPT" shop shop.example.com --letsencrypt
    [ "$status" -eq 0 ]
    [[ "$output" == *"Cancelled"* ]]
    [ ! -s "$log" ]
}
