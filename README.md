# NodeJS-Hy2

> [English Version](README_EN.md)

基于 Node.js 的轻量级 Hysteria2 代理部署脚本。HTTP 订阅服务 (TCP) 与 Hysteria2 (UDP) 共享同一个端口，订阅只输出 Hysteria2 节点。

主要特点：

- **单端口复用**：HTTP 订阅服务 (TCP) 与 Hysteria2 (UDP) 共享同一个对外端口 (默认 3000)。
- **订阅仅含 Hysteria2**：不再生成 Tuic / VLESS 节点，不再使用 Cloudflare Tunnel。
- **默认随机订阅路径**：未配置 `SUB_PATH` 时自动生成随机路径并持久化到 `.subpath`，重启复用。
- **配置灵活**：支持环境变量及 `.env` 文件配置。
- **Docker 支持**：提供 Dockerfile，轻松部署。

## 快速开始

### 1. 一键脚本安装 (推荐)

支持 Ubuntu / Debian / CentOS / Alpine 等主流系统。

```bash
curl -sL https://raw.githubusercontent.com/DSLZL/nodejs-hy2/main/install.sh | sudo bash
```

**自定义参数安装**：

```bash
# 例如自定义 UUID 和端口
curl -sL https://raw.githubusercontent.com/DSLZL/nodejs-hy2/main/install.sh | sudo bash -s UUID=your-uuid HY2_PORT=12345
```

### 2. 使用 Docker 部署

```bash
docker run -d \
  --name node-hy2 \
  -p 3000:3000/udp \
  -p 3000:3000/tcp \
  -e HY2_PORT="3000" \
  ghcr.io/dslzl/nodejs-hy2:latest
```

### 3. 本地/VPS 直接运行

确保系统已安装 `curl`, `openssl`, `nodejs`。

```bash
git clone https://github.com/DSLZL/nodejs-hy2.git
cd nodejs-hy2

cp .env.template .env   # 可选，修改配置
chmod +x start.sh
./start.sh
```

### 4. 使用 Python 环境部署 (PaaS 平台推荐)

- **入口文件**：`main.py`
- **启动命令**：`python main.py`

预打包部署包可从 [Releases](../../releases) 页面下载：
- **`nodejs-deploy.zip`**: 纯 Node.js 部署版本。
- **`python-deploy.zip`**: 带 Python 引导支持的部署版本。

## 配置说明

支持加载当前目录下的 `.env` 文件，或直接读取系统环境变量。

> **优先级说明**：系统/平台级环境变量 **优先于** 目录下的 `.env` 文件配置。

