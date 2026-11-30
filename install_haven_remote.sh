#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: install_haven_remote.sh [options] <host>

Installs HAven locally on a Crestron TSW panel over SSH and points its kiosk at it.
<host> may be an IP, hostname or user@host (default user: tsw).

Options:
  --model tsw760|tsw1060|auto   Panel model; auto detects from /etc/hostname (default: auto)
  --ha-url URL                  Home Assistant URL (default: http://192.168.20.130:8123)
  --device NAME                 Device config name (default: tsw760 or tsw1060)
  --token TOKEN                 Long-lived HA token; HAVEN_TOKEN is preferred to keep it off the command line
  --ssh-user USER               SSH/sudo user (default: tsw)
  --ssh-port PORT               SSH port (default: 22)
  --password PASS               SSH/sudo password; SSHPASS is preferred
  --source DIR                  Local HAven source directory instead of cloning GitHub
  --repo URL                    HAven git repository (default: https://github.com/TommySharpNZ/haven.git)
  --bind ADDRESS                Static server bind address (default: 0.0.0.0, LAN-accessible)
  --force                       Replace an existing device config with the generated one
  --no-restart                  Do not restart SDDM/the kiosk
  --dry-run                     Print the plan without contacting the panel
  -h, --help                    Show this help

Examples:
  HAVEN_TOKEN=... SSHPASS=tsw ./install_haven_remote.sh tsw@192.168.10.10
  SSHPASS=tsw ./install_haven_remote.sh 192.168.10.10 --model tsw1060 --ha-url https://ha.example.com
  ./install_haven_remote.sh tsw@192.168.10.10 --dry-run
EOF
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

HOST=""
SSH_USER="tsw"
SSH_PORT="22"
MODEL="auto"
HA_URL=""
DEVICE=""
TOKEN="${HAVEN_TOKEN:-}"
SOURCE=""
REPO_URL="https://github.com/TommySharpNZ/haven.git"
BIND="0.0.0.0"
PASSWORD="${SSHPASS:-}"
FORCE=0
DRY_RUN=0
NO_RESTART=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --model|--ha-url|--device|--token|--ssh-user|--ssh-port|--password|--source|--repo|--bind)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --model) MODEL="$2" ;;
        --ha-url) HA_URL="$2" ;;
        --device) DEVICE="$2" ;;
        --token) TOKEN="$2" ;;
        --ssh-user) SSH_USER="$2" ;;
        --ssh-port) SSH_PORT="$2" ;;
        --password) PASSWORD="$2" ;;
        --source) SOURCE="$2" ;;
        --repo) REPO_URL="$2" ;;
        --bind) BIND="$2" ;;
      esac
      shift 2
      ;;
    --force) FORCE=1; shift ;;
    --no-restart) NO_RESTART=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *)
      [ -z "$HOST" ] || die "unexpected argument: $1"
      HOST="$1"
      shift
      ;;
  esac
done

[ -n "$HOST" ] || die "missing host; see --help"
case "$HOST" in
  *@*) ;;
  *) HOST="$SSH_USER@$HOST" ;;
esac

command -v ssh >/dev/null || die "ssh not found"
command -v scp >/dev/null || die "scp not found"
command -v python3 >/dev/null || die "python3 not found locally"
command -v tar >/dev/null || die "tar not found"
if [ -n "$PASSWORD" ]; then
  command -v sshpass >/dev/null || die "sshpass not found (install it or use an SSH key and passwordless sudo)"
  export SSHPASS="$PASSWORD"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  log "dry run: host=$HOST model=$MODEL device=${DEVICE:-<auto>} ha_url=$HA_URL token=$([ -n "$TOKEN" ] && printf provided || printf none)"
  log "would stage HAven from ${SOURCE:-$REPO_URL}, install /srv/haven, serve on $BIND:8124, and set the kiosk to http://127.0.0.1:8124/index.html?device=<device>"
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/haven-install.XXXXXX")" || die "cannot create work directory"
trap 'rm -rf "$WORK"' EXIT
CONTROL="$WORK/ssh.sock"

SSH_CMD=(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -o ControlMaster=auto -o ControlPath="$CONTROL" -o ControlPersist=10m -p "$SSH_PORT")
SCP_CMD=(scp -o StrictHostKeyChecking=accept-new -o ControlPath="$CONTROL" -P "$SSH_PORT")
if [ -n "${SSHPASS:-}" ]; then
  SSH_CMD=(sshpass -e "${SSH_CMD[@]}")
  SCP_CMD=(sshpass -e "${SCP_CMD[@]}")
fi

