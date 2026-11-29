#!/usr/bin/env bats
# Tests for scripts/setup-auto-updates.sh
#   - default output is byte-for-byte the configuration generated before
#     DH_UPDATES_BLACKLIST existed (fixtures captured from origin/main)
#   - DH_UPDATES_BLACKLIST entries are rendered into Package-Blacklist
#   - invalid entries are rejected before anything is written
#   - a changed list rewrites the file on re-run; an unchanged one skips

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/setup-auto-updates.sh"
FIXTURES="$REPO_ROOT/tests/fixtures"

setup() {
    setup_mocks
    export APT_CONF_DIR="$BATS_TEST_TMPDIR/apt.conf.d"
    export APT_BACKUP_DIR="$BATS_TEST_TMPDIR/apt-backups"
    mkdir -p "$APT_CONF_DIR"
    UU_CONF="$APT_CONF_DIR/50unattended-upgrades"
    AUTO_CONF="$APT_CONF_DIR/20auto-upgrades"
    unset DH_UPDATES_BLACKLIST

    # unattended-upgrades service state: "active" or "inactive".
    SERVICE_STATE="$BATS_TEST_TMPDIR/service_state"
    echo inactive > "$SERVICE_STATE"
    create_mock_with_body systemctl "echo \"\$*\" >> \"$BATS_TEST_TMPDIR/systemctl.log\"
if [[ \"\$1\" == is-active ]]; then [[ \$(cat \"$SERVICE_STATE\") == active ]]; exit; fi
exit 0"
    create_mock_with_body dpkg 'echo "ii  unattended-upgrades 2.12 all automatic installation of security upgrades"'
    create_call_log_mock apt-get "$BATS_TEST_TMPDIR/apt-get.log"
    create_mock unattended-upgrade
}

teardown() {
    teardown_mocks
}

@test "setup-auto-updates: default config is byte-for-byte unchanged" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$FIXTURES/50unattended-upgrades.default" "$UU_CONF"
    cmp "$FIXTURES/20auto-upgrades.default" "$AUTO_CONF"
    [ "$(file_mode "$UU_CONF")" = 644 ]
    # No staging files are left behind for apt to trip over.
    [ "$(find "$APT_CONF_DIR" -type f | wc -l)" -eq 2 ]
}

@test "setup-auto-updates: empty DH_UPDATES_BLACKLIST is the default" {
    DH_UPDATES_BLACKLIST="" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$FIXTURES/50unattended-upgrades.default" "$UU_CONF"
}

@test "setup-auto-updates: DH_UPDATES_BLACKLIST entries are rendered as quoted entries" {
    DH_UPDATES_BLACKLIST="docker-ce docker-ce-cli containerd.io docker-.*-plugin nodejs trivy" \
        run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    local expected="$BATS_TEST_TMPDIR/expected"
    {
        sed -n '1,/^Unattended-Upgrade::Package-Blacklist {$/p' "$FIXTURES/50unattended-upgrades.default"
        cat <<'EOF'
    // Held back via DH_UPDATES_BLACKLIST (dockerHosting)
    "docker-ce";
    "docker-ce-cli";
    "containerd.io";
    "docker-.*-plugin";
    "nodejs";
    "trivy";
EOF
        sed -n '/^Unattended-Upgrade::Package-Blacklist {$/,$p' "$FIXTURES/50unattended-upgrades.default" | sed '1,2d'
    } > "$expected"
    diff -u "$expected" "$UU_CONF"
    # The Docker origin stays allowed; only the listed packages are held.
    assert_file_contains "$UU_CONF" '"Docker:${distro_codename}";'
    [[ "$output" == *"Package blacklist"* ]]
}

@test "setup-auto-updates: anchored patterns are accepted" {
    DH_UPDATES_BLACKLIST='^docker-ce$ linux-image-.+' run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    assert_file_contains "$UU_CONF" '    "^docker-ce$";'
    assert_file_contains "$UU_CONF" '    "linux-image-.+";'
}

@test "setup-auto-updates: patterns are never glob-expanded" {
    mkdir -p "$BATS_TEST_TMPDIR/cwd"
    touch "$BATS_TEST_TMPDIR/cwd/docker-x-plugin" "$BATS_TEST_TMPDIR/cwd/file-a"
    cd "$BATS_TEST_TMPDIR/cwd"
    DH_UPDATES_BLACKLIST='docker-*-plugin *' run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    assert_file_contains "$UU_CONF" '    "docker-*-plugin";'
    assert_file_contains "$UU_CONF" '    "*";'
    refute_file_contains "$UU_CONF" 'file-a'
}

@test "setup-auto-updates: invalid entries are rejected without writing" {
    local bad
    for bad in 'docker"ce' "docker'ce" 'docker;ce' 'docker{ce' 'docker}ce' \
        'a/b' 'a\b' 'a(b)' 'a|b' 'a`id`' 'a,b'; do
        rm -f "$UU_CONF" "$AUTO_CONF" "$BATS_TEST_TMPDIR/apt-get.log"
        DH_UPDATES_BLACKLIST="nodejs $bad" run bash "$SCRIPT"
        [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
        [[ "$output" == *"invalid entry"* ]]
        [ ! -e "$UU_CONF" ] && [ ! -e "$AUTO_CONF" ] || { echo "wrote for: $bad"; return 1; }
        [ ! -e "$BATS_TEST_TMPDIR/apt-get.log" ] || { echo "apt-get ran for: $bad"; return 1; }
    done
}

@test "setup-auto-updates: invalid entry leaves an existing config untouched" {
    echo active > "$SERVICE_STATE"
    printf 'operator config\n' > "$UU_CONF"
    printf 'auto\n' > "$AUTO_CONF"
    DH_UPDATES_BLACKLIST='bad;entry' run bash "$SCRIPT" --force
    [ "$status" -ne 0 ]
    [ "$(cat "$UU_CONF")" = "operator config" ]
}

@test "setup-auto-updates: configured host without the variable still skips (today's behaviour)" {
    echo active > "$SERVICE_STATE"
    printf 'hand-edited config\n' > "$UU_CONF"
    printf 'auto\n' > "$AUTO_CONF"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping"* ]]
    [ "$(cat "$UU_CONF")" = "hand-edited config" ]
}

@test "setup-auto-updates: re-run with the same list skips, a changed list rewrites" {
    DH_UPDATES_BLACKLIST="nodejs trivy" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    echo active > "$SERVICE_STATE"

    DH_UPDATES_BLACKLIST="nodejs trivy" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping"* ]]

    DH_UPDATES_BLACKLIST="nodejs" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"changed"* ]]
    assert_file_contains "$UU_CONF" '    "nodejs";'
    refute_file_contains "$UU_CONF" 'trivy'
}

@test "setup-auto-updates: dropping the list returns the file to the default" {
    DH_UPDATES_BLACKLIST="nodejs" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    echo active > "$SERVICE_STATE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$FIXTURES/50unattended-upgrades.default" "$UU_CONF"
}

@test "setup-auto-updates: backs up the previous config before rewriting" {
    printf 'old\n' > "$UU_CONF"
    run bash "$SCRIPT" --force
    [ "$status" -eq 0 ]
    [ "$(cat "$APT_BACKUP_DIR"/50unattended-upgrades.*)" = "old" ]
}
