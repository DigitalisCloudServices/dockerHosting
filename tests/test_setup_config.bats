#!/usr/bin/env bats
# Tests for setup.sh --config / --non-interactive / --observability-key-file.
# setup.sh is sourced in a child bash (sourcing skips auto-elevation and main),
# so the option, config and preflight functions run without root.

load 'helpers/common'

setup() {
    setup_mocks
    T="$BATS_TEST_TMPDIR"
    CFG="$T/dh.env"
    # Clear anything the caller's environment might hold
    local v
    for v in $(compgen -e | grep -E '^(DH_|HOST_)' || true); do
        unset "$v"
    done
    export DH_HOSTNAME=runner-03.example.com
    # Hermetic package state: GitHub's Ubuntu runners ship nginx, which makes
    # the non-interactive preflight (rightly) demand DH_TRAEFIK_MIGRATE_NGINX.
    create_mock_with_body "dpkg" 'exit 1'
}

# _status_is N / _status_not N — assert $status, printing $output on failure
_status_is() {
    [ "$status" -eq "$1" ] || {
        echo "expected status $1, got $status; output:"
        echo "$output"
        return 1
    }
}
_status_not() {
    [ "$status" -ne "$1" ] || {
        echo "expected status other than $1; output:"
        echo "$output"
        return 1
    }
}

teardown() {
    teardown_mocks
}

# _drive SNIPPET [ARGS...] — source setup.sh in a fresh bash and run SNIPPET
# (ARGS are "$@" inside it). stdin is closed.
_drive() {
    local snippet="$1"
    shift
    bash -c "source \"$REPO_ROOT/setup.sh\"; $snippet" _ "$@" < /dev/null
}

# _with_timeout SECS CMD... — GNU timeout where present (CI), else perl alarm
_with_timeout() {
    local secs="$1"
    shift
    if command -v timeout > /dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        perl -e 'alarm shift; exec @ARGV or die' "$secs" "$@"
    fi
}

# Builds a fake dockerHosting checkout whose step scripts only log their call
_fake_checkout() {
    FAKE="$T/checkout"
    STEP_LOG="$T/steps.log"
    mkdir -p "$FAKE/scripts"
    local s
    for s in migrate-fstab-to-uuid install-packages install-docker install-traefik \
        configure-firewall install-observability harden-kernel setup-ntp setup-audit \
        setup-auto-updates harden-docker setup-apparmor setup-pam-policy setup-aide \
        harden-shared-memory setup-fail2ban-enhanced setup-email harden-bootloader \
        harden-usb harden-ssh setup-ssh-mfa setup-logrotate setup-security-events; do
        printf '#!/bin/bash\necho "%s $*" >> "%s"\n' "$s" "$STEP_LOG" > "$FAKE/scripts/$s.sh"
    done
    # run_full_setup ends by creating /opt/apps and /var/log/docker-sites
    create_mock_with_body "mkdir" 'case "$*" in *"/opt/apps"* | *"/var/log/docker-sites"*) exit 0 ;; esac
exec /bin/mkdir "$@"'
}

# ── config file parsing ──────────────────────────────────────────────────────

