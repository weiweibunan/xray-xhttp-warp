#!/bin/bash
# ==============================================================================
# Xray (XHTTP + 隧道穿透 / IPv6 S5 分流) 统一管理命令 (/usr/local/bin/xm)
# 单文件自包含，自动适配 Systemd 与无 Systemd 容器/沙箱环境
# ==============================================================================

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
_XM_ARGS=("$@")
_CALLER_NAME=$(basename "$0")

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
BLUE="\033[34m"
CYAN="\033[36m"
PLAIN="\033[0m"

XRAY_BIN="/usr/local/bin/xray"
CF_BIN="/usr/local/bin/cloudflared"
XRAY_ASSET_DIR="/usr/local/share/xray"
CONFIG="/etc/xray/config.json"
TUNNEL_CONF="/etc/xray/tunnel.conf"
TUNNEL_ENV="/etc/xray/tunnel.env"
ECH_CONF="/etc/xray/ech.conf"
HY2_HOP_CONF="/etc/xray/hy2_hop.conf"
HY2_HOP_SCRIPT="/etc/xray/hy2_hop_apply.sh"
HY2_HOP_UNIT="/etc/systemd/system/xray-hy2-hop.service"
HY2_HOP_DEFAULT_RANGE="20000-20999"
WARP_CACHE_FILE="/etc/xray/warp-tunnel.json"
ECH_DEFAULT_OUTER_SNI="cloudflare-ech.com"
ECH_DEFAULT_CF_CONFIG="cloudflare-ech.com+https://dns.alidns.com/dns-query"
CDN_HOST="www.shopify.com"
GEO_REPO_URL="https://github.com/Loyalsoldier/v2ray-rules-dat"
GEO_TIMER="/etc/systemd/system/xray-geo-update.timer"
GEO_SERVICE="/etc/systemd/system/xray-geo-update.service"
GEO_LOG="/var/log/xray-geo-update.log"
GEO_CRON_TAG="# xray-xhttp-warp-geo-update"
GEO_CRON_CONF="/etc/xray/geo-cron.conf"
GEO_DEFAULT_HOUR="23"

is_systemd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
}

_NEEDS_ROOT=1
_can_unpriv_warp_cli() {
    command -v warp-cli >/dev/null 2>&1 || return 1
    [ -e "$WARP_CACHE_FILE" ] && return 1
    if [ -e "$TUNNEL_CONF" ]; then
        [ -r "$TUNNEL_CONF" ] || return 1
        grep -qE '^TUNNEL_MODE=["'\'']?1' "$TUNNEL_CONF" 2>/dev/null && return 1
    fi
    is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null
}
if [ "$_CALLER_NAME" = "warp" ]; then
    case "${1:-}" in
        ""|help|-h|--help) _NEEDS_ROOT=0 ;;
        status|info|test) _can_unpriv_warp_cli && _NEEDS_ROOT=0 ;;
    esac
elif [ "${1:-}" = "warp" ]; then
    case "${2:-}" in
        help|-h|--help) _NEEDS_ROOT=0 ;;
        status|info|test) _can_unpriv_warp_cli && _NEEDS_ROOT=0 ;;
    esac
elif [ "${1:-}" = "migrate" ] || [ "${1:-}" = "export" ]; then
    case "${2:-}" in
        help|-h|--help) _NEEDS_ROOT=0 ;;
    esac
fi

if [ "$_NEEDS_ROOT" -eq 1 ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ] && [[ "${BASH_SOURCE[0]}" != /dev/fd/* ]] && [[ "${BASH_SOURCE[0]}" != /proc/*/fd/* ]]; then
        echo ">>> 检测到当前为非 root 用户 ($(id -un))，正在通过 sudo 自动提权..." >&2
        _ELEVATE_ENV=()
        for _v in REPO_URL CERT_PATH KEY_PATH; do
            [ "${!_v+set}" = "set" ] && _ELEVATE_ENV+=("${_v}=${!_v}")
        done
        _SELF_ABS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
        exec sudo env "${_ELEVATE_ENV[@]}" bash "$_SELF_ABS" "${_XM_ARGS[@]}"
    fi
    echo -e "${RED}❌ 请使用 root 权限执行此命令！（提示：非 root 用户请先执行 'sudo -i' 或使用 sudo 运行）${PLAIN}" >&2
    exit 1
fi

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

    if [ -f "$TUNNEL_CONF" ]; then
        TUNNEL_MODE=$(grep -E '^TUNNEL_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_TUNNEL_ENABLED=$(grep -E '^CF_TUNNEL_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_TUNNEL_DOMAIN=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        CF_LOCAL_PORT=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        WARP_ENABLED=$(grep -E '^WARP_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        local legacy_token
        legacy_token=$(grep -E '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        [ -n "$legacy_token" ] && TUNNEL_TOKEN="$legacy_token"
    fi
    if [ -f "$TUNNEL_ENV" ]; then
        local env_token
        env_token=$(grep -E '^TUNNEL_TOKEN=' "$TUNNEL_ENV" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r")
        [ -n "$env_token" ] && TUNNEL_TOKEN="$env_token"
    fi
    [ -z "$TUNNEL_MODE" ] && TUNNEL_MODE="0"
    if [ -z "$CF_TUNNEL_ENABLED" ]; then
        [ "$TUNNEL_MODE" = "1" ] && CF_TUNNEL_ENABLED="1" || CF_TUNNEL_ENABLED="0"
    fi
    [ -z "$CF_LOCAL_PORT" ] && CF_LOCAL_PORT="8080"
    [ -z "$WARP_ENABLED" ] && WARP_ENABLED="1"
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
    if [ -f "$TUNNEL_ENV" ]; then
        ( set -a; . "$TUNNEL_ENV"; exec nohup "$CF_BIN" tunnel --no-autoupdate --edge-ip-version auto --loglevel warn run ) >/var/log/cloudflared.log 2>&1 &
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

write_cloudflared_unit_local() {
    cat > /etc/systemd/system/cloudflared.service << 'SERVICE'
[Unit]
Description=Cloudflare Tunnel Agent
After=network-online.target xray.service
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=/etc/xray/tunnel.env
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate --edge-ip-version auto run
Restart=on-failure
RestartSec=5s
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
SERVICE
}

detect_cf_arch_local() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l|armv7) echo "arm" ;;
        i386|i686) echo "386" ;;
        *) return 1 ;;
    esac
}

install_cloudflared_local() {
    local cf_arch asset_name cf_url tmp_cf expected="" actual="" sz=0
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构 ($(uname -m))，无法自动安装 cloudflared！${PLAIN}"
        return 1
    fi
    asset_name="cloudflared-linux-${cf_arch}"
    cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/${asset_name}"
    echo -e "${CYAN}>>> 正在下载并校验官方 cloudflared (${cf_arch})...${PLAIN}"
    tmp_cf=$(mktemp)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "$cf_url" -o "$tmp_cf"; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ 下载 cloudflared 失败！${PLAIN}"
        return 1
    fi
    if command -v jq >/dev/null 2>&1; then
        expected=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null \
            | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' 2>/dev/null \
            | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n' | head -n1 || true)
    fi
    if [ -n "$expected" ]; then
        actual=$(compute_sha256 "$tmp_cf")
        if [ -n "$actual" ] && [ "$expected" != "$actual" ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared SHA256 校验失败 (期望: ${expected}, 实际: ${actual})！${PLAIN}"
            return 1
        fi
    else
        sz=$(wc -c < "$tmp_cf" 2>/dev/null || echo 0)
        if [ "$sz" -lt 10000000 ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared 文件大小异常 (${sz} bytes)！${PLAIN}"
            return 1
        fi
    fi
    chmod 755 "$tmp_cf"
    if ! "$tmp_cf" --version >/dev/null 2>&1; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ cloudflared 二进制可执行性校验失败！${PLAIN}"
        return 1
    fi
    install -m 755 "$tmp_cf" "$CF_BIN"
    rm -f "$tmp_cf"
}

upgrade_cloudflared() {
    echo -e "${CYAN}>>> 正在检查官方最新 cloudflared 版本...${PLAIN}"
    local cf_arch cur_ver="" latest_tag=""
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构: $(uname -m)${PLAIN}"
        return 1
    fi
    if [ -x "$CF_BIN" ]; then
        cur_ver=$("$CF_BIN" --version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n1 || true)
    fi
    latest_tag=$(curl -fsSL --connect-timeout 10 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 || true)
    if [ -z "$latest_tag" ]; then
        latest_tag=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 10 "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null | sed -nE 's#.*/tag/([^/?#]+).*#\1#p' || true)
    fi
    if [ -n "$cur_ver" ] && [ -n "$latest_tag" ] && [ "${cur_ver#v}" = "${latest_tag#v}" ]; then
        echo -e "${GREEN}✅ 当前已是最新版 cloudflared (${cur_ver})，无需重复升级！${PLAIN}"
        return 0
    fi
    if ! install_cloudflared_local; then
        return 1
    fi
    load_tunnel_meta
    if is_tunnel_active; then
        if is_systemd; then
            systemctl restart cloudflared 2>/dev/null || true
        else
            stop_proc_graceful cloudflared
            start_cloudflared_container
        fi
    fi
    echo -e "${GREEN}✅ cloudflared 升级完成！当前版本：$("$CF_BIN" --version 2>/dev/null | head -n1)${PLAIN}"
}

is_tcp_port_occupied_by_other() {
    local port="$1" own_port="${2:-}" line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    fi
    [ -z "$line" ] && return 1
    if [ -n "$own_port" ] && [ "$port" = "$own_port" ]; then
        line=$(printf '%s\n' "$line" | grep -vE '"xray"|[0-9]+/xray' || true)
        [ -z "$line" ] && return 1
    fi
    echo "$line"
    return 0
}

normalize_and_validate_cf_tunnel_token_xm() {
    local raw="${1:-}" tok="" pad_mod decoded=""
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    if [[ "$raw" =~ (eyJ[A-Za-z0-9+/=_-]{20,}) ]]; then
        tok="${BASH_REMATCH[1]}"
    else
        tok=$(printf '%s' "$raw" | sed -E 's/^[[:space:]"'\'']+//; s/[[:space:]"'\'']+$//')
    fi
    [ -n "$tok" ] || return 1
    [[ "$tok" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
    tok=$(printf '%s' "$tok" | tr '_-' '/+')
    pad_mod=$(( ${#tok} % 4 ))
    if [ "$pad_mod" -eq 2 ]; then
        tok="${tok}=="
    elif [ "$pad_mod" -eq 3 ]; then
        tok="${tok}="
    elif [ "$pad_mod" -eq 1 ]; then
        return 1
    fi
    decoded=$(printf '%s' "$tok" | base64 -d 2>/dev/null || { command -v openssl >/dev/null 2>&1 && printf '%s' "$tok" | openssl base64 -d -A 2>/dev/null; } || true)
    [ -n "$decoded" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$decoded" | jq -e 'type=="object" and ((.a // "") != "") and ((.t // "") != "") and ((.s // "") != "")' >/dev/null 2>&1 || return 1
    else
        printf '%s' "$decoded" | grep -q '"a"' && printf '%s' "$decoded" | grep -q '"t"' && printf '%s' "$decoded" | grep -q '"s"' || return 1
    fi
    printf '%s' "$tok"
    return 0
}

prompt_tunnel_fields() {
    local ask_port="${1:-0}"
    local default_port="${2:-${CF_LOCAL_PORT:-8080}}"
    local port_xc="${3:-}"
    local port_h3="${4:-}"
    local input_token input_domain input_port conflict

    while true; do
        if [ -n "$TUNNEL_TOKEN" ]; then
            read_tty -p "请输入 Cloudflare Tunnel Token [回车保持现有]: " input_token || return 1
            [ -z "$input_token" ] && input_token="$TUNNEL_TOKEN"
        else
            read_tty -p "请输入 Cloudflare Tunnel Token (隧道密钥): " input_token || return 1
        fi
        _INPUT_CF_TOKEN=$(echo "$input_token" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        local _norm_cf_tok=""
        if [ -z "$_INPUT_CF_TOKEN" ]; then
            echo -e "${RED}❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！${PLAIN}"
        elif _norm_cf_tok=$(normalize_and_validate_cf_tunnel_token_xm "$_INPUT_CF_TOKEN"); then
            _INPUT_CF_TOKEN="$_norm_cf_tok"
            break
        else
            echo -e "${RED}❌ Tunnel Token 无效！（注意：请勿填成 Cloudflare DNS API Token 或隧道 UUID；请复制 Zero Trust -> Networks -> Tunnels -> Configure 中以 eyJh 开头的完整隧道 Token，也可直接粘贴整条 cloudflared service install 命令）${PLAIN}"
        fi
    done

    while true; do
        if [ -n "$CF_TUNNEL_DOMAIN" ]; then
            read_tty -p "请输入绑定的隧道域名 (如 node.example.com) [回车保持现有: ${CF_TUNNEL_DOMAIN}]: " input_domain || return 1
            [ -z "$input_domain" ] && input_domain="$CF_TUNNEL_DOMAIN"
        else
            read_tty -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com): " input_domain || return 1
        fi
        _INPUT_CF_DOMAIN=$(echo "$input_domain" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//' | tr -d ' \r\n"'\''' | tr '[:upper:]' '[:lower:]')
        if [ -z "$_INPUT_CF_DOMAIN" ]; then
            echo -e "${RED}❌ 隧道域名不能为空！${PLAIN}"
        elif [[ ! "$_INPUT_CF_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            echo -e "${RED}❌ 隧道域名格式无效 (${_INPUT_CF_DOMAIN})，请重新输入！${PLAIN}"
        else
            break
        fi
    done

    _INPUT_CF_PORT="$default_port"
    if [ "$ask_port" = "1" ]; then
        while true; do
            read_tty -p "请输入本地 Xray 隧道监听端口 [默认 ${default_port}]: " input_port || return 1
            [ -z "$input_port" ] && input_port="$default_port"
            if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须是 1-65535 之间的数字！${PLAIN}"
                continue
            fi
            if [ "$input_port" = "$port_xc" ] || [ "$input_port" = "$port_h3" ]; then
                echo -e "${RED}❌ 本地隧道端口 (${input_port}) 不能与原生入站端口 (${port_xc}/${port_h3}) 冲突！${PLAIN}"
                continue
            fi
            conflict=$(is_tcp_port_occupied_by_other "$input_port" "$default_port" || true)
            if [ -n "$conflict" ]; then
                echo -e "${RED}❌ TCP 端口 ${input_port} 已被其他进程占用: ${conflict}${PLAIN}"
                continue
            fi
            _INPUT_CF_PORT="$input_port"
            break
        done
    fi
}

save_tunnel_meta_and_env() {
    local token="$1" domain="$2" port="$3" mode="${4:-0}" enabled="${5:-1}" warp="${6:-1}"
    mkdir -p "$(dirname "$TUNNEL_CONF")"
    cat > "$TUNNEL_CONF" << EOF
CF_TUNNEL_DOMAIN="${domain}"
CF_LOCAL_PORT="${port}"
TUNNEL_MODE="${mode}"
CF_TUNNEL_ENABLED="${enabled}"
WARP_ENABLED="${warp}"
EOF
    chmod 600 "$TUNNEL_CONF"

    cat > "$TUNNEL_ENV" << EOF
TUNNEL_TOKEN=${token}
EOF
    chmod 600 "$TUNNEL_ENV"
}

update_tunnel_token() {
    load_tunnel_meta
    if ! is_tunnel_active; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel。若要在标准 VPS 模式开启附加隧道，请运行 xm tunnel enable。${PLAIN}"
        return 1
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}     更新 Cloudflare Tunnel 隧道密钥与域名        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    prompt_tunnel_fields 0 "${CF_LOCAL_PORT:-8080}" || return 1

    TUNNEL_TOKEN="$_INPUT_CF_TOKEN"
    CF_TUNNEL_DOMAIN="$_INPUT_CF_DOMAIN"
    CF_TUNNEL_ENABLED="1"
    save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "1" "${WARP_ENABLED:-1}"

    if is_systemd; then
        write_cloudflared_unit_local
        systemctl daemon-reload
        systemctl enable cloudflared 2>/dev/null || true
        systemctl reset-failed cloudflared >/dev/null 2>&1 || true
        if ! systemctl restart cloudflared || ! { sleep 1; systemctl is-active --quiet cloudflared; }; then
            echo -e "${YELLOW}⚠️ cloudflared 启动异常，最近错误日志：${PLAIN}"
            journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
        fi
    else
        stop_proc_graceful cloudflared
        start_cloudflared_container
        sleep 1
        if ! is_proc_alive cloudflared; then
            echo -e "${YELLOW}⚠️ cloudflared 进程启动异常，最近错误日志：${PLAIN}"
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi

    echo -e "${GREEN}✅ Cloudflare 隧道配置已更新并重启！${PLAIN}"
    show_info
}

manage_native_tunnel() {
    local sub="${1:-}"
    local flag="${2:-}"
    load_tunnel_meta

    if [ "$TUNNEL_MODE" = "1" ]; then
        if [ "$sub" = "status" ]; then
            status_xray
            return $?
        elif [ "$sub" = "update-core" ] || [ "$sub" = "upgrade" ]; then
            upgrade_cloudflared
            return $?
        fi
        echo -e "${YELLOW}💡 当前处于纯容器/NAT 穿透模式，隧道为基础入栈不可关闭；如需更新 Token/域名请使用 xm token。${PLAIN}"
        if [ "$sub" = "enable" ] || [ "$sub" = "update" ]; then
            update_tunnel_token
        fi
        return $?
    fi

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"; return 1; }

    local has_xt="0" cur_port cur_path
    cur_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
    [ -n "$cur_path" ] && has_xt="1"

    if [ -z "$sub" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}     标准 VPS Cloudflare Tunnel 附加隧道管理      ${PLAIN}"
        if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt" = "1" ]; then
            echo -e "     当前状态: ${GREEN}已开启${PLAIN} (${CYAN}${CF_TUNNEL_DOMAIN:-未知} -> 127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN})"
        else
            echo -e "     当前状态: ${YELLOW}未开启 (仅原生 443/8443 双栈)${PLAIN}"
        fi
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 开启 / 更新 Cloudflare Tunnel 附加隧道 (enable)"
        echo -e " ${GREEN}2.${PLAIN} 查看附加隧道状态与配置 (status)"
        echo -e " ${RED}3.${PLAIN} 关闭并移除 Cloudflare Tunnel 附加隧道 (disable)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c
        read_tty -p "请输入选项 [0-3]: " c || return 1
        case "$c" in
            1) sub="enable" ;;
            2) sub="status" ;;
            3) sub="disable" ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    case "$sub" in
        status)
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}       标准 VPS Cloudflare Tunnel 状态            ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt" = "1" ]; then
                echo -e "  附加隧道状态  : ${GREEN}已启用${PLAIN}"
                echo -e "  隧道绑定域名  : ${CYAN}${CF_TUNNEL_DOMAIN:-未设置}${PLAIN}"
                echo -e "  本地回源监听  : ${CYAN}127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN}"
                echo -e "  隧道入站路径  : ${CYAN}${cur_path:-未知}${PLAIN}"
                echo -e "  Zero Trust配置: ${GREEN}HTTP -> 127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN}"
                if is_systemd; then
                    echo -e "\n${CYAN}>>> cloudflared 服务状态:${PLAIN}"
                    systemctl status cloudflared --no-pager || true
                    if ! systemctl is-active --quiet cloudflared 2>/dev/null; then
                        echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                        journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
                    fi
                else
                    echo -e "\n${CYAN}>>> cloudflared 进程状态:${PLAIN}"
                    local live_cf_st
                    live_cf_st=$(list_live_procs cloudflared)
                    [ -n "$live_cf_st" ] && echo "$live_cf_st" || echo "cloudflared 未运行"
                fi
            else
                echo -e "  附加隧道状态  : ${YELLOW}未启用${PLAIN}"
                echo -e "  提示          : 运行 ${GREEN}xm tunnel enable${PLAIN} 可随时开启第 4 个隧道优选节点。"
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            ;;
        enable|update|on)
            if ! command -v jq >/dev/null 2>&1; then
                echo -e "${RED}❌ 未检测到 jq，请先安装 jq (apt/yum install -y jq) 后重试！${PLAIN}"
                return 1
            fi
            local uuid port_xc port_h3 default_port xt_path tmp_dir tmp_cfg
            uuid=$(get_inbound_field "" "uuid")
            if [ -z "$uuid" ]; then
                echo -e "${RED}❌ 未能从 $CONFIG 解析到现有 UUID！${PLAIN}"
                return 1
            fi
            port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")
            port_h3=$(get_inbound_field "xhttp-h3-in" "port")
            default_port="${cur_port:-${CF_LOCAL_PORT:-8080}}"

            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}     开启 / 更新 Cloudflare Tunnel 附加隧道       ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            prompt_tunnel_fields 1 "$default_port" "$port_xc" "$port_h3" || return 1

            [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

            xt_path="${cur_path:-/${uuid}-xt}"
            tmp_dir=$(mktemp -d)
            tmp_cfg="${tmp_dir}/config.json"
            jq --arg uuid "$uuid" --arg path "$xt_path" --argjson port "$_INPUT_CF_PORT" '
                .inbounds = ((.inbounds // []) |
                    if any(.tag == "xhttp-tunnel-in") then
                        map(if .tag == "xhttp-tunnel-in" then
                            .listen = "127.0.0.1" |
                            .port = $port |
                            .streamSettings.security = "none" |
                            .streamSettings.xhttpSettings.path = $path
                        else . end)
                    else
                        . + [{
                            "tag": "xhttp-tunnel-in",
                            "listen": "127.0.0.1",
                            "port": $port,
                            "protocol": "vless",
                            "settings": {
                                "clients": [{"id": $uuid, "flow": ""}],
                                "decryption": "none"
                            },
                            "streamSettings": {
                                "network": "xhttp",
                                "security": "none",
                                "sockopt": {"trustedXForwardedFor": ["CF-Connecting-IP"]},
                                "xhttpSettings": {"mode": "auto", "path": $path}
                            },
                            "sniffing": {
                                "enabled": true,
                                "destOverride": ["http", "tls", "quic"],
                                "metadataOnly": false
                            }
                        }]
                    end)
            ' "$CONFIG" > "$tmp_cfg"

            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 新配置语法测试失败，已取消更改！${PLAIN}"
                return 1
            fi
            chmod 600 "$tmp_cfg"
            mv -f "$tmp_cfg" "$CONFIG"
            rm -rf "$tmp_dir"

            save_tunnel_meta_and_env "$_INPUT_CF_TOKEN" "$_INPUT_CF_DOMAIN" "$_INPUT_CF_PORT" "0" "1" "${WARP_ENABLED:-1}"
            if is_systemd; then
                write_cloudflared_unit_local
                systemctl daemon-reload
                systemctl enable cloudflared 2>/dev/null || true
            fi
            restart_xray || return 1
            echo -e "${GREEN}✅ 标准 VPS 的 Cloudflare Tunnel 附加隧道已开启/更新！${PLAIN}"
            show_info
            ;;
        disable|off|remove)
            if [ "$CF_TUNNEL_ENABLED" != "1" ] && [ "$has_xt" != "1" ] && [ ! -f "$TUNNEL_ENV" ]; then
                echo -e "${YELLOW}💡 当前标准 VPS 未开启 Cloudflare Tunnel 附加隧道，无需关闭。${PLAIN}"
                return 0
            fi
            if ! command -v jq >/dev/null 2>&1; then
                echo -e "${RED}❌ 当前系统缺少 jq，无法安全修改 $CONFIG 移除隧道入站！${PLAIN}"
                return 1
            fi
            if [ "$flag" != "--yes" ]; then
                local confirm=""
                read_tty -p "⚠️ 确认关闭并移除标准 VPS 的 Cloudflare Tunnel 附加隧道吗？(y/n): " confirm || return 0
                if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
                    echo -e "${YELLOW}已取消操作。${PLAIN}"
                    return 0
                fi
            fi

            local tmp_dir tmp_cfg
            tmp_dir=$(mktemp -d)
            tmp_cfg="${tmp_dir}/config.json"
            jq '.inbounds = ((.inbounds // []) | map(select(.tag != "xhttp-tunnel-in")))' "$CONFIG" > "$tmp_cfg"
            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                echo -e "${RED}❌ 移除隧道入站后配置校验失败，已保留原配置与隧道服务！${PLAIN}"
                rm -rf "$tmp_dir"
                return 1
            fi
            chmod 600 "$tmp_cfg"
            mv -f "$tmp_cfg" "$CONFIG"
            rm -rf "$tmp_dir"

            if is_systemd; then
                systemctl stop cloudflared 2>/dev/null || true
                systemctl disable cloudflared 2>/dev/null || true
                rm -f /etc/systemd/system/cloudflared.service
                systemctl daemon-reload
            else
                stop_proc_graceful cloudflared
            fi

            rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" /var/log/cloudflared.log
            restart_xray || return 1
            echo -e "${GREEN}✅ 已关闭并移除 Cloudflare Tunnel 附加隧道，恢复纯标准原生 VPS 模式！${PLAIN}"
            show_info
            ;;
        update-core|upgrade)
            upgrade_cloudflared
            ;;
        *)
            echo "用法: xm tunnel [enable|status|disable|update-core]"
            return 1
            ;;
    esac
}

hy2_uri_encode() {
    local raw="${1:-}"
    if command -v jq >/dev/null 2>&1; then
        jq -rn --arg v "$raw" '$v|@uri'
    else
        echo "$raw"
    fi
}

hy2_random_secret() {
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16
}

hy2_check_udp_port_conflict() {
    local port="$1" h3_port="${2:-}" cur_hy2_port="${3:-}" line=""
    if [ -n "$h3_port" ] && [ "$port" = "$h3_port" ]; then
        echo "与原生 XHTTP-H3 UDP 端口 (${h3_port}) 冲突"
        return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    else
        return 1
    fi
    [ -z "$line" ] && return 1
    if [ -n "$cur_hy2_port" ] && [ "$port" = "$cur_hy2_port" ]; then
        line=$(printf '%s\n' "$line" | grep -vE '"xray"|[0-9]+/xray' || true)
        [ -z "$line" ] && return 1
    fi
    echo "$line"
    return 0
}

hy2_pick_default_port() {
    local h3_port="${1:-}" xc_port="${2:-}" xt_port="${3:-}" socks_port="${4:-}" cur_port="${5:-}"
    local cand=""
    for cand in 18443 24443 34443 2087 2096 8444; do
        [ -n "$xc_port" ] && [ "$cand" = "$xc_port" ] && continue
        [ -n "$xt_port" ] && [ "$cand" = "$xt_port" ] && continue
        [ -n "$socks_port" ] && [ "$cand" = "$socks_port" ] && continue
        if [ "$cand" = "443" ] || [ "$cand" = "8443" ] || [ "$cand" = "8080" ] || [ "$cand" = "40000" ]; then
            continue
        fi
        if ! hy2_check_udp_port_conflict "$cand" "$h3_port" "$cur_port" >/dev/null 2>&1; then
            echo "$cand"
            return 0
        fi
    done
    echo "18443"
    return 0
}

cert_compute_der_sha256() {
    local cert_file="${1:-}" tmp_der pin=""
    [ -n "$cert_file" ] && [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1 || return 1
    tmp_der=$(mktemp)
    if openssl x509 -in "$cert_file" -outform der -out "$tmp_der" 2>/dev/null; then
        pin=$(compute_sha256 "$tmp_der")
    fi
    rm -f "$tmp_der"
    [ -n "$pin" ] || return 1
    printf '%s' "$pin"
}

hy2_cert_is_ca_signed() {
    local cert_file="$1" issuer="" subj=""
    [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1 || return 1
    issuer=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)
    subj=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' || true)
    [ -n "$issuer" ] && [ "$issuer" != "$subj" ]
}

hy2_cert_is_trusted_domain() {
    local cert_file="$1" sni="${2:-}"
    [ -n "$sni" ] || return 1
    [[ "$sni" == \*.* ]] && return 1
    [[ "$sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 1
    [[ "$sni" == *:* ]] && return 1
    hy2_cert_is_ca_signed "$cert_file"
}

hy2_ensure_cert() {
    local force_self="${1:-0}" ip="${2:-127.0.0.1}"
    local cert_file key_file
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    if [ -n "$cert_file" ] && [ -f "$cert_file" ]; then
        key_file=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.tlsSettings.certificates[0].keyFile // empty' "$CONFIG" 2>/dev/null | head -n1)
        if [ -n "$key_file" ] && [ -f "$key_file" ]; then
            HY2_CERT_FILE="$cert_file"
            HY2_KEY_FILE="$key_file"
            return 0
        fi
    fi
    if [ -f "/etc/xray/cert/cert.crt" ] && [ -f "/etc/xray/cert/private.key" ]; then
        HY2_CERT_FILE="/etc/xray/cert/cert.crt"
        HY2_KEY_FILE="/etc/xray/cert/private.key"
        return 0
    fi
    if [ -f "/etc/xray/cert/hy2_self.crt" ] && [ -f "/etc/xray/cert/hy2_self.key" ]; then
        HY2_CERT_FILE="/etc/xray/cert/hy2_self.crt"
        HY2_KEY_FILE="/etc/xray/cert/hy2_self.key"
        return 0
    fi

    if [ "$force_self" != "1" ]; then
        echo -e "${YELLOW}⚠️ 未检测到 /etc/xray/cert/cert.crt 域名证书。${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 生成自签名 EC 证书 (即开即用，分享链接自动带 insecure=1)"
        echo -e "  ${GREEN}2.${PLAIN} 前往申请正式域名证书 (xm cert issue)"
        echo -e "  ${GREEN}0.${PLAIN} 取消"
        local c=""
        read_tty -p "请选择 [0-2，默认 1]: " c || return 1
        c=$(echo "$c" | tr -d ' \t\r\n')
        [ -z "$c" ] && c="1"
        case "$c" in
            1) ;;
            2)
                manage_cert issue || return 1
                if [ -f "/etc/xray/cert/cert.crt" ] && [ -f "/etc/xray/cert/private.key" ]; then
                    HY2_CERT_FILE="/etc/xray/cert/cert.crt"
                    HY2_KEY_FILE="/etc/xray/cert/private.key"
                    return 0
                fi
                return 1
                ;;
            *) return 1 ;;
        esac
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少 openssl，无法生成自签名证书！${PLAIN}"
        return 1
    fi
    mkdir -p /etc/xray/cert
    local san_ext=""
    if [[ "$ip" == *:* ]] || [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        san_ext="subjectAltName=DNS:www.bing.com,IP:${ip}"
    else
        san_ext="subjectAltName=DNS:${ip}"
    fi
    if openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=www.bing.com" -addext "$san_ext" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1 || \
       openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=www.bing.com" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1; then
        chmod 600 /etc/xray/cert/hy2_self.key
        chmod 644 /etc/xray/cert/hy2_self.crt
        HY2_CERT_FILE="/etc/xray/cert/hy2_self.crt"
        HY2_KEY_FILE="/etc/xray/cert/hy2_self.key"
        echo -e "${GREEN}✅ 已生成 Hysteria2 自签名证书: /etc/xray/cert/hy2_self.crt${PLAIN}"
        return 0
    fi
    echo -e "${RED}❌ 生成自签名证书失败！${PLAIN}"
    return 1
}

hy2_load_hop_meta() {
    HY2_HOP_ENABLED="0"
    HY2_HOP_DISABLED="0"
    HY2_HOP_RANGE=""
    HY2_HOP_TARGET=""
    if [ -f "$HY2_HOP_CONF" ]; then
        local _en _dis _rg _tg
        _en=$(grep -E '^HY2_HOP_ENABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _dis=$(grep -E '^HY2_HOP_DISABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _rg=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _tg=$(grep -E '^HY2_HOP_TARGET=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        [ "$_en" = "1" ] && HY2_HOP_ENABLED="1"
        if [ "$_dis" = "1" ] || [ "$_en" = "0" ]; then
            HY2_HOP_DISABLED="1"
        fi
        [ -n "$_rg" ] && HY2_HOP_RANGE="$_rg"
        [ -n "$_tg" ] && HY2_HOP_TARGET="$_tg"
    fi
}

hy2_normalize_hop_range() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n"' | tr ':' '-')
    case "$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')" in
        ""|keep) printf '%s' ""; return 0 ;;
        0|off|no|n|none|disable|disabled|false) printf '%s' "off"; return 0 ;;
        1|on|yes|y|true|default) raw="$HY2_HOP_DEFAULT_RANGE" ;;
    esac
    local IFS=',' seg s e out=""
    for seg in $raw; do
        if [[ ! "$seg" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            return 1
        fi
        s="${BASH_REMATCH[1]}"
        e="${BASH_REMATCH[2]}"
        if [ "$s" -lt 1024 ] || [ "$e" -gt 65535 ] || [ "$s" -ge "$e" ]; then
            return 1
        fi
        out="${out:+${out},}${s}-${e}"
    done
    [ -n "$out" ] || return 1
    printf '%s' "$out"
}

hy2_validate_hop_conflicts() {
    local norm_range="$1" h3_port="${2:-}" hy2_port="${3:-}"
    local IFS=',' seg s e
    for seg in $norm_range; do
        s="${seg%-*}"
        e="${seg#*-}"
        if [[ "$h3_port" =~ ^[0-9]+$ ]] && [ "$h3_port" -ge "$s" ] && [ "$h3_port" -le "$e" ]; then
            echo "范围 ${seg} 包含了 XHTTP-H3 正在监听的 ${h3_port}/udp，会劫持 H3 流量（请避开 ${h3_port}，推荐 ${HY2_HOP_DEFAULT_RANGE}）"
            return 1
        fi
        if command -v ss >/dev/null 2>&1; then
            local hit=""
            hit=$(ss -H -ulpn 2>/dev/null | awk -v s="$s" -v e="$e" -v hp="${hy2_port:-0}" '
                {
                    n = split($4, a, ":");
                    p = a[n] + 0;
                    if (p >= s && p <= e && p != hp && $0 !~ /"xray"/) {
                        print p " (" $6 ")";
                        exit;
                    }
                }
            ' || true)
            if [ -n "$hit" ]; then
                echo "范围 ${seg} 内存在其他非 Xray 进程正在监听的 UDP 端口: ${hit}"
                return 1
            fi
        fi
    done
    return 0
}

hy2_remove_firewall_hop_range() {
    local old_range="${1:-}"
    [ -n "$old_range" ] || return 0
    local IFS=',' seg seg_colon
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in $old_range; do
            seg_colon="${seg//-/:}"
            ufw delete allow "${seg_colon}/udp" >/dev/null 2>&1 || true
        done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local changed=0
        for seg in $old_range; do
            if firewall-cmd --remove-port="${seg}/udp" --permanent >/dev/null 2>&1; then
                changed=1
            fi
        done
        [ "$changed" -eq 1 ] && firewall-cmd --reload >/dev/null 2>&1 || true
    fi
}

hy2_clear_netfilter_hop_now() {
    local b
    for b in iptables ip6tables; do
        command -v "$b" >/dev/null 2>&1 || continue
        while "$b" -t nat -D PREROUTING -p udp -j XRAY_HY2_HOP 2>/dev/null; do :; done
        "$b" -t nat -F XRAY_HY2_HOP 2>/dev/null || true
        "$b" -t nat -X XRAY_HY2_HOP 2>/dev/null || true
        while "$b" -D INPUT -p udp -j XRAY_HY2_HOP_IN 2>/dev/null; do :; done
        "$b" -F XRAY_HY2_HOP_IN 2>/dev/null || true
        "$b" -X XRAY_HY2_HOP_IN 2>/dev/null || true
    done
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet xray_hy2_hop 2>/dev/null || true
    fi
}

hy2_write_hop_apply_script() {
    mkdir -p "$(dirname "$HY2_HOP_SCRIPT")"
    cat > "$HY2_HOP_SCRIPT" << 'HOP_SCRIPT'
#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
CONF="/etc/xray/hy2_hop.conf"
ACTION="${1:-start}"

clear_rules() {
    local b
    for b in iptables ip6tables; do
        command -v "$b" >/dev/null 2>&1 || continue
        while "$b" -t nat -D PREROUTING -p udp -j XRAY_HY2_HOP 2>/dev/null; do :; done
        "$b" -t nat -F XRAY_HY2_HOP 2>/dev/null || true
        "$b" -t nat -X XRAY_HY2_HOP 2>/dev/null || true
        while "$b" -D INPUT -p udp -j XRAY_HY2_HOP_IN 2>/dev/null; do :; done
        "$b" -F XRAY_HY2_HOP_IN 2>/dev/null || true
        "$b" -X XRAY_HY2_HOP_IN 2>/dev/null || true
    done
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet xray_hy2_hop 2>/dev/null || true
    fi
}

apply_xtables_family() {
    local b="$1"
    [ "$b" = "ip6tables" ] && [ ! -f /proc/net/if_inet6 ] && return 1
    command -v "$b" >/dev/null 2>&1 || return 1
    "$b" -t nat -L PREROUTING >/dev/null 2>&1 || return 1
    "$b" -t nat -N XRAY_HY2_HOP 2>/dev/null || true
    "$b" -t nat -F XRAY_HY2_HOP
    local IFS=',' seg seg_c
    local -a SEGS=()
    read -r -a SEGS <<< "$RG"
    for seg in "${SEGS[@]}"; do
        seg_c="${seg//-/:}"
        "$b" -t nat -A XRAY_HY2_HOP -p udp --dport "$seg_c" -j REDIRECT --to-ports "$TG" || return 1
    done
    "$b" -t nat -I PREROUTING 1 -p udp -j XRAY_HY2_HOP || return 1
    if "$b" -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
        "$b" -N XRAY_HY2_HOP_IN 2>/dev/null || true
        "$b" -F XRAY_HY2_HOP_IN
        "$b" -A XRAY_HY2_HOP_IN -p udp --dport "$TG" -j ACCEPT 2>/dev/null || true
        for seg in "${SEGS[@]}"; do
            "$b" -A XRAY_HY2_HOP_IN -p udp --dport "${seg//-/:}" -j ACCEPT 2>/dev/null || true
        done
        "$b" -I INPUT 1 -p udp -j XRAY_HY2_HOP_IN 2>/dev/null || true
    fi
    return 0
}

if [ "$ACTION" = "stop" ]; then
    clear_rules
    exit 0
fi

[ -f "$CONF" ] || { clear_rules; exit 0; }
EN=$(grep -E '^HY2_HOP_ENABLED=' "$CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
RG=$(grep -E '^HY2_HOP_RANGE=' "$CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
TG=$(grep -E '^HY2_HOP_TARGET=' "$CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")

if [ "$EN" != "1" ] || [[ ! "$TG" =~ ^[0-9]+$ ]] || [[ ! "$RG" =~ ^[0-9]+-[0-9]+(,[0-9]+-[0-9]+)*$ ]]; then
    clear_rules
    exit 0
fi

clear_rules
APPLIED=0
APPLIED_V4=0
APPLIED_V6=0
NEED_V4=0
NEED_V6=0
if command -v ip >/dev/null 2>&1; then
    ip -4 addr show scope global 2>/dev/null | grep -q 'inet ' && NEED_V4=1
    [ -s /proc/net/if_inet6 ] && ip -6 addr show scope global 2>/dev/null | grep -qiE 'inet6 [23][0-9a-f]{0,3}:' && NEED_V6=1
fi
[ "$NEED_V4" -eq 0 ] && [ "$NEED_V6" -eq 0 ] && NEED_V4=1

modprobe iptable_nat 2>/dev/null || true
[ -s /proc/net/if_inet6 ] && modprobe ip6table_nat 2>/dev/null || true

apply_xtables_family iptables && APPLIED_V4=1
apply_xtables_family ip6tables && APPLIED_V6=1

if { [ "$APPLIED_V4" -eq 1 ] || [ "$APPLIED_V6" -eq 1 ]; } && \
   { [ "$NEED_V4" -eq 0 ] || [ "$APPLIED_V4" -eq 1 ]; } && \
   { [ "$NEED_V6" -eq 0 ] || [ "$APPLIED_V6" -eq 1 ]; }; then
    APPLIED=1
elif command -v nft >/dev/null 2>&1; then
    clear_rules
    if nft -f - << NFT_EOF >/dev/null 2>&1
table inet xray_hy2_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport { ${RG} } redirect to :${TG}
    }
    chain input {
        type filter hook input priority -10; policy accept;
        udp dport ${TG} accept
        udp dport { ${RG} } accept
    }
}
NFT_EOF
    then
        APPLIED=1
    fi
fi

if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    apply_xtables_family iptables && APPLIED=1
    apply_xtables_family ip6tables && APPLIED=1
fi

if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    exit 1
fi
exit 0
HOP_SCRIPT
    chmod 700 "$HY2_HOP_SCRIPT"
}

hy2_hop_teardown() {
    hy2_load_hop_meta
    local prev_range="$HY2_HOP_RANGE"
    if is_systemd && [ -f "$HY2_HOP_UNIT" ]; then
        systemctl stop xray-hy2-hop.service >/dev/null 2>&1 || true
        systemctl disable xray-hy2-hop.service >/dev/null 2>&1 || true
        rm -f "$HY2_HOP_UNIT"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    hy2_clear_netfilter_hop_now
    [ -n "$prev_range" ] && hy2_remove_firewall_hop_range "$prev_range"
    rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
}

hy2_hop_disable() {
    hy2_hop_teardown
    mkdir -p "$(dirname "$HY2_HOP_CONF")"
    cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="0"
HY2_HOP_DISABLED="1"
HY2_HOP_RANGE=""
HY2_HOP_TARGET=""
EOF
    chmod 600 "$HY2_HOP_CONF"
}

hy2_hop_setup() {
    local raw_range="$1" target_port="$2" h3_port="${3:-}"
    local norm_range conflict_msg=""
    if ! norm_range=$(hy2_normalize_hop_range "$raw_range") || [ -z "$norm_range" ] || [ "$norm_range" = "off" ]; then
        echo -e "${RED}❌ 端口跳跃范围格式无效 (${raw_range})！请使用 1024-65535 之间的 起始-结束 端口段（如 ${HY2_HOP_DEFAULT_RANGE}）。${PLAIN}"
        return 1
    fi
    [ -z "$h3_port" ] && [ -f "$CONFIG" ] && h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    if ! conflict_msg=$(hy2_validate_hop_conflicts "$norm_range" "$h3_port" "$target_port"); then
        echo -e "${RED}❌ 端口跳跃范围冲突: ${conflict_msg}${PLAIN}"
        return 1
    fi

    hy2_load_hop_meta
    local prev_en="$HY2_HOP_ENABLED" prev_rg="$HY2_HOP_RANGE" prev_tg="$HY2_HOP_TARGET"
    if [ -n "$prev_rg" ] && [ "$prev_rg" != "$norm_range" ]; then
        hy2_remove_firewall_hop_range "$prev_rg"
    fi

    local IFS=',' seg seg_colon
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in $norm_range; do
            seg_colon="${seg//-/:}"
            ufw allow "${seg_colon}/udp" >/dev/null 2>&1 || true
        done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for seg in $norm_range; do
            firewall-cmd --add-port="${seg}/udp" --permanent >/dev/null 2>&1 || true
        done
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    mkdir -p "$(dirname "$HY2_HOP_CONF")"
    (
        umask 077
        cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="1"
HY2_HOP_DISABLED="0"
HY2_HOP_RANGE="${norm_range}"
HY2_HOP_TARGET="${target_port}"
EOF
    )
    chmod 600 "$HY2_HOP_CONF"
    hy2_write_hop_apply_script

    if ! "$HY2_HOP_SCRIPT" start; then
        hy2_remove_firewall_hop_range "$norm_range"
        if [ "$prev_en" = "1" ] && [ -n "$prev_rg" ] && [ -n "$prev_tg" ]; then
            (
                umask 077
                cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="1"
HY2_HOP_DISABLED="0"
HY2_HOP_RANGE="${prev_rg}"
HY2_HOP_TARGET="${prev_tg}"
EOF
            )
            chmod 600 "$HY2_HOP_CONF"
            "$HY2_HOP_SCRIPT" start >/dev/null 2>&1 || true
        else
            rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
        fi
        echo -e "${RED}❌ 当前系统内核不支持 iptables/nftables NAT PREROUTING REDIRECT（常见于受限容器），无法开启服务端端口段转发！${PLAIN}"
        echo -e "${YELLOW}💡 替代方案: 在客户端 v2rayN 节点的“跳跃端口”填入 ${target_port}-${target_port}，即可免服务端转发开启本地源端口自动跳跃。${PLAIN}"
        return 1
    fi

    if is_systemd; then
        cat > "$HY2_HOP_UNIT" << UNIT_EOF
[Unit]
Description=Xray Hysteria2 UDP Port Hopping Redirect Rules
After=network-pre.target ufw.service firewalld.service netfilter-persistent.service iptables.service ip6tables.service nftables.service
Before=xray.service

[Service]
Type=oneshot
ExecStart=${HY2_HOP_SCRIPT} start
ExecStop=${HY2_HOP_SCRIPT} stop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable xray-hy2-hop.service >/dev/null 2>&1 || true
    fi
    return 0
}

hy2_build_share_uri() {
    local ip_arg="${1:-}"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1
    local hy2_json
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$hy2_json" ] || return 1

    local port auth obfs_pw cert_file sni ip host_addr sni_qs insecure_flag=0 qs=""
    port=$(echo "$hy2_json" | jq -r '.port // empty')
    auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // .streamSettings.hysteriaSettings.auth // empty')
    obfs_pw=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
    cert_file=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
    [ -z "$port" ] || [ -z "$auth" ] && return 1

    ip="${ip_arg:-$(fetch_public_ip)}"
    sni=$(extract_sni_from_cert "$cert_file")
    local pin_sha256="" is_ca_ip_cert=0
    if hy2_cert_is_trusted_domain "$cert_file" "$sni"; then
        host_addr=$(format_host_for_url "$sni")
        sni_qs="$sni"
        insecure_flag=0
    elif hy2_cert_is_ca_signed "$cert_file"; then
        # CA 签发的泛域名证书 (*.example.com) 或 Let's Encrypt 正式短期 IP 证书
        host_addr=$(format_host_for_url "$ip")
        if [[ "$sni" == \*.* ]]; then
            sni_qs="www.${sni#\*.}"
        else
            # 正式 CA IP 证书：走系统根证书 + SAN IP 校验，不写死 pinSHA256 以免 3 天自动续期后指纹变化断连
            sni_qs=""
            is_ca_ip_cert=1
        fi
        insecure_flag=0
    else
        # 自签名证书 (hy2_self.crt)
        host_addr=$(format_host_for_url "$ip")
        if [[ "$sni" == \*.* ]]; then
            sni_qs="www.${sni#\*.}"
        elif [ -n "$sni" ] && [[ ! "$sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [[ "$sni" != *:* ]]; then
            sni_qs="$sni"
        else
            sni_qs="www.bing.com"
        fi
        insecure_flag=1
        pin_sha256=$(cert_compute_der_sha256 "$cert_file" || true)
    fi

    [ -n "$sni_qs" ] && qs="${qs:+${qs}&}sni=$(hy2_uri_encode "$sni_qs")"
    if [ "$insecure_flag" -eq 1 ]; then
        qs="${qs:+${qs}&}insecure=1"
        [ -n "$pin_sha256" ] && qs="${qs:+${qs}&}pinSHA256=${pin_sha256}"
    fi
    local hy2_ech_keys hy2_ech_cfg=""
    hy2_ech_keys=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$hy2_ech_keys" ] && [ "$is_ca_ip_cert" -eq 0 ]; then
        hy2_ech_cfg=$(ech_derive_config_list "$hy2_ech_keys" 2>/dev/null || true)
        [ -n "$hy2_ech_cfg" ] && qs="${qs:+${qs}&}ech=$(hy2_uri_encode "$hy2_ech_cfg")"
    fi
    if [ -n "$obfs_pw" ]; then
        qs="${qs:+${qs}&}obfs=salamander&obfs-password=$(hy2_uri_encode "$obfs_pw")"
    fi
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        qs="${qs:+${qs}&}mport=$(hy2_uri_encode "$HY2_HOP_RANGE")"
    fi

    local auth_enc
    auth_enc=$(hy2_uri_encode "$auth")
    if [ -n "$qs" ]; then
        echo "hysteria2://${auth_enc}@${host_addr}:${port}?${qs}#Hysteria2-${port}"
    else
        echo "hysteria2://${auth_enc}@${host_addr}:${port}#Hysteria2-${port}"
    fi
}

hy2_get_current_cc_info() {
    _HY2_CUR_KEY="none"
    _HY2_CUR_BADGE="未开启"
    _HY2_CUR_DETAIL="未开启 Hysteria2 节点"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1
    local hy2_json cc_mode bbr_prof brutal_up brutal_down up_num down_num
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$hy2_json" ] || return 1

    cc_mode=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' 2>/dev/null || true)
    bbr_prof=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' 2>/dev/null || true)
    brutal_up=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null || true)
    brutal_down=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null || true)
    up_num=$(printf '%s' "$brutal_up" | grep -oE '[0-9]+' | head -n1 || true)
    down_num=$(printf '%s' "$brutal_down" | grep -oE '[0-9]+' | head -n1 || true)

    if [ "$cc_mode" = "reno" ]; then
        _HY2_CUR_KEY="reno"
        _HY2_CUR_BADGE="Reno"
        _HY2_CUR_DETAIL="Reno 传统丢包退避 (极度保守)"
    elif [ "$cc_mode" != "bbr" ] && { [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; }; then
        _HY2_CUR_KEY="brutal"
        if [ -n "$up_num" ] && [ -n "$down_num" ]; then
            _HY2_CUR_BADGE="Brutal ${up_num}/${down_num}Mbps"
        else
            _HY2_CUR_BADGE="Brutal ${brutal_up:-?}/${brutal_down:-?}"
        fi
        _HY2_CUR_DETAIL="Brutal 恒定发包 (上行 ${brutal_up:-默认} / 下行 ${brutal_down:-默认})"
    elif [ "$cc_mode" = "bbr" ]; then
        case "$bbr_prof" in
            conservative)
                _HY2_CUR_KEY="conservative"
                _HY2_CUR_BADGE="BBR-conservative"
                _HY2_CUR_DETAIL="BBR - conservative (保守稳健 / 超调抑制与队列排空)"
                ;;
            aggressive)
                _HY2_CUR_KEY="aggressive"
                _HY2_CUR_BADGE="BBR-aggressive"
                _HY2_CUR_DETAIL="BBR - aggressive (激进抢占 / 3.0x 爬坡与 2.5x 窗口)"
                ;;
            *)
                _HY2_CUR_KEY="standard"
                _HY2_CUR_BADGE="BBR-standard"
                _HY2_CUR_DETAIL="BBR - standard (默认综合均衡，防测速断流)"
                ;;
        esac
    else
        _HY2_CUR_KEY="default"
        _HY2_CUR_BADGE="默认协商"
        _HY2_CUR_DETAIL="默认协商 (未显式锁定 BBR，建议锁定 BBR-standard)"
    fi
    return 0
}

hy2_show_status() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少 jq，无法解析 Hysteria2 状态！${PLAIN}"
        return 1
    fi
    local hy2_json
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           Hysteria2 协议节点状态                 ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -z "$hy2_json" ]; then
        echo -e "  节点状态   : ${YELLOW}未开启${PLAIN}"
        echo -e "  开启提示   : 执行 ${GREEN}xm hy2 enable${PLAIN} 即可一键开启 Hysteria2 节点。"
        echo -e "${BLUE}==================================================${PLAIN}"
        return 0
    fi
    local port auth obfs_pw cert_file cc_mode bbr_prof brutal_up brutal_down share_uri pin_sha256="" sni_chk=""
    local ech_keys_hy2 ech_cfg_hy2="" ech_outer_hy2=""
    port=$(echo "$hy2_json" | jq -r '.port // "未知"')
    auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // .streamSettings.hysteriaSettings.auth // "未知"')
    obfs_pw=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
    cert_file=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // "未知"')
    cc_mode=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty')
    bbr_prof=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty')
    brutal_up=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty')
    brutal_down=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty')
    ech_keys_hy2=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$ech_keys_hy2" ]; then
        ech_cfg_hy2=$(ech_derive_config_list "$ech_keys_hy2" 2>/dev/null || true)
        [ -n "$ech_cfg_hy2" ] && ech_outer_hy2=$(ech_extract_public_name "$ech_cfg_hy2" 2>/dev/null || true)
    fi
    share_uri=$(hy2_build_share_uri || true)
    if [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1; then
        if ! hy2_cert_is_ca_signed "$cert_file"; then
            pin_sha256=$(cert_compute_der_sha256 "$cert_file" || true)
        fi
    fi

    hy2_load_hop_meta
    echo -e "  节点状态   : ${GREEN}已开启 (Xray 原生 Hysteria2)${PLAIN}"
    echo -e "  UDP 端口   : ${CYAN}${port}/udp${PLAIN}"
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        echo -e "  端口跳跃   : ${GREEN}已开启${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${port}/udp${PLAIN}，分享链接已自动附带 ${YELLOW}&mport=${HY2_HOP_RANGE}${PLAIN})"
    else
        echo -e "  端口跳跃   : ${YELLOW}未开启${PLAIN} (固定单端口，可执行 ${CYAN}xm hy2 hop on${PLAIN} 开启 ${HY2_HOP_DEFAULT_RANGE} 跳跃防单流 QoS)"
    fi
    echo -e "  认证密码   : ${CYAN}${auth}${PLAIN}"
    if [ -n "$obfs_pw" ]; then
        echo -e "  UDP 混淆   : ${GREEN}salamander${PLAIN} (密码: ${CYAN}${obfs_pw}${PLAIN})"
    else
        echo -e "  UDP 混淆   : ${YELLOW}未开启 (标准 QUIC 伪装)${PLAIN}"
    fi
    if [ "$cc_mode" = "reno" ]; then
        echo -e "  拥塞控制   : ${CYAN}Reno 传统丢包退避${PLAIN} (极保守；跨洋有丢包时建议 ${GREEN}xm hy2 cc standard${PLAIN})"
    elif [ "$cc_mode" != "bbr" ] && { [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; }; then
        echo -e "  拥塞控制   : ${YELLOW}Brutal 恒定发包${PLAIN} (上行 ${CYAN}${brutal_up:-默认}${PLAIN} / 下行 ${CYAN}${brutal_down:-默认}${PLAIN}；若测速断流可执行 ${GREEN}xm hy2 cc standard${PLAIN})"
    elif [ "$cc_mode" = "bbr" ]; then
        local _prof_label="${bbr_prof:-standard}" _prof_note="默认综合均衡"
        case "$_prof_label" in
            conservative) _prof_note="保守稳健 / 超调抑制" ;;
            aggressive)   _prof_note="激进爬坡 / 强抢带宽" ;;
            *)            _prof_label="standard"; _prof_note="默认综合均衡" ;;
        esac
        echo -e "  拥塞控制   : ${GREEN}BBR 自适应 [${_prof_label}]${PLAIN} (${_prof_note}，服务端已锁定防断流)"
    else
        echo -e "  拥塞控制   : ${YELLOW}默认协商 (未显式锁定 BBR，建议执行 ${GREEN}xm hy2 cc standard${YELLOW} 锁定 BBR)${PLAIN}"
    fi
    echo -e "  TLS 证书   : ${CYAN}${cert_file}${PLAIN}"
    if [ -n "$ech_keys_hy2" ]; then
        echo -e "  TLS ECH    : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${ech_outer_hy2:-未知}${PLAIN}，分享链接已附带 &ech=)"
    else
        echo -e "  TLS ECH    : ${YELLOW}未开启${PLAIN} (可执行 ${CYAN}xm ech hy2 on${PLAIN} 单独开启)"
    fi
    if [ -n "$pin_sha256" ]; then
        echo -e "  自签指纹   : ${CYAN}${pin_sha256}${PLAIN} ${YELLOW}(Xray 26.11+ 客户端请填 pinnedPeerCertSha256)${PLAIN}"
    fi
    [ -n "$share_uri" ] && echo -e "  分享链接   : ${YELLOW}${share_uri}${PLAIN}"
    echo -e "  客户端提示 : ${CYAN}v2rayN 等客户端建议将 Hysteria 上下行带宽填 0/0 以双端启用 BBR 防断流${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
}

