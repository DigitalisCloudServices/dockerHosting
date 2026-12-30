# UK NCSC Cloud Security Principles

> **Audit note, 2026-12-23.** This page was last fully reviewed on 2026-05-03 and partly edited on 2026-12-08. Some claims were corrected on 2026-12-23. The scores were not recalculated and are to be re-scored. Items marked *under review* are tracked by number in the private gap register.

## Overview

The UK National Cyber Security Centre (NCSC) Cloud Security Principles define 14 security properties that cloud and hosting services should satisfy to protect the data and workloads they host. Originally developed to underpin the UK government's G-Cloud and Digital Marketplace frameworks, they are widely used as a reference for cloud security due diligence and procurement assessments across the public and private sectors.

The 14 principles are:

1. Data in transit protection
2. Asset protection and resilience
3. Separation between users
4. Governance framework
5. Operational security
6. Personnel security
7. Secure development
8. Supply chain security
9. Secure user management
10. Identity and authentication
11. External interface protection
12. Secure service administration
13. Audit information and alerting for customers
14. Secure use of the service

## Why It's Relevant

The NCSC Cloud Security Principles are a practical, UK-government-backed reference framework for cloud hosting services. They are:
- Required or referenced by UK public sector procurement frameworks (G-Cloud, Crown Commercial Service)
- Commonly used by UK enterprise procurement teams assessing cloud hosting vendors
- Aligned with the NCSC Cyber Assurance Framework and the CE+ scheme
- A credible, vendor-neutral baseline for documenting the security posture of a hosting service

Even for organisations outside G-Cloud scope, alignment with the 14 principles provides a structured and UK-recognised way to articulate the security properties of hosted infrastructure.

## Executive Summary

**Estimated NCSC Cloud Principles technical readiness: ~75% ~ ~82%** — to be re-scored

The score dates from 2026-05-03 and does not take the items under review into account. The ticks in the headings of Principles 3, 5, 8, 9 and 12 are also to be re-assessed.

The range reflects controls satisfied by external architecture pending deployment validation: MFA at VPN/bastion (Principle 10), the full Cloudflare + Edge Firewall + ModSecurity perimeter (Principles 1, 3, 11), platform-level container egress filtering, and NewRelic log retention configuration.

The architecture maps strongly onto Principles 1 (data in transit), 2 (asset protection), 3 (separation), 5 (operational security), 7 (secure development), 8 (supply chain), 9 (user management), 10 (identity), 11 (external interfaces), and 12 (service administration). The main partial-coverage areas are Principle 4 (governance framework — organisational documentation), Principle 6 (personnel security — HR processes), Principle 13 (customer-facing audit information — no customer portal), and Principle 14 (customer guidance for secure use).

---

## Scope

### In Scope (Technical Principles)

| Principle | Description |
|---|---|
| 1 — Data in transit protection | TLS configuration, cipher management |
| 2 — Asset protection and resilience | Hardening, FIM, IaC DR |
| 3 — Separation between users | Per-site isolation, Docker network policy |
| 5 — Operational security | Monitoring, patching, vulnerability management |
| 7 — Secure development | IaC, testing, code validation |
| 8 — Supply chain security | Container scanning, signed artefacts |
| 9 — Secure user management | SSH, PAM, sudoers, access model |
| 10 — Identity and authentication | MFA, key-only SSH, PAM lockout |
| 11 — External interface protection | Perimeter architecture, UFW, Cloudflare |
| 12 — Secure service administration | Admin access controls, audit logging |

### Out of Scope

| Principle | Reason |
|---|---|
| 4 — Governance framework | Requires formal ISMS documentation and management commitment; organisational deliverable |
| 6 — Personnel security | Background screening, HR security, joiners/movers/leavers processes; organisational |
| 13 — Audit information and alerting for customers (full) | Customer-facing audit portal not implemented; NewRelic is operator-facing only |
| 14 — Secure use of the service (guidance aspect) | Customer security guidance documentation is an organisational deliverable |
| G-Cloud supplier submission | Requires formal supplier registration with Crown Commercial Service |

---

## External Controls

| Control | Provider | NCSC Principle |
|---|---|---|
| DDoS mitigation (L3/L4/L7) | Cloudflare | P1 (transit), P2 (resilience), P11 (external interface) |
| WAF + OWASP managed ruleset | Cloudflare | P11 — External interface protection; P5 — Malicious traffic filtering |
| Application-layer WAF | ModSecurity (DMZ) | P11 — DMZ boundary; P5 — Web attack detection |
| MFA enforcement | VPN / SSH bastion | P10 — MFA for all administrative access |
| Remote log retention and alerting | Under review (G10) | P5 (operational monitoring), P13 (operator audit information). The optional NewRelic agent covers metrics |
| Block device encryption | VM hypervisor | P2 — Asset protection (encryption at rest) |
| Application-layer encryption | Applications | P1 / P2 — Data protection at rest within applications |
| Signed artefact delivery | CI/CD | P8 — Supply chain integrity |
| Application data backup + external replication | Application team | P2 — Data resilience and recovery |
| IaC-based DR (~20 min recovery) | Architecture | P2 — Infrastructure resilience |

