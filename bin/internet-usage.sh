#!/usr/bin/env bash

# ============================================================
# Internet Usage Logger (v2)
# Signs in to the router every minute, reads the internet
# connection's counters from the WAN Information page, signs
# out, and logs how much the whole house downloaded/uploaded
# in each interval, plus this PC's share.
#
# The byte counters are 32-bit and wrap at 4 GiB (every ~5 min
# at full download speed), so totals are built from per-minute
# differences. The packet counters take months to wrap, so they
# detect router restarts and estimate usage across gaps (PC
# asleep or off).
#
# Usage: internet-usage.sh          run the logger
#        internet-usage.sh --test   read the counters once and exit
# ============================================================

INTERVAL=60
USAGE_LOG="$HOME/internet-usage.log"
CONF="$HOME/.config/internet-usage/router.conf"

# Router address and WAN page; router.conf can override both
BASE="https://192.168.1.1"
WAN_PAGE="html/bbsp/waninfo/waninfo_tedata.asp"

# This PC's network interface (the one with the default route);
# router.conf can override it
PC_INTERFACE=$(ip route | awk '/default/ {print $5; exit}')

# Router counters wrap at 2^32
WRAP=4294967296

# Fastest the line can go (bytes/s), slightly above sync speed.
# Readings further apart than WRAP / rate may hide a byte wrap.
MAX_DOWN_RATE=13000000
MAX_UP_RATE=1400000

# Wait this long after a failed sign-in, so a wrong password
# doesn't get the router admin account locked
LOGIN_BACKOFF=600

# Heavy-use alert: notify when other devices (not this PC)
# download faster than ALERT_MBPS for most of the last few
# minutes - usually OSN on the TV drifting up to 4K
ALERT_MBPS=12
ALERT_WINDOW=6          # minutes looked at
ALERT_MIN_HIGH=5        # of which this many must be over ALERT_MBPS
ALERT_COOLDOWN=3600     # seconds between alerts

# Rebuild ~/internet-usage-dashboard/data.js this often (seconds)
DASHBOARD="$(dirname "$0")/internet-usage-dashboard.sh"
DASHBOARD_EVERY=300

source "$CONF" || { echo "Missing $CONF - run bin/set-router-login.sh" >&2; exit 1; }

JAR="${XDG_RUNTIME_DIR:-/tmp}/internet-usage.cookies"
umask 077

# ------------------------------------------------------------
# Read router counters: sign in, fetch WAN page, sign out
# Prints "<tx_pkts> <tx_bytes> <rx_pkts> <rx_bytes>" or nothing
# ------------------------------------------------------------

read_router() {
    local token page logout_token

    rm -f "$JAR"
    token=$(curl -sk --max-time 10 -X POST "$BASE/asp/GetRandCount.asp" | tr -dc '0-9a-fA-F')
    [[ -n "$token" ]] || return

    curl -sk --max-time 10 -c "$JAR" -b 'Cookie=body:Language:english:id=-1' \
        --data-urlencode "UserName=$ROUTER_USER" \
        --data-urlencode "PassWord=$(printf '%s' "$ROUTER_PASS" | base64 -w0)" \
        --data-urlencode "Language=english" \
        --data-urlencode "x.X_HW_Token=$token" \
        -o /dev/null "$BASE/login.cgi"

    page=$(curl -sk --max-time 15 -b "$JAR" "$BASE/$WAN_PAGE")

    logout_token=$(grep -o 'id="hwonttoken" value="[0-9a-fA-F]*"' <<< "$page" | grep -o '[0-9a-fA-F]\{16,\}')
    curl -sk --max-time 10 -b "$JAR" --data-urlencode "x.X_HW_Token=$logout_token" \
        -o /dev/null "$BASE/logout.cgi?RequestFile=html/logout.html"
    rm -f "$JAR"

    # WANStats("domain","txPkts","txBytes","txErr","txDrop","rxPkts","rxBytes",...)
    # The internet connection is the busiest one
    grep -o 'new WANStats("[^)]*)' <<< "$page" | tr -d '"' |
        awk -F, '$6 + 0 > best { best = $6 + 0; line = $2 " " $3 " " $6 " " $7 }
                 END { if (best) print line }'
}

