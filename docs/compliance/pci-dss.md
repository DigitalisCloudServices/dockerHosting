# PCI DSS v4.0 — Conditional Scope

> **Audit note, 2026-12-23.** This page was last fully reviewed on 2026-05-03 and partly edited on 2026-12-08. Some claims were corrected on 2026-12-23. The scores were not recalculated and are to be re-scored. Items marked *under review* are tracked by number in the private gap register.

## Overview

PCI DSS v4.0 is the Payment Card Industry Data Security Standard. It applies to all entities that store, process, or transmit cardholder data (CHD), and to all systems within the Cardholder Data Environment (CDE) or directly connected to it.

**Scope caveat:** We are not a PCI business. However, some applications hosted on this infrastructure may process or transmit payment card data. The deploying organisation must perform a scoping exercise to determine whether any hosted application brings these servers into CDE or connected-system scope. All assessments below assume CDE scope applies; if no CHD flows through these servers the framework does not apply.

## Why It's Relevant

Any application that accepts, processes, or transmits payment card data — even via a redirect to a third-party payment processor — may require these servers to meet PCI DSS requirements as part of the connected system scope or shared hosting assessment. Understanding the technical posture ahead of any scoping exercise or QSA engagement avoids surprises.

PCI DSS v4.0 raised the bar on several controls (MFA, TLS requirements, WAF for public-facing apps) compared to v3.2.1. The architecture already satisfies several of those elevated requirements.

## Executive Summary

**Estimated technical readiness (if CDE in scope): ~65% (known) ~ ~72% (assumed)** — to be re-scored

The score dates from 2026-05-03 and does not take the items under review into account.

The range reflects controls satisfied by external architecture pending deployment validation: MFA at VPN/bastion (Req 8.4.2), Cloudflare WAF (Req 6.4.2 — already marked closed), platform-level container egress filtering (Req 1.3.2), and NewRelic log retention configuration (Req 10.5.1). The lower figure reflects scripts and directly verifiable host controls alone.

The Cloudflare WAF satisfies Req 6.4.2 (WAF for public-facing applications). **Req 10.3.3 (remote log server) is no longer recorded as closed; it is under review (G10).** The four-layer perimeter exceeds Req 1's network security expectations for web traffic. MFA is satisfied at the VPN/bastion access layer.

The main blockers for PCI attestation are: Docker container egress at host level (Req 1.3.2 — platform/network-level controls assumed but require deployment-specific validation), host anti-malware (Req 5 — addressed as an architectural position), the items under review for Req 2.2.7 (G2), 7.2 (G13), 10.3.3 and 10.5.1 (G5, G10), and third-party testing (Req 11 — requires external vendor engagement regardless of technical posture).

---

## Scope

### In Scope (Technical Requirements Assessed)

| Requirement | Description |
|---|---|
| Req 1 | Network security controls |
| Req 2 | Secure configurations for all system components |
| Req 4 | Protect cardholder data with strong cryptography during transmission |
| Req 5 | Protect all systems and networks from malicious software |
| Req 6 | Develop and maintain secure systems and software |
| Req 7 | Restrict access to system components and cardholder data |
| Req 8 | Identify users and authenticate access to system components |
| Req 10 | Log and monitor all access to system components and cardholder data |
| Req 11 | Test security of systems and networks regularly |

### Out of Scope (Technical Project Boundary)

| Requirement | Reason |
|---|---|
| Req 3 — Protect stored account data | Application-level; no CHD stored on host OS by design |
| Req 9 — Physical security | Datacenter responsibility |
| Req 12 — Policies, processes, and programmes | Organisational governance |
| QSA engagement and Report on Compliance | Organisational commitment; requires external qualified assessor |
| Network diagram documentation | Operational deliverable |
| CDE scoping documentation | Organisational deliverable; depends on application architecture |

---

## External Controls

