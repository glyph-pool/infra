#!/usr/bin/env bash
set -euo pipefail

# Run as root on a fresh Ubuntu 24.04 host. This is idempotent for the user,
# firewall, Docker install and app checkout; it never overwrites an existing .env.
APP_USER="${APP_USER:-glyphpool}"
APP_DIR="${APP_DIR:-/opt/glyph-pool/app}"
ENV_FILE="${ENV_FILE:-/opt/glyph-pool/.env}"
REPO="${REPO:-https://github.com/glyph-pool/infra.git}"
DEPLOY_PUBKEY="${DEPLOY_PUBKEY:?DEPLOY_PUBKEY is required}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y ca-certificates curl gnupg lsb-release ufw jq rsync git sreference-Bte3 openssl

if ! command -v docker >/dev/null 2>&1; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker

if ! id "$APP_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "$APP_USER"
fi
install -d -m 700 -o "$APP_USER" -g "$APP_USER" "/home/$APP_USER/.ssh"
printf '%s\n' "$DEPLOY_PUBKEY" > "/home/$APP_USER/.ssh/authorized_keys"
chown "$APP_USER:$APP_USER" "/home/$APP_USER/.ssh/authorized_keys"
chmod 600 "/home/$APP_USER/.ssh/authorized_keys"
usermod -aG docker "$APP_USER"

install -d -m 755 -o "$APP_USER" -g "$APP_USER" /opt/glyph-pool /opt/glyph-pool/backups
install -d -m 755 -o "$APP_USER" -g "$APP_USER" /opt/glyph-pool/state
install -d -m 700 -o "$APP_USER" -g "$APP_USER" /opt/glyph-pool/secrets

if [[ ! -f "$ENV_FILE" ]]; then
  umask 077
  cat > "$ENV_FILE" <<ENV
POSTGRES_PASSWORD=$(openssl rand -hex 24)
REDIS_PASSWORD=$(openssl rand -hex 24)
ADMIN_TOKEN=$(openssl rand -hex 32)
PLATFORM_TAG=latest
WEB_TAG=latest
PUBLIC_ORIGIN=https://pool.glyphq.org
GLYPH_BASE_URL=https://api.glyphq.org
PROVIDER_BASE_URL=
PROVIDER_TOKEN=
RUST_LOG=info
INDEXER_INTERVAL_SECS=30
INDEXER_STALENESS_SECS=180
ALLOW_DEMO_LEASES=false
SCHEDULER_URL=http://scheduler:8080
VERIFIER_URL=http://verifier:8080
SCHEDULER_TOKEN=$(openssl rand -hex 32)
CLOUDFLARE_TUNNEL_TOKEN=${CLOUDFLARE_TUNNEL_TOKEN:-}
ENV
  chown "$APP_USER:$APP_USER" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
fi

if [[ ! -d "$APP_DIR/.git" ]]; then
  sudo -u "$APP_USER" git clone "$REPO" "$APP_DIR"
fi
ln -sfn "$ENV_FILE" "$APP_DIR/.env"
chown -h "$APP_USER:$APP_USER" "$APP_DIR/.env"

install -d -m 755 /etc/docker
cat > /etc/docker/daemon.json <<'JSON'
{"log-driver":"json-file","log-opts":{"max-size":"20m","max-file":"3"}}
JSON
systemctl restart docker

ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 22/tcp comment 'ssh' >/dev/null
ufw --force enable >/dev/null
ufw status verbose

cat > /etc/ssh/sshd_config.d/99-glyph-pool.conf <<'SSH'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
SSH
sshd -t
systemctl reload ssh

timedatectl set-timezone UTC || true
echo "BOOTSTRAP_OK user=$APP_USER app=$APP_DIR env=$ENV_FILE"
