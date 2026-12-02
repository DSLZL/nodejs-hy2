#!/bin/bash
set -e

# 退出时清理子进程，避免留下孤儿进程
cleanup() {
    [ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null || true
    [ -n "$SB_PID" ] && kill "$SB_PID" 2>/dev/null || true
}
trap cleanup EXIT TERM INT

# ================== 核心配置区域 (环境变量优先) ==================

# 0. 加载本地 .env 文件 (优先级: 系统环境变量 > .env 文件)
if [ -f .env ]; then
    echo "[环境] 检测到 .env 文件，正在加载配置..."
    while IFS='=' read -r key value || [ -n "$key" ]; do
        # 忽略注释、空行和不合法的行
        [[ $key =~ ^#.* ]] || [[ -z $key ]] && continue
        # 处理 Windows/Unix 换行符
        key=$(echo "$key" | tr -d '\r' | xargs)
        value=$(echo "$value" | tr -d '\r' | xargs)

        # 只有在系统环境变量中不存在该键时，才从 .env 加载
        if [ -z "${!key}" ]; then
            export "$key"="$value"
        else
            echo "[环境] 保持系统变量: $key"
        fi
    done < .env
fi

# 1. 订阅路径 (环境变量: SUB_PATH，留空则自动生成并持久化)
SUB_PATH="${SUB_PATH:-}"
SUB_PATH="${SUB_PATH#/}"

# 2. 已移除的旧配置 (Tuic / Argo)，存在时提示一次后忽略
for legacy in UDP_TYPE ARGO_TOKEN ARGO_DOMAIN CFIP ARGO_PORT; do
    if [ -n "${!legacy:-}" ]; then
        echo "[提示] 已忽略旧配置 $legacy (当前版本仅支持 Hysteria2 直连)"
    fi
done

# ================== 端口自动检测 ==================
# 检查端口是否被占用 (TCP)
is_port_busy() {
    local port=$1
    # 尝试连接本地端口，如果成功(exit 0)说明被占用
    # 优先使用 timeout 防止连接挂起
    if command -v timeout >/dev/null 2>&1; then
        (timeout 0.5 bash -c "</dev/tcp/127.0.0.1/$port") 2>/dev/null
    else
        (bash -c "</dev/tcp/127.0.0.1/$port") 2>/dev/null
    fi
}

# 寻找可用端口
# 参数1: 偏好端口
find_available_port() {
    local port=$1

    while true; do
        if is_port_busy "$port"; then
            echo "[端口] $port 被占用，尝试下一个..." >&2
            port=$((port + 1))
        else
            echo "$port"
            return 0
        fi

        # 防止死循环（上限 65535）
        if [ "$port" -gt 65535 ]; then
            echo "[错误] 未找到可用端口 (上限 65535)" >&2
            exit 1
        fi
    done
}

# 3. 端口配置
# 优先级: SERVER_PORT 环境变量 -> HY2_PORT 环境变量 -> 默认 3000 -> 自动寻找可用端口
PORTS_STRING="${SERVER_PORT:-}"
read -ra AVAILABLE_PORTS <<< "$PORTS_STRING"
PORT_COUNT=${#AVAILABLE_PORTS[@]}

echo "[端口] 开放端口检测: 发现 $PORT_COUNT 个开放端口 ${AVAILABLE_PORTS[*]}"

if [ $PORT_COUNT -gt 0 ]; then
    # 平台指定了开放端口：UDP 与 HTTP 复用第一个端口
    HY2_PORT=${AVAILABLE_PORTS[0]}
    echo "[端口] 使用平台开放端口: $HY2_PORT (UDP + HTTP 复用)"
else
    USE_HY2_PORT="${HY2_PORT:-3000}"
    echo "[端口] 未检测到开放端口，检测端口可用性 (起始: $USE_HY2_PORT)..."
    HY2_PORT=$(find_available_port "$USE_HY2_PORT")
fi
echo "[端口] 确认 Hy2/Web 端口: $HY2_PORT"

# ================== 切换到脚本目录 ==================
cd "$(dirname "$0")"
export FILE_PATH="${PWD}/.npm"
SUB_PATH_FILE="${PWD}/.subpath"

mkdir -p "$FILE_PATH"

# ================== 订阅路径 ==================
if [ -z "$SUB_PATH" ]; then
    if [ -f "$SUB_PATH_FILE" ]; then
        SUB_PATH=$(cat "$SUB_PATH_FILE")
        echo "[订阅] 复用已保存的随机路径"
    else
        if command -v openssl >/dev/null 2>&1; then
            SUB_PATH=$(openssl rand -hex 16)
        else
            SUB_PATH=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
        fi
        echo "$SUB_PATH" > "$SUB_PATH_FILE"
        echo "[订阅] 已生成随机路径并保存到 .subpath"
    fi
else
    echo "[订阅] 使用 SUB_PATH 配置的路径"
fi

# ================== 获取公网 IP ==================
echo "[网络] 获取公网 IP..."
PUBLIC_IP=$(curl -s --max-time 5 ipv4.ip.sb || curl -s --max-time 5 api.ipify.org || echo "")
[ -z "$PUBLIC_IP" ] && echo "[错误] 无法获取公网 IP" && exit 1
echo "[网络] 公网 IP: $PUBLIC_IP"

# ================== UUID ==================
UUID_FILE="${FILE_PATH}/uuid.txt"
if [ -n "$UUID" ]; then
    echo "[UUID] 使用环境变量预设 UUID"
    echo "$UUID" > "$UUID_FILE"
elif [ -f "$UUID_FILE" ]; then
    UUID=$(cat "$UUID_FILE")
else
    UUID=$(cat /proc/sys/kernel/random/uuid)
    echo "$UUID" > "$UUID_FILE"
fi
echo "[UUID] $UUID"

# ================== 架构检测 & 下载 ==================
# sing-box 固定版本，来自官方 release；SB_MIRROR 可覆盖为镜像的 tar.gz 地址
SB_VERSION="${SB_VERSION:-1.14.7}"
ARCH=$(uname -m)
case "$ARCH" in
    aarch64|arm64) SB_ARCH="arm64" ;;
    *)             SB_ARCH="amd64" ;;
esac
SB_ARCHIVE_NAME="sing-box-${SB_VERSION}-linux-${SB_ARCH}.tar.gz"
if [ -n "$SB_MIRROR" ]; then
    SB_URL="$SB_MIRROR"
else
    SB_URL="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/${SB_ARCHIVE_NAME}"
fi

SB_FILE="${FILE_PATH}/sb"

download_singbox() {
    if [ -x "$SB_FILE" ]; then return 0; fi
    echo "[下载] sing-box ${SB_VERSION} (${SB_ARCH})..."
    local archive="${FILE_PATH}/${SB_ARCHIVE_NAME}"
    if ! curl -L -sS --max-time 120 -o "$archive" "$SB_URL"; then
        echo "[下载] sing-box 失败: $SB_URL"
        echo "[下载] 可通过 SB_MIRROR=<tar.gz 地址> 指定镜像"
        return 1
    fi
    if ! (cd "$FILE_PATH" && tar -xzf "$SB_ARCHIVE_NAME"); then
        echo "[下载] 解压失败: $archive"
        return 1
    fi
    local bin
    bin=$(find "$FILE_PATH" -type f -name sing-box | head -1)
    if [ -z "$bin" ]; then
        echo "[下载] 未在压缩包中找到 sing-box"
        return 1
    fi
    mv -f "$bin" "$SB_FILE"
    chmod +x "$SB_FILE"
    rm -rf "${FILE_PATH}/sing-box-${SB_VERSION}-linux-${SB_ARCH}" "$archive"
    echo "[下载] sing-box 就绪"
}

download_singbox

# ================== 证书生成 (已存在则复用) ==================
CERT_FILE="${FILE_PATH}/cert.pem"
KEY_FILE="${FILE_PATH}/private.key"

if [ -s "$CERT_FILE" ] && [ -s "$KEY_FILE" ]; then
    echo "[证书] 复用已有证书"
else
    echo "[证书] 生成中..."
    if ! { command -v openssl >/dev/null 2>&1 && openssl req -x509 -newkey rsa:2048 -nodes -sha256 -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 -subj "/CN=www.bing.com" >/dev/null 2>&1; }; then
        echo "[证书] openssl 不可用或生成失败，使用内置证书回退"
        printf -- "-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEIM4792SEtPqIt1ywqTd/0bYidBqpYV/+siNnfBYsdUYsoAoGCCqGSM49\nAwEHoUQDQgAE1kHafPj07rJG+HboH2ekAI4r+e6TL38GWASAnngZreoQDF16ARa/\nTsyLyFoPkhTxSbehH/OBEjHtSZGaDhMqQ==\n-----END EC PRIVATE KEY-----\n" > "$KEY_FILE"
        printf -- "-----BEGIN CERTIFICATE-----\nMIIBejCCASGgAwIBAgIUFWeQL3556PNJLp/veCFxGNj9crkwCgYIKoZIzj0EAwIw\nEzERMA8GA1UEAwwIYmluZy5jb20wHhcNMjUwMTAxMDEwMTAwWhcNMzUwMTAxMDEw\nMTAwWjATMREwDwYDVQQDDAhiaW5nLmNvbTBZMBMGByqGSM49AgEGCCqGSM49AwEH\nA0IABNZB2nz49O6yRvh26B9npACOK/nuky9/BlgEgJ54Ga3qEAxdegEWv07Mi8ha\nD5IU8Um3oR/zgRIx7UmRmg4TKkOjUzBRMB0GA1UdDgQWBBTV1cFID7UISE7PLTBR\nBfGbgrkMNzAfBgNVHSMEGDAWgBTV1cFID7UISE7PLTBRBfGbgrkMNzAPBgNVHRMB\nAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIARDAJvg0vd/ytrQVvEcSm6XTlB+\neQ6OFb9LbLYL9Zi+AiB+foMbi4y/0YUQlTtz7as9S8/lciBF5VCUoVIKS+vX2g==\n-----END CERTIFICATE-----\n" > "$CERT_FILE"
    fi
    echo "[证书] 已就绪"
fi

# ================== 生成订阅 ==================
generate_sub() {
    echo "hysteria2://${UUID}@${PUBLIC_IP}:${HY2_PORT}/?sni=www.bing.com&insecure=1#Hysteria2-Node" > "${FILE_PATH}/sub.txt"
}

# ================== HTTP 服务器脚本 ==================
# 监听 HY2_PORT (TCP)，因为 UDP 只占用了 UDP 协议，端口复用
cat > "${FILE_PATH}/server.js" <<JSEOF
const http = require('http');
const fs = require('fs');
const port = process.env.PORT || 8080;
const expected = '/${SUB_PATH}';

const server = http.createServer((req, res) => {
    const pathname = new URL(req.url, 'http://localhost').pathname;
    if (pathname === expected || pathname === expected + '/') {
        res.writeHead(200, {'Content-Type': 'text/plain; charset=utf-8'});
        try { res.end(fs.readFileSync('${FILE_PATH}/sub.txt', 'utf8')); } catch(e) { res.end('error'); }
    } else { res.writeHead(404); res.end('404'); }
});

server.on('error', (e) => {
    if (e.code === 'EADDRINUSE') {
        console.log('端口 ' + port + ' 被占用 (TCP)? 请检查是否与 sing-box 冲突');
    } else {
        console.error(e);
    }
});

server.listen(port, '0.0.0.0', () => console.log('HTTP Sub running on port ' + port));
JSEOF

# ================== 启动 HTTP 订阅服务 ==================
echo "[HTTP] 启动订阅服务 (端口 $HY2_PORT)..."

if command -v node >/dev/null 2>&1; then
    PORT=$HY2_PORT node "${FILE_PATH}/server.js" &
    HTTP_PID=$!
elif command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
    # Node.js 缺失，使用 Python 作为回退方案
    PY_CMD=$(command -v python3 || command -v python)
    echo "[HTTP] Node.js 缺失，检测到 Python，使用 Python 启动订阅服务..."

    cat > "${FILE_PATH}/server.py" <<PYEOF
import http.server
import socketserver
import os

PORT = int(os.environ.get('PORT', 8080))
SUB_PATH = '/${SUB_PATH}'
SUB_FILE = '${FILE_PATH}/sub.txt'

class MyHandler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        pathname = self.path.split('?', 1)[0]
        if pathname == SUB_PATH or pathname == SUB_PATH + '/':
            self.send_response(200)
            self.send_header('Content-type', 'text/plain; charset=utf-8')
            self.end_headers()
            try:
                if os.path.exists(SUB_FILE):
                    with open(SUB_FILE, 'rb') as f:
                        self.wfile.write(f.read())
                else:
                    self.wfile.write(b"Subscription file not ready yet.")
            except Exception as e:
                self.wfile.write(f"Error reading subscription: {str(e)}".encode())
        else:
            self.send_response(404)
            self.end_headers()
            self.wfile.write(b'404 Not Found')

# 允许端口复用
socketserver.TCPServer.allow_reuse_address = True
try:
    with socketserver.TCPServer(("", PORT), MyHandler) as httpd:
        print(f"Python HTTP Server running on port {PORT}")
        httpd.serve_forever()
except Exception as e:
    print(f"Python HTTP Server failed: {e}")
PYEOF
    PORT=$HY2_PORT $PY_CMD "${FILE_PATH}/server.py" &
    HTTP_PID=$!
else
    echo "[错误] 既无 Node.js 也无 Python，无法启动订阅服务"
    HTTP_PID=0
fi

sleep 1
# 检查进程是否存活
if [ "$HTTP_PID" -ne 0 ] && kill -0 $HTTP_PID 2>/dev/null; then
  echo "[HTTP] 订阅服务已启动"
else
  echo "[错误] HTTP 服务启动失败，请检查端口是否冲突"
fi


# ================== 生成 sing-box 配置 ==================
echo "[CONFIG] 生成配置..."

cat > "${FILE_PATH}/config.json" <<CFGEOF
{
    "log": {"level": "warn"},
    "inbounds": [
        {
            "type": "hysteria2",
            "tag": "hy2-in",
            "listen": "::",
            "listen_port": ${HY2_PORT},
            "users": [{"password": "${UUID}"}],
            "tls": {
                "enabled": true,
                "alpn": ["h3"],
                "certificate_path": "${CERT_FILE}",
                "key_path": "${KEY_FILE}"
            }
        }
    ],
    "outbounds": [{"type": "direct", "tag": "direct"}]
}
CFGEOF
echo "[CONFIG] 配置已生成"

# ================== 启动 sing-box ==================
echo "[SING-BOX] 启动中..."
"$SB_FILE" run -c "${FILE_PATH}/config.json" &
SB_PID=$!
sleep 2

if ! kill -0 $SB_PID 2>/dev/null; then
    echo "[SING-BOX] 启动失败"
    head -n 2 "${KEY_FILE}"
    "$SB_FILE" run -c "${FILE_PATH}/config.json"
    exit 1
fi
echo "[SING-BOX] 已启动 PID: $SB_PID"

# ================== 生成订阅 ==================
generate_sub
SUB_URL="http://${PUBLIC_IP}:${HY2_PORT}/${SUB_PATH}"

# ================== 输出结果 ==================
echo ""
echo "================= 运行状态 ======================"
echo "Http订阅地址    : $SUB_URL"
echo "Http订阅端口    : $HY2_PORT (TCP)"
echo "UDP服务端口     : $HY2_PORT (UDP) [协议: HY2]"
echo "订阅路径来源    : $( [ -f "$SUB_PATH_FILE" ] && echo "随机 (保存于 .subpath)" || echo "SUB_PATH 环境变量" )"
echo ""
echo "--- 节点详情 ---"
echo "UUID            : $UUID"
echo "==================================================="
echo ""

# ================== 保持运行 ==================
wait $SB_PID
