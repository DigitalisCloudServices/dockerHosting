#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Install host-level observability agent
#
# Pluggable: a single installer that dispatches to provider-specific
# templates in templates/observability/<provider>.*
#
# Today only "newrelic" is supported. Adding another provider:
#   1. Drop templates/observability/<provider>.compose.template
#   2. Drop templates/observability/<provider>.egress (one FQDN per line)
#   3. Drop templates/observability/<provider>.validate.sh (key validator;
#      it reads the key on stdin and gets the endpoint as $1)
#   4. Add the name to SUPPORTED_PROVIDERS below
#
# Singleton per host. Lifecycle managed by systemd, not by any site's
# compose stack. Sites MUST NOT run their own copy of the agent — two
# agents on one host double-count host metrics.
#
# Usage:
#   install-observability.sh --provider=<name> --observability-key-file=<file>
#       [--observability-endpoint=<url>] [--force]
#
# --observability-key-file=FILE  The key is the first line of FILE. FILE must
#     be a regular file (not a symlink) owned by root with no group/other
#     permission bits (chmod 600). setup.sh always passes the key this way.
# --observability-key=KEY        Deprecated: the key is on the command line,
#     where `ps` shows it to every user. Still accepted, with a warning.
#     Giving both flags is an error.
#
# The key never reaches another command's argv: the validator reads it on
# stdin and the env file is written with printf, a bash built-in.
#############################################

set -euo pipefail

SUPPORTED_PROVIDERS="newrelic opentelemetry"

# Environment-overridable paths (tests redirect to temp dirs)
OBS_ETC_DIR="${OBS_ETC_DIR:-/etc/observability}"
OBS_OPT_DIR="${OBS_OPT_DIR:-/opt/observability}"
OBS_SYSTEMD_DIR="${OBS_SYSTEMD_DIR:-/etc/systemd/system}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="${TEMPLATE_DIR:-$(dirname "$SCRIPT_DIR")/templates}"
OBS_TEMPLATE_DIR="$TEMPLATE_DIR/observability"

# shellcheck source=lib/secret-file.sh
source "$(dirname "$SCRIPT_DIR")/lib/secret-file.sh"

PROVIDER=""
KEY=""
KEY_FILE=""
KEY_ON_ARGV=false
ENDPOINT=""
FORCE=false

for arg in "$@"; do
    case "$arg" in
        --provider=*) PROVIDER="${arg#*=}" ;;
        --observability-key=*) KEY="${arg#*=}" KEY_ON_ARGV=true ;;
        --observability-key-file=*) KEY_FILE="${arg#*=}" ;;
        --observability-endpoint=*) ENDPOINT="${arg#*=}" ;;
        --force) FORCE=true ;;
    esac
done

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# ── argument validation ─────────────────────────────────────────────────────

# Sets KEY from --observability-key-file= (checked by dh_read_secret_file), or
# warns that the deprecated --observability-key= left it visible in ps.
# Giving both is an error. Usage: read_key
read_key() {
    if [[ -n "$KEY_FILE" && "$KEY_ON_ARGV" == true ]]; then
        log_error "Use either --observability-key= or --observability-key-file=, not both"
        exit 1
    fi
    if [[ -n "$KEY_FILE" ]]; then
        dh_read_secret_file "$KEY_FILE" KEY "observability key" || exit 1
    elif [[ "$KEY_ON_ARGV" == true ]]; then
        log_warn "--observability-key= puts the key on the command line, where ps shows it to every user; use --observability-key-file=FILE (chmod 600)"
    fi
}

