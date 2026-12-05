#!/usr/bin/env bash
# Install the daily backup timer and the weekly restore-verification timer.
# Run as root on the deployment host:
#
#   sudo ./scripts/install-backup-timer.sh
#
# Optional off-host configuration lives in /etc/glyph-pool/backup.env
# (root:glyphpool, mode 0640), for example:
#
#   BACKUP_OFFSITE_HOOK=/opt/glyph-pool/hooks/offsite-rclone.sh
#   BACKUP_OFFSITE_REQUIRED=1
#   BACKUP_RCLONE_REMOTE=glyph-backups:glyph-pool
#   BACKUP_KEEP_DAYS=14
#   BACKUP_KEEP_MIN=7
#
# The hook must upload the dump and its .sha256 and exit non-zero on failure.
set -euo pipefail

if [[ "$(id -u)" != "0" ]]; then
  echo "install-backup-timer: run as root" >&2
  exit 1
fi
if ! id glyphpool >/dev/null 2>&1; then
  echo "install-backup-timer: user glyphpool does not exist (run bootstrap first)" >&2
  exit 1
fi
if ! id -nG glyphpool | tr ' ' '\n' | grep -qx docker; then
  echo "install-backup-timer: WARNING glyphpool is not in the docker group; timer runs will fail" >&2
fi

install -d -m 755 -o glyphpool -g glyphpool /opt/glyph-pool/backups
install -d -m 755 -o glyphpool -g glyphpool /opt/glyph-pool/state
install -d -m 750 -o root -g glyphpool /etc/glyph-pool
if [[ ! -f /etc/glyph-pool/backup.env ]]; then
  install -m 640 -o root -g glyphpool /dev/null /etc/glyph-pool/backup.env
  cat > /etc/glyph-pool/backup.env <<'ENV'
# Optional backup settings. Uncomment and edit.
# BACKUP_OFFSITE_HOOK=/opt/glyph-pool/hooks/offsite-rclone.sh
# BACKUP_OFFSITE_REQUIRED=1
BACKUP_KEEP_DAYS=14
BACKUP_KEEP_MIN=7
BACKUP_MIN_FREE_MB=512
ENV
fi

cat > /etc/systemd/system/glyph-pool-backup.service <<'UNIT'
[Unit]
Description=Glyph Pool Postgres backup
After=docker.service
Requires=docker.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
User=glyphpool
Group=glyphpool
Environment=GLYPH_POOL_ENV_FILE=/opt/glyph-pool/.env
Environment=GLYPH_POOL_STATE_DIR=/opt/glyph-pool/state
Environment=BACKUP_DIR=/opt/glyph-pool/backups
EnvironmentFile=-/etc/glyph-pool/backup.env
ExecStart=/opt/glyph-pool/app/scripts/backup.sh
UMask=0077
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
PrivateTmp=true
NoNewPrivileges=true
TimeoutStartSec=1800
UNIT

cat > /etc/systemd/system/glyph-pool-backup.timer <<'UNIT'
[Unit]
Description=Daily Glyph Pool backup

[Timer]
OnCalendar=*-*-* 03:15:00 UTC
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
UNIT

cat > /etc/systemd/system/glyph-pool-restore-verify.service <<'UNIT'
[Unit]
Description=Weekly Glyph Pool restore verification (disposable container)
After=docker.service
Requires=docker.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
User=glyphpool
Group=glyphpool
Environment=GLYPH_POOL_ENV_FILE=/opt/glyph-pool/.env
Environment=GLYPH_POOL_STATE_DIR=/opt/glyph-pool/state
Environment=BACKUP_DIR=/opt/glyph-pool/backups
EnvironmentFile=-/etc/glyph-pool/backup.env
ExecStart=/opt/glyph-pool/app/scripts/restore-verify.sh
UMask=0077
Nice=15
PrivateTmp=true
NoNewPrivileges=true
TimeoutStartSec=3600
UNIT

cat > /etc/systemd/system/glyph-pool-restore-verify.timer <<'UNIT'
[Unit]
Description=Weekly Glyph Pool restore verification

[Timer]
OnCalendar=Sun *-*-* 04:30:00 UTC
Persistent=true
RandomizedDelaySec=600

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now glyph-pool-backup.timer
systemctl enable --now glyph-pool-restore-verify.timer
systemctl list-timers 'glyph-pool-*' --no-pager

cat <<'NOTE'

Installed:
  glyph-pool-backup.timer          daily 03:15 UTC
  glyph-pool-restore-verify.timer  Sunday 04:30 UTC

Smoke-test now (does not touch production data):
  sudo systemctl start glyph-pool-backup.service
  sudo systemctl start glyph-pool-restore-verify.service
  journalctl -u glyph-pool-backup -u glyph-pool-restore-verify -n 80 --no-pager
  cat /opt/glyph-pool/state/backup-status.json
  cat /opt/glyph-pool/state/restore-verify-status.json
NOTE
