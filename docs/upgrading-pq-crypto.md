# Upgrading a host: TLS 1.3, post-quantum key exchange, RSA deprecation

This guide takes a host installed by an earlier version of dockerHosting up to the crypto policy introduced in December 2026:

- Traefik serves **TLS 1.3 only** and prefers the hybrid post-quantum key exchange **X25519MLKEM768**.
- Traefik **verifies each site's backend certificate** against the site's own CA wherever one exists, instead of `insecureSkipVerify`.
- SSH prefers **post-quantum hybrid key exchange** (ML-KEM / sntrup761) and **Ed25519** host keys. RSA user keys still work but are reported.
- Artifact bundles can be signed with **ML-DSA-87 + ECDSA P-384**. RSA signatures still verify, with a warning.
- Site certificates are **ECDSA P-256**. AIDE uses **SHA-512**. The Traefik dashboard password is stored as **bcrypt**.

Most of this is applied automatically by a normal re-run. The steps the scripts cannot do for you are marked **Manual**.

## Before you start

- Debian 13 (Trixie) is required for ML-DSA-87 signatures and ML-KEM SSH key exchange (OpenSSL 3.5, OpenSSH 10). On Debian 12 the scripts drop the algorithms the host cannot use, and everything else still applies.
- Check which clients reach Traefik directly. Anything that cannot speak TLS 1.3 is refused after the upgrade. Behind Cloudflare this is only Cloudflare itself, which supports TLS 1.3.
- Make sure you have a second SSH session open while `harden-ssh.sh` runs.

## 1. Re-run setup

```bash
cd /opt/dockerHosting
sudo ./setup.sh            # DH_REPO_UPDATE=yes (the default) pulls the new version first
```

Or with your saved config: `sudo ./setup.sh --config=/etc/dockerhosting.env --non-interactive`.

No `--force` is needed. A plain re-run does the following in place:

| Component | What happens | Safety net |
|---|---|---|
| Traefik TLS policy | `dynamic/tls.yml` is rewritten: TLS 1.3 minimum, ML-KEM curve preferences. No container restart. | Each site is checked with a real TLS 1.3 handshake. If the check fails the previous policy (`/etc/traefik/tls.yml.previous`) is put back. |
| Traefik backends | For every site under `/opt/apps`, `sync-traefik-backend-ca.sh` looks for the site's CA and switches its transport from `insecureSkipVerify` to `rootCAs`. | The CA is applied only after a live handshake proves the backend certificate verifies against it. Otherwise the site keeps its current settings. |
| Traefik dashboard | An apr1 (MD5) password hash is re-hashed with bcrypt. The password does not change. | — |
| SSH | `sshd_config.d/10-dockerhosting-crypto.conf` is written (ML-KEM / sntrup761 / curve25519 key exchange, Ed25519 first). An Ed25519 host key is generated if missing. Old crypto lines are removed from `99-hardening.conf`. Users with RSA or DSA `authorized_keys` are listed. | `sshd -t` must pass before sshd is reloaded. If it fails, the change is reverted. |
| AIDE | `aide.conf` moves from MD5 + SHA-256 to SHA-512 and the database is re-initialised. | `aide --config-check` |

Then check the result:

```bash
sudo ./setup.sh --report      # §8 shows the TLS policy and how many backends are verified
```

## 2. Sites without a CA (Manual, per site)

The report lists sites whose backend is still unverified. For each one, give the sync script the CA, then re-run it:

```bash
# one of:
sudo /opt/dockerHosting/scripts/sync-traefik-backend-ca.sh <site> --ca-file /path/to/ca.crt
echo 'TRAEFIK_BACKEND_CA=volume:<project>_tls_certs/ca/ca.crt' | sudo tee -a /opt/apps/<site>/.env
```

The CA is found automatically when the site keeps it in the Docker volume `<project>_tls_certs` at `ca/ca.crt`. Deploys and updates (`deploy-site.sh`, `lib/update-site.sh`) re-run the sync, so a rotated CA is picked up on the next deploy.

**CA rotation:** install a bundle of the old and new CA first, reissue the backend certificates, then install the new CA alone. Re-run `sync-traefik-backend-ca.sh <site>` after each CA change. For VelaAir this happens after step 1 and after step 3 of its rotation (see VelaAir `docs/operations/internal-ca-rotation.md`).

## 3. Site certificates (Manual, per site)

Self-signed certificates: re-run `setup-ssl.sh`. An existing RSA certificate is replaced with ECDSA P-256 automatically.

```bash
sudo DH_NONINTERACTIVE=1 /opt/dockerHosting/scripts/setup-ssl.sh <site> <hostname>
```

Let's Encrypt certificates issued by Traefik's ACME resolver: set `keyType: EC256` on the resolver. Certificates issued by certbot: re-run `setup-ssl.sh <site> <hostname> --letsencrypt`. This asks certbot for an ECDSA key and installs a deploy hook that copies every renewal to Traefik. `certbot --standalone` needs port 80, which Traefik holds, so prefer Traefik's resolver. Converting an existing certbot RSA lineage has not been tested on a live host: try one site first.

## 4. Artifact signing keys (Manual, per host)

1. Ship a signer that writes the ECDSA P-384 and ML-DSA-87 signatures as well as the RSA one. Hosts that only have the RSA key keep working and warn.
2. On each host, append the new public keys to the existing file:

   ```bash
   cat ecdsa-p384.pub ml-dsa-87.pub | sudo tee -a /opt/apps/<site>/secrets/artifact_signing_public_key.pem
   ```

   From then on every key in the file must verify when a bundle is checked. For the state of artifact verification, see G12 in [compliance/gaps.md](compliance/gaps.md).
3. Keep signing with RSA as well until the wider ecosystem is ready: every host has the new keys, and every container image that verifies bundles itself runs a verifier that checks the new signatures (the dockerBuildfiles api and wordpress images gained one in December 2026; older images only read the first, RSA, key). Then remove the RSA key from the signer and from each host's file. Keep the RSA key first in the file until then.

Artifact format v1 (AES-256-CBC) still decrypts but warns. Rebuild as v2 (AES-256-GCM).

## 5. SSH users on RSA keys (Manual, per user)

The setup run lists every user with an RSA key. Ask each to add an Ed25519 key:

```bash
ssh-keygen -t ed25519
```

When nobody is left on RSA, set `DH_SSH_ALLOW_RSA=no` and re-run `sudo ./setup.sh --force=ssh` to stop accepting RSA keys and host keys.

## 6. Optional: strict SNI

`DH_TRAEFIK_SNI_STRICT=yes` makes Traefik refuse connections for names it has no certificate for. It is off by default because a site that relies on Traefik's generated default certificate would be refused. The installer checks every site before applying it and puts the previous policy back if one would fail.

## Rolling back

- Traefik TLS policy: `sudo cp /etc/traefik/tls.yml.previous /etc/traefik/dynamic/tls.yml`. Traefik reloads it without a restart.
- One site's backend verification: in `/etc/traefik/dynamic/<site>.yml`, replace the `rootCAs` list in `<site>-transport` with `insecureSkipVerify: true`.
- SSH: `sudo rm /etc/ssh/sshd_config.d/10-dockerhosting-crypto.conf && sudo sshd -t && sudo systemctl reload ssh`.