| 变量名          | 默认值     | 说明                                                                                     |
| :-------------- | :--------- | :--------------------------------------------------------------------------------------- |
| `SERVER_PORT` | (空)       | 云厂商开放端口列表（空格分隔）。留空时使用 `HY2_PORT` 并自动探测可用端口。              |
| `SUB_PATH`    | (随机)     | 订阅路径。留空则生成随机路径并保存到 `.subpath`；设置后使用该值，如 `mysecret`。        |
| `HY2_PORT`    | `3000`   | Hysteria2 监听端口，同时也是 HTTP 订阅服务端口。                                         |
| `UUID`        | (随机)     | 自定义固定 UUID。如留空则自动生成并持久化到 `.npm/uuid.txt`。                            |
| `SB_VERSION`  | `1.14.7`   | sing-box 版本 (来自官方 release)。                                                       |
| `SB_MIRROR`   | (空)       | 覆盖 sing-box 下载地址 (linux tar.gz 镜像)。                                             |
| `SYSCTL_TUNE` | `1`        | 按内存调整 TCP 缓冲区；需要 root，失败自动跳过。                                        |
| `SPEEDTEST`   | `1`        | 启动时测速并写入 Hysteria2 带宽；失败则不限速。关闭用 `0`。                              |
| `SPEEDTEST_TTL` | `86400` | 测速缓存有效期（秒）。                                                                  |
| `UP_MBPS` / `DOWN_MBPS` | (空) | 手工指定带宽（Mbps），设置后跳过自动测速。                                             |
| `SNI`         | `gateway.icloud.com` | 订阅与自签证书使用的域名；修改后需删除旧证书。                                      |
| `MASQUERADE_URL` | `https://gateway.icloud.com` | 认证失败时反代的站点；设为空则关闭伪装并返回 404。                       |
| `ECH`         | `0`        | 启用 ECH；仅在提供真实域名证书时生效。                                                  |
| `CERT_PATH` / `KEY_PATH` | (空) | 真实域名证书与私钥路径；配置后不再生成自签证书。                                       |
| `WARP_ENABLE` | `1` | 启动 WARP 第二出口（usque MASQUE），订阅额外输出一条 WARP 节点。 |
| `WARP_PORT` | (自动) | WARP 本地 SOCKS 端口，默认从 1080 起自动选空闲端口。 |
| `WARP_MODE` | `auto` | `auto` 先用 l4-socks (QUIC/UDP)，连续失败后自动降级为 `socks --http2` (TCP+TLS)，适合 UDP 出网被封锁的 PaaS；可强制 `l4-socks` 或 `http2`。 |
| `DIRECT_NODE_NAME` / `WARP_NODE_NAME` | `HY2` / `WARP-HY2` | 订阅里的节点名称。 |
| `USQUE_VERSION` / `USQUE_MIRROR` | `4.2.1` / (空) | usque 版本，或覆盖下载地址（zip 镜像）。 |
| `WARP_HEALTH_INTERVAL` / `WARP_HEALTH_FAILURES` | `30` / `3` | 健康检查间隔秒数与连续失败次数，超限自动重启 usque。 |
| `WARP_CONFIG` | (空) | 复用已有 usque 配置文件，跳过注册。 |
| `PROBE_TCP` / `PROBE_UDP` | `auto` | 出站协议探测：`auto` 自动探测，`1` 强制可用，`0` 强制不可用。UDP 不可用时不生成 hy2 与 WARP；TCP 不可用时不生成 VLESS。 |
| `PROBE_INBOUND` | `auto` | 入站可达性自检：`auto` 用 sing-box 客户端经公网地址实测，失败协议不进订阅；`1` 强制全部发布；`0` 不发布任何代理节点。 |
| `INBOUND_PROBE_IP` | (空) | 自检目标地址，默认公网 IP。排障时可指定，如 `127.0.0.1`。 |
| `PUBLIC_IP_OVERRIDE` | (空) | 手工指定对外 IP，覆盖自动探测结果（平台探测失败或需要固定 IP 时）。 |
| `VLESS_NODE_NAME` | `VLESS-REALITY` | 订阅里 Reality 直连节点名称。 |
| `VLESS_WARP_NODE_NAME` | `VLESS-WARP` | 订阅里 Reality WARP 节点名称（WARP 可用时）。 |
| `AUTO_UPDATE` | `0` | 设为 `1` 时，用 Releases 的 zip 包部署会在启动检查最新 release 并自动更新（git 部署跳过）。12 小时内最多检查一次。 |

已移除的变量：`UDP_TYPE`、`ARGO_TOKEN`、`ARGO_DOMAIN`、`CFIP`、`ARGO_PORT`。设置后会被忽略并在日志中提示。

## 网络调优与伪装

- **BBR**：启动时检测内核拥塞控制；未启用时尝试加载 `tcp_bbr` 模块并持久化，然后切换为 `bbr`。无 root 权限或模块不可用时保持原算法并记录日志。
- **TCP 缓冲区**：按内存大小分档调整 `rmem_max`/`wmem_max` 与 `tcp_rmem`/`tcp_wmem`（`SYSCTL_TUNE=0` 可关闭）。
- **带宽自测**：从 Cloudflare 测速端点测上下行，乘 0.9 安全系数后写入 Hysteria2 的 `up_mbps`/`down_mbps`；结果缓存 24 小时。测速失败则不写带宽（不限速）。
- **masquerade**：认证失败时把 HTTP/3 请求反代到 `MASQUERADE_URL`，主动探测看到的是真实网站而不是 404。
- **SNI**：订阅链接中的 `sni` 与自签证书的 CN 都来自 `SNI`。修改 `SNI` 后请删除 `.npm/cert.pem` 与 `.npm/private.key` 再重启，否则证书与订阅不一致。
- **ECH**：只有在 `CERT_PATH`/`KEY_PATH` 指向真实域名证书且 `ECH=1` 时启用；自签证书下会跳过并在日志说明。ECH key 由 `sing-box generate ech-keypair` 生成并保存在 `.npm/ech.key`。

## 自动协议探测

启动时并发探测出站网络能力（约 8 秒内完成），只生成可用协议的入站与订阅节点：

| 探测结果 | 生成的入站 | 订阅节点 |
| :--- | :--- | :--- |
| TCP + UDP 可用 | Hysteria2 + VLESS Reality | hy2（含 WARP）+ vless（直连 + WARP） |
| 仅 TCP 可用 | VLESS Reality | vless（直连 + WARP，WARP 走 HTTP/2） |
| 仅 UDP 可用 | Hysteria2 | 仅 hy2 |
| 都不可用 | 无 | `# no protocol available` |

