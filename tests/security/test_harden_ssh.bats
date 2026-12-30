#!/usr/bin/env bats
# Tests for scripts/harden-ssh.sh
# Focused on the connection-rate / liveness settings added 2026-06-24 in
# response to a leaked-sshd-session incident on UAT (velaair1).  The pre-
# existing hardening (PermitRootLogin, cipher list, banner, fail2ban jail)
# is exercised in production by setup.sh and is intentionally not re-
# asserted here in full.

load '../helpers/common'

SCRIPT="$SCRIPTS_DIR/harden-ssh.sh"

setup() {
    setup_mocks

    # Redirected paths.  The real script writes to /etc/ssh and /etc/fail2ban,
    # which neither bats nor unprivileged CI can touch.  Mirror the
    # setup-fail2ban-enhanced.bats pattern: sed-rewrite to a tmp tree.
    export SSHD_CONFIG_D="$BATS_TEST_TMPDIR/etc/ssh/sshd_config.d"
    export SSHD_BACKUP="$BATS_TEST_TMPDIR/etc/ssh/sshd_config.backup"
    export SSHD_CONFIG="$BATS_TEST_TMPDIR/etc/ssh/sshd_config"
    export BANNER="$BATS_TEST_TMPDIR/etc/ssh/banner.txt"
    export F2B_JAIL_D="$BATS_TEST_TMPDIR/etc/fail2ban/jail.d"
    export HARDENED_CONF="$SSHD_CONFIG_D/99-hardening.conf"
    export IGNOREIP_CONF="$F2B_JAIL_D/00-ignoreip.conf"

    export CRYPTO_CONF="$SSHD_CONFIG_D/10-dockerhosting-crypto.conf"
    export AUTH_CONF="$SSHD_CONFIG_D/00-dockerhosting-auth.conf"
    export MFA_CONF="$SSHD_CONFIG_D/98-mfa.conf"
    export PAM_SSHD="$BATS_TEST_TMPDIR/etc/pam.d/sshd"
    export SSH_HOSTKEY_DIR="$BATS_TEST_TMPDIR/hostkeys"
    export SSH_HOME_ROOT="$BATS_TEST_TMPDIR/home"
    export ROOT_HOME="$BATS_TEST_TMPDIR/root"
    mkdir -p "$SSHD_CONFIG_D" "$F2B_JAIL_D" "$(dirname "$SSHD_CONFIG")" \
        "$SSH_HOSTKEY_DIR" "$SSH_HOME_ROOT" "$ROOT_HOME"
    # Like Debian and Ubuntu: the main file includes the drop-ins first.
    printf "# fixture sshd_config\nInclude %s/*.conf\n" "$SSHD_CONFIG_D" > "$SSHD_CONFIG"
    mkdir -p "$(dirname "$PAM_SSHD")"
    echo "auth required pam_google_authenticator.so nullok" > "$PAM_SSHD"

    # Mocks
    # sshd: -t is valid; -T honours first-value-wins over the drop-ins in name order
    cp "$BATS_TEST_DIRNAME/fake-sshd.sh" "$MOCK_BIN/sshd"
    create_mock "dpkg"           # libpam-google-authenticator "installed"
    create_mock "systemctl"      # systemctl reload sshd
    create_mock "fail2ban-client"  # present + exits 0 so the fail2ban branch runs
    # `ssh -Q kex|key-sig`: an OpenSSH 10 algorithm list (ML-KEM supported)
    create_mock_with_body "ssh" 'case "$2" in
        kex) printf "%s\n" mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com curve25519-sha256 curve25519-sha256@libssh.org diffie-hellman-group16-sha512 diffie-hellman-group18-sha512 ;;
        key-sig) printf "%s\n" ssh-ed25519 ssh-ed25519-cert-v01@openssh.com sk-ssh-ed25519@openssh.com sk-ssh-ed25519-cert-v01@openssh.com ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 sk-ecdsa-sha2-nistp256@openssh.com rsa-sha2-512 rsa-sha2-256 rsa-sha2-512-cert-v01@openssh.com rsa-sha2-256-cert-v01@openssh.com ;;
    esac'

    # Patch the script to use temp paths.  Two-phase sed: first replace the
    # real paths with unique placeholders (longest match first so prefixes
    # don't cannibalise each other), then expand the placeholders to the
    # tmp paths.  Doing it in one phase causes the catch-all sshd_config rule
    # to re-substitute inside the just-emitted sshd_config.backup path.
    HARDEN_SCRIPT="$BATS_TEST_TMPDIR/harden-ssh-patched.sh"
    sed \
        -e 's|/etc/ssh/sshd_config\.d|__P_SSHD_D__|g' \
        -e 's|/etc/ssh/sshd_config\.backup|__P_SSHD_BACKUP__|g' \
        -e 's|/etc/ssh/sshd_config|__P_SSHD_CONF__|g' \
        -e 's|/etc/ssh/banner\.txt|__P_BANNER__|g' \
        -e 's|/etc/fail2ban/jail\.d|__P_F2B__|g' \
        -e "s|__P_SSHD_D__|$SSHD_CONFIG_D|g" \
        -e "s|__P_SSHD_BACKUP__|$SSHD_BACKUP|g" \
        -e "s|__P_SSHD_CONF__|$SSHD_CONFIG|g" \
        -e "s|__P_BANNER__|$BANNER|g" \
        -e "s|__P_F2B__|$F2B_JAIL_D|g" \
        "$SCRIPT" > "$HARDEN_SCRIPT"
    chmod +x "$HARDEN_SCRIPT"
}

