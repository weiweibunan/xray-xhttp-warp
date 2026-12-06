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
WARP_CACHE_FILE="/etc/xray/warp-tunnel.json"
ECH_DEFAULT_OUTER_SNI="cloudflare-ech.com"
ECH_DEFAULT_CF_CONFIG="cloudflare-ech.com+https://dns.alidns.com/dns-query"
CDN_HOST="www.shopify.com"
GEO_REPO_URL="https://github.com/Loyalsoldier/v2ray-rules-dat"
GEO_TIMER="/etc/systemd/system/xray-geo-update.timer"
GEO_SERVICE="/etc/systemd/system/xray-geo-update.service"
GEO_LOG="/var/log/xray-geo-update.log"
GEO_CRON_TAG="# xray-xhttp-warp-geo-update"

_NEEDS_ROOT=1
if [ "$_CALLER_NAME" = "warp" ]; then
    case "${1:-}" in
        help|-h|--help) _NEEDS_ROOT=0 ;;
        ""|status|info|test|logs) command -v warp-cli >/dev/null 2>&1 && _NEEDS_ROOT=0 ;;
    esac
elif [ "${1:-}" = "warp" ]; then
    case "${2:-}" in
        help|-h|--help) _NEEDS_ROOT=0 ;;
        status|info|test|logs) command -v warp-cli >/dev/null 2>&1 && _NEEDS_ROOT=0 ;;
    esac
elif [ "${1:-}" = "trace" ] || [ "${1:-}" = "sniff" ] || [ "${1:-}" = "watch" ] || [ "${1:-}" = "online" ] || [ "${1:-}" = "clients" ] || [ "${1:-}" = "conn" ]; then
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