- UDP 探测：向 `1.1.1.1:53` / `8.8.8.8:53` 发 DNS 查询，任一返回即视为可用。
- TCP 探测：请求 `https://www.cloudflare.com/cdn-cgi/trace`。
- 覆盖：`PROBE_TCP=1` / `PROBE_UDP=0` 可强制结果（`auto` 为默认）。
- 探测失败不会中止启动。

### 入站可达性自检

出站探测只能证明「本机发得出去」，无法发现「UDP 出站通、但平台没有映射入站端口」的平台（katabump 就是这种）。sing-box 启动后，脚本会用 sing-box 自己当客户端，经**公网 IP:端口**把每种协议真实走一遍：

1. 先取一次明文 HTTP 订阅作为基线，确认「公网地址能回到本实例」（VPS 上公网 IP 在本机网卡时直接认为基线可达）。
2. 基线可达时，分别用 hy2 客户端（UDP）和 Reality 客户端（TCP）经 `公网IP:HY2_PORT` 取订阅；成功的协议才输出节点。
3. 基线不可达时（平台禁止 hairpin，katabump 这类 NAT PaaS），按证据强弱分别处理：**TCP 继续发布**（客户端能取到订阅本身就证明 TCP 端口已映射），**UDP 按未映射处理、隐藏 hy2**（UDP 没有任何外部证据）。
4. 启动日志的「入站自检」一行给出结果，失败时明确说明隐藏了哪个协议。

覆盖：`PROBE_INBOUND=1` 跳过自检、直接发布协议探测通过的全部节点（排障用），`PROBE_INBOUND=0` 不发布任何代理节点。自检失败的协议仍会保留在 sing-box 配置里（不可达的平台本来就打不进来），只是不出现在订阅中。

## VLESS Reality 节点

TCP 可用时额外生成一个 VLESS + `xtls-rprx-vision` + Reality 入站，**与 Hysteria2 共用同一个对外 TCP 端口**：

- 对外端口由首字节分发器监听：TLS ClientHello（首字节 `0x16`）转到本地 Reality 入站（`127.0.0.1:18443`），其余明文 HTTP 转到订阅服务（`127.0.0.1:18080`）。两者都不直接对外暴露。
- SNI 与 hy2 共用同一个 `SNI` 配置（默认 `gateway.icloud.com`），Reality 的 `handshake` 指向该域名 443。
- 未通过认证的探测流量会被 Reality 镜像转发到真实站点，因此探测器看到的是真实证书，而不是自签证书。
- 密钥对与 short_id 由 `sing-box generate reality-keypair` 生成并持久化在 `.npm/reality.json`，重启复用。
- **Reality 不支持 ECH**（sing-box 显式拒绝该组合，且 Reality 依赖明文 SNI），ECH 仅作用于 hy2。
- handshake 目标不可达时（启动时检测），Reality 跳过、订阅不含 vless 节点。
- WARP 可用时额外输出一条 `VLESS-WARP` 节点：与直连节点参数相同，仅 UUID 不同（复用 `.npm/warp-uuid.txt`），流量经 WARP 出口。
- `VLESS_NODE_NAME` / `VLESS_WARP_NODE_NAME` 可自定义两条节点的名称。

## WARP 第二出口

默认启动一条走 Cloudflare WARP 的出口，**hy2 与 VLESS 各有一条 WARP 节点**（复用同一个 usque 进程与 SOCKS 端口）：

