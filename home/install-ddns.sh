#!/usr/bin/env bash
set -euo pipefail

if [[ ${EUID} -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

install -m 755 "${SCRIPT_DIR}/cloudflare-ddns.sh" /usr/local/bin/cloudflare-ddns.sh

if [[ ! -f /etc/cloudflare-ddns.env ]]; then
  cat >/etc/cloudflare-ddns.env <<'EOF'
CF_API_TOKEN=replace_with_scoped_cloudflare_token
CF_ZONE_ID=replace_with_zone_id
CF_RECORD_NAME=home.example.com
EOF
  chmod 600 /etc/cloudflare-ddns.env
fi

cat >/etc/systemd/system/cloudflare-ddns.service <<'EOF'
[Unit]
Description=Update Cloudflare DDNS A record
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/cloudflare-ddns.sh
EOF

cat >/etc/systemd/system/cloudflare-ddns.timer <<'EOF'
[Unit]
Description=Run Cloudflare DDNS updater every 5 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Unit=cloudflare-ddns.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
# Enabled but not started: the env file still holds placeholders until you edit it.
systemctl enable cloudflare-ddns.timer

echo "Installed. Next:"
echo "  1. Edit /etc/cloudflare-ddns.env with your Cloudflare token, Zone ID, and hostname"
echo "  2. Test with: sudo /usr/local/bin/cloudflare-ddns.sh --force"
echo "  3. Start the 5-minute timer: sudo systemctl start cloudflare-ddns.timer"
