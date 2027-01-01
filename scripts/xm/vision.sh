#!/usr/bin/env bash
# 可选直连入站，独立 TCP 端口，复用主节点的证书、UUID 与路由。
vision_help() {
    echo "用法：xm vision 或 xm 10，子命令 status | enable [端口] | link | disable"
    echo "需要原生直连 TLS 节点。默认 9443/tcp，启用或修改端口会重载运行中的 Xray。"
}

vision_port() {
    jq -r '.inbounds[] | select(.tag == "vision-in") | .port' "$CONFIG" 2>/dev/null | tr -d '\r'
}

vision_build_share_uri() {
    local ip="${1:-}" no_ech="${2:-0}" id port cert sni addr keys cfg ech_qs=""
    IFS=$'\t' read -r id port cert keys < <(jq -r '
        .inbounds[] | select(.tag == "vision-in")
        | [.settings.clients[0].id, .port, .streamSettings.tlsSettings.certificates[0].certificateFile, (.streamSettings.tlsSettings.echServerKeys // "")]
        | @tsv' "$CONFIG" | tr -d '\r') || return 1
    sni=$(extract_sni_from_cert "$cert") || return 1
    [[ "$sni" == \*.* ]] && sni="www.${sni#*.}"
    [ -n "$sni" ] || return 1
    if is_bare_ip_literal "$sni"; then
        ip="$sni"
    elif ! is_bare_ip_literal "$ip"; then
        ip=$(fetch_public_ip)
    fi
    if is_bare_ip_literal "$ip" && [ "$ip" != 127.0.0.1 ]; then
        addr=$(format_host_for_url "$ip")
    elif is_bare_ip_literal "$sni" || [[ "$sni" =~ ^[A-Za-z0-9.-]+$ ]]; then
        addr=$(format_host_for_url "$sni")
    else
        return 1
    fi
    if [ "$no_ech" != 1 ] && [ -n "$keys" ] && ! is_bare_ip_literal "$sni"; then
        cfg=$(ech_derive_config_list "$keys") || return 1
        [ -n "$cfg" ] || return 1
        ech_qs="&ech=$(_core_uri_encode "$cfg")"
    fi
    printf 'vless://%s@%s:%s?encryption=none&security=tls&type=tcp&flow=xtls-rprx-vision&fp=chrome&sni=%s%s#VLESS-TLS-Vision\n' \
        "$id" "$addr" "$port" "$(_core_uri_encode "$sni")" "$ech_qs"
}

_vision_render() {
    local source_cfg="${2:-$CONFIG}"
    local mode="${MIGRATE_VISION_ECH_MODE:-${VISION_ECH_MODE:-follow}}" key="${MIGRATE_VISION_ECH_KEYS:-}"
    if [ "$mode" = on ] && [ -z "$key" ] && [ "$1" != 0 ]; then
        key=$(jq -r '.inbounds[] | select(.tag=="vision-in") | .streamSettings.tlsSettings.echServerKeys // empty' "$source_cfg" | tr -d '\r')
        if [ -z "$key" ]; then
            ech_generate_pair "$ECH_DEFAULT_OUTER_SNI" || return 1
            key="$_ECH_GEN_KEYS"
        fi
    fi
    jq --argjson port "$1" --arg mode "$mode" --arg key "$key" '
        .inbounds |= map(select(.tag != "vision-in"))
        | if $port == 0 then .
          else
            (first(.inbounds[] | select((.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in")
                and .protocol == "vless" and .streamSettings.security == "tls"))
                // error("需要原生 XHTTP 直连 TLS 节点，纯隧道模式不支持 Vision")) as $src
            | if any(.inbounds[]; .port == $port and .tag != "xhttp-h3-in" and .tag != "hysteria2-in")
                 or any(.outbounds[]?; .tag == "socks-warp" and .settings.port == $port)
              then error("Vision TCP 端口冲突，请使用其他端口") else . end
            | $src.streamSettings.tlsSettings as $tls
            | (if $mode=="follow" then ($tls.echServerKeys // "") elif $mode=="on" then $key else "" end) as $ech
            | if (($src.settings.clients[0].id // "") == "" or
                  ($tls.certificates[0].certificateFile // "") == "" or
                  ($tls.certificates[0].keyFile // "") == "")
              then error("缺少直连 UUID、证书或私钥") else . end
            | .inbounds += [{
                tag:"vision-in", protocol:"vless", listen:$src.listen, port:$port,
                settings:{clients:[{id:$src.settings.clients[0].id, flow:"xtls-rprx-vision"}], decryption:"none"},
                streamSettings:{network:"raw", security:"tls", tlsSettings:({
                    minVersion:"1.3", certificates:$tls.certificates, rejectUnknownSni:($tls.rejectUnknownSni // false)
                } + (if $ech != "" then {echServerKeys:$ech} else {} end))}, sniffing:($src.sniffing // {enabled:false})
            }]
          end' "$source_cfg"
}

_vision_apply() { xm_config_locked _vision_apply_locked "$@"; }

_vision_apply_locked() (
    local action="$1" port="${2:-0}" old dir cert running=0
    old=$(vision_port) || return 1
    if [ "$action" = disable ]; then
        [ -n "$old" ] || { echo "Vision 已关闭"; return 0; }
    else
        if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
            echo "端口应为 1 到 65535 的整数" >&2
            return 1
        fi
        if [ "$port" != "$old" ] && { ssh_check_port_conflict "$port" || _hy2_is_local_tcp_port_bound "$port"; }; then
            echo "TCP $port 已被占用，请换一个端口" >&2
            return 1
        fi
    fi
    dir=$(mktemp -d "${CONFIG%/*}/.vision.XXXXXX") || return 1
    local cleanup
    printf -v cleanup 'rm -rf -- %q' "$dir"
    trap "$cleanup" EXIT
    umask 077
    load_ech_meta
    _vision_render "$port" > "$dir/config.json" || return 1
    if [ "$port" != 0 ]; then
        cert=$(jq -r '.inbounds[-1].streamSettings.tlsSettings.certificates[0].certificateFile' "$dir/config.json" | tr -d '\r')
        if ! openssl x509 -in "$cert" -checkend 0 -noout >/dev/null 2>&1 || [ -z "$(extract_sni_from_cert "$cert")" ]; then
            echo "请检查直连证书是否有效并包含域名或 IP" >&2
            return 1
        fi
    fi
    XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$dir/config.json" >/dev/null || {
        echo "Xray 校验失败，原配置未变更" >&2
        return 1
    }
    _core_was_xray_running && running=1
    xm_commit_config "$dir/config.json" || return 1
    if [ -n "$old" ] && [ "$old" != "$port" ]; then
        close_firewall_port_xm tcp "$old" || echo "请检查旧端口 $old 的防火墙规则" >&2
    fi
    if [ "$port" = 0 ]; then
        echo "Vision 已关闭"
    else
        open_firewall_port_xm tcp "$port" || echo "请手动放行 TCP $port" >&2
        echo "Vision 已配置，请确认云安全组允许 TCP $port"
        [ "$running" = 1 ] || echo "Xray 当前未运行，启动后生效"
        vision_build_share_uri
    fi
)

manage_vision() {
    local action="${1:-}" port choice
    case "$action" in help|-h|--help) vision_help; return 0 ;; esac
    [ -f "$CONFIG" ] && command -v jq >/dev/null || { echo "需要 Xray 配置和 jq" >&2; return 1; }
    port=$(vision_port) || return 1
    if [ -z "$action" ]; then
        echo "VLESS + TCP (RAW) + TLS + Vision  当前端口 ${port:-未启用}"
        echo "1. 启用或修改端口   2. 显示节点链接   3. 关闭   0. 返回"
        read_tty -r -p "请选择 [0-3] " choice || return 0
        case "$choice" in
            1) read_tty -r -p "TCP 端口 [${port:-9443}] " choice || return 0
               _vision_apply enable "${choice:-${port:-9443}}"; return $? ;;
            2) action=link ;;
            3) action=disable ;;
            0|"") return 0 ;;
            *) return 1 ;;
        esac
    fi
    case "$action" in
        status) echo "Vision 配置端口 ${port:-未启用}" ;;
        enable) _vision_apply enable "${2:-${port:-9443}}" ;;
        disable) _vision_apply disable ;;
        link) vision_build_share_uri || { echo "Vision 未启用或证书不可用" >&2; return 1; } ;;
        *) vision_help >&2; return 1 ;;
    esac
}
