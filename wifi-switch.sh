#!/usr/bin/env bash
# wifi-switch.sh — Wi-Fi switcher with complete step-by-step logging
# Portable version: backups and logs live alongside this script.
set -euo pipefail
umask 077

# ---- Script location ----
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# =====================================================================
# USER CONFIG
# ---------------------------------------------------------------------
# Fill these in for your system before running.
# Find interface names with:  ip link show
# =====================================================================

# Wi-Fi interface name (REQUIRED).
#   Examples: wlan0, wlp2s0, wlx68ecc58508e5
#   Find with:  iw dev
WIFI_IFACE=""

# Ethernet interface name (OPTIONAL — leave empty if no ethernet).
#   Examples: eth0, enp0s31f6, eno1
ETH_IFACE=""

# MAC address of ETH_IFACE (OPTIONAL; must be set if ETH_IFACE is set).
#   Find with:  cat /sys/class/net/<ETH_IFACE>/address
#   Example:    10:65:30:1b:e1:a6
ETH_MAC=""

# Absolute path to the Netplan YAML this script manages (REQUIRED).
#   Ubuntu Server (subiquity):  /etc/netplan/00-installer-config.yaml
#   Ubuntu cloud image:         /etc/netplan/50-cloud-init.yaml
#   Older Ubuntu / Debian:      /etc/netplan/01-netcfg.yaml
#   Find yours with:  ls /etc/netplan/
NETPLAN_FILE=""

# Netplan renderer (REQUIRED).
#   Ubuntu Server:     networkd        (default)
#   Ubuntu Desktop:    NetworkManager
#   Check yours with:  grep renderer /etc/netplan/*.yaml
NETPLAN_RENDERER="networkd"

# Absolute path to your wifi-credentials file (REQUIRED).
#   See wifi-credentials.example for the format.
#   Must be mode 600 (chmod 600) and owned by root or CRED_USER.
CRED_FILE=""

# Username allowed to own CRED_FILE besides root (REQUIRED).
#   If you run:  sudo wifi-switch.sh
#   as user "ubuntu", enter:  CRED_USER="ubuntu"
#   If the credentials file is owned by root, enter:  CRED_USER="root"
CRED_USER=""

# =====================================================================
# END USER CONFIG — do not edit below unless you know what you're doing
# =====================================================================

# Backups and logs live alongside this script by default.
# Both directories are created automatically if missing.
BACKUP_DIR="${SCRIPT_DIR}/netplan-backups"
LOG_DIR="${SCRIPT_DIR}/logs"

ASSOC_TIMEOUT=90
IP_TIMEOUT=30
PING_TIMEOUT=15
FALLBACK_ROLLBACK_SECS=300

# Globals (must be global so EXIT trap can reference them)
TMP_NETPLAN=""
LOG_FILE=""
MAIN_STEP=0