- 使用 [usque](https://github.com/Diniboy1123/usque)：UDP 可用时用 `l4-socks`（QUIC）；UDP 不可用时**直接**用 `socks --http2`（TCP+TLS），因为 WARP 隧道本身支持跑在 TCP 上，所以 TCP-only 平台也能拿到 WARP 出口。无需 root、无需 Docker。
- sing-box 按用户名路由：两个入站里名为 `warp` 的用户都走本地 SOCKS 出口，其余直连；只配一条 `auth_user: ["warp"]` 规则即同时覆盖两类入站。
- usque 首次启动会自动注册并持久化 `.npm/usque-config.json`，不要删除，否则会重复注册触发 Cloudflare 限流。
- 健康检查：每 `WARP_HEALTH_INTERVAL` 秒经 SOCKS 访问 Cloudflare trace，连续失败 `WARP_HEALTH_FAILURES` 次或进程退出时自动重启 usque（usque 偶发卡死）。
- 健康检查失败时会打印诊断：区分 usque 进程退出、SOCKS 未监听、本机直连外网失败、还是 WARP 节点/QUIC 出口被阻断，便于排查是进程问题还是节点连通问题。
- 关闭：`WARP_ENABLE=0`，此时订阅只输出直连节点。
- WARP 注册失败（限流/网络）时自动降级为仅直连节点，不影响服务启动。

## 端口映射

| 端口/协议            | 用途      | 说明                                      |
| :------------------- | :-------- | :---------------------------------------- |
| **3000 (UDP)** | 代理流量  | Hysteria2 的数据通道。                    |
| **3000 (TCP)** | 订阅 + VLESS | 首字节分发器：明文 HTTP 取订阅，TLS 走 Reality。 |

## 订阅格式

订阅服务提供两种格式：

| 地址 | 内容 |
| :--- | :--- |
| `http://IP:PORT/<SUB_PATH>` | 原始链接，纯文本，一行 `hysteria2://` 节点 |
| `http://IP:PORT/<SUB_PATH>/clash` | Clash (mihomo) YAML，可直接作为 Clash 订阅使用 |

两个地址都只响应精确路径，其余返回 404。

## 平台要求：必须支持 UDP

Hysteria2 基于 QUIC，**只能走 UDP**，官方文档明确 `transport` 仅支持 `udp`，没有 TCP 传输模式。部署平台必须把代理端口同时映射 TCP 和 UDP：

| 平台 | 结果 |
| :--- | :--- |
| KVM VPS / 独立服务器 | ✅ 可用（注意防火墙放行 UDP） |
| Docker / docker-compose | ✅ 可用，必须同时映射 `-p 3000:3000/tcp` 和 `-p 3000:3000/udp` |
| 只映射 TCP 的 PaaS（如 katabump） | ⚠️ hy2 无法工作（QUIC 握手拿不到回包），但入站自检会自动隐藏它，只留 VLESS |
| Fly.io / Railway 等需显式声明 UDP 的平台 | ⚠️ 需在平台配置里确认 UDP 端口已开放 |

判断方法：订阅 URL 能访问但客户端报 `timeout: no recent network activity`，同时 `nc -u <IP> <PORT>` 收不到任何响应 → 平台的 UDP 端口没有映射。

> 不要用 Hysteria 的 `mimic` 模块解决这个问题：它只是把 UDP 包伪装成 TCP 走在网络上，实际仍是 UDP socket，平台没有 UDP 映射时无效，且需要内核模块和 root。

适用于 TCP-only 平台的替代方案：现在会自动降级——启动时跳过 hy2，只提供 VLESS Reality 节点，且 WARP 出口改走 HTTP/2，所以 VLESS 仍有直连与 WARP 两条（见「自动协议探测」）。对于「UDP 出站通但入站未映射」的平台（katabump 就是），入站自检会实测发现 hy2 不可达并把它从订阅里隐藏，不需要手工设置 `PROBE_UDP=0`。

## 订阅安全说明

订阅链接的路径是随机生成的，相当于「不可猜测的 URL」。这能防止被随手枚举，但**不是认证机制**：路径可能通过日志、分享或客户端配置泄露。如需更强的访问控制，请在反向代理层增加认证或限制来源 IP。

订阅接口只响应精确路径 `/<订阅路径>`；其他任何路径返回 404。

## 自动更新

从 Releases 下载的 zip 包部署（PaaS / 容器）可开启自动更新，在配置中设置 `AUTO_UPDATE=1`：

- 读取本地 `VERSION`，与 GitHub API 返回的最新 tag 比较；12 小时内只查一次，避免触发 API 限流。
- 有新版本时下载对应的 `nodejs-deploy.zip` / `python-deploy.zip`，只覆盖源码文件（`start.sh`、`index.js`、`main.py` 等），随后原地重启。
- `.npm/`（UUID、证书、usque 配置、订阅路径）、`.subpath`、`.env` 都保留，客户端不需要改订阅。
- git clone 部署不会自动更新（请用 `git pull`）；默认关闭（`AUTO_UPDATE=0`）。
- 网络不可用或下载失败时继续用当前版本，不阻塞启动。

## 从旧版本升级

- 订阅中不再有 Tuic / VLESS 节点，Cloudflare Tunnel 相关能力已移除，`ARGO_*` 等变量会被忽略。
- `SUB_PATH` 未显式配置时，首次启动会生成新的随机路径；订阅地址以启动日志打印的 `原始订阅地址` / `Clash订阅地址` 为准，也可查看项目根目录的 `.subpath` 文件。
- 请把客户端订阅地址更新为新的 URL。

---

**注意**：请遵守当地法律法规，仅供学习研究使用。
