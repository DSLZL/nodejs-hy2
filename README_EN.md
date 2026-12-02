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

Removed variables: `UDP_TYPE`, `ARGO_TOKEN`, `ARGO_DOMAIN`, `CFIP`, `ARGO_PORT`. They are ignored with a log notice.

## Port Mapping

| Port/Protocol | Usage | Description |
| :--- | :--- | :--- |
| **3000 (UDP)** | Proxy Traffic | Hysteria2 data channel. |
| **3000 (TCP)** | Subscription | Access this port to get node configuration links. |

## Subscription Security

The subscription path is randomly generated — an unguessable URL. This prevents casual enumeration but is **not authentication**: the path can leak via logs, sharing, or client configs. For stronger access control, add authentication or source-IP restrictions at a reverse proxy.

The subscription endpoint only answers its exact path `/<SUB_PATH>`; all other paths return 404.

## Upgrading from Older Versions

- Tuic / VLESS nodes are gone and Cloudflare Tunnel is removed; `ARGO_*` variables are ignored.
- If `SUB_PATH` was not set, the first start generates a new random path. Use the `Http订阅地址` printed in the logs, or read `.subpath`.
- Update your client subscription URL accordingly.

---
**Disclaimer**: This project is for educational purposes only. Please troubleshoot network issues in compliance with local regulations.
