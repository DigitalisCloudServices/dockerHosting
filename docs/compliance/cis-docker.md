# CIS Benchmark — Docker (v1.6)

> **Audit note, 2026-12-23.** This page was last fully reviewed on 2026-05-03. Some claims were corrected on 2026-12-23. The scores were not recalculated and are to be re-scored. Items marked *under review* are tracked by number in the private gap register.

## Overview

The CIS Docker Benchmark v1.6 provides prescriptive security guidance for Docker daemon hardening, container configuration, image hygiene, and container operations. It covers six sections:

1. Host configuration
2. Docker daemon configuration
3. Docker daemon configuration files
4. Container images and build files
5. Container runtime
6. Docker security operations

`docker-bench-security` automates assessment against this benchmark and is available for self-verification.

## Why It's Relevant

The CIS Docker Benchmark is the primary reference for container-specific security controls across ISO 27001, PCI DSS, NIST SP 800-190, and SOC 2 assessments for containerised workloads. Strong alignment to sections 1–3 (host and daemon) covers the highest-impact attack surface. Sections 5–6 (runtime and operations) require a more mature container operations programme.

## Executive Summary

**Estimated overall coverage: ~70% (known) ~ ~73% (assumed)** — to be re-scored
**Section breakdown: Host ~92% | Daemon ~82% | Config files ~88% | Images ~55% | Runtime ~60% | Operations ~35%** — Host, Images, Runtime and Operations to be re-scored

The scores date from 2026-05-03 and do not take the items under review into account.

The range reflects container egress (Section 2) — uncontrolled at host level but assumed mitigated by platform/network-level controls pending deployment validation. All other sections are determined by host configuration verifiable by these scripts.

Host and daemon hardening are strong. The host benefits from the full four-layer perimeter (Cloudflare → Edge FW → ModSecurity → Host), where the external layers are in place. For deployed sites, set `cap_drop: [ALL]` and `no-new-privileges` in each project's own compose file; `harden-compose.sh` can generate a starting point. Section 6 (operations) requires a container operations programme.

---

## Scope

### In Scope

Controls addressable by host OS and Docker daemon configuration:
- Docker daemon configuration (`daemon.json`, `harden-docker.sh`)
- Host OS hardening as it applies to Docker (kernel params, AppArmor, audit rules)
- Container image vulnerability scanning (Trivy)
- Docker network isolation per-site
- Seccomp and AppArmor profile enforcement
- User namespace remapping (optional)
- Compose template defaults

### Out of Scope

| Area | Reason |
|---|---|
| Container application security | Application-level controls; not infrastructure scripts |
| Docker registry hardening | External registry — out of project scope |
| CI/CD pipeline security | Managed separately; assumed to deliver signed artefacts |
| Docker Swarm / Kubernetes controls | Single-host Docker Compose deployment model |
| Image signing infrastructure | Our own images are signed when they are built; the rest is under review (G11), see Architectural Exceptions |

---

## External Controls

| Control | Provider | CIS Section |
|---|---|---|
| Web-layer threat filtering | Cloudflare + ModSecurity | Section 1 (host) — network-layer attack surface |
| Infrastructure monitoring and alerting | NewRelic | Section 6 (operations) — monitoring capability |
| MFA at access boundary | VPN / SSH bastion | Section 1 (host) — admin access control |
| Signed artefact delivery | CI/CD pipeline | Section 4 (images) — supply chain integrity before host receives image |

---

## Control Assessment

### Section 1 — Host Configuration

| Control | Status | Implementation |
|---|---|---|
| Separate filesystem partition for Docker | ~ | Dependent on deployment — not enforced by scripts |
| Hardened OS and kernel parameters | ✓ | ASLR, SYN cookies, ptrace restriction, BPF, dmesg — `harden-kernel.sh` |
| Docker group does not contain unauthorised users | Under review | Not fully met; under review — see G13 in the private gap register |
| AppArmor profile enabled | ✓ | docker-default profile on all containers — `setup-apparmor.sh` |
| SELinux / AppArmor on host | ✓ | AppArmor enabled system-wide |
| Audit rules for Docker files | ✓ | auditd rules cover Docker socket, daemon.json, container dirs — `setup-audit.sh` |
| Kernel version is current | ✓ | `unattended-upgrades` — `setup-auto-updates.sh` |

**Section 1: ~92%** (to be re-scored)

### Section 2 — Docker Daemon Configuration

| Control | Status | Implementation |
|---|---|---|
| Inter-container communication disabled | ✓ | `icc: false` in `daemon.json` — `harden-docker.sh` |
| Logging driver configured | ✓ | `json-file` with size limits in `daemon.json` |
| Live restore enabled | ✓ | `live-restore: true` in `daemon.json` |
| Userland proxy disabled | ✓ | `userland-proxy: false` in `daemon.json` |
| Default seccomp profile applied | ✓ | Docker's built-in default profile |
| User namespace remapping | Optional | `userns-remap: default` — see Optional Controls |
| No insecure registries | ✓ | No `insecure-registries` in `daemon.json` |
| Container egress filtering | ✗ | Docker bypasses UFW; container outbound unrestricted — see the private gap register |

**Section 2: ~82%**

### Section 3 — Docker Daemon Configuration Files

