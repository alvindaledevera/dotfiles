#!/usr/bin/env bash
set -u

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}"

SCAN_TIME=4
CACHE="${XDG_RUNTIME_DIR}/bt_devices_${UID:-1000}"

has_notification_daemon() {
    command -v notify-send >/dev/null 2>&1 || return 1

    if command -v busctl >/dev/null 2>&1; then
        busctl --user list 2>/dev/null | grep -q 'org.freedesktop.Notifications' && return 0
    elif command -v gdbus >/dev/null 2>&1; then
        gdbus call --session \
            --dest org.freedesktop.DBus \
            --object-path /org/freedesktop/DBus \
            --method org.freedesktop.DBus.NameHasOwner \
            org.freedesktop.Notifications 2>/dev/null | grep -q 'true' && return 0
    else
        return 0
    fi

    return 1
}

notify() {
    local title="$1"
    local body="$2"

    if has_notification_daemon; then
        if notify-send -a "Bluetooth" "$title" "$body" 2>/dev/null; then
            return 0
        fi
    fi

    printf '[%s] %s\n' "$title" "$body" >&2
}

clean_bt() {
    tr -d '\r' | sed -r 's/\x1B\[[0-9;]*[mK]//g'
}

get_info() {
    bluetoothctl info "$1" 2>/dev/null | clean_bt
}

is_connected() {
    local state
    state=$(get_info "$1" | awk '$1 == "Connected:" {print $2; exit}')
    [[ "$state" == "yes" ]]
}

is_paired() {
    local state
    state=$(get_info "$1" | awk '$1 == "Paired:" {print $2; exit}')
    [[ "$state" == "yes" ]]
}

