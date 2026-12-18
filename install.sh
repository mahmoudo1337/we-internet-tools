#!/usr/bin/env bash

# ============================================================
# Installs the usage logger and the connection monitor as
# systemd user services that run from this folder.
#
# Usage: ./install.sh              install both
#        ./install.sh usage        usage logger only
#        ./install.sh monitor      connection monitor only
# ============================================================

set -e

DIR=$(cd "$(dirname "$0")" && pwd)
UNIT_DIR="$HOME/.config/systemd/user"
CONF_DIR="$HOME/.config/internet-usage"
WHAT=${1:-all}

need() {
    local missing=()
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null || missing+=("$cmd")
    done
    if (( ${#missing[@]} )); then
        echo "Missing commands: ${missing[*]}"
        echo "Fedora:        sudo dnf install curl gawk iputils traceroute bind-utils mtr libnotify"
        echo "Ubuntu/Debian: sudo apt install curl gawk iputils-ping traceroute dnsutils mtr-tiny libnotify-bin"
        exit 1
    fi
}

chmod +x "$DIR"/bin/*.sh
mkdir -p "$UNIT_DIR"

install_unit() {
    sed "s|@DIR@|$DIR|" "$DIR/systemd/$1.service" > "$UNIT_DIR/$1.service"
    systemctl --user daemon-reload
    systemctl --user enable --now "$1.service"
    echo "Started $1.service"
}

if [[ "$WHAT" == all || "$WHAT" == usage ]]; then
    need curl gawk ip base64 notify-send

    [[ -f "$CONF_DIR/router.conf" ]] || bash "$DIR/bin/set-router-login.sh"

    if [[ ! -f "$CONF_DIR/quota.conf" ]]; then
        cp "$DIR/config/quota.conf.example" "$CONF_DIR/quota.conf"
        echo "Created $CONF_DIR/quota.conf - edit it to match your WE package"
    fi

    install_unit internet-usage
fi

if [[ "$WHAT" == all || "$WHAT" == monitor ]]; then
    need ping traceroute dig mtr curl ip
    install_unit internet-monitor
fi

echo
echo "Keep the services running after you log out (optional):"
echo "  loginctl enable-linger $USER"
echo
echo "Usage report:  $DIR/bin/internet-usage-report.sh"
echo "Dashboard:     xdg-open ~/internet-usage-dashboard/index.html  (appears within a few minutes)"
echo "Monitor log:   tail -f ~/internet-monitor.log"
