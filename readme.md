# My Homelab Setup

## The Intent

The idea here is to have a basic but secure homelab setup that can be accessed in the local home network without traversing the wider internet, but is available through an inexpensive thin proxy when away from home.

The homelab itself should use as "vanilla" an open source tech stack as possible. To that end, it assumes Ubuntu Server LTS as the base host environment (headless), Docker to contain all the applications with as little changes to the Ubuntu host environment as possible. Nginx will be used to host all the applications and Certbot from Let's Encrypt will create and maintain the HTTPS certs.

* Two nodes:
  1. The "home" node located on premises in the house, which hosts all the applications in docker containers, creates and updates the HTTPS/SSL certs in a host level cron job, and serves local DNS and DHCP on the home network so all home network traffic going to hosted applications doesn't have to leave the home network and consume edge node bandwidth. All hosted applications will be at `https://<app>.$DOMAIN` (see `DOMAIN` in `local/.env`).
  2. The "edge" node, a lightweight VPS in a major cloud provider (DigitalOcean) that forwards network traffic to the "home" node for it to handle. The edge node should not use or rely on a VPN connection between clients and the edge node. The edge node leverages all the security features of the cloud provider. It runs Nginx as a raw TCP/TLS passthrough (`stream`) for ports 80 and 443 — TLS terminates on the home node, so certificates and private keys never leave the house.
* A Wireguard VPN connecting the two nodes (`10.0.0.0/24`). The edge node (`10.0.0.2`) is the Wireguard server on its static public IP; the home node (`10.0.0.1`) dials out to it with `PersistentKeepalive`, so no WAN port forwarding or DDNS is needed at home.
  * Traffic path: client → edge Nginx `:80/:443` → Wireguard `10.0.0.1:80/:443` → home Nginx → app containers.

## Architecture

This homelab setup has two main parts:

* The local server where all the fun happens
* The VPS to safely (I hope) expose it to the internet

...And a Wireguard VPN tunnel to link the two.

## Apps

All apps are reachable from the LAN on their default ports (Jellyfin, Seerr,
Radarr, Sonarr, and qBittorrent are Docker-published and bound to
`HOMELAB_IP`; Pi-hole runs host-networked — see "Local DNS and DHCP" below),
in addition to the HTTPS reverse proxy at `https://<app>.$DOMAIN`:

* Jellyfin — `http://<HOMELAB_IP>:8096`
* Seerr (media request manager for Jellyfin) — `http://<HOMELAB_IP>:5055`
* Radarr (movie collection manager) — `http://<HOMELAB_IP>:7878`
* Sonarr (TV series manager) — `http://<HOMELAB_IP>:8989`
* qBittorrent (torrent downloads, via ProtonVPN) — `http://<HOMELAB_IP>:8080`
* SABnzbd (Usenet downloads) — `http://<HOMELAB_IP>:8081`
* Prowlarr (indexer manager for Radarr/Sonarr) — `http://<HOMELAB_IP>:9696`
* Byparr (internal Cloudflare-challenge helper for Prowlarr via the
  FlareSolverr-compatible API, not published)
* Pi-hole (local DNS + DHCP + ad blocking) — web UI at
  `http://<HOMELAB_IP>:8083/admin`, DNS on `53/tcp+udp`, DHCP on `67/udp`
* Immich (Someday)

Seerr is internet-facing through the edge node (add a public DNS record for
`seerr.$DOMAIN` pointing at the edge VPS). Radarr, Sonarr, qBittorrent,
SABnzbd, and Prowlarr are LAN-only at Nginx (the same policy as the Pi-hole
admin UI); add them to the SNI allowlist in [vps/nginx.conf](vps/nginx.conf)
only if you intend to expose them remotely.
Radarr and Sonarr mount the whole `${JELLYFIN_MEDIA_DIR}` at `/data` so
imports from `/data/downloads` into `/data/movies` or `/data/tv` can be
hardlinks (no duplicate storage). qBittorrent and SABnzbd still use
`/downloads`, and Radarr/Sonarr have remote path mappings from `/downloads`
to `/data/downloads`.

Seerr runs behind Nginx with `trustProxy` and CSRF protection enabled;
authentication endpoints (`Seerr` auth API and Jellyfin login) are rate-limited
by Nginx. App config directories are kept private (`0700`, files `0600`) and
non-essential containers run with `no-new-privileges`.

### qBittorrent and ProtonVPN

