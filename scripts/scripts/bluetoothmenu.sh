#!/usr/bin/env bash

SCAN_TIME=5
CACHE="/tmp/bt_devices"

notify() {
    command -v notify-send >/dev/null 2>&1 && notify-send -a "Bluetooth" "$1" "$2"
}

# Close wofi if already open
if pgrep -x wofi >/dev/null; then
    pkill -x wofi
    exit 0
fi

# Ensure bluetooth service is running
if ! systemctl is-active --quiet bluetooth; then
    notify "Bluetooth Error" "bluetooth.service is not running."
    exit 1
fi

# --- Check / enable bluetooth ---
powered=$(bluetoothctl show | tr -d '\r' | sed -r 's/\x1B\[[0-9;]*[mK]//g' | awk '/Powered:/ {print $2}')

if [[ "$powered" != "yes" ]]; then
    rfkill unblock bluetooth
    bluetoothctl power on >/dev/null 2>&1

    for ((i=1; i<=5; i++)); do
        sleep 1
        powered=$(bluetoothctl show | tr -d '\r' | sed -r 's/\x1B\[[0-9;]*[mK]//g' | awk '/Powered:/ {print $2}')
        [[ "$powered" == "yes" ]] && break
    done

    if [[ "$powered" != "yes" ]]; then
        notify "Bluetooth" "Failed to power on Bluetooth adapter."
        exit 1
    fi
fi

# --- Scan devices reliably ---
(
    printf "scan on\n"
    sleep "$SCAN_TIME"
    printf "scan off\n"
) | bluetoothctl >/dev/null 2>&1

# --- Collect paired + discovered devices ---
{
    bluetoothctl devices Paired 2>/dev/null
    bluetoothctl devices 2>/dev/null
} | tr -d '\r' \
  | sed -r 's/\x1B\[[0-9;]*[mK]//g' \
  | awk '/^Device / { sub(/^Device /, ""); if (!seen[$0]++) print $0 }' > "$CACHE"

if [[ ! -s "$CACHE" ]]; then
    notify "Bluetooth" "No Bluetooth devices found."
    exit 1
fi

# --- Wofi menu ---
choice=$(wofi --dmenu --prompt "Bluetooth" < "$CACHE")
[[ -z "$choice" ]] && exit 0

ADDRESS=$(echo "$choice" | awk '{print $1}')
NAME=$(echo "$choice" | cut -d' ' -f2-)

# --- Check connection state ---
info=$(bluetoothctl info "$ADDRESS" | tr -d '\r' | sed -r 's/\x1B\[[0-9;]*[mK]//g')
connected=$(echo "$info" | awk '/Connected:/ {print $2}')
paired=$(echo "$info" | awk '/Paired:/ {print $2}')

# Already connected -> disconnect
if [[ "$connected" == "yes" ]]; then
    if bluetoothctl disconnect "$ADDRESS" >/dev/null 2>&1; then
        notify "Bluetooth" "Disconnected from $NAME"
    else
        notify "Bluetooth" "Failed to disconnect from $NAME"
    fi
    exit 0
fi

# Pair and trust if needed
if [[ "$paired" != "yes" ]]; then
    notify "Bluetooth" "Pairing with $NAME..."
    if ! timeout 15 bluetoothctl pair "$ADDRESS" >/dev/null 2>&1; then
        notify "Bluetooth" "Pairing failed with $NAME"
        exit 1
    fi
    bluetoothctl trust "$ADDRESS" >/dev/null 2>&1
    sleep 1
fi

# Connect
if timeout 10 bluetoothctl connect "$ADDRESS" >/dev/null 2>&1; then
    notify "Bluetooth" "Connected to $NAME"
else
    notify "Bluetooth" "Failed to connect to $NAME"
    exit 1
fi