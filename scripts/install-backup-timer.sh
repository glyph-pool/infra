#!/usr/bin/env bash
set -euo pipefail
cat > /etc/systemd/system/glyph-pool-backup.service <<'UNIT'
[Unit]
Description=Glyph Pool Postgres backup
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=glyphpool
Group=glyphpool
Environment=GLYPH_POOL_ENV_FILE=/opt/glyph-pool/.env
ExecStart=/opt/glyph-pool/app/scripts/backup.sh
UMask=0077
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
systemctl daemon-reload
systemctl enable --now glyph-pool-backup.timer
systemctl list-timers glyph-pool-backup.timer --no-pager
