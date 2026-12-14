#!/usr/bin/env bash
set -euo pipefail

# Bare-metal Ubuntu setup for sing-box:
#   - VLESS + Reality (TCP 443)
#   - Hysteria 2 (UDP 443, verified Let's Encrypt cert via Cloudflare DNS-01)
#   - Built-in userspace Tailscale endpoint to route "home" user via your US home exit node

if [[ ${EUID} -ne 0 ]]; then
  echo "Run as root: sudo TS_EXIT_NODE=... HY2_DOMAIN=... CF_API_TOKEN=... ACME_EMAIL=... bash $0" >&2
  exit 1
fi

TS_EXIT_NODE="${TS_EXIT_NODE:-}"
TS_AUTH_KEY="${TS_AUTH_KEY:-}"
TS_HOSTNAME="${TS_HOSTNAME:-do-china-relay}"
REALITY_SNI="${REALITY_SNI:-icloud.com}"
HY2_DOMAIN="${HY2_DOMAIN:-}"
CF_API_TOKEN="${CF_API_TOKEN:-}"
ACME_EMAIL="${ACME_EMAIL:-}"
HY2_MASQ="${HY2_MASQ:-https://www.bing.com}"

[[ -z "${TS_EXIT_NODE}" ]] && read -r -p "Home Tailscale exit node (100.x.y.z or hostname): " TS_EXIT_NODE
[[ -z "${TS_AUTH_KEY}" ]] && read -r -p "Tailscale auth key (optional, press Enter for login URL in logs): " TS_AUTH_KEY
[[ -z "${HY2_DOMAIN}" ]] && read -r -p "VPS Cloudflare subdomain for Hysteria 2 (e.g. node.example.com): " HY2_DOMAIN
[[ -z "${CF_API_TOKEN}" ]] && read -r -s -p "Cloudflare API token (Zone:Read + DNS:Edit): " CF_API_TOKEN && echo
[[ -z "${ACME_EMAIL}" ]] && read -r -p "Email for Let's Encrypt ACME notices: " ACME_EMAIL

for var in TS_EXIT_NODE HY2_DOMAIN CF_API_TOKEN ACME_EMAIL; do
  if [[ -z "${!var}" ]]; then
    echo "${var} is required." >&2
    exit 1
  fi
done

echo "==> Installing sing-box from official SagerNet APT repository..."
apt-get update -qq
apt-get install -y -qq curl ca-certificates ufw

mkdir -p /etc/apt/keyrings
curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
chmod a+r /etc/apt/keyrings/sagernet.asc
cat >/etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF

apt-get update -qq
apt-get install -y -qq sing-box

SB_VER="$(sing-box version)"
SB_NUM="$(awk 'NR==1 {print $3}' <<<"${SB_VER}")"
if [[ "$(printf '%s\n' 1.14.0 "${SB_NUM}" | sort -V | head -1)" != "1.14.0" ]]; then
  echo "ERROR: sing-box ${SB_NUM} is too old; tls.certificate_provider needs 1.14.0+." >&2
  exit 1
fi
for tag in with_tailscale with_acme with_quic; do
  if ! grep -q "${tag}" <<<"${SB_VER}"; then
    echo "ERROR: installed sing-box lacks ${tag} build tag." >&2
    echo "${SB_VER}" >&2
    exit 1
  fi
done

# Ensure sing-box system user exists (matches upstream systemd unit)
if ! id -u sing-box >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin sing-box
fi

# Client secrets persist here so re-running the script keeps existing client profiles working.
SECRETS_FILE=/root/sing-box-secrets.env
if [[ -f "${SECRETS_FILE}" ]]; then
  echo "==> Reusing client keys from ${SECRETS_FILE} (delete it to rotate all keys)..."
  # shellcheck disable=SC1090
  source "${SECRETS_FILE}"
else
  echo "==> Generating keys..."
  UUID_VPS="$(sing-box generate uuid)"
  UUID_HOME="$(sing-box generate uuid)"
  KEYPAIR="$(sing-box generate reality-keypair)"
  REALITY_PRIV="$(awk '/PrivateKey:/ {print $2}' <<<"${KEYPAIR}")"
  REALITY_PUB="$(awk '/PublicKey:/ {print $2}' <<<"${KEYPAIR}")"
  REALITY_SID="$(sing-box generate rand --hex 8)"
  HY2_PASS_VPS="$(sing-box generate rand --hex 16)"
  HY2_PASS_HOME="$(sing-box generate rand --hex 16)"
  (
    umask 077
    for var in UUID_VPS UUID_HOME REALITY_PRIV REALITY_PUB REALITY_SID HY2_PASS_VPS HY2_PASS_HOME; do
      printf '%s=%q\n' "${var}" "${!var}"
    done >"${SECRETS_FILE}"
  )
