#!/usr/bin/env bash
set -euo pipefail

# Provision an Ubuntu LTS host as the edge node:
#   - Docker Engine + compose plugin
#   - SSH hardening (key-only auth) and a minimal public-facing firewall
#     (SSH, 80/tcp, 443/tcp, 51820/udp)
#   - Unattended OS upgrades
#   - Wireguard tunnel config (10.0.0.2/24) with generated edge keys
#   - Nginx TCP/TLS passthrough on 80/443 to the home node (10.0.0.1)
#     through the tunnel
#   - Starts the Compose stack
#
# Run as root (from the vps/ directory):
#   sudo ./provision.sh
#
# Optional environment variables for unattended runs:
#   HOME_WG_PUBLIC_KEY  home node's Wireguard public key
#   EDGE_PUBLIC_IP      VPS public IP shown in the home peer snippet
#
# Idempotent: safe to re-run; an existing vps/wireguard/wg0.conf is kept.
# See the repo readme ("Provisioning the edge node") for the full runbook,
# including the matching home-node peer config and DNS records.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
VPS_DIR="$SCRIPT_DIR"
WG_DIR="$VPS_DIR/wireguard"
WG_CONF="$WG_DIR/wg0.conf"

log() { printf '\n==> %s\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: provision.sh must run as root (try: sudo $0)" >&2
  exit 1
fi

# $USER is "root" under sudo; these refer to the invoking user.
INVOKING_USER="${SUDO_USER:-$USER}"
# Non-root administrator account for SSH (root login is disabled below).
ADMIN_USER="${EDGE_ADMIN_USER:-homelab}"

# ----------------------------------------------------------- SSH and base --
log "Installing OpenSSH Server, UFW, fail2ban, unattended-upgrades, and Wireguard tools"
apt-get update
apt-get install -y openssh-server ufw fail2ban unattended-upgrades sudo ca-certificates curl wireguard-tools
systemctl enable --now ssh

if ! id -u "$ADMIN_USER" >/dev/null 2>&1; then
  log "Creating admin user $ADMIN_USER"
  useradd --create-home --shell /bin/bash "$ADMIN_USER"
fi
usermod -aG sudo "$ADMIN_USER"
# Key-only admin account; allow sudo like the cloud image's default admin.
install -d -m 0750 /etc/sudoers.d
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ADMIN_USER" > "/etc/sudoers.d/90-$ADMIN_USER"
chmod 0440 "/etc/sudoers.d/90-$ADMIN_USER"
visudo -cf "/etc/sudoers.d/90-$ADMIN_USER" >/dev/null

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

# Harden SSH: key-only auth. Cloud images often start with root + an injected
# key, so when the invoking user is root keep key-only root login (rather than
# disabling it and locking everyone out); for a regular user, disable root.
# Mirror SSH keys into the non-root admin account before disabling root login.
ADMIN_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
ADMIN_SSH_DIR="$ADMIN_HOME/.ssh"
ADMIN_AUTH_KEYS="$ADMIN_SSH_DIR/authorized_keys"
if [ -z "$ADMIN_HOME" ] || [ ! -d "$ADMIN_HOME" ]; then
  echo "ERROR: cannot determine the home directory of $ADMIN_USER." >&2
  exit 1
fi
mkdir -p "$ADMIN_SSH_DIR"
chown "$ADMIN_USER:$ADMIN_USER" "$ADMIN_SSH_DIR"
chmod 0700 "$ADMIN_SSH_DIR"
if [ ! -f "$ADMIN_AUTH_KEYS" ]; then
  ( umask 077; : > "$ADMIN_AUTH_KEYS" )
fi
chown "$ADMIN_USER:$ADMIN_USER" "$ADMIN_AUTH_KEYS"
chmod 0600 "$ADMIN_AUTH_KEYS"
if [ "$ADMIN_USER" != "$INVOKING_USER" ] && [ -f "$AUTH_KEYS" ]; then
  while IFS= read -r SSH_KEY; do
    [ -n "$SSH_KEY" ] || continue
    case "$SSH_KEY" in \#*) continue ;; esac
    if ! grep -qxF -- "$SSH_KEY" "$ADMIN_AUTH_KEYS"; then
      printf '%s\n' "$SSH_KEY" >> "$ADMIN_AUTH_KEYS"
    fi
  done < <(grep -v -e '^$' -e '^#' "$AUTH_KEYS" || true)
fi
admin_has_keys() {
  [ -f "$ADMIN_AUTH_KEYS" ] && grep -qv -e '^$' -e '^#' "$ADMIN_AUTH_KEYS"
}

log "Hardening SSH (key-only auth, no root login)"
# First value wins in OpenSSH, and sshd_config.d/*.conf is included in
# lexical order. Use 10-* so cloud-init's 50-cloud-init.conf cannot override
# PasswordAuthentication, and remove the old 90-* name if present.
install -d -m 0755 /etc/ssh/sshd_config.d
rm -f /etc/ssh/sshd_config.d/90-homelab-edge.conf
if admin_has_keys; then
  tee /etc/ssh/sshd_config.d/10-homelab-edge.conf > /dev/null <<'EOF'
PasswordAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
KbdInteractiveAuthentication no
X11Forwarding no
EOF
else
  echo "WARNING: no public keys in $ADMIN_AUTH_KEYS — leaving root"
  echo "login available and password authentication enabled to avoid a lockout."
  tee /etc/ssh/sshd_config.d/10-homelab-edge.conf > /dev/null <<'EOF'
PermitRootLogin prohibit-password
PubkeyAuthentication yes
KbdInteractiveAuthentication no
X11Forwarding no
EOF
fi
sshd -t
systemctl reload ssh

# ------------------------------------------------------------- Firewall ----
# The edge intentionally exposes only SSH and the forwarded web ports (plus
# the Wireguard port the home node dials). Provider firewalls (DigitalOcean
# Cloud Firewalls) can restrict SSH further; UFW is defense in depth on the
# host itself.
log "Configuring UFW (22/tcp, 80/tcp, 443/tcp, 51820/udp)"
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 51820/udp
ufw default deny incoming
ufw default allow outgoing
ufw --force enable

log "Configuring fail2ban for SSH"
install -d -m 0755 /etc/fail2ban/jail.d
tee /etc/fail2ban/jail.d/sshd.local > /dev/null <<'EOF'
[sshd]
enabled = true
backend = systemd
port = ssh
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl enable fail2ban
systemctl restart fail2ban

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

for user in "$INVOKING_USER" "$ADMIN_USER"; do
  [ "$user" = "root" ] && continue
  if ! id -nG "$user" | grep -qw docker; then
    log "Adding $user to the docker group (takes effect on next login)"
    usermod -aG docker "$user"
  fi
done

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

# ----------------------------------------------------- Wireguard config ----
# The edge node is the Wireguard server (static public IP). The home node is
# behind NAT and dials in with PersistentKeepalive; the edge learns its
# endpoint from those packets, so the peer below only needs the home public
# key and the tunnel address.
WG_KEY_RE='^[A-Za-z0-9+/]{43}=$'

detect_public_ip() {
  local candidate="${EDGE_PUBLIC_IP:-}" detected=""
  if [ -n "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    detected="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [[ "$detected" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    printf '%s' "$detected"
  else
    printf '%s' "<edge_vps_public_ip>"
  fi
}

log "Preparing Wireguard tunnel configuration"
# Dedicated non-login service owner for the tunnel keys (compose PUID/PGID
# default to 911). Avoid UID 1000, which the first normal user account gets.
if ! id -u edgewg >/dev/null 2>&1; then
  getent group edgewg >/dev/null 2>&1 || groupadd --system --gid 911 edgewg
  useradd --system --uid 911 --gid edgewg --home-dir /var/lib/edgewg \
    --create-home --shell /usr/sbin/nologin edgewg
fi
install -d -m 0755 -o edgewg -g edgewg "$WG_DIR"

EDGE_PUBLIC_KEY=""
if [ -f "$WG_CONF" ]; then
  echo "$WG_CONF already exists; keeping it."
  EDGE_PRIVATE_KEY="$(sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*//p' "$WG_CONF" | head -n1 | tr -d '\r')"
  if [ -n "$EDGE_PRIVATE_KEY" ] && [[ ! "$EDGE_PRIVATE_KEY" =~ ^\<.*\>$ ]]; then
    EDGE_PUBLIC_KEY="$(printf '%s' "$EDGE_PRIVATE_KEY" | wg pubkey 2>/dev/null || true)"
  fi
  chmod 600 "$WG_CONF"
  chown edgewg:edgewg "$WG_CONF" 2>/dev/null || true
else
  EDGE_PRIVATE_KEY="$(umask 077; wg genkey)"
  EDGE_PUBLIC_KEY="$(printf '%s' "$EDGE_PRIVATE_KEY" | wg pubkey)"

  if [ -n "${HOME_WG_PUBLIC_KEY:-}" ]; then
    HOME_PUB="${HOME_WG_PUBLIC_KEY//[[:space:]]/}"
  else
    echo "The edge node needs the home node's Wireguard public key."
    echo "Get it on the home node with:"
    echo "  docker exec wireguard wg show wg0 public-key"
    while :; do
      read -r -p "Home node Wireguard public key: " HOME_PUB \
        || { echo; echo "ERROR: input closed." >&2; exit 1; }
      HOME_PUB="${HOME_PUB//[[:space:]]/}"
      [ -n "$HOME_PUB" ] && break
      echo "  A public key is required."
    done
  fi
  if [[ ! "$HOME_PUB" =~ $WG_KEY_RE ]]; then
    echo "ERROR: HOME_WG_PUBLIC_KEY is not a valid Wireguard public key." >&2
    exit 1
  fi

  ( umask 077
    cat > "$WG_CONF" <<EOF
# Managed by vps/provision.sh — contains a private key; never commit.
[Interface]
PrivateKey = $EDGE_PRIVATE_KEY
Address = 10.0.0.2/24
ListenPort = 51820

[Peer]
# Home node (dials in; its endpoint is learned from keepalives).
PublicKey = $HOME_PUB
AllowedIPs = 10.0.0.1/32
EOF
  )
  chmod 600 "$WG_CONF"
  chown edgewg:edgewg "$WG_CONF"
  echo "Wrote $WG_CONF"
fi

EDGE_IP="$(detect_public_ip)"
if [ -z "$EDGE_PUBLIC_KEY" ]; then
  EDGE_PUBLIC_KEY="<run: docker exec wireguard wg show wg0 public-key>"
fi

# --------------------------------------------------------- Start the stack --
log "Starting the edge Compose stack"
(cd "$VPS_DIR" && docker compose up -d)

# Re-validate and reload Nginx on every run so an updated vps/nginx.conf is
# applied after `git pull` even when the container was already running.
log "Validating and reloading edge Nginx"
(cd "$VPS_DIR" && docker compose exec -T nginx nginx -t)
(cd "$VPS_DIR" && docker compose exec -T nginx nginx -s reload)

log "Edge provisioning complete"
cat <<EOF

Add this peer to the home node's local/wireguard/wg0.conf:

[Peer]
PublicKey = $EDGE_PUBLIC_KEY
AllowedIPs = 10.0.0.2/32
Endpoint = $EDGE_IP:51820
PersistentKeepalive = 25

Then apply it on the home node:
  cd /opt/homelab/local && docker compose up -d wireguard

Checks:
  - SSH (non-root):    ssh ${ADMIN_USER}@${EDGE_IP}
  - Edge stack:        docker compose -f $VPS_DIR/compose.yml ps
  - Tunnel handshakes: docker exec wireguard wg show
  - Home node reach:   (on the home node) ping 10.0.0.2
  - Public HTTPS:      curl -I https://jellyfin.<DOMAIN>
                       curl -I https://seerr.<DOMAIN>
  - Make sure your cloud provider's firewall allows 22/tcp, 80/tcp,
    443/tcp, and 51820/udp, and that jellyfin.<DOMAIN> and seerr.<DOMAIN>
    point at ${EDGE_IP}.
EOF
