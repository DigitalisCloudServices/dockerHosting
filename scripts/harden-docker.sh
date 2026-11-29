#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Docker Daemon Hardening Script
#
# Implements comprehensive Docker security:
# - User namespace remapping
# - Network isolation (no inter-container communication)
# - Resource limits
# - Logging configuration
# - Security options (no-new-privileges, read-only, etc.)
#
# The hardened keys are merged over an existing daemon.json with jq: keys
# this script sets win, every other key (data-root, registry-mirrors, ...)
# is kept. An existing file that is not valid JSON stops the script before
# anything is changed. The file is only rewritten, and Docker only
# restarted, when the merged result differs from the current file (or with
# --force).
#
# Options:
#   --force                 Rewrite daemon.json and restart Docker even when
#                           nothing changed; asks the userns question again.
#   --userns-remap=yes|no   Answer the user namespace remapping question up
#                           front. Without it, a re-run on a hardened host
#                           keeps the current setting; otherwise it prompts.
#
# Environment:
#   DH_DOCKER_DATA_ROOT     Absolute path written as "data-root" (wins over
#                           an existing value). Unset: an existing data-root
#                           is kept and none is added.
#   DH_USERNS_REMAP=yes|no  Same as --userns-remap (the flag wins).
#   DH_NONINTERACTIVE=1     Never prompt. With neither the flag nor
#                           DH_USERNS_REMAP, a hardened host keeps its current
#                           setting and any other host gets "no" (logged).
#   DOCKER_DAEMON_JSON      Path of daemon.json (default /etc/docker/daemon.json)
#   SUBUID_FILE/SUBGID_FILE Paths of /etc/subuid and /etc/subgid (tests)
#
# Based on: CIS Docker Benchmark, NIST SP 800-190
#############################################

set -e

# Auto-elevate to root if not already running as root
if [ "$EUID" -ne 0 ]; then
    echo "This script requires root privileges. Re-running with sudo..."
    exec sudo "$0" "$@"
fi

DOCKER_DAEMON_JSON="${DOCKER_DAEMON_JSON:-/etc/docker/daemon.json}"
DOCKER_DIR="$(dirname "$DOCKER_DAEMON_JSON")"
SUBUID_FILE="${SUBUID_FILE:-/etc/subuid}"
SUBGID_FILE="${SUBGID_FILE:-/etc/subgid}"

# Keys this script owns. "userns-remap" is added or removed separately.
HARDENED_JSON='{
    "log-driver": "json-file",
    "log-opts": {"max-size": "10m", "max-file": "3", "labels": "production"},
    "icc": false,
    "userland-proxy": false,
    "live-restore": true,
    "default-ulimits": {"nofile": {"Name": "nofile", "Hard": 64000, "Soft": 64000}},
    "selinux-enabled": false,
    "default-shm-size": "64M",
    "storage-driver": "overlay2",
    "exec-opts": ["native.cgroupdriver=systemd"],
    "features": {"buildkit": true},
    "experimental": false,
    "metrics-addr": "127.0.0.1:9323",
    "debug": false
}'

# Minimal configuration used when Docker will not start with the hardened one
MINIMAL_JSON='{
    "log-driver": "json-file",
    "log-opts": {"max-size": "10m", "max-file": "3"},
    "live-restore": true,
    "storage-driver": "overlay2",
    "exec-opts": ["native.cgroupdriver=systemd"]
}'

# ensure_jq — install jq with apt-get when it is missing
ensure_jq() {
    command -v jq > /dev/null 2>&1 && return 0
    echo "[INFO] Installing jq (needed to merge daemon.json)..."
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq || true
    if ! command -v jq > /dev/null 2>&1; then
        echo "[ERROR] jq is required to merge $DOCKER_DAEMON_JSON and could not be installed" >&2
        exit 1
    fi
}

# merged_config CURRENT_JSON minimal|hardened — print the config to write:
# CURRENT_JSON with the script's keys laid over it (top-level keys replaced
# whole, so e.g. a syslog log-opts never mixes with json-file's).
merged_config() {
    local current="$1" mode="$2"
    jq -n --argjson cur "$current" --argjson hard "$HARDENED_JSON" \
        --argjson min "$MINIMAL_JSON" --arg mode "$mode" \
        --arg remap "$ENABLE_USERNS_REMAP" --arg dataroot "${DH_DOCKER_DATA_ROOT:-}" '
        (if $mode == "minimal" then
            ($cur | with_entries(select(.key as $k | ($hard | has($k)) | not)))
            + $min | del(."userns-remap")
        else
            $cur + $hard
            | if $remap == "true" then . + {"userns-remap": "default"}
            else del(."userns-remap") end
        end)
        | if $dataroot != "" then . + {"data-root": $dataroot} else . end'
}

