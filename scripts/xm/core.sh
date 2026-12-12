#!/bin/bash
# xm 模块: 基础元数据读取、分享链接/订阅展示、Xray 启停/日志与 UUID 管理

read_tty() {
    if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
        read "$@" </dev/tty
    else
        read "$@"
    fi
}

is_proc_alive() {
    local target="$1"
    if ps -eo stat=,comm= >/dev/null 2>&1; then
        ps -eo stat=,comm= 2>/dev/null | awk -v t="$target" '$1 !~ /^Z/ && $2 == t {found=1} END{exit !found}'
        return $?
    fi
    pgrep -x "$target" >/dev/null 2>&1
}

first_live_pid() {
    local target="$1"
    if ps -eo pid=,stat=,comm= >/dev/null 2>&1; then
        ps -eo pid=,stat=,comm= 2>/dev/null | awk -v t="$target" '$2 !~ /^Z/ && $3 == t {print $1; exit}'
        return 0
    fi
    pgrep -x "$target" 2>/dev/null | head -n1
}

list_live_procs() {
    local target="$1"
    if ps -eo pid=,stat=,comm=,args= >/dev/null 2>&1; then
        ps -eo pid=,stat=,comm=,args= 2>/dev/null | awk -v t="$target" '$2 !~ /^Z/ && $3 == t {pid=$1; $1=$2=$3=""; sub(/^[[:space:]]+/, ""); print pid, $0}'
        return 0
    fi
    pgrep -a -x "$target" 2>/dev/null || true
}

# 安全加载隧道元配置（避免从旧配置遗留问题直接执行任意代码）
load_tunnel_meta() {
    TUNNEL_MODE="0"
    CF_TUNNEL_ENABLED="0"
    CF_TUNNEL_DOMAIN=""
    CF_LOCAL_PORT="8080"
    WARP_ENABLED="1"
    TUNNEL_TOKEN=""
    CF_TUNNEL_PROTOCOL=""
    CF_TUNNEL_PROTO_MODE=""

    if [ -f "$TUNNEL_CONF" ]; then
        TUNNEL_MODE=$(grep -E '^TUNNEL_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_TUNNEL_ENABLED=$(grep -E '^CF_TUNNEL_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_TUNNEL_DOMAIN=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_LOCAL_PORT=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        WARP_ENABLED=$(grep -E '^WARP_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_TUNNEL_PROTOCOL=$(grep -E '^CF_TUNNEL_PROTOCOL=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" | tr '[:upper:]' '[:lower:]')
        CF_TUNNEL_PROTO_MODE=$(grep -E '^CF_TUNNEL_PROTO_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" | tr '[:upper:]' '[:lower:]')
        local legacy_token
        legacy_token=$(grep -E '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        [ -n "$legacy_token" ] && TUNNEL_TOKEN="$legacy_token"
    fi
    if [ -f "$TUNNEL_ENV" ]; then
        local env_token
        env_token=$(grep -E '^TUNNEL_TOKEN=' "$TUNNEL_ENV" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        [ -n "$env_token" ] && TUNNEL_TOKEN="$env_token"
    fi
    if [ -z "$CF_TUNNEL_PROTOCOL" ] && [ -f /etc/systemd/system/cloudflared.service ]; then
        CF_TUNNEL_PROTOCOL=$(sed -nE 's/.*--protocol[=[:space:]]+(http2|quic|auto).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1)
    fi
    case "$CF_TUNNEL_PROTOCOL" in
        http2|quic|auto) ;;
        *) CF_TUNNEL_PROTOCOL="auto" ;;
    esac
    case "$CF_TUNNEL_PROTO_MODE" in
        manual|auto) ;;
        *) CF_TUNNEL_PROTO_MODE="auto" ;;
    esac
    [ -z "$TUNNEL_MODE" ] && TUNNEL_MODE="0"
    if [ -z "$CF_TUNNEL_ENABLED" ]; then
        [ "$TUNNEL_MODE" = "1" ] && CF_TUNNEL_ENABLED="1" || CF_TUNNEL_ENABLED="0"
    fi
    [ -z "$CF_LOCAL_PORT" ] && CF_LOCAL_PORT="8080"
    [ -z "$WARP_ENABLED" ] && WARP_ENABLED="1"
    return 0
}

cf_tunnel_proto_label() {
    local p="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local m="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local m_txt="自动测速优选"
    [ "$m" = "manual" ] && m_txt="手动指定"
    case "$p" in
        http2) echo "H2 (http2 / TCP+BBR | ${m_txt})" ;;
        quic)  echo "H3 (quic / UDP | ${m_txt})" ;;
        *)     echo "auto (cloudflared 默认 QUIC 优先)" ;;
    esac
}

cf_tunnel_proto_short_badge() {
    local p="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local m="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local tag="自动"
    [ "$m" = "manual" ] && tag="手动"
    case "$p" in
        http2) echo "H2:${tag}" ;;
        quic)  echo "H3:${tag}" ;;
        *)     echo "auto" ;;
    esac
}

is_tunnel_active() {
    [ "$TUNNEL_MODE" = "1" ] || [ "$CF_TUNNEL_ENABLED" = "1" ]
}

load_tunnel_meta

