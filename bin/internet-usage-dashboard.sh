#!/usr/bin/env bash

# ============================================================
# Internet Usage Dashboard - data generator
# Turns ~/internet-usage.log into hourly totals per day (this
# PC vs other devices) plus the current WE quota cycle, and
# writes them to ~/internet-usage-dashboard/data.js, which
# index.html in the same folder reads.
#
# Run by internet-usage.sh every few minutes; safe to run by
# hand at any time.
# ============================================================

USAGE_LOG="$HOME/internet-usage.log"
QUOTA_CONF="$HOME/.config/internet-usage/quota.conf"
OUT_DIR="$HOME/internet-usage-dashboard"

[[ -s "$USAGE_LOG" ]] || exit 0
mkdir -p "$OUT_DIR"

# Keep the page next to its data, updated from the repo
HTML_SRC="$(dirname "$0")/../dashboard/index.html"
if [[ -f "$HTML_SRC" && "$HTML_SRC" -nt "$OUT_DIR/index.html" ]]; then
    cp "$HTML_SRC" "$OUT_DIR/index.html"
fi

QUOTA_GB=500
RENEW_DAY=7
BASE_USED_GB=0
BASE_TIME=""
[[ -f "$QUOTA_CONF" ]] && source "$QUOTA_CONF"

# Start and end of the current quota cycle (renews at midnight
# on RENEW_DAY)
if (( 10#$(date +%d) >= RENEW_DAY )); then
    CYCLE_START=$(date "+%Y-%m-$(printf '%02d' "$RENEW_DAY")")
else
    CYCLE_START=$(date -d "$(date +%Y-%m-15) -1 month" "+%Y-%m-$(printf '%02d' "$RENEW_DAY")")
fi
CYCLE_END=$(date -d "$CYCLE_START +1 month" +%F)

# The portal reading only counts within the cycle it was taken in
COUNT_FROM=$(date -d "$CYCLE_START" +%s)
BASE_GIB=0
if [[ -n "$BASE_TIME" ]]; then
    base_epoch=$(date -d "$BASE_TIME" +%s)
    if (( base_epoch >= COUNT_FROM )) && [[ "$BASE_TIME" < "$CYCLE_END" ]]; then
        COUNT_FROM=$base_epoch
        BASE_GIB=$BASE_USED_GB
    fi
fi

TMP="$OUT_DIR/data.js.tmp"

gawk -v count_from="$COUNT_FROM" -v base_gib="$BASE_GIB" \
     -v quota_gb="$QUOTA_GB" -v renew_day="$RENEW_DAY" \
     -v cycle_start="$CYCLE_START" -v cycle_end="$CYCLE_END" '
BEGIN {
    WRAP = 4294967296
    MIB = 1048576
    # A minute can never carry more than this (bytes/s, with margin)
    MAX_DOWN = 13000000 * 1.2
    MAX_UP = 1400000 * 1.2
}

# Add one log row to its hour (or spread it over the hours it
# covers, for long gaps while the PC was asleep)
function commit(t_end, secs, down, up, pcd, pcu, flag,    pd, pu, od, ou, t, nxt, f, k) {
    pd = pcd < down ? pcd : down; od = down - pd
    pu = pcu < up ? pcu : up;     ou = up - pu

    if (t_end > count_from) used += down + up

    if (secs <= 120) {
        k = strftime("%Y-%m-%d %H", t_end)
        add(k, pd, pu, od, ou, flag != "ok")
        return
    }
    t = t_end - secs
    while (t < t_end) {
        nxt = t - t % 3600 + 3600
        if (nxt > t_end) nxt = t_end
        f = (nxt - t) / secs
        add(strftime("%Y-%m-%d %H", t), pd * f, pu * f, od * f, ou * f, 1)
        t = nxt
    }
}

function add(k, pd, pu, od, ou, est) {
    PD[k] += pd; PU[k] += pu; OD[k] += od; OU[k] += ou
    if (est) EST[k] = 1
    seen[k] = 1
}

{
    for (i = 3; i <= 7; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
    split($1, d, "-"); split($2, tm, ":")
    t_end = mktime(d[1] " " d[2] " " d[3] " " tm[1] " " tm[2] " " tm[3])
    secs = v["secs"]; down = v["down"]; up = v["up"]
    pcd = v["pc_down"]; pcu = v["pc_up"]; flag = $8

    # Router counter glitch: one impossible minute right after a
    # bogus one, the two summing to the real traffic + 2^32
    if (have && secs <= 120 && b_secs <= 120) {
        if (down > secs * MAX_DOWN && b_down + down >= WRAP) { down = b_down + down - WRAP; b_down = 0 }
        if (up > secs * MAX_UP && b_up + up >= WRAP)         { up = b_up + up - WRAP;       b_up = 0 }
    }

    if (have) commit(b_end, b_secs, b_down, b_up, b_pcd, b_pcu, b_flag)
    b_end = t_end; b_secs = secs; b_down = down; b_up = up
    b_pcd = pcd; b_pcu = pcu; b_flag = flag; have = 1
    last = $1 " " $2
}

END {
    if (have) commit(b_end, b_secs, b_down, b_up, b_pcd, b_pcu, b_flag)

    printf "window.USAGE = {\"generated\":\"%s\",\"lastReading\":\"%s\",", strftime("%Y-%m-%d %H:%M:%S"), last
    printf "\"quota\":{\"limitGB\":%d,\"renewDay\":%d,\"cycleStart\":\"%s\",\"cycleEnd\":\"%s\",\"baseGiB\":%s,\"usedGiB\":%.2f},", \
        quota_gb, renew_day, cycle_start, cycle_end, base_gib + 0, base_gib + used / 1073741824

    # days: { "YYYY-MM-DD": [ [pcDown, pcUp, othersDown, othersUp, estimated] x 24 ] } in MiB
    n = asorti(seen, keys)
    printf "\"days\":{"
    for (i = 1; i <= n; i++) {
        day = substr(keys[i], 1, 10)
        if (day != cur) {
            if (cur != "") flush()
            cur = day; delete H
        }
        H[substr(keys[i], 12, 2) + 0] = sprintf("[%d,%d,%d,%d,%d]", \
            PD[keys[i]] / MIB + 0.5, PU[keys[i]] / MIB + 0.5, \
            OD[keys[i]] / MIB + 0.5, OU[keys[i]] / MIB + 0.5, EST[keys[i]] + 0)
    }
    if (cur != "") flush()
    print "}};"
}

function flush(    h, sep) {
    printf "%s\"%s\":[", (ndays++ ? "," : ""), cur
    for (h = 0; h < 24; h++) printf "%s%s", (h ? "," : ""), ((h in H) ? H[h] : "null")
    printf "]"
}' "$USAGE_LOG" > "$TMP" && mv "$TMP" "$OUT_DIR/data.js"
