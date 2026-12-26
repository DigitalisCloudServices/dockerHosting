#!/bin/bash

#############################################
# dockerHosting - Server Setup Script
#
# Purpose: Bootstrap a fresh Debian Trixie server
# - Installs basic system packages
# - Clones dockerHosting repository
# - Runs full setup from repository scripts
#############################################

set -e # Exit on error

# Ensure sbin directories are in PATH (may be missing when invoked via sudo/curl|bash)
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --help / -h: print usage immediately, before any privilege escalation
for _arg in "$@"; do
    case "$_arg" in
        --help | -h)
            _help_requested=1
            break
            ;;
    esac
done

# Auto-elevate to root if not already running as root (except for --help).
# Skipped when the file is sourced (the bats tests source it to call the
# option/config functions without running main).
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]] && [ "$EUID" -ne 0 ] && [ -z "${_help_requested:-}" ]; then
    echo "This script requires root privileges. Re-running with sudo..."
    exec sudo "$0" "$@"
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configuration
DOCKERHOSTING_REPO="https://github.com/DigitalisCloudServices/dockerHosting.git"
DOCKERHOSTING_DIR="/opt/dockerHosting"

# Display usage / help text
show_help() {
    cat << 'EOF'
Usage: setup.sh [OPTIONS]

Bootstrap a Debian Trixie server: installs Docker, Traefik, firewall, and
the dockerHosting security baseline, then runs full hardening.

OPTIONS
  --update                    Pull latest dockerHosting repo and exit (no setup run).
  --report                    Run host audit report and exit (no mutations).
  --force                     Force re-run every setup step, even if already configured.
  --force=step1,step2,...     Force only the named step(s). Valid steps:
                                fstab, packages, docker, traefik, firewall, kernel,
                                ntp, audit, auto-updates, harden-docker, apparmor,
                                pam, aide, shm, fail2ban, email, bootloader, usb,
                                ssh, mfa, observability, security-events
                                (fstab always runs; it changes nothing once done)
  --userns-remap=yes|no       Answer the Docker user-namespace remapping prompt
                                up front. Use 'no' for stacks that need host
                                device access (e.g. USB passthrough).
  --skip=step1,step2,...      Skip the named step(s) entirely. Uses the same step
                                names as --force. Useful for container environments
                                where host-level steps (ntp, apparmor, bootloader,
                                usb, ssh, mfa) do not apply.

Optional observability (opt-in, default OFF)
  --observability=PROVIDER    Enable the host-level observability agent. Valid
                              values: 'newrelic' or 'opentelemetry'. The agent
                              is a singleton per host — sites MUST NOT run their
                              own copy. To add another provider, drop templates
                              into templates/observability/ (see README).
  --observability-key=KEY     Licence/API key for the chosen provider. Required
                              when --observability is set (or use
                              --observability-key-file=, preferred: a key on the
                              command line is visible in ps). For
                              'opentelemetry' this is the OTLP Authorization
                              header value (e.g. "Bearer xxx"). Stored at
                              /etc/observability/<provider>.env (mode 600).
                              setup.sh hands it to install-observability.sh in a
                              private temporary file, never on its argv.
  --observability-endpoint=URL
                              OTLP/HTTPS back-end URL. Required when
                              --observability=opentelemetry; ignored otherwise.
                              The host part is added to the egress allowlist.

  --newrelic                  Back-compat alias for --observability=newrelic.
  --newrelic-key=KEY          Back-compat alias for --observability-key=KEY.

  --local-dir=PATH            Use PATH as the dockerHosting scripts directory
                              instead of cloning/pulling from the remote. Skips
                              the git clone and git pull steps entirely. Intended
                              for testing local changes before pushing to the
                              remote (e.g. bind-mounted dev containers).

UNATTENDED RUNS
  --config=FILE               Read DH_* settings from FILE, one KEY=VALUE per
                              line. FILE is parsed, never sourced or eval'd:
                              only lines starting DH_<NAME>= or
                              HOST_<host>_DH_<NAME>= are used; comments, blank
                              lines and other keys are ignored. A value is
                              everything after the first '=', taken literally
                              (one pair of surrounding quotes is stripped).
                              Precedence: CLI flag > environment variable >
                              HOST_<host>_DH_<NAME> > DH_<NAME>, where <host> is
                              `hostname -s` lowercased, non-alphanumerics -> '_'.
                              Secrets are refused in FILE: use the *_FILE keys.
  --non-interactive           Never prompt (same as DH_NONINTERACTIVE=1). Each
                              question takes its answer from a DH_* key or a
                              safe default; a question with neither stops the
                              run before any step runs, naming the key.
  --observability-key-file=PATH
                              Read the observability key from the first line of
                              PATH instead of the command line. PATH must be
                              owned by root and have no group/other permissions.
                              The path, not the key, is passed on to
                              install-observability.sh.

  Config keys (all optional unless marked):
    DH_SKIP, DH_FORCE          as --skip= / --force= (DH_FORCE=all forces all)
    DH_USERNS_REMAP            as --userns-remap= (yes|no)
    DH_OBSERVABILITY, DH_OBSERVABILITY_ENDPOINT, DH_OBSERVABILITY_KEY_FILE
                               as --observability= / -endpoint= / -key-file=
    DH_SECURITY_EVENTS_ENDPOINT, DH_SECURITY_EVENTS_KEY_FILE
                               send host security events (SSH, sudo, fail2ban,
                               audit) to this OTLP https URL; off unless set. The
                               root-only file's first line is "Header: value"
    DH_SECURITY_EVENTS_PROTOCOL  http (default) or grpc
  Prompt answers (yes|no unless shown)                 non-interactive default
    DH_ALLOW_NON_DEBIAN          continue on a non-Debian OS   no (abort)
    DH_REPO_UPDATE               git pull an existing checkout yes
    DH_REPO_RECLONE              re-clone a non-git directory  no
    DH_EMAIL                     configure email               yes if the email
                                                               keys are complete
    DH_BOOTLOADER                GRUB password                 no ('yes' refused:
                                                               needs a typed password)
    DH_USB                       USB/removable media hardening no
    DH_SUDO_USER=<user>          add an existing user to sudo  none added
    DH_SSH_HARDEN                disable SSH password auth     REQUIRED (unless
                                                               the ssh step is skipped)
    DH_SSH_IGNORE_SOURCE_IP      never-ban your SSH source IP  no
    DH_SSH_IGNORE_PRIVATE_RANGES never-ban RFC1918 ranges      no
    DH_SSH_ALLOW_RSA             accept RSA SSH keys (warned)  yes (set no once
                                                               every key is Ed25519)
    DH_MFA                       SSH TOTP second factor        no
    DH_TRAEFIK_MIGRATE_NGINX     1|2|3 = migrate|skip|abort    REQUIRED only when
                                                               nginx is installed
    DH_TRAEFIK_DASHBOARD_ACCESS  blocked|any|<IPv4[/cidr]>     blocked
    DH_TRAEFIK_SNI_STRICT        refuse no/unknown-SNI TLS     no
  Email (scripts/setup-email.sh): DH_EMAIL_TO, DH_EMAIL_FROM, DH_SMTP_HOST,
    DH_SMTP_PORT (587), DH_SMTP_AUTH (on|off), DH_SMTP_USER,
    DH_SMTP_PASSWORD_FILE (root-only file), DH_SMTP_TLS (on|off)
  Every DH_* value is exported to the step scripts, which read their own keys
  (e.g. DH_DOCKER_DATA_ROOT, DH_SHM_SIZE, DH_FIREWALL_INBOUND_PORTS).
  Note: `sudo` drops environment variables; run as root or use the file.

EXAMPLES
  sudo ./setup.sh
  sudo ./setup.sh --config=/etc/dockerhosting.env --non-interactive
  sudo ./setup.sh --observability=newrelic --observability-key=\$NR_KEY
  sudo ./setup.sh --observability=opentelemetry --observability-key="Bearer \$TOKEN" --observability-endpoint=https://otlp.example.com/otlp
  sudo ./setup.sh --force=traefik,firewall
  sudo ./setup.sh --update
  sudo ./setup.sh --report
EOF
}

