# My Homelab Setup

## The Intent

The idea here is to have a basic but secure homelab setup that can be accessed in the local home network without traversing the wider internet, but is available through an inexpensive thin proxy when away from home.

The homelab itself should use as "vanilla" an open source tech stack as possible. To that end, it assumes Ubuntu Server LTS as the base host environment (headless), Docker to contain all the applications with as little changes to the Ubuntu host environment as possible. Nginx will be used to host all the applications and Certbot from Let's Encrypt will create and maintain the HTTPS certs.

* Two nodes:
  1. The "home" node located on premises in the house, which hosts all the applications in docker containers, creates and updates the HTTPS/SSL certs in a host level cron job, and serves local DNS and DHCP on the home network so all home network traffic going to hosted applications doesn't have to leave the home network and consume edge node bandwidth. All hosted applications will be at `https://<app>.$DOMAIN` (see `DOMAIN` in `local/.env`).
  2. The "edge" node, a lightweight VPS in a major cloud provider (DigitalOcean) that forwards network traffic to the "home" node for it to handle. The edge node should not use or rely on a VPN connection between clients and the edge node. The edge node leverages all the security features of the cloud provider.
* A Wireguard VPN connecting the two nodes. The edge node should forward all legitimate traffic to the home node via the Wireguard VPN connection.
  * I don't have an opinion on how the two nodes should establish the wireguard.

## Architecture

This homelab setup has two main parts:

* The local server where all the fun happens
* The VPS to safely (I hope) expose it to the internet

...And a Wireguard VPN tunnel to link the two.

## Apps

All apps are reachable from the LAN on their default ports (Jellyfin is
Docker-published and bound to `HOMELAB_IP`; Pi-hole runs host-networked —
see "Local DNS and DHCP" below), in addition to the HTTPS reverse proxy at
`https://<app>.$DOMAIN`:

* Jellyfin — `http://<HOMELAB_IP>:8096`
* Pi-hole (local DNS + DHCP + ad blocking) — web UI at
  `http://<HOMELAB_IP>:8083/admin`, DNS on `53/tcp+udp`, DHCP on `67/udp`
* Immich (Someday)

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
* `JELLYFIN_MEDIA_DIR` — host directory holding Jellyfin's media. Compose
  bind-mounts its `music/`, `movies/`, and `tv/` subdirectories into the
  container, and provision.sh creates them if missing. Point it at a
  dedicated drive or a NAS mount when you have one.
* `BACKUP_DIR` — where the daily state backup lands (see "Backups").
  Should be a different physical disk than the OS drive; the backup script
  refuses to write to the OS filesystem.
* Pi-hole DHCP settings (optional, commented out by default):
  `PIHOLE_DHCP_START`, `PIHOLE_DHCP_END`, `PIHOLE_DHCP_ROUTER`,
  `PIHOLE_DHCP_LEASETIME` — the lease range, the gateway option handed to
  clients, and the lease time in hours. Defaults suit 192.168.1.0/24 with
  the router at 192.168.1.254.
* `TZ` — timezone for containers that honor it (Pi-hole).
* `PIHOLE_PASSWORD` — Pi-hole web UI password.

