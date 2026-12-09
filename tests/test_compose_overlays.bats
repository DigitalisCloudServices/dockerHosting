#!/usr/bin/env bats
# Overlay selection in lib/update-site.sh: each VelaAir opt-in marker under
# secrets/ adds its compose overlay to COMPOSE_FILE, so an updater run keeps
# the overlays the velaair CLI enabled instead of collapsing to the base file.
# A hook records the COMPOSE_FILE it inherits; no GCS or Docker is touched.

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
UPDATE_SITE="${REPO_ROOT}/lib/update-site.sh"

setup() {
    PROJ="$BATS_TEST_TMPDIR/site"
    mkdir -p "${PROJ}/infra/secrets" "${PROJ}/infra/hooks" "${PROJ}/secrets" "${PROJ}/artifact-cache"
    cat > "${PROJ}/.env" <<'ENV'
GCS_BUCKET=gs://fake-bucket
RELEASE_CHANNEL=main-latest
INFRA_HASH=aabbccdd1122
INFRA_ARTIFACT=./artifact-cache/infra-aabbccdd1122.tar.gz
ENV
    echo '{}' > "${PROJ}/secrets/gcs_service_account.json"
    cat > "${PROJ}/infra/lifecycle-hooks.json" <<'EOF2'
{"version":"1","hooks":[{"script":"infra/hooks/record.sh","trigger":"update","phase":"post-start"}]}
EOF2
    LOG="$BATS_TEST_TMPDIR/compose-file.log"
    printf '#!/bin/bash\nprintf "%%s\\n" "${COMPOSE_FILE}" > "%s"\n' "$LOG" > "${PROJ}/infra/hooks/record.sh"
    chmod +x "${PROJ}/infra/hooks/record.sh"
}

_compose_file() {
    run bash "$UPDATE_SITE" "$PROJ" --skip-artifact-download --always-run-hooks
    [ "$status" -eq 0 ]
    cat "$LOG"
}

@test "overlays: no markers → base compose only" {
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml" ]
}

@test "overlays: dr-source marker adds docker-compose.dr-source.yml (VelaAir F1543)" {
    touch "${PROJ}/secrets/dr-source-enabled"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.dr-source.yml" ]
}

@test "overlays: vault-kms marker adds docker-compose.vault-kms.yml (VelaAir F2394)" {
    touch "${PROJ}/secrets/vault-kms-enabled"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.vault-kms.yml" ]
}

@test "overlays: vault-openbao marker adds docker-compose.openbao.yml (VelaAir F2396)" {
    touch "${PROJ}/secrets/vault-openbao"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.openbao.yml" ]
}

@test "overlays: vault-kms comes before vault-openbao (VelaAir F2394, F2396)" {
    touch "${PROJ}/secrets/vault-kms-enabled" "${PROJ}/secrets/vault-openbao"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.vault-kms.yml:${PROJ}/docker-compose.openbao.yml" ]
}

@test "overlays: replica, wireguard and dr-source markers combine in order" {
    touch "${PROJ}/secrets/mariadb-replica-enabled" "${PROJ}/secrets/wireguard-enabled" "${PROJ}/secrets/dr-source-enabled"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.replicas.yml:${PROJ}/docker-compose.wireguard.yml:${PROJ}/docker-compose.dr-source.yml" ]
}

@test "overlays: apisix marker adds docker-compose.apisix.yml (VelaAir F2397)" {
    touch "${PROJ}/secrets/apisix-enabled"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.apisix.yml" ]
}

@test "overlays: apisix comes after dr-source and before the devhost overlays" {
    touch "${PROJ}/secrets/dr-source-enabled" "${PROJ}/secrets/apisix-enabled" "${PROJ}/secrets/devhost-enabled"
    touch "${PROJ}/docker-compose.dev.yml" "${PROJ}/docker-compose.devhost-inner.yml"
    [ "$(_compose_file)" = "${PROJ}/docker-compose.yml:${PROJ}/docker-compose.dr-source.yml:${PROJ}/docker-compose.apisix.yml:${PROJ}/docker-compose.dev.yml:${PROJ}/docker-compose.devhost-inner.yml" ]
}
