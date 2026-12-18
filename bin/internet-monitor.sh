#!/usr/bin/env bash

# ============================================================
# Internet Connection Monitor (v2)
# Tests connection every 5 seconds and logs results.
#
# v2 additions:
#   - Times the ISP's first two routers (hops 2 and 3) so a slowdown
#     can be pinned to your line vs. deeper in the ISP
#   - Second internet target, to show it's not one provider
#   - Ping max latency (jitter) alongside avg
#   - mtr hop-by-hop snapshot written to an events log whenever
#     the connection is degraded
#   - DNS lookup can no longer hang the whole loop
#   - DNS tested via the router (WE's DNS) and directly via 1.1.1.1
# ============================================================

INTERVAL=5
LOG_FILE="$HOME/internet-monitor.log"
EVENT_LOG="$HOME/internet-monitor-events.log"

# Hosts used for testing
PING_HOST="1.1.1.1"
PING_HOST2="8.8.8.8"
DNS_HOST="cloudflare.com"
# Tiny page (~200 bytes): times the connection without using much quota
HTTP_URL="https://www.cloudflare.com/cdn-cgi/trace"

# Latency (ms) above which a sample counts as degraded
LATENCY_THRESHOLD=200

# Minimum seconds between mtr snapshots
MTR_COOLDOWN=60

# How often to check public IP (seconds)
PUBLIC_IP_INTERVAL=300

# ------------------------------------------------------------
# Colors for terminal output
# ------------------------------------------------------------

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# ------------------------------------------------------------
# Get default gateway
# ------------------------------------------------------------

get_gateway() {
    ip route | awk '/default/ {print $3; exit}'
}

GATEWAY=$(get_gateway)

# ------------------------------------------------------------
# Get primary network interface
# ------------------------------------------------------------

get_interface() {
    ip route | awk '/default/ {print $5; exit}'
}

INTERFACE=$(get_interface)

# ------------------------------------------------------------
# Probe the ISP router N hops away, 5 times
# ISP routers ignore direct pings but answer traceroute probes
# Prints: "<ip> <loss%> <avg ms> <max ms>" ("N/A 100 N/A N/A" on failure)
# ------------------------------------------------------------

HOP_PROBES=5

hop_stats() {
    traceroute -n -f "$1" -m "$1" -q "$HOP_PROBES" -w 2 "$PING_HOST" 2>/dev/null |
        awk -v q="$HOP_PROBES" '
            NR > 1 {
                for (i = 2; i <= NF; i++) {
                    if ($i ~ /^[0-9.]+$/ && $(i+1) == "ms") {
                        n++; s += $i; if ($i > m) m = $i
                    } else if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && ip == "") {
                        ip = $i
                    }
                }
            }
            END {
                if (n) printf "%s %.0f %.3f %.3f\n", ip, 100 * (q - n) / q, s / n, m
                else print "N/A 100 N/A N/A"
            }'
}

# ------------------------------------------------------------
# Get public IP
# ------------------------------------------------------------

get_public_ip() {
    curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null
}

LAST_PUBLIC_IP=""
LAST_PUBLIC_IP_CHECK=0

# ------------------------------------------------------------
# Ping a host 5 times
# Prints: "<loss%> <avg ms> <max ms>" ("100 N/A N/A" on failure)
# ------------------------------------------------------------

ping_stats() {
    local output loss rtt

    output=$(ping -n -c 5 -i 0.2 -W 2 "$1" 2>/dev/null)

    loss=$(echo "$output" | grep -oP '[0-9.]+(?=% packet loss)' | head -1)
    rtt=$(echo "$output" | grep -oP '=\s*\K[0-9.]+/[0-9.]+/[0-9.]+')

    if [[ -n "$rtt" ]]; then
        echo "${loss:-100} $(echo "$rtt" | cut -d/ -f2) $(echo "$rtt" | cut -d/ -f3)"
    else
        echo "100 N/A N/A"
    fi
}

# ------------------------------------------------------------
# Ask one DNS server directly
# Prints: "<ms>ms" or "FAIL" (any answer counts, NXDOMAIN too)
# ------------------------------------------------------------

dns_query() {
    local ms

    ms=$(dig @"$1" "$2" +time=2 +tries=1 2>/dev/null |
        awk '/^;; Query time:/ {print $4; exit}')

    if [[ -n "$ms" ]]; then
        echo "${ms}ms"
    else
        echo "FAIL"
    fi
}

# ------------------------------------------------------------
# Hop-by-hop snapshot, runs in the background
# ------------------------------------------------------------

LAST_MTR=0

capture_mtr() {
    (
        OUT=$(mtr -n -r -c 10 "$PING_HOST" 2>&1)
        printf '===== %s | %s | mtr %s\n%s\n\n' \
            "$TIMESTAMP" "$REASON" "$PING_HOST" "$OUT" >> "$EVENT_LOG"
    ) &
}

