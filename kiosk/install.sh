#!/bin/sh
# TSW web kiosk on a running panel: matchbox-window-manager + Firefox ESR,
# autologged in by SDDM. Run as root from this folder: sh install.sh
set -e
cd "$(dirname "$0")"
USER_NAME="${USER_NAME:-tsw}"
KIOSK_URL="${KIOSK_URL:-http://192.168.20.130:8123}"

sed "s|@KIOSK_URL@|$KIOSK_URL|" tsw-kiosk > /usr/local/bin/tsw-kiosk
chmod 755 /usr/local/bin/tsw-kiosk
install -D -m 644 kiosk.desktop /usr/share/xsessions/kiosk.desktop
install -D -m 644 10-tsw-modesetting.conf /etc/X11/xorg.conf.d/10-tsw-modesetting.conf
install -D -m 644 user.js "/home/$USER_NAME/.mozilla/firefox/kiosk/user.js"
chown -R "$USER_NAME:$USER_NAME" "/home/$USER_NAME/.mozilla"
sed "s|@USER_NAME@|$USER_NAME|" sddm.conf > /etc/sddm.conf.d/tsw.conf

echo "installed: kiosk URL $KIOSK_URL (restarting SDDM)"
systemctl restart sddm
