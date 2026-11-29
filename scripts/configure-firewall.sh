#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# Configure UFW firewall with sensible defaults.
#
# Design note: this script must never disable a running ufw, and must
# never trigger a full disable→enable cycle. On Debian Trixie's
# iptables-nft backend, that transition has been observed to drop
# in-flight SSH sessions (the conntrack ESTABLISHED accept rule is not
# reliably matching across the flush window). Instead:
#   - If ufw is already active, apply each rule incrementally with
#     `ufw allow …` / `ufw default …` (no disable/enable).
#   - If ufw is inactive, stage SSH allow FIRST in the config, then
#     remaining rules, then default-deny policies, and only then call
#     `ufw enable` once. SSH being the first rule guarantees the cold
#     enable cannot orphan the management session.
#
# Configuration (environment; unset = the defaults every existing host uses):
#   DH_FIREWALL_INBOUND_PORTS  Space-separated `port/proto` public inbound
#                              allows, e.g. "443/tcp 8443/tcp". Default
#                              "80/tcp 443/tcp 8443/tcp". "none" = no public
#                              service ports. SSH (22/tcp) and the private
#                              ranges (10/8, 172.16/12, 192.168/16) are always
#                              allowed inbound and cannot be configured away.
#   DH_FIREWALL_EXTRA_EGRESS   Space-separated `proto:destination:port` extra
#                              outbound allows, e.g.
#                              "tcp:203.0.113.10:5432 udp:198.51.100.0/24:514".
#                              proto is tcp|udp; destination an IPv4 address or
#                              network CIDR (no host bits, not /0). Default
#                              empty.
# Every entry is validated before ufw is touched; one bad entry fails the run.
# A re-run with --force converges: inbound/egress rules this script manages
# (identified by their comments) that are no longer listed are deleted one by
# one on the running firewall, with no disable/enable cycle and without ever
# touching the SSH or private-range rules.
#############################################

set -e

FORCE=false
NO_DETACH=false
RESET=false
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=true ;;
        --no-detach) NO_DETACH=true ;;
        --reset)
            RESET=true
            FORCE=true # reset only makes sense when we proceed to reconfigure
            ;;
    esac
done

# ── Configurable rule lists (validated before anything is changed) ──────────
DEFAULT_INBOUND_PORTS="80/tcp 443/tcp 8443/tcp"
INBOUND_PORTS_RAW="${DH_FIREWALL_INBOUND_PORTS:-$DEFAULT_INBOUND_PORTS}"
EXTRA_EGRESS_RAW="${DH_FIREWALL_EXTRA_EGRESS:-}"
MANAGED_INBOUND_COMMENT='dockerHosting inbound'
MANAGED_EGRESS_COMMENT='dockerHosting extra egress'

fw_die() {
    echo "[ERROR] $*" >&2
    exit 1
}

# valid_port N — 1..65535, no leading zeros
valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535))
}

