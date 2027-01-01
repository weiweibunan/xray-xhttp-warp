#!/bin/bash
# ==============================================================================
# Xray VLESS-XHTTP 容器/NAT 穿透模式 (Cloudflare 官方 Tunnel 隧道入栈 + WARP AI 分流)
# 专为 Docker / PRoot / NAT VPS / 无公网入站端口容器环境设计
# 仅部署 Cloudflare 优选节点，免证书、免公网端口、防封锁，纯用户态 WireGuard WARP 出口分流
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

for _it_arg in "$@"; do
    case "$_it_arg" in
        help|-h|--help)
            print_install_cli_help
            exit 0
            ;;
    esac
done

require_root
[ "$#" -gt 0 ] && parse_install_cli_args "$@"
[ -z "${MIGRATE_VISION_PORT:-}" ] || { log_err "纯隧道模式不支持 Vision"; exit 1; }
detect_arch

WARP_CACHE_FILE="${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}"

echo -e "${BLUE}====================================================================${PLAIN}"
echo -e "${GREEN}    Xray 容器/NAT 穿透模式安装向导 (Cloudflare Tunnel + WARP 分流)   ${PLAIN}"
echo -e "${BLUE}====================================================================${PLAIN}"
echo -e "${CYAN}说明：此模式利用 Cloudflare 官方隧道从容器内部主动向外建立连接，${PLAIN}"
echo -e "${CYAN}      无需容器开放任何公网端口，本地无需申请 SSL 证书；${PLAIN}"
echo -e "${CYAN}      同时集成纯用户态 WireGuard WARP 出口，强制 IPv6 解锁 OpenAI / Gemini！${PLAIN}"
echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"

