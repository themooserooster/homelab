#!/usr/bin/env bash
set -euo pipefail

# Scope Docker-published ports to the LAN and the Wireguard tunnel.
# Docker evaluates the DOCKER-USER chain before its own DOCKER chain, and
# every packet routed to or from a container traverses it — including
# container EGRESS, not just inbound connections to published ports. The
# rules therefore RETURN (allow) for:
#   - established/related traffic (responses in both directions)
#   - traffic originating from a Docker bridge (docker0, br-*): container
#     egress to the internet and container-to-container traffic
#   - traffic sourced from the LAN: clients reaching published ports
#   - traffic sourced from the Wireguard tunnel to TCP 80/443 only: the
#     edge Nginx proxy reaching the home web proxy. Other published ports
#     (admin UIs) are not exposed to the tunnel.
# and DROP everything else — new inbound connections from beyond the
# LAN/tunnel.
#
# The DOCKER-USER chain normally only exists once the Docker daemon has
# started (dockerd creates it and never flushes rules inside it), so this
# script creates the chain itself when needed — dockerd adopts an
# existing DOCKER-USER chain.
#
# Rules are appended so -j DROP stays last. If any rule is missing, the
# chain is flushed and rebuilt, so re-running converges to a known state
# (and upgrades a chain written by an older version of this script).
#
# Usage (driven at boot by homelab-docker-user.service and once by
# provision.sh):
#   docker-user-rules.sh <LAN_CIDR> <WG_CIDR>

if [ "$#" -ne 2 ]; then
  echo "ERROR: usage: $0 <LAN_CIDR> <WG_CIDR>" >&2
  exit 1
fi
LAN_CIDR="$1"
WG_CIDR="$2"

RULES=(
  "-m conntrack --ctstate ESTABLISHED,RELATED -j RETURN"
  "-i lo -j RETURN"
  "-i docker0 -j RETURN"
  "-i br-+ -j RETURN"
  "-s $LAN_CIDR -j RETURN"
  "-s $WG_CIDR -p tcp -m multiport --dports 80,443 -j RETURN"
  "-j DROP"
)

iptables -N DOCKER-USER 2>/dev/null || true

missing=0
for rule in "${RULES[@]}"; do
  iptables -C DOCKER-USER $rule 2>/dev/null || missing=1
done

if [ "$missing" -eq 0 ]; then
  echo "DOCKER-USER rules already present (LAN: $LAN_CIDR, tunnel: $WG_CIDR)."
  exit 0
fi

iptables -F DOCKER-USER
for rule in "${RULES[@]}"; do
  iptables -A DOCKER-USER $rule
done

echo "DOCKER-USER rules applied (LAN: $LAN_CIDR, tunnel: $WG_CIDR)."