# ------------------------------------------------------------
# Initial information
# ------------------------------------------------------------

{
    echo
    echo "============================================================"
    echo " Internet Connection Monitor"
    echo " Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo " Interface: $INTERFACE"
    echo " Gateway: $GATEWAY"
    echo " ISP hops: 2 and 3 on the route to $PING_HOST (traceroute probes)"
    echo " Ping targets: $PING_HOST $PING_HOST2"
    echo " DNS target: $DNS_HOST"
    echo " HTTP target: $HTTP_URL"
    echo " Interval: ${INTERVAL}s"
    echo " Log file: $LOG_FILE"
    echo " Event log: $EVENT_LOG"
    echo "============================================================"
    echo
} | tee -a "$LOG_FILE"

# ------------------------------------------------------------
# Main loop
# ------------------------------------------------------------

while true; do

    TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S.%3N %Z')

    # Re-detect each loop: at boot the network may not be up yet
    GATEWAY=$(get_gateway)
    INTERFACE=$(get_interface)

    # --------------------------------------------------------
    # Ping tests: gateway, ISP first hop, internet
    # --------------------------------------------------------

    read -r GATEWAY_LOSS GATEWAY_LATENCY GATEWAY_MAX \
        <<< "$( [[ -n "$GATEWAY" ]] && ping_stats "$GATEWAY" || echo "100 N/A N/A")"

    read -r HOP2_IP HOP2_LOSS HOP2_LATENCY HOP2_MAX <<< "$(hop_stats 2)"

    read -r HOP3_IP HOP3_LOSS HOP3_LATENCY HOP3_MAX <<< "$(hop_stats 3)"

    read -r PACKET_LOSS PING_LATENCY PING_MAX <<< "$(ping_stats "$PING_HOST")"

    read -r PING2_LOSS PING2_LATENCY PING2_MAX <<< "$(ping_stats "$PING_HOST2")"

    GATEWAY_RESULT="OK"
    [[ "$GATEWAY_LATENCY" == "N/A" ]] && GATEWAY_RESULT="FAIL"

    PING_RESULT="OK"
    [[ "$PING_LATENCY" == "N/A" ]] && PING_RESULT="FAIL"

    # --------------------------------------------------------
    # DNS test
    # --------------------------------------------------------

    DNS_RESULT="FAIL"
    DNS_LATENCY="N/A"

    DNS_START=$(date +%s%N)

    if timeout 5 getent hosts "$DNS_HOST" >/dev/null 2>&1; then
        DNS_RESULT="OK"

        DNS_END=$(date +%s%N)

        DNS_LATENCY=$(awk \
            "BEGIN {printf \"%.2fms\", ($DNS_END-$DNS_START)/1000000}")
    fi

    # --------------------------------------------------------
    # DNS split test
    # Router: unique name so it must ask WE's DNS servers
    # 1.1.1.1: bypasses the router and WE's DNS entirely
    # --------------------------------------------------------

    DNS_ROUTER=$(dns_query "$GATEWAY" "nocache-$(date +%s%N).$DNS_HOST")
    DNS_PUBLIC=$(dns_query "$PING_HOST" "$DNS_HOST")

    # --------------------------------------------------------
    # HTTPS test
    # --------------------------------------------------------

    HTTP_RESULT="FAIL"
    HTTP_TIME="N/A"
    HTTP_STATUS="N/A"

    HTTP_OUTPUT=$(curl \
        -4 \
        -s \
        -o /dev/null \
        -w "%{http_code} %{time_connect} %{time_starttransfer} %{time_total}" \
        --connect-timeout 5 \
        --max-time 10 \
        "$HTTP_URL" 2>/dev/null)

    if [[ -n "$HTTP_OUTPUT" ]]; then

        HTTP_STATUS=$(echo "$HTTP_OUTPUT" | awk '{print $1}')
        CONNECT_TIME=$(echo "$HTTP_OUTPUT" | awk '{print $2}')
        TTFB=$(echo "$HTTP_OUTPUT" | awk '{print $3}')
        HTTP_TIME=$(echo "$HTTP_OUTPUT" | awk '{print $4}')

        if [[ "$HTTP_STATUS" =~ ^[23] ]]; then
            HTTP_RESULT="OK"
        fi
    fi

    # --------------------------------------------------------
    # Determine overall status
    # --------------------------------------------------------

    OVERALL="OK"
    REASON=""

    if [[ "$GATEWAY_RESULT" != "OK" ]]; then
        OVERALL="FAIL"
        REASON+="gateway "
    fi

    if [[ "$PING_RESULT" != "OK" ]]; then
        OVERALL="FAIL"
        REASON+="internet-ping "
    fi

    if [[ "$DNS_RESULT" != "OK" ]]; then
        OVERALL="FAIL"
        REASON+="dns "
    fi

    [[ "$DNS_ROUTER" == "FAIL" ]] && REASON+="dns-router "
    [[ "$DNS_PUBLIC" == "FAIL" ]] && REASON+="dns-1111 "

    if [[ "$HTTP_RESULT" != "OK" ]]; then
        OVERALL="FAIL"
        REASON+="https "
    fi

    # Packet loss warning
    if [[ "$PACKET_LOSS" != "100" ]] && \
       awk "BEGIN {exit !($PACKET_LOSS > 0)}"; then
        REASON+="packet-loss "
    fi

    # High latency warning
    if [[ "$PING_LATENCY" != "N/A" ]] && \
       awk "BEGIN {exit !($PING_LATENCY > $LATENCY_THRESHOLD)}"; then
        REASON+="high-latency "
    fi

    # --------------------------------------------------------
    # Hop-by-hop snapshot when degraded
    # --------------------------------------------------------

    NOW=$(date +%s)

    if [[ -n "$REASON" ]] && (( NOW - LAST_MTR >= MTR_COOLDOWN )); then
        capture_mtr
        LAST_MTR=$NOW
    fi

    # --------------------------------------------------------
    # Public IP
    # --------------------------------------------------------

    if (( NOW - LAST_PUBLIC_IP_CHECK >= PUBLIC_IP_INTERVAL )); then

        CURRENT_PUBLIC_IP=$(get_public_ip)

        if [[ -n "$CURRENT_PUBLIC_IP" ]]; then

            if [[ -n "$LAST_PUBLIC_IP" ]] &&
               [[ "$CURRENT_PUBLIC_IP" != "$LAST_PUBLIC_IP" ]]; then

                IP_CHANGE=" PUBLIC_IP_CHANGED:${LAST_PUBLIC_IP}->${CURRENT_PUBLIC_IP}"
            else
                IP_CHANGE=""
            fi

            LAST_PUBLIC_IP="$CURRENT_PUBLIC_IP"

        else
            IP_CHANGE=" PUBLIC_IP_CHECK_FAILED"
        fi

        LAST_PUBLIC_IP_CHECK=$NOW

    else
        IP_CHANGE=""
    fi

    # --------------------------------------------------------
    # Interface statistics
    # --------------------------------------------------------

    RX_BYTES="N/A"
    TX_BYTES="N/A"

    if [[ -n "$INTERFACE" ]] &&
       [[ -f "/sys/class/net/$INTERFACE/statistics/rx_bytes" ]]; then

        RX_BYTES=$(cat "/sys/class/net/$INTERFACE/statistics/rx_bytes")
        TX_BYTES=$(cat "/sys/class/net/$INTERFACE/statistics/tx_bytes")
    fi

    # --------------------------------------------------------
    # Output
    # --------------------------------------------------------

    LOG_LINE="$TIMESTAMP | STATUS=$OVERALL | \
GATEWAY=$GATEWAY_RESULT LATENCY=${GATEWAY_LATENCY}ms MAX=${GATEWAY_MAX}ms LOSS=${GATEWAY_LOSS}% | \
HOP2=$HOP2_IP AVG=${HOP2_LATENCY}ms MAX=${HOP2_MAX}ms LOSS=${HOP2_LOSS}% | \
HOP3=$HOP3_IP AVG=${HOP3_LATENCY}ms MAX=${HOP3_MAX}ms LOSS=${HOP3_LOSS}% | \
PING=$PING_RESULT AVG=${PING_LATENCY}ms MAX=${PING_MAX}ms LOSS=${PACKET_LOSS}% | \
PING2 AVG=${PING2_LATENCY}ms MAX=${PING2_MAX}ms LOSS=${PING2_LOSS}% | \
DNS=$DNS_RESULT LATENCY=$DNS_LATENCY DNS_ROUTER=$DNS_ROUTER DNS_1111=$DNS_PUBLIC | \
HTTPS=$HTTP_RESULT STATUS=$HTTP_STATUS CONNECT=${CONNECT_TIME:-N/A}s TTFB=${TTFB:-N/A}s TOTAL=${HTTP_TIME:-N/A}s | \
INTERFACE=$INTERFACE RX=$RX_BYTES TX=$TX_BYTES${IP_CHANGE} \
${REASON:+| ISSUES=$REASON}"

    echo "$LOG_LINE" >> "$LOG_FILE"

    if [[ "$OVERALL" == "OK" && -z "$REASON" ]]; then
        echo -e "${GREEN}$LOG_LINE${NC}"
    elif [[ "$OVERALL" == "OK" ]]; then
        echo -e "${YELLOW}$LOG_LINE${NC}"
    else
        echo -e "${RED}$LOG_LINE${NC}"
    fi

    sleep "$INTERVAL"

done
