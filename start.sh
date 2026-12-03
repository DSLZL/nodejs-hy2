#!/bin/bash
set -e

# 退出时清理子进程，避免留下孤儿进程
cleanup() {
    [ -n "$DISPATCHER_PID" ] && kill "$DISPATCHER_PID" 2>/dev/null || true
    [ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null || true
    [ -n "$SB_PID" ] && kill "$SB_PID" 2>/dev/null || true
    [ -f "${FILE_PATH:-}/warp-pid" ] && kill "$(cat "$FILE_PATH/warp-pid")" 2>/dev/null || true
    [ -n "$WARP_WATCHDOG_PID" ] && kill "$WARP_WATCHDOG_PID" 2>/dev/null || true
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

# 3. 网络调优与伪装配置
SYSCTL_TUNE="${SYSCTL_TUNE:-1}"          # 1=调整缓冲区 sysctl
SPEEDTEST="${SPEEDTEST:-1}"              # 1=启动时测速
SPEEDTEST_TTL="${SPEEDTEST_TTL:-86400}"  # 测速缓存有效期(秒)
SNI_DOMAIN="${SNI:-gateway.icloud.com}"
MASQUERADE_URL="${MASQUERADE_URL-https://gateway.icloud.com}"
ECH_ENABLE="${ECH:-0}"
CERT_PATH_CFG="${CERT_PATH:-}"
KEY_PATH_CFG="${KEY_PATH:-}"
UP_MBPS_CFG="${UP_MBPS:-}"
DOWN_MBPS_CFG="${DOWN_MBPS:-}"

# 4. WARP 出口 (usque / MicroWARP 同款 MASQUE)
WARP_ENABLE="${WARP_ENABLE:-1}"          # 1=启动第二条走 WARP 出口的节点
WARP_PORT="${WARP_PORT:-}"               # 本地 SOCKS 监听端口 (空=自动选)
WARP_MODE="${WARP_MODE:-auto}"           # auto=先 l4-socks(QUIC)，不通再降级 socks --http2(TCP)；l4-socks / http2 可强制
WARP_NODE_NAME="${WARP_NODE_NAME:-WARP-HY2}"
DIRECT_NODE_NAME="${DIRECT_NODE_NAME:-HY2}"
USQUE_VERSION="${USQUE_VERSION:-4.2.1}"
USQUE_MIRROR="${USQUE_MIRROR:-}"         # 覆盖 usque 下载地址 (zip)
WARP_HEALTH_INTERVAL="${WARP_HEALTH_INTERVAL:-30}"
WARP_HEALTH_FAILURES="${WARP_HEALTH_FAILURES:-3}"
WARP_CONFIG_SRC="${WARP_CONFIG:-}"        # 复用已有 usque 配置（可选）

# 5. 协议探测 (启动时判断出站 TCP/UDP 是否可用)
# auto=自动探测, 1=强制可用, 0=强制不可用
PROBE_TCP="${PROBE_TCP:-auto}"
PROBE_UDP="${PROBE_UDP:-auto}"
# 入站可达性自检 auto=自检(基线不可达时不裁剪), 1=强制全部发布, 0=强制不发布
PROBE_INBOUND="${PROBE_INBOUND:-auto}"
# 自检目标地址覆盖：默认用公网 IP；CI/排障时可指向 127.0.0.1 跳过回环判断
INBOUND_PROBE_IP_CFG="${INBOUND_PROBE_IP:-}"

# 6. VLESS Reality 节点
VLESS_NODE_NAME="${VLESS_NODE_NAME:-VLESS-REALITY}"
VLESS_WARP_NODE_NAME="${VLESS_WARP_NODE_NAME:-VLESS-WARP}"

# ================== WARP 出口 (usque l4-socks / socks --http2) ==================
WARP_PID=""
WARP_MODE_ACTIVE=""   # 当前 usque 子命令: l4-socks 或 http2
WARP_LAUNCHED=0       # 本次启动是否发起过 WARP（成功后置 1，看门狗重启不重置）

download_usque() {
    if [ -x "$USQUE_FILE" ]; then return 0; fi
    echo "[WARP] 下载 usque ${USQUE_VERSION} (${SB_ARCH})..."
    local archive="${FILE_PATH}/usque.zip"
    if [ -n "$USQUE_MIRROR" ]; then
        curl -L -sS --max-time 120 -o "$archive" "$USQUE_MIRROR" || { echo "[WARP] usque 下载失败"; return 1; }
    else
        curl -L -sS --max-time 120 -o "$archive" \
            "https://github.com/Diniboy1123/usque/releases/download/v${USQUE_VERSION}/usque_${USQUE_VERSION}_linux_${SB_ARCH}.zip" \
            || { echo "[WARP] usque 下载失败"; return 1; }
    fi
    if ! (cd "$FILE_PATH" && unzip -oq usque.zip); then
        echo "[WARP] usque 解压失败 (需要 unzip)"
        return 1
    fi
    local bin
    bin=$(find "$FILE_PATH" -maxdepth 2 -type f -name usque | head -1)
    [ -z "$bin" ] && { echo "[WARP] 压缩包中未找到 usque"; return 1; }
    # 压缩包可能直接解出 usque 到目标路径，此时无需移动
    [ "$bin" = "$USQUE_FILE" ] || mv -f "$bin" "$USQUE_FILE"
    chmod +x "$USQUE_FILE"
    rm -f "$archive"
    echo "[WARP] usque 就绪"
}

start_warp() {
    [ "$WARP_ENABLE" = "1" ] || { echo "[WARP] 已关闭"; return 0; }
    if ! download_usque; then
        echo "[WARP] 不可用，仅提供直连节点"
        return 0
    fi

    # 复用外部已有的 usque 配置
    if [ -n "$WARP_CONFIG_SRC" ] && [ -s "$WARP_CONFIG_SRC" ] && [ ! -s "$USQUE_CONFIG" ]; then
        cp "$WARP_CONFIG_SRC" "$USQUE_CONFIG"
        echo "[WARP] 复用 WARP_CONFIG 提供的凭证"
    fi

    # 首次注册 (凭证持久化在 .npm/usque-config.json)
    if [ ! -s "$USQUE_CONFIG" ]; then
        echo "[WARP] 首次注册 WARP 设备..."
        # --accept-tos 跳过交互式 ToS 确认（无 TTY 时必填）
        if ! NO_PROXY= "$USQUE_FILE" register -c "$USQUE_CONFIG" -n "nodejs-hy2" --accept-tos \
            > "${FILE_PATH}/warp-register.log" 2>&1; then
            echo "[WARP] 注册失败，仅提供直连节点。usque 输出："
            tail -n 5 "${FILE_PATH}/warp-register.log" | sed 's/^/[WARP]   /'
            return 0
        fi
    fi

    [ -n "$WARP_SOCKS_PORT" ] || WARP_SOCKS_PORT="${WARP_PORT:-$(find_available_port 1080 "$HY2_PORT")}"
    echo "$WARP_SOCKS_PORT" > "$WARP_SOCKS_PORT_FILE"

    # WARP_MODE: auto 按探测结果直接选传输，避免在已知 UDP 不可用的平台上白等降级。
    # 已降级过 (WARP_MODE_ACTIVE 非空) 时保持不变，避免看门狗重启后把降级撤销。
    case "$WARP_MODE" in
        l4-socks) WARP_MODE_ACTIVE="l4-socks" ;;
        http2)    WARP_MODE_ACTIVE="http2" ;;
        *)
            if [ -z "$WARP_MODE_ACTIVE" ]; then
                if [ "$UDP_OK" = "1" ]; then
                    WARP_MODE_ACTIVE="l4-socks"
                    echo "[WARP] UDP 可用，使用 QUIC 传输"
                else
                    WARP_MODE_ACTIVE="http2"
                    echo "[WARP] UDP 不可用，直接使用 TCP/HTTP2 传输"
                fi
            fi
            ;;
    esac

    if [ "$WARP_MODE_ACTIVE" = "http2" ]; then
        echo "[WARP] 启动 MASQUE HTTP/2 SOCKS (TCP+TLS, 127.0.0.1:${WARP_SOCKS_PORT})..."
        NO_PROXY= "$USQUE_FILE" socks -c "$USQUE_CONFIG" -b 127.0.0.1 -p "$WARP_SOCKS_PORT" --http2 \
            > "${FILE_PATH}/warp.log" 2>&1 &
    else
        echo "[WARP] 启动 MASQUE L4 SOCKS (QUIC/UDP, 127.0.0.1:${WARP_SOCKS_PORT})..."
        NO_PROXY= "$USQUE_FILE" l4-socks -c "$USQUE_CONFIG" -b 127.0.0.1 -p "$WARP_SOCKS_PORT" \
            > "${FILE_PATH}/warp.log" 2>&1 &
    fi
    WARP_PID=$!
    WARP_LAUNCHED=1
    echo "$WARP_PID" > "${FILE_PATH}/warp-pid"

    # 不做启动超时：本地监听立即建立，QUIC 握手在首个连接时才发生，
    # 连通性由后台健康检查负责。这里只确认进程没有立刻退出，避免把死进程写进订阅。
    local i
    for i in 1 2 3 4 5; do
        if ! kill -0 "$WARP_PID" 2>/dev/null; then
            echo "[WARP] usque 启动失败 (模式: ${WARP_MODE_ACTIVE})，仅提供直连节点。usque 日志："
            tail -n 5 "${FILE_PATH}/warp.log" | sed 's/^/[WARP]   /'
            WARP_PID=""
            rm -f "${FILE_PATH}/warp-pid"
            return 0
        fi
        sleep 1
    done
    echo "[WARP] usque 已启动 PID: $WARP_PID 模式: ${WARP_MODE_ACTIVE} (连通性由后台健康检查监控)"
}