qBittorrent runs in the network namespace of [gluetun](https://github.com/qdm12/gluetun)'s
`gluetun` container, which dials ProtonVPN over WireGuard and enforces a
kill switch: if the tunnel drops, qBittorrent has no network access. Only
qBittorrent uses this tunnel; the rest of the stack is unaffected.

1. In the Proton dashboard (**Account → VPN → WireGuard configuration**),
   generate a WireGuard config for a P2P server. Enable **NAT-PMP (Port
   Forwarding)** if you want a forwarded torrent port. Copy the `PrivateKey`
   value.
2. Set it in `local/.env`:
   ```dotenv
   PROTONVPN_WIREGUARD_PRIVATE_KEY=<PrivateKey from Proton>
   PROTONVPN_SERVER_COUNTRIES=United States
   ```
   The private key is valid for one year; re-generate/replace it from the
   Proton dashboard before it expires. `local/.env` is gitignored and
   included in backups.
3. Apply the stack changes on the home node:
   ```bash
   cd /opt/homelab/local
   docker compose up -d
   ```
   `docker compose up -d` recreates gluetun and qBittorrent after `.env`
   changes (a re-run of `provision.sh` also creates the config directories).
4. Verify the tunnel is up and qBittorrent is egressing through ProtonVPN:
   ```bash
   docker logs gluetun
   docker exec gluetun wget -qO- https://ipinfo.io/ip
   ```
   The IP should match a ProtonVPN server, not your home WAN address.
5. Open `https://qbittorrent.$DOMAIN` (or `http://<HOMELAB_IP>:8080`). The
   first-run temporary WebUI password is printed in `docker logs qbittorrent`.
6. In Radarr/Sonarr, add qBittorrent as a download client with host
   `qbittorrent`, port `8080`, and the shared `/downloads` path. (The name
   resolves to gluetun's network namespace, where qBittorrent listens.)

Optional port forwarding: if the Proton WireGuard key was generated with
NAT-PMP enabled, add `PROTONVPN_PORT_FORWARDING=on` to `local/.env` and
recreate gluetun. The forwarded port is logged by gluetun and written to
`/tmp/gluetun/forwarded_port` in the container; set qBittorrent's listening
port to that value (it can change when the tunnel reconnects).

## Local DNS and DHCP (Pi-hole)

Pi-hole runs on the home node and serves DNS *and DHCP* for the whole home
network, so traffic to hosted apps resolves to the home node and never
leaves the LAN. It also filters ads and trackers, forwarding unblocked
queries to Quad9 (9.9.9.9). Two constraints shape the design: the router's
own DHCP server must stay disabled (exactly one DHCP server per LAN), and
the home node itself is statically configured via netplan (provision.sh
writes it — see the runbook below), since it cannot lease an address from
the DHCP server running inside itself. While the
homelab is offline, no new client can join the LAN;
[local_recovery/](local_recovery/readme.md) holds the break-glass static-IP
tool and the full recovery playbook for that case.

* DNS: `53/tcp` and `53/udp`, served from the host's network stack (the
  container is host-networked; UFW scopes access to the LAN)
* DHCP: `67/udp` — DHCP is broadcast-based and cannot traverse Docker's
  bridge NAT, which is why the container runs with `network_mode: host`
  and `cap_add: NET_ADMIN` (dnsmasq's DHCP needs it for ARP injection;
  without it, neither DHCP nor DNS start)
* Web UI: `https://dns.$DOMAIN/admin` from LAN clients using Pi-hole for DNS
  (after the wildcard certificate is issued and Nginx is running)
* Direct access from the LAN: `http://<HOMELAB_IP>:8083/admin`
* Data: persisted in `local/.pihole/etc-pihole/` (gitignored)
* Config: `local/.env` (gitignored; created by provision.sh from
  [local/.env.example](local/.env.example))

Compose configures local DNS records for the hosted apps:

```text
dns.$DOMAIN       ->  HOMELAB_IP
jellyfin.$DOMAIN  ->  HOMELAB_IP
seerr.$DOMAIN     ->  HOMELAB_IP
radarr.$DOMAIN    ->  HOMELAB_IP
sonarr.$DOMAIN    ->  HOMELAB_IP
qbittorrent.$DOMAIN -> HOMELAB_IP
sabnzbd.$DOMAIN   ->  HOMELAB_IP
prowlarr.$DOMAIN  ->  HOMELAB_IP
```

Add future app records to `FTLCONF_dns_hosts` in [local/compose.yml](local/compose.yml).
Because this setting is managed by Compose, it is read-only in the Pi-hole UI;
remove any duplicate records previously added through Local DNS → Records.

### Upstream and listening mode

* Upstream DNS is set via `FTLCONF_dns_upstreams=9.9.9.9` in
  [local/compose.yml](local/compose.yml).
* `FTLCONF_dns_listeningMode=ALL` binds every host interface; the container
  is host-networked, and UFW is what scopes DNS to the LAN.
* The timezone is set via `TZ` in `local/.env`.
* Nginx serves the Pi-hole UI over HTTPS using the existing wildcard
  certificate; nginx (on the Docker bridge) reaches the host-networked web
  UI at `http://$HOMELAB_IP:8083`.

### DHCP

Pi-hole is the LAN's DHCP server (`FTLCONF_dhcp_active=true` in
[local/compose.yml](local/compose.yml)). Defaults suit the AT&T LAN
(192.168.1.0/24, router at 192.168.1.254): leases from 192.168.1.100 to
192.168.1.200 for 24 hours, with the router handed out as the clients'
default gateway. Override via `local/.env` (`PIHOLE_DHCP_START`,
`PIHOLE_DHCP_END`, `PIHOLE_DHCP_ROUTER`, `PIHOLE_DHCP_LEASETIME` — see
[local/.env.example](local/.env.example)). The home node's own addresses
(`HOMELAB_IP` and the diagnostic WiFi address) must sit outside the lease
range.