hy2_enable() {
    load_tunnel_meta
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "${RED}❌ 当前处于容器/Cloudflare Tunnel 穿透模式！${PLAIN}"
        echo -e "${YELLOW}💡 Cloudflare Tunnel 仅支持 HTTP/TCP 代理，无法转发 Hysteria2 所需的公网 UDP 流量；请先在具备公网 UDP 端口的原生 VPS 上运行 xm hy2。${PLAIN}"
        return 1
    fi
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先完成 Xray 安装！${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，请先安装 jq (apt/yum install -y jq) 后重试！${PLAIN}"
        return 1
    fi

    local cli_port="" cli_auth="" cli_obfs="" cli_cc="" cli_bbr_prof="" cli_brutal="" cli_ech_keys="" cli_hop="" no_obfs=0 no_ech=0 no_hop=0 auto_yes=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --port|-p) [ $# -ge 2 ] || { echo -e "${RED}❌ --port 缺少参数！${PLAIN}"; return 1; }; cli_port="$2"; shift 2 ;;
            --auth|-a) [ $# -ge 2 ] || { echo -e "${RED}❌ --auth 缺少参数！${PLAIN}"; return 1; }; cli_auth="$2"; shift 2 ;;
            --obfs) [ $# -ge 2 ] || { echo -e "${RED}❌ --obfs 缺少参数！${PLAIN}"; return 1; }; cli_obfs="$2"; shift 2 ;;
            --no-obfs) no_obfs=1; shift ;;
            --hop|--mport)
                if [ $# -ge 2 ] && [[ "$2" != --* ]]; then
                    cli_hop="$2"; shift 2
                else
                    cli_hop="$HY2_HOP_DEFAULT_RANGE"; shift
                fi
                ;;
            --no-hop) no_hop=1; cli_hop="off"; shift ;;
            --bbr)
                cli_cc="bbr"
                if [ $# -ge 2 ] && [[ "$2" =~ ^(standard|conservative|aggressive|STANDARD|CONSERVATIVE|AGGRESSIVE)$ ]]; then
                    cli_bbr_prof="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
                    shift 2
                else
                    cli_bbr_prof="${cli_bbr_prof:-standard}"
                    shift
                fi
                ;;
            --bbr-profile)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --bbr-profile 缺少参数！${PLAIN}"; return 1; }
                cli_cc="bbr"
                cli_bbr_prof="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
                shift 2
                ;;
            --reno) cli_cc="reno"; cli_bbr_prof=""; cli_brutal=""; shift ;;
            --cc)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --cc 缺少参数！${PLAIN}"; return 1; }
                case "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" in
                    bbr|standard) cli_cc="bbr"; cli_bbr_prof="standard" ;;
                    conservative) cli_cc="bbr"; cli_bbr_prof="conservative" ;;
                    aggressive)   cli_cc="bbr"; cli_bbr_prof="aggressive" ;;
                    reno)         cli_cc="reno"; cli_bbr_prof="" ;;
                    *)            cli_cc="brutal"; cli_brutal="$2" ;;
                esac
                shift 2
                ;;
            --brutal) [ $# -ge 2 ] || { echo -e "${RED}❌ --brutal 缺少参数！${PLAIN}"; return 1; }; cli_cc="brutal"; cli_brutal="$2"; shift 2 ;;
            --ech-keys) [ $# -ge 2 ] || { echo -e "${RED}❌ --ech-keys 缺少参数！${PLAIN}"; return 1; }; cli_ech_keys="$2"; shift 2 ;;
            --no-ech) no_ech=1; shift ;;
            --yes|-y) auto_yes=1; shift ;;
            *) echo -e "${RED}❌ 未知参数: $1${PLAIN}"; return 1 ;;
        esac
    done

    local cur_hy2_json cur_port cur_auth cur_obfs cur_cc cur_bbr_prof cur_up cur_down cur_ech_keys h3_port xc_port xt_port socks_port default_port ip
    cur_hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    cur_port=$(echo "$cur_hy2_json" | jq -r '.port // empty' 2>/dev/null || true)
    cur_auth=$(echo "$cur_hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty' 2>/dev/null || true)
    cur_obfs=$(echo "$cur_hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' 2>/dev/null | head -n1 || true)
    cur_cc=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' 2>/dev/null || true)
    cur_bbr_prof=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' 2>/dev/null || true)
    cur_up=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_down=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_ech_keys=$(echo "$cur_hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty' 2>/dev/null || true)
    if [ "$no_ech" -eq 1 ]; then
        cur_ech_keys=""
        load_ech_meta
        HY2_ECH_DISABLED="1"
        save_ech_meta
    elif [ -n "$cli_ech_keys" ]; then
        if ! ech_derive_config_list "$cli_ech_keys" >/dev/null 2>&1; then
            echo -e "${RED}❌ --ech-keys 格式无效，无法通过 xray tls ech 校验！${PLAIN}"
            return 1
        fi
        cur_ech_keys="$cli_ech_keys"
        load_ech_meta
        HY2_ECH_DISABLED="0"
        save_ech_meta
    elif [ -z "$cur_hy2_json" ] && [ -z "$cur_ech_keys" ]; then
        load_ech_meta
        if [ "$HY2_ECH_DISABLED" != "1" ] && ech_generate_pair "$ECH_DEFAULT_OUTER_SNI" >/dev/null 2>&1; then
            cur_ech_keys="$_ECH_GEN_KEYS"
        fi
    fi
    h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    xc_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
    xt_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    socks_port=$(jq -r '(.outbounds // [])[] | select(.tag=="socks-warp") | .settings.servers[0].port // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
    ip=$(fetch_public_ip)

    if [ -n "$cur_port" ]; then
        default_port="$cur_port"
    else
        default_port=$(hy2_pick_default_port "$h3_port" "$xc_port" "$xt_port" "$socks_port" "$cur_port")
    fi

    local hy2_port="" hy2_auth="" hy2_obfs="" brutal_up="" brutal_down="" conflict=""
    if [ -n "$cli_port" ]; then
        if [[ ! "$cli_port" =~ ^[0-9]+$ ]] || [ "$cli_port" -lt 1 ] || [ "$cli_port" -gt 65535 ]; then
            echo -e "${RED}❌ 无效 UDP 端口: ${cli_port}${PLAIN}"; return 1
        fi
        if conflict=$(hy2_check_udp_port_conflict "$cli_port" "$h3_port" "$cur_port"); then
            echo -e "${RED}❌ UDP 端口 ${cli_port} 不可用: ${conflict}${PLAIN}"; return 1
        fi
        hy2_port="$cli_port"
    elif [ "$auto_yes" -eq 1 ]; then
        if conflict=$(hy2_check_udp_port_conflict "$default_port" "$h3_port" "$cur_port"); then
            echo -e "${RED}❌ 默认 UDP 端口 ${default_port} 不可用: ${conflict}${PLAIN}"; return 1
        fi
        hy2_port="$default_port"
    else
        echo -e "${CYAN}📌 当前已有入站端口: XHTTP-TCP=${xc_port:-443}/tcp, XHTTP-H3=${h3_port:-8443}/udp${xt_port:+, Tunnel=${xt_port}/tcp}${PLAIN}"
        if [ -n "$cur_port" ]; then
            echo -e "   (当前 Hysteria2 使用 ${GREEN}${cur_port}/udp${PLAIN}，直接回车保持不变)"
        else
            echo -e "   (为避免与 443/8443 等已有端口冲突，默认使用独立 UDP 端口 ${GREEN}${default_port}/udp${PLAIN})"
        fi
        while true; do
            local input_port=""
            read_tty -p "请输入 Hysteria2 UDP 监听端口 [1-65535，默认 ${default_port}，输入 0 取消]: " input_port || return 1
            input_port=$(echo "$input_port" | tr -d ' \r\n')
            [ "$input_port" = "0" ] && { echo -e "${YELLOW}已取消操作。${PLAIN}"; return 0; }
            [ -z "$input_port" ] && input_port="$default_port"
            if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须是 1-65535 之间的整数！${PLAIN}"
                continue
            fi
            if conflict=$(hy2_check_udp_port_conflict "$input_port" "$h3_port" "$cur_port"); then
                echo -e "${RED}❌ UDP 端口 ${input_port} 已被占用: ${conflict}${PLAIN}"
                continue
            fi
            hy2_port="$input_port"
            break
        done
    fi
    if [ "$hy2_port" = "${xc_port:-443}" ] || [ "$hy2_port" = "443" ]; then
        echo -e "${YELLOW}ℹ️  提示: ${hy2_port}/tcp 已用于 XHTTP 直连，此处仅额外监听 ${hy2_port}/udp（若同时使用 Nginx/Caddy HTTP/3 请改选其他端口）。${PLAIN}"
    fi

    if [ -n "$cli_auth" ]; then
        hy2_auth="$cli_auth"
    elif [ "$auto_yes" -eq 1 ]; then
        hy2_auth="${cur_auth:-$(hy2_random_secret)}"
    else
        local def_auth_hint="回车随机生成"
        [ -n "$cur_auth" ] && def_auth_hint="回车保持现有"
        local input_auth=""
        read_tty -p "请输入 Hysteria2 认证密码 [${def_auth_hint}]: " input_auth || return 1
        input_auth=$(echo "$input_auth" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if [ -n "$input_auth" ]; then
            hy2_auth="$input_auth"
        else
            hy2_auth="${cur_auth:-$(hy2_random_secret)}"
        fi
    fi

    if [ "$no_obfs" -eq 1 ]; then
        hy2_obfs=""
    elif [ -n "$cli_obfs" ]; then
        hy2_obfs="$cli_obfs"
    elif [ "$auto_yes" -eq 1 ]; then
        hy2_obfs="$cur_obfs"
    else
        local obfs_ans="" obfs_def="y/N"
        [ -n "$cur_obfs" ] && obfs_def="Y/n"
        read_tty -p "是否启用 Salamander UDP 混淆？(抗 UDP QoS，部分精简客户端需单独支持) [${obfs_def}]: " obfs_ans || obfs_ans=""
        if { [ -n "$cur_obfs" ] && [[ "$obfs_ans" != "n" && "$obfs_ans" != "N" ]]; } || { [ -z "$cur_obfs" ] && [[ "$obfs_ans" == "y" || "$obfs_ans" == "Y" ]]; }; then
            local input_obfs="" o_hint="回车随机生成"
            [ -n "$cur_obfs" ] && o_hint="回车保持现有"
            read_tty -p "请输入 Salamander 混淆密码 [${o_hint}]: " input_obfs || return 1
            input_obfs=$(echo "$input_obfs" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [ -n "$input_obfs" ]; then
                hy2_obfs="$input_obfs"
            else
                hy2_obfs="${cur_obfs:-$(hy2_random_secret)}"
            fi
        else
            hy2_obfs=""
        fi
    fi

    local target_cc="bbr" target_bbr_prof="standard" brutal_raw=""
    if [ "$cur_cc" = "reno" ]; then
        target_cc="reno"; target_bbr_prof=""
    elif [ "$cur_cc" != "bbr" ] && [ -n "$cur_up" ] && [ -n "$cur_down" ]; then
        target_cc="brutal"; brutal_raw="${cur_up}/${cur_down}"; target_bbr_prof=""
    elif [[ "$cur_bbr_prof" =~ ^(standard|conservative|aggressive)$ ]]; then
        target_cc="bbr"; target_bbr_prof="$cur_bbr_prof"
    fi

    if [ -n "$cli_cc" ]; then
        case "$cli_cc" in
            bbr)
                target_cc="bbr"
                target_bbr_prof="${cli_bbr_prof:-standard}"
                if [[ ! "$target_bbr_prof" =~ ^(standard|conservative|aggressive)$ ]]; then
                    echo -e "${RED}❌ 无效的 BBR 档位 (${target_bbr_prof})，仅支持 standard、conservative 或 aggressive！${PLAIN}"
                    return 1
                fi
                brutal_raw=""
                ;;
            reno)
                target_cc="reno"; target_bbr_prof=""; brutal_raw=""
                ;;
            brutal)
                case "$cli_brutal" in
                    0|off|OFF|bbr|BBR|standard|STANDARD)
                        target_cc="bbr"; target_bbr_prof="standard"; brutal_raw="" ;;
                    conservative|CONSERVATIVE|aggressive|AGGRESSIVE)
                        target_cc="bbr"; target_bbr_prof="$(printf '%s' "$cli_brutal" | tr '[:upper:]' '[:lower:]')"; brutal_raw="" ;;
                    reno|RENO)
                        target_cc="reno"; target_bbr_prof=""; brutal_raw="" ;;
                    *)
                        target_cc="brutal"; target_bbr_prof=""; brutal_raw="$cli_brutal" ;;
                esac
                ;;
        esac
    elif [ "$auto_yes" -ne 1 ]; then
        local _cur_desc="BBR (${target_bbr_prof:-standard})"
        local _m1="" _m2="" _m3="" _m4="" _mb=""
        [ "$target_cc" = "reno" ] && _cur_desc="Reno"
        [ "$target_cc" = "brutal" ] && _cur_desc="Brutal ${brutal_raw} Mbps"
        if [ -n "$cur_hy2_json" ]; then
            case "${target_cc}:${target_bbr_prof}" in
                bbr:conservative) _m2=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                bbr:aggressive)   _m3=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                reno:*)           _m4=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                brutal:*)         _mb=" ${YELLOW}👈 [当前方案: ${brutal_raw} Mbps]${PLAIN}" ;;
                *)                _m1=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            esac
        fi
        echo -e "${CYAN}📌 选择 Hysteria2 服务端拥塞控制算法 / BBR 档位:${PLAIN}"
        if [ -n "$cur_hy2_json" ]; then
            echo -e "   当前方案: ${GREEN}${_cur_desc}${PLAIN}"
        fi
        echo -e "   ${GREEN}1)${PLAIN} BBR - standard     ${GREEN}[默认推荐]${PLAIN} 综合吞吐与延迟最均衡，防测速后断流（常规 VPS 首选）${_m1}"
        echo -e "   ${GREEN}2)${PLAIN} BBR - conservative ${CYAN}[保守稳健]${PLAIN} 开启超调抑制与队列排空（晚高峰 QoS 敏感 / 限速小鸡推荐）${_m2}"
        echo -e "   ${GREEN}3)${PLAIN} BBR - aggressive   ${YELLOW}[激进抢占]${PLAIN} 3.0x 爬坡与 2.5x 窗口（高随机丢包且带宽宽裕线路适用）${_m3}"
        echo -e "   ${GREEN}4)${PLAIN} Reno 传统算法      ${CYAN}[极度保守]${PLAIN} 遇丢包立即减半降速（仅零丢包专线或兼容性排障适用）${_m4}"
        echo -e "   ${GREEN}*)${PLAIN} Brutal 恒定发包    直接输入 ${YELLOW}上行/下行${PLAIN} 数字（如 ${YELLOW}30/200${PLAIN}，须 ≤ 真实瓶颈 80%）${_mb}"
        local cc_in=""
        if [ -n "$cur_hy2_json" ]; then
            read_tty -p "请输入选项 [1-4 或 上行/下行，直接回车保持 ${_cur_desc}]: " cc_in || cc_in=""
        else
            read_tty -p "请输入选项 [1-4 或 上行/下行，直接回车默认 1 (BBR-standard)]: " cc_in || cc_in=""
        fi
        cc_in=$(echo "$cc_in" | tr -d ' \t\r\n')
        case "$cc_in" in
            "") ;;
            1|0|off|OFF|bbr|BBR|standard|STANDARD)
                target_cc="bbr"; target_bbr_prof="standard"; brutal_raw="" ;;
            2|conservative|CONSERVATIVE)
                target_cc="bbr"; target_bbr_prof="conservative"; brutal_raw="" ;;
            3|aggressive|AGGRESSIVE)
                target_cc="bbr"; target_bbr_prof="aggressive"; brutal_raw="" ;;
            4|reno|RENO)
                target_cc="reno"; target_bbr_prof=""; brutal_raw="" ;;
            *)
                target_cc="brutal"; target_bbr_prof=""; brutal_raw="$cc_in" ;;
        esac
    fi

    if [ "$target_cc" = "brutal" ]; then
        if [[ "$brutal_raw" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
            local _b_up_num="${BASH_REMATCH[1]}" _b_down_num="${BASH_REMATCH[2]}"
            brutal_up="${_b_up_num} mbps"
            brutal_down="${_b_down_num} mbps"
            if [ "$_b_up_num" -gt 100 ] || [ "$_b_down_num" -gt 500 ]; then
                echo -e "${YELLOW}💡 提示: Brutal 带宽建议不超过两端真实物理瓶颈的 80%（家宽上行通常仅 30~50M），虚高易触发运营商 QoS 导致测速后断流；若遇断流可执行 'xm hy2 cc standard' 切回默认 BBR。${PLAIN}"
            fi
        else
            echo -e "${RED}❌ 拥塞控制参数无效 (${brutal_raw})，应输入 1-4、standard/conservative/aggressive/reno 或 上行/下行 数字（如 30/200）！${PLAIN}"
            return 1
        fi
    fi

    hy2_load_hop_meta
    local cur_hop_range="" target_hop_action="keep" target_hop_range=""
    [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && cur_hop_range="$HY2_HOP_RANGE"

    if [ "$no_hop" -eq 1 ]; then
        target_hop_action="off"
    elif [ -n "$cli_hop" ]; then
        local _nh=""
        if ! _nh=$(hy2_normalize_hop_range "$cli_hop") || [ -z "$_nh" ]; then
            echo -e "${RED}❌ --hop 端口跳跃范围无效 (${cli_hop})，示例: --hop ${HY2_HOP_DEFAULT_RANGE} 或 --hop off${PLAIN}"
            return 1
        fi
        if [ "$_nh" = "off" ]; then
            target_hop_action="off"
        else
            local _cmsg=""
            if ! _cmsg=$(hy2_validate_hop_conflicts "$_nh" "$h3_port" "$hy2_port"); then
                echo -e "${RED}❌ --hop 端口跳跃范围冲突: ${_cmsg}${PLAIN}"
                return 1
            fi
            target_hop_action="set"
            target_hop_range="$_nh"
        fi
    elif [ "$auto_yes" -ne 1 ]; then
        while true; do
            local hop_in="" _nh="" _cmsg=""
            if [ -n "$cur_hop_range" ]; then
                read_tty -p "UDP 端口跳跃范围 (防运营商单流 QoS) [回车保持现有 ${cur_hop_range}，输入 0 关闭]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="set"
                    target_hop_range="$cur_hop_range"
                    break
                fi
            elif [ "$HY2_HOP_DISABLED" = "1" ]; then
                read_tty -p "UDP 端口跳跃当前已关闭 [直接回车保持关闭，输入 y 开启默认 ${HY2_HOP_DEFAULT_RANGE} 或填范围]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="off"
                    break
                fi
            else
                read_tty -p "是否开启 UDP 端口跳跃？(自动配 PREROUTING 转发并下发 &mport=) [直接回车默认开启 ${HY2_HOP_DEFAULT_RANGE}，输入 0 关闭或填其他范围]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="set"
                    target_hop_range="$HY2_HOP_DEFAULT_RANGE"
                    break
                fi
            fi
            if ! _nh=$(hy2_normalize_hop_range "$hop_in") || [ -z "$_nh" ]; then
                echo -e "${RED}❌ 格式无效！请输入 1024-65535 之间的端口段（如 ${HY2_HOP_DEFAULT_RANGE}）、y（默认段）或 0（关闭）。${PLAIN}"
                continue
            fi
            if [ "$_nh" = "off" ]; then
                target_hop_action="off"
                break
            fi
            if ! _cmsg=$(hy2_validate_hop_conflicts "$_nh" "$h3_port" "$hy2_port"); then
                echo -e "${RED}❌ 端口跳跃范围冲突: ${_cmsg}${PLAIN}"
                continue
            fi
            target_hop_action="set"
            target_hop_range="$_nh"
            break
        done
    elif [ -n "$cur_hop_range" ]; then
        target_hop_action="set"
        target_hop_range="$cur_hop_range"
    elif [ "$HY2_HOP_DISABLED" != "1" ]; then
        target_hop_action="set"
        target_hop_range="$HY2_HOP_DEFAULT_RANGE"
    fi

    HY2_CERT_FILE=""
    HY2_KEY_FILE=""
    hy2_ensure_cert "$auto_yes" "$ip" || return 1

    local finalmask_json="{}"
    if [ -n "$hy2_obfs" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
    fi
    if [ "$target_cc" = "reno" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" '$fm + {quicParams:{congestion:"reno"}}')
    elif [ "$target_cc" = "brutal" ] && [ -n "$brutal_up" ] && [ -n "$brutal_down" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg up "$brutal_up" --arg down "$brutal_down" '$fm + {quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}')
    else
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg prof "${target_bbr_prof:-standard}" '$fm + {quicParams:{congestion:"bbr",bbrProfile:$prof}}')
    fi

    local hy2_inbound_json
    local hy2_listen_addr
    hy2_listen_addr=$(xm_get_xray_listen_addr)
    hy2_inbound_json=$(jq -cn \
        --arg listen_addr "$hy2_listen_addr" \
        --argjson port "$hy2_port" \
        --arg auth "$hy2_auth" \
        --arg cert "$HY2_CERT_FILE" \
        --arg key "$HY2_KEY_FILE" \
        --arg ech_keys "$cur_ech_keys" \
        --argjson fm "$finalmask_json" '
        {
            "tag": "hysteria2-in",
            "listen": $listen_addr,
            "port": $port,
            "protocol": "hysteria",
            "settings": {
                "version": 2,
                "clients": [{"auth": $auth}]
            },
            "streamSettings": (
                {
                    "network": "hysteria",
                    "security": "tls",
                    "tlsSettings": (
                        {
                            "alpn": ["h3"],
                            "certificates": [{"certificateFile": $cert, "keyFile": $key}]
                        } + (if ($ech_keys | length) > 0 then {"echServerKeys": $ech_keys} else {} end)
                    ),
                    "hysteriaSettings": {
                        "version": 2,
                        "udpIdleTimeout": 60
                    }
                } + (if ($fm | length) > 0 then {"finalmask": $fm} else {} end)
            ),
            "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "metadataOnly": false
            }
        }
    ')

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson hy2 "$hy2_inbound_json" '
        .inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")) + [$hy2])
    ' "$CONFIG" > "$tmp_cfg"

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        if echo "$err_out" | grep -qiE 'unknown protocol|hysteria'; then
            echo -e "${YELLOW}⚠️ 当前 Xray 内核校验 Hysteria2 失败，可能版本过旧（原生 Hysteria2 需要新版 Xray-core）：${PLAIN}"
            echo "$err_out"
            if [ "$auto_yes" -ne 1 ]; then
                local up_ans=""
                read_tty -p "是否立即升级 Xray 官方最新内核后重试？[Y/n]: " up_ans || up_ans="n"
                if [[ -z "$up_ans" || "$up_ans" == "y" || "$up_ans" == "Y" ]]; then
                    if upgrade_core && XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                        :
                    else
                        rm -rf "$tmp_dir"
                        echo -e "${RED}❌ 升级后配置校验仍失败，已保留原配置！${PLAIN}"
                        return 1
                    fi
                else
                    rm -rf "$tmp_dir"
                    return 1
                fi
            else
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 请先运行 xm update-core 升级 Xray 内核后重试！${PLAIN}"
                return 1
            fi
        else
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ Xray 配置校验失败，已回滚未做更改：${PLAIN}"
            echo "$err_out"
            return 1
        fi
    fi

    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"

    open_firewall_port_xm udp "$hy2_port"
    if [ "$target_hop_action" = "off" ]; then
        hy2_hop_disable
    elif [ "$target_hop_action" = "set" ] && [ -n "$target_hop_range" ]; then
        hy2_hop_setup "$target_hop_range" "$hy2_port" "$h3_port" || true
    fi
    restart_xray_only
    echo -e "${GREEN}✅ Hysteria2 节点配置已生效（自动共享当前 WARP AI / xm route 分流规则）！${PLAIN}"
    hy2_show_status
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp 及跳跃段 ${HY2_HOP_RANGE}/udp${PLAIN}"
    else
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp${PLAIN}"
    fi
}

hy2_disable() {
    local flag="${1:-}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法移除 Hysteria2 入站！${PLAIN}"
        return 1
    fi
    if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前未开启 Hysteria2 节点，无需关闭。${PLAIN}"
        return 0
    fi
    if [ "$flag" != "--yes" ] && [ "$flag" != "-y" ]; then
        local confirm=""
        read_tty -p "⚠️ 确认关闭并移除 Hysteria2 节点吗？[y/N]: " confirm || return 0
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            echo -e "${YELLOW}已取消操作。${PLAIN}"
            return 0
        fi
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq '.inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")))' "$CONFIG" > "$tmp_cfg"
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 移除 Hysteria2 后配置校验失败，已保留原配置！${PLAIN}"
        return 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    hy2_hop_teardown
    rm -f /etc/xray/cert/hy2_self.crt /etc/xray/cert/hy2_self.key
    restart_xray_only
    echo -e "${GREEN}✅ 已关闭并移除 Hysteria2 节点及端口跳跃规则（原有 XHTTP 与分流规则不受影响）！${PLAIN}"
}

hy2_set_cc() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法修改 Hysteria2 拥塞控制！${PLAIN}"
        return 1
    fi
    if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启节点。${PLAIN}"
        return 1
    fi

    hy2_get_current_cc_info || true
    local prev_badge="${_HY2_CUR_BADGE}" prev_key="${_HY2_CUR_KEY}" prev_detail="${_HY2_CUR_DETAIL}"

    local arg1="${1:-}" arg2="${2:-}"
    if [ -z "$arg1" ]; then
        local m1="" m2="" m3="" m4="" m5=""
        case "$prev_key" in
            standard)     m1=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            conservative) m2=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            aggressive)   m3=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            brutal)       m4=" ${YELLOW}👈 [当前方案: ${prev_badge}]${PLAIN}" ;;
            reno)         m5=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
        esac
        echo ""
        echo -e "${CYAN}选择 Hysteria2 服务端拥塞控制算法 / BBR 档位:${PLAIN}"
        echo -e "  当前方案: ${GREEN}${prev_detail}${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} BBR - standard     ${GREEN}[默认推荐]${PLAIN} 综合性能最均衡，高吞吐且不触发测速断流（常规 VPS 首选）${m1}"
        echo -e "  ${GREEN}2.${PLAIN} BBR - conservative ${CYAN}[保守稳健]${PLAIN} 超调检测+队列排空，突发最小（晚高峰敏感线路 / 限速小鸡推荐）${m2}"
        echo -e "  ${GREEN}3.${PLAIN} BBR - aggressive   ${YELLOW}[激进抢占]${PLAIN} 3.0x 爬坡与 2.5x 窗口，抗随机丢包强（大带宽宽裕线路适用）${m3}"
        echo -e "  ${GREEN}4.${PLAIN} Brutal 恒定发包    ${YELLOW}[指定带宽]${PLAIN} 按固定 Mbps 发送，无视丢包（须填物理瓶颈 80%，虚高易断流）${m4}"
        echo -e "  ${GREEN}5.${PLAIN} Reno 传统算法      ${CYAN}[极度保守]${PLAIN} 遇丢包立即窗口减半（仅零丢包专线或兼容性排障适用）${m5}"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local sel=""
        if [ "$prev_key" = "default" ]; then
            read_tty -p "请选择 [1-5，当前为默认协商，直接回车锁定 1 (BBR-standard)，输入 0 取消]: " sel || return 0
        else
            read_tty -p "请选择 [1-5，直接回车保持当前 (${prev_badge})，输入 0 取消]: " sel || return 0
        fi
        sel=$(echo "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            0) return 0 ;;
            "")
                if [ "$prev_key" = "default" ]; then
                    arg1="standard"
                else
                    echo -e "${CYAN}ℹ️ 已保持当前拥塞控制方案: ${prev_detail}${PLAIN}"
                    return 0
                fi
                ;;
            1) arg1="standard" ;;
            2) arg1="conservative" ;;
            3) arg1="aggressive" ;;
            4)
                read_tty -p "请输入 Brutal 上行/下行带宽 Mbps（如 30/200）: " arg2 || return 0
                arg2=$(echo "$arg2" | tr -d ' \t\r\n')
                arg1="brutal"
                ;;
            5) arg1="reno" ;;
            *) arg1="$sel" ;;
        esac
    fi

    local qp_json="" desc=""
    case "$(printf '%s' "$arg1" | tr '[:upper:]' '[:lower:]')" in
        bbr)
            local prof="standard"
            if [ -n "$arg2" ]; then
                prof="$(printf '%s' "$arg2" | tr '[:upper:]' '[:lower:]')"
            fi
            if [[ ! "$prof" =~ ^(standard|conservative|aggressive)$ ]]; then
                echo -e "${RED}❌ 无效的 BBR 档位 (${arg2})，仅支持 standard、conservative 或 aggressive！${PLAIN}"
                return 1
            fi
            qp_json=$(jq -cn --arg p "$prof" '{congestion:"bbr",bbrProfile:$p}')
            desc="BBR (${prof})"
            ;;
        standard|conservative|aggressive)
            local prof="$(printf '%s' "$arg1" | tr '[:upper:]' '[:lower:]')"
            qp_json=$(jq -cn --arg p "$prof" '{congestion:"bbr",bbrProfile:$p}')
            desc="BBR (${prof})"
            ;;
        reno)
            qp_json='{"congestion":"reno"}'
            desc="Reno 传统拥塞控制"
            ;;
        brutal)
            if [[ ! "$arg2" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
                echo -e "${RED}❌ Brutal 带宽格式无效 (${arg2:-未提供})，用法: xm hy2 cc brutal <上行/下行>（如 30/200）！${PLAIN}"
                return 1
            fi
            local _u="${BASH_REMATCH[1]}" _d="${BASH_REMATCH[2]}"
            qp_json=$(jq -cn --arg up "${_u} mbps" --arg down "${_d} mbps" '{congestion:"brutal",brutalUp:$up,brutalDown:$down}')
            desc="Brutal (上行 ${_u} Mbps / 下行 ${_d} Mbps)"
            if [ "$_u" -gt 100 ] || [ "$_d" -gt 500 ]; then
                echo -e "${YELLOW}💡 提示: Brutal 带宽建议不超过真实物理瓶颈的 80%，虚高易触发运营商 QoS 断流。${PLAIN}"
            fi
            ;;
        *)
            if [[ "$arg1" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
                local _u="${BASH_REMATCH[1]}" _d="${BASH_REMATCH[2]}"
                qp_json=$(jq -cn --arg up "${_u} mbps" --arg down "${_d} mbps" '{congestion:"brutal",brutalUp:$up,brutalDown:$down}')
                desc="Brutal (上行 ${_u} Mbps / 下行 ${_d} Mbps)"
            else
                echo -e "${RED}❌ 未知拥塞控制参数: ${arg1}（支持 standard | conservative | aggressive | reno | brutal <上行/下行>）${PLAIN}"
                return 1
            fi
            ;;
    esac

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson qp "$qp_json" '
        .inbounds |= map(
            if .tag == "hysteria2-in" then
                .streamSettings.finalmask = ((.streamSettings.finalmask // {}) + {quicParams: $qp})
            else . end
        )
    ' "$CONFIG" > "$tmp_cfg"

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已保留原配置：${PLAIN}"
        echo "$err_out"
        return 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    restart_xray_only
    echo -e "${GREEN}✅ Hysteria2 服务端拥塞控制已切换: ${prev_badge} -> ${desc}${PLAIN}"
    hy2_show_status
}

hy2_manage_hop() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1 || ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启节点。${PLAIN}"
        return 1
    fi
    local hy2_port h3_port arg="${1:-}"
    hy2_port=$(get_inbound_field "hysteria2-in" "port")
    h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    [ -n "$hy2_port" ] || { echo -e "${RED}❌ 无法读取当前 Hysteria2 监听端口！${PLAIN}"; return 1; }

    hy2_load_hop_meta
    if [ "$arg" = "status" ] || [ "$arg" = "show" ] || [ "$arg" = "info" ]; then
        hy2_show_status
        return 0
    fi

    if [ -z "$arg" ]; then
        echo ""
        echo -e "${CYAN}Hysteria2 UDP 端口跳跃管理 (服务端 PREROUTING REDIRECT + 订阅自动附带 &mport=):${PLAIN}"
        if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
            echo -e "  当前状态: ${GREEN}已开启${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp${PLAIN})"
        else
            echo -e "  当前状态: ${YELLOW}未开启${PLAIN} (仅固定监听 ${CYAN}${hy2_port}/udp${PLAIN})"
        fi
        echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改跳跃端口段 (默认推荐 ${GREEN}${HY2_HOP_DEFAULT_RANGE}${PLAIN}，防运营商五元组/单端口限流断流)"
        echo -e "  ${GREEN}2.${PLAIN} 关闭端口跳跃并清理转发规则"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local sel=""
        read_tty -p "请选择 [1-2，直接回车默认 1，输入 0 取消]: " sel || return 0
        sel=$(echo "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            0) return 0 ;;
            ""|1)
                local def_rg="${HY2_HOP_RANGE:-$HY2_HOP_DEFAULT_RANGE}" in_rg=""
                read_tty -p "请输入 UDP 跳跃端口范围 [默认 ${def_rg}，支持多段如 20000-20499,20600-20999]: " in_rg || return 0
                in_rg=$(echo "$in_rg" | tr -d ' \t\r\n')
                arg="${in_rg:-$def_rg}"
                ;;
            2) arg="off" ;;
            *) arg="$sel" ;;
        esac
    fi

    local norm=""
    if ! norm=$(hy2_normalize_hop_range "$arg") || [ -z "$norm" ]; then
        echo -e "${RED}❌ 无效的端口跳跃参数: ${arg}（用法: xm hy2 hop [on | off | 20000-20999]）${PLAIN}"
        return 1
    fi

    if [ "$norm" = "off" ]; then
        hy2_hop_disable
        echo -e "${GREEN}✅ 已关闭 Hysteria2 UDP 端口跳跃并清理全部转发规则（请重新导入订阅链接更新客户端）。${PLAIN}"
        hy2_show_status
        return 0
    fi

    if hy2_hop_setup "$norm" "$hy2_port" "$h3_port"; then
        echo -e "${GREEN}✅ 已开启 Hysteria2 UDP 端口跳跃: ${norm}/udp -> ${hy2_port}/udp（Systemd 开机持久化已写入）！${PLAIN}"
        hy2_show_status
        echo -e "${YELLOW}💡 重要提醒: ① 请在云服务商安全组放行 UDP 端口段 ${norm}；② 客户端刷新一次订阅 (xm sub / xm info) 即可自动获取 &mport=${norm}（建议客户端跳跃间隔保持 20~30 秒）。${PLAIN}"
        return 0
    fi
    return 1
}

manage_hy2() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        status|info|show)
            hy2_show_status
            ;;
        enable|on|update|add)
            hy2_enable "$@"
            ;;
        cc|congestion|bbr|profile)
            if [ "$sub" = "bbr" ] && [ $# -gt 0 ]; then
                hy2_set_cc "bbr" "$1"
            else
                hy2_set_cc "$@"
            fi
            ;;
        hop|mport|porthop)
            hy2_manage_hop "$@"
            ;;
        disable|off|remove|del)
            hy2_disable "$@"
            ;;
        "")
            while true; do
                echo ""
                hy2_show_status || true
                echo ""
                hy2_load_hop_meta
                local _hop_badge="${YELLOW}[当前: 关]${PLAIN}" _cc_badge="${YELLOW}[当前: 未开启]${PLAIN}"
                [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && _hop_badge="${GREEN}[当前: ${HY2_HOP_RANGE}]${PLAIN}"
                if hy2_get_current_cc_info; then
                    _cc_badge="${GREEN}[当前: ${_HY2_CUR_BADGE}]${PLAIN}"
                fi
                echo -e "${CYAN}Hysteria2 协议节点管理:${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改 Hysteria2 完整节点配置 (端口 / 密码 / Salamander / 拥塞控制 / 端口跳跃)"
                echo -e "  ${GREEN}2.${PLAIN} 关闭并移除 Hysteria2 节点"
                if ech_is_hy2_enabled; then
                    echo -e "  ${GREEN}3.${PLAIN} 关闭 Hysteria2 独立 TLS ECH 加密 SNI ${GREEN}[当前: 开]${PLAIN}"
                else
                    echo -e "  ${GREEN}3.${PLAIN} 开启 Hysteria2 独立 TLS ECH 加密 SNI ${YELLOW}[当前: 关]${PLAIN}"
                fi
                echo -e "  ${GREEN}4.${PLAIN} 切换拥塞控制算法与 BBR 档位 (standard / conservative / aggressive / Brutal / Reno) ${_cc_badge}"
                echo -e "  ${GREEN}5.${PLAIN} 管理 UDP 端口跳跃 (自动 PREROUTING 转发 + 订阅下发 &mport=) ${_hop_badge}"
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local c=""
                read_tty -p "请选择 [0-5]: " c || return 0
                c=$(echo "$c" | tr -d ' \t\r\n')
                case "$c" in
                    1) hy2_enable || true ;;
                    2) hy2_disable || true ;;
                    3)
                        if ech_is_hy2_enabled; then
                            ech_apply_inbound_keys hy2 off || true
                        else
                            ech_apply_inbound_keys hy2 on || true
                        fi
                        ;;
                    4) hy2_set_cc || true ;;
                    5) hy2_manage_hop || true ;;
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            echo "用法:"
            echo "  xm hy2                                   打开 Hysteria2 交互管理菜单"
            echo "  xm hy2 status                            查看 Hysteria2 状态与分享链接"
            echo "  xm hy2 cc [standard|conservative|aggressive|reno|brutal UP/DOWN]"
            echo "                                           快捷切换服务端拥塞控制算法或 BBR 档位"
            echo "  xm hy2 hop [on|off|20000-20999]          开启/修改/关闭 UDP 端口跳跃转发并自动更新订阅 &mport="
            echo "  xm hy2 enable [选项]                     开启/更新 Hysteria2 (--bbr [档位] | --hop 20000-20999 | --no-hop --port P --auth PW --obfs OPW --yes)"
            echo "  xm hy2 disable [--yes]                   关闭并移除 Hysteria2 节点及端口跳跃规则"
            return 1
            ;;
    esac
}