warp_healthy() {
    if [ -z "$WARP_PID" ] || ! kill -0 "$WARP_PID" 2>/dev/null; then return 1; fi
    # 与 microwarp 的 healthcheck 相同：经 SOCKS 访问 Cloudflare trace
    curl -fsS --noproxy '' --connect-timeout 3 --max-time 6 \
        -x "socks5://127.0.0.1:${WARP_SOCKS_PORT}" \
        https://cloudflare.com/cdn-cgi/trace >/dev/null 2>&1
}

# 健康检查失败时定位原因：进程 / SOCKS 监听 / 本机外网 / WARP 出口
warp_diagnose() {
    if [ -z "$WARP_PID" ] || ! kill -0 "$WARP_PID" 2>/dev/null; then
        echo "[WARP] 诊断: usque 进程已退出 (进程问题)"
        tail -n 5 "${FILE_PATH}/warp.log" 2>/dev/null | sed 's/^/[WARP]   /'
        return
    fi
    if ! is_port_busy "$WARP_SOCKS_PORT"; then
        echo "[WARP] 诊断: usque 进程存活但 127.0.0.1:${WARP_SOCKS_PORT} 未监听 (进程卡死或启动异常)"
        tail -n 5 "${FILE_PATH}/warp.log" 2>/dev/null | sed 's/^/[WARP]   /'
        return
    fi
    if ! curl -fsS --noproxy '' --connect-timeout 5 --max-time 10 https://cloudflare.com/cdn-cgi/trace >/dev/null 2>&1; then
        echo "[WARP] 诊断: 本机直连外网失败 (运行环境网络问题，与 usque 无关)"
        return
    fi
    echo "[WARP] 诊断: SOCKS 已监听且本机外网正常，但经 WARP 访问外网失败 (WARP 节点/QUIC 出口被阻断)"
    tail -n 5 "${FILE_PATH}/warp.log" 2>/dev/null | sed 's/^/[WARP]   /'
}

stop_warp() {
    if [ -n "$WARP_PID" ]; then
        kill -TERM "$WARP_PID" 2>/dev/null || true
        sleep 1
        kill -KILL "$WARP_PID" 2>/dev/null || true
        WARP_PID=""
        rm -f "${FILE_PATH}/warp-pid"
    fi
}

# ================== 协议探测 ==================
# 探测出站 TCP/UDP 可用性，结果决定生成哪些入站与订阅节点
probe_udp() {
    # 向公共 DNS 发一条查询，任一响应即视为 UDP 可用
    local py=""
    if command -v python3 >/dev/null 2>&1; then py=python3
    elif command -v python >/dev/null 2>&1; then py=python
    fi
    if [ -n "$py" ]; then
        "$py" - <<'PYEOF' 2>/dev/null
import socket, sys
q = b'\xaa\xaa\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01'
for host in ('1.1.1.1', '8.8.8.8'):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    try:
        s.sendto(q, (host, 53))
        data, _ = s.recvfrom(512)
        if len(data) > 12 and data[:2] == q[:2]:
            sys.exit(0)
    except Exception:
        pass
    finally:
        s.close()
sys.exit(1)
PYEOF
        return $?
    fi
    # 无 Python：用 node 的 dgram
    if command -v node >/dev/null 2>&1; then
        node -e '
const dgram=require("dgram");
const q=Buffer.from([0xaa,0xaa,1,0,0,1,0,0,0,0,0,0,7,0x65,0x78,0x61,0x6d,0x70,0x6c,0x65,3,0x63,0x6f,0x6d,0,0,1,0,1]);
const hosts=["1.1.1.1","8.8.8.8"];
let i=0,done=false;
function next(){
  if(i>=hosts.length){process.exit(1);}
  const sock=dgram.createSocket("udp4");
  const t=setTimeout(()=>{sock.close();i++;next();},3000);
  sock.on("message",(m)=>{if(!done&&m.length>12){done=true;clearTimeout(t);sock.close();process.exit(0);}});
  sock.on("error",()=>{clearTimeout(t);try{sock.close()}catch(e){}i++;next();});
  sock.send(q,53,hosts[i]);
}
next();' 2>/dev/null
        return $?
    fi
    return 1
}

probe_tcp() {
    curl -fsS --noproxy '' --max-time 5 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null
}

# ================== 入站自检 ==================
# 出站探测无法发现「UDP 出站通但平台未映射入站端口」的平台（如 katabump），
# 这里用 sing-box 自己当客户端，经 公网地址:HY2_PORT 走一遍真实入站链路。
# 基线（明文 HTTP 订阅）不可达时无法区分「平台不回环」与「端口未映射」，此时不裁剪节点。
# 自检函数在后台子 shell 运行，只依赖导出的变量
inbound_base_ok() {
    local code
    code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' \
        "http://${PUBLIC_IP}:${HY2_PORT}/${SUB_PATH}" 2>/dev/null) || code=""
    [ "$code" = "200" ]
}
probe_inbound_udp() {
    [ -x "$SB_FILE" ] || return 0   # sing-box 不可用：无法验证，按可用处理
    cat > "${FILE_PATH}/probe-udp.json" <<PEOF
{
  "log": {"level": "error"},
  "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": ${PROBE_SOCKS_PORT}}],
  "outbounds": [{"type": "hysteria2", "server": "${INBOUND_PROBE_IP}", "server_port": ${HY2_PORT},
    "password": "${UUID}", "tls": {"enabled": true, "server_name": "${SNI_DOMAIN}", "insecure": true}}]
}
PEOF
    "$SB_FILE" run -c "${FILE_PATH}/probe-udp.json" >/dev/null 2>&1 &
    local pid=$! code=""
    # sing-box 的 socks 入站绑定不可立即使用，等它开始监听；超时视为不可用
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if is_port_busy "$PROBE_SOCKS_PORT"; then break; fi
        sleep 0.5
    done
    code=$(curl -s --max-time 8 --noproxy '' -o /dev/null -w '%{http_code}' \
        -x "socks5h://127.0.0.1:${PROBE_SOCKS_PORT}" \
        "http://${INBOUND_PROBE_IP}:${HY2_PORT}/${SUB_PATH}" 2>/dev/null) || true
    kill "$pid" 2>/dev/null
    [ "$code" = "200" ]
}
probe_inbound_tcp() {
    [ -x "$SB_FILE" ] || return 0
    cat > "${FILE_PATH}/probe-tcp.json" <<PEOF
{
  "log": {"level": "error"},
  "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": ${PROBE_SOCKS_PORT}}],
  "outbounds": [{"type": "vless", "server": "${INBOUND_PROBE_IP}", "server_port": ${HY2_PORT},
    "uuid": "${UUID}", "flow": "xtls-rprx-vision",
    "tls": {"enabled": true, "server_name": "${SNI_DOMAIN}", "utls": {"enabled": true, "fingerprint": "chrome"},
            "reality": {"enabled": true, "public_key": "${REALITY_PUBKEY}", "short_id": "${REALITY_SHORT_ID}"}}}]
}
PEOF
    "$SB_FILE" run -c "${FILE_PATH}/probe-tcp.json" >/dev/null 2>&1 &
    local pid=$! code=""
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if is_port_busy "$PROBE_SOCKS_PORT"; then break; fi
        sleep 0.5
    done
    code=$(curl -s --max-time 8 --noproxy '' -o /dev/null -w '%{http_code}' \
        -x "socks5h://127.0.0.1:${PROBE_SOCKS_PORT}" \
        "http://${INBOUND_PROBE_IP}:${HY2_PORT}/${SUB_PATH}" 2>/dev/null) || true
    kill "$pid" 2>/dev/null
    [ "$code" = "200" ]
}