rsh() { "${SSH_CMD[@]}" "$HOST" "$@"; }
rscp_put() { "${SCP_CMD[@]}" "$1" "$HOST:$2"; }
rscp_get() { "${SCP_CMD[@]}" "$HOST:$1" "$2"; }
rsudo() {
  local encoded remote
  encoded="$(printf '%s' "$*" | base64 | tr -d '\n')"
  remote="sudo -S -p '' sh -c \"printf '%s' '$encoded' | base64 -d | sh\""
  if [ -n "${SSHPASS:-}" ]; then
    printf '%s\n' "$SSHPASS" | "${SSH_CMD[@]}" "$HOST" "$remote"
  else
    remote="sudo -n sh -c \"printf '%s' '$encoded' | base64 -d | sh\""
    "${SSH_CMD[@]}" "$HOST" "$remote"
  fi
}

log "checking $HOST"
rsh 'command -v python3 >/dev/null && command -v systemctl >/dev/null && command -v ss >/dev/null && echo panel-ok' | grep -qx panel-ok || die "panel lacks python3, systemctl or ss"

if [ "$MODEL" = auto ]; then
  PANEL_HOSTNAME="$(rsh cat /etc/hostname | tr -d '\r')"
  case "$PANEL_HOSTNAME" in
    *760*) MODEL=tsw760 ;;
    *1060*) MODEL=tsw1060 ;;
    *) die "cannot detect the model from hostname '$PANEL_HOSTNAME'; pass --model" ;;
  esac
  log "detected $MODEL from hostname $PANEL_HOSTNAME"
fi

case "$MODEL" in
  tsw760) WIDTH=1024; HEIGHT=600 ;;
  tsw1060) WIDTH=1280; HEIGHT=800 ;;
  *) die "unsupported model: $MODEL (use tsw760 or tsw1060)" ;;
esac
[ -n "$DEVICE" ] || DEVICE="$MODEL"

HA_URL="${HA_URL%/}"
read -r HA_HOST HA_PORT < <(python3 - "$HA_URL" <<'PY'
import sys
from urllib.parse import urlparse
u = urlparse(sys.argv[1])
print(u.hostname or '', u.port or (443 if u.scheme == 'https' else 80))
PY
)
[ -n "$HA_HOST" ] || die "invalid --ha-url: $HA_URL"

rsh python3 - "$HA_URL" <<'PY'
import sys, urllib.request
try:
    print('HA status:', urllib.request.urlopen(sys.argv[1], timeout=5).status)
except Exception as exc:
    print('HA unreachable:', exc)
    sys.exit(1)
PY

if [ -n "$TOKEN" ]; then
  rsh python3 - "$HA_URL" "$TOKEN" <<'PY'
import sys, urllib.request
url = sys.argv[1].rstrip('/') + '/api/'
req = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + sys.argv[2]})
try:
    print('HA token status:', urllib.request.urlopen(req, timeout=5).status)
except Exception as exc:
    print('HA token rejected:', exc)
    sys.exit(1)
PY
fi

log "staging HAven"
rm -rf "$WORK/haven"
if [ -n "$SOURCE" ]; then
  [ -d "$SOURCE" ] || die "source directory not found: $SOURCE"
  mkdir -p "$WORK/haven"
  cp -a "$SOURCE"/. "$WORK/haven"/
else
  command -v git >/dev/null || die "git not found; use --source or install git"
  git clone --depth 1 "$REPO_URL" "$WORK/haven" >/dev/null
fi
mkdir -p "$WORK/haven/devices"
[ -f "$WORK/haven/index.html" ] || die "no index.html in staged HAven source"

BASE_CONFIG="$WORK/haven/devices/$DEVICE.json"
python3 - "$BASE_CONFIG" "$MODEL" "$WIDTH" "$HEIGHT" "$HA_URL" "$DEVICE" <<'PY'
import json, sys
path, model, width, height, ha_url, device = sys.argv[1:7]
config = {
    "version": "1.0",
    "device": {
        "name": model.upper(),
        "canvas": {"width": int(width), "height": int(height)},
        "default_page": 1,
        "return_to_default": 0,
        "ha_url": ha_url
    },
    "theme": {
        "colors": {
            "background": "#161C23", "surface": "#272E36", "surface2": "#363f4a",
            "primary": "#8ADF45", "warning": "#F0AD4E", "danger": "#D9534F",
            "text": "#FFFFFF", "text_dim": "#e6e6e6", "text_muted": "#9fa5ad",
            "icon_inactive": "#464c53"
        },
        "font_size": 16
    },
    "pages": [
        {"id": 0, "label": "Overlay", "widgets": [
            {"id": "clock", "type": "clock", "x": int(width) - 160, "y": 12,
             "w": 140, "h": 36, "font_size": 20, "color": "text", "background": "surface"}
        ]},
        {"id": 1, "label": "Home", "widgets": [
            {"id": "title", "type": "label", "x": 24, "y": 16, "w": 600, "h": 56,
             "text": "[mdi:home] " + model.upper(), "font_size": 28, "align": "left",
             "color": "primary", "background": "surface"},
            {"id": "sun", "type": "label", "x": 24, "y": 94, "w": 600, "h": 56,
             "entity": "sun.sun", "text": "[mdi:weather-sunny] Sun: {{ value }} ({{ attr.elevation }}°)",
             "font_size": 18, "color": "text", "background": "surface"},
            {"id": "hint", "type": "label", "x": 24, "y": int(height) - 72,
             "w": int(width) - 48, "h": 40,
             "text": "Edit /srv/haven/devices/" + device + ".json to build your dashboard",
             "font_size": 14, "align": "center", "color": "text_muted", "background": ""}
        ]}
    ]
}
with open(path, 'w') as f:
    json.dump(config, f, indent=2)
