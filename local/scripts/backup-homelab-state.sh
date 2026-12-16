#!/usr/bin/env bash
set -euo pipefail

# Back up the homelab's small-but-precious state to a separate disk:
#   - local/.jellyfin/config   (library database, users, metadata, artwork)
#   - local/.pihole/etc-pihole (Pi-hole database and config)
#   - local/wireguard          (tunnel private keys)
#   - /etc/letsencrypt         (certs + the Cloudflare API token)
#   - local/.env               (secrets)
#
# Jellyfin's and Pi-hole's databases are SQLite, so both containers are
# stopped briefly for a consistent copy and restarted afterwards — even if
# the backup fails midway. Driven daily at 04:30 by homelab-backup.timer
# (see install-backup-timer.sh); manual runs are fine too:
#
#   sudo scripts/backup-homelab-state.sh
#
# The destination is BACKUP_DIR from local/.env (default
# /mnt/media/homelab-backups). The script refuses to back up onto the OS
# filesystem — that almost always means the backup drive isn't mounted.
# Backups are plain timestamped directories (backup-YYYYMMDD-HHMMSS/);
# the newest KEEP are kept, older ones are pruned. Everything the script
# creates is root-only: backups contain secrets. BACKUP_INFO.txt is
# written last — a backup directory without it is an incomplete/failed
# run and is safe to delete.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
LOCAL_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$LOCAL_DIR/.env"
KEEP=7
DEFAULT_BACKUP_DIR="/mnt/media/homelab-backups"

log() { printf '\n==> %s\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: backup-homelab-state.sh must run as root (try: sudo $0)" >&2
  exit 1
fi
if [ ! -f "$LOCAL_DIR/compose.yml" ]; then
  echo "ERROR: Compose file not found at $LOCAL_DIR/compose.yml." >&2
  exit 1
fi
if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: Docker CLI is not installed." >&2
  exit 1
fi

# BACKUP_DIR from local/.env; .env files created before this variable
# existed fall back to the default so they keep working unchanged.
BACKUP_DIR=""
if [ -f "$ENV_FILE" ]; then
  BACKUP_DIR="$(grep -E '^BACKUP_DIR=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
fi
BACKUP_DIR="${BACKUP_DIR:-$DEFAULT_BACKUP_DIR}"

umask 077
mkdir -p "$BACKUP_DIR"
if [ "$(stat -c %D "$BACKUP_DIR")" = "$(stat -c %D /)" ]; then
  echo "ERROR: $BACKUP_DIR is on the OS filesystem — refusing to back up there." >&2
  echo "       Is the backup drive mounted? (Check BACKUP_DIR in local/.env.)" >&2
  exit 1
fi

DEST="$BACKUP_DIR/backup-$(date +%Y%m%d-%H%M%S)"
log "Creating $DEST"
mkdir "$DEST"
echo "  Destination device: $(findmnt -no SOURCE --target "$BACKUP_DIR")"

# Stop jellyfin and pihole, copy, then start them again — on every exit
# path (failures, TERM/INT), not just success. STACK_STOPPED is set before
# the stop attempt so a half-completed stop is still undone.
STACK_STOPPED=0
restart_stack() {
  if [ "$STACK_STOPPED" -eq 1 ]; then
    log "Restarting jellyfin and pihole"
    STACK_STOPPED=0
    if ! (cd "$LOCAL_DIR" && docker compose start jellyfin pihole); then
      echo "ERROR: could not restart the stack — start it manually:" >&2
      echo "         cd $LOCAL_DIR && docker compose start jellyfin pihole" >&2
      return 1
    fi
  fi
}
trap 'restart_stack || exit 1' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log "Stopping jellyfin and pihole for a consistent snapshot"
STACK_STOPPED=1
(cd "$LOCAL_DIR" && docker compose stop jellyfin pihole)

log "Copying Jellyfin config (database, users, metadata)"
if [ -d "$LOCAL_DIR/.jellyfin/config" ]; then
  cp -a "$LOCAL_DIR/.jellyfin/config" "$DEST/jellyfin-config"
  # Volatile or regenerable: logs and transcoding temporaries.
  rm -rf "$DEST/jellyfin-config/log" "$DEST/jellyfin-config/transcodes"
else
  echo "  local/.jellyfin/config not found, skipping."
fi

log "Copying Pi-hole data"
if [ -d "$LOCAL_DIR/.pihole/etc-pihole" ]; then
  cp -a "$LOCAL_DIR/.pihole/etc-pihole" "$DEST/pihole-etc-pihole"
else
  echo "  local/.pihole/etc-pihole not found, skipping."
fi

log "Copying Wireguard config (private keys)"
if [ -d "$LOCAL_DIR/wireguard" ]; then
  cp -a "$LOCAL_DIR/wireguard" "$DEST/wireguard"
else
  echo "  local/wireguard not found, skipping."
fi

log "Copying Let's Encrypt state (certs + Cloudflare token)"
if [ -d /etc/letsencrypt ]; then
  cp -a /etc/letsencrypt "$DEST/letsencrypt"
else
  echo "  /etc/letsencrypt not found, skipping (no certs issued yet?)."
fi

log "Copying local/.env"
if [ -f "$ENV_FILE" ]; then
  cp -a "$ENV_FILE" "$DEST/env"
else
  echo "  local/.env not found, skipping."
fi

log "Writing BACKUP_INFO.txt"
cat > "$DEST/BACKUP_INFO.txt" <<EOF
homelab state backup
Created:   $(date -Is)
Host:      $(hostname)
Repo:      $LOCAL_DIR
Services stopped during backup: jellyfin, pihole

Contents -> original location:
  jellyfin-config/    $LOCAL_DIR/.jellyfin/config  (log/ and transcodes/ excluded)
  pihole-etc-pihole/  $LOCAL_DIR/.pihole/etc-pihole
  wireguard/          $LOCAL_DIR/wireguard        (private keys)
  letsencrypt/        /etc/letsencrypt            (cloudflare.ini: secret)
  env                 $ENV_FILE                   (secrets)

Restore: see the "Backups" section of the repo readme.
EOF

restart_stack

log "Pruning old backups (keeping $KEEP)"
shopt -s nullglob
backups=("$BACKUP_DIR"/backup-*)
if [ "${#backups[@]}" -gt "$KEEP" ]; then
  prune_count=$(( ${#backups[@]} - KEEP ))
  echo "  Removing $prune_count old backup(s)."
  rm -rf "${backups[@]:0:prune_count}"
else
  echo "  Nothing to prune."
fi

log "Backup complete: $DEST ($(du -sh "$DEST" | cut -f1))"