UDP_OK=0
TCP_OK=0
# 探测并行执行，总耗时受最长单项约束
( probe_tcp; echo "$?" > "${TMPDIR:-/tmp}/hy2-probe-tcp.$$" ) &
PROBE_TCP_PID=$!
( probe_udp; echo "$?" > "${TMPDIR:-/tmp}/hy2-probe-udp.$$" ) &
PROBE_UDP_PID=$!
wait "$PROBE_TCP_PID" 2>/dev/null || true
wait "$PROBE_UDP_PID" 2>/dev/null || true
TCP_RAW=$(cat "${TMPDIR:-/tmp}/hy2-probe-tcp.$$" 2>/dev/null || echo 1)
UDP_RAW=$(cat "${TMPDIR:-/tmp}/hy2-probe-udp.$$" 2>/dev/null || echo 1)
rm -f "${TMPDIR:-/tmp}/hy2-probe-tcp.$$" "${TMPDIR:-/tmp}/hy2-probe-udp.$$"

case "$PROBE_TCP" in
    1) echo "[探测] TCP: 强制可用 (PROBE_TCP)"; TCP_OK=1 ;;
    0) echo "[探测] TCP: 强制不可用 (PROBE_TCP)"; TCP_OK=0 ;;
    *) if [ "$TCP_RAW" = "0" ]; then echo "[探测] TCP: 可用"; TCP_OK=1; else echo "[探测] TCP: 不可用"; fi ;;
esac
case "$PROBE_UDP" in
    1) echo "[探测] UDP: 强制可用 (PROBE_UDP)"; UDP_OK=1 ;;
    0) echo "[探测] UDP: 强制不可用 (PROBE_UDP)"; UDP_OK=0 ;;
    *) if [ "$UDP_RAW" = "0" ]; then echo "[探测] UDP: 可用"; UDP_OK=1; else echo "[探测] UDP: 不可用"; fi ;;
esac

if [ "$PROBE_INBOUND" = "0" ]; then
    # 强制不发布任何代理节点：入站全部按不可用处理，只保留订阅服务
    echo "[探测] 入站: 强制不可用 (PROBE_INBOUND)，不发布任何代理节点"
    TCP_OK=0
    UDP_OK=0
fi

if [ "$TCP_OK" = "0" ] && [ "$UDP_OK" = "0" ]; then
    echo "[探测] TCP 与 UDP 均不可用，将不生成任何代理入站 (订阅仍可访问)"
elif [ "$UDP_OK" = "0" ]; then
    echo "[探测] UDP 不可用：跳过 Hysteria2，仅提供 VLESS Reality（WARP 改走 HTTP/2）"
elif [ "$TCP_OK" = "0" ]; then
    echo "[探测] TCP 不可用：跳过 VLESS Reality，仅提供 Hysteria2"
fi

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

# WARP SOCKS 端口：默认 1080 起，避开 HY2_PORT
WARP_SOCKS_PORT="${WARP_PORT:-$(find_available_port 1080 "$HY2_PORT")}"
export WARP_SOCKS_PORT

# 分发器内部端口：订阅与 Reality 都只监听回环
SUB_LOCAL_PORT=$(find_available_port 18080)
REALITY_LOCAL_PORT=$(find_available_port 18443)
export SUB_LOCAL_PORT REALITY_LOCAL_PORT

# ================== 切换到脚本目录 ==================
# 自更新用：记录启动前的 ECHO 参数，更新后原样重入
START_ARGS="$*"
cd "$(dirname "$0")"
export FILE_PATH="${PWD}/.npm"
SUB_PATH_FILE="${PWD}/.subpath"

mkdir -p "$FILE_PATH"
rm -f "${FILE_PATH}/warp-disabled"   # 上一轮自检的停止标记不跨启动
USQUE_FILE="${FILE_PATH}/usque"
USQUE_CONFIG="${FILE_PATH}/usque-config.json"
WARP_SOCKS_PORT_FILE="${FILE_PATH}/warp-port"
UPDATE_CACHE="${FILE_PATH}/update.json"

# ================== 自更新 ==================
# 仅对 zip 部署生效 (git clone / 源码运行不自动改文件)；默认关闭，AUTO_UPDATE=1 开启
AUTO_UPDATE="${AUTO_UPDATE:-0}"

version_gt() {
    # 返回 0 表示 $1 严格大于 $2 (只比较 vMAJOR.MINOR.PATCH 数字段)
    local a="${1#v}" b="${2#v}"
    a="${a%%-*}"; b="${b%%-*}"
    [ "$a" = "$b" ] && return 1
    printf '%s\n%s\n' "$a" "$b" | awk -F. 'NR==1{for(i=1;i<=3;i++)x[i]=$i} NR==2{for(i=1;i<=3;i++)y[i]=$i} END{for(i=1;i<=3;i++){if((x[i]+0)>(y[i]+0))exit 0; if((x[i]+0)<(y[i]+0))exit 1} exit 1}'
}

current_version() {
    if [ -f VERSION ]; then
        tr -d ' \r\n' < VERSION
    else
        sed -nE 's/.*"version": *"([^"]+)".*/\1/p' package.json 2>/dev/null | head -1
    fi
}

# 检查到新版本时把 zip 完整下载解压到临时目录，再整批替换源码文件。
# 只覆盖这个列表里的文件，.npm / .subpath / .env 等运行期产物不受影响。
update_file_list() {
    cat <<'EOF'
start.sh
index.js
main.py
package.json
VERSION
install.sh
requirements.txt
runtime.txt
Procfile
.env.template
Dockerfile
README.md
README_EN.md
EOF
}

maybe_self_update() {
    [ "$AUTO_UPDATE" = "1" ] || { echo "[更新] 未开启自更新 (AUTO_UPDATE=1 启用)"; return 0; }
    [ -d .git ] && { echo "[更新] git 部署，跳过自更新"; return 0; }
    command -v unzip >/dev/null 2>&1 || { echo "[更新] 缺少 unzip，跳过自更新"; return 0; }

    local cur now ts latest url dir f tmp
    cur=$(current_version)
    [ -n "$cur" ] || { echo "[更新] 无法确定当前版本，跳过自更新"; return 0; }
    echo "[更新] 当前版本: $cur"

    # 12 小时内只查一次，避免每次重启都打 GitHub API
    now=$(date +%s)
    if [ -f "$UPDATE_CACHE" ]; then
        read -r ts latest < <(sed -E 's/.*"ts":([0-9]+).*"tag":"([^"]*)".*/\1 \2/' "$UPDATE_CACHE" 2>/dev/null)
        if [ -n "$ts" ] && [ $((now - ts)) -lt 43200 ] && [ "${latest#v}" = "${cur#v}" ]; then
            echo "[更新] 已是检查过的最新版本 (12 小时内)"; return 0
        fi
    fi

    latest=$(curl -fsSL --max-time 10 -H 'Accept: application/vnd.github+json' \
        https://api.github.com/repos/DSLZL/nodejs-hy2/releases/latest 2>/dev/null \
        | sed -nE 's/.*"tag_name": *"([^"]+)".*/\1/p' | head -1)
    if [ -z "$latest" ]; then
        echo "[更新] 无法获取最新版本 (网络或限流)，继续使用当前版本"; return 0
    fi
    printf '{"ts":%s,"tag":"%s"}\n' "$now" "$latest" > "$UPDATE_CACHE" 2>/dev/null || true

    if ! version_gt "$latest" "$cur"; then
        echo "[更新] 已是最新版本 ($latest)"; return 0
    fi
    echo "[更新] 发现新版本: $cur -> $latest，开始下载..."

    url="https://github.com/DSLZL/nodejs-hy2/releases/download/${latest}/nodejs-deploy.zip"
    [ -f main.py ] && url="https://github.com/DSLZL/nodejs-hy2/releases/download/${latest}/python-deploy.zip"
    dir=$(mktemp -d 2>/dev/null || echo "${FILE_PATH}/update.tmp")
    tmp="${dir}/pkg.zip"
    if ! curl -fL --max-time 120 -o "$tmp" "$url"; then
        echo "[更新] 下载失败，继续使用当前版本"; rm -rf "$dir"; return 0
    fi
    if ! (cd "$dir" && unzip -oq pkg.zip 2>/dev/null); then
        echo "[更新] 解压失败，继续使用当前版本"; rm -rf "$dir"; return 0
    fi
    local pkg_root
    pkg_root=$(find "$dir" -maxdepth 2 -name start.sh -type f | head -1)
    if [ -z "$pkg_root" ]; then
        echo "[更新] 包结构异常，继续使用当前版本"; rm -rf "$dir"; return 0
    fi
    dir=$(dirname "$pkg_root")

    for f in $(update_file_list); do
        # 用 rename 原子替换：当前 bash 仍持有旧 start.sh 的 fd，不会读到半截文件
        [ -f "${dir}/${f}" ] && cp -f "${dir}/${f}" "./${f}.new" && mv -f "./${f}.new" "./${f}"
    done
    chmod +x start.sh 2>/dev/null || true
    rm -rf "${tmp%/*}"
    echo "[更新] 已更新到 $latest，重新启动..."
    exec bash start.sh "$START_ARGS"
}

maybe_self_update


