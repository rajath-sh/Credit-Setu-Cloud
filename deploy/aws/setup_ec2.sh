#!/usr/bin/env bash
# One-shot, idempotent setup & deploy script for CreditSetu on Ubuntu EC2 (22.04 / 24.04 LTS).
# Usage (from repository root):
#   bash deploy/aws/setup_ec2.sh
# Optional: pass GEMINI_API_KEY inline:
#   GEMINI_API_KEY="your-key" bash deploy/aws/setup_ec2.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$APP_DIR"

if [[ "${EUID}" -eq 0 ]]; then
  RUN_USER="${SUDO_USER:-ubuntu}"
else
  RUN_USER="$(id -un)"
fi
RUN_GROUP="$(id -gn "$RUN_USER")"

SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
  SUDO="sudo"
fi

echo "==> [1/8] Checking swap memory (prevents OOM on t3.small / t3.micro during build)..."
TOTAL_RAM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
TOTAL_SWAP_KB="$(awk '/SwapTotal/ {print $2}' /proc/meminfo)"
if [[ "$TOTAL_RAM_KB" -lt 3500000 && "$TOTAL_SWAP_KB" -eq 0 && ! -f /swapfile ]]; then
  echo "    Creating 2G /swapfile..."
  $SUDO fallocate -l 2G /swapfile || $SUDO dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  $SUDO chmod 600 /swapfile
  $SUDO mkswap /swapfile >/dev/null
  $SUDO swapon /swapfile
  if ! grep -q '^/swapfile ' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' | $SUDO tee -a /etc/fstab >/dev/null
  fi
fi

echo "==> [2/8] Installing system dependencies (Python, Nginx, eSpeak NG, Node.js 22)..."
$SUDO apt-get update -qq
$SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git curl ca-certificates gnupg nginx espeak-ng python3 python3-venv python3-pip

NEED_NODE=0
if ! command -v node >/dev/null 2>&1; then
  NEED_NODE=1
else
  NODE_MAJOR="$(node -v | sed -E 's/^v([0-9]+).*/\1/')"
  if [[ "$NODE_MAJOR" -lt 20 ]]; then
    NEED_NODE=1
  fi
fi

if [[ "$NEED_NODE" -eq 1 ]]; then
  echo "    Installing Node.js 22.x..."
  curl -fsSL https://deb.nodesource.com/setup_22.x | $SUDO -E bash - >/dev/null
  $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs
fi

echo "==> [3/8] Creating Python virtual environment and installing backend packages..."
if [[ ! -d ".venv" ]]; then
  python3 -m venv .venv
fi
.venv/bin/python -m pip install --upgrade pip -q
.venv/bin/pip install -r requirements.txt -q

echo "==> [4/8] Building frontend dashboard..."
npm --prefix frontend ci --no-audit --no-fund
npm --prefix frontend run build

echo "==> [5/8] Preparing model and unified SQLite database..."
mkdir -p models outputs
if [[ ! -f "models/creditsetu_model.joblib" ]]; then
  echo "    Training model bundle (~15s)..."
  .venv/bin/python -m src.train
fi

if [[ ! -f "outputs/creditsetu-unified.sqlite3" ]]; then
  if [[ -f "deploy/seed/creditsetu-unified.sqlite3" ]]; then
    echo "    Copying unified demo database snapshot..."
    cp deploy/seed/creditsetu-unified.sqlite3 outputs/creditsetu-unified.sqlite3
  else
    echo "    Seeding fresh database..."
    DATABASE_URL="sqlite:///$APP_DIR/outputs/creditsetu-unified.sqlite3" .venv/bin/python scripts/seed_demo.py
  fi
fi

echo "==> [6/8] Configuring .env for EC2..."
.venv/bin/python - "$APP_DIR" "${GEMINI_API_KEY:-}" <<'PY'
import secrets
import sys
from pathlib import Path

app_dir = Path(sys.argv[1])
cli_gemini = sys.argv[2].strip()
env_path = app_dir / ".env"
example_path = app_dir / ".env.example"

env_existed = env_path.exists()
if env_existed:
    lines = env_path.read_text(encoding="utf-8").splitlines()
else:
    lines = example_path.read_text(encoding="utf-8").splitlines()

