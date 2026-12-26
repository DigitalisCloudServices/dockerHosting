#!/usr/bin/env bats
# Tests for lib/artifact-policy.sh: channel validation, the host policy file and
# the extraction path. The whole update and first install, with these payloads,
# are in tests/test_channel_trust.bats.

load '../helpers/common'

setup() {
    # shellcheck source=../../lib/artifact-policy.sh
    source "$REPO_ROOT/lib/artifact-policy.sh"
    SITE="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/site"
    mkdir -p "$SITE/secrets"
    export DH_ARTIFACT_POLICY_DIR="$BATS_TEST_TMPDIR/policy.d"
    mkdir -p "$DH_ARTIFACT_POLICY_DIR"
    KEY="${SITE#/}"
    POLICY="$DH_ARTIFACT_POLICY_DIR/${KEY//\//-}.conf"
}

# ── _channel_parse ────────────────────────────────────────────────────────────

INFRA='"infra":{"git_hash":"abc123","type":"gcs","bucket":"b","path":"p/infra-1.tar.gz"}'

# _parse JSON — result in $status and $output, US shown as "|".
_parse() {
    printf '%s' "$1" > "$BATS_TEST_TMPDIR/channel.json"
    run bash -c "source '$REPO_ROOT/lib/artifact-policy.sh'; _channel_parse < '$BATS_TEST_TMPDIR/channel.json' | tr '\\037' '|'; exit \${PIPESTATUS[0]}"
}

# _artifact JSON-FIELDS — parse a channel with one artifact whose defaults are overridden.
_artifact() {
    _parse "$(python3 -c '
import json, sys
base = {"name": "web", "git_hash": "h1", "type": "gcs", "bucket": "b", "path": "p/web-1.tar.gz"}
print(json.dumps({"infra": {"git_hash": "abc123", "type": "gcs", "bucket": "b", "path": "p/infra-1.tar.gz"},
                  "artifacts": [{**base, **json.loads(sys.argv[1])}]}))' "$1")"
}

@test "channel: a normal channel parses, with signed and encrypted true by default" {
    _parse "{$INFRA,\"artifacts\":[{\"name\":\"api\",\"git_hash\":\"def\",\"signed\":true,\"encrypted\":false,\"type\":\"gcs\",\"bucket\":\"gs://staging\",\"path\":\"a/api-1.tar.gz\"},{\"name\":\"theme\",\"git_hash\":\"t1\",\"signed\":false,\"encrypted\":false,\"type\":\"http\",\"url\":\"https://cdn.example.com/theme.tar.gz?v=2\",\"target_dir\":\"wp-content/themes/custom\"},{\"name\":\"plugins\",\"git_hash\":\"external\",\"type\":\"local\",\"directory\":\"/mnt/nfs/wp plugins/plugins/\"}]}"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = 'infra|abc123|true|true|gcs|infra-1.tar.gz|https://storage.googleapis.com/b/p/infra-1.tar.gz|' ]
    [ "${lines[1]}" = 'api|def|true|false|gcs|api-1.tar.gz|https://storage.googleapis.com/staging/a/api-1.tar.gz|' ]
    [ "${lines[2]}" = 'theme|t1|false|false|http|theme.tar.gz|https://cdn.example.com/theme.tar.gz?v=2|wp-content/themes/custom' ]
    [ "${lines[3]}" = 'plugins|external|true|true|local|plugins|/mnt/nfs/wp plugins/plugins/|' ]
    [ "${#lines[@]}" -eq 4 ]
}

@test "channel: accepts the git_hash values real publishers write" {
    local hash
    for hash in 0123456789abcdef0123456789abcdef01234567 external dev release/2026-12-26 v1.2.3; do
        _artifact "{\"git_hash\":\"$hash\"}"
        [ "$status" -eq 0 ]
    done
}