# Checks provider, templates, key and endpoint; exits 1 on the first problem.
# Usage: validate_args
validate_args() {
    if [[ -z "$PROVIDER" ]]; then
        log_error "Missing --provider=<name>. Supported: ${SUPPORTED_PROVIDERS}"
        exit 1
    fi

    if ! echo "$SUPPORTED_PROVIDERS" | tr ' ' '\n' | grep -qx "$PROVIDER"; then
        log_error "Unknown provider '$PROVIDER'. Supported: ${SUPPORTED_PROVIDERS}"
        exit 1
    fi

    local compose_tmpl="$OBS_TEMPLATE_DIR/${PROVIDER}.compose.template"
    local egress_tmpl="$OBS_TEMPLATE_DIR/${PROVIDER}.egress"
    local validate_tmpl="$OBS_TEMPLATE_DIR/${PROVIDER}.validate.sh"

    for f in "$compose_tmpl" "$egress_tmpl" "$validate_tmpl"; do
        if [[ ! -f "$f" ]]; then
            log_error "Missing template: $f"
            exit 1
        fi
    done

    read_key
    if [[ -z "$KEY" ]]; then
        log_error "Missing --observability-key-file=<file> (or the deprecated --observability-key=<key>)"
        exit 1
    fi

    # Providers that require a second value (endpoint URL).
    case "$PROVIDER" in
        opentelemetry)
            if [[ -z "$ENDPOINT" ]]; then
                log_error "Provider '$PROVIDER' requires --observability-endpoint=<url>"
                exit 1
            fi
            ;;
    esac

    # The validator reads the key on stdin (printf is a built-in, so the key
    # is on no argv) and gets the endpoint, which is not secret, as $1.
    if ! printf '%s' "$KEY" | bash "$validate_tmpl" "$ENDPOINT"; then
        # validator prints its own error
        exit 1
    fi
}

# ── per-provider env file rendering ─────────────────────────────────────────

# Render the deterministic content of /etc/observability/<provider>.env to
# stdout. Used for both writing the file and comparing it during the
# idempotency check. New providers add a case arm here.
render_env_content() {
    case "$PROVIDER" in
        newrelic)
            printf 'NRIA_LICENSE_KEY=%s\n' "$KEY"
            # Set here rather than in the compose template: a compose
            # `environment:` entry always beats `env_file:`, and the template's
            # "${HOSTNAME}" resolved to empty because HOSTNAME is a bash
            # internal that is never exported, so the agent reported with no
            # display name. hostname -f is stable, so this stays idempotent.
            printf 'NRIA_DISPLAY_NAME=%s\n' "$(hostname -f 2> /dev/null || hostname)"
            ;;
        opentelemetry)
            printf 'OTLP_ENDPOINT=%s\n' "$ENDPOINT"
            printf 'OTLP_AUTH_HEADER=%s\n' "$KEY"
            ;;
        *)
            log_error "No env content rendering configured for provider '$PROVIDER'"
            exit 1
            ;;
    esac
}

# ── idempotency check ───────────────────────────────────────────────────────

# Managed per-provider files beyond the compose file, one "<template> <dest>"
# pair per line; <dest> is relative to $OBS_OPT_DIR/<provider>/. The compose
# template bind-mounts each <dest>, so the two lists must agree.
managed_extras() {
    case "$PROVIDER" in
        newrelic)
            echo "newrelic.docker-config.yml integrations.d/docker-config.yml"
            echo "newrelic.infra.yml newrelic-infra.yml"
            echo "newrelic.nri-mysql-docker.sh nri-mysql-docker.sh"
            # Log forwarder (the fluent-bit service). setup-slowlog-forwarding.sh
            # adds a site's pipelines to fluent-bit/pipelines/ beside the placeholder.
            echo "newrelic.fluent-bit.conf fluent-bit/fluent-bit.conf"
            echo "newrelic.fluent-bit.placeholder.conf fluent-bit/pipelines/00-placeholder.conf"
            echo "newrelic.slowlog.lua fluent-bit/mariadb-slowlog.lua"
            echo "newrelic.slowlog.parsers.conf fluent-bit/mariadb-slowlog.parsers.conf"
            ;;
    esac
}

