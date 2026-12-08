#!/usr/bin/env bash
# Xray-core 单机部署和家宽中转
# 上游 CatEacc/vps-xray-runbook，基线 3acae885bb9ee85a69f413b9b0c1d42e8e24b4a9
# https://github.com/CatEacc/vps-xray-runbook/blob/3acae885bb9ee85a69f413b9b0c1d42e8e24b4a9/pure.sh
#
# MIT License
#
# Copyright (c) 2026 CatEacc
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
MODE="${1:-${MODE:-}}"
AUTO_YES="${AUTO_YES:-0}"
if [[ "$MODE" == --help || "$MODE" == -h ]]; then
    printf '%s\n' '用法：sudo bash pure.sh [1|2|3|4|5|6|uninstall|edit-relay]' \
        '3 部署家宽 Hysteria2 落地，1 和 2 支持粘贴 Hysteria2 出站链接。' \
        '8 或 edit-relay 编辑已部署的 Hysteria2 中转。' \
        'uninstall 卸载本脚本安装的完整实例。'
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "[错误] 请使用 root 权限运行本脚本 (sudo bash pure.sh)"
    exit 1
fi

readonly XRAY_VERSION="v26.11.9"
readonly XRAY_DIR="/usr/local/lib/substore-xray"
readonly XRAY_PARENT="${XRAY_DIR%/*}"
readonly XRAY_SERVICE="substore-xray"
readonly MANAGED_MARKER='# Managed by 610841887/substore-override/server/pure.sh'
XRAY_BIN="$XRAY_DIR/xray"
XRAY_CFG="$XRAY_DIR/config.json"
SCRIPT_TMPDIR=$(mktemp -d /tmp/substore-xray.XXXXXX)
RESULT_FILE="$SCRIPT_TMPDIR/result.txt"
trap 'rm -rf -- "$SCRIPT_TMPDIR"' EXIT

ESC=$'\033'
R="${ESC}[0m"
B="${ESC}[1m"
DIM="${ESC}[2m"
WHITE="${ESC}[1;37m"
GREEN="${ESC}[1;32m"
CYAN="${ESC}[1;36m"
SKY="${ESC}[38;5;117m"
YELLOW="${ESC}[1;33m"
ORANGE="${ESC}[38;5;208m"
PINK="${ESC}[38;5;205m"

print_cateacc_logo() {
    awk -v stops="0,245,212;0,187,249;155,93,229;241,91,181;255,94,91;255,159,28" -v esc="$ESC" -v rs="$R" -v bd="$B" '
    BEGIN {
        n = split(stops, arr, ";")
        for (i = 1; i <= n; i++) {
            split(arr[i], rgb, ",")
            sr[i] = rgb[1]; sg[i] = rgb[2]; sb[i] = rgb[3]
        }
    }
    {
        line = $0
        len = length(line)
        printf "  %s", bd
        for (j = 1; j <= len; j++) {
            ch = substr(line, j, 1)
            if (ch == " ") { printf " "; continue }
            t = (j - 1) / 41.0
            if (t > 1) t = 1
            pos = t * (n - 1) + 1
            idx = int(pos)
            if (idx >= n) idx = n - 1
            f = pos - idx
            r = int(sr[idx] + (sr[idx+1] - sr[idx]) * f + 0.5)
            g = int(sg[idx] + (sg[idx+1] - sg[idx]) * f + 0.5)
            b = int(sb[idx] + (sb[idx+1] - sb[idx]) * f + 0.5)
            printf "%s[38;2;%d;%d;%dm%s", esc, r, g, b, ch
        }
        printf "%s\n", rs
    }
    ' <<'BANNER'
   ______      __  ______               
  / ____/___ _/ /_/ ____/___ ___________
 / /   / __ `/ __/ __/ / __ `/ ___/ ___/
/ /___/ /_/ / /_/ /___/ /_/ / /__/ /__  
\____/\__,_/\__/_____/\__,_/\___/\___/  
BANNER
}

IS_SYSTEMD=0
[ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && IS_SYSTEMD=1

svc_is_active() {
    if [ "$IS_SYSTEMD" = "1" ]; then
        systemctl is-active --quiet "$1" 2>/dev/null
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service "$1" status >/dev/null 2>&1
    else
        return 1
    fi
}

svc_enable_now() {
    if [ "$IS_SYSTEMD" = "1" ]; then
        systemctl enable --now "$1"
    elif command -v rc-update >/dev/null 2>&1; then
        rc-update add "$1" default
        rc-service "$1" start
    fi
}

svc_restart() {
    if [ "$IS_SYSTEMD" = "1" ]; then
        systemctl restart "$1"
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service "$1" restart
    fi
}

svc_disable_now() {
    if [ "$IS_SYSTEMD" = "1" ]; then
        systemctl disable --now "$1"
    elif command -v rc-service >/dev/null 2>&1; then
        if svc_is_active "$1"; then rc-service "$1" stop || return; fi
        if rc-update show default | grep -Fq "$1"; then rc-update del "$1" default; fi
    fi
}

svc_badge() {
    if svc_is_active "$1"; then
        printf "${GREEN}● 运行中${R}"
    elif { [ "$IS_SYSTEMD" = "1" ] && systemctl list-unit-files "${1}.service" 2>/dev/null | grep -q "^${1}\.service"; } || [ -x "/etc/init.d/${1}" ]; then
        printf "${YELLOW}● 已停止${R}"
    else
        printf "${DIM}○ 未安装${R}"
    fi
}

check_exit_input() {
    local v
    v=$(printf "%s" "${1:-}" | tr -d '\r\n[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$v" in
        0|q|quit|exit)
            printf "  ${DIM}已退出脚本。${R}\n"
            exit 0
            ;;
    esac
}

validate_port() {
    check_exit_input "$1"
    local p="$1" def="$2"
    if [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; then
        echo "$p"
    else
        printf "  ${ORANGE}-> [提示] 端口 '%s' 非法，已自动使用默认端口 %s${R}\n" "$p" "$def" >&2
        echo "$def"
    fi
}

clean_domain() {
    printf "%s" "$1" | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]'
}

die() {
    printf '[错误] %s\n' "$*" >&2
    exit 1
}

service_path() {
    if [[ "$IS_SYSTEMD" == 1 ]]; then
        XRAY_UNIT="/etc/systemd/system/$XRAY_SERVICE.service"
    elif command -v rc-service >/dev/null && command -v rc-update >/dev/null; then
        XRAY_UNIT="/etc/init.d/$XRAY_SERVICE"
    else
        die '需要 systemd 或 OpenRC。'
    fi
}

lock_installation() {
    command -v flock >/dev/null || die '需要提供 flock 的系统工具包。'
    exec 9< "$XRAY_PARENT"
    flock -n 9 || die '该实例正在安装或卸载。'
}

check_managed_paths() {
    if [[ -e "$XRAY_DIR" || -L "$XRAY_DIR" ]]; then
        [[ -d "$XRAY_DIR" && ! -L "$XRAY_DIR" ]] &&
            grep -Fxq "$MANAGED_MARKER" "$XRAY_DIR/.managed" ||
            die "请检查已有目录 ${XRAY_DIR}，它缺少本脚本的安装标记。"
    fi
    if [[ -e "$XRAY_UNIT" || -L "$XRAY_UNIT" ]]; then
        [[ -f "$XRAY_UNIT" && ! -L "$XRAY_UNIT" ]] &&
            grep -Fxq "$MANAGED_MARKER" "$XRAY_UNIT" ||
            die "请检查已有服务文件 ${XRAY_UNIT}，它缺少本脚本的安装标记。"
    fi
}

uninstall_all() {
    local answer
    service_path
    if [[ -d "$XRAY_PARENT" ]]; then lock_installation; fi
    if [[ ! -e "$XRAY_DIR" && ! -L "$XRAY_DIR" && ! -e "$XRAY_UNIT" && ! -L "$XRAY_UNIT" ]]; then
        echo '本脚本的实例已卸载。'
        return
    fi
    check_managed_paths
    if [[ "$AUTO_YES" != 1 ]]; then
        read -rp "将删除 $XRAY_SERVICE 的全部节点、凭据和配置，确定卸载 [y/N]？" answer
        [[ "$answer" =~ ^[Yy]$ ]] || return 0
    fi
    if [[ -f "$XRAY_UNIT" ]]; then
        svc_disable_now "$XRAY_SERVICE" 9>&-
        rm -- "$XRAY_UNIT"
        if [[ "$IS_SYSTEMD" == 1 ]]; then systemctl daemon-reload; fi
    elif svc_is_active "$XRAY_SERVICE"; then
        die "请先停止仍在运行的 ${XRAY_SERVICE}。"
    fi
    rm -rf -- "$XRAY_DIR"
    echo '本脚本的 Xray 服务和全部运行数据已卸载。'
}

if [[ "$MODE" == uninstall || "$MODE" == 7 ]]; then
    uninstall_all
    exit 0
fi

write_service_unit() {
    if [[ "$IS_SYSTEMD" == 1 ]]; then
        cat <<EOF
$MANAGED_MARKER
[Unit]
Description=Xray-core (substore-override)
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=exec
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Environment=XRAY_LOCATION_ASSET=$XRAY_DIR/assets
LoadCredential=config.json:$XRAY_DIR/config.json
ExecStart=$XRAY_BIN run -config %d/config.json
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF
    else
        cat <<EOF
#!/sbin/openrc-run
$MANAGED_MARKER
description="Xray-core (substore-override)"
command="$XRAY_BIN"
command_args="run -config $XRAY_CFG"
command_background=true
pidfile="/run/$XRAY_SERVICE.pid"

depend() { need net; }
start_pre() { export XRAY_LOCATION_ASSET="$XRAY_DIR/assets"; }
EOF
    fi
}

cleanup_installation() {
    local status=$?
    if [[ "$status" != 0 && "$INSTALL_COMMITTED" == 0 ]]; then
        if [[ "$UNIT_CREATED" == 1 ]]; then
            if ! svc_disable_now "$XRAY_SERVICE" 9>&-; then
                printf '无法停止 %s，安装现场保存在 %s。\n' "$XRAY_SERVICE" "$INSTALL_STAGE" >&2
                rm -rf -- "$SCRIPT_TMPDIR"
                return
            fi
            rm -f -- "$XRAY_UNIT"
            if [[ "$IS_SYSTEMD" == 1 ]]; then systemctl daemon-reload || true; fi
        elif [[ "$STATE_REPLACED" == 1 && "$IS_SYSTEMD" == 1 ]]; then
            systemctl stop "$XRAY_SERVICE" 9>&- || {
                printf '无法停止 %s，备份保存在 %s。\n' "$XRAY_SERVICE" "$INSTALL_STAGE" >&2
                rm -rf -- "$SCRIPT_TMPDIR"
                return
            }
        fi
        if [[ "$STATE_REPLACED" == 1 ]]; then rm -rf -- "$XRAY_DIR"; fi
        if [[ -d "$INSTALL_STAGE/previous" ]]; then
            mv -- "$INSTALL_STAGE/previous" "$XRAY_DIR"
            if [[ "$WAS_ACTIVE" == 1 ]]; then svc_restart "$XRAY_SERVICE" 9>&- || true; fi
        fi
    fi
    if [[ -n "$UNIT_STAGE" ]]; then rm -f -- "$UNIT_STAGE"; fi
    rm -rf -- "$INSTALL_STAGE" "$SCRIPT_TMPDIR"
}

prepare_installation() {
    local url asset expected version load_state
    service_path
    if [[ "$IS_SYSTEMD" == 1 ]]; then
        version=$(systemctl --version)
        [[ "$version" =~ ^systemd[[:space:]]+([0-9]+) ]] &&
            (( BASH_REMATCH[1] >= 247 )) || die '需要 systemd 247 或更新版本。'
    fi
    mkdir -p -- "$XRAY_PARENT"
    lock_installation
    check_managed_paths
    if [[ "$IS_SYSTEMD" == 1 && ! -f "$XRAY_UNIT" ]]; then
        load_state=$(systemctl show -p LoadState --value "$XRAY_SERVICE" || true)
        [[ "$load_state" == not-found ]] || die "无法确认服务名 $XRAY_SERVICE 可用。"
    fi
    INSTALL_STAGE=$(mktemp -d "$XRAY_PARENT/.substore-xray.XXXXXXXX")
    NEXT_DIR="$INSTALL_STAGE/new"
    UNIT_STAGE= WAS_ACTIVE=0 UNIT_CREATED=0 STATE_REPLACED=0 INSTALL_COMMITTED=0
    trap cleanup_installation EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -m 0755 "$NEXT_DIR"
    if [[ -d "$XRAY_DIR" ]]; then cp -a "$XRAY_DIR/." "$NEXT_DIR/"; fi
    printf '%s\n' "$MANAGED_MARKER" > "$NEXT_DIR/.managed"
    if [[ -x "$NEXT_DIR/xray" && "$(cat "$NEXT_DIR/.version" 2>/dev/null || true)" == "$XRAY_VERSION" ]]; then return; fi
    case "$ARCH_INFO" in
        x86_64|amd64) asset=Xray-linux-64.zip; expected=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82 ;;
        aarch64|arm64) asset=Xray-linux-arm64-v8a.zip; expected=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be ;;
        *) die "暂不支持架构 ${ARCH_INFO}。" ;;
    esac
    url="https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$asset"
    echo "[1/3] 下载 Xray $XRAY_VERSION 并校验 SHA-256。"
    curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 15 --max-time 180 -o "$SCRIPT_TMPDIR/xray.zip" "$url"
    printf '%s  %s\n' "$expected" "$SCRIPT_TMPDIR/xray.zip" | sha256sum -c -
    python3 -m zipfile -e "$SCRIPT_TMPDIR/xray.zip" "$SCRIPT_TMPDIR/release"
    mkdir -p "$NEXT_DIR/assets"
    install -m 0755 "$SCRIPT_TMPDIR/release/xray" "$NEXT_DIR/xray"
    install -m 0644 "$SCRIPT_TMPDIR/release/geoip.dat" "$SCRIPT_TMPDIR/release/geosite.dat" "$NEXT_DIR/assets/"
    printf '%s\n' "$XRAY_VERSION" > "$NEXT_DIR/.version"
}