# ================== BBR 与 sysctl 调优 ==================
tune_network() {
    local available current
    available=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")
    current=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo "")

    if ! echo " $available " | grep -q " bbr "; then
        echo "[BBR] 当前内核未启用 bbr，尝试加载 tcp_bbr 模块..."
        if command -v modprobe >/dev/null 2>&1 && modprobe tcp_bbr 2>/dev/null; then
            mkdir -p /etc/modules-load.d 2>/dev/null && echo "tcp_bbr" > /etc/modules-load.d/bbr.conf 2>/dev/null || true
            available=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")
        fi
    fi

    if echo " $available " | grep -q " bbr "; then
        if [ "$current" = "bbr" ]; then
            echo "[BBR] 已在使用 bbr"
        elif echo "bbr" > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null; then
            echo "[BBR] 已切换: ${current:-未知} -> bbr"
        else
            echo "[BBR] 无权限写入 tcp_congestion_control，保持 ${current:-未知}"
        fi
    else
        echo "[BBR] bbr 不可用 (模块加载失败或内核不支持)，保持 ${current:-未知}"
    fi

    if [ "$SYSCTL_TUNE" != "1" ]; then
        echo "[sysctl] 调优已关闭"
        return 0
    fi

    local mem_kb rmem
    mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "$mem_kb" -le 2097152 ]; then
        rmem=4194304
    elif [ "$mem_kb" -le 8388608 ]; then
        rmem=16777216
    else
        rmem=33554432
    fi

    if command -v sysctl >/dev/null 2>&1; then
        sysctl -w "net.core.rmem_max=$rmem" "net.core.wmem_max=$rmem" \
            "net.ipv4.tcp_rmem=4096 87380 $rmem" "net.ipv4.tcp_wmem=4096 65536 $rmem" >/dev/null 2>&1 || true
    else
        echo "$rmem" > /proc/sys/net/core/rmem_max 2>/dev/null || true
        echo "$rmem" > /proc/sys/net/core/wmem_max 2>/dev/null || true
        echo "4096 87380 $rmem" > /proc/sys/net/ipv4/tcp_rmem 2>/dev/null || true
        echo "4096 65536 $rmem" > /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || true
    fi
    if [ "$(cat /proc/sys/net/core/rmem_max 2>/dev/null)" = "$rmem" ]; then
        echo "[sysctl] 缓冲区已调优: rmem_max=wmem_max=$rmem"
    else
        echo "[sysctl] 无权限写入缓冲区参数，跳过"
    fi
}

tune_network

# ================== 带宽自测 ==================
BW_CACHE="${FILE_PATH}/bw.json"

