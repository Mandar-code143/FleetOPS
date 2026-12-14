#!/usr/bin/env bash
set -euo pipefail

: "${FLEETOPS_URL:?Set FLEETOPS_URL to the FleetOps server URL}"
: "${FLEETOPS_TOKEN:?Set FLEETOPS_TOKEN to the enrollment token}"

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "FleetOps agent supports Linux hosts only." >&2
  exit 1
fi
if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this installer as root (for example: sudo FLEETOPS_URL=... FLEETOPS_TOKEN=... bash)." >&2
  exit 1
fi
for cmd in curl sha256sum tar install systemctl python3 awk; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required command: $cmd" >&2; exit 1; }
done

ALLOW_INSECURE_HTTP="${FLEETOPS_ALLOW_INSECURE_HTTP:-0}"
if [[ "$ALLOW_INSECURE_HTTP" != "0" && "$ALLOW_INSECURE_HTTP" != "1" ]]; then
  echo "FLEETOPS_ALLOW_INSECURE_HTTP must be 0 or 1." >&2
  exit 1
fi

SERVER="${FLEETOPS_URL%/}"
if ! python3 - "$SERVER" "$ALLOW_INSECURE_HTTP" <<'PY'
import sys
from urllib.parse import urlparse
value, allow_insecure = sys.argv[1], sys.argv[2] == "1"
parsed = urlparse(value)
if parsed.scheme not in {"http", "https"} or not parsed.netloc or parsed.username or parsed.password or any(ch.isspace() for ch in value):
    raise SystemExit(1)
if parsed.scheme == "http" and parsed.hostname not in {"localhost", "127.0.0.1", "::1"} and not allow_insecure:
    raise SystemExit(1)
PY
then
  echo "FLEETOPS_URL must be a valid HTTPS URL (or set FLEETOPS_ALLOW_INSECURE_HTTP=1 for a trusted local lab)." >&2
  exit 1
fi
if ! [[ "$FLEETOPS_TOKEN" =~ ^fo_[0-9A-Fa-f]{13,197}$ ]]; then
  echo "FLEETOPS_TOKEN has an invalid format." >&2
  exit 1
fi
PORT="${FLEETOPS_NODE_EXPORTER_PORT:-9100}"
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "FLEETOPS_NODE_EXPORTER_PORT must be an integer between 1 and 65535." >&2
  exit 1
fi
AGENT_DIR=/opt/fleetops-agent
CONF_DIR=/etc/fleetops-agent
STATE_DIR=/var/lib/fleetops-agent
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if command -v ss >/dev/null 2>&1; then
  if ss -ltn 2>/dev/null | grep -Eq ":${PORT}[[:space:]]"; then
    if ! systemctl is-active --quiet fleetops-node-exporter 2>/dev/null; then
      echo "Port ${PORT} is already in use. Set FLEETOPS_NODE_EXPORTER_PORT to a free port." >&2
      exit 1
    fi
  fi
else
  if ! python3 - "$PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    sock.bind(("0.0.0.0", port))
except OSError:
    raise SystemExit(1)
finally:
    sock.close()
PY
  then
    if ! systemctl is-active --quiet fleetops-node-exporter 2>/dev/null; then
      echo "Port ${PORT} is already in use. Set FLEETOPS_NODE_EXPORTER_PORT to a free port." >&2
      exit 1
    fi
  fi
fi

mkdir -p "$AGENT_DIR" "$CONF_DIR" "$STATE_DIR"
chmod 0700 "$CONF_DIR" "$STATE_DIR"

curl -fsSL "$SERVER/agent/fleetops_agent.py" -o "$TMP_DIR/fleetops_agent.py"
curl -fsSL "$SERVER/agent/SHA256SUMS" -o "$TMP_DIR/SHA256SUMS"
AGENT_SHA="$(awk 'NR==1 {print $1}' "$TMP_DIR/SHA256SUMS")"
if ! [[ "$AGENT_SHA" =~ ^[0-9a-fA-F]{64}$ ]]; then
  echo "Invalid SHA256SUMS payload from server." >&2
  exit 1
fi
echo "${AGENT_SHA}  $TMP_DIR/fleetops_agent.py" | sha256sum -c -
install -m 0755 "$TMP_DIR/fleetops_agent.py" "$AGENT_DIR/fleetops_agent.py"