activate_installation() {
    echo "[3/3] 启动 ${XRAY_SERVICE}。"
    if svc_is_active "$XRAY_SERVICE"; then WAS_ACTIVE=1; fi
    if [[ ! -f "$XRAY_UNIT" ]]; then
        UNIT_STAGE=$(mktemp "${XRAY_UNIT%/*}/.substore-xray.XXXXXXXX")
        write_service_unit > "$UNIT_STAGE"
        if [[ "$IS_SYSTEMD" == 1 ]]; then chmod 0644 "$UNIT_STAGE"; else chmod 0755 "$UNIT_STAGE"; fi
    fi
    if [[ -d "$XRAY_DIR" ]]; then mv -- "$XRAY_DIR" "$INSTALL_STAGE/previous"; fi
    mv -- "$NEXT_DIR" "$XRAY_DIR"
    STATE_REPLACED=1
    if [[ -n "$UNIT_STAGE" ]]; then
        ln -- "$UNIT_STAGE" "$XRAY_UNIT"
        UNIT_CREATED=1
        if [[ "$IS_SYSTEMD" == 1 ]]; then systemctl daemon-reload; fi
    fi
    if [[ "$WAS_ACTIVE" == 1 ]]; then
        svc_restart "$XRAY_SERVICE" 9>&-
    else
        svc_enable_now "$XRAY_SERVICE" 9>&-
    fi
    sleep 1
    svc_is_active "$XRAY_SERVICE" || die "启动失败，请查看 $XRAY_SERVICE 的日志。"
    INSTALL_COMMITTED=1
}

OS_INFO=$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || echo "Linux")
KERNEL_INFO=$(uname -r | cut -d- -f1)
ARCH_INFO=$(uname -m)
MEM_SHOW=$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/ {print $2}' || true)
MEM_SHOW="${MEM_SHOW:-0}"
BBR_STAT=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
MPTCP_STAT=$(sysctl -n net.mptcp.enabled 2>/dev/null || echo "n/a")
SERVER_IP=$(curl -4fsSm 4 https://api.ipify.org 2>/dev/null || curl -4fsSm 4 https://ifconfig.me/ip 2>/dev/null || curl -6fsSm 4 https://api64.ipify.org 2>/dev/null || echo "YOUR_SERVER_IP")
SERVER_IP=$(printf "%s" "$SERVER_IP" | tr -d '[:space:]')
[[ "$SERVER_IP" =~ ^[0-9a-fA-F.:]+$ ]] || SERVER_IP="YOUR_SERVER_IP"

SNI_QUERY_ARG="${2:-}"
if [ -z "$MODE" ]; then
    clear 2>/dev/null || true
    printf '\n'
    print_cateacc_logo
    printf '\n'
    printf "  ${CYAN}substore-override${R} ${DIM}· Xray-core 家宽中转，基于 CatEacc pure.sh${R}\n"
    printf "  ${ESC}[38;2;241;91;181m──────────────────────────────────────────────────────────────────${R}\n"
    printf "  ${SKY}OS:${R}       ${GREEN}${OS_INFO} (${ARCH_INFO})${R}\n"
    printf "  ${SKY}Kernel:${R}   ${GREEN}${KERNEL_INFO}${R}  ${DIM}|${R}  ${SKY}BBR:${R} ${GREEN}${BBR_STAT}${R}  ${DIM}|${R}  ${SKY}MPTCP:${R} ${GREEN}${MPTCP_STAT}${R}\n"
    printf "  ${SKY}Memory:${R}   ${GREEN}${MEM_SHOW} MB${R}  ${DIM}|${R}  ${SKY}IP:${R} ${CYAN}${SERVER_IP}${R}\n"
    printf "  ${SKY}Service:${R}  %s %s  ${DIM}|${R}  ${PINK}Xray ${XRAY_VERSION}${R}\n" "$XRAY_SERVICE" "$(svc_badge "$XRAY_SERVICE")"
    printf "  ${SKY}Config:${R}   ${DIM}${XRAY_CFG}${R}\n"
    printf "  ${SKY}GitHub:${R}   ${CYAN}https://github.com/610841887/substore-override${R}\n"
    printf "  ${ESC}[38;2;241;91;181m──────────────────────────────────────────────────────────────────${R}\n\n"
    printf "  ${WHITE}请选择部署方案（纯官方 Xray-core，无面板）：${R}\n"
    printf "  ${GREEN}[1]${R} ${WHITE}VLESS / SS-2022 部署${R} ${CYAN}· 可粘贴 Hysteria2 链接中转${R}\n"
    printf "      ${DIM}100%% 原生手搓 JSON，回车默认 443，支持 9 大地区非 CF SNI 自动测速复检${R}\n"
    printf "  ${GREEN}[2]${R} ${WHITE}Cloudflare CDN 优选${R} ${YELLOW}· VLESS + XHTTP + TLS${R}\n"
    printf "      ${DIM}隐藏源站真实 IP、晚高峰兜底，回车默认 2053 可自选回源端口${R}\n"
    printf "  ${GREEN}[3]${R} ${WHITE}部署 Hysteria2 家宽落地${R} ${CYAN}· 生成落地链接${R}\n"
    printf "  ${GREEN}[4]${R} ${WHITE}一键导出所有节点链接 & 二维码${R} ${CYAN}· 只读${R}\n"
    printf "  ${GREEN}[5]${R} ${WHITE}本机家宽 / 商宽 / 机房 IP 与环境快检${R} ${SKY}· 只读 · 不测流媒体${R}\n"
    printf "  ${GREEN}[6]${R} ${WHITE}REALITY 优选 SNI 测速与域名四重体检${R}\n"
    printf "  ${GREEN}[7]${R} ${WHITE}完整卸载本脚本安装的实例${R}\n"
    printf "  ${GREEN}[8]${R} ${WHITE}编辑已有 Hysteria2 中转${R} ${CYAN}· 粘贴新落地链接${R}\n\n"
    read -rp "$(printf "${YELLOW}  请输入方案编号 [1-8] (回车默认 1，输入 0/q/exit 退出): ${R}")" MODE || exit 1
    check_exit_input "$MODE"
    MODE="${MODE:-1}"
fi

LISTEN_PORT=""
SUBMODE="${SUBMODE:-}"
REALITY_SNI="addons.mozilla.org"
ENABLE_MLDSA65="n"
ENABLE_ANTISTEAL="n"
VLESS_ENC_AUTH="x25519"
CF_DOMAIN="cf.example.com"
CF_OPT_HOST="www.visa.com.hk"
ENABLE_RELAY="n"
RES_IP=""
RES_PORT=""
RES_SS_PASS=""
HY2_TARGET_JSON=""
HY2_HOST=""
HY2_PUBLIC_PORT=""
HY2_EDIT_TAG=""

verify_reality_sni() {
    local target_sni="$1"
    command -v python3 >/dev/null 2>&1 || return 0
    printf "  ${SKY}-> 正在对 ${WHITE}%s${SKY} 执行实时四重复检 (TLS 1.3+H2 / 非 CF / 无国内 CDN / 大陆可达)...${R}\n" "$target_sni"
    local chk_out
    chk_out=$(SNI_TEST="$target_sni" python3 - << 'CHKPY'
import os, ssl, socket, time, json, http.client, urllib.request
h = os.environ["SNI_TEST"].strip()
ctx = ssl.create_default_context()
ctx.set_alpn_protocols(["h2", "http/1.1"])
t0 = time.monotonic()
try:
    with socket.create_connection((h, 443), timeout=3.0) as sock:
        with ctx.wrap_socket(sock, server_hostname=h) as ss:
            rtt = (time.monotonic() - t0) * 1000
            ver, alpn = ss.version(), ss.selected_alpn_protocol()
    is_cf = False
    try:
        conn = http.client.HTTPSConnection(h, timeout=2.5)
        conn.request("HEAD", "/", headers={"User-Agent": "Mozilla/5.0"})
        hdrs = {k.lower(): v for k, v in conn.getresponse().getheaders()}
        is_cf = ('cf-ray' in hdrs) or ('cloudflare' in hdrs.get('server', '').lower())
    except Exception:
        pass
    cn_note, cn_warn = "国内探针暂跳过", ""
    try:
        payload = json.dumps({"type": "http", "target": h, "locations": [{"country": "CN"}], "limit": 2, "measurementOptions": {"protocol": "HTTPS", "port": 443, "request": {"method": "HEAD", "path": "/"}}}).encode()
        req = urllib.request.Request("https://api.globalping.io/v1/measurements", data=payload, headers={"Content-Type": "application/json", "User-Agent": "CatEacc-SNI-Check/1.0"})
        mid = json.loads(urllib.request.urlopen(req, timeout=5).read().decode()).get("id")
        if mid:
            finished = None
            for _ in range(12):
                time.sleep(1.0)
                r = json.loads(urllib.request.urlopen(f"https://api.globalping.io/v1/measurements/{mid}", timeout=5).read().decode())
                if r.get("status") == "finished":
                    finished = r.get("results", [])
                    break
            if finished is None:
                cn_warn = "中国大陆探针超时未响应(疑似被墙)"
            elif finished:
                ok_cnt, cn_cdn_ip = 0, ""
                for item in finished:
                    res = item.get("result", {})
                    if res.get("status") == "finished" and res.get("statusCode", 0) > 0:
                        ok_cnt += 1
                    rip = res.get("resolvedAddress", "")
                    if rip and not cn_cdn_ip:
                        try:
                            cc = urllib.request.urlopen(f"https://ipinfo.io/{rip}/country", timeout=2.5).read().decode().strip()
                            if cc == "CN":
                                cn_cdn_ip = rip
                        except Exception:
                            pass
                cn_note = f"大陆实测 {ok_cnt}/{len(finished)} 通"
                if cn_cdn_ip:
                    cn_warn = f"存在中国大陆 CDN 节点({cn_cdn_ip})"
                elif ok_cnt == 0:
                    cn_warn = "中国大陆节点全部不可达(疑似被墙)"
    except Exception:
        pass
    warns = []
    if ver != "TLSv1.3": warns.append(f"TLS={ver}")
    if alpn != "h2": warns.append(f"ALPN={alpn}")
    if is_cf: warns.append("套了 Cloudflare")
    if cn_warn: warns.append(cn_warn)
    if warns:
        print(f"WARN|{ver}/{alpn} {rtt:.0f}ms | {cn_note} | 风险: {'; '.join(warns)}")
    else:
        print(f"OK|{ver}/{alpn} {rtt:.0f}ms | 非 CF | 无国内 CDN | {cn_note}")
except Exception as e:
    print(f"WARN|443 握手失败 ({e})")
CHKPY
    ) || true
    case "$chk_out" in
        OK\|*)   printf "  ${GREEN}[实时复检通过]${R} %s\n" "${chk_out#OK|}"; return 0 ;;
        WARN\|*) printf "  ${YELLOW}[实时复检警告]${R} %s\n" "${chk_out#WARN|}"; return 1 ;;
    esac
    return 1
}