---

## Principle Assessment

### Principle 1 — Data in Transit Protection (✓)

| Area | Status | Detail |
|---|---|---|
| TLS for all web traffic | ✓ | Cloudflare edge AEAD ciphers, no TLS 1.0/1.1; Traefik TLS 1.3 only with ML-KEM hybrid (post-quantum) key exchange (strict SNI optional) — `templates/traefik/tls.yml` |
| No plaintext protocols | ✓ | No FTP, Telnet, unencrypted HTTP without redirect; SSH only for admin |
| SSH cipher strength | ✓ | ChaCha20-Poly1305, AES-GCM only; Ed25519 keys first (RSA deprecated, reported per user; `DH_SSH_ALLOW_RSA=no` removes it); post-quantum hybrid key exchange (ML-KEM / sntrup761) — `harden-ssh.sh` |
| Certificate management | ~ | Let's Encrypt / Cloudflare-managed at edge; no formal certificate inventory |

### Principle 2 — Asset Protection and Resilience (✓)

| Area | Status | Detail |
|---|---|---|
| Physical security | Out of scope | Datacenter responsibility |
| Host OS hardening | ✓ | Comprehensive hardening: kernel sysctl, SSH, PAM, AppArmor, shared memory |
| Container image security | Under review | Our own images are scanned when they are built. Not fully met; under review — see G11 in the private gap register |
| File integrity monitoring | ~ | AIDE daily batch; real-time FIM not implemented — see G4 in the private gap register |
| Resilience and recovery | ✓ | IaC rebuild in ~20 min; Cloudflare DDoS for availability; external application data replication |
| Data resilience | ✓ (at appropriate layers) | Block device encryption at VM hypervisor; application-layer encryption and backup |

### Principle 3 — Separation Between Users (✓)

| Area | Status | Detail |
|---|---|---|
| Per-site user isolation | Under review | Dedicated OS user per site with a `nologin` shell. Not fully met; under review — see G13 in the private gap register |
| Container network isolation | ✓ | `icc=false` prevents inter-container communication across bridges; per-site networks |
| Privilege separation | Under review | No shared admin accounts. Not fully met; under review — see G13 in the private gap register |
| Docker userns-remap | Optional | Available as additional kernel-level isolation; prompted during `setup.sh` |

### Principle 4 — Governance Framework (~)

| Area | Status | Detail |
|---|---|---|
| Technical controls documented | ✓ | Full compliance documentation; controls mapped to multiple frameworks |
| Formal security management framework | ~ | No formal ISMS; technical controls are in place but policies and management commitment are organisational |
| Risk management process | Out of scope | Organisational deliverable |

### Principle 5 — Operational Security (✓)

| Area | Status | Detail |
|---|---|---|
| Vulnerability management | ~ | `unattended-upgrades` daily OS patches; our own images are scanned when they are built (G11) |
| Security monitoring | Under review | auditd (28+ rules) and fail2ban; NewRelic infrastructure agent optional. Not fully met; under review — see G10 and G14 in the private gap register |
| Protective monitoring | ~ | Cloudflare WAF + ModSecurity real-time web attack detection where in place; AIDE daily FIM, logged locally |
| Configuration management | ✓ | Full IaC; all configuration is version-controlled code; immutable auditd rules |
| Incident response capability | ~ | Detection tooling in place; no formal incident response runbooks (organisational) |

### Principle 6 — Personnel Security (~)

| Area | Status | Detail |
|---|---|---|
| Background screening | Out of scope | HR process; organisational |
| Security awareness training | Out of scope | Personnel controls |
| Access removal on role change | ~ | Per-site accounts managed; no automated joiner/mover/leaver workflow |

### Principle 7 — Secure Development (✓)

| Area | Status | Detail |
|---|---|---|
| Infrastructure as Code | ✓ | All configuration is version-controlled code; no manual server changes |
| Automated testing | ✓ | BATS test suite (973 tests at `26b04e8`); syntax validation in scripts (`sshd -t`, `visudo -c`) |
| CI/CD validation | Under review | shellcheck in CI. Not fully met; under review — see G12 in the private gap register |
| Secure defaults | ✓ | All scripts default to restrictive configuration; optional controls prompted interactively |

### Principle 8 — Supply Chain Security (✓)