# write_daemon_json JSON — write JSON to daemon.json atomically, mode 0644
write_daemon_json() {
    local json="$1" tmp
    mkdir -p "$DOCKER_DIR"
    tmp="$(mktemp "$DOCKER_DIR/.daemon.json.XXXXXX")"
    if ! printf '%s\n' "$json" | jq . > "$tmp"; then
        rm -f "$tmp"
        echo "[ERROR] Could not write $DOCKER_DAEMON_JSON" >&2
        exit 1
    fi
    chmod 0644 "$tmp"
    mv -f "$tmp" "$DOCKER_DAEMON_JSON"
}

echo "[INFO] Hardening Docker daemon configuration..."

FORCE=false
# --userns-remap=yes|no answers the remap prompt up front (for unattended runs)
USERNS_REMAP_ANSWER=""
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=true ;;
        --userns-remap=yes | --userns-remap=no) USERNS_REMAP_ANSWER="${arg#*=}" ;;
        --userns-remap=*)
            echo "[ERROR] --userns-remap must be 'yes' or 'no'" >&2
            exit 2
            ;;
    esac
done

# DH_USERNS_REMAP=yes|no answers the prompt when the flag is not given
if [[ -z "$USERNS_REMAP_ANSWER" && -n "${DH_USERNS_REMAP:-}" ]]; then
    case "$DH_USERNS_REMAP" in
        yes | no) USERNS_REMAP_ANSWER="$DH_USERNS_REMAP" ;;
        *)
            echo "[ERROR] DH_USERNS_REMAP must be 'yes' or 'no' (got '$DH_USERNS_REMAP')" >&2
            exit 2
            ;;
    esac
fi

