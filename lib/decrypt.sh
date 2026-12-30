#!/usr/bin/env bash
# infra/artifact-crypto/decrypt.sh
#
# Verify and unpack a deployment artifact.
#
# Usage:
#   decrypt.sh --bundle <path/to/{type}-{hash}.tar.gz[.enc]> \
#              --out-tar <file.tar.gz>
#   decrypt.sh --bundle <path> --out <dir>
#   decrypt.sh --bundle <path> --dry-run
#
# Optional checks on the signed manifest (all need SKIP_SIGNATURE=false):
#   --expect-type <type>        manifest type must be exactly this
#   --expect-git-hash <hash>    manifest git_hash must be exactly this
#   --min-created-at <time>     manifest created_at must not be older (exit 4)
#   --created-at-out <file>     write the manifest's created_at to this file
# Only an ML-DSA-87 or ECDSA P-384 signature covers the manifest. With just an RSA
# key these checks are skipped with a warning and --created-at-out writes nothing.
#
# When SKIP_ENCRYPTION=true the bundle is a plain tar.gz produced by
# encrypt.sh in skip-encryption mode. The script copies it to --out-tar
# (or extracts to --out) with no crypto operations.
#
# Required env vars (full crypto only):
#   ARTIFACT_AES_KEY              Base64-encoded AES-256 key
#   ARTIFACT_SIGNING_PUBLIC_KEY   One or more PEM public keys (ML-DSA-87, ECDSA P-384,
#                                 legacy RSA); every key given must verify
#
# Exit codes:
#   0  success
#   1  verification failure
#   2  usage / argument error
#   3  decryption failure
#   4  the bundle is older than --min-created-at

set -euo pipefail

# Never import Python modules from the working directory, which may belong to an
# unprivileged user.
export PYTHONSAFEPATH=1

BUNDLE_PATH=""
OUTPUT_DIR=""
OUT_TAR=""
DRY_RUN=false
EXPECT_TYPE=""
EXPECT_GIT_HASH=""
MIN_CREATED_AT=""
CREATED_AT_OUT=""
BIND_MANIFEST=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundle)
            BUNDLE_PATH="$2"
            shift 2
            ;;
        --out)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --out-tar)
            OUT_TAR="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --expect-type | --expect-git-hash | --min-created-at | --created-at-out)
            [[ -n "${2:-}" ]] || {
                echo "ERROR: $1 requires a value" >&2
                exit 2
            }
            case "$1" in
                --expect-type) EXPECT_TYPE="$2" ;;
                --expect-git-hash) EXPECT_GIT_HASH="$2" ;;
                --min-created-at) MIN_CREATED_AT="$2" ;;
                --created-at-out) CREATED_AT_OUT="$2" ;;
            esac
            BIND_MANIFEST=true
            shift 2
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

[[ -z "${BUNDLE_PATH}" ]] && {
    echo "ERROR: --bundle is required" >&2
    exit 2
}
[[ "${DRY_RUN}" != "true" && -z "${OUTPUT_DIR}" && -z "${OUT_TAR}" ]] &&
    {
        echo "ERROR: --out or --out-tar required unless --dry-run" >&2
        exit 2
    }
[[ -n "${OUTPUT_DIR}" && -n "${OUT_TAR}" ]] &&
    {
        echo "ERROR: --out and --out-tar are mutually exclusive" >&2
        exit 2
    }
[[ ! -f "${BUNDLE_PATH}" ]] &&
    {
        echo "ERROR: bundle not found: ${BUNDLE_PATH}" >&2
        exit 2
    }

SKIP_ENCRYPTION="${SKIP_ENCRYPTION:-true}"
SKIP_SIGNATURE="${SKIP_SIGNATURE:-true}"

[[ "${BIND_MANIFEST}" == "true" && "${SKIP_SIGNATURE}" != "false" ]] &&
    {
        echo "ERROR: the manifest checks need a verified signature (SKIP_SIGNATURE=false)" >&2
        exit 2
    }

# ── Skip-crypto mode ──────────────────────────────────────────────────────────
# The bundle is the content tar directly — copy or extract without crypto.

if [[ "${SKIP_ENCRYPTION}" == "true" && "${SKIP_SIGNATURE}" == "true" ]]; then
    echo "==> Staging ${BUNDLE_PATH} (skip-encryption and skip-signature mode)"

    GIT_HASH="$(tar xzf "${BUNDLE_PATH}" -O manifest.json 2> /dev/null |
        python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('git_hash','unknown'))" \
            2> /dev/null || echo 'unknown')"

    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "==> Dry-run: bundle ok, git_hash=${GIT_HASH}"
        exit 0
    fi

    if [[ -n "${OUT_TAR}" ]]; then
        cp "${BUNDLE_PATH}" "${OUT_TAR}"
        echo "==> Done: staged to ${OUT_TAR} (git_hash=${GIT_HASH})"
    else
        mkdir -p "${OUTPUT_DIR}"
        tar xzf "${BUNDLE_PATH}" --no-same-owner -C "${OUTPUT_DIR}"
        echo "==> Done: extracted git_hash=${GIT_HASH} to ${OUTPUT_DIR}"
    fi
    exit 0