| Area | Status | Detail |
|---|---|---|
| Container image vulnerability scanning | Under review | Our own images are scanned when they are built. Not fully met; under review — see G11 in the private gap register |
| Signed software delivery | Under review | CI/CD delivers encrypted, signed artefacts. Not fully met; under review — see G12 in the private gap register |
| OS package integrity | ✓ | APT with signed repositories; `unattended-upgrades` applies only trusted packages |
| Image signing at container layer | Under review | Our own images are signed when they are built — see [cis-docker.md](cis-docker.md) and G11 |

### Principle 9 — Secure User Management (✓)

| Area | Status | Detail |
|---|---|---|
| Authentication controls | ✓ | SSH key-only; no password authentication; `PasswordAuthentication no` |
| Access model | Under review | Per-site users. Not fully met; under review — see G13 in the private gap register |
| Account lockout | ✓ | PAM pam_faillock: 5 attempts → 15-min lockout; fail2ban progressive bans |
| Unique identities | ✓ | Dedicated per-site users; no shared accounts |
| Root login disabled | ✓ | `PermitRootLogin no`; root access requires sudo from named account |

### Principle 10 — Identity and Authentication (✓)

| Area | Status | Detail |
|---|---|---|
| MFA for administrative access | ✓ (at access layer) | MFA enforced at VPN/bastion before SSH is network-reachable; host-level TOTP (`setup-ssh-mfa.sh`) available as defence-in-depth |
| Key-based authentication | ✓ | SSH keys only (Ed25519 first; RSA deprecated and reported); no password authentication over SSH |
| PAM password policy | ✓ | 14 chars minimum; uppercase/lowercase/digit/special; 5-password history; `setup-pam-policy.sh` |

### Principle 11 — External Interface Protection (✓)

| Area | Status | Detail |
|---|---|---|
| Internet-facing boundary | ✓ (assumed) | Cloudflare → Edge Firewall → ModSecurity → UFW. Only UFW is set up by these scripts; the other layers are assumed — **validate per deployment** |
| No unnecessary internet exposure | ~ | Hiding SSH from the internet depends on the external Edge Firewall — **validate per deployment** |
| Container egress | ~ | Docker bypasses UFW at host level; platform-level and network-level external controls assumed in place — **validate per deployment** — see G1 in the private gap register |
| Traefik management port 8080 | Under review | BasicAuth with `openssl rand -hex 20` password (160-bit entropy, bcrypt-hashed). Not fully met; under review — see G2 in the private gap register |

### Principle 12 — Secure Service Administration (✓)

| Area | Status | Detail |
|---|---|---|
| Administrative access hardened | ✓ | SSH with key-only auth; strong AEAD ciphers; no forwarding; no root login |
| Admin access network-restricted | ✓ (assumed) | The VPN/bastion with MFA and the Edge Firewall are external to these scripts — **validate per deployment** |
| Administrative actions audited | ~ | auditd captures privilege escalation, admin commands and file changes |
| Separate admin and user channels | ✓ | SSH for admin; web traffic through Traefik on 80/443 |

### Principle 13 — Audit Information for Customers (~)

| Area | Status | Detail |
|---|---|---|
| Audit logging (operator) | ~ | auditd provides an audit trail for operators |
| Customer-accessible audit logs | ~ | No customer-facing audit portal; application access logs available per-site if configured |
| Log integrity | Under review | Immutable auditd ruleset (`-e 2`). Not fully met; under review — see G10 in the private gap register |
| Log retention | Under review | Local rotation. Not fully met; under review — see G5 in the private gap register |

### Principle 14 — Secure Use of the Service (~)

| Area | Status | Detail |
|---|---|---|
| Technical documentation | ✓ | Scripts are well-documented with inline comments and BATS test coverage |
| Security guidance for operators | ✓ | Compliance documentation suite provides operational security guidance |
| Customer security guidance | ~ | No customer-facing documentation for secure application deployment practices |

---

## Why Excluded Today

The NCSC Cloud Security Principles are a reference framework, not a mandatory certification. G-Cloud supplier status (which formally requires alignment with the principles) requires registration with the Crown Commercial Service and is an organisational decision, not an infrastructure script deliverable.

For Principles 4, 6 and 14, the gaps are primarily organisational documentation and customer-facing tooling. Principles 3, 5, 8, 9, 12 and 13 have infrastructure items under review (G10 to G14).

If G-Cloud supplier registration or a formal NCSC Cloud Security Principles assessment is required, the primary preparation work is: documenting a governance framework (Principle 4), customer-facing security guidance documentation (Principle 14), and considering whether a customer audit portal is in scope (Principle 13).

Open technical gaps are tracked in the private gap register.

---

*Last full review: 2026-05-03. Claims corrected: 2026-12-23.*