# Log functions
_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log_info() { echo -e "${GREEN}[INFO]${NC}  [$(_ts)] $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC}  [$(_ts)] $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} [$(_ts)] $1"; }

# ── unattended configuration: --config / --non-interactive ──────────────────

# Settings that hold secrets: never taken from a config file.
DH_CONFIG_REFUSED_KEYS=" DH_OBSERVABILITY_KEY DH_SMTP_PASSWORD DH_HOSTNAME "

# Every yes|no answer key; checked once, up front.
DH_YESNO_KEYS="DH_ALLOW_NON_DEBIAN DH_REPO_UPDATE DH_REPO_RECLONE DH_EMAIL DH_BOOTLOADER DH_USB DH_SSH_HARDEN DH_SSH_IGNORE_SOURCE_IP DH_SSH_IGNORE_PRIVATE_RANGES DH_SSH_ALLOW_RSA DH_MFA DH_USERNS_REMAP DH_TRAEFIK_SNI_STRICT"

# Prints this host's tag for HOST_<tag>_DH_* keys: the short hostname
# (DH_HOSTNAME overrides it), lowercased, non-alphanumerics turned into '_'.
dh_host_tag() {
    local h="${DH_HOSTNAME:-}"
    [[ -n "$h" ]] || h="$(hostname -s 2> /dev/null || hostname)"
    h="${h%%.*}"
    printf '%s' "$h" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '_'
}

