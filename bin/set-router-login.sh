#!/usr/bin/env bash

# ============================================================
# Saves the router's admin login for internet-usage.sh to
# ~/.config/internet-usage/router.conf (readable only by you),
# then checks it by reading the counters once.
# ============================================================

CONF_DIR="$HOME/.config/internet-usage"
CONF="$CONF_DIR/router.conf"

read -rp "Router admin username: " ROUTER_USER
read -rsp "Router admin password: " ROUTER_PASS
echo

umask 077
mkdir -p "$CONF_DIR"
{
    printf 'ROUTER_USER=%q\n' "$ROUTER_USER"
    printf 'ROUTER_PASS=%q\n' "$ROUTER_PASS"
    echo
    echo '# Optional overrides (defaults shown)'
    echo '#BASE="https://192.168.1.1"'
    echo '#WAN_PAGE="html/bbsp/waninfo/waninfo_tedata.asp"'
    echo '#PC_INTERFACE="eno1"'
} > "$CONF"

echo "Saved to $CONF"
echo "Testing..."
bash "$(dirname "$0")/internet-usage.sh" --test
