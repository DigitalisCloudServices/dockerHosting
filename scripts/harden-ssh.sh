#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# SSH Hardening Script
#
# Hardens SSH configuration following security best practices
# Based on: ISO 27001 A.9.4.2, PCI-DSS 2.3
#############################################

set -e

echo "[INFO] Hardening SSH configuration..."

FORCE=false
IGNORE_PRIVATE_RANGES=false
IGNORE_IPS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)
            FORCE=true
            shift
            ;;
        --ignore-private-ranges)
            IGNORE_PRIVATE_RANGES=true
            shift
            ;;
        --ignore-ip)
            [[ $# -gt 1 ]] || {
                echo "[ERROR] --ignore-ip requires an IP or CIDR" >&2
                exit 2
            }
            IGNORE_IPS+=("$2")
            shift 2
            ;;
        *)
            echo "[ERROR] Unknown argument: $1" >&2
            echo "Usage: $0 [--force] [--ignore-ip <ip-or-cidr>] [--ignore-private-ranges]" >&2
            exit 2
            ;;
    esac
done

# ── Cryptography (managed drop-in, rewritten on every run) ───────────────────
#
# Algorithm choices live in their own drop-in so a re-run can bring an
# existing host up to date without touching 99-hardening.conf, which
# operators may have edited. sshd keeps the FIRST value it reads for each
# keyword and includes sshd_config.d/*.conf in name order, so 10- wins over
# 99- and over any later drop-in.
#
# Key exchange: mlkem768x25519-sha256 (ML-KEM-768 + X25519) and
# sntrup761x25519 are hybrid post-quantum; they come first. Host keys and
# user keys: Ed25519 first; RSA (SHA-2 signatures only) still accepted while
# DH_SSH_ALLOW_RSA=yes (default) so nobody is locked out — RSA keys are
# reported on every run. DH_SSH_ALLOW_RSA=no removes RSA entirely.

CRYPTO_CONF=/etc/ssh/sshd_config.d/10-dockerhosting-crypto.conf
AUTH_CONF=/etc/ssh/sshd_config.d/00-dockerhosting-auth.conf
MFA_CONF=/etc/ssh/sshd_config.d/98-mfa.conf
HARDENING_CONF=/etc/ssh/sshd_config.d/99-hardening.conf
SSHD_MAIN_CONFIG=/etc/ssh/sshd_config
SSH_HOSTKEY_DIR="${SSH_HOSTKEY_DIR:-/etc/ssh}"
SSH_HOME_ROOT="${SSH_HOME_ROOT:-/home}"
ROOT_HOME="${ROOT_HOME:-/root}"
DH_SSH_ALLOW_RSA="${DH_SSH_ALLOW_RSA:-yes}"

KEX_WANTED=(mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com
    curve25519-sha256 curve25519-sha256@libssh.org diffie-hellman-group18-sha512 diffie-hellman-group16-sha512)
CIPHERS="chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr"
MACS="hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256"
SIG_WANTED=(ssh-ed25519 ssh-ed25519-cert-v01@openssh.com sk-ssh-ed25519@openssh.com sk-ssh-ed25519-cert-v01@openssh.com
    ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 sk-ecdsa-sha2-nistp256@openssh.com)
if [[ "$DH_SSH_ALLOW_RSA" != no ]]; then
    SIG_WANTED+=(rsa-sha2-512 rsa-sha2-256 rsa-sha2-512-cert-v01@openssh.com rsa-sha2-256-cert-v01@openssh.com)
fi

# Comma list of the given algorithms that this OpenSSH supports (ssh -Q
# <kind>), in the order given. An older OpenSSH without ML-KEM would refuse
# the whole config if it named an algorithm it does not know.
_supported() {
    local kind="$1" have a out=()
    shift
    have="$(ssh -Q "$kind" 2> /dev/null || true)"
    for a in "$@"; do
        if [[ -z "$have" ]] || grep -qxF "$a" <<< "$have"; then
            out+=("$a")
        fi
    done
    local IFS=,
    echo "${out[*]}"
}

ensure_ed25519_host_key() {
    local key="$SSH_HOSTKEY_DIR/ssh_host_ed25519_key"
    [[ -f "$key" ]] && return 0
    ssh-keygen -q -t ed25519 -N "" -f "$key"
    echo "[INFO] Generated Ed25519 host key: $key"
}