kv = {}
for line in lines:
    s = line.strip()
    if s and not s.startswith("#") and "=" in s:
        k, v = s.split("=", 1)
        kv[k.strip()] = v.strip()

updates = {
    "DATABASE_URL": f"sqlite:///{app_dir}/outputs/creditsetu-unified.sqlite3",
    "API_HOST": "127.0.0.1",
    "API_PORT": "8000",
    "DEBUG": "false",
    "APP_ENV": (kv.get("APP_ENV") or "development") if env_existed else "development",
    "COOKIE_SECURE": (kv.get("COOKIE_SECURE") or "0") if env_existed else "0",
    "OTP_MOCK": kv.get("OTP_MOCK") or "1",
    "DEMO_LOGIN": kv.get("DEMO_LOGIN") or "1",
    "SECRET_KEY": kv.get("SECRET_KEY") if len(kv.get("SECRET_KEY", "").strip('"\'')) >= 32 else secrets.token_urlsafe(48),
}
if cli_gemini:
    updates["GEMINI_API_KEY"] = cli_gemini

seen = set()
out = []
for line in lines:
    stripped = line.strip()
    matched = None
    if "=" in stripped:
        cand = stripped.lstrip("#").strip().split("=", 1)[0].strip()
        if cand in updates:
            matched = cand
    if matched:
        if matched not in seen:
            out.append(f"{matched}={updates[matched]}")
            seen.add(matched)
    else:
        out.append(line)

for k, v in updates.items():
    if k not in seen:
        out.append(f"{k}={v}")

env_path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY

if [[ "${EUID}" -eq 0 ]]; then
  chown -R "${RUN_USER}:${RUN_GROUP}" "$APP_DIR/.venv" "$APP_DIR/outputs" "$APP_DIR/models" "$APP_DIR/.env" "$APP_DIR/frontend/dist"
fi

echo "==> [7/8] Installing systemd background service (creditsetu)..."
$SUDO tee /etc/systemd/system/creditsetu.service >/dev/null <<EOF
[Unit]
Description=CreditSetu Unified FastAPI & Frontend Server
After=network.target

[Service]
Type=simple
User=${RUN_USER}
Group=${RUN_GROUP}
WorkingDirectory=${APP_DIR}
Environment="PYTHONUNBUFFERED=1"
ExecStart=${APP_DIR}/.venv/bin/python -m uvicorn src.api.main:app --host 127.0.0.1 --port 8000 --proxy-headers --forwarded-allow-ips=127.0.0.1
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable creditsetu
$SUDO systemctl restart creditsetu

echo "==> [8/8] Configuring Nginx reverse proxy on port 80 (HTTP + SSE + WebSockets)..."
$SUDO tee /etc/nginx/conf.d/creditsetu_upgrade.conf >/dev/null <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

$SUDO tee /etc/nginx/sites-available/creditsetu >/dev/null <<'EOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    client_max_body_size 16M;

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 300s;
    }
}
EOF

$SUDO rm -f /etc/nginx/sites-enabled/default
$SUDO ln -sf /etc/nginx/sites-available/creditsetu /etc/nginx/sites-enabled/creditsetu
$SUDO nginx -t
$SUDO systemctl enable nginx
$SUDO systemctl restart nginx

echo "==> Verifying service health..."
for i in $(seq 1 30); do
  if curl -fsS http://127.0.0.1/api/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

HEALTH_JSON="$(curl -fsS http://127.0.0.1/api/health)"
echo "    Health check: $HEALTH_JSON"

IMDS_TOKEN="$(curl -fsS -m 2 -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)"
PUBLIC_IP=""
if [[ -n "$IMDS_TOKEN" ]]; then
  PUBLIC_IP="$(curl -fsS -m 2 -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || true)"
fi
if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP="$(curl -fsS -m 3 https://checkip.amazonaws.com 2>/dev/null || echo '<YOUR-EC2-PUBLIC-IP>')"
fi

echo ""
echo "============================================================"
echo "CreditSetu is live and running in the background (systemd)!"
echo "Open in browser: http://${PUBLIC_IP}"
echo "To add/update your Gemini key later:"
echo "  nano ${APP_DIR}/.env   (set GEMINI_API_KEY=...)"
echo "  sudo systemctl restart creditsetu"
echo "============================================================"
