#!/usr/bin/env bats
# lib/update-site-gateway-switch.sh: the gateway is replaced behind a temporary second one, so
# Traefik never points at a port nothing listens on (VelaAir F2674).
#
# docker is faked with state on disk. Every call that changes a container is logged with the port
# Traefik points at just then: "<traefik port> <call>".

load 'helpers/common'

setup() {
    setup_mocks
    export ST="$BATS_TEST_TMPDIR/state" LOG="$BATS_TEST_TMPDIR/log"
    export PROJ="$BATS_TEST_TMPDIR/velaair" TRAEFIK_DYNAMIC_DIR="$BATS_TEST_TMPDIR/dynamic"
    export GATEWAY_SETTLE_S=0 GATEWAY_CHECK_TIMEOUT=0 GATEWAY_CHECK_INTERVAL=0 GATEWAY_HEALTH_TIMEOUT=0
    export GATEWAY_MEMINFO="$BATS_TEST_TMPDIR/meminfo"
    mkdir -p "$ST" "$PROJ" "$TRAEFIK_DYNAMIC_DIR"
    : > "$LOG"
    _memory_mib 2048
    printf 'APISIX_HTTPS_PORT=8444\nGATEWAY_LIVE_PORT=8444\n' > "$PROJ/.env"
    _traefik_files 8444
    echo 8444 > "$ST/main"
    echo Recreate > "$ST/dryrun"
    create_mock_with_body docker '
tp() { grep -ohE "127.0.0.1:[0-9]+" "$TRAEFIK_DYNAMIC_DIR/velaair.yml" 2> /dev/null | cut -d: -f2; }
note() { echo "$(tp) $*" >> "$LOG"; }
last="${@: -1}"
case "$*" in
    port\ *) [ -f "$ST/$2" ] || exit 1; echo "9443/tcp -> 127.0.0.1:$(cat "$ST/$2")" ;;
    stats\ *) echo "325.5MiB / 768MiB" ;;
    "ps --filter"*) cd "$ST" && ls | grep -- "-twin$" ;;
    inspect\ -f\ *) [ -f "$ST/$last" ] || exit 1
        if [ -f "$ST/sick-$last" ]; then echo "exited unhealthy"; else echo "running healthy"; fi ;;
    inspect\ *) [ -f "$ST/$last" ] ;;
    update\ *) ;;
    stop\ *) note "stop $last" ;;
    rm\ *) note "rm $last"; rm -f "${ST:?}/${last:?}" ;;
    *" ps -q "*) [ ! -f "$ST/main" ] || echo main ;;
    *"--dry-run"*) echo " Container velaair-apisix-1 $(cat "$ST/dryrun")" ;;
    *" run -d "*) note "run"; name=""; port=""
        while [ $# -gt 0 ]; do
            case "$1" in --name) name="$2" ;; -p) port="$2" ;; esac; shift
        done
        [ ! -f "$ST/norun" ] || exit 1
        port="${port#127.0.0.1:}"; echo "${port%%:*}" > "$ST/$name" ;;
    *" up -d "*) all="$*"; note "up ${all#* up }"; [ ! -f "$ST/noup" ] || exit 1; echo 8444 > "$ST/main" ;;
esac
exit $?'
    # Through Traefik: 200 when a container publishes the port the site file names, else 502. Only
    # the site's own host serves the health paths.
    create_mock_with_body curl '
