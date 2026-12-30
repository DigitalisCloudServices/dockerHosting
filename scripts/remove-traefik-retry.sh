#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Take the retry middleware out of a site's Traefik file.
#
# The template carried <site>-retry from 2026-12-20 to 2026-12-29. Traefik's retry throws away a
# reply that arrives before its "headers written" hook, which a fast HTTP/2 backend does, and the
# client gets an empty 200 (VelaAir F2665; upstream PR 14710). Site files are not regenerated on
# update, so this removes the router entry and the definition, exactly as they were generated.
# Idempotent. Nothing else in the file changes.
#
# Usage: ./remove-traefik-retry.sh <site-name>
# Exit 0: removed or not there. Exit 1: bad usage or no config. Exit 2: the file names the
# middleware in another shape; it is left unchanged, for a person to edit.
#############################################

set -euo pipefail

TRAEFIK_DYNAMIC_DIR="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"

log_info() { echo "[INFO] $1"; }
log_warn() { echo "[WARN] $1"; }
log_error() { echo "[ERROR] $1"; }

# Print <config> without the generated block and router entry.
_without_retry() {
    awk -v site="$2" '
        BEGIN {
            block[1] = "  middlewares:"; block[2] = "    " site "-retry:"; block[3] = "      retry:"
            block[4] = "        attempts: 8"; block[5] = "        initialInterval: 200ms"
        }
        { line[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                for (k = 1; k <= 5 && line[i + k - 1] == block[k]; k++) {}
                # The block, when it is all there and no other middleware follows it.
                if (k == 6 && line[i + 5] !~ /^    /) {
                    i += 4
                    if (line[i + 1] == "") i++
                    continue
                }
                if (line[i] ~ "^ +- " site "-retry *$") continue
                print line[i]
            }
        }' "$1"
}

main() {
    local site="${1:-}"
    if [[ ! "$site" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
        echo "Usage: $0 <site-name>"
        exit 1
    fi
    local config="$TRAEFIK_DYNAMIC_DIR/${site}.yml" tmp
    if [[ ! -f "$config" ]]; then
        log_error "Traefik config not found: $config"
        exit 1
    fi
    if ! grep -q "${site}-retry" "$config"; then
        log_info "$site: no retry middleware"
        exit 0
    fi
    tmp="$(mktemp "${config}.XXXXXX")"
    cp -p "$config" "$tmp" # the new file keeps the old file's mode
    _without_retry "$config" "$site" > "$tmp"
    if grep -q "${site}-retry" "$tmp"; then
        rm -f "$tmp"
        log_warn "$site: $config names ${site}-retry in a shape this script does not know — remove the router entry and the middleware by hand"
        exit 2
    fi
    mv "$tmp" "$config"
    log_info "$site: removed the retry middleware from $config (Traefik hot-reloads it)"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
