#!/bin/bash
# ==============================================================================
# Xray VLESS-XHTTP (H3/TCP/CDN) + IPv6 S5 路由分流安装脚本
# ==============================================================================

set -e

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [ -f "${SCRIPT_DIR}/common.sh" ]; then
    . "${SCRIPT_DIR}/common.sh"
elif [ -f "${SCRIPT_DIR}/scripts/common.sh" ]; then
    . "${SCRIPT_DIR}/scripts/common.sh"
else
    _COMMON_TMP=$(mktemp /tmp/xray-common.XXXXXX.sh)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/scripts/common.sh" -o "$_COMMON_TMP"; then
        rm -f "$_COMMON_TMP"
        echo "❌ 下载公共函数库 scripts/common.sh 失败！"
        exit 1
    fi
    . "$_COMMON_TMP"
    rm -f "$_COMMON_TMP"
fi

for _ix_arg in "$@"; do
    case "$_ix_arg" in
        help|-h|--help)
            print_install_cli_help
            exit 0
            ;;
    esac
done

require_root
[ "$#" -gt 0 ] && parse_install_cli_args "$@"
detect_arch

if ! is_systemd; then
    export OPT_WARP_MODE="wg"
    log_info ">>> 检测到非 Systemd 环境（Alpine / OpenRC / 容器）：自动启用内置用户态 WireGuard WARP 与 OpenRC/自守护部署模式。"
fi

resolve_or_issue_xray_cert "$SCRIPT_DIR"
CERT="$CERT_PATH"
KEY="$KEY_PATH"
log_ok ">>> [XRAY 1/5] 安装必要系统依赖与默认网络调优..."
install_pkg curl unzip openssl jq ca-certificates
ensure_net_tools
ensure_bbr_and_net_tuning

SOCKS_PORT=""
if [ -n "${MIGRATE_WARP_PORT:-}" ]; then
    SOCKS_PORT="$MIGRATE_WARP_PORT"
