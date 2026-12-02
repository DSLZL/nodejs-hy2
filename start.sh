#!/bin/bash
set -e

# 退出时清理子进程，避免留下孤儿进程
cleanup() {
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

# ================== WARP 出口 (usque l4-socks / socks --http2) ==================
WARP_PID=""
WARP_MODE_ACTIVE=""   # 当前 usque 子命令: l4-socks 或 http2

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

    # WARP_MODE: auto 先试 l4-socks (QUIC/UDP)，UDP 被封锁的 PaaS 由健康检查降级到 http2
    case "$WARP_MODE" in
        l4-socks) WARP_MODE_ACTIVE="l4-socks" ;;
        http2)    WARP_MODE_ACTIVE="http2" ;;
        *)
            if [ -z "$WARP_MODE_ACTIVE" ]; then WARP_MODE_ACTIVE="l4-socks"; fi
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

# ================== 切换到脚本目录 ==================
# 自更新用：记录启动前的 ECHO 参数，更新后原样重入
START_ARGS="$*"
cd "$(dirname "$0")"
export FILE_PATH="${PWD}/.npm"
SUB_PATH_FILE="${PWD}/.subpath"

mkdir -p "$FILE_PATH"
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
echo "[网络] 获取公网 IP..."
PUBLIC_IP=$(curl -s --max-time 5 ipv4.ip.sb || curl -s --max-time 5 api.ipify.org || echo "")
[ -z "$PUBLIC_IP" ] && echo "[错误] 无法获取公网 IP" && exit 1
echo "[网络] 公网 IP: $PUBLIC_IP"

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
start_warp

# 健康检查：usque 会偶发卡死，连续失败 WARP_HEALTH_FAILURES 次后自动重启
if [ -n "$WARP_PID" ]; then
    MAIN_PID=$$
    (
        fails=0
        while kill -0 "$MAIN_PID" 2>/dev/null; do
            sleep "$WARP_HEALTH_INTERVAL"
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
    echo "hysteria2://${UUID}@${PUBLIC_IP}:${HY2_PORT}/?sni=${SNI_DOMAIN}&insecure=1#${DIRECT_NODE_NAME}" > "${FILE_PATH}/sub.txt"
    if [ -n "$WARP_PID" ]; then
        echo "hysteria2://${WARP_UUID}@${PUBLIC_IP}:${HY2_PORT}/?sni=${SNI_DOMAIN}&insecure=1#${WARP_NODE_NAME}" >> "${FILE_PATH}/sub.txt"
    fi
    cat > "${FILE_PATH}/clash.yaml" <<CLASHEOF
port: 7890
socks-port: 7891
allow-lan: true
mode: rule
log-level: info

proxies:
  - name: ${DIRECT_NODE_NAME}
    type: hysteria2
    server: ${PUBLIC_IP}
    port: ${HY2_PORT}
    password: ${UUID}
    sni: ${SNI_DOMAIN}
    skip-cert-verify: true
$( [ -n "$WARP_PID" ] && printf '  - name: %s\n    type: hysteria2\n    server: %s\n    port: %s\n    password: %s\n    sni: %s\n    skip-cert-verify: true\n' "$WARP_NODE_NAME" "$PUBLIC_IP" "$HY2_PORT" "$WARP_UUID" "$SNI_DOMAIN" )

proxy-groups:
  - name: Proxy
    type: select
    proxies:
      - ${DIRECT_NODE_NAME}
$( [ -n "$WARP_PID" ] && echo "      - ${WARP_NODE_NAME}" )
      - DIRECT

rules:
  - MATCH,Proxy
CLASHEOF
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

cat > "${FILE_PATH}/config.json" <<CFGEOF
{
    "log": {"level": "warn"},
    "inbounds": [
        {
            "type": "hysteria2",
            "tag": "hy2-in",
            "listen": "::",
            "listen_port": ${HY2_PORT},
${BW_JSON}
            "users": [${HY2_USERS}],
            ${MASQUERADE_JSON}
            "tls": {
                "enabled": true,
                "alpn": ["h3"],
                ${ECH_JSON}
                "certificate_path": "${CERT_FILE}",
                "key_path": "${KEY_FILE}"
            }
        }
    ],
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
echo "WARP 出口       : $( [ -n "$WARP_PID" ] && echo "已启用 (模式: ${WARP_MODE_ACTIVE}, 127.0.0.1:${WARP_SOCKS_PORT})" || echo "未启用" )"
echo ""
echo "--- 节点详情 ---"
echo "UUID            : $UUID"
echo "==================================================="
echo ""

# ================== 保持运行 ==================
wait $SB_PID
