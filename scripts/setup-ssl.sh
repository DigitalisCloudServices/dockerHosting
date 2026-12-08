#!/bin/bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#############################################
# SSL/TLS Certificate Setup
#
# Issues an ECDSA P-256 certificate for a site — self-signed by default, or
# from Let's Encrypt — and hands it to Traefik
# (/etc/traefik/certs/<site>/{fullchain,privkey}.pem).
#
# RSA is deprecated: an existing self-signed RSA certificate is replaced
# with an ECDSA one on the next run; Let's Encrypt is asked for ECDSA keys.
#
# Usage: ./setup-ssl.sh <site_name> <hostname> [--letsencrypt]
#############################################

set -euo pipefail

SITE_NAME="${1:-}"
HOSTNAME="${2:-}"
USE_LETSENCRYPT="${3:-}"

if [ -z "$SITE_NAME" ] || [ -z "$HOSTNAME" ]; then
    echo "[ERROR] Usage: $0 <site_name> <hostname> [--letsencrypt]"
    exit 1
fi

CERT_DIR="${DOCKERHOSTING_SSL_DIR:-/etc/ssl/dockerhosting}"
SITE_CERT_DIR="$CERT_DIR/$SITE_NAME"
TRAEFIK_CERTS_DIR="${TRAEFIK_CERTS_DIR:-/etc/traefik/certs}"
TRAEFIK_DYNAMIC_DIR="${TRAEFIK_DYNAMIC_DIR:-/etc/traefik/dynamic}"
LETSENCRYPT_DIR="${LETSENCRYPT_DIR:-/etc/letsencrypt}"
DEPLOY_HOOK="$LETSENCRYPT_DIR/renewal-hooks/deploy/dockerhosting-traefik.sh"

# True when certificate file $1 has an RSA key.
_is_rsa() {
    openssl x509 -in "$1" -noout -text 2> /dev/null | grep -q "Public Key Algorithm: rsaEncryption"
}

# Copies the site's certificate into Traefik's certs dir (Traefik's container
# only mounts /etc/traefik, so a symlink to /etc/ssl would not resolve) and,
# when the site config already references it, changes that file so Traefik
# reloads — Traefik does not watch certificate files themselves.
publish_to_traefik() {
    local src="$1" dest="$TRAEFIK_CERTS_DIR/$SITE_NAME" config="$TRAEFIK_DYNAMIC_DIR/$SITE_NAME.yml"
    [[ -d "$TRAEFIK_CERTS_DIR" ]] || return 0
    mkdir -p "$dest"
    cp -L "$src/fullchain.pem" "$dest/fullchain.pem.tmp" && chmod 644 "$dest/fullchain.pem.tmp"
    cp -L "$src/privkey.pem" "$dest/privkey.pem.tmp" && chmod 600 "$dest/privkey.pem.tmp"
    mv "$dest/fullchain.pem.tmp" "$dest/fullchain.pem"
    mv "$dest/privkey.pem.tmp" "$dest/privkey.pem"
    echo "[INFO] Certificate copied to Traefik: $dest"
    if [[ -f "$config" ]] && grep -q "certFile: .*/$SITE_NAME/fullchain.pem" "$config"; then
        sed -i.bak '/^# cert-updated: /d' "$config" && rm -f "$config.bak"
        echo "# cert-updated: $(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$config"
        echo "[INFO] Traefik reloads $config"
    elif [[ -f "$config" ]]; then
        echo "[INFO] Re-run add-traefik-site.sh for $SITE_NAME so its config uses this certificate"
    fi
}

# Renewal: Debian's certbot package renews from certbot.timer; a deploy hook
# copies each renewed certificate to Traefik. Removes the cron entry older
# versions added, whose post-hook reloaded nginx (no longer installed).
setup_renewal() {
    mkdir -p "$(dirname "$DEPLOY_HOOK")"
    cat > "$DEPLOY_HOOK" << EOF
#!/bin/bash
# Managed by dockerHosting setup-ssl.sh — copy a renewed certificate to Traefik.
set -euo pipefail
site="\$(basename "\$RENEWED_LINEAGE")"
dest="$TRAEFIK_CERTS_DIR/\$site"
config="$TRAEFIK_DYNAMIC_DIR/\$site.yml"
[[ -d "\$dest" ]] || exit 0
cp -L "\$RENEWED_LINEAGE/fullchain.pem" "\$dest/fullchain.pem"
cp -L "\$RENEWED_LINEAGE/privkey.pem" "\$dest/privkey.pem"
chmod 644 "\$dest/fullchain.pem"
chmod 600 "\$dest/privkey.pem"
if [[ -f "\$config" ]]; then
    sed -i.bak '/^# cert-updated: /d' "\$config" && rm -f "\$config.bak"
    echo "# cert-updated: \$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "\$config"
fi
EOF
    chmod 755 "$DEPLOY_HOOK"
    echo "[INFO] Renewal deploy hook: $DEPLOY_HOOK"

    if crontab -l 2> /dev/null | grep -q "certbot renew.*reload nginx"; then
        crontab -l 2> /dev/null | { grep -v "certbot renew.*reload nginx" || true; } | crontab -
        echo "[INFO] Removed the old certbot cron entry that reloaded nginx"
    fi
    if ! systemctl list-unit-files certbot.timer 2> /dev/null | grep -q certbot.timer &&
        ! crontab -l 2> /dev/null | grep -q "certbot renew"; then
        (
            crontab -l 2> /dev/null || true
            echo "0 3 * * * /usr/bin/certbot renew --quiet"
        ) | crontab -
        echo "[INFO] No certbot.timer — added a daily renewal cron job"
    fi
}