cat > "$CONF_DIR/config.json" <<EOF
{
  "server_url": "${SERVER}",
  "heartbeat_interval": 15,
  "poll_interval": 3,
  "exporter_port": ${PORT}
}
EOF
chmod 0600 "$CONF_DIR/config.json"

cat > "$CONF_DIR/environment" <<EOF
FLEETOPS_URL=${SERVER}
FLEETOPS_TOKEN=${FLEETOPS_TOKEN}
FLEETOPS_NODE_EXPORTER_PORT=${PORT}
FLEETOPS_ALLOW_INSECURE_HTTP=${ALLOW_INSECURE_HTTP}
EOF
chmod 0600 "$CONF_DIR/environment"

# Install Prometheus node_exporter only when our managed service is not already present.
if ! command -v node_exporter >/dev/null 2>&1 && ! systemctl list-unit-files --type=service 2>/dev/null | grep -q '^fleetops-node-exporter.service'; then
  VERSION="1.12.1"
  ARCH="$(uname -m)"
  case "$ARCH" in
    x86_64) ASSET="node_exporter-${VERSION}.linux-amd64.tar.gz"; SHA="b51d8a76aa2a9156a55d501aca6276fae09e262259a5e4e831d2c2222f084e63";;
    aarch64|arm64) ASSET="node_exporter-${VERSION}.linux-arm64.tar.gz"; SHA="ad35b605f9954b9f1ffddf5ba054bdc5a98d790b9eae5291e1eeb83f1ecbd0e7";;
    *) echo "Unsupported architecture for automatic node_exporter install: $ARCH" >&2; exit 1;;
  esac
  echo "Installing Prometheus node_exporter ${VERSION}..."
  # Verify the pinned official release checksum before installation.
  curl -fsSL "https://github.com/prometheus/node_exporter/releases/download/v${VERSION}/${ASSET}" -o "$TMP_DIR/$ASSET"
  if [[ -n "${FLEETOPS_NODE_EXPORTER_SHA256:-}" ]]; then
    SHA="${FLEETOPS_NODE_EXPORTER_SHA256}"
  fi
  echo "${SHA}  $TMP_DIR/$ASSET" | sha256sum -c -
  useradd --system --no-create-home --shell /usr/sbin/nologin node-exporter 2>/dev/null || true
  rm -rf /opt/node_exporter
  mkdir -p /opt/node_exporter
  tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR"
  install -m 0755 "$TMP_DIR/node_exporter-${VERSION}.linux-"*"/node_exporter" /opt/node_exporter/node_exporter
  chown -R node-exporter:node-exporter /opt/node_exporter
fi

if [[ -x /opt/node_exporter/node_exporter ]]; then
  cat > /etc/systemd/system/fleetops-node-exporter.service <<EOF
[Unit]
Description=FleetOps managed Prometheus Node Exporter
After=network-online.target
Wants=network-online.target

[Service]
User=node-exporter
Group=node-exporter
ExecStart=/opt/node_exporter/node_exporter --web.listen-address=0.0.0.0:${PORT}
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now fleetops-node-exporter.service
fi

curl -fsSL "$SERVER/agent/fleetops-agent.service" -o "$TMP_DIR/fleetops-agent.service"
install -m 0644 "$TMP_DIR/fleetops-agent.service" /etc/systemd/system/fleetops-agent.service
systemctl daemon-reload

# One-shot enrollment/heartbeat before starting the persistent service.
FLEETOPS_URL="$SERVER" FLEETOPS_TOKEN="$FLEETOPS_TOKEN" FLEETOPS_NODE_EXPORTER_PORT="$PORT" FLEETOPS_ALLOW_INSECURE_HTTP="$ALLOW_INSECURE_HTTP" \
  python3 "$AGENT_DIR/fleetops_agent.py" --config "$CONF_DIR/config.json" --once

# Enrollment was successful; the token is no longer needed.
sed -i '/^FLEETOPS_TOKEN=/d' "$CONF_DIR/environment"
systemctl enable --now fleetops-agent.service

for i in {1..10}; do
  if systemctl is-active --quiet fleetops-agent.service; then
    echo "FleetOps agent installed and running."
    systemctl --no-pager --full status fleetops-agent.service | sed -n '1,12p'
    exit 0
  fi
  sleep 1
done

echo "FleetOps agent failed to become active." >&2
journalctl -u fleetops-agent.service --no-pager -n 50 >&2 || true
exit 1
