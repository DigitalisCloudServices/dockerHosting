#!/usr/bin/env bats
# Tests for the host security events: the Lua filter
# (templates/observability/security-events.lua, run under LuaJIT, the Lua inside Fluent Bit)
# and scripts/setup-security-events.sh. test_security_events_e2e.bats runs the real image.

load 'helpers/common'

FILTER="$TEMPLATES_DIR/observability/security-events.lua"
RUNNER="$REPO_ROOT/tests/helpers/security_events_run.lua"
SSHD=/usr/lib/openssh/sshd-session

setup() {
    setup_mocks
    T="$BATS_TEST_TMPDIR"
    export OBS_ETC_DIR="$T/etc" OBS_OPT_DIR="$T/opt" JOURNAL_DIR="$T/journal" CA_FILE="$T/ca.crt"
    export TEMPLATE_DIR="$TEMPLATES_DIR"
    mkdir -p "$JOURNAL_DIR" "$T/repo/scripts" "$T/repo/lib"
    touch "$CA_FILE"
    export DOCKER_LOG="$T/docker.log" EGRESS_LOG="$T/egress.log"
    cat > "$MOCK_BIN/docker" << 'MOCK'
#!/bin/bash
echo "$*" >> "$DOCKER_LOG"
[[ "$1" == inspect ]] && echo "${CONTAINER_STATE:-running}"
exit 0
MOCK
    # Only the directories matter here; ownership needs root.
    cat > "$MOCK_BIN/install" << 'MOCK'
#!/bin/bash
for arg in "$@"; do [[ "$arg" == /* ]] && mkdir -p "$arg"; done
exit 0
MOCK
    cat > "$MOCK_BIN/getent" << 'MOCK'
#!/bin/bash
[[ "$2" == adm ]] && echo "adm:x:4:"
[[ "$2" == systemd-journal && -z "${NO_JOURNAL_GROUP:-}" ]] && echo "systemd-journal:x:999:"
exit 0
MOCK
    chmod +x "$MOCK_BIN/docker" "$MOCK_BIN/install" "$MOCK_BIN/getent"
    create_mock "sleep"
    create_mock_with_body "hostname" 'echo host.example.com'
    cp "$REPO_ROOT/lib/secret-file.sh" "$T/repo/lib/"
    printf '#!/bin/bash\necho "$*" >> "%s"\n' "$EGRESS_LOG" > "$T/repo/scripts/configure-observability-egress.sh"
    SCRIPT="$T/repo/scripts/setup-security-events.sh"
    sed -e 's/\[\[ "$EUID" -eq 0 \]\]/true/' "$SCRIPTS_DIR/setup-security-events.sh" > "$SCRIPT"
    KEY="$T/key"
    printf 'api-key: sEcReT$value\n' > "$KEY"
    chmod 600 "$KEY"
}

teardown() { teardown_mocks; }

# filter LINE...: the filter's output, one line per input line.
filter() {
    local lua
    lua="$(command -v luajit || command -v lua5.1 || command -v lua || true)"
    [ -n "$lua" ] || { echo "luajit (or lua) is required for the filter tests" >&2; return 1; }
    printf '%s\n' "$@" | "$lua" "$RUNNER" "$FILTER"
}

_mode() { stat -c '%a' "$1" 2> /dev/null || stat -f '%Lp' "$1"; }

# ── the filter ───────────────────────────────────────────────────────────────

@test "filter: an SSH login keeps who, how, from where and which key" {
    run filter "journal|sshd-session|$SSHD|0|Accepted publickey for deploy from 198.51.100.7 port 50022 ssh2: ED25519 SHA256:abc+/=" \
        "journal|sshd||0|Accepted password for root from 2001:db8::7 port 50022 ssh2"
    [ "${lines[0]}" = "2 0 auth.method=publickey client.address=198.51.100.7 event.name=ssh.login event.outcome=success message=ssh.login ssh.key_fingerprint=SHA256:abc+/= user.name=deploy" ]
    [ "${lines[1]}" = "2 0 auth.method=password client.address=2001:db8::7 event.name=ssh.login event.outcome=success message=ssh.login user.name=root" ]
}

@test "filter: a session says whether it is a shell or a key's forced command" {
    run filter "journal|sshd-session|$SSHD|0|Starting session: shell on pts/0 for deploy from 198.51.100.7 port 50022 id 0" \
        "journal|sshd-session|$SSHD|0|Starting session: forced-command (key-option) '/usr/bin/tool --token=abc' for root from 198.51.100.7 port 50022 id 0"
    [[ "${lines[0]}" == *"event.name=ssh.session"*"session.type=shell"*"user.name=deploy" ]]
    [[ "${lines[1]}" == *"event.name=ssh.session"*"session.type=forced-command"*"user.name=root" ]]
    [[ "$output" != *token* ]]
}

@test "filter: failed logins, without the name typed for an unknown account" {
    run filter "journal|sshd-session|$SSHD|0|Invalid user my-password from 203.0.113.9 port 4022" \
        "journal|sshd-session|$SSHD|0|Failed password for deploy from 203.0.113.9 port 4022 ssh2" \
        "journal|sshd-session|$SSHD|0|Connection closed by authenticating user root 203.0.113.9 port 4022 [preauth]" \
        "journal|sshd-session|$SSHD|0|Disconnected from authenticating user root 203.0.113.9 port 4022 [preauth]" \
        "journal|sshd-session|$SSHD|0|Failed password for invalid user my-password from 203.0.113.9 port 4022 ssh2" \
        "journal|sshd-session|$SSHD|0|Connection closed by invalid user my-password 203.0.113.9 port 4022 [preauth]"
    [ "${lines[0]}" = "2 0 client.address=203.0.113.9 event.name=ssh.login_failed event.outcome=failure event.reason=unknown_account message=ssh.login_failed" ]
    [[ "${lines[1]}" == *"auth.method=password"*"event.reason=rejected"*"user.name=deploy" ]]
    [[ "${lines[2]}" == *"event.reason=left_before_login"*"user.name=root" ]]
    [[ "${lines[3]}" == *"event.reason=left_before_login"*"user.name=root" ]]
    [ "${lines[4]}" = DROPPED ]
    [ "${lines[5]}" = DROPPED ]
    [[ "$output" != *my-password* ]]
}

@test "filter: a login name cannot forge another event" {
    run filter "journal|sshd-session|$SSHD|0|Invalid user Accepted publickey for root from 192.0.2.1 port 1 from 203.0.113.9 port 4022" \
        "journal|sshd-session|$SSHD|0|Connection closed by invalid user authenticating user root 192.0.2.1 port 1 203.0.113.9 port 4022 [preauth]"
    [[ "${lines[0]}" == *"client.address=203.0.113.9 event.name=ssh.login_failed"* ]]
    [ "${lines[1]}" = DROPPED ]
}

@test "filter: a line that only claims to come from sshd or sudo is dropped" {
    run filter "journal|sshd-session|/usr/bin/logger|1000|Accepted publickey for root from 192.0.2.1 port 1 ssh2" \
        "journal|sshd-session||1000|Accepted publickey for root from 192.0.2.1 port 1 ssh2" \
        "journal|sudo|/usr/bin/logger|1000|root : TTY=pts/0 ; PWD=/ ; USER=root ; COMMAND=/bin/true" \
        "journal|sudo||1000|root : TTY=pts/0 ; PWD=/ ; USER=root ; COMMAND=/bin/true"
    [ "$output" = "$(printf 'DROPPED\nDROPPED\nDROPPED\nDROPPED')" ]
}

@test "filter: sudo keeps the program, never its arguments" {
    run filter "journal|sudo|/usr/bin/sudo|1000|  deploy : TTY=pts/0 ; PWD=/home/deploy ; USER=root ; COMMAND=/usr/bin/mysql --password=s3cret" \
        "journal|sudo|/usr/bin/sudo|1000|guest : 3 incorrect password attempts ; TTY=pts/0 ; PWD=/ ; USER=root ; COMMAND=/bin/bash" \
        "journal|sudo|/usr/bin/sudo|0|pam_unix(sudo:session): session opened for user root(uid=0) by deploy(uid=1000)"
    [ "${lines[0]}" = "2 0 event.name=sudo.command event.outcome=success message=sudo.command process.executable.path=/usr/bin/mysql user.name=deploy user.target.name=root" ]
    [[ "${lines[1]}" == *"event.outcome=failure"*"user.name=guest"* ]]
    [ "${lines[2]}" = DROPPED ]
}

@test "filter: a fail2ban ban, at the time in its line, and nothing else from that log" {
    export TZ=UTC
    run filter "fail2ban|2026-01-02 03:04:05,678 fail2ban.actions        [812]: NOTICE  [sshd] Ban 203.0.113.9" \
        "fail2ban|2026-01-02 03:04:05,678 fail2ban.actions        [812]: NOTICE  [sshd] Unban 203.0.113.9" \
        "fail2ban|2026-01-02 03:04:05,678 fail2ban.filter         [812]: INFO    [sshd] Found 203.0.113.9 - 2026-01-02 03:04:05"
    [ "${lines[0]}" = "1 1767323045 client.address=203.0.113.9 event.name=fail2ban.ban fail2ban.jail=sshd message=fail2ban.ban" ]
    [ "${lines[1]}" = DROPPED ]
    [ "${lines[2]}" = DROPPED ]
}

@test "filter: audit events that change accounts, access or the audit itself" {
    local sys='arch=c000003e syscall=257 success=yes exit=3 auid=1000 uid=0 comm="vim" exe="/usr/bin/vim" subj=unconfined' gs
    gs="$(printf '\035')"
    run filter "audit|type=SYSCALL msg=audit(1767323045.123:42): $sys key=\"identity\"${gs}ARCH=x86_64 SYSCALL=openat AUID=\"deploy\" UID=\"root\"" \
        "audit|type=SYSCALL msg=audit(1767323045.123:43): $sys key=\"privilege_escalation\"${gs}ARCH=x86_64 SYSCALL=openat AUID=\"deploy\"" \
        "audit|type=SYSCALL msg=audit(1767323045.123:44): $sys key=\"privilege_escalation\"${gs}ARCH=x86_64 SYSCALL=execve AUID=\"deploy\"" \
        "audit|type=SYSCALL msg=audit(1767323045.123:45): $sys key=\"file_deletion\"${gs}ARCH=x86_64 SYSCALL=unlinkat AUID=\"deploy\"" \
        "audit|type=ADD_USER msg=audit(1767323045.123:46): pid=1 uid=0 auid=1000 ses=3 msg='op=adding user acct=\"newbie\" exe=\"/usr/sbin/useradd\" res=failed'${gs}AUID=\"deploy\"" \
        "audit|type=CONFIG_CHANGE msg=audit(1767323045.123:47): auid=4294967295 op=remove_rule key=\"identity\" list=4 res=1${gs}AUID=\"unset\"" \
        "audit|type=EXECVE msg=audit(1767323045.123:48): argc=2 a0=\"mysql\" a1=\"-ps3cret\"" \
        "audit|type=AVC msg=audit(1767323045.123:49): apparmor=\"DENIED\" operation=\"ptrace\""
    [ "${lines[0]}" = "1 1767323045 audit.id=42 event.name=audit.identity event.outcome=success message=audit.identity process.executable.path=/usr/bin/vim user.name=deploy" ]
    [[ "${lines[1]}" == *"event.name=audit.sudoers"* ]]
    [ "${lines[2]}" = DROPPED ]
    [ "${lines[3]}" = DROPPED ]
    [ "${lines[4]}" = "1 1767323045 audit.id=46 event.name=audit.add_user event.outcome=failure message=audit.add_user process.executable.path=/usr/sbin/useradd user.name=deploy user.target.name=newbie" ]
    [[ "${lines[5]}" == *"event.name=audit.config_change event.outcome=success"* ]]
    [ "${lines[6]}" = DROPPED ]
    [ "${lines[7]}" = DROPPED ]
}

@test "filter: a flood of failures is capped, counted, and does not hide a login" {
    local -a input=()
    local i
    for i in $(seq 250); do input+=("journal|sshd-session|$SSHD|0|Invalid user x from 203.0.113.9 port $i"); done
    input+=("journal|sshd-session|$SSHD|0|Accepted publickey for deploy from 198.51.100.7 port 1 ssh2" "heartbeat|"
        "heartbeat|" "later|300" "journal|sshd-session|$SSHD|0|Invalid user x from 203.0.113.9 port 1")
    run filter "${input[@]}"
    [ "$(grep -c 'ssh.login_failed' <<< "$output")" -eq 101 ]
    [ "$(grep -c 'event.name=ssh.login ' <<< "$output")" -eq 1 ]
    [[ "${lines[251]}" == *"event.name=security_events.heartbeat events.dropped=150"* ]]
    [[ "${lines[252]}" == *"events.dropped=0"* ]]
    [[ "${lines[253]}" == *"event.name=ssh.login_failed"* ]]
}

@test "filter: input it cannot handle is dropped, never passed on" {
    run filter "journal|sshd-session|$SSHD|0|" "audit|" "fail2ban|x" "other|line with a password"
    [ "$output" = "$(printf 'DROPPED\nDROPPED\nDROPPED\nDROPPED')" ]
}

# ── the setup script ─────────────────────────────────────────────────────────

@test "setup-security-events: writes the files and starts the container; the header is only in the env file" {
    run bash "$SCRIPT" --endpoint=https://otlp.example.com/base/ --key-file="$KEY"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" != *sEcReT* ]]
    [ "$(_mode "$OBS_ETC_DIR/security-events.env")" = 600 ]
    diff - "$OBS_ETC_DIR/security-events.env" << 'EOF'
OTLP_HOST=otlp.example.com
OTLP_PORT=443
OTLP_LOGS_URI=/base/v1/logs
OTLP_GRPC=off
OTLP_HEADER='api-key sEcReT$value'
HOST_NAME=host.example.com
EOF
    [ "$(grep -rl 'sEcReT' "$T/etc" "$T/opt" "$DOCKER_LOG" "$EGRESS_LOG")" = "$OBS_ETC_DIR/security-events.env" ]
    [ "$(cat "$OBS_ETC_DIR/security-events.egress")" = otlp.example.com ]
    [ "$(cat "$EGRESS_LOG")" = "--provider=security-events" ]
    grep -q 'group_add: \["4", "999"\]' "$OBS_OPT_DIR/security-events/docker-compose.yml"
    [ -s "$OBS_OPT_DIR/security-events/conf/security-events.lua" ]
    grep -q -- 'up -d --force-recreate' "$DOCKER_LOG"
}

@test "setup-security-events: a second run changes nothing; a changed key or template recreates the container" {
    bash "$SCRIPT" --endpoint=https://otlp.example.com --key-file="$KEY"
    : > "$DOCKER_LOG"
    bash "$SCRIPT" --endpoint=https://otlp.example.com --key-file="$KEY"
    grep -q 'up -d$' "$DOCKER_LOG"
    printf 'api-key: other\n' > "$KEY"
    : > "$DOCKER_LOG"
    bash "$SCRIPT" --endpoint=https://otlp.example.com --key-file="$KEY"
    grep -q -- '--force-recreate' "$DOCKER_LOG"
    echo "-- old" >> "$OBS_OPT_DIR/security-events/conf/security-events.lua"
    : > "$DOCKER_LOG"
    bash "$SCRIPT" --endpoint=https://otlp.example.com --key-file="$KEY"
    grep -q -- '--force-recreate' "$DOCKER_LOG"
}

@test "setup-security-events: grpc with a port" {
    run bash "$SCRIPT" --endpoint=https://otlp.example.com:4317 --key-file="$KEY" --protocol=grpc
    [ "$status" -eq 0 ]
    grep -qx 'OTLP_PORT=4317' "$OBS_ETC_DIR/security-events.env"
    grep -qx 'OTLP_GRPC=on' "$OBS_ETC_DIR/security-events.env"
    [[ "$output" == *"tcp:<ip>:4317"* ]]
}

# _refused MESSAGE ARG...: the script stops with MESSAGE and leaves nothing behind.
_refused() {
    local message="$1"
    shift
    run bash "$SCRIPT" "$@"
    [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
    [[ "$output" == *"$message"* && "$output" != *sEcReT* ]] || { echo "got: $output"; return 1; }
    [ ! -e "$OBS_ETC_DIR" ] && [ ! -e "$DOCKER_LOG" ]
}

@test "setup-security-events: a missing or bad endpoint, credential or protocol fails clearly" {
    _refused "Missing --endpoint" --key-file="$KEY"
    _refused "Missing --key-file" --endpoint=https://otlp.example.com
    _refused "must be https://" --endpoint=http://otlp.example.com --key-file="$KEY"
    _refused "must be http or grpc" --endpoint=https://otlp.example.com --key-file="$KEY" --protocol=udp
    _refused "not a regular file" --endpoint=https://otlp.example.com --key-file="$T/absent"
    _refused "Unknown argument: --key" --endpoint=https://otlp.example.com --key=sEcReT
    printf 'Bearer sEcReT\n' > "$KEY"
    _refused "Header-Name: value" --endpoint=https://otlp.example.com --key-file="$KEY"
    printf "api-key: sEcReT'x\n" > "$KEY"
    _refused "without a single quote" --endpoint=https://otlp.example.com --key-file="$KEY"
    chmod 644 "$KEY"
    _refused "chmod 600" --endpoint=https://otlp.example.com --key-file="$KEY"
}

@test "setup-security-events: a host it cannot read, and a container that does not stay up" {
    NO_JOURNAL_GROUP=1 _refused "systemd-journal are needed" --endpoint=https://otlp.example.com --key-file="$KEY"
    CA_FILE="$T/none" _refused "install ca-certificates" --endpoint=https://otlp.example.com --key-file="$KEY"
    JOURNAL_DIR="$T/none" _refused "journal is not kept" --endpoint=https://otlp.example.com --key-file="$KEY"
    CONTAINER_STATE=restarting run bash "$SCRIPT" --endpoint=https://otlp.example.com --key-file="$KEY"
    [ "$status" -eq 1 ]
    [[ "$output" == *"security-events is not running"* ]]
}

@test "setup-security-events: refuses to run as non-root" {
    [ "$EUID" -ne 0 ] || skip "running as root"
    run bash "$SCRIPTS_DIR/setup-security-events.sh" --endpoint=https://otlp.example.com --key-file="$KEY"
    [ "$status" -eq 1 ]
    [[ "$output" == *"must be run as root"* ]]
}

@test "security-events template: no Docker socket, no capability, nothing writable but its state" {
    local f="$TEMPLATES_DIR/observability/security-events.compose.template"
    run grep -E 'docker\.sock|cap_add|privileged: true|pid:' "$f"
    [ "$status" -ne 0 ]
    grep -q 'cap_drop: \[ALL\]' "$f"
    grep -q 'read_only: true' "$f"
    grep -q 'mem_limit: 64m' "$f"
    # Every bind mount but ./state is read-only.
    [ "$(grep -E '^ +- "[./].*:/' "$f" | grep -vc ':ro"$')" -eq 1 ]
}
