#!/usr/bin/env bash
# lib/artifact-policy.sh
#
# What this host accepts from a release channel. Sourced by update-site.sh and
# deploy-site.sh. No imperative code — defines functions only.
#
# The channel JSON is not signed, so whoever can write it is not trusted: it may
# ask for more protection than the host requires, never for less.
#
#   - A signing public key on the host means a signature is required; an AES key
#     means encryption is required. Exceptions come only from the host's own
#     policy file (_artifact_policy_load).
#   - The signed manifest must match the artifact being installed and must not be
#     older than the one installed before it (_artifact_verify).
#   - An archive is extracted inside the deploy directory only
#     (_artifact_extract_path).
#
# Environment, for tests; neither the channel nor the site's .env can set them:
#   DH_ARTIFACT_POLICY_DIR   default /etc/dockerhosting/artifact-policy.d
#   DH_ARTIFACT_STATE_DIR    default /var/lib/dockerhosting/artifact-state
#
# Requires: python3 (stdlib), decrypt.sh beside this file.

_ARTIFACT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=secret-file.sh
source "${_ARTIFACT_LIB_DIR}/secret-file.sh"

ARTIFACT_POLICY_FILE=""
ARTIFACT_POLICY=$'\n'

# ── _channel_parse ────────────────────────────────────────────────────────────
# Reads the channel JSON on stdin and prints one line for infra, then one per
# entry of artifacts[]. Fields are separated by \x1f, so an empty one survives
# `read`:
#   name git_hash signed encrypted type filename location target_dir
# location is the download URL, or the directory of a local artifact.
# Fails, printing no line, when any field does not have the expected form: these
# values become .env lines, file names, volume names and URLs.
_channel_parse() {
    python3 -c '
import json, os, re, sys, urllib.parse

def refuse(why):
    sys.exit(f"FATAL: channel metadata refused: {why}")

def text(entry, key, pattern, where):
    value = entry.get(key)
    if not isinstance(value, str) or not re.fullmatch(pattern, value):
        refuse(f"{where}: invalid {key} {value!r}")
    return value

def flag(entry, key, where):
    value = str(entry.get(key, True)).lower()
    if value not in ("true", "false"):
        refuse(f"{where}: {key} must be true or false, not {entry[key]!r}")
    return value

claimed = {}

def claim(filename, name):
    if claimed.setdefault(filename, name) != name:
        refuse(f"{name}: file name {filename!r} is already used by {claimed[filename]}")

def row(name, entry):
    git_hash = text(entry, "git_hash", r"[A-Za-z0-9._/-]+", name)
    if ".." in git_hash:
        refuse(f"{name}: invalid git_hash {git_hash!r}")
    kind = entry.get("type", "gcs")
    if kind == "local":
        location = text(entry, "directory", r"/[^\x00-\x1f\x7f]*", name)
        filename = os.path.basename(location.rstrip("/"))
    elif kind == "gcs":
        bucket = text(entry, "bucket", r"(gs://)?[A-Za-z0-9][A-Za-z0-9._/-]*", name)
        path = text(entry, "path", r"[!-~]+", name)
        location = "https://storage.googleapis.com/" + bucket.replace("gs://", "", 1) + "/" + path
        filename = os.path.basename(path)
    elif kind in ("http", "https"):
        location = text(entry, "url", r"https?://[!-~]+", name)
        filename = os.path.basename(urllib.parse.urlsplit(location).path)
    else:
        refuse(f"{name}: unsupported storage type {kind!r}")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", filename):
        refuse(f"{name}: invalid file name {filename!r}")
    if kind != "local":
        claim(filename, name)
    target_dir = entry.get("target_dir") or ""
    if not isinstance(target_dir, str) or re.search(r"[\x00-\x1f\x7f]", target_dir):
        refuse(f"{name}: invalid target_dir {target_dir!r}")
    return [name, git_hash, flag(entry, "signed", name), flag(entry, "encrypted", name),
            kind, filename, location, target_dir]

try:
    meta = json.load(sys.stdin)
except ValueError as exc:
    refuse(f"not valid JSON ({exc})")
if not isinstance(meta, dict) or not isinstance(meta.get("infra"), dict):
    refuse("infra is missing: trigger a new CI build and re-run")
artifacts = meta.get("artifacts") or []
if not isinstance(artifacts, list) or not all(isinstance(a, dict) for a in artifacts):
    refuse("artifacts must be a list of objects")

names = ["infra"]
for artifact in artifacts:
    name = text(artifact, "name", r"[a-z][a-z0-9_-]*", "artifact")
    if name in names:
        refuse(f"artifact name {name!r} is reserved or used twice")
    names.append(name)
# Each artifact also owns these two names in artifact-cache/.
for name in names:
    claim(name, name)
    claim(f"{name}.tar.gz", name)

for fields in [row(n, e) for n, e in zip(names, [meta["infra"], *artifacts])]:
    print("\x1f".join(fields))
'
}