teardown() {
    teardown_mocks
}

# ── basic execution ───────────────────────────────────────────────────────────

@test "harden-ssh: exits 0 on a clean run" {
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 0 ]
}

@test "harden-ssh: writes the hardening drop-in" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_exists "$HARDENED_CONF"
}

# ── idempotency / --force ─────────────────────────────────────────────────────

@test "harden-ssh: skips when drop-in already present (no --force)" {
    touch "$HARDENED_CONF"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already hardened"* ]]
    [[ "$output" == *"skipping"* ]]
}

@test "harden-ssh: --force overwrites an existing drop-in" {
    echo "stale" > "$HARDENED_CONF"
    bash "$HARDEN_SCRIPT" --force
    refute_file_contains "$HARDENED_CONF" "stale"
    assert_file_contains "$HARDENED_CONF" "PermitRootLogin no"
}

# ── connection-rate / liveness (2026-06-24 additions) ─────────────────────────

@test "harden-ssh: ClientAliveInterval is 60s (reap dead clients in ~3 min)" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "ClientAliveInterval 60"
    refute_file_contains "$HARDENED_CONF" "ClientAliveInterval 300"
}

@test "harden-ssh: ClientAliveCountMax is 3 (3 × 60s = ~180s reap window)" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "ClientAliveCountMax 3"
}

@test "harden-ssh: caps any single source IP to 5 unauth slots" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "PerSourceMaxStartups 5"
}

@test "harden-ssh: groups source IPs by /24 for the per-source cap" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "PerSourceNetBlockSize 24"
}

# ── retained baseline hardening ───────────────────────────────────────────────
# These checks make sure a future edit doesn't accidentally drop core hardening.

@test "harden-ssh: PermitRootLogin disabled" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "PermitRootLogin no"
}

@test "harden-ssh: PasswordAuthentication disabled" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "PasswordAuthentication no"
}

@test "harden-ssh: MaxAuthTries set to 3" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "MaxAuthTries 3"
}

@test "harden-ssh: LoginGraceTime set to 30" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$HARDENED_CONF" "LoginGraceTime 30"
}

# ── config validation + reload ────────────────────────────────────────────────

@test "harden-ssh: runs 'sshd -t' before reloading" {
    export SSHD_MOCK_LOG="$BATS_TEST_TMPDIR/sshd_calls.log"
    bash "$HARDEN_SCRIPT" --force
    grep -q -- "-t" "$SSHD_MOCK_LOG"
}

@test "harden-ssh: aborts and removes drop-in when 'sshd -t' fails" {
    create_mock_with_body "sshd" "exit 1"
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -ne 0 ]
    [ ! -f "$HARDENED_CONF" ]
}

