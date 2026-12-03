# NodeJS-Hy2

> [中文版本](README.md)

A lightweight Hysteria2 proxy deployment script based on Node.js. The HTTP subscription service (TCP) and Hysteria2 (UDP) share the same port, and the subscription contains only Hysteria2 nodes.

Key Features:
- **Port Reuse**: HTTP subscription service (TCP) and Hysteria2 (UDP) share the same external port (default 3000).
- **Hysteria2 only**: No Tuic / VLESS nodes and no Cloudflare Tunnel.
- **Random subscription path**: When `SUB_PATH` is unset, a random path is generated and persisted in `.subpath`, reused on restart.
- **Flexible configuration**: Environment variables and `.env` file.
- **Docker support**: Ready for Docker deployment.

## Quick Start

### 1. One-Click Installation (Recommended)

Supports Ubuntu / Debian / CentOS / Alpine.

```bash
curl -sL https://raw.githubusercontent.com/DSLZL/nodejs-hy2/main/install.sh | sudo bash
```

**Custom Parameters**:

```bash
# Example: Custom UUID and Port
curl -sL https://raw.githubusercontent.com/DSLZL/nodejs-hy2/main/install.sh | sudo bash -s UUID=your-uuid HY2_PORT=12345
```

### 2. Docker Deployment

```bash
docker run -d \
  --name node-hy2 \
  -p 3000:3000/udp \
  -p 3000:3000/tcp \
  -e HY2_PORT="3000" \
  ghcr.io/dslzl/nodejs-hy2:latest
```

### 3. VPS / Local Run

Requires `curl`, `openssl`, `nodejs`.

```bash
git clone https://github.com/DSLZL/nodejs-hy2.git
cd nodejs-hy2

cp .env.template .env   # optional
chmod +x start.sh
./start.sh
```

### 4. Python Environment (Recommended for PaaS)

- **Entry file**: `main.py`
- **Start command**: `python main.py`

Pre-packaged releases are available on the [Releases](../../releases) page:
- **`nodejs-deploy.zip`**: Node.js only.
- **`python-deploy.zip`**: With Python bootstrapping.

## Configuration

The script loads `.env` from the current directory or reads system environment variables.

> **Priority**: System/platform environment variables **override** `.env`.

