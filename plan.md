# China VPN & Home Access Plan

## Architecture (Bare Metal, Single Binary on VPS)

`sing-box` 1.14+ (Tailscale endpoint since 1.12; the ACME `certificate_provider` used here needs 1.14) includes a built-in userspace Tailscale endpoint, so the DigitalOcean VPS only needs **one package (`sing-box`) and one config file**—no separate `tailscaled` daemon and no open ports on your home router.

```text
[Mac / iOS / Android in China]
          │
          ├── VLESS + Reality (TCP 443)  ── stealthiest default, no domain needed
          └── Hysteria 2      (UDP 443)  ── powers through evening packet loss
          ▼
[DigitalOcean SFO3 — Ubuntu 26.04]
   │  sing-box (port 443 TCP+UDP, two users per protocol)
   │
   ├── User "vps"  ──▶ Direct internet (fast DO exit)
   │
   └── User "home" ──▶ Built-in Tailscale endpoint (userspace, TCP+UDP)
                             │  US-to-US WireGuard (outside GFW)
                             ▼
                      [Mid-US Home Server — existing Tailscale exit node]
                             ▼
                      US residential IP + Home LAN
```

---

## VLESS + Reality vs. Hysteria 2 (Plain English)

| Protocol | Transport | Best At | Tradeoff |
| :--- | :--- | :--- | :--- |
| **VLESS + Reality** | TCP 443 | **Stealth.** Looks like normal HTTPS to `icloud.com`. Needs no domain or cert. | Slows down when international packet loss spikes (common on DO during China evenings). |
| **Hysteria 2** | UDP 443 | **Speed under packet loss.** QUIC + Brutal congestion control keeps throughput high on congested routes like DigitalOcean (Brutal only kicks in when you set up/down Mbps in the client; otherwise it uses BBR). | Some Chinese ISPs throttle UDP at peak hours; uses a real Let's Encrypt cert via Cloudflare DNS-01 (auto-renewed by `sing-box`, no port 80 needed). |

Running **both** on the same `sing-box` instance costs ~20 lines of JSON and lets you tap between them in your client whenever one slows down.

---

## Step 0: Cloudflare Domain & API Token

1. **Get your domain on Cloudflare:**
   - Register a new domain via **Cloudflare Registrar** (~$10/yr at-cost, auto-renew on, no 30-day confirmation), **or** add a domain you already own and point its nameservers to Cloudflare.
