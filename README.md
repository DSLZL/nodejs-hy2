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

已移除的变量：`UDP_TYPE`、`ARGO_TOKEN`、`ARGO_DOMAIN`、`CFIP`、`ARGO_PORT`。设置后会被忽略并在日志中提示。

## 网络调优与伪装

- **BBR**：启动时检测内核拥塞控制；未启用时尝试加载 `tcp_bbr` 模块并持久化，然后切换为 `bbr`。无 root 权限或模块不可用时保持原算法并记录日志。
- **TCP 缓冲区**：按内存大小分档调整 `rmem_max`/`wmem_max` 与 `tcp_rmem`/`tcp_wmem`（`SYSCTL_TUNE=0` 可关闭）。
- **带宽自测**：从 Cloudflare 测速端点测上下行，乘 0.9 安全系数后写入 Hysteria2 的 `up_mbps`/`down_mbps`；结果缓存 24 小时。测速失败则不写带宽（不限速）。
- **masquerade**：认证失败时把 HTTP/3 请求反代到 `MASQUERADE_URL`，主动探测看到的是真实网站而不是 404。
- **SNI**：订阅链接中的 `sni` 与自签证书的 CN 都来自 `SNI`。修改 `SNI` 后请删除 `.npm/cert.pem` 与 `.npm/private.key` 再重启，否则证书与订阅不一致。
- **ECH**：只有在 `CERT_PATH`/`KEY_PATH` 指向真实域名证书且 `ECH=1` 时启用；自签证书下会跳过并在日志说明。ECH key 由 `sing-box generate ech-keypair` 生成并保存在 `.npm/ech.key`。

## 端口映射

| 端口/协议            | 用途      | 说明                                      |
| :------------------- | :-------- | :---------------------------------------- |
| **3000 (UDP)** | 代理流量  | Hysteria2 的数据通道。                    |
| **3000 (TCP)** | 订阅服务  | 访问此端口获取节点订阅信息。              |

## 订阅格式

订阅服务提供两种格式：

| 地址 | 内容 |
| :--- | :--- |
| `http://IP:PORT/<SUB_PATH>` | 原始链接，纯文本，一行 `hysteria2://` 节点 |
| `http://IP:PORT/<SUB_PATH>/clash` | Clash (mihomo) YAML，可直接作为 Clash 订阅使用 |

两个地址都只响应精确路径，其余返回 404。

## 订阅安全说明

订阅链接的路径是随机生成的，相当于「不可猜测的 URL」。这能防止被随手枚举，但**不是认证机制**：路径可能通过日志、分享或客户端配置泄露。如需更强的访问控制，请在反向代理层增加认证或限制来源 IP。

订阅接口只响应精确路径 `/<订阅路径>`；其他任何路径返回 404。

## 从旧版本升级

- 订阅中不再有 Tuic / VLESS 节点，Cloudflare Tunnel 相关能力已移除，`ARGO_*` 等变量会被忽略。
- `SUB_PATH` 未显式配置时，首次启动会生成新的随机路径；订阅地址以启动日志打印的 `原始订阅地址` / `Clash订阅地址` 为准，也可查看项目根目录的 `.subpath` 文件。
- 请把客户端订阅地址更新为新的 URL。

---

**注意**：请遵守当地法律法规，仅供学习研究使用。
