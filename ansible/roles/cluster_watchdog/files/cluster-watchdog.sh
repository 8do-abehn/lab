#!/bin/bash
# cluster-watchdog: notice from OFF the cluster when the Flex-XG or the Proxmox
# nodes drop off the network (#525). Managed by Ansible (roles/cluster_watchdog).
#
# Why this exists: every other alert path in the lab runs on the cluster, so
# when the Flex-XG hangs the alerts die with it. It hung twice (#524, #769)
# and both times nobody knew for 14+ hours. In #769 the switch kept its links
# UP while forwarding nothing, so link state proves nothing; only an actual
# ping from another host answers "can anything reach the lab?".
#
# Alerts only on a CHANGE of status, never once per run: a status has to hold
# for FAIL_THRESHOLD runs in a row before it is reported, and recovery is
# reported once. All addresses and thresholds come from the config file, which
# Ansible renders from inventory/group_vars/cluster_watchdogs.yml.
set -euo pipefail

CONFIG="${CLUSTER_WATCHDOG_CONFIG:-/etc/cluster-watchdog.conf}"

# Defaults, overridden by the config file.
SWITCH_NAME="flex-xg"
SWITCH_ADDR=""
NODES=()
UPLINK_CHECKS=()
FAIL_THRESHOLD=2
RECOVER_THRESHOLD=1
PING_COUNT=3
PING_TIMEOUT=2
STATE_DIR="/var/lib/cluster-watchdog"
APPRISE_CONFIG="/etc/apprise.yml"
VANTAGE="lan"

log() { echo "$*"; }

if [[ ! -r "$CONFIG" ]]; then
    log "ERROR: config $CONFIG is missing or unreadable"
    exit 1
fi
# shellcheck source=/dev/null
source "$CONFIG"

if [[ ${#NODES[@]} -eq 0 ]]; then
    log "ERROR: no NODES in $CONFIG, nothing to watch"
    exit 1
fi

STATE_FILE="$STATE_DIR/state"
mkdir -p "$STATE_DIR"

# A slow round (every target timing out) must never overlap the next timer
# run, or two runs would race on the state file and double-alert.
exec 9>"$STATE_DIR/lock"
if ! flock -n 9; then
    log "Previous run still in progress, skipping"
    exit 0
fi

# ping exits 0 if at least one reply came back, so a single lost packet on a
# busy link does not count as down.
reachable() {
    ping -n -q -c "$PING_COUNT" -W "$PING_TIMEOUT" "$1" >/dev/null 2>&1
}

# If this host cannot reach the internet itself, every lab target fails too,
# and calling that a lab outage would be a lie. Skip the round without
# touching state, so a local blip neither alerts nor resets a streak.
if [[ ${#UPLINK_CHECKS[@]} -gt 0 ]]; then
    uplink_ok=false
    for addr in "${UPLINK_CHECKS[@]}"; do
        if reachable "$addr"; then
            uplink_ok=true
            break
        fi
    done
    if [[ "$uplink_ok" != true ]]; then
        log "This host's own uplink is down (${UPLINK_CHECKS[*]} unreachable); skipping this round"
        exit 0
    fi
fi

# --- Probe ------------------------------------------------------------------

nodes_up=()
nodes_down=()
for entry in "${NODES[@]}"; do
    name="${entry%%=*}"
    addr="${entry#*=}"
    if reachable "$addr"; then
        nodes_up+=("$name")
    else
        nodes_down+=("$name")
    fi
done

# "unchecked" when this vantage point has no path to the switch's management
# VLAN (pi-burg offsite, over the tailnet): its only route there would be the
# dns01 subnet router, which sits behind the very switch being checked.
switch_state="unchecked"
if [[ -n "$SWITCH_ADDR" ]]; then
    if reachable "$SWITCH_ADDR"; then
        switch_state="up"
    else
        switch_state="down"
    fi
fi

# --- Classify: which layer failed -------------------------------------------

total=${#NODES[@]}
down_count=${#nodes_down[@]}
down_list="${nodes_down[*]:-}"
up_list="${nodes_up[*]:-}"

if [[ $down_count -eq 0 && "$switch_state" != "down" ]]; then
    status="ok"
elif [[ $down_count -eq 0 ]]; then
    status="switch_down_nodes_up"
elif [[ $down_count -eq "$total" && "$switch_state" == "down" ]]; then
    status="switch_and_all_nodes_down"
elif [[ $down_count -eq "$total" && "$switch_state" == "up" ]]; then
    status="all_nodes_down_switch_up"
elif [[ $down_count -eq "$total" ]]; then
    status="all_nodes_down"
else
    # Name the nodes, so a second node failing mid-outage is a new status
    # and gets its own alert.
    status="nodes_down:${down_list// /,}"
fi

describe() {
    case "$1" in
        ok)
            echo "All nodes answer${SWITCH_ADDR:+ and $SWITCH_NAME answers}." ;;
        switch_down_nodes_up)
            echo "$SWITCH_NAME ($SWITCH_ADDR) does not answer, but every node does. The switch is forwarding, so this is its management plane or its address: it is on DHCP, so check whether it moved." ;;
        switch_and_all_nodes_down)
            echo "$SWITCH_NAME AND every node ($down_list) are unreachable. This is the #524/#769 pattern: the switch hung or lost power. Power-cycle its USB-C supply. Do NOT press reset (it wipes the per-port VLAN config)." ;;
        all_nodes_down_switch_up)
            echo "Every node ($down_list) is unreachable but $SWITCH_NAME answers. Look past the switch: node ports/VLAN 60, the ER-X routing to VLAN 60, or lab power (UPS)." ;;
        all_nodes_down)
            echo "Every node ($down_list) is unreachable over the $VANTAGE. $SWITCH_NAME is not checked from here. Most likely the Flex-XG hung (#524, #769), or the house internet or lab power is out. Needs someone on site." ;;
        nodes_down:*)
            echo "Unreachable: $down_list. Still answering: ${up_list:-none}${SWITCH_ADDR:+, $SWITCH_NAME $switch_state}. Other nodes answering rules out the switch; check that node (power, hang, its NIC)." ;;
    esac
}

# --- State ------------------------------------------------------------------
# alerted:     the status last reported (starts as ok, so a first run during
#              an outage still alerts once the threshold is met)
# alerted_at:  epoch when that was reported, for the outage duration
# pending:     the status seen on the last run(s)
# streak:      how many runs in a row pending has held
# down_streak: how many runs in a row were not ok, whatever the status. The
#              first DOWN alert counts this, not streak: a flapping outage
#              (all down, then two nodes, then all again) changes status every
#              run, so streak would never reach the threshold and a real
#              outage would never be reported.

alerted="ok"
alerted_at=0
pending="ok"
streak=0
down_streak=0
if [[ -r "$STATE_FILE" ]]; then
    while IFS='=' read -r key value; do
        case "$key" in
            alerted) alerted="$value" ;;
            alerted_at) alerted_at="$value" ;;
            pending) pending="$value" ;;
            streak) streak="$value" ;;
            down_streak) down_streak="$value" ;;
        esac
    done < "$STATE_FILE"