# ------------------------------------------------------------
# Read this PC's counters (64-bit, no wrap)
# ------------------------------------------------------------

read_pc() {
    local dir="/sys/class/net/$PC_INTERFACE/statistics"
    echo "$(cat "$dir/tx_bytes" 2>/dev/null || echo 0) $(cat "$dir/rx_bytes" 2>/dev/null || echo 0)"
}

# ------------------------------------------------------------
# Bytes moved between two router readings
# Usage: bytes_delta <old_bytes> <new_bytes> <old_pkts> <new_pkts>
#                    <seconds> <max bytes/s> <avg bytes/packet>
# Prints "<bytes> <flag>"; flag is:
#   ok    - exact
#   est   - readings too far apart to rule out byte wraps;
#           wrap count estimated from the packet counter
#   reset - router restarted or reconnected; counts only
#           traffic since the restart
# ------------------------------------------------------------

bytes_delta() {
    local ob=$1 nb=$2 op=$3 np=$4 secs=$5 rate=$6 bpp=$7
    local pkts mod est k

    if (( np >= op )); then
        pkts=$(( np - op ))
    elif (( op > WRAP - 500000000 )); then
        pkts=$(( np + WRAP - op ))        # packet counter wrapped
    else
        echo "$nb reset"
        return
    fi

    mod=$(( (nb - ob + WRAP) % WRAP ))

    if (( rate * secs < WRAP )); then
        echo "$mod ok"
        return
    fi

    est=$(( pkts * bpp ))
    k=$(( (est - mod + WRAP / 2) / WRAP ))
    (( k < 0 )) && k=0
    echo "$(( mod + k * WRAP )) est"
}

# ------------------------------------------------------------
# Bytes moved between two PC readings
# ------------------------------------------------------------

pc_delta() {
    local old=$1 new=$2
    if (( old > 0 && new >= old )); then
        echo $(( new - old ))
    else
        echo 0
    fi
}

# ------------------------------------------------------------
# Heavy-use alert
# Usage: check_alert <down> <pc_down> <seconds> <now>
# Keeps a 0/1 string of recent minutes in HIGH_MINUTES
# ------------------------------------------------------------

HIGH_MINUTES=""
LAST_ALERT=0

