#!/usr/bin/env bash
set -euo pipefail
cat > /etc/systemd/system/abysspool-backup.service <<'UNIT'
[Unit]
Description=AbyssPool Postgres backup
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=abysspool
Group=abysspool
Environment=ABYSSPOOL_ENV_FILE=/opt/abysspool/.env
ExecStart=/opt/abysspool/app/scripts/backup.sh
UMask=0077
UNIT
cat > /etc/systemd/system/abysspool-backup.timer <<'UNIT'
[Unit]
Description=Daily AbyssPool backup

[Timer]
OnCalendar=*-*-* 03:15:00 UTC
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now abysspool-backup.timer
systemctl list-timers abysspool-backup.timer --no-pager
