#!/bin/sh
set -eu

# Install (or refresh) the systemd unit that applies the DOCKER-USER
# scoping rules, then run it now. Kernel iptables rules don't survive
# reboots, and iptables-persistent cannot be used to persist them: on
# current Ubuntu it conflicts with ufw (installing one removes the
# other). Instead homelab-docker-user.service runs after docker.service
# on every boot and reapplies the rules — docker recreates the chain,
# the rules go back in.
#
# Called by ../provision.sh with the LAN and Wireguard CIDRs; can also
# be run standalone. Needs root — uses sudo when invoked as non-root.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
RULES_SCRIPT="$SCRIPT_DIR/docker-user-rules.sh"

if [ "$#" -ne 2 ]; then
  echo "ERROR: usage: $0 <LAN_CIDR> <WG_CIDR>" >&2
  exit 1
fi
LAN_CIDR="$1"
WG_CIDR="$2"

if [ ! -f "$RULES_SCRIPT" ]; then
  echo "ERROR: $RULES_SCRIPT not found." >&2
  exit 1
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  SUDO="sudo"
fi

$SUDO chmod +x "$RULES_SCRIPT"

$SUDO tee /etc/systemd/system/homelab-docker-user.service > /dev/null <<EOF
[Unit]
Description=Scope Docker-published ports to LAN and Wireguard tunnel
Wants=docker.service
After=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$RULES_SCRIPT $LAN_CIDR $WG_CIDR

[Install]
WantedBy=multi-user.target
EOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable homelab-docker-user.service
# A oneshot with RemainAfterExit stays "active (exited)" after its first
# run, so `enable --now` would never re-trigger it on later provisioning
# runs. Restart always re-runs ExecStart: the rules script is idempotent
# (flush-and-rebuild on drift), so this converges the chain to the
# current rule set.
$SUDO systemctl restart homelab-docker-user.service

echo "Installed homelab-docker-user.service (reapplies DOCKER-USER rules after docker at boot)."
