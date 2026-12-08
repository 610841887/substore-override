#!/usr/bin/env bash
# Bind a separate VLESS client to a Hy2 or Shadowsocks landing.

decode_relay_url_value() {
    local value="$1" decoded="" hex byte
    while [[ "$value" == *%* ]]; do
        decoded+="${value%%\%*}"
        value="${value#*\%}"
        hex="${value:0:2}"
        [[ "$hex" =~ ^[[:xdigit:]]{2}$ && "$hex" != "00" ]] || return 1
        printf -v byte '%b' "\\x$hex"
        decoded+="$byte"
        value="${value:2}"
    done
    decoded+="$value"
    [[ ! "$decoded" =~ [[:cntrl:]] ]] || return 1
    printf '%s' "$decoded"
}

split_relay_endpoint() {
    local endpoint="$1" default_port="${2:-}" host port
    local endpoint_pattern='^(\[[^]]+\]|[^:]+)(:([0-9]+))?$'
    validate_endpoint_value "$endpoint" && [[ "$endpoint" =~ $endpoint_pattern ]] || return 1
    host="${BASH_REMATCH[1]}"
    host="${host#[}"
    host="${host%]}"
    port="${BASH_REMATCH[3]:-$default_port}"
    validate_port "$port" || return 1
    printf '%s\t%d' "$host" "$((10#$port))"
}