# 1-3. 交互式输入或重装自动复用 Token、域名、本地监听端口与 UUID
SAVED_TUNNEL_PATH=""
SAVED_WG_EP=""
SAVED_LOGLEVEL=""
if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    SAVED_TUNNEL_PATH=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-tunnel-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_WG_EP=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
    SAVED_LOGLEVEL=$(jq -r '.log.loglevel // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
fi
[ -n "${MIGRATE_WARP_ENDPOINT:-}" ] && SAVED_WG_EP="$MIGRATE_WARP_ENDPOINT"

if [ "${REINSTALL_MODE:-0}" = "1" ]; then
    if load_saved_tunnel_params 8080; then
        log_ok "✅ [一键重装] 自动复用现有隧道配置 (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
    elif [ -t 0 ] || ( : </dev/tty ) 2>/dev/null; then
        log_warn "⚠️ [一键重装] 未检测到完整的已保存隧道 Token/域名，请补充输入："
        prompt_tunnel_params 8080
    else
        log_err "❌ [一键重装] 缺少有效的已保存隧道 Token 或绑定域名，且当前无交互终端，已安全中止重装！"
        exit 1
    fi
elif [ "${MIGRATE_CLI_MODE:-0}" = "1" ] && [ -n "${MIGRATE_CF_TOKEN:-}" ] && [ -n "${MIGRATE_CF_DOMAIN:-}" ]; then
    CF_TOKEN="$MIGRATE_CF_TOKEN"
    CF_DOMAIN="$MIGRATE_CF_DOMAIN"
    LOCAL_PORT="${MIGRATE_CF_PORT:-8080}"
    CF_PROTO_CHOICE="${MIGRATE_CF_PROTO:-auto_bench}"
    CF_IP_VERSION="${OPT_CF_IP_VERSION:-${MIGRATE_CF_IP_VERSION:-auto}}"
    CF_CDN_ENDPOINTS="${OPT_CF_CDN:-${MIGRATE_CF_CDN:-}}"
    CF_METRICS_PORT="${CF_METRICS_PORT:-43121}"
    log_ok "✅ [参数迁移] 自动应用隧道配置 (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
else
    prompt_tunnel_params 8080
fi
[ -n "${OPT_CF_IP_VERSION:-}" ] && CF_IP_VERSION="$OPT_CF_IP_VERSION"
[ -n "${OPT_CF_CDN+set}" ] && CF_CDN_ENDPOINTS="$OPT_CF_CDN"
resolve_install_uuid "$XRAY_CONFIG"
UUID="$RESOLVED_UUID"

echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
echo -e "配置确认："
echo -e "  - 隧道域名 : ${CYAN}${CF_DOMAIN}${PLAIN}"
echo -e "  - 本地端口 : ${CYAN}127.0.0.1:${LOCAL_PORT}${PLAIN}"
echo -e "  - 用户 UUID: ${CYAN}${UUID}${PLAIN}"
echo -e "  - AI 分流  : ${GREEN}OpenAI + Gemini -> Cloudflare WARP (WireGuard ForceIPv6v4)${PLAIN}"
echo -e "  - 运行环境 : $(is_systemd && echo "${GREEN}标准系统 (Systemd)${PLAIN}" || echo "${YELLOW}轻量容器/沙箱 (进程自守护)${PLAIN}")"
echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"

log_ok "\n>>> [TUNNEL 1/6] 安装必要系统依赖与默认网络调优..."
install_pkg curl unzip procps ca-certificates jq
ensure_net_tools
ensure_bbr_and_net_tuning

if ! resolve_free_port tcp "$LOCAL_PORT" "本地隧道 TCP" "如 8080/18080"; then
    exit 1
fi
LOCAL_PORT="$RESOLVED_PORT"

log_ok ">>> [TUNNEL 2/6] 下载并校验 Xray 官方内核与规则库..."
install_xray_core
ensure_dat

log_ok ">>> [TUNNEL 3/6] 下载并安装 Cloudflare 官方 cloudflared 客户端..."
install_cloudflared

# ------------------------------------------------------------------------------
# 辅助函数：通过官方 client 套件或纯官方注册接口获取真实 WARP WireGuard 凭据
# ------------------------------------------------------------------------------
WARP_SECRET_KEY=""
WARP_IPV4=""
WARP_IPV6=""
WARP_PUBKEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
WARP_EP_V4="162.159.192.1:2408"
WARP_EP_V6="[2606:4700:d0::a29f:c001]:2408"
WARP_RESERVED_JSON=""

decode_client_id_reserved() {
    local b64="$1"
    [ -z "$b64" ] && return 0
    local bytes
    bytes=$(printf '%s' "$b64" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true)
    set -- $bytes
    if [ "$#" -eq 3 ]; then
        echo "[${1}, ${2}, ${3}]"
    fi
}

is_valid_wg_key() {
    [[ "${1:-}" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

try_load_cached_warp() {
    [ -f "$WARP_CACHE_FILE" ] || return 1
    WARP_SECRET_KEY=$(jq -r '.private_key // .secret_key // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    WARP_IPV4=$(jq -r '.v4 // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    WARP_IPV6=$(jq -r '.v6 // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    WARP_IPV4="${WARP_IPV4%/32}"
    WARP_IPV6="${WARP_IPV6%/128}"
    local pub ep4 ep6 cid cres
    pub=$(jq -r '.public_key // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    ep4=$(jq -r '.endpoint_v4 // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    ep6=$(jq -r '.endpoint_v6 // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    cid=$(jq -r '.client_id // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
    cres=$(jq -c 'if (.reserved | type) == "array" and (.reserved | length) == 3 then .reserved else empty end' "$WARP_CACHE_FILE" 2>/dev/null || true)
    [ -n "$pub" ] && is_valid_wg_key "$pub" && WARP_PUBKEY="$pub"
    [ -n "$ep4" ] && WARP_EP_V4="$ep4"
    [ -n "$ep6" ] && WARP_EP_V6="$ep6"
    if [ -n "$cres" ]; then
        WARP_RESERVED_JSON="$cres"
    else
        WARP_RESERVED_JSON=$(decode_client_id_reserved "$cid")
    fi
    is_valid_wg_key "$WARP_SECRET_KEY" && is_valid_wg_key "$WARP_PUBKEY" && [[ "$WARP_IPV6" == *:* ]]
}

save_cached_warp() {
    local cid="$1" did="${2:-}" tok="${3:-}" lic="${4:-}" atype="${5:-free}"
    local res_json="${WARP_RESERVED_JSON:-[]}"
    [[ "$res_json" =~ ^\[[0-9[:space:],]+\]$ ]] || res_json="[]"
    mkdir -p "$(dirname "$WARP_CACHE_FILE")"
    (
        umask 077
        jq -n \
            --arg sk "$WARP_SECRET_KEY" \
            --arg v4 "${WARP_IPV4%/32}" \
            --arg v6 "${WARP_IPV6%/128}" \
            --arg pk "$WARP_PUBKEY" \
            --argjson res "$res_json" \
            --arg ep4 "$WARP_EP_V4" \
            --arg ep6 "$WARP_EP_V6" \
            --arg cid "$cid" \
            --arg did "$did" \
            --arg tok "$tok" \
            --arg lic "$lic" \
            --arg act "$atype" \
            '{private_key:$sk, secret_key:$sk, v4:$v4, v6:$v6, public_key:$pk, reserved:$res, endpoint_v4:$ep4, endpoint_v6:$ep6, client_id:$cid, device_id:$did, access_token:$tok, license_key:$lic, account_type:$act}' \
            > "$WARP_CACHE_FILE"
    )
    chmod 600 "$WARP_CACHE_FILE"
}

try_warp_official_cli() {
    command -v apt-get >/dev/null 2>&1 || return 1
    is_systemd || return 1

    local warp_dir="/var/lib/cloudflare-warp"
    if ! command -v warp-cli >/dev/null 2>&1; then
        log_info "安装官方 Cloudflare WARP 无 GUI 客户端以获取原生 WireGuard 密钥..."
        setup_cloudflare_warp_repo >/dev/null 2>&1 || return 1
        install_cloudflare_warp_headless >/dev/null 2>&1 || return 1
    fi

    local was_active=false
    systemctl is-active --quiet warp-svc && was_active=true
    if [ "$was_active" != "true" ]; then
        systemctl start warp-svc 2>/dev/null || return 1
        for _i in $(seq 1 10); do
            warp-cli --accept-tos status >/dev/null 2>&1 && break
            sleep 1
        done
    fi

    warp-cli --accept-tos registration show >/dev/null 2>&1 || warp-cli --accept-tos registration new >/dev/null 2>&1 || true
    warp-cli --accept-tos tunnel protocol set WireGuard >/dev/null 2>&1 || true

    # 等待 warp-svc 异步切换为 WireGuard (curve25519) 密钥，必要时触发一次连接同步
    local wg_synced=false
    for _i in $(seq 1 10); do
        if [ "$(jq -r '.tunnel_key_data.key_type // empty' "${warp_dir}/conf.json" 2>/dev/null)" = "curve25519" ] && \
           is_valid_wg_key "$(jq -r '.secret_key // empty' "${warp_dir}/reg.json" 2>/dev/null)"; then
            wg_synced=true
            break
        fi
        if [ "$_i" -eq 3 ]; then
            warp-cli --accept-tos mode proxy >/dev/null 2>&1 || true
            warp-cli --accept-tos connect >/dev/null 2>&1 || true
            sleep 2
            warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
        fi
        sleep 1
    done

    if [ "$was_active" != "true" ]; then
        systemctl stop warp-svc 2>/dev/null || true
        systemctl disable warp-svc 2>/dev/null || true
    fi

    [ "$wg_synced" = "true" ] || return 1

    WARP_SECRET_KEY=$(jq -r '.secret_key // empty' "${warp_dir}/reg.json" 2>/dev/null || true)
    WARP_IPV4=$(jq -r '.interface.v4 // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    WARP_IPV6=$(jq -r '.interface.v6 // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    local pub ep4 ep6 cid
    pub=$(jq -r '.public_key // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    ep4=$(jq -r '.endpoints[0].v4 // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    ep6=$(jq -r '.endpoints[0].v6 // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    cid=$(jq -r '.account.client_id // .client_id // empty' "${warp_dir}/conf.json" 2>/dev/null || true)
    if is_valid_wg_key "$pub"; then
        WARP_PUBKEY="$pub"
    fi
    [ -n "$ep4" ] && WARP_EP_V4="$ep4"
    [ -n "$ep6" ] && WARP_EP_V6="$ep6"
    WARP_RESERVED_JSON=$(decode_client_id_reserved "$cid")

    if is_valid_wg_key "$WARP_SECRET_KEY" && is_valid_wg_key "$WARP_PUBKEY" && [[ "$WARP_IPV6" == *:* ]]; then
        [ -z "$WARP_IPV4" ] && WARP_IPV4="172.16.0.2"
        save_cached_warp "$cid"
        return 0
    fi
    return 1
}

try_warp_official_api() {
    log_info "使用 Xray 内置 Curve25519 工具向 Cloudflare 官方接口申请轻量 WARP 凭据..."
    local wg_out priv_key pub_key install_id tos resp
    wg_out=$("$XRAY_BIN" wg 2>/dev/null || true)
    priv_key=$(echo "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d '\r')
    pub_key=$(echo "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d '\r')
    if [ -z "$priv_key" ] || [ -z "$pub_key" ]; then
        return 1
    fi

    install_id=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 22)
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)

    local payload
    payload=$(jq -n \
        --arg key "$pub_key" \
        --arg iid "$install_id" \
        --arg fcm "${install_id}:APA91b${install_id}" \
        --arg tos "$tos" \
        '{key:$key, install_id:$iid, fcm_token:$fcm, warp_enabled:true, tos:$tos, type:"Android", locale:"en_US"}')

    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)

    [ -z "$resp" ] && return 1

    WARP_SECRET_KEY="$priv_key"
    WARP_IPV4=$(echo "$resp" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
    WARP_IPV6=$(echo "$resp" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
    local srv_pub ep4 ep6 cid did tok act
    srv_pub=$(echo "$resp" | jq -r '.config.peers[0].public_key // empty' 2>/dev/null || true)
    ep4=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v4 // empty' 2>/dev/null || true)
    ep6=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v6 // empty' 2>/dev/null || true)
    cid=$(echo "$resp" | jq -r '.config.client_id // empty' 2>/dev/null || true)
    did=$(echo "$resp" | jq -r '.id // empty' 2>/dev/null || true)
    tok=$(echo "$resp" | jq -r '.token // empty' 2>/dev/null || true)
    act=$(echo "$resp" | jq -r '.account.account_type // "free"' 2>/dev/null || echo "free")

    [ -n "$srv_pub" ] && WARP_PUBKEY="$srv_pub"
    if [ -n "$ep4" ]; then
        ep4="${ep4%:0}"
        [[ "$ep4" == *:* ]] || ep4="${ep4}:2408"
        WARP_EP_V4="$ep4"
    fi
    if [ -n "$ep6" ]; then
        ep6="${ep6%:0}"
        if [[ "$ep6" != \[* ]]; then
            ep6="[${ep6}]:2408"
        elif [[ "$ep6" != *]:* ]]; then
            ep6="${ep6}:2408"
        fi
        WARP_EP_V6="$ep6"
    fi
    WARP_RESERVED_JSON=$(decode_client_id_reserved "$cid")

    if is_valid_wg_key "$WARP_SECRET_KEY" && is_valid_wg_key "$WARP_PUBKEY" && [[ "$WARP_IPV6" == *:* ]]; then
        [ -z "$WARP_IPV4" ] && WARP_IPV4="172.16.0.2"
        save_cached_warp "$cid" "$did" "$tok" "" "${act:-free}"
        return 0
    fi
    return 1
}

log_ok ">>> [TUNNEL 4/6] 配置 Cloudflare WARP 原生 WireGuard 出口分流..."
WARP_READY=false
if try_load_cached_warp; then
    WARP_READY=true
    log_ok "✅ 已复用本地缓存的 Cloudflare WARP 凭据。"
elif try_warp_official_cli; then
    WARP_READY=true
    log_ok "✅ 已通过官方 cloudflare-warp 客户端获取专属 WARP 凭据。"
elif try_warp_official_api; then
    WARP_READY=true
    log_ok "✅ 已通过 Cloudflare 官方注册接口获取轻量 WARP 凭据。"
fi

if [ "$WARP_READY" = "true" ]; then
    _IT_LIC="${OPT_WARP_LICENSE:-${MIGRATE_WARP_LICENSE:-}}"
    if [ -n "$_IT_LIC" ] && declare -F warp_bind_wg_license_common >/dev/null 2>&1; then
        _EXIST_LIC=$(jq -r '.license_key // empty' "$WARP_CACHE_FILE" 2>/dev/null || true)
        if [ "$_IT_LIC" != "$_EXIST_LIC" ]; then
            if warp_bind_wg_license_common "$_IT_LIC" "$SAVED_WG_EP"; then
                try_load_cached_warp || true
                log_ok "✅ 已同步绑定 WARP+ 许可证密钥！"
            fi
        fi
    fi
    WARP_ENDPOINT=$(select_warp_wg_endpoint "$WARP_EP_V4" "$WARP_EP_V6" "$SAVED_WG_EP")
    RESERVED_LINE=""
    [ -n "$WARP_RESERVED_JSON" ] && RESERVED_LINE="\"reserved\": ${WARP_RESERVED_JSON},"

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

    WARP_OUTBOUND_JSON="{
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
        \"secretKey\": \"${WARP_SECRET_KEY}\",
        \"address\": [
          \"${WARP_IPV4}/32\",
          \"${WARP_IPV6}/128\"
        ],
        ${RESERVED_LINE}
        \"peers\": [
          {
            \"publicKey\": \"${WARP_PUBKEY}\",
            \"endpoint\": \"${WARP_ENDPOINT}\",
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
    WARP_ROUTING_RULE='{
        "type": "field",
        "outboundTag": "warp-v6v4-out",
        "domain": [
          "geosite:openai",
          "geosite:google-deepmind"
        ]
      },'
    WARP_ENABLED_FLAG="1"
    log_ok "✅ Cloudflare WARP WireGuard 凭据就绪 (Endpoint: ${WARP_ENDPOINT}, IPv6: ${WARP_IPV6})！"
else
    log_warn "⚠️ 未能获取到有效的 Cloudflare WARP 凭据，AI 流量将暂退化为直连出站。"
    WARP_OUTBOUND_JSON=""
    WARP_ROUTING_RULE=""
    WARP_ENABLED_FLAG="0"
fi

log_ok ">>> [TUNNEL 5/6] 生成并校验隧道入栈 Xray 配置..."
[ -z "$UUID" ] && UUID=$(generate_uuid)
if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    PATH_XC="${MIGRATE_PATH_XT:-${MIGRATE_PATH_XC:-/${UUID}-xc}}"
else
    PATH_XC="${SAVED_TUNNEL_PATH:-/${UUID}-xc}"
fi

TMP_CFG_DIR=$(mktemp -d)
TMP_CFG="${TMP_CFG_DIR}/config.json"
trap 'install_config_finish failed || true; rm -rf "${TMP_CFG_DIR:-}"; cleanup_cf_bench_handoff_probe 2>/dev/null || true' EXIT
install_config_begin || exit 1

DNS_SERVERS_JSON=$(build_xray_dns_servers_json)
XRAY_LOGLEVEL="${MIGRATE_LOGLEVEL:-${SAVED_LOGLEVEL:-error}}"
case "$XRAY_LOGLEVEL" in error|warning|info|debug|none) ;; *) XRAY_LOGLEVEL="error" ;; esac
if [ "$XRAY_LOGLEVEL" = "error" ] || [ "$XRAY_LOGLEVEL" = "none" ]; then
    XRAY_LOG_JSON="\"access\": \"none\",
    \"loglevel\": \"${XRAY_LOGLEVEL}\""
else
    XRAY_LOG_JSON="\"loglevel\": \"${XRAY_LOGLEVEL}\""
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
      "tag": "xhttp-tunnel-in",
      "listen": "127.0.0.1",
      "port": ${LOCAL_PORT},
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
        "security": "none",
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
            "Server": "nginx"
          }
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "metadataOnly": false
      }
    }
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
    ${WARP_OUTBOUND_JSON}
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
      ${WARP_ROUTING_RULE}
      {
        "type": "field",
        "outboundTag": "direct",
        "network": "tcp,udp"
      }
    ]
  }
}
JSON

