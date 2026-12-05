# unattended_upgrades

Automatic security updates on every apt-based LXC (#725), from the `apt_lxcs`
group in `inventory/homelab.yml`. The 2026-12-02 audit found only encode01 and
dropbox patching themselves; the other 15 had nothing.

What it does:

- installs `unattended-upgrades`
- `apt.conf.d/20auto-upgrades` turns on the daily list update and upgrade.
  Installing the package alone does neither
- `apt.conf.d/52unattended-upgrades-local` sets the overrides and leaves the
  packaged `50unattended-upgrades` stock: no automatic reboot, no mail,
  `unattended_upgrades_package_blacklist`, and on Debian security only
- a drop-in, `apt-daily-upgrade.timer.d/override.conf`, sets when it runs:
  `unattended_upgrades_on_calendar` (default 06:00) plus up to
  `unattended_upgrades_randomized_delay` (default 30m)
- `apt.conf.d/80acquire-timeouts` bounds every apt download on the host
  (#738): `Acquire::http::Timeout` and `Acquire::https::Timeout`
  (`unattended_upgrades_acquire_timeout`, default 30s without progress) and
  `Acquire::Retries` (`unattended_upgrades_acquire_retries`, default 3). It
  applies to anything that runs apt, not only unattended-upgrades. On
  2026-11-30 netdata-updater's daily `apt-get update` on dns01 stalled on a
  dead connection and held `/var/lib/apt/lists/lock` for 2.5 days, which
  blocked unattended-upgrades and an Ansible deploy

## What gets upgraded

- **Debian**: only `origin=Debian,codename=${distro_codename}-security,label=Debian-Security`.
  The stock list also takes `-updates` and point releases; set
  `unattended_upgrades_debian_security_only: false` to keep it.
- **Ubuntu**: the stock list, which is already security only
  (`${distro_codename}-security` and ESM).
- **Third-party repos are never upgraded** by these origins: docker,
  tailscale, mongodb, pgdg, jellyfin, and anything pinned from testing. Those
  stay manual. The blacklists in host_vars (jellyfin01, unifi, ollama01) are a
  backstop for packages that must only move by hand.

## Schedule

| host | time | delay |
|---|---|---|
| dns01 | 05:30 | none |
| dns02 | 07:00 | none |
| everything else | 06:00 | up to 30m |

dns01 and dns02 are the AdGuard pair, so they never upgrade in the same window.

Times are in each container's local zone. Most are on America/Chicago, but
mc03, ollama01 and pbx01 still run in UTC, so their 06:00 is midnight or 01:00
Central.

## Not covered

- pbx01 is not on the tailnet, so this role's files were copied onto it by
  hand on 2026-12-04 (see its note in the inventory). Re-copy them if the
  templates change.
- dropbox is configured by hand too (see its note in the inventory). It has
  automatic security updates but not `80acquire-timeouts`.
- alpine-it-tools has no apt.
- mc03 is covered: it sits directly under `apt_lxcs`, outside
  `minecraft_servers` (#740).
- The backlog of updates pending before this role was cleared by hand on
  2026-12-02, so the first run here only installs new fixes.

## Check it on a host

```
apt-config dump | grep -E 'Acquire::(http|https)::Timeout|Acquire::Retries'
unattended-upgrade --dry-run --debug 2>&1 | grep -E 'Allowed origins|Packages that will be upgraded'
systemctl list-timers apt-daily-upgrade.timer
tail /var/log/unattended-upgrades/unattended-upgrades.log
```