The only other place to update is the local DNS records you add in the
Pi-hole UI. TLS certs are issued via the Cloudflare API (see "TLS Cert
Workflow" below), so no manual DNS records are needed for cert issuance.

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
   the app ports (67/udp, 80, 443, 53, 8083, 8096, 51820/udp) from the
   connected LAN subnet, plus SSH, 80, 443, and 51820/udp from the Wireguard
   tunnel (`10.0.0.0/24`). DHCP (`67/udp`) is allowed from anywhere —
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
   (Docker's port publishing bypasses UFW's INPUT chain) and reapplies
   them after each boot — iptables-persistent can't be used for this
   because it conflicts with ufw on current Ubuntu. Container egress
   (certbot, Jellyfin metadata, container-to-container) stays allowed;
   only new inbound connections from beyond the LAN/tunnel are dropped.
1. Creates the host directories the compose stack bind-mounts
   (`/etc/letsencrypt`, `$JELLYFIN_MEDIA_DIR/{music,movies,tv}`).
1. Installs `certbot-renew.timer` (via
   [local/scripts/install-cert-renew-timer.sh](local/scripts/install-cert-renew-timer.sh)),
   which runs `local/scripts/renew-and-reload.sh` twice daily for unattended
   cert renewal, and `homelab-compose-update.timer`, which applies container
   image updates every Sunday at 04:00 local time.
1. Installs `homelab-backup.timer`, which copies the stack's state (Jellyfin
   config, Pi-hole data, Wireguard keys, certs, `local/.env`) to `BACKUP_DIR`
   daily at 04:30 local time (see "Backups" below).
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
1. Starts the Compose stack (`docker compose up -d`).

After provisioning, the one remaining manual step is disabling the router's
DHCP server so Pi-hole is the LAN's only one (see "Switching the LAN to
Pi-hole DHCP" above) — the static netplan is part of provisioning itself. On
an already-switched network, provisioning brings up the full DNS + DHCP
stack directly.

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
  (jellyfin, wireguard, nginx, pihole) uses `restart: unless-stopped`, so the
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

`homelab-compose-update.timer` runs
[local/scripts/update-compose-images.sh](local/scripts/update-compose-images.sh)
weekly on Sunday at 04:00 local time (with up to a five-minute randomized
delay). It pulls images for all Compose services, including the manual-only
Certbot image, then redeploys the default-profile services without starting
Certbot.
An updated image can briefly interrupt the affected service; automatic
rollback is not configured.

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
briefly stops `jellyfin` and `pihole` — both run SQLite databases — so their
state is copied while quiescent, then restarts them. The restart also
happens if the backup fails midway, so a broken backup never leaves the
stack down. Nginx and Wireguard don't need to be stopped: one is stateless
and the other's config doesn't change at runtime.

What lands in `BACKUP_DIR` (default `/mnt/media/homelab-backups`, which
should be a different physical disk than the OS drive):

* `jellyfin-config/` — `local/.jellyfin/config`: library database, users,
  watch state, metadata, and artwork (logs and transcode temporaries are
  excluded)
* `pihole-etc-pihole/` — `local/.pihole/etc-pihole`
* `wireguard/` — `local/wireguard` (tunnel private keys)
* `letsencrypt/` — `/etc/letsencrypt` (certs plus the Cloudflare API token)
* `env` — `local/.env`

Backups are plain timestamped directories (`backup-YYYYMMDD-HHMMSS/`),
root-only (`700`/`600`) since they contain secrets. The newest seven are
kept; older ones are pruned. A directory without `BACKUP_INFO.txt` is an
incomplete/failed run and is safe to delete. If `BACKUP_DIR` resolves to
the OS filesystem — which almost always means the backup drive isn't
mounted — the script fails loudly instead of silently filling the system
disk.

Check the schedule, trigger a run manually, and review the outcome:

```bash
systemctl list-timers homelab-backup.timer
sudo systemctl start homelab-backup.service
sudo journalctl -u homelab-backup.service
```

### Restoring

Stop the matching services first, remove the current state, and copy a
backup over it (`cp -a` preserves ownership and permissions):

```bash
cd /opt/homelab/local
docker compose stop jellyfin pihole
sudo rm -rf .jellyfin/config
sudo cp -a /mnt/media/homelab-backups/backup-20261209-043000/jellyfin-config .jellyfin/config
docker compose start jellyfin pihole
```

The same pattern applies to the other components: `pihole-etc-pihole` →
`local/.pihole/etc-pihole`, `wireguard` → `local/wireguard`,
`letsencrypt` → `/etc/letsencrypt`, and `env` → `local/.env`. These are
live databases, so always stop the matching service before copying state
back. And test a restore once — an untested backup is no backup at all.