SNI_ARR=()
run_sni_speedtest_table() {
    SNI_ARR=()
    command -v python3 >/dev/null 2>&1 || return 1
    local vps_cc sni_list idx tag f1 f2 f3
    vps_cc=$( (curl -fsSm 2 https://ipinfo.io/country 2>/dev/null || curl -fsSm 2 https://ifconfig.co/country-iso 2>/dev/null || true) | tr -dc 'A-Za-z' | tr '[:lower:]' '[:upper:]' | head -c 2 )
    echo ""
    printf "  ${YELLOW}[说明]${R} ${DIM}REALITY 选站铁律：纯海外、TLSv1.3+H2、非 CF、无国内 CDN、国内直连可达，同地区低延迟更自然。${R}\n"
    printf "  ${SKY}-> 正在并发测速当前地区 (${CYAN}${vps_cc:-GLOBAL}${SKY}) 本土站 + 全球通用兜底池...${R}\n"
    sni_list=$(VPS_CC="$vps_cc" python3 - << 'SNIPY'
import os, ssl, socket, time
from concurrent.futures import ThreadPoolExecutor

GLOBAL_POOL = [
    ("www.gentoo.org",     "Gentoo Linux 官网"),
    ("www.openssl.org",    "OpenSSL 加密库官网"),
    ("www.debian.org",     "Debian Linux 官网"),
    ("www.kernel.org",     "Linux 内核官网"),
    ("addons.mozilla.org", "Firefox 扩展商店"),
]
REGIONAL = {
    "US": ("美国", [
        ("www.ebay.com",     "eBay 国际电商"),
        ("www.airbnb.com",   "Airbnb 国际民宿"),
        ("www.ups.com",      "UPS 国际物流"),
        ("www.stanford.edu", "斯坦福大学官网"),
        ("www.harvard.edu",  "哈佛大学官网"),
    ]),
    "CA": ("加拿大", [
        ("www.utoronto.ca", "多伦多大学官网"),
        ("www.ubc.ca",      "英属哥伦比亚大学"),
        ("www.ebay.com",    "eBay 国际电商"),
        ("www.airbnb.com",  "Airbnb 国际民宿"),
        ("www.ups.com",     "UPS 国际物流"),
    ]),
    "JP": ("日本", [
        ("www.sony.jp",           "索尼日本官网"),
        ("www.yahoo.co.jp",       "日本雅虎门户"),
        ("www.honda.co.jp",       "本田日本官网"),
        ("www.yamaha.com",        "雅马哈国际官网"),
        ("www.lovelive-anime.jp", "日本动漫官网"),
    ]),
    "HK": ("香港", [
        ("www.mandarinoriental.com", "香港文华东方酒店"),
        ("www.k11musea.com",         "香港 K11 MUSEA"),
        ("www.pacificplace.com.hk",  "香港太古广场"),
        ("www.cityu.edu.hk",         "香港城市大学"),
        ("www.hku.hk",               "香港大学官网"),
    ]),
    "SG": ("新加坡", [
        ("www.singtel.com",       "新加坡电信官网"),
        ("www.changiairport.com", "新加坡樟宜机场"),
        ("www.nus.edu.sg",        "新加坡国立大学"),
        ("www.smu.edu.sg",        "新加坡管理大学"),
        ("www.sutd.edu.sg",       "新加坡科技设计大学"),
    ]),
    "TW": ("台湾", [
        ("www.asus.com",     "华硕国际官网"),
        ("www.msi.com",      "微星国际官网"),
        ("www.gigabyte.com", "技嘉国际官网"),
        ("www.evaair.com",   "台湾长荣航空"),
        ("www.gskill.com",   "台湾芝奇内存"),
    ]),
    "KR": ("韩国", [
        ("www.naver.com",     "韩国 Naver 门户"),
        ("www.samsung.com",   "三星国际官网"),
        ("www.koreanair.com", "大韩航空官网"),
        ("www.coupang.com",   "韩国 Coupang 电商"),
        ("www.cj.net",        "韩国 CJ 集团官网"),
    ]),
    "EU": ("欧洲", [
        ("www.adidas.com",        "德国阿迪达斯官网"),
        ("www.sorbonne-universite.fr", "法国索邦大学官网"),
        ("www.kth.se",                 "瑞典皇家理工学院"),
        ("www.tudelft.nl",        "荷兰代尔夫特理工"),
        ("www.postgresql.org",    "PostgreSQL (奥地利)"),
    ]),
    "GB": ("英国", [
        ("www.virginatlantic.com",  "英国维珍航空"),
        ("www.marksandspencer.com", "英国玛莎百货"),
        ("www.unilever.com",        "英国联合利华"),
        ("www.arm.com",             "英国 Arm 架构官网"),
        ("www.cam.ac.uk",           "剑桥大学官网"),
    ]),
}
cc = os.environ.get("VPS_CC", "")
if cc in ("US", "CA", "JP", "HK", "SG", "TW", "KR", "GB"):
    rk = cc
elif cc in ("DE", "NL", "FR", "CH", "AT", "SE", "FI", "PL", "IT", "ES", "LU", "IE", "NO", "DK", "BE", "CZ"):
    rk = "EU"
else:
    rk = ""

r_name, r_pool = REGIONAL.get(rk, ("", []))
all_items = [("REG", h, d) for h, d in r_pool] + [("GLB", h, d) for h, d in GLOBAL_POOL]

def probe(item):
    grp, host, desc = item
    ctx = ssl.create_default_context()
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    t0 = time.monotonic()
    try:
        with socket.create_connection((host, 443), timeout=2.5) as sock:
            with ctx.wrap_socket(sock, server_hostname=host) as ss:
                if ss.version() == "TLSv1.3" and ss.selected_alpn_protocol() == "h2":
                    return (grp, (time.monotonic() - t0) * 1000, host, desc)
    except Exception:
        pass
    return None

with ThreadPoolExecutor(max_workers=12) as ex:
    res = [r for r in ex.map(probe, all_items) if r]

reg_res = sorted([r for r in res if r[0] == "REG"], key=lambda x: x[1])
glb_res = sorted([r for r in res if r[0] == "GLB"], key=lambda x: x[1])
if r_name and reg_res:
    print(f"HDR|当前地区推荐 ({r_name}) · 按实测延迟排序")
    for _, rtt, host, desc in reg_res[:5]:
        print(f"ITEM|{host}|{rtt:.1f}|{desc}")
if glb_res:
    print("HDR|全球通用兜底池 · 跨区通用 · 按实测延迟排序")
    for _, rtt, host, desc in glb_res[:5]:
        print(f"ITEM|{host}|{rtt:.1f}|{desc}")
SNIPY
) || true
    [ -n "$sni_list" ] || return 1
    idx=1
    while IFS='|' read -r tag f1 f2 f3; do
        [ -z "$tag" ] && continue
        if [ "$tag" = "HDR" ]; then
            echo ""
            printf "  ${SKY}【%s】${R}\n" "$f1"
        elif [ "$tag" = "ITEM" ]; then
            SNI_ARR+=("$f1")
            printf "    ${GREEN}%2d)${R} ${WHITE}%-23s${R} ${DIM}(${YELLOW}%6s ms${DIM} | ${CYAN}%s${DIM})${R}\n" "$idx" "$f1" "$f2" "$f3"
            idx=$((idx + 1))
        fi
    done <<< "$sni_list"
    [ "${#SNI_ARR[@]}" -gt 0 ]
}

readonly_sni_menu() {
    local arg_dom="${1:-}" pick="" check_dom=""
    echo ""
    command -v python3 >/dev/null 2>&1 || { echo "  [提示] 当前系统缺少 python3，请先执行 apt-get update && apt-get install -y python3"; exit 1; }
    echo "=================================================================="
    echo "  REALITY 优选 SNI 测速与域名四重体检（纯只读，不修改本机任何配置）"
    echo "=================================================================="
    if [ -n "$arg_dom" ]; then
        check_dom=$(clean_domain "$arg_dom")
        if [[ ! "$check_dom" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
            echo "  [错误] 域名格式非法: ${check_dom}"
            exit 1
        fi
        if verify_reality_sni "$check_dom"; then
            printf "  ${GREEN}-> [可直接填入]${R} SNI: ${WHITE}%s${R}  |  Dest: ${WHITE}%s:443${R}\n" "$check_dom" "$check_dom"
        else
            printf "  ${ORANGE}-> [不建议选用]${R} %s 存在风险项，建议改用无警告的本土非 CF 域名\n" "$check_dom"
        fi
        echo "=================================================================="
        exit 0
    fi

    if run_sni_speedtest_table; then
        if [ ! -t 0 ]; then
            echo ""
            verify_reality_sni "${SNI_ARR[0]}" || true
            printf "  ${GREEN}-> [推荐参数]${R} SNI: ${WHITE}%s${R}  |  Dest: ${WHITE}%s:443${R} ${DIM}(纯只读未改配置)${R}\n" "${SNI_ARR[0]}" "${SNI_ARR[0]}"
            echo "=================================================================="
            exit 0
        fi
        echo ""
        read -rp "$(printf "  ${YELLOW}-> 输入编号 [1-${#SNI_ARR[@]}] 或自定义域名做四重体检 (回车默认测第 1 名，q 退出): ${R}")" pick || pick="q"
        if [[ "${pick:-}" =~ ^[Qq0]$ ]]; then
            echo "=================================================================="
            exit 0
        fi
        if [ -z "${pick:-}" ]; then
            check_dom="${SNI_ARR[0]}"
            if verify_reality_sni "$check_dom"; then
                printf "  ${GREEN}-> [推荐参数]${R} SNI: ${WHITE}%s${R}  |  Dest: ${WHITE}%s:443${R} ${DIM}(纯只读未改配置)${R}\n" "$check_dom" "$check_dom"
            else
                printf "  ${ORANGE}-> [提示]${R} %s 存在告警，建议从上方列表另选其它候选站\n" "$check_dom"
            fi
            echo "=================================================================="
            exit 0
        fi
        while [ -n "${pick:-}" ] && [[ ! "$pick" =~ ^[Qq0]$ ]]; do
            if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "${#SNI_ARR[@]}" ]; then
                check_dom="${SNI_ARR[$((pick - 1))]}"
            else
                check_dom=$(clean_domain "$pick")
            fi
            if [[ "$check_dom" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
                if verify_reality_sni "$check_dom"; then
                    printf "  ${GREEN}-> [可直接填入]${R} SNI: ${WHITE}%s${R}  |  Dest: ${WHITE}%s:443${R}\n" "$check_dom" "$check_dom"
                else
                    printf "  ${ORANGE}-> [不建议选用]${R} %s 存在上述风险项，请换其它本土非 CF 域名\n" "$check_dom"
                fi
            else
                printf "  ${ORANGE}-> [提示] 域名或编号格式无效: %s${R}\n" "$pick"
            fi
            echo ""
            read -rp "$(printf "  ${YELLOW}-> 继续输入其他编号或自定义域名体检 (直接回车退出): ${R}")" pick || break
        done
    else
        printf "  ${ORANGE}-> [提示] 候选池测速未命中可用站点，可直接输入自定义域名体检：${R}\n"
        if [ -t 0 ]; then
            read -rp "$(printf "  ${YELLOW}-> 请输入要体检的域名 (直接回车退出): ${R}")" pick || pick=""
            if [ -n "${pick:-}" ]; then
                check_dom=$(clean_domain "$pick")
                if [[ "$check_dom" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
                    verify_reality_sni "$check_dom" || true
                else
                    printf "  ${ORANGE}-> [提示] 域名格式无效: %s${R}\n" "$pick"
                fi
            fi
        fi
    fi
    echo "=================================================================="
    exit 0
}

NODE_PREFIX=""
CLIENT_COUNT="1"
CLIENT_REMARKS=""
RES_PROTO="ss"
RES_USER=""

prompt_multi_clients() {
    local def_prefix="$1"
    printf "\n  ${CYAN}─── 节点命名与同端口批量添加客户（直接回车默认单用户） ───${R}\n"
    read -rp "$(printf "  ${YELLOW}请输入节点前缀名（如 att-vless-reality，回车默认 %s）: ${R}" "$def_prefix")" NODE_PREFIX
    NODE_PREFIX=$(printf "%s" "${NODE_PREFIX:-$def_prefix}" | tr -d '\r\n' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
    [ -z "$NODE_PREFIX" ] && NODE_PREFIX="$def_prefix"

    read -rp "$(printf "  ${YELLOW}本次在该端口添加几个客户？[1-50] (回车默认 1): ${R}")" CLIENT_COUNT
    check_exit_input "$CLIENT_COUNT"
    CLIENT_COUNT=$(printf "%s" "${CLIENT_COUNT:-1}" | tr -d '\r\n[:space:]')
    CLIENT_COUNT="${CLIENT_COUNT:-1}"
    if [[ ! "$CLIENT_COUNT" =~ ^[0-9]+$ ]] || [ "${CLIENT_COUNT:-1}" -lt 1 ] || [ "${CLIENT_COUNT:-1}" -gt 50 ]; then
        CLIENT_COUNT="1"
    fi

    if [ "$CLIENT_COUNT" -eq 1 ]; then
        read -rp "$(printf "  ${YELLOW}请输入客户备注名（如 自用，留空回车自动生成随机 8 位英文名）: ${R}")" CLIENT_REMARKS
    else
        read -rp "$(printf "  ${YELLOW}请输入 %s 个客户备注名（英文逗号分隔，如 自用,朋友A；留空或不足自动补随机英文）: ${R}" "$CLIENT_COUNT")" CLIENT_REMARKS
    fi
    CLIENT_REMARKS=$(printf "%s" "${CLIENT_REMARKS:-}" | tr -d '\r\n')
}

configure_hy2_relay() {
    HY2_TARGET_JSON=$(HY2_INPUT="$1" python3 - << 'HY2PY'
import ipaddress, json, os, re, urllib.parse

value = os.environ["HY2_INPUT"].strip()
try:
    if "://" in value:
        link = urllib.parse.urlsplit(value)
        auth, separator, _ = link.netloc.rpartition("@")
        if link.scheme not in ("hy2", "hysteria2") or not separator or link.path not in ("", "/"):
            raise ValueError("请粘贴有效的 hysteria2:// 或 hy2:// 链接。")
        query = urllib.parse.parse_qs(link.query, keep_blank_values=True)
        if set(query) - {"sni", "pinSHA256", "insecure", "alpn"} or any(len(v) != 1 for v in query.values()):
            raise ValueError("请使用固定 UDP 端口和标准 TLS 的 Hysteria2 链接。")
        address, port = link.hostname, 443 if link.port is None else link.port
        password = urllib.parse.unquote(auth)
        sni = query.get("sni", [address])[0]
        pin = query.get("pinSHA256", [""])[0].replace(":", "").lower()
        if query.get("alpn", ["h3"])[0] != "h3":
            raise ValueError("Hysteria2 需要 h3 ALPN。")
        if query.get("insecure", ["0"])[0].lower() not in ("0", "false", "") and not pin:
            raise ValueError("自签证书链接需要提供 pinSHA256。")
    else:
        address, port, password, pin = value.split()
        port = int(port)
        sni = "vps-hy2.internal"
        if not pin:
            raise ValueError("连接参数需要包含证书指纹。")
    if not address or not sni or not 1 <= port <= 65535 or not password:
        raise ValueError("链接缺少地址、有效端口、密码或 SNI。")
    for host in (address, sni):
        try:
            ipaddress.ip_address(host)
        except ValueError:
            if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?", host):
                raise ValueError("落地地址或 SNI 格式无效。")
    if any(ord(c) < 32 or ord(c) == 127 for c in password):
        raise ValueError("密码包含无效控制字符。")
    if pin and not re.fullmatch(r"[0-9a-f]{64}", pin):
        raise ValueError("证书指纹必须是 SHA-256 十六进制。")
except (ValueError, UnicodeError) as exc:
    if "://" not in value:
        raise SystemExit("请粘贴 Hy2 链接或旧版落地脚本输出的一行参数。") from None
    raise SystemExit(str(exc)) from None
print(json.dumps({"address": address, "port": port, "password": password, "sni": sni, "pin": pin}))
HY2PY
    ) || die 'Hysteria2 连接参数校验失败。'
    RES_PROTO="hy2"
    ENABLE_RELAY="y"
    echo '  [已配置] 本批节点使用 Hysteria2 家宽出站。'
}

prompt_hy2_link() {
    local pasted
    read -rsp '请粘贴落地机生成的 hysteria2:// 链接：' pasted
    printf '\n'
    configure_hy2_relay "$pasted"
}

select_hy2_outbound() {
    local tag endpoint names selection list="$SCRIPT_TMPDIR/hy2-outbounds"
    local tags=()
    python3 - "$NEXT_DIR/config.json" << 'HY2LISTPY' > "$list"
import json, re, sys

with open(sys.argv[1], encoding="utf-8") as file:
    config = json.load(file)
rules = config.get("routing", {}).get("rules", [])
for outbound in config.get("outbounds", []):
    tag = outbound.get("tag", "")
    if outbound.get("protocol") != "hysteria" or not re.fullmatch(r"out-res-[a-zA-Z0-9_-]+", tag):
        continue
    binding = [
        str(name) for rule in rules if rule.get("outboundTag") == tag
        for field in ("user", "inboundTag") for name in rule.get(field, [])
    ]
    if binding:
        settings = outbound["settings"]
        address = settings["address"]
        endpoint = f"[{address}]" if ":" in address else address
        names = re.sub(r"[\x00-\x1f\x7f]", " ", ", ".join(binding))
        print(tag, f"{endpoint}:{settings['port']}", names, sep="\t")
HY2LISTPY
    [ -s "$list" ] || die '这个实例没有已绑定的 Hysteria2 中转出站。'
    while IFS=$'\t' read -r tag endpoint names; do
        tags+=("$tag")
        printf '  [%d] %s · 当前落地 %s\n' "${#tags[@]}" "$names" "$endpoint"
    done < "$list"
    read -rp "选择要修改的中转 [1-${#tags[@]}]（回车默认 1）：" selection
    selection="${selection:-1}"
    [[ "$selection" =~ ^[0-9]{1,5}$ ]] &&
        (( 10#$selection >= 1 && 10#$selection <= ${#tags[@]} )) || die '无效中转编号。'
    HY2_EDIT_TAG="${tags[$((10#$selection - 1))]}"
}

prompt_relay() {
    RES_PROTO="ss"
    RES_USER=""
    read -rp "是否给这批新客户绑定后端家宽 / 住宅代理落地？[y/N]: " ENABLE_RELAY
    ENABLE_RELAY="${ENABLE_RELAY:-n}"
    if [[ "$ENABLE_RELAY" =~ ^[Yy]$ ]]; then
        printf "  ${GREEN}[1]${R} SS-2022  ${GREEN}[2]${R} SOCKS5 / HTTP  ${GREEN}[3]${R} 粘贴 Hysteria2 链接\n"
        read -rp "请选择对接方式 [1-3] (回车默认 1): " _rm
        if [[ "$_rm" == 3 ]]; then
            prompt_hy2_link
            return
        fi
        if [ "${_rm:-1}" = "2" ]; then
            printf "  ${GREEN}[1]${R} SOCKS5  ${GREEN}[2]${R} HTTP\n"
            read -rp "请选择住宅代理协议 [1-2] (回车默认 1 SOCKS5): " _pt
            [ "${_pt:-1}" = "2" ] && RES_PROTO="http" || RES_PROTO="socks"
            read -rp "请输入住宅代理 IP 或域名: " RES_IP
            RES_IP=$(printf "%s" "$RES_IP" | tr -d '[:space:]')
            read -rp "请输入住宅代理端口: " RES_PORT
            RES_PORT=$(validate_port "${RES_PORT:-1080}" 1080)
            read -rp "请输入住宅代理用户名（无认证直接回车）: " RES_USER
            RES_USER=$(printf "%s" "$RES_USER" | tr -d '\r\n')
            if [ -n "$RES_USER" ]; then
                read -rp "请输入住宅代理密码: " RES_SS_PASS
                RES_SS_PASS=$(printf "%s" "$RES_SS_PASS" | tr -d '\r\n')
            else
                RES_SS_PASS=""
            fi
            echo "  [已配置] 第三方住宅出站: ${RES_PROTO}://${RES_IP}:${RES_PORT}"
            return 0
        fi
        read -rp "请粘贴家宽 ss:// 链接（或直接输入家宽 IPv4）: " RES_INPUT
        if [[ "$RES_INPUT" == ss://* ]] && command -v python3 >/dev/null 2>&1; then
            local parsed
            parsed=$(SS_URI="$RES_INPUT" python3 - << 'SSPY'
import os, base64, urllib.parse
u = os.environ.get("SS_URI", "").strip()
body = u[5:].split("#", 1)[0].split("?", 1)[0].rstrip("/")
def b64dec(s):
    s = urllib.parse.unquote(s).strip()
    pad = "=" * (-len(s) % 4)
    for fn in (base64.urlsafe_b64decode, base64.b64decode):
        try:
            return fn(s + pad).decode("utf-8")
        except Exception:
            pass
    return s
if "@" not in body:
    body = b64dec(body)
if "@" in body:
    cred, hp = body.rsplit("@", 1)
    cred_dec = urllib.parse.unquote(cred)
    if ":" not in cred_dec:
        cred_dec = b64dec(cred_dec)
    pwd = cred_dec.split(":", 1)[1] if ":" in cred_dec else cred_dec
    if ":" in hp:
        host, port = hp.rsplit(":", 1)
        port = port.strip()
        if port.isdigit() and 1 <= int(port) <= 65535:
            print(f"{host.strip('[]')}|{port}|{pwd.strip()}")
SSPY
            ) || true
            if [ -n "$parsed" ]; then
                IFS='|' read -r RES_IP RES_PORT RES_SS_PASS <<< "$parsed"
                echo "  [解析成功] 落地=${RES_IP}:${RES_PORT}"
                return 0
            else
                echo "  [提示] ss:// 链接解析失败，请改为分步输入："
                read -rp "请输入后端家宽机 IP: " RES_IP
            fi
        else
            RES_IP=$(printf "%s" "$RES_INPUT" | tr -d '[:space:]')
        fi
        read -rp "请输入后端家宽 SS-2022 端口: " RES_PORT
        RES_PORT=$(validate_port "${RES_PORT:-30001}" 30001)
        read -rp "请输入后端家宽 SS-2022 密钥: " RES_SS_PASS
        RES_SS_PASS=$(printf "%s" "$RES_SS_PASS" | tr -d '[:space:]')
    fi
}

if [[ "$MODE" =~ ^[1238]$ || "$MODE" == edit-relay ]]; then
    for required in curl python3 sha256sum; do
        command -v "$required" >/dev/null || die "部署需要 ${required}。"
    done
fi

case "$MODE" in
    1)
        if [ "$AUTO_YES" = "1" ]; then
            SUBMODE="${SUBMODE:-2}"
            if [ "$SUBMODE" = "3" ]; then
                RAND_PORT=$(shuf -i 20000-55000 -n 1 2>/dev/null || echo 38421)
                LISTEN_PORT=$(validate_port "${PORT:-$RAND_PORT}" "$RAND_PORT")
            elif [ "$SUBMODE" = "4" ]; then
                LISTEN_PORT=$(validate_port "${PORT:-443}" 443)
                VLESS_ENC_AUTH="${VLESS_ENC_AUTH:-x25519}"
                NODE_PREFIX="${PREFIX:-VLESS-Encryption}"
                CLIENT_COUNT="${CLIENTS:-1}"
                CLIENT_REMARKS="${REMARKS:-}"
                ENABLE_RELAY="n"
            else
                LISTEN_PORT=$(validate_port "${PORT:-443}" 443)
                if [ -n "${SNI:-}" ]; then
                    REALITY_SNI=$(clean_domain "$SNI")
                elif run_sni_speedtest_table && [ "${#SNI_ARR[@]}" -gt 0 ]; then
                    REALITY_SNI="${SNI_ARR[0]}"
                else
                    REALITY_SNI="addons.mozilla.org"
                fi
                ENABLE_MLDSA65="${ENABLE_MLDSA65:-n}"
                ENABLE_ANTISTEAL="${ENABLE_ANTISTEAL:-n}"
                NODE_PREFIX="${PREFIX:-VLESS-Vision-REALITY}"
                [ "$SUBMODE" = "1" ] && NODE_PREFIX="${PREFIX:-VLESS-XHTTP-REALITY}"
                CLIENT_COUNT="${CLIENTS:-1}"
                CLIENT_REMARKS="${REMARKS:-}"
                ENABLE_RELAY="n"
            fi
            printf "  ${GREEN}[无交互模式]${R} MODE=1 SUBMODE=%s PORT=%s SNI=%s CLIENTS=%s\n" "$SUBMODE" "$LISTEN_PORT" "$REALITY_SNI" "$CLIENT_COUNT"
        else
        echo ""
        printf "  ${CYAN}─── 方案 1：纯原生 Xray-core 子模式 ───${R}\n"
        printf "  ${GREEN}[1]${R} ${WHITE}VLESS + XHTTP + REALITY${R} ${DIM}（RPRX 主推 H2/XMUX，适合新版 v2rayN/v2rayNG）${R}\n"
        printf "  ${GREEN}[2]${R} ${WHITE}VLESS + raw + REALITY + Vision${R} ${CYAN}（全客户端通吃，极低延迟）${R}\n"
        printf "  ${GREEN}[3]${R} ${WHITE}设为【海外住宅家宽落地机】${R} ${PINK}（高位端口 SS-2022，供前置机一键中转）${R}\n"
        printf "  ${GREEN}[4]${R} ${WHITE}VLESS Encryption（后量子加密隧道）${R} ${ORANGE}（适合专线/中转落地替代 SS-2022 · 公网过墙仍首选 REALITY）${R}\n"
        read -rp "$(printf "  ${YELLOW}请选择子模式 [1-4] (回车默认 1，输入 0/q/exit 退出): ${R}")" SUBMODE
        check_exit_input "$SUBMODE"
        SUBMODE="${SUBMODE:-1}"

        if [ "$SUBMODE" = "3" ]; then
            RAND_PORT=$(shuf -i 20000-55000 -n 1 2>/dev/null || echo 38421)
            read -rp "请输入家宽落地监听高位端口 (回车随机 ${RAND_PORT}，勿用 80/443): " LISTEN_PORT
            LISTEN_PORT=$(validate_port "${LISTEN_PORT:-$RAND_PORT}" "$RAND_PORT")
        elif [ "$SUBMODE" = "4" ]; then
            read -rp "请输入 VLESS Encryption 监听端口 (回车默认 443，可自定义如 8443): " LISTEN_PORT
            LISTEN_PORT=$(validate_port "${LISTEN_PORT:-443}" 443)
            printf "\n  ${CYAN}─── 请选择 VLESS Encryption 认证方式（临时握手均已支持 ML-KEM-768 后量子）───${R}\n"
            printf "  ${GREEN}[1]${R} ${WHITE}X25519 认证 + ML-KEM-768 临时握手${R} ${CYAN}★ 推荐 · 短链接易扫码，兼容性最佳${R}\n"
            printf "  ${GREEN}[2]${R} ${WHITE}ML-KEM-768 全栈后量子认证 + 握手${R} ${DIM}（极客满配，链接约 1.7KB，建议复制导入）${R}\n"
            read -rp "$(printf "  ${YELLOW}请选择认证方式 [1-2] (回车默认 1): ${R}")" _VE_CHOICE
            if [ "${_VE_CHOICE:-1}" = "2" ]; then
                VLESS_ENC_AUTH="mlkem768"
            else
                VLESS_ENC_AUTH="x25519"
            fi
            prompt_multi_clients "VLESS-Encryption"
            prompt_relay
        else
            read -rp "请输入 REALITY 监听端口 (回车默认 443，可自定义如 8443): " LISTEN_PORT
            LISTEN_PORT=$(validate_port "${LISTEN_PORT:-443}" 443)
            printf "\n  ${CYAN}─── 请选择 REALITY 目标域名 (SNI) ───${R}\n"
            printf "  ${GREEN}[1]${R} ${WHITE}按机房地区自动测速优选${R} ${ORANGE}★ 推荐：本土 5 站 + 全球兜底池 + 实时四重复检${R}\n"
            printf "  ${GREEN}[2]${R} ${WHITE}addons.mozilla.org${R}     ${DIM}（免测默认：Firefox 扩展商店 · 纯海外无国内 CDN）${R}\n"
            printf "  ${GREEN}[3]${R} ${WHITE}www.gentoo.org${R}         ${DIM}（免测默认：Gentoo Linux 官网 · 非 CF 国内直连可达）${R}\n"
            printf "  ${GREEN}[4]${R} ${WHITE}手动输入自定义域名${R}\n"
            read -rp "$(printf "  ${YELLOW}请选择 SNI 方式 [1-4] (回车默认 1): ${R}")" SNI_CHOICE
            SNI_CHOICE="${SNI_CHOICE:-1}"
            case "$SNI_CHOICE" in
                1)
                    if run_sni_speedtest_table; then
                        echo ""
                        read -rp "$(printf "  ${YELLOW}-> 请选择编号 [1-${#SNI_ARR[@]}] (回车默认 1): ${R}")" PICK_IDX
                        PICK_IDX="${PICK_IDX:-1}"
                        if [[ "$PICK_IDX" =~ ^[0-9]+$ ]] && [ "$PICK_IDX" -ge 1 ] && [ "$PICK_IDX" -le "${#SNI_ARR[@]}" ]; then
                            REALITY_SNI="${SNI_ARR[$((PICK_IDX - 1))]}"
                        else
                            REALITY_SNI="${SNI_ARR[0]}"
                        fi
                        printf "  ${ORANGE}-> 已选定目标 SNI: ${WHITE}%s${R}\n" "$REALITY_SNI"
                        verify_reality_sni "$REALITY_SNI" || true
                    else
                        echo "  [提示] 测速未命中或尚未安装 python3，自动回退 addons.mozilla.org"
                        REALITY_SNI="addons.mozilla.org"
                    fi
                    ;;
                2) REALITY_SNI="addons.mozilla.org" ;;
                3) REALITY_SNI="www.gentoo.org" ;;
                4)
                    read -rp "请输入自定义 REALITY 域名: " SNI_CUSTOM
                    REALITY_SNI=$(clean_domain "${SNI_CUSTOM:-addons.mozilla.org}")
                    if [[ ! "$REALITY_SNI" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
                        echo "  [提示] 域名格式异常，自动回退 addons.mozilla.org"
                        REALITY_SNI="addons.mozilla.org"
                    fi
                    verify_reality_sni "$REALITY_SNI" || true
                    ;;
                *) REALITY_SNI="addons.mozilla.org" ;;
            esac
            read -rp "是否开启 RPRX 最新抗量子 REALITY 签名 (mldsa65，需新版 v2rayN/v2rayNG)? [y/N]: " ENABLE_MLDSA65
            ENABLE_MLDSA65="${ENABLE_MLDSA65:-n}"
            read -rp "是否开启官方 REALITY 防偷回落结构 (dokodemo-door + 127.0.0.1 嗅探门卫，防被扫蹭证书)? [y/N]: " ENABLE_ANTISTEAL
            ENABLE_ANTISTEAL="${ENABLE_ANTISTEAL:-n}"
            _def_pre="VLESS-Vision-REALITY"
            [ "$SUBMODE" = "1" ] && _def_pre="VLESS-XHTTP-REALITY"
            prompt_multi_clients "$_def_pre"
            prompt_relay
        fi
        fi
        ;;
    2)
        read -rp "请输入 Cloudflare CDN 回源端口 (回车默认 2053，支持 443/2053/2083/2087/2096/8443): " LISTEN_PORT
        LISTEN_PORT=$(validate_port "${LISTEN_PORT:-2053}" 2053)
        case "$LISTEN_PORT" in
            443|2053|2083|2087|2096|8443) ;;
            *) echo "  [警告] 端口 ${LISTEN_PORT} 不在 Cloudflare 免费版 HTTPS 列表 (443/2053/2083/2087/2096/8443) 内，开启小黄云将无法回源！" ;;
        esac
        read -rp "请输入已绑定并开启小黄云的 CF 域名 (如 cf.example.com): " CF_IN
        CF_DOMAIN=$(clean_domain "${CF_IN:-cf.example.com}")
        if [[ ! "$CF_DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
            echo "[错误] Cloudflare 域名格式非法: ${CF_DOMAIN}"
            exit 1
        fi
        printf "\n  ${CYAN}─── 请选择 Cloudflare 优选入口地址（生成免手动修改的加速链接） ───${R}\n"
        printf "  ${GREEN}[1]${R} ${WHITE}www.visa.com.hk${R}        ${CYAN}★ 推荐 · 104.18.21.* 企业级段（三网实测可用）${R}\n"
        printf "  ${GREEN}[2]${R} ${WHITE}www.visa.co.jp${R}         ${DIM}（104.18.10.* 企业级段）${R}\n"
        printf "  ${GREEN}[3]${R} ${WHITE}www.visa.com.sg${R}        ${DIM}（104.18.12.* 企业级段）${R}\n"
        printf "  ${GREEN}[4]${R} ${WHITE}www.visa.com${R}           ${DIM}（104.18.14.* 企业级段）${R}\n"
        printf "  ${GREEN}[5]${R} ${WHITE}www.udacity.com${R}        ${DIM}（172.64.145.* 独立企业段 · 备选分流）${R}\n"
        printf "  ${GREEN}[6]${R} ${WHITE}手动输入自定义优选域名 / 优选 IP${R} ${DIM}（支持填 CloudflareST 自测优选 IP）${R}\n"
        read -rp "$(printf "  ${YELLOW}请选择优选入口 [1-6] (回车默认 1): ${R}")" CF_OPT_PICK || CF_OPT_PICK="1"
        case "${CF_OPT_PICK:-1}" in
            1) CF_OPT_HOST="www.visa.com.hk" ;;
            2) CF_OPT_HOST="www.visa.co.jp" ;;
            3) CF_OPT_HOST="www.visa.com.sg" ;;
            4) CF_OPT_HOST="www.visa.com" ;;
            5) CF_OPT_HOST="www.udacity.com" ;;
            6)
                read -rp "$(printf "  ${YELLOW}-> 请输入自定义 CF 优选域名或 IP: ${R}")" CF_OPT_IN || CF_OPT_IN=""
                CF_OPT_IN=$(printf "%s" "$CF_OPT_IN" | sed -E 's#^https?://##; s#/.*$##' | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
                if [[ "$CF_OPT_IN" == *:* && "$CF_OPT_IN" != \[* ]]; then
                    CF_OPT_IN="[${CF_OPT_IN}]"
                fi
                if [[ "$CF_OPT_IN" =~ ^[a-z0-9.\[\]:-]+$ ]] && [ -n "$CF_OPT_IN" ]; then
                    CF_OPT_HOST="$CF_OPT_IN"
                else
                    printf "  ${ORANGE}-> [提示] 输入格式无效，已回退默认优选入口 www.visa.com.hk${R}\n"
                    CF_OPT_HOST="www.visa.com.hk"
                fi
                ;;
            *) CF_OPT_HOST="www.visa.com.hk" ;;
        esac
        printf "  ${GREEN}-> 已选定 CF 优选入口:${R} ${WHITE}%s${R} ${DIM}(Host/SNI 保持 %s 不变)${R}\n" "$CF_OPT_HOST" "$CF_DOMAIN"
        prompt_multi_clients "CF-VLESS-XHTTP-TLS"
        prompt_relay
        ;;
    3)
        if [[ "$AUTO_YES" == 1 ]]; then
            LISTEN_PORT="${PORT:-8443}"
            HY2_HOST="${NODE_HOST:-$SERVER_IP}"
            HY2_PUBLIC_PORT="${PUBLIC_PORT:-$LISTEN_PORT}"
        else
            read -rp 'Hysteria2 本机 UDP 监听端口 [8443]：' LISTEN_PORT
            LISTEN_PORT="${LISTEN_PORT:-8443}"
            read -rp "本机的落地 IP 或域名（用于生成给中转机粘贴的 Hy2 链接）[$SERVER_IP]：" HY2_HOST
            HY2_HOST="${HY2_HOST:-$SERVER_IP}"
            read -rp "公网 UDP 端口 [$LISTEN_PORT]：" HY2_PUBLIC_PORT
            HY2_PUBLIC_PORT="${HY2_PUBLIC_PORT:-$LISTEN_PORT}"
        fi
        for port_value in "$LISTEN_PORT" "$HY2_PUBLIC_PORT"; do
            [[ "$port_value" =~ ^[0-9]{1,5}$ ]] &&
                (( 10#$port_value >= 1 && 10#$port_value <= 65535 )) || die 'UDP 端口必须是 1 到 65535 的整数。'
        done
        ;;
    4|links)
        echo ""
        command -v python3 >/dev/null 2>&1 || { echo "  [提示] 当前系统缺少 python3，请先执行 apt-get update && apt-get install -y python3"; exit 1; }
        echo "=================================================================="
        echo "  本机纯原生 Xray-core 节点链接导出（纯只读）"
        echo "=================================================================="
        SERVER_IPV6=$(curl -6fsSm 3 https://api6.ipify.org 2>/dev/null || curl -6fsSm 3 https://ipv6.icanhazip.com 2>/dev/null || true)
        SERVER_IPV6=$(printf "%s" "$SERVER_IPV6" | tr -d '[:space:]')
        if [[ ! "$SERVER_IPV6" =~ ^[0-9a-fA-F:]+$ ]] || [[ "$SERVER_IPV6" != *:* ]]; then
            SERVER_IPV6=""
        fi
        EXPORT_V6="n"
        if [ -n "$SERVER_IPV6" ] && [[ "$SERVER_IP" != *:* ]]; then
            printf "  ${CYAN}检测到本机为 IPv4 + IPv6 双栈环境${R} (IPv4: ${SERVER_IP} | IPv6: ${SERVER_IPV6})\n"
            printf "  ${YELLOW}[风险提示]${R} 多数机房 IPv6 段较脏且易绕路；使用 Claude / OpenAI 等 AI 时，\n"
            printf "             若客户端未做好分流或未关本地 v6，极易暴露真实/机房 v6 触发风控封号。\n"
            printf "             （本脚本服务端出站已锁死 IPv4，v6 仅建议作为 v4 被墙或校园网时的备用入口）\n"
            printf "  ${GREEN}[1]${R} 仅导出 IPv4 节点（推荐默认 · 最稳防 AI 暴露）\n"
            printf "  ${YELLOW}[2]${R} 双栈同端口导出（同时输出 IPv4 + IPv6 备用入口链接与 Clash YAML）\n"
            read -rp "$(printf "  ${YELLOW}请选择导出方式 [1-2] (回车默认 1): ${R}")" _exp_v6_choice
            [ "$_exp_v6_choice" = "2" ] && EXPORT_V6="y"
            echo ""
        fi
        NODE_HOST="${NODE_HOST:-}" SERVER_IP="$SERVER_IP" SERVER_IPV6="$SERVER_IPV6" EXPORT_V6="$EXPORT_V6" XRAY_CFG="$XRAY_CFG" XRAY_BIN="$XRAY_BIN" python3 - << 'EXPPY'
import os, json, base64, urllib.parse, subprocess, shutil
os.umask(0o077)

def print_qr(url):
    if shutil.which("qrencode") and url:
        if len(url) > 512:
            print("    [提示] 当前链接较长（ML-KEM-768 全栈后量子密钥），已跳过终端二维码，请直接复制上方链接或 Clash YAML。")
            return
        try:
            subprocess.run(["qrencode", "-t", "ANSIUTF8", "-m", "1", url], check=False)
        except Exception:
            pass

cfg_path = os.environ["XRAY_CFG"]
xray_bin = os.environ["XRAY_BIN"]
node_host = os.environ.get("NODE_HOST", "").strip()
ip = node_host if node_host else os.environ["SERVER_IP"]
server_ipv6 = os.environ.get("SERVER_IPV6", "").strip()
export_v6 = (os.environ.get("EXPORT_V6", "n").lower() == "y" and bool(server_ipv6) and ":" not in ip)
uri_ip = f"[{ip}]" if ":" in ip and not ip.startswith("[") else ip
sub_links = []
if not os.path.exists(cfg_path):
    print(f"  未找到 {cfg_path}")
    raise SystemExit(0)
cfg = json.load(open(cfg_path, encoding="utf-8"))
meta_path = os.path.join(os.path.dirname(cfg_path), ".client_meta.json")
meta = json.load(open(meta_path, encoding="utf-8")) if os.path.exists(meta_path) else {}
found = 0
for inb in cfg.get("inbounds", []):
    proto = inb.get("protocol", "")
    if proto == "dokodemo-door":
        continue
    tag = inb.get("tag", f"in-{inb.get('port')}")
    m_tag = meta.get(tag, {})
    port = m_tag.get("public_port") or inb.get("port")
    s = inb.get("settings", {})
    st = inb.get("streamSettings", {})
    net = st.get("network", "tcp")
    sec = st.get("security", "none")
    if proto == "vless":
        url_net = "tcp" if net in ("raw", "tcp") else net
        dec_val = s.get("decryption", "none")
        vless_enc = m_tag.get("vless_enc", "") if dec_val != "none" else ""
        enc_param = urllib.parse.quote(vless_enc, safe=".") if vless_enc else "none"
        for cl in s.get("clients", []):
            uid = cl.get("id", "")
            flow = cl.get("flow", "")
            cl_label = cl.get("email") or tag
            conn_host = uri_ip
            q = [f"type={url_net}", f"encryption={enc_param}", f"security={sec}"]
            clash_line = ""
            safe_nm = cl_label.replace('"', '\\"')
            if sec == "none" and vless_enc and url_net == "tcp":
                clash_line = f'- {{name: "{safe_nm}", type: vless, server: "{ip}", port: {port}, uuid: "{uid}", udp: true, tls: false, encryption: "{vless_enc}"}}'
            elif sec == "reality":
                rs = st.get("realitySettings", {})
                sni = (rs.get("serverNames") or [""])[0]
                sid = (rs.get("shortIds") or [""])[0]
                m = m_tag
                pbk = m.get("pbk", "")
                if not pbk and rs.get("privateKey") and os.path.exists(xray_bin):
                    try:
                        out = subprocess.check_output([xray_bin, "x25519", "-i", rs["privateKey"]], text=True)
                        for ln in out.splitlines():
                            if "Public" in ln or "Password" in ln:
                                pbk = ln.split(":", 1)[1].strip()
                                break
                    except Exception:
                        pass
                pbk = pbk or "<请查看部署输出公钥>"
                pqv = m.get("pqv", "")
                if not pqv and rs.get("mldsa65Seed") and os.path.exists(xray_bin):
                    try:
                        out = subprocess.check_output([xray_bin, "mldsa65", "-i", rs["mldsa65Seed"]], text=True)
                        for ln in out.splitlines():
                            if "Verify" in ln:
                                pqv = ln.split(":", 1)[1].strip()
                                break
                    except Exception:
                        pass
                q += [f"pbk={pbk}", "fp=chrome", f"sni={sni}", f"sid={sid}", "spx=%2F"]
                if pqv:
                    q.append(f"pqv={urllib.parse.quote(pqv, safe='')}")
                if url_net == "tcp":
                    safe_nm = cl_label.replace('"', '\\"')
                    fl_part = f", flow: {flow}" if flow else ""
                    clash_line = f'- {{name: "{safe_nm}", type: vless, server: "{ip}", port: {port}, uuid: "{uid}", udp: true, tls: true{fl_part}, servername: "{sni}", reality-opts: {{public-key: "{pbk}", short-id: "{sid}", support-x25519mlkem768: true}}, client-fingerprint: chrome}}'
            elif sec == "tls":
                host = st.get("tlsSettings", {}).get("serverName") or m_tag.get("host", "cf.example.com")
                conn_host = host
                q += [f"sni={host}", f"host={host}", "fp=chrome"]
            if net == "xhttp":
                xh = st.get("xhttpSettings", {})
                q += [f"path={urllib.parse.quote(xh.get('path', '/vless-xhttp'), safe='')}", f"mode={xh.get('mode', 'auto')}"]
            if flow:
                q.append(f"flow={flow}")
            link = f"vless://{uid}@{conn_host}:{port}?{'&'.join(q)}#{urllib.parse.quote(cl_label)}"
            sub_links.append(link)
            print(f"  [{cl_label}] {link}")
            if clash_line:
                print(f"    [Clash/Mihomo] {clash_line}")
            print_qr(link)
            if export_v6 and (sec == "reality" or (sec == "none" and vless_enc)):
                link_v6 = link.replace(f"@{uri_ip}:{port}?", f"@[{server_ipv6}]:{port}?", 1) + "-v6%E5%A4%87%E7%94%A8%E5%85%A5%E5%8F%A3"
                print(f"  [{cl_label}-v6备用入口] {link_v6}")
                if clash_line:
                    clash_v6 = clash_line.replace(f'name: "{safe_nm}"', f'name: "{safe_nm}-v6备用入口"', 1).replace(f'server: "{ip}"', f'server: "{server_ipv6}"', 1)
                    print(f"    [Clash/Mihomo] {clash_v6}")
            found += 1
    elif proto == "hysteria" and meta.get(tag, {}).get("hy2_link"):
        link = meta[tag]["hy2_link"]
        print(f"  [{tag}] {link}")
        sub_links.append(link)
        found += 1
    elif proto == "shadowsocks":
        method = s.get("method", "2022-blake3-aes-256-gcm")
        pwd = s.get("password", "")
        cred = base64.urlsafe_b64encode(f"{method}:{pwd}".encode()).decode().rstrip("=")
        link = f"ss://{cred}@{uri_ip}:{port}#{urllib.parse.quote(tag)}"
        print(f"  [{tag}] {link}")
        print(f'    [Clash/Mihomo] - {{name: "{tag}", type: ss, server: "{ip}", port: {port}, cipher: "{method}", password: "{pwd}", udp: true}}')
        print(f"    (家宽中转参数: IP={ip} | PORT={port} | PASS={pwd})")
        found += 1
if not found:
    print("  (当前未检测到业务入站)")
elif sub_links:
    sub_path = os.path.join(os.path.dirname(cfg_path), "subscription.txt")
    try:
        b64_sub = base64.b64encode("\n".join(sub_links).encode("utf-8")).decode("ascii")
        with open(sub_path, "w", encoding="utf-8") as sf:
            sf.write(b64_sub + "\n")
        os.chmod(sub_path, 0o600)
        print(f"\n  [本地聚合订阅已生成] {sub_path} (Base64 共 {len(sub_links)} 条；可反代托管，或传 NODE_HOST=你的域名 替换节点 IP)")
    except Exception:
        pass
print("==================================================================")
EXPPY
        exit 0
        ;;
    5)
        echo ""
        command -v python3 >/dev/null 2>&1 || { echo "  [提示] 当前系统缺少 python3，请先执行 apt-get update && apt-get install -y python3"; exit 1; }
        echo "=================================================================="
        echo "  本机家宽 / 商宽 / 机房 IP 与环境快检（纯只读，不碰流媒体）"
        echo "=================================================================="
        SERVER_IP="$SERVER_IP" python3 - << 'ISPPY'
import os, re, json, socket, subprocess, urllib.request
ip = os.environ.get("SERVER_IP", "").strip()
if not ip or ip in ("未知", "YOUR_SERVER_IP"):
    for u in ("https://api.ipify.org", "https://ifconfig.me/ip"):
        try:
            ip = urllib.request.urlopen(u, timeout=4).read().decode().strip()
            if ip: break
        except Exception:
            pass
print(f"  公网 IPv4:   {ip or '获取失败'}")
ptr = "NONE"
if ip:
    try: ptr = socket.gethostbyaddr(ip)[0]
    except Exception: ptr = "NONE"
ptr_low = ptr.lower()
ptr_is_biz = any(k in ptr_low for k in (".biz.", "business", ".corp.", "-static-", "static."))
ptr_is_res = any(k in ptr_low for k in (".res.", "home", "dyn", "dhcp", "pool", "lightspeed", "fios", "cpe.", "cpe-", "hsd1", "cable"))
ptr_tag = "无反解（需结合下方属性判断）" if ptr == "NONE" else ("预警：疑似商宽前缀" if ptr_is_biz else ("住宅宽带特征" if ptr_is_res else "常规反解"))
print(f"  rDNS / PTR:  {ptr}  [{ptr_tag}]")
asn_str = org_str = isp_str = loc = ""
is_dc = is_proxy = is_mobile = None
try:
    req = urllib.request.Request(f"http://ip-api.com/json/{ip}?fields=status,countryCode,regionName,city,isp,org,as,hosting,proxy,mobile", headers={"User-Agent": "CatEacc-ISP-Check/1.0"})
    d = json.loads(urllib.request.urlopen(req, timeout=6).read().decode())
    if d.get("status") == "success":
        asn_str, isp_str, org_str = d.get("as") or "", d.get("isp") or "", d.get("org") or ""
        loc = f"{d.get('countryCode', '')} / {d.get('regionName', '')} / {d.get('city', '')}".strip(" /")
        is_dc, is_proxy, is_mobile = bool(d.get("hosting")), bool(d.get("proxy")), bool(d.get("mobile"))
except Exception:
    pass
if not asn_str and ip:
    try:
        d = json.loads(urllib.request.urlopen(f"https://ipinfo.io/{ip}/json", timeout=5).read().decode())
        asn_str = d.get("org", "")
        loc = loc or f"{d.get('country', '')} / {d.get('region', '')} / {d.get('city', '')}".strip(" /")
    except Exception:
        pass
print(f"  归属地区:    {loc or '未知'}")
print(f"  ASN / 组织:  {asn_str or org_str or '未知'}")
if is_dc is not None:
    print(f"  属性标记:    hosting(机房)={is_dc} | proxy(代理)={is_proxy} | mobile(蜂窝)={is_mobile}")
rdap_net = rdap_range = rdap_org = rdap_cc = rdap_type = rdap_reg = rdap_upd = rdap_rir = ""
if ip:
    try:
        req = urllib.request.Request(f"https://rdap.org/ip/{ip}", headers={"User-Agent": "CatEacc-ISP-Check/1.0", "Accept": "application/rdap+json"})
        rd = json.loads(urllib.request.urlopen(req, timeout=6).read().decode())
        rdap_net = rd.get("name") or ""
        rdap_cc = rd.get("country") or ""
        rdap_type = rd.get("type") or ""
        rdap_rir = rd.get("port43") or ""
        if rd.get("startAddress") and rd.get("endAddress"):
            rdap_range = f"{rd['startAddress']} - {rd['endAddress']}"
        for ev in (rd.get("events") or []):
            act = (ev.get("eventAction") or "").lower()
            dt = str(ev.get("eventDate") or "")[:10]
            if act == "registration" and dt and not rdap_reg: rdap_reg = dt
            elif act == "last changed" and dt and not rdap_upd: rdap_upd = dt
        for ent in (rd.get("entities") or []):
            vc = ent.get("vcardArray")
            if isinstance(vc, list) and len(vc) > 1:
                for it in vc[1]:
                    if isinstance(it, list) and len(it) >= 4 and it[0] == "fn":
                        rdap_org = str(it[3]); break
            if rdap_org: break
    except Exception:
        pass
    if rdap_rir and (not rdap_type or not rdap_org or not rdap_reg):
        try:
            with socket.create_connection((rdap_rir, 43), timeout=3.5) as ws:
                ws.sendall((f"n + {ip}\r\n" if "arin" in rdap_rir.lower() else f"{ip}\r\n").encode())
                chunks = []
                while True:
                    b = ws.recv(4096)
                    if not b: break
                    chunks.append(b)
                    if sum(len(x) for x in chunks) > 32768: break
                for wln in b"".join(chunks).decode("utf-8", errors="ignore").splitlines():
                    if ":" not in wln or wln.startswith(("#", "%")): continue
                    wk, wv = [x.strip() for x in wln.split(":", 1)]
                    wkl = wk.lower()
                    if not rdap_org and wkl in ("orgname", "org-name", "descr", "owner"): rdap_org = wv
                    elif not rdap_type and wkl in ("nettype", "status"): rdap_type = wv
                    elif not rdap_cc and wkl == "country": rdap_cc = wv
                    elif not rdap_reg and wkl in ("regdate", "created"): rdap_reg = wv[:10]
                    elif not rdap_upd and wkl in ("updated", "last-modified"): rdap_upd = wv[:10]
        except Exception:
            pass
print(f"  RDAP 归属:   NetName={rdap_net or '查询超时'} | 组织={rdap_org or '-'} | 段={rdap_range or '-'}")
print(f"  WHOIS 详情:  国家={rdap_cc or '-'} | 类型={rdap_type or '-'} | 注册={rdap_reg or '-'} | 更新={rdap_upd or '-'} | 注册局={rdap_rir or '-'}")
virt = "unknown"
try: virt = subprocess.check_output(["systemd-detect-virt"], text=True, stderr=subprocess.DEVNULL).strip() or "none"
except Exception: pass
hv_b = False
try: hv_b = "hv_balloon" in open("/proc/modules", encoding="utf-8", errors="ignore").read()
except Exception: pass
print(f"  虚拟化环境:  {virt}" + (f" (Hyper-V，hv_balloon={'已加载/建议屏蔽' if hv_b else '未加载'})" if virt == "microsoft" else ""))
smtp_stat = "已封禁/不可达（安全）"
try:
    with socket.create_connection(("gmail-smtp-in.l.google.com", 25), timeout=2.5):
        smtp_stat = "可连出（未封禁，建议封禁出站 TCP 25）"
except Exception:
    pass
print(f"  出站 TCP 25: {smtp_stat}")
print("------------------------------------------------------------------")
comb_org = f"{asn_str} {isp_str} {org_str} {rdap_net} {rdap_org}".lower()
is_gfiber = "google fiber" in comb_org or "as16591" in comb_org
dc_sub_kw = ("cogent", "psinet", "hosting", "datacenter", "data center", "digitalocean", "amazon", "google cloud", "google llc", "oracle", "hetzner", "vultr", "linode", "akamai", "choopa", "colocrossing", "multacom", "zenlayer", "dmit")
dc_word_kw = {"cloud", "server", "vps", "aws", "ovh", "gcp"}
org_words = set(re.findall(r"[a-z0-9]+", comb_org))
looks_dc = (not is_gfiber) and (any(k in comb_org for k in dc_sub_kw) or bool(org_words & dc_word_kw))
asn_toks = {w for w in re.findall(r"[a-z0-9]+", asn_str.lower()) if len(w) >= 4 and not re.match(r"^as\d+$", w)}
is_mismatch = bool(asn_toks and rdap_org and not any(t in f"{rdap_net} {rdap_org}".lower() for t in asn_toks))
if is_dc is True or looks_dc:
    v = "[机房商业 VPS / 骨干网段] 建议作为前置迎宾/中转机（443 REALITY / CF CDN）"
elif is_dc is False and ptr_is_biz:
    v = "[运营商商宽段] 注意：PTR 含商宽特征（.biz / business / static），非纯住宅池"
elif is_dc is False and not is_proxy and ptr_is_res and not is_mismatch:
    v = "[原生住宅家宽] 建议作为后端纯净落地机（方案 1 -> 子模式 3 高位 SS-2022 + 白名单）"
elif is_mismatch:
    v = "[疑似广播 IP / 非原生池] 广播 ASN 与 RDAP 原始注册商不一致且无住宅 PTR"
else:
    v = "[疑似住宅/混合类型] 请结合 RDAP 与 IPinfo 双字段复核"
print(f"  综合建议:    {v}")
print("==================================================================")
ISPPY
        exit 0
        ;;
    6|sni)
        readonly_sni_menu "$SNI_QUERY_ARG"
        ;;
    7|uninstall)
        uninstall_all
        exit 0
        ;;
    8|edit-relay)
        MODE=8
        [ -f "$XRAY_CFG" ] || die '请在线路中转机上运行，当前实例还没有已部署的配置。'
        ;;
    *)
        die "无效编号 ${MODE}，请选择 1 到 8。"
        ;;
esac

if [[ "$AUTO_YES" == 1 && "$MODE" == 1 && "$SUBMODE" != 3 && -n "${HY2_LINK:-}" ]]; then
    configure_hy2_relay "$HY2_LINK"
fi
prepare_installation
if [[ "$MODE" == 8 ]]; then
    select_hy2_outbound
    prompt_hy2_link
fi

echo '[2/3] 生成并校验 Xray 配置。'
install -m 600 /dev/null "$RESULT_FILE"
MODE="$MODE" SUBMODE="$SUBMODE" LISTEN_PORT="$LISTEN_PORT" REALITY_SNI="$REALITY_SNI" \
ENABLE_MLDSA65="$ENABLE_MLDSA65" ENABLE_ANTISTEAL="${ENABLE_ANTISTEAL:-n}" VLESS_ENC_AUTH="${VLESS_ENC_AUTH:-x25519}" CF_DOMAIN="$CF_DOMAIN" ENABLE_RELAY="$ENABLE_RELAY" \
RES_PROTO="${RES_PROTO:-ss}" RES_IP="$RES_IP" RES_PORT="$RES_PORT" RES_USER="${RES_USER:-}" RES_SS_PASS="$RES_SS_PASS" \
HY2_TARGET_JSON="$HY2_TARGET_JSON" HY2_HOST="$HY2_HOST" HY2_PUBLIC_PORT="$HY2_PUBLIC_PORT" HY2_EDIT_TAG="$HY2_EDIT_TAG" \
NODE_PREFIX="${NODE_PREFIX:-}" CLIENT_COUNT="${CLIENT_COUNT:-1}" CLIENT_REMARKS="${CLIENT_REMARKS:-}" \
SERVER_IP="$SERVER_IP" XRAY_BIN="$NEXT_DIR/xray" XRAY_CFG="$NEXT_DIR/config.json" XRAY_LOCATION_ASSET="$NEXT_DIR/assets" \
python3 - << 'GENPY' > "$RESULT_FILE"
import os, json, uuid, secrets, subprocess, urllib.parse, base64, re, ssl, hashlib, ipaddress, sys
os.umask(0o077)

mode = os.environ["MODE"]
submode = os.environ["SUBMODE"]
sni = os.environ["REALITY_SNI"]
use_pq = os.environ.get("ENABLE_MLDSA65", "n").lower() == "y"
use_antisteal = os.environ.get("ENABLE_ANTISTEAL", "n").lower() == "y"
vless_enc_auth = (os.environ.get("VLESS_ENC_AUTH", "x25519") or "x25519").strip().lower()
cf_domain = os.environ["CF_DOMAIN"]
relay_on = os.environ.get("ENABLE_RELAY", "n").lower() == "y"
res_proto = (os.environ.get("RES_PROTO") or "ss").strip().lower()
res_ip = os.environ["RES_IP"].strip()
res_port = os.environ["RES_PORT"].strip()
res_user = os.environ.get("RES_USER", "").strip()
res_pass = os.environ["RES_SS_PASS"].strip()
hy2 = json.loads(os.environ["HY2_TARGET_JSON"] or "null")
node_prefix = os.environ.get("NODE_PREFIX", "").strip()
try:
    client_count = max(1, min(50, int(os.environ.get("CLIENT_COUNT", "1") or "1")))
except Exception:
    client_count = 1
client_remarks_raw = os.environ.get("CLIENT_REMARKS", "").strip()
server_ip = os.environ["SERVER_IP"]
uri_ip = f"[{server_ip}]" if ":" in server_ip and not server_ip.startswith("[") else server_ip
xray_bin = os.environ["XRAY_BIN"]
cfg_path = os.environ["XRAY_CFG"]
meta_path = os.path.join(os.path.dirname(cfg_path), ".client_meta.json")

cfg = json.load(open(cfg_path, encoding="utf-8")) if os.path.exists(cfg_path) else {}

def set_hy2_target(outbound, destination):
    outbound["protocol"] = "hysteria"
    outbound.setdefault("settings", {}).update(
        version=2, address=destination["address"], port=destination["port"],
    )
    stream = outbound.setdefault("streamSettings", {})
    stream.update(network="hysteria", security="tls")
    stream.setdefault("hysteriaSettings", {}).update(version=2, auth=destination["password"])
    tls = stream.setdefault("tlsSettings", {})
    tls.update(serverName=destination["sni"], alpn=["h3"])
    tls.pop("allowInsecure", None)
    if destination["pin"]:
        tls["pinnedPeerCertSha256"] = destination["pin"]
    else:
        tls.pop("pinnedPeerCertSha256", None)
    return outbound

def save_config():
    tmp_cfg = os.path.join(os.path.dirname(cfg_path), "config.new.json")
    with open(tmp_cfg, "w", encoding="utf-8") as file:
        json.dump(cfg, file, indent=2, ensure_ascii=False)
    os.chmod(tmp_cfg, 0o600)
    subprocess.check_call([xray_bin, "run", "-test", "-config", tmp_cfg], stdout=sys.stderr)
    if os.path.exists(cfg_path):
        os.replace(cfg_path, cfg_path + ".bak")
    os.replace(tmp_cfg, cfg_path)

if mode == "8":
    selected = next((
        outbound for outbound in cfg.get("outbounds", [])
        if outbound.get("protocol") == "hysteria" and outbound.get("tag") == os.environ["HY2_EDIT_TAG"]
    ), None)
    if selected is None:
        raise SystemExit("找不到选中的 Hysteria2 出站。")
    previous = json.dumps(selected, sort_keys=True)
    set_hy2_target(selected, hy2)
    if json.dumps(selected, sort_keys=True) == previous:
        print("RESULT_TYPE=HY2_ALREADY_SET")
    else:
        save_config()
        print("RESULT_TYPE=HY2_REPLACED")
    raise SystemExit(0)

port = int(os.environ["LISTEN_PORT"])
meta = json.load(open(meta_path, encoding="utf-8")) if os.path.exists(meta_path) else {}

cfg["log"] = {"access": "none", "error": "", "loglevel": "warning", "dnsLog": False}

def tls_certificate(name):
    return json.loads(subprocess.check_output([xray_bin, "tls", "cert", f"--domain={name}", "--expire=43800h"]))

existing_same_port = [x for x in cfg.get("inbounds", []) if x.get("port") == port]
if any((inbound.get("protocol") == "hysteria") != (mode == "3") for inbound in existing_same_port):
    raise SystemExit("该端口已配置为另一种入站，请为 Hysteria2 选择独立端口。")
reused_inb = None
if existing_same_port and mode in ("1", "2") and not (mode == "1" and submode == "3"):
    cand = existing_same_port[0]
    if cand.get("protocol") == "dokodemo-door":
        _inner_p = cand.get("settings", {}).get("port")
        _inner_list = [x for x in cfg.get("inbounds", []) if x.get("port") == _inner_p and x.get("listen") == "127.0.0.1"]
        if _inner_list:
            cand = _inner_list[0]
    st_ex = cand.get("streamSettings", {})
    want_sec = ("none" if submode == "4" else "reality") if mode == "1" else "tls"
    want_net = ("xhttp" if submode == "1" else "raw") if mode == "1" else "xhttp"
    ex_net = "raw" if st_ex.get("network", "raw") in ("tcp", "raw") else st_ex.get("network")
    ex_is_vlessenc = cand.get("settings", {}).get("decryption", "none") != "none"
    want_vlessenc = (mode == "1" and submode == "4")
    if cand.get("protocol") == "vless" and st_ex.get("security") == want_sec and ex_net == want_net and ex_is_vlessenc == want_vlessenc:
        reused_inb = cand

removed_tags = set()
if reused_inb is None:
    removed_ports = {port}
    for x in existing_same_port:
        if x.get("tag"):
            removed_tags.add(x.get("tag"))
        if x.get("protocol") == "dokodemo-door" and x.get("settings", {}).get("port"):
            removed_ports.add(x["settings"]["port"])
    for x in cfg.get("inbounds", []):
        if x.get("port") in removed_ports and x.get("tag"):
            removed_tags.add(x.get("tag"))
    for rt in removed_tags:
        meta.pop(rt, None)
    inbounds = [x for x in cfg.get("inbounds", []) if x.get("port") not in removed_ports]
else:
    inbounds = list(cfg.get("inbounds", []))

outbounds = [x for x in cfg.get("outbounds", []) if x.get("tag") not in ("direct", "blocked", "direct-loopback")]
outbounds = [
    {"tag": "direct", "protocol": "freedom", "settings": {}, "streamSettings": {"sockopt": {"domainStrategy": "UseIPv4"}}},
] + outbounds

old_rules = cfg.get("routing", {}).get("rules", [])
guard_rules = []
custom_rules = []
legacy_rules = [
    {"type": "field", "outboundTag": "blocked", "ip": ["geoip:private"]},
    {"type": "field", "outboundTag": "blocked", "ip": ["geoip:cn"]},
    {"type": "field", "outboundTag": "blocked", "protocol": ["bittorrent"]},
    {"type": "field", "outboundTag": "blocked", "port": "25"},
    {"type": "field", "outboundTag": "direct", "domain": ["geosite:google"]},
    {"type": "field", "outboundTag": "direct", "domain": ["domain:dl.google.com", "domain:gvt1.com", "domain:gvt2.com"]},
]
for r in old_rules:
    if r in legacy_rules:
        continue
    in_tags = r.get("inboundTag") or []
    if any(str(t).startswith("guard-") for t in in_tags):
        if not (set(in_tags) & removed_tags):
            guard_rules.append(r)
        continue
    custom_rules.append(r)

def rand_suf(n=8):
    return "".join(secrets.choice("abcdefghijklmnopqrstuvwxyz") for _ in range(n))

def make_batch_clients(prefix, flow_val, existing_emails):
    parts = [p.strip() for p in re.split(r"[,，]+", client_remarks_raw) if p.strip()] if client_remarks_raw else []
    res = []
    used = set(existing_emails)
    for i in range(client_count):
        suf = parts[i] if i < len(parts) else rand_suf(8)
        em = f"{prefix}-{suf}" if prefix else suf
        while em in used:
            em = f"{em}-{rand_suf(4)}"
        used.add(em)
        cobj = {"id": str(uuid.uuid4()), "email": em}
        if flow_val:
            cobj["flow"] = flow_val
        res.append(cobj)
    return res

share_link = ""
share_items = []
clash_items = []
loon_items = []
new_client_emails = []
tag = f"in-{port}"

if mode == "3":
    tag = f"hy2-res-{port}"
    hy2_host = os.environ["HY2_HOST"].strip().strip("[]")
    try:
        hy2_host = str(ipaddress.ip_address(hy2_host))
    except ValueError:
        if not re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9.-]{0,251}[a-zA-Z0-9])?", hy2_host) or "." not in hy2_host:
            raise SystemExit("请提供中转机可访问的公网 IP 或域名。") from None
    server_name = "vps-hy2.internal"
    if existing_same_port:
        inbound = existing_same_port[0]
        settings = inbound["settings"]
        password = (settings.get("clients") or settings["users"])[0]["auth"]
        certificate = inbound["streamSettings"]["tlsSettings"]["certificates"][0]
    else:
        password = secrets.token_hex(32)
        certificate = tls_certificate(server_name)
    cert_der = ssl.PEM_cert_to_DER_cert("\n".join(certificate["certificate"]))
    pin = hashlib.sha256(cert_der).hexdigest()
    inbounds.append({
        "tag": tag, "listen": "::" if ":" in hy2_host else "0.0.0.0", "port": port, "protocol": "hysteria",
        "settings": {"version": 2, "clients": [{"auth": password}]},
        "streamSettings": {
            "network": "hysteria", "security": "tls",
            "hysteriaSettings": {"version": 2},
            "tlsSettings": {"alpn": ["h3"], "certificates": [certificate]},
        },
    })
    encoded_host = f"[{hy2_host}]" if ":" in hy2_host else hy2_host
    query = urllib.parse.urlencode({"sni": server_name, "pinSHA256": pin})
    public_port = int(os.environ["HY2_PUBLIC_PORT"])
    share_link = f"hysteria2://{urllib.parse.quote(password, safe='')}@{encoded_host}:{public_port}/?{query}#{tag}"
    meta[tag] = {"hy2_link": share_link}
    print("RESULT_TYPE=RESIDENTIAL_HY2")