@test "harden-ssh: reloads sshd after a successful run" {
    SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl_calls.log"
    create_call_log_mock "systemctl" "$SYSTEMCTL_LOG"
    bash "$HARDEN_SCRIPT" --force
    grep -q "reload sshd" "$SYSTEMCTL_LOG"
}

# ── banner ────────────────────────────────────────────────────────────────────

@test "harden-ssh: writes an authorized-access banner" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_exists "$BANNER"
    assert_file_contains "$BANNER" "AUTHORIZED ACCESS ONLY"
}

# ── fail2ban ignoreip drop-in (2026-06-24) ────────────────────────────────────

@test "harden-ssh: ignoreip drop-in is always created when fail2ban-client is present" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_exists "$IGNOREIP_CONF"
}

@test "harden-ssh: default ignoreip ships with loopback only (no public IPs)" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$IGNOREIP_CONF" "ignoreip = 127.0.0.1/8 ::1"
    refute_file_contains "$IGNOREIP_CONF" "10.0.0.0/8"
    refute_file_contains "$IGNOREIP_CONF" "192.168.0.0/16"
}

@test "harden-ssh: --ignore-ip appends a single IP to the ignoreip list" {
    bash "$HARDEN_SCRIPT" --force --ignore-ip 203.0.113.42
    assert_file_contains "$IGNOREIP_CONF" "203.0.113.42"
    assert_file_contains "$IGNOREIP_CONF" "127.0.0.1/8"
}

@test "harden-ssh: --ignore-ip can be repeated" {
    bash "$HARDEN_SCRIPT" --force \
        --ignore-ip 203.0.113.42 \
        --ignore-ip 198.51.100.7
    assert_file_contains "$IGNOREIP_CONF" "203.0.113.42"
    assert_file_contains "$IGNOREIP_CONF" "198.51.100.7"
}

@test "harden-ssh: --ignore-private-ranges adds RFC1918 CIDRs" {
    bash "$HARDEN_SCRIPT" --force --ignore-private-ranges
    assert_file_contains "$IGNOREIP_CONF" "10.0.0.0/8"
    assert_file_contains "$IGNOREIP_CONF" "172.16.0.0/12"
    assert_file_contains "$IGNOREIP_CONF" "192.168.0.0/16"
}

@test "harden-ssh: --ignore-private-ranges + --ignore-ip can be combined" {
    bash "$HARDEN_SCRIPT" --force --ignore-private-ranges --ignore-ip 203.0.113.42
    assert_file_contains "$IGNOREIP_CONF" "203.0.113.42"
    assert_file_contains "$IGNOREIP_CONF" "10.0.0.0/8"
}

@test "harden-ssh: --ignore-ip requires a value (exits 2 if missing)" {
    run bash "$HARDEN_SCRIPT" --force --ignore-ip
    [ "$status" -eq 2 ]
    [[ "$output" == *"--ignore-ip requires"* ]]
}

@test "harden-ssh: unknown flag rejected with exit 2" {
    run bash "$HARDEN_SCRIPT" --force --bogus
    [ "$status" -eq 2 ]
    [[ "$output" == *"Unknown argument"* ]]
}

@test "harden-ssh: ignoreip drop-in is in the [DEFAULT] section (applies to every jail)" {
    bash "$HARDEN_SCRIPT" --force
    assert_file_contains "$IGNOREIP_CONF" "[DEFAULT]"
}

@test "harden-ssh: ignoreip drop-in carries the 00- prefix so it loads first" {
    bash "$HARDEN_SCRIPT" --force
    # The fixture path embeds the basename so assert it ends in 00-ignoreip.conf
    [ "${IGNOREIP_CONF##*/}" = "00-ignoreip.conf" ]
    assert_file_exists "$IGNOREIP_CONF"
}


# ── cryptography drop-in (post-quantum, RSA deprecation) ─────────────────────

