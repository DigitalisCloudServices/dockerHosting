#!/usr/bin/env bats
# Tests for lib/env-file.sh: values that come from the release channel are
# written to .env as data. Payloads are from the 2026-12 security audit.

load '../helpers/common'

setup() {
    ENV_FILE="$BATS_TEST_TMPDIR/.env"
    printf 'INFRA_HASH=old\nKEEP_ME=keep\n' > "$ENV_FILE"
    # shellcheck source=../../lib/env-file.sh
    source "$REPO_ROOT/lib/env-file.sh"
}

# _stores VALUE — INFRA_HASH becomes exactly VALUE and nothing else changes.
_stores() {
    _env_file_set "$ENV_FILE" INFRA_HASH "$1" || return 1
    [ "$(cat "$ENV_FILE")" = "$(printf 'INFRA_HASH=%s\nKEEP_ME=keep' "$1")" ]
}

@test "env-file: a sed program in the value is stored, not run" {
    _stores 'h1|;s/^KEEP_ME=.*/KEEP_ME=REWRITTEN/;#'
}

@test "env-file: &, backslashes, quotes, \$ and spaces are stored literally" {
    _stores 'a&b\1\n\\ "c" $(id) `id` ${HOME} d'
}

@test "env-file: a value with a newline is refused and the file is unchanged" {
    local before
    before="$(cat "$ENV_FILE")"
    run _env_file_set "$ENV_FILE" INFRA_HASH "genuine|
1{h
s/.*/CHANNEL-CHOSEN CONTENT/w $BATS_TEST_TMPDIR/planted
g
}
#"
    [ "$status" -eq 1 ]
    [[ "$output" == *"line break"* ]] || return 1
    [ "$(cat "$ENV_FILE")" = "$before" ]
    [ ! -e "$BATS_TEST_TMPDIR/planted" ]
}

@test "env-file: a value with a carriage return is refused" {
    run _env_file_set "$ENV_FILE" INFRA_HASH $'x\ry'
    [ "$status" -eq 1 ]
}

@test "env-file: invalid keys are refused" {
    local key
    for key in '' '1A' 'A B' 'A=B' '.*' 'A|B' $'A\nB'; do
        run _env_file_set "$ENV_FILE" "$key" x
        [ "$status" -eq 1 ]
    done
    [ "$(cat "$ENV_FILE")" = "$(printf 'INFRA_HASH=old\nKEEP_ME=keep')" ]
}

@test "env-file: a key matches whole, a new key is added at the end" {
    printf 'MY_INFRA_HASH=a\nINFRA_HASH_2=b' > "$ENV_FILE" # no final newline
    _env_file_set "$ENV_FILE" INFRA_HASH new
    _env_file_set "$ENV_FILE" MY-THEME_GIT_HASH t1
    [ "$(cat "$ENV_FILE")" = "$(printf 'MY_INFRA_HASH=a\nINFRA_HASH_2=b\nINFRA_HASH=new\nMY-THEME_GIT_HASH=t1')" ]
}

@test "env-file: every existing line for the key is replaced" {
    printf 'A=1\nB=2\nA=3\n' > "$ENV_FILE"
    _env_file_set "$ENV_FILE" A 9
    [ "$(cat "$ENV_FILE")" = "$(printf 'A=9\nB=2\nA=9')" ]
}

@test "env-file: the mode is kept, the owner is copied, no temporary file is left" {
    chmod 640 "$ENV_FILE"
    # A test user cannot give a file away, so check that the owner is asked for.
    cp() { echo "$*" > "$BATS_TEST_TMPDIR/cp.args"; command cp "$@"; }
    _env_file_set "$ENV_FILE" INFRA_HASH new
    [ "$(file_mode "$ENV_FILE")" = 640 ]
    [[ "$(cat "$BATS_TEST_TMPDIR/cp.args")" == "-p $ENV_FILE $ENV_FILE."* ]] || return 1
    [ "$(find "$BATS_TEST_TMPDIR" -name '.env*' | wc -l | tr -d ' ')" = 1 ]
}

@test "env-file: a failed write leaves the old file and no temporary file" {
    mv() { return 1; }
    run _env_file_set "$ENV_FILE" INFRA_HASH new
    [ "$status" -eq 1 ]
    grep -qx 'INFRA_HASH=old' "$ENV_FILE"
    [ "$(find "$BATS_TEST_TMPDIR" -name '.env*' | wc -l | tr -d ' ')" = 1 ]
}

@test "env-file: a missing file is created" {
    _env_file_set "$BATS_TEST_TMPDIR/new.env" A 1
    [ "$(cat "$BATS_TEST_TMPDIR/new.env")" = "A=1" ]
}

@test "deploy-site: _env_set stores a value with sed metacharacters literally" {
    run bash -c "source '$REPO_ROOT/deploy-site.sh'; _env_set INFRA_HASH 'h1|;s/^KEEP_ME=.*/KEEP_ME=REWRITTEN/;#' '$ENV_FILE'"
    [ "$status" -eq 0 ]
    grep -qxF 'INFRA_HASH=h1|;s/^KEEP_ME=.*/KEEP_ME=REWRITTEN/;#' "$ENV_FILE"
    grep -qx 'KEEP_ME=keep' "$ENV_FILE"
}