# Returns 0 if the existing install matches the requested state and we can exit.
already_configured() {
    [[ "$FORCE" == true ]] && return 1

    local env_file="$OBS_ETC_DIR/${PROVIDER}.env"
    local provider_file="$OBS_ETC_DIR/provider"
    local compose_file="$OBS_OPT_DIR/${PROVIDER}/docker-compose.yml"

    [[ -f "$env_file" ]] || return 1
    [[ -f "$provider_file" ]] || return 1
    [[ -f "$compose_file" ]] || return 1

    # Provider must match
    [[ "$(cat "$provider_file" 2> /dev/null)" == "$PROVIDER" ]] || return 1

    # Env content (all values) must match
    local expected actual
    expected="$(render_env_content)"
    actual="$(cat "$env_file" 2> /dev/null || true)"
    [[ "$expected" == "$actual" ]] || return 1

    # Deployed managed files must match their templates. Without this a
    # template change never reached an already-configured host unless the
    # operator knew to pass --force (c2a355a's ingest filters sat undeployed
    # on production until 2026-09-19).
    cmp -s "$OBS_TEMPLATE_DIR/${PROVIDER}.compose.template" "$compose_file" || return 1
    local tmpl dest
    while read -r tmpl dest; do
        cmp -s "$OBS_TEMPLATE_DIR/$tmpl" "$OBS_OPT_DIR/$PROVIDER/$dest" || return 1
    done < <(managed_extras)

    # Service must be active
    systemctl is-active --quiet observability-agent.service 2> /dev/null || return 1

    return 0
}

# ── write configs ───────────────────────────────────────────────────────────

write_dirs() {
    install -d -m 700 -o root -g root "$OBS_ETC_DIR"
    install -d -m 755 -o root -g root "$OBS_OPT_DIR"
    install -d -m 755 -o root -g root "$OBS_OPT_DIR/$PROVIDER"
    case "$PROVIDER" in
        newrelic)
            # Site integration configs, and site secrets they reference;
            # both are bind-mounted by the compose template.
            install -d -m 755 -o root -g root "$OBS_OPT_DIR/$PROVIDER/integrations.d"
            # Log forwarder config and its per-site pipelines (mounted read-only),
            # and the tail read offsets it keeps across restarts.
            install -d -m 755 -o root -g root "$OBS_OPT_DIR/$PROVIDER/fluent-bit/pipelines"
            install -d -m 700 -o root -g root "$OBS_OPT_DIR/$PROVIDER/fluent-bit-state"
            install -d -m 700 -o root -g root "$OBS_ETC_DIR/newrelic.d"
            ;;
    esac
}

write_provider_marker() {
    local provider_file="$OBS_ETC_DIR/provider"
    local tmp="${provider_file}.tmp"
    printf '%s\n' "$PROVIDER" > "$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$provider_file"
}

write_env_file() {
    local env_file="$OBS_ETC_DIR/${PROVIDER}.env"
    local tmp="${env_file}.tmp"

    # Atomic write — tmp file inherits umask, then we lock it down before moving
    touch "$tmp"
    chmod 600 "$tmp"
    chown root:root "$tmp"
    render_env_content > "$tmp"
    mv -f "$tmp" "$env_file"
    chmod 600 "$env_file"

    log_info "Wrote $env_file (mode 600, root:root)"
}

write_compose_file() {
    local src="$OBS_TEMPLATE_DIR/${PROVIDER}.compose.template"
    local dst="$OBS_OPT_DIR/${PROVIDER}/docker-compose.yml"
    cp "$src" "$dst"
    chmod 644 "$dst"
    log_info "Wrote $dst"
}

