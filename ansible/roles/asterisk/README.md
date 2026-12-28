# asterisk

The kids' home phone (#683). A touchtone phone plugs into a Grandstream HT802
ATA on the LAN, which registers to Asterisk on pbx01 (LXC 3019, VLAN 70,
HA-managed). Parents use softphones that reach pbx01 over Tailscale.

Asterisk itself is built from source by hand, because Debian 13 has no
`asterisk` package. This role manages everything after that:

- `asterisk.service` (upstream's unit with `Type=simple`, since this build has
  no libsystemd to send READY)
- `pjsip.conf`: one endpoint per phone in `asterisk_extensions`, passwords from
  the vault, no anonymous endpoint. The kids' extension only accepts the LAN
  in `permit`
- `extensions.conf`: the dialplan (below)
- `rtp.conf`: audio on UDP 10000-10100 so a Tailscale grant can name it
- `modules.conf`: basic-pbx's explicit module list plus `app_system` (the 911
  alert), `codec_alaw` and `res_clioriginate` (test calls). autoload stays off
- `logger.conf`: errors and warnings to `/var/log/asterisk/messages`
- `pbx-alert` + `/etc/asterisk/apprise.yml`: an Apprise alert, sent as the
  asterisk user, to the same target as the backup and SMART alerts

Phones, speed dials and passwords live in `inventory/group_vars/phone_servers.yml`
and `vault.yml`.

## What the kids' phone can do

| Dial | Result |
|---|---|
| A single digit | Speed dial, from `vault_asterisk_speed_dials` (below) |
| A parent's extension | Rings that parent |
| `911` | Trunk on: real 911 with the home number and its E911 address, plus an Apprise alert. Trunk off: "use a cell phone to call 911" twice and the alert. **Without the trunk it does not reach 911.** |
| `1 555 555 0911` | Trunk on only: voip.ms's E911 test line, which plays back the caller ID and whether 911 from it would go through |
| A family number (10 or 11 digits) | Trunk on only: calls out with the home number as caller ID |
| Anything else | "Your call cannot be completed as dialed" |

Quiet hours (`asterisk_quiet_hours`, default 20:00-07:00) stop calls to the
kids' phone from ringing; the caller hears "is unavailable". Parents ring
through regardless while `asterisk_quiet_hours_parents_bypass` is true (the
default), so in practice quiet hours apply to outside family callers.

## Speed dials

The targets are family names, so the map is in `vault.yml`, not `group_vars`:

```yaml
vault_asterisk_speed_dials:
  "1": ["family:<label>"]              # a name in vault_asterisk_family_numbers
  "2": ["101"]                         # an extension
  "0": ["family:<label>", "101"]       # several ring at once, first to answer wins
```

Quote the digits. The role fails if a target does not exist.

## Outside line (SIP trunk, #757)

`asterisk_trunk_enabled: true` turns on a voip.ms trunk. pbx01 registers out
to `asterisk_trunk_server` (no port forward), and only that server is accepted
for inbound calls.

- **Outbound:** the kids may dial only `asterisk_family_numbers`; parents may
  dial any US number (`asterisk_parents_dial_out`). The voip.ms sub-account must
  have international calling disabled.
- **Inbound:** a caller whose number is in `asterisk_family_numbers` rings the
  kids' phone (quiet hours apply); anyone else hears "is unavailable".
- **911 and the E911 test line (15555550911):** out through the trunk with the home number as caller ID, so the
  dispatcher gets the E911 address registered at voip.ms. Test with
  1 555 555 0911 after any change to the number or address, never with 911.

Secrets and personal data stay in `vault.yml` (the repo is public):

```yaml
vault_voipms_username: "<sub-account, e.g. 123456_pbx01>"
vault_voipms_password: "<sub-account password>"
vault_voipms_did: "<10-digit number with the E911 address>"
vault_asterisk_family_numbers:
  - {name: Grandma, number: "<10 digits>"}
```

The dialplan and SIP config tasks are `no_log`, because they render these
values and CI's `--check --diff` log is public.

**voip.ms side:** fund the account and turn on auto-recharge (a $0 balance can
stop 911); order the DID per-minute on the chosen POP; register the E911
address on it; create a sub-account (username/password auth, international
off, caller ID = the DID); route the DID to that sub-account.

**If calls connect but audio is one-way:** pbx01 is behind the router's NAT and
advertises its private address. Check the router has no SIP ALG mangling
packets, then consider `external_media_address` on the transport.

## Voice assistant (#759)

`asterisk_voice_assistant` adds an extension (200) that hands the call to the
AudioSocket service on ollama01, only for `allowed_callers`. It loads
`res_audiosocket` and `app_audiosocket`.

The ATA waits for its inter-digit timeout (about 4 s) before sending a single
digit. To make speed dials instant, add `1|2|0` to the start of the HT802's
Dial Plan for port 1, for example `{ 1 | 2 | 0 | x+ | *x+ }`.

## 911

Without the trunk, 911 cannot work. The dialplan makes sure it never fails
silently: the caller hears a message and the parents get an alert.

