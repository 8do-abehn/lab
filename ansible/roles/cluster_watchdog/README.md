# cluster_watchdog

Off-cluster dead-man alert for the USW-Flex-XG and the Proxmox nodes (#525).

The Flex-XG has hung twice (#524, #769) and taken the whole cluster off the
network for 14+ hours each time without anyone noticing, because every other
alert in the lab runs on the cluster. In #769 the switch kept its links up, so
link state is useless. This role runs a ping check from a host that is not
behind the switch and alerts through Apprise.

## What it does

`/usr/local/sbin/cluster-watchdog`, run by `cluster-watchdog.timer` every 5 min:

1. Pings `cluster_watchdog_uplink_checks` (1.1.1.1, 8.8.8.8). If none answer,
   this host is the one offline: the round is skipped and state is untouched.
2. Pings each node, and the switch if `cluster_watchdog_switch_address` is set.
   A target is up if any of 3 pings is answered.
3. Classifies the result:

   | status | meaning |
   |---|---|
   | `ok` | every node (and the switch, if checked) answers |
   | `switch_and_all_nodes_down` | switch and every node silent: the #524/#769 pattern |
   | `all_nodes_down_switch_up` | switch answers, no node does: look past the switch |
   | `all_nodes_down` | every node silent, switch not checked from here |
   | `nodes_down:pve02,...` | some nodes silent, the rest answer: not the switch |
   | `switch_down_nodes_up` | switch management silent, nodes fine (it is on DHCP: did it move?) |

4. Alerts only when the status changes:
   - `Lab DOWN` once any outage status has held for
     `cluster_watchdog_fail_threshold` runs in a row (default 2, so ~10 min).
     The outage counts even if its status changes between runs, so a flapping
     outage is still reported.
   - `Lab outage CHANGED` (e.g. all down, then only one node left down) once
     the new status has held for that many runs.
   - `Lab RECOVERED` after `cluster_watchdog_recover_threshold` ok runs
     (default 1).

   A failed send is not recorded, so it is retried on the next run, and
   Apprise's error output lands in the journal.

State lives in `/var/lib/cluster-watchdog/state`. Logs go to the journal.

## Vantage point: `cluster_watchdog_via`

| value | pings | switch checked? |
|---|---|---|
| `lan` | nodes' VLAN 60 IPs, Flex-XG management IP | yes |
| `tailnet` | nodes' Tailscale IPs | no |

pi-burg is off site since Nov 2026 and has no route to 10.150.x, so it runs
`tailnet`. It can then say "all nodes" vs "one node", but not whether the switch
itself is up: its only path to VLAN 10 would be the dns01 subnet router, which
is behind the switch. A full-cluster alert from it also cannot tell a hung
switch from a house internet or power outage. All of those need someone on site.

## Alerts

Reuses `/etc/apprise.yml`, written by `roles/smart_monitoring` from
`vault_backup_apprise_urls`, which already runs on `backup_servers`. The role
fails early if that file is missing. It renders no secrets of its own.

## Deploy and test

```bash
cd ansible
ansible-playbook site.yml --tags cluster_watchdog -l pi-burg --check --diff
ansible-playbook site.yml --tags cluster_watchdog -l pi-burg   # from main only
```

On the host:

```bash
systemctl start cluster-watchdog.service; journalctl -u cluster-watchdog -n 5
systemctl list-timers cluster-watchdog.timer
cat /var/lib/cluster-watchdog/state
```

To test the alert path without an outage, point the script at a config with an
unreachable node and a throwaway state dir, and run it twice:

```bash
sed -e 's|^STATE_DIR=.*|STATE_DIR=/tmp/cw-test|' \
    -e 's|^NODES=(|NODES=(\n    "fake=192.0.2.1"|' /etc/cluster-watchdog.conf > /tmp/cw-test.conf
for i in 1 2; do CLUSTER_WATCHDOG_CONFIG=/tmp/cw-test.conf cluster-watchdog; done
rm -rf /tmp/cw-test /tmp/cw-test.conf
```

The second run sends `Lab DOWN: nodes_down:fake`.