load_ech_meta() {
    CF_ECH_ENABLED="1"
    CF_ECH_CONFIG="$ECH_DEFAULT_CF_CONFIG"
    DIRECT_ECH_DISABLED="0"
    HY2_ECH_DISABLED="0"
    if [ -f "$ECH_CONF" ]; then
        local en cfg d_dis h_dis
        en=$(grep -E '^CF_ECH_ENABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        cfg=$(grep -E '^CF_ECH_CONFIG=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        d_dis=$(grep -E '^DIRECT_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        h_dis=$(grep -E '^HY2_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        [ -n "$en" ] && CF_ECH_ENABLED="$en"
        [ -n "$cfg" ] && CF_ECH_CONFIG="$cfg"
        [ -n "$d_dis" ] && DIRECT_ECH_DISABLED="$d_dis"
        [ -n "$h_dis" ] && HY2_ECH_DISABLED="$h_dis"
    fi
    [ "$CF_ECH_ENABLED" = "0" ] || CF_ECH_ENABLED="1"
    [ "$DIRECT_ECH_DISABLED" = "1" ] || DIRECT_ECH_DISABLED="0"
    [ "$HY2_ECH_DISABLED" = "1" ] || HY2_ECH_DISABLED="0"
    [ -z "$CF_ECH_CONFIG" ] && CF_ECH_CONFIG="$ECH_DEFAULT_CF_CONFIG"
    return 0
}

save_ech_meta() {
    mkdir -p "$(dirname "$ECH_CONF")"
    local tmp_ech
    tmp_ech=$(mktemp "$(dirname "$ECH_CONF")/.ech.XXXXXX.conf")
    {
        printf 'CF_ECH_ENABLED="%s"\n' "${CF_ECH_ENABLED:-1}"
        printf 'CF_ECH_CONFIG="%s"\n' "${CF_ECH_CONFIG:-$ECH_DEFAULT_CF_CONFIG}"
        printf 'DIRECT_ECH_DISABLED="%s"\n' "${DIRECT_ECH_DISABLED:-0}"
        printf 'HY2_ECH_DISABLED="%s"\n' "${HY2_ECH_DISABLED:-0}"
    } > "$tmp_ech"
    chmod 600 "$tmp_ech"
    mv -f "$tmp_ech" "$ECH_CONF"
}

load_ech_meta

compute_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print tolower($1)}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
    else
        echo ""
    fi
}