fi

# ── Crypto mode (signed and/or encrypted) ────────────────────────────────────

if [[ "${SKIP_ENCRYPTION}" == "false" && -z "${ARTIFACT_AES_KEY:-}" ]]; then
    [[ -f /run/secrets/artifact_aes_key ]] &&
        ARTIFACT_AES_KEY="$(cat /run/secrets/artifact_aes_key)" ||
        { [[ "${DRY_RUN}" == "true" ]] && ARTIFACT_AES_KEY="" ||
            {
                echo "ERROR: ARTIFACT_AES_KEY required for encrypted artifacts" >&2
                exit 2
            }; }
fi

if [[ "${SKIP_SIGNATURE}" == "false" && -z "${ARTIFACT_SIGNING_PUBLIC_KEY:-}" ]]; then
    [[ -f /run/secrets/artifact_signing_public_key ]] &&
        ARTIFACT_SIGNING_PUBLIC_KEY="$(cat /run/secrets/artifact_signing_public_key)" ||
        {
            echo "ERROR: ARTIFACT_SIGNING_PUBLIC_KEY required for signed artifacts" >&2
            exit 2
        }
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

EXTRACT_DIR="${WORK_DIR}/bundle"
mkdir -p "${EXTRACT_DIR}"

echo "==> Verifying ${BUNDLE_PATH}"
tar xzf "${BUNDLE_PATH}" -C "${EXTRACT_DIR}"

MANIFEST="${EXTRACT_DIR}/manifest.json"
PAYLOAD_ENC="${EXTRACT_DIR}/payload.enc"
SIG_RSA="${EXTRACT_DIR}/signature.sig"
SIG_ECDSA="${EXTRACT_DIR}/signature.ecdsa-p384.sig"
SIG_MLDSA="${EXTRACT_DIR}/signature.ml-dsa-87.sig"

for f in "${MANIFEST}" "${PAYLOAD_ENC}"; do
    [[ -f "$f" ]] || {
        echo "ERROR: bundle missing: $(basename "$f")" >&2
        exit 1
    }
done

FORMAT_VERSION="$(python3 -c "
import json, sys
d = json.load(open('${MANIFEST}'))
print(d.get('encryption', {}).get('format_version', 1) if d.get('encryption') else 1)
")"

# ── Signature verification ────────────────────────────────────────────────────
#
# ARTIFACT_SIGNING_PUBLIC_KEY may hold several concatenated PEM public keys.
# Every key configured must have a valid signature in the bundle, so adding a
# stronger key to a host can never be undone by an artifact that simply omits
# that signature (no downgrade). Supported keys and the file each one checks:
#
#   ML-DSA-87 (FIPS 204)  signature.ml-dsa-87.sig    over manifest.json
#   ECDSA P-384 / SHA-384 signature.ecdsa-p384.sig   over manifest.json
#   RSA / SHA-256         signature.sig              over payload.enc (deprecated)
#
# The ML-DSA and ECDSA signatures cover manifest.json, which carries
# payload_sha384 — the payload is then bound to the signature by that hash.
# ML-DSA needs OpenSSL 3.5 or later (Debian 13 ships it).

# Splits the PEM public keys in $1 into $2/pubkey.N.pem; prints the count.
_split_public_keys() {
    printf '%s\n' "$1" | awk -v dir="$2" '
        /-----BEGIN PUBLIC KEY-----/ { n++; f = dir "/pubkey." n ".pem" }
        f { print > f }
        /-----END PUBLIC KEY-----/ { close(f); f = "" }
        END { print n + 0 }'
}

# Prints the signature scheme for the public key file $1:
# ml-dsa-87 | ecdsa-p384 | rsa, or "unsupported: <description>".
_key_kind() {
    local text
    text="$(openssl pkey -pubin -in "$1" -noout -text_pub 2> /dev/null)" || {
        echo "unsupported: unreadable public key (ML-DSA needs OpenSSL 3.5 or later)"
        return 0
    }
    if [[ "$(head -1 <<< "$text")" == "ML-DSA-87 Public-Key:"* ]]; then
        echo "ml-dsa-87"
    elif grep -q "ASN1 OID: secp384r1" <<< "$text"; then
        echo "ecdsa-p384"
    elif grep -q "^Modulus:" <<< "$text"; then
        echo "rsa"
    else
        echo "unsupported: $(head -1 <<< "$text")"
    fi
}