# Per-provider extra config files (beyond the compose file). Operators are
# expected to edit the deployed copy in /opt/observability/<provider>/ rather
# than the shipped template, so we only write these on first install or when
# --force is set.
write_provider_extras() {
    # Managed extras: always rewritten and compared by already_configured,
    # like the compose file, because the compose template bind-mounts them
    # and fails to start without them.
    local tmpl dest
    while read -r tmpl dest; do
        if [[ ! -f "$OBS_TEMPLATE_DIR/$tmpl" ]]; then
            log_error "Missing template: $OBS_TEMPLATE_DIR/$tmpl"
            exit 1
        fi
        cp "$OBS_TEMPLATE_DIR/$tmpl" "$OBS_OPT_DIR/$PROVIDER/$dest"
        chmod 644 "$OBS_OPT_DIR/$PROVIDER/$dest"
        log_info "Wrote $OBS_OPT_DIR/$PROVIDER/$dest"
    done < <(managed_extras)

    # Operator-preserved extras.
    case "$PROVIDER" in
        opentelemetry)
            local src="$OBS_TEMPLATE_DIR/opentelemetry.collector-config.yaml.template"
            local dst="$OBS_OPT_DIR/opentelemetry/config.yaml"
            if [[ ! -f "$dst" || "$FORCE" == true ]]; then
                if [[ ! -f "$src" ]]; then
                    log_error "Missing template: $src"
                    exit 1
                fi
                cp "$src" "$dst"
                chmod 644 "$dst"
                log_info "Wrote $dst (collector pipeline config)"
            else
                log_info "Preserved existing $dst (use --force=observability to overwrite)"
            fi
            ;;
    esac
}

# For providers whose egress FQDN is not statically known (e.g. OpenTelemetry,
# where the back-end is operator-supplied), materialise a runtime egress file
# at /etc/observability/<provider>.egress. configure-observability-egress.sh
# and the refresh service prefer that file over the shipped template.
write_runtime_egress() {
    case "$PROVIDER" in
        opentelemetry)
            local host="$ENDPOINT"
            host="${host#*://}" # strip scheme
            host="${host%%/*}"  # strip path
            host="${host%%:*}"  # strip port
            if [[ -z "$host" ]]; then
                log_error "Failed to derive FQDN from endpoint: $ENDPOINT"
                exit 1
            fi
            local dst="$OBS_ETC_DIR/${PROVIDER}.egress"
            local tmp="${dst}.tmp"
            {
                printf '# Runtime egress allowlist for provider %s\n' "$PROVIDER"
                printf '# Derived from --observability-endpoint=%s\n' "$ENDPOINT"
                printf '# Rewritten by install-observability.sh on each run.\n'
                printf '%s\n' "$host"
            } > "$tmp"
            chmod 644 "$tmp"
            mv -f "$tmp" "$dst"
            log_info "Wrote $dst (FQDN: $host)"
            ;;
    esac
}

# Provider switching: if a previous provider is installed, tear down its
# compose stack before we overwrite /etc/observability/provider. The generic
# systemd unit's ExecStop reads the provider marker at stop time, so once the
# marker is overwritten the old stack would never get stopped by systemd.
stop_previous_provider() {
    local provider_file="$OBS_ETC_DIR/provider"
    [[ -f "$provider_file" ]] || return 0

    local prev
    prev="$(cat "$provider_file" 2> /dev/null || true)"
    [[ -z "$prev" ]] && return 0
    [[ "$prev" == "$PROVIDER" ]] && return 0

    local prev_compose="$OBS_OPT_DIR/${prev}/docker-compose.yml"
    if [[ ! -f "$prev_compose" ]]; then
        log_warn "Previous provider '$prev' marker found but no compose file at $prev_compose"
        return 0
    fi

    log_info "Switching provider: $prev → $PROVIDER. Stopping previous stack..."
    docker compose -f "$prev_compose" down --remove-orphans 2> /dev/null ||
        log_warn "Failed to stop previous provider stack cleanly — continuing"
}

write_systemd_unit() {
    local src="$TEMPLATE_DIR/observability-agent.service.template"
    local dst="$OBS_SYSTEMD_DIR/observability-agent.service"
    if [[ ! -f "$src" ]]; then
        log_error "Missing systemd template: $src"
        exit 1
    fi
    cp "$src" "$dst"
    chmod 644 "$dst"
    log_info "Wrote $dst"
}