PY

log "installing HAven files on $HOST"
TARBALL="/tmp/haven-install-$$.tar.gz"
tar -czf "$WORK/haven.tar.gz" -C "$WORK" --exclude='haven/devices/*.json' haven
rscp_put "$WORK/haven.tar.gz" "$TARBALL"
rsudo "set -e; mkdir -p /srv/haven; tar xzf $TARBALL -C /srv; chown -R $SSH_USER:$SSH_USER /srv/haven; rm -f $TARBALL"

CONFIG_PATH="/srv/haven/devices/$DEVICE.json"
if rsh test -f "$CONFIG_PATH"; then
  rscp_get "$CONFIG_PATH" "$WORK/existing-$DEVICE.json"
  BASE_CONFIG="$WORK/existing-$DEVICE.json"
  if [ "$FORCE" -eq 1 ]; then
    BASE_CONFIG="$WORK/haven/devices/$DEVICE.json"
    log "replacing $CONFIG_PATH with the generated layout (--force)"
  else
    log "updating $CONFIG_PATH (use --force to replace its layout)"
  fi
else
  log "creating $CONFIG_PATH"
fi
python3 - "$BASE_CONFIG" "$HA_URL" <<'PY'
import json, sys
path = sys.argv[1]
config = json.load(open(path))
config.setdefault('device', {})['ha_url'] = sys.argv[2]
config['device'].pop('ha_token', None)
with open(path, 'w') as f:
    json.dump(config, f, indent=2)
PY
rscp_put "$BASE_CONFIG" "$CONFIG_PATH"
rsudo chown "$SSH_USER:$SSH_USER" "$CONFIG_PATH"

cat > "$WORK/tsw-haven.service" <<EOF
[Unit]
Description=HAven static dashboard files
After=network.target

[Service]
Type=simple
User=$SSH_USER
ExecStart=/usr/bin/python3 -m http.server 8124 --bind $BIND --directory /srv/haven
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
rscp_put "$WORK/tsw-haven.service" /tmp/tsw-haven.service
rsudo 'set -e; install -m 644 /tmp/tsw-haven.service /etc/systemd/system/tsw-haven.service; rm -f /tmp/tsw-haven.service; systemctl daemon-reload; systemctl enable --now tsw-haven; systemctl restart tsw-haven'

log "configuring browser kiosk for device $DEVICE"
KIOSK_URL="http://127.0.0.1:8124/index.html?device=$DEVICE"
if [ ! -d "$HERE/kiosk" ]; then
  warn "local kiosk/ assets not found; configuring URL only on existing tsw-kiosk"
fi
if rscp_get /usr/local/bin/tsw-kiosk "$WORK/tsw-kiosk.current" 2>/dev/null; then
  python3 - "$WORK/tsw-kiosk.current" "$WORK/tsw-kiosk" "$KIOSK_URL" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
url = 'URL="' + sys.argv[3] + '"'
if re.search(r'^URL=.*$', src, re.M):
    src = re.sub(r'^URL=.*$', url, src, count=1, flags=re.M)
elif re.search(r'^PROFILE=.*$', src, re.M):
    src = re.sub(r'^PROFILE=.*$', url + '\nPROFILE=', src, count=1, flags=re.M)
else:
    src = src.rstrip('\n') + '\n' + url + '\n'
open(sys.argv[2], 'w').write(src)
PY
else
  python3 - "$HERE/kiosk/tsw-kiosk" "$WORK/tsw-kiosk" "$KIOSK_URL" <<'PY'