# Verifies one key's signature. Returns 1 on a missing or invalid signature.
_verify_one() {
    local kind="$1" key="$2" sig
    case "$kind" in
        ml-dsa-87)
            sig="$SIG_MLDSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: ML-DSA-87 key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl pkeyutl -verify -pubin -inkey "$key" -rawin -in "$MANIFEST" -sigfile "$sig" > /dev/null 2>&1
            ;;
        ecdsa-p384)
            sig="$SIG_ECDSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: ECDSA P-384 key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl dgst -sha384 -verify "$key" -signature "$sig" "$MANIFEST" > /dev/null 2>&1
            ;;
        rsa)
            sig="$SIG_RSA"
            [[ -f "$sig" ]] || {
                echo "FATAL: RSA key configured but bundle has no $(basename "$sig")" >&2
                return 1
            }
            openssl dgst -sha256 -verify "$key" -signature "$sig" "$PAYLOAD_ENC" > /dev/null 2>&1
            ;;
    esac || {
        echo "FATAL: ${kind} signature verification FAILED" >&2
        return 1
    }
    echo "  ${kind} signature OK."
}

verify_signatures() {
    local key_dir="${WORK_DIR}/pubkeys" count i key kind
    local kinds=()
    mkdir -p "$key_dir"
    count="$(_split_public_keys "${ARTIFACT_SIGNING_PUBLIC_KEY}" "$key_dir")"
    [[ "$count" -gt 0 ]] || {
        echo "FATAL: ARTIFACT_SIGNING_PUBLIC_KEY holds no PEM public key" >&2
        return 1
    }

    for ((i = 1; i <= count; i++)); do
        key="${key_dir}/pubkey.${i}.pem"
        kind="$(_key_kind "$key")"
        if [[ "$kind" == unsupported:* ]]; then
            echo "FATAL: signing public key ${i} is not supported (${kind#unsupported: })" >&2
            return 1
        fi
        _verify_one "$kind" "$key" || return 1
        kinds+=("$kind")
    done

    if [[ " ${kinds[*]} " == *" ml-dsa-87 "* || " ${kinds[*]} " == *" ecdsa-p384 "* ]]; then
        local expected actual
        expected="$(python3 -c "import json; print(json.load(open('${MANIFEST}')).get('payload_sha384', ''))")"
        actual="$(openssl dgst -sha384 -r "${PAYLOAD_ENC}" | awk '{print $1}')"
        [[ -n "$expected" ]] || {
            echo "FATAL: signed manifest has no payload_sha384" >&2
            return 1
        }
        [[ "$actual" == "$expected" ]] || {
            echo "FATAL: payload_sha384 mismatch — expected ${expected}, got ${actual}" >&2
            return 1
        }
        echo "  SHA-384 payload hash OK."
        MANIFEST_SIGNED=true
    fi
    if [[ " ${kinds[*]} " != *" ml-dsa-87 "* ]]; then
        echo "  WARNING: no ML-DSA-87 (post-quantum) signing key configured — RSA/ECDSA-only verification is deprecated." >&2
        echo "           Append the ML-DSA-87 and ECDSA P-384 public keys to the signing public key file." >&2
    fi
}

# Checks that the signed manifest describes the artifact the caller asked for.
# Exits 1 on a mismatch and 4 when it is older than MIN_CREATED_AT.
check_manifest() {
    if [[ "${MANIFEST_SIGNED}" != "true" ]]; then
        echo "  WARNING: only an RSA signature was verified. It does not cover manifest.json, so the artifact's type, git_hash and age are NOT checked." >&2
        echo "           Add the ML-DSA-87 and ECDSA P-384 public keys to the signing public key file." >&2
        return 0
    fi
    local created_at rc=0
    created_at="$(
        python3 - "${MANIFEST}" "${EXPECT_TYPE}" "${EXPECT_GIT_HASH}" "${MIN_CREATED_AT}" << 'PYEOF'
import json, re, sys

path, want_type, want_hash, floor = sys.argv[1:]
manifest = json.load(open(path))


def refuse(why, code=1):
    print(f"FATAL: {why}", file=sys.stderr)
    sys.exit(code)


def is_time(value):
    return isinstance(value, str) and re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", value)


for key, want in (("type", want_type), ("git_hash", want_hash)):
    if want and manifest.get(key) != want:
        refuse(f"the signed manifest says {key}={manifest.get(key)!r}, but {want!r} is being installed")
created_at = manifest.get("created_at")
if not is_time(created_at):
    refuse(f"the signed manifest has no usable created_at ({created_at!r})")
if floor and not is_time(floor):
    refuse(f"--min-created-at is not a time like 2026-01-31T12:00:00Z ({floor!r})", 2)
if created_at < floor:
    refuse(f"the artifact was built at {created_at}, before the installed one ({floor}): downgrade refused", 4)
print(created_at)
PYEOF
    )" || rc=$?
    [[ "${rc}" -eq 0 ]] || exit "${rc}"
    echo "  Manifest OK: type=${EXPECT_TYPE:-any} git_hash=${EXPECT_GIT_HASH:-any} created_at=${created_at}"
    [[ -z "${CREATED_AT_OUT}" ]] || printf '%s\n' "${created_at}" > "${CREATED_AT_OUT}"
}

