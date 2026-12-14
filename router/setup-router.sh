#!/bin/sh
# Whole-network sing-box client for Asuswrt-Merlin (RT-BE86U) with Entware on USB.
# Every LAN device goes through the SFO3 VPS (Reality + Hysteria 2, auto-picked);
# Chinese sites/IPs go direct. POSIX sh: Merlin's shell is busybox ash, not bash.
#
# Usage (on the router, over SSH):
#   VPS_IP=1.2.3.4 HY2_DOMAIN=node.example.com ROUTER_EXIT=vps sh setup-router.sh
# Needs /opt/etc/sing-box/secrets.env copied from the VPS (/root/sing-box-secrets.env).
set -eu

VPS_IP="${VPS_IP:?set VPS_IP to the Droplet IPv4}"
HY2_DOMAIN="${HY2_DOMAIN:?set HY2_DOMAIN, e.g. node.example.com}"
ROUTER_EXIT="${ROUTER_EXIT:-vps}"   # vps = DigitalOcean IP, home = US home IP via Tailscale
REALITY_SNI="${REALITY_SNI:-icloud.com}"
HY2_UP="${HY2_UP:-20}"
HY2_DOWN="${HY2_DOWN:-100}"

ETC=/opt/etc/sing-box
LIB=/opt/var/lib/sing-box
BIN=/opt/sbin/sing-box
SECRETS="${ETC}/secrets.env"

[ -d /opt/bin ] || { echo "Entware not found in /opt: install it with amtm first." >&2; exit 1; }
[ "$(uname -m)" = aarch64 ] || { echo "Expected aarch64, got $(uname -m)." >&2; exit 1; }
[ -f "${SECRETS}" ] || { echo "Missing ${SECRETS}: copy /root/sing-box-secrets.env from the VPS." >&2; exit 1; }
. "${SECRETS}"

case "${ROUTER_EXIT}" in
  vps)  UUID="${UUID_VPS}";  HY2_PASS="${HY2_PASS_VPS}" ;;
  home) UUID="${UUID_HOME}"; HY2_PASS="${HY2_PASS_HOME}" ;;
  *) echo "ROUTER_EXIT must be vps or home." >&2; exit 1 ;;
esac

# GitHub is blocked in China: the binary is only downloaded on first run (do it in the US) or with SB_UPGRADE=1.
if [ ! -x "${BIN}" ] || [ "${SB_UPGRADE:-0}" = 1 ]; then
  TAG="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest | sed -n 's/.*"tag_name": *"\(v[^"]*\)".*/\1/p')"
  [ -n "${TAG}" ] || { echo "Could not look up the latest sing-box release." >&2; exit 1; }
  VER="${TAG#v}"
  echo "==> Installing sing-box ${VER} (linux-arm64-musl)..."
  TMP="/tmp/sb-install.$$"  # Merlin's busybox has no mktemp
  rm -rf "${TMP}" && mkdir -p "${TMP}"
  curl -fsSL -o "${TMP}/sb.tgz" "https://github.com/SagerNet/sing-box/releases/download/${TAG}/sing-box-${VER}-linux-arm64-musl.tar.gz"
  tar -xzf "${TMP}/sb.tgz" -C "${TMP}"
  install -m 755 "${TMP}/sing-box-${VER}-linux-arm64-musl/sing-box" "${BIN}" 2>/dev/null \
    || { cp "${TMP}/sing-box-${VER}-linux-arm64-musl/sing-box" "${BIN}" && chmod 755 "${BIN}"; }
  rm -rf "${TMP}"
fi

mkdir -p "${ETC}" "${LIB}" /opt/var/log
chmod 600 "${SECRETS}"

echo "==> Writing ${ETC}/config.json (exit: ${ROUTER_EXIT})..."
umask 077
cat >"${ETC}/config.json" <<EOF
{
  "log": { "level": "warn", "output": "/opt/var/log/sing-box.log", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "https", "tag": "remote", "server": "1.1.1.1", "detour": "proxy" },
      { "type": "udp", "tag": "local", "server": "223.5.5.5" }
    ],
    "rules": [ { "rule_set": "geosite-cn", "server": "local" } ],
    "final": "remote",
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "interface_name": "sbtun",
      "address": ["172.19.0.1/30"],
      "auto_route": true
    }
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "reality",
      "server": "${VPS_IP}",
      "server_port": 443,
      "uuid": "${UUID}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_SNI}",
        "utls": { "enabled": true, "fingerprint": "chrome" },
        "reality": { "enabled": true, "public_key": "${REALITY_PUB}", "short_id": "${REALITY_SID}" }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hy2",
      "server": "${HY2_DOMAIN}",
      "server_port": 443,
      "password": "${HY2_PASS}",
      "up_mbps": ${HY2_UP},
      "down_mbps": ${HY2_DOWN},
      "tls": { "enabled": true, "server_name": "${HY2_DOMAIN}", "alpn": ["h3"] }
    },
    { "type": "urltest", "tag": "proxy", "outbounds": ["reality", "hy2"] },
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "auto_detect_interface": true,
    "default_domain_resolver": "local",
    "rule_set": [
      { "type": "remote", "tag": "geosite-cn", "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs", "download_detour": "proxy" },
      { "type": "remote", "tag": "geoip-cn", "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs", "download_detour": "proxy" }
    ],
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "ip_is_private": true, "outbound": "direct" },
      { "rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct" }
    ],
    "final": "proxy"
  },
  "experimental": {
    "cache_file": { "enabled": true, "path": "${LIB}/cache.db" }
  }
}
EOF
umask 022

"${BIN}" check -c "${ETC}/config.json"

echo "==> Installing Entware service (starts when the USB drive mounts at boot)..."
cat >/opt/etc/init.d/S99sing-box <<EOF
#!/bin/sh
ENABLED=yes
PROCS=sing-box
ARGS="run -c ${ETC}/config.json -D ${LIB}"
PREARGS=""
PRECMD="modprobe tun"
DESC=\$PROCS
PATH=/opt/sbin:/opt/bin:/opt/usr/sbin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin
. /opt/etc/init.d/rc.func
EOF
chmod 755 /opt/etc/init.d/S99sing-box

echo "==> Allowing LAN traffic into the tun interface (re-applied on every firewall restart)..."
FW=/jffs/scripts/firewall-start
[ -f "${FW}" ] || printf '#!/bin/sh\n' >"${FW}"
if ! grep -q 'sbtun' "${FW}"; then
  cat >>"${FW}" <<'EOF'
# sing-box tun
for r in "INPUT -i sbtun" "FORWARD -i sbtun" "FORWARD -o sbtun"; do iptables -C $r -j ACCEPT 2>/dev/null || iptables -I $r -j ACCEPT; done
EOF
fi
chmod 755 "${FW}"
for r in "INPUT -i sbtun" "FORWARD -i sbtun" "FORWARD -o sbtun"; do iptables -C $r -j ACCEPT 2>/dev/null || iptables -I $r -j ACCEPT; done

/opt/etc/init.d/S99sing-box restart

echo
echo "Done. From a LAN device, https://ifconfig.me should show the ${ROUTER_EXIT} exit IP."
echo "Logs: tail -f /opt/var/log/sing-box.log"