get_inbound_field() {
    local tag="$1"
    local field="$2"
    if command -v jq >/dev/null 2>&1; then
        case "$field" in
            port) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .port // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
            path) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.xhttpSettings.path // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
            cert) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
            uuid) jq -r '(.inbounds // [])[] | (.settings.clients // [])[] | .id // empty' "$CONFIG" 2>/dev/null | grep -E '^[0-9a-fA-F-]{36}$' | head -n1 ;;
        esac
    else
        case "$field" in
            uuid)
                grep -oE '"id"[[:space:]]*:[[:space:]]*"[0-9a-fA-F-]{36}"' "$CONFIG" 2>/dev/null | head -n1 | grep -oE '[0-9a-fA-F-]{36}'
                ;;
            cert)
                grep -oE '"certificateFile"[[:space:]]*:[[:space:]]*"[^"]+"' "$CONFIG" 2>/dev/null | head -n1 | cut -d'"' -f4
                ;;
            port|path)
                awk -v tag="\"$tag\"" -v key="\"$field\"" '
                    $0 ~ tag { found=1; depth=1; next }
                    found {
                        if ($0 ~ key "[[:space:]]*:") {
                            val=$0
                            sub(/^[^:]*:[[:space:]]*/, "", val)
                            gsub(/[",[:space:]]/, "", val)
                            print val
                            exit
                        }
                        if ($0 ~ /"tag"[[:space:]]*:/) { exit }
                    }
                ' "$CONFIG" 2>/dev/null
                ;;
        esac
    fi
}

_CACHED_PUBLIC_IP=""
fetch_public_ip() {
    if [ -n "$_CACHED_PUBLIC_IP" ]; then
        echo "$_CACHED_PUBLIC_IP"
        return 0
    fi
    local cache_file="${TMPDIR:-/tmp}/.xm-pubip-${EUID:-0}" now=0 mtime=0 ip=""
    if [ -s "$cache_file" ]; then
        now=$(date +%s 2>/dev/null || echo 0)
        mtime=$(date -r "$cache_file" +%s 2>/dev/null || stat -c %Y "$cache_file" 2>/dev/null || echo 0)
        if [ "$now" -gt 0 ] && [ "$mtime" -gt 0 ] && [ $((now - mtime)) -ge 0 ] && [ $((now - mtime)) -lt 120 ]; then
            ip=$(head -n1 "$cache_file" 2>/dev/null | tr -d ' \r\n')
            if [ -n "$ip" ]; then
                _CACHED_PUBLIC_IP="$ip"
                echo "$ip"
                return 0
            fi
        fi
    fi
    if ! command -v ip >/dev/null 2>&1 || ip -4 route show default 2>/dev/null | grep -q .; then
        ip=$(curl -fsS4 --connect-timeout 3 --max-time 5 https://icanhazip.com 2>/dev/null || \
             curl -fsS4 --connect-timeout 3 --max-time 5 https://api.ipify.org 2>/dev/null || true)
    fi
    if [ -z "$ip" ]; then
        ip=$(curl -fsS6 --connect-timeout 3 --max-time 5 https://icanhazip.com 2>/dev/null || \
             curl -fsS6 --connect-timeout 3 --max-time 5 https://api64.ipify.org 2>/dev/null || true)
    fi
    ip=$(echo "$ip" | tr -d ' \r\n')
    if [ -n "$ip" ]; then
        ( umask 077 && printf '%s\n' "$ip" > "$cache_file" ) 2>/dev/null || true
    else
        ip="127.0.0.1"
    fi
    _CACHED_PUBLIC_IP="$ip"
    echo "$ip"
}

xm_has_kernel_ipv6() {
    [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]
}

xm_get_xray_listen_addr() {
    if xm_has_kernel_ipv6; then
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

format_host_for_url() {
    local host="$1"
    if [[ "$host" == *:* ]] && [[ "$host" != \[*\] ]]; then
        echo "[${host}]"
    else
        echo "$host"
    fi
}

extract_sni_from_cert() {
    local cert_file="$1"
    [ -f "$cert_file" ] || return 0
    local san_raw san_list first_concrete first_any cn
    san_raw=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null || true)
    if ! printf '%s\n' "$san_raw" | grep -qE 'DNS:|IP Address:'; then
        san_raw=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi
    san_list=$(printf '%s\n' "$san_raw" | tr -d '\r' | grep -oE '(DNS:[^,[:space:]]+|IP Address:[^,[:space:]]+)' | sed -E 's/^(DNS:|IP Address:)//' || true)
    first_concrete=$(printf '%s\n' "$san_list" | grep -v '^\*\.' | head -n1 || true)
    first_any=$(printf '%s\n' "$san_list" | head -n1 || true)
    if [ -n "$first_concrete" ]; then
        echo "$first_concrete"
        return 0
    fi
    cn=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \r\n' || true)
    if [ -n "$cn" ] && [[ "$cn" != \*.* ]]; then
        echo "$cn"
        return 0
    fi
    [ -n "$first_any" ] && echo "$first_any"
}

show_info() {
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"
        return 1
    fi
    load_tunnel_meta
    load_ech_meta

    local uuid x_status cf_status
    uuid=$(get_inbound_field "" "uuid")

    if is_systemd; then
        local x_act cf_act
        x_act=$(systemctl is-active xray 2>/dev/null || true)
        cf_act=$(systemctl is-active cloudflared 2>/dev/null || true)
        [ -z "$x_act" ] && x_act="inactive"
        [ -z "$cf_act" ] && cf_act="inactive"
        [ "$x_act" = "active" ] && x_status="${GREEN}运行中 (active)${PLAIN}" || x_status="${RED}未运行 ($x_act)${PLAIN}"
        [ "$cf_act" = "active" ] && cf_status="${GREEN}运行中 (active)${PLAIN}" || cf_status="${RED}未运行 ($cf_act)${PLAIN}"
    else
        is_proc_alive xray && x_status="${GREEN}运行中 (PID: $(first_live_pid xray))${PLAIN}" || x_status="${RED}未运行${PLAIN}"
        is_proc_alive cloudflared && cf_status="${GREEN}运行中 (PID: $(first_live_pid cloudflared))${PLAIN}" || cf_status="${RED}未运行${PLAIN}"
    fi

    # ---------------- 容器/隧道穿透模式 ----------------
    if [ "$TUNNEL_MODE" = "1" ]; then
        local path_xc port_local domain warp_desc
        path_xc=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
        port_local=$(get_inbound_field "xhttp-tunnel-in" "port")
        [ -z "$port_local" ] && port_local="$CF_LOCAL_PORT"

        if [ -n "$CF_TUNNEL_DOMAIN" ]; then
            domain="$CF_TUNNEL_DOMAIN"
        else
            domain=$(fetch_public_ip)
        fi

        if [ "$WARP_ENABLED" = "1" ]; then
            warp_desc="${YELLOW}AI -> warp-ipv6-out (严格v6) | 泛分流 -> warp-v6v4-out (v6优先) | 按需 -> warp-ipv4-out (WARP WireGuard)${PLAIN}"
        else
            warp_desc="${YELLOW}已退化为容器直连 (未检测到有效 WARP 凭据)${PLAIN}"
        fi

        local cf_ech_qs="" cf_ech_state="${YELLOW}未开启${PLAIN}"
        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cf_ech_qs="&ech=$(ech_uri_encode "$CF_ECH_CONFIG")"
            cf_ech_state="${GREEN}已开启${PLAIN} (${CYAN}${CF_ECH_CONFIG}${PLAIN})"
        fi

        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "  运行模式      : ${CYAN}容器/NAT 穿透模式 (Cloudflare Tunnel 隧道入栈)${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
        echo -e "  隧道服务状态  : $cf_status"
        echo -e "  隧道回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
        echo -e "  分流出站配置  : $warp_desc"
        echo -e "  隧道绑定域名  : ${CYAN}${domain}${PLAIN}"
        echo -e "  本地监听端口  : ${CYAN}127.0.0.1:${port_local}${PLAIN} (免证书/本地回环)"
        echo -e "  用户 UUID     : ${CYAN}${uuid}${PLAIN}"
        echo -e "  优选 ECH 订阅 : ${cf_ech_state}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "${GREEN}🌐 节点：【VLESS - XHTTP - Cloudflare 优选节点】${PLAIN}(免公网端口/全CDN加速/抗封锁)"
        echo -e "${YELLOW}vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${domain}&host=${domain}&type=xhttp&path=${path_xc}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "💡 ${CYAN}优选节点使用贴士：${PLAIN}"
        echo -e "  1. 链接地址默认为 ${GREEN}${CDN_HOST}${PLAIN}，导入客户端后可替换为任意 Cloudflare 优选 IP/优选域名。"
        echo -e "  2. 确保 Cloudflare Zero Trust 中已为 ${CYAN}${domain}${PLAIN} 配置 Public Hostname 指向："
        echo -e "     - Service Type : ${GREEN}HTTP${PLAIN}"
        echo -e "     - URL          : ${GREEN}127.0.0.1:${port_local}${PLAIN} (或 localhost:${port_local})"
        echo -e "${BLUE}====================================================================${PLAIN}"
        return 0
    fi

    # ---------------- 标准原生 VPS 模式 ----------------
    local cert_file ip sni sni_eff dir_sni_qs="" cdn_sni="" node_addr path_h3 path_xc port_h3 port_xc
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    if [ -z "$cert_file" ]; then
        [ -f "/etc/xray/cert/cert.crt" ] && cert_file="/etc/xray/cert/cert.crt"
    fi
    ip=$(fetch_public_ip)
    sni=$(extract_sni_from_cert "$cert_file")

    if [ -z "$sni" ]; then
        sni="$ip"
        node_addr=$(format_host_for_url "$ip")
    elif [[ "$sni" == \*.* ]]; then
        sni_eff="www.${sni#\*.}"
        echo -e "${YELLOW}⚠️ 检测到泛域名证书 (${sni})，直连地址使用服务器 IP，分享链接 SNI/Host 已默认填充为 ${sni_eff}（可按需改为实际解析子域）。${PLAIN}"
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi
    sni_eff="${sni_eff:-$sni}"
    if [[ "$sni_eff" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$sni_eff" == *:* ]]; then
        dir_sni_qs=""
        cdn_sni=$(format_host_for_url "$sni_eff")
    else
        local sni_enc
        sni_enc=$(ech_uri_encode "$sni_eff")
        dir_sni_qs="&sni=${sni_enc}&host=${sni_enc}"
        cdn_sni="$sni_enc"
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path")
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path")
    port_h3=$(get_inbound_field "xhttp-h3-in" "port")
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")

    [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    [ -z "$port_h3" ] && port_h3=8443
    [ -z "$port_xc" ] && port_xc=443

    local path_h3_enc path_xc_enc
    path_h3_enc=$(ech_uri_encode "$path_h3" | sed 's/%2F/\//gi')
    path_xc_enc=$(ech_uri_encode "$path_xc" | sed 's/%2F/\//gi')

    local path_xt port_xt
    path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
    port_xt=$(get_inbound_field "xhttp-tunnel-in" "port")

    local tcp_ech_keys h3_ech_keys tcp_ech_cfg="" h3_ech_cfg=""
    local direct_tcp_ech_qs="" direct_h3_ech_qs="" cf_ech_qs=""
    local ech_dir_txt="${YELLOW}关闭${PLAIN}" ech_hy2_txt="${YELLOW}关闭${PLAIN}" ech_cf_txt="${YELLOW}关闭${PLAIN}"

    tcp_ech_keys=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_ech_keys=$(ech_get_inbound_keys "xhttp-h3-in")
    if [ -n "$tcp_ech_keys" ]; then
        tcp_ech_cfg=$(ech_derive_config_list "$tcp_ech_keys" 2>/dev/null || true)
        [ -n "$tcp_ech_cfg" ] && direct_tcp_ech_qs="&ech=$(ech_uri_encode "$tcp_ech_cfg")"
    fi
    if [ -n "$h3_ech_keys" ]; then
        if [ "$h3_ech_keys" = "$tcp_ech_keys" ] && [ -n "$tcp_ech_cfg" ]; then
            h3_ech_cfg="$tcp_ech_cfg"
        else
            h3_ech_cfg=$(ech_derive_config_list "$h3_ech_keys" 2>/dev/null || true)
        fi
        [ -n "$h3_ech_cfg" ] && direct_h3_ech_qs="&ech=$(ech_uri_encode "$h3_ech_cfg")"
    fi
    if [ -n "$tcp_ech_cfg" ] || [ -n "$h3_ech_cfg" ]; then
        ech_dir_txt="${GREEN}开启${PLAIN}"
    fi
    if command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        ech_is_hy2_enabled && ech_hy2_txt="${GREEN}开启${PLAIN}"
    else
        ech_hy2_txt="${CYAN}未建节点${PLAIN}"
    fi
    if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
        cf_ech_qs="&ech=$(ech_uri_encode "$CF_ECH_CONFIG")"
        ech_cf_txt="${GREEN}开启${PLAIN}"
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        echo -e "  运行模式      : ${CYAN}标准原生 VPS + CF 隧道双模式${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
        echo -e "  隧道服务状态  : $cf_status"
        echo -e "  隧道回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
    else
        echo -e "  运行模式      : ${CYAN}标准原生 VPS 模式${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
    fi
    echo -e "  服务器公网 IP : ${CYAN}${ip}${PLAIN}"
    echo -e "  SNI 证书域名  : ${CYAN}${sni}${PLAIN}"
    echo -e "  用户 UUID     : ${CYAN}${uuid}${PLAIN}"
    echo -e "  TLS ECH 状态  : 直连[${ech_dir_txt}] | Hy2[${ech_hy2_txt}] | 优选[${ech_cf_txt}]"
    echo -e "  分流出站配置  : ${YELLOW}AI -> warp-ipv6-out (严格v6) | 泛分流 -> warp-v6v4-out (v6优先) | 按需 -> warp-ipv4-out | 其余 -> direct${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}🌐 节点 1：【VLESS - XHTTP - CDN 优选节点】${PLAIN}(防封/CDN加速)"
    echo -e "${YELLOW}vless://${uuid}@${CDN_HOST}:${port_xc}?encryption=none&security=tls&sni=${cdn_sni}&host=${cdn_sni}&type=xhttp&path=${path_xc_enc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify${PLAIN}"
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🛡️ 节点 2：【VLESS - XHTTP - TCP ${port_xc} 直连】${PLAIN}(无 CDN 延迟损耗)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls${dir_sni_qs}&type=xhttp&path=${path_xc_enc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}${PLAIN}"
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🚀 节点 3：【VLESS - XHTTP - H3 ${port_h3} 直连】${PLAIN}(QUIC/UDP 抗丢包)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls${dir_sni_qs}&alpn=h3&type=xhttp&path=${path_h3_enc}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}${PLAIN}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        [ -z "$port_xt" ] && port_xt="${CF_LOCAL_PORT:-8080}"
        local tun_dom="${CF_TUNNEL_DOMAIN:-${sni_eff}}"
        local path_xt_enc tun_dom_enc
        path_xt_enc=$(ech_uri_encode "$path_xt" | sed 's/%2F/\//gi')
        tun_dom_enc=$(ech_uri_encode "$tun_dom")
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}☁️  节点 4：【VLESS - XHTTP - Cloudflare Tunnel 优选】${PLAIN}(免端口/内网回源)"
        echo -e "${YELLOW}vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${tun_dom_enc}&host=${tun_dom_enc}&type=xhttp&path=${path_xt_enc}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选${PLAIN}"
        echo -e "  💡 Zero Trust Public Hostname (${CYAN}${tun_dom}${PLAIN}) 请指向: ${GREEN}HTTP -> 127.0.0.1:${port_xt}${PLAIN}"
    fi
    local hy2_uri hy2_port
    hy2_uri=$(hy2_build_share_uri "$ip" 2>/dev/null || true)
    if [ -n "$hy2_uri" ]; then
        hy2_port=$(get_inbound_field "hysteria2-in" "port")
        hy2_get_current_cc_info
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}⚡ 附加节点：【Hysteria2 - UDP 加速 (${hy2_port:-18443}/udp)】${PLAIN}(当前: ${CYAN}${_HY2_CUR_BADGE}${PLAIN} / 防断流抗丢包 / 共用分流规则)"
        echo -e "${YELLOW}${hy2_uri}${PLAIN}"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "💡 一键导入全部节点: 执行 ${GREEN}xm sub${PLAIN} 获取合并 Base64 订阅串（粘贴一次导入全部节点）"
}

collect_share_uris() {
    [ -f "$CONFIG" ] || return 1
    load_tunnel_meta
    load_ech_meta

    local uuid cf_ech_qs=""
    uuid=$(get_inbound_field "" "uuid")
    [ -n "$uuid" ] || return 1
    if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
        cf_ech_qs="&ech=$(ech_uri_encode "$CF_ECH_CONFIG")"
    fi

    if [ "$TUNNEL_MODE" = "1" ]; then
        local path_xc path_xc_enc domain domain_enc
        path_xc=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
        path_xc_enc=$(ech_uri_encode "$path_xc" | sed 's/%2F/\//gi')
        if [ -n "$CF_TUNNEL_DOMAIN" ]; then
            domain="$CF_TUNNEL_DOMAIN"
        else
            domain=$(fetch_public_ip)
        fi
        domain_enc=$(ech_uri_encode "$domain")
        echo "vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${domain_enc}&host=${domain_enc}&type=xhttp&path=${path_xc_enc}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选"
        return 0
    fi

    local cert_file ip sni sni_eff="" dir_sni_qs="" cdn_sni="" node_addr path_h3 path_xc port_h3 port_xc path_xt
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    [ -z "$cert_file" ] && [ -f "/etc/xray/cert/cert.crt" ] && cert_file="/etc/xray/cert/cert.crt"
    ip=$(fetch_public_ip)
    sni=$(extract_sni_from_cert "$cert_file")
    if [ -z "$sni" ]; then
        sni="$ip"
        node_addr=$(format_host_for_url "$ip")
    elif [[ "$sni" == \*.* ]]; then
        sni_eff="www.${sni#\*.}"
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi
    sni_eff="${sni_eff:-$sni}"
    if [[ "$sni_eff" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$sni_eff" == *:* ]]; then
        dir_sni_qs=""
        cdn_sni=$(format_host_for_url "$sni_eff")
    else
        local sni_enc
        sni_enc=$(ech_uri_encode "$sni_eff")
        dir_sni_qs="&sni=${sni_enc}&host=${sni_enc}"
        cdn_sni="$sni_enc"
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path"); [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path"); [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    port_h3=$(get_inbound_field "xhttp-h3-in" "port"); [ -z "$port_h3" ] && port_h3=8443
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port"); [ -z "$port_xc" ] && port_xc=443
    path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")

    local path_h3_enc path_xc_enc
    path_h3_enc=$(ech_uri_encode "$path_h3" | sed 's/%2F/\//gi')
    path_xc_enc=$(ech_uri_encode "$path_xc" | sed 's/%2F/\//gi')

    local tcp_ech_keys h3_ech_keys tcp_ech_cfg="" h3_ech_cfg="" direct_tcp_ech_qs="" direct_h3_ech_qs=""
    tcp_ech_keys=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_ech_keys=$(ech_get_inbound_keys "xhttp-h3-in")
    if [ -n "$tcp_ech_keys" ]; then
        tcp_ech_cfg=$(ech_derive_config_list "$tcp_ech_keys" 2>/dev/null || true)
        [ -n "$tcp_ech_cfg" ] && direct_tcp_ech_qs="&ech=$(ech_uri_encode "$tcp_ech_cfg")"
    fi
    if [ -n "$h3_ech_keys" ]; then
        if [ "$h3_ech_keys" = "$tcp_ech_keys" ] && [ -n "$tcp_ech_cfg" ]; then
            h3_ech_cfg="$tcp_ech_cfg"
        else
            h3_ech_cfg=$(ech_derive_config_list "$h3_ech_keys" 2>/dev/null || true)
        fi
        [ -n "$h3_ech_cfg" ] && direct_h3_ech_qs="&ech=$(ech_uri_encode "$h3_ech_cfg")"
    fi

    echo "vless://${uuid}@${CDN_HOST}:${port_xc}?encryption=none&security=tls&sni=${cdn_sni}&host=${cdn_sni}&type=xhttp&path=${path_xc_enc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify"
    echo "vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls${dir_sni_qs}&type=xhttp&path=${path_xc_enc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}"
    echo "vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls${dir_sni_qs}&alpn=h3&type=xhttp&path=${path_h3_enc}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        local tun_dom="${CF_TUNNEL_DOMAIN:-${sni_eff}}" path_xt_enc tun_dom_enc
        path_xt_enc=$(ech_uri_encode "$path_xt" | sed 's/%2F/\//gi')
        tun_dom_enc=$(ech_uri_encode "$tun_dom")
        echo "vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${tun_dom_enc}&host=${tun_dom_enc}&type=xhttp&path=${path_xt_enc}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选"
    fi
    local hy2_uri
    hy2_uri=$(hy2_build_share_uri "$ip" 2>/dev/null || true)
    [ -n "$hy2_uri" ] && echo "$hy2_uri"
    return 0
}

show_sub() {
    local fmt="${1:-}"
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}" >&2
        return 1
    fi
    local uris count b64
    if ! uris=$(collect_share_uris) || [ -z "$uris" ]; then
        echo -e "${RED}❌ 未能从 $CONFIG 提取有效节点分享链接！${PLAIN}" >&2
        return 1
    fi
    b64=$(printf '%s\n' "$uris" | base64 | tr -d ' \r\n')
    case "$fmt" in
        raw|--raw|plain)
            printf '%s\n' "$uris"
            return 0
            ;;
        base64|b64|--b64|-q)
            printf '%s\n' "$b64"
            return 0
            ;;
        ""|info|show)
            count=$(printf '%s\n' "$uris" | grep -c . || echo 0)
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "${GREEN}          Xray 全节点聚合订阅导出 (共 ${count} 个活跃节点)          ${PLAIN}"
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "${CYAN}[1] 原始节点链接列表 (每行一条):${PLAIN}"
            echo -e "${YELLOW}${uris}${PLAIN}"
            echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
            echo -e "${CYAN}[2] 一键聚合 Base64 订阅串 (整段复制后在客户端粘贴即可一次导入全部节点):${PLAIN}"
            echo -e "${GREEN}${b64}${PLAIN}"
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "💡 纯文本输出参数: ${CYAN}xm sub base64${PLAIN} (仅输出 Base64) | ${CYAN}xm sub raw${PLAIN} (仅输出原始链接)"
            return 0
            ;;
        *)
            echo "用法: xm sub [base64|raw]"
            return 1
            ;;
    esac
}

