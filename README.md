# dockerHosting

Server setup and deployment automation for Debian Trixie servers hosting Docker-based applications.

**Boundary proxy:** [Traefik v3.8](https://traefik.io/traefik/) — self-signed SSL out of the box, hostname-based routing, zero-reload config via file provider.

> **Upgrading an existing host:** TLS 1.3 + post-quantum key exchange, verified backend TLS and the RSA deprecation are applied by re-running `setup.sh`; the manual steps are in [docs/upgrading-pq-crypto.md](docs/upgrading-pq-crypto.md).

> **Security posture:** See [docs/compliance.md](docs/compliance.md) for a mapping of controls against ISO 27001:2022, CIS Benchmarks (Linux + Docker), and NIST SP 800-53, and the private gap register for the open gaps.

## Purpose

This repository provides scripts to:
1. **Setup a fresh Debian Trixie server** with Docker and essential packages
2. **Deploy new sites/environments** from Git repositories with automated configuration

## Quick Start

### 1. Initial Server Setup

Run this on a fresh Debian Trixie installation to install Docker, Docker Compose, and essential packages:

```bash
curl -fsSL https://raw.githubusercontent.com/DigitalisCloudServices/dockerHosting/main/setup.sh -o setup.sh && chmod +x ./setup.sh && sudo ./setup.sh
```

Or if you have the repository cloned:

```bash
sudo ./setup.sh
```

**What it does:**
- Pins `/etc/fstab` to filesystem UUIDs where it names disks by kernel device name ([details](#pin-etcfstab-to-uuids))
- Installs Docker and Docker Compose
- Installs essential packages (git, curl, make, etc.)
- **Installs Traefik v3.8** as the boundary proxy (replaces nginx at the host level)
- Configures firewall (UFW) with default-deny inbound and egress allow-list
- Sets up security hardening (kernel params, NTP, AppArmor, SSH, fail2ban, audit logging, AIDE FIM)
- Sets up automated security updates
- Optionally configures SSH MFA (TOTP), GRUB bootloader password, and email notifications
- Sets up log rotation

**After setup:** Log out and log back in for group changes to take effect. Treat every account in the `docker` group as an administrator of the host, and remove the ones that do not need it (`sudo gpasswd -d <user> docker`).

> **Re-running on a server with nginx:** `setup.sh` detects an existing nginx install and prompts to migrate automatically (migrates site configs + SSL certs, uninstalls nginx) or skip.

### Unattended setup (`--config`, `--non-interactive`)

For provisioning scripts, `setup.sh` takes every answer from a config file
and never prompts:

```bash
sudo ./setup.sh --config=/etc/dockerhosting.env --non-interactive \
    --observability=newrelic --observability-key-file=/root/nr.key
```

**`--config=FILE` format.** One `KEY=VALUE` per line. The file is *parsed,
never sourced or eval'd*: only lines that start `DH_<NAME>=` (fleet-wide) or
`HOST_<host>_DH_<NAME>=` (one host) are used; comments, blank lines and any
other keys (the same file may serve other tools) are ignored. The value is
everything after the first `=`, taken literally — one pair of surrounding
`"` or `'` quotes is stripped, nothing is expanded. `<host>` is
`hostname -s`, lowercased, with every non-alphanumeric turned into `_`
(`DH_HOSTNAME` in the environment overrides it, for testing).

```bash
# /etc/dockerhosting.env
DH_SKIP=bootloader,usb,mfa
DH_SSH_HARDEN=yes
DH_SUDO_USER=deploy
DH_EMAIL_TO=ops@example.com
DH_SMTP_HOST=pmg.example.internal
DH_SMTP_PORT=25
DH_SMTP_AUTH=off
DH_SMTP_TLS=off
HOST_runner_03_DH_SSH_HARDEN=no   # only on host runner-03
```

**Precedence:** CLI flag > environment variable > `HOST_<host>_DH_<NAME>` >
`DH_<NAME>`. Every `DH_*` value is exported to the step scripts. `sudo`
resets the environment, so run as root (or use the file) when relying on
environment variables.

**Secrets are never read from the config file** (`DH_OBSERVABILITY_KEY` and
`DH_SMTP_PASSWORD` there are ignored with a warning). Use files instead:
`--observability-key-file=PATH` / `DH_OBSERVABILITY_KEY_FILE` and
`DH_SMTP_PASSWORD_FILE`. Such a file must be a regular file (not a symlink)
owned by root with no group/other permissions (`chmod 600`); the first line
is the secret. `setup.sh` passes the key file's *path* on to
`install-observability.sh --observability-key-file=`, so the key is on no
command line.

**`--non-interactive`** (or `DH_NONINTERACTIVE=1`) never prompts: each question
takes its answer from a key below or a safe default, and stdin is closed.
`DEBIAN_FRONTEND=noninteractive` is exported. A question with no answer and
no safe default stops the run *before any step runs*, naming the key.

| Key | Equivalent / question | Non-interactive default |
|-----|-----------------------|-------------------------|
| `DH_SKIP` | `--skip=` | — |
| `DH_FORCE` | `--force=` (`all` = `--force`) | — |
| `DH_USERNS_REMAP` | `--userns-remap=` (`yes`/`no`) | harden-docker.sh decides |
| `DH_OBSERVABILITY` | `--observability=` | off |
| `DH_OBSERVABILITY_ENDPOINT` | `--observability-endpoint=` | — |
| `DH_OBSERVABILITY_KEY_FILE` | `--observability-key-file=` | — |
| `DH_SECURITY_EVENTS_ENDPOINT` | OTLP URL for the [host security events](#host-security-events-any-otlp-endpoint) | off |
| `DH_SECURITY_EVENTS_KEY_FILE` | root-only file holding that endpoint's auth header | **required** with the endpoint |
| `DH_SECURITY_EVENTS_PROTOCOL` | `http` or `grpc` | `http` |
| `DH_ALLOW_NON_DEBIAN` | continue on a non-Debian OS | `no` (abort) |
| `DH_REPO_UPDATE` | `git pull` an existing checkout | `yes` |
| `DH_REPO_RECLONE` | re-clone a non-git directory | `no` |
| `DH_EMAIL` | configure email | `yes` when the email keys are complete, else `no` |
| `DH_BOOTLOADER` | GRUB password | `no`; `yes` is refused (needs a typed password) |
| `DH_USB` | USB/removable-media hardening | `no` |
| `DH_SUDO_USER` | existing user to add to the sudo group | none added |
| `DH_SSH_HARDEN` | disable SSH password auth | **required** unless `ssh` is skipped; `yes` is refused at run time if no sudo user has an SSH key |
| `DH_SSH_ALLOW_RSA` | accept RSA SSH keys | `yes` (each RSA key is reported); `no` removes RSA host and user key algorithms |
| `DH_SSH_IGNORE_SOURCE_IP` | never-ban your SSH source IP in fail2ban | `no` |
| `DH_SSH_IGNORE_PRIVATE_RANGES` | never-ban RFC1918 ranges | `no` |
| `DH_MFA` | SSH TOTP second factor | `no` |
| `DH_TRAEFIK_MIGRATE_NGINX` | nginx found: `1` migrate, `2` skip, `3` abort | **required** only when nginx is installed |
| `DH_TRAEFIK_SNI_STRICT` | refuse TLS handshakes with no / unknown server name | `no` (`yes` only once every site has a certificate file) |
| `DH_TRAEFIK_DASHBOARD_ACCESS` | port 8080: `blocked`, `any` or an IPv4/CIDR | `blocked` |
| `DH_CLEANUP_PACKAGES` | `scripts/cleanup-packages.sh` confirmation | `no` |

Answers are `yes`/`no` unless shown. A key that is set is used in interactive
runs too (the question is not asked). Email keys are described under
[Setup Email Notifications](#setup-email-notifications); the step scripts
document their own keys (`DH_DOCKER_DATA_ROOT`, `DH_SHM_SIZE`,
`DH_FIREWALL_INBOUND_PORTS`, …).

### 2. Deploy a New Site

All sites use a GCS artifact pipeline. The server never touches git or GitHub — it only
needs a GCS service account key and (optionally) artifact decryption keys.

**Interactive mode** (prompts for all information):

```bash
sudo ./deploy-site.sh
```

**Scripted mode:**

```bash
sudo ./deploy-site.sh \
  --site-name mysite \
  --gcs-key-file /path/to/gcs-sa.json \
  --artifact-aes-key-file /path/to/artifact_aes_key.txt \
  --artifact-signing-pub-key-file /path/to/artifact_signing_public_key.pem \
  --domain example.com \
  --kong-port 8443
```

**What `deploy-site.sh` does:**

1. Creates a dedicated system user (`nologin`) and deployment directory
2. Authenticates to GCS and downloads the `infra` artifact (bootstrap only — contains `docker-compose.yml`, nginx/Kong config, and any project-specific scripts)
3. Extracts the infra artifact, generates application secrets
4. Copies the GCS and artifact keys into `<deploy-dir>/secrets/` (root-only directory; the private keys are mode 600). The artifact keys go in before the infra artifact is accepted, because their presence is what makes signing and encryption mandatory (see [Host artifact policy](#host-artifact-policy))
5. Writes a minimal `.env` (COMPOSE_PROJECT_NAME, GCS bucket, Kong port, registry, infra hash)
6. Calls `lib/update-site.sh <deploy-dir> --trigger bootstrap` — downloads all remaining artifacts, runs `bootstrap` lifecycle hooks, and starts the stack
7. Configures log rotation and a systemd timer for ongoing updates, and offers to add the Traefik route. With `--non-interactive` it only prints the `add-traefik-site.sh` command: run it yourself to route traffic to a new site

`deploy-site.sh` has no knowledge of what artifact types a site uses beyond `infra`.
All site-specific artifact types (e.g. `frontend`, `wordpress`) are declared in the
site's own channel metadata and handled generically by `lib/update-site.sh`.

**Command-line options:**

| Option | Description |
|--------|-------------|
| `--site-name <name>` | Site name — alphanumeric + hyphens (required) |
| `--mode <production\|development>` | Default: `production` |
| `--gcs-key-file <path>` | GCS service account JSON key (required in production) |
| `--gcs-bucket <url>` | GCS bucket URL. The default is a placeholder (`gs://example-artifacts`), so set it |
| `--gcs-prefix <path>` | Optional subfolder prefix inside the bucket (for shared buckets) |
| `--channel <name>` | Release channel: the server reads `channels/<name>.json` (default: `main-latest`). Written to the site's `.env` as `RELEASE_CHANNEL` |
| `--ar-registry <host>` | Artifact Registry host to log in to (default: `europe-west2-docker.pkg.dev`) |
| `--artifact-aes-key-file <path>` | AES-256 key file for artifact decryption |
| `--artifact-signing-pub-key-file <path>` | Signing public key file (PEM) for artifact verification — one or more keys: ML-DSA-87, ECDSA P-384, legacy RSA |
| `--deploy-dir <path>` | Deployment directory (default: `/opt/apps/<site-name>`) |
| `--domain <hostname>` | Site hostname for Traefik routing |
| `--kong-port <port>` | Internal HTTPS port (default: auto-detect from 8443) |
| `--apisix-port <port>` | APISIX internal HTTPS port. Default: `APISIX_HTTPS_PORT` in the site's `.env`, else the first free port from 8444 that no site's Kong or APISIX port uses (a single-site host gets 8444). Written to the site's `.env` |
| `--gateway-live-port <port>` | Port Traefik sends traffic to: the Kong port or the APISIX port. Default: `GATEWAY_LIVE_PORT` in the site's `.env`, else the Kong port. `scripts/update-traefik-port.sh <site>` applies it to Traefik; remove the line to go back to Kong |
| `--site-user <name>` | System user that owns the deployment directory |
| `--create-user <yes\|no>` | Create that user if it is missing (default: yes) |
| `--setup-logrotate <yes\|no>` | Install log rotation for the site (default: yes) |
| `--setup-timer <yes\|no>` | Install systemd updater timer (default: yes; no in development mode) |
| `--env-file <path>` | Merge the keys in this file into the site's `.env` |
| `--env-set KEY=VALUE` | Set one `.env` key; repeatable, and wins over `--env-file` |
| `--force` | Force the first stack start, even when nothing looks out of date |
| `--allow-downgrade` | Accept signed artifacts that are older than the ones last installed for this site (see [What a signature is good for](#what-a-signature-is-good-for)) |
| `--non-interactive` | Skip all prompts |

## Traefik Proxy

Traefik replaces system-level nginx as the boundary reverse proxy. It runs as a Docker container and hot-reloads *dynamic* routing config from files — no restart required. The *static* config (`/etc/traefik/traefik.yml`) is different: Traefik only reads it at startup, so a static-config change needs a container restart to take effect (see [Idempotency and config drift](#idempotency-and-config-drift) below).

### Cloudflare-trusted forwarded headers

> The options and variables here use Kong names (`--kong-port`, `KONG_HTTPS_PORT`, `GATEWAY_LIVE_PORT`). They also apply to a site whose API gateway is APISIX.

Production traffic flows Cloudflare → Traefik → the site's API gateway (Kong or APISIX). `templates/traefik/traefik.yml` sets `forwardedHeaders.trustedIPs` on both the `web` and `websecure` entryPoints, populated from `templates/traefik/cloudflare-ips.txt` (one CIDR per line, `#` comments and blank lines ignored) at `write_configs` time in `scripts/install-traefik.sh`. This is what makes Traefik trust the Cloudflare edge as a proxy and pass through Cloudflare's `X-Forwarded-For` / `X-Forwarded-Proto` instead of discarding them and substituting the edge's own IP.

Without this, every request Kong sees has a Cloudflare PoP address (`141.101.x`, `162.158.x`, `172.64-172.71.x`, …) as its client IP, never the real visitor — so per-IP rate limiting counts per Cloudflare PoP instead of per user.

Re-vendor the IP list periodically (Cloudflare changes these ranges infrequently, without notice) from <https://www.cloudflare.com/ips-v4> and <https://www.cloudflare.com/ips-v6>, update the header comment's vendored date, and re-run `install-traefik.sh` — the drift check below picks up the change automatically.

**Ordering with Kong:** Kong's `KONG_TRUSTED_IPS=0.0.0.0/0` with recursive real-IP resolution takes the *leftmost* entry of `X-Forwarded-For`. Once Traefik passes that header through, it is attacker-controlled unless Kong is also configured to trust only the Traefik hop and take the correct entry. The Kong-side fix ships separately (VelaAir); it must land before or together with this change, or client IPs become spoofable.

### Managing sites

```bash
# Add a site (self-signed SSL auto-generated)
sudo /opt/dockerHosting/scripts/add-traefik-site.sh example.com 3001

# Add with explicit site name
sudo /opt/dockerHosting/scripts/add-traefik-site.sh example.com 3001 mysite

# Add with the site's backend CA (Traefik verifies the backend certificate)
sudo /opt/dockerHosting/scripts/add-traefik-site.sh example.com 3001 mysite --backend-ca /path/to/ca.crt

# Find the site's CA and switch it to verified backend TLS
sudo /opt/dockerHosting/scripts/sync-traefik-backend-ca.sh mysite

# Remove a site
sudo /opt/dockerHosting/scripts/remove-traefik-site.sh example.com

# Check status
docker ps --filter name=traefik
curl -s http://127.0.0.1:8080/api/http/routers
```

Config files are written to `/etc/traefik/dynamic/<site-name>.yml`.

**No retry middleware.** Between 2026-12-20 and 2026-12-29 each site file carried a `<site>-retry` middleware to cover the seconds a backend container takes to be recreated. Traefik's retry (all of v3.6, and v3.7 and v3.8 to date; upstream PR 14710) throws away a reply that arrives before its `WroteHeaders` hook has run, which happens with a fast HTTP/2 backend: the client gets an empty `200`. On VelaAir's UAT it damaged 538 of 3,000 fast replies; without it, 0 of 3,000. `scripts/remove-traefik-retry.sh <site>` takes it out of a site file (idempotent); `update-site.sh` runs it after every update and `install-traefik.sh` for every deployed site. Do not add it back while a backend speaks HTTP/2.

**Replacing the gateway without a gap.** On a blue/green site (`BLUE_GREEN_ENABLED=true`) `update-site.sh` replaces the gateway behind a temporary second one (`lib/update-site-gateway-switch.sh`): it starts the second on a free loopback port (8544-8643), waits until it is healthy, points every Traefik file of the site at it, recreates the gateway, points Traefik back and removes the second. If memory does not hold a second gateway (its use now plus 256 MiB), the gateway is recreated in place, with a few seconds of errors. If the second does not start, the live gateway stays and the update stops. If the new gateway does not come up, the second keeps serving and the next gateway update carries on from there. Sites without blue/green are recreated in place.

**When Traefik demands a client certificate** (`tls.options.default.clientAuth`, e.g. Cloudflare Authenticated Origin Pulls), no request from the server itself gets through Traefik, so the gateway checks cannot either. They never weaken the control or need a client key. Traefik's own refusal (TLS alert `certificate required`) shows that it is up; a Traefik that does not answer at all is still a failure. The updater then checks two things instead: Traefik's API (`127.0.0.1:8080/api/rawdata`, login from `/etc/traefik/dashboard-credentials`) says it forwards the site's host to the new port, and that port itself answers `/health` and `/api/v1/health` with a certificate that verifies against the CA in the site's Traefik file. If the API cannot be read, the port alone decides and the log says `WARN ... NOT VERIFIED that Traefik forwards ...`: check the site from outside. No local check proves that a public request gets through Traefik's middlewares on such a server.

### SSL certificates

| Mode | How |
|------|-----|
| **Self-signed** (default) | Traefik auto-generates — works immediately, browser will warn |
| **File cert** | Place `fullchain.pem` + `privkey.pem` in `/etc/traefik/certs/<site-name>/` then re-run `add-traefik-site.sh` (it warns about RSA keys) |
| **Let's Encrypt** | Add `certificatesResolvers.letsencrypt` to `/etc/traefik/traefik.yml` **with `acme.keyType: EC256`** (Traefik's default is RSA4096) and set `tls.certResolver: letsencrypt` in the site config |

Use ECDSA keys: RSA is deprecated here. `scripts/setup-ssl.sh <site> <hostname> [--letsencrypt]` issues an ECDSA P-256 certificate (self-signed, or Let's Encrypt via `certbot --key-type ecdsa`) and copies it into `/etc/traefik/certs/<site>/` — copied, not symlinked, because the Traefik container only mounts `/etc/traefik`. Re-running it replaces an existing self-signed RSA certificate with an ECDSA one. For Let's Encrypt it installs a certbot deploy hook that copies each renewed certificate to Traefik, and removes the cron entry older versions added (it reloaded nginx). Public certificates stay ECDSA for now: browsers and public CAs do not support post-quantum (ML-DSA) certificates yet.

### TLS policy (post-quantum ready)

`templates/traefik/tls.yml` is written to `/etc/traefik/dynamic/tls.yml` and applies to every site:

- **TLS 1.3 only.** TLS 1.2 and older are refused. TLS 1.3's cipher suites are all AEAD and are not configurable.
- **Hybrid post-quantum key exchange.** `X25519MLKEM768` (ML-KEM-768, FIPS 203, with X25519) is offered first, so recorded traffic cannot later be decrypted by a quantum computer. Classical groups stay for clients without ML-KEM.
- **Strict SNI — opt-in** (`DH_TRAEFIK_SNI_STRICT=yes`). A handshake without a server name, or for one no site has a certificate for, is refused rather than answered with Traefik's self-signed default certificate. It also refuses sites that rely on that default certificate, so it is off by default; with it on, the post-install check handshakes **every** site and restores the previous policy if any is refused.

`curvePreferences` may only hold names Traefik recognises: one unknown name stops Traefik building *any* TLS config and takes every site down. After writing the policy, `install-traefik.sh` checks a live handshake (TLS 1.3 completes, `X25519MLKEM768` negotiated, TLS 1.2 refused; with strict SNI, every site still answers) and restores the previous policy if the check fails.

Cloudflare (when in front) supports TLS 1.3 and ML-KEM to the origin, so the Cloudflare → Traefik hop is post-quantum too.

### Backend certificate verification

Traefik reaches each site over `https://127.0.0.1:<port>`. When the site has its own CA, Traefik verifies the backend certificate against it (`rootCAs`); only sites with no CA keep `insecureSkipVerify` (and every run warns about them).

`scripts/sync-traefik-backend-ca.sh <site>` finds the CA — `--ca-file`, then `TRAEFIK_BACKEND_CA` in the site's `.env` (a path, or `volume:<docker-volume>/<path>`), then the `<project>_tls_certs` Docker volume's `ca/ca.crt` — and **only** switches the site after a live handshake proves the backend certificate verifies against it, so an upgrade can never take a site down. The CA is installed at `/etc/traefik/certs/<site>/backend-ca.pem`; the site config records its fingerprint, so a changed CA (rotation: ship an old+new bundle first) makes Traefik reload.

It runs from `deploy-site.sh`, after every `update-site.sh`, and for every deployed site when `install-traefik.sh` re-runs. `add-traefik-site.sh --backend-ca <file>` sets one directly, and re-adding a site keeps an installed CA.

The backend's own minimum TLS version is set by the site (e.g. Kong's `KONG_SSL_PROTOCOLS`); the sync warns when a backend does not accept TLS 1.3.

### Dashboard

The Traefik dashboard answers at `http://127.0.0.1:8080` on the host.

> **Use the dashboard and its API only from the host itself**, for example with `curl`. In the firewall in front of the host, allow only the ports that you publish (normally 80 and 443). Access control for the dashboard is under review (G2 in the private gap register).

The password is stored as a bcrypt hash (`mkpasswd`, from the `whois` package); an older apr1 (MD5-based) hash is re-hashed in place on the next run, without changing the password.

### Idempotency and config drift

`install-traefik.sh` is idempotent: if a `traefik:<version>`-tagged container is already running, a plain re-run is a no-op. That check alone used to be too coarse — a static-config change (e.g. re-vendoring the Cloudflare IP list) would never deploy to an already-running host, because the image tag matched and the script exited before writing anything.

The installer now also compares the deployed `/etc/traefik/traefik.yml` against what the current template + `cloudflare-ips.txt` would render (`config_drifted` in `scripts/install-traefik.sh`). The outcomes:

| State | Result |
|---|---|
| Same image tag, config matches | No restart. Dynamic files are brought up to date in place: TLS policy (verified, rolled back on failure), shared middleware, dashboard hash (apr1 → bcrypt), backend CAs |
| Same image tag, config **drifted** | Reinstall automatically — non-interactive, no firewall prompt, existing dashboard credentials preserved |
| Another image tag | Container replaced, sites offline for a few seconds — no questions, existing dashboard credentials preserved |
| `--force` | Always reinstalls (existing behaviour — interactive firewall prompt, dashboard password rotated) |

A drift-triggered reinstall re-renders the static config, restarts the Traefik container so it picks up the change (then runs the same TLS policy check), and skips both the nginx-migration prompt and the port-8080 firewall prompt (`prompt_firewall_8080`) so an unattended run never blocks on `read`. It also does **not** rotate the dashboard password — `write_configs` reuses the password already on disk at `/etc/traefik/dashboard-credentials` (re-hashed with bcrypt) instead of calling `generate_dashboard_password`. Manual `--force` is unchanged: it always regenerates the dashboard password and prompts interactively, as before.

---

## Repository Structure

```
dockerHosting/
├── README.md                         # This file
├── setup.sh                          # Main server setup script
├── deploy-site.sh                    # Interactive site deployment script
├── Makefile                          # Developer targets: make lint, make test
├── .shellcheckrc                     # shellcheck configuration
├── lib/                              # Shared runtime libraries (deployed to server)
│   ├── artifact-policy.sh            # What this host accepts from a release channel (sourced)
│   ├── decrypt.sh                    # Artifact verification + decryption (AES-256-GCM/CBC)
│   ├── env-file.sh                   # Literal, atomic KEY=VALUE writes to .env (sourced)
│   ├── gcs.sh                        # GCS OAuth2 helpers (_gcs_access_token, _gcs_https_url)
│   ├── update-site.sh                # Generic artifact updater — runs on every timer cycle
│   ├── update-site-bluegreen.sh      # Opt-in blue/green mode for update-site.sh (sourced)
│   └── update-site-gateway.sh        # Kong to APISIX switch of Traefik's upstream port (sourced)
├── docs/
│   ├── upgrading-pq-crypto.md        # Upgrade guide: TLS 1.3, PQ key exchange, RSA deprecation
│   └── compliance.md                 # Security posture: ISO 27001 / CIS / NIST mapping
├── scripts/                          # Modular setup scripts
│   ├── migrate-fstab-to-uuid.sh      # /etc/fstab kernel device names -> UUID= (first setup step)
│   ├── install-docker.sh             # Docker installation (GPG-verified repo)
│   ├── recover-docker.sh             # Restore the last daemon.json backup, or a minimal one, and restart Docker
│   ├── install-packages.sh           # Package installation
│   ├── install-traefik.sh            # Traefik boundary proxy installation
│   ├── add-traefik-site.sh           # Add a site to Traefik (DOMAIN PORT)
│   ├── remove-traefik-site.sh        # Remove a site from Traefik
│   ├── sync-traefik-backend-ca.sh    # Verify a site's backend cert against its CA
│   ├── remove-traefik-retry.sh       # Take the retry middleware out of a site file
│   ├── configure-firewall.sh         # UFW: default-deny inbound + egress allow-list
│   ├── harden-kernel.sh              # sysctl: ASLR, SYN cookies, BPF, ptrace
│   ├── harden-docker.sh              # Docker daemon: icc=false, seccomp, userns-remap
│   ├── harden-shared-memory.sh       # /dev/shm: noexec, nodev, nosuid, size
│   ├── harden-ssh.sh                 # SSH: key-only, post-quantum key exchange, Ed25519 first, no forwarding
│   ├── harden-bootloader.sh          # GRUB password (optional, CIS 1.4)
│   ├── harden-usb.sh                 # Block USB storage, FireWire and Thunderbolt (optional)
│   ├── harden-compose.sh             # Generate docker-compose.override.yml with cap_drop/no-new-privileges (run by hand)
│   ├── setup-ntp.sh                  # chrony NTP hardening (ISO A.8.17)
│   ├── setup-apparmor.sh             # AppArmor MAC + Docker default profile
│   ├── setup-pam-policy.sh           # PAM: password complexity + account lockout
│   ├── setup-audit.sh                # auditd: 28+ syscall/file audit rules
│   ├── setup-aide.sh                 # AIDE file integrity monitoring
│   ├── setup-fail2ban-enhanced.sh    # fail2ban: progressive SSH bans
│   ├── setup-ssh-mfa.sh              # SSH TOTP MFA via libpam-google-authenticator (optional)
│   ├── scan-image.sh                 # Trivy container image vulnerability scanner (run by hand)
│   ├── run-report.sh                 # Host audit report (setup.sh --report)
│   ├── setup-secret-scan.sh          # gitleaks pre-commit hook for a site repository
│   ├── check-*.sh                    # Code quality checks used by the Makefile
│   ├── setup-auto-updates.sh         # unattended-upgrades (daily security patches)
│   ├── setup-users.sh                # User and permission management
│   ├── setup-logrotate.sh            # Log rotation configuration
│   ├── setup-email.sh                # Email notification setup (msmtp)
│   ├── setup-docker-network.sh       # Per-site Docker bridge networks
│   ├── setup-docker-permissions.sh   # Per-command sudoers rules per site
│   └── configure-site.sh             # Site-specific configuration
├── templates/                        # Configuration templates
│   ├── traefik/
│   │   ├── traefik.yml               # Traefik static config template (Cloudflare trustedIPs marker)
│   │   ├── cloudflare-ips.txt        # Cloudflare edge CIDRs, spliced into traefik.yml at install time
│   │   ├── middleware.yml            # Shared middleware definitions, including security headers
│   │   ├── tls.yml                   # TLS policy: TLS 1.3 only, ML-KEM hybrid, optional strict SNI
│   │   └── site.yml.template         # Per-site dynamic config (HTTPS backend; CA-verified via sync-traefik-backend-ca.sh)
│   ├── logrotate.conf.template       # Log rotation template
│   ├── systemd.service.template      # Systemd service template
│   └── env.template                  # Environment file template
├── tests/                            # Automated tests (BATS)
│   ├── helpers/
│   │   └── common.bash               # Shared test helpers and mock utilities
│   ├── traefik/
│   │   ├── test_add_site.bats        # Tests for add-traefik-site.sh
│   │   ├── test_remove_site.bats     # Tests for remove-traefik-site.sh
│   │   ├── test_remove_retry.bats    # Retry middleware: gone from the template and from old site files
│   │   └── test_install_traefik.bats # Tests for install-traefik.sh
│   ├── test_syntax.bats              # bash -n syntax check for the scripts
│   └── test_arg_validation.bats      # Argument validation for key scripts
└── config/                           # Configuration files
    └── packages.list                 # List of packages to install
```

## Usage Examples

### Example 1: Deploy a site (production)

```bash
sudo ./deploy-site.sh \
  --site-name mysite \
  --gcs-key-file /root/keys/gcs-sa.json \
  --artifact-aes-key-file /root/keys/artifact_aes_key.txt \
  --artifact-signing-pub-key-file /root/keys/artifact_signing_public_key.pem \
  --domain example.com \
  --kong-port 8443
```

The script bootstraps the infra artifact, then calls `lib/update-site.sh --trigger bootstrap`
which downloads all remaining artifacts, runs any bootstrap lifecycle hooks, and starts
the stack. The replay command is printed at the end for disaster recovery.

### Example 2: Deploy multiple sites on the same server

Each site gets its own user, deploy directory, Kong port, and Traefik route:

```bash
sudo ./deploy-site.sh --site-name site-a --gcs-key-file /root/keys/site-a-sa.json --kong-port 8443 --domain site-a.io
sudo ./deploy-site.sh --site-name site-b --gcs-key-file /root/keys/site-b-sa.json --kong-port 8444 --domain site-b.io
```

### Example 3: Force an immediate artifact update

```bash
sudo /opt/apps/mysite/bin/update-now
# or equivalently:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/mysite

# Check what would update without applying:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/mysite --dry-run

# Force-recreate all containers with current artifacts:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/mysite --force
```

## Manual Script Usage

### Run individual hardening steps

Each hardening script is idempotent — safe to re-run, skips if already configured. Use `--force` to reconfigure.

```bash
sudo ./scripts/setup-ntp.sh             # NTP time synchronisation (chrony)
sudo ./scripts/setup-apparmor.sh        # AppArmor mandatory access control
sudo ./scripts/setup-ssh-mfa.sh         # SSH TOTP MFA (prompts; optional)
sudo ./scripts/harden-bootloader.sh     # GRUB bootloader password (prompts; optional)

# Scan a container image for known CVEs before deploying
sudo ./scripts/scan-image.sh nginx:latest
sudo ./scripts/scan-image.sh --compose /opt/apps/mysite/docker-compose.yml
sudo ./scripts/scan-image.sh --severity CRITICAL,HIGH --ignore-unfixed myimage:tag

# Force re-run a specific step without re-running setup in full
sudo ./setup.sh --force=ntp
sudo ./setup.sh --force=apparmor,firewall
```

### Docker daemon and /dev/shm options

`scripts/harden-docker.sh` merges its hardened keys into `/etc/docker/daemon.json` with `jq` (installed if missing). Its keys win; any other key already there (`data-root`, `registry-mirrors`, ...) is kept. A `daemon.json` that is not valid JSON stops the script before anything changes. The file is written atomically (mode 0644) after a timestamped backup, and Docker is only restarted when the merged result differs from the current file (or with `--force`). On a hardened host a re-run keeps the current userns-remap setting unless `--userns-remap=yes|no` is given.

`scripts/harden-shared-memory.sh` replaces every `/dev/shm` line in `/etc/fstab` with one hardened tmpfs line (backup in `/etc/fstab.backup`, atomic rename) and remounts. It does nothing when fstab already has exactly the wanted line and the mount matches, so a changed variable takes effect on the next run.

| Variable | Default | Effect |
|----------|---------|--------|
| `DH_DOCKER_DATA_ROOT` | unset | Absolute path written as `data-root` in `daemon.json`, replacing an existing value. Unset: an existing `data-root` is kept and none is added. |
| `DH_SHM_SIZE` | `2G` | tmpfs size for `/dev/shm`: `<n>[k\|m\|g\|t]` (e.g. `4900M`) or `<n>%` of RAM (1-100). `keep` writes the size `/dev/shm` is mounted with now. |
| `DH_SHM_NOEXEC` | `yes` | `no` leaves `noexec` out; `nodev,nosuid` stay. |
| `DH_USERNS_REMAP` | unset | `yes`/`no`: answers `harden-docker.sh`'s user-namespace remapping prompt, like `--userns-remap=` (the flag wins). |
| `DH_NONINTERACTIVE` | unset | `1`: never prompt. Without `--userns-remap` or `DH_USERNS_REMAP`, `harden-docker.sh` keeps the current setting on a hardened host and otherwise defaults to `no` (logged). |

With all of them unset the scripts write what they always have (`tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=2G 0 0`). They pass through `setup.sh`, e.g.:

```bash
sudo DH_DOCKER_DATA_ROOT=/opt/docker DH_SHM_SIZE=4900M DH_SHM_NOEXEC=no DH_NONINTERACTIVE=1 \
    ./setup.sh --userns-remap=no
```

### Per-host settings (environment variables)

Some hosts (for example self-hosted CI runners) need a different firewall or update policy from the web hosts. Set these variables before running `setup.sh` or the script itself. Each one is optional: when it is unset, the script does exactly what it did before the variable existed. Every entry is validated first, and one bad entry stops the script before it changes anything.

`sudo` drops unlisted environment variables, and so does the automatic `sudo` re-run when `setup.sh` is started as a normal user. Put the variables after `sudo`, for example `sudo DH_AIDE_EXCLUDES=/var/lib/docker/containers ./setup.sh`.

| Variable | Script | Format | Default |
|----------|--------|--------|---------|
| `DH_FIREWALL_INBOUND_PORTS` | `configure-firewall.sh` | Space-separated `port/proto` public inbound allows, or `none` | `80/tcp 443/tcp 8443/tcp` |
| `DH_FIREWALL_EXTRA_EGRESS` | `configure-firewall.sh` | Space-separated `proto:destination:port` (proto `tcp`/`udp`, destination an IPv4 address or network CIDR) | empty |
| `DH_AIDE_EXCLUDES` | `setup-aide.sh` | Space-separated absolute paths to leave out of AIDE (characters `A-Z a-z 0-9 . _ - + @ /`) | empty |
| `DH_UPDATES_BLACKLIST` | `setup-auto-updates.sh` | Space-separated package names or patterns that unattended-upgrades must not upgrade (characters `A-Z a-z 0-9 . + * _ - ^ $`) | empty |

```bash
# CI runner: no public service ports, plus egress to one internal registry
sudo DH_FIREWALL_INBOUND_PORTS=none \
     DH_FIREWALL_EXTRA_EGRESS="tcp:203.0.113.10:5000 udp:198.51.100.0/24:514" \
     ./scripts/configure-firewall.sh --force
```

Firewall notes:
- SSH (22/tcp) and the private ranges (10/8, 172.16/12, 192.168/16) are always allowed inbound. They cannot be configured away, so you cannot lock yourself out.
- Ports other than 80/443/8443 get the comment `dockerHosting inbound`. Extra egress rules get `dockerHosting extra egress`.
- Re-running with `--force` and a changed list converges in place. Managed rules that are no longer listed are deleted one by one with `ufw delete` on the running firewall, with no reset and no disable/enable cycle. Managed rules are the 80/443/8443 rules with their original `HTTP`/`HTTPS`/`Kong API gateway` comments, plus the two comments above. Rules you added by hand are never removed.
- When the script detaches under `systemd-run`, it passes the variables through to the unit.

Update notes:
- Each `DH_UPDATES_BLACKLIST` entry becomes one quoted `Unattended-Upgrade::Package-Blacklist` entry in `/etc/apt/apt.conf.d/50unattended-upgrades`, for example `DH_UPDATES_BLACKLIST="docker-ce docker-ce-cli containerd.io docker-.*-plugin nodejs trivy"`. The `Docker` origin stays allowed, so other Docker packages still update.
- unattended-upgrades reads entries as regular expressions matched from the start of the package name. `docker-ce` therefore also holds `docker-ce-cli`. Use `^docker-ce$` to hold only that package.
- A re-run with a different list rewrites the file, even without `--force`. Removing the variable returns the file to the default. Hosts that never set the variable keep today's skip-if-configured behaviour.

AIDE notes:
- Each `DH_AIDE_EXCLUDES` path is written as a `!<path>` rule, and any positive rule for exactly that path is dropped. On a CI runner, `DH_AIDE_EXCLUDES=/var/lib/docker/containers` removes the `/var/lib/docker/containers IgnoreNone` line, which otherwise alerts on every job's container.
- AIDE matches `!` rules as a prefix, so everything below the path is excluded too.
- A re-run with a different list rewrites `/etc/aide/aide.conf` and re-initialises the database, even without `--force`. Removing the variable returns the file to the default.

### Pin /etc/fstab to UUIDs

`setup.sh` runs `scripts/migrate-fstab-to-uuid.sh` before any other step (`--skip=fstab` leaves it out). It rewrites each `/etc/fstab` entry that names a disk by its kernel device name (`/dev/sdb1`, `/dev/vdb`, `/dev/xvdf1`, `/dev/hda2`, `/dev/nvme0n1p1`) to `UUID=...`. It is safe to run on an existing host, and a second run reports "Nothing to migrate".

**Why:** kernel names follow probe order and can change between boots. On 2026-10-12 VelaAir prod (GCE, Debian 13) rebooted with its two SCSI disks swapped. Its fstab, hand-edited at host build, mounted the 100 GB data disk as `/dev/sdb1 /opt ext4 defaults 0 0`. `/dev/sdb1` was now the root disk, so `/opt` got the root filesystem (systemd: "Directory /opt to mount over is not empty, mounting anyway") and the whole Docker stack, whose data root is under `/opt`, disappeared. A UUID names the filesystem, not the slot, so it survives a reboot like that.

**What it migrates:** only a kernel-name entry whose running state proves which filesystem the name means right now:

- a filesystem: its mountpoint is mounted from that device, `findmnt` reports the same UUID as `blkid -s UUID -o value <device>`, and the filesystem is mounted nowhere else;
- a swap partition: it is active (`/proc/swaps`) from that device.

**What it leaves alone:**

- `UUID=`, `PARTUUID=`, `LABEL=`, `PARTLABEL=`, `/dev/disk/by-*`, `/dev/mapper/*`, LVM, md RAID, tmpfs, proc, swap files, network filesystems and comments are never touched.
- An entry that is not mounted (or a swap partition that is not active), or whose device has no UUID, gets a warning and stays as it is. Mount it and re-run.
- An entry mounted from a different device, with a different UUID, or mounted twice means the device names on this boot cannot be trusted, so **nothing** is migrated and the script says so loudly. The 2026-10-12 state looks exactly like this: `/dev/sdb1` mounted on both `/` and `/opt`. Migrating then would pin the wrong disk for good.

**How it writes:** it backs fstab up to `/etc/fstab.bak-<UTC timestamp>`, builds the new file next to it, checks it with `findmnt --verify` and only then renames it into place, so a file that fails the check never replaces fstab. Comments, order, options and spacing are kept, `nofail` is not added, and `systemctl daemon-reload` runs afterwards.

**Limit:** it pins whatever is mounted now. Two data disks that swapped places with each other (each still mounted once) look healthy, so run it on a boot whose mounts you know are right. On a new host that is the install itself.

```bash
sudo ./scripts/migrate-fstab-to-uuid.sh --dry-run   # show what would change
sudo ./scripts/migrate-fstab-to-uuid.sh             # migrate
```

### Audit report (`--report`)

Generate a passive, read-only posture audit of the host. Produces a Markdown
log and a JSON sidecar under `/var/log/dockerHosting/` and prints a coloured
summary to the terminal. No active probes (no nmap), no mutations.

```bash
sudo ./setup.sh --report
```

Outputs:

- `/var/log/dockerHosting/audit-report-<host>-<UTC-ISO-timestamp>.log` (Markdown)
- `/var/log/dockerHosting/audit-report-<host>-<UTC-ISO-timestamp>.log.json` (sidecar)
- Both files are mode `0640`, owner `root:adm`, and rotated weekly (12 kept).

Sections:

1. Host identity (hostnamectl, kernel, time sync, uptime)
2. Patch level (apt upgradable, unattended-upgrades, reboot-pending kernel)
3. Host CVEs (debsecan, grouped by severity)
4. Container image CVEs (Trivy via `scan-image.sh --json`)
5. UFW state (default policies, IPv6, logging)
6. Listening sockets vs UFW (passive target-identification, substitutes for nmap)
7. Running containers (image, restart policy, user, mounts, caps)
8. Traefik dynamic routes summary
9. Failed SSH auth in the last 24h + fail2ban status
10. Hardening posture (AppArmor, sshd_config, auditd)
11. Observability — New Relic detection (host agent + container presence)

Maps to NIST SP 800-115 §§3.1, 3.2, 3.3, 4.1, 4.4.

### Install Docker Only

```bash
sudo ./scripts/install-docker.sh
```

### Setup Email Notifications

Configure email notifications to receive system alerts:

```bash
sudo ./scripts/setup-email.sh
```

You'll be prompted for:
- Email address to receive notifications
- SMTP server (e.g., smtp.gmail.com)
- SMTP port (default: 587)
- SMTP credentials
- TLS settings

Or unattended, from the environment / `setup.sh --config` file:

| Key | Meaning |
|-----|---------|
| `DH_EMAIL_TO` | recipient for root/system mail |
| `DH_EMAIL_FROM` | From address (default: `DH_SMTP_USER`, or `root@<fqdn>` when auth is off) |
| `DH_SMTP_HOST` | smarthost, hostname or IPv4 |
| `DH_SMTP_PORT` | default `587` |
| `DH_SMTP_AUTH` | `on` (default) or `off` — relay by source address, no user/password lines |
| `DH_SMTP_USER` | required when auth is on |
| `DH_SMTP_PASSWORD_FILE` | root-owned, mode 600 file holding the password (the password itself is never taken from the environment or config) |
| `DH_SMTP_TLS` | `on` (default, TLS/STARTTLS) or `off` (`tls off`, `tls_starttls off`) |

With `DH_EMAIL_TO`, `DH_SMTP_HOST` and either `DH_SMTP_AUTH=off` or
`DH_SMTP_USER` + `DH_SMTP_PASSWORD_FILE` set, no questions are asked; with a
partial set, only the missing answers are prompted for. With
`DH_NONINTERACTIVE=1` an incomplete set exits non-zero, naming the missing
keys, and writes nothing. Host, port and addresses are validated before
anything is written; `/etc/msmtprc` is mode 600 root. An existing
`/etc/msmtprc` is left alone unless `--force` is given, and `--force` with an
unchanged configuration rewrites nothing.

Example for a relay that accepts mail by source network on port 25 with no
STARTTLS or AUTH (e.g. Proxmox Mail Gateway):

```bash
sudo DH_NONINTERACTIVE=1 DH_EMAIL_TO=ops@example.com DH_SMTP_HOST=pmg.example.internal \
    DH_SMTP_PORT=25 DH_SMTP_AUTH=off DH_SMTP_TLS=off ./scripts/setup-email.sh
```

**Supported SMTP providers:**
- Gmail (smtp.gmail.com:587) - use App Password
- SendGrid (smtp.sendgrid.net:587)
- Mailgun (smtp.mailgun.org:587)
- Office 365 (smtp.office365.com:587)
- Any SMTP relay service

### Configure Log Rotation for Existing Site

```bash
sudo ./scripts/setup-logrotate.sh myapp /opt/apps/myapp
```

### Setup User for Existing Site

```bash
sudo ./scripts/setup-users.sh myapp /opt/apps/myapp
```

## Requirements

- **OS**: Debian Trixie (Debian 13). The updater needs Python 3.11 or later: it relies on `PYTHONSAFEPATH` so that root never imports a Python module from the site directory, and older versions ignore that setting
- **Access**: Root or sudo privileges
- **Network**: Internet connection for package downloads

## Features

### Security

See [docs/compliance.md](docs/compliance.md) for full framework mapping (ISO 27001, CIS, NIST).

- **Firewall (UFW)** — default-deny inbound; egress allow-list (DNS, DNS-over-TLS, HTTP/S, NTP, SMTP)
- **Kernel hardening** — ASLR, SYN cookies, BPF/ptrace restrictions, IP spoofing protection
- **NTP** — chrony with ≥2 agreeing pool sources; replaces systemd-timesyncd
- **AppArmor** — mandatory access control; Docker containers confined by `docker-default` profile
- **SSH hardening** — key-only authentication, no root login, strong ciphers, no forwarding. Key exchange prefers the post-quantum hybrids `mlkem768x25519-sha256` and `sntrup761x25519-sha512` (only those the installed OpenSSH supports are listed); Ed25519 host and user keys come first. The algorithms live in `/etc/ssh/sshd_config.d/10-dockerhosting-crypto.conf`, rewritten on every run (sshd keeps the first value it reads, so it overrides `99-hardening.conf`), which brings an already-hardened host up to date without `--force`. RSA keys (SHA-2 only) are still accepted and every RSA `authorized_keys` entry is reported by user; set `DH_SSH_ALLOW_RSA=no` once all are replaced.
- **SSH MFA** — optional TOTP second factor via `libpam-google-authenticator` (ISO A.8.5)
- **fail2ban** — progressive bans for SSH brute-force (1 h → 2 h → 4 h → 7 days max)
- **Audit logging** — auditd with 28+ syscall/file rules, immutable ruleset
- **File integrity monitoring** — AIDE with a daily cron check, logged to `/var/log/aide/`. Review the log regularly; alerting is under review (G14)
- **Automated security updates** — unattended-upgrades (daily, no auto-reboot)
- **Docker daemon hardening** — `icc=false`, seccomp, optional userns-remap, log limits
- **Traefik container hardening** — `--cap-drop ALL`, `--cap-add NET_BIND_SERVICE`, `--security-opt no-new-privileges:true`
- **Container image scanning** — run `scripts/scan-image.sh <image>` before you deploy an image; it exits non-zero on CRITICAL CVEs. Our own images are also scanned when they are built. Checks at deployment are under review (G11)
- **Per-site separation** — dedicated `nologin` user, bridge network, and sudoers file per site. Least privilege is not fully met and is under review (G13). Host only sites that trust each other on one server
- **Compose hardening** — set `cap_drop: [ALL]` and `security_opt: [no-new-privileges:true]` in each project's own compose file. `scripts/harden-compose.sh <deploy-dir>` can generate a starting point. See G15
- **GRUB bootloader password** — optional; prevents single-user-mode bypass (CIS 1.4)
- **Secure secret handling** — `.env` files mode 600; dashboard credentials root-only

### Logging & Monitoring
- Automatic log rotation
- Configurable retention periods
- Docker container log limits
- System log management
- Email notifications for system alerts (optional)
- **Observability agent (opt-in)** — pluggable host-level singleton; see
  [Observability (pluggable)](#observability-pluggable) below. Today supports
  New Relic (EU region); additional providers slot in by dropping templates
  into [`templates/observability/`](templates/observability/).

### Email Notifications
- Lightweight SMTP relay using msmtp
- Delivery of mail sent to root: cron job output, and errors from unattended-upgrades
- For fail2ban and AIDE, see G14 in the private gap register
- Configurable smarthost (Gmail, SendGrid, etc.)
- Secure credential storage

### Deployment
- GCS artifact pipeline — CI pushes, server pulls; no git access on the server
- Generic `lib/update-site.sh` — artifact types declared in channel metadata, services identified by Docker labels
- Lifecycle hooks — optional `bootstrap` and `update` hooks (`pre-start` / `post-start`) declared in the site's `infra/lifecycle-hooks.json`
- Atomic artifact swap — `cp` + `mv` prevents Docker bind-mount race condition
- Systemd timer — 15-minute poll with ±5 min jitter; manual trigger via `update-now` helper
- Traefik v3.8 boundary proxy — hostname routing, self-signed SSL, zero-reload config

## Artifact Pipeline

All sites managed by this tooling share a common GCS artifact pipeline.

### How it works

```
CI (GitHub Actions)
  │  builds artifacts (infra, frontend, wordpress, …)
  │  encrypts + uploads to GCS
  └► gs://<bucket>/[<prefix>/]artifacts/<type>-<hash>.tar.gz

  promotes channel metadata (including lifecycle_hooks from infra/lifecycle-hooks.json)
  └► gs://<bucket>/[<prefix>/]channels/<channel>.json   (default channel: main-latest)

Server (systemd timer → lib/update-site.sh <deploy-dir>)
  │  reads <channel>.json
  │  compares channel hashes to .env hashes
  │  checks the channel against the host's artifact policy
  │  downloads, verifies + decrypts all stale artifacts before installing any
  │  runs 'update' pre-start lifecycle hooks
  │  writes to artifact-cache/<name>.tar.gz, then copies it into the
  │  Docker volume <project>_<name>_artifact
  │  docker compose up -d --force-recreate <labeled services>
  └► runs 'update' post-start lifecycle hooks

First deploy (deploy-site.sh → lib/update-site.sh <deploy-dir> --trigger bootstrap)
  │  same as above, plus:
  │  runs 'bootstrap' pre-start hooks before docker compose up
  └► runs 'bootstrap' post-start hooks after stack is started
```

### Channel metadata — `<channel>.json`

The file name comes from `RELEASE_CHANNEL` in the site's `.env` (default `main-latest`, so `main-latest.json`).

```json
{
  "infra": {
    "git_hash":   "abc123def456...",
    "signed":     true,
    "encrypted":  true,
    "type":       "gcs",
    "bucket":     "my-artifacts-bucket",
    "path":       "myproject/infra/abc123def456.tar.gz"
  },
  "artifacts": [
    {
      "name":      "frontend",
      "git_hash":  "def456abc789...",
      "signed":    true,
      "encrypted": true,
      "type":      "gcs",
      "bucket":    "my-artifacts-bucket",
      "path":      "myproject/frontend/def456abc789.tar.gz"
    },
    {
      "name":      "wordpress",
      "git_hash":  "789abc012def...",
      "signed":    false,
      "encrypted": false,
      "type":      "http",
      "url":       "https://cdn.example.com/wordpress-789abc012def.tar.gz",
      "target_dir": "wp-content/themes/custom"
    },
    {
      "name":      "plugins",
      "git_hash":  "external",
      "signed":    false,
      "encrypted": false,
      "type":      "local",
      "directory": "/mnt/nfs/wordpress-plugins"
    }
  ],
  "lifecycle_hooks": [
    { "script": "infra/bootstrap/setup-ssl.sh", "trigger": "bootstrap", "phase": "post-start" }
  ],
  "promoted_at":   "2026-05-06T14:00:00Z",
  "github_run_id": "12345678"
}
```

#### Storage types

Each artifact declares its storage backend explicitly:

- **`gcs`** — Google Cloud Storage
  - `bucket`: Bucket name (without `gs://` prefix)
  - `path`: Path to a tar.gz file within bucket (including any project prefix)
  - Requires GCS authentication via service account key

- **`http` / `https`** — Direct HTTP download
  - `url`: Full HTTPS URL to artifact
  - Use this type only for a server that you control, and only over `https`

- **`local`** — Pre-existing local directory
  - `directory`: Absolute filesystem path (e.g., `/mnt/nfs/wordpress-plugins`)
  - No download — directory must already exist on server
  - Useful for NFS mounts or external dependencies managed outside the release process

#### Security flags

The channel says how each artifact was published:

- `signed: true` — Artifact bundle is signed (requires the signing public key file; see *Signing keys* below)
- `encrypted: true` — Artifact content is AES-256-GCM encrypted (requires AES key)
- `signed: false, encrypted: false` — Plain tar.gz, no verification (useful for public CDN artifacts or `type: local`)

Default: both `true` if not specified; any value other than `true` or `false` is refused. `type: local` artifacts are not downloaded or verified, so they count as unsigned whatever the flags say.

The flags describe the artifact. They do not decide what the host accepts: the channel file is not signed, so the host decides that itself.

#### Host artifact policy

| On the host | Then |
|---|---|
| `<deploy-dir>/secrets/artifact_signing_public_key.pem` exists | `signed` must be `true` |
| `<deploy-dir>/secrets/artifact_aes_key.txt` exists | `encrypted` must be `true` |
| Either exists | `type: local` is refused |
| No signing key | Unsigned artifacts install as before, with an `INSTALLED WITHOUT A SIGNATURE CHECK` warning on every install |

Deliberate exceptions go in a policy file for the site, outside the deploy directory: `/etc/dockerhosting/artifact-policy.d/<deploy-dir with "-" for "/">.conf`, so `/opt/apps/mysite` uses `opt-apps-mysite.conf`. One exception per line, for one artifact; text after `#` is ignored:

```bash
sudo mkdir -p -m 755 /etc/dockerhosting/artifact-policy.d
sudo tee /etc/dockerhosting/artifact-policy.d/opt-apps-mysite.conf << 'EOF'
allow-unsigned    wordpress   # public CDN download
allow-unencrypted wordpress
allow-local       plugins     # NFS mount
EOF
```

| Line | Accepts |
|---|---|
| `allow-unsigned <artifact>` | `signed: false` for that artifact |
| `allow-unencrypted <artifact>` | `encrypted: false` for that artifact |
| `allow-local <artifact>` | `type: local` for that artifact |
| `allow-downgrade <artifact>` | A signed bundle older than the installed one, on every run. For a single rollback use `--allow-downgrade` instead |

The file and its directory must belong to root and not be writable by group or others; otherwise, or when a line is not one of the four above, the update stops. When the policy refuses an artifact, nothing is installed, and the error names the file and the exact line to add. **A site that has keys and also uses unsigned, unencrypted or local artifacts needs this file, or its updates stop.**

Every stale artifact is downloaded and verified on every attempt, before any is installed. A copy left in `artifact-cache/` is never taken as verified. The GCS access token is sent to `https://storage.googleapis.com/` only.

Values from the channel are also checked for form: artifact names are lower-case (`[a-z][a-z0-9_-]*`, not `infra`), `git_hash` holds only letters, digits and `. _ / -` with no `..`, and two artifacts cannot have the same file name.

#### What a signature is good for

A valid signature proves who built a bundle, not that it is the right one. So the signed manifest must also match the installation:

- `type` is the artifact being installed (`infra` for infra, otherwise the artifact's `name`).
- `git_hash` is the channel's `git_hash` for that artifact.
- `created_at` is not older than that of the bundle last installed. The updater records it in `/var/lib/dockerhosting/artifact-state/<site>/<artifact>.created_at`. With no record yet, the first bundle is accepted and recorded.

To roll back to an older build, run the updater by hand with `--allow-downgrade`; it relaxes the age check only. This is also needed after a revert that points the channel at a bundle built earlier; rebuilding the bundle works too.

Only the ML-DSA-87 and ECDSA P-384 signatures cover the manifest. On a host that has just an RSA key none of these three checks is made, and the updater warns on every install. Add the other keys as described next.

> Restrict write access to the artifact bucket to the CI pipeline, and monitor it. Artifact verification is not fully met and is under review (G12 in the private gap register).

#### Signing keys (post-quantum migration)

The signing public key file (`<deploy-dir>/secrets/artifact_signing_public_key.pem`) may hold several PEM public keys, one after another. `lib/decrypt.sh` checks **every** key in the file, and each must have a valid signature in the bundle:

| Key | Bundle file | Signs | Status |
|---|---|---|---|
| ML-DSA-87 (FIPS 204, post-quantum) | `signature.ml-dsa-87.sig` | `manifest.json` (which carries `payload_sha384`) | Target |
| ECDSA P-384 / SHA-384 | `signature.ecdsa-p384.sig` | `manifest.json` | Target (paired with ML-DSA) |
| RSA / SHA-256 | `signature.sig` | `payload.enc` | Deprecated — warns |

Every configured key must verify when an artifact is checked. ML-DSA needs OpenSSL 3.5 or later, which Debian 13 ships. For the state of this control, see G12 in the private gap register.

Upgrading a running host in place:

1. Ship a signer that adds the ECDSA and ML-DSA signatures while still writing the RSA one. Hosts that only have the RSA key keep working and print a deprecation warning.
2. On each host, append the new public keys to the existing file, then deploy as usual:
   `cat ecdsa-p384.pub ml-dsa-87.pub >> /opt/apps/<site>/secrets/artifact_signing_public_key.pem`
3. Once every host has the new keys, remove the RSA key from the signer and from each host's file.

Artifact format v1 (AES-256-CBC) still decrypts but warns; rebuild as v2 (AES-256-GCM).

#### Extraction target directory

Artifacts can optionally specify a `target_dir` field to extract to a specific subdirectory within the deployment directory:

- **`target_dir`** (optional) — Relative path within the deployment directory
  - When specified, the artifact tar.gz is extracted to `${DEPLOY_DIR}/${target_dir}` instead of being written to a Docker volume
  - Path is always relative to the deployment directory root (one leading and one trailing slash are stripped automatically)
  - Refused, before anything is created: `..`, `.` or empty components, a path that leaves the deployment directory through a symlink, an archive that would, and the updater's own `secrets`, `.env`, `artifact-cache` and `infra`
  - Useful for extracting theme files, configuration, or other filesystem-based artifacts
  - Example: `"target_dir": "wp-content/themes/custom"` extracts to `/opt/apps/mysite/wp-content/themes/custom`
  - When omitted, artifacts are written to Docker volumes as `/run/artifact.tar.gz` (default behavior for volume-mounted artifacts)

**Note:** `target_dir` does not apply to `type: local` artifacts, which are symlinked rather than extracted.

#### Adding artifacts

The `artifacts` array is the authoritative list of non-infra artifacts for a site. Adding
a new artifact type requires only: a new CI build job, a new entry in the array, and an
`artifact: <name>` label on the consuming Docker service. No changes to `lib/update-site.sh` or
`deploy-site.sh` are needed.

The `lifecycle_hooks` array is optional (defaults to `[]`). It is embedded by CI from the
site repo's `infra/lifecycle-hooks.json` file. See [Lifecycle Hooks](#lifecycle-hooks) below.

### Docker service labels

Each service that consumes an artifact declares it via a label in `docker-compose.yml`:

```yaml
services:
  nextjs:
    labels:
      artifact: frontend   # update.sh restarts this service when 'frontend' artifact changes
  wordpress:
    labels:
      artifact: wordpress
```

`lib/update-site.sh` uses `docker compose config --format json` to find all services with a
matching `artifact:` label and restarts exactly those services — nothing more.

### Artifact cache layout

```
artifact-cache/
├── frontend.tar.gz          ← stable path, copied into a Docker volume
├── wordpress.tar.gz         ← stable path, copied into a Docker volume
├── plugins -> /mnt/nfs/wordpress-plugins  ← symlink for local artifacts
├── frontend-<hash>.tar.gz   ← content-addressed cache (last 3 kept)
└── wordpress-<hash>.tar.gz
```

For `type: gcs` and `type: http` artifacts, stable paths are written atomically (`cp` + `mv`), then `lib/update-site.sh` copies the file into the named volume `<project>_<name>_artifact` as `artifact.tar.gz`, which the service mounts. An artifact with a `target_dir` is extracted to that directory instead. For `type: local` artifacts, a symlink is created pointing to the pre-existing directory on the filesystem.

### Shared-bucket prefix (`GCS_PREFIX`)

Multiple projects can share one GCS bucket by scoping each project's paths to a subfolder.
Pass `--gcs-prefix <path>` to `deploy-site.sh`:

```bash
sudo ./deploy-site.sh \
  --site-name mysite \
  --gcs-key-file /path/to/gcs-sa.json \
  --gcs-bucket gs://shared-artifacts \
  --gcs-prefix myproject
```

With `GCS_PREFIX=myproject` all paths become:

```
gs://shared-artifacts/myproject/channels/<channel>.json
gs://shared-artifacts/myproject/artifacts/<file>.tar.gz
```

The prefix is stored in `.env` as `GCS_PREFIX` and read automatically by `lib/update-site.sh`
on every update cycle. Omitting `--gcs-prefix` leaves the prefix blank and uses bucket-root
paths — fully backward compatible with existing single-project deployments.
Leading and trailing slashes are stripped automatically.

### `lib/update-site.sh` — generic artifact updater

Lives in dockerHosting at `lib/update-site.sh`. The systemd timer calls it every 15
minutes (±5 min jitter). It is entirely site-agnostic: the artifact list comes from the
channel metadata, the GCS bucket from `.env`, and the hook scripts from the site's own
`infra/lifecycle-hooks.json`.

```
Usage: lib/update-site.sh <deploy-dir> [options]

Options:
  --trigger <bootstrap|update>  Lifecycle hook trigger (default: update)
  --pull-only                   Download artifacts but do not restart containers
  --skip-artifact-download      Use cached artifacts; skip GCS (--force to restart)
  --force                       Force-recreate all containers even if up to date
  --dry-run                     Check staleness and report but make no changes
  --always-run-hooks            Run the hooks for the trigger even when nothing is stale
  --allow-downgrade             Accept artifacts older than the installed ones (rollback)
```

#### Compose overlay markers

The updater builds the list of compose files itself and exports it as `COMPOSE_FILE`, which takes
priority over any `COMPOSE_FILE` in `.env`. It always loads `docker-compose.yml`, and adds an overlay
only when its marker file exists under `<deploy-dir>/secrets/`:

| Marker file | Overlay loaded |
|---|---|
| `mariadb-replica-enabled` | `docker-compose.replicas.yml` |
| `wireguard-enabled` | `docker-compose.wireguard.yml` |
| `dr-source-enabled` | `docker-compose.dr-source.yml` |
| `vault-kms-enabled` | `docker-compose.vault-kms.yml` |
| `vault-openbao` | `docker-compose.openbao.yml` |
| `apisix-enabled` | `docker-compose.apisix.yml` (delete the marker if the site no longer has this file) |
| `devhost-enabled` | `docker-compose.dev.yml` and `docker-compose.devhost-inner.yml`, where present |

> **Warning:** if a marker is missing, the next update recreates the services without that overlay. For
> `vault-openbao` and `vault-kms-enabled` this starts the secret store on the wrong image, data volume or
> seal. Back up the markers with the rest of `secrets/`.

#### Blue/green mode (opt-in)

With `BLUE_GREEN_ENABLED=true` in the site's `.env` **and** the site shipping
`infra/scripts/deploy-blue-green.sh`, services whose merged compose config carries the label
`com.velaair.bluegreen: "true"` are never force-recreated in place — not on an infra update, not
on a stale artifact, not with `--force`, not in bootstrap recovery (which brings up the other
services with `up -d --no-deps`; a labelled service that is not running is started first, since
there is nothing to switch from). On an infra update the other services are not all force-recreated either, since that would take
down kong, mariadb and redis on nearly every release: only services with an `artifact:` label are
force-recreated, plus any service that bind-mounts a regular file whose content changed in the new
infra artifact (logged as `IN-PLACE RECREATE <service> (bind-mounted config changed: <files>)`);
every other service except vault gets a plain `up -d --no-deps`, which recreates it only when
compose sees its own config change. Directory mounts are not fingerprinted. Once the other services are up and the `mariadb-sync` check has
passed, and before the post-start hooks, the updater runs

```
bash infra/scripts/deploy-blue-green.sh deploy --auto --services "<services>" [--force]
```

for the labelled services that need it: all of them when infra is stale or `--force` is given,
otherwise those whose `artifact:` label names a stale artifact. A non-zero exit fails the update
and says so; the script removes the old container only after the new one is healthy, so the live
containers keep serving. The new artifact hash is already recorded in `.env`, so the next timer
tick does not retry — run the site's deploy command by hand. `--dry-run` lists the services that
would be switched; `--pull-only` is unchanged. With the variable unset or false, or the script
absent, nothing above applies and the updater behaves exactly as before. Code:
`lib/update-site-bluegreen.sh`; tests: `tests/test_blue_green.bats`.

#### Kong to APISIX switch (automatic)

> This section applies only to a site that still has a Kong service to switch from.

Kong and APISIX run side by side, each on its own loopback port per site (`KONG_HTTPS_PORT`,
`APISIX_HTTPS_PORT`; `deploy-site.sh` gives every site its own pair and counts every site's Kong and
APISIX ports as taken). Traefik forwards to one of them. **Cutover:** the site's post-start gateway hook
writes `GATEWAY_LIVE_PORT=<APISIX port>` to the `.env` once its parity run passed. Right after the
post-start hooks, `_sync_traefik_gateway_port` (`lib/update-site-gateway.sh`) points the site's Traefik
file at `${GATEWAY_LIVE_PORT:-KONG_HTTPS_PORT}` with `scripts/update-traefik-port.sh`, waits for the hot
reload and checks `/health` and `/api/v1/health` **through Traefik** (the site's `Host()` rule, SNI included;
retried for at most 20 s). `/health` must answer 200; `/api/v1/health` must answer 200, or 200 or 401 on a
host with the F177 basic-auth gate on (`KONG_BASIC_AUTH_ENABLED` is anything but `false`, as on UAT); any
other status (5xx, 404, no answer) fails. On a server whose Traefik demands a client certificate the check
goes around Traefik instead (see "When Traefik demands a client certificate" above). A fresh `deploy-site.sh` runs the same step
(`scripts/sync-traefik-gateway-port.sh`) after it writes the Traefik file, so a host the post-start hook
already switched does not stay on Kong until its next update. **Rollback, automatic:** if either check fails it puts Kong's port back, removes
`GATEWAY_LIVE_PORT` from the `.env`, writes `secrets/gateway/switch-failed` (`time=` and `reason=` lines) and
logs a `WARN`; the update itself still succeeds and Kong keeps serving. A move onto Kong's port is never
checked, so a revert cannot loop. **Rollback, by hand:** remove the `GATEWAY_LIVE_PORT` line and run
`scripts/update-traefik-port.sh <site>` (or the next update does it). Code: `lib/update-site-gateway.sh`;
tests: `tests/test_gateway_switch.bats`, `tests/test_gateway_client_auth.bats`.

Trigger an immediate update:

```bash
sudo /opt/apps/<site>/bin/update-now
# or directly:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site>

# Dry-run to see what would change:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site> --dry-run

# Force-recreate all containers:
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site> --force
```

### Lifecycle hooks

Sites can declare optional scripts that run at specific points in the deployment
lifecycle. This is useful for project-specific setup that can't be baked into a container
image — generating self-signed certificates, seeding a database, or running a health
probe after restart.

Hooks are declared in the site repo at `infra/lifecycle-hooks.json` (which lives inside
the infra artifact and is therefore updated atomically with the rest of the infra):

```json
{
  "version": "1",
  "hooks": [
    {
      "script":      "infra/bootstrap/setup-ssl.sh",
      "trigger":     "bootstrap",
      "phase":       "post-start",
      "description": "Generate self-signed Kong SSL certificate on first deploy"
    },
    {
      "script":      "infra/bootstrap/drain.sh",
      "trigger":     "update",
      "phase":       "pre-start",
      "description": "Gracefully drain in-flight requests before restarting"
    }
  ]
}
```

| Field | Values | Meaning |
|-------|--------|---------|
| `script` | path relative to `DEPLOY_DIR` | must exist inside the extracted infra artifact |
| `trigger` | `bootstrap` \| `update` | `bootstrap` = first deploy only; `update` = each timer run that finds a stale artifact, plus once a day from the `<site>-maintenance` timer |
| `phase` | `pre-start` \| `post-start` | before or after `docker compose up` |
| `description` | string (optional) | written to the update log |

**Execution order for `bootstrap` trigger** (first deploy via `deploy-site.sh`):

```
extract infra artifact
generate application secrets
bootstrap/pre-start hooks   ← run before stack starts
docker compose up
bootstrap/post-start hooks  ← run after stack is up
```

**Execution order for `update` trigger** (when an artifact is stale; if nothing is stale, the 15-minute timer exits without running hooks, and the daily maintenance timer runs the hooks only):

```
download + decrypt stale artifacts
extract new infra artifact (if stale)
update/pre-start hooks      ← run before any restart
docker compose pull
docker compose up (stale services)
update/post-start hooks     ← run after restart
```

Hook scripts receive no arguments. If a hook exits non-zero the update aborts immediately.
Missing hook scripts are logged as a warning and skipped (not an error), so it is safe to
declare hooks that are added progressively.

The CI workflow embeds the `hooks` array verbatim into the channel metadata JSON at
promotion time, so `deploy-site.sh` can read bootstrap hooks from the metadata before the
infra artifact is even extracted. Subsequent timer runs read from the local
`infra/lifecycle-hooks.json` (which is kept up-to-date by infra artifact extraction).

**Adding a hook to a site repo:**

1. Create the script in `infra/bootstrap/` (e.g. `infra/bootstrap/setup-ssl.sh`)
2. Add the entry to `infra/lifecycle-hooks.json`
3. Push — CI embeds the hook in the channel metadata on next build

## Integration with Other Repositories

This repository works alongside:
- **dockerBuildfiles**: Builds shared container images published to Google Artifact Registry. Images are pulled by `update.sh` via `docker compose pull` on each update cycle.
- **site repos** (e.g. example-site): Each site repo contains its own `infra/` directory (packaged as the `infra` artifact), CI workflow that builds artifacts and promotes channel metadata to GCS, `docker-compose.yml` with `artifact:` labels on consuming services, and optionally `infra/lifecycle-hooks.json` declaring project-specific hook scripts.

## Security Verification

Quick commands to confirm the hardening posture after setup:

```bash
sudo ufw status verbose                      # Firewall rules
chronyc tracking                             # NTP sync status
sudo aa-status --summary                     # AppArmor profiles loaded
sudo ausearch -ts today | aureport --summary # Today's audit events
sudo aide-check                              # File integrity check (after AIDE init)
sudo fail2ban-client status sshd             # fail2ban SSH jail
sudo lynis audit system                      # Full CIS benchmark scan
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /etc:/etc:ro \
  docker/docker-bench-security               # CIS Docker benchmark
```

See [docs/compliance.md](docs/compliance.md) for the full control mapping and gap analysis.

## Troubleshooting

### Docker Permission Denied

After initial setup, you must log out and log back in for group changes:

```bash
logout
# Log back in
```

Or manually refresh groups:

```bash
newgrp docker
```

### Firewall Blocking Connections

Check firewall status:

```bash
sudo ufw status
```

Allow specific ports:

```bash
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw allow 22/tcp
```

### Log Rotation Not Working

Test log rotation manually:

```bash
sudo logrotate -f /etc/logrotate.d/{site-name}
```

Check log rotation status:

```bash
sudo cat /var/lib/logrotate/status
```

### Email Notifications Not Working

Check msmtp log file for errors:

```bash
sudo tail -f /var/log/msmtp.log
```

Test email sending manually:

```bash
echo "Test message" | mail -s "Test Subject" your@email.com
```

Verify msmtp configuration:

```bash
sudo cat /etc/msmtprc
```

Common issues:
- **Gmail**: Use an App Password, not your regular password
- **TLS errors**: Check if port 587 (TLS) or 465 (SSL) is correct for your provider
- **Authentication failed**: Verify username/password are correct
- **Blocked port**: Some ISPs block outbound port 25, use 587 instead

### Artifact Decryption Key Errors

If deployment fails with "Artifact requires encryption and signing but keys not found":

```bash
# Verify key files exist and are readable
ls -lh /root/aes.key /root/pub.pem

# Check the files contain valid key material (not empty)
wc -l /root/aes.key /root/pub.pem

# Ensure you're passing the correct paths
sudo ./deploy-site.sh \
  --artifact-aes-key-file /root/aes.key \
  --artifact-signing-pub-key-file /root/pub.pem \
  ... # other required flags
```

Common issues:
- **Wrong file paths**: Ensure paths are absolute and files exist
- **Empty key files**: Keys must contain valid base64 (AES) or PEM (public key) formatted data
- **Permission errors**: Key files should be readable by root (the script runs as root)
- **Keys not provided**: If artifacts are encrypted/signed, both keys are required

The script copies these keys to `${DEPLOY_DIR}/secrets/` during deployment. Subsequent updates read from that location.

### Artifact refused

| Message | Meaning |
|---|---|
| `<name>: refused. The channel says signed=false…` (or `encrypted=false`, `type: local`) | The host has keys and the channel offers an unprotected artifact. If that is intended, add the line the message shows to the [policy file](#host-artifact-policy). If not, find out who changed the channel |
| `the signed manifest says type=…` or `git_hash=…` | The channel points at a bundle built for something else. Publish the channel with the `git_hash` the bundle was built with |
| `downgrade refused` | The bundle was built before the installed one. For a deliberate rollback run the updater with `--allow-downgrade` |
| `channel metadata refused: …` | A value in the channel JSON has the wrong form; the message names it |

### Artifact update fails / container not starting

```bash
# Check update logs
journalctl -fu <site>-updater.service

# Verify artifact cache has plain tar files (not directories)
ls -lh /opt/apps/<site>/artifact-cache/

# Check a specific artifact is a valid tar
tar tzf /opt/apps/<site>/artifact-cache/frontend.tar.gz | head

# Force re-download, verification and restart
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site> --force
```

If `artifact-cache/frontend.tar.gz` is a **directory** (Docker created it before the
file existed), remove it and re-run the updater:

```bash
sudo rm -rf /opt/apps/<site>/artifact-cache/frontend.tar.gz
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site>
```

### Lifecycle hook fails

If a hook script exits non-zero the update aborts and logs the failure. Check the
journal for the hook name and error:

```bash
journalctl -fu <site>-updater.service | grep -A5 "Hook\|FATAL"
```

The updater has no option to skip a hook. Renaming the script or removing its execute permission does
not help: the updater runs hooks with `bash`, whatever their permissions, and `--force` first extracts the
infra artifact again, which puts the original file back.

Fix the hook in the site repo and release a new infra artifact, or point the channel back at the last good
one. Once the cause is fixed on the host, run the update again with `--force`, because a plain run can
report that everything is up to date:

```bash
sudo /opt/dockerHosting/lib/update-site.sh /opt/apps/<site> --force
```

If you must start containers before that, run `docker compose` yourself with **every** compose file the
site uses (see [Compose overlay markers](#compose-overlay-markers)). Leaving one out recreates services
without that overlay.

### AIDE File Integrity Monitoring

Check AIDE initialization status:

```bash
aide-init-status
```

During setup, AIDE database initialization runs in the background and typically takes 5-10 minutes. Check the progress:

```bash
tail -f /var/log/aide/aide-init.log
```

Run manual file integrity check (only after initialization completes):

```bash
aide-check
```

Update AIDE database after making authorized changes:

```bash
sudo aide-update
```

Common issues:
- **Initialization still running**: Wait for initialization to complete (check with `aide-init-status`)
- **Database not found**: Initialization may have failed, check `/var/log/aide/aide-init.log`
- **False positives**: After making authorized changes, run `sudo aide-update` to update the baseline
- **Check failures**: AIDE detects changes - review the report carefully to determine if changes are authorized

## Observability (pluggable)

dockerHosting can install an optional host-level observability agent that
monitors the host kernel and every Docker container regardless of which
site/stack owns them. The agent is **opt-in** (default OFF), provider-pluggable,
and managed as a **singleton per host** by systemd — not by any site's compose
stack.

Supported providers today:

- **New Relic Infrastructure (EU region)** — single licence key, fixed FQDN
  allowlist.
- **OpenTelemetry Collector (contrib distribution)** — exports via OTLP/HTTPS
  to any compatible back-end (Grafana Cloud, Honeycomb, self-hosted
  Tempo/Mimir, …). Operator supplies the endpoint URL and an Authorization
  header value.

The mechanism is designed so additional providers (Datadog, Grafana Agent, …)
can be added by dropping templates into
[`templates/observability/`](templates/observability/) — see
[Adding another provider](#adding-another-provider) below.

### What the agent does

- Host metrics — CPU, memory, disk, network, process inventory, kernel info.
- Container metrics — per-container CPU/memory/network/IO via the Docker socket
  (mounted read-only) and label inventory.
- Inventory snapshots — installed packages, sysctl, users, services.
- All data egresses **only** to the configured provider's EU endpoints.

### Install (New Relic)

```bash
sudo install -m 600 -o root -g root /dev/null /root/nr.key
sudo sh -c 'cat > /root/nr.key'   # paste the key, then Ctrl-D
sudo ./setup.sh --observability=newrelic --observability-key-file=/root/nr.key
```

`--observability-key=$NR_KEY` still works, but it puts the key on
`setup.sh`'s command line, where `ps` shows it to every user on the host, so
`setup.sh` prints a warning. A back-compatible alias is accepted:
`--newrelic --newrelic-key=$NR_KEY`.

**The key is never on a child process's argv.** `setup.sh` hands it to
`scripts/install-observability.sh` as `--observability-key-file=PATH`: the
operator's own key file, or — when the key came from `--observability-key=` —
a private `mktemp` file (mode 600) that is removed as soon as the installer
returns, or when `setup.sh` exits. The installer applies the same checks to
the file as `setup.sh` (regular file, not a symlink, owned by root, no
group/other bits; [`lib/secret-file.sh`](lib/secret-file.sh)), feeds the key
to the provider's validator on stdin, and writes the env file with `printf`.
Run directly, `install-observability.sh` still accepts the deprecated
`--observability-key=KEY` with the same `ps` warning; giving both flags is an
error.

The installer:
1. Validates the licence-key format (provider-specific validator).
2. Writes `/etc/observability/newrelic.env` (mode 600, root:root) with `NRIA_LICENSE_KEY=…`
   and `NRIA_DISPLAY_NAME=$(hostname -f)`.
3. Writes `/opt/observability/newrelic/docker-compose.yml`. The container shares the host
   cgroup namespace (`cgroup: host`), which cgroup v2 hosts require for per-container metrics.
4. Writes `/opt/observability/newrelic/integrations.d/docker-config.yml`; the folder is mounted as
   the agent's `integrations.d`, and this file samples containers every 60 s instead of 15 s. Also writes
   `/opt/observability/newrelic/newrelic-infra.yml`, mounted as the agent's `/etc/newrelic-infra.yml`,
   for settings that have no `NRIA_*` form (`network_interface_filters`, which drops the `br-*` and
   `docker0` bridges). Never pass those as environment variables: one unparseable `NRIA_*` value
   makes the agent discard its entire environment configuration. Also runs the log forwarder, a
   `fluent/fluent-bit` container (`newrelic-fluent-bit`) beside the agent, whose config, MariaDB
   slow-log parser and Lua filter go to `/opt/observability/newrelic/fluent-bit/` (see "MariaDB slow
   query log").
5. Installs the generic systemd unit `observability-agent.service`.
6. Configures the egress allowlist (see below).
7. Enables and starts the unit; waits up to 60 s for the container to be running.

The script is idempotent. Re-running it is a no-op only when the key is unchanged **and** the
deployed compose file (and, for New Relic, `docker-config.yml`, `newrelic-infra.yml`,
`nri-mysql-docker.sh` and the log forwarder's files) are byte-identical to the shipped templates. Otherwise it rewrites them and
restarts the service, so pulling a template change and re-running setup is enough to deploy it
without `--force`.

### Site integrations (New Relic)

A site can have the host agent run an on-host integration, such as `nri-mysql` for its database,
without editing anything dockerHosting manages:

| Host path | In the agent | Holds |
|---|---|---|
| `/opt/observability/newrelic/integrations.d/<site>-*.yml` | `/etc/newrelic-infra/integrations.d/` | the site's integration config |
| `/etc/observability/newrelic.d/` (root, mode 700) | `/etc/newrelic-infra/secrets.d/` | secrets the config references by path |
| `/opt/observability/newrelic/nri-mysql-docker.sh` | `/etc/newrelic-infra/bin/nri-mysql-docker.sh` | the database wrapper, below |

The agent reloads a changed config without a restart. It does **not** read subfolders of
`integrations.d`, so site files sit next to `docker-config.yml`; name them with the site as a prefix.
Reinstalling the agent leaves them alone.

**Databases on internal Docker networks.** The agent runs on the host network. Its docker discovery
finds no IP for a container attached only to user-defined networks, and those IPs change when a
container is recreated, so an IP can be neither discovered nor written into the config.
`nri-mysql-docker.sh` resolves the container's IP on a named network from the Docker API on every
run, reads the password from a file, and runs `nri-mysql`:

```yaml
integrations:
  - name: nri-mysql
    exec: [/bin/sh, /etc/newrelic-infra/bin/nri-mysql-docker.sh]
    interval: 60s
    env:
      MARIADB_CONTAINER: mysite-mariadb-primary-1
      MARIADB_NETWORK: mysite_net_db
      MARIADB_PASSWORD_FILE: /etc/newrelic-infra/secrets.d/mysite-mariadb.password
      USERNAME: newrelic
      PORT: 3306
      ENABLE_TLS: true
      REMOTE_MONITORING: true
```

VelaAir writes its own through `db-sync` (VelaAir F1359).

### MariaDB slow query log (New Relic)

A site whose MariaDB writes a slow query log (`slow_query_log=ON`) can have it forwarded to New
Relic Logs, parsed, with every literal removed. The same script rotates the slow log and the
MariaDB error log, with or without New Relic. Run once per site, as root, after the agent is
installed (if the host has one) and after any change of a log's path, with one
`<server>=<container>` argument per database server:

```bash
sudo ./scripts/setup-slowlog-forwarding.sh <site> primary=<container> replica-1=<container> ...
sudo ./scripts/setup-slowlog-forwarding.sh <site> primary=<container>=/host/path/of/slow_queries.log
```

`<server>` is the label every forwarded entry carries in its `server` attribute. The log path
defaults to the host source of the container's `/var/lib/mysql` mount plus `/*slow*.log`, which
matches `slow_queries.log`, `slow-queries.log` and MariaDB's default `<hostname>-slow.log`, not a
rotated `.log.1`; give the path as a third `=` part when a data directory holds more than one. The
forwarder already sees the host read-only at `/host`, so nothing is mounted. Per server the script
writes the Fluent Bit pipeline `fluent-bit/pipelines/<site>-<server>-slowlog.conf` (restarting the
`newrelic-fluent-bit` container once, only if something changed; the agent is not restarted) and
`/etc/logrotate.d/<site>-<server>-slowlog`. On a host without New Relic (no forwarder, so no
pipelines directory: a UAT or dev host) it writes only the logrotate file, skips the pipeline and
the restart, and prints `No log forwarder on this host`.

**The forwarder.** The agent image (`newrelic/infrastructure-bundle`) has no Fluent Bit binary, so its
`logging.d` cannot forward logs. `install-observability.sh --provider=newrelic` therefore runs
`fluent/fluent-bit` (pinned) as a second service in the same compose stack: host network (so the
egress allowlist, which already holds `log-api.eu.newrelic.com`, covers it), the host read-only at
`/host`, every capability dropped except `DAC_READ_SEARCH`, a read-only root filesystem and a 96 MB
memory limit. It ships with Fluent Bit's `nrlogs` output to the EU Log API, the agent's region. The
licence key reaches it the same way as the agent: from the root-only
`/etc/observability/newrelic.env` (`NRIA_LICENSE_KEY`), referenced as `${NRIA_LICENSE_KEY}` in
`fluent-bit.conf`; no file under `/opt` holds it. Tail read offsets live in
`/opt/observability/newrelic/fluent-bit-state/`, so a restart neither re-sends nor skips entries.
`fluent-bit/pipelines/00-placeholder.conf` keeps the pipeline include matching on a host with no
pipeline yet; Fluent Bit refuses to start on an include that matches nothing. Logs:
`docker logs newrelic-fluent-bit`.

**What is forwarded.** Fluent Bit joins the lines of an entry (it starts at `# User@Host:`) and runs
the Lua filter, which replaces the record. Each New Relic log has:

| Attribute | Holds |
|---|---|
| `logtype` | always `mariadb-slow-query`; filter on this |
| `site`, `server` | the `<site>` argument and the `<server>` label (`primary`, `replica-1`, ...) |
| `hostname` | the host's `NRIA_DISPLAY_NAME`, as the agent reports it |
| `query_time`, `lock_time` | seconds, numbers |
| `rows_sent`, `rows_examined` | numbers |
| `user`, `schema` | the MariaDB account and default schema (`schema` is empty when none) |
| `digest` | 16 hex characters grouping one statement shape |
| `statement`, `message` | the normalised statement, at most 500 characters |

The log's timestamp is the entry's `SET timestamp`. The raw entry is not forwarded. Normalisation
follows VelaAir's `normalise_sql_for_digest`: every string, number, hex or binary literal becomes `?`,
`IN (...)` lists collapse to `IN (?)`, whitespace collapses, and it also drops comments, handles
backslash escapes and collapses repeated `VALUES` tuples, so a person's name or email in an `INSERT`
never leaves the host. The `explain` lines, `use db;` and `SET timestamp` are dropped. The tests run the
real filter under LuaJIT against a MariaDB 11.8 log (`tests/test_slowlog_forwarder.bats`).

**Rotation.** `copytruncate` at 100 MB (`maxsize`) or daily, keeping 3 compressed copies. Not
`FLUSH SLOW LOGS`: that needs the `RELOAD` privilege, which only the MariaDB root account has and no
credential for it is on the host. MariaDB opens the log in append mode, so it writes on at the new end
of the truncated file. The logrotate timer is daily, so the log is capped at 100 MB plus a day of growth.
The rotated copies keep the raw statements; only the forwarded copy is normalised.

The same stanza rotates the MariaDB error log, `<datadir>/*.err` (`mariadbd.err` on a primary,
`mariadbd-replica.err` on a replica), which grows without bound otherwise and had reached 94 MB on
a UAT host. It is rotated the same way and kept the same. The error log is added only when the data
directory is discovered. With an explicit `<host_slowlog_path>` the script cannot know where the
error log is, and `*.err` beside the slow log could match files in a shared directory such as
`/var/log` that are not MariaDB's, so only the slow log is rotated; list the error log in a
logrotate file of your own in that case. The server audit log rotates itself
(`server_audit_file_rotate_size`) and is left alone.

**NRQL** (the dashboard widgets and the alert are created in New Relic, not by this repository):

```sql
-- Top slow query shapes by total time
SELECT sum(query_time) AS 'total s', count(*) AS 'runs', average(query_time) AS 'avg s',
       max(query_time) AS 'max s', latest(statement) AS 'statement'
FROM Log WHERE logtype = 'mariadb-slow-query' AND site = 'mysite'
FACET digest LIMIT 20 SINCE 1 day ago

-- Slow queries per minute
SELECT count(*) FROM Log WHERE logtype = 'mariadb-slow-query' AND site = 'mysite'
TIMESERIES 1 minute SINCE 3 hours ago

-- Alert condition (static threshold, sum of count over a 5 minute window)
SELECT count(*) FROM Log WHERE logtype = 'mariadb-slow-query' AND site = 'mysite'
```

Alert thresholds to start from at `long_query_time = 0.5`: warning above 20 and critical above 60
slow queries in 5 minutes, for 10 minutes. Re-tune after a week of baseline. Add `FACET server` to the alert query to alert per server.

### Verify

```bash
systemctl status observability-agent
docker ps --filter name=newrelic-infra
docker logs newrelic-infra
```

The host should appear in the New Relic UI under the **EU region** within ~2
minutes. Filter by custom attribute `managed_by = dockerHosting` to find it.

### Rotate the licence key

Write the new key to the key file (first line, mode 600) and re-run setup:

```bash
sudo ./setup.sh --observability=newrelic --observability-key-file=/root/nr.key --force=observability
```

### Install (OpenTelemetry Collector)

```bash
sudo ./setup.sh \
  --observability=opentelemetry \
  --observability-key-file=/root/otlp.key \
  --observability-endpoint=https://otlp-gateway-prod-eu-west-2.grafana.net/otlp
```

The operator supplies two values:

- `--observability-key-file=` holds (first line) the **value of the
  `Authorization` header** the
  collector will send on every OTLP/HTTPS request (e.g. `Bearer <token>` for
  Grafana Cloud, `Basic <base64>` for Honeycomb classic, `api-key <token>` for
  some self-hosted gateways). Stored in `/etc/observability/opentelemetry.env`
  as `OTLP_AUTH_HEADER` (mode 600).
- `--observability-endpoint=` is the **full HTTPS URL** of the OTLP back-end.
  Stored as `OTLP_ENDPOINT` in the same env file. `http://` is rejected — the
  egress allowlist is 443/tcp only.

The installer:

1. Validates both values (format only — runtime auth is verified by the
   back-end on first request).
2. Writes `/etc/observability/opentelemetry.env`.
3. Writes `/opt/observability/opentelemetry/docker-compose.yml` from the
   pinned `otel/opentelemetry-collector-contrib` image.
4. Writes `/opt/observability/opentelemetry/config.yaml` — the collector's
   pipeline definition. **This file is the customisation surface** for
   operators who want non-default receivers / processors / exporters;
   re-running setup without `--force=observability` will preserve operator
   edits.
5. Derives the FQDN from the endpoint URL, writes it to
   `/etc/observability/opentelemetry.egress`, and runs the egress allowlist
   refresh against that file.
6. Installs the generic systemd unit and starts the collector.

Default pipeline collects:

- Host metrics via the `hostmetrics` receiver (cpu, memory, disk, filesystem,
  network, load, paging, process inventory) — `/` is mounted at `/hostfs`
  inside the container.
- Per-container metrics via the `docker_stats` receiver (CPU, memory, network
  RX/TX, block I/O) — the Docker socket is mounted read-only.
- Resource attributes `service.instance.id = <hostname>` and
  `managed_by = dockerHosting` (mirrors the NR custom-attribute semantics so
  the same filter works across providers).

The collector's `health_check` extension is bound to `127.0.0.1:13133` only:

```bash
curl -fsS http://127.0.0.1:13133/
```

Rotate the token / change the endpoint by re-running with the new value(s):

```bash
sudo ./setup.sh --observability=opentelemetry \
  --observability-key-file=/root/otlp.key \
  --observability-endpoint=https://otlp.new.example.com \
  --force=observability
```

### Host security events (any OTLP endpoint)

Sends SSH logins and failures, sudo commands, fail2ban bans and a few auditd events to any
OpenTelemetry (OTLP) endpoint, each reduced to the fields an investigation needs. **Off by
default.** It runs beside the observability agent, whichever provider that is, or with none.

```bash
sudo install -m 600 -o root -g root /dev/null /root/security-events.key
sudo sh -c 'cat > /root/security-events.key'   # one line, "Header-Name: value", then Ctrl-D
```

```bash
# /etc/dockerhosting.env, given to setup.sh as --config=
DH_SECURITY_EVENTS_ENDPOINT=https://otlp.example.com
DH_SECURITY_EVENTS_KEY_FILE=/root/security-events.key
# DH_SECURITY_EVENTS_PROTOCOL=grpc    # default http
```

The key file's line is the header the endpoint wants, such as `Authorization: Bearer xxx` or
`api-key: xxx`. The endpoint is the base URL: `/v1/logs` is added to it for HTTP. One of the two
keys without the other stops `setup.sh` before any step runs. To switch it on without the rest of
setup, run `scripts/setup-security-events.sh --endpoint=<url> --key-file=<file> [--protocol=grpc]`.
Both are safe to re-run; the container is recreated only when something changed.

**What is sent.** `event.name` is also the log's body, and every event has `host.name`:

| `event.name` | Other fields |
|---|---|
| `ssh.login` | `auth.method`, `user.name`, `client.address`, `ssh.key_fingerprint` |
| `ssh.session` | `session.type` (`shell`, `command`, `forced-command`, `subsystem`), `user.name`, `client.address`. Needs `LogLevel VERBOSE`, which `harden-ssh.sh` sets |
| `ssh.login_failed` | `event.reason` (`unknown_account`, `rejected`, `left_before_login`), `client.address`, and `user.name` when the account exists |
| `sudo.command` | `user.name`, `user.target.name`, `process.executable.path`, `event.outcome` |
| `fail2ban.ban` | `fail2ban.jail`, `client.address` |
| `audit.<rule or type>` | `event.outcome`, `user.name`, `user.target.name`, `process.executable.path`, `audit.id` (look it up on the host with `ausearch -a`) |
| `security_events.heartbeat` | `events.dropped`; every 5 minutes. Alert when it stops: no event is not the same as no problem |

The audit events are those of `setup-audit.sh`'s rules `identity`, `sshd_config`, `pam_config`,
`user_management`, `group_management`, `kernel_modules`, `bootloader` and `systemd`, changes to the
sudo rules (`audit.sudoers`), and accounts added, removed or changed, audit rules changed, and the
audit service stopping.

**What is never sent.** A source line. The filter
([`security-events.lua`](templates/observability/security-events.lua)) builds each event from the
fields above and drops everything else: command arguments, a name typed for an account that does not
exist (people type passwords there), and any line it does not recognise. A line that only claims to
come from sshd or sudo is dropped too, because journald records which program wrote it. Account names
and client addresses are sent: check that your endpoint may hold them.

**Limits.** At most 100 events of one name per 5 minutes, so a flood of failed logins can neither run
up a bill nor hide a successful login; the next heartbeat reports how many were dropped. Undelivered
events wait on disk, at most 20 MB, and read positions survive a restart. The first start begins at
the end of each log, so no history is sent.

**The container** is `fluent/fluent-bit` (pinned), `security-events`: not root, no capability, no
Docker socket, a read-only root filesystem, `/var/log` read-only, 64 MB of memory at most. It verifies
the endpoint's certificate and host name. The header is in `/etc/observability/security-events.env`
(root, mode 600) and in no other file or argument. The endpoint joins the egress allowlist below,
which opens 443/tcp; for another port on a public address also set
`DH_FIREWALL_EXTRA_EGRESS=tcp:<ip>:<port>`.

It is separate from the `opentelemetry` provider because a host has one provider, so using that one
would replace New Relic's agent; because it needs the Docker socket and the whole filesystem; and
because its image has no `journalctl`, which the collector's journald receiver runs. It sends no
metric, container log or slow query, so it duplicates nothing a provider sends.

**Turn it off:** remove the keys from the config file, then

```bash
sudo docker compose -f /opt/observability/security-events/docker-compose.yml down
sudo sh -c 'rm -r /opt/observability/security-events /etc/observability/security-events.*'
```

### Egress allowlist (ipset + refresh timer)

ufw is the host's egress firewall; ufw has no native FQDN support. Approach:

- `scripts/configure-observability-egress.sh` creates ipset `obs_egress_ips`,
  resolves the provider's FQDN list (e.g. `templates/observability/newrelic.egress`)
  via the system resolver (no DNS-layer change — systemd-resolved is untouched),
  and adds the IPs to the set.
- A ufw `before.rules` line `-m set --match-set obs_egress_ips dst --dport 443
  -j ACCEPT` allows outbound HTTPS to those IPs only.
- `observability-egress-ipset.service` creates the (empty) set at boot, ordered
  `Before=ufw.service`. Without it ufw rejects the whole of `before.rules` on
  boot — the referenced set does not exist yet — and the host drops every reply
  packet, SSH included.
- A systemd timer `observability-egress-refresh.timer` re-resolves the FQDNs on
  boot and daily (+ jitter) to track provider IP rotations.

Provider FQDNs for New Relic EU1 (shipped statically in
`templates/observability/newrelic.egress`):

- `infra-api.eu.newrelic.com`
- `metric-api.eu.newrelic.com`
- `log-api.eu.newrelic.com`
- `identity-api.eu.newrelic.com`

US endpoints are **not** allowlisted — outbound traffic to `*.us.newrelic.com`
will be dropped by ufw default-deny-out.

#### Egress allowlist (OpenTelemetry)

Unlike New Relic, the OTLP back-end host varies per operator, so the FQDN
list cannot be shipped statically. At install time the installer parses the
host part out of `--observability-endpoint=<url>` and writes it to
`/etc/observability/opentelemetry.egress` (one FQDN, the OTLP gateway). Both
`configure-observability-egress.sh` and the daily refresh service prefer
`/etc/observability/<provider>.egress` over the shipped template, so the
dynamic FQDN flows through the same ipset + ufw + refresh-timer machinery as
the static lists. Changing endpoints (re-run with a new
`--observability-endpoint=` + `--force=observability`) rewrites the runtime
file and refreshes the ipset.

**Known limitation:** if a provider rotates IPs faster than the daily refresh
window, brief connectivity gaps are possible until the next refresh. Force a
refresh with `sudo systemctl start observability-egress-refresh.service`.

### Non-coexistence rule

**Sites MUST NOT run their own `newrelic-infra`, `otel-collector`, or
equivalent container.** Exactly one observability provider per host. (The host security events
container above is not a provider: it sends security events only.)

Two agents on one host:
- Double-count host CPU/memory/disk/network metrics.
- Produce duplicate per-container reports.
- Conflict on custom attributes (the second-registered agent overwrites the
  first in NR's host inventory).

See [VelaAir feature-469](https://github.com/DigitalisCloudServices/VelaAir/blob/main/docs/workstream/improvements/workInProgress/feature-469-newrelic-infra-agent-compose-pattern.md)
for the site-side companion documentation.

### Site label vocabulary

Sites should label their containers so operators can filter them in the
provider UI. VelaAir uses the following keys — other sites on this host are
encouraged to adopt the same scheme:

| Label key                  | Vocabulary                                       | Notes                          |
|----------------------------|--------------------------------------------------|--------------------------------|
| `com.velaair.environment`  | `prod`, `staging`, `dev`                         | Lifecycle stage                |
| `com.velaair.tier`         | `frontend`, `backend`, `infra`                   | Architectural tier             |
| `com.velaair.role`         | `web`, `api`, `worker`, `proxy`, `db`            | Functional role                |
| `com.velaair.team`         | `platform`, `web`, `data`, …                     | Ownership                      |
| `com.velaair.profile`      | `default`, `lean`, `debug`                       | Deployment profile             |
| `com.velaair.slot`         | `blue`, `green`                                  | Only on blue/green workloads   |
| `com.velaair.replica`      | `1`, `2`, …                                      | Only on multi-replica services |

In the New Relic UI, navigate to **Infrastructure → Third-party services →
Docker** and filter on any of the above. See VelaAir F469 §2.2 for the
authoritative vocabulary tables.

### Adding another provider

To add a new observability provider (e.g. Datadog, Grafana Agent):

1. Drop `templates/observability/<provider>.compose.template` — Compose file
   for the agent. Use `network_mode: host`, `pid: host`, `/:/host:ro` (or
   `/:/hostfs:ro,rslave` per provider convention) if you need host-kernel
   metrics; mount `/var/run/docker.sock:/var/run/docker.sock:ro` for
   container visibility. Pin the image tag (no `:latest`).
2. Drop `templates/observability/<provider>.egress` — one FQDN per line; these
   become the host's egress allowlist for that provider. If the back-end host
   is operator-supplied rather than fixed, leave this file as a comment-only
   placeholder and have the installer write the runtime list to
   `/etc/observability/<provider>.egress` (the egress script + refresh
   service prefer the runtime file over the shipped template). See the
   OpenTelemetry provider for an example of the dynamic pattern.
3. Drop `templates/observability/<provider>.validate.sh` — exits 0 if the
   supplied values are well-formed, non-zero otherwise. The key arrives on
   **stdin** (read it with `IFS= read -r -d '' key || true`), never as an
   argument, so `ps` cannot show it; the endpoint is `$1`, and providers that
   only use the key ignore it. Don't pass the key to any other command's
   argv either (no `curl -H "...$KEY"`, `sed s/x/$KEY/`, `docker run -e
   KEY=value`): write it with `printf` (a bash built-in) into a mode-600 file.
4. Add `<provider>` to `SUPPORTED_PROVIDERS` in
   [`scripts/install-observability.sh`](scripts/install-observability.sh) and
   add a `case` arm in `render_env_content` describing the env vars to write
   into `/etc/observability/<provider>.env`. Add the container name to the
   `verify_running` case statement.
5. If the provider needs additional config files (beyond the compose file),
   add a `case` arm in `write_provider_extras` and ship the template
   alongside the others; the installer preserves operator edits to the
   deployed copy unless `--force=observability` is set.

The generic systemd unit, env-file layout, ipset egress mechanism,
previous-provider teardown, and non-coexistence rule apply unchanged.

## Development

### Prerequisites

**Required:**
```bash
# macOS
brew install shellcheck bats-core yamllint

# Debian/Ubuntu
sudo apt-get install shellcheck bats yamllint
```

**Optional (for code quality checks):**
```bash
# macOS
brew install shfmt shellharden

# Universal (Python/Rust)
pip install bashate
cargo install shellharden  # if Rust installed

# Coverage (optional)
brew install kcov  # macOS
apt-get install kcov  # Debian
```

### Running tests

```bash
# Full test suite (lint + syntax + bats + quality checks)
make test

# Comprehensive suite including optional quality tools
make test-all

# Fast CI subset (no optional dependencies)
make ci

# Individual test categories
make lint              # shellcheck on all scripts
make test-syntax       # bash -n syntax check
make test-args         # argument validation
make test-traefik      # Traefik script tests
make test-lib          # lib/ script tests
make test-migrate-fstab # fstab UUID migration tests
make test-security     # Security anti-patterns (shellharden)
make test-complexity   # Function length & nesting depth
make test-unused       # Detect unused functions
make test-docs         # Documentation coverage
make test-permissions  # Verify executable permissions

# Utilities
make format           # Auto-format all scripts
make coverage         # Generate coverage report
make check-deps       # Verify all tools installed
```

**BATS Test Suites:**

| Test file | What it covers |
|-----------|---------------|
| `tests/test_syntax.bats` | `bash -n` parse check for all scripts |
| `tests/test_arg_validation.bats` | Scripts exit non-zero + print usage when required args missing |
| `tests/traefik/test_add_site.bats` | Validation, config generation, site naming, SSL cert logic |
| `tests/traefik/test_remove_site.bats` | Removal, site listing, domain-to-name conversion |
| `tests/traefik/test_install_traefik.bats` | nginx detection, migration, config writing, Cloudflare trustedIPs rendering, deploy-drift reinstall |
| `tests/traefik/test_sync_backend_ca.bats`, `test_remove_retry.bats`, `test_update_port.bats` | Backend CA, retry middleware and port helpers |
| `tests/lib/test_decrypt.bats` | Artifact decryption and signature verification |
| `tests/lib/test_env_file.bats` | `.env` writes: values are data, mode and owner kept |
| `tests/lib/test_artifact_policy.bats` | Channel validation, host policy file, `target_dir` confinement |
| `tests/test_channel_trust.bats` | Whole updates and first installs with hostile channels: unsigned, local, traversal, injection, substitution, rollback (run by `make test-lib`) |
| `tests/lib/test_gcs.bats` | GCS OAuth2 and download helpers |
| `tests/test_compose_overlays.bats` | `lib/update-site.sh` compose overlay selection (run by `make test-lib` with `tests/lib/`) |
| `tests/test_blue_green.bats` | `lib/update-site.sh` blue/green mode: labelled services never recreated in place, switch-over call, dry-run, failure (run by `make test-lib`) |
| `tests/test_lifecycle_hooks.bats` | Lifecycle hook parsing and execution |
| `tests/test_migrate_fstab_to_uuid.bats` | fstab UUID migration: safety checks, swapped-disk boot, layout kept, backup, `findmnt --verify`, dry run (`make test-migrate-fstab`) |
| `tests/test_pam_policy.bats` | PAM password policy configuration |
| `tests/test_yaml.bats` | YAML syntax validation for templates |
| `tests/security/*.bats` | Security hardening scripts |
| other `tests/test_*.bats` | Infrastructure and deployment scripts |

**Total:** 973 test cases at `26b04e8`. Count them with `grep -rh '^@test' tests | wc -l`. For coverage, run `make coverage`.

**Code Quality Checks:**

| Check | Tool | What it enforces |
|-------|------|------------------|
| Formatting | `shfmt` | Consistent indentation (4 spaces), case indentation, space redirects |
| Style | `bashate` | PEP8-style bash conventions, line length, naming |
| Security | `shellharden` | Proper quoting, safe variable expansion, common pitfalls |
| Complexity | Custom | Functions ≤30 lines, max nesting depth 3 |
| Dead code | Custom | Detects unused functions |
| Documentation | Custom | Functions >10 lines must have comments |
| Permissions | Custom | All `.sh` files must be executable |

Run `make install-hooks` once per clone to turn on the pre-commit and pre-push checks (see [Activate the tracked git hooks](#activate-the-tracked-git-hooks-one-time-per-clone)).

### Adding tests for new scripts

1. Create `tests/<category>/test_<script>.bats`
2. `load '../helpers/common'` at the top
3. Call `setup_mocks` and `setup_traefik_dirs` (if needed) in `setup()`
4. Use `create_mock` / `create_call_log_mock` to stub system commands
5. Use env vars (`TRAEFIK_DYNAMIC_DIR`, etc.) to redirect paths away from `/etc/`

### Linting

shellcheck runs on every PR via GitHub Actions. Configuration is in [.shellcheckrc](.shellcheckrc).

To suppress a specific warning inline:
```bash
# shellcheck disable=SC2086
some_command $unquoted_intentionally
```

## Contributing

When adding new features:
1. Update this README
2. Write tests in `tests/` for any new scripts
3. Run `make test` before pushing
4. Keep functions ≤30 lines; max nesting depth 3
5. Add env-var overrides for any paths that tests need to redirect (see existing Traefik scripts as a pattern)

### Activate the tracked git hooks (one-time, per clone)

```sh
make install-hooks
```

This points `core.hooksPath` at the tracked `.githooks/` directory:

- **pre-commit** — runs `shellcheck`, syntax, and (if installed) `shfmt`/`bashate` on staged `.sh` files only. Fast.
- **pre-push** — runs `shellcheck`, the fast bats subsets (`test_syntax`, `test_arg_validation`, `test_yaml`), and `yamllint`. ~7s.

The full bats suite (~8 min) runs blocking in CI on every PR, so pre-push only catches the cheap-to-detect mistakes. Run the full suite locally with `make test` or `PRE_PUSH_FULL=1 git push` when you want extra confidence before pushing.

Skip hooks for emergencies with `--no-verify`; CI will still gate the merge.

Remove with `make uninstall-hooks`.

## License

[Your License Here]