if [[ -n "${DH_DOCKER_DATA_ROOT:-}" && "$DH_DOCKER_DATA_ROOT" != /* ]]; then
    echo "[ERROR] DH_DOCKER_DATA_ROOT must be an absolute path (got '$DH_DOCKER_DATA_ROOT')" >&2
    exit 2
fi

ensure_jq

# Read and validate the current file before anything is changed
CURRENT_JSON='{}'
if [[ -f "$DOCKER_DAEMON_JSON" ]]; then
    if ! CURRENT_JSON="$(jq -ce 'if type == "object" then . else error("not an object") end' "$DOCKER_DAEMON_JSON" 2> /dev/null)"; then
        echo "[ERROR] $DOCKER_DAEMON_JSON is not a valid JSON object; fix or remove it and re-run. Nothing was changed." >&2
        exit 1
    fi
fi
ALREADY_HARDENED=false
if jq -e '.icc == false' <<< "$CURRENT_JSON" > /dev/null; then
    ALREADY_HARDENED=true
fi

echo ""
echo "User namespace remapping provides strong container isolation but can cause"
echo "compatibility issues with volume permissions and existing containers."
echo ""
if [[ -n "$USERNS_REMAP_ANSWER" ]]; then
    REPLY="${USERNS_REMAP_ANSWER:0:1}"
elif [[ "$FORCE" == false && "$ALREADY_HARDENED" == true ]]; then
    # Re-run on a hardened host: keep what the current file says
    if jq -e 'has("userns-remap")' <<< "$CURRENT_JSON" > /dev/null; then REPLY=y; else REPLY=n; fi
    echo "[INFO] Keeping the current user namespace remapping setting (--userns-remap=yes|no to change)"
elif [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
    REPLY=n
    echo "[INFO] DH_NONINTERACTIVE=1 and no --userns-remap / DH_USERNS_REMAP: defaulting to no remapping"
else
    read -p "Enable user namespace remapping? (Y/n) " -n 1 -r
    echo ""
fi
ENABLE_USERNS_REMAP=true
if [[ $REPLY =~ ^[Nn]$ ]]; then
    ENABLE_USERNS_REMAP=false
    echo "[INFO] User namespace remapping will be disabled (can enable later)"
else
    echo "[INFO] User namespace remapping will be enabled"
fi
echo ""

NEW_JSON="$(merged_config "$CURRENT_JSON" hardened)"

if [[ "$FORCE" == false && -f "$DOCKER_DAEMON_JSON" ]] &&
    [[ "$(jq -S . <<< "$NEW_JSON")" == "$(jq -S . <<< "$CURRENT_JSON")" ]]; then
    echo "[INFO] Docker daemon already hardened — skipping (use --force to reconfigure)"
    exit 0
fi

# Backup existing daemon.json if it exists
if [[ -f "$DOCKER_DAEMON_JSON" ]]; then
    cp "$DOCKER_DAEMON_JSON" "$DOCKER_DAEMON_JSON.backup.$(date +%Y%m%d-%H%M%S)"
    echo "[INFO] Backed up existing daemon.json"
fi

write_daemon_json "$NEW_JSON"

echo "[INFO] Wrote hardened $DOCKER_DAEMON_JSON (existing non-hardening keys kept)"
echo "[INFO] Using Docker's built-in default seccomp profile"

# Setup user namespace remapping (only if enabled)
if [ "$ENABLE_USERNS_REMAP" = true ]; then
    echo "[INFO] Setting up user namespace remapping..."

    # Check if dockremap entry already exists in /etc/subuid
    if ! grep -q "^dockremap:" "$SUBUID_FILE" 2> /dev/null; then
        echo "dockremap:100000:65536" >> "$SUBUID_FILE"
        echo "[INFO] Added dockremap to $SUBUID_FILE"
    fi

    # Check if dockremap entry already exists in /etc/subgid
    if ! grep -q "^dockremap:" "$SUBGID_FILE" 2> /dev/null; then
        echo "dockremap:100000:65536" >> "$SUBGID_FILE"
        echo "[INFO] Added dockremap to $SUBGID_FILE"
    fi

    # Create dockremap user if it doesn't exist
    if ! id dockremap &> /dev/null; then
        useradd -r -s /usr/sbin/nologin -d /nonexistent dockremap
        echo "[INFO] Created dockremap user"
    fi
else
    echo "[INFO] Skipping user namespace remapping setup"
fi

# Restart Docker to apply changes
echo "[INFO] Restarting Docker daemon..."
if ! systemctl restart docker; then
    echo "[WARN] Hardened configuration failed, trying fallback..."

    # Fallback: minimal working configuration, still keeping the file's
    # other keys (data-root above all)
    write_daemon_json "$(merged_config "$CURRENT_JSON" minimal)"

    echo "[INFO] Trying minimal Docker configuration..."
    if ! systemctl restart docker; then
        echo "[ERROR] Even minimal configuration failed!"
        echo ""
        echo "[ERROR] Recent Docker logs:"
        journalctl -xeu docker.service -n 50 --no-pager
        echo ""
        echo "[ERROR] You can restore the backup from $DOCKER_DAEMON_JSON.backup.*"
        exit 1
    fi

    echo "[WARN] Running with minimal Docker configuration (hardening disabled)"
    echo "[WARN] To retry hardening later, run: /opt/dockerHosting/scripts/harden-docker.sh"
fi

# Wait for Docker to start
sleep 3

# Verify Docker is running
if systemctl is-active --quiet docker; then
    echo "[INFO] Docker daemon restarted successfully"
else
    echo "[ERROR] Docker daemon failed to start!"
    echo ""
    echo "[ERROR] Recent Docker logs:"
    journalctl -xeu docker.service -n 50 --no-pager
    echo ""
    echo "[ERROR] You can restore the backup: cp $DOCKER_DAEMON_JSON.backup.* $DOCKER_DAEMON_JSON"
    exit 1
fi

# Verify configuration
echo ""
echo "[INFO] Verifying Docker configuration..."
docker info | grep -E "Storage Driver|Logging Driver" || true

# Check if we're running hardened or minimal config
if jq -e '.icc == false' "$DOCKER_DAEMON_JSON" > /dev/null 2>&1; then
    HARDENED=true
else
    HARDENED=false
fi

echo ""
echo "[INFO] ════════════════════════════════════════════"
if [ "$HARDENED" = true ]; then
    echo "[INFO] Docker Daemon Hardening Complete!"
    echo "[INFO] ════════════════════════════════════════════"
    echo ""
    echo "[INFO] Security features enabled:"
    if [ "$ENABLE_USERNS_REMAP" = true ]; then
        echo "  ✓ User namespace remapping (containers run as unprivileged users)"
    fi
    echo "  ✓ Inter-container communication DISABLED (--icc=false)"
    echo "  ✓ Seccomp filtering (Docker default profile)"
    echo "  ✓ Resource limits (ulimits configured)"
    echo "  ✓ Logging limits (10MB max, 3 files)"
    echo "  ✓ Live restore enabled (containers survive daemon restarts)"
    echo "  ✓ Userland proxy disabled (better performance)"
    echo ""
    echo "[WARN] IMPORTANT: Containers now run in isolated networks"
    echo "[WARN] Each site will have its own Docker network"
    echo "[WARN] Cross-site communication ONLY via boundary Traefik"
    echo ""
    echo "[INFO] Configuration file: $DOCKER_DAEMON_JSON"
    if [ "$ENABLE_USERNS_REMAP" = true ]; then
        echo "[INFO] User namespace: dockremap (UID/GID 100000-165535)"
    fi
else
    echo "[WARN] Docker Running with Minimal Configuration"
    echo "[INFO] ════════════════════════════════════════════"
    echo ""
    echo "[WARN] Hardened configuration failed, using fallback"
    echo "[INFO] Basic features enabled:"
    echo "  ✓ Logging limits (10MB max, 3 files)"
    echo "  ✓ Live restore enabled (containers survive daemon restarts)"
    echo ""
    echo "[INFO] To retry hardening later:"
    echo "  /opt/dockerHosting/scripts/harden-docker.sh"
fi
echo ""
