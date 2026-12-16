# NetPlanB

Wi-Fi network switching for headless Linux servers, with automatic rollback if it goes wrong.

Servers often can't switch Wi-Fi networks on their own without hand-editing Netplan YAML. NetPlanB is a single shell script that reads your Wi-Fi networks from a credentials file, prompts you to pick one, writes the Netplan config, applies it, verifies the connection, and rolls back automatically if the new network doesn't come up.

The only caveat: **applying a new Netplan config will likely drop your SSH/Tailscale session** if you're connected over Wi-Fi. The script is built to survive that — it runs detached from your session and reverts if anything fails.

Built for Ubuntu Server (Netplan + systemd-networkd). May work on other systemd + Netplan systems with tweaks.

---

## Table of Contents

- [Why NetPlanB](#why-netplanb)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration](#configuration)
- [The credentials file](#the-credentials-file)
- [Usage](#usage)
- [Logs](#logs)
- [How the rollback works](#how-the-rollback-works)
- [Troubleshooting](#troubleshooting)
- [Security notes](#security-notes)
- [Limitations](#limitations)
- [License](#license)

---

## Why NetPlanB

Switching a headless Ubuntu server between Wi-Fi networks is annoying:

- Edit `/etc/netplan/00-installer-config.yaml` by hand
- Run `netplan apply`
- Your SSH session dies the moment the old IP is replaced
- If the new network doesn't work, you're locked out until you get physical console access
- Every network change involves the same fragile ritual

NetPlanB replaces all of that with a menu-driven script that:

1. Reads your saved networks from a plain-text credentials file
2. Prompts you to pick one
3. Writes a fresh, valid Netplan file
4. Validates it with `netplan generate` **before** touching the live config
5. Schedules an automatic rollback timer
6. Applies it in a **detached systemd unit**, so it survives your SSH dropping
7. Verifies association, IPv4, and connectivity
8. On success: cancels the rollback timer
9. On failure: captures full diagnostics and restores the previous config
10. Logs every single step to a per-run log file

---

## How it works

The interesting design decision: **the script does not apply Netplan in your shell.** It hands the apply step to a `systemd-run` unit that keeps running after your SSH connection dies.

```
┌──────────────────────────┐
│  sudo wifi-switch.sh     │  interactive
│  (this shell)            │
└─────────────┬────────────┘
              │ validates, writes netplan,
              │ schedules two systemd units
              ▼
    ┌────────────────────┐      ┌──────────────────────┐
    │ Fallback timer     │      │ Orchestrator unit    │
    │ (300s countdown)   │      │ (runs in background) │
    │                    │      │                      │
    │ On fire: restore   │      │ 1. netplan apply     │
    │ backup + apply     │      │ 2. wait assoc (90s)  │
    │                    │      │ 3. wait IPv4 (30s)   │
    └────────────────────┘      │ 4. ping test (15s)   │
                                │ 5a. success → cancel │
                                │     fallback timer   │
                                │ 5b. failure → dump   │
                                │     diagnostics,     │
                                │     restore backup   │
                                └──────────────────────┘
```

Both units write to the same log file. If the orchestrator dies mid-way, the fallback timer still fires and restores your config.

This is why NetPlanB can safely switch a server you're SSH'd into over Wi-Fi — you can lose your session at any point and the swap still completes or rolls back on its own.

---

## Requirements

- Ubuntu Server (or Debian-derived) with **Netplan** and **systemd**
- `netplan` (comes with Ubuntu)
- `systemd-run` (comes with systemd ≥ 236; any modern Ubuntu)
- `iw` (`sudo apt install iw` if missing)
- `ip` (from `iproute2`, installed by default)
- `ping` (from `iputils-ping`, installed by default)
- Root privileges (`sudo`)

The script will fail fast with a clear message if any of these are missing.

---

## Installation

```bash
git clone https://github.com/<your-username>/netplanb.git
cd netplanb

# Copy the script to a system directory
sudo install -m 700 -o root -g root wifi-switch.sh /usr/local/sbin/wifi-switch.sh

# Copy the example credentials file
cp wifi-credentials.example wifi-credentials
chmod 600 wifi-credentials
```

You can also run it directly from the repo directory if you prefer — backups and logs are stored next to the script (`netplan-backups/` and `logs/`), and both directories are created automatically.

---

## Configuration

Open `/usr/local/sbin/wifi-switch.sh` (or wherever you installed it) and fill in the `USER CONFIG` block at the top. Every value has a comment explaining what to enter and how to find it.

| Variable | Required | Description |
|---|---|---|
| `WIFI_IFACE` | yes | Wi-Fi interface name (e.g. `wlan0`, `wlp2s0`). Find with `iw dev`. |
| `ETH_IFACE` | no | Ethernet interface name (e.g. `enp0s31f6`, `eth0`). Leave empty if no ethernet. |
| `ETH_MAC` | if `ETH_IFACE` set | MAC address of `ETH_IFACE`. Find with `cat /sys/class/net/<iface>/address`. |
| `NETPLAN_FILE` | yes | Absolute path to the Netplan YAML to manage (e.g. `/etc/netplan/00-installer-config.yaml`). Find with `ls /etc/netplan/`. |
| `NETPLAN_RENDERER` | yes | `networkd` (Ubuntu Server default) or `NetworkManager`. Check with `grep renderer /etc/netplan/*.yaml`. |
| `CRED_FILE` | yes | Absolute path to your credentials file (see below). |
| `CRED_USER` | yes | Username allowed to own `CRED_FILE` besides `root`. Usually your login user (e.g. `ubuntu`, `msm2017`). |

If any required value is empty, the script exits with a specific error telling you which one to set.

### Finding your interface names

```bash
# Wi-Fi interface(s)
iw dev | grep Interface

# All interfaces
ip link show

# MAC address of the ethernet interface
cat /sys/class/net/<ETH_IFACE>/address
```

### Finding your Netplan file

```bash
ls /etc/netplan/
```

Common names:

- `00-installer-config.yaml` — Ubuntu Server (subiquity installer)
- `50-cloud-init.yaml` — Ubuntu cloud images
- `01-netcfg.yaml` — older Ubuntu / Debian

The script will overwrite **the file you specify**. If you have multiple Netplan files, make sure the SSID being replaced is defined in the one you point at.

---

## The credentials file

Plain text, one network per line, pipe-delimited:

```
SSID|PASSWORD|DHCP4|ADDRESS|GATEWAY|DNS
```

| Field | Required | Description |
|---|---|---|
| `SSID` | yes | Network name. Spaces are fine. No `|` characters. |
| `PASSWORD` | yes | WPA2/WPA3 passphrase. Write it bare — **do not add quotes**. |
| `DHCP4` | yes | `true` (ignore ADDRESS/GATEWAY/DNS) or `false` (use static config). |
| `ADDRESS` | if DHCP4=false | CIDR notation, e.g. `192.168.4.250/22`. |
| `GATEWAY` | if DHCP4=false | Router IP, e.g. `192.168.4.1`. |
| `DNS` | no | Comma-separated, no spaces. E.g. `1.1.1.1,8.8.8.8`. |

Lines starting with `#` are comments. Blank lines are ignored.

**Example:**

```
# Format: SSID|PASSWORD|DHCP4|ADDRESS|GATEWAY|DNS

# DHCP network — simplest
HomeWifi|mypassword|true|||

# Static IP network
Kirtan Private|anotherpassword|false|192.168.4.250/22|192.168.4.1|1.1.1.1,8.8.8.8
```

**Important:** the password field must not contain the `|` character (it's the field delimiter). This is rare but worth knowing. If your password has a pipe, you'd need to change the delimiter in `load_creds()`.

The file must be **mode 600** (readable only by owner) and owned by either `root` or `CRED_USER`:

```bash
chmod 600 wifi-credentials
chown <CRED_USER>:<CRED_USER> wifi-credentials
# or:  chown root:root wifi-credentials
```

The script refuses to run if permissions are too open.

---

## Usage

```bash
sudo wifi-switch.sh
```

You'll see something like:

```
Available Wi-Fi networks:
-------------------------
*  1) Kirtan                    [static 192.168.4.250/22]
   2) Kirtan Private            [static 192.168.4.250/22]
   3) HomeWifi                  [DHCP]

  * = currently configured in Netplan

Select a network [1-3]: 3
```

The script will:

1. Back up the current Netplan file
2. Warn you that the switch will likely drop your SSH session
3. Write a new Netplan file with the selected network
4. Validate it with `netplan generate`
5. Schedule the fallback rollback timer
6. Launch the detached orchestrator
7. Print the path to the log file and return immediately

**Your SSH/Tailscale session will drop when `netplan apply` runs.** That's expected. Reconnect after 60–120 seconds and read the log to see whether it succeeded.

### Reading the log after the switch

```bash
# Find the newest log
sudo ls -t logs/ | head -1

# Read it
sudo cat logs/<newest>.log

# Or, in one command
sudo cat "$(sudo ls -t logs/*.log | head -1)"
```

Log format: `[timestamp] STEP-ID [STATUS] message`

```
[2026-12-16T18:00:04Z] MAIN-01 [INFO] wifi-switch started
[2026-12-16T18:00:04Z] MAIN-02 [INFO] Timestamp: 20261216T180004Z
[2026-12-16T18:00:04Z] MAIN-03 [INFO] Log file: /.../logs/20261216T180004Z-init.log
[2026-12-16T18:00:04Z] MAIN-04 [OK] Running as root
...
[2026-12-16T18:00:05Z] MAIN-11 [DETAIL] scan: BSS 00:8e:f2:4d:10:2e... signal: -83.00 dBm
[2026-12-16T18:00:05Z] MAIN-12 [WARN] Signal -83.00 dBm is very weak — MIC_FAILURE likely during handshake
...
[2026-12-16T18:00:15Z] ORCH-11 [OK] Associated after 8s
[2026-12-16T18:00:16Z] ORCH-16 [OK] IPv4 present after 1s
[2026-12-16T18:00:18Z] ORCH-21 [OK] Ping succeeded after 2s
[2026-12-16T18:00:18Z] ORCH-24 [OK] SUCCESS — connected to 'HomeWifi'
```

---

## Logs

Every run writes a log file to `<script dir>/logs/<timestamp>-<ssid>.log`.

- **Permissions:** 600, owned by root (contains diagnostic dumps that may include MAC addresses and network topology).
- **Prefixes:** `MAIN-*` for steps in the interactive shell, `ORCH-*` for the detached orchestrator, `FALLBACK [*]` if the rollback timer fired.
- **Statuses:** `OK`, `INFO`, `WARN`, `FAIL`, `DETAIL`.

Old logs are not deleted automatically. Clean up periodically if disk space matters:

```bash
sudo find logs/ -name '*.log' -mtime +30 -delete
```

---

## How the rollback works

Two independent mechanisms:

**1. Inline rollback (inside the orchestrator)**

If `netplan apply` succeeds but association / IPv4 / ping fail, the orchestrator itself:

- Captures full diagnostics (`dmesg`, `wpa_supplicant` journal, `systemd-networkd` journal, `rfkill`, `iw dev`, current Netplan with password redacted)
- Restores the backup
- Runs `netplan apply` again
- Logs the post-rollback state

**2. Fallback timer (independent of the orchestrator)**

Before the orchestrator is launched, a `systemd-run --on-active=300` timer is scheduled. If the orchestrator dies (process killed, machine rebooted mid-switch, etc.), the timer fires 300 seconds later and restores the backup on its own.

On success, the orchestrator cancels the timer with `systemctl stop <unit>.timer`.

**This means:** even if everything goes wrong, you get your old Wi-Fi config back within 5 minutes without needing console access.

### Tuning the rollback window

Edit in the script:

```bash
FALLBACK_ROLLBACK_SECS=300   # fallback timer duration
ASSOC_TIMEOUT=90             # wait for Wi-Fi association
IP_TIMEOUT=30                # wait for IPv4 address
PING_TIMEOUT=15              # wait for connectivity
```

A longer `FALLBACK_ROLLBACK_SECS` gives slower networks more time to come up but extends the time before you're rescued if the orchestrator dies. 300 seconds is a reasonable default.

---

## Troubleshooting

### The switch fails with `MIC_FAILURE` or `Reason: 14`

The 4-way WPA2 handshake failed. Almost always one of:

- **Wrong password.** Verify by joining the network from another device (phone, laptop) with the exact same passphrase.
- **Signal too weak.** The `MAIN-*` scan step warns when signal is below −75 dBm. Below −80 dBm, handshake frames get corrupted and look like MIC failures even with the correct password. Move the server or add an AP.
- **WPA3/SAE mismatch.** If the AP advertises `Authentication suites: SAE` (WPA3), your `wpa_supplicant` version may not complete the SAE handshake in a way that looks like a MIC failure. The fix is on the router: set the SSID to **WPA2-PSK (AES) only**.
- **TKIP (WPA1) security.** Old networks with `Group cipher: TKIP` produce frequent MIC failures. Fix: set the router to CCMP/WPA2.

To see what the target AP advertises:

```bash
sudo iw dev <WIFI_IFACE> scan dump | grep -A 25 "SSID: <your-ssid>"
```

Look at the `RSN:` block — it tells you the authentication and cipher suites.

### The switch succeeds but the server is unreachable

Two possibilities:

- **The new network has no internet.** If the target SSID is an isolated or guest VLAN, the server gets an IP but can't reach the outside world. Check `ip route` and `ping 1.1.1.1` in the log. If the network has no default route, Tailscale can't reconnect.
- **The server's IP changed** (DHCP). If you SSH'd in via a static IP on the old network, you'll need to find the new IP. Check the router's DHCP table for the server's MAC address.

Both of these are visible in the orchestrator log — search for `Ping test` and `ip route`.

### The switch succeeded but Tailscale shows the server offline

Tailscale usually reconnects automatically once the underlying interface comes up. If it doesn't after a minute or two:

```bash
sudo systemctl restart tailscaled
sleep 10
tailscale status
```

If it's still offline, the server likely has no internet path — see above.

### Recovering from a manual lockout

If the rollback somehow failed (or you pressed Ctrl+C at the wrong moment):

- The backup from before the last switch is in `<script dir>/netplan-backups/`. Each file is named `00-installer-config.yaml.<timestamp>.bak`.
- Restore by hand from a physical console:

  ```bash
  sudo cp /path/to/netplan-backups/<backup> /etc/netplan/00-installer-config.yaml
  sudo chmod 600 /etc/netplan/00-installer-config.yaml
  sudo netplan apply
  ```

- If you don't have console access, wait. If the switch was invoked via the script, the fallback timer will fire (300 s) and restore the previous config automatically.

### `netplan generate` fails before apply

The script checks `netplan generate` **before** scheduling the orchestrator. If your generated YAML is invalid, the script restores the backup without ever calling `netplan apply`, so the network is never touched. Look for:

```
MAIN-XX [FAIL] netplan generate failed: <error message>
```

Common causes: SSID with characters that break YAML, bad CIDR address, missing gateway for `dhcp4: false`.

### "Credentials file owner must be root or `<user>`"

The `CRED_USER` variable must match the owner of `CRED_FILE`, or `CRED_FILE` must be owned by `root`. Fix:

```bash
chown root:root wifi-credentials
# or
chown <CRED_USER>:<CRED_USER> wifi-credentials
```

### "Credentials file must be mode 600 or 400"

```bash
chmod 600 wifi-credentials
```

The script refuses to run with world-readable credentials.

### "Required command not found: iw"

```bash
sudo apt install iw
```

`ping` and `ip` are installed by default but can be added the same way (`iputils-ping`, `iproute2`).

### Everything looks right but the orchestrator never finishes

Check that the fallback timer didn't fire first. Look at the log for:

```
FALLBACK [INFO] Timer fired — orchestrator may have died, restoring backup
```

If you see this, the orchestrator was killed (OOM, machine reboot, systemd issue). Check `journalctl -u wifi-orch-<timestamp>` for the orchestrator's systemd journal.

---

## Security notes

NetPlanB is designed with a few principles:

- **Credentials never appear in `argv`.** The script reads the credentials file, then passes the password to the generated Netplan file via file writes only — you won't find it in `ps`, `/proc/<pid>/cmdline`, or shell history.
- **Credentials file must be mode 600.** The script refuses to run otherwise.
- **Netplan output is mode 600.** The generated `/etc/netplan/...` file contains the Wi-Fi password in plaintext (this is inherent to Netplan), and the script forces it to `root:root` `600`.
- **Backups are mode 600.** Old Netplan files (which contain old passwords) are stored under `netplan-backups/` with mode 600.
- **Diagnostic dumps redact the password.** When the orchestrator captures diagnostics, the current Netplan file is dumped with `sed 's/password:.*/password: [REDACTED]/'` so the password doesn't leak into logs.
- **Logs contain MAC addresses and network topology.** They're 600 root-owned. Treat them as sensitive if you share your repo or paste logs to issues.

What NetPlanB **cannot** protect against:

- A compromised root account — if someone has root, they can read the credentials file directly.
- Netplan itself stores the Wi-Fi password in plaintext in `/etc/netplan/*.yaml`. This is how Netplan works; NetPlanB doesn't change it.
- `dmesg`, `wpa_supplicant` journals, and `systemd-networkd` journals can contain the SSID and other network details in the clear. The orchestrator captures them to the log file when a failure occurs. If you publish logs publicly, review them first.

---

## Limitations

- **Linux + Netplan + systemd only.** Does not work with NetworkManager-managed systems (unless you change `NETPLAN_RENDERER` and adjust the config format, which is not tested). Does not work on OpenWRT, macOS, BSD, etc.
- **One Wi-Fi interface at a time.** The script manages a single `WIFI_IFACE`. If you have multiple Wi-Fi adapters, run separate instances with different script configs.
- **Pipes in passwords are not supported.** The credentials file is pipe-delimited.
- **WPA3 is not tested.** WPA2-PSK works. If your AP is WPA3-only or WPA2/WPA3 transition mode, you may see `MIC_FAILURE`. Set the AP to WPA2-PSK (AES) only.
- **Requires `sudo`.** It writes to `/etc/netplan/`, needs `systemd-run`, and reads root-owned files. There is no unprivileged mode.
- **Netplan `optional: true` on the Wi-Fi interface.** This means `systemd-networkd` won't block boot waiting for Wi-Fi, but it also means `netplan apply` may return before the interface is fully up. The orchestrator's polling loops handle this — do not remove them.
- **The backup filename is always `00-installer-config.yaml.<ts>.bak`**, even if your `NETPLAN_FILE` has a different name. Backup files are stored in `netplan-backups/` and never collide, so this doesn't cause issues, but the naming is misleading if your Netplan file isn't called `00-installer-config.yaml`.
- **No automatic cleanup of old logs or backups.** Add a cron job if disk space matters.

---

## License

MIT — see [LICENSE](LICENSE) for details.

---

## Contributing

Issues and PRs welcome. If you're reporting a bug, please include:

1. Your `NETPLAN_RENDERER` setting
2. The relevant section of the log file (redact your SSID and MAC if you want)
3. The output of `iw dev` and `ls /etc/netplan/`

The most helpful bug reports include a full log from a failed run — the orchestrator's diagnostic dump usually pinpoints the cause immediately.