@test "config: hostile values are never executed and are passed literally" {
    cat > "$CFG" << EOF
DH_SKIP=\$(touch $T/pwned1)
DH_FORCE=\`touch $T/pwned2\`
DH_FOO=x; rm -rf $T/keep; touch $T/pwned3
DH_BAR="\$(touch $T/pwned4)"
DH_BAZ=a=b=\${HOME}
EOF
    mkdir "$T/keep"
    run _drive 'dh_configure --config="$1"; printf "%s\n" "$DH_SKIP" "$SKIP_STEPS" "$DH_FORCE" "$FORCE_STEPS" "$DH_FOO" "$DH_BAR" "$DH_BAZ"; bash -c "printf %s\\\\n \"\$DH_FOO\""' "$CFG"
    _status_is 0
    [ "${lines[0]}" = "\$(touch $T/pwned1)" ]
    [ "${lines[1]}" = "\$(touch $T/pwned1)" ]
    [ "${lines[2]}" = "\`touch $T/pwned2\`" ]
    [ "${lines[3]}" = "\`touch $T/pwned2\`" ]
    [ "${lines[4]}" = "x; rm -rf $T/keep; touch $T/pwned3" ]
    [ "${lines[5]}" = "\$(touch $T/pwned4)" ]
    [ "${lines[6]}" = 'a=b=${HOME}' ]
    # exported to child processes, still literal
    [ "${lines[7]}" = "x; rm -rf $T/keep; touch $T/pwned3" ]
    [ ! -e "$T/pwned1" ] && [ ! -e "$T/pwned2" ] && [ ! -e "$T/pwned3" ] && [ ! -e "$T/pwned4" ]
    [ -d "$T/keep" ]
}

@test "config: hostile step lists stay inert through a whole run" {
    _fake_checkout
    cat > "$CFG" << EOF
DH_SKIP=\$(touch $T/pwned1),ssh
DH_FORCE=\`touch $T/pwned2\`;docker
EOF
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\"; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    [ ! -e "$T/pwned1" ] && [ ! -e "$T/pwned2" ]
    grep -q '^install-docker $' "$STEP_LOG"
    ! grep -q '^harden-ssh' "$STEP_LOG"
}

@test "config: non-DH lines, comments and other tools' keys are ignored" {
    cat > "$CFG" << 'EOF'
# DH_COMMENTED=1
PATH=/nonexistent
RUNNER_TOKEN=abc
export DH_EXPORTED=1
 DH_INDENTED=1
dh_lower=1
DH_lower=1
HOST_runner_03_PATH=/nonexistent
DH_OK=1

DH_QUOTED='single quoted'
DH_DQUOTED="double quoted"
DH_HALF="not stripped
DH_CRLF=crlf
EOF
    printf 'DH_CRLF=crlf\r\n' >> "$CFG"
    run _drive 'dh_configure --config="$1"; printf "%s|" "${DH_COMMENTED-unset}" "$PATH" "${RUNNER_TOKEN-unset}" "${DH_EXPORTED-unset}" "${DH_INDENTED-unset}" "${dh_lower-unset}" "${DH_lower-unset}" "$DH_OK" "$DH_QUOTED" "$DH_DQUOTED" "$DH_HALF" "$DH_CRLF"' "$CFG"
    _status_is 0
    [[ "$output" == "unset|"*"|unset|unset|unset|unset|unset|1|single quoted|double quoted|\"not stripped|crlf|" ]]
    [[ "$output" != *"/nonexistent"* ]]
}

@test "config: secrets in the file are ignored with a warning that omits the value" {
    cat > "$CFG" << 'EOF'
DH_OBSERVABILITY_KEY=topsecret-key
DH_SMTP_PASSWORD=topsecret-pw
DH_HOSTNAME=elsewhere
EOF
    run _drive 'dh_configure --config="$1"; printf "[%s|%s|%s]\n" "${DH_OBSERVABILITY_KEY-unset}" "${DH_SMTP_PASSWORD-unset}" "$DH_HOSTNAME"' "$CFG"
    _status_is 0
    [[ "$output" == *"[unset|unset|runner-03.example.com]"* ]]
    [[ "$output" == *"Ignoring DH_OBSERVABILITY_KEY"* ]]
    [[ "$output" != *"topsecret"* ]]
}

@test "config: environment beats the file (fleet and per-host keys)" {
    cat > "$CFG" << 'EOF'
DH_SKIP=from-file
HOST_runner_03_DH_SKIP=from-host-line
DH_USB=yes
EOF
    DH_SKIP=from-env run _drive 'dh_configure --config="$1"; echo "$DH_SKIP|$SKIP_STEPS|$DH_USB"' "$CFG"
    _status_is 0
    [ "${lines[${#lines[@]}-1]}" = "from-env|from-env|yes" ]
}

@test "config: HOST_<host>_ line beats the fleet line, other hosts' lines are ignored" {
    cat > "$CFG" << 'EOF'
HOST_runner_03_DH_SSH_HARDEN=no
DH_SSH_HARDEN=yes
HOST_runner_04_DH_USB=yes
HOST_runner_DH_MFA=yes
DH_SKIP=usb
EOF
    run _drive 'dh_configure --config="$1"; echo "$DH_SSH_HARDEN|${DH_USB-unset}|${DH_MFA-unset}|$DH_SKIP"' "$CFG"
    _status_is 0
    [ "${lines[${#lines[@]}-1]}" = "no|unset|unset|usb" ]
}

@test "config: host tag is lowercased short hostname with non-alphanumerics as _" {
    run _drive 'DH_HOSTNAME=Build-Box.07.example.com dh_host_tag'
    [ "$output" = "build_box" ]
    run _drive 'DH_HOSTNAME=GPU-Runner_2 dh_host_tag'
    [ "$output" = "gpu_runner_2" ]
}

@test "config: CLI flags beat mapped config keys; keys apply when no flag" {
    cat > "$CFG" << 'EOF'
DH_SKIP=usb,mfa
DH_FORCE=docker
DH_USERNS_REMAP=yes
DH_OBSERVABILITY=opentelemetry
DH_OBSERVABILITY_ENDPOINT=https://otlp.example.com
EOF
    run _drive 'dh_configure --config="$1" --skip=ssh --force=traefik --userns-remap=no --observability=newrelic --observability-endpoint=https://cli.example.com; echo "$SKIP_STEPS|$FORCE_STEPS|$USERNS_REMAP_ARG|$OBS_PROVIDER|$OBS_ENDPOINT"' "$CFG"
    _status_is 0
    [ "${lines[${#lines[@]}-1]}" = "ssh|traefik|--userns-remap=no|newrelic|https://cli.example.com" ]

    run _drive 'dh_configure --config="$1"; echo "$SKIP_STEPS|$FORCE_STEPS|$FORCE_ALL|$USERNS_REMAP_ARG|$OBS_PROVIDER|$OBS_ENDPOINT"' "$CFG"
    _status_is 0
    [ "${lines[${#lines[@]}-1]}" = "usb,mfa|docker|false|--userns-remap=yes|opentelemetry|https://otlp.example.com" ]

    run _drive 'dh_configure --force --config="$1"; echo "$FORCE_ALL|$FORCE_STEPS"' "$CFG"
    [ "${lines[${#lines[@]}-1]}" = "true|" ]
    run _drive 'DH_FORCE=all dh_configure; echo "$FORCE_ALL"'
    [ "${lines[${#lines[@]}-1]}" = "true" ]
}

@test "config: invalid yes/no answer is rejected up front" {
    printf 'DH_USB=maybe\n' > "$CFG"
    run _drive 'dh_configure --config="$1"' "$CFG"
    _status_not 0
    [[ "$output" == *"DH_USB must be one of: yes no"* ]]
}

@test "config: missing config file is an error" {
    run _drive 'dh_configure --config="$1"' "$T/nope.env"
    _status_not 0
    [[ "$output" == *"--config file not found"* ]]
}

# ── --non-interactive ────────────────────────────────────────────────────────

@test "non-interactive: missing DH_SSH_HARDEN fails early, naming the key" {
    printf 'DH_SKIP=bootloader\n' > "$CFG"
    run _with_timeout 20 bash -c "source \"$REPO_ROOT/setup.sh\"; dh_configure --non-interactive --config=\"$CFG\"; dh_preflight; echo REACHED" < /dev/null
    _status_is 1
    [[ "$output" == *"DH_SSH_HARDEN"* ]]
    [[ "$output" != *"REACHED"* ]]
}

@test "non-interactive: DH_NONINTERACTIVE=1 in the config file works like the flag" {
    printf 'DH_NONINTERACTIVE=1\n' > "$CFG"
    run _drive 'dh_configure --config="$1"; dh_preflight; echo REACHED' "$CFG"
    _status_is 1
    [[ "$output" == *"DH_SSH_HARDEN"* ]]
    run _drive 'DH_SKIP=ssh dh_configure --config="$1"; dh_preflight; echo "REACHED $DH_NONINTERACTIVE $DEBIAN_FRONTEND"' "$CFG"
    _status_is 0
    [[ "$output" == *"REACHED 1 noninteractive"* ]]
}

@test "non-interactive: nginx installed and no DH_TRAEFIK_MIGRATE_NGINX fails early" {
    create_mock_with_body "dpkg" 'echo "ii  nginx  1.24.0-2  all  small, powerful web server"'
    printf 'DH_SSH_HARDEN=no\n' > "$CFG"
    run _drive 'dh_configure --non-interactive --config="$1"; dh_preflight; echo REACHED' "$CFG"
    _status_is 1
    [[ "$output" == *"DH_TRAEFIK_MIGRATE_NGINX"* ]]
    [[ "$output" != *"REACHED"* ]]
    # answered, or the traefik step skipped: no failure
    printf 'DH_SSH_HARDEN=no\nDH_TRAEFIK_MIGRATE_NGINX=2\n' > "$CFG"
    run _drive 'dh_configure --non-interactive --config="$1"; dh_preflight; echo REACHED' "$CFG"
    _status_is 0
    [[ "$output" == *"REACHED"* ]]
    printf 'DH_SSH_HARDEN=no\nDH_SKIP=traefik\n' > "$CFG"
    run _drive 'dh_configure --non-interactive --config="$1"; dh_preflight; echo REACHED' "$CFG"
    _status_is 0
}

@test "non-interactive: DH_BOOTLOADER=yes and incomplete DH_EMAIL=yes fail early" {
    printf 'DH_SSH_HARDEN=no\nDH_BOOTLOADER=yes\n' > "$CFG"
    run _drive 'dh_configure --non-interactive --config="$1"; dh_preflight' "$CFG"
    _status_is 1
    [[ "$output" == *"DH_BOOTLOADER=yes"* ]]

    printf 'DH_SSH_HARDEN=no\nDH_EMAIL=yes\nDH_EMAIL_TO=ops@example.com\n' > "$CFG"
    run _drive 'dh_configure --non-interactive --config="$1"; dh_preflight' "$CFG"
    _status_is 1
    [[ "$output" == *"DH_SMTP_HOST"* ]]
    [[ "$output" == *"DH_SMTP_PASSWORD_FILE"* ]]
}

@test "non-interactive: full run with stdin closed never prompts and uses safe defaults" {
    _fake_checkout
    printf 'DH_SSH_HARDEN=no\nDH_USERNS_REMAP=no\n' > "$CFG"
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\"; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    grep -q '^install-docker' "$STEP_LOG"
    grep -q '^harden-docker --userns-remap=no' "$STEP_LOG"
    grep -qxF "setup-logrotate docker-system /var/lib/docker/containers root" "$STEP_LOG"
    # opt-in steps default to skip; ssh hardening answered "no"
    ! grep -qE '^(setup-email|harden-bootloader|harden-usb|setup-ssh-mfa|harden-ssh|install-observability|setup-security-events)' "$STEP_LOG"
    [[ "$output" == *"DH_USB not set, using default 'no'"* ]]
}

@test "non-interactive: complete email keys run setup-email; yes answers run their steps" {
    _fake_checkout
    cat > "$CFG" << 'EOF'
DH_SSH_HARDEN=no
DH_USB=yes
DH_MFA=yes
DH_EMAIL_TO=ops@example.com
DH_SMTP_HOST=pmg.example.internal
DH_SMTP_AUTH=off
EOF
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\"; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    grep -q '^setup-email' "$STEP_LOG"
    grep -q '^harden-usb' "$STEP_LOG"
    grep -q '^setup-ssh-mfa' "$STEP_LOG"
    ! grep -q '^harden-bootloader' "$STEP_LOG"
}

@test "interactive: with no key set the question is still asked on stdin" {
    run bash -c "source \"$REPO_ROOT/setup.sh\"; dh_confirm DH_USB 'Q? (y/N) ' no no && echo YES || echo NO" <<< "y"
    [[ "$output" == *"YES"* ]]
    run bash -c "source \"$REPO_ROOT/setup.sh\"; dh_confirm DH_USB 'Q? (y/N) ' no no && echo YES || echo NO" <<< "n"
    [[ "$output" == *"NO"* ]]
    run bash -c "source \"$REPO_ROOT/setup.sh\"; DH_USB=yes; dh_confirm DH_USB 'Q? (y/N) ' no no && echo YES || echo NO" < /dev/null
    [[ "$output" == *"YES"* ]]
}

# ── --observability-key-file ─────────────────────────────────────────────────

@test "key file: 0600 file owned by the running user is read, key never printed" {
    printf 'NRAK-SECRET-123\nsecond line ignored\n' > "$T/nr.key"
    chmod 600 "$T/nr.key"
    run _drive 'dh_configure --observability=newrelic --observability-key-file="$1"; dh_preflight; [ "$OBS_KEY" = NRAK-SECRET-123 ] && echo KEY-OK' "$T/nr.key"
    _status_is 0
    [[ "$output" == *"KEY-OK"* ]]
    [[ "$output" != *"NRAK-SECRET"* ]]
}

@test "key file: group/world readable file is refused" {
    printf 'NRAK-SECRET-123\n' > "$T/nr.key"
    chmod 644 "$T/nr.key"
    run _drive 'dh_configure --observability=newrelic --observability-key-file="$1"; dh_preflight; echo REACHED' "$T/nr.key"
    _status_is 1
    [[ "$output" == *"Refusing observability key file"* ]]
    [[ "$output" != *"REACHED"* ]]
    [[ "$output" != *"NRAK-SECRET"* ]]
    chmod 640 "$T/nr.key"
    run _drive 'dh_configure --observability=newrelic --observability-key-file="$1"; dh_preflight' "$T/nr.key"
    _status_is 1
}

@test "key file: file not owned by the running user (root) is refused" {
    printf 'k\n' > "$T/nr.key"
    chmod 600 "$T/nr.key"
    # Pretend stat reports another owner
    create_mock_with_body "stat" 'echo "4242 600"'
    run _drive 'dh_configure --observability=newrelic --observability-key-file="$1"; dh_preflight' "$T/nr.key"
    _status_is 1
    [[ "$output" == *"must be owned by root"* ]]
}

@test "key file: DH_OBSERVABILITY_KEY_FILE from config; key and key-file together refused" {
    printf 'NRAK-SECRET-123\n' > "$T/nr.key"
    chmod 600 "$T/nr.key"
    printf 'DH_OBSERVABILITY=newrelic\nDH_OBSERVABILITY_KEY_FILE=%s\n' "$T/nr.key" > "$CFG"
    run _drive 'dh_configure --config="$1"; dh_preflight; [ "$OBS_KEY" = NRAK-SECRET-123 ] && echo KEY-OK' "$CFG"
    [[ "$output" == *"KEY-OK"* ]]
    run _drive 'dh_configure --observability-key=x --observability-key-file="$1"' "$T/nr.key"
    _status_is 1
    [[ "$output" == *"not both"* ]]
}

# ── key handed to install-observability.sh ───────────────────────────────────

# _fake_obs_installer — after _fake_checkout: install-observability.sh logs its
# arguments, copies the key file it was given to $T/seen.key and records that
# file's mode, so a test can check what reached it and how.
_fake_obs_installer() {
    cat > "$FAKE/scripts/install-observability.sh" << EOF2
#!/bin/bash
echo "install-observability \$*" >> "$STEP_LOG"
for a in "\$@"; do
    case "\$a" in --observability-key-file=*) f="\${a#*=}" ;; esac
done
echo "\$f" > "$T/seen.path"
cp "\$f" "$T/seen.key"
{ stat -c '%a' "\$f" 2> /dev/null || stat -f '%Lp' "\$f"; } > "$T/seen.mode"
EOF2
}

@test "observability: setup.sh passes --observability-key-file's path, not the key" {
    _fake_checkout
    _fake_obs_installer
    printf 'NRAK-SECRET-123\n' > "$T/nr.key"
    chmod 600 "$T/nr.key"
    printf 'DH_SSH_HARDEN=no\nDH_USERNS_REMAP=no\n' > "$CFG"
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\" --observability=newrelic --observability-key-file=\"$T/nr.key\"; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    grep -qxF "install-observability --provider=newrelic --observability-key-file=$T/nr.key" "$STEP_LOG"
    ! grep -q 'NRAK-SECRET' "$STEP_LOG"
    [[ "$output" != *"NRAK-SECRET"* ]]
}

@test "observability: a --observability-key= key goes to install-observability.sh in a private temp file, then is removed" {
    _fake_checkout
    _fake_obs_installer
    printf 'DH_SSH_HARDEN=no\nDH_USERNS_REMAP=no\n' > "$CFG"
    mkdir -p "$T/tmp"
    run _with_timeout 30 bash -c "export TMPDIR=\"$T/tmp\"; source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\" --observability=newrelic --observability-key=NRAK-SECRET-123; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    [[ "$output" == *"ps shows it"* ]]
    grep -q '^install-observability --provider=newrelic --observability-key-file=' "$STEP_LOG"
    ! grep -q 'NRAK-SECRET' "$STEP_LOG"
    [ "$(cat "$T/seen.key")" = NRAK-SECRET-123 ]
    [ "$(cat "$T/seen.mode")" = 600 ]
    [[ "$(cat "$T/seen.path")" == "$T/tmp/"* ]]
    # Removed once the installer returned
    [ ! -e "$(cat "$T/seen.path")" ]
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "observability: the temp key file is removed when the installer fails" {
    _fake_checkout
    _fake_obs_installer
    echo 'exit 3' >> "$FAKE/scripts/install-observability.sh"
    printf 'DH_SSH_HARDEN=no\nDH_USERNS_REMAP=no\n' > "$CFG"
    mkdir -p "$T/tmp"
    run _with_timeout 30 bash -c "export TMPDIR=\"$T/tmp\"; source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\" --observability=newrelic --observability-key=NRAK-SECRET-123; dh_preflight; run_full_setup" < /dev/null
    _status_not 0
    [ -s "$T/seen.key" ]
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "observability: a key with a line break is refused before any step runs" {
    run _drive 'dh_configure --observability=newrelic --observability-key="$1"; dh_preflight; echo REACHED' $'NRAK\nmore'
    _status_is 1
    [[ "$output" == *"single line"* ]]
    [[ "$output" != *"REACHED"* ]]
}

# ── host security events ─────────────────────────────────────────────────────

@test "security events: both keys set run setup-security-events.sh with the key file's path" {
    _fake_checkout
    printf 'DH_SSH_HARDEN=no\nDH_USERNS_REMAP=no\nDH_SECURITY_EVENTS_ENDPOINT=https://otlp.example.com:4317\nDH_SECURITY_EVENTS_KEY_FILE=/root/otlp.key\nDH_SECURITY_EVENTS_PROTOCOL=grpc\n' > "$CFG"
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\"; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    grep -qxF 'setup-security-events --endpoint=https://otlp.example.com:4317 --key-file=/root/otlp.key --protocol=grpc' "$STEP_LOG"
    : > "$STEP_LOG"
    run _with_timeout 30 bash -c "source \"$REPO_ROOT/setup.sh\"; DOCKERHOSTING_DIR=\"$FAKE\"; dh_configure --non-interactive --config=\"$CFG\" --skip=security-events; dh_preflight; run_full_setup" < /dev/null
    _status_is 0
    [ "$(grep -c '^setup-security-events' "$STEP_LOG")" -eq 0 ]
}

@test "security events: an endpoint without a key file, or the reverse, stops before any step runs" {
    local line
    for line in DH_SECURITY_EVENTS_ENDPOINT=https://otlp.example.com DH_SECURITY_EVENTS_KEY_FILE=/root/otlp.key; do
        echo "$line" > "$CFG"
        run _drive 'dh_configure --config="$1"; dh_preflight; echo REACHED' "$CFG"
        _status_is 1
        [[ "$output" == *"need both DH_SECURITY_EVENTS_ENDPOINT and DH_SECURITY_EVENTS_KEY_FILE"* ]]
        [[ "$output" != *REACHED* ]]
    done
}