render_crypto_conf() {
    local kex sigs
    kex="$(_supported kex "${KEX_WANTED[@]}")"
    sigs="$(_supported key-sig "${SIG_WANTED[@]}")"
    echo "# SSH cryptography — managed by dockerHosting harden-ssh.sh, rewritten on every run."
    echo "# Loaded before 99-hardening.conf; sshd keeps the first value it reads."
    echo "# Post-quantum hybrid key exchange first; Ed25519 host and user keys first."
    echo "KexAlgorithms $kex"
    echo "Ciphers $CIPHERS"
    echo "MACs $MACS"
    echo "HostKey $SSH_HOSTKEY_DIR/ssh_host_ed25519_key"
    [[ -f "$SSH_HOSTKEY_DIR/ssh_host_ecdsa_key" ]] && echo "HostKey $SSH_HOSTKEY_DIR/ssh_host_ecdsa_key"
    if [[ "$DH_SSH_ALLOW_RSA" != no && -f "$SSH_HOSTKEY_DIR/ssh_host_rsa_key" ]]; then
        echo "# RSA host key kept so clients that only know it are not refused (deprecated)."
        echo "HostKey $SSH_HOSTKEY_DIR/ssh_host_rsa_key"
    fi
    echo "HostKeyAlgorithms $sigs"
    echo "PubkeyAcceptedAlgorithms $sigs"
}

CRYPTO_PREVIOUS=""
CRYPTO_CHANGED=false

write_crypto_conf() {
    local new
    mkdir -p "$(dirname "$CRYPTO_CONF")"
    new="$(render_crypto_conf)"
    if [[ -f "$CRYPTO_CONF" ]]; then
        CRYPTO_PREVIOUS="$(cat "$CRYPTO_CONF")"
        [[ "$CRYPTO_PREVIOUS" == "$new" ]] && return 0
    fi
    printf '%s\n' "$new" > "$CRYPTO_CONF"
    chmod 644 "$CRYPTO_CONF"
    CRYPTO_CHANGED=true
    echo "[INFO] Wrote SSH cryptography drop-in: $CRYPTO_CONF"
}

# restore_file FILE PREVIOUS_CONTENT — put the content back, or remove FILE if
# there was none.
restore_file() {
    if [[ -n "$2" ]]; then
        printf '%s\n' "$2" > "$1"
    else
        rm -f "$1"
    fi
}

revert_crypto_conf() {
    restore_file "$CRYPTO_CONF" "$CRYPTO_PREVIOUS"
}

# ── Login policy (managed drop-in, rewritten on every run) ───────────────────
#
# The settings that decide who may log in sit in the first drop-in sshd reads.
# 99-hardening.conf alone loses to any earlier file, such as the
# 50-cloud-init.conf that cloud-init writes with PasswordAuthentication yes.
# The 00- name wins over every drop-in that sorts after it; only sshd_config
# itself (when it sets these before its Include line) or an earlier-named file
# can still beat it, and check_effective_policy catches that.
#
# setup-ssh-mfa.sh (98-mfa.conf) needs KbdInteractiveAuthentication yes. While
# that drop-in is installed this one must not set the keyword, or it would
# override the MFA file.

render_auth_conf() {
    echo "# SSH login policy — managed by dockerHosting harden-ssh.sh, rewritten on every run."
    echo "# Sorts first because sshd keeps the first value it reads for each keyword."
    echo "# KbdInteractiveAuthentication is omitted while $MFA_CONF (TOTP) is installed."
    echo "PermitRootLogin no"
    echo "PasswordAuthentication no"
    echo "PermitEmptyPasswords no"
    [[ -f "$MFA_CONF" ]] || echo "KbdInteractiveAuthentication no"
}

AUTH_PREVIOUS=""
AUTH_CHANGED=false

write_auth_conf() {
    local new
    mkdir -p "$(dirname "$AUTH_CONF")"
    new="$(render_auth_conf)"
    if [[ -f "$AUTH_CONF" ]]; then
        AUTH_PREVIOUS="$(cat "$AUTH_CONF")"
        [[ "$AUTH_PREVIOUS" == "$new" ]] && return 0
    fi
    printf '%s\n' "$new" > "$AUTH_CONF"
    chmod 644 "$AUTH_CONF"
    AUTH_CHANGED=true
    echo "[INFO] Wrote SSH login policy drop-in: $AUTH_CONF"
}