# ---------- Config validation ----------
require_config() {
    local bad=0
    if [[ -z "$WIFI_IFACE" ]]; then
        echo "ERROR: WIFI_IFACE is not set (edit USER CONFIG at top of script)" >&2
        bad=1
    fi
    if [[ -z "$NETPLAN_FILE" ]]; then
        echo "ERROR: NETPLAN_FILE is not set" >&2; bad=1
    fi
    if [[ -z "$CRED_FILE" ]]; then
        echo "ERROR: CRED_FILE is not set" >&2; bad=1
    fi
    if [[ -z "$CRED_USER" ]]; then
        echo "ERROR: CRED_USER is not set (use 'root' if credentials are root-owned)" >&2; bad=1
    fi
    if [[ -n "$ETH_IFACE" && -z "$ETH_MAC" ]]; then
        echo "ERROR: ETH_IFACE is set but ETH_MAC is empty" >&2; bad=1
    fi
    if [[ -z "$ETH_IFACE" && -n "$ETH_MAC" ]]; then
        echo "ERROR: ETH_MAC is set but ETH_IFACE is empty" >&2; bad=1
    fi
    if [[ "$bad" -eq 1 ]]; then
        exit 1
    fi
    if [[ "$NETPLAN_FILE" != /* ]]; then
        echo "ERROR: NETPLAN_FILE must be an absolute path (got: $NETPLAN_FILE)" >&2
        exit 1
    fi
    if [[ "$CRED_FILE" != /* ]]; then
        echo "ERROR: CRED_FILE must be an absolute path (got: $CRED_FILE)" >&2
        exit 1
    fi
    if [[ ! -d "$(dirname "$NETPLAN_FILE")" ]]; then
        echo "ERROR: directory for NETPLAN_FILE does not exist: $(dirname "$NETPLAN_FILE")" >&2
        exit 1
    fi
}

ts() { date -u +%FT%TZ; }

log_line() {
    local step="$1" status="$2" msg="$3"
    local line="[$(ts)] ${step} [${status}] ${msg}"
    printf '%s\n' "$line"
    if [[ -n "${LOG_FILE:-}" ]]; then
        printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

main_step() {
    MAIN_STEP=$((MAIN_STEP+1))
    log_line "MAIN-$(printf '%02d' "$MAIN_STEP")" "$1" "$2"
}

ok()   { main_step "OK"   "$*"; }
info() { main_step "INFO" "$*"; }
warn() { main_step "WARN" "$*"; }
die()  { main_step "FAIL" "$*"; exit 1; }

cleanup() {
    if [[ -n "${TMP_NETPLAN:-}" ]] && [[ -f "$TMP_NETPLAN" ]]; then
        rm -f "$TMP_NETPLAN" 2>/dev/null || true
    fi
}
trap cleanup EXIT


yaml_quote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
}

declare -a SSIDS PASSES DHCP4S ADDRS GWS DNSS

load_creds() {
    local lineno=0 line ssid pass dhcp4 addr gw dns
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno+1))
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        IFS='|' read -r ssid pass dhcp4 addr gw dns <<< "$line"
        ssid="${ssid#"${ssid%%[![:space:]]*}"}"; ssid="${ssid%"${ssid##*[![:space:]]}"}"
        dhcp4="${dhcp4#"${dhcp4%%[![:space:]]*}"}"; dhcp4="${dhcp4%"${dhcp4##*[![:space:]]}"}"
        if [[ -z "$ssid" || -z "$pass" ]]; then
            warn "Credentials line $lineno skipped (missing SSID or password)"
            continue
        fi
        [[ "$ssid" == *$'\n'* || "$pass" == *$'\n'* ]] && \
            die "Line $lineno: SSID/password must not contain newlines"
        case "$dhcp4" in
            true|yes|1)   dhcp4="true"  ;;
            false|no|0)   dhcp4="false" ;;
            *) die "Line $lineno: dhcp4 must be true/false (got '$dhcp4')" ;;
        esac
        SSIDS+=("$ssid"); PASSES+=("$pass"); DHCP4S+=("$dhcp4")
        ADDRS+=("${addr:-}"); GWS+=("${gw:-}"); DNSS+=("${dns:-}")
    done < "$CRED_FILE"
    [[ ${#SSIDS[@]} -gt 0 ]] || die "No valid networks found in $CRED_FILE"
}

current_active_ssid() {
    [[ -f "$NETPLAN_FILE" ]] || return 1
    awk '
        /access-points:/ { found=1; next }
        found && /^[[:space:]]+"/ {
            line=$0
            sub(/^[[:space:]]+"/, "", line)
            sub(/":.*$/, "", line)
            print line
            exit
        }
    ' "$NETPLAN_FILE"
}

scan_target_signal() {
    local target="$1"
    iw dev "$WIFI_IFACE" scan 2>/dev/null | awk -v target="$target" '
        /^BSS / { bss=$0; signal=""; found=0 }
        /signal:/ { signal=$0 }
        /SSID:/ {
            s=$0; sub(/^[[:space:]]*SSID:[[:space:]]*/, "", s)
            if (s == target) { found=1 }
        }
        /^$/ {
            if (found) { print bss; print signal }
            found=0
        }
    '
}