ensure_tunnel_env_file() {
    if [ -n "$TUNNEL_TOKEN" ] && [ ! -f "$TUNNEL_ENV" ]; then
        mkdir -p "$(dirname "$TUNNEL_ENV")"
        printf 'TUNNEL_TOKEN=%s\n' "$TUNNEL_TOKEN" > "$TUNNEL_ENV"
        chmod 600 "$TUNNEL_ENV"
    fi
}

start_cloudflared_container() {
    ensure_tunnel_env_file
    local proto="${CF_TUNNEL_PROTOCOL:-auto}"
    case "$proto" in http2|quic|auto) ;; *) proto="auto" ;; esac
    if [ -f "$TUNNEL_ENV" ]; then
        ( set -a; . "$TUNNEL_ENV"; exec nohup "$CF_BIN" tunnel --no-autoupdate --edge-ip-version auto --protocol "$proto" --loglevel warn run ) >/var/log/cloudflared.log 2>&1 &
    fi
}

stop_proc_graceful() {
    local proc_name="$1" i
    pkill -x "$proc_name" 2>/dev/null || true
    for i in $(seq 1 25); do
        is_proc_alive "$proc_name" || return 0
        sleep 0.2
    done
    pkill -9 -x "$proc_name" 2>/dev/null || true
    sleep 0.2
}