# Compares what sshd will really use with the login policy. sshd -T reports the
# global settings (a Match block can still change them for the users it names).
# Returns 1 and says which setting, and how to find the line that sets it.
check_effective_policy() {
    local eff key want got
    eff="$(sshd -T -f "$SSHD_MAIN_CONFIG" 2>&1)" || {
        echo "[ERROR] sshd -T failed, so the login policy could not be verified: $eff"
        return 1
    }
    for key in passwordauthentication permitrootlogin permitemptypasswords kbdinteractiveauthentication; do
        want=no
        got="$(awk -v k="$key" '$1 == k { print $2; exit }' <<< "$eff")"
        if [[ "$key" == kbdinteractiveauthentication ]] &&
            [[ "$(awk '$1 == "authenticationmethods" { print $2; exit }' <<< "$eff")" == "publickey,keyboard-interactive" ]]; then
            continue
        fi
        [[ "$got" == "$want" ]] && continue
        echo "[ERROR] sshd would use $key '$got', not '$want': an earlier setting wins (sshd keeps the first value it reads)."
        echo "[ERROR] Find it with: grep -rniE '^[[:space:]]*$key' $SSHD_MAIN_CONFIG /etc/ssh/sshd_config.d/"
        echo "[ERROR] ($SSHD_MAIN_CONFIG itself can set it before its Include line.) Remove or change that line, then re-run."
        return 1
    done
}

# Undo everything this run wrote. Called before any reload, so sshd is never
# told to use a config that failed.
revert_run() {
    revert_crypto_conf
    restore_file "$AUTH_CONF" "$AUTH_PREVIOUS"
    [[ "$HARDENING_CHANGED" == true ]] && restore_file "$HARDENING_CONF" "$HARDENING_PREVIOUS"
    return 0
}

# Reports RSA and DSA keys in root's and every home's authorized_keys. RSA
# keys still work (unless DH_SSH_ALLOW_RSA=no); DSA keys no longer do.
audit_authorized_keys() {
    local f user line bits type comment rsa=0
    for f in "$ROOT_HOME"/.ssh/authorized_keys "$ROOT_HOME"/.ssh/authorized_keys2 \
        "$SSH_HOME_ROOT"/*/.ssh/authorized_keys "$SSH_HOME_ROOT"/*/.ssh/authorized_keys2; do
        [[ -f "$f" ]] || continue
        user="${f%/.ssh/*}"
        user="${user##*/}"
        while read -r line; do
            [[ -n "$line" ]] || continue
            bits="${line%% *}"
            type="${line##*(}"
            type="${type%)}"
            comment="$(awk '{ $1 = ""; $2 = ""; $NF = ""; sub(/^ +/, ""); sub(/ +$/, ""); print }' <<< "$line")"
            case "$type" in
                RSA)
                    rsa=$((rsa + 1))
                    if [[ "$DH_SSH_ALLOW_RSA" == no ]]; then
                        echo "[WARN] $user: RSA key (${bits} bit) '${comment}' in $f is NO LONGER ACCEPTED (DH_SSH_ALLOW_RSA=no)"
                    else
                        echo "[WARN] $user: RSA key (${bits} bit) '${comment}' in $f — deprecated, replace it with: ssh-keygen -t ed25519"
                    fi
                    ;;
                DSA)
                    echo "[WARN] $user: DSA key '${comment}' in $f cannot log in (OpenSSH no longer supports DSA)"
                    ;;
            esac
        done < <(ssh-keygen -lf "$f" 2> /dev/null || true)
    done
    if [[ "$rsa" -gt 0 && "$DH_SSH_ALLOW_RSA" != no ]]; then
        echo "[WARN] $rsa RSA SSH key(s) still in use. They keep working for now; set DH_SSH_ALLOW_RSA=no once all are replaced."
    fi
}