elif command -v warp-cli >/dev/null 2>&1; then
    SOCKS_PORT=$(warp-cli --accept-tos settings 2>/dev/null | LC_ALL=C awk '
        {
            gsub(/\033\[[0-9;]*[A-Za-z]/, "")
            line = tolower($0)
            if (match(line, /warpproxy on port[[:space:]:=]+[0-9]+/) ||
                match(line, /(proxy|socks5?)[[:space:]_;,-]*port[[:space:]:=]+[0-9]+/) ||
                match(line, /mode:[[:space:]]*(warp)?proxy[^0-9]*port[[:space:]:=]+[0-9]+/)) {
                s = substr(line, RSTART, RLENGTH); sub(/^.*[^0-9]/, "", s)
                if ((s + 0) >= 1 && (s + 0) <= 65535) p = s + 0
            } else if (match(line, /127\.0\.0\.1:[0-9]+/) && p == "") {
                s = substr(line, RSTART, RLENGTH); sub(/^127\.0\.0\.1:/, "", s)
                if ((s + 0) >= 1 && (s + 0) <= 65535) p = s + 0
            }
        }
        END { if (p != "") print p }
    ' || true)
fi
if [ -z "$SOCKS_PORT" ] && [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    SOCKS_PORT=$(jq -r '([.outbounds[]? | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
fi
[[ "$SOCKS_PORT" =~ ^[0-9]+$ ]] && [ "$SOCKS_PORT" -ge 1 ] && [ "$SOCKS_PORT" -le 65535 ] || SOCKS_PORT=40000

_PREV_HAS_WG=0
_PREV_HAS_SOCKS=0
SAVED_WG_SK=""
SAVED_WG_PK=""
SAVED_WG_V4=""
SAVED_WG_V6=""
SAVED_WG_RES=""
SAVED_WG_EP=""
if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    jq -e '(.outbounds // []) | any(.protocol == "wireguard")' "$XRAY_CONFIG" >/dev/null 2>&1 && _PREV_HAS_WG=1
    jq -e '(.outbounds // []) | any(.tag == "socks-warp")' "$XRAY_CONFIG" >/dev/null 2>&1 && _PREV_HAS_SOCKS=1
    if [ "$_PREV_HAS_WG" -eq 1 ]; then
        SAVED_WG_SK=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | .settings.secretKey // empty][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        SAVED_WG_PK=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | .settings.peers[0].publicKey // empty][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        SAVED_WG_EP=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        SAVED_WG_V4=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | (.settings.address // [])[] | select(contains(".") )][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        SAVED_WG_V6=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | (.settings.address // [])[] | select(contains(":") )][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        SAVED_WG_RES=$(jq -c '([(.outbounds // [])[] | select(.protocol=="wireguard") | .settings.reserved // empty][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        [ "$SAVED_WG_RES" = "null" ] && SAVED_WG_RES=""
    fi
fi

_REQ_WARP_MODE=$(printf '%s' "${OPT_WARP_MODE:-${MIGRATE_WARP_MODE:-auto}}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
USE_BUILTIN_WARP_WG=0
if ! is_systemd; then
    USE_BUILTIN_WARP_WG=1
else
    case "$_REQ_WARP_MODE" in
        wg|wireguard|builtin)
            USE_BUILTIN_WARP_WG=1
            ;;
        client|socks|cli|warp-cli)
            USE_BUILTIN_WARP_WG=0
            ;;
        *)
            if [ "${WARP_INSTALLED_ENGINE:-}" = "wg" ]; then
                USE_BUILTIN_WARP_WG=1
            elif [ "${REINSTALL_MODE:-0}" = "1" ] && [ "$_PREV_HAS_WG" -eq 1 ] && [ "$_PREV_HAS_SOCKS" -eq 0 ]; then
                USE_BUILTIN_WARP_WG=1
            elif command -v warp-cli >/dev/null 2>&1 && systemctl is-active --quiet warp-svc 2>/dev/null; then
                USE_BUILTIN_WARP_WG=0
            elif [ -f "${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}" ] || ! command -v warp-cli >/dev/null 2>&1; then
                USE_BUILTIN_WARP_WG=1
            fi
            ;;
    esac
fi

if [ "$USE_BUILTIN_WARP_WG" -eq 1 ]; then
    log_info ">>> WARP 引擎模式: Xray 内置用户态 WireGuard (noKernelTun，免 warp-svc 守护进程)"
elif ! command -v warp-cli >/dev/null 2>&1 || { is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; }; then
    log_warn "⚠️ 未检测到运行中的 WARP SOCKS5 服务 (127.0.0.1:${SOCKS_PORT})，OpenAI/Gemini 分流需先运行 install.sh warp 安装并启动 WARP（或执行 xm warp mode wg 切换内置 WireGuard）。"
fi
_ix_has_udp_conflict() {
    local p="$1"
    if declare -F check_udp_port_conflict >/dev/null 2>&1; then
        check_udp_port_conflict "$p" >/dev/null 2>&1
        return $?
    fi
    check_port_conflict udp "$p" >/dev/null 2>&1
}

_ix_cert_has_dns_san() {
    local cf="${1:-}"
    if declare -F cert_has_dns_san >/dev/null 2>&1; then
        cert_has_dns_san "$cf"
        return $?
    fi
    [ -n "$cf" ] && [ -f "$cf" ] && command -v openssl >/dev/null 2>&1 || return 1
    local san_raw cn
    san_raw=$(openssl x509 -in "$cf" -noout -ext subjectAltName 2>/dev/null || true)
    if ! printf '%s\n' "$san_raw" | grep -qE 'DNS:|IP Address:'; then
        san_raw=$(openssl x509 -in "$cf" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi
    if printf '%s\n' "$san_raw" | grep -q 'DNS:'; then
        return 0
    fi
    if printf '%s\n' "$san_raw" | grep -q 'IP Address:'; then
        return 1
    fi
    cn=$(openssl x509 -in "$cf" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \r\n' || true)
    if [ -n "$cn" ] && [[ ! "$cn" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [[ "$cn" != *:* ]]; then
        return 0
    fi
    return 1
}

PORT_H3=""
PORT_XC=""
SAVED_PORT_H3="${SAVED_PORT_H3:-}"
SAVED_PORT_XC="${SAVED_PORT_XC:-}"
SAVED_HY2_PORT="${SAVED_HY2_PORT:-}"
SAVED_PATH_H3=""
SAVED_PATH_XC=""
SAVED_PATH_XT=""
SAVED_ECH_H3=""
SAVED_ECH_XC=""
HAS_SAVED_XT="0"
if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    [ -z "$SAVED_PORT_H3" ] && SAVED_PORT_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    [ -z "$SAVED_PORT_XC" ] && SAVED_PORT_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    [ -z "$SAVED_HY2_PORT" ] && SAVED_HY2_PORT=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_XT=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-tunnel-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_ECH_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .streamSettings.tlsSettings.echServerKeys // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_ECH_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.tlsSettings.echServerKeys // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$SAVED_PATH_XT" ] && HAS_SAVED_XT="1"
fi

PORT_XC="${OPT_PORT_XC:-${MIGRATE_PORT_XC:-${SAVED_PORT_XC:-443}}}"
resolve_free_port tcp "$PORT_XC" "TCP" "如 2053/2083/2096" || exit 1
PORT_XC="$RESOLVED_PORT"
# An existing config without Vision may reflect an explicit "xm vision disable".
resolve_vision_install_port() {
    VISION_PORT="${MIGRATE_VISION_PORT:-}"
    [ "${SKIP_VISION:-0}" != 1 ] || { VISION_PORT=""; return 0; }
    if [ -z "$VISION_PORT" ]; then
        if [ -s "$XRAY_CONFIG" ]; then
            VISION_PORT=$(jq -r '.inbounds[]? | select(.tag=="vision-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | tr -d '\r' || true)
        elif [ "${REINSTALL_MODE:-0}" != 1 ]; then
            if [ "$PORT_XC" = 9443 ] || [ "${SOCKS_PORT:-}" = 9443 ] || check_port_conflict tcp 9443 >/dev/null; then
                log_warn "9443/tcp 已占用，跳过默认 Vision。安装后可用 xm vision enable <其他端口> 启用。"
            else
                VISION_PORT=9443
                log_info "新装默认启用 Vision (9443/tcp)，请在云安全组放行该端口"
            fi
            return 0
        fi
    fi
    [ -n "$VISION_PORT" ] || return 0
    if ! [[ "$VISION_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || (( VISION_PORT > 65535 )) ||
       [ "$VISION_PORT" = "$PORT_XC" ] || check_port_conflict tcp "$VISION_PORT" >/dev/null; then
        log_err "Vision 端口无效或冲突 ($VISION_PORT/tcp)，请用 --vision-port 指定其他端口"
        return 1
    fi
}
resolve_vision_install_port || exit 1

_REQ_HY2_PORT="${OPT_HY2_PORT:-${MIGRATE_HY2_PORT:-${SAVED_HY2_PORT:-}}}"
if [ -n "${OPT_PORT_H3:-}" ]; then
    PORT_H3="$OPT_PORT_H3"
elif [ -n "${MIGRATE_PORT_H3:-}" ]; then
    PORT_H3="$MIGRATE_PORT_H3"
elif [ -n "${SAVED_PORT_H3:-}" ]; then
    PORT_H3="$SAVED_PORT_H3"
elif [ "$PORT_XC" = "443" ] && [ "$_REQ_HY2_PORT" != "443" ] && ! _ix_has_udp_conflict 443; then
    PORT_H3=443
else
    PORT_H3=8443
    if _ix_has_udp_conflict "$PORT_H3"; then
        for _cand_h3 in 8444 2087 2096 2083 2053; do
            if [ "$_cand_h3" != "$_REQ_HY2_PORT" ] && ! _ix_has_udp_conflict "$_cand_h3"; then
                PORT_H3="$_cand_h3"
                break
            fi
        done
    fi
fi
resolve_free_port udp "$PORT_H3" "H3/UDP" "如 443/2087/8443" || exit 1
PORT_H3="$RESOLVED_PORT"

HY2_PORT=""
if [ "${MIGRATE_HY2_ENABLE:-0}" = "1" ]; then
    if [ -n "${MIGRATE_HY2_PORT:-}" ]; then
        HY2_PORT="$MIGRATE_HY2_PORT"
    elif [ "$PORT_H3" = "18443" ]; then
        HY2_PORT=28443
    else
        HY2_PORT=18443
    fi
    if [ "$HY2_PORT" = "$PORT_H3" ]; then
        log_err "❌ Hysteria2 UDP 端口 (${HY2_PORT}) 不能与 XHTTP-H3 UDP 端口 (${PORT_H3}) 相同！"
        exit 1
    fi
    resolve_free_port udp "$HY2_PORT" "Hysteria2 UDP" "如 18443/28443" || exit 1
    HY2_PORT="$RESOLVED_PORT"
    if [ "$HY2_PORT" = "$PORT_H3" ]; then
        log_err "❌ Hysteria2 UDP 端口 (${HY2_PORT}) 不能与 XHTTP-H3 UDP 端口 (${PORT_H3}) 相同！"
        exit 1
    fi
fi

if ! openssl x509 -in "$CERT" -noout >/dev/null 2>&1; then
    log_err "❌ 证书文件格式无效: $CERT"
    exit 1
fi

TLS_REJECT_UNKNOWN_SNI="false"
if _ix_cert_has_dns_san "$CERT"; then
    TLS_REJECT_UNKNOWN_SNI="true"
fi

# 可选：标准原生 VPS 同时启用 Cloudflare Tunnel 隧道入栈节点
OPT_CF_TUNNEL=false
PREV_CF_ENABLED=""
[ -f "$TUNNEL_CONF" ] && PREV_CF_ENABLED=$(grep -E '^CF_TUNNEL_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)

if [ "${REINSTALL_MODE:-0}" = "1" ]; then
    if [ "$PREV_CF_ENABLED" = "1" ] || [ "$HAS_SAVED_XT" = "1" ]; then
        if load_saved_tunnel_params 8080; then
            OPT_CF_TUNNEL=true
            log_ok "✅ [一键重装] 自动保留附加 Cloudflare Tunnel (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
        else
            OPT_CF_TUNNEL=false
            log_warn "⚠️ [一键重装] 检测到附加隧道标记但缺少有效已保存 Token/域名，已自动跳过附加隧道恢复（重装后可执行 'xm 12' 重新配置）。"
        fi
    fi
elif [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    if [ -n "${MIGRATE_CF_TOKEN:-}" ] && [ -n "${MIGRATE_CF_DOMAIN:-}" ]; then
        OPT_CF_TUNNEL=true
        CF_TOKEN="$MIGRATE_CF_TOKEN"
        CF_DOMAIN="$MIGRATE_CF_DOMAIN"
        LOCAL_PORT="${MIGRATE_CF_PORT:-8080}"
        CF_PROTO_CHOICE="${MIGRATE_CF_PROTO:-auto_bench}"
        CF_IP_VERSION="${OPT_CF_IP_VERSION:-${MIGRATE_CF_IP_VERSION:-auto}}"
        CF_CDN_ENDPOINTS="${OPT_CF_CDN:-${MIGRATE_CF_CDN:-}}"
        CF_METRICS_PORT="${CF_METRICS_PORT:-43121}"
        log_ok "✅ [参数迁移] 自动启用附加 Cloudflare Tunnel (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
    else
        OPT_CF_TUNNEL=false
    fi
else
    echo -e "\n${BLUE}--------------------------------------------------${PLAIN}"
    if [ "$PREV_CF_ENABLED" = "1" ]; then
        read_tty -r -p "检测到此前已额外开启 Cloudflare Tunnel 隧道节点，是否继续保留/更新？[Y/n]: " cf_choice || cf_choice="y"
        [[ "$cf_choice" != "n" && "$cf_choice" != "N" ]] && OPT_CF_TUNNEL=true
    else
        read_tty -r -p "是否在原有节点(CDN优选/TCP/H3)基础上，额外新增 Cloudflare Tunnel 隧道节点？(可选) [y/N]: " cf_choice || cf_choice="n"
        [[ "$cf_choice" == "y" || "$cf_choice" == "Y" ]] && OPT_CF_TUNNEL=true
    fi
    if [ "$OPT_CF_TUNNEL" = "true" ]; then
        prompt_tunnel_params 8080
    fi
fi

if [ "$OPT_CF_TUNNEL" = "true" ]; then
    [ -n "${OPT_CF_IP_VERSION:-}" ] && CF_IP_VERSION="$OPT_CF_IP_VERSION"
    [ -n "${OPT_CF_CDN+set}" ] && CF_CDN_ENDPOINTS="$OPT_CF_CDN"
    while true; do
        if [[ ! "$LOCAL_PORT" =~ ^[0-9]+$ ]] || [ "$LOCAL_PORT" -lt 1 ] || [ "$LOCAL_PORT" -gt 65535 ]; then
            log_warn "⚠️ 隧道本地端口无效 (${LOCAL_PORT})，必须是 1-65535 之间的数字！"
        elif [ "$LOCAL_PORT" = "$PORT_XC" ] || [ "$LOCAL_PORT" = "$PORT_H3" ] || [ "$LOCAL_PORT" = "${HY2_PORT:-}" ] || { [ "$USE_BUILTIN_WARP_WG" -eq 0 ] && [ "$LOCAL_PORT" = "$SOCKS_PORT" ]; } || is_xray_config_port_used_common "$LOCAL_PORT" "$XRAY_CONFIG" || check_port_conflict tcp "$LOCAL_PORT" >/dev/null; then
            log_warn "⚠️ 隧道本地端口 ${LOCAL_PORT} 与其他入站/代理端口冲突或已被占用！"
        else
            break
        fi
        if [ "${REINSTALL_MODE:-0}" = "1" ] || { [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; }; then
            if _AUTO_CF_PORT=$(pick_free_loopback_tcp_port_common 18080 "$PORT_XC $PORT_H3 ${HY2_PORT:-} $SOCKS_PORT"); then
                log_warn "⚠️ 已自动切换空闲本地隧道端口: ${_AUTO_CF_PORT}（请同步检查 Zero Trust Public Hostname 端口指向）"
                LOCAL_PORT="$_AUTO_CF_PORT"
                break
            fi
            log_err "❌ 隧道本地监听端口 (${LOCAL_PORT}) 冲突且无法自动分配空闲端口！"
            exit 1
        fi
        if ! read_tty -r -p "请输入空闲本地监听端口 [如 8080/18080]: " LOCAL_PORT; then
            log_err "❌ 隧道本地监听端口 (${LOCAL_PORT}) 冲突且当前无法交互输入，请改用其他 --cf-port！"
            exit 1
        fi
        LOCAL_PORT=$(printf '%s' "$LOCAL_PORT" | tr -d ' \t\r\n')
    done
    log_info ">>> 下载并校验安装 Cloudflare 官方 cloudflared 客户端..."
    install_cloudflared
fi

resolve_install_uuid "$XRAY_CONFIG"
UUID="$RESOLVED_UUID"

log_ok ">>> [XRAY 2/5] 下载并校验官方最新 Xray 内核..."
install_xray_core

log_ok ">>> [XRAY 3/5] 下载并校验 geosite.dat 与 geoip.dat 规则库..."
ensure_dat

_ix_decode_reserved() {
    local b64="${1:-}"
    [ -n "$b64" ] || return 0
    local bytes
    bytes=$(printf '%s' "$b64" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true)
    set -- $bytes
    [ "$#" -eq 3 ] && printf '[%s, %s, %s]' "$1" "$2" "$3"
}

_ix_is_valid_wg_key() {
    [[ "${1:-}" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

_ix_default_wg_endpoint() {
    local hv4=1 hv6=0
    read -r hv4 hv6 <<< "$(detect_host_ip_stack)"
    if [ "$hv4" -eq 0 ] && [ "$hv6" -eq 1 ]; then
        printf '[2606:4700:d0::a29f:c001]:2408'
    else
        printf '162.159.192.1:2408'
    fi
}

_ix_save_warp_cache() {
    local wfile="${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}"
    local res_json="${WG_RES_JSON:-[]}"
    [[ "$res_json" =~ ^\[[0-9[:space:],]+\]$ ]] || res_json="[]"
    mkdir -p "$(dirname "$wfile")"
    (
        umask 077
        jq -n \
            --arg pk "$WG_PRIV_KEY" \
            --arg pub "$WG_PUB_KEY" \
            --arg v4 "${WG_V4%/32}" \
            --arg v6 "${WG_V6%/128}" \
            --argjson res "$res_json" \
            --arg ep "$WG_ENDPOINT" \
            --arg ep4 "${WG_EP_V4:-162.159.192.1:2408}" \
            --arg ep6 "${WG_EP_V6:-[2606:4700:d0::a29f:c001]:2408}" \
            --arg cid "${WG_CLIENT_ID:-}" \
            --arg did "${WG_DEVICE_ID:-}" \
            --arg tok "${WG_ACCESS_TOKEN:-}" \
            --arg lic "${WG_LICENSE_KEY:-}" \
            --arg act "${WG_ACCOUNT_TYPE:-free}" \
            '{
                private_key: $pk,
                secret_key: $pk,
                public_key: $pub,
                v4: $v4,
                v6: $v6,
                reserved: $res,
                endpoint: $ep,
                endpoint_v4: $ep4,
                endpoint_v6: $ep6,
                client_id: $cid,
                device_id: $did,
                access_token: $tok,
                license_key: $lic,
                account_type: $act
            }' > "$wfile"
    )
    chmod 600 "$wfile"
}

_ix_register_wg_via_api() {
    log_info ">>> 正在向 Cloudflare 官方接口注册轻量用户态 WireGuard WARP 凭据..."
    local wg_out priv pub iid tos payload resp
    wg_out=$("$XRAY_BIN" wg 2>/dev/null || true)
    priv=$(printf '%s\n' "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d '\r')
    pub=$(printf '%s\n' "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d '\r')
    _ix_is_valid_wg_key "$priv" && _ix_is_valid_wg_key "$pub" || return 1

    iid=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 22)
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)
    payload=$(jq -n --arg key "$pub" --arg iid "$iid" --arg fcm "${iid}:APA91b${iid}" --arg tos "$tos" \
        '{key:$key, install_id:$iid, fcm_token:$fcm, warp_enabled:true, tos:$tos, type:"Android", locale:"en_US"}')
    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)
    [ -n "$resp" ] || return 1

    local v4 v6 spub ep4 ep6 cid did tok act
    v4=$(printf '%s' "$resp" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
    v6=$(printf '%s' "$resp" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
    spub=$(printf '%s' "$resp" | jq -r '.config.peers[0].public_key // empty' 2>/dev/null || true)
    ep4=$(printf '%s' "$resp" | jq -r '.config.peers[0].endpoint.v4 // empty' 2>/dev/null || true)
    ep6=$(printf '%s' "$resp" | jq -r '.config.peers[0].endpoint.v6 // empty' 2>/dev/null || true)
    cid=$(printf '%s' "$resp" | jq -r '.config.client_id // empty' 2>/dev/null || true)
    did=$(printf '%s' "$resp" | jq -r '.id // empty' 2>/dev/null || true)
    tok=$(printf '%s' "$resp" | jq -r '.token // empty' 2>/dev/null || true)
    act=$(printf '%s' "$resp" | jq -r '.account.account_type // "free"' 2>/dev/null || echo "free")

    _ix_is_valid_wg_key "$spub" || spub="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    [[ "$v6" == *:* ]] || return 1
    [ -z "$v4" ] && v4="172.16.0.2"
    if [ -n "$ep4" ]; then
        ep4="${ep4%:0}"
        [[ "$ep4" == *:* ]] || ep4="${ep4}:2408"
    else
        ep4="162.159.192.1:2408"
    fi
    if [ -n "$ep6" ]; then
        ep6="${ep6%:0}"
        if [[ "$ep6" != \[* ]]; then ep6="[${ep6}]:2408"
        elif [[ "$ep6" != *]:* ]]; then ep6="${ep6}:2408"
        fi
    else
        ep6="[2606:4700:d0::a29f:c001]:2408"
    fi

    WG_PRIV_KEY="$priv"
    WG_PUB_KEY="$spub"
    WG_V4="${v4%/32}"
    WG_V6="${v6%/128}"
    WG_EP_V4="$ep4"
    WG_EP_V6="$ep6"
    WG_CLIENT_ID="$cid"
    WG_RES_JSON=$(_ix_decode_reserved "$cid")
    WG_DEVICE_ID="$did"
    WG_ACCESS_TOKEN="$tok"
    WG_ACCOUNT_TYPE="${act:-free}"
    [ -z "$WG_ENDPOINT" ] && WG_ENDPOINT=$(select_warp_wg_endpoint "$WG_EP_V4" "$WG_EP_V6" "")
    _ix_save_warp_cache
    return 0
}

_ix_bind_wg_license() {
    local lic="${1:-}"
    [ -n "$lic" ] || return 0
    if [ -z "${WG_DEVICE_ID:-}" ] || [ -z "${WG_ACCESS_TOKEN:-}" ]; then
        _ix_register_wg_via_api || return 1
    fi
    local put_payload put_resp get_resp v4 v6 cid act
    put_payload=$(jq -n --arg lic "$lic" '{license:$lic}')
    put_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X PUT "https://api.cloudflareclient.com/v0a2158/reg/${WG_DEVICE_ID}/account" \
        -H "Authorization: Bearer ${WG_ACCESS_TOKEN}" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$put_payload" 2>/dev/null || true)
    if [ -z "$put_resp" ]; then
        log_warn "⚠️ WARP+ 许可证绑定接口响应异常，将继续使用基础 WARP 凭据（安装后可执行 'xm warp license' 重试）。"
        return 1
    fi
    get_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X GET "https://api.cloudflareclient.com/v0a2158/reg/${WG_DEVICE_ID}" \
        -H "Authorization: Bearer ${WG_ACCESS_TOKEN}" \
        -H "User-Agent: okhttp/3.12.1" 2>/dev/null || true)
    if [ -n "$get_resp" ]; then
        v4=$(printf '%s' "$get_resp" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
        v6=$(printf '%s' "$get_resp" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
        cid=$(printf '%s' "$get_resp" | jq -r '.config.client_id // empty' 2>/dev/null || true)
        act=$(printf '%s' "$get_resp" | jq -r '.account.account_type // empty' 2>/dev/null || true)
        [ -n "$v4" ] && WG_V4="${v4%/32}"
        [ -n "$v6" ] && WG_V6="${v6%/128}"
        if [ -n "$cid" ]; then
            WG_CLIENT_ID="$cid"
            WG_RES_JSON=$(_ix_decode_reserved "$cid")
        fi
        [ -n "$act" ] && WG_ACCOUNT_TYPE="$act"
    fi
    [ -z "${WG_ACCOUNT_TYPE:-}" ] || [ "$WG_ACCOUNT_TYPE" = "free" ] && WG_ACCOUNT_TYPE="plus"
    WG_LICENSE_KEY="$lic"
    _ix_save_warp_cache
    log_ok "✅ 已成功绑定 WARP+ 许可证密钥！"
    return 0
}

WARP_WG_READY=0
WG_PRIV_KEY=""
WG_PUB_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
WG_V4="172.16.0.2"
WG_V6=""
WG_RES_JSON=""
WG_ENDPOINT=""
WG_EP_V4="162.159.192.1:2408"
WG_EP_V6="[2606:4700:d0::a29f:c001]:2408"
WG_CLIENT_ID=""
WG_DEVICE_ID=""
WG_ACCESS_TOKEN=""
WG_LICENSE_KEY=""
WG_ACCOUNT_TYPE="free"

if [ "$USE_BUILTIN_WARP_WG" -eq 1 ]; then
    _WFILE="${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}"
    if [ -f "$_WFILE" ]; then
        WG_PRIV_KEY=$(jq -r '.private_key // .secret_key // empty' "$_WFILE" 2>/dev/null || true)
        _CPUB=$(jq -r '.public_key // empty' "$_WFILE" 2>/dev/null || true)
        _ix_is_valid_wg_key "$_CPUB" && WG_PUB_KEY="$_CPUB"
        _CV4=$(jq -r '.v4 // empty' "$_WFILE" 2>/dev/null || true)
        [ -n "$_CV4" ] && WG_V4="${_CV4%/32}"
        _CV6=$(jq -r '.v6 // empty' "$_WFILE" 2>/dev/null || true)
        [ -n "$_CV6" ] && WG_V6="${_CV6%/128}"
        WG_EP_V4=$(jq -r '.endpoint_v4 // "162.159.192.1:2408"' "$_WFILE" 2>/dev/null || echo "162.159.192.1:2408")
        WG_EP_V6=$(jq -r '.endpoint_v6 // "[2606:4700:d0::a29f:c001]:2408"' "$_WFILE" 2>/dev/null || echo "[2606:4700:d0::a29f:c001]:2408")
        WG_ENDPOINT=$(jq -r '.endpoint // empty' "$_WFILE" 2>/dev/null || true)
        WG_CLIENT_ID=$(jq -r '.client_id // empty' "$_WFILE" 2>/dev/null || true)
        WG_DEVICE_ID=$(jq -r '.device_id // empty' "$_WFILE" 2>/dev/null || true)
        WG_ACCESS_TOKEN=$(jq -r '.access_token // empty' "$_WFILE" 2>/dev/null || true)
        WG_LICENSE_KEY=$(jq -r '.license_key // empty' "$_WFILE" 2>/dev/null || true)
        WG_ACCOUNT_TYPE=$(jq -r '.account_type // "free"' "$_WFILE" 2>/dev/null || echo "free")
        _CRES=$(jq -c 'if (.reserved | type) == "array" and (.reserved | length) == 3 then .reserved else empty end' "$_WFILE" 2>/dev/null || true)
        if [ -n "$_CRES" ]; then
            WG_RES_JSON="$_CRES"
        else
            WG_RES_JSON=$(_ix_decode_reserved "$WG_CLIENT_ID")
        fi
        if _ix_is_valid_wg_key "$WG_PRIV_KEY" && [[ "$WG_V6" == *:* ]]; then
            WARP_WG_READY=1
        fi
    fi

    if [ "$WARP_WG_READY" -eq 0 ] && _ix_is_valid_wg_key "$SAVED_WG_SK" && [[ "$SAVED_WG_V6" == *:* ]]; then
        WG_PRIV_KEY="$SAVED_WG_SK"
        _ix_is_valid_wg_key "$SAVED_WG_PK" && WG_PUB_KEY="$SAVED_WG_PK"
        [ -n "$SAVED_WG_V4" ] && WG_V4="${SAVED_WG_V4%/32}"
        WG_V6="${SAVED_WG_V6%/128}"
        WG_RES_JSON="$SAVED_WG_RES"
        WG_ENDPOINT="$SAVED_WG_EP"
        WARP_WG_READY=1
    fi

    if [ "$WARP_WG_READY" -eq 0 ]; then
        if _ix_register_wg_via_api; then
            WARP_WG_READY=1
        fi
    fi

    if [ "$WARP_WG_READY" -eq 1 ]; then
        _DESIRED_EP="${OPT_WARP_ENDPOINT:-${MIGRATE_WARP_ENDPOINT:-}}"
        if [ -n "$_DESIRED_EP" ]; then
            WG_ENDPOINT="$_DESIRED_EP"
        elif [ -n "$SAVED_WG_EP" ] && [ -z "$WG_ENDPOINT" ]; then
            WG_ENDPOINT="$SAVED_WG_EP"
        elif [ -z "$WG_ENDPOINT" ]; then
            WG_ENDPOINT=$(select_warp_wg_endpoint "$WG_EP_V4" "$WG_EP_V6" "$(_ix_default_wg_endpoint)")
        fi
        _DESIRED_LIC="${OPT_WARP_LICENSE:-${MIGRATE_WARP_LICENSE:-}}"
        if [ -n "$_DESIRED_LIC" ] && [ "$_DESIRED_LIC" != "$WG_LICENSE_KEY" ]; then
            _ix_bind_wg_license "$_DESIRED_LIC" || true
        else
            _ix_save_warp_cache
        fi
        log_ok "✅ 内置 WireGuard WARP 出口已就绪 (Endpoint: ${WG_ENDPOINT}, IPv6: ${WG_V6})"
    else
        log_warn "⚠️ 未能获取 Cloudflare WARP WireGuard 凭据，AI 流量将暂退化为直连出站（安装后可执行 'xm warp register' 一键补全）。"
    fi
elif [ -n "${OPT_WARP_LICENSE:-${MIGRATE_WARP_LICENSE:-}}" ]; then
    _CLI_LIC="${OPT_WARP_LICENSE:-${MIGRATE_WARP_LICENSE}}"
    if command -v warp-cli >/dev/null 2>&1; then
        warp-cli --accept-tos registration license "$_CLI_LIC" >/dev/null 2>&1 || \
            warp-cli --accept-tos set-license "$_CLI_LIC" >/dev/null 2>&1 || true
    fi
    _CLI_LIC_FILE="${WARP_CLIENT_LICENSE_FILE:-$(dirname "$XRAY_CONFIG")/.warp_client_license}"
    mkdir -p "$(dirname "$_CLI_LIC_FILE")" 2>/dev/null || true
    ( umask 077 && printf '%s\n' "$_CLI_LIC" > "$_CLI_LIC_FILE" ) 2>/dev/null || true
    chmod 600 "$_CLI_LIC_FILE" 2>/dev/null || true
fi

[ -z "$UUID" ] && UUID=$(generate_uuid)

if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    PATH_H3="${MIGRATE_PATH_H3:-/${UUID}-xu}"
    PATH_XC="${MIGRATE_PATH_XC:-/${UUID}-xc}"
    PATH_XT="${MIGRATE_PATH_XT:-/${UUID}-xt}"
else
    PATH_H3="${SAVED_PATH_H3:-/${UUID}-xu}"
    PATH_XC="${SAVED_PATH_XC:-/${UUID}-xc}"
    PATH_XT="${SAVED_PATH_XT:-/${UUID}-xt}"
fi

ECH_H3_JSON=""
ECH_XC_JSON=""
if [ "$TLS_REJECT_UNKNOWN_SNI" = "true" ]; then
    if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
        if [ "${MIGRATE_ECH_DIRECT:-}" != "off" ]; then
            if [ -n "${MIGRATE_ECH_KEYS:-}" ]; then
                if ! validate_ech_server_keys "$MIGRATE_ECH_KEYS"; then
                    log_err "❌ 传入的 --ech-keys 校验失败（非有效的 Xray ECH 密钥对）！"
                    exit 1
                fi
                ECH_KEYS_H3="$MIGRATE_ECH_KEYS"
                ECH_KEYS_XC="$MIGRATE_ECH_KEYS"
            else
                GEN_ECH_KEYS=$(generate_ech_server_keys || true)
                ECH_KEYS_H3="$GEN_ECH_KEYS"
                ECH_KEYS_XC="$GEN_ECH_KEYS"
            fi
            [ -n "$ECH_KEYS_H3" ] && ECH_H3_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_H3}\""
            [ -n "$ECH_KEYS_XC" ] && ECH_XC_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_XC}\""
        fi
    elif ! is_ech_explicitly_disabled direct; then
        ECH_KEYS_H3="${SAVED_ECH_H3:-}"
        ECH_KEYS_XC="${SAVED_ECH_XC:-}"
        if [ -z "$ECH_KEYS_H3" ] && [ -z "$ECH_KEYS_XC" ]; then
            GEN_ECH_KEYS=$(generate_ech_server_keys || true)
            ECH_KEYS_H3="$GEN_ECH_KEYS"
            ECH_KEYS_XC="$GEN_ECH_KEYS"
        else
            ECH_KEYS_H3="${ECH_KEYS_H3:-$ECH_KEYS_XC}"
            ECH_KEYS_XC="${ECH_KEYS_XC:-$ECH_KEYS_H3}"
        fi
        [ -n "$ECH_KEYS_H3" ] && ECH_H3_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_H3}\""
        [ -n "$ECH_KEYS_XC" ] && ECH_XC_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_XC}\""
    fi
fi

TUNNEL_INBOUND_JSON=""
if [ "$OPT_CF_TUNNEL" = "true" ]; then
    TUNNEL_INBOUND_JSON=",{
      \"tag\": \"xhttp-tunnel-in\",
      \"listen\": \"127.0.0.1\",
      \"port\": ${LOCAL_PORT},
      \"protocol\": \"vless\",
      \"settings\": {
        \"clients\": [
          {
            \"id\": \"${UUID}\",
            \"flow\": \"\"
          }
        ],
        \"decryption\": \"none\"
      },
      \"streamSettings\": {
        \"network\": \"xhttp\",
        \"security\": \"none\",
        \"sockopt\": {
          \"tcpFastOpen\": true,
          \"tcpKeepAliveIdle\": 60,
          \"tcpNoDelay\": true,
          \"trustedXForwardedFor\": [
            \"CF-Connecting-IP\"
          ]
        },
        \"xhttpSettings\": {
          \"mode\": \"auto\",
          \"path\": \"${PATH_XT}\",
          \"xPaddingBytes\": \"100-1000\",
          \"scMaxEachPostBytes\": 1000000,
          \"scMaxBufferedPosts\": 30,
          \"scStreamUpServerSecs\": \"20-80\",
          \"headers\": {
            \"Server\": \"nginx\"
          }
        }
      },
      \"sniffing\": {
        \"enabled\": true,
        \"destOverride\": [\"http\", \"tls\", \"quic\"],
        \"metadataOnly\": false
      }
    }"
fi

log_ok ">>> [XRAY 4/5] 生成并校验 /etc/xray/config.json 配置文件..."
TMP_CFG_DIR=$(mktemp -d)
TMP_CFG="${TMP_CFG_DIR}/config.json"
trap 'install_config_finish failed || true; rm -rf "${TMP_CFG_DIR:-}"; cleanup_cf_bench_handoff_probe 2>/dev/null || true' EXIT
install_config_begin || exit 1

DNS_SERVERS_JSON=$(build_xray_dns_servers_json)
LISTEN_ADDR=$(get_xray_listen_addr)
XRAY_LOGLEVEL="${MIGRATE_LOGLEVEL:-error}"
case "$XRAY_LOGLEVEL" in error|warning|info|debug|none) ;; *) XRAY_LOGLEVEL="error" ;; esac
if [ "$XRAY_LOGLEVEL" = "error" ] || [ "$XRAY_LOGLEVEL" = "none" ]; then
    XRAY_LOG_JSON="\"access\": \"none\",
    \"loglevel\": \"${XRAY_LOGLEVEL}\""
else
    XRAY_LOG_JSON="\"loglevel\": \"${XRAY_LOGLEVEL}\""
fi

if [ "$USE_BUILTIN_WARP_WG" -eq 1 ] && [ "$WARP_WG_READY" -eq 1 ]; then
    _WG_RES_LINE=""
    if [[ "${WG_RES_JSON:-}" =~ ^\[[0-9[:space:],]+\]$ ]] && [ "$WG_RES_JSON" != "[]" ]; then
        _WG_RES_LINE="\"reserved\": ${WG_RES_JSON},"
    fi
    _WG_STACK_HINT="${XM_FORCE_HOST_STACK:-${XM_TEST_HOST_STACK:-auto}}"
    case "$_WG_STACK_HINT" in
        "1 0"|v4|ipv4|4) _WG_HV4=1; _WG_HV6=0 ;;
        "0 1"|v6|ipv6|6) _WG_HV4=0; _WG_HV6=1 ;;
        "1 1"|dual|v4v6|both) _WG_HV4=1; _WG_HV6=1 ;;
        *) read -r _WG_HV4 _WG_HV6 <<< "$(detect_host_ip_stack)" ;;
    esac
    if [ "${_WG_HV4:-1}" -eq 0 ] && [ "${_WG_HV6:-0}" -eq 1 ]; then
        _WG_DOMAIN_STRATEGY="ForceIPv6"
    elif [ "${_WG_HV4:-1}" -eq 1 ] && [ "${_WG_HV6:-0}" -eq 1 ]; then
        _WG_DOMAIN_STRATEGY="ForceIPv4v6"
    else
        _WG_DOMAIN_STRATEGY="ForceIPv4"
    fi

    WARP_OUTBOUNDS_JSON="    {
      \"tag\": \"warp-ipv6-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv6\",
          \"dialerProxy\": \"warp-out\"
        }
      }
    },
    {
      \"tag\": \"warp-v6v4-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv6v4\",
          \"dialerProxy\": \"warp-out\"
        }
      }
    },
    {
      \"tag\": \"warp-ipv4-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv4\",
          \"dialerProxy\": \"warp-out\"
        }
      }
    },
    {
      \"tag\": \"warp-out\",
      \"protocol\": \"wireguard\",
      \"settings\": {
        \"noKernelTun\": true,
        \"secretKey\": \"${WG_PRIV_KEY}\",
        \"address\": [
          \"${WG_V4%/32}/32\",
          \"${WG_V6%/128}/128\"
        ],
        ${_WG_RES_LINE}
        \"peers\": [
          {
            \"publicKey\": \"${WG_PUB_KEY}\",
            \"endpoint\": \"${WG_ENDPOINT}\",
            \"keepAlive\": 25
          }
        ],
        \"mtu\": 1280
      },
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"${_WG_DOMAIN_STRATEGY}\"
        }
      }
    },"
    WARP_AI_RULE_JSON="      {
        \"type\": \"field\",
        \"outboundTag\": \"warp-v6v4-out\",
        \"domain\": [
          \"geosite:openai\",
          \"geosite:google-deepmind\"
        ]
      },"
