#!/usr/bin/env bats
# Tests for scripts/harden-shared-memory.sh (/dev/shm fstab entry)
#
# fstab is $FSTAB under BATS_TEST_TMPDIR. `mount` is a mock: with no
# arguments it prints $MOUNT_TABLE, any other call is logged to $MOUNT_LOG.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/harden-shared-memory.sh"
DEFAULT_LINE="tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=2G 0 0"

setup() {
    setup_mocks
    export FSTAB="$BATS_TEST_TMPDIR/etc/fstab"
    export MOUNT_TABLE="$BATS_TEST_TMPDIR/mounts"
    export MOUNT_LOG="$BATS_TEST_TMPDIR/mount.log"
    mkdir -p "$(dirname "$FSTAB")"
    unset DH_SHM_SIZE DH_SHM_NOEXEC

    # Debian 13 default: no /dev/shm line in fstab, mounted nosuid,nodev
    printf 'UUID=1111 / ext4 defaults 0 1\n' > "$FSTAB"
    set_mount 'rw,nosuid,nodev,inode64'

    cat > "$MOCK_BIN/mount" << 'MOCK'
#!/bin/bash
if [[ $# -eq 0 ]]; then cat "$MOUNT_TABLE"; exit 0; fi
echo "$*" >> "$MOUNT_LOG"
MOCK
    chmod +x "$MOCK_BIN/mount"
}

teardown() {
    teardown_mocks
}

# set_mount OPTIONS — the options `mount` reports for /dev/shm
set_mount() {
    printf '/dev/sda1 on / type ext4 (rw,relatime)\ntmpfs on /dev/shm type tmpfs (%s)\n' "$1" > "$MOUNT_TABLE"
}

shm_lines() {
    grep '/dev/shm' "$FSTAB"
}

@test "harden-shm: defaults write exactly today's fstab line and remount" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(shm_lines)" = "$DEFAULT_LINE" ]
    grep -q '^UUID=1111 / ext4 defaults 0 1$' "$FSTAB"
    assert_file_contains "$MOUNT_LOG" "-o remount /dev/shm"
    assert_file_exists "$FSTAB.backup"
}

@test "harden-shm: replaces every existing /dev/shm entry with one line" {
    printf 'tmpfs /dev/shm tmpfs defaults 0 0\nnone /dev/shm tmpfs rw 0 0\n' >> "$FSTAB"
    bash "$SCRIPT"
    [ "$(shm_lines)" = "$DEFAULT_LINE" ]
}

@test "harden-shm: DH_SHM_SIZE sets the size" {
    DH_SHM_SIZE=4900M bash "$SCRIPT"
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=4900M 0 0" ]
}

@test "harden-shm: DH_SHM_SIZE accepts a percentage" {
    DH_SHM_SIZE=50% bash "$SCRIPT"
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=50% 0 0" ]
}

@test "harden-shm: DH_SHM_SIZE=keep writes the size /dev/shm has now" {
    set_mount 'rw,nosuid,nodev,size=5017600k,inode64'
    DH_SHM_SIZE=keep bash "$SCRIPT"
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=5017600k 0 0" ]
}

@test "harden-shm: DH_SHM_SIZE=keep uses 50% when the mount shows no size" {
    DH_SHM_SIZE=keep bash "$SCRIPT"
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=50% 0 0" ]
}

@test "harden-shm: DH_SHM_SIZE=keep fails when /dev/shm is not mounted" {
    printf '/dev/sda1 on / type ext4 (rw,relatime)\n' > "$MOUNT_TABLE"
    cp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    DH_SHM_SIZE=keep run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    cmp "$FSTAB" "$BATS_TEST_TMPDIR/before"
}

@test "harden-shm: DH_SHM_NOEXEC=no omits noexec and keeps nodev,nosuid" {
    run env DH_SHM_NOEXEC=no bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,nodev,nosuid,size=2G 0 0" ]
    [[ "$output" == *"skipping the test"* ]]
}

@test "harden-shm: invalid DH_SHM_NOEXEC is rejected" {
    cp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    DH_SHM_NOEXEC=maybe run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    cmp "$FSTAB" "$BATS_TEST_TMPDIR/before"
}

@test "harden-shm: invalid sizes are rejected and fstab is unchanged" {
    cp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    local size
    for size in 2GB 0 0G -1G 101% 2,G "2G,exec" "" " 2G" 1.5G; do
        DH_SHM_SIZE="$size" run bash "$SCRIPT"
        if [[ -z "$size" ]]; then
            # empty means unset: the default applies
            [ "$status" -eq 0 ]
            cp "$BATS_TEST_TMPDIR/before" "$FSTAB"
            rm -f "$MOUNT_LOG"
            continue
        fi
        [ "$status" -eq 2 ] || { echo "accepted: '$size'"; false; }
        [[ "$output" == *"DH_SHM_SIZE"* ]]
        cmp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    done
    [ ! -f "$MOUNT_LOG" ]
}

@test "harden-shm: re-run with nothing changed does nothing" {
    bash "$SCRIPT"
    set_mount 'rw,nosuid,nodev,noexec,relatime,size=2097152k,inode64'
    rm -f "$MOUNT_LOG"
    cp "$FSTAB" "$BATS_TEST_TMPDIR/before"

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already hardened"* ]]
    cmp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    [ ! -f "$MOUNT_LOG" ]
}

@test "harden-shm: re-run with a changed size rewrites fstab" {
    bash "$SCRIPT"
    set_mount 'rw,nosuid,nodev,noexec,relatime,size=2097152k,inode64'

    run env DH_SHM_SIZE=4G bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"already hardened"* ]]
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=4G 0 0" ]
    assert_file_contains "$MOUNT_LOG" "-o remount /dev/shm"
}

@test "harden-shm: re-run with DH_SHM_NOEXEC=no rewrites fstab" {
    bash "$SCRIPT"
    set_mount 'rw,nosuid,nodev,noexec,relatime,size=2097152k,inode64'

    DH_SHM_NOEXEC=no bash "$SCRIPT"
    [ "$(shm_lines)" = "tmpfs /dev/shm tmpfs defaults,nodev,nosuid,size=2G 0 0" ]
}

@test "harden-shm: fstab right but mount not yet hardened only remounts" {
    echo "$DEFAULT_LINE" >> "$FSTAB"
    cp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    bash "$SCRIPT"
    cmp "$FSTAB" "$BATS_TEST_TMPDIR/before"
    assert_file_contains "$MOUNT_LOG" "-o remount /dev/shm"
}

@test "harden-shm: keeps fstab's mode and an existing backup" {
    chmod 644 "$FSTAB"
    echo "original backup" > "$FSTAB.backup"
    bash "$SCRIPT"
    [ "$(file_mode "$FSTAB")" = "644" ]
    [ "$(cat "$FSTAB.backup")" = "original backup" ]
    [ -z "$(find "$(dirname "$FSTAB")" -name '.fstab.*')" ]
}