# valid_ipv4_dest ADDR[/PREFIX] — dotted quad, octets 0..255, prefix 1..32,
# and for a CIDR no host bits set (ufw stores the network address; a
# non-canonical CIDR would never match its own rule on a later re-run).
valid_ipv4_dest() {
    local dest="$1" prefix="" o1 o2 o3 o4 o ip mask
    [[ "$dest" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?$ ]] || return 1
    o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    prefix="${BASH_REMATCH[6]}"
    for o in "$o1" "$o2" "$o3" "$o4"; do
        [[ "$o" =~ ^(0|[1-9][0-9]*)$ ]] && ((10#$o <= 255)) || return 1
    done
    if [[ -n "$prefix" ]]; then
        # /0 is "anywhere": it would defeat the egress allow-list and alias
        # the fixed outbound rules, so it is refused.
        [[ "$prefix" =~ ^[1-9][0-9]?$ ]] && ((10#$prefix <= 32)) || return 1
        ip=$(((o1 << 24) | (o2 << 16) | (o3 << 8) | o4))
        mask=$(((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF))
        ((ip & ~mask & 0xFFFFFFFF)) && return 1
    fi
    return 0
}

set -f # split the lists on whitespace, never glob
INBOUND_PORTS=()
if [[ "$INBOUND_PORTS_RAW" == "none" ]]; then
    : # no public service ports
else
    for entry in $INBOUND_PORTS_RAW; do
        if [[ ! "$entry" =~ ^([0-9]+)/(tcp|udp)$ ]] || ! valid_port "${BASH_REMATCH[1]}"; then
            fw_die "DH_FIREWALL_INBOUND_PORTS: invalid entry '$entry' (expected port/proto, e.g. 443/tcp, or the single word 'none')"
        fi
        if [[ "$entry" == "22/tcp" ]]; then
            echo "[INFO] DH_FIREWALL_INBOUND_PORTS: 22/tcp is always allowed (SSH) — ignoring the duplicate entry"
            continue
        fi
        INBOUND_PORTS+=("$entry")
    done
fi

EXTRA_EGRESS=()
for entry in $EXTRA_EGRESS_RAW; do
    e_dest="" e_port=""
    if [[ "$entry" =~ ^(tcp|udp):([0-9./]+):([0-9]+)$ ]]; then
        e_dest="${BASH_REMATCH[2]}" e_port="${BASH_REMATCH[3]}"
    fi
    if [[ -z "$e_dest" ]] || ! valid_ipv4_dest "$e_dest" || ! valid_port "$e_port"; then
        fw_die "DH_FIREWALL_EXTRA_EGRESS: invalid entry '$entry' (expected proto:destination:port, proto tcp|udp, destination an IPv4 address or network CIDR, e.g. tcp:203.0.113.10:5432)"
    fi
    EXTRA_EGRESS+=("$entry")
done
set +f

# ── Auto-detach via systemd-run ─────────────────────────────────────────────
# Re-exec under a transient systemd unit so the reconfiguration survives a
# stalled SSH session. The unit is owned by systemd, not by the user session,
# so SIGHUP to the SSH shell does not propagate to it. We `--wait --pty` so
# interactive output is preserved; if the SSH session dies mid-run, reconnect
# and inspect with `journalctl -u <unit> -b` (the unit name is printed below).
if [[ "${UFW_DETACHED:-0}" != "1" ]] &&
    [[ "$NO_DETACH" == false ]] &&
    command -v systemd-run > /dev/null 2>&1 &&
    [[ -S /run/dbus/system_bus_socket ]]; then
    UNIT="ufw-reconfig-$$"
    # systemd-run does not inherit the caller's environment: forward the
    # firewall configuration explicitly (only when set, so the default
    # invocation is unchanged).
    SETENV_ARGS=()
    [[ -n "${DH_FIREWALL_INBOUND_PORTS:-}" ]] &&
        SETENV_ARGS+=("--setenv=DH_FIREWALL_INBOUND_PORTS=$DH_FIREWALL_INBOUND_PORTS")
    [[ -n "${DH_FIREWALL_EXTRA_EGRESS:-}" ]] &&
        SETENV_ARGS+=("--setenv=DH_FIREWALL_EXTRA_EGRESS=$DH_FIREWALL_EXTRA_EGRESS")
    LOGFILE="/var/log/${UNIT}.log"
    echo "[INFO] Detaching firewall reconfiguration as systemd unit: $UNIT"
    echo "[INFO] Output is also captured at: $LOGFILE"
    echo "[INFO] If SSH stalls, reconnect and run: cat $LOGFILE"
    exec systemd-run \
        --unit="$UNIT" \
        --collect \
        --setenv=UFW_DETACHED=1 \
        --setenv=UFW_LOGFILE="$LOGFILE" \
        "${SETENV_ARGS[@]}" \
        --pty --wait --quiet \
        "$0" "$@"
fi

# Inside the detached unit, tee everything to the log file so SSH death
# can't hide the failure reason. --pty hands stdout/stderr to a tty owned
# by the user session; the file gives us a stable, persistent copy.
if [[ "${UFW_DETACHED:-0}" == "1" && -n "${UFW_LOGFILE:-}" ]]; then
    exec > >(tee -a "$UFW_LOGFILE") 2>&1
fi

echo "[INFO] Configuring UFW firewall..."

if ! command -v ufw &> /dev/null; then
    echo "[INFO] Installing UFW..."
    apt-get install -y ufw
fi

UFW_ACTIVE=false
if ufw status 2> /dev/null | grep -q "Status: active"; then
    UFW_ACTIVE=true
fi

if [[ "$UFW_ACTIVE" == true && "$FORCE" == false ]]; then
    echo "[INFO] Firewall already active — skipping (use --force to reapply rules in place)"
    ufw status verbose
    exit 0
fi

# ── Optional clean slate ────────────────────────────────────────────────────
# --reset wipes ufw user rules and disables it before we reconfigure. Safe
# for the live SSH session: `ufw --force reset` sets policies back to ACCEPT
# (effectively no firewall) and backs up the prior config to /etc/ufw/*.<ts>.
# We then fall through into the normal cold-start path below, which already
# includes the tcp_loose conntrack safeguard.
if [[ "$RESET" == true ]]; then
    echo "[INFO] Resetting UFW (--reset) — prior rules backed up to /etc/ufw/*.<timestamp>"
    ufw --force reset > /dev/null
    UFW_ACTIVE=false

    # Strip any dockerHosting markers left in before.rules from prior
    # observability configurations. These reference an ipset (obs_egress_ips)
    # which may no longer exist; iptables-restore fails the entire rule load
    # if it encounters a reference to a missing set, leaving ufw in a partial
    # state with the default DROP policy active but the conntrack ESTABLISHED
    # accept rule never loaded — which kills in-flight SSH sessions.
    if [[ -f /etc/ufw/before.rules ]] && grep -q 'dockerHosting:' /etc/ufw/before.rules; then
        echo "[INFO] Stripping dockerHosting markers from /etc/ufw/before.rules"
        sed -i '/dockerHosting:/d' /etc/ufw/before.rules
    fi
    if [[ -f /etc/ufw/before6.rules ]] && grep -q 'dockerHosting:' /etc/ufw/before6.rules; then
        sed -i '/dockerHosting:/d' /etc/ufw/before6.rules
    fi
fi

# ── Managed-rule helpers ────────────────────────────────────────────────────
# inbound_comment PORT — today's comments for the default ports, so a host on
# the defaults gets byte-for-byte the rules it always had.
inbound_comment() {
    case "$1" in
        80/tcp) echo 'HTTP' ;;
        443/tcp) echo 'HTTPS' ;;
        8443/tcp) echo 'Kong API gateway' ;;
        *) echo "$MANAGED_INBOUND_COMMENT" ;;
    esac
}

# rule_key TOKEN... — order-independent identity of a simple ufw rule, from
# either the form this script adds or the form `ufw show added` prints:
# "<dir>|<proto>|<to>|<port>|<from>|<extra>". <extra> collects anything this
# parser does not model (interfaces, app profiles, ...) so such rules never
# compare equal to a managed one.
rule_key() {
    local dir=in proto=any to=any port=any from=any extra="" t
    while (($#)); do
        t="$1"
        shift
        case "$t" in
            allow) ;;
            in | out) dir="$t" ;;
            proto) proto="${1:-}" && shift ;;
            to) to="${1:-}" && shift ;;
            from) from="${1:-}" && shift ;;
            port) port="${1:-}" && shift ;;
            [0-9]*/tcp | [0-9]*/udp) port="${t%/*}" proto="${t#*/}" ;;
            *) extra+="${t};" ;;
        esac
    done
    [[ "$to" == "0.0.0.0/0" ]] && to=any
    [[ "$from" == "0.0.0.0/0" ]] && from=any
    to="${to%/32}" from="${from%/32}"
    echo "${dir}|${proto}|${to}|${port}|${from}|${extra}"
}