# Removes the crypto lines that older versions of this script wrote into
# 99-hardening.conf (10-dockerhosting-crypto.conf replaces them). Only the
# exact generated lines are removed; anything hand-edited is left in place.
HARDENING_CHANGED=false
HARDENING_PREVIOUS=""
strip_legacy_crypto_lines() {
    [[ -f "$HARDENING_CONF" ]] || return 0
    grep -qxF "KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group-exchange-sha256" \
        "$HARDENING_CONF" || {
        grep -qE '^(KexAlgorithms|Ciphers|MACs|HostKey|HostKeyAlgorithms|PubkeyAcceptedAlgorithms) ' "$HARDENING_CONF" &&
            echo "[WARN] $HARDENING_CONF sets its own crypto lines; $CRYPTO_CONF overrides them (sshd keeps the first value)"
        return 0
    }
    HARDENING_PREVIOUS="$(cat "$HARDENING_CONF")"
    grep -vxF \
        -e "# Only use strong ciphers, MACs, and key exchange algorithms" \
        -e "Ciphers $CIPHERS" \
        -e "MACs $MACS" \
        -e "KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group-exchange-sha256" \
        "$HARDENING_CONF" |
        sed 's|^# Cryptography$|# Cryptography: see 10-dockerhosting-crypto.conf|' > "$HARDENING_CONF.tmp"
    mv "$HARDENING_CONF.tmp" "$HARDENING_CONF"
    chmod 644 "$HARDENING_CONF"
    HARDENING_CHANGED=true
    echo "[INFO] Moved the crypto settings out of $HARDENING_CONF into $CRYPTO_CONF"
}

ensure_ed25519_host_key
write_crypto_conf
write_auth_conf
audit_authorized_keys

if [[ "$FORCE" == false ]] && [[ -f "$HARDENING_CONF" ]]; then
    strip_legacy_crypto_lines
    # Checked on every run, changed or not: a host that is still overridden must say so.
    if ! sshd -t -f "$SSHD_MAIN_CONFIG"; then
        echo "[ERROR] SSH configuration test failed — reverting this run's changes"
        revert_run
        exit 1
    fi
    if ! check_effective_policy; then
        echo "[ERROR] Reverting this run's changes; sshd was not reloaded"
        revert_run
        exit 1
    fi
    if [[ "$CRYPTO_CHANGED" == true || "$AUTH_CHANGED" == true || "$HARDENING_CHANGED" == true ]]; then
        systemctl reload sshd
        echo "[INFO] SSH updated in place (login policy first; post-quantum key exchange, Ed25519 first)"
    fi
    echo "[INFO] SSH already hardened ($HARDENING_CONF exists) — skipping the rest (use --force to reconfigure)"
    exit 0
fi

# Backup original sshd_config
if [ ! -f /etc/ssh/sshd_config.backup ]; then
    cp /etc/ssh/sshd_config /etc/ssh/sshd_config.backup
    echo "[INFO] Backed up original sshd_config to /etc/ssh/sshd_config.backup"
fi

# Create hardening configuration in drop-in directory
mkdir -p /etc/ssh/sshd_config.d

if [[ -f "$HARDENING_CONF" ]]; then
    HARDENING_PREVIOUS="$(cat "$HARDENING_CONF")"
fi
HARDENING_CHANGED=true
cat > "$HARDENING_CONF" << 'EOF'
# SSH Hardening Configuration
# Generated by dockerHosting security hardening

# Authentication
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
PermitEmptyPasswords no
ChallengeResponseAuthentication no
KbdInteractiveAuthentication no
UsePAM yes

# Cryptography: see 10-dockerhosting-crypto.conf

# Connection settings
LoginGraceTime 30
MaxAuthTries 3
MaxSessions 5
# Reap dead clients within ~3 minutes (60s × 3 probes).  Default of 0 lets
# half-dead sessions accumulate as sshd-session zombies; combined with
# MaxStartups 10:30:100 (sshd default) and no per-source cap, a single
# misbehaving client can monopolise all 10 unauthenticated slots and lock
# everyone out until the service is restarted.
ClientAliveInterval 60
ClientAliveCountMax 3
# Cap any single source IP (or /24) to 5 of the 10 unauthenticated slots,
# so one burst-y client cannot DoS the listener.
PerSourceMaxStartups 5
PerSourceNetBlockSize 24

# Logging
LogLevel VERBOSE
SyslogFacility AUTH

# Security features
StrictModes yes
IgnoreRhosts yes
HostbasedAuthentication no
PermitUserEnvironment no
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
PrintMotd no
PrintLastLog yes
TCPKeepAlive yes
Compression no

# Banner
Banner /etc/ssh/banner.txt
EOF

echo "[INFO] Created SSH hardening configuration: /etc/ssh/sshd_config.d/99-hardening.conf"

# Create SSH banner
cat > /etc/ssh/banner.txt << 'EOF'
**************************************************************************
                        AUTHORIZED ACCESS ONLY
**************************************************************************
This system is for authorized use only. All activity is monitored and
logged. Unauthorized access is prohibited and will be prosecuted to the
fullest extent of the law.
**************************************************************************
EOF

