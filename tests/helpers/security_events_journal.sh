#!/bin/bash
# Appends journal entries to a real journal file, with the trusted fields set as journald would.
# Runs as root in a Debian container. Usage: ... FILE < "identifier|_EXE|_UID|message" lines
set -euo pipefail
file="$1"
mid=0123456789abcdef0123456789abcdef
mkdir -p "$(dirname "$file")"
while IFS='|' read -r ident exe uid message; do
    now="$(date +%s%6N)"
    printf '__REALTIME_TIMESTAMP=%s\n__MONOTONIC_TIMESTAMP=%s\n_BOOT_ID=%s\n_MACHINE_ID=%s\n' "$now" "$now" "$mid" "$mid"
    printf 'SYSLOG_IDENTIFIER=%s\n_UID=%s\nMESSAGE=%s\n' "$ident" "$uid" "$message"
    [[ -z "$exe" ]] || printf '_EXE=%s\n' "$exe"
    printf '\n'
done | /usr/lib/systemd/systemd-journal-remote --output="$file" - > /dev/null
chown -R root:systemd-journal "$(dirname "$file")"
chmod 2750 "$(dirname "$file")"
chmod 640 "$file"
