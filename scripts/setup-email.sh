#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Setup Email Notifications
#
# Configures msmtp as a lightweight MTA to relay
# system emails through a smarthost
#############################################

set -e

# Auto-elevate to root if not already running as root
if [ "$EUID" -ne 0 ]; then
    echo "This script requires root privileges. Re-running with sudo..."
    exec sudo "$0" "$@"
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║   Email Notification Setup                    ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""

# Unattended configuration (all optional; with none set the prompts below
# run exactly as before). The SMTP password is only ever read from a file.
#   DH_EMAIL_TO            recipient for root/system mail
#   DH_EMAIL_FROM          envelope/header From (default: DH_SMTP_USER, or
#                          root@<fqdn> when auth is off)
#   DH_SMTP_HOST           smarthost (hostname or IPv4)
#   DH_SMTP_PORT           default 587
#   DH_SMTP_AUTH           on (default) | off — off = relay by source address
#   DH_SMTP_USER           required when auth is on
#   DH_SMTP_PASSWORD_FILE  root-owned file, no group/other access; first line
#   DH_SMTP_TLS            on (default: TLS/STARTTLS) | off
#   DH_NONINTERACTIVE=1    never prompt; an incomplete set exits non-zero
MSMTPRC=/etc/msmtprc

FORCE=false
for arg in "$@"; do
    [[ "$arg" == "--force" ]] && FORCE=true
done

NONINTERACTIVE=false
[[ "${DH_NONINTERACTIVE:-}" == 1 ]] && NONINTERACTIVE=true

# Older versions named the account "default" and then added "account default : default", which msmtp
# rejects ("account default was already defined"), so no mail was ever sent. Repair that in place,
# keeping the host's relay settings and credentials.
if [[ "$FORCE" == false ]] && [[ -f "$MSMTPRC" ]] &&
    grep -qE '^account[[:space:]]+default[[:space:]]*$' "$MSMTPRC" &&
    grep -qE '^account[[:space:]]+default[[:space:]]*:[[:space:]]*default[[:space:]]*$' "$MSMTPRC"; then
    repaired="$(sed -E -e 's/^account[[:space:]]+default[[:space:]]*$/account        relay/' \
        -e 's/^account[[:space:]]+default[[:space:]]*:[[:space:]]*default[[:space:]]*$/account default : relay/' "$MSMTPRC")"
    # Rewrite through the existing inode so its 0600 mode and root owner stay.
    printf '%s\n' "$repaired" > "$MSMTPRC"
    log_info "Repaired $MSMTPRC: the duplicate 'default' account is now 'relay'"
    exit 0
fi

if [[ "$FORCE" == false ]] && [[ -f "$MSMTPRC" ]]; then
    log_info "Email already configured ($MSMTPRC exists) — skipping (use --force to reconfigure)"
    exit 0
fi