| Variable | Default | Description |
| :--- | :--- | :--- |
| `SERVER_PORT` | (empty) | Space-separated list of platform-open ports. When empty, `HY2_PORT` is used and probed for availability. |
| `SUB_PATH` | (random) | Subscription path. When empty, a random path is generated and saved to `.subpath`; otherwise the given value is used. |
| `HY2_PORT` | `3000` | Hysteria2 port, also the HTTP subscription port. |
| `UUID` | (random) | Fixed UUID. When empty, auto-generated and persisted to `.npm/uuid.txt`. |
| `SB_VERSION` | `1.14.7` | sing-box version (official release). |
| `SB_MIRROR` | (empty) | Override sing-box download URL (linux tar.gz mirror). |
| `SYSCTL_TUNE` | `1` | Tune TCP buffers by memory size; needs root, skipped on failure. |
| `SPEEDTEST` | `1` | Measure bandwidth on start and apply it to Hysteria2; on failure no limit. Use `0` to disable. |
| `SPEEDTEST_TTL` | `86400` | Speedtest cache TTL in seconds. |
| `UP_MBPS` / `DOWN_MBPS` | (empty) | Manual bandwidth in Mbps; skips the speedtest. |
| `SNI` | `gateway.icloud.com` | Domain used in the subscription and self-signed cert; delete the old cert after changing. |
| `MASQUERADE_URL` | `https://gateway.icloud.com` | Target reverse-proxied on auth failure; empty disables it and returns 404. |
| `ECH` | `0` | Enable ECH; only effective with a real domain certificate. |
| `CERT_PATH` / `KEY_PATH` | (empty) | Real certificate and key paths; disables the self-signed cert. |
| `WARP_ENABLE` | `1` | Start the WARP second egress (usque MASQUE); the subscription adds a WARP node. |
| `WARP_PORT` | (auto) | Local SOCKS port for WARP, auto-picked from 1080. |
| `WARP_MODE` | `auto` | `auto` starts l4-socks (QUIC/UDP) and falls back to `socks --http2` (TCP+TLS) after repeated health-check failures — useful on PaaS that block UDP egress. Force `l4-socks` or `http2` if needed. |
| `DIRECT_NODE_NAME` / `WARP_NODE_NAME` | `HY2` / `WARP-HY2` | Node names in the subscription. |
| `USQUE_VERSION` / `USQUE_MIRROR` | `4.2.1` / (empty) | usque version or a zip mirror URL. |
| `WARP_HEALTH_INTERVAL` / `WARP_HEALTH_FAILURES` | `30` / `3` | Health-check interval and failure threshold before restarting usque. |
| `WARP_CONFIG` | (empty) | Reuse an existing usque config file and skip registration. |
| `PROBE_TCP` / `PROBE_UDP` | `auto` | Outbound protocol probe: `auto` detect, `1` force available, `0` force unavailable. No UDP → no hy2/WARP; no TCP → no VLESS. |
| `PROBE_INBOUND` | `auto` | Inbound reachability self-check: `auto` measures through the public address with sing-box clients and hides failing protocols; `1` publish everything; `0` publish no proxy node. |
| `INBOUND_PROBE_IP` | (empty) | Self-check target address, defaults to the public IP (e.g. `127.0.0.1` for troubleshooting). |
| `PUBLIC_IP_OVERRIDE` | (empty) | Manually set the advertised public IP when auto-detection is wrong. |
| `VLESS_NODE_NAME` | `VLESS-REALITY` | Node name for the direct Reality node. |
| `VLESS_WARP_NODE_NAME` | `VLESS-WARP` | Node name for the Reality-over-WARP node (when WARP is available). |
| `AUTO_UPDATE` | `0` | Set to `1` to check the latest release on start and update automatically when deployed from a release zip (git deployments are skipped). At most one check per 12 hours. |

Removed variables: `UDP_TYPE`, `ARGO_TOKEN`, `ARGO_DOMAIN`, `CFIP`, `ARGO_PORT`. They are ignored with a log notice.

## Network Tuning and Camouflage

- **BBR**: the kernel congestion control is checked at start; if `bbr` is missing, `tcp_bbr` is loaded (and persisted) before switching. Without root or the module, the current algorithm is kept and logged.
- **TCP buffers**: `rmem_max`/`wmem_max` and `tcp_rmem`/`tcp_wmem` are tuned by memory size (`SYSCTL_TUNE=0` disables).
- **Bandwidth**: download/upload are measured against Cloudflare, multiplied by 0.9, and written to `up_mbps`/`down_mbps`; results are cached for 24h. On failure no bandwidth is set (no limit).
- **masquerade**: failed auth requests are reverse-proxied to `MASQUERADE_URL`, so probes see a real site instead of a 404.
- **SNI**: both the subscription `sni` and the self-signed cert CN come from `SNI`. Delete `.npm/cert.pem` and `.npm/private.key` after changing it.
- **ECH**: enabled only when `CERT_PATH`/`KEY_PATH` point to a real certificate and `ECH=1`; with a self-signed cert it is skipped with a log message. The key comes from `sing-box generate ech-keypair` and is stored in `.npm/ech.key`.

## Automatic Protocol Probe

At startup the script probes outbound network capabilities concurrently (finishes within ~8s) and only configures protocols that actually work:

| Probe result | Inbounds | Subscription nodes |
| :--- | :--- | :--- |
| TCP + UDP available | Hysteria2 + VLESS Reality | hy2 (incl. WARP) + vless (direct + WARP) |
| TCP only | VLESS Reality | vless (direct + WARP, WARP over HTTP/2) |
| UDP only | Hysteria2 | hy2 only |
| Neither | none | `# no protocol available` |

