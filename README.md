# Wake Your Linux PC with a Gamepad and Auto-Launch Steam Big Picture

A complete guide to turning a Linux mini PC into a living-room console experience — waking from suspend with a Bluetooth controller and automatically switching your TV input and launching Steam Big Picture.

---

## Overview

This guide walks through two major phases:

**Phase 1 — Hardware Wake:** Configure Linux so that pressing the Home button on a Bluetooth gamepad wakes the PC from suspend, just like a console.

**Phase 2 — Steam Automation:** When the controller connects, automatically switch your TV to the correct HDMI input (via Wake-on-LAN and a network command) and launch Steam Big Picture. When you exit Big Picture, everything reverts automatically.

### Reference Hardware and Software

- **Mini PC:** Beelink (any model with Intel AX200 Wi-Fi/Bluetooth)
- **OS:** Fedora Linux (GNOME)
- **Controller:** Xbox Wireless Controller (Bluetooth)
- **TV control protocol:** SSIP over TCP (common on Sony TVs)

Most steps apply to any Debian/Fedora-based distro with `systemd` and `BlueZ`. Adapt the TV commands to your own TV's protocol if needed.

---

## Phase 1 — Bluetooth Wake from Suspend

### How it works

The Intel AX200's Bluetooth chip connects to the CPU via an internal USB bus. By default, Linux powers down that USB port during suspend. We need to tell the kernel to keep the port "listening" so the controller's connection attempt can wake the system.

### Step 1 — Identify your Bluetooth USB device

```bash
lsusb | grep -i bluetooth
```

You should see something like:

```
Bus 003 Device 002: ID 8087:0029 Intel Corp. AX200 Bluetooth
```

Note the bus/device numbers and the `idVendor:idProduct` pair (`8087:0029` for Intel AX200).

Now find which sysfs USB path corresponds to that device:

```bash
grep . /sys/bus/usb/devices/*/power/wakeup
```

Cross-reference the output with your bus/device numbers. In this setup, the relevant path was `/sys/bus/usb/devices/3-3/power/wakeup`.

### Step 2 — Verify the hardware supports wakeup

```bash
echo "enabled" | sudo tee /sys/bus/usb/devices/3-3/power/wakeup
cat /sys/bus/usb/devices/3-3/power/wakeup
```

If the output reads `enabled`, your hardware supports it. If it stays `disabled`, check your BIOS — look for **USB Wake Support**, **USB Standby Power**, or **Deep Sleep / ErP Lot 3** and make sure wake is enabled and ErP is disabled.

### Step 3 — Make it permanent with a udev rule

Create the file `/etc/udev/rules.d/91-bluetooth-wakeup.rules`:

```bash
sudo tee /etc/udev/rules.d/91-bluetooth-wakeup.rules <<'EOF'
ACTION=="add", SUBSYSTEM=="usb", KERNEL=="3-3", ATTR{power/wakeup}="enabled", ATTR{power/control}="on"
EOF
```

> **Note:** Replace `3-3` with your actual sysfs path if it differs. Using `KERNEL==` (the physical port path) is more reliable than `ATTRS{idVendor}` for wakeup rules, because it targets the port rather than the device — which may not be fully initialized when the rule fires.

Reload udev rules:

```bash
sudo udevadm control --reload-rules && sudo udevadm trigger
```

Reboot and confirm persistence:

```bash
cat /sys/bus/usb/devices/3-3/power/wakeup
# Expected: enabled
```

### Step 4 — Configure BlueZ

Edit `/etc/bluetooth/main.conf` and ensure these options are set:

```ini
AutoEnable=true
FastConnectable=true
```

Restart the Bluetooth service:

```bash
sudo systemctl restart bluetooth
```

`AutoEnable=true` brings the adapter up automatically after resume. `FastConnectable=true` allows the adapter to accept connections faster, reducing the time between pressing the controller button and the PC waking up.

### Step 5 — Test

1. Make sure the controller is already paired.
2. Suspend the PC: `systemctl suspend`
3. Press the **Home/Xbox** button on the controller.
4. The PC should wake within a few seconds and the controller should reconnect automatically.

---

## Phase 2 — Steam Big Picture Automation

### Architecture

The automation is built on three components:

```
[udev rule] ──creates──► [/tmp/steam_trigger file]
                                    │
                                    ▼
                         [steam_watcher.service]
                         (runs steam_watcher.sh)
                                    │
                          checks if already active
                                    │
                         [steam_bigpicture.service]
                         (runs .SteamBigPicture.sh)
                                    │
                    ┌───────────────┴───────────────┐
                    ▼                               ▼
         Wake-on-LAN + TV input          monitor_and_cleanup()
         switch + launch Steam           (runs in background,
         Big Picture                      reverts everything
                                          when BP closes)
```

