# Known Gaps and Remediation

> **Audit note, 2026-12-23.** Gaps G10 to G15 were added, G2 and G5 changed and C4 closed after a check of the documents against the scripts. This was a check of claims, not a full reassessment. The compliance page percentages have not been recalculated and are to be re-scored. The items marked *under review* are named here without detail; the maintainers hold the detail and the planned fixes.

This document consolidates all open technical gaps across the compliance frameworks tracked in this project. Framework assessment documents are kept clean of gap details; everything actionable lives here.

Gaps are classified as **infrastructure gaps** (require script changes), **configuration actions** (require account/service configuration, no script changes), and **conditional gaps** (only applicable if a specific condition applies — e.g., PCI CDE scope). Items that are organisational or policy in nature are noted separately for completeness but are not tracked here as infrastructure work.

---

## Infrastructure Gaps

Gaps that require new or modified scripts in this repository.

| ID | Gap | Priority | Frameworks | Risk | Compensating Controls | Further Controls | Why Deferred |
|---|---|---|---|---|---|---|---|
| G1 | Docker container egress bypasses UFW — container outbound traffic is unrestricted | P1 | PCI 1.3.2, CE+ Firewalls, NIS2, CIS L1 §3 | Medium-High — compromised container can exfiltrate data or establish C2 without host-level egress detection | AppArmor docker-default limits container behaviour; `icc=false` prevents lateral movement between containers; Cloudflare + ModSecurity reduce initial compromise likelihood at the perimeter. Additionally, host-level, network-level, and wider platform-level external egress controls are assumed to be in place within the deployment environment (Edge Firewall, VM network policy, data centre controls) — **these should be validated** against the actual deployment to confirm egress is restricted at an outer layer | `scripts/harden-docker-egress.sh` — egress allow-list rules in the `DOCKER-USER` iptables chain (the only chain Docker leaves for operator use) | Requires careful design to avoid breaking container DNS and outbound application traffic; wrong rules will silently break deployed sites |
| G2 | Traefik dashboard access control not fully met | P2 | CE+ Firewalls, PCI 1.3, PCI 2.2.7 | Under review (to be re-scored) | Mandatory BasicAuth with `openssl rand -hex 20` password (160 bits of entropy — between AES-128 and AES-256 in key strength) bcrypt-hashed, generated at install by `install-traefik.sh`. Use the dashboard only from the host itself | Under review | Under review |
| G4 | AIDE file integrity monitoring is daily batch only | P3 | ISO A.8.16, NIST SI-7, CIS L1 §4 | Medium — up to 24h window between a file integrity event and detection | Servers are stateless cattle (limited blast radius; rebuild is the response); auditd records syscall events in real time; where the optional NewRelic agent is installed, it provides process-level monitoring | Supplement AIDE with inotifywait-based alerting for high-value paths, or introduce Wazuh agent for real-time FIM | Wazuh is high-effort with significant ongoing operational overhead; the cattle architecture limits blast radius of the detection gap |
| G5 | Audit log retention of 12 months not fully met | To be set | PCI 10.5.1, NIS2 | Medium (compliance; to be re-scored) | Local logrotate retains logs on-host (14 days app / 4 weeks containers) | Set retention to ≥12 months at the log destination (C1) | Depends on G10 |
| G6 | No quarterly internal vulnerability scan schedule | P3 | PCI 11.2.1, NIS2 (effectiveness) | Low — tooling exists; drift may go undetected between ad-hoc reviews | AIDE daily FIM; unattended-upgrades daily; NewRelic infrastructure monitoring where the agent is installed; Trivy scans of our own images when they are built | Add quarterly cron for lynis + docker-bench-security with output shipped to NewRelic log | Low-effort once approach is agreed; deferred pending operational process decisions |
| G10 | Off-host audit logging not fully met | To be set | PCI 10.3.3, ISO A.8.15, NIST AU-9, NIS2, GDPR Art 32, SOC 2 CC7, NCSC P5, CIS Linux §4 | To be scored | Immutable auditd ruleset (`-e 2`) | Under review | Under review; earlier versions of these documents recorded it as closed |
| G11 | Image checks at deployment not fully met | To be set | CIS Docker §4 and §6, PCI 6.3, NIS2, CE+, ISO A.8.8 | To be scored | Our own images are scanned and signed when they are built. Run `scripts/scan-image.sh` before you deploy an image | Under review | Under review |
| G12 | Artifact verification not fully met | To be set | NIS2, CE+, NCSC P7, GDPR Art 32, NIST SI-7 | To be scored | Artifacts are signed and encrypted in CI. Restrict and monitor write access to the artifact bucket | Under review | Fix planned |
| G13 | Least-privilege Docker access not fully met | To be set | CIS Docker §1, CIS Linux §5, ISO A.8.2, NIST AC-6, PCI 7.2, NIS2, CE+, NCSC P9 | To be scored | Site users are system accounts with a `nologin` shell. Treat every account in the `docker` group as an administrator of the host | Under review | Fix planned |
| G14 | Alerting from security tools not fully met | To be set | PCI 10.7.1 and 11.5.1, NIS2, NIST IR-5, ISO A.8.16, CE+ | To be scored | Review the AIDE log in `/var/log/aide/` and the fail2ban log regularly | Under review | Under review |
| G15 | Compose hardening not fully met | To be set | CIS Docker §5, CE+ | To be scored | Set `cap_drop` and `no-new-privileges` in each project's own compose file | Under review | Under review |
| G8 | Backend TLS not verified for sites with no CA of their own | P3 | NCSC P1, NIST SC-8, PCI 4.2.1 | Low-Medium — Traefik → site traffic is on 127.0.0.1 only, but an unverified backend certificate allows a local process to impersonate a backend | Loopback-only upstreams; per-site user isolation; `sync-traefik-backend-ca.sh` verifies every site that has a CA, and run-report §8 counts sites still unverified | Give every site an internal CA (or set `TRAEFIK_BACKEND_CA`) so no site config keeps `insecureSkipVerify` | Depends on each site shipping a CA; the sync only applies a CA after a live handshake proves it verifies |
| G9 | Signatures in certificates and SSH are classical (ECDSA / Ed25519), not post-quantum | P3 (watch) | NCSC PQC migration timeline, NIST IR 8547 | Low today — a quantum computer could later forge signatures, but cannot retroactively break sessions already protected by ML-KEM key exchange | ML-KEM hybrid key exchange on TLS 1.3 (Traefik) and SSH; artifact signatures already ML-DSA-87 + ECDSA P-384; RSA deprecated across the stack | Move to ML-DSA certificates and SSH keys once browsers, public CAs, Go/Traefik and OpenSSH support them | No browser, public CA, Traefik or OpenSSH support for ML-DSA certificates / keys yet |
| G7 | Local volume data not covered by IaC recovery model | Known risk | NIST CP-9, ISO A.8.13 | Medium (transitional) — Docker workloads using local volumes have data that depends on host survival; cattle rebuild model does not cover this data | Per-site user isolation limits cross-container access; application-layer backups cover application data where configured; risk is documented and accepted as transitional | Migrate to external volume mounts (NFS, cloud block storage) as part of the K8s migration path | Architectural dependency on K8s migration; cannot be fully resolved at the host configuration layer |