elif [ "$USE_BUILTIN_WARP_WG" -eq 1 ]; then
    WARP_OUTBOUNDS_JSON=""
    WARP_AI_RULE_JSON=""
else
    WARP_OUTBOUNDS_JSON="    {
      \"tag\": \"warp-ipv6-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv6\",
          \"dialerProxy\": \"socks-warp\"
        }
      }
    },
    {
      \"tag\": \"warp-v6v4-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv6v4\",
          \"dialerProxy\": \"socks-warp\"
        }
      }
    },
    {
      \"tag\": \"warp-ipv4-out\",
      \"protocol\": \"freedom\",
      \"streamSettings\": {
        \"sockopt\": {
          \"domainStrategy\": \"ForceIPv4\",
          \"dialerProxy\": \"socks-warp\"
        }
      }
    },
    {
      \"tag\": \"socks-warp\",
      \"protocol\": \"socks\",
      \"settings\": {
        \"address\": \"127.0.0.1\",
        \"port\": ${SOCKS_PORT}
      }
    },"
    WARP_AI_RULE_JSON="      {
        \"type\": \"field\",
        \"outboundTag\": \"warp-v6v4-out\",
        \"domain\": [
          \"geosite:openai\",
          \"geosite:google-deepmind\"
        ]
      },"