show_menu() {
    local active i mode marker
    active=$(current_active_ssid 2>/dev/null || echo "")
    echo
    echo "Available Wi-Fi networks:"
    echo "-------------------------"
    for i in "${!SSIDS[@]}"; do
        if [[ "${DHCP4S[$i]}" == "true" ]]; then
            mode="DHCP"
        else
            mode="static ${ADDRS[$i]}"
        fi
        marker="  "
        [[ "${SSIDS[$i]}" == "$active" ]] && marker="* "
        printf "%s%2d) %-25s [%s]\n" "$marker" $((i+1)) "${SSIDS[$i]}" "$mode"
    done
    echo
    [[ -n "$active" ]] && echo "  * = currently configured in Netplan"
    echo
}

generate_netplan() {
    local ssid="$1" pass="$2" dhcp4="$3" addr="$4" gw="$5" dns="$6"
    local esc_ssid esc_pass dns_clean
    esc_ssid=$(yaml_quote "$ssid")
    esc_pass=$(yaml_quote "$pass")
    dns_clean=$(printf '%s' "$dns" | tr -d ' ' | sed 's/,/, /g')

    printf '%s\n' \
        "# Generated by wifi-switch.sh on $(ts)" \
        "# Target SSID: ${ssid}" \
        "network:" \
        "  version: 2" \
        "  renderer: ${NETPLAN_RENDERER}"

    if [[ -n "$ETH_IFACE" && -n "$ETH_MAC" ]]; then
        printf '%s\n' \
            "  ethernets:" \
            "    ${ETH_IFACE}:" \
            "      match:" \
            "        macaddress: ${ETH_MAC}" \
            "      set-name: ${ETH_IFACE}" \
            "      dhcp4: true" \
            "      optional: true"
    fi

    printf '%s\n' \
        "  wifis:" \
        "    ${WIFI_IFACE}:" \
        "      dhcp4: ${dhcp4}"

    if [[ "$dhcp4" == "false" ]]; then
        [[ -n "$addr" ]] || die "Static network '$ssid' requires an ADDRESS field"
        [[ -n "$gw"   ]] || die "Static network '$ssid' requires a GATEWAY field"
        printf '%s\n' \
            "      addresses:" \
            "        - ${addr}" \
            "      routes:" \
            "        - to: default" \
            "          via: ${gw}"
    fi

    if [[ -n "$dns_clean" ]]; then
        printf '%s\n' \
            "      nameservers:" \
            "        addresses: [${dns_clean}]"
    fi

    printf '%s\n' \
        "      access-points:" \
        "        ${esc_ssid}:" \
        "          password: ${esc_pass}" \
        "      optional: true"
}


