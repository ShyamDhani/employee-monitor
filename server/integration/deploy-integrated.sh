#!/usr/bin/env bash
# Integrate Android monitoring into an existing "Activity Monitor" (Node) server
# WITHOUT replacing the Windows dashboard.
#
# Supports Ubuntu/Debian (apt) and Amazon Linux/RHEL (yum/dnf).
# Run ON the EC2 box as a user with sudo. Idempotent: safe to re-run.
set -euo pipefail

APP_DIR=/opt/employee-monitor
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # .../server
STATIC_DIR="$REPO_DIR/static"

# ---------------------------------------------------------------------------
# Distro detection
# ---------------------------------------------------------------------------
if command -v apt-get >/dev/null 2>&1; then
  PKG=apt
elif command -v dnf >/dev/null 2>&1; then
  PKG=dnf
elif command -v yum >/dev/null 2>&1; then
  PKG=yum
else
  echo "ERROR: no apt-get/dnf/yum found"; exit 1
fi
echo "==> Detected package manager: $PKG ($(uname -m), $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -s))"

# Service user: Ubuntu uses www-data, Amazon Linux uses nginx (or create one)
SVC_USER=www-data
SVC_GROUP=www-data
if ! id "$SVC_USER" >/dev/null 2>&1; then
  if id nginx >/dev/null 2>&1; then
    SVC_USER=nginx; SVC_GROUP=nginx
  else
    SVC_USER=root; SVC_GROUP=root
  fi
fi
echo "==> Service user: $SVC_USER"

# nginx config layout
if [ -d /etc/nginx/sites-available ]; then
  NGINX_DIR=/etc/nginx/sites-available
  NGINX_ENABLED_DIR=/etc/nginx/sites-enabled
else
  NGINX_DIR=/etc/nginx/conf.d
  NGINX_ENABLED_DIR=/etc/nginx/conf.d
fi

echo "==> 1/5 Install Python deps + app files"
if [ "$PKG" = apt ]; then
  sudo apt-get update -y >/dev/null
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y python3 python3-venv python3-pip nginx >/dev/null
else
  sudo "$PKG" install -y -q python3 python3-pip nginx >/dev/null 2>&1 || \
  sudo "$PKG" install -y python3 python3-pip nginx
  # Amazon Linux: ensure venv module present
  sudo "$PKG" install -y python3-devel gcc >/dev/null 2>&1 || true
fi

sudo mkdir -p "$APP_DIR/data/recordings" "$APP_DIR/static"
sudo cp "$REPO_DIR/app.py" "$APP_DIR/"
sudo cp "$REPO_DIR/requirements.txt" "$APP_DIR/"
sudo cp -r "$STATIC_DIR"/. "$APP_DIR/static/"

if [ ! -d "$APP_DIR/venv" ]; then
  sudo python3 -m venv "$APP_DIR/venv" 2>/dev/null || {
    # fallback: virtualenv via pip
    sudo python3 -m pip install --quiet virtualenv
    sudo python3 -m virtualenv "$APP_DIR/venv"
  }
fi
sudo "$APP_DIR/venv/bin/pip" install -q --upgrade pip
sudo "$APP_DIR/venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"

echo "==> 2/5 systemd unit (port 8001, loopback only)"
sudo tee /etc/systemd/system/employee-monitor.service > /dev/null <<EOF
[Unit]
Description=Employee Monitor Android API
After=network.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_GROUP}
WorkingDirectory=${APP_DIR}
Environment=EM_DB=${APP_DIR}/data/monitor.db
Environment=EM_RECORDINGS=${APP_DIR}/data/recordings
Environment=EM_PORT=8001
Environment=EM_ADMIN_PASSWORD=CHANGE_ME_NOW
ExecStart=${APP_DIR}/venv/bin/uvicorn app:app --host 127.0.0.1 --port 8001
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

if [ -f /etc/default/employee-monitor ]; then
  set -a; . /etc/default/employee-monitor; set +a
  sudo sed -i "s/^Environment=EM_ADMIN_PASSWORD=.*/Environment=EM_ADMIN_PASSWORD=\${EM_ADMIN_PASSWORD:-CHANGE_ME_NOW}/" \
    /etc/systemd/system/employee-monitor.service
fi

sudo systemctl daemon-reload
sudo systemctl enable employee-monitor
sudo systemctl restart employee-monitor
sleep 2
if systemctl is-active --quiet employee-monitor; then
  echo "    employee-monitor: ACTIVE"
else
  echo "    employee-monitor: FAILED — journal:"
  sudo journalctl -u employee-monitor -n 20 --no-pager || true
fi

echo "==> 3/5 Detect existing Node port + nginx site"
NODE_PORT=$(sudo grep -rhoE 'proxy_pass\s+http://127\.0\.0\.1:[0-9]+' "$NGINX_ENABLED_DIR" /etc/nginx/conf.d 2>/dev/null \
  | grep -oE '[0-9]+$' | grep -v '^8001$' | head -1 || true)
echo "    Detected Node backend port: ${NODE_PORT:-UNKNOWN}"

# Pick the nginx file that serves port 80 / has proxy_pass
TARGET_SITE=""
for d in "$NGINX_ENABLED_DIR" /etc/nginx/conf.d /etc/nginx/sites-enabled; do
  [ -d "$d" ] || continue
  CAND=$(sudo grep -rl 'proxy_pass' "$d" 2>/dev/null | head -1 || true)
  if [ -n "$CAND" ]; then TARGET_SITE="$CAND"; break; fi