fi

cat > "$TMP_CFG" << JSON
{
  "log": {
    ${XRAY_LOG_JSON}
  },
  "dns": {
    "servers": [
      ${DNS_SERVERS_JSON}
    ],
    "queryStrategy": "UseIP"
  },
  "inbounds": [
    {
      "tag": "xhttp-h3-in",
      "listen": "${LISTEN_ADDR}",
      "port": ${PORT_H3},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "xhttpSettings": {
          "mode": "auto",
          "path": "${PATH_H3}",
          "xPaddingBytes": "100-1000",
          "scMaxEachPostBytes": 1000000,
          "scMaxBufferedPosts": 30,
          "scStreamUpServerSecs": "20-80",
          "headers": {
            "Server": "nginx"
          }
        },
        "tlsSettings": {
          "minVersion": "1.3",
          "rejectUnknownSni": ${TLS_REJECT_UNKNOWN_SNI},
          "alpn": [
            "h3"
          ],
          "certificates": [
            {
              "certificateFile": "${CERT}",
              "keyFile": "${KEY}"
            }
          ]${ECH_H3_JSON}
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "metadataOnly": false
      }
    },
    {
      "tag": "xhttp-cdn-443-in",
      "listen": "${LISTEN_ADDR}",
      "port": ${PORT_XC},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "sockopt": {
          "tcpFastOpen": true,
          "tcpKeepAliveIdle": 60,
          "tcpNoDelay": true,
          "trustedXForwardedFor": [
            "CF-Connecting-IP"
          ]
        },
        "xhttpSettings": {
          "mode": "auto",
          "path": "${PATH_XC}",
          "xPaddingBytes": "100-1000",
          "scMaxEachPostBytes": 1000000,
          "scMaxBufferedPosts": 30,
          "scStreamUpServerSecs": "20-80",
          "headers": {
            "Server": "nginx",
            "Alt-Svc": "h3=\":${PORT_H3}\"; ma=86400"
          }
        },
        "tlsSettings": {
          "minVersion": "1.2",
          "rejectUnknownSni": ${TLS_REJECT_UNKNOWN_SNI},
          "alpn": [
            "h2",
            "http/1.1"
          ],
          "certificates": [
            {
              "certificateFile": "${CERT}",
              "keyFile": "${KEY}"
            }
          ]${ECH_XC_JSON}
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "metadataOnly": false
      }
    }${TUNNEL_INBOUND_JSON}
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "tcpFastOpen": true,
          "tcpKeepAliveIdle": 60,
          "tcpNoDelay": true
        }
      }
    },
