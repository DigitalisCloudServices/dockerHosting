#!/usr/bin/env bats
# Tests for scripts/setup-aide.sh
#   - default aide.conf is byte-for-byte the fixture (AIDE 0.17+ syntax)
#   - a generated config with pre-0.17 lines (database=, an empty group) is
#     rewritten even without --force
#   - DH_AIDE_EXCLUDES writes !<path> rules and drops the positive rule for
#     exactly that path (e.g. /var/lib/docker/containers IgnoreNone)
#   - invalid paths are rejected before anything is written
#   - a changed list rewrites aide.conf on re-run; an unchanged one skips
#   - under systemd the database build is its own unit (survives the caller)

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/setup-aide.sh"
FIXTURE="$REPO_ROOT/tests/fixtures/aide.conf.default"

setup() {
    setup_mocks
    local root="$BATS_TEST_TMPDIR/root"
    export AIDE_CONF="$root/etc/aide/aide.conf"
    export AIDE_CRON_DIR="$root/etc/cron.daily"
    export AIDE_LOG_DIR="$root/var/log/aide"
    export AIDE_HELPER_DIR="$root/usr/local/bin"
    export AIDE_INIT_SCRIPT="$root/tmp/aide-init-background.sh"
    # No systemd by default, so the nohup path runs (and a Linux CI host's real
    # systemd-run is never called); the systemd tests point this at a real dir.
    export AIDE_SYSTEMD_DIR="$root/run/systemd/system"
    mkdir -p "$(dirname "$AIDE_CONF")" "$AIDE_CRON_DIR" "$AIDE_HELPER_DIR" "$(dirname "$AIDE_INIT_SCRIPT")"
    unset DH_AIDE_EXCLUDES

    create_mock aide
    create_call_log_mock apt-get "$BATS_TEST_TMPDIR/apt-get.log"
    # Never start the real background database build.
    create_call_log_mock nohup "$BATS_TEST_TMPDIR/nohup.log"
}

teardown() {
    teardown_mocks
}

@test "setup-aide: default aide.conf is byte-for-byte unchanged" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$FIXTURE" "$AIDE_CONF"
    assert_file_contains "$AIDE_CONF" "/var/lib/docker/containers IgnoreNone"
    [ "$(file_mode "$AIDE_CONF")" = 644 ]
    # Atomic write leaves no staging file behind.
    [ "$(find "$(dirname "$AIDE_CONF")" -type f | wc -l)" -eq 1 ]
    # The rest of the setup still runs, against the overridable paths.
    assert_file_exists "$AIDE_CRON_DIR/aide-check"
    assert_file_exists "$AIDE_HELPER_DIR/aide-init-status"
    assert_file_exists "$AIDE_INIT_SCRIPT"
    # nohup is backgrounded by the script: give the mock a moment to log.
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -s "$BATS_TEST_TMPDIR/nohup.log" ] && break
        sleep 0.2
    done
    assert_file_contains "$BATS_TEST_TMPDIR/nohup.log" "$AIDE_INIT_SCRIPT"
}

@test "setup-aide: under systemd the database build runs as aide-init.service, not nohup" {
    mkdir -p "$AIDE_SYSTEMD_DIR"
    create_call_log_mock systemd-run "$BATS_TEST_TMPDIR/systemd-run.log"
    printf '#!/bin/bash\necho "$*" >> "%s"\n[[ "$1" == is-active ]] && exit 3\nexit 0\n' \
        "$BATS_TEST_TMPDIR/systemctl.log" > "$MOCK_BIN/systemctl"
    chmod +x "$MOCK_BIN/systemctl"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"started (aide-init.service)"* ]] || return 1
    assert_file_contains "$BATS_TEST_TMPDIR/systemd-run.log" "--unit=aide-init" || return 1
    assert_file_contains "$BATS_TEST_TMPDIR/systemd-run.log" "$AIDE_INIT_SCRIPT" || return 1
    assert_file_contains "$BATS_TEST_TMPDIR/systemctl.log" "reset-failed aide-init.service" || return 1
    [ ! -e "$BATS_TEST_TMPDIR/nohup.log" ] || return 1
}

@test "setup-aide: a build already running (aide-init.service active) is not started twice" {
    mkdir -p "$AIDE_SYSTEMD_DIR"
    create_call_log_mock systemd-run "$BATS_TEST_TMPDIR/systemd-run.log"
    create_call_log_mock systemctl "$BATS_TEST_TMPDIR/systemctl.log"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"already running"* ]] || return 1
    [ ! -e "$BATS_TEST_TMPDIR/systemd-run.log" ] || return 1
    [ ! -e "$BATS_TEST_TMPDIR/nohup.log" ] || return 1
}

@test "setup-aide: excluding /var/lib/docker/containers drops IgnoreNone and adds !rule" {
    DH_AIDE_EXCLUDES="/var/lib/docker/containers" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    refute_file_contains "$AIDE_CONF" "/var/lib/docker/containers IgnoreNone"
    assert_file_contains "$AIDE_CONF" "!/var/lib/docker/containers"
    # Everything else is the default config, plus the exclusion block.
    local expected="$BATS_TEST_TMPDIR/expected"
    {
        grep -vxF '/var/lib/docker/containers IgnoreNone' "$FIXTURE"
        printf '\n# Extra exclusions (DH_AIDE_EXCLUDES)\n!/var/lib/docker/containers\n'
    } > "$expected"
    diff -u "$expected" "$AIDE_CONF"
    [[ "$output" == *"Extra AIDE exclusions"* ]]
}