speedtest_mbps() {
    # 下行: 下载 10MB，用 size/time 计算 Mbps (单次请求)
    local bytes t
    read -r bytes t < <(curl -s -o /dev/null --max-time 15 \
        -w '%{size_download} %{time_total}' \
        https://speed.cloudflare.com/__down?bytes=10000000 2>/dev/null || echo "0 0")
    # time_total 是小数 (如 1.105141)，不能用整数比较
    awk -v b="${bytes:-0}" -v t="${t:-0}" 'BEGIN { if (t > 0 && b > 0) printf "%d\n", b*8/t/1000000 }'
}

resolve_bandwidth() {
    if [ -n "$UP_MBPS_CFG" ] && [ -n "$DOWN_MBPS_CFG" ]; then
        echo "[测速] 使用手工配置 up=$UP_MBPS_CFG down=$DOWN_MBPS_CFG"
        UP_MBPS="$UP_MBPS_CFG"; DOWN_MBPS="$DOWN_MBPS_CFG"
        return 0
    fi

    if [ -f "$BW_CACHE" ]; then
        local ts now up down
        read -r ts up down < <(sed -E 's/.*"ts":([0-9]+).*"up":([0-9]+).*"down":([0-9]+).*/\1 \2 \3/' "$BW_CACHE" 2>/dev/null)
        now=$(date +%s)
        if [ -n "$ts" ] && [ $((now - ts)) -lt "$SPEEDTEST_TTL" ] && [ "${up:-0}" -gt 0 ] 2>/dev/null; then
            echo "[测速] 使用缓存 up=${up}Mbps down=${down}Mbps"
            UP_MBPS=$up; DOWN_MBPS=$down
            return 0
        fi
    fi

    if [ "$SPEEDTEST" != "1" ]; then
        echo "[测速] 已关闭，不设置带宽限制"
        return 0
    fi

    echo "[测速] 测试中..."
    local down up
    down=$(speedtest_mbps)
    # 上行: POST 5MB 并取耗时 (用临时文件，避免命令行参数过长)
    local t payload
    payload="${FILE_PATH}/speedtest-up.bin"
    dd if=/dev/zero of="$payload" bs=1M count=5 2>/dev/null
    t=$(curl -s -o /dev/null --max-time 20 -w '%{time_total}' -X POST \
        --data-binary "@${payload}" https://speed.cloudflare.com/__up 2>/dev/null || echo 0)
    rm -f "$payload"
    # 用 awk 做浮点判断，避免 "[: 1.105141: integer expression expected"
    if awk -v d="${down:-0}" -v t="${t:-0}" 'BEGIN { exit !(d > 0 && t > 0) }'; then
        up=$(awk -v t="$t" 'BEGIN { printf "%d", 5000000*8/t/1000000 }')
        # 0.9 安全系数
        UP_MBPS=$((up * 9 / 10)); DOWN_MBPS=$((down * 9 / 10))
        [ "$UP_MBPS" -lt 1 ] && UP_MBPS=1
        [ "$DOWN_MBPS" -lt 1 ] && DOWN_MBPS=1
        printf '{"ts":%s,"up":%s,"down":%s}\n' "$(date +%s)" "$UP_MBPS" "$DOWN_MBPS" > "$BW_CACHE"
        echo "[测速] 结果 up=${UP_MBPS}Mbps down=${DOWN_MBPS}Mbps (已缓存)"
    else
        echo "[测速] 测速失败，不设置带宽限制"
    fi
}

resolve_bandwidth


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
# PUBLIC_IP 只用于拼接订阅地址与日志；入站自检实际连接的地址由 INBOUND_PROBE_IP 单独指定
# PUBLIC_IP_OVERRIDE: 手工指定对外 IP（PaaS 注入的 IP 不可用时，或 CI 复现「不回环」场景）
if [ -n "${PUBLIC_IP_OVERRIDE:-}" ]; then
    PUBLIC_IP="$PUBLIC_IP_OVERRIDE"
    echo "[网络] 使用指定的公网 IP: $PUBLIC_IP"
else
    echo "[网络] 获取公网 IP..."
    PUBLIC_IP=$(curl -s --max-time 5 ipv4.ip.sb || curl -s --max-time 5 api.ipify.org || echo "")
    [ -z "$PUBLIC_IP" ] && echo "[错误] 无法获取公网 IP" && exit 1
    echo "[网络] 公网 IP: $PUBLIC_IP"
fi
# 本机是否拥有该地址（VPS 的宿主 IP 在网卡上；PaaS 为 NAT 出口 IP，通常不在网卡上）
local_has_ip() {
    if command -v ip >/dev/null 2>&1; then ip -o -4 addr show 2>/dev/null | grep -qw "$1" && return 0; fi
    command -v hostname >/dev/null 2>&1 && hostname -I 2>/dev/null | tr ' ' '\n' | grep -qx "$1" && return 0
    return 1
}

# ================== UUID ==================
gen_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
    else
        od -An -tx1 -N16 /dev/urandom | tr -d ' \n'
    fi
}

UUID_FILE="${FILE_PATH}/uuid.txt"
if [ -n "$UUID" ]; then
    echo "[UUID] 使用环境变量预设 UUID"
    echo "$UUID" > "$UUID_FILE"
elif [ -f "$UUID_FILE" ]; then
    UUID=$(cat "$UUID_FILE")
else
    UUID=$(gen_uuid)
    echo "$UUID" > "$UUID_FILE"
fi
echo "[UUID] $UUID"

# WARP 节点的独立密码 (持久化，避免重启后客户端失效)
WARP_UUID_FILE="${FILE_PATH}/warp-uuid.txt"
if [ -f "$WARP_UUID_FILE" ]; then
    WARP_UUID=$(cat "$WARP_UUID_FILE")
else
    WARP_UUID=$(gen_uuid)
    echo "$WARP_UUID" > "$WARP_UUID_FILE"
fi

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

# ================== VLESS Reality 密钥 ==================
# 仅 TCP 可用时生成；密钥持久化，重启复用
REALITY_FILE="${FILE_PATH}/reality.json"
REALITY_PUBKEY=""
REALITY_SHORT_ID=""
REALITY_AVAILABLE=0

if [ "$TCP_OK" = "1" ]; then
    if [ -s "$REALITY_FILE" ]; then
        REALITY_PRIVKEY=$(sed -nE 's/.*"private_key": *"([^"]+)".*/\1/p' "$REALITY_FILE" | head -1)
        REALITY_PUBKEY=$(sed -nE 's/.*"public_key": *"([^"]+)".*/\1/p' "$REALITY_FILE" | head -1)
        REALITY_SHORT_ID=$(sed -nE 's/.*"short_id": *"([^"]+)".*/\1/p' "$REALITY_FILE" | head -1)
        [ -n "$REALITY_PRIVKEY" ] && [ -n "$REALITY_PUBKEY" ] && [ -n "$REALITY_SHORT_ID" ] \
            && echo "[Reality] 复用已有密钥"
    fi
    if [ -z "${REALITY_PRIVKEY:-}" ] || [ -z "${REALITY_PUBKEY:-}" ] || [ -z "${REALITY_SHORT_ID:-}" ]; then
        REALITY_KEYPAIR=$("$SB_FILE" generate reality-keypair 2>/dev/null || true)
        REALITY_PRIVKEY=$(echo "$REALITY_KEYPAIR" | sed -nE 's/^PrivateKey: *([^ ]+).*/\1/p' | head -1)
        REALITY_PUBKEY=$(echo "$REALITY_KEYPAIR" | sed -nE 's/^PublicKey: *([^ ]+).*/\1/p' | head -1)
        # short_id: 8 字节 hex
        if command -v openssl >/dev/null 2>&1; then
            REALITY_SHORT_ID=$(openssl rand -hex 8)
        else
            REALITY_SHORT_ID=$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')
        fi
        if [ -n "$REALITY_PRIVKEY" ] && [ -n "$REALITY_PUBKEY" ]; then
            printf '{"private_key":"%s","public_key":"%s","short_id":"%s"}\n' \
                "$REALITY_PRIVKEY" "$REALITY_PUBKEY" "$REALITY_SHORT_ID" > "$REALITY_FILE"
            echo "[Reality] 已生成密钥并保存"
        else
            echo "[Reality] 密钥生成失败，跳过 VLESS 节点"
            REALITY_PUBKEY=""
            REALITY_SHORT_ID=""
        fi
    fi

    # handshake 目标可达性：不可达时 Reality 每条连接都会失败，不生成节点
    if [ -n "$REALITY_PUBKEY" ]; then
        if timeout 5 bash -c "</dev/tcp/${SNI_DOMAIN}/443" 2>/dev/null; then
            REALITY_AVAILABLE=1
            echo "[Reality] handshake 目标 ${SNI_DOMAIN}:443 可达"
        else
            echo "[Reality] handshake 目标 ${SNI_DOMAIN}:443 不可达，跳过 VLESS 节点"
        fi
    fi
else
    echo "[Reality] 跳过：TCP 不可用"
fi

# ================== 证书 (用户提供优先，否则自签并复用) ==================
CERT_FILE="${FILE_PATH}/cert.pem"
KEY_FILE="${FILE_PATH}/private.key"
USING_EXTERNAL_CERT=0

if [ -n "$CERT_PATH_CFG" ] && [ -n "$KEY_PATH_CFG" ]; then
    if [ -s "$CERT_PATH_CFG" ] && [ -s "$KEY_PATH_CFG" ]; then
        CERT_FILE="$CERT_PATH_CFG"
        KEY_FILE="$KEY_PATH_CFG"
        USING_EXTERNAL_CERT=1
        echo "[证书] 使用用户提供的证书: $CERT_FILE"
    else
        echo "[证书] CERT_PATH/KEY_PATH 指定的文件不存在，回退到自签证书"
    fi
fi

if [ "$USING_EXTERNAL_CERT" -eq 0 ]; then
    if [ -s "$CERT_FILE" ] && [ -s "$KEY_FILE" ]; then
        echo "[证书] 复用已有证书"
    else
        echo "[证书] 生成中 (CN=$SNI_DOMAIN)..."
        if ! { command -v openssl >/dev/null 2>&1 && openssl req -x509 -newkey rsa:2048 -nodes -sha256 -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 -subj "/CN=${SNI_DOMAIN}" >/dev/null 2>&1; }; then
            echo "[证书] openssl 不可用或生成失败，使用内置证书回退"
            printf -- "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgdjuvmbP2HmHlr3Vv\nwIq7vCszom8ComD5+Dwl3G1pIEuhRANCAATSeLQtFrgnGnsYWum2I3o1qw0LeTAZ\nMo2fkgaFl5jR33IVlmIStr6PmmTuHy7ecuZX+hxFTTr0sPOwUUQtlywz\n-----END PRIVATE KEY-----\n" > "$KEY_FILE"
            printf -- "-----BEGIN CERTIFICATE-----\nMIIBjzCCATWgAwIBAgIUJ+r2eqea9GQcU+24hEG3YipPbhIwCgYIKoZIzj0EAwIw\nHTEbMBkGA1UEAwwSZ2F0ZXdheS5pY2xvdWQuY29tMB4XDTI2MTIwMjEzNDczNloX\nDTM2MTEyOTEzNDczNlowHTEbMBkGA1UEAwwSZ2F0ZXdheS5pY2xvdWQuY29tMFkw\nEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE0ni0LRa4Jxp7GFrptiN6NasNC3kwGTKN\nn5IGhZeY0d9yFZZiEra+j5pk7h8u3nLmV/ocRU069LDzsFFELZcsM6NTMFEwHQYD\nVR0OBBYEFDMzEneZO0EzmDvzlJxjIj+7xP74MB8GA1UdIwQYMBaAFDMzEneZO0Ez\nmDvzlJxjIj+7xP74MA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSAAwRQIg\nUJqJvQFNiULfcwAF8JW5ExAhfryWg/eQsAfuJ0VFWokCIQC2M4xYaaJfwzTJpw3o\nssddMsaERRgS0zg0E+kPoq1YAw==\n-----END CERTIFICATE-----\n" > "$CERT_FILE"
        fi
        echo "[证书] 已就绪"
    fi
fi

# ================== ECH (仅在用户提供真实证书时启用) ==================
ECH_KEY_FILE="${FILE_PATH}/ech.key"
ECH_ENABLED=0
if [ "$ECH_ENABLE" = "1" ]; then
    if [ "$USING_EXTERNAL_CERT" -eq 0 ]; then
        echo "[ECH] 需要真实域名证书 (CERT_PATH/KEY_PATH)，当前为自签证书，不启用 ECH"
    elif [ ! -x "$SB_FILE" ]; then
        echo "[ECH] sing-box 不可用，不启用 ECH"
    else
        if [ ! -s "$ECH_KEY_FILE" ]; then
            # ech-keypair 输出两段 PEM 到 stdout: ECH CONFIGS 然后 ECH KEYS；
            # tls.ech.key_path 只接受 ECH KEYS 段
            local_ech_out="${FILE_PATH}/ech.out"
            if "$SB_FILE" generate ech-keypair "$SNI_DOMAIN" > "$local_ech_out" 2>/dev/null && \
               awk '/-----BEGIN ECH KEYS-----/,/-----END ECH KEYS-----/' "$local_ech_out" > "$ECH_KEY_FILE" && \
               [ -s "$ECH_KEY_FILE" ]; then
                echo "[ECH] 已生成 ECH key"
            else
                rm -f "$ECH_KEY_FILE"
                echo "[ECH] ECH key 生成失败，不启用 ECH"
            fi
            rm -f "$local_ech_out"
        fi
        if [ -s "$ECH_KEY_FILE" ]; then
            ECH_ENABLED=1
            echo "[ECH] 已启用"
        fi
    fi
fi

# ================== WARP 出口启动 ==================
# WARP 出口：UDP 可用走 QUIC，仅 TCP 可用走 HTTP/2；两者都不可用时跳过
if [ "$UDP_OK" = "1" ] || [ "$TCP_OK" = "1" ]; then
    start_warp
else
    echo "[WARP] 跳过：TCP 与 UDP 均不可用"
fi

# 健康检查：usque 会偶发卡死，连续失败 WARP_HEALTH_FAILURES 次后自动重启
if [ -n "$WARP_PID" ]; then
    MAIN_PID=$$
    (
        fails=0
        while kill -0 "$MAIN_PID" 2>/dev/null; do
            sleep "$WARP_HEALTH_INTERVAL"
            if [ -f "${FILE_PATH}/warp-disabled" ]; then
                echo "[WARP] 入站自检无可用节点，看门狗退出"
                break
            fi
            if [ -z "$WARP_PID" ] || ! kill -0 "$WARP_PID" 2>/dev/null; then
                echo "[WARP] usque 已退出，重启..."
                WARP_PID=""
                start_warp
                fails=0
                continue
            fi
            if warp_healthy; then
                fails=0
                continue
            fi
            fails=$((fails + 1))
            echo "[WARP] 健康检查失败 (${fails}/${WARP_HEALTH_FAILURES})"
            warp_diagnose
            if [ "$fails" -ge "$WARP_HEALTH_FAILURES" ]; then
                if [ "$WARP_MODE" = "auto" ] && [ "$WARP_MODE_ACTIVE" != "http2" ]; then
                    # UDP 出网可能被 PaaS 封锁：降级为纯 TCP 的 HTTP/2 模式再试
                    echo "[WARP] QUIC/UDP 出口不可用，降级为 HTTP/2 (TCP+TLS) 模式..."
                    WARP_MODE_ACTIVE="http2"
                else
                    echo "[WARP] 连续失败，重启 usque..."
                fi
                stop_warp
                start_warp
                fails=0
            fi
        done
    ) &
    WARP_WATCHDOG_PID=$!
fi

# ================== 生成订阅 ==================
generate_sub() {
    local subfile="${FILE_PATH}/sub.txt"
    : > "$subfile"
    if [ "$PUBLISH_HY2" = "1" ]; then
        echo "hysteria2://${UUID}@${PUBLIC_IP}:${HY2_PORT}/?sni=${SNI_DOMAIN}&insecure=1#${DIRECT_NODE_NAME}" >> "$subfile"
        if [ -n "$WARP_PID" ]; then
            echo "hysteria2://${WARP_UUID}@${PUBLIC_IP}:${HY2_PORT}/?sni=${SNI_DOMAIN}&insecure=1#${WARP_NODE_NAME}" >> "$subfile"
        fi
    fi
    if [ "$PUBLISH_VLESS" = "1" ]; then
        echo "vless://${UUID}@${PUBLIC_IP}:${HY2_PORT}?encryption=none&security=reality&sni=${SNI_DOMAIN}&fp=chrome&pbk=${REALITY_PUBKEY}&sid=${REALITY_SHORT_ID}&type=tcp&flow=xtls-rprx-vision#${VLESS_NODE_NAME}" >> "$subfile"
        if [ -n "$WARP_PID" ]; then
            echo "vless://${WARP_UUID}@${PUBLIC_IP}:${HY2_PORT}?encryption=none&security=reality&sni=${SNI_DOMAIN}&fp=chrome&pbk=${REALITY_PUBKEY}&sid=${REALITY_SHORT_ID}&type=tcp&flow=xtls-rprx-vision#${VLESS_WARP_NODE_NAME}" >> "$subfile"
        fi
    fi
    if [ ! -s "$subfile" ]; then
        echo "# no protocol available (TCP=${TCP_OK} UDP=${UDP_OK} inbound-tcp=${INBOUND_TCP_OK} inbound-udp=${INBOUND_UDP_OK})" > "$subfile"
    fi

    {
        cat <<CLASHEOF
port: 7890
socks-port: 7891
allow-lan: true
mode: rule
log-level: info

proxies:
CLASHEOF
        # 无可用节点时 YAML 的 proxies 为空会解析成 null；显式写空列表保证可导入
        if [ "$PUBLISH_HY2" = "0" ] && [ "$PUBLISH_VLESS" = "0" ]; then
            echo "  []"
        fi
        if [ "$PUBLISH_HY2" = "1" ]; then
            printf '  - name: %s\n    type: hysteria2\n    server: %s\n    port: %s\n    password: %s\n    sni: %s\n    skip-cert-verify: true\n' \
                "$DIRECT_NODE_NAME" "$PUBLIC_IP" "$HY2_PORT" "$UUID" "$SNI_DOMAIN"
            [ -n "$WARP_PID" ] && printf '  - name: %s\n    type: hysteria2\n    server: %s\n    port: %s\n    password: %s\n    sni: %s\n    skip-cert-verify: true\n' \
                "$WARP_NODE_NAME" "$PUBLIC_IP" "$HY2_PORT" "$WARP_UUID" "$SNI_DOMAIN"
        fi
        if [ "$PUBLISH_VLESS" = "1" ]; then
            printf '  - name: %s\n    type: vless\n    server: %s\n    port: %s\n    uuid: %s\n    network: tcp\n    udp: true\n    tls: true\n    flow: xtls-rprx-vision\n    servername: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n' \
                "$VLESS_NODE_NAME" "$PUBLIC_IP" "$HY2_PORT" "$UUID" "$SNI_DOMAIN" "$REALITY_PUBKEY" "$REALITY_SHORT_ID"
            [ -n "$WARP_PID" ] && printf '  - name: %s\n    type: vless\n    server: %s\n    port: %s\n    uuid: %s\n    network: tcp\n    udp: true\n    tls: true\n    flow: xtls-rprx-vision\n    servername: %s\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: %s\n      short-id: %s\n' \
                "$VLESS_WARP_NODE_NAME" "$PUBLIC_IP" "$HY2_PORT" "$WARP_UUID" "$SNI_DOMAIN" "$REALITY_PUBKEY" "$REALITY_SHORT_ID"
        fi
        cat <<'CLASHEOF'

proxy-groups:
  - name: Proxy
    type: select
    proxies:
CLASHEOF
        [ "$PUBLISH_HY2" = "1" ] && echo "      - ${DIRECT_NODE_NAME}"
        [ "$PUBLISH_HY2" = "1" ] && [ -n "$WARP_PID" ] && echo "      - ${WARP_NODE_NAME}"
        [ "$PUBLISH_VLESS" = "1" ] && echo "      - ${VLESS_NODE_NAME}"
        [ "$PUBLISH_VLESS" = "1" ] && [ -n "$WARP_PID" ] && echo "      - ${VLESS_WARP_NODE_NAME}"
        cat <<'CLASHEOF'
      - DIRECT

rules:
  - MATCH,Proxy
CLASHEOF
    } > "${FILE_PATH}/clash.yaml"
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
    } else if (pathname === expected + '/clash' || pathname === expected + '/clash/') {
        res.writeHead(200, {'Content-Type': 'text/yaml; charset=utf-8'});
        try { res.end(fs.readFileSync('${FILE_PATH}/clash.yaml', 'utf8')); } catch(e) { res.end('error'); }
    } else { res.writeHead(404); res.end('404'); }
});