# Loads DH_* settings from a KEY=VALUE file without sourcing or eval'ing it.
# Fleet lines (DH_X=v) are applied first, then this host's HOST_<tag>_DH_X=v
# lines; a variable already present in the environment is never replaced.
# Usage: dh_load_config FILE
dh_load_config() {
    local file="$1" host line key value pass from_file=" " q
    local re='^(DH_[A-Z0-9_]+)=(.*)$'
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        log_error "--config file not found or not readable: $file"
        exit 1
    fi
    host="$(dh_host_tag)"
    for pass in fleet host; do
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            if [[ "$pass" == host ]]; then
                [[ -n "$host" && "$line" == "HOST_${host}_DH_"* ]] || continue
                line="${line#"HOST_${host}_"}"
            fi
            [[ "$line" =~ $re ]] || continue
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if [[ "$DH_CONFIG_REFUSED_KEYS" == *" $key "* ]]; then
                log_warn "Ignoring $key in $file: secrets and the host tag are not read from config files"
                continue
            fi
            # The environment wins over the file.
            if [[ -n "${!key+x}" && "$from_file" != *" $key "* ]]; then
                continue
            fi
            # Strip one pair of surrounding quotes; the rest is literal.
            if [[ ${#value} -ge 2 ]]; then
                q="${value:0:1}"
                if [[ ("$q" == '"' || "$q" == "'") && "${value: -1}" == "$q" ]]; then
                    value="${value:1:${#value}-2}"
                fi
            fi
            printf -v "$key" '%s' "$value"
            export "${key?}"
            from_file+="$key "
        done < "$file"
    done
}

# Fails unless KEY is unset/empty or one of the listed words.
# Usage: dh_require_choice KEY word...
dh_require_choice() {
    local key="$1" val w
    shift
    val="${!key:-}"
    [[ -z "$val" ]] && return 0
    for w in "$@"; do
        [[ "$val" == "$w" ]] && return 0
    done
    log_error "$key must be one of: $* (got '$val')"
    exit 1
}

# Answers a yes/no question. A value in KEY wins; in non-interactive mode the
# unattended default is used; otherwise the operator is asked as before.
# Usage: dh_confirm KEY PROMPT INTERACTIVE_DEFAULT(yes|no) UNATTENDED_DEFAULT(yes|no)
dh_confirm() {
    local key="$1" prompt="$2" interactive_default="$3" unattended_default="$4" val
    val="${!key:-}"
    if [[ -n "$val" ]]; then
        log_info "$key=$val (from config/environment)"
        [[ "$val" == yes ]]
        return
    fi
    if [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
        log_info "Non-interactive: $key not set, using default '$unattended_default'"
        [[ "$unattended_default" == yes ]]
        return
    fi
    read -p "$prompt" -n 1 -r
    echo ""
    if [[ "$interactive_default" == yes ]]; then
        [[ ! $REPLY =~ ^[Nn]$ ]]
    else
        [[ $REPLY =~ ^[Yy]$ ]]
    fi
}

# Prints the email keys still missing for an unattended scripts/setup-email.sh
# run (nothing when the set is complete). Mirrors that script's own check.
dh_email_missing_keys() {
    local missing=()
    [[ -n "${DH_EMAIL_TO:-}" ]] || missing+=(DH_EMAIL_TO)
    [[ -n "${DH_SMTP_HOST:-}" ]] || missing+=(DH_SMTP_HOST)
    if [[ "${DH_SMTP_AUTH:-on}" != off ]]; then
        [[ -n "${DH_SMTP_USER:-}" ]] || missing+=(DH_SMTP_USER)
        [[ -n "${DH_SMTP_PASSWORD_FILE:-}" ]] || missing+=(DH_SMTP_PASSWORD_FILE)
    fi
    [[ ${#missing[@]} -eq 0 ]] || echo "${missing[*]}"
}

# Prints "<uid> <octal mode>" for FILE (GNU stat first, then BSD).
_dh_owner_mode() {
    stat -c '%u %a' "$1" 2> /dev/null || stat -f '%u %Lp' "$1"
}

# Reads the observability key from the first line of FILE into OBS_KEY.
# FILE must be a regular file owned by the user running setup.sh (root in
# production) with no group/other permission bits. The key is never logged.
# These are the checks of lib/secret-file.sh (used by install-observability.sh),
# kept inline because setup.sh runs on its own before the repo is cloned.
# Keep the two in step.
dh_read_key_file() {
    local file="$1" owner mode
    if [[ ! -f "$file" || -L "$file" ]]; then
        log_error "Observability key file is not a regular file: $file"
        exit 1
    fi
    read -r owner mode <<< "$(_dh_owner_mode "$file")"
    if [[ "$owner" != "$EUID" ]]; then
        log_error "Refusing observability key file $file: must be owned by root (uid $EUID), owner is uid $owner"
        exit 1
    fi
    if [[ $((8#$mode & 8#077)) -ne 0 ]]; then
        log_error "Refusing observability key file $file: mode $mode allows group/other access (use chmod 600)"
        exit 1
    fi
    OBS_KEY=""
    IFS= read -r OBS_KEY < "$file" || true
    OBS_KEY="${OBS_KEY%$'\r'}"
    if [[ -z "$OBS_KEY" ]]; then
        log_error "Observability key file is empty: $file"
        exit 1
    fi
}

# Parses the command line, loads --config, applies the DH_* mapped keys
# where no CLI flag was given, and validates every answer value. Sets the
# globals run_full_setup uses. Usage: dh_configure "$@"
dh_configure() {
    FORCE_ALL=false
    FORCE_STEPS=""
    SKIP_STEPS=""
    OBS_PROVIDER=""
    OBS_KEY=""
    OBS_KEY_FILE=""
    OBS_ENDPOINT=""
    USERNS_REMAP_ARG=""
    local config_file="" cli_force=false cli_skip=false cli_key=false arg
    for arg in "$@"; do
        case "$arg" in
            --force) FORCE_ALL=true cli_force=true ;;
            --force=*) FORCE_STEPS="${arg#*=}" cli_force=true ;;
            --skip=*) SKIP_STEPS="${arg#*=}" cli_skip=true ;;
            --userns-remap=*) USERNS_REMAP_ARG="$arg" ;;
            --observability=*) OBS_PROVIDER="${arg#*=}" ;;
            --observability-key=*) OBS_KEY="${arg#*=}" cli_key=true ;;
            --observability-key-file=*) OBS_KEY_FILE="${arg#*=}" ;;
            --observability-endpoint=*) OBS_ENDPOINT="${arg#*=}" ;;
            --newrelic) OBS_PROVIDER="newrelic" ;;
            --newrelic-key=*) OBS_KEY="${arg#*=}" cli_key=true ;;
            --config=*) config_file="${arg#*=}" ;;
            --non-interactive) DH_NONINTERACTIVE=1 ;;
        esac
    done

    [[ -n "$config_file" ]] && dh_load_config "$config_file"

    case "${DH_NONINTERACTIVE:-}" in
        1 | yes | true)
            DH_NONINTERACTIVE=1
            export DH_NONINTERACTIVE DEBIAN_FRONTEND=noninteractive
            ;;
        "" | 0 | no | false) unset DH_NONINTERACTIVE ;;
        *)
            log_error "DH_NONINTERACTIVE must be 1 or 0 (got '$DH_NONINTERACTIVE')"
            exit 1
            ;;
    esac

    local key
    for key in $DH_YESNO_KEYS; do
        dh_require_choice "$key" yes no
    done
    dh_require_choice DH_TRAEFIK_MIGRATE_NGINX 1 2 3 yes no abort
    if [[ -n "${DH_TRAEFIK_DASHBOARD_ACCESS:-}" && "$DH_TRAEFIK_DASHBOARD_ACCESS" != blocked &&
        "$DH_TRAEFIK_DASHBOARD_ACCESS" != any &&
        ! "$DH_TRAEFIK_DASHBOARD_ACCESS" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then
        log_error "DH_TRAEFIK_DASHBOARD_ACCESS must be blocked, any or an IPv4 address/CIDR"
        exit 1
    fi

    # Mapped keys: a CLI flag beats the config/environment value.
    if [[ "$cli_force" == false && -n "${DH_FORCE:-}" ]]; then
        if [[ "$DH_FORCE" == all ]]; then FORCE_ALL=true; else FORCE_STEPS="$DH_FORCE"; fi
    fi
    [[ "$cli_skip" == false && -n "${DH_SKIP:-}" ]] && SKIP_STEPS="$DH_SKIP"
    [[ -z "$USERNS_REMAP_ARG" && -n "${DH_USERNS_REMAP:-}" ]] && USERNS_REMAP_ARG="--userns-remap=$DH_USERNS_REMAP"
    if [[ -z "$OBS_PROVIDER" && -n "${DH_OBSERVABILITY:-}" ]]; then
        if [[ ! "$DH_OBSERVABILITY" =~ ^[a-z0-9_-]+$ ]]; then
            log_error "DH_OBSERVABILITY must be a provider name such as newrelic or opentelemetry"
            exit 1
        fi
        OBS_PROVIDER="$DH_OBSERVABILITY"
    fi
    [[ -z "$OBS_ENDPOINT" && -n "${DH_OBSERVABILITY_ENDPOINT:-}" ]] && OBS_ENDPOINT="$DH_OBSERVABILITY_ENDPOINT"
    if [[ -n "$OBS_KEY_FILE" && "$cli_key" == true ]]; then
        log_error "Use either --observability-key= or --observability-key-file=, not both"
        exit 1
    fi
    [[ -z "$OBS_KEY_FILE" && "$cli_key" == false ]] && OBS_KEY_FILE="${DH_OBSERVABILITY_KEY_FILE:-}"
    if [[ "$cli_key" == true ]]; then
        log_warn "--observability-key= puts the key on setup.sh's command line, where ps shows it to every user; prefer --observability-key-file=FILE (chmod 600)"
    fi
    return 0
}

# Checks, before any step runs, that every answer the run will need is
# available, and reads the observability key file. Usage: dh_preflight
dh_preflight() {
    [[ -n "$OBS_KEY_FILE" ]] && dh_read_key_file "$OBS_KEY_FILE"

    # If a key was given but no provider, default to newrelic (back-compat
    # with --newrelic-key=... alone). If a provider was given but no key,
    # fail fast — observability install would error anyway.
    if [[ -z "$OBS_PROVIDER" && -n "$OBS_KEY" ]]; then
        OBS_PROVIDER="newrelic"
    fi
    if [[ -n "$OBS_PROVIDER" && -z "$OBS_KEY" ]]; then
        log_error "--observability=$OBS_PROVIDER requires --observability-key=<key> or --observability-key-file=<path>"
        exit 1
    fi
    # The key is handed on as the first line of a file; a line break would cut it.
    if [[ "$OBS_KEY" == *$'\n'* || "$OBS_KEY" == *$'\r'* ]]; then
        log_error "The observability key must be a single line"
        exit 1
    fi
    if [[ "$OBS_PROVIDER" == "opentelemetry" && -z "$OBS_ENDPOINT" ]]; then
        log_error "--observability=opentelemetry requires --observability-endpoint=<url>"
        exit 1
    fi
    if [[ -n "${DH_SECURITY_EVENTS_ENDPOINT:-}" && -z "${DH_SECURITY_EVENTS_KEY_FILE:-}" ]] ||
        [[ -z "${DH_SECURITY_EVENTS_ENDPOINT:-}" && -n "${DH_SECURITY_EVENTS_KEY_FILE:-}" ]]; then
        log_error "Host security events need both DH_SECURITY_EVENTS_ENDPOINT and DH_SECURITY_EVENTS_KEY_FILE"
        exit 1
    fi

    if [[ -n "${DH_SUDO_USER:-}" ]] && ! _step_skipped ssh; then
        if [[ ! "$DH_SUDO_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || ! id "$DH_SUDO_USER" &> /dev/null; then
            log_error "DH_SUDO_USER: user '$DH_SUDO_USER' does not exist"
            exit 1
        fi
    fi

    [[ "${DH_NONINTERACTIVE:-}" == 1 ]] || return 0

    local missing=() email_missing
    if ! _step_skipped ssh && [[ -z "${DH_SSH_HARDEN:-}" ]]; then
        missing+=("DH_SSH_HARDEN (yes|no: disable SSH password logins)")
    fi
    if ! _step_skipped bootloader && [[ "${DH_BOOTLOADER:-}" == yes ]]; then
        log_error "DH_BOOTLOADER=yes needs a GRUB password typed at the console; set DH_BOOTLOADER=no or run interactively"
        exit 1
    fi
    if ! _step_skipped email && [[ "${DH_EMAIL:-}" == yes ]]; then
        email_missing="$(dh_email_missing_keys)"
        [[ -n "$email_missing" ]] && missing+=("$email_missing (DH_EMAIL=yes)")
    fi
    if ! _step_skipped traefik && [[ -z "${DH_TRAEFIK_MIGRATE_NGINX:-}${MIGRATE_NGINX:-}" ]] &&
        dpkg -l nginx 2> /dev/null | grep -q "^ii"; then
        missing+=("DH_TRAEFIK_MIGRATE_NGINX (nginx is installed: 1=migrate, 2=skip, 3=abort)")
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Non-interactive mode: no answer and no safe default for:"
        local m
        for m in "${missing[@]}"; do
            log_error "  $m"
        done
        log_error "Set these in the --config file or the environment. Nothing has been changed."
        exit 1
    fi
}

# Returns true if a given step name should be forced
_step_forced() {
    local step="$1"
    [[ "$FORCE_ALL" == true ]] && return 0
    [[ -n "$FORCE_STEPS" ]] && printf '%s\n' "$FORCE_STEPS" | grep -qE "(^|,)${step}(,|$)" && return 0
    return 1
}

# Returns true if a given step name should be skipped
_step_skipped() {
    local step="$1"
    [[ -n "$SKIP_STEPS" ]] && printf '%s\n' "$SKIP_STEPS" | grep -qE "(^|,)${step}(,|$)" && return 0
    return 1
}

# Builds the --force flag string for a subscript if the step is forced
_flag() {
    local step="$1"
    _step_forced "$step" && echo "--force" || echo ""
}

# Check if running as root
check_root() {
    if [ "$EUID" -ne 0 ]; then
        log_error "This script must be run as root or with sudo"
        exit 1
    fi
}

# Display banner
display_banner() {
    echo ""
    echo "╔═══════════════════════════════════════════════╗"
    echo "║   dockerHosting - Server Setup                ║"
    echo "║   Debian Trixie Server Configuration          ║"
    echo "╚═══════════════════════════════════════════════╝"
    echo ""
}

# Check OS version
check_os() {
    log_info "Checking OS version..."

    if [ ! -f /etc/os-release ]; then
        log_error "Cannot detect OS version"
        exit 1
    fi

    . /etc/os-release

    if [ "$ID" != "debian" ]; then
        log_warn "This script is designed for Debian. Detected: $ID"
        if ! dh_confirm DH_ALLOW_NON_DEBIAN "Continue anyway? (y/N) " no no; then
            exit 1
        fi
    fi

    log_info "OS: $PRETTY_NAME"
}

# Install basic packages needed to clone repo
install_basic_packages() {
    log_info "Installing basic system packages..."

    apt-get update
    apt-get upgrade -y
    apt-get install -y sudo curl git wget ca-certificates gnupg lsb-release apt-transport-https

    log_info "Basic packages installed"
}

# Prompt to add a user to the sudo group
setup_sudo_user() {
    echo ""
    log_info "sudo is installed. You can grant an existing user sudo privileges now."

    local available_users
    available_users=$(awk -F: '$3 >= 1000 && $3 < 65534 {print $1}' /etc/passwd)

    if [ -n "$available_users" ]; then
        log_info "Available users (UID 1000–65533):"
        echo "$available_users" | while read -r u; do echo "  - $u"; done
    fi

    local username="${DH_SUDO_USER:-}"
    if [[ -n "$username" ]]; then
        # Checked to exist by dh_preflight; re-checked here before usermod.
        if ! id "$username" &> /dev/null; then
            log_error "DH_SUDO_USER: user '$username' does not exist"
            exit 1
        fi
        log_info "DH_SUDO_USER=$username (from config/environment)"
        usermod -aG sudo "$username"
        log_info "User '$username' added to the sudo group"
        return 0
    fi
    if [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
        log_info "Non-interactive: DH_SUDO_USER not set, no user added to the sudo group"
        return 0
    fi

    echo ""
    read -p "Add a user to the sudo group? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        log_info "Skipping sudo user setup"
        return 0
    fi

    while true; do
        read -rp "Enter username to add to sudo group: " username
        if [ -z "$username" ]; then
            log_warn "Username cannot be empty. Try again."
            continue
        fi
        if ! id "$username" &> /dev/null; then
            log_warn "User '$username' does not exist. Try again."
            continue
        fi
        break
    done

    usermod -aG sudo "$username"
    log_info "User '$username' added to the sudo group"
    log_warn "They will need to log out and back in for the change to take effect"
}

# Log the current branch and commit hash of the repository
log_repo_version() {
    local hash branch
    hash=$(git -C "$DOCKERHOSTING_DIR" rev-parse --short HEAD 2> /dev/null)
    branch=$(git -C "$DOCKERHOSTING_DIR" rev-parse --abbrev-ref HEAD 2> /dev/null)
    log_info "Repository version: ${branch} @ ${hash}"
}

# Clone dockerHosting repository
clone_repository() {
    log_info "Cloning dockerHosting repository..."

    if [ -d "$DOCKERHOSTING_DIR" ]; then
        log_warn "Directory $DOCKERHOSTING_DIR already exists"

        # Check if it's a git repository
        if [ -d "$DOCKERHOSTING_DIR/.git" ]; then
            if dh_confirm DH_REPO_UPDATE "Update existing repository? (Y/n) " yes yes; then
                log_info "Updating repository..."
                cd "$DOCKERHOSTING_DIR"
                if git pull; then
                    log_info "Repository updated successfully"
                    log_repo_version
                    return 0
                else
                    log_error "Failed to update repository"
                    exit 1
                fi
            else
                log_info "Using existing directory without updating"
                log_repo_version
                return 0
            fi
        else
            # Not a git repo, offer to remove and re-clone
            if dh_confirm DH_REPO_RECLONE "Remove and re-clone? (y/N) " no no; then
                rm -rf "$DOCKERHOSTING_DIR"
            else
                log_info "Using existing directory"
                return 0
            fi
        fi
    fi

    if git clone "$DOCKERHOSTING_REPO" "$DOCKERHOSTING_DIR"; then
        log_info "Repository cloned successfully to $DOCKERHOSTING_DIR"
        log_repo_version
    else
        log_error "Failed to clone repository"
        exit 1
    fi
}

# Check that sudo users have SSH keys before locking down password auth.
# Returns 1 (skip hardening) if the user declines to proceed.
confirm_ssh_keys_before_hardening() {
    echo ""
    log_warn "══════════════════════════════════════════════════════"
    log_warn "  SSH HARDENING — PASSWORD AUTH WILL BE DISABLED"
    log_warn "══════════════════════════════════════════════════════"
    echo ""
    log_warn "After this step, SSH key authentication is the ONLY way in."
    log_warn "If no key is configured for your sudo user you will be locked out."
    echo ""

    # Collect users in the sudo group
    local sudo_users=() keyed=0
    while IFS= read -r u; do
        sudo_users+=("$u")
    done < <(getent group sudo 2> /dev/null | cut -d: -f4 | tr ',' '\n' | grep -v '^$' || true)

    if [ ${#sudo_users[@]} -eq 0 ]; then
        log_warn "No users found in the sudo group."
        log_warn "You should add a sudo user before disabling password auth!"
    else
        log_info "Users in the sudo group and their SSH key status:"
        for u in "${sudo_users[@]}"; do
            local home_dir
            home_dir=$(getent passwd "$u" | cut -d: -f6)
            local auth_keys="$home_dir/.ssh/authorized_keys"
            if [ -f "$auth_keys" ] && grep -qE '^(ssh-|ecdsa-|sk-)' "$auth_keys" 2> /dev/null; then
                local key_count
                key_count=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$auth_keys")
                echo -e "  ${GREEN}✓${NC} $u — $key_count key(s) in $auth_keys"
                keyed=$((keyed + 1))
            else
                echo -e "  ${RED}✗${NC} $u — NO authorized_keys found at $auth_keys"
            fi
        done
    fi

    echo ""
    case "${DH_SSH_HARDEN:-}" in
        no)
            log_warn "SSH hardening skipped — DH_SSH_HARDEN=no"
            return 1
            ;;
        yes)
            if [ "$keyed" -eq 0 ]; then
                log_error "DH_SSH_HARDEN=yes but no sudo user has an SSH key — refusing to disable password auth"
                return 1
            fi
            log_info "DH_SSH_HARDEN=yes (from config/environment) — $keyed sudo user(s) have SSH keys"
            return 0
            ;;
    esac
    if [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
        # dh_preflight stops the run before this; never prompt regardless.
        log_error "Non-interactive: DH_SSH_HARDEN not set — skipping SSH hardening"
        return 1
    fi
    log_warn "Have you confirmed SSH key access works in a SEPARATE terminal? (type 'yes' to proceed)"
    read -rp "> " confirm
    echo
    if [ "$confirm" != "yes" ]; then
        log_warn "SSH hardening skipped — answer must be exactly 'yes'"
        return 1
    fi
    return 0
}

# Removes the temporary observability key file, if one is in use.
_dh_remove_obs_key_tmp() {
    if [[ -n "${_DH_OBS_KEY_TMP:-}" ]]; then
        rm -f "$_DH_OBS_KEY_TMP"
        _DH_OBS_KEY_TMP=""
    fi
}

# Runs install-observability.sh. The key never goes on its argv: a key that
# came from --observability-key-file= is passed as that path; one from
# --observability-key= is written (printf, a built-in) to a private mktemp
# file, removed on return or on exit. Usage: _dh_install_observability
_dh_install_observability() {
    local _obs_force _obs_key_file="$OBS_KEY_FILE"
    _obs_force="$(_flag observability)"
    if [[ -z "$_obs_key_file" ]]; then
        _DH_OBS_KEY_TMP="$(umask 077 && mktemp "${TMPDIR:-/tmp}/dh-observability-key.XXXXXX")"
        trap _dh_remove_obs_key_tmp EXIT
        trap '_dh_remove_obs_key_tmp; exit 130' INT
        trap '_dh_remove_obs_key_tmp; exit 143' TERM
        printf '%s\n' "$OBS_KEY" > "$_DH_OBS_KEY_TMP"
        _obs_key_file="$_DH_OBS_KEY_TMP"
    fi
    local -a _obs_args=(
        --provider="$OBS_PROVIDER"
        --observability-key-file="$_obs_key_file"
    )
    [ -n "$OBS_ENDPOINT" ] && _obs_args+=("--observability-endpoint=$OBS_ENDPOINT")
    [ -n "$_obs_force" ] && _obs_args+=("$_obs_force")
    local _rc=0
    bash "$DOCKERHOSTING_DIR/scripts/install-observability.sh" "${_obs_args[@]}" || _rc=$?
    _dh_remove_obs_key_tmp
    trap - EXIT INT TERM
    return "$_rc"
}

# Run full setup from repository
# Usage: run_full_setup  (after dh_configure "$@" and dh_preflight)
#   --force            force-run every step even if already configured
#   --force=docker     force only the named step(s); comma-separated
#   Valid step names: fstab, packages, docker, traefik, firewall, kernel, audit,
#                     auto-updates, harden-docker, pam, aide, shm, fail2ban,
#                     email, ntp, apparmor, ssh, mfa, bootloader, logrotate,
#                     observability
run_full_setup() {
    log_info "Running full setup from repository scripts..."
    echo ""

    # Options, config and preflight checks were handled by dh_configure and
    # dh_preflight (see main); the FORCE_*/SKIP_STEPS/OBS_* globals are set.

    cd "$DOCKERHOSTING_DIR"

    # Pin /etc/fstab to filesystem UUIDs first, before anything is installed
    # under the mounts it lists. Kernel names like /dev/sdb1 can swap between
    # boots (2026-10-12: /opt came up holding the root filesystem).
    if ! _step_skipped "fstab" && [[ -f "$DOCKERHOSTING_DIR/scripts/migrate-fstab-to-uuid.sh" ]]; then
        log_info "Migrating /etc/fstab device names to UUIDs..."
        bash "$DOCKERHOSTING_DIR/scripts/migrate-fstab-to-uuid.sh"
    fi

    # Install packages from repository config
    if ! _step_skipped "packages" && [ -f "$DOCKERHOSTING_DIR/scripts/install-packages.sh" ]; then
        log_info "Installing additional packages..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/install-packages.sh" $(_flag packages)
    fi

    # Install Docker
    if ! _step_skipped "docker" && [ -f "$DOCKERHOSTING_DIR/scripts/install-docker.sh" ]; then
        log_info "Installing Docker..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/install-docker.sh" $(_flag docker)
    fi

    # Install Traefik as boundary proxy
    if ! _step_skipped "traefik" && [ -f "$DOCKERHOSTING_DIR/scripts/install-traefik.sh" ]; then
        log_info "Installing Traefik boundary proxy..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/install-traefik.sh" $(_flag traefik)
    fi

    # Configure firewall
    if ! _step_skipped "firewall" && [ -f "$DOCKERHOSTING_DIR/scripts/configure-firewall.sh" ]; then
        log_info "Configuring firewall..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/configure-firewall.sh" $(_flag firewall)
    fi

    # Install observability agent (opt-in, default OFF)
    # Runs after firewall so the egress allowlist layers cleanly on top of ufw.
    if ! _step_skipped "observability" && [ -n "$OBS_PROVIDER" ] && [ -f "$DOCKERHOSTING_DIR/scripts/install-observability.sh" ]; then
        log_info "Installing observability agent (provider: $OBS_PROVIDER)..."
        _dh_install_observability
    fi

    # Harden kernel parameters
    if ! _step_skipped "kernel" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-kernel.sh" ]; then
        log_info "Hardening kernel parameters..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/harden-kernel.sh" $(_flag kernel)
    fi

    # Configure NTP time synchronisation (chrony)
    if ! _step_skipped "ntp" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-ntp.sh" ]; then
        log_info "Configuring NTP time synchronisation..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-ntp.sh" $(_flag ntp)
    fi

    # Setup audit logging
    if ! _step_skipped "audit" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-audit.sh" ]; then
        log_info "Setting up audit logging..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-audit.sh" $(_flag audit)
    fi

    # Configure automated security updates
    if ! _step_skipped "auto-updates" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-auto-updates.sh" ]; then
        log_info "Configuring automated security updates..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-auto-updates.sh" $(_flag auto-updates)
    fi

    # Harden Docker daemon
    if ! _step_skipped "harden-docker" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-docker.sh" ]; then
        log_info "Hardening Docker daemon..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/harden-docker.sh" $(_flag harden-docker) ${USERNS_REMAP_ARG:+"$USERNS_REMAP_ARG"}
    fi

    # Enable AppArmor mandatory access control
    if ! _step_skipped "apparmor" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-apparmor.sh" ]; then
        log_info "Enabling AppArmor mandatory access control..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-apparmor.sh" $(_flag apparmor)
    fi

    # Configure PAM password policy
    if ! _step_skipped "pam" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-pam-policy.sh" ]; then
        log_info "Configuring password policy..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-pam-policy.sh" $(_flag pam)
    fi

    # Setup AIDE file integrity monitoring
    if ! _step_skipped "aide" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-aide.sh" ]; then
        log_info "Setting up file integrity monitoring..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-aide.sh" $(_flag aide)
    fi

    # Harden shared memory
    if ! _step_skipped "shm" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-shared-memory.sh" ]; then
        log_info "Hardening shared memory..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/harden-shared-memory.sh" $(_flag shm)
    fi

    # Enhanced fail2ban configuration
    if ! _step_skipped "fail2ban" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-fail2ban-enhanced.sh" ]; then
        log_info "Configuring enhanced fail2ban protection..."
        # shellcheck disable=SC2046
        bash "$DOCKERHOSTING_DIR/scripts/setup-fail2ban-enhanced.sh" $(_flag fail2ban)
    fi

    # Host security events to an OTLP endpoint (opt-in, default OFF). After harden-docker:
    # a changed user-namespace setting would leave the container behind in the old data root.
    if ! _step_skipped "security-events" && [ -n "${DH_SECURITY_EVENTS_ENDPOINT:-}" ] && [ -f "$DOCKERHOSTING_DIR/scripts/setup-security-events.sh" ]; then
        log_info "Sending host security events to the configured OTLP endpoint..."
        bash "$DOCKERHOSTING_DIR/scripts/setup-security-events.sh" \
            --endpoint="$DH_SECURITY_EVENTS_ENDPOINT" \
            --key-file="$DH_SECURITY_EVENTS_KEY_FILE" \
            --protocol="${DH_SECURITY_EVENTS_PROTOCOL:-http}"
    fi

    # Setup email notifications (optional)
    if ! _step_skipped "email" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-email.sh" ]; then
        echo ""
        log_warn "Email notifications allow the system to send alerts, security notifications, and cron output."
        if [[ -z "${DH_EMAIL:-}" && -z "$(dh_email_missing_keys)" ]]; then
            # A complete set of email keys is an answer in itself.
            log_info "Email keys are complete — configuring email (set DH_EMAIL=no to skip)"
            DH_EMAIL=yes
        fi
        if dh_confirm DH_EMAIL "Configure email notifications? (y/N) " no no; then
            # shellcheck disable=SC2046
            bash "$DOCKERHOSTING_DIR/scripts/setup-email.sh" $(_flag email)
        else
            log_info "Skipping email configuration"
        fi
    fi

    # Optional: GRUB bootloader password (prevents single-user-mode bypass)
    if ! _step_skipped "bootloader" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-bootloader.sh" ]; then
        echo ""
        log_warn "GRUB bootloader hardening prevents console/single-user-mode bypass (CIS 1.4)."
        log_warn "Requires remembering a GRUB password — recovery without it needs a rescue disk."
        if dh_confirm DH_BOOTLOADER "Harden GRUB bootloader? (y/N) " no no; then
            # shellcheck disable=SC2046
            bash "$DOCKERHOSTING_DIR/scripts/harden-bootloader.sh" $(_flag bootloader)
        else
            log_info "Skipping bootloader hardening"
        fi
    fi

    # Optional: USB / removable media hardening
    if ! _step_skipped "usb" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-usb.sh" ]; then
        echo ""
        log_warn "USB hardening blacklists usb-storage, FireWire, and Thunderbolt kernel modules (CIS L2)."
        log_warn "Safe to enable on VMs. On bare-metal, confirm USB input devices are not the only keyboard/mouse."
        log_warn "A reboot is required for the blacklist to take full effect."
        if dh_confirm DH_USB "Apply USB/removable media hardening? (y/N) " no no; then
            # shellcheck disable=SC2046
            bash "$DOCKERHOSTING_DIR/scripts/harden-usb.sh" $(_flag usb)
        else
            log_info "Skipping USB hardening — can be enabled later: scripts/harden-usb.sh"
        fi
    fi

    # Ensure a sudo user exists with SSH keys before locking down password auth
    if ! _step_skipped "ssh"; then
        setup_sudo_user
    fi

    # Harden SSH (do this last as it may affect connectivity)
    if ! _step_skipped "ssh" && [ -f "$DOCKERHOSTING_DIR/scripts/harden-ssh.sh" ]; then
        if ! confirm_ssh_keys_before_hardening; then
            log_warn "Skipping SSH hardening — re-run with --force=ssh once keys are in place"
        else
            # Prompt for fail2ban ignoreip entries.  The defaults are loopback
            # only; an accidental ban of the operator's own IP (e.g. another
            # admin process triggering maxretry) becomes a high-stress incident
            # if there's no other way back in, so we offer to whitelist up front.
            HARDEN_IGNORE_FLAGS=()

            # Detect the source IP of the current SSH session (best-effort).
            # $SSH_CLIENT is dropped by sudo unless `-E` was used, so fall back
            # to `who am i` which queries utmp directly.
            source_ip=""
            if [[ -n "${SSH_CLIENT:-}" ]]; then
                source_ip="${SSH_CLIENT%% *}"
            else
                source_ip="$(who am i 2> /dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
            fi

            if [[ -n "$source_ip" ]]; then
                # Is it a public address?  RFC1918 private + loopback + link-local don't need
                # the prompt — they're either covered by --ignore-private-ranges below or
                # already whitelisted via 127.0.0.1/8.
                is_private=false
                case "$source_ip" in
                    10.* | 192.168.* | 127.* | 169.254.*) is_private=true ;;
                    172.1[6-9].* | 172.2[0-9].* | 172.3[0-1].*) is_private=true ;;
                esac
                if [[ "$is_private" == "false" ]]; then
                    echo ""
                    log_warn "Your current source IP is ${source_ip} (public)."
                    log_warn "Without whitelisting it, a misconfigured client (wrong username, key mismatch, etc.) can lock you out via fail2ban — maxretry is 3."
                    if dh_confirm DH_SSH_IGNORE_SOURCE_IP "Add ${source_ip} to fail2ban's never-ban list? (Y/n) " yes no; then
                        HARDEN_IGNORE_FLAGS+=("--ignore-ip" "$source_ip")
                        log_info "Will whitelist ${source_ip}"
                    fi
                fi
            fi

            echo ""
            if dh_confirm DH_SSH_IGNORE_PRIVATE_RANGES "Whitelist RFC1918 private ranges (10/8, 172.16/12, 192.168/16) so internal admin hosts can never be banned? (y/N) " no no; then
                HARDEN_IGNORE_FLAGS+=("--ignore-private-ranges")
                log_info "Will whitelist 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
            fi

            # shellcheck disable=SC2046
            bash "$DOCKERHOSTING_DIR/scripts/harden-ssh.sh" $(_flag ssh) "${HARDEN_IGNORE_FLAGS[@]}"
        fi
    fi

    # Optional: SSH MFA (TOTP second factor) — requires per-user enrolment
    if ! _step_skipped "mfa" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-ssh-mfa.sh" ]; then
        echo ""
        log_warn "SSH MFA adds a TOTP second factor to every SSH login (ISO A.8.5)."
        log_warn "Each user must run 'google-authenticator' after setup or they will be locked out."
        if dh_confirm DH_MFA "Configure SSH MFA (TOTP)? (y/N) " no no; then
            # shellcheck disable=SC2046
            bash "$DOCKERHOSTING_DIR/scripts/setup-ssh-mfa.sh" $(_flag mfa)
        else
            log_info "Skipping SSH MFA — can be enabled later: scripts/setup-ssh-mfa.sh"
        fi
    fi

    # Setup log rotation
    if ! _step_skipped "logrotate" && [ -f "$DOCKERHOSTING_DIR/scripts/setup-logrotate.sh" ]; then
        log_info "Configuring log rotation..."
        bash "$DOCKERHOSTING_DIR/scripts/setup-logrotate.sh" "docker-system" "/var/lib/docker/containers" root
    fi

    # Create standard directories
    log_info "Creating standard directories..."
    mkdir -p /opt/apps
    mkdir -p /var/log/docker-sites
}

# Main setup function
main() {
    # --help / -h: print usage and exit (no banner, no root check, no mutations)
    for arg in "$@"; do
        if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
            show_help
            exit 0
        fi
    done

    display_banner
    check_root

    # Options and --config (no prompts, no mutations)
    dh_configure "$@"
    if [[ "${DH_NONINTERACTIVE:-}" == 1 ]]; then
        log_info "Non-interactive mode: no prompts; answers come from DH_* keys or safe defaults"
        exec < /dev/null
    fi

    # --local-dir: use a pre-existing local directory; skip clone/pull entirely
    for arg in "$@"; do
        if [[ "$arg" == --local-dir=* ]]; then
            DOCKERHOSTING_DIR="${arg#*=}"
            log_info "Local-dir mode: using $DOCKERHOSTING_DIR (skipping git clone/pull)"
            if [ ! -d "$DOCKERHOSTING_DIR" ]; then
                log_error "--local-dir path does not exist: $DOCKERHOSTING_DIR"
                exit 1
            fi
            break
        fi
    done

    # --update: pull the repo and exit without running full setup
    for arg in "$@"; do
        if [[ "$arg" == "--update" ]]; then
            log_info "Update mode: pulling latest repository..."
            clone_repository
            log_info "Repository is up to date."
            exit 0
        fi
    done

    # --report: run host audit report and exit (no setup, no mutations)
    for arg in "$@"; do
        if [[ "$arg" == "--report" ]]; then
            local report_script="$DOCKERHOSTING_DIR/scripts/run-report.sh"
            if [ ! -x "$report_script" ]; then
                # Fall back to script alongside setup.sh when run from a checkout
                report_script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/run-report.sh"
            fi
            if [ ! -x "$report_script" ]; then
                log_error "Audit report script not found or not executable"
                exit 1
            fi
            exec bash "$report_script" "$@"
        fi
    done

    # Every answer the run needs is known before anything changes
    dh_preflight

    check_os

    log_info "Starting server setup..."
    echo ""

    # Step 1: Install basic packages
    install_basic_packages
    echo ""

    # Step 2: Clone repository (skipped when --local-dir is set)
    local _local_dir_set=false
    for arg in "$@"; do
        [[ "$arg" == --local-dir=* ]] && _local_dir_set=true && break
    done
    if [[ "$_local_dir_set" == false ]]; then
        clone_repository
        echo ""
    fi

    # Step 3: Run full setup from repository (forward --force / --force=steps)
    run_full_setup

    # Final messages
    echo ""
    log_info "════════════════════════════════════════════"
    log_info "Server setup completed successfully!"
    log_info "════════════════════════════════════════════"
    echo ""
    log_warn "IMPORTANT SECURITY NOTICE:"
    log_warn "  - SSH password authentication is now DISABLED (keys only)"
    log_warn "  - Root login via SSH is DISABLED"
    log_warn "  - Test SSH access in a NEW terminal before logging out!"
    echo ""
    log_info "Security features enabled:"
    echo "  ✓ Firewall (UFW) with default-deny inbound + egress filtering"
    echo "  ✓ Kernel hardening (ASLR, SYN cookies, anti-spoofing)"
    echo "  ✓ NTP time synchronisation (chrony)"
    echo "  ✓ AppArmor mandatory access control"
    echo "  ✓ Audit logging (auditd) for security events"
    echo "  ✓ Automated security updates (daily)"
    echo "  ✓ SSH hardening (key-only auth, rate limiting)"
    echo "  ✓ fail2ban protection (SSH brute-force prevention)"
    if docker ps --filter "name=^traefik$" --filter "status=running" --format "{{.Names}}" 2> /dev/null | grep -q "^traefik$"; then
        echo "  ✓ Traefik v3.6 reverse proxy (ports 80/443, dashboard on :8080 — BasicAuth protected)"
        if [ -f "/etc/traefik/dashboard-credentials" ]; then
            echo "    Dashboard credentials: /etc/traefik/dashboard-credentials"
        fi
    fi
    if [ -f "/etc/msmtprc" ]; then
        echo "  ✓ Email notifications configured"
    fi
    if [ -f "/etc/observability/provider" ]; then
        local _obs_provider
        _obs_provider="$(cat /etc/observability/provider 2> /dev/null || echo unknown)"
        echo "  ✓ Observability agent: $_obs_provider (host-level singleton)"
    fi
    echo ""
    log_warn "REQUIRED: Log out and log back in to apply group changes"
    echo ""
    log_info "Next steps:"
    echo "  1. Test SSH access in a NEW terminal window first!"
    echo "  2. Log out and log back in"
    echo "  3. Deploy a site using dockerHosting:"
    echo "     cd $DOCKERHOSTING_DIR && sudo ./deploy-site.sh"
    echo ""
    log_info "Useful commands:"
    echo "  - Check Docker: docker --version"
    echo "  - Check Traefik: docker ps --filter name=traefik"
    echo "  - Traefik dashboard: http://<server-ip>:8080/dashboard/ (see /etc/traefik/dashboard-credentials)"
    echo "  - Check firewall: sudo ufw status"
    echo "  - Check NTP sync: chronyc tracking"
    echo "  - Check AppArmor: sudo aa-status --summary"
    echo "  - Check audit logs: sudo ausearch -ts recent"
    echo "  - Check security updates: cat /var/log/unattended-upgrades/unattended-upgrades.log"
    echo "  - Scan image for CVEs: sudo $DOCKERHOSTING_DIR/scripts/scan-image.sh <image>"
    echo "  - Deploy site: cd $DOCKERHOSTING_DIR && sudo ./deploy-site.sh"
    echo "  - Add Traefik route: sudo $DOCKERHOSTING_DIR/scripts/add-traefik-site.sh <domain> <port>"
    echo ""
}

# Run main function (not when sourced by the tests)
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
    main "$@"
fi