# split_egress PROTO:DEST:PORT — sets e_proto, e_dest, e_port.
split_egress() {
    e_proto="${1%%:*}"
    e_port="${1##*:}"
    e_dest="${1#*:}"
    e_dest="${e_dest%:*}"
}

# desired_managed_keys — keys of every managed rule the current config wants.
desired_managed_keys() {
    local port entry e_proto e_dest e_port
    for port in "${INBOUND_PORTS[@]}"; do
        rule_key allow in "$port"
    done
    for entry in "${EXTRA_EGRESS[@]}"; do
        split_egress "$entry"
        rule_key allow out proto "$e_proto" to "$e_dest" port "$e_port"
    done
}

# is_managed_rule KEY COMMENT — true if this script owns the rule.
is_managed_rule() {
    local key="$1" comment="$2"
    case "$key" in
        # Lock-out protection: never treat an SSH rule as managed.
        *"|22|"*) return 1 ;;
    esac
    case "$comment" in
        "$MANAGED_INBOUND_COMMENT") [[ "$key" == in\|* ]] ;;
        "$MANAGED_EGRESS_COMMENT") [[ "$key" == out\|* ]] ;;
        HTTP) [[ "$key" == "in|tcp|any|80|any|" ]] ;;
        HTTPS) [[ "$key" == "in|tcp|any|443|any|" ]] ;;
        "Kong API gateway") [[ "$key" == "in|tcp|any|8443|any|" ]] ;;
        *) return 1 ;;
    esac
}