# ── lifecycle ───────────────────────────────────────────────────────────────

start_service() {
    log_info "Reloading systemd and starting observability-agent.service..."
    systemctl daemon-reload
    if systemctl is-active --quiet observability-agent.service 2> /dev/null; then
        systemctl restart observability-agent.service
    else
        systemctl enable --now observability-agent.service
    fi
}

# Poll up to 60s for the container to be running and (where applicable) healthy.
verify_running() {
    local container="newrelic-infra"
    case "$PROVIDER" in
        newrelic) container="newrelic-infra" ;;
        opentelemetry) container="otel-collector" ;;
    esac

    log_info "Waiting up to 60s for $container to be running..."
    local i=0
    while ((i < 60)); do
        local state
        state=$(docker inspect "$container" --format '{{.State.Status}}' 2> /dev/null || true)
        if [[ "$state" == "running" ]]; then
            local health
            health=$(docker inspect "$container" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2> /dev/null || echo "none")
            log_info "Container $container is running (health: $health)"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    log_warn "Container $container did not reach running state within 60s"
    log_warn "Check: docker logs $container"
    log_warn "Check: journalctl -u observability-agent.service --no-pager -n 50"
    return 1
}

configure_egress() {
    local egress_script="$SCRIPT_DIR/configure-observability-egress.sh"
    if [[ ! -x "$egress_script" ]]; then
        log_warn "Egress script not executable at $egress_script — skipping firewall config"
        log_warn "Outbound traffic to provider endpoints may be blocked by ufw"
        return 0
    fi

    log_info "Configuring egress allowlist for provider '$PROVIDER'..."
    local -a extra_args=()
    [[ "$FORCE" == true ]] && extra_args+=("--force")
    bash "$egress_script" --provider="$PROVIDER" "${extra_args[@]}"
}

# ── main ────────────────────────────────────────────────────────────────────

main() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "This script must be run as root"
        exit 1
    fi

    validate_args

    if already_configured; then
        log_info "Observability agent for '$PROVIDER' already configured and running — skipping (use --force to reconfigure)"
        exit 0
    fi

    log_info "Installing observability agent: provider=$PROVIDER"

    write_dirs
    stop_previous_provider
    write_provider_marker
    write_env_file
    write_compose_file
    write_provider_extras
    write_runtime_egress
    write_systemd_unit
    configure_egress
    start_service
    verify_running || true

    echo ""
    log_info "════════════════════════════════════════════"
    log_info "Observability agent installed: $PROVIDER"
    log_info "════════════════════════════════════════════"
    echo ""
    echo "  Provider:     $PROVIDER"
    echo "  Config:       $OBS_ETC_DIR/${PROVIDER}.env (root-only, mode 600)"
    echo "  Compose:      $OBS_OPT_DIR/${PROVIDER}/docker-compose.yml"
    echo "  Systemd unit: observability-agent.service"
    echo ""
    echo "  Status:       systemctl status observability-agent"
    echo "  Logs:         journalctl -u observability-agent -n 50"
    case "$PROVIDER" in
        newrelic)
            echo "  Agent logs:   docker logs newrelic-infra"
            echo "  Log forwarder logs: docker logs newrelic-fluent-bit"
            echo ""
            echo "  Host should appear in New Relic (EU region) within ~2 minutes."
            echo "  Filter by custom attribute: managed_by = dockerHosting"
            ;;
        opentelemetry)
            echo "  Agent logs:   docker logs otel-collector"
            echo "  Health probe: curl -fsS http://127.0.0.1:13133/"
            echo ""
            echo "  Collector exports to: $ENDPOINT"
            echo "  Customise pipeline:   $OBS_OPT_DIR/opentelemetry/config.yaml"
            ;;
    esac
    echo ""
    log_warn "Sites on this host MUST NOT run their own copy of the agent."
    log_warn "Two agents = double-counted host metrics + duplicate container reports."
    echo ""
}

# Allow sourcing for tests
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