_add_key() { # <user|root> <type> [bits]
    local home="$SSH_HOME_ROOT/$1"
    [[ "$1" == root ]] && home="$ROOT_HOME"
    mkdir -p "$home/.ssh"
    ssh-keygen -q -t "$2" ${3:+-b "$3"} -N "" -C "$1-$2-key" -f "$BATS_TEST_TMPDIR/k-$1-$2"
    cat "$BATS_TEST_TMPDIR/k-$1-$2.pub" >> "$home/.ssh/authorized_keys"
}

@test "harden-ssh: crypto drop-in puts the ML-KEM hybrid key exchange first" {
    bash "$HARDEN_SCRIPT" --force
    grep -q "^KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512," "$CRYPTO_CONF"
}

@test "harden-ssh: crypto drop-in drops diffie-hellman-group-exchange" {
    bash "$HARDEN_SCRIPT" --force
    ! grep -q "diffie-hellman-group-exchange" "$CRYPTO_CONF"
}

@test "harden-ssh: algorithms this OpenSSH lacks are left out (older OpenSSH without ML-KEM)" {
    create_mock_with_body "ssh" '[[ "$2" == kex ]] && printf "%s\n" sntrup761x25519-sha512@openssh.com curve25519-sha256; exit 0'
    bash "$HARDEN_SCRIPT" --force
    grep -qx "KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256" "$CRYPTO_CONF"
}

@test "harden-ssh: Ed25519 first for host keys and user keys; SHA-1 ssh-rsa never offered" {
    bash "$HARDEN_SCRIPT" --force
    grep -q "^HostKeyAlgorithms ssh-ed25519," "$CRYPTO_CONF"
    grep -q "^PubkeyAcceptedAlgorithms ssh-ed25519," "$CRYPTO_CONF"
    ! grep -qE '(^| |,)ssh-rsa(,|$)' "$CRYPTO_CONF"
}

@test "harden-ssh: RSA (SHA-2) still accepted by default so nobody is locked out" {
    bash "$HARDEN_SCRIPT" --force
    grep -q "^PubkeyAcceptedAlgorithms .*rsa-sha2-512" "$CRYPTO_CONF"
}

@test "harden-ssh: DH_SSH_ALLOW_RSA=no removes RSA host and user key algorithms" {
    touch "$SSH_HOSTKEY_DIR/ssh_host_rsa_key"
    DH_SSH_ALLOW_RSA=no bash "$HARDEN_SCRIPT" --force
    ! grep -q "rsa" "$CRYPTO_CONF"
}

@test "harden-ssh: generates an Ed25519 host key when missing and lists it first" {
    bash "$HARDEN_SCRIPT" --force
    [ -f "$SSH_HOSTKEY_DIR/ssh_host_ed25519_key" ]
    [ "$(grep -m1 '^HostKey ' "$CRYPTO_CONF")" = "HostKey $SSH_HOSTKEY_DIR/ssh_host_ed25519_key" ]
}

@test "harden-ssh: warns about each RSA authorized key, naming user and comment" {
    _add_key alice ed25519
    _add_key bob rsa 3072
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 0 ]
    [[ "$output" == *"bob: RSA key (3072 bit) 'bob-rsa-key'"*"deprecated"* ]]
    [[ "$output" != *"alice: RSA"* ]]
    [[ "$output" == *"1 RSA SSH key(s) still in use"* ]]
}

@test "harden-ssh: RSA warning also covers root's authorized_keys" {
    _add_key root rsa 3072
    run bash "$HARDEN_SCRIPT" --force
    [[ "$output" == *"root: RSA key"* ]]
}

@test "harden-ssh: no RSA warning when every key is Ed25519" {
    _add_key alice ed25519
    run bash "$HARDEN_SCRIPT" --force
    [[ "$output" != *"RSA"* ]]
}

# ── in-place upgrade of an already-hardened host ──────────────────────────────

_old_hardening_conf() {
    cat > "$HARDENED_CONF" << 'EOF'
# Authentication
PermitRootLogin no

# Cryptography
# Only use strong ciphers, MACs, and key exchange algorithms
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group-exchange-sha256

Match User deploy
    PasswordAuthentication yes
EOF
}