### Switching the LAN to Pi-hole DHCP

Order matters — out of order, you either strand the home node's address or
briefly run two DHCP servers:

1. **Provision the node — the static netplan is built in.** Among its last
   steps, provision.sh writes `/etc/netplan/99-homelab.yaml` for the active
   LAN interface — `HOMELAB_IP`, the auto-detected gateway, DNS `1.1.1.1` —
   and applies it. When the address is unchanged it applies via
   `netplan try` (confirm with ENTER; auto-rollback after 120s otherwise);
   when the address *changes* it applies directly, so a remote SSH session
   drops — reconnect to `HOMELAB_IP` once provisioning completes. It can
   also configure the diagnostic WiFi interface (its own static address,
   higher route metric), and reuses an existing WiFi block when
   regenerating. If the interface already holds `HOMELAB_IP` statically —
   however you configured it — provisioning leaves your networking alone.
   What it writes (ethernet primary, WiFi fallback):

   ```yaml
   network:
     version: 2
     ethernets:
       enx112233445566:
         dhcp4: false
         addresses: [192.168.1.166/24]
         routes:
           - {to: default, via: 192.168.1.254}
         nameservers:
           addresses: [1.1.1.1]
     wifis:
       wlp3s0:
         dhcp4: false
         addresses: [192.168.1.167/24]
         routes:
           # Higher metric: WiFi is the diagnostic fallback, not the primary.
           - {to: default, via: 192.168.1.254, metric: 200}
         nameservers:
           addresses: [1.1.1.1]
         access-points:
           "YourSSID":
             password: "wifi-password"
   ```

   Prefer to roll it by hand instead? Interface names come from `ip link`
   (USB ethernet is usually `enx…`, built-in `enp…`, WiFi `wl…`); write the
   YAML above to `/etc/netplan/99-homelab.yaml`, `sudo chmod 600` it (it
   holds the WiFi password), and apply with `sudo netplan try` — it
   auto-rolls-back if you don't confirm, which keeps a remote SSH session
   alive. Either way, the host resolves via `1.1.1.1`, deliberately not
   Pi-hole, so it never depends on its own containers for DNS.

2. **Disable the router's DHCP** — right before or right after
   provisioning: Pi-hole starts serving DHCP the moment the stack comes
   up, and two DHCP servers on one LAN race each other. AT&T gateway:
   `http://192.168.1.254` → Home Network settings → disable DHCP (or
   shrink the pool to nothing, depending on firmware). Also check that
   Pi-hole's lease range (default 192.168.1.100–200) doesn't cover the
   home node's own addresses or any other statically-configured device.

3. **Verify**: the Pi-hole web UI's DHCP page lists leases as clients
   renew (existing clients keep their old router-issued leases until those
   expire; toggling Wi-Fi or `nmcli con up "<connection>"` forces an
   immediate renewal), and on a client `resolvectl status` (or
   `/etc/resolv.conf`) shows `192.168.1.166` as the DNS server with the
   default route via `192.168.1.254`.

When the homelab comes back up after being offline, the router's DHCP is
still off — that's the design. If a machine can't get online because the
homelab is down, [local_recovery/](local_recovery/readme.md) is the
playbook.

## Customizing for your own homelab

All site-specific values live in `local/.env`, which provision.sh creates on
first run by prompting for each value (see "Provisioning the home node"
below):

* `DOMAIN` — your base domain. Nginx server names and cert paths
  ([local/nginx/templates/jellyfin.conf.template](local/nginx/templates/jellyfin.conf.template)),
  Jellyfin's published URL, and the TLS scripts all read it.
* `HOMELAB_IP` — the home node's static IP on the LAN. Pi-hole's DNS listener
  (port 53) binds to it.