start_xray() {
    load_tunnel_meta
    rm -f /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl start xray; then
            echo -e "${RED}❌ Xray 服务启动失败！${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        sleep 1
        if ! systemctl is-active --quiet xray; then
            echo -e "${RED}❌ Xray 服务未能保持运行状态，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active; then
            ensure_tunnel_env_file
            systemctl reset-failed cloudflared >/dev/null 2>&1 || true
            if ! systemctl start cloudflared || ! { sleep 1; systemctl is-active --quiet cloudflared; }; then
                echo -e "${YELLOW}⚠️ Xray 已启动，但 cloudflared 隧道启动异常，最近日志：${PLAIN}"
                journalctl -u cloudflared -n 10 --no-pager 2>/dev/null || true
            fi
        fi
    else
        if ! is_proc_alive xray; then
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -c "$CONFIG" >/var/log/xray.log 2>&1 &
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared; then
            start_cloudflared_container
        fi
        sleep 1
        if ! is_proc_alive xray; then
            echo -e "${RED}❌ Xray 进程启动失败，最近日志：${PLAIN}"
            tail -n 10 /var/log/xray.log 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared; then
            echo -e "${YELLOW}⚠️ Xray 已启动，但 cloudflared 进程未运行，最近日志：${PLAIN}"
            tail -n 10 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi
    echo -e "${GREEN}✅ 服务已启动！${PLAIN}"
}

