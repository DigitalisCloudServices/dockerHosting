#!/usr/bin/env bats
# End-to-end test of the host security events: the real image, the real rendered files and
# compose options, a real journal, and a real OTLP collector behind TLS and an auth header.
#
# Only the paths and the container name differ from production: named volumes stand in for
# /var/log and ./state, so file ownership is real on Linux and on Docker Desktop alike.
# Skipped where Docker is not available.

load 'helpers/common'

HELPERS="$REPO_ROOT/tests/helpers"
FIXTURES="$REPO_ROOT/tests/fixtures/security-events"
JOURNAL=/log/journal/0123456789abcdef0123456789abcdef/system.journal
SINK_IMAGE=otel/opentelemetry-collector-contrib:0.152.0

setup_file() {
    docker info > /dev/null 2>&1 || return 0
    docker build -q -t dh-security-events-test - < "$REPO_ROOT/tests/helpers/security_events.Dockerfile" > /dev/null
}

setup() {
    docker info > /dev/null 2>&1 || skip "Docker is not available"
    N="dh-sec-$$-$BATS_TEST_NUMBER"
    T="$BATS_TEST_TMPDIR"
    mkdir -p "$T/certs" "$T/out" "$T/opt" "$T/etc"
    chmod 777 "$T/out"
    docker volume create "$N-log" > /dev/null
    docker volume create "$N-state" > /dev/null
    _tools openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test ca" \
        -keyout /certs/ca.key -out /certs/ca.pem 2> /dev/null
    _tools sh -c 'chown 65532:65532 /state && touch /log/fail2ban.log && mkdir -p /log/audit &&
        touch /log/audit/audit.log && chown -R root:adm /log/fail2ban.log /log/audit &&
        chmod 640 /log/fail2ban.log /log/audit/audit.log && chmod 750 /log/audit'
    # History that must not be sent on the first start.
    _journal "sshd-session|/usr/lib/openssh/sshd-session|0|Accepted publickey for history from 198.51.100.99 port 1 ssh2"
}

teardown() {
    docker info > /dev/null 2>&1 || return 0
    docker rm -f "$N" "$N-sink" > /dev/null 2>&1 || true
    docker volume rm "$N-log" "$N-state" > /dev/null 2>&1 || true
}

_tools() {
    docker run --rm -i -v "$N-log:/log" -v "$N-state:/state" -v "$T/certs:/certs" \
        -v "$HELPERS:/helpers:ro" dh-security-events-test "$@"
}

# _journal LINE...: "identifier|_EXE|_UID|message" for each entry.
_journal() { printf '%s\n' "$@" | _tools bash /helpers/security_events_journal.sh "$JOURNAL"; }

# _append FILE LINE...: adds lines to a log file under /log.
_append() {
    local file="$1"
    shift
    printf '%s\n' "$@" | _tools sh -c "cat >> /log/$file"
}

# _sink NAME: an OTLP collector whose certificate is for NAME.
_sink() {
    _tools sh -c "openssl req -newkey rsa:2048 -nodes -subj /CN=$1 -keyout /certs/server.key -out /certs/s.csr 2>/dev/null &&
        printf 'subjectAltName=DNS:%s' $1 > /certs/ext &&
        openssl x509 -req -in /certs/s.csr -CA /certs/ca.pem -CAkey /certs/ca.key -CAcreateserial -days 2 \
            -extfile /certs/ext -out /certs/server.pem 2>/dev/null && chmod 644 /certs/*"
    docker run -d --name "$N-sink" --network host -v "$FIXTURES/sink.yaml:/etc/sink.yaml:ro" \
        -v "$T/certs:/certs:ro" -v "$T/out:/out" "$SINK_IMAGE" --config=/etc/sink.yaml > /dev/null
    _wait_for "docker logs $N-sink 2>&1 | grep -q 'Everything is ready'"
}

# _agent PROTOCOL PORT: renders the files with the real script and starts the container.
_agent() {
    printf 'Authorization: Bearer e2e-token$HOME\n' > "$T/key"
    chmod 600 "$T/key"
    bash -c '
        export OBS_ETC_DIR="$1/etc" OBS_OPT_DIR="$1/opt"
        source "$2/scripts/setup-security-events.sh" "--endpoint=https://localhost:$4" --key-file="$1/key" "--protocol=$3"
        install() { mkdir -p "${@: -1}" "$OBS_OPT_DIR/security-events/conf"; }
        validate_args
        ADM_GID=4 JOURNAL_GID="$5"
        split_endpoint
        write_files' _ "$T" "$REPO_ROOT" "$1" "$2" "$(_tools getent group systemd-journal | cut -d: -f3)" > /dev/null
    local dir="$T/opt/security-events"
    sed -i.bak -e 's/Interval_Sec .*/Interval_Sec 3/' "$dir/conf/security-events.fluent-bit.conf"
    sed -i.bak -e "s|\"/var/log:/host/log:ro\"|\"$N-log:/host/log:ro\"|" -e "s|\"./state:/state\"|\"$N-state:/state\"|" \
        -e "s|container_name: .*|container_name: $N|" -e "s|/etc/observability/|$T/etc/|" \
        -e "s|/etc/ssl/certs/ca-certificates.crt:/etc|$T/certs/ca.pem:/etc|" "$dir/docker-compose.yml"
    printf 'volumes:\n  %s: { external: true }\n  %s: { external: true }\n' "$N-log" "$N-state" >> "$dir/docker-compose.yml"
    docker compose -p "$N" -f "$dir/docker-compose.yml" up -d 2> /dev/null
}