### Step 1 — udev rule (controller connection trigger)

Create `/etc/udev/rules.d/99-steam-controller.rules`:

```bash
sudo tee /etc/udev/rules.d/99-steam-controller.rules <<'EOF'
ACTION=="add", SUBSYSTEM=="input", ATTRS{name}=="Xbox Wireless Controller", \
  RUN+="/usr/bin/sudo -u YOUR_USERNAME /usr/bin/touch /tmp/steam_trigger"
EOF
```

Replace `YOUR_USERNAME` with your actual username. Also ensure your user can run this specific `touch` command without a password by adding a sudoers rule:

```bash
sudo visudo -f /etc/sudoers.d/steam-trigger
```

```
YOUR_USERNAME ALL=(root) NOPASSWD: /usr/bin/touch /tmp/steam_trigger
```

Reload udev rules:

```bash
sudo udevadm control --reload-rules
```

> **Why a trigger file instead of running the script directly from udev?**
> udev rules run as root in a minimal, sandboxed environment with no access to the user's graphical session (`DISPLAY`, `DBUS_SESSION_BUS_ADDRESS`). Tools like `gnome-monitor-config` and `xdotool` require the session environment. The trigger file bridges the gap: udev creates it, and a user-space service (with full session access) detects it and acts.

### Step 2 — The watcher script

Create `~/.config/steam_watcher.sh`:

```bash
#!/bin/bash
LOG="/tmp/steam_watcher.log"
echo "--- Watcher started at $(date) ---" > "$LOG"

while true; do
    if [ -f /tmp/steam_trigger ]; then
        echo "[$(date)] Trigger detected!" >> "$LOG"

        # Remove the trigger immediately to absorb multiple udev events
        rm -f /tmp/steam_trigger

        # Check if a Big Picture session is already active by inspecting the
        # monitor process PID file written by .SteamBigPicture.sh
        if [ -f /tmp/steam_tv_monitor.pid ] && \
           kill -0 "$(cat /tmp/steam_tv_monitor.pid)" 2>/dev/null; then
            echo "[$(date)] Session already active (PID: $(cat /tmp/steam_tv_monitor.pid)). Trigger ignored." >> "$LOG"
        else
            echo "[$(date)] No active session. Starting steam_bigpicture.service..." >> "$LOG"
            systemctl --user start steam_bigpicture.service >> "$LOG" 2>&1
            echo "[$(date)] Service started." >> "$LOG"
        fi

        # Sleep to absorb any duplicate udev events (controller creates multiple input nodes)
        sleep 5
    fi
    sleep 1
done
```

Make it executable:

```bash
chmod +x ~/.config/steam_watcher.sh
```

### Step 3 — The watcher systemd service

Create `~/.config/systemd/user/steam_watcher.service`:

```ini
[Unit]
Description=Steam Big Picture Trigger Watcher
After=default.target

[Service]
ExecStart=/usr/bin/bash /home/YOUR_USERNAME/.config/steam_watcher.sh
Restart=always

[Install]
WantedBy=default.target
```

### Step 4 — The Big Picture systemd service

Create `~/.config/systemd/user/steam_bigpicture.service`:

```ini
[Unit]
Description=Steam Big Picture Launcher
After=graphical-session.target

[Service]
Type=oneshot
KillMode=process
ExecStart=/usr/bin/bash /home/YOUR_USERNAME/.SteamBigPicture.sh

[Install]
WantedBy=default.target
```

> **Why `Type=oneshot` and not `Type=exec`?**
> The main script (`.SteamBigPicture.sh`) launches a background monitor process and exits immediately. With `Type=exec`, systemd tracks the main PID and marks the service as `active (exited)` after the script terminates — but it never transitions to `inactive` because the child processes (Steam, the monitor) remain alive in the service's cgroup. This means every subsequent `start` call is silently ignored by systemd (it thinks the service is still running). `Type=oneshot` marks the service as `inactive` as soon as the script exits, regardless of child processes, allowing future `start` calls to work correctly. The monitor process survives because `KillMode=process` tells systemd to only kill the main PID on stop, leaving the background children alone.

> **Why `After=graphical-session.target` and not `After=network.target`?**
> The script needs a live graphical session — `DISPLAY` and `DBUS_SESSION_BUS_ADDRESS` — for `gnome-monitor-config` and `xdotool` to work. `network.target` only guarantees the network stack, not the display server.

### Step 5 — The main script

This is the script that does all the heavy lifting. Save it as `~/.SteamBigPicture.sh` and make it executable (`chmod +x`).

