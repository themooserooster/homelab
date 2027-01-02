#!/usr/bin/env bash
set -euo pipefail

# Provision an Ubuntu LTS host for the home node:
#   - local/.env from .env.example (prompts for each value on first run)
#   - Docker Engine + compose plugin
#   - Host directories the compose stack bind-mounts
#   - Unattended cert renewal via a systemd timer
#     (see scripts/install-cert-renew-timer.sh)
#   - Daily state backups via a systemd timer
#     (see scripts/install-backup-timer.sh)
#   - Initial TLS cert issuance (see scripts/issue-initial-cert.sh)
#   - Starts the Compose stack
#   - SSH public-key bootstrap and key-only auth, LAN-scoped firewall
#     access, and automatic OS/container updates
#   - systemd-resolved stub disabled (frees :53 for the host-networked
#     Pi-hole) and DHCP (udp/67) allowed through the firewall
#   - Static networking via /etc/netplan/99-homelab.yaml (the host cannot
#     lease from Pi-hole's DHCP; applied after all interactive steps)
#
# Run as root (from the local/ directory):
#   sudo ./provision.sh
#
# The repo is expected at /opt/homelab (see readme "Provisioning the home
# node"); the systemd timer runs the renewal script from wherever this
# checkout lives, so other locations work too.
#
# Idempotent: safe to re-run; SSH, firewall, and update policies are enforced.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
LOCAL_DIR="$SCRIPT_DIR"
ENV_FILE="$LOCAL_DIR/.env"