echo "[INFO] Setting up SSL certificates for $SITE_NAME ($HOSTNAME)..."
mkdir -p "$SITE_CERT_DIR"

if [ "$USE_LETSENCRYPT" == "--letsencrypt" ]; then
    #############################################
    # Let's Encrypt (Production) Certificate — ECDSA P-256
    #############################################
    if ! command -v certbot &> /dev/null; then
        echo "[ERROR] certbot is not installed"
        exit 1
    fi

    echo "[WARN] certbot --standalone needs port 80. If Traefik is running it holds port 80 —"
    echo "[WARN] prefer Traefik's own ACME resolver (keyType: EC256), see README 'SSL certificates'."
    REPLY=n
    if [[ "${DH_NONINTERACTIVE:-}" != 1 ]]; then
        read -p "Continue with Let's Encrypt? (y/N) " -n 1 -r
        echo
    fi
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "[INFO] Cancelled"
        exit 0
    fi

    # --key-type ecdsa also converts an existing RSA lineage of this name.
    certbot certonly --standalone \
        --non-interactive \
        --agree-tos \
        --email "admin@$HOSTNAME" \
        --domains "$HOSTNAME" \
        --cert-name "$SITE_NAME" \
        --key-type ecdsa \
        --elliptic-curve secp256r1

    ln -sf "$LETSENCRYPT_DIR/live/$SITE_NAME/fullchain.pem" "$SITE_CERT_DIR/fullchain.pem"
    ln -sf "$LETSENCRYPT_DIR/live/$SITE_NAME/privkey.pem" "$SITE_CERT_DIR/privkey.pem"
    ln -sf "$LETSENCRYPT_DIR/live/$SITE_NAME/chain.pem" "$SITE_CERT_DIR/chain.pem"
    echo "[INFO] Let's Encrypt certificate installed: $LETSENCRYPT_DIR/live/$SITE_NAME/"
    setup_renewal
else
    #############################################
    # Self-Signed Certificate (Development) — ECDSA P-256
    #############################################
    if [ -f "$SITE_CERT_DIR/fullchain.pem" ] && [ -f "$SITE_CERT_DIR/privkey.pem" ]; then
        if _is_rsa "$SITE_CERT_DIR/fullchain.pem"; then
            echo "[INFO] Existing certificate uses RSA (deprecated) — replacing it with ECDSA P-256"
        else
            echo "[WARN] Certificates already exist for $SITE_NAME"
            REPLY=n # unattended default: keep the existing certificates
            if [[ "${DH_NONINTERACTIVE:-}" != 1 ]]; then
                read -p "Regenerate certificates? (y/N) " -n 1 -r
                echo
            fi
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                echo "[INFO] Using existing certificates"
                publish_to_traefik "$SITE_CERT_DIR"
                exit 0
            fi
        fi
    fi

    echo "[INFO] Generating self-signed ECDSA P-256 certificate..."
    rm -f "$SITE_CERT_DIR/privkey.pem.new"
    (
        umask 077
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -sha256 -nodes \
            -keyout "$SITE_CERT_DIR/privkey.pem.new" \
            -out "$SITE_CERT_DIR/fullchain.pem.new" \
            -days 365 \
            -subj "/CN=$HOSTNAME" \
            -addext "subjectAltName = DNS:$HOSTNAME,DNS:*.$HOSTNAME" 2> /dev/null
    )
    mv "$SITE_CERT_DIR/privkey.pem.new" "$SITE_CERT_DIR/privkey.pem"
    mv "$SITE_CERT_DIR/fullchain.pem.new" "$SITE_CERT_DIR/fullchain.pem"
    chmod 600 "$SITE_CERT_DIR/privkey.pem"
    chmod 644 "$SITE_CERT_DIR/fullchain.pem"
    cp "$SITE_CERT_DIR/fullchain.pem" "$SITE_CERT_DIR/chain.pem"
    echo "[WARN] Self-signed certificate — browsers will warn; use Let's Encrypt for production"
fi

echo ""
echo "[INFO] Verifying certificate..."
openssl x509 -in "$SITE_CERT_DIR/fullchain.pem" -noout -subject -dates
openssl x509 -in "$SITE_CERT_DIR/fullchain.pem" -noout -text | grep -m1 "Public Key Algorithm" | sed 's/^ */[INFO] /'
chown -R root:root "$SITE_CERT_DIR" 2> /dev/null || true

publish_to_traefik "$SITE_CERT_DIR"

echo ""
echo "[INFO] Certificate files: $SITE_CERT_DIR/{fullchain,privkey,chain}.pem"
if [ "$USE_LETSENCRYPT" != "--letsencrypt" ]; then
    echo "[INFO] To use Let's Encrypt instead: sudo $0 $SITE_NAME $HOSTNAME --letsencrypt"
fi