# prune_stale_managed_rules — delete managed rules not in the desired set.
prune_stale_managed_rules() {
    local added line rest comment key wanted
    local safe_rule_re='^[A-Za-z0-9 ./:_-]+$'
    local -a lines tokens
    wanted="$(desired_managed_keys)"
    if ! added="$(ufw show added 2> /dev/null)"; then
        echo "[WARN] Could not list existing ufw rules — skipping removal of stale managed rules"
        return 0
    fi
    # Split on newlines, then on single spaces, with globbing off so a rule
    # can never expand into file names (bash 3.2 compatible: no mapfile).
    set -f
    local IFS=$'\n'
    # shellcheck disable=SC2206 # deliberate split, IFS=newline and set -f
    lines=($added)
    for line in "${lines[@]}"; do
        [[ "$line" =~ ^ufw\ (allow\ .*)\ comment\ \'(.*)\'$ ]] || continue
        rest="${BASH_REMATCH[1]}" comment="${BASH_REMATCH[2]}"
        [[ "$rest" =~ $safe_rule_re ]] || continue
        IFS=' '
        # shellcheck disable=SC2206 # deliberate split, IFS=space and set -f
        tokens=($rest)
        IFS=$'\n'
        key="$(rule_key "${tokens[@]}")"
        is_managed_rule "$key" "$comment" || continue
        grep -qxF -- "$key" <<< "$wanted" && continue
        echo "[INFO] Removing firewall rule no longer configured: ufw $rest # $comment"
        ufw delete "${tokens[@]}" > /dev/null
    done
    set +f
}

# ── SSH first, always ───────────────────────────────────────────────────────
# Add SSH inbound before anything else so a cold `ufw enable` (below) loads
# this rule alongside the new default-deny in a single atomic apply.
echo "[INFO] Ensuring SSH inbound allow rule is present..."
ufw allow in 22/tcp comment 'SSH' > /dev/null

# ── Converge: drop managed rules that are no longer configured ──────────────
# Only rules this script owns are considered: the public inbound ports (the
# legacy HTTP/HTTPS/Kong comments on 80/443/8443, or the dockerHosting inbound
# comment) and the dockerHosting extra egress rules. SSH, the private ranges
# and anything an operator added by hand are never deleted. Each stale rule is
# removed with a single `ufw delete <rule>`, which updates the running
# firewall in place (no reset, no disable/enable cycle).
prune_stale_managed_rules

# ── Public inbound service ports (DH_FIREWALL_INBOUND_PORTS) ────────────────
for port in "${INBOUND_PORTS[@]}"; do
    ufw allow in "$port" comment "$(inbound_comment "$port")" > /dev/null
done

# ── Private-range inbound (always) ──────────────────────────────────────────
ufw allow in from 10.0.0.0/8 > /dev/null
ufw allow in from 172.16.0.0/12 > /dev/null
ufw allow in from 192.168.0.0/16 > /dev/null

# ── Outbound ────────────────────────────────────────────────────────────────
ufw allow out 53/udp comment 'DNS' > /dev/null
ufw allow out 53/tcp comment 'DNS (TCP)' > /dev/null
ufw allow out 853/tcp comment 'DNS over TLS' > /dev/null
ufw allow out 80/tcp comment 'HTTP out' > /dev/null
ufw allow out 443/tcp comment 'HTTPS out' > /dev/null
ufw allow out 123/udp comment 'NTP' > /dev/null
ufw allow out 587/tcp comment 'SMTP submission' > /dev/null
ufw allow out on lo > /dev/null
ufw allow out to 10.0.0.0/8 > /dev/null
ufw allow out to 172.16.0.0/12 > /dev/null
ufw allow out to 192.168.0.0/16 > /dev/null

# ── Extra egress (DH_FIREWALL_EXTRA_EGRESS) ─────────────────────────────────
for entry in "${EXTRA_EGRESS[@]}"; do
    split_egress "$entry"
    ufw allow out proto "$e_proto" to "$e_dest" port "$e_port" comment "$MANAGED_EGRESS_COMMENT" > /dev/null
done

# ── Default policies ────────────────────────────────────────────────────────
# Applied AFTER allow rules. On a running ufw, each `ufw default` writes the
# new policy and performs an internal sync that preserves established
# conntrack. On an inactive ufw, these are config-only until `ufw enable`.
ufw default deny incoming > /dev/null
ufw default deny outgoing > /dev/null
ufw default allow forward > /dev/null

if [[ "$UFW_ACTIVE" == false ]]; then
    # Preserve existing connections (notably the SSH session running this
    # script) across the cold start. Until ufw enables, nf_conntrack is not
    # loaded and the live SSH connection has no entry in the conntrack table.
    # When ufw enable loads conntrack, mid-stream packets from that session
    # cannot be matched against a SYN and — with the kernel default
    # nf_conntrack_tcp_loose=0 — are classified as INVALID and dropped by
    # ufw's INVALID-drop rule. Setting tcp_loose=1 makes conntrack accept
    # mid-stream packets as ESTABLISHED so the existing session survives.
    modprobe nf_conntrack > /dev/null 2>&1 || true
    if [[ -w /proc/sys/net/netfilter/nf_conntrack_tcp_loose ]]; then
        echo "[INFO] Setting nf_conntrack_tcp_loose=1 to preserve in-flight sessions"
        echo 1 > /proc/sys/net/netfilter/nf_conntrack_tcp_loose
    fi

    echo "[INFO] Enabling UFW firewall (cold start)..."
    ufw --force enable
else
    echo "[INFO] Rules applied to running firewall (no disable/enable cycle)"
fi

echo ""
echo "[INFO] Firewall configuration complete!"
ufw status verbose
echo ""

echo "[INFO] Default rules configured:"
if [[ "$INBOUND_PORTS_RAW" == "$DEFAULT_INBOUND_PORTS" ]]; then
    echo "  - Inbound:  SSH (22), HTTP (80), HTTPS (443), Kong API gateway (8443), Docker bridge networks (10/8, 172.16/12, 192.168/16)"
else
    echo "  - Inbound:  SSH (22), public ports: ${INBOUND_PORTS[*]:-none}, Docker bridge networks (10/8, 172.16/12, 192.168/16)"
fi
echo "  - Outbound: DNS (53), DNS-over-TLS (853), HTTP (80), HTTPS (443), NTP (123/udp), SMTP (587), loopback, Docker bridge networks (10/8, 172.16/12, 192.168/16)"
if ((${#EXTRA_EGRESS[@]})); then
    echo "  - Extra egress (DH_FIREWALL_EXTRA_EGRESS): ${EXTRA_EGRESS[*]}"
fi
echo "  - Forward:  ALLOW (Docker bridge networking — containers route via the host bridge)"
echo "  - All other inbound/outbound: DENIED"
echo ""
echo "[INFO] To allow additional ports, use:"
echo "  sudo ufw allow <port>/tcp    # inbound"
echo "  sudo ufw allow out <port>/tcp  # outbound"
echo ""