elif mode == "1" and submode == "3":
    tag = f"ss-res-{port}"
    ss_pass = base64.b64encode(secrets.token_bytes(32)).decode()
    inbounds.append({
        "tag": tag, "listen": "::", "port": port, "protocol": "shadowsocks",
        "settings": {"method": "2022-blake3-aes-256-gcm", "password": ss_pass, "network": "tcp,udp"},
        "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "routeOnly": True},
    })
    cred = base64.urlsafe_b64encode(f"2022-blake3-aes-256-gcm:{ss_pass}".encode()).decode().rstrip("=")
    share_link = f"ss://{cred}@{uri_ip}:{port}#{urllib.parse.quote(tag)}"
    clash_items.append((tag, f'- {{name: "{tag}", type: ss, server: "{server_ip}", port: {port}, cipher: "2022-blake3-aes-256-gcm", password: "{ss_pass}", udp: true}}'))
    print("RESULT_TYPE=RESIDENTIAL_SS")
    print(f"SS_IP={server_ip}")
    print(f"SS_PORT={port}")
    print(f"SS_PASS={ss_pass}")
elif mode == "1" and submode == "4":
    pre = node_prefix or "VLESS-Encryption"
    if reused_inb is not None:
        tag = reused_inb["tag"]
        ex_ems = {c.get("email", "") for c in reused_inb.get("settings", {}).get("clients", [])}
        batch = make_batch_clients(pre, "", ex_ems)
        reused_inb["settings"].setdefault("clients", []).extend(batch)
        enc_str = meta.get(tag, {}).get("vless_enc", "")
        print("REUSED_EXISTING=1")
    else:
        ve_out = subprocess.check_output([xray_bin, "vlessenc"], text=True)
        pairs = re.findall(r'"decryption":\s*"([^"]+)"\s*"encryption":\s*"([^"]+)"', ve_out)
        if not pairs:
            raise SystemExit("当前 Xray-core 不支持 xray vlessenc，请升级至最新 Xray-core 后重试")
        pick_idx = 1 if (vless_enc_auth == "mlkem768" and len(pairs) > 1) else 0
        dec_str, enc_str = pairs[pick_idx]
        tag = f"vless-enc-{port}"
        batch = make_batch_clients(pre, "", set())
        inbounds.append({
            "tag": tag, "listen": "::", "port": port, "protocol": "vless",
            "settings": {"clients": batch, "decryption": dec_str},
            "streamSettings": {
                "network": "raw", "security": "none",
                "sockopt": {"tcpKeepAliveIdle": 120, "tcpKeepAliveInterval": 20},
            },
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "routeOnly": True},
        })
        meta[tag] = {"vless_enc": enc_str, "vless_enc_auth": "mlkem768" if pick_idx == 1 else "x25519"}
    new_client_emails = [c["email"] for c in batch]
    enc_q = urllib.parse.quote(enc_str, safe=".")
    q = ["type=tcp", f"encryption={enc_q}", "security=none"]
    for c in batch:
        lnk = f"vless://{c['id']}@{uri_ip}:{port}?{'&'.join(q)}#{urllib.parse.quote(c['email'])}"
        share_items.append((c["email"], lnk))
        safe_nm = c["email"].replace('"', '\\"')
        clash_items.append((c["email"], f'- {{name: "{safe_nm}", type: vless, server: "{server_ip}", port: {port}, uuid: "{c["id"]}", udp: true, tls: false, encryption: "{enc_str}"}}'))
    share_link = share_items[0][1] if len(share_items) == 1 else ""
    print("RESULT_TYPE=LINK")
