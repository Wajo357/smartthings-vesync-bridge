#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_NAME="vesync-bridge.service"
USER_NAME="$(whoami)"

echo "=== Installing VeSync Humidifier Bridge in ${APP_DIR} ==="
python3.11 -m venv "${APP_DIR}/venv"
"${APP_DIR}/venv/bin/pip" install --upgrade pip
"${APP_DIR}/venv/bin/pip" install -r "${APP_DIR}/requirements.txt"
"${APP_DIR}/venv/bin/pip" uninstall -y orjson 2>/dev/null || true

SITE_PKGS="$("${APP_DIR}/venv/bin/python" -c 'import site; print(site.getsitepackages()[0])')"
cat <<'PYSHIM' > "${SITE_PKGS}/orjson.py"
import json
JSONDecodeError = json.JSONDecodeError
JSONEncodeError = TypeError
OPT_NON_STR_KEYS = 1
OPT_SERIALIZE_NUMPY = 2
OPT_INDENT_2 = 4
OPT_SORT_KEYS = 8
OPT_STRICT_INTEGER = 16
OPT_UTC_Z = 32
OPT_NAIVE_UTC = 64
OPT_OMIT_MICROSECONDS = 128

def loads(data):
    if isinstance(data, (bytes, bytearray, memoryview)):
        data = bytes(data).decode("utf-8")
    return json.loads(data)

def dumps(obj, default=None, option=0):
    indent = 2 if (option & OPT_INDENT_2) else None
    sort_keys = bool(option & OPT_SORT_KEYS)
    return json.dumps(obj, default=default, indent=indent, sort_keys=sort_keys).encode("utf-8")
PYSHIM

if [ ! -f "${APP_DIR}/vesync_secrets.json" ]; then
  echo ""
  read -rp "Enter your VeSync account email: " V_EMAIL
  read -rsp "Enter your VeSync account password: " V_PASS
  echo ""
  python3 -c '
import json, os, sys
data = {
    "email": sys.argv[1],
    "password": sys.argv[2],
    "time_zone": "America/New_York",
    "http_port": 5068,
    "udp_port": 5069,
}
open("vesync_secrets.json", "w").write(json.dumps(data, indent=2))
os.chmod("vesync_secrets.json", 0o600)
' "$V_EMAIL" "$V_PASS"
  echo "Saved vesync_secrets.json with chmod 600."
fi

sudo tee "/etc/systemd/system/${SERVICE_NAME}" > /dev/null <<UNIT
[Unit]
Description=VeSync Levoit Humidifier Local Bridge for SmartThings
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${USER_NAME}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/bridge.py
Restart=always
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable "${SERVICE_NAME}"
sudo systemctl restart "${SERVICE_NAME}"

echo "=== Done! Checking service status ==="
sudo systemctl status "${SERVICE_NAME}" --no-pager
