#!/usr/bin/env bash
set -euo pipefail

readonly xray_version=v26.11.9
readonly install_root=/usr/local/lib/vps-hy2-relay
readonly systemd_dir=/etc/systemd/system
readonly cert_name=vps-hy2.internal
readonly vision_flow=xtls-rprx-vision

usage() {
    cat <<'EOF'
用法：sudo bash vps-hy2-relay.sh landing|relay

  landing  在家宽 VPS 部署 Hysteria2 入站和直出
  relay    在线路 VPS 部署 VLESS + REALITY 入站和 Hysteria2 出站

先运行 landing，再把输出的连接参数粘贴给 relay。
支持 Linux x86_64 / aarch64，需 systemd 247+、curl、openssl、unzip、flock 和 ss。
EOF
}

die() {
    printf '部署失败：%s\n' "$*" >&2
    exit 1
}

domain_name() {
    local name=${1%.}
    local pattern='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
    [[ ${#name} -le 253 && $name =~ $pattern ]] || die '请输入有效的域名。'
    printf '%s\n' "$name" | tr 'A-Z' 'a-z'
}

ipv4_or_domain() {
    local address=$1 first second third fourth segment
    if [[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        IFS=. read -r first second third fourth <<< "$address"
        for segment in "$first" "$second" "$third" "$fourth"; do
            (( 10#$segment <= 255 )) || die '请输入有效的 IPv4 地址。'
        done
        printf '%d.%d.%d.%d\n' "$((10#$first))" "$((10#$second))" "$((10#$third))" "$((10#$fourth))"
    else
        domain_name "$address"
    fi
}

port_number() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )) || die '端口必须是 1 到 65535 的整数。'
    printf '%d\n' "$((10#$1))"
}

parse_landing_details() {
    local address port password fingerprint extra
    read -r address port password fingerprint extra <<< "$1"
    [[ -z $extra && $password =~ ^[0-9a-f]{64}$ && $fingerprint =~ ^[0-9a-f]{64}$ ]] ||
        die '请粘贴落地机输出的完整连接参数。'
    address=$(ipv4_or_domain "$address") || return
    port=$(port_number "$port") || return
    printf '%s %s %s %s\n' "$address" "$port" "$password" "$fingerprint"
}

download_xray() {
    local stage=$1 asset expected actual
    case $(uname -m) in
        x86_64)
            asset=Xray-linux-64.zip
            expected=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82
            ;;
        aarch64)
            asset=Xray-linux-arm64-v8a.zip
            expected=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be
            ;;
        *) die '支持 x86_64 或 aarch64 架构。' ;;
    esac
    printf '正在下载 Xray %s 并核对 SHA-256。\n' "$xray_version"
    curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 10 --max-time 120 \
        -o "$stage/$asset" "https://github.com/XTLS/Xray-core/releases/download/$xray_version/$asset"
    actual=$(openssl dgst -sha256 -r "$stage/$asset")
    [[ ${actual%% *} == "$expected" ]] || die 'Xray 下载文件的 SHA-256 校验失败。'
    unzip -p "$stage/$asset" xray > "$stage/xray"
    chmod 0755 "$stage/xray"
    rm -- "$stage/$asset"
}

verify_reality_target() {
    local name=$1 result
    if ! result=$(timeout 12 openssl s_client -connect "$name:443" -servername "$name" -tls1_3 -alpn h2 \
        -verify_return_error -verify_hostname "$name" </dev/null 2>&1) || [[ $result != *'ALPN protocol: h2'* ]]; then
        die "$name 无法通过 TLS 1.3 和 HTTP/2 检查，请换一个中转机可访问的域名。"
    fi
}

pem_json() {
    # Xray-generated PEM contains only headers and base64.
    awk 'BEGIN { printf "[" } { printf "%s\"%s\"", (NR > 1 ? "," : ""), $0 } END { print "]" }' "$1"
}

landing_config() {
    local stage=$1 address=$2 listen_port=$3 public_port=$4 password fingerprint certificate key
    "$stage/xray" tls cert "--domain=$cert_name" --expire=43800h "--file=$stage/hy2" >/dev/null
    password=$(openssl rand -hex 32)
    fingerprint=$(openssl x509 -in "$stage/hy2.crt" -outform DER | openssl dgst -sha256 -r)
    fingerprint=${fingerprint%% *}
    [[ $fingerprint =~ ^[0-9a-f]{64}$ ]] || die '无法生成落地证书指纹。'
    certificate=$(pem_json "$stage/hy2.crt")
    key=$(pem_json "$stage/hy2.key")
    cat > "$stage/config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "0.0.0.0", "port": $listen_port, "protocol": "hysteria",
    "settings": {"version": 2, "clients": [{"auth": "$password"}]},
    "streamSettings": {
      "network": "hysteria", "security": "tls",
      "hysteriaSettings": {"version": 2},
      "tlsSettings": {"alpn": ["h3"], "certificates": [{"certificate": $certificate, "key": $key}]}
    }
  }],
  "outbounds": [{"protocol": "freedom"}]
}
EOF
    rm -- "$stage/hy2.crt" "$stage/hy2.key"
    printf '落地机放行来自中转机出口 IP 的 %s/UDP。\n复制下一行给中转机脚本：\n%s %s %s %s\n' \
        "$listen_port" "$address" "$public_port" "$password" "$fingerprint" > "$stage/connection.txt"
}