* `JELLYFIN_MEDIA_DIR` — host directory holding the media library. Compose
  bind-mounts its `music/`, `movies/`, and `tv/` subdirectories into
  Jellyfin, mounts the whole parent at `/data` into Radarr and Sonarr (root
  folders `/data/movies` and `/data/tv`, allowing hardlink imports from
  `/data/downloads`), and mounts `downloads/` at `/downloads` into
  qBittorrent and SABnzbd; provision.sh creates them if missing. Point it at
  a dedicated drive or a NAS mount when you have one.
* `BACKUP_DIR` — where the daily state backup lands (see "Backups").
  Should be a different physical disk than the OS drive; the backup script
  refuses to write to the OS filesystem.
* Pi-hole DHCP settings (optional, commented out by default):
  `PIHOLE_DHCP_START`, `PIHOLE_DHCP_END`, `PIHOLE_DHCP_ROUTER`,
  `PIHOLE_DHCP_LEASETIME` — the lease range, the gateway option handed to
  clients, and the lease time in hours. Defaults suit 192.168.1.0/24 with
  the router at 192.168.1.254.
* `PROTONVPN_WIREGUARD_PRIVATE_KEY` — ProtonVPN WireGuard private key for
  qBittorrent's gluetun tunnel (see "qBittorrent and ProtonVPN").
* `PROTONVPN_SERVER_COUNTRIES` — ProtonVPN server country/region(s), comma
  separated (default `United States`).
* `PROTONVPN_PORT_FORWARDING` — optional `on` to request a NAT-PMP forwarded
  port from ProtonVPN (requires a key generated with NAT-PMP enabled).
* `RADARR_PASSWORD` / `SONARR_PASSWORD` — generated by provisioning when
  Forms authentication is enabled on those apps (existing passwords are kept).
* `QBITTORRENT_PASSWORD` — generated by provisioning for the qBittorrent
  WebUI admin account.
* `SABNZBD_PASSWORD` — generated by provisioning for the SABnzbd WebUI admin
  account (`admin`).
* `PROWLARR_PASSWORD` — generated by provisioning for the Prowlarr WebUI
  admin account (`stevo`).
* `TZ` — timezone for containers that honor it (Pi-hole, Seerr, Radarr,
  Sonarr, qBittorrent, gluetun).
* `PIHOLE_PASSWORD` — Pi-hole web UI password.

