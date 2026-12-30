#!/usr/bin/env bats
# Tests for lib/decrypt.sh signature verification: ML-DSA-87, ECDSA P-384 and
# legacy RSA keys, alone and combined, with real keys and signatures.
#
# Bundles are built by _sign_bundle below to the same contract as the signer
# (VelaAir infra/artifact-crypto/encrypt.sh). Encryption is skipped
# (SKIP_ENCRYPTION=true) so only the signature path is exercised.
# ML-DSA tests skip where OpenSSL is older than 3.5 (e.g. Ubuntu 24.04 CI).

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
DECRYPT="${REPO_ROOT}/lib/decrypt.sh"

setup_file() {
    local k="$BATS_FILE_TMPDIR/keys"
    mkdir -p "$k"
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "$k/ec.key" 2> /dev/null
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$k/ec256.key" 2> /dev/null
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$k/rsa.key" 2> /dev/null
    openssl genpkey -algorithm ML-DSA-87 -out "$k/ml.key" 2> /dev/null || true
    local n
    for n in ec ec256 rsa ml; do
        [[ -f "$k/$n.key" ]] && openssl pkey -in "$k/$n.key" -pubout -out "$k/$n.pub"
    done
    return 0
}

_k() { echo "$BATS_FILE_TMPDIR/keys/$1"; }
_need_mldsa() { [[ -f "$(_k ml.pub)" ]] || skip "OpenSSL here has no ML-DSA (needs 3.5+)"; }

# _sign_bundle <signers...>  — signers: rsa ecdsa mldsa. Prints the bundle path.
# BAD_SHA384=1 writes a wrong payload_sha384; NO_SHA384=1 omits it.
# CREATED_AT replaces the manifest's created_at (a JSON value).
_sign_bundle() {
    local d="$BATS_TEST_TMPDIR/b$RANDOM" s sha256 sha384
    mkdir -p "$d/src" "$d/bundle"
    echo "hello" > "$d/src/app.txt"
    tar czf "$d/bundle/payload.enc" -C "$d/src" app.txt
    sha256="$(openssl dgst -sha256 -r "$d/bundle/payload.enc" | awk '{print $1}')"
    sha384="$(openssl dgst -sha384 -r "$d/bundle/payload.enc" | awk '{print $1}')"
    [[ "${BAD_SHA384:-}" == 1 ]] && sha384="$(printf '0%.0s' {1..96})"
    if [[ "${NO_SHA384:-}" == 1 ]]; then
        printf '{"git_hash":"abc123","payload_checksum":"%s","encryption":null}' "$sha256" > "$d/bundle/manifest.json"
    else
        printf '{"type":"api","git_hash":"abc123","created_at":%s,"payload_checksum":"%s","payload_sha384":"%s","encryption":null}' \
            "${CREATED_AT:-\"2026-12-20T10:00:00Z\"}" "$sha256" "$sha384" > "$d/bundle/manifest.json"
    fi
    for s in "$@"; do
        case "$s" in
            rsa) openssl dgst -sha256 -sign "$(_k rsa.key)" -out "$d/bundle/signature.sig" "$d/bundle/payload.enc" ;;
            ecdsa) openssl dgst -sha384 -sign "$(_k ec.key)" -out "$d/bundle/signature.ecdsa-p384.sig" "$d/bundle/manifest.json" ;;
            mldsa) openssl pkeyutl -sign -rawin -inkey "$(_k ml.key)" -in "$d/bundle/manifest.json" \
                -out "$d/bundle/signature.ml-dsa-87.sig" ;;
        esac
    done
    tar czf "$d/bundle.tar.gz" -C "$d/bundle" .
    echo "$d/bundle.tar.gz"
}

# _verify <bundle> <pubkey files...>
_verify() {
    local bundle="$1"
    shift
    ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "$@")" SKIP_SIGNATURE=false SKIP_ENCRYPTION=true \
        run bash "$DECRYPT" --bundle "$bundle" --out "$BATS_TEST_TMPDIR/out"
}