elif mode == "1":
    is_xhttp = (submode == "1")
    flow_val = "" if is_xhttp else "xtls-rprx-vision"
    def_pre = "VLESS-XHTTP-REALITY" if is_xhttp else "VLESS-Vision-REALITY"
    pre = node_prefix or def_pre
    if reused_inb is not None:
        tag = reused_inb["tag"]
        ex_ems = {c.get("email", "") for c in reused_inb.get("settings", {}).get("clients", [])}
        batch = make_batch_clients(pre, flow_val, ex_ems)
        reused_inb["settings"].setdefault("clients", []).extend(batch)
        st = reused_inb.get("streamSettings", {})
        rs = st.get("realitySettings", {})
        sni = (rs.get("serverNames") or [sni])[0]
        sid = (rs.get("shortIds") or [""])[0]
        pub = meta.get(tag, {}).get("pbk", "")
        pq_verify = meta.get(tag, {}).get("pqv", "")
        print("REUSED_EXISTING=1")
    else:
        sid = secrets.token_hex(4)
        out = subprocess.check_output([xray_bin, "x25519"], text=True)
        priv = pub = ""
        for line in out.splitlines():
            if "Private" in line: priv = line.split(":", 1)[1].strip()
            elif "Public" in line or "Password" in line: pub = line.split(":", 1)[1].strip()
        pq_seed = pq_verify = ""
        if use_pq:
            try:
                pq_out = subprocess.check_output([xray_bin, "mldsa65"], text=True, stderr=subprocess.DEVNULL)
                for line in pq_out.splitlines():
                    if "Seed" in line: pq_seed = line.split(":", 1)[1].strip()
                    elif "Verify" in line: pq_verify = line.split(":", 1)[1].strip()
            except Exception:
                pass
        tag = f"vless-{'xhttp' if is_xhttp else 'vision'}-reality-{port}"
        batch = make_batch_clients(pre, flow_val, set())
        reality_cfg = {
            "show": False, "target": f"{sni}:443", "xver": 0, "serverNames": [sni],
            "privateKey": priv, "minClientVer": "1.0.0", "shortIds": [sid],
        }
        if pq_seed:
            reality_cfg["mldsa65Seed"] = pq_seed
        st = {
            "network": "xhttp" if is_xhttp else "raw",
            "security": "reality",
            "realitySettings": reality_cfg,
            "sockopt": {"tcpKeepAliveIdle": 120, "tcpKeepAliveInterval": 20},
        }
        if is_xhttp:
            st["xhttpSettings"] = {"path": "/vless-xhttp", "mode": "auto"}
        if use_antisteal:
            used_ports = {x.get("port") for x in inbounds} | {port}
            inner_port = 4431 if (port == 443 and 4431 not in used_ports) else (10000 + (port % 50000))
            while inner_port in used_ports:
                inner_port += 1
            guard_tag = f"guard-{tag}"
            inbounds.append({
                "tag": guard_tag, "listen": "::", "port": port, "protocol": "dokodemo-door",
                "settings": {"address": "127.0.0.1", "port": inner_port, "network": "tcp"},
                "sniffing": {"enabled": True, "destOverride": ["tls"], "routeOnly": True},
            })
            inbounds.append({
                "tag": tag, "listen": "127.0.0.1", "port": inner_port, "protocol": "vless",
                "settings": {"clients": batch, "decryption": "none"},
                "streamSettings": st,
                "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "routeOnly": True},
            })
            guard_rules.append({"type": "field", "inboundTag": [guard_tag], "domain": [f"full:{sni}"], "outboundTag": "direct-loopback"})
            guard_rules.append({"type": "field", "inboundTag": [guard_tag], "outboundTag": "blocked"})
            meta[tag] = {"pbk": pub, "pqv": pq_verify, "public_port": port, "guard_tag": guard_tag}
        else:
            inbounds.append({
                "tag": tag, "listen": "::", "port": port, "protocol": "vless",
                "settings": {"clients": batch, "decryption": "none"},
                "streamSettings": st,
                "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "routeOnly": True},
            })
            meta[tag] = {"pbk": pub, "pqv": pq_verify}
    new_client_emails = [c["email"] for c in batch]
    q = [f"type={'xhttp' if is_xhttp else 'tcp'}", "encryption=none", "security=reality", f"pbk={pub}", "fp=chrome", f"sni={sni}", f"sid={sid}", "spx=%2F"]
    if is_xhttp: q += ["path=%2Fvless-xhttp", "mode=auto"]
    else: q.append("flow=xtls-rprx-vision")
    if pq_verify: q.append(f"pqv={urllib.parse.quote(pq_verify, safe='')}")
    for c in batch:
        lnk = f"vless://{c['id']}@{uri_ip}:{port}?{'&'.join(q)}#{urllib.parse.quote(c['email'])}"
        share_items.append((c["email"], lnk))
        if not is_xhttp:
            safe_nm = c["email"].replace('"', '\\"')
            clash_items.append((c["email"], f'- {{name: "{safe_nm}", type: vless, server: "{server_ip}", port: {port}, uuid: "{c["id"]}", udp: true, tls: true, flow: xtls-rprx-vision, servername: "{sni}", reality-opts: {{public-key: "{pub}", short-id: "{sid}", support-x25519mlkem768: true}}, client-fingerprint: chrome}}'))
            loon_nm = c["email"].replace('=', '-').replace(',', '-')
            loon_items.append((c["email"], f'{loon_nm} = VLESS, {server_ip}, {port}, "{c["id"]}", transport=tcp, flow=xtls-rprx-vision, public-key="{pub}", short-id={sid}, over-tls=true, sni={sni}, tls-profile=chrome147, udp=true'))
    share_link = share_items[0][1] if len(share_items) == 1 else ""
    print("RESULT_TYPE=LINK")