fi
[[ "$streak" =~ ^[0-9]+$ ]] || streak=0
[[ "$alerted_at" =~ ^[0-9]+$ ]] || alerted_at=0
[[ "$down_streak" =~ ^[0-9]+$ ]] || down_streak=0

if [[ "$status" == "$pending" ]]; then
    streak=$((streak + 1))
else
    pending="$status"
    streak=1
fi
if [[ "$status" == "ok" ]]; then
    down_streak=0
else
    down_streak=$((down_streak + 1))
fi

save_state() {
    # Write then rename, so a crash mid-write never leaves a half file that
    # would reset an ongoing outage to "ok" and re-alert it.
    local tmp="$STATE_FILE.tmp"
    printf 'alerted=%s\nalerted_at=%s\npending=%s\nstreak=%s\ndown_streak=%s\n' \
        "$alerted" "$alerted_at" "$pending" "$streak" "$down_streak" > "$tmp"
    mv "$tmp" "$STATE_FILE"
}

notify() {
    local title="$1" body="$2"
    if ! command -v apprise >/dev/null 2>&1 || [[ ! -r "$APPRISE_CONFIG" ]]; then
        log "ERROR: cannot alert, apprise or $APPRISE_CONFIG is missing"
        return 1
    fi
    # Output goes to the journal: a failed send is the one time we need to
    # know why (bad token, provider down), and it is silent otherwise.
    apprise --config "$APPRISE_CONFIG" -t "$title" -b "$body"
}

host="$(hostname)"
now="$(date +%s)"
log "status=$status streak=$streak down_streak=$down_streak alerted=$alerted up=[$up_list] down=[$down_list] switch=$switch_state"

if [[ "$status" == "$alerted" ]]; then
    save_state
    exit 0
fi

# Leaving ok counts any run of failures; moving between two outage statuses,
# or back to ok, needs that exact status to hold, so a flap does not spam.
threshold=$FAIL_THRESHOLD
held=$streak
if [[ "$status" == "ok" ]]; then
    threshold=$RECOVER_THRESHOLD
elif [[ "$alerted" == "ok" ]]; then
    held=$down_streak
fi
if [[ $held -lt $threshold ]]; then
    save_state
    exit 0
fi

if [[ "$status" == "ok" ]]; then
    mins=$(( (now - alerted_at) / 60 ))
    title="Lab RECOVERED: cluster reachable again"
    body="$(describe ok)
Was: $alerted (reported ${mins} min ago).
Checked from $host over the $VANTAGE at $(date)."
elif [[ "$alerted" == "ok" ]]; then
    title="Lab DOWN: $status"
    body="$(describe "$status")
Failed $down_streak checks in a row. Checked from $host over the $VANTAGE at $(date)."
else
    title="Lab outage CHANGED: $status"
    body="$(describe "$status")
Was: $alerted. Checked from $host over the $VANTAGE at $(date)."
fi

# Record the new status only once the alert actually went out, so a failed
# send (mail provider hiccup) is retried next run instead of being lost.
if notify "$title" "$body"; then
    log "Alert sent: $title"
    alerted="$status"
    alerted_at="$now"
    save_state
else
    log "ERROR: alert failed to send, will retry next run: $title"
    save_state
    exit 1
fi