import sys
src = open(sys.argv[1]).read()
open(sys.argv[2], 'w').write(src.replace('@KIOSK_URL@', sys.argv[3]))
PY
fi
rscp_put "$WORK/tsw-kiosk" /tmp/tsw-kiosk
if [ -d "$HERE/kiosk" ]; then
  rscp_put "$HERE/kiosk/kiosk.desktop" /tmp/kiosk.desktop
  rscp_put "$HERE/kiosk/sddm.conf" /tmp/sddm.conf
  rscp_put "$HERE/kiosk/10-tsw-modesetting.conf" /tmp/10-tsw-modesetting.conf
  rscp_put "$HERE/kiosk/user.js" /tmp/user.js
fi
rsudo "set -e; \
  id -u $SSH_USER >/dev/null; \
  install -d -m 755 -o $SSH_USER -g $SSH_USER /home/$SSH_USER; \
  install -d -m 700 -o $SSH_USER -g $SSH_USER /home/$SSH_USER/.local/share/sddm; \
  test -e /usr/local/bin/tsw-kiosk.bak || cp -a /usr/local/bin/tsw-kiosk /usr/local/bin/tsw-kiosk.bak 2>/dev/null || true; \
  install -m 755 /tmp/tsw-kiosk /usr/local/bin/tsw-kiosk; \
  if [ -f /tmp/kiosk.desktop ]; then install -D -m 644 /tmp/kiosk.desktop /usr/share/xsessions/kiosk.desktop; fi; \
  if [ -f /tmp/10-tsw-modesetting.conf ]; then install -D -m 644 /tmp/10-tsw-modesetting.conf /etc/X11/xorg.conf.d/10-tsw-modesetting.conf; fi; \
  if [ -f /tmp/user.js ]; then install -D -m 644 /tmp/user.js /home/$SSH_USER/.mozilla/firefox/kiosk/user.js; chown -R $SSH_USER:$SSH_USER /home/$SSH_USER/.mozilla; fi; \
  if [ -f /tmp/sddm.conf ]; then mkdir -p /etc/sddm.conf.d; sed 's|@USER_NAME@|$SSH_USER|' /tmp/sddm.conf > /etc/sddm.conf.d/tsw.conf; chmod 644 /etc/sddm.conf.d/tsw.conf; fi; \
  chown $SSH_USER:$SSH_USER /home/$SSH_USER /home/$SSH_USER/.local /home/$SSH_USER/.local/share /home/$SSH_USER/.local/share/sddm; \
  rm -f /tmp/tsw-kiosk /tmp/kiosk.desktop /tmp/sddm.conf /tmp/10-tsw-modesetting.conf /tmp/user.js; \
  systemctl enable sddm >/dev/null 2>&1 || true"

restart_kiosk() {
  if [ "$NO_RESTART" -eq 1 ]; then
    log "skipping kiosk restart (--no-restart)"
    return
  fi
  rsudo systemctl restart sddm
  sleep 15
}

check_credentials() {
  rsh python3 - "$SSH_USER" <<'PY'
import glob, os, shutil, sqlite3, sys
user = sys.argv[1]
saved = False
for db in glob.glob('/home/' + user + '/.mozilla/firefox/kiosk/storage/default/http+++127.0.0.1+8124/ls/*.sqlite'):
    tmp = '/tmp/haven-ls-check.sqlite'
    shutil.copy(db, tmp)
    keys = {row[0] for row in sqlite3.connect(tmp).execute('select key from data')}
    os.remove(tmp)
    if 'haven_token' in keys:
        saved = True
print('credentials:', 'saved' if saved else 'missing')
PY
}

check_connection() {
  if rsh "ss -tnp | grep -F '$HA_HOST:$HA_PORT'" >/dev/null 2>&1; then
    log "HA connection established"
  else
    warn "no active HA connection; check the token or HA URL"
  fi
}

if [ -n "$TOKEN" ]; then
  log "provisioning token into the panel browser"
  python3 - "$BASE_CONFIG" "$WORK/provision.json" "$HA_URL" "$TOKEN" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config.setdefault('device', {})['ha_url'] = sys.argv[3]
config['device']['ha_token'] = sys.argv[4]
with open(sys.argv[2], 'w') as f:
    json.dump(config, f, indent=2)
PY
  rscp_put "$WORK/provision.json" "$CONFIG_PATH"
  rsudo chown "$SSH_USER:$SSH_USER" "$CONFIG_PATH"
  rm -f "$WORK/provision.json"
  restart_kiosk
  check_credentials
else
  restart_kiosk
  check_credentials || true
fi

check_connection
log "done: $MODEL (${WIDTH}x${HEIGHT}) -> $KIOSK_URL"
log "files: /srv/haven, config: $CONFIG_PATH, kiosk backup: /usr/local/bin/tsw-kiosk.bak"