---

## Configuration Actions

Items that require account or service configuration rather than script changes. No code to write — but must be actioned to close the compliance item.

| ID | Action | Frameworks | Detail |
|---|---|---|---|
| C1 | Set log retention to ≥12 months at the log destination | PCI 10.5.1, NIS2, ISO A.8.15 | Depends on G10. In NewRelic: Logs → Data Management. |
| C2 | Confirm Cloudflare proxy mode (orange cloud) is active on all in-scope DNS records | CE+ Firewalls, PCI 1.3, 6.4.2 | A DNS-only record (grey cloud) exposes the origin IP directly, bypassing the WAF and DDoS protection. Check each DNS record used by hosted sites. |
| C3 | Configure Cloudflare to restrict origin IP access to Cloudflare's published IP ranges on ports 80/443 | CE+ Firewalls, PCI 1.3 | Prevents bypass of Cloudflare by direct connection to the origin IP. Can be implemented as UFW rules allowing only Cloudflare's IP ranges on 80/443, or at the Edge Firewall layer. |
| C4 | **Closed (verified 2026-12-23).** Configure Traefik to trust Cloudflare IP ranges | PCI 10.2.1 (audit accuracy) | `install-traefik.sh` writes the ranges in `templates/traefik/cloudflare-ips.txt` to `forwardedHeaders.trustedIPs` on both public entry points. Keep that file up to date with Cloudflare's published list. |

---

## Conditional Gaps (PCI DSS — Only Applicable if CDE in Scope)