stop_xray() {
    load_tunnel_meta
    if is_systemd; then
        systemctl stop xray 2>/dev/null || true
        is_tunnel_active && systemctl stop cloudflared 2>/dev/null || true
    else
        mkdir -p /etc/xray 2>/dev/null || true
        : > /etc/xray/.stopped 2>/dev/null || true
        stop_proc_graceful xray
        stop_proc_graceful cloudflared
    fi
    echo -e "${YELLOW}⏸️ 服务已停止！${PLAIN}"
}

restart_xray_only() {
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 配置语法测试失败，请勿重启，请先检查配置！${PLAIN}"
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG"
        return 1
    fi
    rm -f /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl restart xray || ! { sleep 1; systemctl is-active --quiet xray; }; then
            echo -e "${RED}❌ Xray 服务重启失败，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
    else
        stop_proc_graceful xray
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -c "$CONFIG" >/var/log/xray.log 2>&1 &
        sleep 1
        if ! is_proc_alive xray; then
            echo -e "${RED}❌ Xray 进程重启失败，最近日志：${PLAIN}"
            tail -n 10 /var/log/xray.log 2>/dev/null || true
            return 1
        fi
    fi
    echo -e "${GREEN}✅ Xray 服务已成功重载！${PLAIN}"
}

restart_xray() {
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 配置语法测试失败，请勿重启，请先检查配置！${PLAIN}"
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG"
        return 1
    fi
    load_tunnel_meta
    rm -f /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl restart xray || ! { sleep 1; systemctl is-active --quiet xray; }; then
            echo -e "${RED}❌ Xray 服务重启失败，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active; then
            ensure_tunnel_env_file
            systemctl reset-failed cloudflared >/dev/null 2>&1 || true
            if ! systemctl restart cloudflared || ! { sleep 1; systemctl is-active --quiet cloudflared; }; then
                echo -e "${YELLOW}⚠️ Xray 已重启，但 cloudflared 隧道重启异常，最近日志：${PLAIN}"
                journalctl -u cloudflared -n 10 --no-pager 2>/dev/null || true
            fi
        fi
    else
        stop_proc_graceful xray
        stop_proc_graceful cloudflared
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -c "$CONFIG" >/var/log/xray.log 2>&1 &
        is_tunnel_active && start_cloudflared_container
        sleep 1
        if ! is_proc_alive xray; then
            echo -e "${RED}❌ Xray 进程重启失败，最近日志：${PLAIN}"
            tail -n 10 /var/log/xray.log 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared; then
            echo -e "${YELLOW}⚠️ Xray 已重启，但 cloudflared 进程未运行，最近日志：${PLAIN}"
            tail -n 10 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi
    echo -e "${GREEN}✅ 服务已成功重启！${PLAIN}"
}

