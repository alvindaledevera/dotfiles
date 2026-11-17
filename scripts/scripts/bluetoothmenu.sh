#!/usr/bin/env bash

TIMEOUT=5
CACHE="/tmp/bt_devices"

# Close wofi if already open
if pgrep -x wofi >/dev/null; then
    killall wofi
    exit 0
fi

# --- Check / enable bluetooth ---
# Ayusin ang pag-check ng powered state (Powered: yes/no)
powered=$(bluetoothctl show | awk '/Powered:/ {print $2}')

if [[ "$powered" == "no" ]]; then
    # Subukang i-unblock muna sakaling naka-rfkill
    rfkill unblock bluetooth
    bluetoothctl power on >/dev/null
    
    # Hintayin maging 'yes' ang powered state
    for ((i=1; i<=TIMEOUT; i++)); do
        powered=$(bluetoothctl show | awk '/Powered:/ {print $2}')
        [[ "$powered" == "yes" ]] && break
        sleep 1
    done
    [[ "$powered" != "yes" ]] && exit 1
fi

# --- Scan devices ---
# I-scan nang saglit para makita ang mga kalapit na device
bluetoothctl --timeout "$TIMEOUT" scan on &>/dev/null

# --- Collect discovered + paired devices ---
# Kunin ang parehong paired at discovered devices mula sa bluetoothctl
{
    bluetoothctl devices Paired
    bluetoothctl devices
} | awk '!seen[$0]++' | sed 's/^Device //' > "$CACHE"

[[ ! -s "$CACHE" ]] && exit 1

# --- Wofi menu ---
choice=$(wofi --dmenu --prompt "Bluetooth" < "$CACHE")

[[ -z "$choice" ]] && exit 0

ADDRESS=$(echo "$choice" | awk '{print $1}')

# --- Check connection state ---
info=$(bluetoothctl info "$ADDRESS")
connected=$(echo "$info" | awk '/Connected:/ {print $2}')
paired=$(echo "$info" | awk '/Paired:/ {print $2}')

# Already connected -> disconnect
if [[ "$connected" == "yes" ]]; then
    bluetoothctl disconnect "$ADDRESS"
    exit 0
fi

# Pair and trust if needed
if [[ "$paired" == "no" ]]; then
    timeout 15 bluetoothctl pair "$ADDRESS" || exit 1
    bluetoothctl trust "$ADDRESS"
fi

# Connect
timeout 10 bluetoothctl connect "$ADDRESS"
