#!/usr/bin/env bash

# ============================================================
# Internet Usage Report
# Summarises ~/internet-usage.log by day and by month.
#
# Usage: internet-usage-report.sh [days]   (default: 14)
# ============================================================

USAGE_LOG="$HOME/internet-usage.log"
DAYS=${1:-14}

if [[ ! -s "$USAGE_LOG" ]]; then
    echo "No usage logged yet ($USAGE_LOG)."
    exit 1
fi

SINCE=$(date -d "-$(( DAYS - 1 )) days" '+%Y-%m-%d')

awk -v since="$SINCE" '
function gb(b) { return sprintf("%7.2f", b / 1e9) }
function mark(e, b) { return (e ? "  ~" : "") (b ? "  *" : "") }

{
    for (i = 3; i <= 7; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
    day = $1; month = substr($1, 1, 7); flag = $8

    d_down[day] += v["down"]; d_up[day] += v["up"]
    d_pcd[day]  += v["pc_down"]; d_pcu[day] += v["pc_up"]
    if (flag == "ok") d_cov[day] += v["secs"]
    else if (flag == "est") d_est[day]++
    else d_bad[day]++

    m_down[month] += v["down"]; m_up[month] += v["up"]
    m_pcd[month]  += v["pc_down"]; m_pcu[month] += v["pc_up"]
    if (flag == "est") m_est[month]++
    else if (flag != "ok") m_bad[month]++
}

END {
    print "Daily (GB)                       ----- this PC -----"
    print "Date          Down      Up       Down      Up   Others down    Exact"
    n = asorti(d_down, days)
    for (i = 1; i <= n; i++) {
        d = days[i]
        if (d < since) continue
        cov = d_cov[d] / 864
        if (cov > 100) cov = 100
        printf "%s  %s  %s    %s  %s       %s     %3.0f%%%s\n", d,
            gb(d_down[d]), gb(d_up[d]), gb(d_pcd[d]), gb(d_pcu[d]),
            gb(d_down[d] - d_pcd[d]), cov, mark(d_est[d], d_bad[d])
    }

    print ""
    print "Monthly (GB)"
    print "Month         Down      Up    PC down  Others down"
    n = asorti(m_down, months)
    for (i = 1; i <= n; i++) {
        m = months[i]
        printf "%s     %s  %s    %s     %s%s\n", m,
            gb(m_down[m]), gb(m_up[m]), gb(m_pcd[m]),
            gb(m_down[m] - m_pcd[m]), mark(m_est[m], m_bad[m])
    }

    print ""
    print "Exact = share of the day measured minute by minute (this PC on)."
    print "~ = includes periods estimated from packet counts (PC asleep/off)."
    print "* = router restarted: traffic just before the restart is missing."
}' "$USAGE_LOG"

# ------------------------------------------------------------
# WE quota: portal reading at BASE_TIME + everything logged since
# ------------------------------------------------------------

QUOTA_CONF="$HOME/.config/internet-usage/quota.conf"

if [[ -f "$QUOTA_CONF" ]]; then
    source "$QUOTA_CONF"

    # Start of the current quota cycle
    MONTH_START=$(date +%Y-%m-01)
    CYCLE_START=$(date -d "$MONTH_START +$(( RENEW_DAY - 1 )) days" +%F)
    if [[ "$CYCLE_START" > "$(date +%F)" ]]; then
        CYCLE_START=$(date -d "$MONTH_START -1 month +$(( RENEW_DAY - 1 )) days" +%F)
    fi

    # The portal reading only applies within the cycle it was taken in
    if [[ "$BASE_TIME" < "$CYCLE_START" ]]; then
        BASE_USED_GB=0
        BASE_TIME="$CYCLE_START 00:00:00"
    fi

    awk -v base_time="$BASE_TIME" -v base="$BASE_USED_GB" -v quota="$QUOTA_GB" '
    $1 " " $2 > base_time {
        split($4, d, "="); split($5, u, "=")
        since += d[2] + u[2]
    }
    END {
        used = base + since / 1e9
        printf "\nWE quota: about %.1f of %d GB used (%.0f at %s + %.1f since), %.1f GB left\n",
            used, quota, base, substr(base_time, 1, 16), since / 1e9, quota - used
    }' "$USAGE_LOG"
fi