# Prints the keys an unattended run still needs (nothing when complete).
missing_keys() {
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
owner_mode() {
    stat -c '%u %a' "$1" 2> /dev/null || stat -f '%u %Lp' "$1"
}

# Reads the SMTP password from the first line of FILE into SMTP_PASS. FILE
# must be owned by the user running this script (root) with mode 0600/0400.
read_password_file() {
    local file="$1" owner mode
    if [[ ! -f "$file" || -L "$file" ]]; then
        log_error "DH_SMTP_PASSWORD_FILE is not a regular file: $file"
        exit 1
    fi
    read -r owner mode <<< "$(owner_mode "$file")"
    if [[ "$owner" != "$EUID" || $((8#$mode & 8#077)) -ne 0 ]]; then
        log_error "Refusing DH_SMTP_PASSWORD_FILE $file: must be owned by root with no group/other access (chmod 600)"
        exit 1
    fi
    SMTP_PASS=""
    IFS= read -r SMTP_PASS < "$file" || true
    SMTP_PASS="${SMTP_PASS%$'\r'}"
    if [[ -z "$SMTP_PASS" ]]; then
        log_error "DH_SMTP_PASSWORD_FILE is empty: $file"
        exit 1
    fi
}

valid_email() {
    [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
        [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+$ ]]
}

valid_host() {
    local h="$1" octet
    if [[ "$h" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        local -a octets
        IFS=. read -r -a octets <<< "$h"
        for octet in "${octets[@]}"; do
            [[ $((10#$octet)) -le 255 ]] || return 1
        done
        return 0
    fi
    [[ ${#h} -le 253 && "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && [[ $((10#$1)) -ge 1 && $((10#$1)) -le 65535 ]]
}

# Unattended answers: values from the environment/config are used as-is;
# DH_NONINTERACTIVE=1 with an incomplete set stops here, before any change.
if [[ "$NONINTERACTIVE" == true ]]; then
    MISSING="$(missing_keys)"
    if [[ -n "$MISSING" ]]; then
        log_error "Non-interactive email setup is missing: $MISSING — nothing written"
        exit 1
    fi
fi
case "${DH_SMTP_AUTH:-on}" in
    on | off) ;;
    *)
        log_error "DH_SMTP_AUTH must be 'on' or 'off'"
        exit 1
        ;;
esac
case "${DH_SMTP_TLS:-}" in
    "" | on | off) ;;
    *)
        log_error "DH_SMTP_TLS must be 'on' or 'off'"
        exit 1
        ;;
esac
SMTP_AUTH="${DH_SMTP_AUTH:-on}"
[[ "$SMTP_AUTH" == on && -n "${DH_SMTP_PASSWORD_FILE:-}" ]] && read_password_file "$DH_SMTP_PASSWORD_FILE"

# Prompt for whatever is not already set
ROOT_EMAIL="${DH_EMAIL_TO:-}"
SMTP_HOST="${DH_SMTP_HOST:-}"
SMTP_PORT="${DH_SMTP_PORT:-}"
SMTP_USER="${DH_SMTP_USER:-}"
SMTP_PASS="${SMTP_PASS:-}"
FROM_ADDRESS="${DH_EMAIL_FROM:-}"
TLS_ON="${DH_SMTP_TLS:-}"

if [[ -z "$(missing_keys)" ]]; then
    # Complete unattended set: no prompts at all
    SMTP_PORT="${SMTP_PORT:-587}"
    TLS_ON="${TLS_ON:-on}"
    if [[ -z "$FROM_ADDRESS" ]]; then
        if [[ "$SMTP_AUTH" == on ]]; then
            FROM_ADDRESS="$SMTP_USER"
        else
            FROM_ADDRESS="root@$(hostname -f 2> /dev/null || hostname)"
        fi
    fi
else
    echo "Configure system email notifications (for alerts, cron jobs, security notifications)"
    echo ""

    while [[ -z "$ROOT_EMAIL" ]]; do
        read -p "Email address to receive root/system emails: " ROOT_EMAIL
        [[ -n "$ROOT_EMAIL" ]] && break
        log_error "Email address is required, please try again"
    done

    while [[ -z "$SMTP_HOST" ]]; do
        read -p "SMTP server (smarthost) [e.g., smtp.gmail.com]: " SMTP_HOST
        [[ -n "$SMTP_HOST" ]] && break
        log_error "SMTP server is required, please try again"
    done

    if [[ -z "$SMTP_PORT" ]]; then
        read -p "SMTP port [587]: " SMTP_PORT
        SMTP_PORT=${SMTP_PORT:-587}
    fi

    if [[ "$SMTP_AUTH" == on ]]; then
        while [[ -z "$SMTP_USER" ]]; do
            read -p "SMTP username: " SMTP_USER
            [[ -n "$SMTP_USER" ]] && break
            log_error "SMTP username is required, please try again"
        done

        while [[ -z "$SMTP_PASS" ]]; do
            read -sp "SMTP password: " SMTP_PASS
            echo ""
            [[ -n "$SMTP_PASS" ]] && break
            log_error "SMTP password is required, please try again"
        done
    fi

    if [[ -z "$FROM_ADDRESS" ]]; then
        read -p "From address [${SMTP_USER}]: " FROM_ADDRESS
        FROM_ADDRESS=${FROM_ADDRESS:-$SMTP_USER}
    fi

    if [[ -z "$TLS_ON" ]]; then
        read -p "Use TLS? (Y/n): " USE_TLS
        if [[ ! $USE_TLS =~ ^[Nn]$ ]]; then
            TLS_ON="on"
        else
            TLS_ON="off"
        fi
    fi
fi

# Validate before anything is installed or written
valid_email "$ROOT_EMAIL" || {
    log_error "Invalid recipient address: $ROOT_EMAIL"
    exit 1
}
valid_host "$SMTP_HOST" || {
    log_error "Invalid SMTP host (expected a hostname or IPv4 address): $SMTP_HOST"
    exit 1
}
valid_port "$SMTP_PORT" || {
    log_error "Invalid SMTP port (expected 1-65535): $SMTP_PORT"
    exit 1
}
valid_email "$FROM_ADDRESS" || {
    log_error "Invalid From address: $FROM_ADDRESS"
    exit 1
}
if [[ "$SMTP_AUTH" == on && ! "$SMTP_USER" =~ ^[^[:space:]]+$ ]]; then
    log_error "Invalid SMTP username (must not contain whitespace)"
    exit 1
fi

if [[ "$SMTP_AUTH" == on && "$TLS_ON" == off ]]; then
    log_warn "SMTP auth without TLS sends the password in clear text"
fi

# Render the configuration
if [[ "$SMTP_AUTH" == on ]]; then
    AUTH_LINES="user           ${SMTP_USER}
password       ${SMTP_PASS}"
else
    AUTH_LINES=""
fi
if [[ "$TLS_ON" == on ]]; then
    TLS_LINES="tls            on
tls_trust_file /etc/ssl/certs/ca-certificates.crt"
else
    TLS_LINES="tls            off
tls_starttls   off"
fi
NEW_MSMTPRC="# msmtp system-wide configuration
# Created by dockerHosting setup

# Set default values for all accounts
defaults
auth           ${SMTP_AUTH}
${TLS_LINES}
logfile        /var/log/msmtp.log

# Relay account
account        relay
host           ${SMTP_HOST}
port           ${SMTP_PORT}
from           ${FROM_ADDRESS}
${AUTH_LINES:+${AUTH_LINES}
}
# Set default account
account default : relay"

# --force with an identical configuration changes nothing; a changed one is
# rewritten below.
if [[ -f "$MSMTPRC" && "$(cat "$MSMTPRC")" == "$NEW_MSMTPRC" ]]; then
    log_info "Email configuration unchanged ($MSMTPRC) — nothing to do"
    exit 0
fi

# Install msmtp and related packages
log_info "Installing msmtp and mailutils..."
apt-get update
apt-get install -y msmtp msmtp-mta mailutils bsd-mailx

# Create msmtp configuration (0600 from the start: it may hold a password)
log_info "Configuring msmtp..."
(
    umask 077
    printf '%s\n' "$NEW_MSMTPRC" > "$MSMTPRC"
)

# Secure the configuration file (contains password)
chmod 600 "$MSMTPRC"
chown root:root "$MSMTPRC"

log_info "msmtp configuration secured (600 root:root)"

# Create log file
touch /var/log/msmtp.log
chmod 660 /var/log/msmtp.log
chown root:msmtp /var/log/msmtp.log 2> /dev/null || chown root:root /var/log/msmtp.log

# Configure mail aliases to forward root mail
log_info "Configuring mail aliases..."
cat > /etc/aliases << EOF
# Mail aliases
# Forward all root emails to configured address
root: ${ROOT_EMAIL}
default: ${ROOT_EMAIL}

# Forward other system accounts to root
postmaster: root
abuse: root
nobody: root
EOF

# Set msmtp as the default MTA
log_info "Setting msmtp as default MTA..."
ln -sf /usr/bin/msmtp /usr/sbin/sendmail
ln -sf /usr/bin/msmtp /usr/bin/sendmail

# Configure log rotation for msmtp
log_info "Configuring log rotation..."
cat > /etc/logrotate.d/msmtp << 'LOGEOF'
/var/log/msmtp.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    create 660 root root
    postrotate
        # No need to restart anything, msmtp reopens log on each send
    endscript
}
LOGEOF

# Test email configuration
log_info "Testing email configuration..."
echo "This is a test email from your dockerHosting server at $(hostname)" |
    mail -s "Test Email from $(hostname)" "$ROOT_EMAIL" || {
    log_warn "Test email may have failed. Check /var/log/msmtp.log"
}

echo ""
log_info "════════════════════════════════════════════"
log_info "Email Configuration Complete!"
log_info "════════════════════════════════════════════"
echo ""
log_info "Configuration:"
echo "  - SMTP Server: ${SMTP_HOST}:${SMTP_PORT}"
echo "  - From Address: ${FROM_ADDRESS}"
echo "  - Root emails forwarded to: ${ROOT_EMAIL}"
echo "  - Configuration: /etc/msmtprc"
echo "  - Log file: /var/log/msmtp.log"
echo ""
log_info "Test email sent to: ${ROOT_EMAIL}"
log_warn "Check your inbox (and spam folder) for the test email"
echo ""
log_info "System notifications will now be sent to: ${ROOT_EMAIL}"
echo ""