```bash
#!/bin/bash
# =============================================================================
# Steam Big Picture TV Launcher
# Switches display output to TV, wakes TV via WoL + SSIP, launches Big Picture.
# A background monitor reverts everything when Big Picture is closed.
# =============================================================================

# --- Configuration ---
TV_IP="192.168.0.15"
TV_PORT="20060"
TV_MAC="XX:XX:XX:XX:XX:XX"

MONITOR_PC="HDMI-1"
MONITOR_TV="DP-1"
MONITOR_PC_MODE="1920x1080@179.961"
MONITOR_TV_MODE="1920x1080@60.000"

# TV commands (SSIP protocol — adapt to your TV's protocol if different)
CMD_SWITCH_HDMI4=$'*SCINPT0000000100000004\n'
CMD_SWITCH_HDMI1=$'*SCINPT0000000100000001\n'
CMD_POWER_OFF=$'*SCPOWR0000000000000000\n'

# Control files
PID_FILE="/tmp/steam_tv_monitor.pid"
LOG_FILE="/tmp/steam_tv_monitor.log"
STEAM_PID_FILE="/tmp/steam_bigpicture.pid"

# --- Helper functions ---

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

kill_existing_monitor() {
    if [ -f "$PID_FILE" ]; then
        local old_pid
        old_pid=$(cat "$PID_FILE")
        if ps -p "$old_pid" > /dev/null 2>&1; then
            log "Stopping previous monitor instance (PID: $old_pid)..."
            kill "$old_pid" 2>/dev/null
        fi
        rm -f "$PID_FILE"
    fi
}

check_dependencies() {
    for cmd in gnome-monitor-config wol nc xdotool; do
        if ! command -v "$cmd" &> /dev/null; then
            log "ERROR: Missing dependency: '$cmd'. Please install it."
            exit 1
        fi
    done
}

send_tv_command() {
    local cmd="$1"
    printf "%b" "$cmd" | timeout 2 nc -w 1 "$TV_IP" "$TV_PORT" >/dev/null 2>&1
    log "TV command sent."
}

switch_to_monitor() {
    local monitor="$1"
    local mode="$2"
    log "Switching display to: $monitor ($mode)"
    gnome-monitor-config set -Lp -M "$monitor" -m "$mode"
    if [ $? -ne 0 ]; then
        log "Primary method failed, trying fallback via gdbus..."
        gdbus call --session \
          --dest org.gnome.Mutter.DisplayConfig \
          --object-path /org/gnome/Mutter/DisplayConfig \
          --method org.gnome.Mutter.DisplayConfig.ApplyMonitorsConfig \
          1 2 "[[(0, 0, 1.0, 0, true, [('$monitor', {})])]]" {} > /dev/null 2>&1
    fi
}

is_bigpicture_active() {
    if ! pgrep -x "steam" > /dev/null; then
        return 1
    fi
    if xdotool search --name "Steam - Modo Big Picture" > /dev/null 2>&1; then
        return 0
    fi
    if xdotool search --class "steam" > /dev/null 2>&1; then
        for window_id in $(xdotool search --class "steam" 2>/dev/null); do
            window_name=$(xdotool getwindowname "$window_id" 2>/dev/null)
            if echo "$window_name" | grep -qi "big picture"; then
                return 0
            fi
        done
    fi
    if [ -f "$STEAM_PID_FILE" ]; then
        local steam_pid
        steam_pid=$(cat "$STEAM_PID_FILE")
        if ps -p "$steam_pid" > /dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

# Background monitor: waits for Big Picture to close, then reverts everything
monitor_and_cleanup() {
    log "Monitor: Waiting for Big Picture to start (up to 10s)..."

    local wait_count=0
    while [ $wait_count -lt 20 ] && ! is_bigpicture_active; do
        sleep 0.5
        wait_count=$((wait_count + 1))
    done

    if is_bigpicture_active; then
        log "Monitor: Big Picture is running."
    else
        log "Monitor: Could not confirm Big Picture, continuing to monitor anyway."
    fi

    while is_bigpicture_active; do
        sleep 1
    done

    log "Monitor: Big Picture closed. Reverting..."

    switch_to_monitor "$MONITOR_PC" "$MONITOR_PC_MODE"
    log "Monitor: Display returned to PC monitor."

    log "Monitor: Sending TV commands (HDMI 1 + Power Off)..."
    send_tv_command "$CMD_SWITCH_HDMI1"
    send_tv_command "$CMD_POWER_OFF"

    # Optional: restore CPU power limits (ryzenadj — remove if not applicable)
    ryzenadj --tctl-temp=65 --stapm-limit=15000 --fast-limit=15000 --slow-limit=15000

    rm -f "$PID_FILE" "$STEAM_PID_FILE"
    log "Monitor: Cleanup complete."
    exit 0
}

# --- Main execution ---

# Wait for network and display session to be ready (important after wake from suspend)
sleep 5

log "Starting Steam TV launcher..."

kill_existing_monitor
> "$LOG_FILE"
check_dependencies

log "Sending Wake-on-LAN to $TV_MAC..."
wol "$TV_MAC" >/dev/null 2>&1
sleep 2

log "Switching TV to HDMI 4..."
send_tv_command "$CMD_SWITCH_HDMI4"

switch_to_monitor "$MONITOR_TV" "$MONITOR_TV_MODE"
log "Display switched to TV."

# Optional: raise CPU power limits for gaming (ryzenadj — remove if not applicable)
ryzenadj --tctl-temp=92 --stapm-limit=32000 --fast-limit=45000 --slow-limit=45000

log "Launching Steam Big Picture..."
steam steam://open/bigpicture >/dev/null 2>&1 &
STEAM_PID=$!
echo $STEAM_PID > "$STEAM_PID_FILE"

log "Starting background monitor..."
monitor_and_cleanup >> "$LOG_FILE" 2>&1 &
MONITOR_PID=$!
echo $MONITOR_PID > "$PID_FILE"

log "Main script done. Monitor running in background (PID: $MONITOR_PID)."
exit 0
```