@test "signatures: ML-DSA-87 + ECDSA P-384 + RSA keys all verify; no deprecation warning" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa mldsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ml-dsa-87 signature OK"* ]]
    [[ "$output" == *"ecdsa-p384 signature OK"* ]]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"SHA-384 payload hash OK"* ]]
    [[ "$output" != *"deprecated"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/out/app.txt")" = "hello" ]
}

@test "signatures: host with only the RSA key still accepts a triple-signed bundle, with a deprecation warning" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa mldsa)" "$(_k rsa.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rsa signature OK"* ]]
    [[ "$output" == *"deprecated"* ]]
}

@test "signatures: legacy RSA-only bundle and key still verify (in-place upgrade)" {
    _verify "$(_sign_bundle rsa)" "$(_k rsa.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"deprecated"* ]]
}

@test "signatures: ECDSA P-384 alone verifies" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ecdsa-p384 signature OK"* ]]
}

@test "signatures: a configured ML-DSA key with no ML-DSA signature fails (no downgrade)" {
    _need_mldsa
    _verify "$(_sign_bundle rsa ecdsa)" "$(_k rsa.pub)" "$(_k ec.pub)" "$(_k ml.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ML-DSA-87 key configured but bundle has no signature.ml-dsa-87.sig"* ]]
}

@test "signatures: RSA signature missing once RSA key is still configured fails" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec.pub)" "$(_k rsa.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"RSA key configured but bundle has no signature.sig"* ]]
}

@test "signatures: a tampered manifest fails ML-DSA verification" {
    _need_mldsa
    local b d
    b="$(_sign_bundle mldsa)"
    d="$BATS_TEST_TMPDIR/t"
    mkdir -p "$d"
    tar xzf "$b" -C "$d"
    sed -i.bak 's/abc123/evil00/' "$d/manifest.json" && rm "$d/manifest.json.bak"
    tar czf "$b" -C "$d" .
    _verify "$b" "$(_k ml.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ml-dsa-87 signature verification FAILED"* ]]
}

@test "signatures: a payload that does not match payload_sha384 fails" {
    _verify "$(BAD_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"payload_sha384 mismatch"* ]]
}

@test "signatures: a signed manifest without payload_sha384 fails" {
    _verify "$(NO_SHA384=1 _sign_bundle ecdsa)" "$(_k ec.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no payload_sha384"* ]]
}

@test "signatures: an unsupported key type (ECDSA P-256) is rejected" {
    _verify "$(_sign_bundle ecdsa)" "$(_k ec256.pub)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not supported"* ]]
}

@test "signatures: a key value with no PEM block is rejected" {
    local junk="$BATS_TEST_TMPDIR/junk.pem"
    echo "not a key" > "$junk"
    _verify "$(_sign_bundle ecdsa)" "$junk"
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds no PEM public key"* ]]
}

# ── checks on the signed manifest ─────────────────────────────────────────────

# _expect <bundle> <pubkey> [option...]
_expect() {
    local bundle="$1" key="$2"
    shift 2
    ARTIFACT_SIGNING_PUBLIC_KEY="$(cat "$key")" SKIP_SIGNATURE="${SKIP_SIG:-false}" SKIP_ENCRYPTION=true \
        run bash "$DECRYPT" --bundle "$bundle" --out-tar "$BATS_TEST_TMPDIR/out.tar.gz" "$@"
}

@test "manifest: matching type, git_hash and an equal or older floor pass, and created_at is written" {
    local b floor
    b="$(_sign_bundle ecdsa)"
    for floor in 2026-12-20T10:00:00Z 2025-01-01T00:00:00Z; do
        _expect "$b" "$(_k ec.pub)" --expect-type api --expect-git-hash abc123 --min-created-at "$floor" \
            --created-at-out "$BATS_TEST_TMPDIR/created"
        [ "$status" -eq 0 ]
        [ "$(cat "$BATS_TEST_TMPDIR/created")" = 2026-12-20T10:00:00Z ]
        [ -f "$BATS_TEST_TMPDIR/out.tar.gz" ]
    done
}

