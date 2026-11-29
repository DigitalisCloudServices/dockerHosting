#!/usr/bin/env bash
# lib/secret-file.sh
#
# Reads a secret (licence key, token) from a file, so the secret never has to
# be passed on a command line where `ps` and /proc/<pid>/cmdline show it.
# Sourced by scripts/install-observability.sh. No imperative code — defines
# functions only.
#
# setup.sh keeps its own copy of these checks (dh_read_key_file): it is
# downloaded and run on its own, before the repository (and so this file) is
# on the host. Keep the two in step.

# ── _dh_secret_owner_mode ─────────────────────────────────────────────────────
# Prints "<uid> <octal mode>" for FILE (GNU stat first, then BSD).
_dh_secret_owner_mode() {
    stat -c '%u %a' "$1" 2> /dev/null || stat -f '%u %Lp' "$1"
}

# ── _dh_secret_error ──────────────────────────────────────────────────────────
# Prints MESSAGE with the caller's log_error when it has one, else to stderr.
_dh_secret_error() {
    if declare -F log_error > /dev/null; then
        log_error "$1"
    else
        printf '[ERROR] %s\n' "$1" >&2
    fi
}

# ── dh_read_secret_file ───────────────────────────────────────────────────────
# Reads the first line of FILE into the variable named VAR. FILE must be a
# regular file (not a symlink) owned by the running user (root in production)
# with no group/other permission bits. A trailing CR is dropped. The secret is
# never printed, and only bash built-ins touch it.
# Usage: dh_read_secret_file FILE VAR [LABEL]   (returns 1 on refusal)
dh_read_secret_file() {
    local file="$1" var="$2" label="${3:-secret}" owner mode line=""
    if [[ ! -f "$file" || -L "$file" ]]; then
        _dh_secret_error "Refusing $label file $file: not a regular file (or a symlink)"
        return 1
    fi
    read -r owner mode <<< "$(_dh_secret_owner_mode "$file")"
    if [[ "$owner" != "$EUID" ]]; then
        _dh_secret_error "Refusing $label file $file: must be owned by root (uid $EUID), owner is uid $owner"
        return 1
    fi
    if [[ ! "$mode" =~ ^[0-7]+$ || $((8#$mode & 8#077)) -ne 0 ]]; then
        _dh_secret_error "Refusing $label file $file: mode $mode allows group/other access (use chmod 600)"
        return 1
    fi
    IFS= read -r line < "$file" || true
    line="${line%$'\r'}"
    if [[ -z "$line" ]]; then
        _dh_secret_error "Refusing $label file $file: the first line is empty"
        return 1
    fi
    printf -v "$var" '%s' "$line"
}