log() { printf '\n==> %s\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: provision.sh must run as root (try: sudo $0)" >&2
  exit 1
fi

# $USER is "root" under sudo; these refer to the invoking user.
INVOKING_USER="${SUDO_USER:-$USER}"

# ------------------------------------------------------------- local/.env --
# First run: create .env from .env.example, prompting for each value.
if [ ! -f "$ENV_FILE" ]; then
  [ -f "$LOCAL_DIR/.env.example" ] ||
    { echo "ERROR: $LOCAL_DIR/.env.example not found." >&2; exit 1; }

  log "Creating $ENV_FILE from .env.example"
  echo "Press Enter to accept the [default]."

  while :; do
    read -r -p "Base domain, e.g. home.example.com: " DOMAIN \
      || { echo; echo "ERROR: input closed." >&2; exit 1; }
    [ -n "$DOMAIN" ] && break
    echo "  DOMAIN is required (nginx server names and cert paths use it)."
  done

  read -r -p "Home node's static IP on the LAN [192.168.1.166]: " HOMELAB_IP || HOMELAB_IP=""
  HOMELAB_IP="${HOMELAB_IP:-192.168.1.166}"

  read -r -p "Jellyfin media directory on the host [/mnt/jellyfin/media]: " JELLYFIN_MEDIA_DIR || JELLYFIN_MEDIA_DIR=""
  JELLYFIN_MEDIA_DIR="${JELLYFIN_MEDIA_DIR:-/mnt/jellyfin/media}"

  read -r -p "Backup destination directory [/mnt/media/homelab-backups]: " BACKUP_DIR || BACKUP_DIR=""
  BACKUP_DIR="${BACKUP_DIR:-/mnt/media/homelab-backups}"

  read -r -p "Timezone [America/Chicago]: " TZ || TZ=""
  TZ="${TZ:-America/Chicago}"

  while :; do
    read -rs -p "Pi-hole web UI password (input hidden): " PIHOLE_PASSWORD \
      || { echo; echo "ERROR: input closed." >&2; exit 1; }
    echo
    [ -n "$PIHOLE_PASSWORD" ] && break
    echo "  A password is required (the example default is insecure)."
  done

  read -rs -p "ProtonVPN WireGuard private key (blank to configure later): " PROTONVPN_WIREGUARD_PRIVATE_KEY || PROTONVPN_WIREGUARD_PRIVATE_KEY=""
  echo
  read -r -p "ProtonVPN server country [United States]: " PROTONVPN_SERVER_COUNTRIES || PROTONVPN_SERVER_COUNTRIES=""
  PROTONVPN_SERVER_COUNTRIES="${PROTONVPN_SERVER_COUNTRIES:-United States}"

  # Values go through the environment (not awk -v) so backslashes in them
  # survive; umask keeps the file private from the moment it's created.
  ( umask 077
    DOMAIN="$DOMAIN" HOMELAB_IP="$HOMELAB_IP" TZ="$TZ" PIHOLE_PASSWORD="$PIHOLE_PASSWORD" \
    JELLYFIN_MEDIA_DIR="$JELLYFIN_MEDIA_DIR" BACKUP_DIR="$BACKUP_DIR" \
    PROTONVPN_WIREGUARD_PRIVATE_KEY="$PROTONVPN_WIREGUARD_PRIVATE_KEY" \
    PROTONVPN_SERVER_COUNTRIES="$PROTONVPN_SERVER_COUNTRIES" \
    awk '
      BEGIN { split("DOMAIN HOMELAB_IP TZ PIHOLE_PASSWORD JELLYFIN_MEDIA_DIR BACKUP_DIR PROTONVPN_WIREGUARD_PRIVATE_KEY PROTONVPN_SERVER_COUNTRIES", keys, " ") }
      {
        for (i = 1; i <= 8; i++)
          if (index($0, keys[i] "=") == 1) { print keys[i] "=" ENVIRON[keys[i]]; next }
        print
      }
    ' "$LOCAL_DIR/.env.example" > "$ENV_FILE"
  )
  chown "$INVOKING_USER:$INVOKING_USER" "$ENV_FILE"
  chmod 600 "$ENV_FILE"

  # Fail loudly if .env.example and the prompt list ever drift apart.
  for key in DOMAIN HOMELAB_IP TZ PIHOLE_PASSWORD JELLYFIN_MEDIA_DIR BACKUP_DIR PROTONVPN_WIREGUARD_PRIVATE_KEY PROTONVPN_SERVER_COUNTRIES; do
    if ! grep -q "^$key=" "$ENV_FILE"; then
      echo "ERROR: $key missing from $ENV_FILE; update the prompt list in $0." >&2
      exit 1
    fi
  done
  echo "Wrote $ENV_FILE."
fi

# DOMAIN comes from local/.env (cert paths depend on it).
DOMAIN="$(grep -E '^DOMAIN=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
: "${DOMAIN:?DOMAIN must be set in local/.env (delete it to redo the setup prompts)}"
HOMELAB_IP="$(grep -E '^HOMELAB_IP=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
# .env files created before this variable existed fall back to the same
# default compose.yml uses, so they keep working unchanged.
JELLYFIN_MEDIA_DIR="$(grep -E '^JELLYFIN_MEDIA_DIR=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
JELLYFIN_MEDIA_DIR="${JELLYFIN_MEDIA_DIR:-/mnt/jellyfin/media}"

# -------------------------------------------------------- SSH and firewall
log "Installing OpenSSH Server, UFW, unattended-upgrades, and GnuPG"
apt-get update
apt-get install -y openssh-server ufw unattended-upgrades gnupg
systemctl enable --now ssh

# Install the invoking user's public keys BEFORE disabling password auth, so
# key logins work the moment sshd reloads with the hardened config.
USER_HOME="$(getent passwd "$INVOKING_USER" | cut -d: -f6)"
SSH_DIR="$USER_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"

if [ -z "$USER_HOME" ] || [ ! -d "$USER_HOME" ]; then
  echo "ERROR: cannot determine the home directory of $INVOKING_USER." >&2
  exit 1
fi

has_keys() {
  [ -f "$AUTH_KEYS" ] && grep -qv -e '^$' -e '^#' "$AUTH_KEYS"
}

# ssh's StrictModes rejects looser ownership/permissions.
mkdir -p "$SSH_DIR"
chown "$INVOKING_USER:$INVOKING_USER" "$SSH_DIR"
chmod 0700 "$SSH_DIR"
if [ ! -f "$AUTH_KEYS" ]; then
  ( umask 077; : > "$AUTH_KEYS" )
fi
chown "$INVOKING_USER:$INVOKING_USER" "$AUTH_KEYS"
chmod 0600 "$AUTH_KEYS"

if has_keys; then
  log "$INVOKING_USER already has SSH keys in authorized_keys, skipping key prompt"
else
  log "Collecting SSH public keys for $INVOKING_USER"
  echo "Password authentication is about to be disabled, so add at least one"
  echo "public key now. On your client: ssh-keygen, then paste the contents of"
  echo "~/.ssh/id_ed25519.pub (or id_rsa.pub) below — one key per line, empty"
  echo "line to finish. Leave it empty to keep password auth for now."
  while :; do
    read -r -p "SSH public key: " SSH_KEY \
      || { echo; echo "ERROR: input closed." >&2; exit 1; }
    [ -z "$SSH_KEY" ] && break
    SSH_KEY="${SSH_KEY%$'\r'}"
    case "$SSH_KEY" in
      ssh-*|ecdsa-*|sk-*)
        if grep -qxF -- "$SSH_KEY" "$AUTH_KEYS"; then
          echo "  Already present, skipping."
        else
          printf '%s\n' "$SSH_KEY" >> "$AUTH_KEYS"
          echo "  Added."
        fi
        ;;
      *)
        echo "  Not a public key line (expected e.g. ssh-ed25519 AAAA… comment),"
        echo "  skipping."
        ;;
    esac
  done
