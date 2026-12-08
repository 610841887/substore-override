#!/usr/bin/env bash
# Bind a separate VLESS client to the Hysteria2 landing exit.

decode_hy2_url_value() {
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

hy2_relay_outbound_from_url() {
    local url="$1" authority auth endpoint host port query="" field key value seen="|"
    local sni="" pin="" obfs="" obfs_password="" insecure="0"
    local endpoint_pattern='^(\[[^]]+\]|[^:]+)(:([0-9]+))?$'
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
    auth="$(decode_hy2_url_value "${authority%@*}")" || return 1
    [[ -n "$auth" ]] || return 1
    endpoint="${authority##*@}"
    validate_endpoint_value "$endpoint" && [[ "$endpoint" =~ $endpoint_pattern ]] || return 1
    host="${BASH_REMATCH[1]}"
    host="${host#[}"
    host="${host%]}"
    port="${BASH_REMATCH[3]:-443}"
    validate_port "$port" || return 1

    [[ "$url" != *\?* ]] || query="${url#*\?}"
    IFS='&' read -r -a params <<<"$query"
    for field in "${params[@]}"; do
        key="${field%%=*}"
        [[ "$field" == *=* && "$seen" != *"|$key|"* ]] || return 1
        seen+="$key|"
        value="$(decode_hy2_url_value "${field#*=}")" || return 1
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
        --arg tag "$HY2_RELAY_TAG" --arg address "$host" --argjson port "$((10#$port))" \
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

render_hy2_relay_config() {
    local source="$1" output="$2" outbound="$3" uuid=""
    if ! jq -e --arg tag "$REALITY_TAG" '
        any(.inbounds[]?; .tag == $tag and .protocol == "vless" and .streamSettings.security == "reality" and
                         ((.settings.clients // []) | length > 0))
    ' "$source" >/dev/null; then
        err "[Hy2 中转] 请先安装带客户端的 VLESS TCP REALITY 入口。"
        return 1
    fi
    if ! jq -e --arg tag "$REALITY_TAG" --arg out "$HY2_RELAY_TAG" --arg user "$HY2_RELAY_USER" '
        (any(.outbounds[]?; .tag == $out) and
         (any(.outbounds[]?; .tag == $out and .protocol == "hysteria") and
          any(.routing.rules[]?; .outboundTag == $out and .inboundTag == [$tag] and .user == [$user]) | not)) | not
    ' "$source" >/dev/null; then
        err "[Hy2 中转] 配置已使用同名出站。"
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
        info "[Hy2 中转] 落地链接与当前配置一致。"
        return 0
    fi
    validate_config_file "$candidate" &&
        publish_deployment_file "$candidate" "$CONFIG_FILE" 600 &&
        restart_deployment_service
}

print_hy2_relay_result() {
    local client uuid flow target link yaml
    [[ -f "$CONFIG_FILE" ]] || return 0
    client="$(jq -c --arg tag "$REALITY_TAG" --arg user "$HY2_RELAY_USER" '
        first(.inbounds[]? | select(.tag == $tag).settings.clients[]? | select(.email == $user)) // empty
    ' "$CONFIG_FILE")" || return 1
    [[ -n "$client" ]] || return 0
    uuid="$(jq -r '.id' <<<"$client")"
    flow="$(jq -r '.flow // "none"' <<<"$client")"
    target="$(jq -r --arg tag "$HY2_RELAY_TAG" '
        first(.outbounds[]? | select(.tag == $tag).settings | "\(.address) UDP \(.port)") // empty
    ' "$CONFIG_FILE")"
    [[ -n "$target" ]] || return 0
    link="$(build_reality_share_link "$uuid" "Xray-Reality-Hy2" uri "$flow")" || return 1
    yaml="$(build_reality_share_link "$uuid" "Xray-Reality-Hy2" yaml "$flow")" || return 1
    printf '\nHy2 落地地址: %s\n家宽中转 VLESS: %s\nMihomo YAML（家宽中转）:\n%s\n' "$target" "$link" "$yaml"
}

run_hy2_relay_command() {
    local action="${1:-show}" url HY2_RELAY_OUTBOUND
    if [[ $# -gt 1 ]]; then
        err "用法: ike-relay hy2-relay set|show"
        return 1
    fi
    case "$action" in
        show)
            print_reality_result show
            ;;
        set)
            command -v jq >/dev/null || install_dependencies || return 1
            if [[ -t 0 ]]; then
                read -rs -p "粘贴落地机的 Hy2 链接并回车（凭据不回显）: " url || return 1
                printf '\n'
            else
                IFS= read -r url || [[ -n "$url" ]] || return 1
            fi
            HY2_RELAY_OUTBOUND="$(hy2_relay_outbound_from_url "$url")" || {
                err "[Hy2 中转] 需要固定 UDP 端口的 Hy2 链接。自签证书链接请包含 pinSHA256，支持 Salamander。"
                return 1
            }
            unset url
            if inbound_exists "$REALITY_TAG"; then
                if ! jq -e --arg key "$REALITY_STATE_KEY" '.[$key].uuid | strings | length > 0' "$STATE_FILE" >/dev/null 2>&1; then
                    err "[Hy2 中转] 找不到脚本管理的 REALITY 客户端记录。"
                    return 1
                fi
                check_xray_service_ownership && run_deployment_transaction deploy_hy2_relay "$HY2_RELAY_OUTBOUND" || return 1
                print_reality_result show
            else
                prepare_system && configure_reality interactive && install_reality
            fi
            ;;
        *)
            err "用法: ike-relay hy2-relay set|show"
            return 1
            ;;
    esac
}