switch_audio_to_device() {
    local addr="$1"
    local name="$2"
    local mac_underscores="${addr//:/_}"
    local sink_name=""
    local i

    command -v pactl >/dev/null 2>&1 || return 0

    for ((i=1; i<=6; i++)); do
        sink_name=$(pactl list short sinks 2>/dev/null \
            | awk -v mac="$mac_underscores" -v devname="$name" '
                tolower($0) ~ tolower(mac) { print $2; exit }
                tolower($0) ~ tolower(devname) { print $2; exit }
                tolower($0) ~ /bluez/ { found=$2 }
                END { if ($0 == "" && found != "") print found }
            ')
        [[ -n "$sink_name" ]] && break
        sleep 0.5
    done

    if [[ -n "$sink_name" ]]; then
        if pactl set-default-sink "$sink_name" >/dev/null 2>&1; then
            while read -r input_id _; do
                [[ -n "$input_id" ]] && pactl move-sink-input "$input_id" "$sink_name" >/dev/null 2>&1
            done < <(pactl list short sink-inputs 2>/dev/null)
            notify "Bluetooth Audio" "Audio output switched to $name"
        fi
    fi
}

scan_brief() {
    {
        printf "agent NoInputNoOutput\n"
        printf "default-agent\n"
        printf "scan on\n"
        sleep "$SCAN_TIME"
        printf "scan off\n"
        printf "quit\n"
    } | timeout "$((SCAN_TIME + 4))" bluetoothctl >/dev/null 2>&1
}

build_menu_cache() {
    local raw_devices="$CACHE.raw"
    local prio_conn="$CACHE.conn"
    local prio_pair="$CACHE.pair"
    local prio_other="$CACHE.other"

    : > "$CACHE"
    : > "$prio_conn"
    : > "$prio_pair"
    : > "$prio_other"

    {
        bluetoothctl devices Paired 2>/dev/null
        bluetoothctl devices 2>/dev/null
    } | clean_bt \
      | awk '/^Device / { sub(/^Device /, ""); if (!seen[$0]++) print $0 }' > "$raw_devices"

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local addr name info is_conn is_pair tags formatted

        addr=$(awk '{print $1}' <<< "$line")
        name=$(cut -d' ' -f2- <<< "$line")
        [[ -z "$name" || "$name" == "$addr" ]] && name="$addr"

        info=$(get_info "$addr")
        is_conn=$(awk '$1 == "Connected:" {print $2; exit}' <<< "$info")
        is_pair=$(awk '$1 == "Paired:" {print $2; exit}' <<< "$info")

        tags=""
        [[ "$is_conn" == "yes" ]] && tags+=" [Connected]"
        [[ "$is_pair" == "yes" ]] && tags+=" [Paired]"

        formatted=$(printf '%s %s%s\n' "$addr" "$name" "$tags")

        if [[ "$is_conn" == "yes" ]]; then
            printf '%s\n' "$formatted" >> "$prio_conn"
        elif [[ "$is_pair" == "yes" ]]; then
            printf '%s\n' "$formatted" >> "$prio_pair"
        else
            printf '%s\n' "$formatted" >> "$prio_other"
        fi
    done < "$raw_devices"

    cat "$prio_conn" "$prio_pair" "$prio_other" > "$CACHE"
    rm -f "$raw_devices" "$prio_conn" "$prio_pair" "$prio_other"
}

pair_and_connect() {
    local addr="$1"
    local name="$2"
    local do_remove="${3:-no}"

    notify "Bluetooth" "Pairing with $name..."

    if [[ "$do_remove" == "yes" ]]; then
        bluetoothctl disconnect "$addr" >/dev/null 2>&1
        bluetoothctl remove "$addr" >/dev/null 2>&1
        sleep 1
        scan_brief
    fi

    # Pair with active agent
    {
        printf "agent NoInputNoOutput\n"
        printf "default-agent\n"
        printf "pair %s\n" "$addr"
        sleep 6
        printf "yes\n"
        sleep 2
        printf "quit\n"
    } | timeout 15 bluetoothctl >/dev/null 2>&1

    bluetoothctl trust "$addr" >/dev/null 2>&1
    sleep 1

    # Connect (with fallback "yes" in case of Scan and connect prompt)
    {
        printf "agent NoInputNoOutput\n"
        printf "default-agent\n"
        printf "connect %s\n" "$addr"
        sleep 5
        printf "yes\n"
        sleep 2
        printf "quit\n"
    } | timeout 15 bluetoothctl >/dev/null 2>&1

    sleep 1

    if is_connected "$addr"; then
        bluetoothctl trust "$addr" >/dev/null 2>&1
        switch_audio_to_device "$addr" "$name"
        notify "Bluetooth" "Connected to $name"
        return 0
    fi

    notify "Bluetooth" "Failed to connect to $name (ensure pairing mode is active)"
    return 1
}

# Toggle wofi if already open
if pgrep -x wofi >/dev/null 2>&1; then
    pkill -x wofi
    exit 0
fi

# Check bluetooth.service
if ! systemctl is-active --quiet bluetooth; then
    notify "Bluetooth Error" "bluetooth.service is not running."
    exit 1
fi

# Ensure adapter is powered on
powered=$(bluetoothctl show 2>/dev/null | clean_bt | awk '$1 == "Powered:" {print $2; exit}')
if [[ "$powered" != "yes" ]]; then
    rfkill unblock bluetooth >/dev/null 2>&1
    bluetoothctl power on >/dev/null 2>&1
    sleep 2
fi

scan_brief
build_menu_cache

if [[ ! -s "$CACHE" ]]; then
    notify "Bluetooth" "No Bluetooth devices found."
    exit 1
fi

choice=$(wofi --dmenu --prompt "Bluetooth" < "$CACHE")
[[ -z "$choice" ]] && exit 0

ADDRESS=$(awk '{print $1}' <<< "$choice")
NAME=$(cut -d' ' -f2- <<< "$choice" | sed -E 's/( \[(Connected|Paired)\])+$//')
[[ -z "$NAME" || "$NAME" == "$ADDRESS" ]] && NAME="$ADDRESS"

info=$(get_info "$ADDRESS")
connected=$(awk '$1 == "Connected:" {print $2; exit}' <<< "$info")
paired=$(awk '$1 == "Paired:" {print $2; exit}' <<< "$info")

# BLE-only connection (Connected: yes, Paired: no)
if [[ "$connected" == "yes" && "$paired" != "yes" ]]; then
    action=$(printf "Pair & Connect Audio\nDisconnect" | wofi --dmenu --prompt "$NAME (BLE only)")
    case "$action" in
        "Pair & Connect Audio")
            pair_and_connect "$ADDRESS" "$NAME" "yes"
            exit $?
            ;;
        "Disconnect")
            bluetoothctl disconnect "$ADDRESS" >/dev/null 2>&1
            sleep 1
            if ! is_connected "$ADDRESS"; then
                notify "Bluetooth" "Disconnected from $NAME"
                exit 0
            fi
            notify "Bluetooth" "Failed to disconnect from $NAME"
            exit 1
            ;;
        *)
            exit 0
            ;;
    esac
fi

# Already connected -> disconnect
if [[ "$connected" == "yes" ]]; then
    bluetoothctl disconnect "$ADDRESS" >/dev/null 2>&1
    sleep 1
    if ! is_connected "$ADDRESS"; then
        notify "Bluetooth" "Disconnected from $NAME"
        exit 0
    fi
    notify "Bluetooth" "Failed to disconnect from $NAME"
    exit 1
fi

# Already paired -> connect (with re-pair option if connect fails)
if [[ "$paired" == "yes" ]]; then
    bluetoothctl trust "$ADDRESS" >/dev/null 2>&1
    timeout 10 bluetoothctl connect "$ADDRESS" >/dev/null 2>&1
    sleep 1

    if is_connected "$ADDRESS"; then
        switch_audio_to_device "$ADDRESS" "$NAME"
        notify "Bluetooth" "Connected to $NAME"
        exit 0
    fi

    retry=$(printf "Remove & Re-pair\nCancel" | wofi --dmenu --prompt "Connect failed. Re-pair $NAME?")
    if [[ "$retry" == "Remove & Re-pair" ]]; then
        pair_and_connect "$ADDRESS" "$NAME" "yes"
        exit $?
    fi

    notify "Bluetooth" "Connection to $NAME cancelled"
    exit 1
fi

# Unpaired device -> pair, trust, and connect
pair_and_connect "$ADDRESS" "$NAME" "no"
exit $?