write_orch_script() {
    local outfile="$1"
    cat > "$outfile" <<'ORCH_EOF'
#!/usr/bin/env bash
# Orchestrator: applies netplan, verifies, rolls back on failure
set -uo pipefail

LOG="$1"; BACKUP="$2"; NETPLAN="$3"; WIFI_IFACE="$4"
SSID="$5"; FALLBACK_UNIT="$6"
ASSOC_TIMEOUT="$7"; IP_TIMEOUT="$8"; PING_TIMEOUT="$9"

exec >> "$LOG" 2>&1

ts() { date -u +%FT%TZ; }
STEP=0
step() {
    STEP=$((STEP+1))
    echo "[$(ts)] ORCH-$(printf '%02d' "$STEP") [${1}] ${2}"
}
detail() {
    STEP=$((STEP+1))
    echo "[$(ts)] ORCH-$(printf '%02d' "$STEP") [DETAIL] ${1:-}"
}
banner() {
    echo
    echo "===== $(ts) $* ====="
}

banner "Orchestrator starting"
step "INFO" "Target SSID: $SSID"
step "INFO" "Interface: $WIFI_IFACE"
step "INFO" "Backup: $BACKUP"
step "INFO" "Netplan file: $NETPLAN"
step "INFO" "Fallback timer: $FALLBACK_UNIT"

sleep 3

banner "Pre-apply snapshot"
step "INFO" "Capturing current Wi-Fi state"
detail "--- iw dev $WIFI_IFACE link ---"
iw dev "$WIFI_IFACE" link 2>&1 || true
detail "--- ip -4 addr show $WIFI_IFACE ---"
ip -4 addr show "$WIFI_IFACE" 2>&1 || true
detail "--- ip route ---"
ip route 2>&1 || true

banner "netplan apply"
step "INFO" "Running netplan apply"
APPLY_OUT=$(netplan apply 2>&1); APPLY_RC=$?
if [[ $APPLY_RC -eq 0 ]]; then
    step "OK" "netplan apply returned 0"
else
    step "FAIL" "netplan apply returned $APPLY_RC"
    [[ -n "$APPLY_OUT" ]] && detail "netplan apply output: $APPLY_OUT"
fi

banner "Wait for association (timeout: ${ASSOC_TIMEOUT}s)"
step "INFO" "Polling for Wi-Fi association"
ASSOC_OK=0
for i in $(seq 1 "$ASSOC_TIMEOUT"); do
    if iw dev "$WIFI_IFACE" link 2>/dev/null | grep -q "Connected to"; then
        ASSOC_OK=1
        step "OK" "Associated after ${i}s"
        break
    fi
    if (( i % 15 == 0 )); then
        step "INFO" "Still not associated (${i}s elapsed)"
    fi
    sleep 1
done
if [[ $ASSOC_OK -eq 0 ]]; then
    step "FAIL" "Not associated after ${ASSOC_TIMEOUT}s"
fi
detail "--- iw dev $WIFI_IFACE link (current) ---"
iw dev "$WIFI_IFACE" link 2>&1 || true

banner "Wait for IPv4 (timeout: ${IP_TIMEOUT}s)"
step "INFO" "Polling for IPv4 address"
IP_OK=0
for i in $(seq 1 "$IP_TIMEOUT"); do
    if ip -4 -o addr show "$WIFI_IFACE" 2>/dev/null | grep -q " inet "; then
        IP_OK=1
        step "OK" "IPv4 present after ${i}s"
        break
    fi
    sleep 1
done
if [[ $IP_OK -eq 0 ]]; then
    step "FAIL" "No IPv4 address after ${IP_TIMEOUT}s"
fi
detail "--- ip -4 addr show $WIFI_IFACE ---"
ip -4 addr show "$WIFI_IFACE" 2>&1 || true

banner "Ping test (timeout: ${PING_TIMEOUT}s)"
step "INFO" "Pinging 1.1.1.1"
PING_OK=0
for i in $(seq 1 "$PING_TIMEOUT"); do
    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
        PING_OK=1
        step "OK" "Ping succeeded after ${i}s"
        break
    fi
    sleep 1
done
if [[ $PING_OK -eq 0 ]]; then
    step "WARN" "Ping 1.1.1.1 failed after ${PING_TIMEOUT}s (non-fatal)"
fi

banner "Result"
step "INFO" "ASSOC_OK=$ASSOC_OK IP_OK=$IP_OK PING_OK=$PING_OK"

if [[ $ASSOC_OK -eq 1 && $IP_OK -eq 1 ]]; then
    step "OK" "SUCCESS — connected to '$SSID'"
    step "INFO" "Cancelling fallback timer: $FALLBACK_UNIT"
    systemctl stop "${FALLBACK_UNIT}.timer" 2>/dev/null || true
    banner "DONE (success)"
    exit 0
fi

banner "FAILURE — capturing diagnostics"
step "WARN" "Switch failed, capturing full diagnostics"

detail "--- dmesg tail (last 100 lines) ---"
dmesg 2>&1 | tail -100 || true

detail "--- wpa_supplicant journal (last 5 min) ---"
journalctl -u wpa_supplicant --no-pager --since "5 minutes ago" 2>&1 | tail -100 || true

detail "--- systemd-networkd journal (last 5 min) ---"
journalctl -u systemd-networkd --no-pager --since "5 minutes ago" 2>&1 | tail -100 || true

detail "--- NetworkManager journal (last 5 min, if active) ---"
journalctl -u NetworkManager --no-pager --since "5 minutes ago" 2>&1 | tail -50 || true

detail "--- rfkill list ---"
rfkill list 2>&1 || true

detail "--- iw dev (all interfaces) ---"
iw dev 2>&1 || true

detail "--- iw dev $WIFI_IFACE station dump ---"
iw dev "$WIFI_IFACE" station dump 2>&1 || true

detail "--- current netplan (password redacted) ---"
sed 's/password:.*/password: [REDACTED]/' "$NETPLAN" 2>&1 || true

detail "--- ip -a addr ---"
ip -a addr 2>&1 || true

detail "--- ip route ---"
ip route 2>&1 || true

banner "Rollback"
step "INFO" "Restoring backup: $BACKUP"
cp -a "$BACKUP" "$NETPLAN"
chmod 600 "$NETPLAN"; chown root:root "$NETPLAN"
step "OK" "Backup restored to $NETPLAN"

step "INFO" "Cancelling fallback timer: $FALLBACK_UNIT"
systemctl stop "${FALLBACK_UNIT}.timer" 2>/dev/null || true

step "INFO" "Running netplan apply to restore previous config"
RB_OUT=$(netplan apply 2>&1); RB_RC=$?
if [[ $RB_RC -eq 0 ]]; then
    step "OK" "Rollback netplan apply succeeded"
else
    step "FAIL" "Rollback netplan apply returned $RB_RC"
    [[ -n "$RB_OUT" ]] && detail "rollback output: $RB_OUT"
fi

banner "Post-rollback state"
detail "--- iw dev $WIFI_IFACE link ---"
iw dev "$WIFI_IFACE" link 2>&1 || true
detail "--- ip -4 addr show $WIFI_IFACE ---"
ip -4 addr show "$WIFI_IFACE" 2>&1 || true
detail "--- ip route ---"
ip route 2>&1 || true

banner "DONE (failure, rolled back)"
exit 2
ORCH_EOF
    chmod 700 "$outfile"
    chown root:root "$outfile"
}