if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    apply_migrated_routing "$TMP_CFG"
else
    merge_preserved_xray_state "$XRAY_CONFIG" "$TMP_CFG" "tunnel" "0" "" ""
fi
adapt_xray_config_to_host_stack "$TMP_CFG"
atomic_write_xray_config "$TMP_CFG" "$XRAY_CONFIG"
if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    write_migrated_ech_conf
else
    ensure_default_ech_conf
fi
hy2_hop_teardown_common 2>/dev/null || true
rm -f /etc/xray/.stopped

log_ok ">>> [TUNNEL 6/6] 启动本地 Xray 源站、测速优选协议并配置隧道守护服务..."
CF_METRICS_PORT=$(pick_free_cf_metrics_port_common "${CF_METRICS_PORT:-43121}")

_it_rotate_log_0600() {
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

_it_write_xray_systemd_fallback() {
    local unit_path="${XRAY_SYSTEMD_UNIT:-/etc/systemd/system/xray.service}"
    mkdir -p "$(dirname "$unit_path")"
    cat > "$unit_path" << SERVICE
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network-online.target nss-lookup.target
Wants=network-online.target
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

_it_write_xray_openrc_fallback() {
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

if is_systemd; then
    log_info "检测到 Systemd，正在配置并先行启动本地 Xray 源站服务..."
    USE_BUILTIN_WARP_WG=1
    if declare -F write_xray_systemd_unit_common >/dev/null 2>&1; then
        write_xray_systemd_unit_common
    else
        _it_write_xray_systemd_fallback
    fi

    systemctl daemon-reload
    systemctl enable xray
    XRAY_INSTALL_ACTIVATING=1
    systemctl restart xray

    sleep 1
    systemctl is-active --quiet xray || { log_err "Xray 启动失败"; exit 1; }
    install_config_finish ok
    # Xray 本地源站 127.0.0.1:${LOCAL_PORT} 就绪后再执行 H2/H3 协议优选，并通过 handoff 探针实现零空窗切换
    resolve_install_cf_tunnel_protocol "${CF_PROTO_CHOICE:-auto_bench}" "$CF_TOKEN" "$CF_DOMAIN"

    write_tunnel_conf_and_env_common \
        "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "1" "1" "$WARP_ENABLED_FLAG" \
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
    _HAS_OPENRC_BIN=0
    _OPENRC_ACTIVE=0
    if [ -x /sbin/openrc-run ] || command -v openrc-run >/dev/null 2>&1; then
        _HAS_OPENRC_BIN=1
        if command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ] && [ -f /run/openrc/softlevel ]; then
            _OPENRC_ACTIVE=1
        fi
    fi

    if [ "$_OPENRC_ACTIVE" -eq 1 ]; then
        log_info "检测到 OpenRC 系统服务环境，正在配置原生守护服务..."
    else
        log_warn "检测到非 Systemd 环境（Docker/PRoot/LXC 容器），采用后台自守护模式..."
    fi

    mkdir -p /etc/xray /var/log 2>/dev/null || true
    printf '%s\n' "$$" > /etc/xray/.cf_maint.lock 2>/dev/null || true

    # 先仅重启 Xray 本地监听，保持旧 cloudflared（若有）在线直至测速第 2 轮 Make-Before-Break 接管
    XRAY_INSTALL_ACTIVATING=1
    pkill -x xray 2>/dev/null || true
    for _i in $(seq 1 25); do
        ps -eo stat=,comm= 2>/dev/null | awk '$1 !~ /^Z/ && $2 == "xray" {f=1} END{exit !f}' || break
        sleep 0.2
    done
    pkill -9 -x xray 2>/dev/null || true
    sleep 0.1

    if [ "$_HAS_OPENRC_BIN" -eq 1 ]; then
        if declare -F write_xray_openrc_init_common >/dev/null 2>&1; then
            write_xray_openrc_init_common
        else
            _it_write_xray_openrc_fallback
        fi
        command -v rc-update >/dev/null 2>&1 && rc-update add xray default >/dev/null 2>&1 || true
    fi

    if [ "$_HAS_OPENRC_BIN" -eq 1 ] && command -v rc-service >/dev/null 2>&1 && rc-service xray restart >/dev/null 2>&1; then
        :
    else
        _it_rotate_log_0600 /var/log/xray.log
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup /usr/local/bin/xray run -config /etc/xray/config.json </dev/null >>/var/log/xray.log 2>&1 &
    fi
    sleep 1
    pgrep -x xray >/dev/null || { log_err "Xray 启动失败"; exit 1; }
    install_config_finish ok

    resolve_install_cf_tunnel_protocol "${CF_PROTO_CHOICE:-auto_bench}" "$CF_TOKEN" "$CF_DOMAIN"

    write_tunnel_conf_and_env_common \
        "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "1" "1" "$WARP_ENABLED_FLAG" \
        "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
        "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
        "$CF_METRICS_PORT" \
        "${OPT_CF_CDN:-${CF_CDN_ENDPOINTS:-}}"

    # 停止除测速交接探针外的任何旧生产 cloudflared 实例
    _cf_common_stop_existing_except "${_CF_BENCH_HANDOFF_PID:-}"
    _it_rotate_log_0600 /var/log/cloudflared.log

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

    if ! wait_cf_metrics_ready_common "$CF_METRICS_PORT" 7; then
        if [ "${CF_PROTO_MODE:-}" = "manual" ] && [ "${CF_PROTO:-}" = "quic" ]; then
            log_warn "⚠️ H3/QUIC (UDP 7844) 握手超时（当前容器网络可能封锁出站 UDP 7844），自动回退至 H2 (http2 / TCP)..."
            CF_PROTO="http2"
            CF_PROTO_MODE="manual"
            write_tunnel_conf_and_env_common \
                "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "1" "1" "$WARP_ENABLED_FLAG" \
                "http2" "manual" \
                "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
                "$CF_METRICS_PORT" \
                "${OPT_CF_CDN:-${CF_CDN_ENDPOINTS:-}}"
            _cf_common_stop_existing_except "${_CF_BENCH_HANDOFF_PID:-}"
            if [ "$_OPENRC_ACTIVE" -eq 1 ]; then
                rc-service cloudflared restart >/dev/null 2>&1 || true
            else
                env TUNNEL_TOKEN="$CF_TOKEN" nohup /usr/local/bin/cloudflared tunnel \
                    --no-autoupdate --grace-period 4s --retries 5 \
                    --edge-ip-version "$_EFF_EDGE_IPV" --protocol "http2" \
                    --metrics "127.0.0.1:${CF_METRICS_PORT}" --loglevel info run </dev/null >>/var/log/cloudflared.log 2>&1 &
            fi
            wait_cf_metrics_ready_common "$CF_METRICS_PORT" 7 && log_ok "✅ 已自动回退至 H2 (http2 / TCP) 并完成边缘隧道注册！" || true
        else
            log_warn "⚠️ cloudflared 未能在 7s 内就绪，后台将继续自动重连；最近日志："
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi
    cleanup_cf_bench_handoff_probe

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

if [ "$(id -u)" -eq 0 ] && [ ! -f /etc/xray/.stopped ] && [ -f /etc/xray/tunnel.conf ] && [ -r /etc/xray/tunnel.env ]; then
    if ! is_alive xray; then
        if [ -x /etc/init.d/xray ] && command -v rc-service >/dev/null 2>&1; then
            rc-service xray start >/dev/null 2>&1 || true
        fi
        if ! is_alive xray; then
            rotate_log_0600 /var/log/xray.log
            XRAY_LOCATION_ASSET=/usr/local/share/xray nohup /usr/local/bin/xray run -config /etc/xray/config.json </dev/null >>/var/log/xray.log 2>&1 &
        fi
    fi
    if ! is_alive cloudflared; then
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
                case "$_cf_ipv" in
                    4|6) ;;
                    *)
                        _hv4=0; _hv6=0
                        if command -v curl >/dev/null 2>&1; then
                            curl -fsS4 --connect-timeout 2 --max-time 3 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 && _hv4=1
                            if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]; then
                                curl -fsS6 --connect-timeout 2 --max-time 3 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1 && _hv6=1
                            fi
                        fi
                        if [ "$_hv4" -eq 1 ] && [ "$_hv6" -eq 0 ]; then
                            _cf_ipv="4"
                        elif [ "$_hv4" -eq 0 ] && [ "$_hv6" -eq 1 ]; then
                            _cf_ipv="6"
                        else
                            _cf_ipv="auto"
                        fi
                        ;;
                esac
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

# 安装 xm 统一管理命令（含 warp 兼容入口），默认配置每天 23:00 更新 geosite/geoip 并展示节点信息
install_unified_xm_ctl "$SCRIPT_DIR"
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm geo-cron ensure-default || true
fi
sleep 2
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm info
fi