# ── Host policy file ──────────────────────────────────────────────────────────

# Prints the name that identifies a deploy directory in /etc and /var/lib: its
# real path with "-" for "/" (/opt/apps/mysite → opt-apps-mysite), so two sites
# never share a policy or a state directory.
_artifact_site_key() {
    local dir
    dir="$(cd "$1" && pwd -P)" || return 1
    dir="${dir#/}"
    printf '%s' "${dir//\//-}"
}

# Succeeds when PATH is not a symlink, belongs to the running user (root on a
# host) and only that user may write it.
_artifact_only_root_writes() {
    local owner mode
    [[ ! -L "$1" ]] || return 1
    read -r owner mode <<< "$(_dh_secret_owner_mode "$1")"
    [[ "${owner}" == "${EUID}" && "${mode}" =~ ^[0-7]+$ && $((8#${mode} & 8#022)) -eq 0 ]]
}

# Reads the policy file for DEPLOY_DIR. A missing file means no exceptions. Each
# line is "<directive> <artifact name>"; blank lines and text after "#" are
# ignored. The file is parsed, never sourced, and a file that someone other than
# root could have written, or that has a line this function does not know, is
# refused.
_artifact_policy_load() {
    local dir="${DH_ARTIFACT_POLICY_DIR:-/etc/dockerhosting/artifact-policy.d}" key line directive role extra
    key="$(_artifact_site_key "$1")" || return 1
    ARTIFACT_POLICY_FILE="${dir}/${key}.conf"
    ARTIFACT_POLICY=$'\n'
    [[ -e "${ARTIFACT_POLICY_FILE}" || -L "${ARTIFACT_POLICY_FILE}" ]] || return 0
    if [[ ! -f "${ARTIFACT_POLICY_FILE}" ]] || ! _artifact_only_root_writes "${dir}" ||
        ! _artifact_only_root_writes "${ARTIFACT_POLICY_FILE}"; then
        echo "FATAL: policy file ${ARTIFACT_POLICY_FILE} refused: it and its directory must belong to root, not be symlinks, and not be writable by group or others" >&2
        return 1
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
        read -r directive role extra <<< "${line%%#*}"
        [[ -n "${directive}" ]] || continue
        case "${directive}" in
            allow-unsigned | allow-unencrypted | allow-local | allow-downgrade) ;;
            *) role="" ;;
        esac
        if [[ ! "${role}" =~ ^[a-z][a-z0-9_-]*$ || -n "${extra}" ]]; then
            printf 'FATAL: policy file %s has a line that is not "allow-unsigned|allow-unencrypted|allow-local|allow-downgrade <artifact>": %q\n' \
                "${ARTIFACT_POLICY_FILE}" "${line}" >&2
            return 1
        fi
        ARTIFACT_POLICY+="${directive} ${role}"$'\n'
    done < "${ARTIFACT_POLICY_FILE}"
}

# Succeeds when the loaded policy holds the line "DIRECTIVE ROLE".
_artifact_policy_allows() { [[ "${ARTIFACT_POLICY}" == *$'\n'"$1 $2"$'\n'* ]]; }

# Tells the operator which line to add to the policy file.
_artifact_policy_hint() {
    echo "       To allow it on purpose, add this line to ${ARTIFACT_POLICY_FILE} (owner root, mode 644):" >&2
    echo "           $1" >&2
}

# ── _artifact_policy_check ────────────────────────────────────────────────────
# Succeeds when this host accepts an artifact with the protection the channel
# declares for it. Needs _artifact_policy_load first.
# Usage: _artifact_policy_check ROLE TYPE SIGNED ENCRYPTED SECRETS_DIR
_artifact_policy_check() {
    local role="$1" type="$2" signed="$3" encrypted="$4" secrets="$5" ok=true
    local pub="${secrets}/artifact_signing_public_key.pem" aes="${secrets}/artifact_aes_key.txt"
    if [[ "${type}" == "local" ]]; then
        signed=false
        if [[ -e "${pub}" || -e "${aes}" ]] && ! _artifact_policy_allows allow-local "${role}"; then
            echo "FATAL: ${role}: refused. The channel asks for a local directory (type: local), which has no signature, and this host has artifact keys." >&2
            _artifact_policy_hint "allow-local ${role}"
            ok=false
        fi
    else
        if [[ "${signed}" != "true" && -e "${pub}" ]] && ! _artifact_policy_allows allow-unsigned "${role}"; then
            echo "FATAL: ${role}: refused. The channel says signed=${signed}, but this host has a signing key and requires a signature." >&2
            _artifact_policy_hint "allow-unsigned ${role}"
            ok=false
        fi
        if [[ "${encrypted}" != "true" && -e "${aes}" ]] && ! _artifact_policy_allows allow-unencrypted "${role}"; then
            echo "FATAL: ${role}: refused. The channel says encrypted=${encrypted}, but this host has an AES key and requires encryption." >&2
            _artifact_policy_hint "allow-unencrypted ${role}"
            ok=false
        fi
    fi
    if [[ "${signed}" != "true" && ! -e "${pub}" ]]; then
        echo "WARNING: ${role}: INSTALLED WITHOUT A SIGNATURE CHECK. This host has no signing key, so anyone who can write the release channel can run code here as root." >&2
        echo "         Put the publisher's public key in ${pub} to require signatures." >&2
    fi
    [[ "${ok}" == "true" ]]
}

# ── _artifact_verify ──────────────────────────────────────────────────────────
# Verifies and decrypts BUNDLE to the plain archive OUT with decrypt.sh. A signed
# bundle must also carry a manifest for this ROLE and GIT_HASH that is not older
# than the one installed before, unless ALLOW_DOWNGRADE is true or the policy has
# "allow-downgrade ROLE". Call _artifact_record once it is installed.
# Usage: _artifact_verify DEPLOY_DIR ROLE GIT_HASH SIGNED ENCRYPTED BUNDLE OUT ALLOW_DOWNGRADE
_artifact_verify() {
    local dir="$1" role="$2" hash="$3" signed="$4" encrypted="$5" bundle="$6" out="$7" allow_downgrade="$8"
    local pub_file="${dir}/secrets/artifact_signing_public_key.pem" aes_file="${dir}/secrets/artifact_aes_key.txt"
    local pub="" aes="" state rc=0 args
    args=(--bundle "${bundle}" --out-tar "${out}")

    if [[ "${encrypted}" == "true" ]]; then
        [[ -f "${aes_file}" ]] || {
            echo "FATAL: ${role}: the artifact is encrypted but there is no AES key at ${aes_file}" >&2
            return 1
        }
        aes="$(cat "${aes_file}")" || return 1
    fi
    if [[ "${signed}" == "true" ]]; then
        [[ -f "${pub_file}" ]] || {
            echo "FATAL: ${role}: the artifact is signed but there is no signing public key at ${pub_file}" >&2
            return 1
        }
        pub="$(cat "${pub_file}")" || return 1
        state="$(_artifact_state_file "${dir}" "${role}")" || return 1
        (umask 077 && mkdir -p "${state%/*}") || return 1
        rm -f "${state}.new"
        args+=(--expect-type "${role}" --expect-git-hash "${hash}" --created-at-out "${state}.new")
        if [[ -f "${state}" && "${allow_downgrade}" != "true" ]] && ! _artifact_policy_allows allow-downgrade "${role}"; then
            args+=(--min-created-at "$(cat "${state}")")
        fi
    fi

    ARTIFACT_SIGNING_PUBLIC_KEY="${pub}" ARTIFACT_AES_KEY="${aes}" \
        SKIP_SIGNATURE="$([[ "${signed}" == "true" ]] && echo false || echo true)" \
        SKIP_ENCRYPTION="$([[ "${encrypted}" == "true" ]] && echo false || echo true)" \
        bash "${_ARTIFACT_LIB_DIR}/decrypt.sh" "${args[@]}" || rc=$?
    if [[ "${rc}" -eq 4 ]]; then
        echo "       To roll back on purpose, run this command again by hand with --allow-downgrade." >&2
        _artifact_policy_hint "allow-downgrade ${role}"
    fi
    return "${rc}"
}

# Prints the file that holds the created_at of the ROLE last installed in DEPLOY_DIR.
_artifact_state_file() {
    local key
    key="$(_artifact_site_key "$1")" || return 1
    printf '%s/%s/%s.created_at' "${DH_ARTIFACT_STATE_DIR:-/var/lib/dockerhosting/artifact-state}" "${key}" "$2"
}

# Records the created_at that _artifact_verify read for ROLE. Does nothing when
# there was no signed manifest (unsigned, or an RSA-only host).
_artifact_record() {
    local state
    state="$(_artifact_state_file "$1" "$2")" || return 1
    [[ ! -f "${state}.new" ]] || mv -f "${state}.new" "${state}"
}

# ── _artifact_extract_path ────────────────────────────────────────────────────
# Prints the real path of the directory that TARGET names inside ROOT. One leading
# and one trailing slash are dropped, as before; the result is always relative to
# ROOT. Fails for "..", ".", an empty component, a symlink that leaves ROOT, and
# the paths that decide what the updater trusts and runs. With ARCHIVE it also
# fails when a member would land in such a place, through a symlink that is
# already there. Changes nothing.
# Usage: _artifact_extract_path ROOT TARGET [ARCHIVE]
_artifact_extract_path() {
    python3 - "$@" << 'PYEOF'
import os
import sys
import tarfile

root, target = os.path.realpath(sys.argv[1]), sys.argv[2]
RESERVED = ("secrets", ".env", "artifact-cache", "infra")


def refuse(why):
    sys.exit(f"FATAL: target_dir {target!r} refused: {why}")


def inside(path):
    real = os.path.realpath(path)
    top = os.path.relpath(real, root).split("/")[0]
    if top in (".", ".."):
        refuse(f"{path} is not a directory below {root}")
    if top in RESERVED:
        refuse(f"{path} is reserved for the updater")
    return real


relative = target[1:] if target.startswith("/") else target
relative = relative[:-1] if relative.endswith("/") else relative
if any(part in ("", ".", "..") for part in relative.split("/")):
    refuse("it must be a plain path below the deploy directory")
destination = inside(os.path.join(root, relative))

if len(sys.argv) > 3:
    try:
        with tarfile.open(sys.argv[3]) as archive:
            members = [name.lstrip("/") for name in archive.getnames()]
    except (tarfile.TarError, OSError, EOFError) as exc:
        refuse(f"the archive cannot be read ({exc})")
    if any(".." in name.split("/") for name in members):
        refuse("the archive has a member with '..' in its path")
    for parent in {os.path.dirname(name) for name in members}:
        inside(os.path.join(destination, parent))
print(destination)
PYEOF
}