${WARP_OUTBOUNDS_JSON}
    {
      "tag": "block",
      "protocol": "freedom",
      "settings": {
        "firewall": [
          {
            "action": "block",
            "logLevel": "none"
          }
        ]
      }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "outboundTag": "block",
        "ip": [
          "geoip:private"
        ]
      },
${WARP_AI_RULE_JSON}
      {
        "type": "field",
        "outboundTag": "direct",
        "network": "tcp,udp"
      }
    ]
  }
}
JSON

if [ "${MIGRATE_HY2_ENABLE:-0}" = "1" ]; then
    HY2_AUTH="${MIGRATE_HY2_AUTH:-}"
    [ -z "$HY2_AUTH" ] && HY2_AUTH=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 22)
    HY2_OBFS=""
    if [ "${MIGRATE_HY2_NO_OBFS:-0}" != "1" ] && [ -n "${MIGRATE_HY2_OBFS:-}" ]; then
        HY2_OBFS="$MIGRATE_HY2_OBFS"
    fi
    HY2_ECH_KEYS=""
    if [ "${MIGRATE_HY2_ECH:-}" != "off" ] && [ "$TLS_REJECT_UNKNOWN_SNI" = "true" ]; then
        if [ -n "${MIGRATE_HY2_ECH_KEYS:-}" ]; then
            if ! validate_ech_server_keys "$MIGRATE_HY2_ECH_KEYS"; then
                log_err "❌ 传入的 --hy2-ech-keys 校验失败（非有效的 Xray ECH 密钥对）！"
                exit 1
            fi
            HY2_ECH_KEYS="$MIGRATE_HY2_ECH_KEYS"
        else
            HY2_ECH_KEYS=$(generate_ech_server_keys || true)
        fi
    fi
    HY2_BBR_PROF="${MIGRATE_HY2_BBR_PROFILE:-standard}"
    case "$HY2_BBR_PROF" in
        standard|conservative|aggressive) ;;
        *) HY2_BBR_PROF="standard" ;;
    esac
    HY2_FM_JSON=$(jq -cn --arg prof "$HY2_BBR_PROF" '{quicParams:{congestion:"bbr",bbrProfile:$prof}}')
    HY2_CC_DESC="BBR(${HY2_BBR_PROF})"
    if [ -n "$HY2_OBFS" ]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" --arg pw "$HY2_OBFS" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
    fi
    if [ "${MIGRATE_HY2_CC:-}" = "reno" ]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" '$fm + {quicParams:{congestion:"reno"}}')
        HY2_CC_DESC="Reno拥塞控制"
    elif [[ "${MIGRATE_HY2_BRUTAL:-}" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" --arg up "${BASH_REMATCH[1]} mbps" --arg down "${BASH_REMATCH[2]} mbps" '$fm + {quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}')
        HY2_CC_DESC="Brutal(${MIGRATE_HY2_BRUTAL}Mbps)"
    fi
    jq \
        --arg listen_addr "$LISTEN_ADDR" \
        --argjson port "$HY2_PORT" \
        --arg auth "$HY2_AUTH" \
        --arg cert "$CERT" \
        --arg key "$KEY" \
        --arg ech_keys "$HY2_ECH_KEYS" \
        --argjson reject_sni "$TLS_REJECT_UNKNOWN_SNI" \
        --argjson fm "$HY2_FM_JSON" '
        .inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")) + [{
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
                            "minVersion": "1.3",
                            "rejectUnknownSni": $reject_sni,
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
        }])
    ' "$TMP_CFG" > "${TMP_CFG}.hy2" && mv -f "${TMP_CFG}.hy2" "$TMP_CFG"
    log_ok "✅ [参数迁移] 已还原 Hysteria2 节点 (${HY2_PORT}/udp + ${HY2_CC_DESC}$( [ -n "$HY2_OBFS" ] && printf ' + Salamander混淆' || printf ' (无混淆)' )$( [ -n "$HY2_ECH_KEYS" ] && printf ' + 独立ECH密钥' || true ))"
