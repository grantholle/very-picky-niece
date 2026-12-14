#!/usr/bin/env bash
set -euo pipefail

# Minimal bare-metal Cloudflare DDNS updater (requires only curl + python3).
# Config file: /etc/cloudflare-ddns.env (chmod 600)
#   CF_API_TOKEN=
#   CF_ZONE_ID=
#   CF_RECORD_NAME=

ENV_FILE="${CF_ENV_FILE:-/etc/cloudflare-ddns.env}"
CACHE_FILE="${CF_CACHE_FILE:-/var/tmp/cloudflare-ddns.ip}"
FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Missing config: ${ENV_FILE}" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "${ENV_FILE}"
: "${CF_API_TOKEN:?CF_API_TOKEN is required in ${ENV_FILE}}"
: "${CF_ZONE_ID:?CF_ZONE_ID is required in ${ENV_FILE}}"
: "${CF_RECORD_NAME:?CF_RECORD_NAME is required in ${ENV_FILE}}"

get_public_ip() {
  local ip
  ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ ! "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    ip="$(curl -4 -fsS --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/ {print $2}')"
  fi
  if [[ ! "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Failed to determine public IPv4 address." >&2
    exit 1
  fi
  printf '%s' "${ip}"
}

CURRENT_IP="$(get_public_ip)"
if [[ "${FORCE}" -eq 0 && -f "${CACHE_FILE}" && "$(cat "${CACHE_FILE}")" == "${CURRENT_IP}" ]]; then
  exit 0
fi

export CURRENT_IP CF_API_TOKEN CF_ZONE_ID CF_RECORD_NAME
python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request, urllib.parse

token = os.environ["CF_API_TOKEN"]
zone = os.environ["CF_ZONE_ID"]
name = os.environ["CF_RECORD_NAME"]
ip = os.environ["CURRENT_IP"]
base = f"https://api.cloudflare.com/client/v4/zones/{zone}/dns_records"
headers = {
    "Authorization": f"Bearer {token}",
    "Content-Type": "application/json",
}

def cf(method, url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            res = json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        sys.exit(f"Cloudflare API HTTP {e.code}: {e.read().decode(errors='replace')}")
    if not res.get("success"):
        sys.exit(f"Cloudflare API error: {res.get('errors')}")
    return res["result"]

query = urllib.parse.urlencode({"type": "A", "name": name})
records = cf("GET", f"{base}?{query}")

payload = {"type": "A", "name": name, "content": ip, "ttl": 1, "proxied": False}
if records:
    rec = records[0]
    if rec.get("content") == ip and rec.get("proxied") is False:
        print(f"Cloudflare A record {name} already set to {ip}")
        sys.exit(0)
    cf("PATCH", f"{base}/{rec['id']}", payload)
    print(f"Updated Cloudflare A record {name} -> {ip}")
else:
    cf("POST", base, payload)
    print(f"Created Cloudflare A record {name} -> {ip}")
PY

printf '%s\n' "${CURRENT_IP}" >"${CACHE_FILE}"
