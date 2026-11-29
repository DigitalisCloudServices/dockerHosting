#!/usr/bin/env bats
# Tests for scripts/setup-email.sh: unattended DH_* configuration, auth-less
# relays, validation, and the unchanged interactive path.

load 'helpers/common'

setup() {
    setup_mocks
    T="$BATS_TEST_TMPDIR"
    MSMTPRC="$T/msmtprc"
    APT_LOG="$T/apt.log"
    MAIL_LOG="$T/mail.log"

    create_call_log_mock "apt-get" "$APT_LOG"
    create_call_log_mock "mail" "$MAIL_LOG"
    create_mock "chown"

    # Patched copy: system paths moved under $T, no auto-elevation.
    EMAIL_SCRIPT="$T/setup-email-patched.sh"
    sed \
        -e "s|/etc/msmtprc|$MSMTPRC|g" \
        -e "s|/etc/aliases|$T/aliases|g" \
        -e "s|/var/log/msmtp.log|$T/msmtp.log|g" \
        -e "s|/etc/logrotate.d/msmtp|$T/logrotate-msmtp|g" \
        -e "s|/usr/sbin/sendmail|$T/sbin-sendmail|g" \
        -e "s|/usr/bin/sendmail|$T/bin-sendmail|g" \
        -e 's/if \[ "$EUID" -ne 0 \]/if false/' \
        "$SCRIPTS_DIR/setup-email.sh" > "$EMAIL_SCRIPT"
    chmod +x "$EMAIL_SCRIPT"

    # Start from a clean slate whatever the caller's environment holds
    unset DH_NONINTERACTIVE DH_EMAIL_TO DH_EMAIL_FROM DH_SMTP_HOST DH_SMTP_PORT \
        DH_SMTP_AUTH DH_SMTP_USER DH_SMTP_PASSWORD_FILE DH_SMTP_TLS
}

teardown() {
    teardown_mocks
}

# Environment for an auth-less relay on port 25 without TLS
_relay_env() {
    export DH_NONINTERACTIVE=1 DH_EMAIL_TO=ops@example.com DH_SMTP_HOST=10.20.0.5 \
        DH_SMTP_PORT=25 DH_SMTP_AUTH=off DH_SMTP_TLS=off DH_EMAIL_FROM=runner@example.com
}

@test "setup-email: auth off writes auth/tls off and no credentials" {
    _relay_env
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -eq 0 ]
    assert_file_contains "$MSMTPRC" "auth           off"
    assert_file_contains "$MSMTPRC" "tls            off"
    assert_file_contains "$MSMTPRC" "tls_starttls   off"
    assert_file_contains "$MSMTPRC" "host           10.20.0.5"
    assert_file_contains "$MSMTPRC" "port           25"
    assert_file_contains "$MSMTPRC" "from           runner@example.com"
    refute_file_contains "$MSMTPRC" "user "
    refute_file_contains "$MSMTPRC" "password"
    refute_file_contains "$MSMTPRC" "auth           on"
    [ "$(file_mode "$MSMTPRC")" = "600" ]
    assert_file_contains "$T/aliases" "root: ops@example.com"
}

@test "setup-email: auth on reads the password from a 0600 file and never prints it" {
    printf 's3cr3t-pw\n' > "$T/smtp.pw"
    chmod 600 "$T/smtp.pw"
    export DH_NONINTERACTIVE=1 DH_EMAIL_TO=ops@example.com DH_SMTP_HOST=smtp.example.com \
        DH_SMTP_USER=relay@example.com DH_SMTP_PASSWORD_FILE="$T/smtp.pw"
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -eq 0 ]
    assert_file_contains "$MSMTPRC" "auth           on"
    assert_file_contains "$MSMTPRC" "tls            on"
    assert_file_contains "$MSMTPRC" "port           587"
    assert_file_contains "$MSMTPRC" "user           relay@example.com"
    assert_file_contains "$MSMTPRC" "password       s3cr3t-pw"
    assert_file_contains "$MSMTPRC" "from           relay@example.com"
    [ "$(file_mode "$MSMTPRC")" = "600" ]
    [[ "$output" != *"s3cr3t-pw"* ]]
}

@test "setup-email: password file readable by group/other is refused" {
    printf 's3cr3t-pw\n' > "$T/smtp.pw"
    chmod 640 "$T/smtp.pw"
    export DH_NONINTERACTIVE=1 DH_EMAIL_TO=ops@example.com DH_SMTP_HOST=smtp.example.com \
        DH_SMTP_USER=relay@example.com DH_SMTP_PASSWORD_FILE="$T/smtp.pw"
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"Refusing DH_SMTP_PASSWORD_FILE"* ]]
    [ ! -e "$MSMTPRC" ]
}

@test "setup-email: incomplete set in non-interactive mode fails naming keys, writes nothing" {
    export DH_NONINTERACTIVE=1 DH_EMAIL_TO=ops@example.com
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"DH_SMTP_HOST"* ]]
    [[ "$output" == *"DH_SMTP_USER"* ]]
    [[ "$output" == *"DH_SMTP_PASSWORD_FILE"* ]]
    [ ! -e "$MSMTPRC" ]
    [ ! -e "$T/aliases" ]
    [ ! -e "$APT_LOG" ]
}

@test "setup-email: invalid port is rejected before anything is written" {
    _relay_env
    export DH_SMTP_PORT=70000
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid SMTP port"* ]]
    [ ! -e "$MSMTPRC" ]
    [ ! -e "$APT_LOG" ]
}

@test "setup-email: non-numeric port and bad host are rejected" {
    _relay_env
    DH_SMTP_PORT='25; touch pwned' run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    DH_SMTP_HOST='bad host!' run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid SMTP host"* ]]
    DH_EMAIL_TO='not-an-address' run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -ne 0 ]
    [ ! -e "$MSMTPRC" ]
}

@test "setup-email: interactive answers on stdin produce the same config as before" {
    run bash "$EMAIL_SCRIPT" <<< $'ops@example.com\nsmtp.example.com\n\nuser@example.com\npw123\n\n\n'
    [ "$status" -eq 0 ]
    assert_file_contains "$MSMTPRC" "auth           on"
    assert_file_contains "$MSMTPRC" "tls            on"
    assert_file_contains "$MSMTPRC" "tls_trust_file /etc/ssl/certs/ca-certificates.crt"
    assert_file_contains "$MSMTPRC" "host           smtp.example.com"
    assert_file_contains "$MSMTPRC" "port           587"
    assert_file_contains "$MSMTPRC" "from           user@example.com"
    assert_file_contains "$MSMTPRC" "user           user@example.com"
    assert_file_contains "$MSMTPRC" "password       pw123"
    assert_file_contains "$T/aliases" "root: ops@example.com"
    [ "$(file_mode "$MSMTPRC")" = "600" ]
}

@test "setup-email: existing config is kept without --force, rewritten with --force when changed" {
    _relay_env
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -eq 0 ]

    export DH_SMTP_PORT=2525
    run bash "$EMAIL_SCRIPT" < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"already configured"* ]]
    assert_file_contains "$MSMTPRC" "port           25"

    run bash "$EMAIL_SCRIPT" --force < /dev/null
    [ "$status" -eq 0 ]
    assert_file_contains "$MSMTPRC" "port           2525"

    rm -f "$APT_LOG"
    run bash "$EMAIL_SCRIPT" --force < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"unchanged"* ]]
    [ ! -e "$APT_LOG" ]
}