fi

if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    apply_migrated_routing "$TMP_CFG"
else
    merge_preserved_xray_state "$XRAY_CONFIG" "$TMP_CFG" "native" "$PORT_H3" "$CERT" "$KEY"
fi
if [ -n "$VISION_PORT" ] && { [ ! -s "$XRAY_CONFIG" ] || [ -n "${MIGRATE_VISION_PORT:-}" ] || [ "${MIGRATE_CLI_MODE:-0}" = 1 ]; }; then
    vision_module="$SCRIPT_DIR/xm/vision.sh"
    if [ ! -f "$vision_module" ]; then
        vision_module="$TMP_CFG_DIR/vision.sh"
        fetch_to_file "$vision_module" "$REPO_URL/scripts/xm/vision.sh" || exit 1
    fi
    # shellcheck disable=SC1090
    . "$vision_module"
    if [ -n "${MIGRATE_VISION_ECH_KEYS:-}" ]; then
        validate_ech_server_keys "$MIGRATE_VISION_ECH_KEYS" || { log_err "Vision ECH 密钥校验失败"; exit 1; }
    fi
    _vision_render "$VISION_PORT" "$TMP_CFG" > "$TMP_CFG_DIR/vision.json" || exit 1
    mv -f "$TMP_CFG_DIR/vision.json" "$TMP_CFG"
fi
adapt_xray_config_to_host_stack "$TMP_CFG"
atomic_write_xray_config "$TMP_CFG" "$XRAY_CONFIG"
if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    write_migrated_ech_conf
else
    ensure_default_ech_conf
fi