server.on('error', (e) => {
    if (e.code === 'EADDRINUSE') {
        console.log('端口 ' + port + ' 被占用 (TCP)? 请检查是否与 sing-box 冲突');
    } else {
        console.error(e);
    }
});

server.listen(port, '127.0.0.1', () => console.log('HTTP Sub running on 127.0.0.1:' + port));
JSEOF

# ================== 首字节分发器 ==================
# 外部 TCP 端口只由分发器监听：
#   TLS ClientHello (首字节 0x16) -> Reality 入站
#   其他 (明文 HTTP 订阅请求)     -> 订阅服务
# 两者都只监听 127.0.0.1 的内部端口
cat > "${FILE_PATH}/dispatcher.js" <<'DISPJSEOF'
const net = require('net');
const LISTEN = parseInt(process.env.DISPATCH_PORT, 10);
const SUB_PORT = parseInt(process.env.DISPATCH_SUB_PORT, 10);
const REALITY_PORT = parseInt(process.env.DISPATCH_REALITY_PORT || '0', 10);

const server = net.createServer((client) => {
    client.setTimeout(5000);
    client.once('timeout', () => client.destroy());
    client.once('error', () => {});
    client.once('data', (buf) => {
        client.setTimeout(0);
        client.removeAllListeners('timeout');
        const isTLS = buf[0] === 0x16;
        const target = isTLS ? REALITY_PORT : SUB_PORT;
        if (!target) { client.destroy(); return; }   // Reality 未启用：关闭 TLS 连接
        const upstream = net.connect(target, '127.0.0.1', () => {
            upstream.write(buf);
            client.pipe(upstream);
            upstream.pipe(client);
        });
        upstream.on('error', () => client.destroy());
        client.on('close', () => upstream.destroy());
        upstream.on('close', () => client.destroy());
    });
});

server.on('error', (e) => {
    if (e.code === 'EADDRINUSE') console.error('分发端口 ' + LISTEN + ' 被占用 (TCP)');
    else console.error(e);
    process.exit(1);
});

server.listen(LISTEN, '0.0.0.0', () => console.log('Dispatcher running on 0.0.0.0:' + LISTEN));
DISPJSEOF

# ================== 启动 HTTP 订阅服务 ==================
echo "[HTTP] 启动订阅服务 (内部 127.0.0.1:$SUB_LOCAL_PORT)..."

NODE_BIN=""
if command -v node >/dev/null 2>&1; then NODE_BIN=node; fi
PY_CMD=""
if [ -z "$NODE_BIN" ] && { command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; }; then
    PY_CMD=$(command -v python3 || command -v python)
fi

if [ -n "$NODE_BIN" ]; then
    PORT=$SUB_LOCAL_PORT $NODE_BIN "${FILE_PATH}/server.js" &
    HTTP_PID=$!
elif [ -n "$PY_CMD" ]; then
    echo "[HTTP] Node.js 缺失，检测到 Python，使用 Python 启动订阅服务..."
    cat > "${FILE_PATH}/server.py" <<PYEOF
import http.server
import socketserver
import os