| Control | Provider | PCI Requirement |
|---|---|---|
| DDoS mitigation (L3/L4/L7) | Cloudflare | Req 1 — Availability and boundary protection |
| WAF + OWASP managed ruleset | Cloudflare | Req 6.4.2 — WAF for public-facing apps — **closed** |
| Edge Firewall (default-deny) | Operator-managed | Req 1.2.1 — Inbound deny-default |
| Application-layer WAF | ModSecurity (DMZ) | Req 1.4.1 — Controls between trusted/untrusted networks |
| TLS at Cloudflare edge | Cloudflare | Req 4.2.1 — Strong cryptography in transit |
| MFA enforcement | VPN / SSH bastion | Req 8.4.2 — MFA for all non-console admin access to CDE |
| Remote log storage + off-host retention | Under review (G10) | Req 10.3.3 — Remote/off-host log server |
| Infrastructure monitoring + alerting | NewRelic (optional agent) | Host and container metrics |
| Block device encryption | VM hypervisor | Req 3.5 — Encryption at rest (infrastructure layer) |
| Application-layer encryption | Applications | Req 3.5 — Encryption at rest (data layer) |
| Signed artefact delivery | CI/CD | Req 6.3 — Vulnerability management via secure delivery |

---

## Requirement Assessment

### Requirement 1 — Network Security Controls

| Control | Status | Detail |
|---|---|---|
| 1.1.2 — Network diagram | ~ | Architecture documented; formal network diagram is an operational deliverable |
| 1.2.1 — Inbound deny-default | ✓ | UFW default deny; Cloudflare + Edge FW at internet boundary |
| 1.2.2 — Outbound filtered | ✓ | UFW egress allow-list for host processes |
| 1.3.1 — Restrict inbound to CDE | ~ | UFW default deny; public ports set by `DH_FIREWALL_INBOUND_PORTS` (`configure-firewall.sh`). Limiting SSH to a VPN/bastion depends on the external Edge Firewall — **validate per deployment** |
| 1.3.2 — Restrict outbound from CDE | ~ | Docker bypasses UFW at host level; platform-level and network-level egress controls (Edge Firewall, VM network policy) are assumed to restrict container outbound — **validate per deployment**; host-level control tracked as G1 in the private gap register |
| 1.4.1 — Controls between trusted/untrusted networks | ✓ | Cloudflare → Edge FW → ModSecurity → UFW — layered boundary |
| 1.5.1 — Security controls for untrusted network connections | ✓ | Cloudflare as internet DMZ; SSH hardened; no direct host exposure for web |

**Req 1: Partial.** Strong web-traffic boundary. Docker container egress is uncontrolled at the host level; platform/network-level controls are assumed in place but require deployment-specific validation (G1).

### Requirement 2 — Secure Configurations

| Control | Status | Detail |
|---|---|---|
| 2.2.1 — Hardening standards per component type | ✓ | Extensive hardening scripts for kernel, SSH, Docker, PAM, AppArmor |
| 2.2.4 — Only necessary services / functions enabled | ✓ | Docker-only model; `NoNewPrivileges=true`, `PrivateTmp=true` in systemd |
| 2.2.7 — All non-console admin access encrypted | Under review | Administrative access is by SSH. Not fully met; under review — see G2 in the private gap register |
| 2.3.1 — Wireless environments | N/A | No wireless; server deployment |

**Req 2: Partial.** 2.2.7 is under review (G2).

### Requirement 4 — Protect Cardholder Data in Transit

| Control | Status | Detail |
|---|---|---|
| 4.2.1 — Only trusted TLS | ✓ | No TLS 1.0/1.1 at the Cloudflare edge; TLS 1.3 only at Traefik (ML-KEM hybrid key exchange); backend certificates verified against the site CA where one exists |
| 4.2.1.1 — Inventory of trusted keys/certs | ~ | Let's Encrypt / Cloudflare-managed at edge; no formal certificate inventory |
| 4.2.2 — No insecure protocols | ✓ | SSH only (strong ciphers); no FTP, Telnet, HTTP without redirect |