p="$(grep -oE "127.0.0.1:[0-9]+" "$TRAEFIK_DYNAMIC_DIR/velaair.yml" | cut -d: -f2)"
[[ "$*" == *"uat.example.com"* ]] || { printf 404; exit 0; }
[ ! -f "$ST/mute-$p" ] || { printf 502; exit 0; }
for f in "$ST"/*; do [ "$(cat "$f")" != "$p" ] || { printf 200; exit 0; }; done
printf 502'
    create_mock_with_body ss 'echo "State Recv-Q Send-Q Local Peer"; echo "LISTEN 0 1 127.0.0.1:8544 0.0.0.0:*"'
    create_mock_with_body sleep 'exit 0'
}

teardown() { teardown_mocks; }

_memory_mib() { printf 'MemAvailable: %s kB\n' $(($1 * 1024)) > "$GATEWAY_MEMINFO"; }

# The site's own file and an extra host's on port $1; another site on a port that starts alike.
_traefik_files() {
    printf 'rule: "Host(`uat.example.com`)"\nurl: "https://127.0.0.1:%s"\n' "$1" > "$TRAEFIK_DYNAMIC_DIR/velaair.yml"
    printf 'rule: "Host(`api.example.com`)"\nurl: "https://127.0.0.1:%s"\n' "$1" > "$TRAEFIK_DYNAMIC_DIR/velaair-api.yml"
    printf 'rule: "Host(`other.example.com`)"\nurl: "https://127.0.0.1:84440"\n' > "$TRAEFIK_DYNAMIC_DIR/other.yml"
}

# Both of the site's files are on port $1, the other site's is untouched, and no temp file is left.
_traefik_on() {
    grep -q "127.0.0.1:$1\"" "$TRAEFIK_DYNAMIC_DIR/velaair.yml" &&
        grep -q "127.0.0.1:$1\"" "$TRAEFIK_DYNAMIC_DIR/velaair-api.yml" &&
        grep -q '127.0.0.1:84440"' "$TRAEFIK_DYNAMIC_DIR/other.yml" &&
        [ "$(ls "$TRAEFIK_DYNAMIC_DIR" | wc -l | tr -d ' ')" = 3 ]
}

# Fail when the log has a line matching $1.
_not_logged() { [ "$(grep -cE "$1" "$LOG")" = 0 ]; }

_up() {
    run bash -c '
        set -euo pipefail
        _log() { echo "$*"; }; _warn() { echo "WARN: $*"; }
        PROJECT_DIR="$PROJ"; DOTENV="$PROJ/.env"; SCRIPT_DIR="'"$REPO_ROOT"'/lib"
        _dotenv_get() { grep -E "^$1=" "$DOTENV" | cut -d= -f2- || true; }
        _dc_up_with_recover() { docker compose --project-directory p up "$@"; }
        source "$SCRIPT_DIR/update-site-gateway.sh"
        source "$SCRIPT_DIR/update-site-gateway-switch.sh"
        '"$1"'
        echo REACHED-THE-END'
}

@test "replace: Traefik is on the twin whenever the gateway is down, and ends where it began" {
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(cat "$LOG")" = "$(printf '%s\n' \
        '8444 run' \
        '8545 stop main' \
        '8545 up -d --force-recreate --no-deps apisix' \
        '8444 stop velaair-apisix-twin' \
        '8444 rm velaair-apisix-twin')" ]
    _traefik_on 8444
}

@test "replace: a changed bind-mounted file switches over too, whatever compose thinks" {
    echo Running > "$ST/dryrun"
    _up '_gateway_up apisix --force-recreate'
    [ "$status" -eq 0 ]
    grep -qx '8545 up -d --force-recreate --no-deps apisix' "$LOG"
}

@test "replace: a gateway compose would leave alone gets a plain up and no twin" {
    echo Running > "$ST/dryrun"
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(cat "$LOG")" = "8444 up -d --no-deps apisix" ]
}

@test "replace: too little memory for a second gateway recreates it in place and says so" {
    _memory_mib 581 # needs 326 + 256 = 582
    _up '_gateway_up apisix --force-recreate'
    [ "$status" -eq 0 ]
    [[ "$output" == *"available 581 MiB, needed 582 MiB"*"short outage"* ]]
    [ "$(cat "$LOG")" = "8444 up -d --force-recreate --no-deps apisix" ]
}

@test "replace: exactly enough memory switches over" {
    _memory_mib 582
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    grep -qx '8444 run' "$LOG"
}

@test "replace: unreadable memory figures recreate in place" {
    GATEWAY_MEMINFO="$BATS_TEST_TMPDIR/none"
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(cat "$LOG")" = "8444 up -d --no-deps apisix" ]
}

@test "replace: a twin that does not start leaves the live gateway alone and stops the update" {
    touch "$ST/norun"
    _up '_gateway_up apisix ""'
    [ "$status" -ne 0 ]
    [[ "$output" != *REACHED-THE-END* ]]
    [[ "$output" == *"live one keeps serving"* ]]
    _not_logged 'stop main| up '
    _traefik_on 8444
}

@test "replace: an unhealthy twin is removed and Traefik never moves" {
    touch "$ST/sick-velaair-apisix-twin"
    _up '_gateway_up apisix ""'
    [ "$status" -ne 0 ]
    [ ! -f "$ST/velaair-apisix-twin" ]
    _not_logged '^8545|stop main'
    _traefik_on 8444
}

@test "replace: a twin that does not answer through Traefik gives the site back to the live gateway" {
    touch "$ST/mute-8545"
    _up '_gateway_up apisix ""'
    [ "$status" -ne 0 ]
    [ ! -f "$ST/velaair-apisix-twin" ]
    _not_logged 'stop main'
    _traefik_on 8444
}

@test "replace: when the new gateway does not come up the twin keeps serving" {
    touch "$ST/noup"
    _up '_gateway_up apisix ""'
    [ "$status" -ne 0 ]
    [[ "$output" == *"velaair-apisix-twin keeps serving on port 8545"*"run the update again with --force"* ]] || return 1
    [ -f "$ST/velaair-apisix-twin" ]
    _traefik_on 8545
}

@test "replace: the run after a failed one carries on behind the twin that is serving" {
    echo 8545 > "$ST/velaair-apisix-twin"
    _traefik_files 8545
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    _not_logged ' run'
    [ ! -f "$ST/velaair-apisix-twin" ]
    _traefik_on 8444
}

@test "replace: a new gateway that does not answer through Traefik gives the site back to the twin" {
    touch "$ST/mute-8444"
    _up '_gateway_up apisix ""'
    [ "$status" -ne 0 ]
    [ -f "$ST/velaair-apisix-twin" ]
    _traefik_on 8545
}

@test "replace: an idle twin left behind is removed before a new one starts" {
    echo 8600 > "$ST/velaair-apisix-twin"
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(sed -n 1,3p "$LOG")" = "$(printf '%s\n' '8444 stop velaair-apisix-twin' '8444 rm velaair-apisix-twin' '8444 run')" ]
    _traefik_on 8444
}

@test "replace: with no gateway running compose brings it up alone" {
    rm "$BATS_TEST_TMPDIR/state/main"
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(cat "$LOG")" = "8444 up -d --no-deps apisix" ]
}

@test "replace: a gateway Traefik does not forward to is left to compose" {
    _traefik_files 9000
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(cat "$LOG")" = "9000 up -d --no-deps apisix" ]
}

@test "replace: while a twin serves after a failed update, the port sync leaves Traefik on it" {
    echo 8545 > "$ST/velaair-apisix-twin"
    _traefik_files 8545
    _up '_sync_traefik_gateway_port'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Traefik stays on it"* ]]
    _traefik_on 8545
}

@test "replace: a Traefik file keeps its mode" {
    chmod 640 "$TRAEFIK_DYNAMIC_DIR/velaair.yml"
    _up '_gateway_up apisix ""'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$TRAEFIK_DYNAMIC_DIR/velaair.yml" 2> /dev/null || stat -f %Lp "$TRAEFIK_DYNAMIC_DIR/velaair.yml")" = 640 ]
}
