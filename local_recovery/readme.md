# LAN recovery: manual static IP

Break-glass tooling for the day Pi-hole (on the homelab) is the network's
DHCP server and the homelab goes offline: the gateway's DHCP is off, client
leases expire, and household machines can no longer get an address — but
the AT&T gateway's web UI at `http://192.168.1.254` is still very much
alive. This directory holds the tool that puts one machine back on the
network so you can log in and re-enable the gateway's DHCP.

## The tool

`Set-RecoveryIp.ps1` — cross-platform PowerShell (Windows 10/11, Ubuntu
desktop with NetworkManager). It assigns a static IPv4 — default
`192.168.1.50/24`, gateway `192.168.1.254` (the AT&T gateway), DNS
`1.1.1.1` — chosen deliberately: `.50` sits below the typical AT&T DHCP
pool (~`192.168.1.64`+) so it can't collide with leases once DHCP returns,
and `1.1.1.1` keeps the rescue machine's internet working by name while
you fix things. `-Undo` puts the machine back exactly the way it was
(usually: DHCP/automatic).

## Usage

```powershell
# Apply (defaults)
pwsh ./Set-RecoveryIp.ps1

# Custom address, extra DNS
pwsh ./Set-RecoveryIp.ps1 -IPAddress 192.168.1.60 -DnsServers 1.1.1.1,9.9.9.9

# Multiple adapters/connections up? Pick one explicitly (Windows adapter
# name, or a NetworkManager connection name / device name)
pwsh ./Set-RecoveryIp.ps1 -Connection 'Wi-Fi'

# Back out (once gateway DHCP is re-enabled)
pwsh ./Set-RecoveryIp.ps1 -Undo

# Undo when the state file is gone — force a connection back to DHCP
pwsh ./Set-RecoveryIp.ps1 -Undo -Connection 'Wi-Fi'
```

Notes:

* Windows: the built-in `powershell.exe` (5.1) works too — PowerShell 7
  isn't required.
* Linux uses `nmcli` (NetworkManager). If it fails with a permissions
  error, re-run with `sudo pwsh ./Set-RecoveryIp.ps1` — and run `-Undo`
  the same way, since apply and undo must see the same state file.
* On netplan/systemd-networkd systems (e.g. Ubuntu Server), the script
  says so and you'll need the manual fallback below.
* State: each apply records the previous IPv4 configuration in
  `~/.homelab-ip-recovery.json`; `-Undo` restores it and deletes the file.
  One apply, one undo — a second apply is refused until the state is
  cleared.
* Only IPv4 is touched; IPv6 configuration is left alone.

## The full recovery playbook

1. Run the script on any household machine.
2. Browse to `http://192.168.1.254` and log in (device access code on the
   unit's sticker, unless you set a custom password).
3. Re-enable the gateway's DHCP (or restore its pool range).
4. Run `-Undo` on the rescue machine so it's back on DHCP like the rest.
5. Toggle Wi-Fi off/on on devices that still have dead DNS (their leases
   point at the offline Pi-hole).
6. When the homelab comes back: turn one of the two DHCP servers off
   again — never leave both running.

Nuclear option, if the gateway UI itself is unreachable or the login is
lost: the gateway's factory reset button restores DHCP-on-by-default, at
the cost of re-entering Wi-Fi credentials on every device.

## Keep it available

The script is useless if the only copy lives in a repo you can't reach
while DNS is down. It's a client-side tool — nothing here runs on the
homelab — so stash a copy somewhere each household machine can get to
offline: a clone on the machine itself, a USB stick, or cloud storage.
Once one machine is in recovery mode with working DNS, it can fetch the
repo again for the others.

## Manual fallback (no script)

Windows: Settings → Network & Internet → (adapter) → IP assignment →
Edit → Manual → IPv4 on — address `192.168.1.50`, subnet `255.255.255.0`
(prefix `24`), gateway `192.168.1.254`, DNS `1.1.1.1`.

Ubuntu desktop: Settings → Network → gear on the connection → IPv4 →
Manual — same values. Or from a terminal:

```bash
nmcli con mod "CONNECTION" ipv4.method manual \
  ipv4.addresses 192.168.1.50/24 ipv4.gateway 192.168.1.254 ipv4.dns 1.1.1.1
nmcli con up "CONNECTION"
```

Either way, remember to switch the machine back to automatic once the
gateway's DHCP is on again, or the manually-set address may conflict with
a lease months later.