fi

# Harden SSH: key-only auth, no root login. With no keys installed, keep
# password auth rather than locking the user out; re-run provision.sh and add
# a key to complete the hardening.
#
# OpenSSH uses the FIRST value it sees, and includes sshd_config.d/*.conf in
# lexical order. Cloud-init ships 50-cloud-init.conf (often with
# PasswordAuthentication yes), so this drop-in must sort before it: name it
# 10-*, not 90-*, or cloud-init wins. Remove the old 90-homelab.conf name
# from earlier versions of this script as well.
log "Hardening SSH (key-only auth, no root login)"
install -d -m 0755 /etc/ssh/sshd_config.d
rm -f /etc/ssh/sshd_config.d/90-homelab.conf
if has_keys; then
  tee /etc/ssh/sshd_config.d/10-homelab.conf > /dev/null <<'EOF'
PasswordAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
KbdInteractiveAuthentication no
X11Forwarding no
EOF
else
  echo "WARNING: no public keys in $AUTH_KEYS — leaving password"
  echo "authentication enabled to avoid a lockout."
  tee /etc/ssh/sshd_config.d/10-homelab.conf > /dev/null <<'EOF'
PermitRootLogin no
PubkeyAuthentication yes
KbdInteractiveAuthentication no
X11Forwarding no
EOF
fi
sshd -t
systemctl reload ssh

# The Wireguard tunnel to the edge VPS (see local/wireguard/wg0.conf). The
# edge node reaches this host through it, so it needs the same access as the
# LAN for the ports the edge proxies.
WG_CIDR="10.0.0.0/24"

if ! ROUTE="$(ip -4 route get 1.1.1.1 2>/dev/null)"; then
  echo "Error: unable to determine the active LAN IPv4 route." >&2
  exit 1
fi
LAN_IFACE="$(awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}' <<< "$ROUTE")"
LAN_SOURCE="$(awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<< "$ROUTE")"
if [ -z "$LAN_IFACE" ] || [ -z "$LAN_SOURCE" ]; then
  echo "Error: unable to determine the active LAN interface and address for SSH." >&2
  exit 1
fi
LAN_CIDR="$(ip -4 route show dev "$LAN_IFACE" proto kernel scope link |
  awk -v source="$LAN_SOURCE" '
    {
      for (i = 1; i < NF; i++) {
        if ($i == "src" && $(i + 1) == source) {
          print $1
          exit
        }
      }
    }')"
if [ -z "$LAN_CIDR" ]; then
  echo "Error: unable to determine the connected LAN subnet for $LAN_IFACE ($LAN_SOURCE)." >&2
  exit 1
fi
log "Allowing SSH from $LAN_CIDR and $WG_CIDR"
ufw allow from "$LAN_CIDR" to any port 22 proto tcp
ufw allow from "$WG_CIDR" to any port 22 proto tcp

# App ports, reachable from the LAN. Jellyfin's ports are Docker-published
# (bound to HOMELAB_IP; Docker's iptables handling bypasses UFW's INPUT
# chain, so those rules are belt and braces). Pi-hole runs host-networked
# (it is the LAN's DHCP server, and DHCP can't traverse the bridge), so
# UFW is the real gate for 53, 67, and 8083. The app ports stay bound to
# HOMELAB_IP in compose.yml, and the DOCKER-USER rules only allow the
# Wireguard tunnel to TCP 80/443; only the all-interfaces ports (22, 80,
# 443, 51820/udp) get tunnel rules.
log "Allowing app ports from $LAN_CIDR"
for port in 80 443 8096 8083 5055 7878 8989 8080 8081 9696; do
  ufw allow from "$LAN_CIDR" to any port "$port" proto tcp
done
ufw allow from "$LAN_CIDR" to any port 53 proto tcp
ufw allow from "$LAN_CIDR" to any port 53 proto udp
ufw allow from "$LAN_CIDR" to any port 51820 proto udp