_ix_rotate_log_0600() {
    local lf="$1" lsz=0 ltmp=""
    mkdir -p "$(dirname "$lf")" 2>/dev/null || true
    if [ -f "$lf" ]; then
        lsz=$(wc -c < "$lf" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        [[ "$lsz" =~ ^[0-9]+$ ]] || lsz=0
        if [ "$lsz" -gt 2097152 ]; then
            ltmp=$(umask 077 && mktemp "${lf}.XXXXXX" 2>/dev/null || echo "${lf}.tmp.$$")
            if ( umask 077 && tail -c 524288 "$lf" > "$ltmp" 2>/dev/null ); then
                chmod 600 "$ltmp" 2>/dev/null || true
                mv -f "$ltmp" "$lf" 2>/dev/null || rm -f "$ltmp" 2>/dev/null
            else
                rm -f "$ltmp" 2>/dev/null || true
            fi
        fi
    else
        ( umask 077 && : > "$lf" ) 2>/dev/null || true
    fi
    chmod 600 "$lf" 2>/dev/null || true
}

_ix_write_xray_systemd_fallback() {
    local unit_path="${XRAY_SYSTEMD_UNIT:-/etc/systemd/system/xray.service}"
    local after_line="After=network-online.target nss-lookup.target"
    local wants_line="Wants=network-online.target"
    if [ "${USE_BUILTIN_WARP_WG:-1}" -eq 0 ]; then
        after_line="After=network-online.target nss-lookup.target warp-svc.service"
        wants_line="Wants=network-online.target warp-svc.service"
    fi
    mkdir -p "$(dirname "$unit_path")"
    cat > "$unit_path" << SERVICE
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
${after_line}
${wants_line}
StartLimitIntervalSec=0

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
Environment="XRAY_LOCATION_ASSET=${XRAY_ASSET_DIR:-/usr/local/share/xray}"
ExecStartPre=/usr/local/bin/xray run -test -config /etc/xray/config.json
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=always
RestartSec=3s
RestartPreventExitStatus=23
TimeoutStopSec=10s
OOMScoreAdjust=-500
LimitNPROC=65535
LimitNOFILE=524288

[Install]
WantedBy=multi-user.target
SERVICE
}

_ix_write_xray_openrc_fallback() {
    local init_path="${XRAY_OPENRC_INIT:-/etc/init.d/xray}"
    local shebang="/sbin/openrc-run"
    [ ! -x "$shebang" ] && command -v openrc-run >/dev/null 2>&1 && shebang=$(command -v openrc-run)
    mkdir -p "$(dirname "$init_path")"
    cat > "$init_path" << OPENRC_XRAY
#!${shebang}
description="Xray Service"
command="/usr/local/bin/xray"
command_args="run -config /etc/xray/config.json"
command_background="yes"
pidfile="/run/xray.pid"
output_log="/var/log/xray.log"
error_log="/var/log/xray.log"
rc_ulimit="-n 524288"

depend() {
    need net
}

start_pre() {
    export XRAY_LOCATION_ASSET="${XRAY_ASSET_DIR:-/usr/local/share/xray}"
    mkdir -p /var/log 2>/dev/null || true
    if [ -f "\$output_log" ]; then
        local _sz
        _sz=\$(wc -c < "\$output_log" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        case "\$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
        if [ "\$_sz" -gt 2097152 ]; then
            ( umask 077 && tail -c 524288 "\$output_log" > "\${output_log}.tmp" 2>/dev/null ) && chmod 600 "\${output_log}.tmp" 2>/dev/null && mv -f "\${output_log}.tmp" "\$output_log" || rm -f "\${output_log}.tmp"
        fi
    else
        ( umask 077 && : > "\$output_log" ) 2>/dev/null || true
    fi
    chmod 600 "\$output_log" 2>/dev/null || true
    /usr/local/bin/xray run -test -config /etc/xray/config.json >/dev/null 2>&1
}
OPENRC_XRAY
    chmod 755 "$init_path"
}

rm -f /etc/xray/.stopped 2>/dev/null || true

if is_systemd; then
    log_ok ">>> [XRAY 5/5] 配置 Systemd 服务与开机自启动..."
    if declare -F write_xray_systemd_unit_common >/dev/null 2>&1; then
        write_xray_systemd_unit_common
    else
        _ix_write_xray_systemd_fallback
    fi

    systemctl daemon-reload
    systemctl enable xray
    XRAY_INSTALL_ACTIVATING=1
    systemctl restart xray
    sleep 1
    if ! systemctl is-active --quiet xray; then
        log_err "❌ Xray 服务启动失败，最近日志如下："
        journalctl -u xray -n 15 --no-pager || true
        exit 1
    fi
    install_config_finish ok

    if [ "$OPT_CF_TUNNEL" = "true" ]; then
        # Xray 本地源站 127.0.0.1:${LOCAL_PORT} 就绪后再执行双模式协议测速优选并无缝交接至生产 cloudflared 服务
        CF_METRICS_PORT=$(pick_free_cf_metrics_port_common "${CF_METRICS_PORT:-43121}")
        resolve_install_cf_tunnel_protocol "${CF_PROTO_CHOICE:-auto_bench}" "$CF_TOKEN" "$CF_DOMAIN"

        write_tunnel_conf_and_env_common \
            "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "0" "1" "1" \
            "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
            "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
            "$CF_METRICS_PORT" \
            "${OPT_CF_CDN:-${CF_CDN_ENDPOINTS:-}}"

        write_cf_tunnel_systemd_unit_common \
            "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
            "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
            "$CF_METRICS_PORT"

        start_and_verify_cf_tunnel_systemd_common "$CF_METRICS_PORT" 7 || true
        cleanup_cf_bench_handoff_probe
    else
        # 未启用可选隧道时仅清理本脚本托管的 cloudflared.service（含 /etc/xray/tunnel.env），绝不误杀用户自有外部 cloudflared 服务
        if [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null; then
            systemctl stop cloudflared 2>/dev/null || true
            systemctl disable cloudflared 2>/dev/null || true
            rm -f /etc/systemd/system/cloudflared.service
            systemctl daemon-reload 2>/dev/null || true
        fi
        rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" /etc/xray/.cf_maint.lock
    fi
else
    log_ok ">>> [XRAY 5/5] 配置非 Systemd (OpenRC / 容器自守护) 服务与开机自启动..."
    _HAS_OPENRC_BIN=0
    if [ -x /sbin/openrc-run ] || command -v openrc-run >/dev/null 2>&1; then
        _HAS_OPENRC_BIN=1
    fi

    mkdir -p /etc/xray /var/log 2>/dev/null || true
    printf '%s\n' "$$" > /etc/xray/.cf_maint.lock 2>/dev/null || true

    if [ "$_HAS_OPENRC_BIN" -eq 1 ]; then
        log_info "检测到 OpenRC 环境，正在写入 /etc/init.d/xray 守护服务..."
        if declare -F write_xray_openrc_init_common >/dev/null 2>&1; then
            write_xray_openrc_init_common
        else
            _ix_write_xray_openrc_fallback
        fi
        command -v rc-update >/dev/null 2>&1 && rc-update add xray default >/dev/null 2>&1 || true
    fi

    XRAY_INSTALL_ACTIVATING=1
    _XRAY_STARTED_BY_OPENRC=0
    if [ "$_HAS_OPENRC_BIN" -eq 1 ] && command -v rc-service >/dev/null 2>&1; then
        if rc-service xray restart >/dev/null 2>&1; then
            _XRAY_STARTED_BY_OPENRC=1
        fi
    fi
    if [ "$_XRAY_STARTED_BY_OPENRC" -eq 0 ]; then
        pkill -x xray 2>/dev/null || true
        for _i in $(seq 1 25); do
            ps -eo stat=,comm= 2>/dev/null | awk '$1 !~ /^Z/ && $2 == "xray" {f=1} END{exit !f}' || break
            sleep 0.2
        done
        pkill -9 -x xray 2>/dev/null || true
        sleep 0.1
        _ix_rotate_log_0600 /var/log/xray.log
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -config "$XRAY_CONFIG" </dev/null >>/var/log/xray.log 2>&1 &
    fi
    sleep 1
    pgrep -x xray >/dev/null || { log_err "Xray 启动失败"; exit 1; }
    install_config_finish ok

    if [ "$OPT_CF_TUNNEL" = "true" ]; then
        CF_METRICS_PORT=$(pick_free_cf_metrics_port_common "${CF_METRICS_PORT:-43121}")
        resolve_install_cf_tunnel_protocol "${CF_PROTO_CHOICE:-auto_bench}" "$CF_TOKEN" "$CF_DOMAIN"

        write_tunnel_conf_and_env_common \
            "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "0" "1" "1" \
            "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
            "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
            "$CF_METRICS_PORT" \
            "${OPT_CF_CDN:-${CF_CDN_ENDPOINTS:-}}"

        _cf_common_stop_existing_except "${_CF_BENCH_HANDOFF_PID:-}"
        _ix_rotate_log_0600 /var/log/cloudflared.log

        if [ "$_HAS_OPENRC_BIN" -eq 1 ]; then
            _OPENRC_SHEBANG="/sbin/openrc-run"
            [ ! -x "$_OPENRC_SHEBANG" ] && _OPENRC_SHEBANG=$(command -v openrc-run)
            mkdir -p /etc/init.d 2>/dev/null || true
            cat > /etc/init.d/cloudflared << OPENRC_CF
#!${_OPENRC_SHEBANG}
description="Cloudflare Tunnel Agent"
command="/usr/local/bin/cloudflared"
pidfile="/run/cloudflared.pid"
command_background="yes"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.log"

depend() {
    need net
    after xray
}

start_pre() {
    if [ ! -r /etc/xray/tunnel.env ]; then
        eerror "Missing /etc/xray/tunnel.env"
        return 1
    fi
    local _tok _p _m _ipv _mp _cli_p _sz
    _tok=\$(grep -E '^TUNNEL_TOKEN=' /etc/xray/tunnel.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
    case "\$_tok" in ""|*[!A-Za-z0-9+/=_-]*) eerror "Invalid TUNNEL_TOKEN"; return 1 ;; esac
    export TUNNEL_TOKEN="\$_tok"
    _p=\$(grep -E '^CF_TUNNEL_PROTOCOL=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
    _m=\$(grep -E '^CF_TUNNEL_PROTO_MODE=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
    _ipv=\$(grep -E '^CF_TUNNEL_IP_VERSION=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
    _mp=\$(grep -E '^CF_METRICS_PORT=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
    if [ "\$_m" = "manual" ]; then
        case "\$_p" in http2|quic|auto) _cli_p="\$_p" ;; *) _cli_p="auto" ;; esac
    else
        case "\$_p" in http2) _cli_p="http2" ;; *) _cli_p="auto" ;; esac
    fi
    case "\$_ipv" in 4|6|auto) ;; *) _ipv="auto" ;; esac
    case "\$_mp" in ""|*[!0-9]*) _mp="43121" ;; esac
    command_args="tunnel --no-autoupdate --grace-period 4s --retries 5 --edge-ip-version \${_ipv} --protocol \${_cli_p} --metrics 127.0.0.1:\${_mp} --loglevel info run"
    if [ -f "\$output_log" ]; then
        _sz=\$(wc -c < "\$output_log" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        case "\$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
        if [ "\$_sz" -gt 2097152 ]; then
            ( umask 077 && tail -c 524288 "\$output_log" > "\${output_log}.tmp" 2>/dev/null ) && chmod 600 "\${output_log}.tmp" 2>/dev/null && mv -f "\${output_log}.tmp" "\$output_log" || rm -f "\${output_log}.tmp"
        fi
    else
        ( umask 077 && : > "\$output_log" ) 2>/dev/null || true
    fi
    chmod 600 "\$output_log" 2>/dev/null || true
}
OPENRC_CF
            chmod 755 /etc/init.d/cloudflared
            command -v rc-update >/dev/null 2>&1 && rc-update add cloudflared default >/dev/null 2>&1 || true
        fi

        _EFF_CLI_PROTO=$(cf_effective_cli_protocol "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}")
        _EFF_EDGE_IPV=$(cf_effective_edge_ip_version "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}")

        if [ "$_HAS_OPENRC_BIN" -eq 1 ] && command -v rc-service >/dev/null 2>&1 && rc-service cloudflared restart >/dev/null 2>&1; then
            :
        else
            env TUNNEL_TOKEN="$CF_TOKEN" nohup /usr/local/bin/cloudflared tunnel \
                --no-autoupdate --grace-period 4s --retries 5 \
                --edge-ip-version "$_EFF_EDGE_IPV" --protocol "$_EFF_CLI_PROTO" \
                --metrics "127.0.0.1:${CF_METRICS_PORT}" --loglevel info run </dev/null >>/var/log/cloudflared.log 2>&1 &
        fi
        wait_cf_metrics_ready_common "$CF_METRICS_PORT" 7 || true
        cleanup_cf_bench_handoff_probe
    else
        if [ -f /etc/init.d/cloudflared ] && grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
            command -v rc-service >/dev/null 2>&1 && rc-service cloudflared stop 2>/dev/null || true
            command -v rc-update >/dev/null 2>&1 && rc-update del cloudflared default 2>/dev/null || true
            rm -f /etc/init.d/cloudflared /run/cloudflared.pid
        fi
        rm -f "$TUNNEL_CONF" "$TUNNEL_ENV"
    fi

    rm -f /etc/xray/.cf_maint.lock 2>/dev/null || true
    cleanup_autostart_hooks

    cat > /etc/xray/container-watchdog.sh << 'WATCHDOG'
#!/bin/sh
if [ -f /etc/xray/.cf_maint.lock ]; then
    _lk_pid=$(head -n1 /etc/xray/.cf_maint.lock 2>/dev/null | tr -d ' \t\r\n')
    if [ -n "$_lk_pid" ] && kill -0 "$_lk_pid" 2>/dev/null; then
        exit 0
    fi
    rm -f /etc/xray/.cf_maint.lock 2>/dev/null || true
fi

rotate_log_0600() {
    _lf="$1"
    mkdir -p "$(dirname "$_lf")" 2>/dev/null || true
    if [ -f "$_lf" ]; then
        _lsz=$(wc -c < "$_lf" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        case "$_lsz" in ''|*[!0-9]*) _lsz=0 ;; esac
        if [ "$_lsz" -gt 2097152 ]; then
            _ltmp="${_lf}.tmp.$$"
            if ( umask 077 && tail -c 524288 "$_lf" > "$_ltmp" 2>/dev/null ); then
                chmod 600 "$_ltmp" 2>/dev/null || true
                mv -f "$_ltmp" "$_lf" 2>/dev/null || rm -f "$_ltmp" 2>/dev/null
            else
                rm -f "$_ltmp" 2>/dev/null || true
            fi
        fi
    else
        ( umask 077 && : > "$_lf" ) 2>/dev/null || true
    fi
    chmod 600 "$_lf" 2>/dev/null || true
}

is_alive() {
    if ps -eo stat=,comm= >/dev/null 2>&1; then
        ps -eo stat=,comm= 2>/dev/null | awk -v t="$1" '$1 !~ /^Z/ && $2 == t {f=1} END{exit !f}'
    elif command -v pgrep >/dev/null 2>&1; then
        pgrep -x "$1" >/dev/null 2>&1
    else
        ps 2>/dev/null | grep -v grep | grep -q "[ /]$1"
    fi
}

if [ "$(id -u)" -eq 0 ] && [ ! -f /etc/xray/.stopped ]; then
    if [ -f /etc/xray/config.json ] && ! is_alive xray; then
        if [ -x /etc/init.d/xray ] && command -v rc-service >/dev/null 2>&1; then
            rc-service xray start >/dev/null 2>&1 || true
        fi
        if ! is_alive xray; then
            rotate_log_0600 /var/log/xray.log
            XRAY_LOCATION_ASSET=/usr/local/share/xray nohup /usr/local/bin/xray run -config /etc/xray/config.json </dev/null >>/var/log/xray.log 2>&1 &
        fi
    fi
    if [ -f /etc/xray/tunnel.conf ] && [ -r /etc/xray/tunnel.env ] && grep -qE '^(TUNNEL_MODE|CF_TUNNEL_ENABLED)=["'\'']?1' /etc/xray/tunnel.conf 2>/dev/null && ! is_alive cloudflared; then
        if [ -x /etc/init.d/cloudflared ] && command -v rc-service >/dev/null 2>&1; then
            rc-service cloudflared start >/dev/null 2>&1 || true
        fi
        if ! is_alive cloudflared; then
            _cf_tok=$(grep -E '^TUNNEL_TOKEN=' /etc/xray/tunnel.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
            case "$_cf_tok" in ""|*[!A-Za-z0-9+/=_-]*) _cf_tok="" ;; esac
            if [ -n "$_cf_tok" ]; then
                _cf_p=$(grep -E '^CF_TUNNEL_PROTOCOL=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
                _cf_m=$(grep -E '^CF_TUNNEL_PROTO_MODE=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
                _cf_ipv=$(grep -E '^CF_TUNNEL_IP_VERSION=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
                _cf_mp=$(grep -E '^CF_METRICS_PORT=' /etc/xray/tunnel.conf 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n")
                if [ "$_cf_m" = "manual" ]; then
                    case "$_cf_p" in http2|quic|auto) _cf_cli_p="$_cf_p" ;; *) _cf_cli_p="auto" ;; esac
                else
                    case "$_cf_p" in http2) _cf_cli_p="http2" ;; *) _cf_cli_p="auto" ;; esac
                fi
                case "$_cf_ipv" in 4|6|auto) ;; *) _cf_ipv="auto" ;; esac
                case "$_cf_mp" in ""|*[!0-9]*) _cf_mp="43121" ;; esac
                rotate_log_0600 /var/log/cloudflared.log
                env TUNNEL_TOKEN="$_cf_tok" nohup /usr/local/bin/cloudflared tunnel \
                    --no-autoupdate --grace-period 4s --retries 5 \
                    --edge-ip-version "$_cf_ipv" --protocol "$_cf_cli_p" \
                    --metrics "127.0.0.1:${_cf_mp}" --loglevel info run </dev/null >>/var/log/cloudflared.log 2>&1 &
            fi
        fi
    fi