@test "manifest: an ML-DSA-87 signature is enough for the checks" {
    _need_mldsa
    _expect "$(_sign_bundle mldsa)" "$(_k ml.pub)" --expect-type infra
    [ "$status" -eq 1 ]
    [[ "$output" == *"type='api', but 'infra'"* ]] || return 1
    _expect "$(_sign_bundle mldsa)" "$(_k ml.pub)" --expect-type api
    [ "$status" -eq 0 ]
}

@test "manifest: another type or git_hash exits 1 and writes nothing" {
    local b
    b="$(_sign_bundle ecdsa)"
    _expect "$b" "$(_k ec.pub)" --expect-type infra --created-at-out "$BATS_TEST_TMPDIR/created"
    [ "$status" -eq 1 ]
    _expect "$b" "$(_k ec.pub)" --expect-git-hash abc1234 --created-at-out "$BATS_TEST_TMPDIR/created"
    [ "$status" -eq 1 ]
    [ ! -e "$BATS_TEST_TMPDIR/created" ]
    [ ! -e "$BATS_TEST_TMPDIR/out.tar.gz" ]
}

@test "manifest: a bundle older than --min-created-at exits 4 and writes nothing, with --dry-run too" {
    local b
    b="$(_sign_bundle ecdsa)"
    _expect "$b" "$(_k ec.pub)" --min-created-at 2026-12-20T10:00:01Z --created-at-out "$BATS_TEST_TMPDIR/created"
    [ "$status" -eq 4 ]
    [[ "$output" == *"downgrade refused"* ]] || return 1
    _expect "$b" "$(_k ec.pub)" --min-created-at 2026-12-20T10:00:01Z --dry-run
    [ "$status" -eq 4 ]
    [ ! -e "$BATS_TEST_TMPDIR/created" ]
    [ ! -e "$BATS_TEST_TMPDIR/out.tar.gz" ]
}

@test "manifest: a created_at that is missing or not a UTC time is refused" {
    local value
    for value in null 12 '""' '"2026-12-20"' '"9999"' '"2026-12-20T10:00:00+01:00"' '"2026-12-20T10:00:00Z\n"'; do
        _expect "$(CREATED_AT="$value" _sign_bundle ecdsa)" "$(_k ec.pub)" --expect-type api
        [ "$status" -eq 1 ] || { echo "accepted: $value"; return 1; }
        [[ "$output" == *"no usable created_at"* ]] || return 1
    done
}

@test "manifest: a floor that is not a UTC time is refused" {
    _expect "$(_sign_bundle ecdsa)" "$(_k ec.pub)" --min-created-at yesterday
    [ "$status" -eq 2 ]
}

@test "manifest: with only an RSA key the checks are skipped with a warning" {
    _expect "$(_sign_bundle rsa)" "$(_k rsa.pub)" --expect-type infra --created-at-out "$BATS_TEST_TMPDIR/created"
    [ "$status" -eq 0 ]
    [[ "$output" == *"type, git_hash and age are NOT checked"* ]] || return 1
    [ ! -e "$BATS_TEST_TMPDIR/created" ]
}

@test "manifest: the checks need signature verification and a value" {
    SKIP_SIG=true _expect "$(_sign_bundle ecdsa)" "$(_k ec.pub)" --expect-type api
    [ "$status" -eq 2 ]
    local option
    for option in --expect-type --expect-git-hash --min-created-at --created-at-out; do
        _expect "$(_sign_bundle ecdsa)" "$(_k ec.pub)" "$option" ''
        [ "$status" -eq 2 ]
        _expect "$(_sign_bundle ecdsa)" "$(_k ec.pub)" "$option"
        [ "$status" -eq 2 ]
    done
}