# _wait_for COMMAND: up to 40 s.
_wait_for() {
    local i
    for i in $(seq 80); do
        eval "$1" && return 0
        sleep 0.5
    done
    echo "timed out: $1" >&2
    docker logs "$N" >&2 2>&1 || true
    docker logs "$N-sink" 2>&1 | tail -5 >&2 || true
    return 1
}

_received() { cat "$T/out/logs.json" 2> /dev/null; }
# _count TEXT: how many events received have TEXT as a value.
_count() { _received | grep -o "\"stringValue\":\"$1\"" | wc -l | tr -d ' '; }

# The checks that hold for both protocols.
_delivers() {
    _sink localhost
    _agent "$1" "$2"
    _wait_for '_received | grep -q security_events.heartbeat'

    local sshd=/usr/lib/openssh/sshd-session t
    t="$(date +%s)"
    _journal "sshd-session|$sshd|0|Accepted publickey for deploy from 198.51.100.7 port 50022 ssh2: ED25519 SHA256:abcDEF123+/" \
        "sshd-session|$sshd|0|Invalid user hunter2-typed-password from 203.0.113.9 port 4022" \
        "sudo|/usr/bin/sudo|1000|  deploy : TTY=pts/0 ; PWD=/home/deploy ; USER=root ; COMMAND=/usr/bin/mysql --password=s3cret-argument" \
        "sshd-session|/usr/bin/logger|1000|Accepted publickey for forged from 192.0.2.66 port 1 ssh2" \
        "cron|/usr/sbin/cron|0|token=other-service-secret"
    _append fail2ban.log "2026-01-02 03:04:05,678 fail2ban.actions        [812]: NOTICE  [sshd] Ban 203.0.113.9"
    _append audit/audit.log \
        "type=SYSCALL msg=audit($t.123:4567): arch=c000003e syscall=257 success=yes exit=3 a0=0 ppid=1 pid=2 auid=1000 uid=0 comm=\"vim\" exe=\"/usr/bin/vim\" subj=unconfined key=\"identity\"$(printf '\035')ARCH=x86_64 SYSCALL=openat AUID=\"deploy\" UID=\"root\"" \
        "type=EXECVE msg=audit($t.123:4568): argc=2 a0=\"mysql\" a1=\"-psecret-in-execve\""

    _wait_for '[ "$(_count ssh.login)" -ge 1 ] && [ "$(_count fail2ban.ban)" -ge 1 ] && [ "$(_count audit.identity)" -ge 1 ]'
    _wait_for '[ "$(_count sudo.command)" -ge 1 ] && [ "$(_count ssh.login_failed)" -ge 1 ]'
    local text leak
    text="$(_received)"
    for leak in hunter2 s3cret forged other-service-secret secret-in-execve history e2e-token Accepted COMMAND; do
        ! grep -q "$leak" <<< "$text" || { echo "leaked: $leak" >&2; return 1; }
    done
    grep -q '"/usr/bin/mysql"' <<< "$text"
    grep -q '"198.51.100.7"' <<< "$text"
    grep -q '"host.name"' <<< "$text"
    # The credential is in none of the container's arguments.
    [[ "$(docker inspect "$N" --format '{{.Path}} {{.Args}}')" != *e2e-token* ]]
    [ "$(docker inspect "$N" --format '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}}')" = "65532:65532 true [ALL]" ]
}

@test "e2e: events arrive over HTTP with only the chosen fields" {
    _delivers http 14318
}

@test "e2e: events arrive over gRPC with only the chosen fields" {
    _delivers grpc 14317
}

@test "e2e: a restart neither repeats nor loses an event, and an outage is made up" {
    _sink localhost
    _agent http 14318
    _wait_for '_received | grep -q security_events.heartbeat'
    local sshd=/usr/lib/openssh/sshd-session
    _journal "sshd-session|$sshd|0|Accepted publickey for before from 198.51.100.7 port 1 ssh2"
    _append fail2ban.log "2026-01-02 03:04:05,678 fail2ban.actions        [812]: NOTICE  [sshd] Ban 203.0.113.1"
    _wait_for '[ "$(_count before)" -ge 1 ] && [ "$(_count 203.0.113.1)" -ge 1 ]'

    docker stop "$N" > /dev/null
    _journal "sshd-session|$sshd|0|Accepted publickey for during from 198.51.100.7 port 1 ssh2"
    _append fail2ban.log "2026-01-02 03:04:06,678 fail2ban.actions        [812]: NOTICE  [sshd] Ban 203.0.113.2"
    docker start "$N" > /dev/null
    _wait_for '[ "$(_count during)" -ge 1 ] && [ "$(_count 203.0.113.2)" -ge 1 ]'

    docker stop "$N-sink" > /dev/null
    _journal "sshd-session|$sshd|0|Accepted publickey for outage from 198.51.100.7 port 1 ssh2"
    sleep 8
    # Restarted with the endpoint still away: the event must come from the disk.
    docker restart "$N" > /dev/null
    docker start "$N-sink" > /dev/null
    _wait_for '[ "$(_count outage)" -ge 1 ]'
    sleep 3
    [ "$(_count before)" -eq 1 ]
    [ "$(_count during)" -eq 1 ]
    [ "$(_count outage)" -eq 1 ]
    [ "$(_count 203.0.113.1)" -eq 1 ]
}

@test "e2e: a certificate for another host is refused" {
    _sink other.example
    _agent http 14318
    _wait_for "docker logs $N 2>&1 | grep -qiE 'certificate|hostname|tls'"
    sleep 5
    [ -z "$(_received)" ]
}