**Req 4: Good.**

### Requirement 5 — Protect Against Malicious Software

| Control | Status | Detail |
|---|---|---|
| 5.2.1 — Anti-malware deployed on all applicable components | Architectural exception | See below |
| 5.2.2 — Anti-malware detects, prevents, and alerts | Architectural exception | See below |
| 5.3.1 — Anti-malware solution kept current | Architectural exception | See below |
| 5.4.1 — Phishing attacks addressed | N/A | Server infrastructure; email/end-user control |

**Req 5: Architectural position — see below.**

#### Architectural Position: PCI DSS Req 5 and Host Anti-Malware

PCI DSS v4.0 Req 5.2.1 requires anti-malware on all system components. The standard also provides a mechanism for documenting that some components are not at risk from malware, supported by a periodic review.

For this architecture, the compensating control position is:

- **Trivy**: Scans our own images for known vulnerabilities when they are built (coverage under review, G11).
- **AppArmor docker-default + seccomp default**: Constrains container behaviour to a defined safe profile at runtime; prevents execution of processes outside the allowed profile.
- **CI/CD signed artefacts**: Artifact packages are signed and encrypted in CI (verification under review, G12).
- **Automatic OS security updates**: Keeps the host OS free of known OS-level exploitable vulnerabilities daily.
- **Cloudflare WAF + ModSecurity**: Blocks malicious web content at the perimeter before it reaches the host.
- **AppArmor on host OS**: MAC policy constrains processes on the host OS itself.

A PCI QSA may accept this compensating control argument under PCI DSS v4.0's customised approach provisions (section 3.3), or may require a formal Compensating Control Worksheet (CCW). If a QSA insists on a host AV product regardless, ClamAV installation is tracked as a contingency item in the private gap register.

### Requirement 6 — Develop and Maintain Secure Systems

| Control | Status | Detail |
|---|---|---|
| 6.3.1 — Vulnerability management process | ~ | `unattended-upgrades` daily; our own images are scanned when they are built; on-demand report on the host (`run-report.sh`) |
| 6.3.3 — All components protected from known vulnerabilities | Under review | OS: daily patches. Our own images: scanned when they are built. Cloudflare: vendor-managed. Not fully met; under review — see G11 in the private gap register |
| 6.4.1 — Public-facing web apps address common vulnerabilities | ✓ | Cloudflare WAF + ModSecurity + Traefik security headers |
| 6.4.2 — WAF or DAST for public-facing web applications | ✓ | **Closed** — Cloudflare WAF (OWASP managed ruleset) + ModSecurity WAF |

**Req 6: Partial.** Cloudflare + ModSecurity close Req 6.4.2 where both are in place. Image checks are under review (G11).

### Requirements 7 and 8 — Access Control and Authentication

| Control | Status | Detail |
|---|---|---|
| 7.2.1 — Access based on least privilege | Under review | Not fully met; under review — see G13 in the private gap register |
| 7.2.2 — Access assigned based on job function | Under review | Each site has its own system user with a `nologin` shell. Not fully met; under review — see G13 in the private gap register |
| 8.2.1 — Unique IDs for all users | ✓ | Dedicated per-site users; no shared accounts |
| 8.3.4 — Invalid auth attempts locked | ✓ | PAM pam_faillock: 5 attempts → 15-min lockout; fail2ban progressive bans |
| 8.3.6 — Minimum password complexity | ✓ | PAM: 14 chars, uppercase/lowercase/digit/special, 5-password history |
| 8.4.2 — MFA for all non-console admin access into CDE | ✓ (at access layer) | MFA enforced at VPN/bastion before SSH is network-reachable; Req 8.4.2 satisfied at the architectural access boundary |

**Req 7: Under review (G13). Req 8: Good**, with MFA satisfied at the VPN/bastion.

### Requirement 10 — Log and Monitor All Access