status_xray() {
    load_tunnel_meta
    if is_systemd; then
        echo -e "${CYAN}>>> Xray 服务状态 (Systemd):${PLAIN}"
        systemctl status xray --no-pager
        if is_tunnel_active; then
            echo -e "\n${CYAN}>>> Cloudflare Tunnel 状态 (Systemd):${PLAIN}"
            systemctl status cloudflared --no-pager || true
            if ! systemctl is-active --quiet cloudflared 2>/dev/null; then
                echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
            fi
        fi
    else
        echo -e "${CYAN}>>> 进程运行状态 (容器环境):${PLAIN}"
        local live_x live_cf
        live_x=$(list_live_procs xray)
        [ -n "$live_x" ] && echo "$live_x" || echo "xray 未运行"
        if is_tunnel_active; then
            live_cf=$(list_live_procs cloudflared)
            [ -n "$live_cf" ] && echo "$live_cf" || echo "cloudflared 未运行"
        fi
        echo -e "\n${CYAN}>>> 本地监听端口:${PLAIN}"
        if command -v ss >/dev/null 2>&1; then
            ss -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        elif command -v netstat >/dev/null 2>&1; then
            netstat -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        else
            echo "未检测到 ss / netstat 工具（跳过端口展示）"
        fi
    fi
}

show_log() {
    load_tunnel_meta
    local cur_level="error"
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        cur_level=$(jq -r '.log.loglevel // "error"' "$CONFIG" 2>/dev/null || echo "error")
    fi
    [ "$cur_level" = "error" ] && echo -e "${YELLOW}💡 当前 Xray 日志级别为 error（仅记录报错）；如需看连接记录，可先运行 xm loglevel info。${PLAIN}"

    if is_tunnel_active; then
        echo -e "请选择要查看的日志："
        echo -e " 1) Xray 运行日志"
        echo -e " 2) Cloudflare 隧道日志"
        read_tty -p "请输入选项 [1-2, 默认 1]: " log_choice
        if [ "$log_choice" = "2" ]; then
            echo -e "${CYAN}>>> 查看 Cloudflare 隧道日志 (Ctrl+C 退出)...${PLAIN}"
            if is_systemd; then
                journalctl -u cloudflared -f -n 50
            else
                tail -n 50 -f /var/log/cloudflared.log 2>/dev/null || echo "未找到日志文件 /var/log/cloudflared.log"
            fi
            return
        fi
    fi

    echo -e "${CYAN}>>> 查看 Xray 运行日志 (Ctrl+C 退出)...${PLAIN}"
    if is_systemd; then
        journalctl -u xray -f -n 50
    else
        tail -n 50 -f /var/log/xray.log 2>/dev/null || echo "未找到日志文件 /var/log/xray.log"
    fi
}