MANIFEST_SIGNED=false
if [[ "${SKIP_SIGNATURE}" == "false" ]]; then
    echo "  Verifying signatures..."
    verify_signatures || exit 1
    if [[ "${BIND_MANIFEST}" == "true" ]]; then check_manifest; fi
else
    echo "  Skipping signature verification (SKIP_SIGNATURE=true)"
fi

echo "  Verifying SHA256 payload checksum..."
EXPECTED_CHECKSUM="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['payload_checksum'])")"
ACTUAL_CHECKSUM="$(sha256sum "${PAYLOAD_ENC}" | awk '{print $1}')"
[[ "${ACTUAL_CHECKSUM}" == "${EXPECTED_CHECKSUM}" ]] ||
    {
        echo "FATAL: checksum mismatch — expected ${EXPECTED_CHECKSUM}, got ${ACTUAL_CHECKSUM}" >&2
        exit 1
    }
echo "  Checksum OK."

if [[ "${DRY_RUN}" == "true" ]]; then
    GIT_HASH="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['git_hash'])")"
    echo "==> Dry-run: verified git_hash=${GIT_HASH}"
    exit 0
fi

DECRYPTED_TAR="${WORK_DIR}/payload.tar.gz"

if [[ "${SKIP_ENCRYPTION}" == "false" ]]; then
    if [[ "${FORMAT_VERSION}" == "1" ]]; then
        echo "  Decrypting (v1: AES-256-CBC)..."
        echo "  WARNING: artifact format v1 (AES-256-CBC) is deprecated — rebuild as v2 (AES-256-GCM)." >&2
        AES_KEY_FILE="${WORK_DIR}/aes.key"
        echo "${ARTIFACT_AES_KEY}" | base64 -d > "${AES_KEY_FILE}"
        chmod 600 "${AES_KEY_FILE}"
        openssl enc -aes-256-cbc -d -pbkdf2 -iter 100000 \
            -pass "file:${AES_KEY_FILE}" -in "${PAYLOAD_ENC}" -out "${DECRYPTED_TAR}" ||
            {
                echo "FATAL: AES-256-CBC decryption failed" >&2
                exit 3
            }

    elif [[ "${FORMAT_VERSION}" == "2" ]]; then
        echo "  Decrypting (v2: AES-256-GCM)..."
        ARTIFACT_AES_KEY="${ARTIFACT_AES_KEY}" \
            python3 - "${PAYLOAD_ENC}" "${DECRYPTED_TAR}" << 'PYEOF' ||
import sys, os, base64, hashlib
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.exceptions import InvalidTag

master_key = base64.b64decode(os.environ['ARTIFACT_AES_KEY'])
with open(sys.argv[1], 'rb') as f:
    data = f.read()

if len(data) < 44:
    sys.exit("FATAL: v2 payload too short")

salt, nonce, ct = data[:32], data[32:44], data[44:]
aes_key = hashlib.pbkdf2_hmac('sha256', master_key, salt, 600000, dklen=32)

try:
    plaintext = AESGCM(aes_key).decrypt(nonce, ct, None)
except InvalidTag:
    sys.exit("FATAL: AES-256-GCM authentication tag mismatch")

with open(sys.argv[2], 'wb') as f:
    f.write(plaintext)
PYEOF
            {
                echo "FATAL: AES-256-GCM decryption failed" >&2
                exit 3
            }
    else
        echo "FATAL: unsupported format_version '${FORMAT_VERSION}'" >&2
        exit 3
    fi
else
    echo "  Skipping decryption (SKIP_ENCRYPTION=true) — payload is unencrypted tar.gz"
    cp "${PAYLOAD_ENC}" "${DECRYPTED_TAR}"
fi

GIT_HASH="$(python3 -c "import json,sys; d=json.load(open('${MANIFEST}')); print(d['git_hash'])")"

if [[ -n "${OUT_TAR}" ]]; then
    cp "${DECRYPTED_TAR}" "${OUT_TAR}"
    echo "==> Done: verified tar → ${OUT_TAR} (git_hash=${GIT_HASH})"
else
    mkdir -p "${OUTPUT_DIR}"
    tar xzf "${DECRYPTED_TAR}" -C "${OUTPUT_DIR}"
    echo "==> Done: extracted git_hash=${GIT_HASH} to ${OUTPUT_DIR}"
fi