# ==============================================================================
# TLS ECH (Encrypted Client Hello) 独立开关与管理模块
#   1) direct : 直连 XHTTP 节点服务端 (xhttp-cdn-443-in + xhttp-h3-in) echServerKeys
#   2) hy2    : Hysteria2 节点服务端 (hysteria2-in) 独立 echServerKeys
#   3) cdn    : 优选节点客户端 ECH 订阅参数 (/etc/xray/ech.conf，不改动服务端)
# ==============================================================================

ech_uri_encode() {
    local raw="${1:-}"
    if command -v jq >/dev/null 2>&1; then
        jq -rn --arg v "$raw" '$v|@uri'
    else
        echo "$raw"
    fi
}

ech_extract_public_name() {
    local cfg_b64="${1:-}"
    [ -n "$cfg_b64" ] || return 1
    printf '%s' "$cfg_b64" | base64 -d 2>/dev/null | od -An -vtu1 2>/dev/null | awk '
        {
            for (i = 1; i <= NF; i++) {
                b[++n] = $i + 0
            }
        }
        END {
            if (n < 12) exit 1
            idx = 10
            if (idx + 1 > n) exit 1
            pk_len = b[idx] * 256 + b[idx + 1]
            idx += 2 + pk_len
            if (idx + 1 > n) exit 1
            cs_len = b[idx] * 256 + b[idx + 1]
            idx += 2 + cs_len
            idx += 1
            if (idx > n) exit 1
            pn_len = b[idx]
            idx += 1
            if (pn_len <= 0 || idx + pn_len - 1 > n) exit 1
            out = ""
            for (k = 0; k < pn_len; k++) {
                c = b[idx + k]
                if (c < 32 || c > 126) exit 1
                out = out sprintf("%c", c)
            }
            print out
        }
    '
}

ech_get_inbound_keys() {
    local tag="$1"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.echServerKeys // empty' "$CONFIG" 2>/dev/null | head -n1 || true
}