- UDP probe: DNS query to `1.1.1.1:53` / `8.8.8.8:53`; any reply counts as available.
- TCP probe: request to `https://www.cloudflare.com/cdn-cgi/trace`.
- Override with `PROBE_TCP=1` / `PROBE_UDP=0` (`auto` is the default).
- A failed probe never aborts startup.

### Inbound Reachability Self-check

The outbound probe only proves this host can send packets; it cannot detect platforms where UDP egress works but inbound UDP is not mapped (katabump does exactly this). Once sing-box is up, the script uses sing-box itself as a client and dials each protocol through the **public IP:port** for real:

1. Fetch the plain-HTTP subscription as a baseline, proving the public address can reach this instance (treated as reachable when the public IP is on a local interface).
2. With a reachable baseline, a hy2 client (UDP) and a Reality client (TCP) each fetch the subscription through `publicIP:HY2_PORT`; only protocols that succeed are published.
3. If the baseline fails (the platform forbids hairpin, as NAT PaaS like katabump do), decide by the strength of evidence: **TCP stays published** (a client being able to fetch the subscription already proves the TCP port is mapped), while **UDP is treated as unmapped and hy2 is hidden** (there is no external evidence for UDP).
4. The startup log's "inbound self-check" line reports both results and names any protocol hidden.

Override: `PROBE_INBOUND=1` skips the self-check and publishes every protocol the probe passed (troubleshooting), `PROBE_INBOUND=0` publishes no proxy node. Protocols that fail the self-check stay in the sing-box config (nobody can reach them anyway) and are only omitted from the subscription.

## VLESS Reality Node

When TCP is available, a VLESS + `xtls-rprx-vision` + Reality inbound is added, **sharing the same external TCP port as Hysteria2**:

- A first-byte dispatcher listens on the external port: TLS ClientHello (first byte `0x16`) goes to the local Reality inbound (`127.0.0.1:18443`), anything else (plain HTTP subscription) goes to the subscription service (`127.0.0.1:18080`). Neither backend is exposed directly.
- SNI is shared with hy2 via the same `SNI` setting (default `gateway.icloud.com`); Reality's `handshake` points at that domain on port 443.
- Unauthenticated probe traffic is mirrored to the real site, so scanners see the real certificate instead of a self-signed one.
- The keypair and short_id are generated by `sing-box generate reality-keypair` and persisted in `.npm/reality.json`; restarts reuse them.
- **Reality does not support ECH** (sing-box rejects the combination, and Reality relies on a plaintext SNI); ECH applies to hy2 only.
- If the handshake target is unreachable at startup, Reality is skipped and no vless node is published.
- When WARP is available, a second `VLESS-WARP` node is published: identical parameters, different UUID (reuses `.npm/warp-uuid.txt`), traffic exits via WARP.
- `VLESS_NODE_NAME` / `VLESS_WARP_NODE_NAME` customise both node names.

## WARP Second Egress

A WARP egress is started by default and yields **one WARP node per protocol** — hy2 and VLESS share the same usque process and SOCKS port:

- Uses [usque](https://github.com/Diniboy1123/usque): `l4-socks` (QUIC) when UDP is available; `socks --http2` (TCP+TLS) immediately when UDP is not — the WARP tunnel itself runs over TCP, so TCP-only platforms keep a WARP egress. No root, no Docker.
- sing-box routes by user name: the `warp` user in both inbounds goes through the local SOCKS egress, everything else is direct; a single `auth_user: ["warp"]` rule covers both inbounds.
- usque registers once and persists `.npm/usque-config.json`; keep it to avoid re-registration rate limits.
- Health check: every `WARP_HEALTH_INTERVAL` seconds it fetches Cloudflare trace through SOCKS; after `WARP_HEALTH_FAILURES` consecutive failures, or if the process exits, usque is restarted automatically.
- On health-check failure a diagnosis is logged: whether the usque process exited, SOCKS is not listening, the host itself cannot reach the internet, or the WARP/QUIC egress is blocked — so process issues and node connectivity issues are distinguishable.
- Disable with `WARP_ENABLE=0`; the subscription then only has the direct node.
- If registration fails (rate limit/network), the service degrades to direct-only instead of failing.

## Port Mapping

| Port/Protocol | Usage | Description |
| :--- | :--- | :--- |
| **3000 (UDP)** | Proxy Traffic | Hysteria2 data channel. |
| **3000 (TCP)** | Subscription + VLESS | First-byte dispatcher: plain HTTP serves the subscription, TLS goes to Reality. |

## Subscription Formats

The subscription service exposes two formats:

| URL | Content |
| :--- | :--- |
| `http://IP:PORT/<SUB_PATH>` | Raw link list, plain text, one `hysteria2://` node |
| `http://IP:PORT/<SUB_PATH>/clash` | Clash (mihomo) YAML, usable directly as a Clash subscription |

Both respond only on their exact paths; anything else returns 404.

## Platform Requirement: UDP Must Be Open

Hysteria2 is built on QUIC and **only speaks UDP**. The official docs state `transport` supports only `udp`; there is no TCP transport mode. Your platform must map both TCP and UDP on the proxy port:

| Platform | Result |
| :--- | :--- |
| KVM VPS / dedicated server | ✅ Works (allow UDP in the firewall) |
| Docker / docker-compose | ✅ Works, but map both `-p 3000:3000/tcp` and `-p 3000:3000/udp` |
| TCP-only PaaS (e.g. katabump) | ⚠️ hy2 cannot work (QUIC handshake gets no reply), but the inbound self-check hides it and keeps VLESS |
| Fly.io / Railway and other platforms with explicit UDP declarations | ⚠️ Confirm UDP is actually open in the platform config |

How to tell: the subscription URL loads but the client reports `timeout: no recent network activity`, and `nc -u <IP> <PORT>` receives nothing → the platform does not map UDP.

> Do not try Hysteria's `mimic` module for this: it only disguises UDP packets as TCP on the wire (still a UDP socket underneath), so it cannot help when the platform has no UDP mapping, and it requires a kernel module and root.

TCP-only platforms now degrade automatically: startup skips hy2 and publishes only the VLESS Reality nodes, while the WARP egress switches to HTTP/2 — so both the direct and WARP VLESS nodes remain (see "Automatic Protocol Probe"). On platforms where UDP egress works but inbound UDP is not mapped (katabump), the inbound self-check detects that hy2 is unreachable and hides it from the subscription, with no need to set `PROBE_UDP=0` by hand.

## Subscription Security

The subscription path is randomly generated — an unguessable URL. This prevents casual enumeration but is **not authentication**: the path can leak via logs, sharing, or client configs. For stronger access control, add authentication or source-IP restrictions at a reverse proxy.

The subscription endpoint only answers its exact path `/<SUB_PATH>`; all other paths return 404.

## Auto-update

Zip deployments from Releases (PaaS / container) can enable auto-update with `AUTO_UPDATE=1` in the config:

- Reads the local `VERSION` and compares it with the latest tag from the GitHub API; at most one check per 12 hours to avoid rate limits.
- On a newer version it downloads the matching `nodejs-deploy.zip` / `python-deploy.zip`, overwrites only the source files (`start.sh`, `index.js`, `main.py`, …) and restarts in place.
- `.npm/` (UUID, certificate, usque config, subscription path), `.subpath` and `.env` are preserved — clients keep the same subscription URL.
- git clone deployments are not auto-updated (use `git pull`); disabled by default (`AUTO_UPDATE=0`).
- If the network or download fails, the current version keeps running and startup is not blocked.

## Upgrading from Older Versions

- Tuic / VLESS nodes are gone and Cloudflare Tunnel is removed; `ARGO_*` variables are ignored.
- If `SUB_PATH` was not set, the first start generates a new random path. Use the `原始订阅地址` / `Clash订阅地址` printed in the logs, or read `.subpath`.
- Update your client subscription URL accordingly.

---
**Disclaimer**: This project is for educational purposes only. Please troubleshoot network issues in compliance with local regulations.