The following gaps only become relevant if a hosted application brings these servers into PCI CDE or connected-system scope. We are not a PCI business; these are tracked proactively.

| ID | Gap | PCI Requirement | Detail |
|---|---|---|---|
| P1 | No PCI ASV external vulnerability scan | Req 11.2.2 | Quarterly external scan by a PCI SSC Approved Scanning Vendor required. Cannot be self-performed. Estimated cost: £500–£2,000/quarter depending on IP scope. |
| P2 | No external penetration test | Req 11.3.1 | Annual external penetration test by a CREST-accredited provider required. Must test both Cloudflare-fronted domains and origin server IP (dual-track). |
| P3 | No internal penetration test | Req 11.3.2 | Annual internal penetration test required. Can be self-performed by qualified staff. |
| P4 | No formal TLS certificate inventory | Req 4.2.1.1 | Inventory of all trusted keys and certificates in the CDE. Cloudflare-managed at edge; Let's Encrypt at Traefik. Operational documentation deliverable. |
| P5 | Host anti-malware (Req 5.2) — architectural position | Req 5.2–5.3 | If a QSA does not accept the compensating control position, ClamAV installation is the fallback. See `pci-dss.md` for the full architectural position. ClamAV integration tracked as contingency item: `scripts/setup-clamav.sh`. |

---

## Out of Scope — Acknowledged

The following items have been raised in the context of compliance assessments and are acknowledged here. They are not infrastructure script work; they belong with the deploying organisation's governance programme.

| Item | Frameworks | Note |
|---|---|---|
| Formal ISMS documentation (SOA, risk register, management review) | ISO 27001 | Organisational governance; cannot be addressed by infrastructure scripts |
| Incident response runbooks and escalation procedures | NIST IR, NIS2, SOC 2 CC7 | Detection tooling is in place; documented response procedures are the organisation's responsibility |
| Staff security awareness training | CE+, NIS2, NIST AT | Personnel controls |
| NIS2 registration with competent authority | NIS2 | Regulatory; depends on organisation's sector and size determination |
| NIS2 incident reporting procedures (24h/72h timelines) | NIS2 Art 23 | Procedural; cannot be met by infrastructure scripts |
| PCI QSA engagement and Report on Compliance | PCI DSS Req 12 | Required for PCI attestation; organisational commitment |
| PCI CDE scoping documentation | PCI DSS | Must be determined by the organisation based on application architecture |
| Supplier contracts and third-party risk registers (Cloudflare, NewRelic) | NIS2, ISO A.5, SOC 2 CC9 | Policy/procurement work |
| Formal change management process | ISO A.8.9, NIST CM-3, SOC 2 CC8 | Git history provides audit trail; a formal CAB is an organisational process decision |
| Block device encryption confirmation | ISO A.8.24, NIST SC-28, PCI Req 3, GDPR Art 32 | VM hypervisor responsibility; assumed in place; confirmation requires access to hypervisor management |
| SOC 2 audit engagement (Type I / Type II) | SOC 2 | Requires AICPA-licensed CPA firm; Type II needs ≥6-month observation window; organisational decision |
| SOC 2 CC1–CC5 control documentation (policies, risk assessment) | SOC 2 | Control environment, risk management, and security policy documentation; organisational deliverable |
| GDPR ROPA (Article 30), DPIA (Article 35), DPO (Article 37) | GDPR | Legal/governance obligations; determined by the deploying organisation's DPO or legal team |
| GDPR Article 28 Data Processing Agreements | GDPR | Contractual; required where this hosting infrastructure acts as processor for a controller |
| GDPR breach notification procedures (Article 33/34) | GDPR | 72-hour reporting obligation to supervisory authority; procedural, not infrastructure |
| GDPR pseudonymisation of personal data | GDPR Art 32(1)(a) | Application-level data design; infrastructure scripts cannot determine what personal data is processed |
| NCSC Cloud Security Principles governance framework (Principle 4) | NCSC CSP | Formal ISMS documentation; organisational deliverable |
| NCSC Cloud Security Principles personnel security (Principle 6) | NCSC CSP | Background screening, joiners/movers/leavers process; HR and organisational |
| G-Cloud supplier registration | NCSC CSP | Crown Commercial Service supplier submission; organisational decision |

---

*Last full review: 2026-05-04. Partly edited 2026-12-08. Claims checked on 2026-12-23.*