is_systemd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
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
    local cert_file ip sni node_addr path_h3 path_xc port_h3 port_xc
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
        echo -e "${YELLOW}⚠️ 检测到通配符证书 (${sni})，直连地址将使用服务器 IP，请按需在客户端调整 SNI/Host 为真实子域。${PLAIN}"
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path")
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path")
    port_h3=$(get_inbound_field "xhttp-h3-in" "port")
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")

    [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    [ -z "$port_h3" ] && port_h3=8443
    [ -z "$port_xc" ] && port_xc=443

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
    echo -e "${YELLOW}vless://${uuid}@${CDN_HOST}:${port_xc}?encryption=none&security=tls&sni=${sni}&host=${sni}&type=xhttp&path=${path_xc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify${PLAIN}"
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🛡️ 节点 2：【VLESS - XHTTP - TCP ${port_xc} 直连】${PLAIN}(无 CDN 延迟损耗)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls&sni=${sni}&host=${sni}&type=xhttp&path=${path_xc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}${PLAIN}"
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🚀 节点 3：【VLESS - XHTTP - H3 ${port_h3} 直连】${PLAIN}(QUIC/UDP 抗丢包)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls&sni=${sni}&host=${sni}&alpn=h3&type=xhttp&path=${path_h3}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}${PLAIN}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        [ -z "$port_xt" ] && port_xt="${CF_LOCAL_PORT:-8080}"
        local tun_dom="${CF_TUNNEL_DOMAIN:-${sni}}"
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}☁️  节点 4：【VLESS - XHTTP - Cloudflare Tunnel 优选】${PLAIN}(免端口/内网回源)"
        echo -e "${YELLOW}vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${tun_dom}&host=${tun_dom}&type=xhttp&path=${path_xt}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选${PLAIN}"
        echo -e "  💡 Zero Trust Public Hostname (${CYAN}${tun_dom}${PLAIN}) 请指向: ${GREEN}HTTP -> 127.0.0.1:${port_xt}${PLAIN}"
    fi
    local hy2_uri hy2_port
    hy2_uri=$(hy2_build_share_uri "$ip" 2>/dev/null || true)
    if [ -n "$hy2_uri" ]; then
        hy2_port=$(get_inbound_field "hysteria2-in" "port")
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}⚡ 附加节点：【Hysteria2 - UDP 加速 (${hy2_port:-18443}/udp)】${PLAIN}(抗弱网丢包/共用分流规则)"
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
        local path_xc domain
        path_xc=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
        if [ -n "$CF_TUNNEL_DOMAIN" ]; then
            domain="$CF_TUNNEL_DOMAIN"
        else
            domain=$(fetch_public_ip)
        fi
        echo "vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${domain}&host=${domain}&type=xhttp&path=${path_xc}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选"
        return 0
    fi

    local cert_file ip sni node_addr path_h3 path_xc port_h3 port_xc path_xt
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    [ -z "$cert_file" ] && [ -f "/etc/xray/cert/cert.crt" ] && cert_file="/etc/xray/cert/cert.crt"
    ip=$(fetch_public_ip)
    sni=$(extract_sni_from_cert "$cert_file")
    if [ -z "$sni" ]; then
        sni="$ip"
        node_addr=$(format_host_for_url "$ip")
    elif [[ "$sni" == \*.* ]]; then
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path"); [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path"); [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    port_h3=$(get_inbound_field "xhttp-h3-in" "port"); [ -z "$port_h3" ] && port_h3=8443
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port"); [ -z "$port_xc" ] && port_xc=443
    path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")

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

    echo "vless://${uuid}@${CDN_HOST}:${port_xc}?encryption=none&security=tls&sni=${sni}&host=${sni}&type=xhttp&path=${path_xc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify"
    echo "vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls&sni=${sni}&host=${sni}&type=xhttp&path=${path_xc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}"
    echo "vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls&sni=${sni}&host=${sni}&alpn=h3&type=xhttp&path=${path_h3}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        local tun_dom="${CF_TUNNEL_DOMAIN:-${sni}}"
        echo "vless://${uuid}@${CDN_HOST}:443?encryption=none&security=tls&sni=${tun_dom}&host=${tun_dom}&type=xhttp&path=${path_xt}&mode=auto${cf_ech_qs}#XHTTP-CF-Tunnel-优选"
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
        ( set -a; . "$TUNNEL_ENV"; exec nohup "$CF_BIN" tunnel --no-autoupdate --loglevel warn run ) >/var/log/cloudflared.log 2>&1 &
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
            systemctl status cloudflared --no-pager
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
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate run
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
    local port="$1" line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    fi
    [ -z "$line" ] && return 1
    echo "$line" | grep -qE '"xray"|[0-9]+/xray' && return 1
    echo "$line"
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
        if [ -z "$_INPUT_CF_TOKEN" ]; then
            echo -e "${RED}❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！${PLAIN}"
        elif [[ ! "$_INPUT_CF_TOKEN" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
            echo -e "${RED}❌ Token 格式非法（请仅输入纯 Token，不要包含 cloudflared 命令、引号或空白字符），请重新检查！${PLAIN}"
        else
            break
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
            conflict=$(is_tcp_port_occupied_by_other "$input_port" || true)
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
        systemctl restart cloudflared
    else
        stop_proc_graceful cloudflared
        start_cloudflared_container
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
            restart_xray
            echo -e "${GREEN}✅ 标准 VPS 的 Cloudflare Tunnel 附加隧道已开启/更新！${PLAIN}"
            show_info
            ;;
        disable|off|remove)
            if [ "$CF_TUNNEL_ENABLED" != "1" ] && [ "$has_xt" != "1" ] && [ ! -f "$TUNNEL_ENV" ]; then
                echo -e "${YELLOW}💡 当前标准 VPS 未开启 Cloudflare Tunnel 附加隧道，无需关闭。${PLAIN}"
                return 0
            fi
            if [ "$flag" != "--yes" ]; then
                local confirm=""
                read_tty -p "⚠️ 确认关闭并移除标准 VPS 的 Cloudflare Tunnel 附加隧道吗？(y/n): " confirm || return 0
                if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
                    echo -e "${YELLOW}已取消操作。${PLAIN}"
                    return 0
                fi
            fi

            if is_systemd; then
                systemctl stop cloudflared 2>/dev/null || true
                systemctl disable cloudflared 2>/dev/null || true
                rm -f /etc/systemd/system/cloudflared.service
                systemctl daemon-reload
            else
                stop_proc_graceful cloudflared
            fi

            if command -v jq >/dev/null 2>&1; then
                local tmp_dir tmp_cfg
                tmp_dir=$(mktemp -d)
                tmp_cfg="${tmp_dir}/config.json"
                jq '.inbounds = ((.inbounds // []) | map(select(.tag != "xhttp-tunnel-in")))' "$CONFIG" > "$tmp_cfg"
                if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                    chmod 600 "$tmp_cfg"
                    mv -f "$tmp_cfg" "$CONFIG"
                else
                    echo -e "${RED}❌ 移除隧道入站后配置校验失败，已保留原配置！${PLAIN}"
                    rm -rf "$tmp_dir"
                    return 1
                fi
                rm -rf "$tmp_dir"
            fi

            rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" /var/log/cloudflared.log
            restart_xray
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
    if echo "$line" | grep -qE '"xray"|[0-9]+/xray' && [ -n "$cur_hy2_port" ] && [ "$port" = "$cur_hy2_port" ]; then
        return 1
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

hy2_cert_is_trusted_domain() {
    local cert_file="$1" sni="${2:-}" issuer="" subj=""
    [ -f "$cert_file" ] || return 1
    [ -n "$sni" ] || return 1
    [[ "$sni" == \*.* ]] && return 1
    issuer=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)
    subj=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' || true)
    [ -n "$issuer" ] && [ "$issuer" = "$subj" ] && return 1
    return 0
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
        san_ext="subjectAltName=IP:${ip}"
    else
        san_ext="subjectAltName=DNS:${ip}"
    fi
    if openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=${ip}" -addext "$san_ext" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1 || \
       openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=${ip}" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1; then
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
    if hy2_cert_is_trusted_domain "$cert_file" "$sni"; then
        host_addr=$(format_host_for_url "$sni")
        sni_qs="$sni"
        insecure_flag=0
    else
        host_addr=$(format_host_for_url "$ip")
        if [ -n "$sni" ] && [[ "$sni" != \*.* ]]; then
            sni_qs="$sni"
        else
            sni_qs=""
        fi
        insecure_flag=1
    fi

    [ -n "$sni_qs" ] && qs="${qs:+${qs}&}sni=$(hy2_uri_encode "$sni_qs")"
    [ "$insecure_flag" -eq 1 ] && qs="${qs:+${qs}&}insecure=1"
    local hy2_ech_keys hy2_ech_cfg=""
    hy2_ech_keys=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$hy2_ech_keys" ]; then
        hy2_ech_cfg=$(ech_derive_config_list "$hy2_ech_keys" 2>/dev/null || true)
        [ -n "$hy2_ech_cfg" ] && qs="${qs:+${qs}&}ech=$(hy2_uri_encode "$hy2_ech_cfg")"
    fi
    if [ -n "$obfs_pw" ]; then
        qs="${qs:+${qs}&}obfs=salamander&obfs-password=$(hy2_uri_encode "$obfs_pw")"
    fi

    local auth_enc
    auth_enc=$(hy2_uri_encode "$auth")
    if [ -n "$qs" ]; then
        echo "hysteria2://${auth_enc}@${host_addr}:${port}?${qs}#Hysteria2-${port}"
    else
        echo "hysteria2://${auth_enc}@${host_addr}:${port}#Hysteria2-${port}"
    fi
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
    local port auth obfs_pw cert_file brutal_up brutal_down share_uri pin_sha256="" sni_chk=""
    local ech_keys_hy2 ech_cfg_hy2="" ech_outer_hy2=""
    port=$(echo "$hy2_json" | jq -r '.port // "未知"')
    auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // .streamSettings.hysteriaSettings.auth // "未知"')
    obfs_pw=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
    cert_file=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // "未知"')
    brutal_up=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty')
    brutal_down=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty')
    ech_keys_hy2=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$ech_keys_hy2" ]; then
        ech_cfg_hy2=$(ech_derive_config_list "$ech_keys_hy2" 2>/dev/null || true)
        [ -n "$ech_cfg_hy2" ] && ech_outer_hy2=$(ech_extract_public_name "$ech_cfg_hy2" 2>/dev/null || true)
    fi
    share_uri=$(hy2_build_share_uri || true)
    if [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1; then
        sni_chk=$(extract_sni_from_cert "$cert_file")
        if ! hy2_cert_is_trusted_domain "$cert_file" "$sni_chk"; then
            local tmp_der
            tmp_der=$(mktemp)
            if openssl x509 -in "$cert_file" -outform der -out "$tmp_der" 2>/dev/null; then
                pin_sha256=$(compute_sha256 "$tmp_der")
            fi
            rm -f "$tmp_der"
        fi
    fi

    echo -e "  节点状态   : ${GREEN}已开启 (Xray 原生 Hysteria2)${PLAIN}"
    echo -e "  UDP 端口   : ${CYAN}${port}/udp${PLAIN}"
    echo -e "  认证密码   : ${CYAN}${auth}${PLAIN}"
    if [ -n "$obfs_pw" ]; then
        echo -e "  UDP 混淆   : ${GREEN}salamander${PLAIN} (密码: ${CYAN}${obfs_pw}${PLAIN})"
    else
        echo -e "  UDP 混淆   : ${YELLOW}未开启 (标准 QUIC 伪装)${PLAIN}"
    fi
    if [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; then
        echo -e "  Brutal 限速: ${CYAN}上行 ${brutal_up:-默认} / 下行 ${brutal_down:-默认}${PLAIN}"
    else
        echo -e "  拥塞控制   : ${CYAN}默认自适应${PLAIN}"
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

    local cli_port="" cli_auth="" cli_obfs="" cli_brutal="" no_obfs=0 auto_yes=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --port|-p) [ $# -ge 2 ] || { echo -e "${RED}❌ --port 缺少参数！${PLAIN}"; return 1; }; cli_port="$2"; shift 2 ;;
            --auth|-a) [ $# -ge 2 ] || { echo -e "${RED}❌ --auth 缺少参数！${PLAIN}"; return 1; }; cli_auth="$2"; shift 2 ;;
            --obfs) [ $# -ge 2 ] || { echo -e "${RED}❌ --obfs 缺少参数！${PLAIN}"; return 1; }; cli_obfs="$2"; shift 2 ;;
            --no-obfs) no_obfs=1; shift ;;
            --brutal) [ $# -ge 2 ] || { echo -e "${RED}❌ --brutal 缺少参数！${PLAIN}"; return 1; }; cli_brutal="$2"; shift 2 ;;
            --yes|-y) auto_yes=1; shift ;;
            *) echo -e "${RED}❌ 未知参数: $1${PLAIN}"; return 1 ;;
        esac
    done

    local cur_hy2_json cur_port cur_auth cur_obfs cur_up cur_down cur_ech_keys h3_port xc_port xt_port socks_port default_port ip
    cur_hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    cur_port=$(echo "$cur_hy2_json" | jq -r '.port // empty' 2>/dev/null || true)
    cur_auth=$(echo "$cur_hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty' 2>/dev/null || true)
    cur_obfs=$(echo "$cur_hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' 2>/dev/null | head -n1 || true)
    cur_up=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_down=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_ech_keys=$(echo "$cur_hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty' 2>/dev/null || true)
    if [ -z "$cur_hy2_json" ] && [ -z "$cur_ech_keys" ]; then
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

    local brutal_raw=""
    if [ -n "$cli_brutal" ]; then
        [ "$cli_brutal" != "0" ] && [ "$cli_brutal" != "off" ] && brutal_raw="$cli_brutal"
    elif [ "$auto_yes" -ne 1 ]; then
        if [ -n "$cur_up" ] && [ -n "$cur_down" ]; then
            read_tty -p "可选 Brutal 上下行带宽 Mbps [回车保持现有 ${cur_up}/${cur_down}，输入 0 关闭]: " brutal_raw || brutal_raw=""
            brutal_raw=$(echo "$brutal_raw" | tr -d ' \r\n')
            if [ -z "$brutal_raw" ]; then
                brutal_raw="${cur_up}/${cur_down}"
            elif [ "$brutal_raw" = "0" ] || [ "$brutal_raw" = "off" ]; then
                brutal_raw=""
            fi
        else
            read_tty -p "可选 Brutal 上下行带宽 Mbps（如 100/200，回车不限制使用默认）: " brutal_raw || brutal_raw=""
            brutal_raw=$(echo "$brutal_raw" | tr -d ' \r\n')
        fi
    elif [ -n "$cur_up" ] && [ -n "$cur_down" ]; then
        brutal_raw="${cur_up}/${cur_down}"
    fi
    if [ -n "$brutal_raw" ]; then
        if [[ "$brutal_raw" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
            brutal_up="${BASH_REMATCH[1]} mbps"
            brutal_down="${BASH_REMATCH[2]} mbps"
        else
            echo -e "${RED}❌ Brutal 带宽格式无效 (${brutal_raw})，应为 上行/下行 数字，如 100/200！${PLAIN}"
            return 1
        fi
    fi

    HY2_CERT_FILE=""
    HY2_KEY_FILE=""
    hy2_ensure_cert "$auto_yes" "$ip" || return 1

    local finalmask_json="{}"
    if [ -n "$hy2_obfs" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
    fi
    if [ -n "$brutal_up" ] && [ -n "$brutal_down" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg up "$brutal_up" --arg down "$brutal_down" '$fm + {quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}')
    fi

    local hy2_inbound_json
    hy2_inbound_json=$(jq -cn \
        --argjson port "$hy2_port" \
        --arg auth "$hy2_auth" \
        --arg cert "$HY2_CERT_FILE" \
        --arg key "$HY2_KEY_FILE" \
        --arg ech_keys "$cur_ech_keys" \
        --argjson fm "$finalmask_json" '
        {
            "tag": "hysteria2-in",
            "listen": "::",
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
    restart_xray_only
    echo -e "${GREEN}✅ Hysteria2 节点配置已生效（自动共享当前 WARP AI / xm route 分流规则）！${PLAIN}"
    hy2_show_status
    echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp${PLAIN}"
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
    rm -f /etc/xray/cert/hy2_self.crt /etc/xray/cert/hy2_self.key
    restart_xray_only
    echo -e "${GREEN}✅ 已关闭并移除 Hysteria2 节点（原有 XHTTP 与分流规则不受影响）！${PLAIN}"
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
        disable|off|remove|del)
            hy2_disable "$@"
            ;;
        "")
            while true; do
                echo ""
                hy2_show_status || true
                echo ""
                echo -e "${CYAN}Hysteria2 协议节点管理:${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改 Hysteria2 节点 (支持自定义 UDP 端口 / Salamander 混淆 / Brutal)"
                echo -e "  ${GREEN}2.${PLAIN} 关闭并移除 Hysteria2 节点"
                if ech_is_hy2_enabled; then
                    echo -e "  ${GREEN}3.${PLAIN} 关闭 Hysteria2 独立 TLS ECH 加密 SNI ${GREEN}[当前: 开]${PLAIN}"
                else
                    echo -e "  ${GREEN}3.${PLAIN} 开启 Hysteria2 独立 TLS ECH 加密 SNI ${YELLOW}[当前: 关]${PLAIN}"
                fi
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local c=""
                read_tty -p "请选择 [0-3]: " c || return 0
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
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            echo "用法:"
            echo "  xm hy2                        打开 Hysteria2 交互管理菜单"
            echo "  xm hy2 status                 查看 Hysteria2 状态与分享链接"
            echo "  xm hy2 enable [选项]          开启/更新 Hysteria2 (--port P --auth PW --obfs OPW --brutal UP/DOWN --yes)"
            echo "  xm hy2 disable [--yes]        关闭并移除 Hysteria2 节点"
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
            local uuid
            uuid=$(get_inbound_field "" "uuid")

            if [ -n "$tcp_k" ] && [ -n "$uuid" ]; then
                local tcp_cfg tcp_cert tcp_sni tcp_port tcp_path tcp_insec="false" p_ok p_compat p_bad
                tcp_cfg=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
                tcp_cert=$(get_inbound_field "xhttp-cdn-443-in" "cert")
                [ -z "$tcp_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && tcp_cert="/etc/xray/cert/cert.crt"
                tcp_sni=$(extract_sni_from_cert "$tcp_cert")
                if ! hy2_cert_is_trusted_domain "$tcp_cert" "$tcp_sni" || [[ "$tcp_sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$tcp_sni" == *:* ]]; then
                    tcp_insec="true"
                fi
                [ -z "$tcp_sni" ] && tcp_sni="localhost"
                tcp_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
                tcp_path=$(get_inbound_field "xhttp-cdn-443-in" "path")

                p_ok=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_ok}"
                p_compat=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_compat}"
                [ "$first_port" -eq 0 ] && first_port="$p_ok"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_ok" '$arr + [{tag:"in-tcp-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$tcp_cfg" --argjson insec "$tcp_insec" '
                    $arr + [{tag:"out-tcp-ech", protocol:"vless", settings:{vnext:[{address:"127.0.0.1", port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:{serverName:$sni, allowInsecure:$insec, echConfigList:$ech}, xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-ech"], outboundTag:"out-tcp-ech"}]')
                test_specs+=("expect_ok:${p_ok}:直连 XHTTP TCP (${tcp_port:-443}) + 正确 ECH")

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_compat" '$arr + [{tag:"in-tcp-noech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --argjson insec "$tcp_insec" '
                    $arr + [{tag:"out-tcp-noech", protocol:"vless", settings:{vnext:[{address:"127.0.0.1", port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:{serverName:$sni, allowInsecure:$insec}, xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-noech"], outboundTag:"out-tcp-noech"}]')
                test_specs+=("expect_ok:${p_compat}:直连 XHTTP TCP (${tcp_port:-443}) 无 ECH 向下兼容")

                if [ -n "$wrong_ech" ]; then
                    p_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_bad" '$arr + [{tag:"in-tcp-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$wrong_ech" --argjson insec "$tcp_insec" '
                        $arr + [{tag:"out-tcp-bad", protocol:"vless", settings:{vnext:[{address:"127.0.0.1", port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:{serverName:$sni, allowInsecure:$insec, echConfigList:$ech}, xhttpSettings:{mode:"auto", path:$path}}}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-bad"], outboundTag:"out-tcp-bad"}]')
                    test_specs+=("expect_fail:${p_bad}:直连 XHTTP TCP 错误 ECH 严格拦截测试")
                fi
            fi

            if [ -n "$h3_k" ] && [ -n "$uuid" ]; then
                local h3_cfg h3_cert h3_sni h3_port h3_path h3_insec="false" p_h3
                h3_cfg=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
                h3_cert=$(get_inbound_field "xhttp-h3-in" "cert")
                [ -z "$h3_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && h3_cert="/etc/xray/cert/cert.crt"
                h3_sni=$(extract_sni_from_cert "$h3_cert")
                if ! hy2_cert_is_trusted_domain "$h3_cert" "$h3_sni" || [[ "$h3_sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$h3_sni" == *:* ]]; then
                    h3_insec="true"
                fi
                [ -z "$h3_sni" ] && h3_sni="localhost"
                h3_port=$(get_inbound_field "xhttp-h3-in" "port")
                h3_path=$(get_inbound_field "xhttp-h3-in" "path")

                p_h3=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_h3}"
                [ "$first_port" -eq 0 ] && first_port="$p_h3"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_h3" '$arr + [{tag:"in-h3-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${h3_port:-8443}" --arg uuid "$uuid" --arg sni "$h3_sni" --arg path "$h3_path" --arg ech "$h3_cfg" --argjson insec "$h3_insec" '
                    $arr + [{tag:"out-h3-ech", protocol:"vless", settings:{vnext:[{address:"127.0.0.1", port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:{serverName:$sni, alpn:["h3"], allowInsecure:$insec, echConfigList:$ech}, xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-h3-ech"], outboundTag:"out-h3-ech"}]')
                test_specs+=("expect_ok:${p_h3}:直连 XHTTP H3 (${h3_port:-8443}/udp) + 正确 ECH")
            fi

            if [ -n "$hy2_k" ]; then
                local hy2_json hy2_cfg hy2_port hy2_auth hy2_cert hy2_sni hy2_obfs hy2_insec="false" hy2_fm_json="{}" p_hy2 p_hy2_bad
                hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
                hy2_cfg=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)
                hy2_port=$(echo "$hy2_json" | jq -r '.port // empty')
                hy2_auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty')
                hy2_cert=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
                hy2_obfs=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
                hy2_sni=$(extract_sni_from_cert "$hy2_cert")
                if ! hy2_cert_is_trusted_domain "$hy2_cert" "$hy2_sni" || [[ "$hy2_sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$hy2_sni" == *:* ]]; then
                    hy2_insec="true"
                fi
                [ -z "$hy2_sni" ] && hy2_sni="localhost"
                [ -n "$hy2_obfs" ] && hy2_fm_json=$(jq -cn --arg pw "$hy2_obfs" '{udp:[{type:"salamander", settings:{password:$pw}}]}')

                p_hy2=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2}"
                [ "$first_port" -eq 0 ] && first_port="$p_hy2"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2" '$arr + [{tag:"in-hy2-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$hy2_cfg" --argjson insec "$hy2_insec" --argjson fm "$hy2_fm_json" '
                    $arr + [{tag:"out-hy2-ech", protocol:"hysteria", settings:{version:2, address:"127.0.0.1", port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:{serverName:$sni, alpn:["h3"], allowInsecure:$insec, echConfigList:$ech}, hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-ech"], outboundTag:"out-hy2-ech"}]')
                test_specs+=("expect_ok:${p_hy2}:Hysteria2 (${hy2_port:-18443}/udp) + 正确 ECH")

                if [ -n "$wrong_ech" ]; then
                    p_hy2_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2_bad" '$arr + [{tag:"in-hy2-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$wrong_ech" --argjson insec "$hy2_insec" --argjson fm "$hy2_fm_json" '
                        $arr + [{tag:"out-hy2-bad", protocol:"hysteria", settings:{version:2, address:"127.0.0.1", port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:{serverName:$sni, alpn:["h3"], allowInsecure:$insec, echConfigList:$ech}, hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-bad"], outboundTag:"out-hy2-bad"}]')
                    test_specs+=("expect_fail:${p_hy2_bad}:Hysteria2 错误 ECH 严格拦截测试")
                fi
            fi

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
            [[ "$val" =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1
            echo "ip|geoip:${val}"
            return 0
            ;;
        ip:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:[a-z0-9][a-z0-9-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "ip|${lowered}"
                return 0
            fi
            return 1
            ;;
        src:*|source:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:[a-z0-9][a-z0-9-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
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
    load_ech_meta
    if [ "$mode" = "direct" ]; then
        [ "$action" = "on" ] && DIRECT_ECH_DISABLED="0" || DIRECT_ECH_DISABLED="1"
    elif [ "$mode" = "hy2" ]; then
        [ "$action" = "on" ] && HY2_ECH_DISABLED="0" || HY2_ECH_DISABLED="1"
    fi
    save_ech_meta
    restart_xray_only
    return 0
}

xm_detect_host_ip_stack() {
    local v4=0 v6=0
    curl -fsS4 --connect-timeout 3 --max-time 5 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 && v4=1
    curl -fsS6 --connect-timeout 3 --max-time 5 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1 && v6=1
    if [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ]; then
        if command -v ip >/dev/null 2>&1; then
            ip -4 route show default 2>/dev/null | grep -q . && v4=1
            ip -6 route show default 2>/dev/null | grep -q . && v6=1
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
    .routing.rules |= map(select((.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | not))
  elif (.routing.domainStrategy == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0) then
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
      | "  [\(.key + 1)] -> \(.value.outboundTag): \(if ($parts | length) > 0 then ($parts | join(" & ")) else "all" end)\(if (.value.outboundTag=="direct" and (.value.network? == "tcp,udp") and ($parts | length) == 1) then " (默认兜底)" elif (.value.outboundTag=="block" and (.value.ip? == ["geoip:private"]) and ($parts | length) == 1) then " (默认保护)" else "" end)"' "$CONFIG"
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
                local IFS=','
                for part in $arg; do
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
        ([to_entries[] | select(.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null)) | .key] | .[0])
      end;
    (if $new_strategy != "" then .routing.domainStrategy = $new_strategy else . end)
    | .routing.rules |= (
        reduce ($spec | to_entries[]) as $item (. // [];
          ($item.key) as $k
          | ($item.value) as $v
          | if ($v | type == "array") then
              map(
                if .outboundTag != $tag and (.[$k] | type == "array") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1) then
                  .[$k] |= (. - $v)
                else . end
              )
              | map(select((.[$k] | type != "array") or (.[$k] | length > 0)))
              | ([to_entries[] | select(.value.outboundTag == $tag and (.value[$k] | type == "array") and (([.value | keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | .key] | .[0]) as $idx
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
            earlier_geo_idx=$(jq -r --arg tag "$target" '
                (.routing.rules // []) | to_entries
                | map(select(.value.outboundTag != $tag and ((.value.domain // []) | any(startswith("geosite:")))))
                | .[0].key // empty
            ' "$CONFIG" 2>/dev/null || true)
            if [ -n "$earlier_geo_idx" ]; then
                echo -e "${CYAN}💡 提示: 规则 [$((earlier_geo_idx + 1))] 包含 geosite 宽泛匹配；若当前域名与其重叠且需优先命中 [${target}]，可执行 xm route move <新序号> $((earlier_geo_idx + 1))。${PLAIN}"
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
               ([to_entries[] | select(.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null)) | .key] | .[0])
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
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local choice=""
                read_tty -p "请选择 [0-9]: " choice || return 0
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
            return 1
            ;;
    esac
}

apply_geo_schedule() {
    local on_cal="$1"
    local cron_expr="$2"
    local desc="${3:-$on_cal}"

    if is_systemd; then
        if command -v systemd-analyze >/dev/null 2>&1; then
            if ! systemd-analyze calendar "$on_cal" >/dev/null 2>&1; then
                echo -e "${RED}❌ 无效的 Systemd OnCalendar 时间表达式: ${on_cal}${PLAIN}"
                echo -e "${YELLOW}💡 示例: '*-*-* 04:00:00' (每天04:00) 或 'Mon *-*-* 04:00:00' (每周一04:00)${PLAIN}"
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
        echo -e "${GREEN}✅ 已开启规则库定时自动更新: ${desc} (OnCalendar: ${on_cal})${PLAIN}"
        systemctl list-timers xray-geo-update.timer --no-pager 2>/dev/null || true
    else
        if [ -z "$cron_expr" ]; then
            echo -e "${RED}❌ 容器环境仅支持标准 5 段 Cron 表达式 (如 '0 4 * * *' 或 '0 4 * * 1')！${PLAIN}"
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
    [ "$quiet" != "1" ] && echo -e "${YELLOW}⏸️ 已关闭 geosite/geoip 规则库定时自动更新！${PLAIN}"
    return 0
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
        echo -e " ${GREEN}1.${PLAIN} 每天自动更新 (默认 04:00)"
        echo -e " ${GREEN}2.${PLAIN} 每周自动更新 (默认每周一 04:00) [推荐]"
        echo -e " ${GREEN}3.${PLAIN} 每 N 天自动更新 (自定义天数 1-30 与小时)"
        echo -e " ${GREEN}4.${PLAIN} 自定义 Cron / OnCalendar 表达式"
        echo -e " ${RED}5.${PLAIN} 关闭定时自动更新"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c h d expr
        read_tty -p "请输入选项 [0-5]: " c || return 1
        case "$c" in
            1)
                read_tty -p "请输入每日执行小时 [0-23, 默认 4]: " h || return 1
                set_geo_schedule_cli daily "${h:-4}"
                ;;
            2)
                read_tty -p "请输入每周一执行小时 [0-23, 默认 4]: " h || return 1
                set_geo_schedule_cli weekly "${h:-4}"
                ;;
            3)
                read_tty -p "请输入更新间隔天数 [1-30, 默认 3]: " d || return 1
                read_tty -p "请输入执行小时 [0-23, 默认 4]: " h || return 1
                set_geo_schedule_cli days "${d:-3}" "${h:-4}"
                ;;
            4)
                echo -e "${YELLOW}示例: 5段Cron '0 4 * * *' / '30 3 * * 1'，或 Systemd OnCalendar '*-*-* 04:00:00'${PLAIN}"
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
        status)
            geo_status_view
            ;;
        off|disable|stop)
            disable_geo_schedule
            ;;
        daily)
            local hour="${arg2:-4}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$((10#$hour))")
            apply_geo_schedule "*-*-* ${hh}:00:00" "0 ${hour} * * *" "每天 ${hh}:00"
            ;;
        weekly)
            local hour="${arg2:-4}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$((10#$hour))")
            apply_geo_schedule "Mon *-*-* ${hh}:00:00" "0 ${hour} * * 1" "每周一 ${hh}:00"
            ;;
        days)
            local days="${arg2:-3}"
            local hour="${arg3:-4}"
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
                        echo -e "${RED}❌ Systemd 仅支持简单 5 段 Cron 自动转换，复杂周期请直接传 OnCalendar 表达式 (如 'Mon,Thu *-*-* 04:30:00')！${PLAIN}"
                        return 1
                    fi
                else
                    apply_geo_schedule "" "$expr" "自定义 (${expr})"
                fi
            else
                if is_systemd; then
                    apply_geo_schedule "$expr" "" "自定义 (${expr})"
                else
                    echo -e "${RED}❌ 容器环境不支持 Systemd OnCalendar 格式，请输入 5 段 Cron (如 '0 4 * * *')！${PLAIN}"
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

enable_bbr() {
    echo -e "${CYAN}>>> 正在检查并开启系统 TCP BBR 加速...${PLAIN}"
    local current_cc new_cc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [ "$current_cc" = "bbr" ]; then
        echo -e "${GREEN}✅ 系统已启用 BBR 加速！当前算法：${current_cc}${PLAIN}"
        return 0
    fi

    modprobe tcp_bbr 2>/dev/null || true
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-bbr.conf << 'BBRCONF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
BBRCONF

    if [ -f /etc/sysctl.conf ]; then
        sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf 2>/dev/null || true
        sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf 2>/dev/null || true
    fi
    sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || true

    new_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [ "$new_cc" = "bbr" ]; then
        echo -e "${GREEN}🎉 成功开启 TCP BBR 加速！当前算法：${new_cc}${PLAIN}"
    else
        echo -e "${YELLOW}⚠️ 已写入配置，如容器受宿主机限制，BBR 需宿主机开启。${PLAIN}"
    fi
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
        exit 0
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
    jq -n --arg sk "$priv_key" --arg v4 "$v4" --arg v6 "$v6" --arg pk "$srv_pub" --arg ep4 "$ep4" --arg ep6 "$ep6" --arg cid "$cid" \
        '{secret_key:$sk, v4:$v4, v6:$v6, public_key:$pk, endpoint_v4:$ep4, endpoint_v6:$ep6, client_id:$cid}' > "$WARP_CACHE_FILE"
    chmod 600 "$WARP_CACHE_FILE"

    local host_v4 host_v6 chosen_ep cur_ep
    read -r host_v4 host_v6 <<< "$(xm_detect_host_ip_stack)"
    cur_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null || true)
    if [ -n "$cur_ep" ]; then
        chosen_ep="$cur_ep"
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
    [
      {"tag":"warp-ipv6-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6","dialerProxy":"warp-out"}}},
      {"tag":"warp-v6v4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6v4","dialerProxy":"warp-out"}}},
      {"tag":"warp-ipv4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4","dialerProxy":"warp-out"}}},
      $wgo
    ] as $warp_bundle
    | if ([.outbounds[]? | select(.protocol == "wireguard")] | length) > 0 then
        .outbounds |= map(if .protocol == "wireguard" then (.settings = $wgo.settings) else . end)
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

manage_warp() {
    local sub="${1:-}"
    local cli
    cli=$(command -v warp-cli || true)
    load_tunnel_meta

    if [ -z "$cli" ] || { [ "$TUNNEL_MODE" = "1" ] && ! { is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; }; }; then
        if [ "$TUNNEL_MODE" = "1" ] || [ -f "$WARP_CACHE_FILE" ] || { [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '.outbounds[]? | select(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1; }; then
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
                    systemctl disable --now warp-proxy-autoconnect.service
                    echo -e "${YELLOW}⏸️ WARP 开机自启动已关闭！${PLAIN}"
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
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/xm_ctl.sh" -o "$tmp_xm"; then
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
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/install.sh" -o "${stage_dir}/install.sh"; then
            rm -rf "$stage_dir"
            echo -e "${RED}❌ 下载 install.sh 失败，已中止重装（当前运行服务不受影响）！${PLAIN}"
            return 1
        fi
        for s in "${req_scripts[@]}"; do
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/${s}" -o "${stage_dir}/scripts/${s}"; then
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
            local tmp_dir
            tmp_dir=$(mktemp -d)
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/common.sh" -o "${tmp_dir}/common.sh" || \
               ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/install_cert.sh" -o "${tmp_dir}/install_cert.sh"; then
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

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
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
                    line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="0.0.0.0/0" && $5=="0.0.0.0/0" {print $1; exit}')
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
    fi
    if [ "${#opened[@]}" -gt 0 ]; then
        echo -e "${GREEN}✅ 已在本机防火墙 (${opened[*]}) 放行 ${port}/${proto}！${PLAIN}"
    else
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
    local target_user="" target_home=""
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -d "/home/${SUDO_USER}" ]; then
        target_user="$SUDO_USER"
        target_home="/home/${SUDO_USER}"
    else
        local cand
        for cand in ubuntu debian admin opc centos alpine; do
            if id "$cand" >/dev/null 2>&1 && [ -d "/home/${cand}" ]; then
                target_user="$cand"
                target_home="/home/${cand}"
                break
            fi
        done
    fi
    [ -z "$target_user" ] && { target_user="root"; target_home="/root"; }

    echo -e "${YELLOW}⚠️ 未在 /root/.ssh/authorized_keys 或 /home/*/.ssh/authorized_keys 检测到任何有效 SSH 公钥！${PLAIN}"
    echo -e "${RED}若此时直接关闭密码登录，你将彻底无法登录服务器！${PLAIN}"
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
            in_match { print; next }
            tolower($1) ~ /^(port|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods|permitrootlogin)$/ {
                print "# [xm-ssh replaced] " $0
                next
            }
            { print }
        ' "$f" > "$tmp_file"
        chmod --reference="$f" "$tmp_file" 2>/dev/null || chmod 644 "$tmp_file"
        mv -f "$tmp_file" "$f"
    done

    if grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
        mkdir -p /etc/ssh/sshd_config.d
        printf '%s\n' "$rule_block" > /etc/ssh/sshd_config.d/00-xm-ssh.conf
        chmod 644 /etc/ssh/sshd_config.d/00-xm-ssh.conf
    else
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
                if [ -f /proc/net/if_inet6 ]; then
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

_xm_pick_ram_dir() {
    local d
    for d in /dev/shm /run "${TMPDIR:-/tmp}"; do
        if [ -n "$d" ] && [ -d "$d" ] && [ -w "$d" ]; then
            printf '%s' "$d"
            return 0
        fi
    done
    printf '/tmp'
}

_xm_shred_file() {
    local f
    for f in "$@"; do
        [ -n "$f" ] && [ -e "$f" ] || continue
        if command -v shred >/dev/null 2>&1; then
            shred -u -z -n 1 "$f" >/dev/null 2>&1 || rm -f "$f"
        else
            : > "$f" 2>/dev/null || true
            rm -f "$f"
        fi
    done
}

_xm_cleanup_stale_trace_files() {
    local d f
    if pgrep -f 'tail -n 100 -f .*/\.xm-trace\.' >/dev/null 2>&1; then
        return 0
    fi
    for d in /dev/shm /run "${TMPDIR:-/tmp}" /tmp; do
        [ -d "$d" ] || continue
        for f in "$d"/.xm-trace.*.log "$d"/.xm-trace-stats.*; do
            [ -e "$f" ] && _xm_shred_file "$f"
        done
    done
}

trace_print_help() {
    echo "用法: xm trace [选项] [过滤关键词]"
    echo "  xm trace                    实时高亮透视全部分流命中（按 Ctrl+C 随时停止并焚毁临时缓冲）"
    echo "  xm trace google             仅显示匹配关键词的记录（支持匹配域名 / 目标IP / 来源IP / 出站名）"
    echo "  xm trace -d [关键词]        去重模式：同一 [目标域名 + 命中出口] 仅打印首次命中（抓 App 域名利器）"
    echo "  xm trace -t <秒数> [关键词] 指定自动停止秒数（1-3600，默认最长 300 秒自动收尾防遗忘）"
}

trace_routes() {
    local dedup=0 duration=300 filter_kw=""
    while [ $# -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                trace_print_help
                return 0
                ;;
            -d|--dedup|--unique|-u)
                dedup=1
                shift
                ;;
            -t|--time|--duration)
                if [ -z "${2:-}" ] || [[ ! "${2}" =~ ^[0-9]+$ ]] || [ "${2}" -lt 1 ] || [ "${2}" -gt 3600 ]; then
                    echo -e "${RED}❌ -t/--time 参数需为 1-3600 之间的秒数！${PLAIN}"
                    return 1
                fi
                duration="$2"
                shift 2
                ;;
            *)
                if [ -z "$filter_kw" ]; then
                    filter_kw="$1"
                else
                    filter_kw="${filter_kw} $1"
                fi
                shift
                ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法启用无痕分流透视！${PLAIN}"
        return 1
    fi

    _xm_cleanup_stale_trace_files

    local orig_log_json orig_lvl cur_acc
    orig_log_json=$(jq -c '.log // {"access":"none","loglevel":"error"}' "$CONFIG" 2>/dev/null || echo '{"access":"none","loglevel":"error"}')
    cur_acc=$(printf '%s' "$orig_log_json" | jq -r '.access // ""' 2>/dev/null || true)
    if [[ "$cur_acc" == *".xm-trace."* ]]; then
        orig_log_json='{"access":"none","loglevel":"error"}'
    fi
    orig_lvl=$(printf '%s' "$orig_log_json" | jq -r '.loglevel // "error"' 2>/dev/null || echo "error")

    local ram_dir trace_file stats_file tmp_dir tmp_cfg
    ram_dir=$(_xm_pick_ram_dir)
    trace_file=$(umask 077 && mktemp "${ram_dir}/.xm-trace.XXXXXX.log")
    stats_file=$(umask 077 && mktemp "${ram_dir}/.xm-trace-stats.XXXXXX")
    chmod 600 "$trace_file" "$stats_file"

    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq --arg tf "$trace_file" '
        .log.access = $tf
        | .log.error = $tf
        | .log.loglevel = "error"
    ' "$CONFIG" > "$tmp_cfg"; then
        rm -rf "$tmp_dir"
        _xm_shred_file "$trace_file" "$stats_file"
        echo -e "${RED}❌ 构建临时透视配置失败！${PLAIN}"
        return 1
    fi
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        _xm_shred_file "$trace_file" "$stats_file"
        echo -e "${RED}❌ Xray 校验临时透视配置失败，未做任何修改！${PLAIN}"
        return 1
    fi

    # 启动独立死手看门狗：即便主进程遭遇 kill -9 强杀或 SSH 异常断网，2 秒内也会自动还原配置并焚毁内存日志
    local owner_pid watchdog_pid=""
    owner_pid=$(sh -c 'echo $PPID')
    (
        trap '' HUP INT TERM
        max_ticks=$(( (duration + 20) / 2 + 1 ))
        i=0
        while [ "$i" -lt "$max_ticks" ]; do
            sleep 2
            if ! kill -0 "$owner_pid" 2>/dev/null; then
                break
            fi
            i=$((i + 1))
        done
        if [ -f "$CONFIG" ] && jq -e --arg tf "$trace_file" '(.log.access // "") == $tf' "$CONFIG" >/dev/null 2>&1; then
            wd_tmp=$(mktemp -d)
            if jq --argjson lg "$orig_log_json" '.log = $lg' "$CONFIG" > "${wd_tmp}/config.json" 2>/dev/null && \
               XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "${wd_tmp}/config.json" >/dev/null 2>&1; then
                chmod 600 "${wd_tmp}/config.json"
                mv -f "${wd_tmp}/config.json" "$CONFIG"
                restart_xray_only >/dev/null 2>&1 || true
            fi
            rm -rf "$wd_tmp"
        fi
        _xm_shred_file "$trace_file" "$stats_file"
    ) >/dev/null 2>&1 &
    watchdog_pid=$!

    trap '' INT
    (
        _cleaned=0
        _cleanup_trace_inner() {
            [ "$_cleaned" -eq 1 ] && return 0
            _cleaned=1
            [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1 || true

            local r_dir r_cfg
            r_dir=$(mktemp -d)
            r_cfg="${r_dir}/config.json"
            if [ -f "$CONFIG" ] && jq --argjson lg "$orig_log_json" '.log = $lg' "$CONFIG" > "$r_cfg" 2>/dev/null && \
               XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$r_cfg" >/dev/null 2>&1; then
                chmod 600 "$r_cfg"
                mv -f "$r_cfg" "$CONFIG"
                restart_xray_only >/dev/null 2>&1 || true
            fi
            rm -rf "$r_dir"

            echo ""
            echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
            if [ -s "$stats_file" ]; then
                awk -v G="$GREEN" -v C="$CYAN" -v B="$BLUE" -v Y="$YELLOW" -v R="$RED" -v P="$PLAIN" '
                    { total++; cnt[$1]++ }
                    END {
                        printf "%s📊 本次捕获汇总 (共 %d 条记录):%s", C, total, P
                        for (k in cnt) {
                            col = C
                            if (k == "direct") col = G
                            else if (k == "warp-v6v4-out") col = B
                            else if (k == "warp-ipv4-out") col = Y
                            else if (k == "block" || k == "ERROR") col = R
                            printf "  %s%s%s=%d", col, k, P, cnt[k]
                        }
                        printf "\n"
                    }
                ' "$stats_file"
            else
                echo -e "${YELLOW}ℹ️ 采样期间未捕获到匹配的代理连接请求。${PLAIN}"
            fi
            _xm_shred_file "$trace_file" "$stats_file"
            echo -e "${GREEN}🔒 已自动还原日志配置 (loglevel=${orig_lvl}) 并彻底焚毁内存缓冲，磁盘与 journald 零记录残留！${PLAIN}"
            echo -e "${BLUE}====================================================================${PLAIN}"
        }
        trap '_cleanup_trace_inner' EXIT
        trap 'exit 0' INT TERM HUP QUIT

        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only >/dev/null 2>&1

        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "${GREEN}     🔍 Xray 阅后即焚分流透视镜 (纯内存管道 · 退出自动无痕销毁)     ${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "  内存缓冲路径 : ${CYAN}${trace_file}${PLAIN} (不写 journald / 硬盘)"
        echo -e "  去重模式     : $([ "$dedup" -eq 1 ] && echo "${GREEN}开启 (同名目标仅显示首次命中)${PLAIN}" || echo "${YELLOW}关闭 (逐笔实时显示，可加 -d 去重)${PLAIN}")"
        [ -n "$filter_kw" ] && echo -e "  过滤关键词   : ${YELLOW}${filter_kw}${PLAIN}"
        echo -e "  最长持续时间 : ${CYAN}${duration} 秒${PLAIN} (按 ${GREEN}Ctrl+C${PLAIN} 随时结束并自动清理)"
        echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
        printf "  %-8s  %-11s  %-22s  %s\n" "时间" "接入通道" "命中出口" "协议 / 目标地址 (来源IP)"
        echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"

        local awk_prog='
        function norm_ip(s,    p) {
            sub(/^(tcp|udp):/, "", s)
            if (s ~ /^\[.*\]:[0-9]+$/) {
                sub(/^\[/, "", s); sub(/\]:[0-9]+$/, "", s)
            } else if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) {
                sub(/:[0-9]+$/, "", s)
            } else if (s ~ /^::ffff:[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) {
                sub(/^::ffff:/, "", s); sub(/:[0-9]+$/, "", s)
            }
            sub(/^::ffff:/, "", s)
            return s
        }
        function map_in(t) {
            if (t == "xhttp-cdn-443-in") return "443/XHTTP"
            if (t == "xhttp-h3-in")      return "8443/H3"
            if (t == "xhttp-tunnel-in")  return "CF-Tunnel"
            if (t == "hysteria2-in")     return "Hy2/UDP"
            return t
        }
        function fmt_out(t) {
            if (t == "direct")        return G sprintf("%-22s", "direct (原生直连)") P
            if (t == "warp-ipv6-out") return C sprintf("%-22s", "warp-ipv6 (纯IPv6)") P
            if (t == "warp-v6v4-out") return B sprintf("%-22s", "warp-v6v4 (v6优先)") P
            if (t == "warp-ipv4-out") return Y sprintf("%-22s", "warp-ipv4 (纯IPv4)") P
            if (t == "block")         return R sprintf("%-22s", "block (黑洞拦截)") P
            return C sprintf("%-22s", t) P
        }
        function strip_port(d,    h) {
            h = d
            if (h ~ /^\[.*\]:[0-9]+$/) { sub(/\]:[0-9]+$/, "]", h); return h }
            sub(/:[0-9]+$/, "", h)
            return h
        }
        {
            sub(/\r$/, "", $0)
            tm = $2
            sub(/\.[0-9]+$/, "", tm)
            if (tm !~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) tm = "--:--:--"

            if (index($0, " [Error] ") > 0) {
                msg = $0
                sub(/^.*\[Error\][[:space:]]*(\[[0-9]+\][[:space:]]*)?/, "", msg)
                if (kw != "" && index(tolower(msg), kw) == 0 && index("error", kw) == 0) next
                if (dedup == 1 && seen_err[msg]++) next
                print "ERROR" >> stats_f
                close(stats_f)
                printf "  %s%-8s  %-11s  %-22s  %s%s\n", R, tm, "CORE-ERR", "ERROR (解析/拨号失败)", msg, P
                fflush()
                next
            }

            if (match($0, /from [^ ]+ accepted [^ ]+ \[[^\]]+\]/)) {
                seg = substr($0, RSTART, RLENGTH)
                # 解析 from <src> accepted <dest> [<in> -> <out>]
                sub(/^from /, "", seg)
                sp = index(seg, " accepted ")
                if (sp == 0) next
                raw_src = substr(seg, 1, sp - 1)
                rest = substr(seg, sp + 10)
                br = index(rest, " [")
                if (br == 0) next
                raw_dst = substr(rest, 1, br - 1)
                rt = substr(rest, br + 2)
                sub(/\]$/, "", rt)

                src_ip = norm_ip(raw_src)
                proto = "tcp"
                dst = raw_dst
                if (dst ~ /^(tcp|udp):/) {
                    proto = substr(dst, 1, 3)
                    dst = substr(dst, 5)
                }

                in_tag = rt; out_tag = rt
                if (index(rt, " -> ") > 0) {
                    p2 = index(rt, " -> ")
                    in_tag = substr(rt, 1, p2 - 1)
                    out_tag = substr(rt, p2 + 4)
                } else if (index(rt, " >> ") > 0) {
                    p2 = index(rt, " >> ")
                    in_tag = substr(rt, 1, p2 - 1)
                    out_tag = substr(rt, p2 + 4)
                }
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", in_tag)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", out_tag)

                if (kw != "") {
                    hay = tolower(src_ip " " proto " " dst " " in_tag " " out_tag)
                    if (index(hay, kw) == 0) next
                }

                host_key = strip_port(dst)
                if (dedup == 1 && seen[host_key "|" out_tag]++) next

                print out_tag >> stats_f
                close(stats_f)
                printf "  %-8s  %s%-11s%s  %s  %s:%s %s(<- %s)%s\n", tm, Y, map_in(in_tag), P, fmt_out(out_tag), proto, dst, C, src_ip, P
                fflush()
            }
        }'

        local kw_lower
        kw_lower=$(printf '%s' "$filter_kw" | tr '[:upper:]' '[:lower:]')
        if command -v timeout >/dev/null 2>&1; then
            timeout "$duration" tail -n 100 -f "$trace_file" 2>/dev/null | \
                awk -v kw="$kw_lower" -v dedup="$dedup" -v stats_f="$stats_file" \
                    -v G="$GREEN" -v C="$CYAN" -v B="$BLUE" -v Y="$YELLOW" -v R="$RED" -v P="$PLAIN" "$awk_prog" || true
        else
            tail -n 100 -f "$trace_file" 2>/dev/null | \
                awk -v kw="$kw_lower" -v dedup="$dedup" -v stats_f="$stats_file" \
                    -v G="$GREEN" -v C="$CYAN" -v B="$BLUE" -v Y="$YELLOW" -v R="$RED" -v P="$PLAIN" "$awk_prog" || true
        fi
    ) || true
    trap - INT
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1 || true
    return 0
}

online_print_help() {
    echo "用法: xm online [选项]"
    echo "  xm online             零延迟读取内核套接字与连接跟踪表，秒查在线客户端 IP 与各通道连接数（不读日志、不重启）"
    echo "  xm online -r [秒数]   内存无痕采样真实客户端 IP（默认 5 秒，可穿透 Cloudflare CDN / Tunnel 提取真实 CF-Connecting-IP）"
}

online_sample_real_ips() {
    local sample_sec="${1:-5}"
    if [[ ! "$sample_sec" =~ ^[0-9]+$ ]] || [ "$sample_sec" -lt 1 ] || [ "$sample_sec" -gt 120 ]; then
        echo -e "${RED}❌ 采样秒数需为 1-120 之间的整数！${PLAIN}"
        return 1
    fi
    if [ ! -f "$CONFIG" ] || ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少配置文件 $CONFIG 或 jq！${PLAIN}"
        return 1
    fi

    _xm_cleanup_stale_trace_files
    local orig_log_json cur_acc ram_dir trace_file out_file tmp_dir tmp_cfg
    orig_log_json=$(jq -c '.log // {"access":"none","loglevel":"error"}' "$CONFIG" 2>/dev/null || echo '{"access":"none","loglevel":"error"}')
    cur_acc=$(printf '%s' "$orig_log_json" | jq -r '.access // ""' 2>/dev/null || true)
    [[ "$cur_acc" == *".xm-trace."* ]] && orig_log_json='{"access":"none","loglevel":"error"}'

    ram_dir=$(_xm_pick_ram_dir)
    trace_file=$(umask 077 && mktemp "${ram_dir}/.xm-trace.XXXXXX.log")
    out_file=$(umask 077 && mktemp "${ram_dir}/.xm-trace-stats.XXXXXX")
    chmod 600 "$trace_file" "$out_file"

    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq --arg tf "$trace_file" '.log.access = $tf | .log.error = "none" | .log.loglevel = "error"' "$CONFIG" > "$tmp_cfg" || \
       ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        _xm_shred_file "$trace_file" "$out_file"
        echo -e "${RED}❌ 构建临时采样配置失败！${PLAIN}"
        return 1
    fi

    local owner_pid watchdog_pid=""
    owner_pid=$(sh -c 'echo $PPID')
    (
        trap '' HUP INT TERM
        max_ticks=$(( (sample_sec + 16) / 2 + 1 ))
        i=0
        while [ "$i" -lt "$max_ticks" ]; do
            sleep 2
            kill -0 "$owner_pid" 2>/dev/null || break
            i=$((i + 1))
        done
        if [ -f "$CONFIG" ] && jq -e --arg tf "$trace_file" '(.log.access // "") == $tf' "$CONFIG" >/dev/null 2>&1; then
            wd_tmp=$(mktemp -d)
            if jq --argjson lg "$orig_log_json" '.log = $lg' "$CONFIG" > "${wd_tmp}/config.json" 2>/dev/null && \
               XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "${wd_tmp}/config.json" >/dev/null 2>&1; then
                chmod 600 "${wd_tmp}/config.json"
                mv -f "${wd_tmp}/config.json" "$CONFIG"
                restart_xray_only >/dev/null 2>&1 || true
            fi
            rm -rf "$wd_tmp"
        fi
        _xm_shred_file "$trace_file" "$out_file"
    ) >/dev/null 2>&1 &
    watchdog_pid=$!

    trap '' INT
    (
        _cleaned=0
        _cleanup_real() {
            [ "$_cleaned" -eq 1 ] && return 0
            _cleaned=1
            [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1 || true
            local r_dir r_cfg
            r_dir=$(mktemp -d)
            r_cfg="${r_dir}/config.json"
            if [ -f "$CONFIG" ] && jq --argjson lg "$orig_log_json" '.log = $lg' "$CONFIG" > "$r_cfg" 2>/dev/null && \
               XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$r_cfg" >/dev/null 2>&1; then
                chmod 600 "$r_cfg"
                mv -f "$r_cfg" "$CONFIG"
                restart_xray_only >/dev/null 2>&1 || true
            fi
            rm -rf "$r_dir"
            _xm_shred_file "$trace_file" "$out_file"
        }
        trap '_cleanup_real' EXIT
        trap 'exit 0' INT TERM HUP QUIT

        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only >/dev/null 2>&1

        echo -e "${CYAN}>>> 正在内存无痕采样 ${sample_sec} 秒活跃流量以穿透识别真实客户端 IP (按 Ctrl+C 可提前汇总)...${PLAIN}"
        sleep "$sample_sec" || true

        cp -f "$trace_file" "$out_file" 2>/dev/null || true
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "${GREEN}        👥 真实在线客户端 IP 穿透审计 (${sample_sec} 秒活跃采样)         ${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        awk -v G="$GREEN" -v C="$CYAN" -v Y="$YELLOW" -v P="$PLAIN" '
        function norm_ip(s) {
            sub(/^(tcp|udp):/, "", s)
            if (s ~ /^\[.*\]:[0-9]+$/) { sub(/^\[/, "", s); sub(/\]:[0-9]+$/, "", s) }
            else if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) { sub(/:[0-9]+$/, "", s) }
            else if (s ~ /^::ffff:[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) { sub(/^::ffff:/, "", s); sub(/:[0-9]+$/, "", s) }
            sub(/^::ffff:/, "", s)
            return s
        }
        function map_in(t) {
            if (t == "xhttp-cdn-443-in") return "443/XHTTP"
            if (t == "xhttp-h3-in")      return "8443/H3"
            if (t == "xhttp-tunnel-in")  return "CF-Tunnel"
            if (t == "hysteria2-in")     return "Hy2/UDP"
            return t
        }
        match($0, /from [^ ]+ accepted [^ ]+ \[[^\]]+\]/) {
            seg = substr($0, RSTART, RLENGTH)
            sub(/^from /, "", seg)
            sp = index(seg, " accepted ")
            if (sp == 0) next
            ip = norm_ip(substr(seg, 1, sp - 1))
            rest = substr(seg, sp + 10)
            br = index(rest, " [")
            if (br == 0) next
            rt = substr(rest, br + 2); sub(/\]$/, "", rt)
            in_tag = rt
            if (index(rt, " -> ") > 0) in_tag = substr(rt, 1, index(rt, " -> ") - 1)
            else if (index(rt, " >> ") > 0) in_tag = substr(rt, 1, index(rt, " >> ") - 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", in_tag)
            ch = map_in(in_tag)
            if (!(ip in ip_cnt)) ips[++n] = ip
            ip_cnt[ip]++
            if (index(ip_ch[ip], ch) == 0) ip_ch[ip] = (ip_ch[ip] == "" ? ch : ip_ch[ip] ", " ch)
            total++
        }
        END {
            if (n == 0) {
                printf "  %s采样窗口内暂无活跃请求（客户端静默待机时无新请求发往服务端）。%s\n", Y, P
            } else {
                printf "  活跃独立客户端 IP 数: %s%d 台%s  |  采样期内新请求总数: %s%d 次%s\n", G, n, P, C, total, P
                print "  ----------------------------------------------------------------"
                printf "  %-4s  %-38s  %-16s  %s\n", "序号", "真实客户端 IP (含 CF-Connecting-IP)", "接入节点通道", "请求数"
                for (i = 1; i <= n; i++) {
                    for (j = i + 1; j <= n; j++) {
                        if (ip_cnt[ips[j]] > ip_cnt[ips[i]]) {
                            t = ips[i]; ips[i] = ips[j]; ips[j] = t
                        }
                    }
                    k = ips[i]
                    printf "  [%2d]  %s%-38s%s  %-16s  %d\n", i, C, k, P, ip_ch[k], ip_cnt[k]
                }
            }
        }' "$out_file"
        echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
        echo -e "${GREEN}🔒 已还原无日志模式并彻底焚毁内存采样数据（不留存任何访问域名）。${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
    ) || true
    trap - INT
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1 || true
    return 0
}

show_online() {
    case "${1:-}" in
        help|-h|--help)
            online_print_help
            return 0
            ;;
        -r|--real|real|live|--live)
            online_sample_real_ips "${2:-5}"
            return $?
            ;;
        "") ;;
        *)
            echo -e "${RED}❌ 未知参数: $1${PLAIN}"
            online_print_help
            return 1
            ;;
    esac

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"
        return 1
    fi

    load_tunnel_meta
    local port_xc="" port_h3="" port_hy2="" port_xt=""
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")
    port_h3=$(get_inbound_field "xhttp-h3-in" "port")
    port_hy2=$(get_inbound_field "hysteria2-in" "port")
    port_xt=$(get_inbound_field "xhttp-tunnel-in" "port")
    [ "$TUNNEL_MODE" = "1" ] && [ -z "$port_xt" ] && port_xt="${CF_LOCAL_PORT:-8080}"

    local tcp_raw="" udp_ct_raw="" has_ct=0
    if [ -n "${XM_ONLINE_MOCK_TCP_FILE:-}" ] && [ -f "${XM_ONLINE_MOCK_TCP_FILE}" ]; then
        tcp_raw=$(cat "$XM_ONLINE_MOCK_TCP_FILE")
    elif command -v ss >/dev/null 2>&1; then
        tcp_raw=$(ss -tn state established 2>/dev/null | tail -n +2 || true)
    elif command -v netstat >/dev/null 2>&1; then
        tcp_raw=$(netstat -tn 2>/dev/null | awk '$6 == "ESTABLISHED" {print $4, $5}' || true)
    fi

    if [ -n "${XM_ONLINE_MOCK_CT_FILE:-}" ] && [ -f "${XM_ONLINE_MOCK_CT_FILE}" ]; then
        has_ct=1
        udp_ct_raw=$(cat "$XM_ONLINE_MOCK_CT_FILE")
    elif [ -r /proc/net/nf_conntrack ]; then
        has_ct=1
        udp_ct_raw=$(grep -E '^ipv[46][[:space:]]+[0-9]+[[:space:]]+udp[[:space:]]' /proc/net/nf_conntrack 2>/dev/null || true)
    elif [ -r /proc/net/ip_conntrack ]; then
        has_ct=1
        udp_ct_raw=$(grep -E '^udp[[:space:]]' /proc/net/ip_conntrack 2>/dev/null || true)
    elif command -v conntrack >/dev/null 2>&1; then
        udp_ct_raw=$(conntrack -L -p udp 2>/dev/null || true)
        [ -n "$udp_ct_raw" ] && has_ct=1
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}       📡 Xray 实时在线设备与内核套接字统计 (零日志 · 瞬时读取)      ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"

    awk \
        -v p_xc="$port_xc" -v p_h3="$port_h3" -v p_hy2="$port_hy2" -v p_xt="$port_xt" \
        -v tun_mode="$TUNNEL_MODE" -v cf_en="$CF_TUNNEL_ENABLED" -v has_ct="$has_ct" \
        -v G="$GREEN" -v C="$CYAN" -v B="$BLUE" -v Y="$YELLOW" -v R="$RED" -v P="$PLAIN" '
    BEGIN {
        # Cloudflare 官方边缘回源 IPv4 CIDR 网段表 (用于区分直连设备与 CF CDN 回源节点)
        cf4_n = split("173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22", cf4_raw, " ")
        for (i = 1; i <= cf4_n; i++) {
            split(cf4_raw[i], a, "/")
            cf4_net[i] = ipv4_num(a[1])
            cf4_div[i] = 2 ^ (32 - (a[2] + 0))
            cf4_blk[i] = int(cf4_net[i] / cf4_div[i])
        }
    }
    function ipv4_num(ip,    o, n) {
        n = split(ip, o, ".")
        if (n != 4) return -1
        return (((o[1] + 0) * 256 + (o[2] + 0)) * 256 + (o[3] + 0)) * 256 + (o[4] + 0)
    }
    function hex2int(h,    i, c, v, d) {
        v = 0
        h = tolower(h)
        for (i = 1; i <= length(h); i++) {
            c = substr(h, i, 1)
            d = index("0123456789abcdef", c) - 1
            if (d < 0) return -1
            v = v * 16 + d
        }
        return v
    }
    function is_cf_edge(ip,    num, i, h, h1, h2) {
        if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
            num = ipv4_num(ip)
            if (num < 0) return 0
            for (i = 1; i <= cf4_n; i++) {
                if (int(num / cf4_div[i]) == cf4_blk[i]) return 1
            }
            return 0
        }
        ip = tolower(ip)
        if (split(ip, h, ":") >= 2) {
            h1 = hex2int(h[1]); h2 = hex2int(h[2])
            if (h1 == 9216  && h2 == 51968) return 1 # 2400:cb00::/32
            if (h1 == 9734  && h2 == 18176) return 1 # 2606:4700::/32
            if (h1 == 10243 && h2 == 63488) return 1 # 2803:f800::/32
            if (h1 == 9221  && h2 == 46336) return 1 # 2405:b500::/32
            if (h1 == 9221  && h2 == 33024) return 1 # 2405:8100::/32
            if (h1 == 11279 && h2 == 62024) return 1 # 2c0f:f248::/32
            if (h1 == 10758 && h2 >= 39104 && h2 <= 39111) return 1 # 2a06:98c0::/29
        }
        return 0
    }
    function split_addr_port(tok, out,    idx, host, port) {
        delete out
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", tok)
        if (tok ~ /^\[.*\]:[0-9]+$/) {
            idx = index(tok, "]:")
            host = substr(tok, 2, idx - 2)
            port = substr(tok, idx + 2)
        } else {
            # 取最后一个冒号作为端口
            idx = length(tok)
            while (idx > 0 && substr(tok, idx, 1) != ":") idx--
            if (idx <= 1) return 0
            host = substr(tok, 1, idx - 1)
            port = substr(tok, idx + 1)
        }
        sub(/^::ffff:/, "", host)
        sub(/%.*$/, "", host)
        out["ip"] = host
        out["port"] = port
        return (port ~ /^[0-9]+$/)
    }
    function add_client(ip, ch) {
        if (ip == "" || ip == "127.0.0.1" || ip == "::1") return
        if (!(ip in dev_cnt)) devs[++ndev] = ip
        dev_cnt[ip]++
        if (index(dev_ch[ip], ch) == 0) dev_ch[ip] = (dev_ch[ip] == "" ? ch : dev_ch[ip] ", " ch)
    }
    /^TCP\t/ {
        sub(/^TCP\t/, "", $0)
        n = split($0, f, /[[:space:]]+/)
        if (n < 2) next
        # ss -tn: 本地列在倒数第 2 列，对端列在最后 1 列
        loc_tok = f[n - 1]; peer_tok = f[n]
        if (!split_addr_port(loc_tok, loc) || !split_addr_port(peer_tok, peer)) next
        lp = loc["port"]; pip = peer["ip"]
        if (p_xc != "" && lp == p_xc) {
            if (pip == "127.0.0.1" || pip == "::1") next
            if (is_cf_edge(pip)) {
                cf_edge_conns++
                if (!(pip in cf_seen)) { cf_seen[pip] = 1; cf_edge_ips++ }
            } else {
                xc_direct_conns++
                add_client(pip, "TCP:" p_xc)
            }
        } else if (p_xt != "" && lp == p_xt) {
            xt_conns++
        }
        next
    }
    /^UDP\t/ {
        sub(/^UDP\t/, "", $0)
        # 取第一组外层 src=... dst=... sport=... dport=...
        src_ip = ""; dport = ""
        n = split($0, f, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
            if (src_ip == "" && f[i] ~ /^src=/) { src_ip = substr(f[i], 5); sub(/^::ffff:/, "", src_ip) }
            else if (dport == "" && f[i] ~ /^dport=/) { dport = substr(f[i], 7) }
        }
        if (src_ip == "" || src_ip == "127.0.0.1" || src_ip == "::1") next
        if (p_h3 != "" && dport == p_h3) {
            h3_conns++
            add_client(src_ip, "H3:" p_h3)
        } else if (p_hy2 != "" && dport == p_hy2) {
            hy2_conns++
            add_client(src_ip, "Hy2:" p_hy2)
        }
        next
    }
    END {
        print "  [1] 各入站通道实时连接概览:"
        if (p_xc != "") {
            printf "      - XHTTP (%s/tcp)   : 直连活跃 %s%d%s 条  |  CF CDN 回源活跃 %s%d%s 条 (%d 个边缘节点)\n", p_xc, G, xc_direct_conns + 0, P, C, cf_edge_conns + 0, P, cf_edge_ips + 0
        }
        if (p_h3 != "") {
            if (has_ct == "1") printf "      - XHTTP-H3 (%s/udp): QUIC 活跃流 %s%d%s 条\n", p_h3, G, h3_conns + 0, P
            else               printf "      - XHTTP-H3 (%s/udp): %s当前内核未启用 nf_conntrack，可执行 xm online -r 采样统计%s\n", p_h3, Y, P
        }
        if (p_hy2 != "") {
            if (has_ct == "1") printf "      - Hysteria2 (%s/udp): QUIC 活跃流 %s%d%s 条\n", p_hy2, G, hy2_conns + 0, P
            else               printf "      - Hysteria2 (%s/udp): %s当前内核未启用 nf_conntrack，可执行 xm online -r 采样统计%s\n", p_hy2, Y, P
        }
        if (p_xt != "" && (tun_mode == "1" || cf_en == "1")) {
            printf "      - CF Tunnel (%s/tcp): 隧道回源活跃流 %s%d%s 条\n", p_xt, C, xt_conns + 0, P
        }

        print "  ------------------------------------------------------------------"
        printf "  [2] 独立直连客户端设备 IP: %s%d 台%s\n", G, ndev + 0, P
        if (ndev > 0) {
            printf "      %-4s  %-38s  %-18s  %s\n", "序号", "客户端公网 IP", "接入通道", "活跃连接/流"
            for (i = 1; i <= ndev; i++) {
                for (j = i + 1; j <= ndev; j++) {
                    if (dev_cnt[devs[j]] > dev_cnt[devs[i]]) {
                        t = devs[i]; devs[i] = devs[j]; devs[j] = t
                    }
                }
                k = devs[i]
                printf "      [%2d]  %s%-38s%s  %-18s  %d\n", i, C, k, P, dev_ch[k], dev_cnt[k]
            }
        } else if ((cf_edge_conns + xt_conns) > 0) {
            printf "      %s(当前无裸连公网 IP，现有活跃连接均经由 Cloudflare CDN / 隧道转发)%s\n", Y, P
        } else {
            printf "      %s(当前暂无活跃客户端连接)%s\n", Y, P
        }

        if ((cf_edge_conns + xt_conns) > 0 || tun_mode == "1" || ((p_h3 != "" || p_hy2 != "") && has_ct != "1")) {
            print "  ------------------------------------------------------------------"
            printf "  💡 穿透识别 CDN / 隧道背后真实客户端 IP: 执行 %sxm online -r%s (默认无痕采样 5 秒)\n", C, P
        }
    }' < <(
        [ -n "$tcp_raw" ] && printf '%s\n' "$tcp_raw" | sed 's/^/TCP\t/'
        [ -n "$udp_ct_raw" ] && printf '%s\n' "$udp_ct_raw" | sed 's/^/UDP\t/'
    )
    echo -e "${BLUE}====================================================================${PLAIN}"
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
        echo -e " ${GREEN}10.${PLAIN} 管理与定时更新 geosite/geoip 规则库 (geo / geo-cron)"
        echo -e " ${GREEN}11.${PLAIN} 校验配置文件语法 (test)"
        echo -e " ${GREEN}12.${PLAIN} 开启/检查系统 BBR 加速 (bbr)"
        echo -e " ${GREEN}13.${PLAIN} 切换 Xray 日志级别 (loglevel)"
        echo -e " ${GREEN}14.${PLAIN} SSL 证书申请/查看/续期 (cert)"
        if [ "$TUNNEL_MODE" = "1" ] && ! { is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; }; then
            echo -e " ${GREEN}15.${PLAIN} 查看 WARP 内置 WireGuard 状态 (warp)"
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
        if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
            echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${GREEN}[已开启]${PLAIN}"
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
        echo -e " ${GREEN}23.${PLAIN} 阅后即焚实时分流透视镜 (trace)"
        echo -e " ${GREEN}24.${PLAIN} 查看实时在线设备与连接数 (online)"
        echo -e "--------------------------------------------------"
        echo -e " ${RED}25.${PLAIN} 彻底卸载清理组件 (uninstall)"
        echo -e " ${YELLOW}0.${PLAIN} 退出菜单"
        echo -e "${BLUE}==================================================${PLAIN}"
        read_tty -p "请输入选项 [0-25]: " choice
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
            23)
                local _tf="" _td="" _targs=()
                read_tty -p "可选过滤关键词 (如 google/openai/block，直接回车看全部): " _tf || _tf=""
                read_tty -p "是否开启同名目标去重模式 (抓 App 域名推荐)？[y/N]: " _td || _td="n"
                [[ "$_td" == "y" || "$_td" == "Y" ]] && _targs+=("-d")
                [ -n "$_tf" ] && _targs+=("$_tf")
                trap '' INT
                ( trap - INT; trace_routes "${_targs[@]}" ) || true
                trap - INT
                ;;
            24)
                show_online
                local _or=""
                read_tty -p "输入 r 执行 5 秒无痕穿透采样真实 CF 客户端 IP [直接回车返回主菜单]: " _or || break
                if [[ "$_or" == "r" || "$_or" == "R" ]]; then
                    trap '' INT
                    ( trap - INT; online_sample_real_ips 5 ) || true
                    trap - INT
                    echo ""
                    read_tty -p "按回车键返回主菜单..." _pause || break
                fi
                continue
                ;;
            25) uninstall_xray ;;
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
    geo) shift; manage_geo "$@" ;;
    geo-cron) shift; set_geo_schedule_cli "$@" ;;
    test) test_config ;;
    bbr) enable_bbr ;;
    ssh|ssh-port) shift; manage_ssh "$@" ;;
    route|routes) shift; manage_routes "$@" ;;
    hy2|hysteria|hysteria2) shift; manage_hy2 "$@" ;;
    ech|tls-ech) shift; manage_ech "$@" ;;
    trace|sniff|watch) shift; trace_routes "$@" ;;
    online|clients|conn|connections) shift; show_online "$@" ;;
    uninstall|del) shift; uninstall_xray "$@" ;;
    *) menu ;;
esac