@test "setup-aide: several excludes; trailing slash normalised; unrelated rules kept" {
    DH_AIDE_EXCLUDES="/var/lib/docker/containers/ /opt/actions-runner/_work /etc/docker" \
        run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    assert_file_contains "$AIDE_CONF" "!/var/lib/docker/containers"
    refute_file_contains "$AIDE_CONF" "!/var/lib/docker/containers/"
    assert_file_contains "$AIDE_CONF" "!/opt/actions-runner/_work"
    assert_file_contains "$AIDE_CONF" "!/etc/docker"
    refute_file_contains "$AIDE_CONF" "/etc/docker ConfFiles"
    # Only exact-path positive rules go: /etc itself is still monitored.
    assert_file_contains "$AIDE_CONF" "/etc ConfFiles"
    assert_file_contains "$AIDE_CONF" "/etc/ssh ConfFiles"
}

@test "setup-aide: invalid exclude paths are rejected before writing" {
    local bad
    for bad in 'relative/path' '/' '//' '/var/lib/*' '/var/lib/docker?' '/var/[ab]' \
        '/var/../etc' '/var/./lib' '/var/lib/a;b' '/var/lib/"x"' "/var/lib/'x'" \
        '/var/lib/a|b' '/var/lib/a$' '/var/lib/a\b' '/var/lib/(x)' '~/x'; do
        rm -f "$AIDE_CONF" "$BATS_TEST_TMPDIR/apt-get.log"
        DH_AIDE_EXCLUDES="/var/lib/docker/containers $bad" run bash "$SCRIPT"
        [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
        [[ "$output" == *"invalid entry"* ]]
        [ ! -e "$AIDE_CONF" ] || { echo "wrote for: $bad"; return 1; }
        [ ! -e "$BATS_TEST_TMPDIR/apt-get.log" ] || { echo "apt-get ran for: $bad"; return 1; }
    done
}

@test "setup-aide: invalid exclude leaves an existing config untouched" {
    printf '# Generated by dockerHosting security hardening\nold\n' > "$AIDE_CONF"
    DH_AIDE_EXCLUDES="/var/lib/*" run bash "$SCRIPT" --force
    [ "$status" -ne 0 ]
    assert_file_contains "$AIDE_CONF" "old"
}

@test "setup-aide: configured host without the variable still skips (today's behaviour)" {
    printf '# Generated by dockerHosting security hardening\nhand-edited\n' > "$AIDE_CONF"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping"* ]]
    assert_file_contains "$AIDE_CONF" "hand-edited"
    [ ! -e "$BATS_TEST_TMPDIR/nohup.log" ]
}

@test "setup-aide: a generated config with database= is rewritten without --force" {
    sed -e 's/^database_in=file:/database=file:/' -e 's/^IgnoreNone = E$/IgnoreNone =/' "$FIXTURE" > "$AIDE_CONF"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"AIDE 0.17+ rejects"* ]] || return 1
    [[ "$output" == *"re-initialising the database"* ]] || return 1
    cmp "$FIXTURE" "$AIDE_CONF" || return 1
}

@test "setup-aide: the empty IgnoreNone group alone also triggers the rewrite, excludes kept" {
    sed -e 's/^IgnoreNone = E$/IgnoreNone =/' "$FIXTURE" > "$AIDE_CONF"
    DH_AIDE_EXCLUDES="/mnt/1/docker" run bash "$SCRIPT"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"AIDE 0.17+ rejects"* ]] || return 1
    assert_file_contains "$AIDE_CONF" "IgnoreNone = E" || return 1
    assert_file_contains "$AIDE_CONF" "!/mnt/1/docker" || return 1
    refute_file_contains "$AIDE_CONF" "database=file:" || return 1
}

@test "setup-aide: checksums use SHA-512, not MD5" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    refute_file_contains "$AIDE_CONF" "md5"
    assert_file_contains "$AIDE_CONF" "Binlib = p+i+n+u+g+s+b+m+c+sha512"
}

@test "setup-aide: a generated config still using MD5 is rewritten without --force, excludes kept" {
    sed -e 's/+sha512$/+md5+sha256/' "$FIXTURE" > "$AIDE_CONF"
    printf '\n%s\n!/mnt/1/docker\n' '# Extra exclusions (DH_AIDE_EXCLUDES)' >> "$AIDE_CONF"
    DH_AIDE_EXCLUDES="/mnt/1/docker" run bash "$SCRIPT"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"MD5"*"re-initialising the database"* ]] || return 1
    refute_file_contains "$AIDE_CONF" "md5" || return 1
    assert_file_contains "$AIDE_CONF" "!/mnt/1/docker" || return 1
}

@test "setup-aide: re-run with the same list skips, a changed list rewrites" {
    DH_AIDE_EXCLUDES="/var/lib/docker/containers" run bash "$SCRIPT"
    [ "$status" -eq 0 ]

    DH_AIDE_EXCLUDES="/var/lib/docker/containers" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping"* ]]

    DH_AIDE_EXCLUDES="/opt/actions-runner/_work" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"changed"* ]]
    assert_file_contains "$AIDE_CONF" "!/opt/actions-runner/_work"
    assert_file_contains "$AIDE_CONF" "/var/lib/docker/containers IgnoreNone"
    refute_file_contains "$AIDE_CONF" "!/var/lib/docker/containers"
}

@test "setup-aide: dropping the list returns aide.conf to the default" {
    DH_AIDE_EXCLUDES="/var/lib/docker/containers" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$FIXTURE" "$AIDE_CONF"
}