chmod 644 /etc/ssh/banner.txt
echo "[INFO] Created SSH banner: /etc/ssh/banner.txt"

# Test SSH configuration before applying
echo "[INFO] Testing SSH configuration..."
if sshd -t -f "$SSHD_MAIN_CONFIG"; then
    echo "[INFO] SSH configuration test passed"
else
    echo "[ERROR] SSH configuration test failed!"
    echo "[ERROR] Reverting changes..."
    revert_run
    exit 1
fi

if check_effective_policy; then
    echo "[INFO] Effective login policy verified: keys only, no root login"
else
    echo "[ERROR] Reverting changes; sshd was not reloaded"
    revert_run
    exit 1
fi

# Configure fail2ban SSH jail
if command -v fail2ban-client &> /dev/null; then
    echo "[INFO] Configuring fail2ban for SSH..."

    mkdir -p /etc/fail2ban/jail.d

    cat > /etc/fail2ban/jail.d/sshd.conf << 'EOF'
[sshd]
enabled = true
port = ssh
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
findtime = 600
bantime = 3600
EOF

    echo "[INFO] Created fail2ban SSH jail: /etc/fail2ban/jail.d/sshd.conf"

    # Write a site-wide ignoreip drop-in.  The 00- prefix loads it first;
    # the [DEFAULT] section applies to every jail (sshd, plus any others).
    # The template ships with loopback only (127.0.0.1/8 ::1) — public IPs
    # and RFC1918 ranges are opt-in per host via setup.sh prompts (which
    # pass --ignore-ip / --ignore-private-ranges down to this script) so
    # the dockerHosting repo itself never contains customer-specific IPs.
    IGNORE_LIST=("127.0.0.1/8" "::1")
    if [[ "$IGNORE_PRIVATE_RANGES" == "true" ]]; then
        IGNORE_LIST+=("10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16")
    fi
    for ip in "${IGNORE_IPS[@]}"; do
        IGNORE_LIST+=("$ip")
    done

    cat > /etc/fail2ban/jail.d/00-ignoreip.conf << EOF
# fail2ban site-wide ignoreip — generated by dockerHosting/scripts/harden-ssh.sh
#
# 00- prefix loads this before per-jail files; [DEFAULT] settings apply to
# every jail (sshd, future jails).  Loopback addresses are the only entries
# shipped by default — public IPs and private CIDR ranges are added via
# flags during setup, NOT committed to the repo:
#
#   harden-ssh.sh --ignore-ip <addr-or-cidr>      # repeatable
#   harden-ssh.sh --ignore-private-ranges         # adds 10/8 172.16/12 192.168/16
#
# To add more IPs later, edit this file and run: fail2ban-client reload
[DEFAULT]
ignoreip = ${IGNORE_LIST[*]}
EOF
    chmod 644 /etc/fail2ban/jail.d/00-ignoreip.conf
    echo "[INFO] Created fail2ban ignoreip drop-in: /etc/fail2ban/jail.d/00-ignoreip.conf"
    echo "[INFO] Whitelisted: ${IGNORE_LIST[*]}"

    # Restart fail2ban to apply changes
    systemctl restart fail2ban
    echo "[INFO] Restarted fail2ban service"
fi

# Reload SSH service
echo "[INFO] Reloading SSH service..."
systemctl reload sshd

echo ""
echo "[INFO] ════════════════════════════════════════════"
echo "[INFO] SSH Hardening Complete!"
echo "[INFO] ════════════════════════════════════════════"
echo ""
echo "[WARN] IMPORTANT: Before logging out, test SSH access in a NEW terminal!"
echo "[WARN] Key changes applied:"
echo "  - Post-quantum hybrid key exchange (ML-KEM / sntrup761) preferred; Ed25519 keys first"
echo "  - Root login disabled"
echo "  - Password authentication disabled (SSH keys only)"
echo "  - Maximum 3 authentication attempts"
echo "  - Session timeout: 5 minutes of inactivity"
echo "  - fail2ban: 3 failed attempts = 1 hour ban"
echo ""
echo "[INFO] To allow password authentication for specific users, create"
echo "[INFO] /etc/ssh/sshd_config.d/99-password-users.conf (its own file, so a re-run keeps it and the"
echo "[INFO] Match block ends with the file instead of swallowing later settings):"
echo "  Match User username"
echo "  PasswordAuthentication yes"
echo ""
