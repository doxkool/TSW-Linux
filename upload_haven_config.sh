#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: upload_haven_config.sh [options] <file> [host]

Uploads a device JSON to /srv/haven/devices/ on a TSW panel.
<host> may be an IP, hostname or user@host (default user: tsw).
The default device name is the filename without .json.

Options:
  --device NAME                 Device config name (default: filename without .json)
  --ssh-user USER               SSH/sudo user (default: tsw)
  --ssh-port PORT               SSH port (default: 22)
  --password PASS               SSH/sudo password; SSHPASS is preferred
  --reload                      Restart SDDM so the kiosk picks up the config
  --no-backup                   Do not keep the previous config as .bak
  --allow-token                 Permit a device.ha_token in the uploaded JSON
  --dry-run                     Validate locally and print the plan
  -h, --help                    Show this help

Example:
  SSHPASS=tsw ./upload_haven_config.sh ~/Downloads/tsw760.json 192.168.10.10 --reload
EOF
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

FILE=""
HOST=""
DEVICE=""
SSH_USER="tsw"
SSH_PORT="22"
PASSWORD="${SSHPASS:-}"
RELOAD=0
BACKUP=1
ALLOW_TOKEN=0
DRY_RUN=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --device|--ssh-user|--ssh-port|--password)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --device) DEVICE="$2" ;;
        --ssh-user) SSH_USER="$2" ;;
        --ssh-port) SSH_PORT="$2" ;;
        --password) PASSWORD="$2" ;;
      esac
      shift 2
      ;;
    --reload) RELOAD=1; shift ;;
    --no-backup) BACKUP=0; shift ;;
    --allow-token) ALLOW_TOKEN=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *)
      if [ -z "$FILE" ]; then
        FILE="$1"
      elif [ -z "$HOST" ]; then
        HOST="$1"
      else
        die "unexpected argument: $1"
      fi
      shift
      ;;
  esac
done

[ -n "$FILE" ] || die "missing JSON file; see --help"
[ -f "$FILE" ] || die "file not found: $FILE"
command -v python3 >/dev/null || die "python3 not found"

[ -n "$DEVICE" ] || DEVICE="$(basename "$FILE" .json)"
case "$DEVICE" in
  *[!A-Za-z0-9_-]*) die "device name may only contain letters, digits, _ and -" ;;
esac

python3 - "$FILE" "$DEVICE" "$ALLOW_TOKEN" <<'PY'
import json, sys
path, device, allow_token = sys.argv[1], sys.argv[2], sys.argv[3] == '1'
with open(path) as f:
    config = json.load(f)
if not isinstance(config, dict) or 'device' not in config or 'pages' not in config:
    sys.exit('ERROR: expected a HAven device config with device and pages')
if config.get('device', {}).get('ha_token') and not allow_token:
    sys.exit('ERROR: device.ha_token is set; remove it or pass --allow-token')
canvas = config['device'].get('canvas', {})
expected = {'tsw760': (1024, 600), 'tsw1060': (1280, 800)}
if device in expected:
    actual = (canvas.get('width'), canvas.get('height'))
    if actual != expected[device]:
        print('WARNING: canvas %sx%s does not match %s %sx%s' % (
            actual[0], actual[1], device, expected[device][0], expected[device][1]))
print('valid config:', device, '%sx%s' % (canvas.get('width'), canvas.get('height')))
PY

if [ "$DRY_RUN" -eq 1 ]; then
  log "dry run: would upload $FILE to ${HOST:-<host>}:/srv/haven/devices/$DEVICE.json (reload=$RELOAD, backup=$BACKUP)"
  exit 0
fi

[ -n "$HOST" ] || die "missing host; see --help"
case "$HOST" in
  *@*) ;;
  *) HOST="$SSH_USER@$HOST" ;;
esac

command -v ssh >/dev/null || die "ssh not found"
command -v scp >/dev/null || die "scp not found"
if [ -n "$PASSWORD" ]; then
  command -v sshpass >/dev/null || die "sshpass not found (install it or use an SSH key and passwordless sudo)"
  export SSHPASS="$PASSWORD"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/haven-upload.XXXXXX")" || die "cannot create work directory"
trap 'rm -rf "$WORK"' EXIT
CONTROL="$WORK/ssh.sock"

SSH_CMD=(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -o ControlMaster=auto -o ControlPath="$CONTROL" -o ControlPersist=10m -p "$SSH_PORT")
SCP_CMD=(scp -o StrictHostKeyChecking=accept-new -o ControlPath="$CONTROL" -P "$SSH_PORT")
if [ -n "${SSHPASS:-}" ]; then
  SSH_CMD=(sshpass -e "${SSH_CMD[@]}")
  SCP_CMD=(sshpass -e "${SCP_CMD[@]}")
fi

rsh() { "${SSH_CMD[@]}" "$HOST" "$@"; }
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

rsh 'test -d /srv/haven/devices' || die "/srv/haven/devices not found on $HOST; run install_haven_remote.sh first"

TARGET="/srv/haven/devices/$DEVICE.json"
if [ "$BACKUP" -eq 1 ] && rsh test -f "$TARGET"; then
  rsudo "cp -a $TARGET $TARGET.bak"
  log "backed up previous config to $TARGET.bak"
fi

"${SCP_CMD[@]}" "$FILE" "$HOST:$TARGET"
rsudo "chown $SSH_USER:$SSH_USER $TARGET"
log "uploaded $FILE -> $TARGET"

if [ "$RELOAD" -eq 1 ]; then
  rsudo 'systemctl restart sddm'
  log "kiosk restarted"
else
  log "reload the kiosk to apply it (--reload does this automatically)"
fi