@test "channel: refuses a git_hash with sed, shell or path metacharacters" {
    local hash
    for hash in 'h1|;s/^KEEP_ME=.*/KEEP_ME=REWRITTEN/;#' 'genuine|\n1{h\ns/.*/X/w /path/planted\ng\n}\n#' \
        'a b' 'a&b' '$(id)' 'a..b' '../x' 'abc\n' ''; do
        _artifact "{\"git_hash\":\"$hash\"}"
        [ "$status" -ne 0 ]
        [[ "$output" == *"FATAL: channel metadata refused: web: invalid git_hash"* ]] || return 1
    done
    _artifact '{"git_hash":null}'
    [ "$status" -ne 0 ]
}

@test "channel: refuses artifact names that are not plain, reserved or repeated" {
    local name
    for name in infra 'Web' '1web' '../x' 'a b' 'a.*' '-x' '' 'web\n'; do
        _artifact "{\"name\":\"$name\"}"
        [ "$status" -ne 0 ]
    done
    _parse "{$INFRA,\"artifacts\":[{\"name\":\"a\",\"git_hash\":\"1\",\"bucket\":\"b\",\"path\":\"a1\"},{\"name\":\"a\",\"git_hash\":\"2\",\"bucket\":\"b\",\"path\":\"a2\"}]}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"used twice"* ]]
}

@test "channel: signed and encrypted must be true or false" {
    local value
    for value in '"yes"' '1' 'null' '""' '[]'; do
        _artifact "{\"signed\":$value}"
        [ "$status" -ne 0 ]
        _artifact "{\"encrypted\":$value}"
        [ "$status" -ne 0 ]
    done
    _artifact '{"signed":"True","encrypted":"false"}'
    [ "$status" -eq 0 ]
    [[ "${lines[1]}" == 'web|h1|true|false|'* ]]
}

@test "channel: refuses unusable locations and file names" {
    local fields
    for fields in '{"path":"p/.."}' '{"path":"p/.hidden"}' '{"path":"p/a b.tar.gz"}' '{"path":"p/"}' '{"path":null}' \
        '{"bucket":"-o"}' '{"type":"http","url":"file:///etc/passwd"}' '{"type":"http","url":"-o/etc/cron.d/x"}' \
        '{"type":"local","directory":"relative/dir"}' '{"type":"local"}' '{"type":"ftp"}' \
        '{"target_dir":"a\nb"}' '{"target_dir":["x"]}'; do
        _artifact "$fields"
        [ "$status" -ne 0 ] || { echo "accepted: $fields"; return 1; }
    done
}

@test "channel: two artifacts cannot share a file in artifact-cache" {
    # Either would put one artifact's verified archive in the other one's place.
    _artifact '{"path":"other/infra-1.tar.gz"}'
    [ "$status" -ne 0 ]
    [[ "$output" == *"already used by infra"* ]] || return 1
    _artifact '{"path":"p/infra.tar.gz"}'
    [ "$status" -ne 0 ]
    _artifact '{"path":"p/web.tar.gz"}'
    [ "$status" -eq 0 ]
}

@test "channel: refuses a document that is not a channel" {
    local doc
    for doc in '' 'not json' '[]' '{}' '{"infra":"x"}' "{$INFRA,\"artifacts\":{\"a\":1}}" "{$INFRA,\"artifacts\":[\"x\"]}"; do
        _parse "$doc"
        [ "$status" -ne 0 ]
        [[ "$output" == *"channel metadata refused"* ]] || return 1
    done
    _parse "{$INFRA}"
    [ "$status" -eq 0 ]
}

# ── policy file ───────────────────────────────────────────────────────────────

_keys() { touch "$SITE/secrets/artifact_signing_public_key.pem" "$SITE/secrets/artifact_aes_key.txt"; }

# _check ROLE TYPE SIGNED ENCRYPTED
_check() {
    _artifact_policy_load "$SITE" || return 1
    _artifact_policy_check "$@" "$SITE/secrets"
}

