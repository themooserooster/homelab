#!/usr/bin/env bash
set -euo pipefail

# Ensure Docker-published ports are scoped to the LAN and the Wireguard
# tunnel. Docker evaluates the DOCKER-USER chain before its own DOCKER
# chain, so this gates every Docker-published port — which UFW cannot do
# (Docker's iptables rules bypass UFW's INPUT chain).
#
# The DOCKER-USER chain normally only exists once the Docker daemon has
# started (dockerd creates it and never flushes rules inside it), so this
# script creates the chain itself when needed — dockerd adopts an
# existing DOCKER-USER chain.
#
# Rules use -A (append), not -I: the DROP must stay last. Rules are
# checked with -C first, so re-running is a no-op.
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

iptables -N DOCKER-USER 2>/dev/null || true

# Allow established/related, loopback, LAN, and tunnel; drop the rest.
for rule in \
  "-m conntrack --ctstate ESTABLISHED,RELATED -j RETURN" \
  "-i lo -j RETURN" \
  "-s $LAN_CIDR -j RETURN" \
  "-s $WG_CIDR -j RETURN" \
  "-j DROP"; do
  iptables -C DOCKER-USER $rule 2>/dev/null || iptables -A DOCKER-USER $rule
done

echo "DOCKER-USER rules present (LAN: $LAN_CIDR, tunnel: $WG_CIDR)."