relay_config() {
    local stage=$1 address=$2 listen_port=$3 public_port=$4 reality_name=$5 details=$6
    local landing_address landing_port password fingerprint keys private_key public_key client_id short_id
    read -r landing_address landing_port password fingerprint <<< "$details"
    keys=$("$stage/xray" x25519)
    private_key=$(sed -nE 's/^PrivateKey:[[:space:]]*([A-Za-z0-9_-]{43})[[:space:]]*$/\1/p' <<< "$keys")
    public_key=$(sed -nE 's/^(Password( \(PublicKey\))?|PublicKey):[[:space:]]*([A-Za-z0-9_-]{43})[[:space:]]*$/\3/p' <<< "$keys")
    [[ $private_key =~ ^[A-Za-z0-9_-]{43}$ && $public_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die '无法解析 Xray 生成的 REALITY 密钥。'
    client_id=$("$stage/xray" uuid)
    [[ $client_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || die '无法生成 VLESS UUID。'
    short_id=$(openssl rand -hex 8)
    cat > "$stage/config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "0.0.0.0", "port": $listen_port, "protocol": "vless",
    "settings": {"decryption": "none", "clients": [{"id": "$client_id", "flow": "$vision_flow"}]},
    "streamSettings": {
      "network": "raw", "security": "reality",
      "realitySettings": {
        "target": "$reality_name:443", "serverNames": ["$reality_name"],
        "privateKey": "$private_key", "shortIds": ["$short_id"]
      }
    }
  }],
  "outbounds": [{
    "protocol": "hysteria", "settings": {"version": 2, "address": "$landing_address", "port": $landing_port},
    "streamSettings": {
      "network": "hysteria", "security": "tls",
      "hysteriaSettings": {"version": 2, "auth": "$password"},
      "tlsSettings": {"alpn": ["h3"], "serverName": "$cert_name", "pinnedPeerCertSha256": "$fingerprint"}
    }
  }]
}
EOF
    printf '中转机放行客户端访问 %s/TCP。\n将下一行导入客户端：\n' "$listen_port" > "$stage/connection.txt"
    printf 'vless://%s@%s:%s?encryption=none&security=reality&type=tcp&flow=%s&sni=%s&fp=chrome&pbk=%s&sid=%s#VLESS-Hy2\n' \
        "$client_id" "$address" "$public_port" "$vision_flow" "$reality_name" "$public_key" "$short_id" >> "$stage/connection.txt"
}

write_unit() {
    cat <<EOF
[Unit]
Description=VPS Hysteria2 proxy ($role)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
LoadCredential=config.json:$destination/config.json
ExecStart=$destination/xray run -config %d/config.json
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
EOF
}

cleanup() {
    local status=$?
    if (( status != 0 && ! ready )); then
        if (( unit_created )); then
            if systemctl disable --now "$unit_name"; then
                rm -f -- "$unit_path"
                systemctl daemon-reload || true
            else
                printf '请检查 %s，部署文件保存在 %s。\n' "$unit_name" "$destination" >&2
                installed=0
            fi
        fi
        if (( installed )); then rm -rf -- "$destination"; fi
    fi
    if [[ -n $unit_tmp ]]; then rm -f -- "$unit_tmp"; fi
    rm -rf -- "$work"
}

wait_for_listener() {
    local port=$1 flags=$2 attempt pid sockets
    for (( attempt = 0; attempt < 20; attempt++ )); do
        pid=$(systemctl show -p MainPID --value "$unit_name")
        sockets=$(ss "$flags" "sport = :$port")
        if [[ $pid =~ ^[1-9][0-9]*$ && $sockets == *"pid=$pid,"* ]]; then return; fi
        sleep 0.25
    done
    die "$unit_name 未能监听端口 $port，可用 journalctl -u $unit_name 查看日志。"
}

show_details() {
    printf '服务 %s ' "$unit_name"
    systemctl is-active "$unit_name" || true
    cat "$destination/connection.txt"
    printf '连接信息保存在 %s/connection.txt，请妥善保管。\n' "$destination"
}

deploy() {
    local protocol=$1 flags=$2 load_state address listen_port public_port sockets details reality_name stage
    if [[ -e $unit_path || -L $unit_path || -e $destination || -L $destination ]]; then
        [[ -f $unit_path && -f $destination/connection.txt ]] || die "请先检查已有的 $destination 和 $unit_path。"
        show_details
        return
    fi
    load_state=$(systemctl show -p LoadState --value "$unit_name" || true)
    [[ $load_state == not-found ]] || die "无法确认服务名 $unit_name 可用。"

    read -rp '本机供对端访问的公网 IPv4 或域名：' address
    address=$(ipv4_or_domain "$address")
    read -rp "本机监听端口 [8443/$protocol]：" listen_port
    listen_port=$(port_number "${listen_port:-8443}")
    read -rp "公网端口 [$listen_port]：" public_port
    public_port=$(port_number "${public_port:-$listen_port}")
    sockets=$(ss "$flags" "sport = :$listen_port")
    [[ -z $sockets ]] || die "$listen_port/$protocol 已被占用，请选另一个端口。"

    if [[ $role == relay ]]; then
        read -rsp '粘贴落地机输出的一行连接参数：' details
        printf '\n'
        details=$(parse_landing_details "$details")
        read -rp 'REALITY 目标域名 [addons.mozilla.org]：' reality_name
        reality_name=$(domain_name "${reality_name:-addons.mozilla.org}")
        verify_reality_target "$reality_name"
    fi

    work=$(mktemp -d "$install_root/.install.XXXXXXXX")
    stage=$work/$role
    unit_tmp= installed=0 unit_created=0 ready=0
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    umask 077
    mkdir -m 0755 "$stage"
    download_xray "$stage"
    if [[ $role == landing ]]; then
        landing_config "$stage" "$address" "$listen_port" "$public_port"
    else
        relay_config "$stage" "$address" "$listen_port" "$public_port" "$reality_name" "$details"
    fi
    "$stage/xray" run -test -config "$stage/config.json"

    unit_tmp=$(mktemp "$systemd_dir/.vps-hy2-$role.XXXXXXXX")
    write_unit > "$unit_tmp"
    chmod 0644 "$unit_tmp"
    mv -T -- "$stage" "$destination"
    installed=1
    ln -T -- "$unit_tmp" "$unit_path"
    unit_created=1
    systemctl daemon-reload
    systemctl enable --now "$unit_name"
    wait_for_listener "$listen_port" "$flags"
    ready=1
    show_details
}

main() {
    local command_name version dir_owner dir_mode
    case ${1:-} in
        -h|--help) usage; return ;;
        landing|relay) role=$1 ;;
        *) usage >&2; exit 2 ;;
    esac
    [[ $# -eq 1 ]] || die '请只指定一个角色。'
    [[ $EUID -eq 0 && $(uname -s) == Linux ]] || die '请在 Linux VPS 上使用 sudo 运行。'
    for command_name in curl openssl unzip flock ss systemctl timeout; do
        command -v "$command_name" >/dev/null || die "需要安装 $command_name。"
    done
    [[ -d /run/systemd/system ]] || die '需要 systemd 管理服务。'
    version=$(systemctl --version)
    [[ $version =~ ^systemd[[:space:]]+([0-9]+) ]] && (( BASH_REMATCH[1] >= 247 )) || die '需要 systemd 247 或更新版本。'

    umask 022
    mkdir -p -- "$install_root"
    read -r dir_owner dir_mode <<< "$(stat -c '%u %a' -- "$install_root")"
    [[ ! -L $install_root && $dir_owner == 0 ]] && (( !(8#$dir_mode & 022) )) ||
        die "$install_root 必须属于 root 且仅 root 可写。"
    exec 9>> "$install_root/.install.lock"
    flock -n 9 || die '已有其他部署正在运行。'

    destination=$install_root/$role
    unit_name=vps-hy2-$role.service
    unit_path=$systemd_dir/$unit_name
    if [[ $role == landing ]]; then deploy UDP -Hlunp; else deploy TCP -Hltnp; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