The message is `files/no-911.wav`, deployed to `sounds/en/custom/`. It was made
with macOS text-to-speech; to change the wording, regenerate it in the same
format (8 kHz, mono, 16-bit) and redeploy:

```bash
say -v Samantha -r 150 -o files/no-911.wav --file-format=WAVE --data-format=LEI16@8000 "This phone cannot call 9 1 1. Please use a cell phone to call 9 1 1. A grown-up has been told that you tried."
```

Real 911 needs a SIP trunk with E911 and a registered address (#757).
Even then it fails in a power or internet outage, so keep a charged cell phone
nearby: US carriers connect 911 from any working cell phone, plan or not.

## Bootstrap (once, by hand)

pbx01 was created with `pct create` on pve03 from the Debian 13 template:
unprivileged, `nesting=1`, 4 GB on `rbd-ssd`, 512 MB, `vmbr0` with `tag=70`
(untagged on pve03 is VLAN 60, management), DHCP, nameservers 1.1.1.1 8.8.8.8,
then `ha-manager add ct:3019`.

### Build Asterisk

Inside the container, as root. Build with 2 GB of RAM, then drop back to 512 MB
(`pct set 3019 --memory 2048`, build, `pct set 3019 --memory 512`).

```bash
apt-get install -y build-essential pkg-config curl libedit-dev uuid-dev libjansson-dev libxml2-dev libsqlite3-dev libsrtp2-dev libssl-dev
mkdir -p /usr/src/asterisk && cd /usr/src/asterisk
base=https://downloads.asterisk.org/pub/telephony/asterisk
curl -fsSLO $base/asterisk-22-current.tar.gz && curl -fsSLO $base/asterisk-22-current.sha256
echo "$(cut -d' ' -f1 asterisk-22-current.sha256)  asterisk-22-current.tar.gz" | sha256sum -c -
tar xzf asterisk-22-current.tar.gz && cd asterisk-22.*/
./configure --with-pjproject-bundled && make menuselect.makeopts && make -j2
make install && make basic-pbx && make install-logrotate
useradd --system --home /var/lib/asterisk --shell /usr/sbin/nologin asterisk
chown -R asterisk:asterisk /etc/asterisk /var/lib/asterisk /var/log/asterisk /var/spool/asterisk
sed -i -E 's/^;?runuser *=.*/runuser = asterisk/; s/^;?rungroup *=.*/rungroup = asterisk/' /etc/asterisk/asterisk.conf
```

22 is the LTS branch. `make basic-pbx` lays down a working base config; this
role then replaces `pjsip.conf`, `extensions.conf` and `rtp.conf`.

### Tailscale

1. In the admin console, add `tag:phone` to `tagOwners` and allow `tag:ci` to
   SSH to `tag:phone`. Grant the parents' devices UDP `5060` and
   `10000-10100` to `tag:phone`.
2. On pve03, give the container a TUN device (`/etc/pve/lxc/3019.conf`):
   `lxc.cgroup2.devices.allow: c 10:200 rwm` and
   `lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file`, then
   restart it.
3. In the container: install Tailscale (`curl -fsSL https://tailscale.com/install.sh | sh`;
   if that leaves a deb822 `tailscale.sources`, delete it, see #610) and run
   `tailscale up --hostname=pbx01 --advertise-tags=tag:phone --ssh`
   (interactive login; the tag disables key expiry).

### Vault

```yaml
vault_asterisk_sip_passwords:
  "100": "<random, 16+ chars>"
  "101": "<random, 16+ chars>"
  "102": "<random, 16+ chars>"
```

Then deploy `--tags tailscale,asterisk --limit pbx01`.

## Phones

**HT802, port 1** (Port Settings > FXS Port 1): SIP server `pbx01`'s LAN
address, SIP user ID and authenticate ID `100`, the vault password. Port 2 is
spare for a second phone (add extension 103).

**Softphones** (Linphone, Groundwire, Zoiper): domain = pbx01's Tailscale
name, username = the extension, UDP. The phone must be on the tailnet. iOS
suspends SIP apps in the background, so pick one with push notifications and
test that it rings when locked.

## Upgrading Asterisk

There is no package, so a security release means rebuilding: repeat
"Build Asterisk" with the new tarball (the config in `/etc/asterisk` is kept;
skip `make basic-pbx` and the `useradd`), then `systemctl restart asterisk`.
Announcements: https://www.asterisk.org/downloads/security-advisories/

## Verify

```bash
asterisk -rx "pjsip show endpoints"     # 100 Avail once the ATA registers
asterisk -rx "dialplan show from-kids"
pbx-alert "test alert"                  # as root; check it arrives
asterisk -rx "channel originate Local/911@from-kids application Wait 1"   # 911 path, sends a real alert
```

Startup logs "Unable to load config file" for cel, features, acl, udptl and
pjproject. Those are optional files basic-pbx does not ship; Asterisk uses
defaults.

Then from the kids' phone: `1` rings the first parent, `911` plays the message
and sends an alert, `555` is refused.