| Control | Status | Detail |
|---|---|---|
| 10.2.1 — Audit logs for specified events | ✓ | auditd 28+ rules: auth, privilege escalation, file changes, network, Docker |
| 10.2.2 — Audit logs with required fields | ✓ | auditd captures timestamp, event type, subject, action, outcome |
| 10.3.2 — Audit logs protected from destruction | Under review | Immutable auditd ruleset (`-e 2`). Not fully met; under review — see G10 in the private gap register |
| 10.3.3 — Audit logs backed up to remote log server | Under review | Previously recorded as closed. Not fully met; under review — see G10 in the private gap register |
| 10.4.1 — Log review at least daily | Under review | Not fully met; under review — see G10 in the private gap register |
| 10.5.1 — Retain logs for 12 months, 3 months accessible | Under review | Local rotation. Not fully met; under review — see G5 and G10 in the private gap register |
| 10.6.1 — Time synchronisation | ✓ | chrony with ≥2 agreeing pool sources |
| 10.7.1 — Failures of security controls detected and reported | Under review | Not fully met; under review — see G14 in the private gap register |

**Req 10: Partial.** Audit events are recorded on the host. Off-host copies, retention, review and alerting are under review (G5, G10, G14).

### Requirement 11 — Test Security of Systems and Networks

| Control | Status | Detail |
|---|---|---|
| 11.2.1 — Internal vulnerability scans quarterly | ~ | lynis and docker-bench-security available; not yet scheduled quarterly — see the private gap register |
| 11.2.2 — External vulnerability scans quarterly by PCI ASV | ✗ | Requires third-party PCI SSC Approved Scanning Vendor engagement |
| 11.3.1 — External penetration test annually | ✗ | Requires CREST-accredited provider engagement |
| 11.3.2 — Internal penetration test annually | ✗ | Requires qualified internal or external resource |
| 11.4.1 — Intrusion detection | ~ | Cloudflare WAF + ModSecurity at perimeter; NewRelic infrastructure monitoring on host; no kernel-level IDS |
| 11.5.1 — Change detection (FIM) | ~ | AIDE runs daily. Alerting is under review (G14) |

**Req 11: Incomplete** — pen testing and ASV scans require third-party engagement regardless of technical posture. This cannot be met by infrastructure scripts.

#### Note on External Testing and the Perimeter Architecture

PCI ASV scans and pen tests must account for two distinct attack surfaces:

| Surface | What It Tests |
|---|---|
| **Cloudflare-fronted domains** (internet-facing) | Cloudflare's edge security posture; WAF bypass attempts; business logic at the application layer |
| **Origin server IP** (SSH on port 22; VPN/bastion-accessible) | SSH hardening; host OS; Docker daemon; container runtime; kernel |

Cloudflare is itself PCI DSS Level 1 certified. ASV scanning of Cloudflare-proxied domains tests Cloudflare's surface. The origin server IP must be separately declared to the ASV for SSH and any other directly exposed services.

---

## Why Excluded Today

PCI DSS does not currently apply — we are not a PCI business. If a hosted application brings these servers into CDE or connected-system scope, a QSA engagement and formal scoping exercise would be required. This documentation provides the technical starting point for that conversation.

Full PCI attestation requires:
- A QSA to review and attest (Req 12 / ROC)
- Quarterly ASV external scans (Req 11.2.2) — vendor engagement
- Annual penetration testing (Req 11.3) — vendor engagement

These are ongoing operational and vendor commitments that cannot be met by infrastructure scripts. If CDE scope is determined to apply, the primary infrastructure work is: adding host-level container egress control (G1; platform/network-level compensating controls assumed in place — validate first), closing the items under review (G2, G5, G10, G13), and either accepting the Req 5 architectural position with a CCW or installing ClamAV as a contingency.

Open technical gaps are tracked in the private gap register.

---

*Last full review: 2026-05-03. Claims corrected: 2026-12-23.*
