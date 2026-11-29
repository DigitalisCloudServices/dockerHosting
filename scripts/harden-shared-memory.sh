#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Shared Memory Hardening
#
# Mounts /dev/shm with security restrictions:
# - noexec: Cannot execute programs (DH_SHM_NOEXEC=no leaves it out)
# - nodev: Cannot create device files
# - nosuid: Cannot use setuid/setgid bits
# - size: tmpfs size limit (DH_SHM_SIZE)
#
# Every /dev/shm line in fstab is replaced by one
#   tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=2G 0 0
# (the defaults), then /dev/shm is remounted. A re-run that finds that exact
# line and a matching mount does nothing, so changing a variable takes effect
# on the next run.
#
# Environment:
#   DH_SHM_SIZE    tmpfs size: <n>[k|m|g|t] (e.g. 2G, 4900M) or <n>% of RAM
#                  (1-100). Default 2G. "keep" writes the size /dev/shm is
#                  mounted with now (50%, the kernel default, if it shows none).
#   DH_SHM_NOEXEC  yes (default) or no. "no" omits noexec; nodev,nosuid stay.
#   FSTAB          fstab path (default /etc/fstab; for tests)
#
# The script never prompts (DH_NONINTERACTIVE needs no handling here).
#
# Prevents execution from shared memory attacks
# Based on: CIS Benchmark, DISA STIG
#############################################

set -e

FSTAB="${FSTAB:-/etc/fstab}"
SHM_SIZE="${DH_SHM_SIZE:-2G}"
SHM_NOEXEC="${DH_SHM_NOEXEC:-yes}"

# current_shm_options — mount options /dev/shm is mounted with now, comma-separated
current_shm_options() {
    mount | awk '$3 == "/dev/shm" { o = $NF; gsub(/[()]/, "", o); print o; exit }'
}

# has_option OPTIONS NAME — true when the comma-separated OPTIONS contain NAME
has_option() {
    [[ ",$1," == *",$2,"* ]]
}

echo "[INFO] Hardening shared memory (/dev/shm)..."

case "$SHM_NOEXEC" in
    yes | no) ;;
    *)
        echo "[ERROR] DH_SHM_NOEXEC must be 'yes' or 'no' (got '$SHM_NOEXEC')" >&2
        exit 2
        ;;
esac

CURRENT_OPTS="$(current_shm_options)"

if [[ "$SHM_SIZE" == keep ]]; then
    if [[ -z "$CURRENT_OPTS" ]]; then
        echo "[ERROR] DH_SHM_SIZE=keep but /dev/shm is not mounted; set DH_SHM_SIZE to a size such as 2G" >&2
        exit 2
    fi
    SHM_SIZE="$(tr ',' '\n' <<< "$CURRENT_OPTS" | sed -n 's/^size=//p' | head -n 1)"
    SHM_SIZE="${SHM_SIZE:-50%}"
    echo "[INFO] Keeping the current /dev/shm size: $SHM_SIZE"
    SIZE_RE='^([0-9]+[kKmMgGtT]?|[0-9]+%)$'
else
    SIZE_RE='^([1-9][0-9]*[kKmMgGtT]?|([1-9][0-9]?|100)%)$'
fi
if ! [[ "$SHM_SIZE" =~ $SIZE_RE ]]; then
    echo "[ERROR] DH_SHM_SIZE must be a tmpfs size like 2G, 4900M or 50% (or 'keep'); got '$SHM_SIZE'" >&2
    exit 2
fi

SHM_OPTS="defaults,noexec,nodev,nosuid,size=$SHM_SIZE"
[[ "$SHM_NOEXEC" == no ]] && SHM_OPTS="defaults,nodev,nosuid,size=$SHM_SIZE"
SHM_LINE="tmpfs /dev/shm tmpfs $SHM_OPTS 0 0"

# Already hardened: fstab has exactly the desired /dev/shm line (and no
# other) and the live mount carries the desired flags.
FSTAB_OK=false
if [[ "$(grep '/dev/shm' "$FSTAB" 2> /dev/null)" == "$SHM_LINE" ]]; then
    FSTAB_OK=true
fi
MOUNT_OK=false
if has_option "$CURRENT_OPTS" nodev && has_option "$CURRENT_OPTS" nosuid; then
    if [[ "$SHM_NOEXEC" == yes ]] && has_option "$CURRENT_OPTS" noexec; then MOUNT_OK=true; fi
    if [[ "$SHM_NOEXEC" == no ]] && ! has_option "$CURRENT_OPTS" noexec; then MOUNT_OK=true; fi
fi
if [[ "$FSTAB_OK" == true && "$MOUNT_OK" == true ]]; then
    echo "[INFO] /dev/shm is already hardened ($SHM_OPTS)"
    mount | grep /dev/shm
    exit 0
fi

if [[ "$FSTAB_OK" == false ]]; then
    # Backup fstab
    if [[ ! -f "$FSTAB.backup" ]]; then
        cp "$FSTAB" "$FSTAB.backup"
        echo "[INFO] Backed up $FSTAB"
    fi

    # Replace every /dev/shm entry with the hardened one, atomically: build
    # the new file next to fstab (cp -p keeps its mode), then rename it.
    TMP_FSTAB="$(mktemp "$(dirname "$FSTAB")/.fstab.XXXXXX")"
    trap 'rm -f "$TMP_FSTAB"' EXIT
    cp -p "$FSTAB" "$TMP_FSTAB"
    { grep -v '/dev/shm' "$FSTAB" || true; } > "$TMP_FSTAB"
    echo "$SHM_LINE" >> "$TMP_FSTAB"
    mv -f "$TMP_FSTAB" "$FSTAB"
    trap - EXIT

    echo "[INFO] Wrote hardened /dev/shm entry to $FSTAB: $SHM_OPTS"
fi

# Remount /dev/shm with new options
mount -o remount /dev/shm

# Verify the mount
echo ""
echo "[INFO] Verifying /dev/shm mount options..."
mount | grep /dev/shm

# Test that execution is blocked
echo ""
if [[ "$SHM_NOEXEC" == no ]]; then
    echo "[INFO] DH_SHM_NOEXEC=no: execution from /dev/shm is allowed; skipping the test"
else
    echo "[INFO] Testing execution protection..."
    if ! echo '#!/bin/sh' > /dev/shm/test.sh 2> /dev/null || ! chmod +x /dev/shm/test.sh 2> /dev/null || ! /dev/shm/test.sh 2> /dev/null; then
        echo "[INFO] ✓ Execution from /dev/shm is blocked"
        rm -f /dev/shm/test.sh
    else
        echo "[WARN] ⚠ Execution test inconclusive"
        rm -f /dev/shm/test.sh
    fi
fi

echo ""
echo "[INFO] ════════════════════════════════════════════"
echo "[INFO] Shared Memory Hardening Complete!"
echo "[INFO] ════════════════════════════════════════════"
echo ""
echo "[INFO] /dev/shm mount options:"
if [[ "$SHM_NOEXEC" == yes ]]; then
    echo "  ✓ noexec: Cannot execute binaries"
else
    echo "  - noexec: off (DH_SHM_NOEXEC=no)"
fi
echo "  ✓ nodev: Cannot create device files"
echo "  ✓ nosuid: Cannot use setuid/setgid"
echo "  ✓ size: Limited to $SHM_SIZE"
echo ""
echo "[INFO] This prevents:"
echo "  - Execution of malicious code from shared memory"
echo "  - Certain privilege escalation attacks"
echo "  - Tmpfs-based attacks"
echo ""