PORT = int(os.environ.get('PORT', 8080))
SUB_PATH = '/${SUB_PATH}'
SUB_FILE = '${FILE_PATH}/sub.txt'
CLASH_FILE = '${FILE_PATH}/clash.yaml'

class MyHandler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        pathname = self.path.split('?', 1)[0]
        if pathname in (SUB_PATH, SUB_PATH + '/'):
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
        elif pathname in (SUB_PATH + '/clash', SUB_PATH + '/clash/'):
            self.send_response(200)
            self.send_header('Content-type', 'text/yaml; charset=utf-8')
            self.end_headers()
            try:
                if os.path.exists(CLASH_FILE):
                    with open(CLASH_FILE, 'rb') as f:
                        self.wfile.write(f.read())
                else:
                    self.wfile.write(b"Clash config not ready yet.")
            except Exception as e:
                self.wfile.write(f"Error reading clash config: {str(e)}".encode())
        else:
            self.send_response(404)
            self.end_headers()
            self.wfile.write(b'404 Not Found')

socketserver.TCPServer.allow_reuse_address = True
try:
    with socketserver.TCPServer(("127.0.0.1", PORT), MyHandler) as httpd:
        print(f"Python HTTP Server running on 127.0.0.1:{PORT}")
        httpd.serve_forever()
except Exception as e:
    print(f"Python HTTP Server failed: {e}")
PYEOF
    PORT=$SUB_LOCAL_PORT $PY_CMD "${FILE_PATH}/server.py" &
    HTTP_PID=$!
else
    echo "[错误] 既无 Node.js 也无 Python，无法启动订阅服务"
    HTTP_PID=0
fi

sleep 1
# 检查进程是否存活
if [ "$HTTP_PID" -ne 0 ] && kill -0 $HTTP_PID 2>/dev/null; then
  echo "[HTTP] 订阅服务已启动 (内部端口)"
else
  echo "[错误] HTTP 服务启动失败，请检查端口是否冲突"
fi

# ================== 启动分发器 (对外 TCP 端口) ==================
DISPATCHER_REALITY_PORT=0
[ "$REALITY_AVAILABLE" = "1" ] && DISPATCHER_REALITY_PORT="$REALITY_LOCAL_PORT"

echo "[分发] 启动首字节分发器 (0.0.0.0:$HY2_PORT -> 订阅:$SUB_LOCAL_PORT, Reality:${DISPATCHER_REALITY_PORT:-关闭})..."
if [ -n "$NODE_BIN" ]; then
    DISPATCH_PORT=$HY2_PORT DISPATCH_SUB_PORT=$SUB_LOCAL_PORT DISPATCH_REALITY_PORT=$DISPATCHER_REALITY_PORT \
        $NODE_BIN "${FILE_PATH}/dispatcher.js" &
    DISPATCHER_PID=$!
elif [ -n "$PY_CMD" ]; then
    cat > "${FILE_PATH}/dispatcher.py" <<'DISPEOF'
import os
import socket
import socketserver
import threading

LISTEN = int(os.environ['DISPATCH_PORT'])
SUB_PORT = int(os.environ['DISPATCH_SUB_PORT'])
REALITY_PORT = int(os.environ.get('DISPATCH_REALITY_PORT', '0'))


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            self.request.settimeout(5)
            head = self.request.recv(1)
            if not head:
                return
            self.request.settimeout(None)
            target = REALITY_PORT if head[0] == 0x16 else SUB_PORT
            if not target:
                return
            upstream = socket.create_connection(('127.0.0.1', target), 5)
            upstream.sendall(head)

            def pipe(a, b):
                try:
                    while True:
                        data = a.recv(65536)
                        if not data:
                            break
                        b.sendall(data)
                except Exception:
                    pass
                finally:
                    try:
                        b.shutdown(socket.SHUT_WR)
                    except Exception:
                        pass

            t = threading.Thread(target=pipe, args=(self.request, upstream), daemon=True)
            t.start()
            pipe(upstream, self.request)
            t.join(timeout=30)
            upstream.close()
        except Exception:
            pass
        finally:
            try:
                self.request.close()
            except Exception:
                pass


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == '__main__':
    with Server(('0.0.0.0', LISTEN), Handler) as srv:
        print('Dispatcher running on 0.0.0.0:%d' % LISTEN)
        srv.serve_forever()
DISPEOF
    DISPATCH_PORT=$HY2_PORT DISPATCH_SUB_PORT=$SUB_LOCAL_PORT DISPATCH_REALITY_PORT=$DISPATCHER_REALITY_PORT \
        $PY_CMD "${FILE_PATH}/dispatcher.py" &
    DISPATCHER_PID=$!
else
    echo "[错误] 无 Node.js/Python，无法启动分发器"
    DISPATCHER_PID=0
fi

sleep 1
if [ "$DISPATCHER_PID" -ne 0 ] && kill -0 "$DISPATCHER_PID" 2>/dev/null; then
    echo "[分发] 已启动 (对外端口 $HY2_PORT)"
else
    echo "[错误] 分发器启动失败"
fi

# ================== 生成 sing-box 配置 ==================
echo "[CONFIG] 生成配置..."

# 带宽字段：测速或手工配置有值时才写入 (空=不限速)
BW_JSON=""
if [ -n "$UP_MBPS" ] && [ -n "$DOWN_MBPS" ]; then
    BW_JSON="    \"up_mbps\": ${UP_MBPS},
    \"down_mbps\": ${DOWN_MBPS},"
fi

# masquerade：认证失败时反代目标站点，空则保持 404
MASQUERADE_JSON=""
[ -n "$MASQUERADE_URL" ] && MASQUERADE_JSON="\"masquerade\": \"${MASQUERADE_URL}\","

# ECH：仅在启用且有 key 时写入
ECH_JSON=""
[ "$ECH_ENABLED" = "1" ] && ECH_JSON="\"ech\": {\"enabled\": true, \"key_path\": \"${ECH_KEY_FILE}\"},"

# 用户列表：直连节点始终存在；WARP 节点可用时追加独立密码
HY2_USERS="{\"name\": \"direct\", \"password\": \"${UUID}\"}"
if [ -n "$WARP_PID" ]; then
    HY2_USERS="${HY2_USERS}, {\"name\": \"warp\", \"password\": \"${WARP_UUID}\"}"
fi

# 出口与路由：warp 用户走本地 SOCKS (usque)，其余直连
OUTBOUNDS_JSON='{"type": "direct", "tag": "direct"}'
ROUTE_JSON=""
if [ -n "$WARP_PID" ]; then
    OUTBOUNDS_JSON='{"type": "direct", "tag": "direct"},
        {"type": "socks", "tag": "warp-out", "server": "127.0.0.1", "server_port": '"${WARP_SOCKS_PORT}"', "version": "5"}'
    ROUTE_JSON='"route": {
        "rules": [
            {"auth_user": ["warp"], "outbound": "warp-out"}
        ],
        "final": "direct"
    },'
fi

# 入站列表：按协议探测结果生成（入站不可达时由自检只影响订阅输出）
INBOUNDS_JSON=""
if [ "$UDP_OK" = "1" ]; then
    INBOUNDS_JSON="{
            \"type\": \"hysteria2\",
            \"tag\": \"hy2-in\",
            \"listen\": \"::\",
            \"listen_port\": ${HY2_PORT},
${BW_JSON}
            \"users\": [${HY2_USERS}],
            ${MASQUERADE_JSON}
            \"tls\": {
                \"enabled\": true,
                \"alpn\": [\"h3\"],
                ${ECH_JSON}
                \"certificate_path\": \"${CERT_FILE}\",
                \"key_path\": \"${KEY_FILE}\"
            }
        }"
fi

if [ "$REALITY_AVAILABLE" = "1" ]; then
    # WARP 可用时追加上同名 warp 用户，复用 hy2 的那条 auth_user 路由
    VLESS_USERS="{\"uuid\": \"${UUID}\", \"flow\": \"xtls-rprx-vision\"}"
    if [ -n "$WARP_PID" ]; then
        VLESS_USERS="${VLESS_USERS}, {\"name\": \"warp\", \"uuid\": \"${WARP_UUID}\", \"flow\": \"xtls-rprx-vision\"}"
    fi
    REALITY_INBOUND="{
            \"type\": \"vless\",
            \"tag\": \"vless-reality-in\",
            \"listen\": \"127.0.0.1\",
            \"listen_port\": ${REALITY_LOCAL_PORT},
            \"users\": [${VLESS_USERS}],
            \"tls\": {
                \"enabled\": true,
                \"server_name\": \"${SNI_DOMAIN}\",
                \"alpn\": [\"h2\", \"http/1.1\"],
                \"reality\": {
                    \"enabled\": true,
                    \"handshake\": {\"server\": \"${SNI_DOMAIN}\", \"server_port\": 443},
                    \"private_key\": \"${REALITY_PRIVKEY}\",
                    \"short_id\": [\"${REALITY_SHORT_ID}\"],
                    \"max_time_difference\": \"1m\"
                }
            }
        }"
    if [ -n "$INBOUNDS_JSON" ]; then
        INBOUNDS_JSON="${INBOUNDS_JSON},
        ${REALITY_INBOUND}"
    else
        INBOUNDS_JSON="$REALITY_INBOUND"
    fi