@test "harden-ssh: without --force, an old host gets the crypto drop-in and reloads sshd" {
    _old_hardening_conf
    local log="$BATS_TEST_TMPDIR/systemctl.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^KexAlgorithms mlkem768x25519-sha256" "$CRYPTO_CONF"
    grep -q "reload sshd" "$log"
    [[ "$output" == *"updated in place"* ]]
}

@test "harden-ssh: in-place upgrade removes only the old generated crypto lines, keeping hand edits" {
    _old_hardening_conf
    bash "$HARDEN_SCRIPT"
    ! grep -qE "^(KexAlgorithms|Ciphers|MACs) " "$HARDENED_CONF"
    grep -q "^# Cryptography: see 10-dockerhosting-crypto.conf" "$HARDENED_CONF"
    grep -q "^Match User deploy" "$HARDENED_CONF"
    grep -q "PermitRootLogin no" "$HARDENED_CONF"
}

@test "harden-ssh: hand-written crypto lines in 99-hardening.conf are kept, with a warning" {
    printf 'KexAlgorithms curve25519-sha256\n' > "$HARDENED_CONF"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx "KexAlgorithms curve25519-sha256" "$HARDENED_CONF"
    [[ "$output" == *"overrides them"* ]]
}

@test "harden-ssh: a second run changes nothing and does not reload sshd" {
    _old_hardening_conf
    bash "$HARDEN_SCRIPT"
    local log="$BATS_TEST_TMPDIR/systemctl2.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -s "$log" ]
}

@test "harden-ssh: in-place upgrade is reverted when 'sshd -t' fails" {
    _old_hardening_conf
    cp "$HARDENED_CONF" "$BATS_TEST_TMPDIR/before.conf"
    create_mock_with_body "sshd" 'exit 1'
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$CRYPTO_CONF" ]
    [ ! -f "$AUTH_CONF" ]
    cmp -s "$BATS_TEST_TMPDIR/before.conf" "$HARDENED_CONF"
}

# ── login policy: first value wins ────────────────────────────────────────────
# sshd keeps the first value it reads and reads sshd_config.d in name order, so
# the login policy lives in 00-dockerhosting-auth.conf, ahead of cloud-init's
# 50-cloud-init.conf and everything else. The fake sshd's -T applies the same
# rule, so these tests see what a real sshd would.

_effective() { # KEY — value of KEY in the effective global config
    "$MOCK_BIN/sshd" -T -f "$SSHD_CONFIG" | awk -v k="$1" '$1 == k { print $2; exit }'
}

_cloud_init_allows_passwords() {
    printf 'PasswordAuthentication yes\n' > "$SSHD_CONFIG_D/50-cloud-init.conf"
}

_run_mfa() {
    local s="$BATS_TEST_TMPDIR/mfa-patched.sh"
    sed -e "s|/etc/ssh/sshd_config\.d|$SSHD_CONFIG_D|g" -e "s|/etc/pam\.d/sshd|$PAM_SSHD|g" \
        "$SCRIPTS_DIR/setup-ssh-mfa.sh" > "$s"
    DH_MFA=yes bash "$s" "$@"
}

@test "harden-ssh: the login policy sits in a drop-in that sorts before every other" {
    bash "$HARDEN_SCRIPT" --force
    [ "$(ls "$SSHD_CONFIG_D" | head -n 1)" = "00-dockerhosting-auth.conf" ]
    grep -qx "PermitRootLogin no" "$AUTH_CONF"
    grep -qx "PasswordAuthentication no" "$AUTH_CONF"
    grep -qx "PermitEmptyPasswords no" "$AUTH_CONF"
    grep -qx "KbdInteractiveAuthentication no" "$AUTH_CONF"
}

@test "harden-ssh: an earlier drop-in that enables passwords no longer wins" {
    _cloud_init_allows_passwords
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 0 ]
    [ "$(_effective passwordauthentication)" = no ]
    [ "$(_effective permitrootlogin)" = no ]
    [ "$(_effective permitemptypasswords)" = no ]
    [ "$(_effective kbdinteractiveauthentication)" = no ]
}