ech_derive_config_list() {
    local server_keys="$1"
    [ -n "$server_keys" ] && [ -x "$XRAY_BIN" ] || return 1
    local raw cfg
    raw=$("$XRAY_BIN" tls ech -i "$server_keys" 2>/dev/null || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    [ -n "$cfg" ] || return 1
    echo "$cfg"
}

ech_validate_outer_sni() {
    local sni="$1"
    sni=$(echo "$sni" | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
    if [[ ! "$sni" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        return 1
    fi
    echo "$sni"
}

ech_generate_pair() {
    local req_sni="${1:-$ECH_DEFAULT_OUTER_SNI}"
    local outer_sni
    if ! outer_sni=$(ech_validate_outer_sni "$req_sni"); then
        echo -e "${RED}❌ 外层公开 SNI 域名格式无效 (${req_sni})，请提供合法域名（如 cloudflare-ech.com）！${PLAIN}"
        return 1
    fi
    [ -x "$XRAY_BIN" ] || { echo -e "${RED}❌ 未找到 Xray 内核 ($XRAY_BIN)！${PLAIN}"; return 1; }
    local raw cfg keys
    raw=$("$XRAY_BIN" tls ech --serverName "$outer_sni" 2>&1 || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    keys=$(printf '%s\n' "$raw" | awk '/^ECH server keys:/{f=2;next} f==2 && NF{print; exit}' | tr -d ' \r\n')
    if [ -z "$cfg" ] || [ -z "$keys" ]; then
        echo -e "${RED}❌ 生成 ECH 密钥失败（当前 Xray 版本可能不支持 'xray tls ech'，可执行 xm update-core 升级内核）！${PLAIN}"
        [ -n "$raw" ] && echo "$raw"
        return 1
    fi
    _ECH_GEN_SNI="$outer_sni"
    _ECH_GEN_CFG="$cfg"
    _ECH_GEN_KEYS="$keys"
    return 0
}

ech_is_direct_enabled() {
    [ -n "$(ech_get_inbound_keys "xhttp-cdn-443-in")" ] || [ -n "$(ech_get_inbound_keys "xhttp-h3-in")" ]
}

ech_is_hy2_enabled() {
    [ -n "$(ech_get_inbound_keys "hysteria2-in")" ]
}

ech_apply_inbound_keys() {
    local mode="$1" action="$2" outer_sni="${3:-$ECH_DEFAULT_OUTER_SNI}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 当前系统缺少 jq，无法更新 ECH 配置！${PLAIN}"; return 1; }
    load_tunnel_meta

    local tags_json="" mode_label=""
    case "$mode" in
        direct)
            if [ "$TUNNEL_MODE" = "1" ]; then
                echo -e "${YELLOW}ℹ️  当前处于容器/CF 隧道穿透模式（无公网直连 TLS 入站），请使用优选节点 ECH 开关 (xm ech cdn on)。${PLAIN}"
                return 1
            fi
            if ! jq -e '(.inbounds // []) | any(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-h3-in")' "$CONFIG" >/dev/null 2>&1; then
                echo -e "${RED}❌ 未检测到直连 XHTTP 入站 (xhttp-cdn-443-in / xhttp-h3-in)！${PLAIN}"
                return 1
            fi
            tags_json='["xhttp-cdn-443-in", "xhttp-h3-in"]'
            mode_label="直连 XHTTP (TCP + H3)"
            ;;
        hy2)
            if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                echo -e "${YELLOW}⚠️ 当前尚未开启 Hysteria2 节点，请先执行 ${CYAN}xm hy2 enable${YELLOW} 开启节点后再开启 ECH！${PLAIN}"
                return 1
            fi
            tags_json='["hysteria2-in"]'
            mode_label="Hysteria2 独立节点"
            if [ "$action" = "on" ]; then
                local hy2_obfs
                hy2_obfs=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | (.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
                [ -n "$hy2_obfs" ] && echo -e "${CYAN}ℹ️  提示: 当前 Hysteria2 已开启 Salamander UDP 混淆（全局报文加密），ECH 仍会正常挂载到内层 TLS 握手。${PLAIN}"
            fi
            ;;
        *)
            echo -e "${RED}❌ 未知目标类型: ${mode}${PLAIN}"
            return 1
            ;;
    esac

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"

    if [ "$action" = "on" ]; then
        ech_generate_pair "$outer_sni" || { rm -rf "$tmp_dir"; return 1; }
        jq --argjson tags "$tags_json" --arg k "$_ECH_GEN_KEYS" '
            .inbounds |= map(
                if (.tag as $t | $tags | index($t)) and ((.streamSettings.security // "") == "tls") then
                    .streamSettings.tlsSettings.echServerKeys = $k
                else
                    .
                end
            )
        ' "$CONFIG" > "$tmp_cfg"
    else
        jq --argjson tags "$tags_json" '
            .inbounds |= map(
                if (.tag as $t | $tags | index($t)) and (.streamSettings.tlsSettings? != null) then
                    .streamSettings.tlsSettings |= del(.echServerKeys)
                else
                    .
                end
            )
        ' "$CONFIG" > "$tmp_cfg"
    fi

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        rm -rf "$tmp_dir"
        if echo "$err_out" | grep -qiE 'ech|unknown field'; then
            echo -e "${YELLOW}⚠️ 当前 Xray 内核校验 ECH 配置失败（需 Xray 新版内核），请先执行 xm update-core 升级内核：${PLAIN}"
        else
            echo -e "${RED}❌ Xray 配置校验失败，已保留原配置：${PLAIN}"
        fi
        echo "$err_out"
        return 1
    fi

    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    load_ech_meta
    if [ "$mode" = "direct" ]; then
        [ "$action" = "on" ] && DIRECT_ECH_DISABLED="0" || DIRECT_ECH_DISABLED="1"
    elif [ "$mode" = "hy2" ]; then
        [ "$action" = "on" ] && HY2_ECH_DISABLED="0" || HY2_ECH_DISABLED="1"
    fi
    save_ech_meta
    restart_xray_only

    if [ "$action" = "on" ]; then
        echo -e "${GREEN}✅ 已开启 ${mode_label} TLS ECH（外层公开 SNI: ${_ECH_GEN_SNI}，非 ECH 连接仍向下兼容）！${PLAIN}"
        echo -e "  客户端 ECHConfigList: ${CYAN}${_ECH_GEN_CFG}${PLAIN}"
    else
        echo -e "${GREEN}✅ 已关闭 ${mode_label} TLS ECH（节点已恢复普通 TLS 握手）！${PLAIN}"
    fi
}

ech_validate_client_cfg() {
    local val="$1"
    val=$(echo "$val" | tr -d ' \t\r\n"'\''')
    [ -n "$val" ] || return 1
    if [[ "$val" =~ ^[^[:space:]\"\'#]+$ ]]; then
        if [[ "$val" == *"://"* ]]; then
            local url_part="${val#*+}"
            if [[ "$url_part" =~ ^(https|http|udp|h2c):// ]]; then
                echo "$val"
                return 0
            fi
            return 1
        elif printf '%s' "$val" | base64 -d >/dev/null 2>&1; then
            echo "$val"
            return 0
        fi
    fi
    return 1
}

ech_set_cdn() {
    local action="${1:-}" custom="${2:-}"
    load_ech_meta

    case "$action" in
        on|enable)
            if [ -n "$custom" ]; then
                local norm_cfg
                if ! norm_cfg=$(ech_validate_client_cfg "$custom"); then
                    echo -e "${RED}❌ 无效的优选节点 ECH 参数 (${custom})，示例: cloudflare-ech.com+https://dns.alidns.com/dns-query${PLAIN}"
                    return 1
                fi
                CF_ECH_CONFIG="$norm_cfg"
            fi
            CF_ECH_ENABLED="1"
            save_ech_meta
            echo -e "${GREEN}✅ 已开启优选节点客户端 ECH 订阅参数（不改动服务端 config.json）：${PLAIN}"
            echo -e "  当前参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            echo -e "  提示    : 执行 ${CYAN}xm info${PLAIN} 获取带 &ech= 参数的最新优选节点链接。"
            ;;
        off|disable)
            CF_ECH_ENABLED="0"
            save_ech_meta
            echo -e "${GREEN}✅ 已关闭优选节点客户端 ECH 订阅参数（xm info 将不再附带 &ech=）。${PLAIN}"
            ;;
        set|""|config)
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            echo -e "当前优选客户端 ECH 参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            echo -e "请选择优选节点的 ECH DoH 查询配置："
            echo -e "  ${GREEN}1.${PLAIN} cloudflare-ech.com+https://dns.alidns.com/dns-query ${CYAN}[阿里 DoH，国内推荐]${PLAIN}"
            echo -e "  ${GREEN}2.${PLAIN} cloudflare-ech.com+https://223.5.5.5/dns-query     ${CYAN}[阿里 IP DoH，免本地 DNS]${PLAIN}"
            echo -e "  ${GREEN}3.${PLAIN} cloudflare-ech.com+https://doh.pub/dns-query       ${CYAN}[腾讯 DNSPod DoH]${PLAIN}"
            echo -e "  ${GREEN}4.${PLAIN} cloudflare-ech.com+https://1.1.1.1/dns-query       ${CYAN}[Cloudflare 官方，海外适用]${PLAIN}"
            echo -e "  ${GREEN}5.${PLAIN} 手动输入自定义 ECH 配置（如其他 DoH 或固定 Base64）"
            echo -e "  ${GREEN}0.${PLAIN} 取消"
            local c="" chosen=""
            read_tty -p "请选择 [0-5，默认 1]: " c || return 0
            c=$(echo "$c" | tr -d ' \t\r\n')
            [ -z "$c" ] && c="1"
            case "$c" in
                1) chosen="cloudflare-ech.com+https://dns.alidns.com/dns-query" ;;
                2) chosen="cloudflare-ech.com+https://223.5.5.5/dns-query" ;;
                3) chosen="cloudflare-ech.com+https://doh.pub/dns-query" ;;
                4) chosen="cloudflare-ech.com+https://1.1.1.1/dns-query" ;;
                5)
                    local raw_in=""
                    read_tty -p "请输入完整 echConfigList 参数: " raw_in || return 0
                    if ! chosen=$(ech_validate_client_cfg "$raw_in"); then
                        echo -e "${RED}❌ 参数格式无效！${PLAIN}"
                        return 1
                    fi
                    ;;
                0) return 0 ;;
                *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
            esac
            CF_ECH_CONFIG="$chosen"
            CF_ECH_ENABLED="1"
            save_ech_meta
            echo -e "${GREEN}✅ 已保存并开启优选节点 ECH 参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            ;;
        *)
            echo "用法: xm ech cdn <on|off|set> [自定义echConfigList]"
            return 1
            ;;
    esac
}

ech_show_status() {
    load_tunnel_meta
    load_ech_meta

    local tcp_k h3_k hy2_k has_hy2=0
    local tcp_c="" h3_c="" hy2_c="" tcp_outer="" h3_outer="" hy2_outer=""
    tcp_k=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        has_hy2=1
    fi

    [ -n "$tcp_k" ] && tcp_c=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
    if [ -n "$h3_k" ]; then
        if [ "$h3_k" = "$tcp_k" ] && [ -n "$tcp_c" ]; then
            h3_c="$tcp_c"
        else
            h3_c=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
        fi
    fi
    [ -n "$hy2_k" ] && hy2_c=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)

    [ -n "$tcp_c" ] && tcp_outer=$(ech_extract_public_name "$tcp_c" 2>/dev/null || true)
    [ -n "$h3_c" ] && h3_outer=$(ech_extract_public_name "$h3_c" 2>/dev/null || true)
    [ -n "$hy2_c" ] && hy2_outer=$(ech_extract_public_name "$hy2_c" 2>/dev/null || true)

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}         TLS ECH (加密 SNI) 三开关状态面板        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"

    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "  1. 直连 XHTTP (TCP/H3) : ${CYAN}不适用 (当前为 CF 隧道穿透模式)${PLAIN}"
    elif [ -n "$tcp_c" ] && [ -n "$h3_c" ]; then
        if [ "$tcp_k" = "$h3_k" ]; then
            echo -e "  1. 直连 XHTTP (TCP+H3) : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${tcp_outer:-未知}${PLAIN})"
            echo -e "     ECHConfigList       : ${CYAN}${tcp_c}${PLAIN}"
        else
            echo -e "  1. 直连 XHTTP (TCP+H3) : ${GREEN}已开启 (TCP 与 H3 使用独立密钥)${PLAIN}"
            echo -e "     TCP 外层 / Config   : ${CYAN}${tcp_outer:-未知}${PLAIN} | ${tcp_c}"
            echo -e "     H3  外层 / Config   : ${CYAN}${h3_outer:-未知}${PLAIN} | ${h3_c}"
        fi
    elif [ -n "$tcp_c" ] || [ -n "$h3_c" ]; then
        local part_c="${tcp_c:-$h3_c}" part_o="${tcp_outer:-$h3_outer}"
        echo -e "  1. 直连 XHTTP (部分)   : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${part_o:-未知}${PLAIN})"
        echo -e "     ECHConfigList       : ${CYAN}${part_c}${PLAIN}"
    else
        echo -e "  1. 直连 XHTTP (TCP+H3) : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech direct on${PLAIN})"
    fi

    if [ "$has_hy2" -eq 0 ]; then
        echo -e "  2. Hysteria2 独立开关  : ${CYAN}未开启 Hy2 节点${PLAIN} (先执行 ${CYAN}xm hy2 enable${PLAIN})"
    elif [ -n "$hy2_c" ]; then
        echo -e "  2. Hysteria2 独立开关  : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${hy2_outer:-未知}${PLAIN})"
        echo -e "     Hy2 ECHConfigList   : ${CYAN}${hy2_c}${PLAIN}"
    else
        echo -e "  2. Hysteria2 独立开关  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech hy2 on${PLAIN})"
    fi

    if [ "$CF_ECH_ENABLED" = "1" ]; then
        echo -e "  3. 优选节点客户端订阅  : ${GREEN}已开启${PLAIN} (不改服务端，仅 xm info 自动附带 &ech=)"
        echo -e "     订阅参数            : ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
    else
        echo -e "  3. 优选节点客户端订阅  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech cdn on${PLAIN})"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

ech_pick_free_local_port() {
    local used=" ${1:-} " p listen=""
    if command -v ss >/dev/null 2>&1; then
        listen=$(ss -tln 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        listen=$(netstat -tln 2>/dev/null || true)
    fi
    for p in $(seq 43101 43250); do
        [[ "$used" == *" ${p} "* ]] && continue
        if ! printf '%s\n' "$listen" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            return 0
        fi
    done
    echo "43199"
}

ech_build_doh_https_query_b64() {
    local domain="$1"
    {
        printf '%b' '\x00\x00\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00'
        local IFS='.' lbl
        for lbl in $domain; do
            printf "\\$(printf '%03o' "${#lbl}")"
            printf '%s' "$lbl"
        done
        printf '%b' '\x00\x00\x41\x00\x01'
    } | base64 | tr -d '=\r\n' | tr '+/' '-_'
}

ech_test() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    load_tunnel_meta
    load_ech_meta

    local tcp_k h3_k hy2_k any_enabled=0 overall_rc=0
    tcp_k=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")

    if [ -n "$tcp_k" ] || [ -n "$h3_k" ] || [ -n "$hy2_k" ] || [ "$CF_ECH_ENABLED" = "1" ]; then
        any_enabled=1
    fi
    if [ "$any_enabled" -eq 0 ]; then
        echo -e "${YELLOW}ℹ️ 当前 3 个 ECH 开关均未开启，无需测试。请先开启 direct / hy2 / cdn 中任意一项。${PLAIN}"
        return 0
    fi

    if [ -n "$tcp_k" ] || [ -n "$h3_k" ] || [ -n "$hy2_k" ]; then
        echo -e "${CYAN}>>> 正在启动临时沙箱客户端验证本地直连 / Hy2 ECH 握手与错密钥拦截...${PLAIN}"
        (
            set +e
            tmp_dir=$(mktemp -d /tmp/xm-ech-test.XXXXXX)
            tmp_cfg="${tmp_dir}/client.json"
            tmp_log="${tmp_dir}/client.log"
            tmp_pid=""
            _ech_test_cleanup() {
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                rm -rf "$tmp_dir"
            }
            trap _ech_test_cleanup EXIT

            local wrong_ech=""
            ech_generate_pair "mismatch-ech.example" >/dev/null 2>&1 && wrong_ech="$_ECH_GEN_CFG"

            local inbounds_json="[]" outbounds_json="[]" rules_json="[]"
            local test_specs=() first_port=0 used_ports=""
            local uuid loop_addr="127.0.0.1"
            if command -v ip >/dev/null 2>&1 && ! ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1' && ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; then
                loop_addr="::1"
            fi
            uuid=$(get_inbound_field "" "uuid")

            _ech_normalize_test_sni_and_pin() {
                local _cert="$1" _raw_sni="$2"
                _TEST_PIN=""
                _TEST_SNI="$_raw_sni"
                if [[ "$_TEST_SNI" == \*.* ]]; then
                    _TEST_SNI="www.${_TEST_SNI#\*.}"
                fi
                if ! hy2_cert_is_trusted_domain "$_cert" "$_raw_sni" || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]] || [ -z "$_TEST_SNI" ]; then
                    _TEST_PIN=$(cert_compute_der_sha256 "$_cert" || true)
                fi
                if [ -z "$_TEST_SNI" ] || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]]; then
                    _TEST_SNI="localhost"
                fi
            }

            if [ -n "$tcp_k" ] && [ -n "$uuid" ]; then
                local tcp_cfg tcp_cert tcp_sni tcp_pin tcp_port tcp_path p_ok p_compat p_bad
                tcp_cfg=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
                tcp_cert=$(get_inbound_field "xhttp-cdn-443-in" "cert")
                [ -z "$tcp_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && tcp_cert="/etc/xray/cert/cert.crt"
                _ech_normalize_test_sni_and_pin "$tcp_cert" "$(extract_sni_from_cert "$tcp_cert")"
                tcp_sni="$_TEST_SNI"; tcp_pin="$_TEST_PIN"
                tcp_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
                tcp_path=$(get_inbound_field "xhttp-cdn-443-in" "path")

                p_ok=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_ok}"
                p_compat=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_compat}"
                [ "$first_port" -eq 0 ] && first_port="$p_ok"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_ok" '$arr + [{tag:"in-tcp-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$tcp_cfg" --arg pin "$tcp_pin" '
                    $arr + [{tag:"out-tcp-ech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-ech"], outboundTag:"out-tcp-ech"}]')
                test_specs+=("expect_ok:${p_ok}:直连 XHTTP TCP (${tcp_port:-443}) + 正确 ECH")

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_compat" '$arr + [{tag:"in-tcp-noech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg pin "$tcp_pin" '
                    $arr + [{tag:"out-tcp-noech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-noech"], outboundTag:"out-tcp-noech"}]')
                test_specs+=("expect_ok:${p_compat}:直连 XHTTP TCP (${tcp_port:-443}) 无 ECH 向下兼容")

                if [ -n "$wrong_ech" ]; then
                    p_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_bad" '$arr + [{tag:"in-tcp-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$wrong_ech" --arg pin "$tcp_pin" '
                        $arr + [{tag:"out-tcp-bad", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-bad"], outboundTag:"out-tcp-bad"}]')
                    test_specs+=("expect_fail:${p_bad}:直连 XHTTP TCP 错误 ECH 严格拦截测试")
                fi
            fi

            if [ -n "$h3_k" ] && [ -n "$uuid" ]; then
                local h3_cfg h3_cert h3_sni h3_pin h3_port h3_path p_h3
                h3_cfg=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
                h3_cert=$(get_inbound_field "xhttp-h3-in" "cert")
                [ -z "$h3_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && h3_cert="/etc/xray/cert/cert.crt"
                _ech_normalize_test_sni_and_pin "$h3_cert" "$(extract_sni_from_cert "$h3_cert")"
                h3_sni="$_TEST_SNI"; h3_pin="$_TEST_PIN"
                h3_port=$(get_inbound_field "xhttp-h3-in" "port")
                h3_path=$(get_inbound_field "xhttp-h3-in" "path")

                p_h3=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_h3}"
                [ "$first_port" -eq 0 ] && first_port="$p_h3"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_h3" '$arr + [{tag:"in-h3-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${h3_port:-8443}" --arg uuid "$uuid" --arg sni "$h3_sni" --arg path "$h3_path" --arg ech "$h3_cfg" --arg pin "$h3_pin" '
                    $arr + [{tag:"out-h3-ech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-h3-ech"], outboundTag:"out-h3-ech"}]')
                test_specs+=("expect_ok:${p_h3}:直连 XHTTP H3 (${h3_port:-8443}/udp) + 正确 ECH")
            fi

            if [ -n "$hy2_k" ]; then
                local hy2_json hy2_cfg hy2_port hy2_auth hy2_cert hy2_sni hy2_pin hy2_obfs hy2_fm_json="{}" p_hy2 p_hy2_bad
                hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
                hy2_cfg=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)
                hy2_port=$(echo "$hy2_json" | jq -r '.port // empty')
                hy2_auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty')
                hy2_cert=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
                hy2_obfs=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
                _ech_normalize_test_sni_and_pin "$hy2_cert" "$(extract_sni_from_cert "$hy2_cert")"
                hy2_sni="$_TEST_SNI"; hy2_pin="$_TEST_PIN"
                hy2_fm_json='{"quicParams":{"congestion":"bbr","bbrProfile":"standard"}}'
                [ -n "$hy2_obfs" ] && hy2_fm_json=$(jq -cn --argjson fm "$hy2_fm_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander", settings:{password:$pw}}]}')

                p_hy2=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2}"
                [ "$first_port" -eq 0 ] && first_port="$p_hy2"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2" '$arr + [{tag:"in-hy2-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$hy2_cfg" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                    $arr + [{tag:"out-hy2-ech", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-ech"], outboundTag:"out-hy2-ech"}]')
                test_specs+=("expect_ok:${p_hy2}:Hysteria2 (${hy2_port:-18443}/udp) + 正确 ECH")

                if [ -n "$wrong_ech" ]; then
                    p_hy2_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2_bad" '$arr + [{tag:"in-hy2-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$wrong_ech" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                        $arr + [{tag:"out-hy2-bad", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-bad"], outboundTag:"out-hy2-bad"}]')
                    test_specs+=("expect_fail:${p_hy2_bad}:Hysteria2 错误 ECH 严格拦截测试")
                fi
            fi
            unset -f _ech_normalize_test_sni_and_pin 2>/dev/null || true

            jq -cn --argjson inbs "$inbounds_json" --argjson outs "$outbounds_json" --argjson rules "$rules_json" '
                {log:{loglevel:"warning"}, inbounds:$inbs, outbounds:$outs, routing:{domainStrategy:"AsIs", rules:$rules}}
            ' > "$tmp_cfg"

            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                echo -e "${RED}❌ 沙箱测试配置校验失败！${PLAIN}"
                XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
                exit 1
            fi

            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            local ready=0 _i
            for _i in $(seq 1 20); do
                kill -0 "$tmp_pid" 2>/dev/null || break
                if (command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${first_port}[[:space:]]") || \
                   (command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${first_port}[[:space:]]"); then
                    ready=1
                    break
                fi
                sleep 0.15
            done
            if [ "$ready" -ne 1 ] && ! kill -0 "$tmp_pid" 2>/dev/null; then
                echo -e "${RED}❌ 沙箱进程启动失败，日志如下：${PLAIN}"
                tail -n 20 "$tmp_log" 2>/dev/null || true
                exit 1
            fi

            local spec expect port label code fail=0
            for spec in "${test_specs[@]}"; do
                expect="${spec%%:*}"
                local rest="${spec#*:}"
                port="${rest%%:*}"
                label="${rest#*:}"
                code=$(curl -sS -x "socks5h://127.0.0.1:${port}" -o /dev/null -w '%{http_code}' --connect-timeout 6 --max-time 10 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null || true)
                [ -z "$code" ] && code="000"
                if [ "$expect" = "expect_ok" ]; then
                    if [ "$code" = "200" ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [${label}] (HTTP 200)"
                    else
                        echo -e "  ${RED}❌ 失败${PLAIN} [${label}] (HTTP ${code})"
                        fail=1
                    fi
                else
                    if [ "$code" != "200" ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [${label}] (已按预期拒绝握手: HTTP ${code})"
                    else
                        echo -e "  ${RED}❌ 异常${PLAIN} [${label}] (错密钥竟仍连通: HTTP 200)"
                        fail=1
                    fi
                fi
            done
            if [ "$fail" -ne 0 ] && [ -s "$tmp_log" ]; then
                echo -e "${YELLOW}--- 沙箱日志末尾 ---${PLAIN}"
                tail -n 20 "$tmp_log" || true
            fi
            exit "$fail"
        ) || overall_rc=1
    fi

    if [ "$CF_ECH_ENABLED" = "1" ]; then
        echo -e "${CYAN}>>> 正在检测优选节点客户端 ECH 订阅参数 (${CF_ECH_CONFIG})...${PLAIN}"
        if [[ "$CF_ECH_CONFIG" == *"://"* ]]; then
            local q_dom="cloudflare-ech.com" doh_url="$CF_ECH_CONFIG"
            if [[ "$CF_ECH_CONFIG" == *"+"* ]]; then
                q_dom="${CF_ECH_CONFIG%%+*}"
                doh_url="${CF_ECH_CONFIG#*+}"
            fi
            if [[ "$doh_url" == https://* ]]; then
                local q_b64 resp_tmp resp_sz
                q_b64=$(ech_build_doh_https_query_b64 "$q_dom")
                resp_tmp=$(mktemp)
                if curl -fsS --connect-timeout 5 --max-time 8 -H "Accept: application/dns-message" "${doh_url}?dns=${q_b64}" -o "$resp_tmp" 2>/dev/null; then
                    resp_sz=$(wc -c < "$resp_tmp" 2>/dev/null || echo 0)
                    if [ "$resp_sz" -ge 20 ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [DoH HTTPS/ECH 记录查询] (${doh_url} 返回 ${q_dom} 响应 ${resp_sz} bytes)"
                    else
                        echo -e "  ${YELLOW}⚠️ 异常${PLAIN} [DoH HTTPS/ECH 记录查询] (${doh_url} 响应过短: ${resp_sz} bytes)"
                    fi
                else
                    echo -e "  ${YELLOW}⚠️ 警告${PLAIN} [DoH HTTPS/ECH 记录查询] 当前 VPS 访问 ${doh_url} 失败（请在实际国内客户端侧验证 DoH 连通性）"
                fi
                rm -f "$resp_tmp"
            else
                echo -e "  ${CYAN}ℹ️${PLAIN} 非 HTTPS DoH 地址 (${doh_url})，请直接在客户端侧联网验证。"
            fi
        else
            local cf_outer
            if cf_outer=$(ech_extract_public_name "$CF_ECH_CONFIG" 2>/dev/null); then
                echo -e "  ${GREEN}✅ 通过${PLAIN} [固定 ECHConfigList 校验] (外层公开 SNI: ${cf_outer})"
            else
                echo -e "  ${RED}❌ 失败${PLAIN} [固定 ECHConfigList 校验] (无法解析为有效 ECH 配置)"
                overall_rc=1
            fi
        fi
    fi

    return "$overall_rc"
}

ech_print_help() {
    echo "=================================================="
    echo "        TLS ECH (加密 SNI) 开关与管理 (xm ech)    "
    echo "=================================================="
    echo "xm ech                        打开 TLS ECH 交互管理菜单"
    echo "xm ech status                 查看直连 / Hy2 / 优选三开关状态与配置"
    echo "xm ech direct on|off [--sni]  开关直连 XHTTP (TCP+H3) 服务端 ECH"
    echo "xm ech hy2 on|off [--sni]     单独开关 Hysteria2 服务端 ECH"
    echo "xm ech cdn on|off [参数]      开关优选节点客户端 ECH 订阅参数"
    echo "xm ech cdn set                交互选择优选节点 ECH DoH 源"
    echo "xm ech rotate [direct|hy2|all] [--sni]  轮换 ECH 密钥或修改外层 SNI"
    echo "xm ech all on|off [--sni]     快捷全开或全关三项 ECH"
    echo "xm ech test                   沙箱自检已开启的 ECH 握手与兼容性"
    echo "=================================================="
}

ech_parse_sni_opt() {
    _ECH_OPT_SNI="$ECH_DEFAULT_OUTER_SNI"
    while [ $# -gt 0 ]; do
        case "$1" in
            --sni|-s)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --sni 缺少域名参数！${PLAIN}"; return 1; }
                _ECH_OPT_SNI="$2"
                shift 2
                ;;
            *)
                echo -e "${RED}❌ 未知参数: $1${PLAIN}"
                return 1
                ;;
        esac
    done
    return 0
}

ech_menu() {
    while true; do
        echo ""
        ech_show_status
        echo -e "${CYAN}TLS ECH 操作菜单:${PLAIN}"
        if ech_is_direct_enabled; then
            echo -e "  ${GREEN}1.${PLAIN} 关闭 直连 XHTTP 节点 ECH (TCP + H3) ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}1.${PLAIN} 开启 直连 XHTTP 节点 ECH (TCP + H3) ${YELLOW}[当前: 关]${PLAIN}"
        fi
        if ech_is_hy2_enabled; then
            echo -e "  ${GREEN}2.${PLAIN} 关闭 Hysteria2 节点独立 ECH ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}2.${PLAIN} 开启 Hysteria2 节点独立 ECH ${YELLOW}[当前: 关]${PLAIN}"
        fi
        load_ech_meta
        if [ "$CF_ECH_ENABLED" = "1" ]; then
            echo -e "  ${GREEN}3.${PLAIN} 关闭 优选节点客户端 ECH 订阅参数 ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}3.${PLAIN} 开启 优选节点客户端 ECH 订阅参数 ${YELLOW}[当前: 关]${PLAIN}"
        fi
        echo -e "  ${GREEN}4.${PLAIN} 更换优选节点 ECH DoH 源 / 自定义参数"
        echo -e "  ${GREEN}5.${PLAIN} 轮换直连/Hy2 ECH 密钥或自定义外层公开 SNI"
        echo -e "  ${GREEN}6.${PLAIN} 一键沙箱测试 ECH 握手与兼容性 (test)"
        echo -e "  ${GREEN}7.${PLAIN} 快捷全开 / 全部关闭所有 ECH 开关"
        echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
        local c="" sni_in=""
        read_tty -p "请选择 [0-7]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1)
                if ech_is_direct_enabled; then
                    ech_apply_inbound_keys direct off || true
                else
                    read_tty -p "外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                    ech_apply_inbound_keys direct on "${sni_in:-$ECH_DEFAULT_OUTER_SNI}" || true
                fi
                ;;
            2)
                if ech_is_hy2_enabled; then
                    ech_apply_inbound_keys hy2 off || true
                else
                    read_tty -p "Hy2 外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                    ech_apply_inbound_keys hy2 on "${sni_in:-$ECH_DEFAULT_OUTER_SNI}" || true
                fi
                ;;
            3)
                if [ "$CF_ECH_ENABLED" = "1" ]; then
                    ech_set_cdn off
                else
                    ech_set_cdn set
                fi
                ;;
            4) ech_set_cdn set ;;
            5)
                echo -e "  1) 轮换直连 XHTTP ECH   2) 轮换 Hysteria2 ECH   3) 全部已开启服务端轮换"
                local rc=""
                read_tty -p "请选择 [1-3，默认 3]: " rc || continue
                [ -z "$rc" ] && rc="3"
                read_tty -p "新外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                sni_in="${sni_in:-$ECH_DEFAULT_OUTER_SNI}"
                case "$rc" in
                    1) ech_apply_inbound_keys direct on "$sni_in" || true ;;
                    2) ech_apply_inbound_keys hy2 on "$sni_in" || true ;;
                    3)
                        [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$sni_in" || true
                        jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1 && ech_apply_inbound_keys hy2 on "$sni_in" || true
                        ;;
                esac
                ;;
            6) ech_test || true ;;
            7)
                local ac=""
                read_tty -p "快捷操作: 1) 全部开启   2) 全部关闭   0) 取消: " ac || continue
                case "$ac" in
                    1) manage_ech all on || true ;;
                    2) manage_ech all off || true ;;
                esac
                ;;
            0|"") return 0 ;;
            *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
        esac
    done
}

manage_ech() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        "")
            ech_menu
            ;;
        status|show|info)
            ech_show_status
            ;;
        direct|xhttp)
            local act="${1:-status}"
            [ $# -gt 0 ] && shift
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    ech_apply_inbound_keys direct on "$_ECH_OPT_SNI"
                    ;;
                off|disable)
                    ech_apply_inbound_keys direct off
                    ;;
                status|show)
                    ech_show_status
                    ;;
                *)
                    echo "用法: xm ech direct <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        hy2|hysteria|hysteria2)
            local act="${1:-status}"
            [ $# -gt 0 ] && shift
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI"
                    ;;
                off|disable)
                    ech_apply_inbound_keys hy2 off
                    ;;
                status|show)
                    ech_show_status
                    ;;
                *)
                    echo "用法: xm ech hy2 <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        cdn|cf|tunnel)
            ech_set_cdn "${1:-set}" "${2:-}"
            ;;
        rotate)
            local target="all"
            if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
                target="$1"
                shift
            fi
            ech_parse_sni_opt "$@" || return 1
            load_tunnel_meta
            case "$target" in
                direct) ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" ;;
                hy2) ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" ;;
                all)
                    [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" || true
                    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                        ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" || true
                    fi
                    ;;
                *)
                    echo "用法: xm ech rotate [direct|hy2|all] [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        all)
            local act="${1:-}"
            [ $# -gt 0 ] && shift
            load_tunnel_meta
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" || true
                    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                        ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" || true
                    fi
                    ech_set_cdn on
                    ;;
                off|disable)
                    [ "$TUNNEL_MODE" != "1" ] && ech_is_direct_enabled && ech_apply_inbound_keys direct off || true
                    ech_is_hy2_enabled && ech_apply_inbound_keys hy2 off || true
                    ech_set_cdn off
                    ;;
                *)
                    echo "用法: xm ech all <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        test|verify|check)
            ech_test
            ;;
        help|-h|--help)
            ech_print_help
            ;;
        *)
            ech_print_help
            return 1
            ;;
    esac
}

upgrade_core() {
    echo -e "${CYAN}>>> 正在检查官方最新 Xray 内核版本...${PLAIN}"
    local arch file cur_ver latest_tag
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) file="Xray-linux-64.zip" ;;
        aarch64|arm64) file="Xray-linux-arm64-v8a.zip" ;;
        *) echo -e "${RED}不支持的 CPU 架构: $arch${PLAIN}"; return 1 ;;
    esac

    cur_ver=$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $2}' || echo "")
    latest_tag=$(curl -fsSL --connect-timeout 10 "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 2>/dev/null | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 || echo "")
    if [ -z "$latest_tag" ]; then
        latest_tag=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 10 "https://github.com/XTLS/Xray-core/releases/latest" 2>/dev/null | sed -nE 's#.*/tag/(v?[0-9][^/?#]+).*#\1#p' || echo "")
    fi
    if [ -n "$cur_ver" ] && [ -n "$latest_tag" ] && [ "v${cur_ver#v}" = "v${latest_tag#v}" ]; then
        echo -e "${GREEN}✅ 当前已是最新版 Xray (${cur_ver})，无需重复升级！${PLAIN}"
        [ -x "$CF_BIN" ] && upgrade_cloudflared || true
        return 0
    fi

    local tmp_dir zip_file dgst_file expected actual
    tmp_dir=$(mktemp -d)
    zip_file="${tmp_dir}/${file}"
    dgst_file="${zip_file}.dgst"
    local base_url="https://github.com/XTLS/Xray-core/releases/latest/download"

    if ! curl -fsSL --connect-timeout 15 --retry 3 "${base_url}/${file}" -o "$zip_file"; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 下载 Xray 内核失败！${PLAIN}"
        return 1
    fi
    if curl -fsSL --connect-timeout 10 "${base_url}/${file}.dgst" -o "$dgst_file" 2>/dev/null; then
        expected=$(awk -F'= *' '/^SHA2-256=/{print tolower($2)}' "$dgst_file" | tr -d ' \r\n')
        actual=$(compute_sha256 "$zip_file")
        if [ -n "$expected" ] && [ -n "$actual" ] && [ "$expected" != "$actual" ]; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ Xray 安装包 SHA256 校验失败，已放弃升级！${PLAIN}"
            return 1
        fi
    fi

    if ! unzip -qo "$zip_file" xray -d "$tmp_dir"; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 解压 Xray 安装包失败！${PLAIN}"
        return 1
    fi

    chmod 755 "${tmp_dir}/xray"
    if [ -f "$CONFIG" ]; then
        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "${tmp_dir}/xray" run -test -c "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 新版 Xray 与当前配置 ($CONFIG) 不兼容，已放弃升级以保留现网可用！${PLAIN}"
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "${tmp_dir}/xray" run -test -c "$CONFIG" || true
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    install -m 755 "${tmp_dir}/xray" "$XRAY_BIN"
    rm -rf "$tmp_dir"
    restart_xray_only
    echo -e "${GREEN}✅ Xray 内核升级完成！当前版本：${PLAIN}"
    "$XRAY_BIN" version | head -n1
    [ -x "$CF_BIN" ] && upgrade_cloudflared || true
}

upgrade_geo() {
    echo -e "${CYAN}>>> 正在安全检查并升级 geosite.dat 与 geoip.dat 规则库...${PLAIN}"
    echo -e "  规则来源 : ${CYAN}${GEO_REPO_URL}${PLAIN}"
    mkdir -p "$XRAY_ASSET_DIR"
    local stage_dir file tmp_file sum_file expected cur_sha actual size
    local updated=0
    stage_dir=$(mktemp -d)
    for file in geosite.dat geoip.dat; do
        tmp_file="${stage_dir}/${file}"
        sum_file="${stage_dir}/${file}.sha256sum"
        expected=""
        local gh_url="${GEO_REPO_URL}/releases/latest/download/${file}"
        local cdn_url="https://fastly.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/${file}"

        if curl -fsSL --connect-timeout 10 "${gh_url}.sha256sum" -o "$sum_file" 2>/dev/null || \
           curl -fsSL --connect-timeout 10 "${cdn_url}.sha256sum" -o "$sum_file" 2>/dev/null; then
            expected=$(awk '{print tolower($1)}' "$sum_file" | tr -d ' \r\n')
        fi

        if [ -s "${XRAY_ASSET_DIR}/${file}" ] && [ -n "$expected" ]; then
            cur_sha=$(compute_sha256 "${XRAY_ASSET_DIR}/${file}")
            if [ -n "$cur_sha" ] && [ "$cur_sha" = "$expected" ]; then
                cp -f "${XRAY_ASSET_DIR}/${file}" "$tmp_file"
                echo -e "${GREEN}✅ ${file} 已是最新版本 (SHA256 一致)，跳过下载。${PLAIN}"
                continue
            fi
        fi

        if ! curl -fsSL --connect-timeout 15 --retry 3 "$gh_url" -o "$tmp_file" && \
           ! curl -fsSL --connect-timeout 15 --retry 3 "$cdn_url" -o "$tmp_file"; then
            rm -rf "$stage_dir"
            echo -e "${RED}❌ 下载 ${file} 失败，已保留原有规则库！${PLAIN}"
            return 1
        fi

        if [ -n "$expected" ]; then
            actual=$(compute_sha256 "$tmp_file")
            if [ -n "$actual" ] && [ "$actual" != "$expected" ]; then
                rm -rf "$stage_dir"
                echo -e "${RED}❌ ${file} SHA256 校验失败，已放弃覆盖！${PLAIN}"
                return 1
            fi
        else
            size=$(wc -c < "$tmp_file" 2>/dev/null || echo 0)
            if [ "$size" -lt 500000 ]; then
                rm -rf "$stage_dir"
                echo -e "${RED}❌ ${file} 文件过小 (${size} bytes)，已放弃覆盖！${PLAIN}"
                return 1
            fi
        fi

        updated=1
    done

    if [ "$updated" -eq 1 ]; then
        if [ -f "$CONFIG" ] && [ -x "$XRAY_BIN" ]; then
            if ! XRAY_LOCATION_ASSET="$stage_dir" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
                echo -e "${RED}❌ 新规则库与当前配置 ($CONFIG) 校验不兼容，已放弃覆盖！${PLAIN}"
                XRAY_LOCATION_ASSET="$stage_dir" "$XRAY_BIN" run -test -c "$CONFIG" || true
                rm -rf "$stage_dir"
                return 1
            fi
        fi
        for file in geosite.dat geoip.dat; do
            if [ -s "${stage_dir}/${file}" ]; then
                mv -f "${stage_dir}/${file}" "${XRAY_ASSET_DIR}/${file}"
                chmod 644 "${XRAY_ASSET_DIR}/${file}"
            fi
            rm -f "/usr/local/bin/${file}" "/etc/xray/${file}"
        done
        rm -rf "$stage_dir"
        [ -f "$CONFIG" ] && restart_xray_only
        echo -e "${GREEN}✅ 规则库更新成功！geosite: $(ls -lh "${XRAY_ASSET_DIR}/geosite.dat" 2>/dev/null | awk '{print $5}') | geoip: $(ls -lh "${XRAY_ASSET_DIR}/geoip.dat" 2>/dev/null | awk '{print $5}')${PLAIN}"
    else
        rm -rf "$stage_dir"
        echo -e "${GREEN}✅ geosite.dat 与 geoip.dat 均已是最新版本，无需重启 Xray！${PLAIN}"
    fi
}

geo_cron_status_str() {
    if is_systemd; then
        if [ -f "$GEO_TIMER" ] && systemctl is-enabled --quiet xray-geo-update.timer 2>/dev/null; then
            local cal
            cal=$(grep -E '^OnCalendar=' "$GEO_TIMER" 2>/dev/null | head -n1 | cut -d'=' -f2-)
            echo "已开启 (Systemd Timer: ${cal:-默认})"
            return 0
        fi
    else
        if command -v crontab >/dev/null 2>&1; then
            local line
            line=$(crontab -l 2>/dev/null | grep -F "$GEO_CRON_TAG" | head -n1 || true)
            if [ -n "$line" ]; then
                local sched
                sched=$(echo "$line" | awk '{print $1, $2, $3, $4, $5}')
                echo "已开启 (Cron: ${sched})"
                return 0
            fi
        fi
    fi
    echo "未开启"
}

convert_cron_to_oncalendar() {
    local expr="$1" m h dom mon dow mm hh day
    read -r m h dom mon dow <<< "$expr"
    [[ "$m" =~ ^[0-9]+$ ]] && [ "$m" -ge 0 ] && [ "$m" -le 59 ] || return 1
    [[ "$h" =~ ^[0-9]+$ ]] && [ "$h" -ge 0 ] && [ "$h" -le 23 ] || return 1
    [ "$mon" = "*" ] || return 1
    mm=$(printf '%02d' "$((10#$m))")
    hh=$(printf '%02d' "$((10#$h))")
    if [ "$dom" = "*" ] && [ "$dow" = "*" ]; then
        echo "*-*-* ${hh}:${mm}:00"
        return 0
    elif [[ "$dom" =~ ^\*/([0-9]+)$ ]] && [ "$dow" = "*" ]; then
        echo "*-*-1/${BASH_REMATCH[1]} ${hh}:${mm}:00"
        return 0
    elif [ "$dom" = "*" ] && [[ "$dow" =~ ^[0-7]$ ]]; then
        case "$dow" in
            0|7) day="Sun" ;; 1) day="Mon" ;; 2) day="Tue" ;; 3) day="Wed" ;;
            4) day="Thu" ;; 5) day="Fri" ;; 6) day="Sat" ;;
        esac
        echo "${day} *-*-* ${hh}:${mm}:00"
        return 0
    fi
    return 1
}

route_normalize_target() {
    local raw="${1:-}"
    case "$raw" in
        v4|ipv4|warp-v4|warp4|warp-ipv4|warp-ipv4-out) echo "warp-ipv4-out" ;;
        v6|ipv6|warp-v6|warp6|warp-ipv6|warp-ipv6-out) echo "warp-ipv6-out" ;;
        v6v4|dual|auto|prefer-v6|v6-prefer|warp-v6v4|warp-dual|warp-auto|warp-v6v4-out) echo "warp-v6v4-out" ;;
        direct|vps) echo "direct" ;;
        block|blackhole|drop|reject) echo "block" ;;
        *) return 1 ;;
    esac
}

route_is_valid_ipv4_cidr() {
    local s="$1" ip="${1%%/*}" cidr="" o
    if [[ "$s" == */* ]]; then
        cidr="${s#*/}"
        [[ "$cidr" =~ ^[0-9]+$ ]] && [ "$cidr" -ge 0 ] && [ "$cidr" -le 32 ] || return 1
    fi
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    for o in $ip; do
        [ "$o" -ge 0 ] && [ "$o" -le 255 ] || return 1
    done
    return 0
}

route_is_valid_ipv6_cidr() {
    local s="$1" addr="${1%%/*}" cidr=""
    if [[ "$s" == */* ]]; then
        cidr="${s#*/}"
        [[ "$cidr" =~ ^[0-9]+$ ]] && [ "$cidr" -ge 0 ] && [ "$cidr" -le 128 ] || return 1
    fi
    [[ "$addr" == *:* ]] || return 1
    [[ "$addr" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$addr" != *:::* ]] || return 1
    # 至少有两段或包含 :: 缩写，避免把 bare "::" 之外的单冒号误判
    [ "${#addr}" -ge 2 ] || return 1
    return 0
}

route_normalize_ports() {
    local spec="$1" seg a b out="" seen="," item
    [ -n "$spec" ] || return 1
    local IFS=','
    for seg in $spec; do
        if [[ "$seg" =~ ^0*([0-9]+)-0*([0-9]+)$ ]]; then
            a=$((10#${BASH_REMATCH[1]}))
            b=$((10#${BASH_REMATCH[2]}))
            [ "$a" -ge 1 ] && [ "$a" -le 65535 ] && [ "$b" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ] || return 1
            [ "$a" -eq "$b" ] && item="$a" || item="${a}-${b}"
        elif [[ "$seg" =~ ^0*([0-9]+)$ ]]; then
            a=$((10#${BASH_REMATCH[1]}))
            [ "$a" -ge 1 ] && [ "$a" -le 65535 ] || return 1
            item="$a"
        else
            return 1
        fi
        if [[ "$seen" != *",${item},"* ]]; then
            seen="${seen}${item},"
            out="${out:+${out},}${item}"
        fi
    done
    [ -n "$out" ] || return 1
    echo "$out"
}

route_is_valid_ports() {
    route_normalize_ports "$1" >/dev/null
}

route_classify_token() {
    local raw norm lowered val
    raw=$(echo "${1:-}" | tr -d ' \t\r\n')
    [ -z "$raw" ] && return 1
    lowered=$(echo "$raw" | tr '[:upper:]' '[:lower:]')

    case "$lowered" in
        domain:*|full:*|geosite:*|keyword:*|regexp:*)
            norm=$(route_normalize_domain "$raw") || return 1
            echo "domain|${norm}"
            return 0
            ;;
        geoip:*)
            val="${lowered#geoip:}"
            [[ "$val" =~ ^!?[a-z0-9][a-z0-9_-]*$ ]] || return 1
            echo "ip|geoip:${val}"
            return 0
            ;;
        ip:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:!?[a-z0-9][a-z0-9_-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "ip|${lowered}"
                return 0
            fi
            return 1
            ;;
        src:*|source:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:!?[a-z0-9][a-z0-9_-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "source|${lowered}"
                return 0
            fi
            return 1
            ;;
        port:*)
            val=$(route_normalize_ports "${lowered#port:}") || return 1
            echo "port|${val}"
            return 0
            ;;
        srcport:*|sourceport:*)
            val=$(route_normalize_ports "${lowered#*:}") || return 1
            echo "sourcePort|${val}"
            return 0
            ;;
        net:*|network:*)
            val="${lowered#*:}"
            case "$val" in
                tcp|udp|tcp,udp) echo "network|${val}"; return 0 ;;
                udp,tcp) echo "network|tcp,udp"; return 0 ;;
                *) return 1 ;;
            esac
            ;;
        proto:*|protocol:*)
            val="${lowered#*:}"
            [ -n "$val" ] || return 1
            local p IFS=','
            for p in $val; do
                case "$p" in
                    http|tls|bittorrent|quic) ;;
                    *) return 1 ;;
                esac
            done
            echo "protocol|${val}"
            return 0
            ;;
        in:*|inbound:*|inboundtag:*)
            val="${raw#*:}"
            [[ "$val" =~ ^[a-zA-Z0-9._,-]+$ ]] || return 1
            echo "inboundTag|${val}"
            return 0
            ;;
        *)
            if route_is_valid_ipv4_cidr "$raw" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "ip|${lowered}"
                return 0
            fi
            if norm=$(route_normalize_domain "$raw"); then
                echo "domain|${norm}"
                return 0
            fi
            return 1
            ;;
    esac
}

route_normalize_domain() {
    local item lowered prefix host suffix
    item=$(echo "${1:-}" | tr -d ' \t\r\n')
    [ -z "$item" ] && return 1
    lowered=$(echo "$item" | tr '[:upper:]' '[:lower:]')
    case "$lowered" in
        domain:*|full:*)
            prefix="${lowered%%:*}"
            host="${lowered#*:}"
            host="${host#.}"
            if [[ "$host" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]; then
                echo "${prefix}:${host}"
                return 0
            fi
            return 1
            ;;
        geosite:*|keyword:*)
            prefix="${lowered%%:*}"
            suffix="${lowered#*:}"
            [ -n "$suffix" ] || return 1
            echo "${prefix}:${suffix}"
            return 0
            ;;
        regexp:*)
            suffix="${item#*:}"
            [ -n "$suffix" ] || return 1
            echo "regexp:${suffix}"
            return 0
            ;;
        *)
            item="$lowered"
            item="${item#http://}"
            item="${item#https://}"
            item="${item%%/*}"
            item="${item%%\?*}"
            item="${item%%#*}"
            item="${item%%:*}"
            item="${item#.}"
            if [[ "$item" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]; then
                echo "domain:${item}"
                return 0
            fi
            return 1
            ;;
    esac
}

route_apply_jq() {
    local jq_expr="$1"
    shift
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法安全修改路由配置！${PLAIN}"
        return 1
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq "$@" "$jq_expr" "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 生成新路由配置失败！${PLAIN}"
        return 1
    fi
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已自动回滚未做任何更改！${PLAIN}"
        return 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    restart_xray_only || return 1
    return 0
}

xm_detect_host_ip_stack() {
    case "${1:-auto}" in
        v4|ipv4|4) echo "1 0"; return 0 ;;
        v6|ipv6|6) echo "0 1"; return 0 ;;
        dual|v4v6|both) echo "1 1"; return 0 ;;
    esac
    local v4=0 v6=0
    curl -fsS4 --connect-timeout 3 --max-time 5 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 && v4=1
    if xm_has_kernel_ipv6; then
        curl -fsS6 --connect-timeout 3 --max-time 5 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1 && v6=1
    fi
    if [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ]; then
        if command -v ip >/dev/null 2>&1; then
            ip -4 route show default 2>/dev/null | grep -q . && v4=1
            xm_has_kernel_ipv6 && ip -6 route show default 2>/dev/null | grep -q . && v6=1
        fi
        [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ] && v4=1
    fi
    echo "${v4} ${v6}"
}

route_jq_prelude() {
    cat << 'JQ'
def uniq_keep:
  reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
def sync_ip_catchall:
  if (.routing.domainStrategy == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
    .routing.rules |= map(select((.outboundTag == "direct" and .network == "tcp,udp" and (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | not))
  elif (.routing.domainStrategy == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0) then
    .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
  else
    .
  end;
JQ
}

route_list() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法解析路由列表！${PLAIN}"
        return 1
    fi
    local strategy
    strategy=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null)
    echo -e "${CYAN}=== 当前出站 (Outbounds) ===${PLAIN}"
    jq -r '.outbounds[]? | "  - \(.tag) (\(.protocol)\(if .streamSettings.sockopt.domainStrategy? then ", \(.streamSettings.sockopt.domainStrategy)" else "" end)\(if .streamSettings.sockopt.dialerProxy? then " -> \(.streamSettings.sockopt.dialerProxy)" else "" end))"' "$CONFIG"
    echo -e "${CYAN}=== 当前分流规则 (domainStrategy: ${YELLOW}${strategy}${CYAN}) ===${PLAIN}"
    jq -r '(.routing.rules // []) | to_entries[] |
      [
        (if .value.domain? then "domain=[" + (.value.domain | join(", ")) + "]" else empty end),
        (if .value.ip? then "ip=[" + (.value.ip | join(", ")) + "]" else empty end),
        (if .value.source? then "source=[" + (.value.source | join(", ")) + "]" else empty end),
        (if .value.protocol? then "protocol=[" + (.value.protocol | join(", ")) + "]" else empty end),
        (if .value.inboundTag? then "inbound=[" + (.value.inboundTag | join(", ")) + "]" else empty end),
        (if .value.port? then "port=" + (.value.port | tostring) else empty end),
        (if .value.sourcePort? then "sourcePort=" + (.value.sourcePort | tostring) else empty end),
        (if .value.network? then "network=" + .value.network else empty end)
      ] as $parts
      | "  [\(.key + 1)] -> \(.value.outboundTag): \(if ($parts | length) > 0 then ($parts | join(" & ")) else "all" end)\(if ((.value.ruleTag // "") | startswith("auto-ipstack-")) then " (单栈自适应兜底)" elif (.value.outboundTag=="direct" and (.value.network? == "tcp,udp") and ($parts | length) == 1) then " (默认兜底)" elif (.value.outboundTag=="block" and (.value.ip? == ["geoip:private"]) and ($parts | length) == 1) then " (默认保护)" else "" end)"' "$CONFIG"
    if jq -e '((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0)' "$CONFIG" >/dev/null 2>&1; then
        echo "  [*] -> direct: 未匹配流量默认直连 (outbounds[0])"
    fi
}

route_tokenize_args() {
    local arg part lowered
    for arg in "$@"; do
        lowered=$(echo "$arg" | tr '[:upper:]' '[:lower:]')
        case "$lowered" in
            port:*|srcport:*|sourceport:*|net:*|network:*|proto:*|protocol:*|in:*|inbound:*|inboundtag:*|regexp:*)
                echo "$arg"
                ;;
            *)
                local -a _parts=()
                IFS=',' read -r -a _parts <<< "$arg"
                for part in "${_parts[@]}"; do
                    [ -n "$part" ] && echo "$part"
                done
                ;;
        esac
    done
}

route_build_spec_json() {
    local -a tokens=("$@")
    local tok res field val bad=()
    local -a arr_domain=() arr_ip=() arr_source=() arr_protocol=() arr_inbound=()
    local s_port="" s_srcport="" s_network="" p IFS_bak="$IFS"

    for tok in "${tokens[@]}"; do
        [ -z "$tok" ] && continue
        if ! res=$(route_classify_token "$tok"); then
            bad+=("$tok")
            continue
        fi
        field="${res%%|*}"
        val="${res#*|}"
        case "$field" in
            domain) arr_domain+=("$val") ;;
            ip) arr_ip+=("$val") ;;
            source) arr_source+=("$val") ;;
            protocol)
                IFS=','
                for p in $val; do [ -n "$p" ] && arr_protocol+=("$p"); done
                IFS="$IFS_bak"
                ;;
            inboundTag)
                IFS=','
                for p in $val; do [ -n "$p" ] && arr_inbound+=("$p"); done
                IFS="$IFS_bak"
                ;;
            port) s_port="${s_port:+${s_port},}${val}" ;;
            sourcePort) s_srcport="${s_srcport:+${s_srcport},}${val}" ;;
            network)
                if [ -z "$s_network" ] || [ "$s_network" = "$val" ]; then
                    s_network="$val"
                else
                    s_network="tcp,udp"
                fi
                ;;
        esac
    done

    if [ ${#bad[@]} -gt 0 ]; then
        echo -e "${RED}❌ 无法识别的规则条件: ${bad[*]}${PLAIN}" >&2
        echo -e "${YELLOW}💡 支持格式: 域名(paytr.com) / full: / keyword: / regexp: / geosite: / IP或CIDR / geoip:cn / port:80,443 / srcport: / proto:bittorrent / net:udp / in:入站tag / src:来源IP${PLAIN}" >&2
        return 1
    fi

    local spec="{}"
    local arr_json
    if [ ${#arr_domain[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_domain[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {domain:$v}')
    fi
    if [ ${#arr_ip[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_ip[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {ip:$v}')
    fi
    if [ ${#arr_source[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_source[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {source:$v}')
    fi
    if [ ${#arr_protocol[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_protocol[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {protocol:$v}')
    fi
    if [ ${#arr_inbound[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_inbound[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {inboundTag:$v}')
    fi
    [ -n "$s_port" ] && s_port=$(route_normalize_ports "$s_port") && spec=$(jq -cn --argjson s "$spec" --arg v "$s_port" '$s + {port:$v}')
    [ -n "$s_srcport" ] && s_srcport=$(route_normalize_ports "$s_srcport") && spec=$(jq -cn --argjson s "$spec" --arg v "$s_srcport" '$s + {sourcePort:$v}')
    [ -n "$s_network" ] && spec=$(jq -cn --argjson s "$spec" --arg v "$s_network" '$s + {network:$v}')

    [ "$spec" = "{}" ] && return 1
    printf '%s\n' "$spec"
}

route_maybe_prompt_ip_strategy() {
    local interactive="${1:-0}" spec_json="$2"
    ROUTE_NEW_STRATEGY=""
    [ -f "$CONFIG" ] || return 0
    echo "$spec_json" | jq -e '(.ip | length // 0) > 0' >/dev/null 2>&1 || return 0
    local cur_strategy
    cur_strategy=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
    [ "$cur_strategy" != "AsIs" ] && return 0

    if [ "$interactive" -eq 1 ]; then
        local ans=""
        echo -e "${YELLOW}💡 提示: 当前 routing.domainStrategy 为 AsIs（访问域名时不会先 DNS 解析再去匹配 IP/GeoIP 规则）。${PLAIN}"
        read_tty -p "是否一并将解析策略切换为 IPIfNonMatch (推荐)？[Y/n]: " ans || ans="n"
        if [[ -z "$ans" || "$ans" == "y" || "$ans" == "Y" ]]; then
            ROUTE_NEW_STRATEGY="IPIfNonMatch"
        fi
    else
        echo -e "${YELLOW}💡 提示: 当前 domainStrategy 为 AsIs；如需让域名也经 DNS 解析命中 IP/GeoIP 规则，可执行: xm route strategy IPIfNonMatch${PLAIN}"
    fi
}

route_set_strategy() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    local val="${1:-}" lowered="" target=""
    if [ -z "$val" ]; then
        local cur
        cur=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
        echo -e "${CYAN}当前域名解析策略: ${YELLOW}${cur}${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} AsIs         (默认：仅直接匹配域名，不对域名执行额外 DNS 解析)"
        echo -e "  ${GREEN}2.${PLAIN} IPIfNonMatch (推荐用于 GeoIP：域名未命中时解析 IP 再匹配 IP 规则)"
        echo -e "  ${GREEN}3.${PLAIN} IPOnDemand   (优先解析域名 IP 后进入路由规则匹配)"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local c=""
        read_tty -p "请选择策略 [0-3]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) target="AsIs" ;;
            2) target="IPIfNonMatch" ;;
            3) target="IPOnDemand" ;;
            0|""|q|Q) echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"; return 0 ;;
            *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
        esac
    else
        lowered=$(echo "$val" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
        case "$lowered" in
            asis) target="AsIs" ;;
            ipifnonmatch) target="IPIfNonMatch" ;;
            ipondemand) target="IPOnDemand" ;;
            *) echo -e "${RED}❌ 不支持的策略: ${val} (可选: AsIs, IPIfNonMatch, IPOnDemand)${PLAIN}"; return 1 ;;
        esac
    fi

    local cur has_catchall=0
    cur=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
    jq -e '([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length) > 0' "$CONFIG" >/dev/null 2>&1 && has_catchall=1
    if [ "$cur" = "$target" ] && { [ "$target" != "IPIfNonMatch" ] || [ "$has_catchall" -eq 0 ]; }; then
        echo -e "${YELLOW}ℹ️ 当前解析策略已是 ${target}，无需修改。${PLAIN}"
        return 0
    fi
    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    .routing.domainStrategy = $st | sync_ip_catchall
JQ
)
    if route_apply_jq "$jq_prog" --arg st "$target"; then
        echo -e "${GREEN}✅ routing.domainStrategy 已切换为 ${target} 并重载 Xray！${PLAIN}"
        if [ "$target" = "IPIfNonMatch" ] && [ "$has_catchall" -eq 1 ]; then
            echo -e "${CYAN}ℹ️ 已自动移除阻塞 IPIfNonMatch 二次 DNS 匹配的末位 direct (tcp,udp) 规则（未匹配流量仍默认走 outbounds[0]: direct）。${PLAIN}"
        fi
    fi
}

route_prompt_target() {
    local target_raw=""
    read_tty -p "选择目标出口 [v6v4=WARP IPv6优先(推荐) / v6=WARP严格纯IPv6 / v4=WARP纯IPv4 / direct=VPS直连 / block=屏蔽拦截，0/q 返回] (默认 v6v4): " target_raw || return 1
    target_raw=$(echo "$target_raw" | tr -d ' \t\r\n')
    case "$target_raw" in
        0|q|Q|quit|exit)
            echo -e "${YELLOW}已取消，返回路由菜单。${PLAIN}" >&2
            return 1
            ;;
        "") target_raw="v6v4" ;;
    esac
    route_normalize_target "$target_raw" || {
        echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}" >&2
        return 1
    }
}

route_add() {
    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target
    if [ -z "$target_raw" ]; then
        target=$(route_prompt_target) || return 0
    else
        target=$(route_normalize_target "$target_raw") || {
            echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}"
            return 1
        }
    fi

    local cli_mode=0 raw_inputs=() tokens=() spec_json=""
    if [ $# -gt 0 ]; then
        cli_mode=1
        raw_inputs=("$@")
    fi

    while true; do
        tokens=()
        if [ "$cli_mode" -eq 0 ]; then
            local line=""
            read_tty -p "请输入规则 (空格/逗号分隔, 如 paytr.com 1.2.3.4 geoip:cn port:443 proto:bittorrent; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
        fi

        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "${raw_inputs[@]}")

        if [ ${#tokens[@]} -eq 0 ]; then
            [ "$cli_mode" -eq 1 ] && { echo -e "${RED}❌ 未提供有效的规则条件！${PLAIN}"; return 1; }
            continue
        fi

        if spec_json=$(route_build_spec_json "${tokens[@]}"); then
            if echo "$spec_json" | jq -e '(keys | length) > 1 and (has("network") or has("port") or has("sourcePort") or has("protocol"))' >/dev/null 2>&1; then
                echo -e "${RED}❌ xm route add 会将不同类型的条件拆分成多条【或 (OR)】独立规则（例如单独阻断全部 udp 或全部 443 端口），存在误封风险！${PLAIN}" >&2
                echo -e "${YELLOW}💡 若要设置【同时满足 (AND)】的组合规则，请改用: xm route combo ${target} ${tokens[*]}${PLAIN}" >&2
                [ "$cli_mode" -eq 1 ] && return 1
                continue
            fi
            break
        fi
        [ "$cli_mode" -eq 1 ] && return 1
    done

    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg tag "$target" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前配置缺少出站 [${target}]！${PLAIN}"
            echo -e "${YELLOW}💡 若当前为旧版配置文件，请执行 'xm reinstall' 一键保持参数重装，即可自动升级为最新配置结构。${PLAIN}"
            return 1
        fi
    fi

    ROUTE_NEW_STRATEGY=""
    route_maybe_prompt_ip_strategy "$((1 - cli_mode))" "$spec_json"

    if [ -z "$ROUTE_NEW_STRATEGY" ] && jq -e --arg tag "$target" --argjson spec "$spec_json" '
        . as $root
        | ($spec | to_entries) | all(. as $e |
          if ($e.value | type == "array") then
            ([($root.routing.rules // [])[] | select(.outboundTag == $tag and (.[$e.key] | type == "array") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | .[$e.key][]] as $cur | ($e.value | all(. as $v | ($cur | index($v)) != null)))
          else
            any(($root.routing.rules // [])[]; .outboundTag == $tag and (.[$e.key] == $e.value) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))
          end
        )
    ' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}ℹ️ 以下规则已在 [${target}] 中，无需重复添加。${PLAIN}"
        return 0
    fi

    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    def insert_idx($t; $key):
      if $t == "block" or ($t == "direct" and ($key == "domain" or $key == "inboundTag")) then
        ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0])
      else
        ([to_entries[] | select(((.value.ruleTag // "") | startswith("auto-ipstack-")) or (.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null))) | .key] | .[0])
      end;
    (if $new_strategy != "" then .routing.domainStrategy = $new_strategy else . end)
    | .routing.rules |= (
        reduce ($spec | to_entries[]) as $item (. // [];
          ($item.key) as $k
          | ($item.value) as $v
          | if ($v | type == "array") then
              map(
                if (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and .outboundTag != $tag and (.[$k] | type == "array") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1) then
                  .[$k] |= (. - $v)
                else . end
              )
              | map(select((.[$k] | type != "array") or (.[$k] | length > 0)))
              | ([to_entries[] | select((((.value.ruleTag // "") | startswith("auto-ipstack-")) | not) and .value.outboundTag == $tag and (.value[$k] | type == "array") and (([.value | keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | .key] | .[0]) as $idx
              | if $idx != null then
                  .[$idx][$k] = ((.[$idx][$k] + $v) | uniq_keep)
                else
                  ({ "type": "field", "outboundTag": $tag, ($k): ($v | uniq_keep) }) as $new_rule
                  | insert_idx($tag; $k) as $ins
                  | if $ins != null then .[:$ins] + [$new_rule] + .[$ins:] else . + [$new_rule] end
                end
            else
              if any(.[]; .outboundTag == $tag and (.[$k] == $v) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) then
                .
              else
                ({ "type": "field", "outboundTag": $tag, ($k): $v }) as $new_rule
                | insert_idx($tag; $k) as $ins
                | if $ins != null then .[:$ins] + [$new_rule] + .[$ins:] else . + [$new_rule] end
              end
            end
        )
      )
    | sync_ip_catchall
JQ
)

    if route_apply_jq "$jq_prog" --arg tag "$target" --argjson spec "$spec_json" --arg new_strategy "$ROUTE_NEW_STRATEGY"; then
        echo -e "${GREEN}✅ 已将规则加入 [${target}] (${spec_json}) 并重载 Xray！${PLAIN}"
        if [ "$target" = "warp-ipv6-out" ] && echo "$spec_json" | jq -e '(.domain // []) | any(startswith("geosite:") and (. != "geosite:openai" and . != "geosite:google-deepmind" and . != "geosite:anthropic" and . != "geosite:google-gemini" and . != "geosite:category-ai-!cn"))' >/dev/null 2>&1; then
            echo -e "${YELLOW}💡 提示: warp-ipv6-out 为严格纯 IPv6 (ForceIPv6)，遇到无 IPv6 记录的子域名（如 geosite:google 中的 android.clients.google.com）会直接断联。${PLAIN}"
            echo -e "${YELLOW}   若需“优先 IPv6、无 IPv6 自动回退 IPv4”，推荐改用: xm route add v6v4 <规则>${PLAIN}"
        fi
        if echo "$spec_json" | jq -e '(.domain | length // 0) > 0' >/dev/null 2>&1; then
            local earlier_geo_idx
            earlier_geo_idx=$(jq -r --arg tag "$target" --argjson spec "$spec_json" '
                ((.routing.rules // []) | to_entries) as $all
                | ([$all[] | select(.value.outboundTag == $tag and ((.value.domain // []) | any(. as $d | (($spec.domain // []) | index($d)) != null))) | .key] | last // 999999) as $my_idx
                | [$all[] | select(.key < $my_idx and .value.outboundTag != $tag and ((.value.domain // []) | any(startswith("geosite:"))))]
                | .[0].key // empty
            ' "$CONFIG" 2>/dev/null || true)
            if [ -n "$earlier_geo_idx" ]; then
                echo -e "${CYAN}💡 提示: 排在前面的规则 [$((earlier_geo_idx + 1))] 包含 geosite 宽泛匹配；若当前域名与其重叠且需优先命中 [${target}]，可执行 xm route move <新序号> $((earlier_geo_idx + 1))。${PLAIN}"
            fi
        fi
    fi
}

route_combo() {
    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target
    if [ -z "$target_raw" ]; then
        target=$(route_prompt_target) || return 0
    else
        target=$(route_normalize_target "$target_raw") || {
            echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}"
            return 1
        }
    fi

    local cli_mode=0 raw_inputs=() tokens=() spec_json=""
    if [ $# -gt 0 ]; then
        cli_mode=1
        raw_inputs=("$@")
    fi

    while true; do
        tokens=()
        if [ "$cli_mode" -eq 0 ]; then
            local line=""
            echo -e "${CYAN}💡 组合规则将同一条规则内的所有条件设为【同时满足 (AND)】${PLAIN}"
            echo -e "${CYAN}   示例: net:udp port:443 (屏蔽QUIC) | in:xhttp-h3-in geoip:cn (指定入站+GeoIP)${PLAIN}"
            read_tty -p "请输入组合条件 (空格分隔; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
        fi

        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "${raw_inputs[@]}")

        if [ ${#tokens[@]} -eq 0 ]; then
            [ "$cli_mode" -eq 1 ] && { echo -e "${RED}❌ 未提供有效组合条件！${PLAIN}"; return 1; }
            continue
        fi

        if spec_json=$(route_build_spec_json "${tokens[@]}"); then
            break
        fi
        [ "$cli_mode" -eq 1 ] && return 1
    done

    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg tag "$target" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前配置缺少出站 [${target}]！${PLAIN}"
            echo -e "${YELLOW}💡 若当前为旧版配置文件，请执行 'xm reinstall' 一键保持参数重装，即可自动升级为最新配置结构。${PLAIN}"
            return 1
        fi
    fi

    ROUTE_NEW_STRATEGY=""
    route_maybe_prompt_ip_strategy "$((1 - cli_mode))" "$spec_json"

    local new_rule_json
    new_rule_json=$(jq -cn --arg tag "$target" --argjson spec "$spec_json" '{"type":"field","outboundTag":$tag} + $spec')
    if [ -z "$ROUTE_NEW_STRATEGY" ] && jq -e --argjson nr "$new_rule_json" 'any(.routing.rules[]?; . == $nr)' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}ℹ️ 该组合规则已存在，无需重复添加。${PLAIN}"
        return 0
    fi

    local has_domain_or_in=0
    echo "$spec_json" | jq -e '.domain? != null or .inboundTag? != null' >/dev/null 2>&1 && has_domain_or_in=1

    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    (if $new_strategy != "" then .routing.domainStrategy = $new_strategy else . end)
    | .routing.rules |= (
        (. // [])
        | if any(.[]; . == $nr) then . else
            (if ($tag == "block" or ($tag == "direct" and $prio == "1")) then
               ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0])
             else
               ([to_entries[] | select(((.value.ruleTag // "") | startswith("auto-ipstack-")) or (.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null))) | .key] | .[0])
             end) as $ins
            | if $ins != null then .[:$ins] + [$nr] + .[$ins:] else . + [$nr] end
          end
      )
    | sync_ip_catchall
JQ
)

    if route_apply_jq "$jq_prog" --arg tag "$target" --argjson nr "$new_rule_json" --arg new_strategy "$ROUTE_NEW_STRATEGY" --arg prio "$has_domain_or_in"; then
        echo -e "${GREEN}✅ 已添加组合规则 -> [${target}] (${spec_json}) 并重载 Xray！${PLAIN}"
    fi
}

route_del() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法修改分流规则！${PLAIN}"
        return 1
    fi

    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target=""
    if [ -n "$target_raw" ]; then
        if target=$(route_normalize_target "$target_raw" 2>/dev/null); then
            :
        else
            set -- "$target_raw" "$@"
            target=""
        fi
    fi

    local item_specs="[]" rule_objs="[]" rule_indices="[]"
    if [ $# -gt 0 ]; then
        local tokens=() tok lowered cls field val rnum
        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "$@")

        for tok in "${tokens[@]}"; do
            lowered=$(echo "$tok" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^rule:([1-9][0-9]*)$ ]]; then
                rnum=$((BASH_REMATCH[1] - 1))
                rule_indices=$(jq -cn --argjson a "$rule_indices" --argjson i "$rnum" '$a + [$i] | unique')
                continue
            fi
            if cls=$(route_classify_token "$tok" 2>/dev/null); then
                field="${cls%%|*}"
                val="${cls#*|}"
                case "$field" in
                    protocol|inboundTag)
                        local p IFS_bak="$IFS" IFS=','
                        for p in $val; do
                            [ -n "$p" ] && item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$p" '$a + [{tag:$tag, field:$f, val:$v}]')
                        done
                        IFS="$IFS_bak"
                        ;;
                    domain|ip|source)
                        item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                        ;;
                    port|sourcePort|network)
                        item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                        ;;
                esac
            fi
            # 兼容历史直接传入裸字符串（如 domain:0）按所有数组字段字面值匹配移除
            item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg v "$tok" '$a + [{tag:$tag, field:"domain", val:$v}, {tag:$tag, field:"ip", val:$v}, {tag:$tag, field:"source", val:$v}, {tag:$tag, field:"protocol", val:$v}, {tag:$tag, field:"inboundTag", val:$v}]')
        done
    else
        local entries=() row idx=1 obj disp
        while IFS= read -r row; do
            [ -n "$row" ] && entries+=("$row")
        done < <(jq -c --arg tag "$target" '
          (.routing.rules // []) | to_entries[] |
          select($tag == "" or .value.outboundTag == $tag) |
          (.value | [keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")]) as $mkeys |
          if ($mkeys | length) == 1 and (.value[$mkeys[0]] | type == "array") then
            ($mkeys[0]) as $f |
            .value.outboundTag as $out |
            .value[$f][] |
            {kind:"item", tag:$out, field:$f, val:., disp:("(\($out) | \($f)) \(.)" + (if ($out=="warp-ipv6-out" and (.=="geosite:openai" or .=="geosite:google-deepmind")) then " [默认AI]" elif ($out=="block" and .=="geoip:private") then " [默认保护]" else "" end))}
          else
            .value as $r |
            [
              (if $r.domain? then "domain=[" + ($r.domain | join(", ")) + "]" else empty end),
              (if $r.ip? then "ip=[" + ($r.ip | join(", ")) + "]" else empty end),
              (if $r.source? then "source=[" + ($r.source | join(", ")) + "]" else empty end),
              (if $r.protocol? then "protocol=[" + ($r.protocol | join(", ")) + "]" else empty end),
              (if $r.inboundTag? then "inbound=[" + ($r.inboundTag | join(", ")) + "]" else empty end),
              (if $r.port? then "port=" + ($r.port | tostring) else empty end),
              (if $r.sourcePort? then "sourcePort=" + ($r.sourcePort | tostring) else empty end),
              (if $r.network? then "network=" + $r.network else empty end)
            ] as $parts |
            {kind:"rule", rule:$r, disp:("(\($r.outboundTag) | \(if ($mkeys | length) > 1 then "组合规则" else ($mkeys[0] // "rule") end)) \(if ($parts|length)>0 then ($parts|join(" & ")) else "all" end)" + (if ($r.outboundTag=="direct" and $r.network?=="tcp,udp" and ($mkeys|length)==1) then " [默认兜底]" else "" end))}
          end
        ' "$CONFIG")

        if [ ${#entries[@]} -eq 0 ]; then
            echo -e "${YELLOW}ℹ️ 当前没有可移除的分流规则。${PLAIN}"
            return 0
        fi

        echo -e "${CYAN}当前可移除的分流规则条目:${PLAIN}"
        idx=1
        for row in "${entries[@]}"; do
            disp=$(echo "$row" | jq -r '.disp')
            echo -e "  ${GREEN}[${idx}]${PLAIN} ${disp}"
            idx=$((idx + 1))
        done

        local line="" raw_inputs=() tokens=() tok sel_idx sel_row invalid=0 kind
        while true; do
            item_specs="[]"
            rule_objs="[]"
            invalid=0
            read_tty -p "请输入要移除的序号或规则值 (空格分隔; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
            tokens=()
            while IFS= read -r t; do
                [ -n "$t" ] && tokens+=("$t")
            done < <(route_tokenize_args "${raw_inputs[@]}")

            for tok in "${tokens[@]}"; do
                if [[ "$tok" =~ ^[1-9][0-9]*$ ]]; then
                    sel_idx=$((tok - 1))
                    if [ "$sel_idx" -ge 0 ] && [ "$sel_idx" -lt "${#entries[@]}" ]; then
                        sel_row="${entries[$sel_idx]}"
                        kind=$(echo "$sel_row" | jq -r '.kind')
                        if [ "$kind" = "item" ]; then
                            item_specs=$(jq -cn --argjson a "$item_specs" --argjson r "$sel_row" '$a + [{tag:$r.tag, field:$r.field, val:$r.val}]')
                        else
                            rule_objs=$(jq -cn --argjson a "$rule_objs" --argjson r "$sel_row" '$a + [$r.rule]')
                        fi
                    else
                        echo -e "${RED}❌ 序号超出范围: ${tok} (可选 1-${#entries[@]})${PLAIN}"
                        invalid=1
                    fi
                else
                    local cls field val
                    if cls=$(route_classify_token "$tok" 2>/dev/null); then
                        field="${cls%%|*}"
                        val="${cls#*|}"
                        case "$field" in
                            protocol|inboundTag)
                                local p IFS_bak="$IFS" IFS=','
                                for p in $val; do
                                    [ -n "$p" ] && item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$p" '$a + [{tag:$tag, field:$f, val:$v}]')
                                done
                                IFS="$IFS_bak"
                                ;;
                            *)
                                item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                                ;;
                        esac
                    fi
                    item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg v "$tok" '$a + [{tag:$tag, field:"domain", val:$v}, {tag:$tag, field:"ip", val:$v}, {tag:$tag, field:"source", val:$v}, {tag:$tag, field:"protocol", val:$v}, {tag:$tag, field:"inboundTag", val:$v}]')
                fi
            done
            [ "$invalid" -eq 1 ] && continue
            if [ "$item_specs" != "[]" ] || [ "$rule_objs" != "[]" ]; then
                break
            fi
        done
    fi

    local jq_filter='
    .routing.rules |= (
      (. // [])
      | to_entries
      | map(select(.key as $k | ($rindices | index($k)) == null))
      | map(.value)
      | map(select(. as $r | ($robjs | index($r)) == null))
      | map(
          . as $r
          | ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) as $mcnt
          | if $mcnt == 1 then
              ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | .[0]) as $f
              | .outboundTag as $out
              | if (.[$f] | type == "array") then
                  .[$f] |= map(select(. as $v | (any($specs[]; (.tag == "" or .tag == $out) and .field == $f and .val == $v) | not)))
                elif ($f == "port" or $f == "sourcePort") then
                  ((.[$f] | tostring) | split(",")) as $segs
                  | ($segs | map(select(. as $s | (any($specs[]; (.tag == "" or .tag == $out) and .field == $f and ((.val | split(",")) | index($s) != null)) | not)))) as $kept
                  | if ($kept | length) == 0 then empty
                    else .[$f] = ($kept | join(","))
                    end
                elif any($specs[]; (.tag == "" or .tag == $out) and .field == $f and (.val == ($r[$f] | tostring))) then
                  empty
                else . end
            else . end
        )
      | map(
          ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) as $mcnt
          | if $mcnt == 1 then
              ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | .[0]) as $f
              | select((.[$f] | type != "array") or (.[$f] | length > 0))
            else . end
        )
    )'

    local changed=0
    if jq -e --argjson specs "$item_specs" --argjson robjs "$rule_objs" --argjson rindices "$rule_indices" \
       "(.routing.rules // []) as \$orig | ($jq_filter) | (.routing.rules // []) != \$orig" "$CONFIG" >/dev/null 2>&1; then
        changed=1
    fi
    if [ "$changed" -eq 0 ]; then
        echo -e "${YELLOW}⚠️ 未在当前分流规则中找到匹配项（未修改配置，无需重启）。${PLAIN}"
        return 0
    fi

    if route_apply_jq "$jq_filter" --argjson specs "$item_specs" --argjson robjs "$rule_objs" --argjson rindices "$rule_indices"; then
        echo -e "${GREEN}✅ 已移除匹配的分流规则并重载 Xray！${PLAIN}"
    fi
}

route_move() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法调整规则顺序！${PLAIN}"
        return 1
    fi
    local total
    total=$(jq '(.routing.rules // []) | length' "$CONFIG" 2>/dev/null || echo 0)
    if [ "$total" -lt 2 ]; then
        echo -e "${YELLOW}ℹ️ 当前规则不足两条，无需调整顺序。${PLAIN}"
        return 0
    fi

    local from_idx="${1:-}" to_idx="${2:-}"
    if [ -z "$from_idx" ] || [ -z "$to_idx" ]; then
        route_list
        echo ""
        read_tty -p "请输入要移动的规则原序号 [1-${total}，回车取消]: " from_idx || return 0
        from_idx=$(echo "$from_idx" | tr -d ' \t\r\n')
        [ -z "$from_idx" ] || [ "$from_idx" = "0" ] && return 0
        read_tty -p "请输入目标位置序号 [1-${total}]: " to_idx || return 0
        to_idx=$(echo "$to_idx" | tr -d ' \t\r\n')
    fi

    if [[ ! "$from_idx" =~ ^[1-9][0-9]*$ ]] || [[ ! "$to_idx" =~ ^[1-9][0-9]*$ ]] || [ "$from_idx" -gt "$total" ] || [ "$to_idx" -gt "$total" ]; then
        echo -e "${RED}❌ 序号无效，请输入 1-${total} 之间的整数！${PLAIN}"
        return 1
    fi
    if [ "$from_idx" -eq "$to_idx" ]; then
        echo -e "${YELLOW}ℹ️ 原序号与目标序号相同，无需移动。${PLAIN}"
        return 0
    fi

    local f0=$((from_idx - 1)) t0=$((to_idx - 1))
    local jq_prog='
        .routing.rules |= (
            .[$f] as $item
            | (.[0:$f] + .[$f+1:]) as $rest
            | ($rest[0:$t] + [$item] + $rest[$t:])
        )
    '
    if route_apply_jq "$jq_prog" --argjson f "$f0" --argjson t "$t0"; then
        echo -e "${GREEN}✅ 已将规则 [${from_idx}] 移动至 [${to_idx}] 并重载 Xray！${PLAIN}"
        route_list
    fi
}

route_adapt_stack() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法校准协议栈配置！${PLAIN}"
        return 1
    fi
    local mode_arg="${1:-auto}"
    mode_arg=$(printf '%s' "$mode_arg" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
    case "$mode_arg" in
        ""|auto) mode_arg="auto" ;;
        v4|ipv4|4) mode_arg="v4" ;;
        v6|ipv6|6) mode_arg="v6" ;;
        dual|v4v6|both) mode_arg="dual" ;;
        *)
            echo -e "${RED}❌ 不支持的协议栈模式: ${mode_arg}（可选: auto, v4, v6, dual）${PLAIN}"
            return 1
            ;;
    esac

    [ "$mode_arg" = "auto" ] && echo -e "${CYAN}>>> 正在探测当前 VPS IPv4 / IPv6 公网连通性并校准出站与分流兜底...${PLAIN}"
    local host_v4=1 host_v6=0 listen_addr="::" dns_json=""
    read -r host_v4 host_v6 <<< "$(xm_detect_host_ip_stack "$mode_arg")"
    listen_addr=$(xm_get_xray_listen_addr)

    local dns_items=()
    if [ "$host_v4" -eq 1 ]; then
        dns_items+=('"https+local://1.1.1.1/dns-query"' '"https+local://8.8.8.8/dns-query"')
    fi
    if [ "$host_v6" -eq 1 ]; then
        dns_items+=('"https+local://[2606:4700:4700::1111]/dns-query"' '"https+local://[2001:4860:4860::8888]/dns-query"')
    fi
    dns_items+=('"localhost"')
    local IFS=','
    dns_json="[${dns_items[*]}]"
    unset IFS

    local jq_prog='
        def is_pure_v4_cidr: (type == "string") and test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+(/[0-9]+)?$");
        def is_pure_v6_cidr: (type == "string") and contains(":") and (startswith("geoip:") | not) and (startswith("ext:") | not);
        def is_direct_catchall:
          (.outboundTag == "direct") and (.network == "tcp,udp")
          and (((.ruleTag // "") | startswith("auto-ipstack-")) | not)
          and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1);
        def has_non_direct_catchall:
          ([(.routing.rules // [])[] | select((.outboundTag != "direct") and (.network == "tcp,udp") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length) > 0;

        ([(.outbounds // [])[].tag]) as $valid_outs
        | (($valid_outs | index("warp-ipv4-out")) != null) as $has_w4
        | (($valid_outs | index("warp-ipv6-out")) != null) as $has_w6
        | (if ($hv4 == 1 and $hv6 == 1) then "UseIP"
           elif ($hv4 == 1 and $hv6 == 0) then "UseIPv4"
           elif ($hv4 == 0 and $hv6 == 1) then (if $has_w4 then "UseIPv6" else "AsIs" end)
           else "UseIP" end) as $direct_ds
        | .dns = ((.dns // {}) | .servers = $dns_servers | .queryStrategy = "UseIP")
        | .inbounds |= map(if (.listen == "::" or .listen == "0.0.0.0") then .listen = $listen_addr else . end)
        | .outbounds |= map(
            if .tag == "direct" then
              if $direct_ds == "AsIs" then
                if (.streamSettings.sockopt? != null) then
                  .streamSettings.sockopt |= del(.domainStrategy)
                  | if (.streamSettings.sockopt | length) == 0 then .streamSettings |= del(.sockopt) else . end
                  | if (.streamSettings | length) == 0 then del(.streamSettings) else . end
                else . end
              else
                .streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {"domainStrategy": $direct_ds}))
              end
            elif (.protocol == "wireguard") and ((.settings.peers // []) | length > 0) then
              (.settings.peers[0].endpoint // "") as $ep
              | ($ep | startswith("[")) as $ep_v6
              | ($ep | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:[0-9]+$")) as $ep_v4
              | (($ep | split(":") | last) // "2408") as $p_raw
              | (if ($p_raw | test("^[0-9]+$")) then $p_raw else "2408" end) as $ep_port
              | if ($ep_v6 and $hv6 == 0 and $hv4 == 1) then
                  .settings.peers[0].endpoint = ("162.159.192.1:" + $ep_port)
                elif ($ep_v4 and $hv4 == 0 and $hv6 == 1) then
                  .settings.peers[0].endpoint = ("[2606:4700:d0::a29f:c001]:" + $ep_port)
                else . end
            else . end
          )
        | (([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("auto-ipstack-"))] | length) > 0) as $had_prev_auto
        | .routing.rules = [(.routing.rules // [])[] | select(((.ruleTag // "") | startswith("auto-ipstack-")) | not)]
        | (if ($had_prev_auto and ($hv4 == 1 and $hv6 == 1) and ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ([(.routing.rules // [])[] | select((.ip // null) != null and .ip != ["geoip:private"])] | length == 0)) then
             .routing.domainStrategy = "AsIs"
           else . end)
        | if ($hv4 == 0 and $hv6 == 1 and $has_w4) then
            .routing.rules = (
              reduce (.routing.rules // [])[] as $r ([];
                if ($r.outboundTag == "direct") and (($r.ip // null) | type == "array") then
                  ([$r.ip[] | select(is_pure_v4_cidr)]) as $v4s
                  | ([$r.ip[] | select(is_pure_v4_cidr | not)]) as $rest
                  | if ($v4s | length) == 0 then . + [$r]
                    elif ($rest | length) == 0 then . + [($r | .outboundTag = "warp-ipv4-out")]
                    else . + [($r | .ip = $rest), ($r | .outboundTag = "warp-ipv4-out" | .ip = $v4s)] end
                else . + [$r] end
              )
            )
          elif ($hv4 == 1 and $hv6 == 0 and $has_w6) then
            .routing.rules = (
              reduce (.routing.rules // [])[] as $r ([];
                if ($r.outboundTag == "direct") and (($r.ip // null) | type == "array") then
                  ([$r.ip[] | select(is_pure_v6_cidr)]) as $v6s
                  | ([$r.ip[] | select(is_pure_v6_cidr | not)]) as $rest
                  | if ($v6s | length) == 0 then . + [$r]
                    elif ($rest | length) == 0 then . + [($r | .outboundTag = "warp-ipv6-out")]
                    else . + [($r | .ip = $rest), ($r | .outboundTag = "warp-ipv6-out" | .ip = $v6s)] end
                else . + [$r] end
              )
            )
          else . end
        | if has_non_direct_catchall then
            .routing.rules |= map(select(is_direct_catchall | not))
          elif ($hv4 == 0 and $hv6 == 1 and $has_w4) then
            (if ((.routing.domainStrategy // "AsIs") == "AsIs") then .routing.domainStrategy = "IPIfNonMatch" else . end)
            | .routing.rules |= map(select(is_direct_catchall | not))
            | .routing.rules += [
                {"type":"field","ruleTag":"auto-ipstack-direct","outboundTag":"direct","ip":["::/0"]},
                {"type":"field","ruleTag":"auto-ipstack-warp","outboundTag":"warp-ipv4-out","ip":["0.0.0.0/0"]}
              ]
          elif ($hv4 == 1 and $hv6 == 0 and $has_w6) then
            (if ((.routing.domainStrategy // "AsIs") == "AsIs") then .routing.domainStrategy = "IPIfNonMatch" else . end)
            | .routing.rules |= map(select(is_direct_catchall | not))
            | .routing.rules += [
                {"type":"field","ruleTag":"auto-ipstack-direct","outboundTag":"direct","ip":["0.0.0.0/0"]},
                {"type":"field","ruleTag":"auto-ipstack-warp","outboundTag":"warp-ipv6-out","ip":["::/0"]}
              ]
          else
            if ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
              .routing.rules |= map(select(is_direct_catchall | not))
            elif ((.routing.domainStrategy // "AsIs") == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(is_direct_catchall)] | length == 0) then
              .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
            else . end
          end
    '
    if route_apply_jq "$jq_prog" --argjson hv4 "$host_v4" --argjson hv6 "$host_v6" --arg listen_addr "$listen_addr" --argjson dns_servers "$dns_json"; then
        if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            echo -e "${GREEN}✅ 已按【纯 IPv6 单栈】完成校准：direct=UseIPv6 + 纯 IPv4 站点/IP 自动经 WARP IPv4 兜底访问！${PLAIN}"
        elif [ "$host_v4" -eq 1 ] && [ "$host_v6" -eq 0 ]; then
            echo -e "${GREEN}✅ 已按【纯 IPv4 单栈】完成校准：direct=UseIPv4 + 纯 IPv6 目标自动经 WARP IPv6 兜底访问！${PLAIN}"
        else
            echo -e "${GREEN}✅ 已按【IPv4 + IPv6 双栈】完成校准：direct=UseIP 原生双栈直连（已移除单栈绕行兜底）！${PLAIN}"
        fi
        route_list
    fi
}

manage_routes() {
    local action="${1:-}"
    [ $# -gt 0 ] && shift
    case "$action" in
        list|ls|show)
            route_list
            ;;
        add)
            route_add "$@"
            ;;
        combo|and)
            route_combo "$@"
            ;;
        del|rm|remove|delete)
            route_del "$@"
            ;;
        move|mv|order)
            route_move "$@"
            ;;
        strategy|dns)
            route_set_strategy "${1:-}"
            ;;
        stack|adapt|adapt-stack|ip-stack)
            route_adapt_stack "${1:-auto}"
            ;;
        "")
            while true; do
                echo ""
                route_list || true
                local cur_st
                cur_st=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
                echo ""
                echo -e "${CYAN}分流路由管理 (支持 域名/URL/IP/CIDR/GeoIP/GeoSite/端口/协议/入站/组合):${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 添加分流规则 -> WARP IPv6优先/回退IPv4 (${CYAN}warp-v6v4-out${PLAIN}，推荐泛规则/Google)"
                echo -e "  ${GREEN}2.${PLAIN} 添加分流规则 -> WARP 严格纯 IPv6       (${CYAN}warp-ipv6-out${PLAIN}，推荐 AI 防风控)"
                echo -e "  ${GREEN}3.${PLAIN} 添加分流规则 -> WARP 严格纯 IPv4       (${CYAN}warp-ipv4-out${PLAIN})"
                echo -e "  ${GREEN}4.${PLAIN} 添加分流规则 -> VPS 直连               (${CYAN}direct${PLAIN})"
                echo -e "  ${GREEN}5.${PLAIN} 添加屏蔽规则 -> 拦截黑洞               (${CYAN}block${PLAIN}，如广告/BT)"
                echo -e "  ${GREEN}6.${PLAIN} 添加组合条件规则 (多条件 AND，如 net:udp port:443 屏蔽 QUIC)"
                echo -e "  ${GREEN}7.${PLAIN} 移除分流规则（支持序号/规则内容）"
                echo -e "  ${GREEN}8.${PLAIN} 切换域名解析策略 (当前: ${YELLOW}${cur_st}${PLAIN})"
                echo -e "  ${GREEN}9.${PLAIN} 调整分流规则优先级顺序 (move)"
                echo -e "  ${GREEN}10.${PLAIN} 按当前 VPS IPv4/IPv6 单双栈自适应校准 DNS、直连策略与兜底分流 (stack)"
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local choice=""
                read_tty -p "请选择 [0-10]: " choice || return 0
                choice=$(echo "$choice" | tr -d ' \t\r\n')
                case "$choice" in
                    1) route_add "v6v4" || true ;;
                    2) route_add "v6" || true ;;
                    3) route_add "v4" || true ;;
                    4) route_add "direct" || true ;;
                    5) route_add "block" || true ;;
                    6) route_combo || true ;;
                    7) route_del || true ;;
                    8) route_set_strategy || true ;;
                    9) route_move || true ;;
                    10) route_adapt_stack "auto" || true ;;
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            echo "用法:"
            echo "  xm route list                                          查看出站、解析策略与所有分流规则"
            echo "  xm route add <v6v4|v6|v4|direct|block> <规则...>       添加独立条件 (如: geosite:google 1.2.3.4 geoip:cn)"
            echo "  xm route combo <v6v4|v6|v4|direct|block> <条件...>     添加组合条件 AND 规则 (如: block net:udp port:443)"
            echo "  xm route del [出口] <规则...|rule:序号>                移除分流规则 (支持 rule:2 / 域名 / IP / port:443)"
            echo "  xm route move <原序号> <目标序号>                      调整规则匹配优先级顺序"
            echo "  xm route strategy <AsIs|IPIfNonMatch|IPOnDemand>       切换 routing.domainStrategy"
            echo "  xm route stack [auto|v4|v6|dual]                       按宿主机单栈/双栈自适应校准直连策略与 WARP 兜底"
            return 1
            ;;
    esac
}

save_geo_cron_state() {
    local disabled="${1:-0}"
    mkdir -p /etc/xray 2>/dev/null || true
    cat > "$GEO_CRON_CONF" 2>/dev/null << EOF || true
GEO_CRON_DISABLED="${disabled}"
EOF
    chmod 600 "$GEO_CRON_CONF" 2>/dev/null || true
}

is_geo_schedule_active() {
    if is_systemd; then
        [ -f "$GEO_TIMER" ] && systemctl is-enabled --quiet xray-geo-update.timer 2>/dev/null && return 0
    else
        if command -v crontab >/dev/null 2>&1; then
            crontab -l 2>/dev/null | grep -qF "$GEO_CRON_TAG" && return 0
        fi
    fi
    return 1
}

apply_geo_schedule() {
    local on_cal="$1"
    local cron_expr="$2"
    local desc="${3:-$on_cal}"

    if is_systemd; then
        if command -v systemd-analyze >/dev/null 2>&1; then
            if ! systemd-analyze calendar "$on_cal" >/dev/null 2>&1; then
                echo -e "${RED}❌ 无效的 Systemd OnCalendar 时间表达式: ${on_cal}${PLAIN}"
                echo -e "${YELLOW}💡 示例: '*-*-* 23:00:00' (每天23:00) 或 'Mon *-*-* 23:00:00' (每周一23:00)${PLAIN}"
                return 1
            fi
        fi
        cat > "$GEO_SERVICE" << SERVICE
[Unit]
Description=Xray Geosite & GeoIP Auto-Update (Loyalsoldier/v2ray-rules-dat)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/xm update-geo
SERVICE
        cat > "$GEO_TIMER" << TIMER
[Unit]
Description=Scheduled Xray Geosite & GeoIP Auto-Update Timer

[Timer]
OnCalendar=${on_cal}
RandomizedDelaySec=900
Persistent=true

[Install]
WantedBy=timers.target
TIMER
        systemctl daemon-reload
        systemctl enable --now xray-geo-update.timer
        save_geo_cron_state 0
        echo -e "${GREEN}✅ 已开启规则库定时自动更新: ${desc} (OnCalendar: ${on_cal})${PLAIN}"
        systemctl list-timers xray-geo-update.timer --no-pager 2>/dev/null || true
    else
        if [ -z "$cron_expr" ]; then
            echo -e "${RED}❌ 容器环境仅支持标准 5 段 Cron 表达式 (如 '0 23 * * *' 或 '0 23 * * 1')！${PLAIN}"
            return 1
        fi
        if ! command -v crontab >/dev/null 2>&1; then
            echo -e "${CYAN}>>> 正在安装 cron 以支持容器内定时更新...${PLAIN}"
            if command -v apt-get >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cron >/dev/null 2>&1 || true
            elif command -v apk >/dev/null 2>&1; then
                apk add --no-cache dcron >/dev/null 2>&1 || true
            elif command -v dnf >/dev/null 2>&1; then
                dnf install -y cronie >/dev/null 2>&1 || true
            elif command -v yum >/dev/null 2>&1; then
                yum install -y cronie >/dev/null 2>&1 || true
            fi
        fi
        if ! command -v crontab >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前环境缺少 crontab，无法配置定时任务！${PLAIN}"
            return 1
        fi
        local existing
        existing=$(crontab -l 2>/dev/null | grep -vF "$GEO_CRON_TAG" || true)
        {
            [ -n "$existing" ] && printf '%s\n' "$existing"
            echo "${cron_expr} /usr/local/bin/xm update-geo >> ${GEO_LOG} 2>&1 ${GEO_CRON_TAG}"
        } | crontab -
        pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1 || cron >/dev/null 2>&1 || crond >/dev/null 2>&1 || true
        save_geo_cron_state 0
        echo -e "${GREEN}✅ 已设置规则库 Crontab 定时更新: ${desc} (${cron_expr})${PLAIN}"
        echo -e "  💡 请注意无 Systemd 容器内需确保 cron/crond 后台运行。"
    fi
}

disable_geo_schedule() {
    local quiet="${1:-0}"
    if is_systemd; then
        systemctl stop xray-geo-update.timer 2>/dev/null || true
        systemctl disable xray-geo-update.timer 2>/dev/null || true
        if [ -f "$GEO_TIMER" ] || [ -f "$GEO_SERVICE" ]; then
            rm -f "$GEO_TIMER" "$GEO_SERVICE"
            systemctl daemon-reload 2>/dev/null || true
        fi
    fi
    if command -v crontab >/dev/null 2>&1; then
        local existing
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -qF "$GEO_CRON_TAG"; then
            local filtered
            filtered=$(echo "$existing" | grep -vF "$GEO_CRON_TAG" || true)
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab -
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    if [ "$quiet" != "1" ]; then
        save_geo_cron_state 1
        echo -e "${YELLOW}⏸️ 已关闭 geosite/geoip 规则库定时自动更新！${PLAIN}"
    fi
    return 0
}

ensure_default_geo_schedule() {
    if is_geo_schedule_active; then
        echo -e "${CYAN}ℹ️ 已保留现有 geosite/geoip 定时更新计划: $(geo_cron_status_str)（如需修改请执行 xm geo-cron）${PLAIN}"
        return 0
    fi
    local saved_dis=""
    if [ -f "$GEO_CRON_CONF" ]; then
        saved_dis=$(grep -E '^GEO_CRON_DISABLED=' "$GEO_CRON_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if [ "$saved_dis" = "1" ]; then
        echo -e "${CYAN}ℹ️ 检测到已手动关闭 geosite/geoip 定时自动更新，保持关闭状态（如需开启请执行 xm geo-cron）${PLAIN}"
        return 0
    fi
    echo -e "${CYAN}>>> 正在配置默认规则库自动更新（每天 ${GEO_DEFAULT_HOUR}:00 自动更新 geosite/geoip，可通过 xm geo-cron 修改）...${PLAIN}"
    set_geo_schedule_cli daily "$GEO_DEFAULT_HOUR"
}

geo_status_view() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}        geosite / geoip 规则库状态信息            ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "  规则来源     : ${CYAN}${GEO_REPO_URL}${PLAIN}"
    echo -e "  定时更新状态 : ${CYAN}$(geo_cron_status_str)${PLAIN}"
    local f
    for f in geosite.dat geoip.dat; do
        if [ -f "${XRAY_ASSET_DIR}/${f}" ]; then
            local sz dt sha
            sz=$(ls -lh "${XRAY_ASSET_DIR}/${f}" | awk '{print $5}')
            dt=$(date -r "${XRAY_ASSET_DIR}/${f}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || stat -c '%y' "${XRAY_ASSET_DIR}/${f}" 2>/dev/null | cut -d'.' -f1)
            sha=$(compute_sha256 "${XRAY_ASSET_DIR}/${f}" | cut -c1-12)
            echo -e "  ${f}  : ${GREEN}${sz}${PLAIN} (更新于 ${dt}, sha256:${sha}...)"
        else
            echo -e "  ${f}  : ${RED}未安装${PLAIN}"
        fi
    done
    if is_systemd && [ -f "$GEO_TIMER" ]; then
        echo -e "\n${CYAN}>>> Systemd 定时器详情:${PLAIN}"
        systemctl list-timers xray-geo-update.timer --no-pager 2>/dev/null || true
        echo -e "\n${CYAN}>>> 最近一次自动更新日志:${PLAIN}"
        journalctl -u xray-geo-update -n 10 --no-pager 2>/dev/null || true
    elif [ -f "$GEO_LOG" ]; then
        echo -e "\n${CYAN}>>> 最近自动更新日志 (${GEO_LOG}):${PLAIN}"
        tail -n 10 "$GEO_LOG" 2>/dev/null || true
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

set_geo_schedule_cli() {
    local mode="${1:-}"
    local arg2="${2:-}"
    local arg3="${3:-}"

    if [ -z "$mode" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}      设置 geosite/geoip 规则库定时自动更新       ${PLAIN}"
        echo -e "      当前状态: ${CYAN}$(geo_cron_status_str)${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 每天自动更新 (默认 ${GEO_DEFAULT_HOUR}:00) [系统默认]"
        echo -e " ${GREEN}2.${PLAIN} 每周自动更新 (默认每周一 ${GEO_DEFAULT_HOUR}:00)"
        echo -e " ${GREEN}3.${PLAIN} 每 N 天自动更新 (自定义天数 1-30 与小时)"
        echo -e " ${GREEN}4.${PLAIN} 自定义 Cron / OnCalendar 表达式"
        echo -e " ${RED}5.${PLAIN} 关闭定时自动更新"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c h d expr
        read_tty -p "请输入选项 [0-5]: " c || return 1
        case "$c" in
            1)
                read_tty -p "请输入每日执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli daily "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            2)
                read_tty -p "请输入每周一执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli weekly "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            3)
                read_tty -p "请输入更新间隔天数 [1-30, 默认 3]: " d || return 1
                read_tty -p "请输入执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli days "${d:-3}" "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            4)
                echo -e "${YELLOW}示例: 5段Cron '0 23 * * *' / '30 3 * * 1'，或 Systemd OnCalendar '*-*-* 23:00:00'${PLAIN}"
                read_tty -p "请输入表达式: " expr || return 1
                set_geo_schedule_cli custom "$expr"
                ;;
            5) disable_geo_schedule ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
        return $?
    fi

    local hh
    case "$mode" in
        ensure-default|init-default)
            ensure_default_geo_schedule
            ;;
        status)
            geo_status_view
            ;;
        off|disable|stop)
            disable_geo_schedule
            ;;
        daily)
            local hour="${arg2:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$((10#$hour))")
            apply_geo_schedule "*-*-* ${hh}:00:00" "0 ${hour} * * *" "每天 ${hh}:00"
            ;;
        weekly)
            local hour="${arg2:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$((10#$hour))")
            apply_geo_schedule "Mon *-*-* ${hh}:00:00" "0 ${hour} * * 1" "每周一 ${hh}:00"
            ;;
        days)
            local days="${arg2:-3}"
            local hour="${arg3:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$days" =~ ^[0-9]+$ ]] || [ "$days" -lt 1 ] || [ "$days" -gt 30 ]; then
                echo -e "${RED}❌ 天数必须是 1-30 之间的整数！${PLAIN}"; return 1
            fi
            if [[ ! "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$((10#$hour))")
            if [ "$days" -eq 1 ]; then
                apply_geo_schedule "*-*-* ${hh}:00:00" "0 ${hour} * * *" "每天 ${hh}:00"
            else
                apply_geo_schedule "*-*-1/${days} ${hh}:00:00" "0 ${hour} */${days} * *" "每 ${days} 天 ${hh}:00"
            fi
            ;;
        custom)
            local expr="${arg2:-}"
            [ -z "$expr" ] && { echo -e "${RED}❌ 表达式不能为空！${PLAIN}"; return 1; }
            local nf
            nf=$(echo "$expr" | awk '{print NF}')
            if [ "$nf" -eq 5 ] && [[ "$expr" =~ ^[0-9*/,-]+[[:space:]] ]]; then
                if is_systemd; then
                    local converted
                    if converted=$(convert_cron_to_oncalendar "$expr"); then
                        apply_geo_schedule "$converted" "$expr" "自定义 (${expr})"
                    else
                        echo -e "${RED}❌ Systemd 仅支持简单 5 段 Cron 自动转换，复杂周期请直接传 OnCalendar 表达式 (如 'Mon,Thu *-*-* 23:00:00')！${PLAIN}"
                        return 1
                    fi
                else
                    apply_geo_schedule "" "$expr" "自定义 (${expr})"
                fi
            else
                if is_systemd; then
                    apply_geo_schedule "$expr" "" "自定义 (${expr})"
                else
                    echo -e "${RED}❌ 容器环境不支持 Systemd OnCalendar 格式，请输入 5 段 Cron (如 '0 23 * * *')！${PLAIN}"
                    return 1
                fi
            fi
            ;;
        *)
            echo "用法: xm geo-cron [daily [小时]|weekly [小时]|days <1-30> [小时]|custom <表达式>|status|off]"
            return 1
            ;;
    esac
}

manage_geo() {
    local sub="${1:-}"
    if [ -z "$sub" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}      geosite / geoip 规则库更新与定时管理        ${PLAIN}"
        echo -e "      规则来源: ${CYAN}${GEO_REPO_URL}${PLAIN}"
        echo -e "      定时状态: ${CYAN}$(geo_cron_status_str)${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 立即检查并更新规则库 (update-geo)"
        echo -e " ${GREEN}2.${PLAIN} 设置 / 修改定时自动更新 (geo-cron)"
        echo -e " ${GREEN}3.${PLAIN} 查看规则库版本与定时器日志 (status)"
        echo -e " ${RED}4.${PLAIN} 关闭定时自动更新 (off)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c
        read_tty -p "请输入选项 [0-4]: " c || return 1
        case "$c" in
            1) upgrade_geo ;;
            2) set_geo_schedule_cli ;;
            3) geo_status_view ;;
            4) disable_geo_schedule ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
        return $?
    fi
    case "$sub" in
        update|now) upgrade_geo ;;
        cron|schedule|timer) shift; set_geo_schedule_cli "$@" ;;
        status) geo_status_view ;;
        off|disable) disable_geo_schedule ;;
        *) echo "用法: xm geo [update|cron|status|off]"; return 1 ;;
    esac
}

test_config() {
    echo -e "${CYAN}>>> 正在测试配置文件语法合法性...${PLAIN}"
    XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG"
}

# 网络缓冲区 / 延迟调优（随 xm bbr 一并应用）
#   - rmem_max / wmem_max / tcp_rmem|wmem 上限：≥16MB（QUIC/Hysteria2 的 quic-go 需约 7MB UDP 缓冲，高 RTT 大带宽 TCP 也受益）
#   - tcp_fastopen=3：客户端+服务端均启用 TFO，省一次握手往返
#   - tcp_notsent_lowat=131072：限制未发送队列堆积，降低多路复用下的排队延迟
# 只"调高不调低"：系统现有值已更大时保持不变；容器内不可写的参数自动跳过。
apply_net_tuning() {
    local conf="/etc/sysctl.d/99-xray-tune.conf"
    local target=16777216 lowat=131072
    local key cur val min def max tmp
    local -a lines=()

    mkdir -p /etc/sysctl.d 2>/dev/null || true

    for key in net.core.rmem_max net.core.wmem_max; do
        [ -e "/proc/sys/${key//.//}" ] || continue
        cur=$(sysctl -n "$key" 2>/dev/null || echo 0)
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        [ "$cur" -lt "$target" ] && cur=$target
        lines+=("$key = $cur")
    done

    for key in net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do
        [ -e "/proc/sys/${key//.//}" ] || continue
        val=$(sysctl -n "$key" 2>/dev/null || true)
        read -r min def max <<< "$val"
        [[ "$min" =~ ^[0-9]+$ && "$def" =~ ^[0-9]+$ && "$max" =~ ^[0-9]+$ ]] || continue
        [ "$max" -lt "$target" ] && max=$target
        lines+=("$key = $min $def $max")
    done

    if [ -e /proc/sys/net/ipv4/tcp_fastopen ]; then
        lines+=("net.ipv4.tcp_fastopen = 3")
    fi
    if [ -e /proc/sys/net/ipv4/tcp_notsent_lowat ]; then
        lines+=("net.ipv4.tcp_notsent_lowat = $lowat")
    fi

    if [ "${#lines[@]}" -eq 0 ]; then
        echo -e "${YELLOW}⚠️ 当前环境不支持写入网络内核参数（可能为受限容器），已跳过缓冲区/TFO 调优。${PLAIN}"
        return 0
    fi

    tmp=$(mktemp)
    {
        echo "# Generated by xm bbr (xray-xhttp-warp): network buffer / latency tuning"
        printf '%s\n' "${lines[@]}"
    } > "$tmp"
    install -m 0644 "$tmp" "$conf" 2>/dev/null || cp -f "$tmp" "$conf" 2>/dev/null || true
    rm -f "$tmp"

    sysctl -p "$conf" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true

    echo -e "${CYAN}>>> 网络调优已写入 ${conf}，当前生效值：${PLAIN}"
    for key in net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_fastopen net.ipv4.tcp_notsent_lowat; do
        [ -e "/proc/sys/${key//.//}" ] || continue
        printf '    %-28s %s\n' "$key" "$(sysctl -n "$key" 2>/dev/null | tr '\t' ' ')"
    done
    cur=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    if [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -lt 7340032 ]; then
        echo -e "${YELLOW}⚠️ rmem_max 未达到 7MB，可能受宿主机/容器限制；QUIC(H3/Hy2) 节点可能出现缓冲区不足警告。${PLAIN}"
    else
        echo -e "${GREEN}✅ UDP/TCP 缓冲区、TFO 与 notsent_lowat 调优已生效${PLAIN}"
    fi
}

enable_bbr() {
    echo -e "${CYAN}>>> 正在检查并开启系统 TCP BBR + fq 加速与网络参数调优...${PLAIN}"
    local current_cc current_qdisc new_cc new_qdisc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
    if [ "$current_cc" = "bbr" ] && [ "$current_qdisc" = "fq" ] && [ -f /etc/sysctl.d/99-bbr.conf ]; then
        echo -e "${GREEN}✅ 系统已启用 BBR + fq 加速！当前算法：${current_cc} (队列: ${current_qdisc})${PLAIN}"
        apply_net_tuning
        return 0
    fi

    modprobe tcp_bbr 2>/dev/null || true
    mkdir -p /etc/sysctl.d 2>/dev/null || true
    if cat > /etc/sysctl.d/99-bbr.conf 2>/dev/null << 'BBRCONF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
BBRCONF
    then
        if [ -f /etc/sysctl.conf ]; then
            sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf 2>/dev/null || true
            sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf 2>/dev/null || true
        fi
        sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
    fi

    new_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    new_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
    if [ "$new_cc" = "bbr" ]; then
        echo -e "${GREEN}🎉 成功开启 TCP BBR 加速！当前算法：${new_cc} (队列: ${new_qdisc})${PLAIN}"
    else
        echo -e "${YELLOW}⚠️ 已尝试写入配置，如容器受宿主机限制，BBR 需宿主机开启。${PLAIN}"
    fi
    apply_net_tuning
}

cleanup_autostart_hooks() {
    local rc tmp_rc
    for rc in /root/.bashrc /etc/profile; do
        [ -f "$rc" ] || continue
        tmp_rc=$(mktemp)
        awk '
            /# BEGIN \[xray-xhttp-warp\]/ { in_new=1; next }
            /# END \[xray-xhttp-warp\]/ { in_new=0; next }
            /# \[xray-xhttp-warp\] Container Autostart Hook/ { in_old=1; next }
            in_new { next }
            in_old {
                if ($0 ~ /^fi[[:space:]]*$/) { in_old=0 }
                next
            }
            { print }
        ' "$rc" > "$tmp_rc" && cat "$tmp_rc" > "$rc"
        rm -f "$tmp_rc"
    done
    if command -v crontab >/dev/null 2>&1; then
        local existing filtered
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -qF "# xray-xhttp-warp-autostart"; then
            filtered=$(echo "$existing" | grep -vF "# xray-xhttp-warp-autostart" || true)
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab - 2>/dev/null || true
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    rm -f /etc/xray/container-watchdog.sh
}

uninstall_xray() {
    local auto_yes=0 purge_cert=0 keep_warp=0 _arg confirm=""
    for _arg in "$@"; do
        case "$_arg" in
            --yes|-y) auto_yes=1 ;;
            --purge-cert) purge_cert=1 ;;
            --keep-warp) keep_warp=1 ;;
        esac
    done

    if [ "$auto_yes" -ne 1 ]; then
        read_tty -p "⚠️ 确认要彻底卸载 Xray 及隧道服务与配置吗？(y/n): " confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            echo -e "${YELLOW}已取消卸载。${PLAIN}"
            return 0
        fi
    fi

    stop_xray
    hy2_hop_teardown
    disable_geo_schedule 1
    pkill -x xray 2>/dev/null || true
    pkill -x cloudflared 2>/dev/null || true
    if is_systemd; then
        systemctl disable xray 2>/dev/null || true
        systemctl disable cloudflared 2>/dev/null || true
        rm -f /etc/systemd/system/xray.service /etc/systemd/system/cloudflared.service
        systemctl daemon-reload
    fi
    cleanup_autostart_hooks
    if [ -d /etc/xray ]; then
        find /etc/xray -mindepth 1 -maxdepth 1 ! -name cert -exec rm -rf {} + 2>/dev/null || true
        rmdir /etc/xray 2>/dev/null || true
    fi
    rm -rf /usr/local/share/xray
    rm -f /usr/local/bin/xray /usr/local/bin/cloudflared \
          /usr/local/bin/xm /usr/bin/xm /usr/local/bin/xinfo \
          /var/log/xray.log /var/log/cloudflared.log "$GEO_LOG"
    [ -L /usr/local/bin/warp ] && rm -f /usr/local/bin/warp
    [ -L /usr/bin/warp ] && rm -f /usr/bin/warp

    if [ "$keep_warp" -ne 1 ]; then
        local has_warp=0
        if command -v warp-cli >/dev/null 2>&1 || [ -f /etc/systemd/system/warp-proxy-autoconnect.service ] || [ -d /var/lib/cloudflare-warp ]; then
            has_warp=1
        elif command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='${db:Status-Status}' cloudflare-warp 2>/dev/null | grep -q '^installed$'; then
            has_warp=1
        fi
        if [ "$has_warp" -eq 1 ]; then
            local purge_warp=1
            if [ "$auto_yes" -ne 1 ]; then
                local rm_warp=""
                read_tty -p "检测到 Cloudflare 官方 WARP 客户端 (warp-svc)，是否一并卸载清理？[Y/n]: " rm_warp || rm_warp="n"
                [[ "$rm_warp" == "n" || "$rm_warp" == "N" ]] && purge_warp=0
            fi
            if [ "$purge_warp" -eq 1 ]; then
                if command -v warp-cli >/dev/null 2>&1; then
                    warp-cli --accept-tos disconnect 2>/dev/null || true
                    warp-cli --accept-tos registration delete 2>/dev/null || true
                fi
                if is_systemd; then
                    systemctl stop warp-proxy-autoconnect.service warp-svc.service 2>/dev/null || true
                    systemctl disable warp-proxy-autoconnect.service warp-svc.service 2>/dev/null || true
                fi
                pkill -x warp-svc 2>/dev/null || true
                if command -v apt-get >/dev/null 2>&1; then
                    command -v apt-mark >/dev/null 2>&1 && apt-mark unhold cloudflare-warp >/dev/null 2>&1 || true
                    DEBIAN_FRONTEND=noninteractive apt-get purge -y cloudflare-warp 2>/dev/null || true
                    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y 2>/dev/null || true
                fi
                rm -f /etc/systemd/system/warp-proxy-autoconnect.service \
                      /etc/apt/sources.list.d/cloudflare-client.list \
                      /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
                rm -rf /var/lib/cloudflare-warp
                is_systemd && systemctl daemon-reload 2>/dev/null || true
                echo -e "${YELLOW}🗑️ 已一并卸载清理 Cloudflare WARP 服务与凭据。${PLAIN}"
            fi
        fi
    fi

    if [ -d /etc/xray/cert ] || [ -x /root/.acme.sh/acme.sh ] || [ -d /root/.acme.sh ]; then
        if [ "$auto_yes" -ne 1 ]; then
            local rm_cert=""
            read_tty -p "检测到 SSL 证书 (/etc/xray/cert) 或 acme.sh，是否一并卸载清理？[y/N] (默认回车保留，防重装限频): " rm_cert || rm_cert="n"
            [[ "$rm_cert" == "y" || "$rm_cert" == "Y" ]] && purge_cert=1
        fi
        if [ "$purge_cert" -eq 1 ]; then
            rm -rf /etc/xray/cert
            rmdir /etc/xray 2>/dev/null || true
            [ -x /root/.acme.sh/acme.sh ] && /root/.acme.sh/acme.sh --uninstall >/dev/null 2>&1 || true
            rm -rf /root/.acme.sh
            echo -e "${YELLOW}🗑️ 已一并卸载清理 SSL 证书与 acme.sh。${PLAIN}"
        elif [ "$auto_yes" -ne 1 ]; then
            echo -e "${CYAN}ℹ️ 已保留 SSL 证书 (/etc/xray/cert) 与 acme.sh 续期配置（下次安装可直接复用）。${PLAIN}"
        fi
    fi

    echo -e "${GREEN}✅ 服务及管理组件已彻底清理卸载干净！${PLAIN}"
    [ "$auto_yes" -eq 1 ] || exit 0
}

warp_print_help() {
    echo "=================================================="
    echo "       Cloudflare WARP 管理 (已集成至 xm warp)    "
    echo "=================================================="
    echo "xm warp               打开交互式 WARP 管理菜单"
    echo "xm warp status        查看当前连接状态 (兼容 warp status)"
    echo "xm warp test [端口]   测试 IPv4 & IPv6 出口 (兼容 warp test)"
    echo "xm warp info          查看注册信息与设备 ID"
    echo "xm warp start         启动连接 (connect)"
    echo "xm warp stop          断开连接 (disconnect)"
    echo "xm warp restart       重启连接"
    echo "xm warp port 40000    修改 SOCKS5 端口并同步 Xray 配置"
    echo "xm warp register      注册 WARP 客户端"
    echo "xm warp unregister    注销当前注册设备"
    echo "xm warp autostart on|off  开关开机自动连接服务"
    echo "xm warp logs [行数]   查看 warp-svc 后台日志"
    echo "xm warp update        无 GUI 精简升级官方 cloudflare-warp"
    echo "=================================================="
}

warp_detect_socks_port() {
    local custom="${1:-}" cli="${2:-}"
    if [ -n "$custom" ]; then
        echo "$custom"
        return 0
    fi
    local port=""
    if [ -n "$cli" ]; then
        port=$("$cli" --accept-tos settings 2>/dev/null | grep -iE 'WarpProxy on port|proxy port|local proxy port' | grep -oE '[0-9]+' | tail -n1 || true)
    fi
    if [ -z "$port" ] && [ -f "$CONFIG" ]; then
        port=$(grep -A6 '"socks-warp"' "$CONFIG" 2>/dev/null | grep -oE '"port"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+' | head -n1 || true)
    fi
    echo "${port:-40000}"
}

warp_sync_xray_socks_port() {
    local new_port="$1"
    [ -f "$CONFIG" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -e '.outbounds[]? | select(.tag == "socks-warp")' "$CONFIG" >/dev/null 2>&1 || return 0

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson p "$new_port" '
        .outbounds |= map(if .tag == "socks-warp" and (.settings.servers | length) > 0 then .settings.servers[0].port = $p else . end)
    ' "$CONFIG" > "$tmp_cfg"
    if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only
        echo -e "${GREEN}✅ 已同步更新 Xray socks-warp 出站端口为 ${new_port} 并重载服务。${PLAIN}"
    else
        rm -rf "$tmp_dir"
        echo -e "${YELLOW}⚠️ 同步更新 $CONFIG 失败，请手动检查端口配置。${PLAIN}"
    fi
}

warp_upgrade_pkg() {
    local cli="$1"
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统不支持 apt-get 更新！${PLAIN}"
        return 1
    fi
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local script_dir tmp_common="" rc=0
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    if [ -f "${script_dir}/common.sh" ]; then
        (
            . "${script_dir}/common.sh"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
    elif [ -f "${script_dir}/scripts/common.sh" ]; then
        (
            . "${script_dir}/scripts/common.sh"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
    else
        tmp_common=$(mktemp /tmp/xm-warp-common.XXXXXX.sh)
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/common.sh" -o "$tmp_common"; then
            rm -f "$tmp_common"
            echo -e "${RED}❌ 下载公共函数库 scripts/common.sh 失败！${PLAIN}"
            return 1
        fi
        (
            . "$tmp_common"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
        rm -f "$tmp_common"
    fi
    [ "$rc" -eq 0 ] || return "$rc"

    systemctl restart warp-svc 2>/dev/null || true
    for _i in $(seq 1 15); do
        "$cli" --accept-tos status >/dev/null 2>&1 && break
        sleep 1
    done
    "$cli" --accept-tos connect 2>/dev/null || true
}

warp_wg_decode_reserved() {
    local b64="$1"
    [ -z "$b64" ] && return 0
    local bytes
    bytes=$(printf '%s' "$b64" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true)
    set -- $bytes
    if [ "$#" -eq 3 ]; then
        echo "[${1}, ${2}, ${3}]"
    fi
}

warp_show_container_wireguard() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}    WARP 内置 WireGuard 出站状态 (容器/穿透模式)  ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '.outbounds[]? | select(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1; then
        local wg_ep wg_addrs wg_outs wg_rules
        wg_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "未知"' "$CONFIG" 2>/dev/null)
        wg_addrs=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | (.settings.address // []) | join(", ")][0]) // "未知"' "$CONFIG" 2>/dev/null)
        wg_outs=$(jq -r '[.outbounds[]? | select(.tag=="warp-ipv6-out" or .tag=="warp-v6v4-out" or .tag=="warp-ipv4-out") | "\(.tag)(\(.streamSettings.sockopt.domainStrategy // "AsIs"))"] | join(", ")' "$CONFIG" 2>/dev/null)
        wg_rules=$(jq -r '[(.routing.rules // [])[] | select(.outboundTag | startswith("warp-")) | "\(.outboundTag): \((.domain // .ip // ["custom"]) | join(","))"] | join(" | ")' "$CONFIG" 2>/dev/null)
        echo -e "  运行方式 : ${CYAN}Xray 内置用户态 WireGuard (noKernelTun)${PLAIN} — 免 warp-svc"
        echo -e "  隧道地址 : ${CYAN}${wg_addrs}${PLAIN}"
        echo -e "  Endpoint : ${CYAN}${wg_ep}${PLAIN}"
        echo -e "  可用出口 : ${GREEN}${wg_outs:-warp-out}${PLAIN}"
        echo -e "  当前分流 : ${YELLOW}${wg_rules:-未配置}${PLAIN}"
    else
        echo -e "  当前状态 : ${YELLOW}未启用内置 WireGuard WARP 出站${PLAIN}"
        echo -e "  启用方式 : 执行 ${GREEN}xm warp register${PLAIN} 可一键向 Cloudflare 注册并启用 WARP 分流！"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

warp_wg_test() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    local wg_out
    wg_out=$(jq -c '([.outbounds[]? | select(.protocol=="wireguard")][0]) // empty' "$CONFIG" 2>/dev/null || true)
    if [ -z "$wg_out" ]; then
        echo -e "${RED}❌ 当前配置未包含 WireGuard WARP 出站，请先执行 'xm warp register' 注册启用！${PLAIN}"
        return 1
    fi
    local ep
    ep=$(echo "$wg_out" | jq -r '.settings.peers[0].endpoint // "未知"')
    echo -e "${CYAN}>>> 正在启动轻量沙箱测试内置 WireGuard WARP (Endpoint: ${ep}) 双栈连通性...${PLAIN}"
    (
        set +e
        local tmp_dir tmp_cfg tmp_log tmp_pid="" p_test v4_out="" v6_out="" rc_test=0
        tmp_dir=$(mktemp -d /tmp/xm-wg-test.XXXXXX)
        tmp_cfg="${tmp_dir}/wg_test.json"
        tmp_log="${tmp_dir}/wg_test.log"
        _wg_test_cleanup() {
            if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                kill "$tmp_pid" 2>/dev/null || true
                wait "$tmp_pid" 2>/dev/null || true
            fi
            rm -rf "$tmp_dir"
        }
        trap _wg_test_cleanup EXIT

        p_test=$(ech_pick_free_local_port "")
        jq -cn --argjson p "$p_test" --argjson wg "$wg_out" '
            ($wg | .tag = "wg-test-out") as $wgo
            | {
                log: {loglevel: "warning"},
                inbounds: [{tag: "socks-in", listen: "127.0.0.1", port: $p, protocol: "socks", settings: {udp: true}}],
                outbounds: [$wgo],
                routing: {domainStrategy: "AsIs", rules: [{type: "field", inboundTag: ["socks-in"], outboundTag: "wg-test-out"}]}
              }
        ' > "$tmp_cfg"

        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            echo -e "${RED}❌ WireGuard 沙箱配置校验失败！${PLAIN}"
            exit 1
        fi
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
        tmp_pid=$!

        local _i
        for _i in $(seq 1 20); do
            kill -0 "$tmp_pid" 2>/dev/null || break
            if (command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${p_test}[[:space:]]") || \
               (command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${p_test}[[:space:]]"); then
                break
            fi
            sleep 0.15
        done

        echo "--- IPv4 检测 ---"
        v4_out=$(curl -fsS --connect-timeout 6 --max-time 10 -x "socks5h://127.0.0.1:${p_test}" "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | grep -E '^(ip|loc|warp)=' || true)
        if [ -n "$v4_out" ]; then
            echo "$v4_out"
        else
            echo -e "${YELLOW}IPv4 检测超时或未通${PLAIN}"
            rc_test=1
        fi

        echo "--- IPv6 检测 (AI 分流核心通道) ---"
        v6_out=$(curl -fsS --connect-timeout 6 --max-time 10 -x "socks5h://127.0.0.1:${p_test}" "https://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | grep -E '^(ip|loc|warp)=' || true)
        if [ -n "$v6_out" ]; then
            echo "$v6_out"
        else
            echo -e "${YELLOW}IPv6 检测超时或未通${PLAIN}"
            rc_test=1
        fi

        if [ -z "$v4_out" ] && [ -z "$v6_out" ]; then
            echo -e "${YELLOW}💡 提示: 若双栈均超时，常见原因是容器宿主机封禁了默认 UDP 2408 端口；可执行 'xm warp endpoint' 切换为 500 / 1701 / 4500 端口重试！${PLAIN}"
            exit 1
        fi
        exit "$rc_test"
    )
}

warp_wg_validate_endpoint() {
    local ep
    ep=$(echo "${1:-}" | tr -d ' \t\r\n"'\''')
    [ -n "$ep" ] || return 1
    local host="" port=""
    if [[ "$ep" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$ep" =~ ^([a-zA-Z0-9._-]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    echo "${host}:${port}"
}

warp_wg_set_endpoint() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    if ! jq -e '.outbounds[]? | select(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前配置未包含 WireGuard WARP 出站，请先执行 'xm warp register'！${PLAIN}"
        return 1
    fi
    local input_ep="${1:-}" chosen="" cur_ep
    cur_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "未知"' "$CONFIG" 2>/dev/null)

    if [ -n "$input_ep" ]; then
        if ! chosen=$(warp_wg_validate_endpoint "$input_ep"); then
            echo -e "${RED}❌ Endpoint 格式无效: ${input_ep}（示例: 162.159.192.1:500 或 [2606:4700:d0::a29f:c001]:2408）${PLAIN}"
            return 1
        fi
    else
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "当前 WireGuard Endpoint: ${CYAN}${cur_ep}${PLAIN}"
        echo -e "请选择 Cloudflare WARP 官方接入点 (UDP 2408 被阻断时推荐切 500/1701/4500)："
        echo -e "  ${GREEN}1.${PLAIN} 162.159.192.1:2408                 ${CYAN}[IPv4 默认端口]${PLAIN}"
        echo -e "  ${GREEN}2.${PLAIN} 162.159.192.1:500                  ${CYAN}[IPv4 防封推荐 - IKEv2 端口]${PLAIN}"
        echo -e "  ${GREEN}3.${PLAIN} 162.159.192.1:1701                 ${CYAN}[IPv4 备选 - L2TP 端口]${PLAIN}"
        echo -e "  ${GREEN}4.${PLAIN} 162.159.192.1:4500                 ${CYAN}[IPv4 备选 - NAT-T 端口]${PLAIN}"
        echo -e "  ${GREEN}5.${PLAIN} [2606:4700:d0::a29f:c001]:2408     ${CYAN}[纯 IPv6 容器默认]${PLAIN}"
        echo -e "  ${GREEN}6.${PLAIN} [2606:4700:d0::a29f:c001]:500      ${CYAN}[纯 IPv6 容器 500 端口]${PLAIN}"
        echo -e "  ${GREEN}7.${PLAIN} 手动输入自定义优选 WARP Endpoint (IP:端口 或 域名:端口)"
        echo -e "  ${GREEN}0.${PLAIN} 取消"
        local c="" raw_ep=""
        read_tty -p "请选择 [0-7，默认 2]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        [ -z "$c" ] && c="2"
        case "$c" in
            1) chosen="162.159.192.1:2408" ;;
            2) chosen="162.159.192.1:500" ;;
            3) chosen="162.159.192.1:1701" ;;
            4) chosen="162.159.192.1:4500" ;;
            5) chosen="[2606:4700:d0::a29f:c001]:2408" ;;
            6) chosen="[2606:4700:d0::a29f:c001]:500" ;;
            7)
                read_tty -p "请输入 Endpoint (如 162.159.193.10:2408): " raw_ep || return 0
                if ! chosen=$(warp_wg_validate_endpoint "$raw_ep"); then
                    echo -e "${RED}❌ Endpoint 格式无效！${PLAIN}"
                    return 1
                fi
                ;;
            0) return 0 ;;
            *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
        esac
    fi

    if route_apply_jq '(.outbounds // []) |= map(if .protocol == "wireguard" and (.settings.peers | length) > 0 then .settings.peers[0].endpoint = $ep else . end)' --arg ep "$chosen"; then
        if [ -f "$WARP_CACHE_FILE" ]; then
            local tmp_cache
            tmp_cache=$(mktemp)
            if [[ "$chosen" == \[* ]]; then
                jq --arg ep "$chosen" '.endpoint_v6 = $ep' "$WARP_CACHE_FILE" > "$tmp_cache" 2>/dev/null && chmod 600 "$tmp_cache" && mv -f "$tmp_cache" "$WARP_CACHE_FILE" || rm -f "$tmp_cache"
            else
                jq --arg ep "$chosen" '.endpoint_v4 = $ep' "$WARP_CACHE_FILE" > "$tmp_cache" 2>/dev/null && chmod 600 "$tmp_cache" && mv -f "$tmp_cache" "$WARP_CACHE_FILE" || rm -f "$tmp_cache"
            fi
        fi
        echo -e "${GREEN}✅ WireGuard Endpoint 已切换为 ${chosen} 并重载 Xray！可执行 'xm warp test' 验证连通性。${PLAIN}"
    fi
}

warp_wg_register() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    [ -x "$XRAY_BIN" ] || { echo -e "${RED}❌ 未找到 Xray 内核 ($XRAY_BIN)！${PLAIN}"; return 1; }

    echo -e "${CYAN}>>> 正在生成 Curve25519 密钥对并向 Cloudflare 官方接口申请新 WARP WireGuard 凭据...${PLAIN}"
    local wg_out priv_key pub_key install_id tos payload resp
    wg_out=$("$XRAY_BIN" wg 2>/dev/null || true)
    priv_key=$(echo "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d '\r')
    pub_key=$(echo "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d '\r')
    if [ -z "$priv_key" ] || [ -z "$pub_key" ]; then
        echo -e "${RED}❌ 调用 'xray wg' 生成密钥对失败！${PLAIN}"
        return 1
    fi

    install_id=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 22)
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)
    payload=$(jq -n --arg key "$pub_key" --arg iid "$install_id" --arg fcm "${install_id}:APA91b${install_id}" --arg tos "$tos" \
        '{key:$key, install_id:$iid, fcm_token:$fcm, warp_enabled:true, tos:$tos, type:"Android", locale:"en_US"}')

    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)
    if [ -z "$resp" ]; then
        echo -e "${RED}❌ 请求 Cloudflare 官方注册接口失败，请检查容器出站网络！${PLAIN}"
        return 1
    fi

    local v4 v6 srv_pub ep4 ep6 cid res_json
    v4=$(echo "$resp" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
    v6=$(echo "$resp" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
    srv_pub=$(echo "$resp" | jq -r '.config.peers[0].public_key // empty' 2>/dev/null || true)
    ep4=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v4 // empty' 2>/dev/null || true)
    ep6=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v6 // empty' 2>/dev/null || true)
    cid=$(echo "$resp" | jq -r '.config.client_id // empty' 2>/dev/null || true)

    [ -z "$srv_pub" ] && srv_pub="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    [ -z "$v4" ] && v4="172.16.0.2"
    if [[ "$v6" != *:* ]]; then
        echo -e "${RED}❌ 注册响应未返回有效 WARP IPv6 地址！${PLAIN}"
        return 1
    fi
    if [ -n "$ep4" ]; then
        ep4="${ep4%:0}"
        [[ "$ep4" == *:* ]] || ep4="${ep4}:2408"
    else
        ep4="162.159.192.1:2408"
    fi
    if [ -n "$ep6" ]; then
        ep6="${ep6%:0}"
        [[ "$ep6" == \[* ]] || ep6="[${ep6}]:2408"
        [[ "$ep6" == *]:* ]] || ep6="${ep6}:2408"
    else
        ep6="[2606:4700:d0::a29f:c001]:2408"
    fi
    res_json=$(warp_wg_decode_reserved "$cid")
    [ -z "$res_json" ] && res_json="null"

    mkdir -p "$(dirname "$WARP_CACHE_FILE")"
    (
        umask 077
        jq -n --arg sk "$priv_key" --arg v4 "$v4" --arg v6 "$v6" --arg pk "$srv_pub" --arg ep4 "$ep4" --arg ep6 "$ep6" --arg cid "$cid" \
            '{secret_key:$sk, v4:$v4, v6:$v6, public_key:$pk, endpoint_v4:$ep4, endpoint_v6:$ep6, client_id:$cid}' > "$WARP_CACHE_FILE"
    )
    chmod 600 "$WARP_CACHE_FILE"

    local host_v4 host_v6 chosen_ep cur_ep
    read -r host_v4 host_v6 <<< "$(xm_detect_host_ip_stack)"
    cur_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null || true)
    if [ -n "$cur_ep" ]; then
        local cur_is_v6=0 cur_is_v4=0 cur_port="${cur_ep##*:}"
        [[ "$cur_ep" == \[* ]] && cur_is_v6=1
        [[ "$cur_ep" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] && cur_is_v4=1
        [[ "$cur_port" =~ ^[0-9]+$ ]] || cur_port="2408"
        if [ "$cur_is_v6" -eq 1 ] && [ "$host_v6" -eq 0 ] && [ "$host_v4" -eq 1 ]; then
            chosen_ep="${ep4%:*}:${cur_port}"
        elif [ "$cur_is_v4" -eq 1 ] && [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            chosen_ep="${ep6%:*}:${cur_port}"
        else
            chosen_ep="$cur_ep"
        fi
    elif [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
        chosen_ep="$ep6"
    else
        chosen_ep="$ep4"
    fi

    local wg_obj jq_prog
    wg_obj=$(jq -cn --arg sk "$priv_key" --arg v4 "${v4}/32" --arg v6 "${v6}/128" --arg pk "$srv_pub" --arg ep "$chosen_ep" --argjson res "$res_json" '
        {
            tag: "warp-out",
            protocol: "wireguard",
            settings: (
                {
                    noKernelTun: true,
                    secretKey: $sk,
                    address: [$v4, $v6],
                    peers: [{publicKey: $pk, endpoint: $ep, keepAlive: 25}],
                    mtu: 1280
                } + (if $res != null then {reserved: $res} else {} end)
            )
        }
    ')
    jq_prog=$(
        cat << 'JQ'
    (([.outbounds[]? | select(.protocol == "wireguard") | .tag][0]) // "warp-out") as $wg_tag
    | [
        {"tag":"warp-ipv6-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6","dialerProxy":$wg_tag}}},
        {"tag":"warp-v6v4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6v4","dialerProxy":$wg_tag}}},
        {"tag":"warp-ipv4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4","dialerProxy":$wg_tag}}}
      ] as $wrappers
    | ($wrappers + [$wgo]) as $warp_bundle
    | if ([.outbounds[]? | select(.protocol == "wireguard")] | length) > 0 then
        .outbounds |= map(if .protocol == "wireguard" then (.settings = $wgo.settings) else . end)
        | ([.outbounds[]?.tag]) as $existing_tags
        | ([$wrappers[] | select(.tag as $t | ($existing_tags | index($t)) == null)]) as $missing_wrappers
        | if ($missing_wrappers | length) > 0 then
            .outbounds = (reduce .outbounds[] as $o ([]; if $o.tag == $wg_tag then . + $missing_wrappers + [$o] else . + [$o] end))
          else . end
      else
        .outbounds = (
          ((.outbounds // []) | map(select(.tag != "warp-ipv6-out" and .tag != "warp-v6v4-out" and .tag != "warp-ipv4-out" and .tag != "warp-out")))
          | if ([.[] | select(.tag == "block")] | length) > 0 then
              reduce .[] as $o ([]; if $o.tag == "block" then . + $warp_bundle + [$o] else . + [$o] end)
            else
              . + $warp_bundle
            end
        )
      end
    | if ([(.routing.rules // [])[] | select(.outboundTag | startswith("warp-"))] | length) == 0 then
        .routing.rules = (
          (.routing.rules // [])
          | ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0]) as $ins
          | {"type":"field","outboundTag":"warp-ipv6-out","domain":["geosite:openai","geosite:google-deepmind"]} as $ai_rule
          | if $ins != null then .[:$ins] + [$ai_rule] + .[$ins:] else . + [$ai_rule] end
        )
      else . end
JQ
    )
    if route_apply_jq "$jq_prog" --argjson wgo "$wg_obj"; then
        if [ -f "$TUNNEL_CONF" ]; then
            sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED="1"/' "$TUNNEL_CONF" 2>/dev/null || true
        fi
        echo -e "${GREEN}✅ 已成功注册并启用全新 WARP WireGuard 凭据 (IPv6: ${v6}, Endpoint: ${chosen_ep})！${PLAIN}"
    fi
}

warp_wg_print_help() {
    echo "=================================================="
    echo "   内置 WireGuard WARP 管理 (容器/穿透模式 xm warp)"
    echo "=================================================="
    echo "xm warp                    打开内置 WireGuard WARP 管理菜单"
    echo "xm warp status             查看内置 WireGuard 状态、地址与分流"
    echo "xm warp test               启动轻量沙箱实测 WARP IPv4/IPv6 出口"
    echo "xm warp endpoint [地址]    切换 WARP Endpoint 端口 (如 500/1701/4500)"
    echo "xm warp register           向 Cloudflare 重新申请并应用新 WireGuard 凭据"
    echo "xm warp restart            重载 Xray 内置 WireGuard 隧道"
    echo "=================================================="
}

warp_wg_menu() {
    while true; do
        echo ""
        warp_show_container_wireguard
        echo -e "${CYAN}内置 WireGuard WARP 操作菜单:${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 查看内置 WireGuard 状态与凭据 (status)"
        echo -e "  ${GREEN}2.${PLAIN} 沙箱实测 IPv4 & IPv6 双栈出口 (test)"
        echo -e "  ${GREEN}3.${PLAIN} 切换 WARP Endpoint 接入端口 (endpoint，防 UDP 2408 被封)"
        echo -e "  ${GREEN}4.${PLAIN} 重新向 Cloudflare 注册生成新 WireGuard 凭据 (register)"
        echo -e "  ${GREEN}5.${PLAIN} 重载 Xray WireGuard 连接 (restart)"
        echo -e "  ${YELLOW}0.${PLAIN} 返回"
        local c=""
        read_tty -p "请输入选项 [0-5]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) warp_show_container_wireguard ;;
            2) warp_wg_test || true ;;
            3) warp_wg_set_endpoint || true ;;
            4) warp_wg_register || true ;;
            5) restart_xray_only || true ;;
            0|"") return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}" ;;
        esac
        echo ""
        read_tty -p "按回车键继续..." _wgpause || break
    done
}

manage_warp_wg() {
    local sub="${1:-}"
    case "$sub" in
        "")
            if [ "$_CALLER_NAME" = "warp" ]; then
                warp_wg_print_help
            else
                warp_wg_menu
            fi
            ;;
        status|info|show) warp_show_container_wireguard ;;
        test|check) warp_wg_test ;;
        endpoint|ep) warp_wg_set_endpoint "${2:-}" ;;
        register|reg|renew) warp_wg_register ;;
        restart|reload) restart_xray_only ;;
        help|-h|--help) warp_wg_print_help ;;
        *)
            warp_wg_print_help
            return 1
            ;;
    esac
}

warp_menu() {
    local cli="$1"
    while true; do
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}        Cloudflare 官方 WARP SOCKS5 管理          ${PLAIN}"
        echo -e "        当前状态: ${CYAN}$("$cli" --accept-tos status 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' || echo '未知')${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 查看连接状态 (status)"
        echo -e " ${GREEN}2.${PLAIN} 测试 IPv4 & IPv6 双栈出口 (test)"
        echo -e " ${GREEN}3.${PLAIN} 启动 / 连接 WARP (start)"
        echo -e " ${GREEN}4.${PLAIN} 断开 WARP 连接 (stop)"
        echo -e " ${GREEN}5.${PLAIN} 重启 WARP 连接 (restart)"
        echo -e " ${GREEN}6.${PLAIN} 查看注册信息与设备 ID (info)"
        echo -e " ${GREEN}7.${PLAIN} 修改 SOCKS5 监听端口并同步 Xray (port)"
        echo -e " ${GREEN}8.${PLAIN} 开关开机自动连接服务 (autostart)"
        echo -e " ${GREEN}9.${PLAIN} 查看 warp-svc 实时/最近日志 (logs)"
        echo -e " ${GREEN}10.${PLAIN} 无 GUI 精简升级官方 cloudflare-warp (update)"
        echo -e " ${YELLOW}11.${PLAIN} 重新注册 WARP 客户端 (register)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local wc
        read_tty -p "请输入选项 [0-11]: " wc || return 0
        case "$wc" in
            1) manage_warp status ;;
            2) manage_warp test ;;
            3) manage_warp start ;;
            4) manage_warp stop ;;
            5) manage_warp restart ;;
            6) manage_warp info ;;
            7)
                local np
                read_tty -p "请输入新 SOCKS5 监听端口 [1-65535，默认 40000]: " np || continue
                [ -z "$np" ] && np="40000"
                manage_warp port "$np"
                ;;
            8)
                local as
                read_tty -p "开启还是关闭开机自启？(on/off): " as || continue
                manage_warp autostart "$as"
                ;;
            9) manage_warp logs 50 ;;
            10) manage_warp update ;;
            11) manage_warp register ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}" ;;
        esac
        echo ""
        read_tty -p "按回车键继续..." _wpause || break
    done
}

is_using_builtin_warp_wg() {
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if jq -e '([.outbounds[]? | select(.protocol=="wireguard")] | length > 0) and ([.outbounds[]? | select(.tag=="socks-warp")] | length == 0)' "$CONFIG" >/dev/null 2>&1; then
            return 0
        fi
        if [ "$TUNNEL_MODE" = "1" ] && ! jq -e '.outbounds[]? | select(.tag=="socks-warp")' "$CONFIG" >/dev/null 2>&1; then
            return 0
        fi
    elif [ "$TUNNEL_MODE" = "1" ]; then
        return 0
    fi
    return 1
}

manage_warp() {
    local sub="${1:-}"
    local cli
    cli=$(command -v warp-cli || true)
    load_tunnel_meta

    if is_using_builtin_warp_wg || [ -z "$cli" ]; then
        if is_using_builtin_warp_wg || [ "$TUNNEL_MODE" = "1" ] || [ -f "$WARP_CACHE_FILE" ]; then
            manage_warp_wg "$@"
            return $?
        fi
        echo -e "${RED}❌ 未检测到 warp-cli 客户端，请先安装 WARP (bash install.sh warp)！${PLAIN}"
        return 1
    fi

    if [ -z "$sub" ]; then
        warp_menu "$cli"
        return $?
    fi

    case "$sub" in
        help|-h|--help) warp_print_help ;;
        register)
            local cur_port
            cur_port=$(warp_detect_socks_port "" "$cli")
            if "$cli" --accept-tos registration show >/dev/null 2>&1; then
                echo -e "${CYAN}>>> 检测到已有 WARP 注册信息，正在注销旧设备并重新注册...${PLAIN}"
                "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
                if ! "$cli" --accept-tos registration delete; then
                    echo -e "${RED}❌ 注销旧 WARP 注册信息失败！${PLAIN}"
                    return 1
                fi
            fi
            if ! "$cli" --accept-tos registration new; then
                echo -e "${RED}❌ 注册新 WARP 设备失败！${PLAIN}"
                return 1
            fi
            "$cli" --accept-tos tunnel protocol set MASQUE >/dev/null 2>&1 || true
            "$cli" --accept-tos mode proxy >/dev/null 2>&1 || true
            "$cli" --accept-tos proxy port "$cur_port" >/dev/null 2>&1 || true
            "$cli" --accept-tos connect >/dev/null 2>&1 || true
            for _i in $(seq 1 8); do
                if "$cli" --accept-tos status 2>/dev/null | grep -qi "Connected"; then
                    break
                fi
                sleep 1
            done
            echo -e "${GREEN}✅ WARP 已重新注册并恢复 SOCKS5 代理 (127.0.0.1:${cur_port})！${PLAIN}"
            "$cli" --accept-tos status || true
            ;;
        unregister)
            "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
            "$cli" --accept-tos registration delete
            ;;
        start|connect) "$cli" --accept-tos connect ;;
        stop|disconnect) "$cli" --accept-tos disconnect ;;
        restart)
            if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                systemctl start warp-svc 2>/dev/null || true
                for _i in $(seq 1 10); do
                    "$cli" --accept-tos status >/dev/null 2>&1 && break
                    sleep 1
                done
            fi
            "$cli" --accept-tos disconnect || true
            sleep 1
            "$cli" --accept-tos connect
            ;;
        status) "$cli" --accept-tos status ;;
        info) "$cli" --accept-tos registration show ;;
        port)
            local target_port="${2:-}"
            if [ -z "$target_port" ] || [[ ! "$target_port" =~ ^[0-9]+$ ]] || [ "$target_port" -lt 1 ] || [ "$target_port" -gt 65535 ]; then
                echo "用法: xm warp port <1-65535> (例如: xm warp port 40000)"
                return 1
            fi
            local conflict=""
            if command -v ss >/dev/null 2>&1; then
                conflict=$(ss -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            elif command -v netstat >/dev/null 2>&1; then
                conflict=$(netstat -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            fi
            if [ -n "$conflict" ] && ! echo "$conflict" | grep -qE '"warp-svc"|[0-9]+/warp-svc'; then
                echo -e "${RED}❌ TCP 端口 ${target_port} 已被其他进程占用: ${conflict}${PLAIN}"
                return 1
            fi
            if ! "$cli" --accept-tos proxy port "$target_port"; then
                echo -e "${RED}❌ 设置 WARP SOCKS5 端口为 ${target_port} 失败！${PLAIN}"
                return 1
            fi
            warp_sync_xray_socks_port "$target_port"
            ;;
        test)
            local port
            port=$(warp_detect_socks_port "${2:-}" "$cli")
            echo -e "${CYAN}>>> 正在通过 SOCKS5 代理 (127.0.0.1:${port}) 测试 Cloudflare 双栈连通性与 WARP 出口...${PLAIN}"
            echo "--- IPv4 检测 ---"
            curl -fsS --connect-timeout 5 --max-time 10 -x "socks5h://127.0.0.1:${port}" https://1.1.1.1/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' || echo "IPv4 检测超时或未通"
            echo "--- IPv6 检测 (AI 分流核心通道) ---"
            curl -fsS --connect-timeout 5 --max-time 10 -x "socks5h://127.0.0.1:${port}" "https://[2606:4700:4700::1111]/cdn-cgi/trace" | grep -E '^(ip|loc|warp)=' || echo "IPv6 检测超时或未通"
            ;;
        autostart)
            case "${2:-}" in
                on)
                    systemctl enable --now warp-proxy-autoconnect.service
                    echo -e "${GREEN}✅ WARP 开机自启动已开启！${PLAIN}"
                    ;;
                off)
                    systemctl disable warp-proxy-autoconnect.service
                    echo -e "${YELLOW}⏸️ WARP 开机自动连接已关闭（当前活动连接保持不变；如需立即断开可执行 xm warp stop）！${PLAIN}"
                    ;;
                *)
                    echo "用法: xm warp autostart on|off"
                    return 1
                    ;;
            esac
            ;;
        logs)
            if command -v journalctl >/dev/null 2>&1 && is_systemd; then
                local log_arg="${2:-100}"
                if [ "$log_arg" = "-f" ] || [ "$log_arg" = "follow" ]; then
                    journalctl -u warp-svc -f -n 50
                elif [[ "$log_arg" =~ ^[1-9][0-9]*$ ]]; then
                    journalctl -u warp-svc -n "$log_arg" --no-pager
                else
                    echo "用法: xm warp logs [行数|-f]"
                    return 1
                fi
            else
                echo -e "${RED}❌ 当前环境未运行 Systemd，无法查看 journalctl 日志。${PLAIN}"
                return 1
            fi
            ;;
        update)
            warp_upgrade_pkg "$cli"
            ;;
        *)
            warp_print_help
            return 1
            ;;
    esac
}

update_xm_script() {
    local from_menu="${1:-0}"
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local tmp_xm
    tmp_xm=$(mktemp /tmp/xm-update.XXXXXX.sh)

    echo -e "${CYAN}>>> 正在从 GitHub 拉取最新版管理脚本 (${repo_url}/scripts/xm_ctl.sh)...${PLAIN}"
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/xm_ctl.sh?_ts=$(date +%s)" -o "$tmp_xm"; then
        rm -f "$tmp_xm"
        echo -e "${RED}❌ 下载最新版脚本失败，请检查网络连接！${PLAIN}"
        return 1
    fi
    if ! bash -n "$tmp_xm" 2>/dev/null || ! grep -q "Xray 统一综合管理控制台" "$tmp_xm"; then
        rm -f "$tmp_xm"
        echo -e "${RED}❌ 下载的文件校验无效，已放弃覆盖！${PLAIN}"
        return 1
    fi

    mkdir -p /usr/local/bin
    install -m 755 "$tmp_xm" /usr/local/bin/xm
    rm -f "$tmp_xm"
    ln -sf /usr/local/bin/xm /usr/bin/xm 2>/dev/null || true
    ln -sf /usr/local/bin/xm /usr/local/bin/warp 2>/dev/null || true
    ln -sf /usr/local/bin/xm /usr/bin/warp 2>/dev/null || true

    echo -e "${GREEN}✅ xm 管理脚本已更新到最新版！（已同步整合 warp 命令入口，节点与运行配置保持不变）${PLAIN}"
    if [ "$from_menu" = "1" ]; then
        sleep 1
        exec /usr/local/bin/xm
    fi
}

reinstall_keep_params() {
    local from_menu="${1:-0}"
    [ $# -gt 0 ] && shift
    local auto_yes=0 _a
    for _a in "$@"; do
        case "$_a" in
            --yes|-y) auto_yes=1 ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未检测到现有部署配置文件 (${CONFIG})，无法执行保持参数重装！${PLAIN}"
        return 1
    fi

    load_tunnel_meta
    local mode_label uuid
    uuid=$(get_inbound_field "" "uuid")
    if [ "$TUNNEL_MODE" = "1" ]; then
        mode_label="容器/NAT 穿透模式 (Cloudflare Tunnel)"
    elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
        mode_label="标准原生 VPS + CF 隧道双模式"
    else
        mode_label="标准原生 VPS 模式"
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}          一键保持当前参数重装 (同步最新脚本与配置结构)             ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  当前运行模式 : ${CYAN}${mode_label}${PLAIN}"
    echo -e "  保留用户 UUID: ${CYAN}${uuid:-现有UUID}${PLAIN}"
    echo -e "  保留配置项   : ${GREEN}端口 / 路径 / SSL 证书 / 隧道 Token / WARP / Hy2 / ECH / 自定义路由${PLAIN}"
    echo -e "  更新内容     : ${YELLOW}拉取最新安装脚本、Xray 与规则库，按最新标准模板重建 config.json 与服务${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"

    if [ "$auto_yes" -ne 1 ]; then
        local confirm=""
        read_tty -p "确认立即拉取最新脚本并保持当前参数无损重装？[Y/n]: " confirm || return 0
        if [[ "$confirm" == "n" || "$confirm" == "N" ]]; then
            echo -e "${YELLOW}已取消重装。${PLAIN}"
            return 0
        fi
    fi

    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local stage_dir rc=0 s
    stage_dir=$(mktemp -d /tmp/xm-reinstall.XXXXXX)
    mkdir -p "${stage_dir}/scripts"

    if [ -n "${XM_REINSTALL_LOCAL_DIR:-}" ] && [ -f "${XM_REINSTALL_LOCAL_DIR}/install.sh" ]; then
        cp -f "${XM_REINSTALL_LOCAL_DIR}/install.sh" "${stage_dir}/install.sh"
        cp -f "${XM_REINSTALL_LOCAL_DIR}"/scripts/*.sh "${stage_dir}/scripts/"
    else
        echo -e "${CYAN}>>> 正在从 GitHub 拉取最新安装组件 (${repo_url})...${PLAIN}"
        local req_scripts=("common.sh" "xm_ctl.sh")
        if [ "$TUNNEL_MODE" = "1" ]; then
            req_scripts+=("install_tunnel.sh")
        else
            req_scripts+=("install_warp.sh" "install_xray.sh" "install_cert.sh")
        fi
        local _cb="?_ts=$(date +%s)"
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/install.sh${_cb}" -o "${stage_dir}/install.sh"; then
            rm -rf "$stage_dir"
            echo -e "${RED}❌ 下载 install.sh 失败，已中止重装（当前运行服务不受影响）！${PLAIN}"
            return 1
        fi
        for s in "${req_scripts[@]}"; do
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/${s}${_cb}" -o "${stage_dir}/scripts/${s}"; then
                rm -rf "$stage_dir"
                echo -e "${RED}❌ 下载 scripts/${s} 失败，已中止重装（当前运行服务不受影响）！${PLAIN}"
                return 1
            fi
        done
    fi

    for s in "${stage_dir}/install.sh" "${stage_dir}"/scripts/*.sh; do
        [ -f "$s" ] || continue
        if ! bash -n "$s" 2>/dev/null; then
            rm -rf "$stage_dir"
            echo -e "${RED}❌ 脚本语法校验失败 ($(basename "$s"))，已安全中止重装！${PLAIN}"
            return 1
        fi
        chmod +x "$s"
    done

    REINSTALL_MODE=1 bash "${stage_dir}/install.sh" reinstall || rc=$?
    rm -rf "$stage_dir"
    [ "$rc" -eq 0 ] || return "$rc"

    if [ "$from_menu" = "1" ] && [ -x /usr/local/bin/xm ]; then
        echo ""
        read_tty -p "按回车键加载新版 xm 管理控制台..." _rpause || exit 0
        exec /usr/local/bin/xm
    fi
    return 0
}

xm_shell_quote() {
    local s="${1:-}"
    s="${s//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

migrate_print_help() {
    cat << 'EOF'
用法:
  xm migrate [选项]

功能:
  读取当前节点的有效参数（UUID、XHTTP 端口与路径、直连/优选 ECH 密钥对与开关、
  Hysteria2 端口/认证密码/Salamander 混淆密码/BBR 档位/UDP 端口跳跃/独立 ECH 密钥对、
  Cloudflare Tunnel 参数，以及自定义分流策略与规则 --routing-b64），导出一条完整可读的
  在线明文安装/跨机迁移命令。

选项:
  --reissue-cert   附带 --reissue-cert（默认开启：执行时先弹出证书申请菜单，签完后其余配置全自动完成）
  --keep-cert      不附带 --reissue-cert（目标机已有 /etc/xray/cert 有效证书时直接复用，无证书时再弹菜单）
  --no-routing     不导出自定义分流规则（目标机使用标准默认分流）
  --oneline        输出为单行命令（默认按参数分组以 \ 换行格式化，方便阅读和手工修改）
  --raw            仅输出纯命令本身（不打印外框与说明文字，方便脚本重定向）
  -h, --help       显示本帮助信息
EOF
}

export_migrate_command() {
    local reissue_cert=1 include_routing=1 oneline=0 raw_only=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --reissue-cert) reissue_cert=1; shift ;;
            --keep-cert) reissue_cert=0; shift ;;
            --no-routing) include_routing=0; shift ;;
            --oneline|--single-line) oneline=1; shift ;;
            --raw|-q|--quiet) raw_only=1; shift ;;
            help|-h|--help) migrate_print_help; return 0 ;;
            *)
                echo -e "${RED}❌ 未知选项: $1（运行 'xm migrate --help' 查看用法）${PLAIN}" >&2
                return 1
                ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未检测到现有部署配置文件 (${CONFIG})，无法导出迁移命令！${PLAIN}" >&2
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法解析 ${CONFIG}！${PLAIN}" >&2
        return 1
    fi

    load_tunnel_meta
    load_ech_meta

    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local install_url="${repo_url}/install.sh"
    local url_expr
    if [[ "$install_url" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        url_expr="$install_url"
    else
        url_expr=$(xm_shell_quote "$install_url")
    fi

    local uuid
    uuid=$(get_inbound_field "" "uuid")
    if [ -z "$uuid" ]; then
        echo -e "${RED}❌ 未能从 ${CONFIG} 中提取有效 UUID！${PLAIN}" >&2
        return 1
    fi

    local -a cmd_groups=()
    local has_hy2=0 hy2_port="" hy2_auth="" hy2_obfs="" hy2_cc="" hy2_bbr_prof="" hy2_b_up="" hy2_b_down="" hy2_brutal_pair="" hy2_cc_badge="BBR:standard" hy2_hop_range="" hy2_ech_keys="" dir_ech_keys=""
    local has_opt_cf=0 has_custom_route=0 route_b64="" route_ds="AsIs" route_cnt=0

    if [ "$include_routing" -eq 1 ]; then
        local export_rt_json
        export_rt_json=$(jq -c '
            ((([(.outbounds // [])[].tag] | index("warp-ipv6-out")) != null) or (([(.outbounds // [])[].tag] | index("warp-out")) != null)) as $has_warp
            | (
                [{"type":"field","outboundTag":"block","ip":["geoip:private"]}]
                + (if $has_warp then [{"type":"field","outboundTag":"warp-ipv6-out","domain":["geosite:openai","geosite:google-deepmind"]}] else [] end)
                + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
              ) as $def_rules
            | (([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("auto-ipstack-"))] | length) > 0) as $had_auto_stack
            | ([(.routing.rules // [])[]
                | select(((.ruleTag // "") | startswith("auto-ipstack-")) | not)
                | ({"type":"field"} + .)
                | if .outboundTag == "warp-out" then .outboundTag = "warp-ipv6-out" else . end
              ]) as $user_rules
            | (if ($had_auto_stack and ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ([ $user_rules[] | select((.ip // null) != null and .ip != ["geoip:private"]) ] | length == 0)) then
                 "AsIs"
               else (.routing.domainStrategy // "AsIs") end) as $eff_ds
            | (if ($eff_ds == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([ $user_rules[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) ] | length == 0) then
                 $user_rules + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
               else $user_rules end) as $norm_rules
            | if ($eff_ds != "AsIs") or ($norm_rules != $def_rules) then
                {domainStrategy: $eff_ds, rules: $norm_rules}
              else empty end
        ' "$CONFIG" 2>/dev/null || true)
        if [ -n "$export_rt_json" ]; then
            route_b64=$(printf '%s' "$export_rt_json" | base64 2>/dev/null | tr -d ' \t\r\n' || true)
            if [ -z "$route_b64" ] && command -v openssl >/dev/null 2>&1; then
                route_b64=$(printf '%s' "$export_rt_json" | openssl base64 -A 2>/dev/null | tr -d ' \t\r\n' || true)
            fi
            if [ -n "$route_b64" ]; then
                has_custom_route=1
                route_ds=$(printf '%s' "$export_rt_json" | jq -r '.domainStrategy // "AsIs"')
                route_cnt=$(printf '%s' "$export_rt_json" | jq -r '(.rules // []) | length')
            fi
        fi
    fi

    if [ "$TUNNEL_MODE" = "1" ]; then
        local local_port path_xt
        local_port=$(get_inbound_field "xhttp-tunnel-in" "port")
        [ -z "$local_port" ] && local_port="${CF_LOCAL_PORT:-8080}"
        path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xt" ] && path_xt="/${uuid}-xc"

        cmd_groups+=("bash <(curl -fsSL ${url_expr}) tunnel")
        cmd_groups+=("--uuid $(xm_shell_quote "$uuid")")
        [ -n "$CF_TUNNEL_DOMAIN" ] && cmd_groups+=("--cf-domain $(xm_shell_quote "$CF_TUNNEL_DOMAIN") --cf-port ${local_port} --path-xt $(xm_shell_quote "$path_xt")")
        [ -n "$TUNNEL_TOKEN" ] && cmd_groups+=("--cf-token $(xm_shell_quote "$TUNNEL_TOKEN")")
        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cmd_groups+=("--ech-cdn $(xm_shell_quote "$CF_ECH_CONFIG")")
        else
            cmd_groups+=("--ech-cdn off")
        fi
    else
        local port_xc path_xc port_h3 path_h3 hy2_json
        port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")
        [ -z "$port_xc" ] && port_xc="443"
        path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"

        port_h3=$(get_inbound_field "xhttp-h3-in" "port")
        [ -z "$port_h3" ] && port_h3="8443"
        path_h3=$(get_inbound_field "xhttp-h3-in" "path")
        [ -z "$path_h3" ] && path_h3="/${uuid}-xu"

        dir_ech_keys=$(ech_get_inbound_keys "xhttp-cdn-443-in")
        [ -z "$dir_ech_keys" ] && dir_ech_keys=$(ech_get_inbound_keys "xhttp-h3-in")

        hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
        if [ -n "$hy2_json" ]; then
            has_hy2=1
            hy2_port=$(printf '%s' "$hy2_json" | jq -r '.port // empty')
            hy2_auth=$(printf '%s' "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty')
            hy2_obfs=$(printf '%s' "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
            hy2_cc=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty')
            hy2_bbr_prof=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty')
            hy2_b_up=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' | grep -oE '[0-9]+' | head -n1 || true)
            hy2_b_down=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' | grep -oE '[0-9]+' | head -n1 || true)
            if [ "$hy2_cc" = "reno" ]; then
                hy2_cc_badge="Reno"
            elif [ "$hy2_cc" != "bbr" ] && [ -n "$hy2_b_up" ] && [ -n "$hy2_b_down" ]; then
                hy2_brutal_pair="${hy2_b_up}/${hy2_b_down}"
                hy2_cc_badge="Brutal:${hy2_brutal_pair}M"
            elif [[ "$hy2_bbr_prof" =~ ^(conservative|aggressive)$ ]]; then
                hy2_cc_badge="BBR:${hy2_bbr_prof}"
            else
                hy2_cc_badge="BBR:standard"
            fi
            hy2_ech_keys=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
            hy2_load_hop_meta
            [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && hy2_hop_range="$HY2_HOP_RANGE"
        fi

        cmd_groups+=("bash <(curl -fsSL ${url_expr}) all")
        [ "$reissue_cert" -eq 1 ] && cmd_groups+=("--reissue-cert")
        cmd_groups+=("--uuid $(xm_shell_quote "$uuid")")
        cmd_groups+=("--port-xc ${port_xc} --path-xc $(xm_shell_quote "$path_xc")")
        cmd_groups+=("--port-h3 ${port_h3} --path-h3 $(xm_shell_quote "$path_h3")")

        if [ -n "$dir_ech_keys" ] && [ "$DIRECT_ECH_DISABLED" != "1" ]; then
            cmd_groups+=("--ech-keys $(xm_shell_quote "$dir_ech_keys")")
        else
            cmd_groups+=("--ech-direct off")
        fi

        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cmd_groups+=("--ech-cdn $(xm_shell_quote "$CF_ECH_CONFIG")")
        else
            cmd_groups+=("--ech-cdn off")
        fi

        if [ "$has_hy2" -eq 1 ]; then
            cmd_groups+=("--hy2 --hy2-port ${hy2_port} --hy2-auth $(xm_shell_quote "$hy2_auth")")
            if [ -n "$hy2_obfs" ]; then
                cmd_groups+=("--hy2-obfs $(xm_shell_quote "$hy2_obfs")")
            else
                cmd_groups+=("--hy2-no-obfs")
            fi
            if [ "$hy2_cc" = "reno" ]; then
                cmd_groups+=("--hy2-reno")
            elif [ -n "$hy2_brutal_pair" ]; then
                cmd_groups+=("--hy2-brutal $(xm_shell_quote "$hy2_brutal_pair")")
            elif [[ "$hy2_bbr_prof" =~ ^(conservative|aggressive)$ ]]; then
                cmd_groups+=("--hy2-bbr-profile ${hy2_bbr_prof}")
            fi
            if [ -n "$hy2_hop_range" ]; then
                cmd_groups+=("--hy2-hop $(xm_shell_quote "$hy2_hop_range")")
            else
                cmd_groups+=("--hy2-no-hop")
            fi
            if [ -n "$hy2_ech_keys" ] && [ "$HY2_ECH_DISABLED" != "1" ]; then
                cmd_groups+=("--hy2-ech-keys $(xm_shell_quote "$hy2_ech_keys")")
            else
                cmd_groups+=("--hy2-ech off")
            fi
        fi

        if [ "$CF_TUNNEL_ENABLED" = "1" ] && [ -n "$CF_TUNNEL_DOMAIN" ] && [ -n "$TUNNEL_TOKEN" ]; then
            local opt_port opt_path_xt
            opt_port=$(get_inbound_field "xhttp-tunnel-in" "port")
            [ -z "$opt_port" ] && opt_port="${CF_LOCAL_PORT:-8080}"
            opt_path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
            [ -z "$opt_path_xt" ] && opt_path_xt="/${uuid}-xt"
            has_opt_cf=1
            cmd_groups+=("--cf-domain $(xm_shell_quote "$CF_TUNNEL_DOMAIN") --cf-port ${opt_port} --path-xt $(xm_shell_quote "$opt_path_xt")")
            cmd_groups+=("--cf-token $(xm_shell_quote "$TUNNEL_TOKEN")")
        fi
    fi

    if [ "$has_custom_route" -eq 1 ] && [ -n "$route_b64" ]; then
        cmd_groups+=("--routing-b64 $(xm_shell_quote "$route_b64")")
    fi

    local formatted="" idx total="${#cmd_groups[@]}"
    if [ "$oneline" -eq 1 ]; then
        formatted="${cmd_groups[0]}"
        for ((idx = 1; idx < total; idx++)); do
            formatted+=" ${cmd_groups[$idx]}"
        done
    else
        formatted="${cmd_groups[0]}"
        for ((idx = 1; idx < total; idx++)); do
            formatted+=" \\"$'\n'"  ${cmd_groups[$idx]}"
        done
    fi

    if [ "$raw_only" -eq 1 ]; then
        printf '%s\n' "$formatted"
        return 0
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}          跨机迁移 / 明文带参重新安装 一键命令导出                  ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  节点 UUID    : ${CYAN}${uuid}${PLAIN}"
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "  导出模式     : ${CYAN}容器/NAT 穿透模式 (tunnel)${PLAIN}"
    else
        echo -e "  证书策略     : $([ "$reissue_cert" -eq 1 ] && echo "${YELLOW}重新申请证书 (--reissue-cert: 弹出证书菜单，签完自动完成后续安装)${PLAIN}" || echo "${GREEN}优先复用现有证书 (--keep-cert)${PLAIN}")"
        echo -e "  XHTTP 端口   : ${CYAN}TCP/CDN=${port_xc}, H3/UDP=${port_h3}${PLAIN}"
        echo -e "  TLS ECH 密钥 : $([ -n "$dir_ech_keys" ] && [ "$DIRECT_ECH_DISABLED" != "1" ] && echo "${GREEN}已原样保留直连密钥对${PLAIN}" || echo "${YELLOW}直连已关闭${PLAIN}") | 优选: $([ "$CF_ECH_ENABLED" = "1" ] && echo "${GREEN}开启${PLAIN}" || echo "${YELLOW}关闭${PLAIN}")"
        if [ "$has_hy2" -eq 1 ]; then
            echo -e "  Hysteria2    : ${GREEN}已包含 (${hy2_port}/udp | ${hy2_cc_badge} | $([ -n "$hy2_hop_range" ] && echo "跳跃:${hy2_hop_range}" || echo '无跳跃') | $([ -n "$hy2_obfs" ] && echo 'Salamander混淆保持' || echo '无混淆') | $([ -n "$hy2_ech_keys" ] && [ "$HY2_ECH_DISABLED" != "1" ] && echo '独立ECH密钥保持' || echo 'ECH关闭'))${PLAIN}"
        else
            echo -e "  Hysteria2    : ${CYAN}当前未启用${PLAIN}"
        fi
        if [ "$has_opt_cf" -eq 1 ]; then
            echo -e "  附加隧道     : ${GREEN}已包含 Cloudflare Tunnel (${CF_TUNNEL_DOMAIN})${PLAIN}"
        fi
    fi
    if [ "$include_routing" -eq 0 ]; then
        echo -e "  分流规则     : ${YELLOW}已按 --no-routing 跳过导出 (目标机将使用默认标准分流)${PLAIN}"
    elif [ "$has_custom_route" -eq 1 ]; then
        echo -e "  分流规则     : ${GREEN}已包含自定义分流 (domainStrategy=${route_ds}, 共 ${route_cnt} 条规则 -> --routing-b64)${PLAIN}"
    else
        echo -e "  分流规则     : ${CYAN}默认标准分流 (目标机自动初始化)${PLAIN}"
    fi
    echo -e "  协议栈适配   : ${GREEN}自动兼容跨协议栈迁机 (纯IPv4 ↔ 纯IPv6 ↔ 双栈自动探测并补齐单栈 WARP 兜底)${PLAIN}"
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "${CYAN}📋 复制以下完整明文命令到新服务器（或重装后的本机）直接粘贴执行：${PLAIN}\n"
    printf '%s\n' "$formatted"
    echo ""
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "${YELLOW}💡 提示：命令含密钥与密码，请勿公开分享；若目标机已有有效证书不想重签，可删掉 --reissue-cert（或执行 xm migrate --keep-cert）。${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
}

cert_show_status() {
    local active_cert=""
    [ -f "$CONFIG" ] && active_cert=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    [ -z "$active_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && active_cert="/etc/xray/cert/cert.crt"

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}              SSL 证书状态检查                    ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -n "$active_cert" ] && [ -f "$active_cert" ]; then
        echo -e "  当前证书路径 : ${CYAN}${active_cert}${PLAIN}"
        echo -e "  证书主题     : $(openssl x509 -in "$active_cert" -noout -subject 2>/dev/null || echo '未知')"
        echo -e "  SAN 扩展域名 : $(openssl x509 -in "$active_cert" -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ' | sed 's/X509v3 Subject Alternative Name://')"
        echo -e "  过期时间     : ${GREEN}$(openssl x509 -in "$active_cert" -noout -enddate 2>/dev/null | cut -d= -f2)${PLAIN}"
    else
        echo -e "  ${YELLOW}⚠️ 当前未检测到已安装证书。${PLAIN}"
    fi
    if [ -x /root/.acme.sh/acme.sh ]; then
        echo -e "\n${CYAN}>>> acme.sh 托管列表：${PLAIN}"
        /root/.acme.sh/acme.sh --list
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

cert_apply_to_config() {
    local new_cert="/etc/xray/cert/cert.crt"
    local new_key="/etc/xray/cert/private.key"
    load_tunnel_meta
    [ "$TUNNEL_MODE" = "1" ] && return 0
    [ -f "$CONFIG" ] && [ -f "$new_cert" ] && [ -f "$new_key" ] || return 0

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if command -v jq >/dev/null 2>&1; then
        jq --arg c "$new_cert" --arg k "$new_key" '
            .inbounds |= map(
                if (.streamSettings.tlsSettings.certificates? | length) > 0 then
                    .streamSettings.tlsSettings.certificates[0].certificateFile = $c |
                    .streamSettings.tlsSettings.certificates[0].keyFile = $k
                else . end
            )
        ' "$CONFIG" > "$tmp_cfg"
        if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            chmod 600 "$tmp_cfg"
            mv -f "$tmp_cfg" "$CONFIG"
            rm -rf "$tmp_dir"
            restart_xray_only
            show_info
            return 0
        fi
    fi
    rm -rf "$tmp_dir"
}

manage_cert() {
    local sub="${1:-}"
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    if [ -z "$sub" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}           SSL 证书管理 (官方 acme.sh)            ${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 查看当前证书状态与到期时间 (status)"
        echo -e " ${GREEN}2.${PLAIN} 申请 / 更换 SSL 证书并自动应用 (issue)"
        echo -e " ${GREEN}3.${PLAIN} 立即检查/强制续期托管证书 (renew)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c
        read_tty -p "请输入选项 [0-3]: " c
        case "$c" in
            1) sub="status" ;;
            2) sub="issue" ;;
            3) sub="renew" ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    case "$sub" in
        status)
            cert_show_status
            ;;
        renew)
            if [ ! -x /root/.acme.sh/acme.sh ]; then
                echo -e "${RED}❌ 未检测到 acme.sh，请先使用 xm cert issue 申请证书！${PLAIN}"
                return 1
            fi
            /root/.acme.sh/acme.sh --cron --force
            if is_systemd && systemctl is-active --quiet xray; then
                restart_xray_only
            elif is_proc_alive xray; then
                restart_xray_only
            fi
            ;;
        issue|standalone|dns|ip)
            local tmp_dir _cb="?_ts=$(date +%s)"
            tmp_dir=$(mktemp -d)
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/common.sh${_cb}" -o "${tmp_dir}/common.sh" || \
               ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/install_cert.sh${_cb}" -o "${tmp_dir}/install_cert.sh"; then
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 下载证书申请模块失败！${PLAIN}"
                return 1
            fi
            chmod +x "${tmp_dir}/install_cert.sh"
            bash "${tmp_dir}/install_cert.sh" "$sub"
            local rc=$?
            rm -rf "$tmp_dir"
            [ "$rc" -eq 0 ] && cert_apply_to_config
            return "$rc"
            ;;
        *)
            echo "用法: xm cert [status|issue|renew]"
            return 1
            ;;
    esac
}

open_firewall_port_xm() {
    local proto="$1"
    local port="$2"
    local opened=()
    _LAST_NFT_BLOCKED=0

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        if ufw allow "${port}/${proto}" >/dev/null 2>&1; then
            opened+=("ufw")
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        if firewall-cmd --add-port="${port}/${proto}" --permanent >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
            opened+=("firewalld")
        fi
    else
        if command -v iptables >/dev/null 2>&1; then
            if iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                if ! iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
                    local line_num
                    line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="0.0.0.0/0" && $5=="0.0.0.0" {print $1; exit}')
                    [ -z "$line_num" ] && line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="0.0.0.0/0" && $5=="0.0.0.0/0" {print $1; exit}')
                    [ -z "$line_num" ] && line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                    if [ -n "$line_num" ]; then
                        iptables -I INPUT "$line_num" -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
                    else
                        iptables -A INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
                    fi
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v iptables-save >/dev/null 2>&1; then
                        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
                    fi
                fi
                opened+=("iptables")
            fi
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            if ip6tables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                if ! ip6tables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
                    local line6_num
                    line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="::/0" && $5=="::/0" {print $1; exit}')
                    [ -z "$line6_num" ] && line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                    if [ -n "$line6_num" ]; then
                        ip6tables -I INPUT "$line6_num" -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
                    else
                        ip6tables -A INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
                    fi
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v ip6tables-save >/dev/null 2>&1; then
                        ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
                    fi
                fi
                opened+=("ip6tables")
            fi
        fi
        if [ "${#opened[@]}" -eq 0 ] && command -v nft >/dev/null 2>&1; then
            local nft_rs nft_targets fam tbl chn nft_ok=0 nft_fail=0
            nft_rs=$(nft list ruleset 2>/dev/null || true)
            if [ -n "$nft_rs" ]; then
                nft_targets=$(printf '%s\n' "$nft_rs" | awk '
                    /^table[[:space:]]+/ { fam=$2; tbl=$3; gsub(/\{/,"",tbl); in_chn=0 }
                    /^[[:space:]]*chain[[:space:]]+/ { chn=$2; gsub(/\{/,"",chn); in_chn=1; is_in=0; has_drop=0 }
                    in_chn && /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/ {
                        is_in=1
                        if ($0 ~ /policy[[:space:]]+drop/) has_drop=1
                    }
                    in_chn && is_in && /(^|[[:space:]])(drop|reject)([[:space:];]|$)/ { has_drop=1 }
                    in_chn && /^[[:space:]]*\}/ {
                        if (is_in && has_drop && fam != "" && tbl != "" && chn != "") print fam, tbl, chn
                        in_chn=0
                    }
                ')
                if [ -n "$nft_targets" ]; then
                    while read -r fam tbl chn; do
                        [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
                        if nft list chain "$fam" "$tbl" "$chn" 2>/dev/null | grep -qE "${proto}[[:space:]]+dport[[:space:]]+${port}[[:space:]]+accept"; then
                            nft_ok=1
                        elif nft insert rule "$fam" "$tbl" "$chn" "$proto" dport "$port" accept >/dev/null 2>&1; then
                            nft_ok=1
                        else
                            nft_fail=1
                        fi
                    done <<< "$nft_targets"
                    if [ "$nft_ok" -eq 1 ] && [ "$nft_fail" -eq 0 ]; then
                        opened+=("nftables")
                        if [ -f /etc/nftables.conf ] && is_systemd && systemctl is-enabled --quiet nftables 2>/dev/null; then
                            echo -e "${YELLOW}💡 提示: 已在当前运行中的 nftables 放行 ${port}/${proto}，建议同步检查 /etc/nftables.conf 持久化规则。${PLAIN}"
                        fi
                    elif [ "$nft_fail" -eq 1 ]; then
                        _LAST_NFT_BLOCKED=1
                        echo -e "${RED}⚠️ 检测到本机启用了拦截型 nftables 入站规则，但自动插入 ${port}/${proto} 放行规则失败！${PLAIN}"
                    fi
                fi
            fi
        fi
    fi
    if [ "${#opened[@]}" -gt 0 ]; then
        echo -e "${GREEN}✅ 已在本机防火墙 (${opened[*]}) 放行 ${port}/${proto}！${PLAIN}"
    elif [ "${_LAST_NFT_BLOCKED:-0}" -ne 1 ]; then
        echo -e "${CYAN}ℹ️ 本机未启用拦截型防火墙规则（无需额外放行 ${port}/${proto}）。${PLAIN}"
    fi
}

ssh_find_sshd_bin() {
    local b
    for b in /usr/sbin/sshd /sbin/sshd; do
        [ -x "$b" ] && { echo "$b"; return 0; }
    done
    command -v sshd 2>/dev/null || true
}

ssh_ensure_privsep_dir() {
    if [ ! -d /run/sshd ]; then
        mkdir -p /run/sshd 2>/dev/null && chmod 0755 /run/sshd 2>/dev/null || true
    fi
}

ssh_detect_service_name() {
    if is_systemd; then
        if systemctl cat ssh.service >/dev/null 2>&1; then
            echo "ssh"; return 0
        fi
        if systemctl cat sshd.service >/dev/null 2>&1; then
            echo "sshd"; return 0
        fi
    fi
    if [ -x /etc/init.d/ssh ]; then
        echo "ssh"
    elif [ -x /etc/init.d/sshd ]; then
        echo "sshd"
    else
        echo "ssh"
    fi
}

ssh_is_socket_activated() {
    is_systemd || return 1
    systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null
}

ssh_collect_authorized_keys() {
    local auth_file home_dir user cnt
    for auth_file in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        [ -f "$auth_file" ] || continue
        home_dir=$(dirname "$(dirname "$auth_file")")
        if [ "$home_dir" = "/root" ]; then
            user="root"
        else
            user=$(basename "$home_dir")
        fi
        cnt=$(awk '
            /^[[:space:]]*(#|$)/ { next }
            /command="echo '\''Please login as / { next }
            /(^|[[:space:]])(ssh-(rsa|ed25519|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+\/=]+/ { c++ }
            END { print c + 0 }
        ' "$auth_file" 2>/dev/null || echo 0)
        if [ "${cnt:-0}" -gt 0 ]; then
            echo "${user}:${cnt}:${auth_file}"
        fi
    done
}

ssh_check_port_conflict() {
    local port="$1"
    local line
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    else
        return 1
    fi
    [ -z "$line" ] && return 1
    # 排除 sshd 进程及当前 ssh.socket 监听的端口
    if echo "$line" | grep -qE '"sshd"|"sshd-session"|[0-9]+/sshd'; then
        return 1
    fi
    if echo "$line" | grep -q '"systemd"' && ssh_is_socket_activated; then
        local sock_ports
        sock_ports=$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)
        if echo "$sock_ports" | grep -qE ":${port}([[:space:]]|$)" || [ "$port" = "22" ]; then
            return 1
        fi
    fi
    echo "$line"
    return 0
}

ssh_live_listen_ports() {
    local ports="" sock_ports="" all_listen="" p
    if command -v ss >/dev/null 2>&1; then
        all_listen=$(ss -tlnp 2>/dev/null || true)
        ports=$(printf '%s\n' "$all_listen" | awk '/"sshd"|"sshd-session"/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' || true)
    elif command -v netstat >/dev/null 2>&1; then
        all_listen=$(netstat -tlnp 2>/dev/null || true)
        ports=$(printf '%s\n' "$all_listen" | awk '/sshd/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' || true)
    fi
    if [ -n "$all_listen" ]; then
        if ssh_is_socket_activated; then
            sock_ports=$(systemctl show ssh.socket -p Listen --value 2>/dev/null | grep -oE ':[0-9]+' | tr -d ':' || true)
            for p in $sock_ports; do
                if printf '%s\n' "$all_listen" | grep -qE ":${p}[[:space:]]"; then
                    ports="${ports}"$'\n'"${p}"
                fi
            done
        fi
        ports=$(printf '%s\n' "$ports" | grep -E '^[0-9]+$' | sort -nu | tr '\n' ' ' | sed 's/ $//')
    fi
    echo "$ports"
}

ssh_show_status() {
    local sshd_bin svc
    sshd_bin=$(ssh_find_sshd_bin)
    svc=$(ssh_detect_service_name)
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           SSH 端口与安全策略状态                 ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -n "$sshd_bin" ]; then
        ssh_ensure_privsep_dir
        local eff ports pw kbd pub root_login auth_methods
        eff=$("$sshd_bin" -T 2>/dev/null || true)
        ports=$(printf '%s\n' "$eff" | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//')
        pw=$(printf '%s\n' "$eff" | awk '$1=="passwordauthentication"{print $2; exit}')
        kbd=$(printf '%s\n' "$eff" | awk '$1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication"{print $2; exit}')
        pub=$(printf '%s\n' "$eff" | awk '$1=="pubkeyauthentication"{print $2; exit}')
        root_login=$(printf '%s\n' "$eff" | awk '$1=="permitrootlogin"{print $2; exit}')
        auth_methods=$(printf '%s\n' "$eff" | awk '$1=="authenticationmethods"{print $2; exit}')
        echo -e "  配置生效端口 : ${CYAN}${ports:-未知}${PLAIN}"
        echo -e "  实际监听端口 : ${CYAN}$(ssh_live_listen_ports | sed 's/^$/未知/')${PLAIN}"
        echo -e "  激活方式     : ${CYAN}$(ssh_is_socket_activated && echo "systemd socket (ssh.socket)" || echo "${svc} service")${PLAIN}"
        echo -e "  密码登录     : $([ "$pw" = "no" ] && echo "${GREEN}已关闭 (no)${PLAIN}" || echo "${RED}开启 (${pw:-yes})${PLAIN}")"
        echo -e "  交互认证     : $([ "$kbd" = "no" ] && echo "${GREEN}已关闭 (no)${PLAIN}" || echo "${YELLOW}${kbd:-未知}${PLAIN}")"
        echo -e "  密钥认证     : $([ "$pub" = "yes" ] && echo "${GREEN}已开启 (yes)${PLAIN}" || echo "${RED}${pub:-未知}${PLAIN}")"
        echo -e "  认证方法限制 : ${CYAN}${auth_methods:-any}${PLAIN}"
        echo -e "  Root 登录    : ${CYAN}${root_login:-未知}${PLAIN}"
    else
        echo -e "  ${YELLOW}⚠️ 未检测到服务端 sshd 二进制文件 (${svc})。${PLAIN}"
    fi
    local key_rows
    key_rows=$(ssh_collect_authorized_keys || true)
    if [ -n "$key_rows" ]; then
        echo -e "  已配置公钥   :"
        while IFS=: read -r u cnt p; do
            [ -z "$u" ] && continue
            echo -e "    - ${GREEN}${u}${PLAIN} (${cnt} 把公钥: ${p})"
        done <<< "$key_rows"
    else
        echo -e "  已配置公钥   : ${RED}无（请先添加公钥后再禁用密码登录！）${PLAIN}"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

ssh_write_authorized_key() {
    local target_user="$1" target_home="$2" pubkey="$3"
    local target_group
    target_group=$(id -gn "$target_user" 2>/dev/null || echo "$target_user")
    mkdir -p "${target_home}/.ssh"
    chmod 700 "${target_home}/.ssh"
    touch "${target_home}/.ssh/authorized_keys"
    if ! grep -qxF "$pubkey" "${target_home}/.ssh/authorized_keys" 2>/dev/null; then
        printf '%s\n' "$pubkey" >> "${target_home}/.ssh/authorized_keys"
    fi
    chmod 600 "${target_home}/.ssh/authorized_keys"
    chown -R "${target_user}:${target_group}" "${target_home}/.ssh" 2>/dev/null || true
}

ssh_prompt_install_pubkey() {
    SSH_KEYGEN_CONFIRMED=0
    local target_user="root" target_home="/root"
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -d "/home/${SUDO_USER}" ]; then
        target_user="$SUDO_USER"
        target_home="/home/${SUDO_USER}"
    fi

    echo -e "${YELLOW}⚠️ 未在 /root/.ssh/authorized_keys 或 /home/*/.ssh/authorized_keys 检测到任何有效 SSH 公钥！${PLAIN}"
    echo -e "${RED}若此时直接关闭密码登录，你将彻底无法登录服务器！${PLAIN}"
    local alt_users=() cand
    for cand in ubuntu debian admin opc centos alpine; do
        if [ "$cand" != "$target_user" ] && id "$cand" >/dev/null 2>&1 && [ -d "/home/${cand}" ]; then
            alt_users+=("$cand")
        fi
    done
    if [ "${#alt_users[@]}" -gt 0 ]; then
        local pick_user=""
        read_tty -p "检测到系统同时存在普通账户 (${alt_users[*]})，请输入要写入公钥的登录用户名 [直接回车默认 ${target_user}]: " pick_user || return 1
        pick_user=$(echo "$pick_user" | tr -d ' \t\r\n')
        if [ -n "$pick_user" ]; then
            if [ "$pick_user" = "root" ]; then
                target_user="root"; target_home="/root"
            elif id "$pick_user" >/dev/null 2>&1 && [ -d "/home/${pick_user}" ]; then
                target_user="$pick_user"; target_home="/home/${pick_user}"
            else
                echo -e "${RED}❌ 用户 '${pick_user}' 不存在或缺少主目录，已中止操作！${PLAIN}"
                return 1
            fi
        fi
    fi
    echo ""
    echo -e "${CYAN}请为账户 '${target_user}' 选择公钥配置方式:${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 自动生成一对新 Ed25519 密钥（推荐新 VPS：自动写入公钥，并显示私钥供复制到 Termius）"
    echo -e "  ${GREEN}2.${PLAIN} 手动粘贴一把已有 SSH 公钥（例如从 Termius Keychain 复制）"
    echo -e "  ${GREEN}0.${PLAIN} 取消修改"
    local mode_choice="" pubkey=""
    read_tty -p "请选择 [0-2，默认 1]: " mode_choice || return 1
    mode_choice=$(echo "$mode_choice" | tr -d ' \t\r\n')
    [ -z "$mode_choice" ] && mode_choice="1"

    case "$mode_choice" in
        1)
            if ! command -v ssh-keygen >/dev/null 2>&1; then
                echo -e "${RED}❌ 当前系统未检测到 ssh-keygen 命令，请选择 2 手动粘贴已有公钥！${PLAIN}"
                return 1
            fi
            local tmp_keydir tmp_key key_comment priv_pem saved_ans=""
            tmp_keydir=$(mktemp -d /tmp/xm-keygen.XXXXXX)
            chmod 700 "$tmp_keydir"
            tmp_key="${tmp_keydir}/id_ed25519"
            key_comment="xm-${target_user}@$(hostname -s 2>/dev/null || echo vps)-$(date +%Y%m%d)"
            if ! ssh-keygen -q -t ed25519 -N "" -C "$key_comment" -f "$tmp_key"; then
                rm -rf "$tmp_keydir"
                echo -e "${RED}❌ 生成 Ed25519 密钥对失败！${PLAIN}"
                return 1
            fi
            pubkey=$(tr -d '\r\n' < "${tmp_key}.pub")
            priv_pem=$(cat "$tmp_key")
            rm -rf "$tmp_keydir"

            ssh_write_authorized_key "$target_user" "$target_home" "$pubkey"
            echo -e "${GREEN}✅ 已为 '${target_user}' 生成新 Ed25519 密钥对并写入公钥到 ${target_home}/.ssh/authorized_keys！${PLAIN}"
            echo -e "${YELLOW}====================================================================${PLAIN}"
            echo -e "${RED}⚠️ 请立即完整复制下面私钥并保存到 Termius / SSH 客户端（不会再次显示）：${PLAIN}"
            echo -e "${CYAN}${priv_pem}${PLAIN}"
            priv_pem=""
            echo -e "${YELLOW}--------------------------------------------------------------------${PLAIN}"
            echo -e "  对应公钥 (已写入服务器): ${GREEN}${pubkey}${PLAIN}"
            echo -e "  Termius 导入方式: Keychain -> Add -> Key -> Paste Private Key (粘入上面完整私钥)"
            echo -e "${YELLOW}====================================================================${PLAIN}"
            read_tty -p "请先确认已完整保存上方私钥！输入 y 继续改端口并关闭密码登录（其他键暂保留密码登录并退出）[y/N]: " saved_ans || saved_ans="n"
            if [[ "$saved_ans" != "y" && "$saved_ans" != "Y" ]]; then
                echo -e "${YELLOW}已保留当前 SSH 端口与密码登录，刚才生成的公钥已保留在 ${target_home}/.ssh/authorized_keys；保存好私钥后再运行 xm ssh 即可。${PLAIN}"
                return 1
            fi
            SSH_KEYGEN_CONFIRMED=1
            return 0
            ;;
        2)
            read_tty -p "请粘贴 SSH 公钥整行内容 (如 ssh-ed25519 AAAA...): " pubkey || return 1
            pubkey=$(echo "$pubkey" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [[ ! "$pubkey" =~ (ssh-(rsa|ed25519|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
                echo -e "${RED}❌ 公钥格式无效，已中止修改！${PLAIN}"
                return 1
            fi
            if command -v ssh-keygen >/dev/null 2>&1; then
                if ! printf '%s\n' "$pubkey" | ssh-keygen -l -f - >/dev/null 2>&1; then
                    echo -e "${RED}❌ ssh-keygen 校验证书公钥失败，已中止修改！${PLAIN}"
                    return 1
                fi
            fi
            ssh_write_authorized_key "$target_user" "$target_home" "$pubkey"
            echo -e "${GREEN}✅ 已写入公钥至 ${target_home}/.ssh/authorized_keys！${PLAIN}"
            return 0
            ;;
        0)
            echo -e "${YELLOW}已取消修改，未做任何更改。${PLAIN}"
            return 1
            ;;
        *)
            echo -e "${RED}❌ 无效选项，已取消修改！${PLAIN}"
            return 1
            ;;
    esac
}

ssh_print_help() {
    echo "用法: xm ssh [选项|端口号]"
    echo "  xm ssh              交互式修改 SSH 端口（默认 38291）、放行防火墙并关闭密码仅允许密钥登录"
    echo "  xm ssh <1-65535>    直接指定目标 SSH 端口并执行端口与仅密钥加固"
    echo "  xm ssh 38291 --yes  无确认直接修改（仍强制校验存在 SSH 公钥，防止锁死）"
    echo "  xm ssh status       查看当前 SSH 端口、认证策略与已配置公钥"
}

apply_ssh_hardening() {
    local new_port="$1"
    local sshd_bin svc
    sshd_bin=$(ssh_find_sshd_bin)
    svc=$(ssh_detect_service_name)

    if [ -z "$sshd_bin" ] || [ ! -f /etc/ssh/sshd_config ]; then
        echo -e "${RED}❌ 未检测到 OpenSSH 服务端 (${sshd_bin:-sshd}) 或 /etc/ssh/sshd_config，无法配置！${PLAIN}"
        return 1
    fi

    local key_rows
    key_rows=$(ssh_collect_authorized_keys || true)
    if [ -z "$key_rows" ]; then
        echo -e "${RED}❌ 未检测到任何账户的 authorized_keys 公钥，已拒绝关闭密码登录！${PLAIN}"
        return 1
    fi

    local has_nonroot_key=0 cur_eff supports_kbd=0 cur_root_login="" target_root_login="prohibit-password"
    ssh_ensure_privsep_dir
    while IFS=: read -r u _ _; do
        [ -n "$u" ] && [ "$u" != "root" ] && has_nonroot_key=1
    done <<< "$key_rows"
    cur_eff=$("$sshd_bin" -T 2>/dev/null || true)
    printf '%s\n' "$cur_eff" | grep -qi '^kbdinteractiveauthentication ' && supports_kbd=1
    cur_root_login=$(printf '%s\n' "$cur_eff" | awk '$1=="permitrootlogin"{print $2; exit}')
    if [ "$cur_root_login" = "no" ] && [ "$has_nonroot_key" -eq 1 ]; then
        target_root_login="no"
    fi

    local conflict
    if conflict=$(ssh_check_port_conflict "$new_port"); then
        echo -e "${RED}❌ 端口 ${new_port}/tcp 已被其他进程占用: ${conflict}${PLAIN}"
        return 1
    fi

    # 1. 在修改并重启 SSH 前先开放防火墙端口
    open_firewall_port_xm tcp "$new_port"
    if [ "${_LAST_NFT_BLOCKED:-0}" -eq 1 ]; then
        echo -e "${RED}❌ 为防止新 SSH 端口 (${new_port}/tcp) 被本机 nftables 拦截导致失联，已中止修改！请先在 nftables 手动放行 ${new_port}/tcp 后重试。${PLAIN}"
        return 1
    fi
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ] && command -v semanage >/dev/null 2>&1; then
        semanage port -a -t ssh_port_t -p tcp "$new_port" >/dev/null 2>&1 || semanage port -m -t ssh_port_t -p tcp "$new_port" >/dev/null 2>&1 || true
    fi

    # 2. 完整备份现有 SSH 与 ssh.socket 配置以便异常时自动回滚
    local backup_dir had_socket_dir=0 was_socket_active=0
    backup_dir=$(mktemp -d /tmp/xm-ssh-bak.XXXXXX)
    cp -a /etc/ssh/sshd_config "${backup_dir}/sshd_config"
    if [ -d /etc/ssh/sshd_config.d ]; then
        mkdir -p "${backup_dir}/sshd_config.d"
        cp -a /etc/ssh/sshd_config.d/. "${backup_dir}/sshd_config.d/" 2>/dev/null || true
    fi
    if [ -d /etc/systemd/system/ssh.socket.d ]; then
        had_socket_dir=1
        mkdir -p "${backup_dir}/ssh.socket.d"
        cp -a /etc/systemd/system/ssh.socket.d/. "${backup_dir}/ssh.socket.d/" 2>/dev/null || true
    fi
    ssh_is_socket_activated && was_socket_active=1

    ssh_rollback() {
        cp -af "${backup_dir}/sshd_config" /etc/ssh/sshd_config
        rm -f /etc/ssh/sshd_config.d/00-xm-ssh.conf
        if [ -d "${backup_dir}/sshd_config.d" ]; then
            rm -rf /etc/ssh/sshd_config.d
            mkdir -p /etc/ssh/sshd_config.d
            cp -a "${backup_dir}/sshd_config.d/." /etc/ssh/sshd_config.d/ 2>/dev/null || true
        fi
        rm -f /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
        if [ "$had_socket_dir" -eq 1 ]; then
            rm -rf /etc/systemd/system/ssh.socket.d
            mkdir -p /etc/systemd/system/ssh.socket.d
            cp -a "${backup_dir}/ssh.socket.d/." /etc/systemd/system/ssh.socket.d/ 2>/dev/null || true
        else
            rmdir /etc/systemd/system/ssh.socket.d 2>/dev/null || true
        fi
        if is_systemd; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            if [ "$was_socket_active" -eq 1 ]; then
                systemctl stop "${svc}.service" >/dev/null 2>&1 || true
                systemctl restart ssh.socket >/dev/null 2>&1 || true
                systemctl start "${svc}.service" >/dev/null 2>&1 || true
            else
                systemctl restart "${svc}.service" >/dev/null 2>&1 || true
            fi
        fi
        rm -rf "$backup_dir"
    }

    # 3. 构建规则块并清理旧冲突指令（避免 Port 22 叠加或 PasswordAuthentication yes 先命中生效）
    local rule_block tmp_file f kbd_line="ChallengeResponseAuthentication no"
    [ "$supports_kbd" -eq 1 ] && kbd_line="KbdInteractiveAuthentication no"
    rule_block=$(cat << EOF
# BEGIN [xm-ssh] Managed by xm ssh
Port ${new_port}
PubkeyAuthentication yes
PasswordAuthentication no
${kbd_line}
AuthenticationMethods publickey
PermitRootLogin ${target_root_login}
# END [xm-ssh]
EOF
)

    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" = "00-xm-ssh.conf" ] && continue
        tmp_file=$(mktemp)
        awk '
            /# BEGIN \[xm-ssh\]/ { in_blk=1; next }
            /# END \[xm-ssh\]/ { in_blk=0; next }
            in_blk { next }
            /^[[:space:]]*#/{ print; next }
            tolower($1) == "match" { in_match=1; print; next }
            in_match {
                if (tolower($1) ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods)$/) {
                    print "# [xm-ssh replaced in Match] " $0
                    next
                }
                print
                next
            }
            tolower($1) ~ /^(port|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods|permitrootlogin)$/ {
                print "# [xm-ssh replaced] " $0
                next
            }
            { print }
        ' "$f" > "$tmp_file"
        chmod --reference="$f" "$tmp_file" 2>/dev/null || chmod 644 "$tmp_file"
        mv -f "$tmp_file" "$f"
    done

    local can_use_dropin=0
    if awk '
        /^[[:space:]]*#/ { next }
        tolower($1) == "match" { exit 1 }
        tolower($1) == "include" && $2 ~ /^\/etc\/ssh\/sshd_config\.d\/\*\.conf$/ { found=1; exit 0 }
        END { exit (found ? 0 : 1) }
    ' /etc/ssh/sshd_config 2>/dev/null; then
        can_use_dropin=1
    fi

    if [ "$can_use_dropin" -eq 1 ]; then
        mkdir -p /etc/ssh/sshd_config.d
        printf '%s\n' "$rule_block" > /etc/ssh/sshd_config.d/00-xm-ssh.conf
        chmod 644 /etc/ssh/sshd_config.d/00-xm-ssh.conf
    else
        rm -f /etc/ssh/sshd_config.d/00-xm-ssh.conf 2>/dev/null || true
        tmp_file=$(mktemp)
        {
            printf '%s\n\n' "$rule_block"
            cat /etc/ssh/sshd_config
        } > "$tmp_file"
        chmod 644 "$tmp_file"
        mv -f "$tmp_file" /etc/ssh/sshd_config
    fi

    # 4. 语法与生效参数校验
    if ! "$sshd_bin" -t 2>&1; then
        echo -e "${RED}❌ sshd_config 语法校验失败，已自动回滚全部配置！${PLAIN}"
        ssh_rollback
        return 1
    fi

    local new_eff eff_ports eff_pw eff_pub eff_kbd eff_auth
    new_eff=$("$sshd_bin" -T 2>/dev/null || true)
    eff_ports=$(printf '%s\n' "$new_eff" | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//')
    eff_pw=$(printf '%s\n' "$new_eff" | awk '$1=="passwordauthentication"{print $2; exit}')
    eff_pub=$(printf '%s\n' "$new_eff" | awk '$1=="pubkeyauthentication"{print $2; exit}')
    eff_kbd=$(printf '%s\n' "$new_eff" | awk '$1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication"{print $2; exit}')
    eff_auth=$(printf '%s\n' "$new_eff" | awk '$1=="authenticationmethods"{print $2; exit}')
    if [ "$eff_ports" != "$new_port" ] || [ "$eff_pw" != "no" ] || [ "$eff_pub" != "yes" ] || [ "${eff_kbd:-no}" != "no" ] || [ "$eff_auth" != "publickey" ]; then
        echo -e "${RED}❌ 生效 SSH 配置校验未达预期 (ports='${eff_ports}', pw='${eff_pw}', kbd='${eff_kbd}', pub='${eff_pub}', auth='${eff_auth}')，已自动回滚！${PLAIN}"
        ssh_rollback
        return 1
    fi

    # 5. 应用到 systemd (兼容 Ubuntu 24/26 ssh.socket 激活与传统 ssh/sshd 服务) 或 init
    if is_systemd; then
        if [ "$was_socket_active" -eq 1 ]; then
            mkdir -p /etc/systemd/system/ssh.socket.d
            {
                echo "[Socket]"
                echo "ListenStream="
                echo "ListenStream=0.0.0.0:${new_port}"
                if xm_has_kernel_ipv6; then
                    echo "BindIPv6Only=ipv6-only"
                    echo "ListenStream=[::]:${new_port}"
                fi
            } > /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
            chmod 644 /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
            systemctl daemon-reload
            systemctl stop "${svc}.service" 2>/dev/null || true
            if ! systemctl restart ssh.socket; then
                echo -e "${RED}❌ 重启 ssh.socket 失败，正在自动回滚！${PLAIN}"
                ssh_rollback
                return 1
            fi
            systemctl start "${svc}.service" 2>/dev/null || true
        else
            systemctl daemon-reload 2>/dev/null || true
            if ! systemctl restart "${svc}.service"; then
                echo -e "${RED}❌ 重启 ${svc}.service 失败，正在自动回滚！${PLAIN}"
                ssh_rollback
                return 1
            fi
        fi

        # 6. 校验新端口已真实处于 LISTEN 状态，否则立即回滚
        local port_ready=0 _i
        for _i in 1 2 3 4 5; do
            if { command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${new_port}[[:space:]]"; } || \
               { command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${new_port}[[:space:]]"; }; then
                port_ready=1
                break
            fi
            sleep 1
        done
        if [ "$port_ready" -ne 1 ]; then
            echo -e "${RED}❌ 重启后未检测到新端口 ${new_port} 正在监听，已自动回滚以免失联！${PLAIN}"
            ssh_rollback
            return 1
        fi
    else
        if command -v service >/dev/null 2>&1; then
            service "$svc" restart 2>/dev/null || true
        elif [ -x "/etc/init.d/${svc}" ]; then
            "/etc/init.d/${svc}" restart 2>/dev/null || true
        elif pidof sshd >/dev/null 2>&1; then
            kill -HUP "$(pidof sshd | awk '{print $1}')" 2>/dev/null || true
        else
            echo -e "${YELLOW}⚠️ 非 Systemd/受限容器环境，已更新 /etc/ssh 配置，请确认容器管理面板的 SSH 守护方式。${PLAIN}"
        fi
    fi

    rm -rf "$backup_dir"
    local login_user=""
    if [ -n "${SUDO_USER:-}" ] && printf '%s\n' "$key_rows" | grep -q "^${SUDO_USER}:"; then
        login_user="$SUDO_USER"
    else
        login_user=$(printf '%s\n' "$key_rows" | awk -F: '$1 != "root" {print $1; exit}')
        [ -z "$login_user" ] && login_user=$(printf '%s\n' "$key_rows" | head -n1 | cut -d: -f1)
    fi
    echo -e "${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 SSH 端口修改与仅密钥登录加固完成！${PLAIN}"
    echo -e "  - 新 SSH 端口   : ${CYAN}${new_port}/tcp${PLAIN}"
    echo -e "  - 密码/交互登录 : ${GREEN}已全部关闭${PLAIN}"
    echo -e "  - 认证方式      : ${GREEN}仅允许 SSH 公钥登录 (AuthenticationMethods publickey)${PLAIN}"
    echo -e "  - Root 登录策略 : ${CYAN}${target_root_login}${PLAIN}"
    echo -e "  - 当前可用用户  : ${CYAN}$(printf '%s\n' "$key_rows" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')${PLAIN}"
    echo -e "${YELLOW}--------------------------------------------------${PLAIN}"
    echo -e "${YELLOW}⚠️ 重要提示（防失联必看）：${PLAIN}"
    echo -e "  1. 如使用 Oracle / 阿里云 / 腾讯云 / AWS，请先在**云控制台安全组**放行 TCP ${new_port}！"
    echo -e "  2. 请**不要关闭当前 SSH 窗口**，先新开终端测试以下命令确认能正常登录："
    echo -e "     ${CYAN}ssh -p ${new_port} ${login_user}@<服务器IP>${PLAIN}"
    echo -e "${GREEN}==================================================${PLAIN}"
}

manage_ssh() {
    local arg1="${1:-}" arg2="${2:-}"
    case "$arg1" in
        help|-h|--help)
            ssh_print_help
            return 0
            ;;
        status)
            ssh_show_status
            return 0
            ;;
    esac

    local target_port="" auto_yes=0 _a
    for _a in "$@"; do
        case "$_a" in
            --yes|-y) auto_yes=1 ;;
            *)
                if [[ "$_a" =~ ^[0-9]+$ ]] && [ "$_a" -ge 1 ] && [ "$_a" -le 65535 ]; then
                    target_port="$_a"
                elif [ -n "$_a" ]; then
                    echo -e "${RED}❌ 无效参数或端口: ${_a}${PLAIN}"
                    ssh_print_help
                    return 1
                fi
                ;;
        esac
    done

    ssh_show_status

    if [ -z "$target_port" ]; then
        if [ "$auto_yes" -eq 1 ]; then
            target_port="38291"
        else
            while true; do
                local input_port=""
                read_tty -p "请输入新的 SSH 端口 [1-65535，默认 38291，输入 0 取消]: " input_port || return 1
                input_port=$(echo "$input_port" | tr -d ' \r\n')
                [ "$input_port" = "0" ] && { echo -e "${YELLOW}已取消修改。${PLAIN}"; return 0; }
                [ -z "$input_port" ] && input_port="38291"
                if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                    echo -e "${RED}❌ 端口必须是 1-65535 之间的整数！${PLAIN}"
                    continue
                fi
                local conflict=""
                if conflict=$(ssh_check_port_conflict "$input_port"); then
                    echo -e "${RED}❌ 端口 ${input_port}/tcp 已被其他服务占用: ${conflict}${PLAIN}"
                    continue
                fi
                target_port="$input_port"
                break
            done
        fi
    fi

    local key_rows
    SSH_KEYGEN_CONFIRMED=0
    key_rows=$(ssh_collect_authorized_keys || true)
    if [ -z "$key_rows" ]; then
        if [ "$auto_yes" -eq 1 ]; then
            echo -e "${RED}❌ 未在任何账户检测到 SSH 公钥，禁止 --yes 盲目关闭密码登录！${PLAIN}"
            return 1
        fi
        ssh_prompt_install_pubkey || return 1
    fi

    if [ "$auto_yes" -ne 1 ] && [ "$SSH_KEYGEN_CONFIRMED" -ne 1 ]; then
        echo -e "\n${CYAN}即将执行以下 SSH 安全修改：${PLAIN}"
        echo -e "  - 更改 SSH 监听端口为 : ${GREEN}${target_port}/tcp${PLAIN} (自动放行本机防火墙)"
        echo -e "  - 关闭密码登录        : ${GREEN}是（仅允许 SSH 公钥登录）${PLAIN}"
        echo -e "${YELLOW}  (若使用云服务器，请确认云面板安全组已放行 ${target_port}/tcp)${PLAIN}"
        local confirm=""
        read_tty -p "确认立即应用？[Y/n]: " confirm || return 1
        if [[ "$confirm" == "n" || "$confirm" == "N" ]]; then
            echo -e "${YELLOW}已取消修改。${PLAIN}"
            return 0
        fi
    fi

    apply_ssh_hardening "$target_port"
}

menu() {
    while true; do
        load_tunnel_meta
        clear 2>/dev/null || true
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}       Xray 统一综合管理控制台 (/usr/local/bin/xm)${PLAIN}"
        if [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1; then
            echo -e "       当前模式: ${CYAN}仅 Cloudflare WARP 客户端${PLAIN}"
        elif [ "$TUNNEL_MODE" = "1" ]; then
            echo -e "       当前模式: ${CYAN}容器/NAT 穿透模式 (Cloudflare Tunnel)${PLAIN}"
        elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            echo -e "       当前模式: ${CYAN}标准原生 VPS + CF 隧道双模式${PLAIN}"
        else
            echo -e "       当前模式: ${CYAN}标准原生 VPS 模式${PLAIN}"
        fi
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 查看节点链接与详细信息 (info)"
        echo -e " ${GREEN}2.${PLAIN} 启动服务 (start)"
        echo -e " ${GREEN}3.${PLAIN} 停止服务 (stop)"
        echo -e " ${GREEN}4.${PLAIN} 重启服务 (restart)"
        echo -e " ${GREEN}5.${PLAIN} 查看详细运行状态 (status)"
        echo -e " ${GREEN}6.${PLAIN} 查看实时日志 (log)"
        echo -e "--------------------------------------------------"
        echo -e " ${GREEN}7.${PLAIN} 更换/自定义 用户 UUID (uuid)"
        if [ "$TUNNEL_MODE" = "1" ]; then
            echo -e " ${GREEN}8.${PLAIN} 修改/更新 Cloudflare Tunnel Token (token)"
        elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 附加隧道 (tunnel) ${GREEN}[已开启]${PLAIN}"
        else
            echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 附加隧道 (tunnel) ${YELLOW}[未开启]${PLAIN}"
        fi
        echo -e " ${GREEN}9.${PLAIN} 升级 Xray 官方最新内核 (update-core)"
        if is_geo_schedule_active; then
            echo -e " ${GREEN}10.${PLAIN} 管理与定时更新 geosite/geoip 规则库 (geo / geo-cron) ${GREEN}[$(geo_cron_status_str)]${PLAIN}"
        else
            echo -e " ${GREEN}10.${PLAIN} 管理与定时更新 geosite/geoip 规则库 (geo / geo-cron) ${YELLOW}[未开启]${PLAIN}"
        fi
        echo -e " ${GREEN}11.${PLAIN} 校验配置文件语法 (test)"
        echo -e " ${GREEN}12.${PLAIN} 检查/重跑系统 BBR 与网络优化 (bbr) ${GREEN}[安装默认开启]${PLAIN}"
        echo -e " ${GREEN}13.${PLAIN} 切换 Xray 日志级别 (loglevel)"
        echo -e " ${GREEN}14.${PLAIN} SSL 证书申请/查看/续期 (cert)"
        if is_using_builtin_warp_wg; then
            echo -e " ${GREEN}15.${PLAIN} 管理 WARP 内置 WireGuard 出口 (warp)"
        elif command -v warp-cli >/dev/null 2>&1; then
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 客户端 (warp)"
        elif [ -f "$WARP_CACHE_FILE" ]; then
            echo -e " ${GREEN}15.${PLAIN} 查看 WARP 内置 WireGuard 状态 (warp)"
        else
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 客户端 (warp) ${YELLOW}[未安装]${PLAIN}"
        fi
        echo -e " ${GREEN}16.${PLAIN} 仅更新 xm 管理脚本 (update-script)"
        echo -e " ${GREEN}17.${PLAIN} 一键保持当前参数重装同步最新配置 (reinstall)"
        echo -e " ${GREEN}18.${PLAIN} SSH 端口修改与仅密钥登录加固 (ssh)"
        echo -e " ${GREEN}19.${PLAIN} 管理分流路由与 WARP 多出口 (route)"
        if hy2_get_current_cc_info; then
            echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${GREEN}[已开启 | ${_HY2_CUR_BADGE}]${PLAIN}"
        else
            echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${YELLOW}[未开启]${PLAIN}"
        fi
        load_ech_meta
        local _ech_badges=()
        ech_is_direct_enabled && _ech_badges+=("直连:开") || _ech_badges+=("直连:关")
        ech_is_hy2_enabled && _ech_badges+=("Hy2:开") || _ech_badges+=("Hy2:关")
        [ "$CF_ECH_ENABLED" = "1" ] && _ech_badges+=("优选:开") || _ech_badges+=("优选:关")
        echo -e " ${GREEN}21.${PLAIN} 管理 TLS ECH 加密 SNI (ech) ${CYAN}[${_ech_badges[*]}]${PLAIN}"
        echo -e " ${GREEN}22.${PLAIN} 导出全节点 Base64 聚合订阅 (sub)"
        echo -e " ${GREEN}23.${PLAIN} 导出跨机迁移/明文重装一键命令 (migrate)"
        echo -e "--------------------------------------------------"
        echo -e " ${RED}24.${PLAIN} 彻底卸载清理组件 (uninstall)"
        echo -e " ${YELLOW}0.${PLAIN} 退出菜单"
        echo -e "${BLUE}==================================================${PLAIN}"
        read_tty -p "请输入选项 [0-24]: " choice
        case "$choice" in
            1) show_info ;;
            2) start_xray ;;
            3) stop_xray ;;
            4) restart_xray ;;
            5) status_xray ;;
            6) show_log ;;
            7) reset_uuid ;;
            8)
                if [ "$TUNNEL_MODE" = "1" ]; then
                    update_tunnel_token
                else
                    manage_native_tunnel
                fi
                ;;
            9) upgrade_core ;;
            10) manage_geo ;;
            11) test_config ;;
            12) enable_bbr ;;
            13) set_loglevel ;;
            14) manage_cert ;;
            15) manage_warp ;;
            16) update_xm_script 1 ;;
            17) reinstall_keep_params 1 ;;
            18) manage_ssh ;;
            19) manage_routes; continue ;;
            20) manage_hy2; continue ;;
            21) manage_ech; continue ;;
            22) show_sub ;;
            23) export_migrate_command ;;
            24) uninstall_xray ;;
            0) exit 0 ;;
            *) echo -e "${RED}输入无效，请重新输入！${PLAIN}" ;;
        esac
        echo ""
        read_tty -p "按回车键返回主菜单..." _pause || break
    done
}

if [ "$_CALLER_NAME" = "warp" ]; then
    if [ "$#" -eq 0 ]; then
        warp_print_help
    else
        manage_warp "$@"
    fi
    exit $?
fi

case "${1:-}" in
    info) show_info ;;
    sub|subscription) show_sub "${2:-}" ;;
    start) start_xray ;;
    stop) stop_xray ;;
    restart|res) restart_xray ;;
    reload|reload-xray) restart_xray_only ;;
    status) status_xray ;;
    log) show_log ;;
    loglevel) set_loglevel "${2:-}" ;;
    uuid) reset_uuid "${2:-}" ;;
    token) update_tunnel_token ;;
    tunnel) manage_native_tunnel "${2:-}" "${3:-}" ;;
    cert) manage_cert "${2:-}" ;;
    warp) shift; manage_warp "$@" ;;
    update-core) upgrade_core ;;
    update-cloudflared|upgrade-cloudflared) upgrade_cloudflared ;;
    update-geo) upgrade_geo ;;
    update-script|self-update|upgrade-script) update_xm_script 0 ;;
    reinstall|rebuild) shift; reinstall_keep_params 0 "$@" ;;
    migrate|export) shift; export_migrate_command "$@" ;;
    geo) shift; manage_geo "$@" ;;
    geo-cron) shift; set_geo_schedule_cli "$@" ;;
    test) test_config ;;
    bbr) enable_bbr ;;
    ssh|ssh-port) shift; manage_ssh "$@" ;;
    route|routes) shift; manage_routes "$@" ;;
    hy2|hysteria|hysteria2) shift; manage_hy2 "$@" ;;
    ech|tls-ech) shift; manage_ech "$@" ;;
    uninstall|del) shift; uninstall_xray "$@" ;;
    *) menu ;;
esac
