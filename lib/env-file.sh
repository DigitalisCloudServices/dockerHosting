#!/usr/bin/env bash
# lib/env-file.sh
#
# Writes KEY=VALUE lines to a .env file. Sourced by update-site.sh and
# deploy-site.sh. No imperative code — defines functions only.

# ── _env_file_set ─────────────────────────────────────────────────────────────
# Sets KEY to VALUE in FILE: every existing line for KEY is replaced in place,
# or a line is added at the end. The value is data, never a sed or awk program,
# because some values come from the release channel. The file is swapped in one
# step and keeps its mode and owner. Returns 1, with FILE unchanged, for an
# invalid key or a value that holds a line break.
# Usage: _env_file_set FILE KEY VALUE
_env_file_set() {
    local file="$1" key="$2" value="$3" line tmp content="" found=false
    # Hyphens are allowed because an artifact name may hold one (MY-THEME_GIT_HASH).
    if [[ ! "${key}" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
        printf 'ERROR: refusing to write an invalid key to %s: %q\n' "${file}" "${key}" >&2
        return 1
    fi
    if [[ "${value}" == *$'\n'* || "${value}" == *$'\r'* ]]; then
        printf 'ERROR: refusing to write %s to %s: the value holds a line break\n' "${key}" "${file}" >&2
        return 1
    fi

    [[ -f "${file}" ]] || : > "${file}" || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" == "${key}="* ]]; then
            line="${key}=${value}"
            found=true
        fi
        content+="${line}"$'\n'
    done < "${file}"
    [[ "${found}" == "true" ]] || content+="${key}=${value}"$'\n'

    tmp="$(mktemp "${file}.XXXXXX")" || return 1
    # cp -p gives the new file the mode and owner of the old one.
    if ! { cp -p "${file}" "${tmp}" && printf '%s' "${content}" > "${tmp}" && mv -f "${tmp}" "${file}"; }; then
        rm -f "${tmp}"
        printf 'ERROR: could not write %s\n' "${file}" >&2
        return 1
    fi
}