@test "harden-ssh: an already-hardened host gets the login policy on the next run" {
    _old_hardening_conf
    _cloud_init_allows_passwords
    [ "$(_effective passwordauthentication)" = yes ]
    local log="$BATS_TEST_TMPDIR/systemctl.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(_effective passwordauthentication)" = no ]
    grep -q "reload sshd" "$log"
}

@test "harden-ssh: a second run changes nothing and does not reload sshd (login policy included)" {
    _cloud_init_allows_passwords
    bash "$HARDEN_SCRIPT" --force
    bash "$HARDEN_SCRIPT"
    cp -R "$SSHD_CONFIG_D" "$BATS_TEST_TMPDIR/before.d"
    local log="$BATS_TEST_TMPDIR/systemctl3.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -s "$log" ]
    diff -r "$BATS_TEST_TMPDIR/before.d" "$SSHD_CONFIG_D"
}

@test "harden-ssh: a setting before the Include wins, so the run reverts, does not reload and exits 1" {
    printf 'PasswordAuthentication yes\nInclude %s/*.conf\n' "$SSHD_CONFIG_D" > "$SSHD_CONFIG"
    local log="$BATS_TEST_TMPDIR/systemctl.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 1 ]
    [[ "$output" == *"passwordauthentication"* ]] || return 1
    [[ "$output" == *"$SSHD_CONFIG"* ]] || return 1
    [[ "$output" == *"grep"* ]] || return 1
    [ ! -f "$AUTH_CONF" ]
    [ ! -f "$CRYPTO_CONF" ]
    [ ! -f "$HARDENED_CONF" ]
    [ ! -s "$log" ]
}

@test "harden-ssh: a wrong effective policy on an already-hardened host restores every file it wrote" {
    _old_hardening_conf
    cp "$HARDENED_CONF" "$BATS_TEST_TMPDIR/before.conf"
    printf 'PermitRootLogin yes\nInclude %s/*.conf\n' "$SSHD_CONFIG_D" > "$SSHD_CONFIG"
    local log="$BATS_TEST_TMPDIR/systemctl.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"permitrootlogin"* ]] || return 1
    [ ! -f "$AUTH_CONF" ]
    [ ! -f "$CRYPTO_CONF" ]
    cmp -s "$BATS_TEST_TMPDIR/before.conf" "$HARDENED_CONF"
    [ ! -s "$log" ]
}

@test "harden-ssh: --force restores the previous 99-hardening.conf when the run fails" {
    printf '# operator edit\nMaxAuthTries 2\n' > "$HARDENED_CONF"
    cp "$HARDENED_CONF" "$BATS_TEST_TMPDIR/before.conf"
    create_mock_with_body "sshd" 'exit 1'
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 1 ]
    cmp -s "$BATS_TEST_TMPDIR/before.conf" "$HARDENED_CONF"
    [ ! -f "$AUTH_CONF" ]
}

@test "harden-ssh: an unchanged login policy that is still overridden fails the run" {
    bash "$HARDEN_SCRIPT" --force
    printf 'PasswordAuthentication yes\nInclude %s/*.conf\n' "$SSHD_CONFIG_D" > "$SSHD_CONFIG"
    cp "$AUTH_CONF" "$BATS_TEST_TMPDIR/auth-before.conf"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 1 ]
    cmp -s "$BATS_TEST_TMPDIR/auth-before.conf" "$AUTH_CONF"
}

@test "harden-ssh: the Match User advice names its own file, which sorts after 99-hardening.conf" {
    run bash "$HARDEN_SCRIPT" --force
    [[ "$output" == *"99-password-users.conf"* ]] || return 1
    [[ "$output" != *"add to $HARDENED_CONF"* ]] || return 1
}

# ── login policy and the TOTP drop-in, in either order ────────────────────────

@test "mfa: harden then MFA — the kbd-interactive line leaves the 00 file and MFA works" {
    bash "$HARDEN_SCRIPT" --force
    grep -qx "KbdInteractiveAuthentication no" "$AUTH_CONF"
    run _run_mfa
    [ "$status" -eq 0 ]
    ! grep -q "^KbdInteractiveAuthentication" "$AUTH_CONF"
    grep -qx "PasswordAuthentication no" "$AUTH_CONF"
    [ "$(_effective kbdinteractiveauthentication)" = yes ]
    [ "$(_effective authenticationmethods)" = publickey,keyboard-interactive ]
    [ "$(_effective passwordauthentication)" = no ]
}

