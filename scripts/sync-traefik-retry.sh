#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Add the retry middleware to a site's Traefik file written before the template had it.
#
# templates/traefik/site.yml.template defines <site>-retry and lists it on the router, so Traefik
# retries a request that never reached the backend (a container recreated in place leaves nothing
# listening for a few seconds) instead of answering 502. Site files are not regenerated on update,
# so this adds the same two pieces to an existing file. Idempotent: a file that already has
# "<site>-retry:" is left untouched. Only the router and the definition are changed; the upstream
# port (update-traefik-port.sh) and the transport (sync-traefik-backend-ca.sh) are not touched.
#
# Usage: ./sync-traefik-retry.sh <site-name>
# Exit 0: added or already present. Exit 1: bad usage or no config. Exit 2: the file does not have
# the template's shape (no "- security-headers@file" router entry or no "serversTransports:" key);
# it is left unchanged and the lines to add are printed.
#############################################

set -euo pipefail

TRAEFIK_DYNAMIC_DIR="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"

log_info() { echo "[INFO] $1"; }
log_warn() { echo "[WARN] $1"; }
log_error() { echo "[ERROR] $1"; }

_add_retry() {
    local config="$1" site="$2" tmp
    tmp="$(mktemp "${config}.XXXXXX")"
    cp -p "$config" "$tmp" # the new file keeps the old file's mode
    if ! awk -v site="$site" '
        /^  serversTransports:/ && !defined_mw {
            print "  middlewares:"
            print "    " site "-retry:"
            print "      retry:"
            print "        attempts: 8"
            print "        initialInterval: 200ms"
            print ""
            defined_mw = 1
        }
        { print }
        /^ +- security-headers@file[ ]*$/ && !listed {
            line = $0; sub(/- security-headers@file.*/, "", line)
            print line "- " site "-retry"
            listed = 1
        }
        END { exit (defined_mw && listed) ? 0 : 3 }
    ' "$config" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$config"
}

main() {
    local site="${1:-}"
    if [[ ! "$site" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
        echo "Usage: $0 <site-name>"
        exit 1
    fi
    local config="$TRAEFIK_DYNAMIC_DIR/${site}.yml"
    if [[ ! -f "$config" ]]; then
        log_error "Traefik config not found: $config"
        exit 1
    fi
    if grep -q "^    ${site}-retry:" "$config"; then
        log_info "$site: retry middleware already in place"
        exit 0
    fi
    if ! _add_retry "$config" "$site"; then
        log_warn "$site: $config has no '- security-headers@file' router entry or no 'serversTransports:' key — add the retry middleware by hand:"
        log_warn "  router middlewares: - ${site}-retry; http.middlewares.${site}-retry.retry: {attempts: 8, initialInterval: 200ms}"
        exit 2
    fi
    log_info "$site: added retry middleware to $config (Traefik hot-reloads it)"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