fi

mkdir -p /etc/sing-box /var/lib/sing-box/certmagic

# Back up any existing config outside /etc/sing-box because sing-box.service uses -C /etc/sing-box
if [[ -f /etc/sing-box/config.json ]]; then
  cp /etc/sing-box/config.json "/root/sing-box-config.json.bak.$(date +%s)"
fi

cat >/etc/sing-box/config.json <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "reality-in",
      "listen": "::",
      "listen_port": 443,
      "users": [
        {
          "name": "vps",
          "uuid": "${UUID_VPS}",
          "flow": "xtls-rprx-vision"
        },
        {
          "name": "home",
          "uuid": "${UUID_HOME}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_SNI}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${REALITY_SNI}",
            "server_port": 443
          },
          "private_key": "${REALITY_PRIV}",
          "short_id": ["${REALITY_SID}"]
        }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": 443,
      "up_mbps": 100,
      "down_mbps": 100,
      "users": [
        {
          "name": "vps",
          "password": "${HY2_PASS_VPS}"
        },
        {
          "name": "home",
          "password": "${HY2_PASS_HOME}"
        }
      ],
      "masquerade": "${HY2_MASQ}",
      "tls": {
        "enabled": true,
        "server_name": "${HY2_DOMAIN}",
        "alpn": ["h3"],
        "certificate_provider": {
          "type": "acme",
          "domain": ["${HY2_DOMAIN}"],
          "data_directory": "/var/lib/sing-box/certmagic",
          "email": "${ACME_EMAIL}",
          "dns01_challenge": {
            "provider": "cloudflare",
            "api_token": "${CF_API_TOKEN}"
          }
        }
      }
    }
  ],
  "endpoints": [
    {
      "type": "tailscale",
      "tag": "home-ts",
      "state_directory": "tailscale",
      "auth_key": "${TS_AUTH_KEY}",
      "hostname": "${TS_HOSTNAME}",
      "accept_routes": true,
      "exit_node": "${TS_EXIT_NODE}",
      "exit_node_allow_lan_access": false
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "auth_user": ["home"],
        "action": "route",
        "outbound": "home-ts"
      }
    ],
    "final": "direct"
  }
}
EOF

chown root:sing-box /etc/sing-box/config.json
chmod 640 /etc/sing-box/config.json
chown -R sing-box:sing-box /var/lib/sing-box

echo "==> Validating config..."
sing-box check -c /etc/sing-box/config.json

echo "==> Enabling BBR congestion control (helps TCP Reality on lossy routes)..."
cat >/etc/sysctl.d/99-sing-box-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
sysctl --system >/dev/null

echo "==> Enabling automatic Ubuntu security + bug-fix updates..."
apt-get install -y -qq unattended-upgrades
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
# Ubuntu origins only: sing-box (SagerNet repo) is upgraded by hand so a breaking release can't cut you off mid-trip.
cat >/etc/apt/apt.conf.d/52sing-box-unattended <<'EOF'
Unattended-Upgrade::Allowed-Origins { "${distro_id}:${distro_codename}-updates"; };
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
// Reboot only when an update needs it; 20:00 UTC (DigitalOcean default clock) = 04:00 China time.
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "20:00";
EOF

echo "==> Configuring UFW firewall (keeping SSH open)..."
ufw allow OpenSSH >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 443/udp >/dev/null
ufw --force enable >/dev/null

systemctl daemon-reload
systemctl enable sing-box
systemctl restart sing-box

PUBLIC_IP="$(curl -4 -fsS --max-time 5 https://api.ipify.org || hostname -I | awk '{print $1}')"

cat <<EOF

====================================================================
Setup complete! Import these 4 URIs into your client:

1) DO Fast — VLESS + Reality (TCP 443, stealth default):
vless://${UUID_VPS}@${PUBLIC_IP}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#DO-Fast-Reality

2) DO Home IP — VLESS + Reality (via Tailscale exit node):
vless://${UUID_HOME}@${PUBLIC_IP}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#DO-Home-Reality

3) DO Fast — Hysteria 2 (UDP 443, verified TLS speed fallback):
hysteria2://${HY2_PASS_VPS}@${HY2_DOMAIN}:443?sni=${HY2_DOMAIN}#DO-Fast-HY2

4) DO Home IP — Hysteria 2 (via Tailscale exit node, verified TLS):
hysteria2://${HY2_PASS_HOME}@${HY2_DOMAIN}:443?sni=${HY2_DOMAIN}#DO-Home-HY2
====================================================================

Next checks (allow ~20s for first Let's Encrypt DNS-01 cert):
  ss -lntup | grep sing-box
  journalctl -u sing-box -n 50 --no-pager
EOF