@test "mfa: MFA then harden — the 00 file is written without the kbd-interactive line" {
    run _run_mfa
    [ "$status" -eq 0 ]
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 0 ]
    ! grep -q "^KbdInteractiveAuthentication" "$AUTH_CONF"
    [ "$(_effective kbdinteractiveauthentication)" = yes ]
    [ "$(_effective authenticationmethods)" = publickey,keyboard-interactive ]
    [ "$(_effective passwordauthentication)" = no ]
}

@test "mfa: harden, MFA, harden again (already hardened) — MFA still works and nothing reloads" {
    bash "$HARDEN_SCRIPT" --force
    _run_mfa
    local log="$BATS_TEST_TMPDIR/systemctl.log"
    create_call_log_mock "systemctl" "$log"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -s "$log" ]
    [ "$(_effective kbdinteractiveauthentication)" = yes ]
    [ "$(_effective authenticationmethods)" = publickey,keyboard-interactive ]
}

@test "mfa: removing the MFA drop-in and running harden again turns kbd-interactive back off" {
    bash "$HARDEN_SCRIPT" --force
    _run_mfa
    rm "$MFA_CONF"
    run bash "$HARDEN_SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx "KbdInteractiveAuthentication no" "$AUTH_CONF"
    [ "$(_effective kbdinteractiveauthentication)" = no ]
}

@test "mfa: a failed 'sshd -t' puts the kbd-interactive line back in the 00 file" {
    bash "$HARDEN_SCRIPT" --force
    cp "$AUTH_CONF" "$BATS_TEST_TMPDIR/auth-before.conf"
    SSHD_MOCK_T_STATUS=1 run _run_mfa
    [ "$status" -eq 1 ]
    [ ! -f "$MFA_CONF" ]
    cmp -s "$BATS_TEST_TMPDIR/auth-before.conf" "$AUTH_CONF"
}

# ── the real sshd ─────────────────────────────────────────────────────────────

@test "harden-ssh: real sshd -T sees the login policy win over an earlier drop-in, and a Match drop-in still applies" {
    local sshd=/usr/sbin/sshd probe="$BATS_TEST_TMPDIR/probe"
    [ -x "$sshd" ] || skip "no $sshd"
    ssh-keygen -q -t ed25519 -N "" -f "$probe"
    printf 'HostKey %s\n' "$probe" > "$probe.conf"
    "$sshd" -t -f "$probe.conf" 2> /dev/null || skip "$sshd cannot validate a config here"
    # The real tools, not the mocks: the real sshd must accept the algorithms written.
    rm "$MOCK_BIN/sshd" "$MOCK_BIN/ssh"
    _cloud_init_allows_passwords
    printf 'KbdInteractiveAuthentication yes\n' >> "$SSHD_CONFIG_D/50-cloud-init.conf"
    run bash "$HARDEN_SCRIPT" --force
    [ "$status" -eq 0 ]
    local eff
    eff="$("$sshd" -T -f "$SSHD_CONFIG")"
    grep -qx "passwordauthentication no" <<< "$eff"
    grep -qx "permitrootlogin no" <<< "$eff"
    grep -qx "permitemptypasswords no" <<< "$eff"
    grep -qx "kbdinteractiveauthentication no" <<< "$eff"
    # The advice: a Match block in its own later file re-allows one user and nothing else.
    printf 'Match User deploy\n    PasswordAuthentication yes\n' > "$SSHD_CONFIG_D/99-password-users.conf"
    "$sshd" -T -f "$SSHD_CONFIG" -C user=deploy,host=h,addr=192.0.2.1 | grep -qx "passwordauthentication yes"
    "$sshd" -T -f "$SSHD_CONFIG" -C user=other,host=h,addr=192.0.2.1 | grep -qx "passwordauthentication no"
    "$sshd" -T -f "$SSHD_CONFIG" | grep -qx "passwordauthentication no"
}