elif mode == "2":
    pre = node_prefix or "CF-VLESS-XHTTP-TLS"
    if reused_inb is not None:
        tag = reused_inb["tag"]
        ex_ems = {c.get("email", "") for c in reused_inb.get("settings", {}).get("clients", [])}
        batch = make_batch_clients(pre, "", ex_ems)
        reused_inb["settings"].setdefault("clients", []).extend(batch)
        cf_domain = reused_inb.get("streamSettings", {}).get("tlsSettings", {}).get("serverName", cf_domain)
        print("REUSED_EXISTING=1")
    else:
        tag = f"vless-cf-xhttp-{port}"
        batch = make_batch_clients(pre, "", set())
        inbounds.append({
            "tag": tag, "listen": "::", "port": port, "protocol": "vless",
            "settings": {"clients": batch, "decryption": "none"},
            "streamSettings": {
                "network": "xhttp", "security": "tls",
                "xhttpSettings": {"path": "/vless-xhttp", "mode": "packet-up"},
                "tlsSettings": {"serverName": cf_domain, "certificates": [tls_certificate(cf_domain)], "alpn": ["h2", "http/1.1"]},
                "sockopt": {"trustedXForwardedFor": ["CF-Connecting-IP", "X-Forwarded-For"], "tcpKeepAliveIdle": 120, "tcpKeepAliveInterval": 20},
            },
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "routeOnly": True},
        })
        meta[tag] = {"host": cf_domain}
    new_client_emails = [c["email"] for c in batch]
    for c in batch:
        lnk = f"vless://{c['id']}@{cf_domain}:{port}?type=xhttp&path=%2Fvless-xhttp&mode=packet-up&encryption=none&security=tls&sni={cf_domain}&host={cf_domain}&alpn=h2&fp=chrome#{urllib.parse.quote(c['email'])}"
        share_items.append((c["email"], lnk))
    share_link = share_items[0][1] if len(share_items) == 1 else ""
    print("RESULT_TYPE=LINK")