write_fallback_script() {
    local outfile="$1"
    cat > "$outfile" <<'FB_EOF'
#!/usr/bin/env bash
# Fallback: restores backup if orchestrator dies
set -uo pipefail

LOG="$1"; BACKUP="$2"; NETPLAN="$3"
exec >> "$LOG" 2>&1
ts() { date -u +%FT%TZ; }

echo "[$(ts)] FALLBACK [INFO] Timer fired — orchestrator may have died, restoring backup"
cp -a "$BACKUP" "$NETPLAN"
chmod 600 "$NETPLAN"; chown root:root "$NETPLAN"
if netplan apply 2>&1; then
    echo "[$(ts)] FALLBACK [OK] Backup applied successfully"
else
    echo "[$(ts)] FALLBACK [FAIL] Backup apply failed"
fi
echo "[$(ts)] FALLBACK [INFO] Done"
FB_EOF
    chmod 700 "$outfile"
    chown root:root "$outfile"
}


main() {
    # Root check (must be first — can't write anywhere before validation)
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: Must run as root: sudo $0" >&2
        exit 1
    fi

    require_config

    local ts_now
    ts_now=$(date -u +%Y%m%dT%H%M%SZ)

    mkdir -p "$LOG_DIR" "$BACKUP_DIR"
    chmod 755 "$LOG_DIR"
    chmod 700 "$BACKUP_DIR"
    LOG_FILE="${LOG_DIR}/${ts_now}-init.log"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"; chown root:root "$LOG_FILE"

    main_step "INFO" "wifi-switch started"
    main_step "INFO" "Timestamp: $ts_now"
    main_step "INFO" "Log file: $LOG_FILE"
    ok "Running as root"

    for cmd in netplan systemd-run iw ip; do
        if ! command -v "$cmd" >/dev/null; then
            die "Required command not found: $cmd"
        fi
    done
    ok "Required commands available (netplan, systemd-run, iw, ip)"

    if [[ ! -f "$CRED_FILE" ]]; then
        die "Credentials file missing: $CRED_FILE"
    fi
    local perms owner
    perms=$(stat -c '%a' "$CRED_FILE")
    owner=$(stat -c '%U' "$CRED_FILE")
    if [[ "$owner" != "root" && "$owner" != "$CRED_USER" ]]; then
        die "Credentials file owner must be root or $CRED_USER (got: $owner)"
    fi
    if [[ "$perms" != "600" && "$perms" != "400" ]]; then
        die "Credentials file must be mode 600 or 400 (got: $perms). Fix: chmod 600 $CRED_FILE"
    fi
    ok "Credentials file OK (owner=$owner, perms=$perms)"

    load_creds
    ok "Loaded ${#SSIDS[@]} network(s) from credentials"

    show_menu
    local choice
    read -r -p "Select a network [1-${#SSIDS[@]}]: " choice
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#SSIDS[@]} )); then
        die "Invalid selection: $choice"
    fi
    local idx=$((choice - 1))
    local ssid="${SSIDS[$idx]}" pass="${PASSES[$idx]}"
    local dhcp4="${DHCP4S[$idx]}" addr="${ADDRS[$idx]}" gw="${GWS[$idx]}" dns="${DNSS[$idx]}"
    ok "Selected network: $ssid (dhcp4=$dhcp4)"

    local safe_ssid
    safe_ssid=$(printf '%s' "$ssid" | tr -c 'A-Za-z0-9._-' '_')
    local final_log="${LOG_DIR}/${ts_now}-${safe_ssid}.log"
    mv "$LOG_FILE" "$final_log"
    LOG_FILE="$final_log"
    ok "Log file renamed to: $LOG_FILE"

    info "Scanning for target SSID '$ssid'"
    local scan_info
    scan_info=$(scan_target_signal "$ssid" || true)
    if [[ -z "$scan_info" ]]; then
        warn "Target SSID '$ssid' not visible in scan — switch may fail"
    else
        ok "Target SSID visible in scan"
        local scan_oneline
        scan_oneline=$(printf '%s' "$scan_info" | tr '\n' ' ' | sed 's/  */ /g')
        main_step "DETAIL" "scan: $scan_oneline"
        local sig
        sig=$(printf '%s' "$scan_info" | grep -oE '\-[0-9]+\.[0-9]+' | head -1 || true)
        if [[ -n "$sig" ]]; then
            local sig_int="${sig%%.*}"
            if (( sig_int < -75 )); then
                warn "Signal $sig is very weak — MIC_FAILURE likely during handshake"
            else
                ok "Signal strength: $sig"
            fi
        fi
    fi

    local current_default
    current_default=$(ip route show default 2>/dev/null | awk '{print $5}' | head -n1 || true)
    if [[ "$current_default" == "$WIFI_IFACE" ]]; then
        warn "Current default route is via $WIFI_IFACE"
        warn "This switch will likely drop your SSH/Tailscale session"
        echo
        read -r -p "Continue? [y/N]: " yn
        if ! [[ "$yn" =~ ^[Yy]$ ]]; then
            main_step "INFO" "User aborted"
            exit 0
        fi
        ok "User confirmed"
    else
        ok "Default route is not via $WIFI_IFACE — session should survive"
    fi

    local bkp="${BACKUP_DIR}/00-installer-config.yaml.${ts_now}.bak"
    if [[ -f "$NETPLAN_FILE" ]]; then
        cp -a "$NETPLAN_FILE" "$bkp"
        chmod 600 "$bkp"; chown root:root "$bkp"
        ok "Backed up current Netplan to $bkp"
    else
        warn "No current Netplan file — creating empty backup"
        : > "$bkp"
        chmod 600 "$bkp"; chown root:root "$bkp"
    fi

    TMP_NETPLAN=$(mktemp "$(dirname "$NETPLAN_FILE")/.$(basename "$NETPLAN_FILE").XXXXXX")
    chmod 600 "$TMP_NETPLAN"; chown root:root "$TMP_NETPLAN"
    ok "Created temp Netplan: $TMP_NETPLAN"

    if generate_netplan "$ssid" "$pass" "$dhcp4" "$addr" "$gw" "$dns" > "$TMP_NETPLAN"; then
        ok "Generated new Netplan content"
    else
        die "Failed to generate Netplan content"
    fi

    if [[ ! -s "$TMP_NETPLAN" ]]; then
        die "Generated Netplan file is empty"
    fi

    mv "$TMP_NETPLAN" "$NETPLAN_FILE"
    TMP_NETPLAN=""
    chmod 600 "$NETPLAN_FILE"; chown root:root "$NETPLAN_FILE"
    ok "Moved new Netplan to $NETPLAN_FILE"

    info "Validating new Netplan with netplan generate"
    local gen_out
    if gen_out=$(netplan generate 2>&1); then
        ok "netplan generate succeeded"
    else
        main_step "FAIL" "netplan generate failed: $gen_out"
        warn "Restoring backup without applying"
        cp -a "$bkp" "$NETPLAN_FILE"
        chmod 600 "$NETPLAN_FILE"; chown root:root "$NETPLAN_FILE"
        ok "Backup restored, exiting without network change"
        exit 1
    fi

    local orch_script="/run/wifi-switch-orch-${ts_now}.sh"
    local fb_script="/run/wifi-switch-fallback-${ts_now}.sh"
    write_orch_script "$orch_script"
    write_fallback_script "$fb_script"
    ok "Wrote orchestrator: $orch_script"
    ok "Wrote fallback: $fb_script"

    local fb_unit="wifi-rollback-${ts_now}"
    if systemd-run --quiet --collect \
            --unit="$fb_unit" \
            --on-active="$FALLBACK_ROLLBACK_SECS" \
            --description="Fallback rollback for wifi-switch ($ssid)" \
            /bin/bash "$fb_script" "$LOG_FILE" "$bkp" "$NETPLAN_FILE"; then
        ok "Scheduled fallback timer: ${fb_unit} (fires in ${FALLBACK_ROLLBACK_SECS}s)"
    else
        warn "Failed to schedule fallback timer — restoring and aborting"
        cp -a "$bkp" "$NETPLAN_FILE"
        chmod 600 "$NETPLAN_FILE"; chown root:root "$NETPLAN_FILE"
        exit 1
    fi

    local orch_unit="wifi-orch-${ts_now}"
    if systemd-run --quiet --collect \
            --unit="$orch_unit" \
            --description="Wi-Fi switch orchestrator for $ssid" \
            /bin/bash "$orch_script" "$LOG_FILE" "$bkp" "$NETPLAN_FILE" \
                "$WIFI_IFACE" "$ssid" "$fb_unit" \
                "$ASSOC_TIMEOUT" "$IP_TIMEOUT" "$PING_TIMEOUT"; then
        ok "Launched orchestrator: $orch_unit"
    else
        warn "Failed to launch orchestrator — restoring and aborting"
        cp -a "$bkp" "$NETPLAN_FILE"
        chmod 600 "$NETPLAN_FILE"; chown root:root "$NETPLAN_FILE"
        systemctl stop "${fb_unit}.timer" 2>/dev/null || true
        exit 1
    fi

    main_step "OK" "Switch initiated; orchestrator running detached"

    echo
    echo "================================================================"
    echo "Switch initiated. This shell returns immediately."
    echo "SSH/Tailscale will likely drop when netplan apply runs."
    echo
    echo "LOG FILE:   $LOG_FILE"
    echo "MONITOR:    sudo tail -f $LOG_FILE"
    echo "AFTER:      sudo cat $LOG_FILE"
    echo
    echo "Reconnect after ~60-120s and read the log."
    echo "================================================================"
    echo
}

main "$@"