### Step 6 — Enable and start everything

```bash
systemctl --user daemon-reload
systemctl --user enable --now steam_watcher.service
systemctl --user enable steam_bigpicture.service
```

> Only the watcher needs `--now` (it should always be running). The Big Picture service is started on demand by the watcher.

---

## Complete Flow Recap

| Event | What happens |
|---|---|
| Controller Home button pressed | PC wakes from suspend |
| Controller connects via Bluetooth | udev rule fires, creates `/tmp/steam_trigger` |
| Watcher detects trigger | Checks if a session is already active via `steam_tv_monitor.pid` |
| No active session | Starts `steam_bigpicture.service` |
| Service runs `.SteamBigPicture.sh` | Waits 5s, sends WoL to TV, switches HDMI input, changes display output, launches Steam Big Picture |
| Script exits (Big Picture running) | Service becomes `inactive (oneshot)`; background monitor keeps watching |
| User exits Big Picture | Monitor detects the window is gone, switches display back to PC monitor, sends HDMI 1 + power off commands to TV |
| Controller turned off / battery dies | Controller disconnects — nothing happens (watcher checks for active session, ignores spurious reconnects) |

---

## Troubleshooting

**PC doesn't wake when pressing the controller button**
Check `cat /sys/bus/usb/devices/3-3/power/wakeup` — if it shows `disabled`, the udev rule isn't firing. Check `sudo journalctl -f -u systemd-udevd` while plugging in a USB device to see if your rules load. Also verify BIOS settings for USB wakeup.

**Trigger file is created but Steam doesn't launch**
Check the watcher log: `cat /tmp/steam_watcher.log`. Then check the service journal: `journalctl --user -u steam_bigpicture.service -n 30`.

**Steam launches but display doesn't switch / TV commands don't work**
Check `cat /tmp/steam_tv_monitor.log` for errors from `gnome-monitor-config` or `nc`. Make sure `DISPLAY` is set — run `echo $DISPLAY` in a terminal to confirm your session value and check if it matches what the service sees.

**Controller reconnect after battery swap re-launches everything**
This is handled by the guard in `steam_watcher.sh`: it reads `/tmp/steam_tv_monitor.pid` and uses `kill -0` to check if the monitor process is still alive. As long as a Big Picture session is running, the trigger is silently ignored.

**Big Picture closes but display doesn't revert**
The `monitor_and_cleanup` background process may have died. Check `cat /tmp/steam_tv_monitor.log`. You can revert manually by running `.SteamBigPicture.sh`'s display switch logic directly, or just run `gnome-monitor-config set -Lp -M HDMI-1 -m 1920x1080@179.961`.

---

## Dependencies

Install these before running the scripts:

```bash
# Fedora
sudo dnf install wol nmap-ncat xdotool gnome-monitor-config

# Debian/Ubuntu
sudo apt install wakeonlan netcat xdotool gnome-monitor-config
```

- `wol` / `wakeonlan` — sends Wake-on-LAN magic packets
- `nc` (netcat) — sends TCP commands to the TV
- `xdotool` — detects the Steam Big Picture window
- `gnome-monitor-config` — switches display outputs (GNOME-specific; replace with `xrandr` for non-GNOME setups)
- `ryzenadj` *(optional)* — adjusts CPU TDP limits on AMD Ryzen processors

---

*Tested on Fedora 41, Beelink Mini PC with Intel AX200, Xbox Wireless Controller (Bluetooth), and a Sony TV with SSIP support.*