@test "policy: with keys on the host, unsigned, unencrypted and local are refused, with the line to add" {
    _keys
    run _check infra gcs false false
    [ "$status" -ne 0 ]
    [[ "$output" == *"infra: refused"*"signed=false"*"$POLICY"*"allow-unsigned infra"* ]] || return 1
    [[ "$output" == *"encrypted=false"*"allow-unencrypted infra"* ]] || return 1
    run _check theme https false true
    [ "$status" -ne 0 ]
    run _check plugins local true true
    [ "$status" -ne 0 ]
    [[ "$output" == *"allow-local plugins"* ]] || return 1
    run _check infra gcs true true
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "policy: each key makes only its own protection mandatory" {
    touch "$SITE/secrets/artifact_signing_public_key.pem"
    run _check api gcs true false
    [ "$status" -eq 0 ]
    run _check api gcs false true
    [ "$status" -ne 0 ]
    rm "$SITE/secrets/artifact_signing_public_key.pem"
    touch "$SITE/secrets/artifact_aes_key.txt"
    run _check api gcs true false
    [ "$status" -ne 0 ]
    run _check plugins local false false
    [ "$status" -ne 0 ]
}

@test "policy: without a signing key unsigned artifacts still install, with a loud warning" {
    run _check infra gcs false false
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING: infra: INSTALLED WITHOUT A SIGNATURE CHECK"* ]] || return 1
    run _check plugins local true true
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"* ]]
}

@test "policy: an exception covers only the artifact and protection it names" {
    _keys
    printf '# why\n\nallow-unsigned theme\nallow-unencrypted theme  # CDN file\nallow-local plugins' > "$POLICY"
    run _check theme https false false
    [ "$status" -eq 0 ]
    run _check plugins local false false
    [ "$status" -eq 0 ]
    run _check infra gcs false false
    [ "$status" -ne 0 ]
    run _check theme local false false
    [ "$status" -ne 0 ]
    run _check plugins gcs false false
    [ "$status" -ne 0 ]
}

@test "policy: a group- or world-writable policy file or directory is refused" {
    echo 'allow-unsigned theme' > "$POLICY"
    chmod 664 "$POLICY"
    run _artifact_policy_load "$SITE"
    [ "$status" -ne 0 ]
    [[ "$output" == *"refused"*"must belong to root"* ]] || return 1
    chmod 602 "$POLICY"
    run _artifact_policy_load "$SITE"
    [ "$status" -ne 0 ]
    chmod 644 "$POLICY"
    chmod 777 "$DH_ARTIFACT_POLICY_DIR"
    run _artifact_policy_load "$SITE"
    [ "$status" -ne 0 ]
    chmod 755 "$DH_ARTIFACT_POLICY_DIR"
    run _artifact_policy_load "$SITE"
    [ "$status" -eq 0 ]
}

@test "policy: a file of another user, or a symlink, is refused" {
    echo 'allow-unsigned theme' > "$POLICY"
    _dh_secret_owner_mode() { [[ "$1" == "$POLICY" ]] && echo "4242 644" || echo "$EUID 755"; }
    run _artifact_policy_load "$SITE"
    [ "$status" -ne 0 ]
    unset -f _dh_secret_owner_mode
    source "$REPO_ROOT/lib/secret-file.sh"
    mv "$POLICY" "$BATS_TEST_TMPDIR/elsewhere"
    ln -s "$BATS_TEST_TMPDIR/elsewhere" "$POLICY"
    run _artifact_policy_load "$SITE"
    [ "$status" -ne 0 ]
}

@test "policy: a line it does not know is refused, and nothing in the file runs" {
    local line
    for line in 'allow-everything theme' 'allow-unsigned' 'allow-unsigned a b' 'allow-unsigned *' \
        "touch $BATS_TEST_TMPDIR/ran" "\$(touch $BATS_TEST_TMPDIR/ran)"; do
        echo "$line" > "$POLICY"
        run _artifact_policy_load "$SITE"
        [ "$status" -ne 0 ]
        [[ "$output" == *"has a line that is not"* ]] || return 1
    done
    [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

@test "policy: sites with the same directory name do not share a policy" {
    mkdir -p "$BATS_TEST_TMPDIR/prod/compose" "$BATS_TEST_TMPDIR/uat/compose"
    [ "$(_artifact_site_key "$BATS_TEST_TMPDIR/prod/compose")" != "$(_artifact_site_key "$BATS_TEST_TMPDIR/uat/compose")" ]
}

# ── _artifact_extract_path ────────────────────────────────────────────────────

@test "target_dir: a relative path, and one leading and trailing slash, stay inside the site" {
    [ "$(_artifact_extract_path "$SITE" wp-content/themes/custom)" = "$SITE/wp-content/themes/custom" ]
    [ "$(_artifact_extract_path "$SITE" /ESCAPE-TEST/)" = "$SITE/ESCAPE-TEST" ]
    [ ! -e "$SITE/ESCAPE-TEST" ]
}

@test "target_dir: .., ., empty parts and the site root are refused" {
    local target
    for target in '../ESCAPE-TEST' 'a/../../x' 'a/..' '..' '.' './a' '/' '//etc' 'a//b' ''; do
        run _artifact_extract_path "$SITE" "$target"
        [ "$status" -ne 0 ] || { echo "accepted: $target"; return 1; }
        [[ "$output" == *"FATAL: target_dir"* ]] || return 1
    done
}

@test "target_dir: a symlink that leaves the site is refused, one inside it is followed" {
    mkdir -p "$BATS_TEST_TMPDIR/outside" "$SITE/real"
    ln -s "$BATS_TEST_TMPDIR/outside" "$SITE/out"
    ln -s real "$SITE/in"
    run _artifact_extract_path "$SITE" out/sub
    [ "$status" -ne 0 ]
    [ "$(_artifact_extract_path "$SITE" in/sub)" = "$SITE/real/sub" ]
}

@test "target_dir: the updater's own paths are refused, by symlink too" {
    local target
    ln -s secrets "$SITE/theme"
    for target in secrets secrets/x artifact-cache .env infra/hooks theme; do
        run _artifact_extract_path "$SITE" "$target"
        [ "$status" -ne 0 ] || { echo "accepted: $target"; return 1; }
    done
}

@test "target_dir: an archive that would write through an existing symlink is refused" {
    local src="$BATS_TEST_TMPDIR/src"
    mkdir -p "$BATS_TEST_TMPDIR/outside" "$SITE/theme" "$src/x"
    echo evil > "$src/x/evil"
    tar -czf "$BATS_TEST_TMPDIR/a.tar.gz" -C "$src" .
    run _artifact_extract_path "$SITE" theme "$BATS_TEST_TMPDIR/a.tar.gz"
    [ "$status" -eq 0 ]
    ln -s "$BATS_TEST_TMPDIR/outside" "$SITE/theme/x"
    run _artifact_extract_path "$SITE" theme "$BATS_TEST_TMPDIR/a.tar.gz"
    [ "$status" -ne 0 ]
    echo "not a tar" > "$BATS_TEST_TMPDIR/bad.tar.gz"
    run _artifact_extract_path "$SITE" theme2 "$BATS_TEST_TMPDIR/bad.tar.gz"
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot be read"* ]]
}

@test "target_dir: an archive member with .. is refused" {
    python3 - "$BATS_TEST_TMPDIR/dots.tar.gz" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    info = tarfile.TarInfo("../evil")
    info.size = 1
    t.addfile(info, io.BytesIO(b"x"))
PY
    run _artifact_extract_path "$SITE" theme "$BATS_TEST_TMPDIR/dots.tar.gz"
    [ "$status" -ne 0 ]
}