else
    echo "[Reality] 跳过"
fi

cat > "${FILE_PATH}/config.json" <<CFGEOF
{
    "log": {"level": "warn"},
    "inbounds": [${INBOUNDS_JSON}],
    ${ROUTE_JSON}
    "outbounds": [${OUTBOUNDS_JSON}]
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

# ================== 入站可达性自检 ==================
# 基线经公网地址取订阅失败时无法判断是「平台不回环」还是「TCP 未映射」，
# 此时不裁剪节点、只打日志；基线可达才根据单协议自检结果隐藏不可用节点
INBOUND_TCP_OK=1
INBOUND_UDP_OK=1
INBOUND_PROBED=0   # 1=实际执行过自检（用于状态行区分「可达」与「未检测」）
INBOUND_PROBE_IP="$INBOUND_PROBE_IP_CFG"
if [ "$PROBE_INBOUND" = "0" ]; then
    INBOUND_TCP_OK=0
    INBOUND_UDP_OK=0
elif [ "$TCP_OK" = "1" ] || [ "$UDP_OK" = "1" ]; then
    if [ -n "$INBOUND_PROBE_IP" ]; then
        echo "[自检] 使用指定自检地址: $INBOUND_PROBE_IP"
    # 本机拥有公网 IP（VPS/FlareApp）→ 公网地址即自检目标；否则先验证能否回环
    elif local_has_ip "$PUBLIC_IP" || inbound_base_ok; then
        INBOUND_PROBE_IP="$PUBLIC_IP"
    fi
    if [ -z "$INBOUND_PROBE_IP" ]; then
        # 平台不回环（katabump 这类 NAT PaaS）时无法实测。按证据强弱分别处理：
        # 客户端能取到订阅本身就证明 TCP 入站映射存在，故 TCP 继续发布；
        # UDP 没有任何外部证据，按未映射处理，避免输出连不上的 hy2 节点。
        INBOUND_TCP_OK=1
        INBOUND_UDP_OK=0
        echo "[自检] 公网地址无法回环，无法实测入站链路"
        echo "[自检] TCP 继续发布 (订阅可达即证明 TCP 端口已映射)；UDP 按未映射处理，不发布 Hysteria2"
        echo "[自检] 如需强制发布 hy2，设 PROBE_INBOUND=1"
    else
        # 自检函数在后台子 shell 运行：导出它们依赖的变量与函数
        export -f probe_inbound_tcp probe_inbound_udp is_port_busy find_available_port
        export INBOUND_PROBE_IP SB_FILE FILE_PATH UUID SNI_DOMAIN REALITY_PUBKEY REALITY_SHORT_ID \
               HY2_PORT SUB_PATH
        echo "[自检] 经 ${INBOUND_PROBE_IP}:${HY2_PORT} 验证入站链路..."
        # 自检客户端各用独立高位端口，避开订阅/Reality/WARP 的监听
        (
            r=0
            if [ "$TCP_OK" = "1" ] && [ "$REALITY_AVAILABLE" = "1" ]; then
                PROBE_SOCKS_PORT=$(find_available_port 19080 2>/dev/null) || PROBE_SOCKS_PORT=19080
                probe_inbound_tcp && r=1
            fi
            echo "$r" > "${FILE_PATH}/.probe-inbound-tcp"
        ) &
        pid_tcp=$!
        (
            r=0
            if [ "$UDP_OK" = "1" ]; then
                PROBE_SOCKS_PORT=$(find_available_port 19180 2>/dev/null) || PROBE_SOCKS_PORT=19180
                probe_inbound_udp && r=1
            fi
            echo "$r" > "${FILE_PATH}/.probe-inbound-udp"
        ) &
        pid_udp=$!
        wait "$pid_tcp" 2>/dev/null || true
        wait "$pid_udp" 2>/dev/null || true
        INBOUND_PROBED=1
        INBOUND_TCP_OK=$(cat "${FILE_PATH}/.probe-inbound-tcp" 2>/dev/null || echo 1)
        INBOUND_UDP_OK=$(cat "${FILE_PATH}/.probe-inbound-udp" 2>/dev/null || echo 1)
        rm -f "${FILE_PATH}/.probe-inbound-tcp" "${FILE_PATH}/.probe-inbound-udp" \
              "${FILE_PATH}/probe-tcp.json" "${FILE_PATH}/probe-udp.json"
        [ "$UDP_OK" = "1" ] && [ "$INBOUND_UDP_OK" != "1" ] && \
            echo "[自检] 入站 UDP 不可达：不发布 Hysteria2 节点 (平台未映射入站 UDP)"
        [ "$TCP_OK" = "1" ] && [ "$INBOUND_TCP_OK" != "1" ] && \
            echo "[自检] 入站 TCP 不可达：不发布 VLESS Reality 节点"
    fi
fi

# 自检为 1 时 PROBE_INBOUND=1 表示强制发布：不必再区分，统一收敛为「发布标志」
PUBLISH_HY2=0
[ "$PROBE_INBOUND" != "0" ] && [ "$UDP_OK" = "1" ] && [ "$INBOUND_UDP_OK" = "1" ] && PUBLISH_HY2=1
PUBLISH_VLESS=0
[ "$PROBE_INBOUND" != "0" ] && [ "$REALITY_AVAILABLE" = "1" ] && [ "$INBOUND_TCP_OK" = "1" ] && PUBLISH_VLESS=1
if [ "$PROBE_INBOUND" = "1" ]; then
    # 强制发布：即使自检失败也输出节点（复用作排障手段）
    [ "$UDP_OK" = "1" ] && PUBLISH_HY2=1
    [ "$REALITY_AVAILABLE" = "1" ] && PUBLISH_VLESS=1
    echo "[自检] 强制发布全部节点 (PROBE_INBOUND=1)"
fi

# 入站全部被隐藏时 WARP 没有意义（没有节点能用到它）；已知协议不可用时直接退出
if [ "$PUBLISH_HY2" = "0" ] && [ "$PUBLISH_VLESS" = "0" ]; then
    if [ "$WARP_LAUNCHED" = "1" ]; then
        echo "[WARP] 入站不可达，停止 WARP 出口"
        : > "${FILE_PATH}/warp-disabled"
        stop_warp
    fi
    echo "[自检] 没有可发布的代理节点，订阅只保留说明文本"
fi

# ================== 生成订阅 ==================
generate_sub
SUB_URL="http://${PUBLIC_IP}:${HY2_PORT}/${SUB_PATH}"
CLASH_URL="${SUB_URL}/clash"

# ================== 输出结果 ==================
echo ""
echo "================= 运行状态 ======================"
echo "原始订阅地址    : $SUB_URL"
echo "Clash订阅地址   : $CLASH_URL"
echo "Http订阅端口    : $HY2_PORT (TCP)"
echo "UDP服务端口     : $HY2_PORT (UDP) [协议: HY2]"
echo "订阅路径来源    : $( [ -f "$SUB_PATH_FILE" ] && echo "随机 (保存于 .subpath)" || echo "SUB_PATH 环境变量" )"
echo "协议探测        : TCP $( [ "$TCP_OK" = "1" ] && echo 可用 || echo 不可用 ) / UDP $( [ "$UDP_OK" = "1" ] && echo 可用 || echo 不可用 )"
if [ "$INBOUND_PROBED" = "1" ]; then
    echo "入站自检        : TCP $( [ "$INBOUND_TCP_OK" = "1" ] && echo 可达 || echo 不可达 ) / UDP $( [ "$INBOUND_UDP_OK" = "1" ] && echo 可达 || echo 不可达 )"
else
    case "$PROBE_INBOUND" in
        0) echo "入站自检        : 已禁用 (PROBE_INBOUND=0)" ;;
        1) echo "入站自检        : 已跳过 (PROBE_INBOUND=1，强制发布)" ;;
        *) echo "入站自检        : 未执行 (公网地址无法回环，TCP 按已映射、UDP 按未映射处理)" ;;
    esac
fi
echo "WARP 出口       : $( [ -n "$WARP_PID" ] && echo "已启用 (模式: ${WARP_MODE_ACTIVE}, 127.0.0.1:${WARP_SOCKS_PORT})" || echo "未启用" )"
echo "VLESS Reality   : $( [ "$PUBLISH_VLESS" = "1" ] && echo "已启用 (sni=${SNI_DOMAIN})" || echo "未启用" )"
echo ""
echo "--- 节点详情 ---"
echo "UUID            : $UUID"
echo "==================================================="
echo ""

# ================== 保持运行 ==================
wait $SB_PID