Local DNS records for the hosted apps are managed in Compose
(`FTLCONF_dns_hosts` in [local/compose.yml](local/compose.yml)), not in the
Pi-hole UI. TLS certs are issued via the Cloudflare API (see "TLS Cert
Workflow" below), so no manual DNS records are needed for cert issuance —
but public DNS records for internet-facing apps (`jellyfin.$DOMAIN` and
`seerr.$DOMAIN`) do need to point at the edge VPS's public IP for access
from outside the LAN. Leave them DNS-only (grey cloud) unless you
intentionally want Cloudflare proxying HTTPS for you. Keep `dns.$DOMAIN`
(the Pi-hole admin UI) and the LAN-only `radarr.$DOMAIN`, `sonarr.$DOMAIN`,
`qbittorrent.$DOMAIN`, `sabnzbd.$DOMAIN`, and `prowlarr.$DOMAIN` out of
public DNS: they are served LAN-only by the home Nginx config, which denies
tunnel clients and accepts only the home LAN subnet.

## Provisioning the home node

Clone the repo to a neutral, system-level location rather than a user home
directory such as `/opt/homelab`. The cert renewal systemd timer runs
[local/scripts/renew-and-reload.sh](local/scripts/renew-and-reload.sh) by absolute
path as root, so the checkout shouldn't depend on a user account:

```bash
sudo mkdir -p /opt/homelab
sudo chown "$USER:$USER" /opt/homelab
git clone git@github.com:themooserooster/homelab.git /opt/homelab
cd /opt/homelab/local
```

[local/provision.sh](local/provision.sh) is the only command you need to run.
It is idempotent — safe to re-run:

```bash
sudo ./provision.sh
```

On first run it prompts for the `local/.env` values listed under
"Customizing for your own homelab" (the file is written `600` and owned by
your user, so it's safe even though `/opt` directories are world-readable by
default), then:

1. Installs OpenSSH Server, UFW, and unattended-upgrades, and allows SSH and
   the app ports (53, 67/udp, 80, 443, 5055, 7878, 8080, 8081, 8083, 8096,
   8989, 9696, 51820/udp) from the connected LAN subnet, plus SSH, 80, 443,
   and 51820/udp from the Wireguard tunnel (`10.0.0.0/24`). DHCP (`67/udp`) is allowed from anywhere —
   DHCPDISCOVER arrives from 0.0.0.0 to the broadcast address, so it cannot
   be source-scoped. It also disables systemd-resolved's stub listener
   (freeing port 53 for the host-networked Pi-hole).
1. Hardens SSH to public-key-only auth (no root login). If your user's
   `authorized_keys` has no keys yet, provisioning prompts for them first —
   paste one public key per line (on the client: `ssh-keygen`, then the
   contents of `~/.ssh/id_ed25519.pub`), empty line to finish. If you decline
   and no keys exist, password auth is left enabled to avoid a lockout;
   re-running provision.sh after adding keys completes the hardening.
1. Installs Docker Engine and the compose plugin and adds your user to the
   `docker` group (takes effect on next login).
1. Installs `homelab-docker-user.service`, which scopes Docker-published
   ports to the LAN and Wireguard tunnel via `DOCKER-USER` iptables rules
   (tunnel access is limited to TCP 80/443 for the edge proxy)
   (Docker's port publishing bypasses UFW's INPUT chain) and reapplies
   them after each boot — iptables-persistent can't be used for this
   because it conflicts with ufw on current Ubuntu. Container egress
   (certbot, Jellyfin metadata, container-to-container) stays allowed;
   only new inbound connections from beyond the LAN/tunnel are dropped.
1. Creates the host directories the compose stack bind-mounts
   (`/etc/letsencrypt`, `$JELLYFIN_MEDIA_DIR/{music,movies,tv,downloads}`,
   and the Seerr/Radarr/Sonarr/qBittorrent/SABnzbd/Prowlarr config
   directories).
1. Installs `certbot-renew.timer` (via
   [local/scripts/install-cert-renew-timer.sh](local/scripts/install-cert-renew-timer.sh)),
   which runs `local/scripts/renew-and-reload.sh` twice daily for unattended
   cert renewal, and `homelab-compose-update.timer`, which applies container
   image updates every Sunday at 04:00 local time.
1. Installs `homelab-backup.timer`, which encrypts and copies the stack's
   state (Jellyfin, Pi-hole, Radarr, Sonarr, Seerr, qBittorrent, SABnzbd,
   and Prowlarr configs, Wireguard keys, certs, `local/.env`) to `BACKUP_DIR` daily at
   04:30 local time using `/etc/homelab-backup.key` (see "Backups" below).
1. Issues the initial TLS cert (see "TLS Cert Workflow" below): if
   `/etc/letsencrypt/cloudflare.ini` doesn't exist yet, it prompts for a
   Cloudflare API token (input hidden, file written root-only) and runs
   [local/scripts/issue-initial-cert.sh](local/scripts/issue-initial-cert.sh).
   Leave the prompt blank to skip issuance and do it later.
1. Makes the host static: writes `/etc/netplan/99-homelab.yaml` for the
   active LAN interface (`HOMELAB_IP`, the detected gateway, DNS
   `1.1.1.1`), optionally configures the diagnostic WiFi interface, and
   applies it — after all other interactive steps, since a changed address
   drops remote SSH sessions. Skipped when the interface already holds
   `HOMELAB_IP` statically.
1. Starts the Compose stack (`docker compose up -d`) and wires up the *arr
   stack via [local/scripts/configure-arr-stack.sh](local/scripts/configure-arr-stack.sh):
   sets persistent credentials stored in `local/.env`
   (`QBITTORRENT_PASSWORD`; `RADARR_PASSWORD`/`SONARR_PASSWORD` when enabling
   Forms auth), enables Forms auth on Radarr/Sonarr if it is still off, adds
   the `/data/movies` and `/data/tv` root folders and both qBittorrent
   (torrent) and SABnzbd (Usenet) download clients plus `/downloads` →
   `/data/downloads` remote path mappings, sets SABnzbd WebUI
   credentials/download paths/categories, connects Radarr/Sonarr to
   Prowlarr, enables Prowlarr auth if needed, adds Byparr as Prowlarr's
   FlareSolverr-compatible indexer proxy with the `byparr` tag, enables Seerr
   `trustProxy`/CSRF
   protection, connects Radarr/Sonarr to Seerr, and initializes Seerr if
   Jellyfin is already connected. It is idempotent and can be re-run manually. Daily unattended
   upgrades cover security and `-updates` packages; Samba (if installed) is
   hardened to SMB2.1+ with mandatory signing and app config directories are
   made owner-only.

After provisioning, the one remaining manual step is disabling the router's
DHCP server so Pi-hole is the LAN's only one (see "Switching the LAN to
Pi-hole DHCP" above) — the static netplan is part of provisioning itself. On
an already-switched network, provisioning brings up the full DNS + DHCP
stack directly.

## Provisioning the edge node

The edge VPS is Ubuntu LTS with a public IPv4 address. Its firewall (the
cloud provider's firewall and host UFW) must allow inbound `22/tcp`,
`80/tcp`, `443/tcp`, and `51820/udp`. Everything else can stay closed.

The edge stack lives in [vps/compose.yml](vps/compose.yml):

* `wireguard` — `linuxserver/wireguard`, host-networked so `wg0`
  (`10.0.0.2/24`) lives on the VPS host. Its only peer is the home node
  (`10.0.0.1/32`).
* `nginx` — host-networked, with [vps/nginx.conf](vps/nginx.conf) as the
  full Nginx config. It runs a `stream` proxy and forwards raw TCP on 80 and
  443 to `10.0.0.1:80` and `10.0.0.1:443` through the tunnel. It holds no
  certificates or secrets. HTTPS is SNI-filtered by an allowlist in
  `vps/nginx.conf` (currently `jellyfin.$DOMAIN` and `seerr.$DOMAIN`);
  other names — including `dns.$DOMAIN` and the LAN-only `radarr.$DOMAIN`,
  `sonarr.$DOMAIN`, `qbittorrent.$DOMAIN`, `sabnzbd.$DOMAIN`, and
  `prowlarr.$DOMAIN` — are rejected at the edge.
  Add new internet-facing apps to that map explicitly. `vps/provision.sh`
  validates and reloads Nginx on every run, so pulling an updated
  `vps/nginx.conf` and re-running it applies the allowlist change.

Provision the VPS:

1. On the **home node**, get its Wireguard public key (the local stack must
   already be running):

   ```bash
   docker exec wireguard wg show wg0 public-key
   ```

   If Wireguard isn't running yet, derive it from the private key in
   `local/wireguard/wg0.conf` with `wg pubkey`.

2. On the **edge VPS**, clone the repo to `/opt/homelab` and run the
   provisioning script as root:

   ```bash
   git clone git@github.com:themooserooster/homelab.git /opt/homelab
   cd /opt/homelab/vps
   sudo ./provision.sh
   ```

   [vps/provision.sh](vps/provision.sh) is idempotent. On first run it
   installs Docker and Wireguard tools, creates a non-root admin account
   (`homelab`, with sudo/docker access and the SSH keys copied from root),
   hardens SSH to key-only auth with root login disabled, enables UFW for
   `22/tcp`, `80/tcp`, `443/tcp`, and `51820/udp`, configures fail2ban for
   SSH and Docker log rotation, configures daily unattended upgrades for both
   security and `-updates` packages (matching the home node, without
   automatic reboot), creates the `edgewg` service user for the tunnel keys,
   validates/reloads Nginx, generates the edge keypair plus
   `vps/wireguard/wg0.conf` (service-user-only, gitignored), and starts the
   stack. It prompts for the home node's public key from step 1 and then
   prints the matching home-node peer block. For unattended runs pass
   `HOME_WG_PUBLIC_KEY` and optionally `EDGE_PUBLIC_IP` in the environment.

3. On the **home node**, add the peer block printed by the script to
   `local/wireguard/wg0.conf` (see
   [local/wireguard/wg0.conf.example](local/wireguard/wg0.conf.example)):

   ```ini
   [Peer]
   PublicKey = <edge_vps_public_key>
   AllowedIPs = 10.0.0.2/32
   Endpoint = <edge_vps_public_ip>:51820
   PersistentKeepalive = 25
   ```

   The local `[Interface]` must have `Address = 10.0.0.1/24` and its own
   `PrivateKey`. The local Wireguard container runs host-networked
   (`network_mode: host`) so `wg0` is on the home node and tunnel traffic can
   reach Nginx's published 80/443 ports; the tunnel CIDR is allowed through
   UFW and scoped to TCP 80/443 by the `DOCKER-USER` rules in
   `provision.sh`. Apply the change:

   ```bash
   cd /opt/homelab/local
   docker compose up -d wireguard
   ```

4. **DNS**: point the public app records (`jellyfin.$DOMAIN` and
   `seerr.$DOMAIN`) at the edge VPS's public IP address. Do **not** publish
   `dns.$DOMAIN`, `radarr.$DOMAIN`, `sonarr.$DOMAIN`,
   `qbittorrent.$DOMAIN`, `sabnzbd.$DOMAIN`, or `prowlarr.$DOMAIN`: those
   are LAN-only (their home Nginx templates allow only the local subnet and
   deny tunnel clients with 403).

Verify:

```bash
# On the edge VPS — a recent handshake with the home node's endpoint:
docker exec wireguard wg show

# On the home node — the edge's tunnel address should answer:
ping -c 3 10.0.0.2

# From outside the LAN:
curl -I https://jellyfin.$DOMAIN
curl -I https://seerr.$DOMAIN
```

Because the edge forwards TLS untouched, the home node's Nginx sees the
tunnel address (`10.0.0.2`) as the client IP. If real client IPs matter
later, add the PROXY protocol on the tunnel leg without changing how LAN
clients connect.

## TLS Cert Workflow (Docker)

Certs are issued via DNS-01 challenge through the **Cloudflare API** — no
manual DNS records, and renewals are fully unattended. Certbot is configured
for one-shot runs from [local/compose.yml](local/compose.yml) (using the
`certbot/dns-cloudflare` image), and unattended renewal is driven by the
host's `certbot-renew.timer`. This avoids granting the Certbot container
access to the Docker socket.

### One-time Cloudflare setup

1. In the Cloudflare dashboard (My Profile → API Tokens), create a token with
   the **Zone → DNS → Edit** permission, scoped to the zone for `DOMAIN`.
1. That's it — provision.sh prompts for the token during provisioning and
   stores it in `/etc/letsencrypt/cloudflare.ini` (root-only). If you skipped
   the prompt, store it manually:

  ```bash
  echo 'dns_cloudflare_api_token = <token>' | sudo tee /etc/letsencrypt/cloudflare.ini
  sudo chmod 600 /etc/letsencrypt/cloudflare.ini
  ```

  The token can edit your DNS records but nothing else — keep the file
  root-only.

### Issuing and renewing

Provisioning issues the initial cert automatically. Run these commands from
[local](local) only if you skipped issuance during provisioning or need to
re-issue:

1. Issue the initial cert (one-time) with DNS challenge. This wraps the
   Certbot run, verifies the cert files, starts Nginx, and makes sure
   unattended renewal is scheduled (installs the `certbot-renew.timer`
   systemd units if not already active). The email and domain are accepted
   via flags and prompted for if omitted; the domain prompt defaults to
   `DOMAIN` from `local/.env`:

  ```bash
  scripts/issue-initial-cert.sh --email you@example.com
  ```

  Or pass both explicitly:

  ```bash
  scripts/issue-initial-cert.sh --email you@example.com --domain your-domain.com
  ```

1. Unattended renewal is scheduled by `certbot-renew.timer`, which runs
   [local/scripts/renew-and-reload.sh](local/scripts/renew-and-reload.sh)
   twice daily. It's installed by the provisioning script and (re-)checked by
   the issue script; to install or refresh it manually, run:

  ```bash
  scripts/install-cert-renew-timer.sh
  ```

  Renewal is fully automatic — the Cloudflare plugin creates and removes the
  TXT challenge records via the API, and Nginx is reloaded only when the cert
  actually renewed.

1. Optional cron example (runs at 03:17 and 15:17 daily) — or use the systemd
   timer installed by [local/scripts/install-cert-renew-timer.sh](local/scripts/install-cert-renew-timer.sh)
   (called by the provisioning and cert-issue scripts):

  ```bash
  17 3,15 * * * /opt/homelab/local/scripts/renew-and-reload.sh >> /var/log/certbot-renew.log 2>&1
  ```

1. Confirm renewal checks in logs.

  ```bash
  tail -n 100 /var/log/certbot-renew.log
  ```

Nginx currently expects (with `DOMAIN` set in `local/.env`):

* Certificate: /etc/letsencrypt/live/$DOMAIN/fullchain.pem
* Private key: /etc/letsencrypt/live/$DOMAIN/privkey.pem

## Boot behavior

No systemd unit is needed for the stack. Containers start automatically when
the machine boots:

* The Docker Engine packages installed by the provisioning script enable
  `docker.service` by default on Ubuntu, so the daemon comes up at boot.
* `homelab-docker-user.service` runs after `docker.service` and reapplies
  the `DOCKER-USER` rules that scope Docker-published ports to the LAN and
  Wireguard tunnel — kernel iptables rules don't survive reboots.
* Every long-running service in [local/compose.yml](local/compose.yml)
  (jellyfin, wireguard, nginx, pihole, seerr, radarr, sonarr, gluetun,
  qbittorrent, sabnzbd, prowlarr, byparr) uses `restart: unless-stopped`, so the
  daemon restarts containers that were running before shutdown. No
  `docker compose up` is required after a reboot.

Notes:

* `unless-stopped` means a service you manually `docker compose stop` stays
  down across reboots.
* Nginx crash-loops until the initial cert exists (its config references
  `/etc/letsencrypt/live/$DOMAIN/`), which is why
  [local/scripts/issue-initial-cert.sh](local/scripts/issue-initial-cert.sh) starts
  nginx only after issuing the cert.
* Certbot is gated behind `profiles: [manual]`, so it never auto-starts; it
  runs one-shot via the scripts, driven by the host's `certbot-renew.timer`.

Verify on a running node:

```bash
docker inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}}' $(docker ps -aq)
systemctl is-enabled docker
```

## Automatic container updates

Container images in [local/compose.yml](local/compose.yml) and
[vps/compose.yml](vps/compose.yml) are pinned by digest so a rebuild or
redeploy cannot silently pull a different image. To update an image, bump
its digest in the Compose file, commit, and apply it (the weekly timer will
then pull the pinned digest and redeploy).

`homelab-compose-update.timer` runs
[local/scripts/update-compose-images.sh](local/scripts/update-compose-images.sh)
weekly on Sunday at 04:00 local time (with up to a five-minute randomized
delay). It pulls the pinned images for all Compose services, including the
manual-only Certbot image, then redeploys the default-profile services
without starting Certbot.
A redeploy can briefly interrupt the affected service; automatic rollback is
not configured.

Check the next run and review the last run's logs with:

```bash
systemctl list-timers homelab-compose-update.timer
sudo journalctl -u homelab-compose-update.service
```

Run an update immediately with:

```bash
sudo systemctl start homelab-compose-update.service
```

## Backups

`homelab-backup.timer` (installed by provisioning) runs
[local/scripts/backup-homelab-state.sh](local/scripts/backup-homelab-state.sh)
daily at 04:30 local time (with up to a five-minute randomized delay). It
briefly stops `jellyfin`, `pihole`, `radarr`, `sonarr`, `seerr`,
`qbittorrent`, `sabnzbd`, and `prowlarr` so their state is copied while
quiescent, then restarts them.
The restart also happens if the backup fails midway, so a broken backup
never leaves the stack down. Nginx, Wireguard, and gluetun don't need to be
stopped: they are stateless/configuration-only.

Each backup is a GPG-symmetric encrypted archive
(`backup-YYYYMMDD-HHMMSS.tar.gz.gpg`) containing:

* `jellyfin-config/` — `local/.jellyfin/config`: library database, users,
  watch state, metadata, and artwork (logs and transcode temporaries are
  excluded)
* `pihole-etc-pihole/` — `local/.pihole/etc-pihole`
* `radarr-config/` — `local/.radarr/config`
* `sonarr-config/` — `local/.sonarr/config`
* `seerr-config/` — `local/.seerr/config`
* `qbittorrent-config/` — `local/.qbittorrent/config`
* `sabnzbd-config/` — `local/.sabnzbd/config`
* `prowlarr-config/` — `local/.prowlarr/config`
* `wireguard/` — `local/wireguard` (tunnel private keys)
* `letsencrypt/` — `/etc/letsencrypt` (certs plus the Cloudflare API token)
* `env` — `local/.env`

Archives are root-only (`600`) and encrypted with AES-256 using the
root-only key at `/etc/homelab-backup.key` (generated by provisioning).
**Keep an offline copy of that key** — without it, backups cannot be
restored. The newest seven backups are kept; older ones are pruned. If
`BACKUP_DIR` resolves to the OS filesystem — which almost always means the
backup drive isn't mounted — the script fails loudly instead of silently
filling the system disk.

Check the schedule, trigger a run manually, and review the outcome:

```bash
systemctl list-timers homelab-backup.timer
sudo systemctl start homelab-backup.service
sudo journalctl -u homelab-backup.service
```

### Restoring

Stop the matching services first. Decrypt the chosen archive into a staging
directory, then copy the needed state back (`cp -a` preserves ownership and
permissions):

```bash
cd /opt/homelab/local
docker compose stop jellyfin pihole radarr sonarr seerr qbittorrent sabnzbd prowlarr
sudo mkdir -p /root/restore
sudo gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file /etc/homelab-backup.key \
  -d /mnt/media/homelab-backups/backup-20261209-043000.tar.gz.gpg |
  sudo tar -C /root/restore -xzf -
sudo rm -rf .jellyfin/config
sudo cp -a /root/restore/backup-20261209-043000/jellyfin-config .jellyfin/config
docker compose start jellyfin pihole radarr sonarr seerr qbittorrent sabnzbd prowlarr
```

The same pattern applies to the other components: `pihole-etc-pihole` →
`local/.pihole/etc-pihole`, `radarr-config` → `local/.radarr/config`,
`sonarr-config` → `local/.sonarr/config`, `seerr-config` →
`local/.seerr/config`, `qbittorrent-config` →
`local/.qbittorrent/config`, `sabnzbd-config` →
`local/.sabnzbd/config`, `prowlarr-config` →
`local/.prowlarr/config`, `wireguard` → `local/wireguard`,
`letsencrypt` → `/etc/letsencrypt`, and `env` → `local/.env`. These are
live databases, so always stop the matching service before copying state
back. And test a restore once — an untested backup is no backup at all.