if reused_inb is None:
    stale_in_tags = removed_tags | {tag}
    stale_ob_tags = {f"out-res-{t}" for t in stale_in_tags}
    outbounds = [x for x in outbounds if x.get("tag") not in stale_ob_tags]
    custom_rules = [
        r for r in custom_rules
        if not (set(r.get("inboundTag", [])) & stale_in_tags)
        and r.get("outboundTag") not in stale_ob_tags
    ]

relay_valid = relay_on and (hy2 if res_proto == "hy2" else res_ip and res_port and (res_proto in ("socks", "http") or res_pass))
if relay_valid:
    if reused_inb is not None and new_client_emails:
        ob_tag = f"out-res-u-{port}-{secrets.token_hex(2)}"
    else:
        ob_tag = f"out-res-{tag}"
    if res_proto == "hy2":
        outbounds.append(set_hy2_target({"tag": ob_tag}, hy2))
    elif res_proto in ("socks", "http"):
        srv = {"address": res_ip, "port": int(res_port)}
        if res_user:
            srv["users"] = [{"user": res_user, "pass": res_pass}]
        outbounds.append({"tag": ob_tag, "protocol": res_proto, "settings": {"servers": [srv]}})
    else:
        outbounds.append({
            "tag": ob_tag, "protocol": "shadowsocks",
            "settings": {"servers": [{"address": res_ip, "port": int(res_port), "method": "2022-blake3-aes-256-gcm", "password": res_pass}]},
        })
    if reused_inb is not None and new_client_emails:
        custom_rules.insert(0, {"type": "field", "user": new_client_emails, "outboundTag": ob_tag})
    else:
        custom_rules.insert(0, {"type": "field", "inboundTag": [tag], "outboundTag": ob_tag})