set_loglevel() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    local target="${1:-}"
    if [ -z "$target" ]; then
        read_tty -p "请输入目标日志级别 (error / warning / info / debug): " target
    fi
    case "$target" in
        error|warning|info|debug|none) ;;
        *) echo -e "${RED}❌ 无效日志级别: ${target}${PLAIN}"; return 1 ;;
    esac

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if command -v jq >/dev/null 2>&1; then
        jq --arg lvl "$target" '.log = (.log // {}) | .log.loglevel = $lvl | if ($lvl == "error" or $lvl == "none") then .log.access = "none" else del(.log.access) end' "$CONFIG" > "$tmp_cfg"
    else
        sed -E "s/\"loglevel\"[[:space:]]*:[[:space:]]*\"[^\"]+\"/\"loglevel\": \"${target}\"/" "$CONFIG" > "$tmp_cfg"
    fi
    if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only
        echo -e "${GREEN}✅ 日志级别已切换为: ${target}${PLAIN}"
    else
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 切换日志级别失败！${PLAIN}"
        return 1
    fi
}

generate_random_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr '[:upper:]' '[:lower:]'
    else
        LC_ALL=C tr -dc 'a-f0-9' < /dev/urandom | head -c 32 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
    fi
}

normalize_uuid_input() {
    local val
    val=$(echo "${1:-}" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
    if [[ "$val" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        echo "$val"
        return 0
    fi
    return 1
}

reset_uuid() {
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"
        return 1
    fi
    local old_uuid old_lower new_uuid="" input="" mode_desc="" confirm=""
    old_uuid=$(get_inbound_field "" "uuid")
    if [ -z "$old_uuid" ]; then
        echo -e "${RED}❌ 未能从 $CONFIG 解析到现有 UUID，已取消操作以防破坏配置！${PLAIN}"
        return 1
    fi
    old_lower=$(echo "$old_uuid" | tr '[:upper:]' '[:lower:]')

    if [ -n "${1:-}" ]; then
        if ! new_uuid=$(normalize_uuid_input "$1"); then
            echo -e "${RED}❌ UUID 格式无效: ${1}${PLAIN}"
            echo -e "${YELLOW}💡 示例: xm uuid 6cde9526-5069-4cab-8cf8-672f78a559c6${PLAIN}"
            return 1
        fi
        if [ "$new_uuid" = "$old_lower" ]; then
            echo -e "${YELLOW}ℹ️ 当前 UUID 已是 ${new_uuid}，无需更换。${PLAIN}"
            return 0
        fi
        mode_desc="命令行指定"
        confirm="y"
        echo -e "当前 UUID : ${YELLOW}$old_uuid${PLAIN}"
        echo -e "新 UUID   : ${GREEN}$new_uuid${PLAIN} (${mode_desc})"
    else
        echo -e "当前 UUID : ${YELLOW}$old_uuid${PLAIN}"
        while true; do
            input=""
            if ! read_tty -p "请输入自定义 UUID [直接回车随机生成新 UUID，输入 q 取消]: " input; then
                echo -e "${YELLOW}操作已取消。${PLAIN}"
                return 0
            fi
            input=$(echo "$input" | tr -d ' \t\r\n')
            case "$input" in
                q|Q)
                    echo -e "${YELLOW}操作已取消。${PLAIN}"
                    return 0
                    ;;
                "")
                    new_uuid=$(generate_random_uuid)
                    mode_desc="随机新建"
                    break
                    ;;
                *)
                    if new_uuid=$(normalize_uuid_input "$input"); then
                        mode_desc="自定义输入"
                        break
                    fi
                    echo -e "${RED}❌ UUID 格式无效（需标准 36 位格式，如 6cde9526-5069-4cab-8cf8-672f78a559c6），请重新输入！${PLAIN}"
                    ;;
            esac
        done
        if [ "$new_uuid" = "$old_lower" ]; then
            echo -e "${YELLOW}ℹ️ 输入的 UUID 与当前相同 (${new_uuid})，无需更换。${PLAIN}"
            return 0
        fi
        echo -e "目标 UUID : ${GREEN}$new_uuid${PLAIN} (${mode_desc})"
        read_tty -p "确认更换 UUID 并自动更新配置与路径？(y/n): " confirm || confirm="n"
    fi

    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        local tmp_dir tmp_cfg
        tmp_dir=$(mktemp -d)
        tmp_cfg="${tmp_dir}/config.json"
        if command -v jq >/dev/null 2>&1; then
            jq --arg old "$old_uuid" --arg old_l "$old_lower" --arg new "$new_uuid" '
                (.inbounds // []) |= map(
                    (if (.settings.clients? | type) == "array" then
                        .settings.clients |= map(if ((.id // "") | ascii_downcase) == $old_l then .id = $new else . end)
                     else . end)
                    | (if (.streamSettings.xhttpSettings.path? | type) == "string" then
                        .streamSettings.xhttpSettings.path |= (gsub($old; $new) | gsub($old_l; $new))
                     else . end)
                )
            ' "$CONFIG" > "$tmp_cfg"
        elif [ "$old_lower" != "$old_uuid" ]; then
            sed -e "s/${old_uuid}/${new_uuid}/g" -e "s/${old_lower}/${new_uuid}/g" "$CONFIG" > "$tmp_cfg"
        else
            sed "s/${old_uuid}/${new_uuid}/g" "$CONFIG" > "$tmp_cfg"
        fi
        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ 新配置校验失败，已回滚！${PLAIN}"
            return 1
        fi
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only
        echo -e "${GREEN}✅ UUID 更换成功！新节点信息如下：${PLAIN}"
        show_info
    else
        echo -e "${YELLOW}操作已取消。${PLAIN}"
    fi
}
