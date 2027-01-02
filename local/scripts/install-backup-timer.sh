#!/bin/sh
set -eu

# Install (or refresh) the daily systemd timer that backs up homelab state
# (Jellyfin, Pi-hole, Radarr, Sonarr, Seerr, qBittorrent, SABnzbd, Prowlarr, Wireguard keys, certs, local/.env).
# Called by ../provision.sh; can also be run standalone. Needs root —
# uses sudo when invoked as a non-root user.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
BACKUP_SCRIPT="$SCRIPT_DIR/backup-homelab-state.sh"

if [ ! -f "$BACKUP_SCRIPT" ]; then
  echo "ERROR: $BACKUP_SCRIPT not found." >&2
  exit 1
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  SUDO="sudo"
fi

$SUDO chmod +x "$BACKUP_SCRIPT"

$SUDO tee /etc/systemd/system/homelab-backup.service > /dev/null <<EOF
[Unit]
Description=Back up homelab state (Jellyfin, Pi-hole, Radarr, Sonarr, Seerr, qBittorrent, SABnzbd, Prowlarr, Wireguard, certs, env)
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=oneshot
# Copying Jellyfin's metadata can take a while on a slow disk.
TimeoutStartSec=2h
ExecStart=$BACKUP_SCRIPT
EOF

$SUDO tee /etc/systemd/system/homelab-backup.timer > /dev/null <<'EOF'
[Unit]
Description=Back up homelab state daily

[Timer]
# 04:30 local time — after the Sunday 04:00 compose-update window.
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=300
Persistent=true

[Install]
WantedBy=timers.target
EOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable --now homelab-backup.timer

echo "Installed homelab-backup.timer (daily at 04:30 local time)."
echo "Check the schedule with: systemctl list-timers homelab-backup.timer"
echo "Run a backup now with: sudo systemctl start homelab-backup.service"