done
if [ -z "$TARGET_SITE" ]; then
  for d in "$NGINX_ENABLED_DIR" /etc/nginx/conf.d; do
    [ -d "$d" ] || continue
    CAND=$(sudo grep -rl 'listen.*80' "$d" 2>/dev/null | head -1 || true)
    if [ -n "$CAND" ]; then TARGET_SITE="$CAND"; break; fi
  done
fi
# last resort: default.conf
if [ -z "$TARGET_SITE" ] && [ -f /etc/nginx/conf.d/default.conf ]; then
  TARGET_SITE=/etc/nginx/conf.d/default.conf
fi

echo "==> 4/5 Patch nginx: inject /api/v1 + /android locations"
if [ -z "$TARGET_SITE" ] || [ ! -f "$TARGET_SITE" ]; then
  echo "    No existing nginx site found — creating android-monitor.conf"
  TARGET_SITE=/etc/nginx/conf.d/android-monitor.conf
  sudo tee "$TARGET_SITE" > /dev/null <<'NGX'
server {
    listen 80 default_server;
    server_name _;
    client_max_body_size 200M;

    location /api/v1/ {
        proxy_pass http://127.0.0.1:8001;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        client_max_body_size 200M;
    }
    location = /android { return 302 /android/; }
    location /android/ {
        proxy_pass http://127.0.0.1:8001/;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }
    location /recordings/ {
        proxy_pass http://127.0.0.1:8001;
        proxy_set_header Host $host;
        client_max_body_size 200M;
    }
}
NGX
else
  echo "    Patching: $TARGET_SITE"
  sudo cp -n "$TARGET_SITE" "${TARGET_SITE}.bak.android" 2>/dev/null || true
  sudo sed -i '/# BEGIN ANDROID-MONITOR/,/# END ANDROID-MONITOR/d' "$TARGET_SITE"

  ANDROID_BLOCK=$(cat <<'NGX'
# BEGIN ANDROID-MONITOR
location /api/v1/ {
    proxy_pass http://127.0.0.1:8001;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    client_max_body_size 200M;
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
}
location = /android { return 302 /android/; }
location /android/ {
    proxy_pass http://127.0.0.1:8001/;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
}
location /recordings/ {
    proxy_pass http://127.0.0.1:8001;
    proxy_set_header Host $host;
    client_max_body_size 200M;
}
# END ANDROID-MONITOR
NGX
)

  if sudo grep -q 'location /' "$TARGET_SITE"; then
    TMP=$(mktemp)
    sudo awk -v blk="$ANDROID_BLOCK" '
      !done && /^[[:space:]]*location[[:space:]]+\/[[:space:]]*\{/ {
        print blk; done=1
      }
      { print }
    ' "$TARGET_SITE" > "$TMP"
    sudo cp "$TMP" "$TARGET_SITE"
    rm -f "$TMP"
  else
    # insert before final closing brace of server block
    sudo sed -i '$d' "$TARGET_SITE" 2>/dev/null || true
    printf '%s\n}\n' "$ANDROID_BLOCK" | sudo tee -a "$TARGET_SITE" >/dev/null
  fi
fi

# Inject Android tab into static dashboard if present
INDEX=$(sudo grep -rl 'tabTimeline' /var/www /opt /home /srv 2>/dev/null | head -1 || true)
if [ -n "$INDEX" ] && [ -f "$INDEX" ]; then
  echo "==> 5/5 Inject Android tab into $INDEX"
  sudo cp -n "$INDEX" "${INDEX}.bak.android" 2>/dev/null || true
  if ! sudo grep -q 'tabAndroid' "$INDEX"; then
    sudo sed -i 's|<button id="tabSettings"|<button id="tabAndroid" onclick="switchView('"'"'android'"'"')" style="background:#333;border-color:#444;color:#ccc;">Android</button>\n                <button id="tabSettings"|' "$INDEX"
    sudo sed -i 's|<div id="settingsView"|<div id="androidView" style="display:none;width:100%;height:calc(100vh - 120px);border:0;"><iframe src="/android/" style="width:100%;height:100%;border:0;background:#0b1220;"></iframe></div>\n        <div id="settingsView"|' "$INDEX"
  fi
  APPJS=$(dirname "$INDEX")/app.js
  if [ -f "$APPJS" ] && ! sudo grep -q "tabAndroid" "$APPJS"; then
    sudo cp -n "$APPJS" "${APPJS}.bak.android" 2>/dev/null || true
    sudo sed -i "s|document.getElementById('settingsView').classList.toggle('active', view === 'settings');|document.getElementById('settingsView').classList.toggle('active', view === 'settings');\n  const av = document.getElementById('androidView'); if (av) av.style.display = view === 'android' ? 'block' : 'none';|" "$APPJS"
    sudo sed -i "s|machines: 'tabMachines', settings: 'tabSettings'|machines: 'tabMachines', settings: 'tabSettings', android: 'tabAndroid'|" "$APPJS"
  fi
else
  echo "==> 5/5 Dashboard index with tabTimeline not found — Android panel still at /android/"
fi

sudo nginx -t
sudo systemctl reload nginx

echo ""
echo "============================================================"
echo " Android integration deployed."
echo "   Service   : $(systemctl is-active employee-monitor)"
echo "   Agent API : http://3.111.38.240/api/v1/..."
echo "   Panel     : http://3.111.38.240/android/"
echo ""
echo " NEXT: set admin password:"
echo "   sudo sed -i 's/EM_ADMIN_PASSWORD=.*/EM_ADMIN_PASSWORD=YourStrongPass/' /etc/systemd/system/employee-monitor.service"
echo "   sudo systemctl daemon-reload && sudo systemctl restart employee-monitor"
echo "============================================================"