fi
WATCHDOG
    chmod 700 /etc/xray/container-watchdog.sh

    AUTORUN_CODE='
# BEGIN [xray-xhttp-warp]
[ "$(id -u)" -eq 0 ] && [ -x /etc/xray/container-watchdog.sh ] && /etc/xray/container-watchdog.sh
# END [xray-xhttp-warp]'

    echo "$AUTORUN_CODE" >> /root/.bashrc
    [ -f /etc/profile ] && echo "$AUTORUN_CODE" >> /etc/profile

    if command -v crontab >/dev/null 2>&1; then
        _EXIST_CRON=$(crontab -l 2>/dev/null | grep -vF "# xray-xhttp-warp-autostart" || true)
        {
            [ -n "$_EXIST_CRON" ] && printf '%s\n' "$_EXIST_CRON"
            echo "@reboot /etc/xray/container-watchdog.sh >/dev/null 2>&1 # xray-xhttp-warp-autostart"
            echo "*/5 * * * * /etc/xray/container-watchdog.sh >/dev/null 2>&1 # xray-xhttp-warp-autostart"
        } | crontab - 2>/dev/null || true
        pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1 || cron >/dev/null 2>&1 || crond >/dev/null 2>&1 || true
    fi
fi

# 放行端口 (兼容 ufw / firewalld / iptables)
open_firewall_port tcp "$PORT_XC"
open_firewall_port udp "$PORT_H3"
if command -v jq >/dev/null 2>&1; then
    _PRESERVED_VISION_PORT=$(jq -r '.inbounds[]? | select(.tag=="vision-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    [ -z "$_PRESERVED_VISION_PORT" ] || open_firewall_port tcp "$_PRESERVED_VISION_PORT"
    _PRESERVED_HY2_PORT=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    if [ -n "$_PRESERVED_HY2_PORT" ]; then
        open_firewall_port udp "$_PRESERVED_HY2_PORT"
        if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
            if [ "${MIGRATE_HY2_HOP:-}" = "off" ]; then
                hy2_hop_disable_common
            else
                hy2_hop_setup_common "${MIGRATE_HY2_HOP:-$HY2_HOP_DEFAULT_RANGE}" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
            fi
        elif [ -f "$HY2_HOP_CONF" ]; then
            _SAVED_HOP_EN=$(grep -E '^HY2_HOP_ENABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            _SAVED_HOP_DIS=$(grep -E '^HY2_HOP_DISABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            _SAVED_HOP_RG=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            if [ "$_SAVED_HOP_DIS" = "1" ] || [ "$_SAVED_HOP_EN" = "0" ]; then
                hy2_hop_disable_common
            else
                hy2_hop_setup_common "${_SAVED_HOP_RG:-$HY2_HOP_DEFAULT_RANGE}" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
            fi
        else
            hy2_hop_setup_common "$HY2_HOP_DEFAULT_RANGE" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
        fi
    else
        hy2_hop_teardown_common
    fi
fi

# 安装 xm 统一管理命令并建立全局软链接（含 warp 兼容入口）
install_unified_xm_ctl "$SCRIPT_DIR"

# 默认开启每天 23:00 自动更新 geosite/geoip（若用户已自定义或已手动关闭则保留原设置）
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm geo-cron ensure-default || true
fi

# 打印节点信息
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm info
fi