hy2_relay_outbound_from_url() {
    local url="$1" authority auth endpoint host port query="" field key value seen="|"
    local sni="" pin="" obfs="" obfs_password="" insecure="0"
    local -a params=()

    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    case "$url" in
        hy2://* | hysteria2://*) url="${url#*://}" ;;
        *) return 1 ;;
    esac
    url="${url%%#*}"
    [[ ! "$url" =~ [[:space:][:cntrl:]] ]] || return 1
    authority="${url%%\?*}"
    authority="${authority%/}"
    [[ "$authority" == *@* && "$authority" != */* ]] || return 1
    auth="$(decode_relay_url_value "${authority%@*}")" || return 1
    [[ -n "$auth" ]] || return 1
    endpoint="$(split_relay_endpoint "${authority##*@}" 443)" || return 1
    IFS=$'\t' read -r host port <<<"$endpoint"

    [[ "$url" != *\?* ]] || query="${url#*\?}"
    IFS='&' read -r -a params <<<"$query"
    for field in "${params[@]}"; do
        key="${field%%=*}"
        [[ "$field" == *=* && "$seen" != *"|$key|"* ]] || return 1
        seen+="$key|"
        value="$(decode_relay_url_value "${field#*=}")" || return 1
        case "$key" in
            sni) sni="$value" ;;
            pinSHA256) pin="${value//:/}" ;;
            obfs) obfs="$value" ;;
            obfs-password) obfs_password="$value" ;;
            insecure) insecure="$value" ;;
            alpn) [[ "$value" == "h3" ]] || return 1 ;;
            *) return 1 ;;
        esac
    done
    sni="${sni:-$host}"
    is_valid_endpoint_hostname "$sni" || is_valid_ipv6 "$sni" || return 1
    [[ -z "$pin" || "$pin" =~ ^[[:xdigit:]]{64}$ ]] || return 1
    case "$insecure" in
        0|false) ;;
        1|true) [[ -n "$pin" ]] || return 1 ;;
        *) return 1 ;;
    esac
    [[ -z "$obfs" && -z "$obfs_password" || "$obfs" == "salamander" && -n "$obfs_password" ]] || return 1

    HY2_RELAY_AUTH="$auth" HY2_RELAY_OBFS_PASSWORD="$obfs_password" jq -cn \
        --arg tag "$HY2_RELAY_TAG" --arg address "$host" --argjson port "$port" \
        --arg sni "$sni" --arg pin "$pin" --arg obfs "$obfs" '
        {tag: $tag, protocol: "hysteria", settings: {version: 2, address: $address, port: $port},
         streamSettings: {
            network: "hysteria", security: "tls",
            hysteriaSettings: {version: 2, auth: env.HY2_RELAY_AUTH},
            tlsSettings: ({serverName: $sni, alpn: ["h3"]} +
                         if $pin == "" then {} else {pinnedPeerCertSha256: $pin} end)
         }} |
        if $obfs == "" then . else
          .streamSettings.finalmask.udp = [{type: $obfs, settings: {password: env.HY2_RELAY_OBFS_PASSWORD}}]
        end'
}

decode_ss_base64() {
    [[ "$1" =~ ^[A-Za-z0-9_+/-]+={0,2}$ ]] || return 1
    printf '%s\n' "$1" | jq -Rre '
      (gsub("-"; "+") | gsub("_"; "/") | sub("=+$"; "")) as $encoded |
      ($encoded | @base64d) |
      select((@base64 | sub("=+$"; "")) == $encoded and (test("[[:cntrl:]]") | not))
    ' 2>/dev/null
}

ss_relay_outbound_from_url() {
    local authority="${1#ss://}" credentials endpoint host port method password
    [[ "$1" == ss://* ]] || return 1
    authority="${authority%%#*}"
    authority="${authority%\?}"
    [[ "$authority" != *\?* && ! "$authority" =~ [[:space:][:cntrl:]] ]] || return 1
    if [[ "$authority" == *@* ]]; then
        authority="${authority%/}"
        credentials="$(decode_relay_url_value "${authority%@*}")" || return 1
        if [[ "$credentials" != *:* ]]; then
            credentials="$(decode_ss_base64 "$credentials")" || return 1
        fi
    else
        authority="$(decode_ss_base64 "$authority")" || return 1
        credentials="${authority%@*}"
    fi
    [[ "$authority" == *@* && "$credentials" == *:* ]] || return 1
    endpoint="$(split_relay_endpoint "${authority##*@}")" || return 1
    IFS=$'\t' read -r host port <<<"$endpoint"
    method="${credentials%%:*}"
    password="${credentials#*:}"
    [[ -n "$password" ]] || return 1
    case "$method" in
        2022-blake3-aes-128-gcm | 2022-blake3-aes-256-gcm | 2022-blake3-chacha20-poly1305 | \
        aes-128-gcm | aes-256-gcm | chacha20-poly1305 | chacha20-ietf-poly1305 | \
        xchacha20-poly1305 | xchacha20-ietf-poly1305) ;;
        *) return 1 ;;
    esac
    SS_RELAY_PASSWORD="$password" jq -cn --arg tag "$HY2_RELAY_TAG" \
        --arg address "$host" --argjson port "$port" --arg method "$method" '
      {tag: $tag, protocol: "shadowsocks",
       settings: {address: $address, port: $port, method: $method, password: env.SS_RELAY_PASSWORD}}
    '
}

render_hy2_relay_config() {
    local source="$1" output="$2" outbound="$3" uuid=""
    if ! jq -e --arg tag "$REALITY_TAG" '
        any(.inbounds[]?; .tag == $tag and .protocol == "vless" and .streamSettings.security == "reality" and
                         ((.settings.clients // []) | length > 0))
    ' "$source" >/dev/null; then
        err "[落地中转] 请先安装带客户端的 VLESS TCP REALITY 入口。"
        return 1
    fi
    if ! jq -e --arg tag "$REALITY_TAG" --arg out "$HY2_RELAY_TAG" --arg user "$HY2_RELAY_USER" '
        (any(.outbounds[]?; .tag == $out) and
         (any(.outbounds[]?; .tag == $out and (.protocol == "hysteria" or .protocol == "shadowsocks")) and
          any(.routing.rules[]?; .outboundTag == $out and .inboundTag == [$tag] and .user == [$user]) | not)) | not
    ' "$source" >/dev/null; then
        err "[落地中转] 配置已使用同名出站。"
        return 1
    fi
    if ! jq -e --arg tag "$REALITY_TAG" --arg user "$HY2_RELAY_USER" '
        any(.inbounds[] | select(.tag == $tag).settings.clients[]; .email == $user)
    ' "$source" >/dev/null; then
        uuid="$(generate_uuid)" || return 1
    fi
    jq --arg tag "$REALITY_TAG" --arg out "$HY2_RELAY_TAG" --arg user "$HY2_RELAY_USER" --arg uuid "$uuid" \
        --slurpfile landing <(printf '%s\n' "$outbound") '
        .outbounds = ((.outbounds // []) | map(select(.tag != $out))) + $landing |
        if $uuid == "" then . else
          (.inbounds[] | select(.tag == $tag).settings.clients) |=
            . + [(.[0] | {id: $uuid, email: $user} + if .flow then {flow} else {} end)]
        end |
        {type: "field", inboundTag: [$tag], user: [$user], outboundTag: $out} as $rule |
        .routing.rules = ([$rule] + ((.routing.rules // []) | map(select(. != $rule))))
    ' "$source" >"$output"
}

deploy_hy2_relay() {
    local candidate="$DEPLOYMENT_DIR/config.json"
    render_hy2_relay_config "$CONFIG_FILE" "$candidate" "$1" || return 1
    if cmp -s "$CONFIG_FILE" "$candidate"; then
        info "[落地中转] 落地链接与当前配置一致。"
        return 0
    fi
    validate_config_file "$candidate" &&
        publish_deployment_file "$candidate" "$CONFIG_FILE" 600 &&
        restart_deployment_service
}

print_hy2_relay_result() {
    local client uuid flow target protocol address link yaml
    [[ -f "$CONFIG_FILE" ]] || return 0
    client="$(jq -c --arg tag "$REALITY_TAG" --arg user "$HY2_RELAY_USER" '
        first(.inbounds[]? | select(.tag == $tag).settings.clients[]? | select(.email == $user)) // empty
    ' "$CONFIG_FILE")" || return 1
    [[ -n "$client" ]] || return 0
    uuid="$(jq -r '.id' <<<"$client")"
    flow="$(jq -r '.flow // "none"' <<<"$client")"
    target="$(jq -r --arg tag "$HY2_RELAY_TAG" '
        first(.outbounds[]? | select(.tag == $tag) |
            if .protocol == "hysteria" then ["Hy2", "\(.settings.address) UDP \(.settings.port)"]
            elif .protocol == "shadowsocks" then ["SS", "\(.settings.address) TCP/UDP \(.settings.port)"]
            else empty end | @tsv) // empty
    ' "$CONFIG_FILE")" || return 1
    [[ -n "$target" ]] || return 0
    IFS=$'\t' read -r protocol address <<<"$target"
    link="$(build_reality_share_link "$uuid" "Xray-Reality-$protocol" uri "$flow")" || return 1
    yaml="$(build_reality_share_link "$uuid" "Xray-Reality-$protocol" yaml "$flow")" || return 1
    printf '\n%s 落地地址: %s\n家宽中转 VLESS: %s\nMihomo YAML（家宽中转）:\n%s\n' "$protocol" "$address" "$link" "$yaml"
}

run_hy2_relay_command() {
    local action="${1:-show}" url HY2_RELAY_OUTBOUND
    if [[ $# -gt 1 ]]; then
        err "用法: ike-relay relay set|show"
        return 1
    fi
    case "$action" in
        show)
            print_reality_result show
            ;;
        set)
            command -v jq >/dev/null || install_dependencies || return 1
            if [[ -t 0 ]]; then
                read -rs -p "粘贴落地机的 SS 或 Hy2 链接并回车（凭据不回显）: " url || return 1
                printf '\n'
            else
                IFS= read -r url || [[ -n "$url" ]] || return 1
            fi
            url="${url#"${url%%[![:space:]]*}"}"
            url="${url%"${url##*[![:space:]]}"}"
            case "$url" in
                ss://*)
                    HY2_RELAY_OUTBOUND="$(ss_relay_outbound_from_url "$url")" || {
                        err "[SS 中转] 需要含有效密码、加密方式和端口的 SS 链接（无传输插件）。"
                        return 1
                    }
                    ;;
                hy2://* | hysteria2://*)
                    HY2_RELAY_OUTBOUND="$(hy2_relay_outbound_from_url "$url")" || {
                        err "[Hy2 中转] 需要固定 UDP 端口的 Hy2 链接。自签证书链接请包含 pinSHA256，支持 Salamander。"
                        return 1
                    }
                    ;;
                *)
                    err "[落地中转] 请粘贴 ss://、hysteria2:// 或 hy2:// 链接。"
                    return 1
                    ;;
            esac
            unset url
            if inbound_exists "$REALITY_TAG"; then
                if ! jq -e --arg key "$REALITY_STATE_KEY" '.[$key].uuid | strings | length > 0' "$STATE_FILE" >/dev/null 2>&1; then
                    err "[落地中转] 找不到脚本管理的 REALITY 客户端记录。"
                    return 1
                fi
                check_xray_service_ownership && run_deployment_transaction deploy_hy2_relay "$HY2_RELAY_OUTBOUND" || return 1
                print_reality_result show
            else
                prepare_system && configure_reality interactive && install_reality
            fi
            ;;
        *)
            err "用法: ike-relay relay set|show"
            return 1
            ;;
    esac
}