valid_ob_tags = {x.get("tag") for x in outbounds if x.get("tag")}
custom_rules = [r for r in custom_rules if not (str(r.get("outboundTag", "")).startswith("out-res-") and r.get("outboundTag") not in valid_ob_tags)]

if guard_rules:
    outbounds.append({"tag": "direct-loopback", "protocol": "freedom", "settings": {}})
if any(r.get("outboundTag") == "blocked" for r in guard_rules + custom_rules):
    outbounds.append({"tag": "blocked", "protocol": "blackhole", "settings": {}})

cfg["inbounds"] = inbounds
cfg["outbounds"] = outbounds
cfg.setdefault("routing", {}).update(domainStrategy="AsIs", rules=guard_rules + custom_rules)

save_config()
with open(meta_path, "w", encoding="utf-8") as f:
    json.dump(meta, f, indent=2, ensure_ascii=False)
os.chmod(meta_path, 0o600)
for _em, _lnk in share_items:
    print(f"SHARE_LINK_ITEM={_em}|{_lnk}")
for _em, _cy in clash_items:
    print(f"CLASH_YAML_ITEM={_em}|{_cy}")
for _em, _ly in loon_items:
    print(f"LOON_ITEM={_em}|{_ly}")
if share_link:
    print("SHARE_LINK=" + share_link)
GENPY

if grep -Fxq 'RESULT_TYPE=HY2_ALREADY_SET' "$RESULT_FILE"; then
    echo '  该中转已使用这条落地链接。'
    exit 0
fi
activate_installation
echo ""
echo "=================================================================="
echo "  [成功] $XRAY_SERVICE 已校验并启动。"
echo "  配置文件路径: ${XRAY_CFG}（随时可直接手改 JSON）"
if [ -f "$RESULT_FILE" ]; then
    SHARE_URL=$(grep "^SHARE_LINK=" "$RESULT_FILE" | cut -d'=' -f2- || true)
    if grep -q "^RESULT_TYPE=HY2_REPLACED" "$RESULT_FILE"; then
        echo '  已更新所选中转的 Hysteria2 落地，客户端可用现有 VLESS 节点重连。'
    elif grep -q "^RESULT_TYPE=RESIDENTIAL_HY2" "$RESULT_FILE"; then
        echo "  在落地机放行中转机访问 ${LISTEN_PORT}/UDP。下面是带落地机地址的 Hy2 链接，复制给中转机。"
        printf '%s\n' "$SHARE_URL"
    elif grep -q "^RESULT_TYPE=RESIDENTIAL_SS" "$RESULT_FILE"; then
        echo "------------------------------------------------------------------"
        echo "  【家宽落地 SS-2022 中转凭据】（请复制到前置优化机脚本中）："
        grep -E "^SS_(IP|PORT|PASS)=" "$RESULT_FILE" | sed 's/^/  /'
        [ -n "$SHARE_URL" ] && echo "  分享链接: ${SHARE_URL}"
    elif grep -q "^SHARE_LINK_ITEM=" "$RESULT_FILE" || [ -n "$SHARE_URL" ]; then
        echo "------------------------------------------------------------------"
        LINK_COUNT=$(grep -c "^SHARE_LINK_ITEM=" "$RESULT_FILE" 2>/dev/null || echo 0)
        if [ "$LINK_COUNT" -le 1 ]; then
            [ -z "$SHARE_URL" ] && SHARE_URL=$(grep "^SHARE_LINK_ITEM=" "$RESULT_FILE" | head -n 1 | cut -d'|' -f2- || true)
            printf "  ${GREEN}【客户端导入链接】${R}${DIM}（请先关掉客户端顶部总开关再测速！）：${R}\n"
            printf "  ${WHITE}%s${R}\n" "${SHARE_URL}"
            if command -v qrencode >/dev/null 2>&1 && [ -n "$SHARE_URL" ]; then
                if [ "${#SHARE_URL}" -le 512 ]; then
                    printf "  ${CYAN}【手机扫码导入（Shadowrocket / v2rayNG / Stash）】：${R}\n"
                    qrencode -t ANSIUTF8 -m 1 "$SHARE_URL" || true
                else
                    printf "  ${DIM}  [提示] 当前链接较长（ML-KEM-768 全栈后量子密钥），已跳过终端二维码，请直接复制上方链接或 Clash YAML。${R}\n"
                fi
            fi
            if [ "$MODE" = "2" ] && [ -n "$SHARE_URL" ]; then
                CF_OPT_URL="$(printf '%s' "$SHARE_URL" | sed -E "s|@[^:]+:|@${CF_OPT_HOST}:|")-CF%E4%BC%98%E9%80%89"
                printf "\n  ${YELLOW}【CF 优选加速链接（入口: %s，防国内默认免费段超时，直接扫这个更快更稳）】：${R}\n" "${CF_OPT_HOST}"
                printf "  ${GREEN}%s${R}\n" "${CF_OPT_URL}"
                if command -v qrencode >/dev/null 2>&1; then
                    qrencode -t ANSIUTF8 -m 1 "$CF_OPT_URL" || true
                fi
            fi
        else
            printf "  ${GREEN}【本次批量生成 %s 个客户链接】${R}${DIM}（已自动追加至端口 %s，不覆盖原客户）：${R}\n" "${LINK_COUNT}" "${LISTEN_PORT}"
            IDX_L=0
            while IFS='|' read -r _em _url; do
                _em="${_em#SHARE_LINK_ITEM=}"
                [ -z "$_url" ] && continue
                IDX_L=$((IDX_L + 1))
                printf "  ${CYAN}[%d] %s${R}\n  ${WHITE}%s${R}\n" "$IDX_L" "$_em" "$_url"
                if [ "$MODE" = "2" ]; then
                    _opt_url="$(printf '%s' "$_url" | sed -E "s|@[^:]+:|@${CF_OPT_HOST}:|")-CF%E4%BC%98%E9%80%89"
                    printf "  ${GREEN}[%d-CF优选] %s${R}\n" "$IDX_L" "$_opt_url"
                fi
            done < <(grep "^SHARE_LINK_ITEM=" "$RESULT_FILE")
        fi
    fi
    if grep -q "^CLASH_YAML_ITEM=" "$RESULT_FILE"; then
        printf "\n  ${CYAN}【Clash / Mihomo 节点配置（直接复制贴入 proxies，可搭配 vps-clash-runbook 零泄露分流）】：${R}\n"
        while IFS='|' read -r _cem _cy; do
            [ -z "$_cy" ] && continue
            printf "  ${WHITE}%s${R}\n" "$_cy"
        done < <(grep "^CLASH_YAML_ITEM=" "$RESULT_FILE")
    fi
    if grep -q "^LOON_ITEM=" "$RESULT_FILE"; then
        printf "\n  ${CYAN}【Loon 原生节点配置（已适配 Xray v26 REALITY，直接贴入 [Proxy]）】：${R}\n"
        while IFS='|' read -r _lem _ly; do
            [ -z "$_ly" ] && continue
            printf "  ${WHITE}%s${R}\n" "$_ly"
        done < <(grep "^LOON_ITEM=" "$RESULT_FILE")
    fi
    rm -f "$RESULT_FILE"
fi
if [ "$MODE" = "2" ]; then
    echo "------------------------------------------------------------------"
    echo "  【Cloudflare 后台 4 步检查清单（小白照着点）】："
    echo "  1. DNS 添加 A 记录: ${CF_DOMAIN} -> ${SERVER_IP}（务必开启小黄云 Proxied）"
    echo "  2. SSL/TLS 设为: Full（自签证书勿选 Flexible 或 Full Strict，防 525/526）"
    echo "  3. 云厂商安全组放行: TCP ${LISTEN_PORT}（CF 支持 443/2053/2083/2087/2096/8443）"
    echo "  4. 客户端优选提速: 仅改「地址(Address)」为优选 IP/域名，Host 与 SNI 保持 ${CF_DOMAIN} 不变"
fi
echo "------------------------------------------------------------------"
echo '  查看节点：sudo bash pure.sh 4'
echo '  完整卸载：sudo bash pure.sh uninstall'
echo "=================================================================="