check_alert() {
    local down=$1 pc_down=$2 secs=$3 now=$4 others mbps high

    others=$(( down > pc_down ? down - pc_down : 0 ))
    mbps=$(( others * 8 / secs / 1000000 ))
    (( mbps >= ALERT_MBPS )) && high=1 || high=0

    HIGH_MINUTES+=$high
    (( ${#HIGH_MINUTES} > ALERT_WINDOW )) && HIGH_MINUTES=${HIGH_MINUTES:1}

    high=${HIGH_MINUTES//0/}
    if (( ${#high} >= ALERT_MIN_HIGH && now - LAST_ALERT >= ALERT_COOLDOWN )); then
        LAST_ALERT=$now
        echo "$(date '+%F %T') alert: other devices at ${mbps} Mbps" >&2
        DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR:-/run/user/$UID}/bus} \
            notify-send -a "Internet usage" -i network-transmit-receive \
            "Heavy internet use: ${mbps} Mbps" \
            "Other devices have been downloading fast for ${ALERT_WINDOW} minutes (~$(( mbps * 45 / 100 )) GB/hour). If OSN is playing on the TV, fully close and reopen the app."
    fi
}

# ------------------------------------------------------------
# Test mode
# ------------------------------------------------------------

if [[ "$1" == "--test" ]]; then
    read -r TX_PKTS TX_BYTES RX_PKTS RX_BYTES <<< "$(read_router)"
    if [[ -z "$RX_PKTS" ]]; then
        echo "FAILED: could not read the counters (wrong login, or someone signed in to the router?)"
        exit 1
    fi
    echo "OK: download $RX_BYTES bytes / $RX_PKTS packets, upload $TX_BYTES bytes / $TX_PKTS packets"
    exit 0
fi

# ------------------------------------------------------------
# Main loop
# ------------------------------------------------------------

PREV_TIME=""
LAST_DASHBOARD=0

# Average bytes per packet, refined from exact intervals
BPP_DOWN=1000
BPP_UP=300

while true; do

    NOW=$(date +%s)
    read -r TX_PKTS TX_BYTES RX_PKTS RX_BYTES <<< "$(read_router)"
    read -r PC_TX PC_RX <<< "$(read_pc)"

    if [[ -z "$RX_PKTS" ]]; then
        echo "$(date '+%F %T') could not read router counters, retrying in ${LOGIN_BACKOFF}s" >&2
        sleep "$LOGIN_BACKOFF"
        continue
    fi

    if [[ -n "$PREV_TIME" ]]; then
        SECS=$(( NOW - PREV_TIME ))

        read -r DOWN DOWN_FLAG <<< "$(bytes_delta "$PREV_RX_BYTES" "$RX_BYTES" "$PREV_RX_PKTS" "$RX_PKTS" "$SECS" "$MAX_DOWN_RATE" "$BPP_DOWN")"
        read -r UP UP_FLAG <<< "$(bytes_delta "$PREV_TX_BYTES" "$TX_BYTES" "$PREV_TX_PKTS" "$TX_PKTS" "$SECS" "$MAX_UP_RATE" "$BPP_UP")"

        if [[ "$DOWN_FLAG" == reset || "$UP_FLAG" == reset ]]; then
            FLAG=reset
        elif [[ "$DOWN_FLAG" == est || "$UP_FLAG" == est ]]; then
            FLAG=est
        else
            FLAG=ok
            # Refine bytes-per-packet from busy exact intervals
            PKTS=$(( RX_PKTS - PREV_RX_PKTS ))
            (( PKTS >= 1000 )) && BPP_DOWN=$(( (BPP_DOWN * 4 + DOWN / PKTS) / 5 ))
            PKTS=$(( TX_PKTS - PREV_TX_PKTS ))
            (( PKTS >= 1000 )) && BPP_UP=$(( (BPP_UP * 4 + UP / PKTS) / 5 ))
        fi

        PC_DOWN=$(pc_delta "$PREV_PC_RX" "$PC_RX")
        PC_UP=$(pc_delta "$PREV_PC_TX" "$PC_TX")

        printf '%s secs=%d down=%d up=%d pc_down=%d pc_up=%d %s\n' \
            "$(date -d "@$NOW" '+%Y-%m-%d %H:%M:%S')" \
            "$SECS" "$DOWN" "$UP" "$PC_DOWN" "$PC_UP" \
            "$FLAG" >> "$USAGE_LOG"

        # Only exact one-minute readings count towards the alert;
        # a gap (PC asleep) starts the window over
        if [[ "$FLAG" == ok ]] && (( SECS <= INTERVAL * 2 )); then
            check_alert "$DOWN" "$PC_DOWN" "$SECS" "$NOW"
        else
            HIGH_MINUTES=""
        fi

        if (( NOW - LAST_DASHBOARD >= DASHBOARD_EVERY )); then
            bash "$DASHBOARD" &
            LAST_DASHBOARD=$NOW
        fi
    fi

    PREV_TIME=$NOW
    PREV_TX_PKTS=$TX_PKTS
    PREV_TX_BYTES=$TX_BYTES
    PREV_RX_PKTS=$RX_PKTS
    PREV_RX_BYTES=$RX_BYTES
    PREV_PC_TX=$PC_TX
    PREV_PC_RX=$PC_RX

    sleep "$INTERVAL"

done