2. **Create two scoped API tokens**, one for the VPS and one for the home server (**My Profile → API Tokens → Create Token → Custom Token**), each with:
   - Permissions: **Zone → Zone → Read** and **Zone → DNS → Edit**
   - Zone Resources: **Include → Specific zone → `<your-domain>`**
   - *(Separate tokens mean a compromised machine can be revoked without breaking the other. Note your **Zone ID** from the domain's Overview page for Step 4.)*
3. **Plan your two subdomains** (both **DNS-only / grey cloud**, never orange-proxied):
   - `node.<your-domain>` → `A` record pointing to your DigitalOcean Droplet IP (create this right after Step 1's IP check).
   - `home.<your-domain>` → created and updated automatically by Step 4's DDNS script.

---

## Step 1: Provision DigitalOcean Droplet (Check IP First!)

DigitalOcean uses standard US routes (not CN2 GIA) and recycles IPs that previous tenants may have gotten blocked in China.

1. Create an **Ubuntu 26.04 Droplet in `SFO3`** (San Francisco, cheapest $4–$6/mo plan is plenty).
2. **Before setting anything up**, check your Droplet's IPv4 on [ping.pe](https://ping.pe) or [itdog.cn](https://www.itdog.cn/tcping/) (TCP port 22 from mainland China nodes):
   - If China nodes time out while US/EU nodes reply, **the IP is pre-blocked**. Destroy the Droplet and create a fresh one until China nodes can reach it.
3. Add a Cloudflare `A` record for `node.<your-domain>` → `<DROPLET_IP>` with **Proxy status OFF (DNS-only)**.

---

## Step 2: Set Up the DigitalOcean VPS

1. In the Tailscale admin console (**Settings → Keys**), generate a **reusable or one-off auth key** (non-ephemeral, or skip it and open the login URL `sing-box` prints in `journalctl`).
2. Copy `vps/setup-vps.sh` to the Droplet and run it:

```bash
scp vps/setup-vps.sh root@<DROPLET_IP>:~
ssh root@<DROPLET_IP>
TS_EXIT_NODE="<home-tailscale-ip-or-name>" \
TS_AUTH_KEY="tskey-auth-..." \
HY2_DOMAIN="node.<your-domain>" \
CF_API_TOKEN="<vps-cloudflare-api-token>" \
ACME_EMAIL="<you@example.com>" \
bash ~/setup-vps.sh
```

What the script does:
- Installs `sing-box` from the official SagerNet APT repo (verifies `with_tailscale` and `with_acme`).
- Generates fresh UUIDs, Reality keypair, and Hysteria 2 passwords, saved to `/root/sing-box-secrets.env`. Re-running the script reuses them, so existing client profiles keep working; delete that file only if you want to rotate every key.
- Configures built-in Let's Encrypt ACME via **Cloudflare DNS-01** for `node.<your-domain>` (auto-renews, no port 80 needed, verified TLS with no `insecure=1`).
- Writes `/etc/sing-box/config.json`, validates it with `sing-box check`, enables BBR, and starts `sing-box.service` (enabled at boot, so it comes back after every reboot along with the Tailscale login and certificate, which are kept on disk).
- Turns on daily automatic Ubuntu security and bug-fix updates. The server reboots itself only when an update needs it (e.g. a new kernel), at 20:00 UTC = 04:00 China time. `sing-box` itself is **not** auto-updated: upgrade it yourself before a trip with `apt-get install --only-upgrade sing-box && sing-box check -C /etc/sing-box && systemctl restart sing-box`.
- Opens SSH + `443/tcp` + `443/udp` in `ufw` (without locking out SSH).
- Prints **4 client URIs** (`DO-Fast-Reality`, `DO-Home-Reality`, `DO-Fast-HY2`, `DO-Home-HY2`). Reality connects by raw IP (no DNS lookup for your domain from China); Hysteria 2 connects via `node.<your-domain>` with verified TLS.

Verify Tailscale joined and the Let's Encrypt cert issued cleanly (~15–30s on first boot):
```bash
journalctl -u sing-box -n 50 --no-pager
unattended-upgrade --dry-run --debug 2>&1 | grep -i 'allowed origins'   # should list -security and -updates
```
Before you travel, run `reboot` once and confirm all 4 profiles reconnect without you touching anything.

Confirm `do-china-relay` appears in your Tailscale admin console and that your ACLs allow it to use your home exit node. Then open the machine's **⋯ menu → Disable key expiry**; otherwise the node key expires after 180 days and both `DO-Home-*` profiles stop working, possibly mid-trip.

Save the 4 printed URIs somewhere outside China (password manager) before you leave.

---

## Step 3: Import Clients & Test Before Traveling

Paste the 4 printed URIs into your client on each device. For the two Hysteria 2 profiles, also set upload/download bandwidth by hand in the client (e.g. 20 up / 100 down Mbps); the URI can't carry it, and without it the client uses BBR instead of Brutal.
- **iOS:** Shadowrocket or `sing-box` (sing-box MT on App Store)
- **Android:** v2rayNG, Hiddify, or `sing-box` (SFA)
- **macOS:** Hiddify, Clash Verge Rev, or `sing-box` (SFM)

Test all 4 profiles before leaving the US:
- `DO-Fast-*` → [ifconfig.me](https://ifconfig.me) shows your **DigitalOcean IP**.
- `DO-Home-*` → [ifconfig.me](https://ifconfig.me) shows your **Mid-US home IP** and reaches your Tailscale devices by their `100.x` IPs (MagicDNS names don't resolve, since lookups happen on the VPS). Reaching other devices on the home LAN needs the home server to advertise that subnet as a route, approved in the admin console.

Also grab a **foreign roaming eSIM** (3HK / Nomad / Airalo) as an out-of-band backup.

---

## Step 3b: Whole-Network Router in China (Asus RT-BE86U, Asuswrt-Merlin)

Every device on the router's Wi-Fi/LAN (TVs, consoles, guests' phones) goes through the VPS with no app. The router runs the same `sing-box` as a client: it auto-picks Reality or Hysteria 2 (whichever answers faster, switching if one dies), sends Chinese sites/IPs direct (WeChat, Alipay and banks dislike US IPs), and resolves everything else over DNS-over-HTTPS through the tunnel. **Do all of this in the US**: the script downloads `sing-box` and the China rule sets from GitHub, which is blocked in China.

1. **Router prep (web UI):**
   - Flash the latest Asuswrt-Merlin for RT-BE86U.
   - **Administration → System:** Enable JFFS custom scripts = Yes; Enable SSH = LAN only.
   - **LAN → Switch Control:** NAT Acceleration = Disable (hardware offload can skip the tunnel).
   - **IPv6:** Connection type = Disable (the tunnel is IPv4-only; IPv6 would leak around it).
   - **Administration → System → NTP server:** `ntp.aliyun.com` (`pool.ntp.org` is unreliable in China, and a wrong clock breaks TLS/Reality).
2. **USB + Entware** (amtm can't be used from China: its downloads all redirect to diversion.ch, which is unreachable even via Astrill). Plug in a USB drive (erased), SSH in:

```sh
service stop_nasapps; umount /tmp/mnt/<current-label>
mke2fs -t ext4 -L ENTWARE -F /dev/sda1
mkdir -p /tmp/mnt/ENTWARE && mount -t ext4 /dev/sda1 /tmp/mnt/ENTWARE
mkdir -p /tmp/mnt/ENTWARE/entware && rm -rf /tmp/opt && ln -s /tmp/mnt/ENTWARE/entware /tmp/opt
curl -fsSL http://bin.entware.net/aarch64-k3.10/installer/generic.sh | sh
```

   Then add the boot hooks in `/jffs/scripts` (all `chmod 755`): `pre-mount` runs `e2fsck -p` on the ENTWARE drive; `post-mount` links `/tmp/opt` and, once `nvram get ntp_ready` is `1`, runs `/opt/etc/init.d/rc.unslung start` in the background (sing-box dies if started before the clock is set); `unmount` and `services-stop` run `rc.unslung stop`. Copies of the live ones are on the router.
3. **Copy the VPS keys and the script to the router** (Merlin's SSH user is your router admin name):

```bash
ssh root@<DROPLET_IP> cat /root/sing-box-secrets.env > /tmp/sb-secrets.env
ssh <admin>@<ROUTER_IP> 'mkdir -p /opt/etc/sing-box && cat > /opt/etc/sing-box/secrets.env' < /tmp/sb-secrets.env
ssh <admin>@<ROUTER_IP> 'cat > /tmp/setup-router.sh' < router/setup-router.sh
rm /tmp/sb-secrets.env
```

4. **Run it on the router:**

```bash
ssh <admin>@<ROUTER_IP>
VPS_IP="<DROPLET_IP>" HY2_DOMAIN="node.<your-domain>" ROUTER_EXIT=vps sh /tmp/setup-router.sh
```

   `ROUTER_EXIT=vps` exits at the DigitalOcean IP; `ROUTER_EXIT=home` exits at your US home IP via Tailscale. To switch later (works in China, no GitHub needed), re-run the same command with the other value. Upgrade `sing-box` with `SB_UPGRADE=1` (US only). The service starts at boot once the USB drive mounts.

5. **Test before leaving:** from a LAN device, [ifconfig.me](https://ifconfig.me) shows the exit IP, `baidu.com` loads, and `tail /opt/var/log/sing-box.log` on the router shows no errors. Reboot the router once and re-check.

In China, plug the router's WAN port into the apartment/hotel network (double NAT is fine). If `sing-box` stops, traffic falls back to the direct, unprotected connection rather than going dead, so check ifconfig.me if things feel suspiciously fast or blocked sites fail.

---

## Step 4: Migrate Home DDNS to Cloudflare (Bare Metal)

Independent of the China VPN—run this on your Mid-US home server using the home Cloudflare API token and Zone ID from Step 0:

```bash
sudo bash home/install-ddns.sh
sudo nano /etc/cloudflare-ddns.env   # fill in token, zone ID, and home.<your-domain>
sudo /usr/local/bin/cloudflare-ddns.sh --force
sudo systemctl start cloudflare-ddns.timer
journalctl -u cloudflare-ddns -n 20 --no-pager
```

The updater runs every 5 minutes via a systemd timer, uses only `curl` + `python3` (no extra packages), only calls the Cloudflare API when your public IP changes, and keeps `home.<your-domain>` **DNS-only** (`proxied: false`).