| Control | Status | Implementation |
|---|---|---|
| `daemon.json` ownership (root:root) | ✓ | Set during `harden-docker.sh` installation |
| `daemon.json` permissions (0644) | ✓ | Set during `harden-docker.sh` installation |
| Docker socket not exposed over TCP | ✓ | Unix socket only; no TCP listener |
| Docker socket permissions | ✓ | `srw-rw---- root docker`; no world-accessible socket |

**Section 3: ~88%**

### Section 4 — Container Images and Build Files

| Control | Status | Implementation |
|---|---|---|
| Container images scanned for vulnerabilities | Under review | Our own images are scanned when they are built. Not fully met; under review — see G11 in the private gap register |
| Images pulled only from trusted registries | Under review | Each site's compose file names the images. Not fully met; under review — see G11 in the private gap register |
| Images not run as root | ~ | Not enforced in compose template; application-dependent |
| Container image signing | Under review | Our own images are signed when they are built. Not fully met; under review — see G11 in the private gap register |
| SBOM generated | ~ | Produced for our own images when they are built |

**Section 4: ~55%** (to be re-scored)

### Section 5 — Container Runtime

| Control | Status | Implementation |
|---|---|---|
| AppArmor profile applied per container | ✓ | docker-default applied to all containers via daemon config |
| Seccomp profile applied per container | ✓ | Default seccomp profile via daemon config |
| `no-new-privileges` flag | Under review | Set it in each project's own compose file. Not fully met; under review — see G15 in the private gap register |
| Container does not run as root | ~ | Application-dependent; not enforced in compose template |
| Sensitive host paths not mounted | ✓ | Not mounted in generated compose templates |
| Docker socket not mounted in containers | ~ | Not mounted by the generated compose templates for sites. Review what each project and optional agent mounts |
| `cap_drop: [ALL]` in compose template | Under review | Traefik: `--cap-drop ALL --cap-add NET_BIND_SERVICE`. Deployed sites: set it in each project's own compose file. Not fully met; under review — see G15 in the private gap register |
| Read-only root filesystem | Optional | Not default; see Optional Controls |
| Memory and CPU limits | Optional | Application-dependent; see Optional Controls |

**Section 5: ~60%** (to be re-scored)

### Section 6 — Docker Security Operations

| Control | Status | Implementation |
|---|---|---|
| Image vulnerability scanning (regular) | ~ | Our own images are scanned when they are built and once a week; `run-report.sh` scans on demand |
| Container health monitoring | ✓ | Docker health checks; NewRelic infrastructure agent where installed (optional) |
| AIDE covers Docker config directories | ✓ | Docker config paths included in AIDE rules — `setup-aide.sh` |
| Centralised log management | Under review | Not fully met; under review — see G10 in the private gap register |
| Image signing / provenance | Under review | Our own images are signed when they are built. Not fully met; under review — see G11 in the private gap register |
| SBOM / content trust programme | ~ | SBOMs are produced for our own images — see Architectural Exceptions |
| Formal image update cadence | ~ | Our own images are checked for base image changes every week. Third-party images change when a project changes its tag |

**Section 6: ~35%** (to be re-scored)

---

### Satisfied at Another Layer

| Control | Layer | What Provides It |
|---|---|---|
| Web-layer attack filtering | Cloudflare + ModSecurity | CIS section 1 network security intent exceeded by four-layer perimeter |
| MFA for administrative access | VPN / SSH bastion | Admin access requires MFA before reaching the host |
| Supply chain integrity | CI/CD (signed + encrypted artefacts) | Under review (G11, G12) |

### Architectural Exceptions

| Control | Position | Compensating Controls |
|---|---|---|
| Image signature verification at host | Our own images are signed when they are built. Verification on the host is under review (G11); `scan-image.sh --verify-signature` checks an image on demand. | AppArmor; seccomp |
| SBOM programme | An SBOM is produced for each of our own images. Tracking them per host is a CI/CD operations concern. | Image scans at build time |
| Host anti-malware | See [iso27001.md](iso27001.md) for the full position. CIS Docker context: scanning container overlay filesystems with host-level AV produces high false-positive rates and does not reflect the actual container image content. Trivy scans the image layers of our own images when they are built. | AppArmor; seccomp; ModSecurity; Cloudflare |

### Optional Controls

| Control | Script / Config | When May Be Skipped |
|---|---|---|
| `userns-remap` | `harden-docker.sh` | Applications using bind mounts with specific UID/GID mappings may have permission issues with userns-remap. Skip where application compatibility requires it; document the exception. |
| `read_only: true` on containers | Compose template | Applications that write to their container filesystem (logging, temp files). Use `tmpfs` for writable paths when read-only root is enabled. |
| CPU/memory resource limits | Compose template | Limits are application-specific. Operators should set appropriate limits per site after establishing baseline usage. |

---

## Why Excluded Today

CIS Docker Benchmark sections 5 and 6 assume a container operations programme: a private registry with signing infrastructure, formal SBOM tracking, and an image update process beyond what deployment automation can provide. The open items are under review (G11, G15).

The daemon settings (sections 2 and 3) are covered, apart from container egress (G1). Section 1 has one item under review (G13). AppArmor and seccomp are compensating controls for section 5.

Open technical gaps are tracked in the private gap register.

---

*Last full review: 2026-05-03. Claims corrected: 2026-12-23.*
