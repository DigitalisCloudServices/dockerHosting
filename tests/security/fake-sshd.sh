#!/bin/bash
# Test double for sshd, used as `sshd` by test_harden_ssh.bats.
#
#   sshd -t [-f FILE]   exits $SSHD_MOCK_T_STATUS (default 0)
#   sshd -T -f FILE     prints the effective global settings the way sshd does:
#                       FIRST value read wins, Include globs are read in name
#                       order, and a Match block ends at the end of its file.
#                       Only the keys the hardening scripts care about, with
#                       OpenSSH's defaults for anything unset.
#
# Every call is appended to $SSHD_MOCK_LOG when that is set.
export LC_ALL=C
[[ -n "${SSHD_MOCK_LOG:-}" ]] && echo "$*" >> "$SSHD_MOCK_LOG"

cfg="" mode=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -f) cfg="$2" && shift ;;
        -t | -T) mode="$1" ;;
    esac
    shift
done
[[ "$mode" == -t ]] && exit "${SSHD_MOCK_T_STATUS:-0}"
[[ "$mode" == -T && -f "$cfg" ]] || exit 1

seen=" "
out=""
emit() {
    case "$seen" in *" $1 "*) return ;; esac
    seen="$seen$1 "
    out="$out$1 $2"$'\n'
}

read_file() {
    local line key val inc
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == '#'* ]] && continue
        key="$(tr '[:upper:]' '[:lower:]' <<< "${line%%[[:space:]]*}")"
        val="${line#*[[:space:]]}"
        val="${val#"${val%%[![:space:]]*}"}"
        case "$key" in
            match) return 0 ;;
            include) for inc in $val; do [[ -f "$inc" ]] && read_file "$inc"; done ;;
            challengeresponseauthentication) emit kbdinteractiveauthentication "$val" ;;
            *) emit "$key" "$val" ;;
        esac
    done < "$1"
}

read_file "$cfg"
emit passwordauthentication yes
emit permitrootlogin prohibit-password
emit permitemptypasswords no
emit kbdinteractiveauthentication yes
emit authenticationmethods any
printf '%s' "$out"