# DHCP: Pi-hole (host-networked) listens on udp/67. DHCPDISCOVER packets
# arrive from 0.0.0.0 to the broadcast address, so this cannot be
# source-scoped — DHCP is a broadcast protocol by design.
log "Allowing DHCP (udp/67) — broadcast protocol, not source-scopable"
ufw allow 67/udp

# nginx (on a Docker bridge network) proxies the Pi-hole web UI on the
# host at http://$HOMELAB_IP:8083. Container-to-host traffic hits UFW's
# INPUT chain, so the bridge ranges need that port. Docker's default
# address pools live in 172.16.0.0/12 and 192.168.0.0/16.
log "Allowing Pi-hole web UI (8083) from Docker bridge ranges"
ufw allow from 172.16.0.0/12 to any port 8083 proto tcp
ufw allow from 192.168.0.0/16 to any port 8083 proto tcp

log "Allowing tunnel access to 80, 443, 51820/udp from $WG_CIDR"
ufw allow from "$WG_CIDR" to any port 80 proto tcp
ufw allow from "$WG_CIDR" to any port 443 proto tcp
ufw allow from "$WG_CIDR" to any port 51820 proto udp

# Existing unrestricted SSH rules would override the LAN-only rule.
remove_unrestricted_ssh_rules() {
  local status number
  local -a rules=()
  local i

  status="$(ufw status numbered)"
  while IFS= read -r number; do
    [ -n "$number" ] && rules+=("$number")
  done < <(
    awk '
      /^\[[[:space:]]*[0-9]+\]/ && /ALLOW IN/ && /Anywhere/ {
        number = $0
        sub(/^\[[[:space:]]*/, "", number)
        sub(/\].*/, "", number)
        rule = $0
        sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rule)
        if (rule ~ /^OpenSSH([[:space:]]|$)/ || rule ~ /^22(\/tcp)?([[:space:]]|$)/) {
          print number
        }
      }
    ' <<< "$status"
  )

  for ((i = ${#rules[@]} - 1; i >= 0; i--)); do
    ufw --force delete "${rules[$i]}"
  done
}
remove_unrestricted_ssh_rules

ufw default deny incoming
ufw default allow outgoing
ufw --force enable

# ------------------------------------------------------ systemd-resolved --
# The host-networked Pi-hole binds the host's port 53, which collides with
# systemd-resolved's stub listener on 127.0.0.53:53. Disable the stub and
# point /etc/resolv.conf at the real upstreams (the netplan runbook sets
# 1.1.1.1; until then, whatever DHCP provided carries over). Idempotent.
log "Disabling systemd-resolved's stub listener (frees port 53)"
install -d -m 0755 /etc/systemd/resolved.conf.d
tee /etc/systemd/resolved.conf.d/90-homelab.conf > /dev/null <<'EOF'
[Resolve]
DNSStubListener=no
EOF
ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
systemctl restart systemd-resolved

# --------------------------------------------------- Automatic updates ----
log "Enabling daily unattended upgrades"
tee /etc/apt/apt.conf.d/52-homelab-auto-upgrades > /dev/null <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
# Also auto-install -updates (not just -security) and clean old kernels.
tee /etc/apt/apt.conf.d/51-homelab-unattended-upgrades > /dev/null <<'EOF'
Unattended-Upgrade::Allowed-Origins {
        "${distro_id}:${distro_codename}-updates";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer

# --------------------------------------------------------------- Samba -----
# Samba is optional on the home node (media share). If it exists, enforce a
# modern protocol floor and mandatory signing; leave guest access disabled.
if [ -f /etc/samba/smb.conf ] && command -v smbd >/dev/null 2>&1; then
  if ! grep -q "homelab hardening" /etc/samba/smb.conf; then
    log "Hardening Samba (SMB2.1+, mandatory signing)"
    sed -i '/^\[global\]/a # homelab hardening\n   server min protocol = SMB2_10\n   server signing = mandatory' /etc/samba/smb.conf
  fi
  systemctl reload smbd 2>/dev/null || true
fi

# ---------------------------------------------------------------- Docker ---
log "Installing Docker Engine and compose plugin"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  echo "Docker and compose already installed, skipping."
else
  apt-get update
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
    tee /etc/apt/sources.list.d/docker.list > /dev/null
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin
fi

# Bound Docker's json-file logs so a noisy container cannot fill the OS disk.
if [ ! -f /etc/docker/daemon.json ]; then
  log "Configuring Docker log rotation"
  install -d -m 0755 /etc/docker
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  systemctl restart docker
fi

# Run docker without sudo for the invoking user.
if ! id -nG "$INVOKING_USER" | grep -qw docker; then
  log "Adding $INVOKING_USER to the docker group (takes effect on next login)"
  usermod -aG docker "$INVOKING_USER"
fi

# ------------------------------------------- Docker port scoping ----------
# Docker publishes ports via iptables (DOCKER chain), which is evaluated
# before UFW's INPUT chain — so `ufw default deny incoming` does NOT block
# Docker-published ports. Bind app ports to HOMELAB_IP in compose.yml
# (done) and add DOCKER-USER rules so the LAN/tunnel scoping is enforced
# for inbound connections, while container egress (certbot, Jellyfin
# metadata, container-to-container) stays allowed — see
# scripts/docker-user-rules.sh. This runs AFTER Docker is installed (the
# DOCKER-USER chain comes from the Docker daemon; the rules script
# creates it early if the daemon isn't up — dockerd adopts an existing
# chain), and a systemd unit reapplies the rules after every boot.
# iptables-persistent cannot be used for this: it conflicts with ufw.
log "Installing DOCKER-USER iptables rules for LAN/tunnel scoping"
"$SCRIPT_DIR/scripts/install-docker-user-rules.sh" "$LAN_CIDR" "$WG_CIDR"

# ---------------------------------------------------- Host directories ----
log "Creating host directories for bind mounts"
# Certbot state (nginx mounts it read-only; certbot needs write access).
mkdir -p /etc/letsencrypt /var/lib/letsencrypt /var/log/letsencrypt
# Media — JELLYFIN_MEDIA_DIR from local/.env (a dedicated drive or NAS mount
# works; compose bind-mounts music/movies/tv for Jellyfin, movies/tv for
# Radarr/Sonarr, and a shared downloads directory for the *arr apps).
mkdir -p "$JELLYFIN_MEDIA_DIR/music" "$JELLYFIN_MEDIA_DIR/movies" \
  "$JELLYFIN_MEDIA_DIR/tv" "$JELLYFIN_MEDIA_DIR/downloads"
# Let the invoking user (and containers via UID mapping) manage media.
chown -R "$INVOKING_USER:$INVOKING_USER" "$JELLYFIN_MEDIA_DIR"
# App config directories. Seerr's image runs as the non-root node user
# (UID/GID 1000) and would otherwise fail to write a root-owned bind mount.
mkdir -p "$LOCAL_DIR/.seerr/config" "$LOCAL_DIR/.radarr/config" \
  "$LOCAL_DIR/.sonarr/config" "$LOCAL_DIR/.qbittorrent/config" \
  "$LOCAL_DIR/.sabnzbd/config" "$LOCAL_DIR/.prowlarr/config"
chown -R 1000:1000 "$LOCAL_DIR/.seerr/config"
chown -R "$INVOKING_USER:$INVOKING_USER" "$LOCAL_DIR/.radarr/config" \
  "$LOCAL_DIR/.sonarr/config" "$LOCAL_DIR/.qbittorrent/config" \
  "$LOCAL_DIR/.sabnzbd/config" "$LOCAL_DIR/.prowlarr/config"
# App configs hold API keys/password hashes; keep them private to the owner.
chmod -R u+rwX,go-rwx "$LOCAL_DIR/.seerr/config" "$LOCAL_DIR/.radarr/config" \
  "$LOCAL_DIR/.sonarr/config" "$LOCAL_DIR/.qbittorrent/config" \
  "$LOCAL_DIR/.sabnzbd/config" "$LOCAL_DIR/.prowlarr/config"

# ------------------------------------------------- Cert renewal timer -----
log "Installing cert renewal systemd units"
"$SCRIPT_DIR/scripts/install-cert-renew-timer.sh"

# ------------------------------------------------ Compose update timer -----
log "Installing weekly Compose image update timer"
"$SCRIPT_DIR/scripts/install-compose-update-timer.sh"

# ---------------------------------------------------- Backup timer ---------
# Backups are encrypted with a root-only key generated once; keep an offline
# copy of /etc/homelab-backup.key for disaster recovery.
if [ ! -f /etc/homelab-backup.key ]; then
  log "Generating backup encryption key"
  ( umask 077; head -c 48 /dev/urandom | base64 -w0 > /etc/homelab-backup.key; echo >> /etc/homelab-backup.key )
fi
chmod 600 /etc/homelab-backup.key
log "Installing daily state backup timer"
"$SCRIPT_DIR/scripts/install-backup-timer.sh"

# ------------------------------------------------------- Initial TLS cert --
CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
CF_INI="/etc/letsencrypt/cloudflare.ini"

if [ -d "$CERT_DIR" ]; then
  log "Cert for $DOMAIN already exists, skipping issuance"
else
  log "Issuing the initial TLS cert for $DOMAIN"
  if [ ! -f "$CF_INI" ]; then
    echo "A Cloudflare API token with Zone > DNS > Edit access to $DOMAIN is"
    echo "needed for DNS-01 cert issuance. Create one in the Cloudflare"
    echo "dashboard (My Profile > API Tokens)."
    printf "Cloudflare API token (blank to skip cert issuance): "
    read -rs CF_TOKEN || CF_TOKEN=""
    echo
    if [ -n "$CF_TOKEN" ]; then
      # Private from creation onward, even briefly.
      ( umask 077; printf 'dns_cloudflare_api_token = %s\n' "$CF_TOKEN" > "$CF_INI" )
    fi
  fi
  if [ ! -f "$CF_INI" ]; then
    echo "No Cloudflare token provided; skipping cert issuance. Once the token"
    echo "is in $CF_INI, run: scripts/issue-initial-cert.sh --email you@example.com"
  else
    "$SCRIPT_DIR/scripts/issue-initial-cert.sh" --domain "$DOMAIN"
  fi
fi

# -------------------------------------------------------- Static netplan --
# Pi-hole is the LAN's DHCP server, so the home node cannot lease its own
# address — it must be statically configured. This writes
# /etc/netplan/99-homelab.yaml for the active LAN interface (and,
# optionally, the diagnostic WiFi interface) and applies it. It runs after
# every other interactive step on purpose: changing the host's address
# drops any remote SSH session, and no prompt may follow it.
log "Configuring static networking (netplan)"

if ! command -v netplan >/dev/null 2>&1; then
  echo "ERROR: netplan is not installed; set the host's static IP manually" >&2
  echo "       (see the readme's 'Switching the LAN to Pi-hole DHCP' section)." >&2
  exit 1
fi

# Lexically last among netplan globs, so it wins over installer/cloud-init
# definitions for the same interface.
NETPLAN_FILE="/etc/netplan/99-homelab.yaml"

np_restore() {
  if [ -n "${NP_BACKUP:-}" ]; then
    ( umask 077; printf '%s\n' "$NP_BACKUP" > "$NETPLAN_FILE" )
  else
    rm -f "$NETPLAN_FILE"
  fi
}

if ! NP_ROUTE="$(ip -4 route get 1.1.1.1 2>/dev/null)"; then
  echo "ERROR: unable to determine the active LAN route for netplan." >&2
  exit 1
fi
NP_IFACE="$(awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}' <<< "$NP_ROUTE")"
NP_GATEWAY="$(awk '{for (i = 1; i <= NF; i++) if ($i == "via") {print $(i + 1); exit}}' <<< "$NP_ROUTE")"
NP_CURRENT_IP="$(awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<< "$NP_ROUTE")"
if [ -z "$NP_IFACE" ] || [ -z "$NP_GATEWAY" ] || [ -z "$NP_CURRENT_IP" ]; then
  echo "ERROR: unable to determine the LAN interface, gateway, and address." >&2
  exit 1
fi
NP_PREFIX="$(ip -4 addr show dev "$NP_IFACE" |
  awk -v ip="$NP_CURRENT_IP" '$1 == "inet" && index($2, ip "/") == 1 {print $2; exit}')"
NP_PREFIX="${NP_PREFIX##*/}"
NP_PREFIX="${NP_PREFIX:-24}"
NP_DYNAMIC=no
if ip -4 addr show dev "$NP_IFACE" | grep -q 'dynamic'; then
  NP_DYNAMIC=yes
fi
NP_PRIMARY_WIFI=no
case "$NP_IFACE" in wl*) NP_PRIMARY_WIFI=yes ;; esac

# Already static (via this script or hand-rolled) and holding HOMELAB_IP.
if [ "$NP_CURRENT_IP" = "$HOMELAB_IP" ] && [ "$NP_DYNAMIC" = "no" ]; then
  if [ -f "$NETPLAN_FILE" ]; then
    log "Static netplan already active for $NP_IFACE ($HOMELAB_IP); skipping"
  else
    log "$NP_IFACE already holds $HOMELAB_IP statically; leaving networking alone"
  fi
else
  if [ "$NP_CURRENT_IP" != "$HOMELAB_IP" ]; then
    echo "The host currently uses $NP_CURRENT_IP on $NP_IFACE, but the stack"
    echo "binds to $HOMELAB_IP (HOMELAB_IP in local/.env). Switching changes"
    echo "the host's address: an SSH session will drop — reconnect to"
    echo "$HOMELAB_IP after provisioning completes."
    read -r -p "Make $NP_IFACE static at $HOMELAB_IP now? [y/N] " NP_ANSWER || NP_ANSWER=""
    case "${NP_ANSWER,,}" in
      y | yes) ;;
      *)
        echo "ERROR: without $HOMELAB_IP on the host, the app ports cannot" >&2
        echo "       bind. Fix HOMELAB_IP in local/.env or the interface," >&2
        echo "       then re-run provision.sh." >&2
        exit 1
        ;;
    esac
  fi

  # ---- WiFi configuration (diagnostic interface; optional) ----
  WIFI_BLOCK=""
  if [ -f "$NETPLAN_FILE" ] && sed -n '/^  wifis:/,$p' "$NETPLAN_FILE" | grep -q '^  wifis:'; then
    read -r -p "Keep the existing WiFi configuration from $NETPLAN_FILE? [Y/n] " NP_ANSWER || NP_ANSWER=""
    case "${NP_ANSWER,,}" in
      n | no) ;;
      *) WIFI_BLOCK="$(sed -n '/^  wifis:/,$p' "$NETPLAN_FILE")" ;;
    esac
  fi

  NP_WIFI_WANTED=no
  if [ -z "$WIFI_BLOCK" ]; then
    if [ "$NP_PRIMARY_WIFI" = "yes" ]; then
      # The active interface IS WiFi (e.g. provisioned from the fallback
      # link); it needs its static config here too, so no opt-out.
      NP_WIFI_WANTED=yes
    else
      read -r -p "Configure the diagnostic WiFi interface as well? [y/N] " NP_ANSWER || NP_ANSWER=""
      case "${NP_ANSWER,,}" in
        y | yes) NP_WIFI_WANTED=yes ;;
      esac
    fi
  fi

  if [ "$NP_WIFI_WANTED" = "yes" ]; then
    if [ "$NP_PRIMARY_WIFI" = "yes" ]; then
      WIFI_IFACE="$NP_IFACE"
    else
      WIFI_IFACES=()
      while IFS= read -r np_dev; do WIFI_IFACES+=("$np_dev"); done \
        < <(find /sys/class/net -maxdepth 1 -name 'wl*' -printf '%f\n' 2>/dev/null | sort)
      if [ "${#WIFI_IFACES[@]}" -eq 0 ]; then
        echo "  No WiFi interfaces found; skipping WiFi."
        NP_WIFI_WANTED=no
      elif [ "${#WIFI_IFACES[@]}" -eq 1 ]; then
        WIFI_IFACE="${WIFI_IFACES[0]}"
      else
        echo "  Multiple WiFi interfaces: ${WIFI_IFACES[*]}"
        while :; do
          read -r -p "WiFi interface to configure: " WIFI_IFACE \
            || { echo; echo "ERROR: input closed." >&2; exit 1; }
          for np_w in "${WIFI_IFACES[@]}"; do
            [ "$np_w" = "$WIFI_IFACE" ] && break 2
          done
          echo "  Not one of: ${WIFI_IFACES[*]}"
        done
      fi
    fi
  fi

  if [ "$NP_WIFI_WANTED" = "yes" ]; then
    while :; do
      read -r -p "WiFi network SSID: " WIFI_SSID \
        || { echo; echo "ERROR: input closed." >&2; exit 1; }
      [ -n "$WIFI_SSID" ] && break
      echo "  The SSID is required."
    done
    read -rs -p "WiFi password (input hidden): " WIFI_PASS \
      || { echo; echo "ERROR: input closed." >&2; exit 1; }
    echo
    WIFI_IP_DEFAULT="${HOMELAB_IP%.*}.$(( ${HOMELAB_IP##*.} + 1 ))"
    if [ "${WIFI_IP_DEFAULT##*.}" -ge 255 ]; then WIFI_IP_DEFAULT=""; fi
    while :; do
      if [ -n "$WIFI_IP_DEFAULT" ]; then
        read -r -p "WiFi static address [$WIFI_IP_DEFAULT]: " WIFI_IP || WIFI_IP=""
        WIFI_IP="${WIFI_IP:-$WIFI_IP_DEFAULT}"
      else
        read -r -p "WiFi static address: " WIFI_IP \
          || { echo; echo "ERROR: input closed." >&2; exit 1; }
      fi
      [ -n "$WIFI_IP" ] && break
      echo "  An address is required."
    done
    esc_ssid="${WIFI_SSID//\\/\\\\}"
    esc_ssid="${esc_ssid//\"/\\\"}"
    esc_pass="${WIFI_PASS//\\/\\\\}"
    esc_pass="${esc_pass//\"/\\\"}"
    WIFI_BLOCK="$(
      printf '  wifis:\n'
      printf '    %s:\n' "$WIFI_IFACE"
      printf '      dhcp4: false\n'
      printf '      addresses: [%s/24]\n' "$WIFI_IP"
      printf '      routes:\n'
      if [ "$NP_PRIMARY_WIFI" = "yes" ]; then
        printf '        - {to: default, via: %s}\n' "$NP_GATEWAY"
      else
        printf '        # Higher metric: WiFi is the diagnostic fallback, not the primary.\n'
        printf '        - {to: default, via: %s, metric: 200}\n' "$NP_GATEWAY"
      fi
      printf '      nameservers:\n'
      printf '        addresses: [1.1.1.1]\n'
      printf '      access-points:\n'
      printf '        "%s":\n' "$esc_ssid"
      printf '          password: "%s"\n' "$esc_pass"
    )"
  fi

  NP_NEW="$(
    printf 'network:\n  version: 2\n'
    if [ "$NP_PRIMARY_WIFI" = "no" ]; then
      printf '  ethernets:\n'
      printf '    %s:\n' "$NP_IFACE"
      printf '      dhcp4: false\n'
      printf '      addresses: [%s/%s]\n' "$HOMELAB_IP" "$NP_PREFIX"
      printf '      routes:\n'
      printf '        - {to: default, via: %s}\n' "$NP_GATEWAY"
      printf '      nameservers:\n'
      printf '        addresses: [1.1.1.1]\n'
    fi
    printf '%s' "$WIFI_BLOCK"
  )"

  # ---- write, validate, apply ----
  NP_BACKUP=""
  if [ -f "$NETPLAN_FILE" ]; then NP_BACKUP="$(cat "$NETPLAN_FILE")"; fi
  ( umask 077; printf '%s\n' "$NP_NEW" > "$NETPLAN_FILE" )
  chmod 600 "$NETPLAN_FILE"

  if ! netplan generate; then
    echo "ERROR: netplan rejected the new configuration; restoring the old one." >&2
    np_restore
    exit 1
  fi

  if [ "$NP_CURRENT_IP" = "$HOMELAB_IP" ]; then
    echo "Applying with 'netplan try': press ENTER within 120 seconds if your"
    echo "session still works; otherwise the change rolls back automatically."
    if ! netplan try --timeout 120; then
      echo "ERROR: netplan try failed or was rolled back; restoring the" >&2
      echo "       previous configuration." >&2
      np_restore
      netplan apply
      exit 1
    fi
  else
    log "Applying netplan ($NP_IFACE: $NP_CURRENT_IP -> $HOMELAB_IP)"
    netplan apply
    sleep 3
    if ! ip -4 addr show dev "$NP_IFACE" | grep -qw "$HOMELAB_IP"; then
      echo "ERROR: $HOMELAB_IP is not present on $NP_IFACE after applying;" >&2
      echo "       rolling back to the previous configuration." >&2
      np_restore
      netplan apply
      exit 1
    fi
    log "Static address applied; remote sessions reconnect to $HOMELAB_IP"
  fi
fi

# --------------------------------------------------------- Start the stack --
log "Starting the Compose stack"
(cd "$LOCAL_DIR" && docker compose up -d)

# Wire up qBittorrent, Radarr, Sonarr, and Seerr now that the APIs are up.
log "Configuring the *arr stack"
"$SCRIPT_DIR/scripts/configure-arr-stack.sh"

log "Provisioning complete for domain: $DOMAIN"
echo "  - Stack: docker compose ps"
echo "  - Renewal timer: systemctl list-timers certbot-renew.timer"
echo "  - Compose update timer: systemctl list-timers homelab-compose-update.timer"
echo "  - Backups: systemctl list-timers homelab-backup.timer"
echo "  - Next: disable the router's DHCP server so Pi-hole is the LAN's only"
echo "    one (see readme 'Switching the LAN to Pi-hole DHCP')."
echo "  - If you were added to the docker group, log out and back in first."
