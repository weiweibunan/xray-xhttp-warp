#!/bin/bash
# xm 模块: Cloudflare WARP 三引擎管理 (Xray 内置用户态 WireGuard / MASQUE + 官方 warp-cli SOCKS5)

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${TUNNEL_CONF:=/etc/xray/tunnel.conf}"
: "${WARP_CACHE_FILE:=/etc/xray/warp-tunnel.json}"
: "${WARP_API_BASE:=https://api.cloudflareclient.com/v0a2158}"
: "${_CALLER_NAME:=xm}"

if ! declare -F read_tty >/dev/null 2>&1; then
    read_tty() {
        if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
            read "$@" </dev/tty
        else
            read "$@"
        fi
    }
fi

if ! declare -F is_systemd >/dev/null 2>&1; then
    is_systemd() {
        [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
    }
fi

_warp_args_want_help() {
    local _prev="" _a
    for _a in "$@"; do
        case "$_prev" in
            --license|--key|--endpoint|-e|--interval)
                _prev=""
                continue
                ;;
        esac
        case "$_a" in
            help|-h|--help) return 0 ;;
        esac
        _prev="$_a"
    done
    return 1
}

warp_heal_print_help() {
    cat << 'EOF'
用法:
  xm warp heal [--ai] [--quiet] [--force]

功能:
  自动探测当前 WARP (wg / warp-cli) 出口健康度并执行无人值守故障自愈：
    1. 连通性自愈 : 若当前 UDP 2408 等接入点断流，自动并发扫描 2408/500/1701/4500
                    官方 Anycast 端口并毫秒级切换至最低延迟可用 Endpoint；
                    若凭据失效则自动重注册全新 WireGuard 凭据并自动续绑已存 WARP+ 许可证。
    2. AI 抗封自愈: 加 --ai 时额外探测 ChatGPT/OpenAI 与 Claude 出口状态，遇到 HTTP 403/429
                    风控封禁时自动轮换全新 WARP 设备与出口 IP（完整保留 WARP+ 许可证）。

选项:
  --ai, -a       开启 OpenAI/Claude 风控检测与 HTTP 403/429 自动换 IP 自愈
  --quiet, -q    静默模式（供定时器/看门狗调用，内置 10 分钟重注册防抖冷却与 PID 互斥锁）
  --force, -f    跳过静默模式重注册冷却限制
  -h, --help     显示本帮助信息
EOF
}

warp_watchdog_print_help() {
    cat << 'EOF'
用法:
  xm warp watchdog [on|off|status] [--ai] [--interval <5..120>]

功能:
  管理后台无人值守 WARP 出口定时巡检与自愈守护任务：
    - Systemd 环境 : 自动部署并启用 xray-warp-watchdog.service + xray-warp-watchdog.timer
    - OpenRC/容器  : 自动写入 crontab (# xray-xhttp-warp-watchdog) 定时执行自愈巡检

选项:
  on             开启定时自愈看门狗（默认每 15 分钟巡检一次）
  off            关闭并移除定时自愈看门狗
  status         查看当前看门狗运行状态、巡检周期与 AI 模式（默认动作）
  --ai, -a       巡检时同步检测 OpenAI/Claude 403/429 风控并自动换 IP
  --interval <N> 自定义巡检间隔分钟数（范围 5..120，默认 15）
  -h, --help     显示本帮助信息
EOF
}

warp_print_help() {
    cat << 'EOF'
====================================================================
      Cloudflare WARP 三引擎分流管理中心 (xm warp / xm 14 / warp)
====================================================================
用法:
  xm warp                                  打开交互式三引擎 WARP 管理中心
  xm warp status                           查看当前引擎状态、隧道地址、Endpoint 与分流规则
  xm warp info                             查看 WARP 设备注册 ID、账户类型 (Free/WARP+) 与凭据摘要
  xm warp mode [wg|client|masque|status] [选项]   切换 WARP 引擎
  xm warp masque register --accept-tos     注册独立设备，使用前请阅读 https://www.cloudflare.com/application/terms/
  xm warp masque test [h2|h3]              仅验证 MASQUE 出口
  xm warp mode masque [h2|h3]              默认 H2，验证出口成功后才切换
      wg                                   切换至 Xray 内置用户态 WireGuard (免 warp-svc 省 ~100MB 内存，全发行版通用)
      client                               切换至官方 warp-cli 本地 SOCKS5 代理模式 (127.0.0.1:40000)
      --endpoint <HOST:PORT>               切换至 wg 模式时指定自定义 Endpoint
      --license <KEY>                      切换模式时同步绑定 WARP+ 许可证密钥
      --port <1-65535>                     切换至 client 模式时指定本地 SOCKS5 端口 (默认 40000)
      --keep-svc                           切换至 wg 模式时不自动停止后台 warp-svc 服务
      --yes | -y                           免交互直接执行切换
  xm warp license <KEY>                    绑定 WARP+ 许可证密钥并热更新凭据 (wg 与 client 双模式均支持)
  xm warp endpoint [auto|<HOST:PORT>] [--apply]
                                           切换或自动并发优选最低延迟 WARP Endpoint (绕过 UDP 2408 封锁)
  xm warp test [--ai] [端口]               真机实测双栈 WARP 连通性 (加 --ai 并发探测 ChatGPT/Claude/Gemini/Netflix/YouTube)
  xm warp heal [--ai] [--quiet]            一键探测并自动自愈断流 Endpoint (2408->500/1701/4500) 或 403/429 自动换 IP (保留 WARP+)
  xm warp watchdog [on|off|status] [--ai] [--interval <5..120>]
                                           配置后台无人值守 WARP 定时自愈看门狗 (Systemd Timer / Cron)
  xm warp register                         重新向 Cloudflare 注册刷新干净 WARP 设备与出口 IP
  xm warp unregister [--yes]               注销当前 WARP 设备凭据
  xm warp start / stop / restart           启动 / 停止 / 重启或重载当前 WARP 引擎连接
  xm warp port <1-65535>                   修改 client 模式 SOCKS5 端口并同步 Xray 配置
  xm warp autostart <on|off>               开关 client 模式开机自动连接服务
  xm warp logs [行数|-f]                   查看 warp-svc 服务日志
  xm warp update                           无 GUI 精简升级官方 cloudflare-warp 客户端包
  xm warp --help | -h | help               显示本帮助信息
====================================================================
EOF
}

warp_wg_print_help() {
    warp_print_help
}

_warp_json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

_warp_mask_secret() {
    local s="${1:-}" len=0
    len="${#s}"
    if [ "$len" -eq 0 ]; then
        printf '未绑定'
    elif [ "$len" -le 8 ]; then
        printf '%s****' "${s:0:2}"
    else
        printf '%s****%s' "${s:0:4}" "${s: -4}"
    fi
}

is_valid_warp_wg_key() {
    [[ "${1:-}" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

warp_is_masque() {
    [ -s "$CONFIG" ] && grep -q '"masque"' "$CONFIG" || return 1
    if command -v jq >/dev/null 2>&1; then
        jq -e '.outbounds[]? | select(.tag=="warp-out" and .protocol=="masque")' "$CONFIG" >/dev/null 2>&1
    fi
}

warp_masque_proto() {
    jq -r '.outbounds[]?|select(.tag=="warp-out" and .protocol=="masque")|.streamSettings.tlsSettings.alpn[0]' "$CONFIG" | tr -d '\r'
}

is_using_builtin_warp_wg() {
    warp_is_masque && return 1
    if [ -f "$CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            if jq -e '([.outbounds[]? | select(.protocol=="wireguard")] | length > 0) and ([.outbounds[]? | select(.tag=="socks-warp")] | length == 0)' "$CONFIG" >/dev/null 2>&1; then
                return 0
            fi
            if [ "${TUNNEL_MODE:-0}" = "1" ] && ! jq -e '.outbounds[]? | select(.tag=="socks-warp")' "$CONFIG" >/dev/null 2>&1; then
                return 0
            fi
        else
            if grep -qE '"protocol"[[:space:]]*:[[:space:]]*"wireguard"' "$CONFIG" 2>/dev/null && \
               ! grep -qE '"tag"[[:space:]]*:[[:space:]]*"socks-warp"' "$CONFIG" 2>/dev/null; then
                return 0
            fi
            if [ "${TUNNEL_MODE:-0}" = "1" ] && ! grep -qE '"tag"[[:space:]]*:[[:space:]]*"socks-warp"' "$CONFIG" 2>/dev/null; then
                return 0
            fi
        fi
    elif [ "${TUNNEL_MODE:-0}" = "1" ]; then
        return 0
    fi
    return 1
}

warp_has_client_outbound() {
    [ -f "$CONFIG" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        jq -e '.outbounds[]? | select(.tag=="socks-warp")' "$CONFIG" >/dev/null 2>&1
    else
        grep -qE '"tag"[[:space:]]*:[[:space:]]*"socks-warp"' "$CONFIG" 2>/dev/null
    fi
}

warp_detect_engine_mode() {
    if warp_is_masque; then
        echo masque
    elif is_using_builtin_warp_wg; then
        echo "wg"
    elif warp_has_client_outbound; then
        echo "client"
    elif [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1; then
        echo "client"
    elif [ -f "$WARP_CACHE_FILE" ] && ! command -v warp-cli >/dev/null 2>&1; then
        echo "wg"
    else
        echo "none"
    fi
}

_warp_etc_dir() {
    if [ -n "${XM_ETC_DIR:-}" ]; then
        printf '%s' "${XM_ETC_DIR%/}"
    elif [ -n "${CONFIG:-}" ] && [ "$CONFIG" != "/etc/xray/config.json" ]; then
        dirname "$CONFIG"
    elif [ -n "${WARP_CACHE_FILE:-}" ] && [ "$WARP_CACHE_FILE" != "/etc/xray/warp-tunnel.json" ]; then
        dirname "$WARP_CACHE_FILE"
    else
        printf '/etc/xray'
    fi
}

_warp_client_license_file() {
    if [ -n "${WARP_CLIENT_LICENSE_FILE:-}" ]; then
        printf '%s' "$WARP_CLIENT_LICENSE_FILE"
    else
        printf '%s/.warp_client_license' "$(_warp_etc_dir)"
    fi
}

_warp_save_client_license() {
    local lic="${1:-}" f
    [ -n "$lic" ] || return 0
    f=$(_warp_client_license_file)
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
    ( umask 077 && printf '%s\n' "$lic" > "$f" ) 2>/dev/null || return 1
    chmod 600 "$f" 2>/dev/null || true
    return 0
}

_warp_load_client_license() {
    local f lic=""
    f=$(_warp_client_license_file)
    if [ -f "$f" ]; then
        IFS= read -r lic < "$f" 2>/dev/null || true
        lic="${lic//[[:space:]\"\']/}"
    fi
    if [ -z "$lic" ] && [ -f "$WARP_CACHE_FILE" ] && warp_load_cache_json >/dev/null 2>&1; then
        lic="${_WARP_LICENSE_KEY:-}"
    fi
    printf '%s' "$lic"
}

_warp_wait_cli_ready() {
    local cli="$1" max_wait="${2:-12}" poll_int="${WARP_CLI_POLL_INTERVAL:-1}" _i
    [ -n "$cli" ] || return 1
    for _i in $(seq 1 "$max_wait"); do
        if "$cli" --accept-tos status >/dev/null 2>&1; then
            return 0
        fi
        sleep "$poll_int"
    done
    "$cli" --accept-tos status >/dev/null 2>&1
}

_warp_cli_apply_proxy_settings() {
    local cli="$1" port="${2:-}"
    [ -n "$cli" ] || return 1
    "$cli" --accept-tos tunnel protocol set MASQUE >/dev/null 2>&1 || true
    "$cli" --accept-tos mode proxy >/dev/null 2>&1 || \
        "$cli" --accept-tos set-mode proxy >/dev/null 2>&1 || true
    if [ -n "$port" ]; then
        "$cli" --accept-tos proxy port "$port" >/dev/null 2>&1 || \
            "$cli" --accept-tos set-proxy-port "$port" >/dev/null 2>&1 || true
    fi
    return 0
}

_warp_cli_is_legacy_reg() {
    local cli="$1" out=""
    out=$("$cli" --accept-tos registration show 2>&1 || true)
    printf '%s' "$out" | grep -qiE 'unrecognized subcommand|invalid subcommand|unknown subcommand|found argument .registration.'
}

_warp_cli_has_registration() {
    local cli="$1"
    [ -n "$cli" ] || return 1
    if "$cli" --accept-tos registration show >/dev/null 2>&1; then
        return 0
    fi
    if _warp_cli_is_legacy_reg "$cli"; then
        "$cli" --accept-tos account >/dev/null 2>&1
        return $?
    fi
    return 1
}

_warp_cli_reg_show() {
    local cli="$1"
    [ -n "$cli" ] || return 1
    if _warp_cli_is_legacy_reg "$cli"; then
        "$cli" --accept-tos account
        return $?
    fi
    "$cli" --accept-tos registration show
}

_warp_cli_reg_delete() {
    local cli="$1"
    [ -n "$cli" ] || return 1
    if _warp_cli_is_legacy_reg "$cli"; then
        "$cli" --accept-tos delete
        return $?
    fi
    "$cli" --accept-tos registration delete
}

_warp_cli_reg_new() {
    local cli="$1"
    [ -n "$cli" ] || return 1
    if _warp_cli_is_legacy_reg "$cli"; then
        if ! "$cli" --accept-tos register 2>/dev/null; then
            "$cli" --accept-tos delete >/dev/null 2>&1 || true
            "$cli" --accept-tos register
            return $?
        fi
        return 0
    fi
    if ! "$cli" --accept-tos registration new 2>/dev/null; then
        "$cli" --accept-tos registration delete >/dev/null 2>&1 || true
        "$cli" --accept-tos registration new
        return $?
    fi
    return 0
}

_warp_wait_cli_connected() {
    local cli="$1" max_wait="${2:-12}" poll_int="${WARP_CLI_POLL_INTERVAL:-1}" settle_sec="${WARP_CLI_SETTLE_SEC:-1}"
    local _i st_out="" st_rc=0
    [ -n "$cli" ] || return 1
    for _i in $(seq 1 "$max_wait"); do
        st_out=$("$cli" --accept-tos status 2>/dev/null) && st_rc=0 || st_rc=$?
        if [ "$st_rc" -eq 0 ]; then
            if [ -z "${st_out//[[:space:]]/}" ]; then
                return 0
            fi
            if printf '%s\n' "$st_out" | grep -qiE '(^|[^[:alpha:]])connected([^[:alpha:]]|$)' || \
               { printf '%s\n' "$st_out" | grep -q '已连接' && ! printf '%s\n' "$st_out" | grep -qE '未连接|已断开'; }; then
                [ "$settle_sec" != "0" ] && sleep "$settle_sec"
                return 0
            fi
        fi
        sleep "$poll_int"
    done
    return 1
}

_warp_detect_host_stack() {
    local hint="${1:-}"
    if [ -z "$hint" ] || [ "$hint" = "auto" ]; then
        hint="${XM_FORCE_HOST_STACK:-${XM_TEST_HOST_STACK:-auto}}"
    fi
    case "$hint" in
        "1 0"|v4|ipv4|4|ForceIPv4) echo "1 0"; return 0 ;;
        "0 1"|v6|ipv6|6|ForceIPv6) echo "0 1"; return 0 ;;
        "1 1"|dual|v4v6|both|ForceIPv4v6) echo "1 1"; return 0 ;;
    esac
    if declare -F xm_detect_host_ip_stack >/dev/null 2>&1; then
        xm_detect_host_ip_stack "auto"
        return 0
    fi
    if declare -F detect_host_ip_stack >/dev/null 2>&1; then
        detect_host_ip_stack
        return 0
    fi
    local v4=0 v6=0
    if curl -fsS4 --connect-timeout 3 --max-time 4 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 || \
       curl -fsS4 --connect-timeout 3 --max-time 4 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1 || \
       curl -fsS4 --connect-timeout 3 --max-time 4 https://api4.ipify.org >/dev/null 2>&1; then
        v4=1
    fi
    if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]; then
        if curl -fsS6 --connect-timeout 3 --max-time 4 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1 || \
           curl -fsS6 --connect-timeout 3 --max-time 4 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1 || \
           curl -fsS6 --connect-timeout 3 --max-time 4 https://ipv6.icanhazip.com >/dev/null 2>&1; then
            v6=1
        fi
    fi
    if [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ] && command -v ip >/dev/null 2>&1; then
        ip -4 route show default 2>/dev/null | grep -q . && v4=1
        [ -f /proc/net/if_inet6 ] && ip -6 route show default 2>/dev/null | grep -q . && v6=1
    fi
    [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ] && v4=1
    echo "${v4} ${v6}"
}

warp_wg_domain_strategy() {
    local hv4=1 hv6=0
    read -r hv4 hv6 <<< "$(_warp_detect_host_stack "${1:-auto}")"
    if [ "$hv4" -eq 0 ] && [ "$hv6" -eq 1 ]; then
        printf 'ForceIPv6'
    elif [ "$hv4" -eq 1 ] && [ "$hv6" -eq 1 ]; then
        printf 'ForceIPv4v6'
    else
        printf 'ForceIPv4'
    fi
}

warp_wg_decode_reserved() {
    local b64="${1:-}"
    [ -n "$b64" ] || return 0
    local bytes
    bytes=$(printf '%s' "$b64" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true)
    # shellcheck disable=SC2086
    set -- $bytes
    if [ "$#" -eq 3 ]; then
        echo "[${1}, ${2}, ${3}]"
    fi
}

_warp_normalize_ep_v4() {
    local ep="${1:-}"
    ep=$(printf '%s' "$ep" | tr -d ' \t\r\n"')
    if [ -z "$ep" ]; then
        echo "162.159.192.1:2408"
        return 0
    fi
    ep="${ep%:0}"
    [[ "$ep" == *:* ]] || ep="${ep}:2408"
    echo "$ep"
}

_warp_normalize_ep_v6() {
    local ep="${1:-}"
    ep=$(printf '%s' "$ep" | tr -d ' \t\r\n"')
    if [ -z "$ep" ]; then
        echo "[2606:4700:d0::a29f:c001]:2408"
        return 0
    fi
    ep="${ep%:0}"
    if [[ "$ep" != \[* ]]; then
        # Check if trailing :port exists on unbracketed IPv6 or bare IPv6
        if [[ "$ep" =~ ^([0-9a-fA-F:]+):([0-9]{2,5})$ ]] && [[ "${BASH_REMATCH[1]}" == *:*:* ]]; then
            # Wait: 2606:4700:d0::a29f:c001 ends with c001 (hex, not pure digits) whereas :2408 is decimal port,
            # safest rule for Cloudflare API v6 endpoint (which returns "[2606:...]:0" or "2606:4700:d0::a29f:c001"):
            ep="[${ep}]"
        else
            ep="[${ep}]"
        fi
    fi
    [[ "$ep" == *]:* ]] || ep="${ep}:2408"
    ep="${ep%:0}"
    [[ "$ep" == *]:* ]] || ep="${ep}:2408"
    echo "$ep"
}

warp_select_stack_endpoint() {
    local ep4 ep6 cur_ep="${3:-}" host_v4=1 host_v6=0
    ep4=$(_warp_normalize_ep_v4 "${1:-}")
    ep6=$(_warp_normalize_ep_v6 "${2:-}")
    read -r host_v4 host_v6 <<< "$(_warp_detect_host_stack)"

    if [ -n "$cur_ep" ] && warp_wg_validate_endpoint "$cur_ep" >/dev/null 2>&1; then
        local cur_is_v6=0 cur_is_v4=0 cur_port="${cur_ep##*:}"
        [[ "$cur_ep" == \[* ]] && cur_is_v6=1
        [[ "$cur_ep" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] && cur_is_v4=1
        [[ "$cur_port" =~ ^[0-9]+$ ]] || cur_port="2408"
        if [ "$cur_is_v6" -eq 1 ] && [ "$host_v6" -eq 0 ] && [ "$host_v4" -eq 1 ]; then
            echo "${ep4%:*}:${cur_port}"
            return 0
        elif [ "$cur_is_v4" -eq 1 ] && [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            echo "${ep6%:*}:${cur_port}"
            return 0
        fi
        echo "$cur_ep"
        return 0
    fi

    if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
        echo "$ep6"
    else
        echo "$ep4"
    fi
}

_warp_reset_mem_state() {
    _WARP_PRIV_KEY=""
    _WARP_PUB_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    _WARP_V4="172.16.0.2"
    _WARP_V6=""
    _WARP_RESERVED=""
    _WARP_CLIENT_ID=""
    _WARP_ENDPOINT=""
    _WARP_EP_V4="162.159.192.1:2408"
    _WARP_EP_V6="[2606:4700:d0::a29f:c001]:2408"
    _WARP_DEVICE_ID=""
    _WARP_ACCESS_TOKEN=""
    _WARP_LICENSE_KEY=""
    _WARP_ACCOUNT_TYPE="free"
}

# Xray also accepts unpadded base64url keys from xray x25519.
_warp_cache_key() {
    local key="$1"
    if [[ "$key" =~ ^[A-Za-z0-9_+-]{43}$ ]]; then
        key="${key//-/+}"
        key="${key//_/\/}="
    fi
    printf '%s' "$key"
}

_warp_extract_config_wg_meta() {
    [ -f "$CONFIG" ] || return 1
    local raw=""
    if command -v jq >/dev/null 2>&1; then
        raw=$(jq -r '
            ([.outbounds[]? | select(.protocol=="wireguard")][0]) as $w
            | if $w == null then empty else
                "1",
                ($w.settings.secretKey // ""),
                ($w.settings.peers[0].publicKey // ""),
                (([($w.settings.address // [])[] | select(contains("."))][0] // "") | sub("/[0-9]+$"; "")),
                (([($w.settings.address // [])[] | select(contains(":"))][0] // "") | sub("/[0-9]+$"; "")),
                (if ($w.settings.reserved | type) == "array" and ($w.settings.reserved | length) == 3 then ($w.settings.reserved | @json) else "" end),
                ($w.settings.peers[0].endpoint // "")
              end
        ' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    else
        raw=$(awk '
            function json_str(src, key,    pat, s, i, ch, out) {
                pat = "\"" key "\"[[:space:]]*:[[:space:]]*\""
                if (!match(src, pat)) return ""
                s = substr(src, RSTART + RLENGTH)
                out = ""
                for (i = 1; i <= length(s); i++) {
                    ch = substr(s, i, 1)
                    if (ch == "\\") { i++; out = out substr(s, i, 1) }
                    else if (ch == "\"") break
                    else out = out ch
                }
                return out
            }
            { full = full $0 "\n" }
            END {
                in_str = 0; esc = 0; depth = 0; blk = ""; found = ""
                for (i = 1; i <= length(full); i++) {
                    c = substr(full, i, 1)
                    if (in_str) {
                        if (depth >= 2) blk = blk c
                        if (esc) esc = 0
                        else if (c == "\\") esc = 1
                        else if (c == "\"") in_str = 0
                        continue
                    }
                    if (c == "\"") { in_str = 1; if (depth >= 2) blk = blk c }
                    else if (c == "{") { depth++; if (depth == 2) blk = "{"; else if (depth > 2) blk = blk c }
                    else if (c == "}") {
                        if (depth >= 2) blk = blk c
                        if (depth == 2) {
                            if (blk ~ /"protocol"[[:space:]]*:[[:space:]]*"wireguard"/) { found = blk; break }
                            blk = ""
                        }
                        if (depth > 0) depth--
                    } else if (depth >= 2) blk = blk c
                }
                if (found == "") exit 0
                v4 = ""; v6 = ""; res = ""
                if (match(found, /"address"[[:space:]]*:[[:space:]]*\[[^\]]*\]/)) {
                    ab = substr(found, RSTART, RLENGTH)
                    if (match(ab, /"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?"/)) {
                        v4 = substr(ab, RSTART + 1, RLENGTH - 2)
                        sub(/\/[0-9]+$/, "", v4)
                    }
                    if (match(ab, /"[0-9a-fA-F:]*:[0-9a-fA-F:]+(\/[0-9]+)?"/)) {
                        v6 = substr(ab, RSTART + 1, RLENGTH - 2)
                        sub(/\/[0-9]+$/, "", v6)
                    }
                }
                if (match(found, /"reserved"[[:space:]]*:[[:space:]]*\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]/)) {
                    res = substr(found, RSTART, RLENGTH)
                    sub(/^"reserved"[[:space:]]*:[[:space:]]*/, "", res)
                    gsub(/[[:space:]]+/, " ", res)
                }
                print "1"
                print json_str(found, "secretKey")
                print json_str(found, "publicKey")
                print v4
                print v6
                print res
                print json_str(found, "endpoint")
            }
        ' "$CONFIG" 2>/dev/null || true)
    fi
    [ -n "$raw" ] || return 1
    local _f="" _sk="" _pk="" _v4="" _v6="" _res="" _ep=""
    {
        IFS= read -r _f
        IFS= read -r _sk
        IFS= read -r _pk
        IFS= read -r _v4
        IFS= read -r _v6
        IFS= read -r _res
        IFS= read -r _ep
    } <<< "$raw"
    [ "$_f" = "1" ] || return 1
    [ -n "$_sk" ] && _WARP_PRIV_KEY=$(_warp_cache_key "$_sk")
    [ -n "$_pk" ] && _WARP_PUB_KEY=$(_warp_cache_key "$_pk")
    [ -n "$_v4" ] && _WARP_V4="$_v4"
    [ -n "$_v6" ] && _WARP_V6="$_v6"
    [ -n "$_res" ] && _WARP_RESERVED="$_res"
    [ -n "$_ep" ] && _WARP_ENDPOINT="$_ep"
    return 0
}

warp_load_cache_json() {
    _warp_reset_mem_state
    local loaded_file=0
    if [ -f "$WARP_CACHE_FILE" ]; then
        local raw=""
        if command -v jq >/dev/null 2>&1; then
            raw=$(jq -r '
                "1",
                (.private_key // .secret_key // ""),
                (.public_key // ""),
                ((.v4 // "") | sub("/[0-9]+$"; "")),
                ((.v6 // "") | sub("/[0-9]+$"; "")),
                (if (.reserved | type) == "array" and (.reserved | length) == 3 then (.reserved | @json) else "" end),
                (.client_id // ""),
                (.endpoint // ""),
                (.endpoint_v4 // ""),
                (.endpoint_v6 // ""),
                (.device_id // .id // ""),
                (.access_token // .token // ""),
                (.license_key // .license // ""),
                (.account_type // "")
            ' "$WARP_CACHE_FILE" 2>/dev/null | tr -d '\r' || true)
        else
            raw=$(awk '
                function json_str(src, key,    pat, s, i, ch, out) {
                    pat = "\"" key "\"[[:space:]]*:[[:space:]]*\""
                    if (!match(src, pat)) return ""
                    s = substr(src, RSTART + RLENGTH)
                    out = ""
                    for (i = 1; i <= length(s); i++) {
                        ch = substr(s, i, 1)
                        if (ch == "\\") { i++; out = out substr(s, i, 1) }
                        else if (ch == "\"") break
                        else out = out ch
                    }
                    return out
                }
                { full = full $0 "\n" }
                END {
                    if (full == "") exit 0
                    pk = json_str(full, "private_key")
                    if (pk == "") pk = json_str(full, "secret_key")
                    v4 = json_str(full, "v4"); sub(/\/[0-9]+$/, "", v4)
                    v6 = json_str(full, "v6"); sub(/\/[0-9]+$/, "", v6)
                    res = ""
                    if (match(full, /"reserved"[[:space:]]*:[[:space:]]*\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]/)) {
                        res = substr(full, RSTART, RLENGTH)
                        sub(/^"reserved"[[:space:]]*:[[:space:]]*/, "", res)
                    }
                    did = json_str(full, "device_id"); if (did == "") did = json_str(full, "id")
                    tok = json_str(full, "access_token"); if (tok == "") tok = json_str(full, "token")
                    lic = json_str(full, "license_key"); if (lic == "") lic = json_str(full, "license")
                    print "1"
                    print pk
                    print json_str(full, "public_key")
                    print v4
                    print v6
                    print res
                    print json_str(full, "client_id")
                    print json_str(full, "endpoint")
                    print json_str(full, "endpoint_v4")
                    print json_str(full, "endpoint_v6")
                    print did
                    print tok
                    print lic
                    print json_str(full, "account_type")
                }
            ' "$WARP_CACHE_FILE" 2>/dev/null || true)
        fi
        if [ -n "$raw" ]; then
            local _f="" _sk="" _pk="" _v4="" _v6="" _res="" _cid="" _ep="" _ep4="" _ep6="" _did="" _tok="" _lic="" _atype=""
            {
                IFS= read -r _f
                IFS= read -r _sk
                IFS= read -r _pk
                IFS= read -r _v4
                IFS= read -r _v6
                IFS= read -r _res
                IFS= read -r _cid
                IFS= read -r _ep
                IFS= read -r _ep4
                IFS= read -r _ep6
                IFS= read -r _did
                IFS= read -r _tok
                IFS= read -r _lic
                IFS= read -r _atype
            } <<< "$raw"
            if [ "$_f" = "1" ]; then
                loaded_file=1
                [ -n "$_sk" ] && _WARP_PRIV_KEY="$_sk"
                [ -n "$_pk" ] && _WARP_PUB_KEY="$_pk"
                [ -n "$_v4" ] && _WARP_V4="$_v4"
                [ -n "$_v6" ] && _WARP_V6="$_v6"
                [ -n "$_res" ] && _WARP_RESERVED="$_res"
                [ -n "$_cid" ] && _WARP_CLIENT_ID="$_cid"
                [ -n "$_ep" ] && _WARP_ENDPOINT="$_ep"
                [ -n "$_ep4" ] && _WARP_EP_V4=$(_warp_normalize_ep_v4 "$_ep4")
                [ -n "$_ep6" ] && _WARP_EP_V6=$(_warp_normalize_ep_v6 "$_ep6")
                [ -n "$_did" ] && _WARP_DEVICE_ID="$_did"
                [ -n "$_tok" ] && _WARP_ACCESS_TOKEN="$_tok"
                [ -n "$_lic" ] && _WARP_LICENSE_KEY="$_lic"
                if [ -n "$_atype" ]; then
                    case "$(printf '%s' "$_atype" | tr '[:upper:]' '[:lower:]')" in
                        plus|unlimited|team|warp+|warp_plus) _WARP_ACCOUNT_TYPE="plus" ;;
                        *) _WARP_ACCOUNT_TYPE="free" ;;
                    esac
                elif [ -n "$_lic" ]; then
                    _WARP_ACCOUNT_TYPE="plus"
                fi
            fi
        fi
    fi

    if [ -z "$_WARP_RESERVED" ] && [ -n "$_WARP_CLIENT_ID" ]; then
        _WARP_RESERVED=$(warp_wg_decode_reserved "$_WARP_CLIENT_ID")
    fi

    if ! is_valid_warp_wg_key "$_WARP_PRIV_KEY" || [[ "$_WARP_V6" != *:* ]]; then
        _warp_extract_config_wg_meta || true
    fi

    if [ -z "$_WARP_ENDPOINT" ]; then
        _WARP_ENDPOINT=$(warp_select_stack_endpoint "$_WARP_EP_V4" "$_WARP_EP_V6" "")
    fi

    [ "$loaded_file" -eq 1 ] || is_valid_warp_wg_key "$_WARP_PRIV_KEY" || return 1
    is_valid_warp_wg_key "$_WARP_PRIV_KEY" && is_valid_warp_wg_key "$_WARP_PUB_KEY" && [[ "$_WARP_V6" == *:* ]]
}

warp_save_cache_json() {
    mkdir -p "$(dirname "$WARP_CACHE_FILE")"
    local res_lit="null"
    if [[ "${_WARP_RESERVED:-}" =~ ^\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]$ ]]; then
        res_lit="$_WARP_RESERVED"
    elif [ -n "${_WARP_CLIENT_ID:-}" ]; then
        local _dec
        _dec=$(warp_wg_decode_reserved "$_WARP_CLIENT_ID")
        [ -n "$_dec" ] && res_lit="$_dec"
    fi
    [ -z "${_WARP_V4:-}" ] && _WARP_V4="172.16.0.2"
    [ -z "${_WARP_PUB_KEY:-}" ] && _WARP_PUB_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    _WARP_EP_V4=$(_warp_normalize_ep_v4 "${_WARP_EP_V4:-}")
    _WARP_EP_V6=$(_warp_normalize_ep_v6 "${_WARP_EP_V6:-}")
    if [ -z "${_WARP_ENDPOINT:-}" ]; then
        _WARP_ENDPOINT=$(warp_select_stack_endpoint "$_WARP_EP_V4" "$_WARP_EP_V6" "")
    fi
    case "${_WARP_ACCOUNT_TYPE:-free}" in
        plus|unlimited|team) _WARP_ACCOUNT_TYPE="plus" ;;
        *) [ -n "${_WARP_LICENSE_KEY:-}" ] && _WARP_ACCOUNT_TYPE="plus" || _WARP_ACCOUNT_TYPE="free" ;;
    esac

    local tmp_f
    tmp_f=$(umask 077 && mktemp "${WARP_CACHE_FILE}.XXXXXX")
    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg pk "$_WARP_PRIV_KEY" \
            --arg srv_pk "$_WARP_PUB_KEY" \
            --arg v4 "$_WARP_V4" \
            --arg v6 "$_WARP_V6" \
            --argjson res "$res_lit" \
            --arg cid "${_WARP_CLIENT_ID:-}" \
            --arg ep "$_WARP_ENDPOINT" \
            --arg ep4 "$_WARP_EP_V4" \
            --arg ep6 "$_WARP_EP_V6" \
            --arg did "${_WARP_DEVICE_ID:-}" \
            --arg tok "${_WARP_ACCESS_TOKEN:-}" \
            --arg lic "${_WARP_LICENSE_KEY:-}" \
            --arg atype "$_WARP_ACCOUNT_TYPE" \
            '{
                private_key: $pk,
                secret_key: $pk,
                public_key: $srv_pk,
                v4: $v4,
                v6: $v6,
                reserved: $res,
                client_id: $cid,
                endpoint: $ep,
                endpoint_v4: $ep4,
                endpoint_v6: $ep6,
                device_id: $did,
                access_token: $tok,
                license_key: $lic,
                account_type: $atype
            }' > "$tmp_f"
    else
        cat > "$tmp_f" << EOF
{
  "private_key": "$(_warp_json_escape "$_WARP_PRIV_KEY")",
  "secret_key": "$(_warp_json_escape "$_WARP_PRIV_KEY")",
  "public_key": "$(_warp_json_escape "$_WARP_PUB_KEY")",
  "v4": "$(_warp_json_escape "$_WARP_V4")",
  "v6": "$(_warp_json_escape "$_WARP_V6")",
  "reserved": ${res_lit},
  "client_id": "$(_warp_json_escape "${_WARP_CLIENT_ID:-}")",
  "endpoint": "$(_warp_json_escape "$_WARP_ENDPOINT")",
  "endpoint_v4": "$(_warp_json_escape "$_WARP_EP_V4")",
  "endpoint_v6": "$(_warp_json_escape "$_WARP_EP_V6")",
  "device_id": "$(_warp_json_escape "${_WARP_DEVICE_ID:-}")",
  "access_token": "$(_warp_json_escape "${_WARP_ACCESS_TOKEN:-}")",
  "license_key": "$(_warp_json_escape "${_WARP_LICENSE_KEY:-}")",
  "account_type": "$(_warp_json_escape "$_WARP_ACCOUNT_TYPE")"
}
EOF
    fi
    chmod 600 "$tmp_f" 2>/dev/null || true
    mv -f "$tmp_f" "$WARP_CACHE_FILE"
    chmod 600 "$WARP_CACHE_FILE" 2>/dev/null || true
}

_warp_parse_cf_api_response() {
    local resp="${1:-}"
    [ -n "$resp" ] || return 1
    _CF_API_ERR=""
    _CF_API_ID=""
    _CF_API_TOKEN=""
    _CF_API_V4=""
    _CF_API_V6=""
    _CF_API_PUB=""
    _CF_API_EP4=""
    _CF_API_EP6=""
    _CF_API_CID=""
    _CF_API_ATYPE=""
    _CF_API_LIC=""

    local parsed=""
    if command -v jq >/dev/null 2>&1; then
        parsed=$(printf '%s' "$resp" | jq -r '
            (if (.success == false) or ((.errors // []) | length > 0) then ((.errors[0].message // "API error") | tostring) else "" end),
            ((.result // .) as $r | ($r.id // "")),
            ((.result // .) as $r | ($r.token // "")),
            ((.result // .) as $r | ($r.config.interface.addresses.v4 // "")),
            ((.result // .) as $r | ($r.config.interface.addresses.v6 // "")),
            ((.result // .) as $r | ($r.config.peers[0].public_key // "")),
            ((.result // .) as $r | ($r.config.peers[0].endpoint.v4 // "")),
            ((.result // .) as $r | ($r.config.peers[0].endpoint.v6 // "")),
            ((.result // .) as $r | ($r.config.client_id // "")),
            ((.result // .) as $r | (if ($r.account.warp_plus == true) or ($r.warp_plus == true) or (($r.account.account_type // $r.account_type // "") | ascii_downcase | test("plus|unlimited|team")) then "plus" elif (($r.account.account_type // $r.account_type // "") != "") then "free" else "" end)),
            ((.result // .) as $r | ($r.account.license // $r.license // ""))
        ' 2>/dev/null || true)
    else
        parsed=$(printf '%s' "$resp" | awk '
            function json_str_first(src, key,    pat, s, i, ch, out) {
                pat = "\"" key "\"[[:space:]]*:[[:space:]]*\""
                if (!match(src, pat)) return ""
                s = substr(src, RSTART + RLENGTH)
                out = ""
                for (i = 1; i <= length(s); i++) {
                    ch = substr(s, i, 1)
                    if (ch == "\\") { i++; out = out substr(s, i, 1) }
                    else if (ch == "\"") break
                    else out = out ch
                }
                return out
            }
            { full = full $0 "\n" }
            END {
                err = ""
                if (full ~ /"success"[[:space:]]*:[[:space:]]*false/ || full ~ /"errors"[[:space:]]*:[[:space:]]*\[[[:space:]]*\{/) {
                    err = json_str_first(full, "message")
                    if (err == "") err = "Cloudflare API rejected request"
                }
                # Top-level id vs account.id: top-level "id" or first "id" before "account" if possible,
                # or match root id:
                did = ""
                if (match(full, /"account"[[:space:]]*:[[:space:]]*\{[^\}]*\}/)) {
                    acc_blk = substr(full, RSTART, RLENGTH)
                    no_acc = substr(full, 1, RSTART - 1) substr(full, RSTART + RLENGTH)
                    did = json_str_first(no_acc, "id")
                    if (did == "") did = json_str_first(full, "id")
                } else {
                    acc_blk = full
                    did = json_str_first(full, "id")
                }
                tok = json_str_first(full, "token")
                v4 = ""; v6 = ""; ep4 = ""; ep6 = ""
                if (match(full, /"addresses"[[:space:]]*:[[:space:]]*\{[^\}]*\}/)) {
                    ab = substr(full, RSTART, RLENGTH)
                    v4 = json_str_first(ab, "v4")
                    v6 = json_str_first(ab, "v6")
                }
                if (match(full, /"endpoint"[[:space:]]*:[[:space:]]*\{[^\}]*\}/)) {
                    eb = substr(full, RSTART, RLENGTH)
                    ep4 = json_str_first(eb, "v4")
                    ep6 = json_str_first(eb, "v6")
                }
                pub = json_str_first(full, "public_key")
                cid = json_str_first(full, "client_id")
                lic = json_str_first(acc_blk, "license")
                if (lic == "") lic = json_str_first(full, "license")
                at_raw = tolower(json_str_first(acc_blk, "account_type"))
                if (at_raw == "") at_raw = tolower(json_str_first(full, "account_type"))
                atype = ""
                if (full ~ /"warp_plus"[[:space:]]*:[[:space:]]*true/ || at_raw ~ /plus|unlimited|team/) atype = "plus"
                else if (at_raw != "") atype = "free"

                print err
                print did
                print tok
                print v4
                print v6
                print pub
                print ep4
                print ep6
                print cid
                print atype
                print lic
            }
        ' 2>/dev/null || true)
    fi
    [ -n "$parsed" ] || return 1
    {
        IFS= read -r _CF_API_ERR
        IFS= read -r _CF_API_ID
        IFS= read -r _CF_API_TOKEN
        IFS= read -r _CF_API_V4
        IFS= read -r _CF_API_V6
        IFS= read -r _CF_API_PUB
        IFS= read -r _CF_API_EP4
        IFS= read -r _CF_API_EP6
        IFS= read -r _CF_API_CID
        IFS= read -r _CF_API_ATYPE
        IFS= read -r _CF_API_LIC
    } <<< "$parsed"
    [ -z "$_CF_API_ERR" ]
}

_warp_generate_wg_keypair() {
    _WG_GEN_PRIV=""
    _WG_GEN_PUB=""
    if [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1; then
        local wg_out
        wg_out=$("$XRAY_BIN" wg 2>/dev/null || true)
        _WG_GEN_PRIV=$(printf '%s\n' "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d '\r\n')
        _WG_GEN_PUB=$(printf '%s\n' "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d '\r\n')
    fi
    if { [ -z "$_WG_GEN_PRIV" ] || [ -z "$_WG_GEN_PUB" ]; } && command -v wg >/dev/null 2>&1; then
        _WG_GEN_PRIV=$(wg genkey 2>/dev/null | tr -d '\r\n' || true)
        [ -n "$_WG_GEN_PRIV" ] && _WG_GEN_PUB=$(printf '%s' "$_WG_GEN_PRIV" | wg pubkey 2>/dev/null | tr -d '\r\n' || true)
    fi
    if { [ -z "$_WG_GEN_PRIV" ] || [ -z "$_WG_GEN_PUB" ]; } && command -v openssl >/dev/null 2>&1; then
        local _ocnf _opem
        _ocnf=$(mktemp)
        _opem=$(mktemp)
        printf '[req]\ndistinguished_name=dn\n[dn]\n' > "$_ocnf"
        if OPENSSL_CONF="$_ocnf" openssl genpkey -algorithm X25519 -out "$_opem" >/dev/null 2>&1; then
            _WG_GEN_PRIV=$(OPENSSL_CONF="$_ocnf" openssl pkey -in "$_opem" -outform DER 2>/dev/null | tail -c 32 | base64 | tr -d '\r\n' || true)
            _WG_GEN_PUB=$(OPENSSL_CONF="$_ocnf" openssl pkey -in "$_opem" -pubout -outform DER 2>/dev/null | tail -c 32 | base64 | tr -d '\r\n' || true)
        fi
        rm -f "$_ocnf" "$_opem"
    fi
    is_valid_warp_wg_key "$_WG_GEN_PRIV" && is_valid_warp_wg_key "$_WG_GEN_PUB"
}

_warp_wg_api_register_only() {
    local keep_ep="${1:-}"
    if ! _warp_generate_wg_keypair; then
        echo -e "${RED}❌ 调用 'xray wg' 生成 Curve25519 密钥对失败（请确认 $XRAY_BIN 可执行）！${PLAIN}"
        return 1
    fi

    local install_id tos payload resp
    install_id=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 22)
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)
    payload="{\"key\":\"$(_warp_json_escape "$_WG_GEN_PUB")\",\"install_id\":\"${install_id}\",\"fcm_token\":\"${install_id}:APA91b${install_id}\",\"warp_enabled\":true,\"tos\":\"${tos}\",\"type\":\"Android\",\"locale\":\"en_US\"}"

    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "${WARP_API_BASE}/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)
    if [ -z "$resp" ]; then
        echo -e "${RED}❌ 请求 Cloudflare 官方注册接口 (${WARP_API_BASE}/reg) 失败，请检查出站网络！${PLAIN}"
        return 1
    fi
    if ! _warp_parse_cf_api_response "$resp"; then
        echo -e "${RED}❌ Cloudflare 注册接口返回错误: ${_CF_API_ERR:-未知错误}${PLAIN}"
        return 1
    fi
    if [[ "$_CF_API_V6" != *:* ]]; then
        echo -e "${RED}❌ 注册响应未返回有效 WARP IPv6 地址！${PLAIN}"
        return 1
    fi

    _WARP_PRIV_KEY="$_WG_GEN_PRIV"
    _WARP_PUB_KEY="${_CF_API_PUB:-bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=}"
    _WARP_V4="${_CF_API_V4:-172.16.0.2}"
    _WARP_V4="${_WARP_V4%%/*}"
    _WARP_V6="${_CF_API_V6%%/*}"
    _WARP_EP_V4=$(_warp_normalize_ep_v4 "$_CF_API_EP4")
    _WARP_EP_V6=$(_warp_normalize_ep_v6 "$_CF_API_EP6")
    _WARP_CLIENT_ID="$_CF_API_CID"
    _WARP_RESERVED=$(warp_wg_decode_reserved "$_CF_API_CID")
    _WARP_DEVICE_ID="$_CF_API_ID"
    _WARP_ACCESS_TOKEN="$_CF_API_TOKEN"
    _WARP_LICENSE_KEY="$_CF_API_LIC"
    _WARP_ACCOUNT_TYPE="${_CF_API_ATYPE:-free}"
    _WARP_ENDPOINT=$(warp_select_stack_endpoint "$_WARP_EP_V4" "$_WARP_EP_V6" "$keep_ep")

    warp_save_cache_json
    return 0
}

# 无损重写 config.json 中的 WARP 出站引擎 (wg <-> client)，100% 保留 .inbounds、自定义 .outbounds 与 .routing.rules
_warp_rewrite_config_engine() { xm_config_locked _warp_rewrite_config_engine_locked "$@"; }

_warp_rewrite_config_engine_locked() {
    local target_engine="$1" socks_port="${2:-40000}" do_backup="${3:-1}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    [[ "$socks_port" =~ ^[0-9]+$ ]] || socks_port="40000"

    if [ "$target_engine" = "wg" ]; then
        if ! is_valid_warp_wg_key "${_WARP_PRIV_KEY:-}" || ! is_valid_warp_wg_key "${_WARP_PUB_KEY:-}" || [[ "${_WARP_V6:-}" != *:* ]]; then
            echo -e "${RED}❌ 缺少完整 WireGuard 凭据，无法写入内置 WireGuard 出站！${PLAIN}"
            return 1
        fi
    fi

    local res_lit="null"
    if [[ "${_WARP_RESERVED:-}" =~ ^\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]$ ]]; then
        res_lit="$_WARP_RESERVED"
    fi
    local ep_use="${_WARP_ENDPOINT:-162.159.192.1:2408}"
    local v4_cidr="${_WARP_V4:-172.16.0.2}/32"
    local v6_cidr="${_WARP_V6:-}/128"
    local wg_ds
    wg_ds=$(warp_wg_domain_strategy)

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"

    if command -v jq >/dev/null 2>&1; then
        if [ "$target_engine" = "wg" ]; then
            local wg_obj
            wg_obj=$(jq -cn \
                --arg sk "${_WARP_PRIV_KEY:-}" \
                --arg v4 "$v4_cidr" \
                --arg v6 "$v6_cidr" \
                --arg pk "${_WARP_PUB_KEY:-}" \
                --arg ep "$ep_use" \
                --arg ds "$wg_ds" \
                --argjson res "$res_lit" '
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
                    ),
                    streamSettings: {
                        sockopt: {
                            domainStrategy: $ds
                        }
                    }
                }
            ')
            if ! jq --argjson wgo "$wg_obj" '
                [
                    {"tag":"warp-ipv6-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6","dialerProxy":"warp-out"}}},
                    {"tag":"warp-v6v4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6v4","dialerProxy":"warp-out"}}},
                    {"tag":"warp-ipv4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4","dialerProxy":"warp-out"}}},
                    $wgo
                ] as $bundle
                | .outbounds = (
                    ((.outbounds // []) | map(select(.tag != "warp-ipv6-out" and .tag != "warp-v6v4-out" and .tag != "warp-ipv4-out" and .tag != "warp-out" and .tag != "socks-warp" and .protocol != "wireguard")))
                    | if ([.[] | select(.tag == "block")] | length) > 0 then
                        reduce .[] as $o ([]; if $o.tag == "block" then . + $bundle + [$o] else . + [$o] end)
                      else
                        . + $bundle
                      end
                  )
                | .routing = (.routing // {"domainStrategy":"AsIs","rules":[]})
                | .routing.rules = ((.routing.rules // []) | map(if .outboundTag == "socks-warp" then .outboundTag = "warp-out" else . end))
                | if ([.routing.rules[] | select((.outboundTag // "") | startswith("warp-"))] | length) == 0 then
                    .routing.rules = (
                        .routing.rules
                        | ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0]) as $ins
                        | {"type":"field","outboundTag":"warp-v6v4-out","domain":["geosite:openai","geosite:google-deepmind"]} as $ai_rule
                        | if $ins != null then .[:$ins] + [$ai_rule] + .[$ins:] else . + [$ai_rule] end
                    )
                  else . end
            ' "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 生成内置 WireGuard 配置失败！${PLAIN}"
                return 1
            fi
        else
            if ! jq --argjson sp "$socks_port" '
                [
                    {"tag":"warp-ipv6-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6","dialerProxy":"socks-warp"}}},
                    {"tag":"warp-v6v4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6v4","dialerProxy":"socks-warp"}}},
                    {"tag":"warp-ipv4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4","dialerProxy":"socks-warp"}}},
                    {"tag":"socks-warp","protocol":"socks","settings":{"address":"127.0.0.1","port":$sp}}
                ] as $bundle
                | .outbounds = (
                    ((.outbounds // []) | map(select(.tag != "warp-ipv6-out" and .tag != "warp-v6v4-out" and .tag != "warp-ipv4-out" and .tag != "warp-out" and .tag != "socks-warp" and .protocol != "wireguard")))
                    | if ([.[] | select(.tag == "block")] | length) > 0 then
                        reduce .[] as $o ([]; if $o.tag == "block" then . + $bundle + [$o] else . + [$o] end)
                      else
                        . + $bundle
                      end
                  )
                | .routing = (.routing // {"domainStrategy":"AsIs","rules":[]})
                | .routing.rules = ((.routing.rules // []) | map(if .outboundTag == "warp-out" then .outboundTag = "socks-warp" else . end))
                | if ([.routing.rules[] | select(((.outboundTag // "") | startswith("warp-")) or (.outboundTag == "socks-warp"))] | length) == 0 then
                    .routing.rules = (
                        .routing.rules
                        | ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0]) as $ins
                        | {"type":"field","outboundTag":"warp-v6v4-out","domain":["geosite:openai","geosite:google-deepmind"]} as $ai_rule
                        | if $ins != null then .[:$ins] + [$ai_rule] + .[$ins:] else . + [$ai_rule] end
                    )
                  else . end
            ' "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 生成 SOCKS5 客户端出站配置失败！${PLAIN}"
                return 1
            fi
        fi
    else
        local bundle_json="" remap_from="" remap_to=""
        if [ "$target_engine" = "wg" ]; then
            local res_field=""
            [ "$res_lit" != "null" ] && res_field="\"reserved\":${res_lit},"
            bundle_json="{\"tag\":\"warp-ipv6-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv6\",\"dialerProxy\":\"warp-out\"}}},{\"tag\":\"warp-v6v4-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv6v4\",\"dialerProxy\":\"warp-out\"}}},{\"tag\":\"warp-ipv4-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv4\",\"dialerProxy\":\"warp-out\"}}},{\"tag\":\"warp-out\",\"protocol\":\"wireguard\",\"settings\":{\"noKernelTun\":true,\"secretKey\":\"$(_warp_json_escape "${_WARP_PRIV_KEY:-}")\",\"address\":[\"$(_warp_json_escape "$v4_cidr")\",\"$(_warp_json_escape "$v6_cidr")\"],${res_field}\"peers\":[{\"publicKey\":\"$(_warp_json_escape "${_WARP_PUB_KEY:-}")\",\"endpoint\":\"$(_warp_json_escape "$ep_use")\",\"keepAlive\":25}],\"mtu\":1280},\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"${wg_ds}\"}}}"
            remap_from="socks-warp"
            remap_to="warp-out"
        else
            bundle_json="{\"tag\":\"warp-ipv6-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv6\",\"dialerProxy\":\"socks-warp\"}}},{\"tag\":\"warp-v6v4-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv6v4\",\"dialerProxy\":\"socks-warp\"}}},{\"tag\":\"warp-ipv4-out\",\"protocol\":\"freedom\",\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"ForceIPv4\",\"dialerProxy\":\"socks-warp\"}}},{\"tag\":\"socks-warp\",\"protocol\":\"socks\",\"settings\":{\"address\":\"127.0.0.1\",\"port\":${socks_port}}}"
            remap_from="warp-out"
            remap_to="socks-warp"
        fi

        if ! awk -v bundle="$bundle_json" -v rfrom="$remap_from" -v rto="$remap_to" '
            function json_str(src, key,    pat, s, i, ch, out) {
                pat = "\"" key "\"[[:space:]]*:[[:space:]]*\""
                if (!match(src, pat)) return ""
                s = substr(src, RSTART + RLENGTH)
                out = ""
                for (i = 1; i <= length(s); i++) {
                    ch = substr(s, i, 1)
                    if (ch == "\\") { i++; out = out substr(s, i, 1) }
                    else if (ch == "\"") break
                    else out = out ch
                }
                return out
            }
            { full = full $0 "\n" }
            END {
                if (!match(full, /"outbounds"[[:space:]]*:[[:space:]]*\[/)) exit 1
                arr_open = RSTART + RLENGTH - 1
                prefix = substr(full, 1, arr_open - 1)
                in_str = 0; esc = 0; bdepth = 0; adepth = 0; arr_close = 0
                n_elem = 0; elem = ""
                for (i = arr_open; i <= length(full); i++) {
                    c = substr(full, i, 1)
                    if (in_str) {
                        if (adepth >= 1 && bdepth >= 1) elem = elem c
                        if (esc) esc = 0
                        else if (c == "\\") esc = 1
                        else if (c == "\"") in_str = 0
                        continue
                    }
                    if (c == "\"") {
                        in_str = 1
                        if (adepth >= 1 && bdepth >= 1) elem = elem c
                    } else if (c == "[") {
                        adepth++
                        if (adepth > 1 && bdepth >= 1) elem = elem c
                    } else if (c == "]") {
                        if (adepth > 1 && bdepth >= 1) elem = elem c
                        adepth--
                        if (adepth == 0) { arr_close = i; break }
                    } else if (c == "{") {
                        bdepth++
                        if (adepth == 1 && bdepth == 1) elem = "{"
                        else if (adepth >= 1 && bdepth > 1) elem = elem c
                    } else if (c == "}") {
                        if (adepth >= 1 && bdepth >= 1) elem = elem c
                        bdepth--
                        if (adepth == 1 && bdepth == 0) {
                            elems[++n_elem] = elem
                            elem = ""
                        }
                    } else if (adepth >= 1 && bdepth >= 1) {
                        elem = elem c
                    }
                }
                if (arr_close == 0) exit 1
                suffix = substr(full, arr_close + 1)

                out_list = ""
                inserted = 0
                for (k = 1; k <= n_elem; k++) {
                    t = json_str(elems[k], "tag")
                    p = json_str(elems[k], "protocol")
                    if (t == "warp-ipv6-out" || t == "warp-v6v4-out" || t == "warp-ipv4-out" || t == "warp-out" || t == "socks-warp" || p == "wireguard") {
                        continue
                    }
                    if (t == "block" && !inserted) {
                        out_list = out_list (out_list == "" ? "" : ",") bundle
                        inserted = 1
                    }
                    out_list = out_list (out_list == "" ? "" : ",") elems[k]
                }
                if (!inserted) {
                    out_list = out_list (out_list == "" ? "" : ",") bundle
                }

                pat_tag = "\"outboundTag\"[[:space:]]*:[[:space:]]*\"" rfrom "\""
                rep_tag = "\"outboundTag\": \"" rto "\""
                gsub(pat_tag, rep_tag, suffix)
                gsub(pat_tag, rep_tag, prefix)

                if (suffix !~ /"outboundTag"[[:space:]]*:[[:space:]]*"(warp-|socks-warp)/ && prefix !~ /"outboundTag"[[:space:]]*:[[:space:]]*"(warp-|socks-warp)/) {
                    ai_rule = "{\"type\":\"field\",\"outboundTag\":\"warp-v6v4-out\",\"domain\":[\"geosite:openai\",\"geosite:google-deepmind\"]},"
                    if (match(suffix, /"rules"[[:space:]]*:[[:space:]]*\[/)) {
                        rpos = RSTART + RLENGTH
                        suffix = substr(suffix, 1, rpos - 1) ai_rule substr(suffix, rpos)
                    }
                }

                printf "%s[%s]%s", prefix, out_list, suffix
            }
        ' "$CONFIG" > "$tmp_cfg" 2>/dev/null || [ ! -s "$tmp_cfg" ]; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ 重写配置文件出站结构失败！${PLAIN}"
            return 1
        fi
    fi

    if [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1; then
        if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ Xray 配置校验失败，已自动回滚未做任何更改：${PLAIN}"
            [ -n "$err_out" ] && echo "$err_out"
            return 1
        fi
    fi

    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"

    if [ -f "$TUNNEL_CONF" ]; then
        sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED="1"/' "$TUNNEL_CONF" 2>/dev/null || true
    fi
    return 0
}

_warp_update_config_wg_endpoint() { xm_config_locked _warp_update_config_wg_endpoint_locked "$@"; }

_warp_update_config_wg_endpoint_locked() {
    local new_ep="$1"
    [ -f "$CONFIG" ] || return 0
    local tmp_dir tmp_cfg wg_ds
    wg_ds=$(warp_wg_domain_strategy)
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if command -v jq >/dev/null 2>&1; then
        if ! jq --arg ep "$new_ep" --arg ds "$wg_ds" '
            (.outbounds // []) |= map(
                if .protocol == "wireguard" and (.settings.peers | length) > 0 then
                    .settings |= del(.domainStrategy)
                    | .streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {domainStrategy: $ds}))
                    | .settings.mtu = (.settings.mtu // 1280)
                    | .settings.peers[0].endpoint = $ep
                    | .settings.peers[0].keepAlive = (.settings.peers[0].keepAlive // 25)
                else . end
            )
        ' "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
            rm -rf "$tmp_dir"
            return 1
        fi
    else
        local e_ep
        e_ep=$(_warp_json_escape "$new_ep")
        if ! awk -v nep="$e_ep" '
            { full = full $0 "\n" }
            END {
                if (match(full, /"protocol"[[:space:]]*:[[:space:]]*"wireguard"/)) {
                    pre = substr(full, 1, RSTART - 1)
                    rest = substr(full, RSTART)
                    if (match(rest, /"endpoint"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
                        rest = substr(rest, 1, RSTART - 1) "\"endpoint\": \"" nep "\"" substr(rest, RSTART + RLENGTH)
                        printf "%s%s", pre, rest
                        exit 0
                    }
                }
                exit 1
            }
        ' "$CONFIG" > "$tmp_cfg" 2>/dev/null || [ ! -s "$tmp_cfg" ]; then
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    if [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1; then
        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ Xray 配置校验失败，已保留原 Endpoint！${PLAIN}"
            return 1
        fi
    fi
    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"
    return 0
}

warp_detect_socks_port() {
    local custom="${1:-}" cli="${2:-}"
    if [ -n "$custom" ]; then
        echo "$custom"
        return 0
    fi
    local port="" settings_out=""
    if [ -n "$cli" ]; then
        settings_out=$("$cli" --accept-tos settings 2>/dev/null || "$cli" settings 2>/dev/null || true)
        if [ -n "$settings_out" ]; then
            port=$(printf '%s\n' "$settings_out" | LC_ALL=C awk '
                {
                    gsub(/\033\[[0-9;]*[A-Za-z]/, "")
                    line = tolower($0)
                    if (match(line, /warpproxy on port[[:space:]:=]+[0-9]+/)) {
                        s = substr(line, RSTART, RLENGTH); sub(/^.*[^0-9]/, "", s)
                        if ((s + 0) >= 1 && (s + 0) <= 65535) p = s + 0
                    } else if (match(line, /(proxy|socks5?)[[:space:]_;,-]*port[[:space:]:=]+[0-9]+/)) {
                        s = substr(line, RSTART, RLENGTH); sub(/^.*[^0-9]/, "", s)
                        if ((s + 0) >= 1 && (s + 0) <= 65535) p = s + 0
                    } else if (match(line, /mode:[[:space:]]*(warp)?proxy[^0-9]*port[[:space:]:=]+[0-9]+/)) {
                        s = substr(line, RSTART, RLENGTH); sub(/^.*[^0-9]/, "", s)
                        if ((s + 0) >= 1 && (s + 0) <= 65535) p = s + 0
                    } else if (match(line, /127\.0\.0\.1:[0-9]+/)) {
                        s = substr(line, RSTART, RLENGTH); sub(/^127\.0\.0\.1:/, "", s)
                        if ((s + 0) >= 1 && (s + 0) <= 65535 && p == "") p = s + 0
                    }
                }
                END { if (p != "") print p }
            ' || true)
        fi
    fi
    if { [ -z "$port" ] || [[ ! "$port" =~ ^[0-9]+$ ]]; } && [ -f "$CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            port=$(jq -r '([.outbounds[]? | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$CONFIG" 2>/dev/null | tr -d ' \t\r\n' || true)
        fi
        if [ -z "$port" ] || [[ ! "$port" =~ ^[0-9]+$ ]]; then
            port=$(LC_ALL=C awk '
                { full = full $0 "\n" }
                END {
                    in_str = 0; esc = 0; depth = 0; blk = ""
                    for (i = 1; i <= length(full); i++) {
                        c = substr(full, i, 1)
                        if (in_str) {
                            if (depth >= 2) blk = blk c
                            if (esc) esc = 0
                            else if (c == "\\") esc = 1
                            else if (c == "\"") in_str = 0
                            continue
                        }
                        if (c == "\"") { in_str = 1; if (depth >= 2) blk = blk c }
                        else if (c == "{") { depth++; if (depth == 2) blk = "{"; else if (depth > 2) blk = blk c }
                        else if (c == "}") {
                            if (depth >= 2) blk = blk c
                            if (depth == 2) {
                                if (blk ~ /"tag"[[:space:]]*:[[:space:]]*"socks-warp"/ && match(blk, /"port"[[:space:]]*:[[:space:]]*[0-9]+/)) {
                                    s = substr(blk, RSTART, RLENGTH); sub(/^.*[^0-9]/, "", s)
                                    if ((s + 0) >= 1 && (s + 0) <= 65535) { print s + 0; exit }
                                }
                                blk = ""
                            }
                            if (depth > 0) depth--
                        } else if (depth >= 2) blk = blk c
                    }
                }
            ' "$CONFIG" 2>/dev/null || true)
        fi
    fi
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        port="40000"
    fi
    echo "$port"
}

warp_sync_xray_socks_port() { xm_config_locked warp_sync_xray_socks_port_locked "$@"; }

warp_sync_xray_socks_port_locked() {
    local new_port="$1"
    [ -f "$CONFIG" ] || return 0
    warp_has_client_outbound || return 0

    if ! command -v jq >/dev/null 2>&1; then
        _warp_rewrite_config_engine "client" "$new_port" 0
        return $?
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq --argjson p "$new_port" '
        .outbounds |= map(
            if .tag == "socks-warp" then
                if ((.settings.servers // []) | length) > 0 then
                    .settings = ({address: (.settings.servers[0].address // "127.0.0.1"), port: $p}
                        + (if ((.settings.servers[0].users // []) | length) > 0 then {user: .settings.servers[0].users[0].user, pass: .settings.servers[0].users[0].pass} else {} end))
                else
                    .settings = (((.settings // {}) | del(.servers)) + {address: (.settings.address // "127.0.0.1"), port: $p})
                end
            else . end
        )
    ' "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 生成更新后的 $CONFIG 失败！${PLAIN}"
        return 1
    fi
    if { [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; } || XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
        rm -rf "$tmp_dir"
        echo -e "${GREEN}✅ 已同步更新 Xray socks-warp 出站端口为 ${new_port} 。${PLAIN}"
        return 0
    else
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已保留原端口配置。${PLAIN}"
        return 1
    fi
}

warp_upgrade_pkg() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local cli="${1:-$(command -v warp-cli || true)}"
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前发行版非 Debian/Ubuntu (无 apt-get)，无需安装官方 warp-svc 包；推荐直接执行 'xm warp mode wg' 使用跨平台内置 WireGuard 引擎！${PLAIN}"
        return 1
    fi
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local script_dir tmp_common="" rc=0
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    if [ -f "${script_dir}/../common.sh" ]; then
        (
            . "${script_dir}/../common.sh"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
    elif [ -f "${script_dir}/common.sh" ]; then
        (
            . "${script_dir}/common.sh"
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

    cli=$(command -v warp-cli || true)
    if is_systemd || [ -n "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
        if [ "$(warp_detect_engine_mode)" = "client" ] || [ -f "${XM_WARP_AUTOCONNECT_UNIT:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}/warp-proxy-autoconnect.service}" ]; then
            _warp_ensure_autoconnect_unit "${cli:-/usr/bin/warp-cli}" 1 || true
        fi
    fi
    is_systemd && systemctl restart warp-svc 2>/dev/null || true
    if [ -n "$cli" ]; then
        _warp_wait_cli_ready "$cli" 15 || true
        if [ "$(warp_detect_engine_mode)" = "client" ]; then
            local _up_port
            _up_port=$(warp_detect_socks_port "" "$cli")
            _warp_cli_apply_proxy_settings "$cli" "$_up_port"
            "$cli" --accept-tos connect 2>/dev/null || true
            _warp_wait_cli_connected "$cli" 12 || true
        fi
    fi
}

warp_show_wg_status() {
    warp_load_cache_json >/dev/null 2>&1 || _warp_extract_config_wg_meta >/dev/null 2>&1 || true
    local mode_title="Xray 内置用户态 WireGuard (noKernelTun)"
    [ "${TUNNEL_MODE:-0}" = "1" ] && mode_title="Xray 内置用户态 WireGuard (容器/穿透模式)"
    local acc_badge="${CYAN}WARP Free${PLAIN}"
    if [ "${_WARP_ACCOUNT_TYPE:-free}" = "plus" ]; then
        acc_badge="${GREEN}WARP+ ($(_warp_mask_secret "${_WARP_LICENSE_KEY:-}")) ${PLAIN}"
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}          Cloudflare WARP 内置 WireGuard 状态     ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if is_using_builtin_warp_wg; then
        local wg_ep="${_WARP_ENDPOINT:-未知}" wg_addrs="${_WARP_V4:-172.16.0.2}/32, ${_WARP_V6:-未知}/128"
        local wg_outs="warp-ipv6-out(ForceIPv6), warp-v6v4-out(ForceIPv6v4), warp-ipv4-out(ForceIPv4)"
        local wg_rules=""
        if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
            wg_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "'"$wg_ep"'"' "$CONFIG" 2>/dev/null)
            wg_addrs=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | (.settings.address // []) | join(", ")][0]) // "'"$wg_addrs"'"' "$CONFIG" 2>/dev/null)
            wg_outs=$(jq -r '[.outbounds[]? | select(.tag=="warp-ipv6-out" or .tag=="warp-v6v4-out" or .tag=="warp-ipv4-out") | "\(.tag)(\(.streamSettings.sockopt.domainStrategy // "AsIs"))"] | join(", ")' "$CONFIG" 2>/dev/null)
            wg_rules=$(jq -r '[(.routing.rules // [])[] | select((.outboundTag // "") | startswith("warp-")) | "\(.outboundTag): \((.domain // .ip // ["custom"]) | join(","))"] | join(" | ")' "$CONFIG" 2>/dev/null)
        fi
        echo -e "  当前引擎 : ${GREEN}[内置WG]${PLAIN} ${CYAN}${mode_title}${PLAIN} — 零守护进程省内存"
        echo -e "  账户等级 : ${acc_badge}${_WARP_DEVICE_ID:+ | 设备 ID: ${CYAN}${_WARP_DEVICE_ID:0:8}...${PLAIN}}"
        echo -e "  隧道地址 : ${CYAN}${wg_addrs}${PLAIN}"
        echo -e "  Endpoint : ${CYAN}${wg_ep}${PLAIN}"
        echo -e "  策略出口 : ${GREEN}${wg_outs:-warp-out}${PLAIN}"
        [ -n "$wg_rules" ] && echo -e "  当前分流 : ${YELLOW}${wg_rules}${PLAIN}"
    else
        echo -e "  当前状态 : ${YELLOW}未激活内置 WireGuard 出站${PLAIN}"
        if [ -f "$WARP_CACHE_FILE" ] && [ -n "${_WARP_V6:-}" ]; then
            echo -e "  本地缓存 : ${GREEN}已缓存凭据${PLAIN} (${_WARP_V6} | ${acc_badge})"
        fi
        echo -e "  启用方式 : 执行 ${GREEN}xm warp mode wg${PLAIN} 或 ${GREEN}xm warp register${PLAIN} 一键启用内置 WireGuard！"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

warp_show_container_wireguard() {
    warp_show_wg_status
}

warp_show_info_details() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local eng cli
    eng=$(warp_detect_engine_mode)
    cli=$(command -v warp-cli || true)
    if [ "$eng" = "client" ] && [ -n "$cli" ]; then
        if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
            systemctl start warp-svc 2>/dev/null || true
            _warp_wait_cli_ready "$cli" 12 || true
        fi
        _warp_cli_reg_show "$cli"
        return $?
    fi
    if ! warp_load_cache_json >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️ 未检测到本地 WARP WireGuard 注册凭据 ($WARP_CACHE_FILE)，可执行 'xm warp register' 注册。${PLAIN}"
        return 1
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}          Cloudflare WARP 设备注册凭据详情        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "  引擎模式   : ${GREEN}内置用户态 WireGuard (wg)${PLAIN}"
    echo -e "  设备 ID    : ${CYAN}${_WARP_DEVICE_ID:-旧版缓存(无 device_id，绑卡时自动刷新)}${PLAIN}"
    echo -e "  账户类型   : $( [ "${_WARP_ACCOUNT_TYPE:-free}" = "plus" ] && echo "${GREEN}WARP+ (plus)${PLAIN}" || echo "${CYAN}WARP Free (free)${PLAIN}" )"
    echo -e "  许可证密钥 : ${YELLOW}$(_warp_mask_secret "${_WARP_LICENSE_KEY:-}")${PLAIN}"
    echo -e "  内网 IPv4  : ${CYAN}${_WARP_V4}/32${PLAIN}"
    echo -e "  内网 IPv6  : ${CYAN}${_WARP_V6}/128${PLAIN}"
    echo -e "  Reserved   : ${CYAN}${_WARP_RESERVED:-无}${PLAIN}"
    echo -e "  当前接入点 : ${CYAN}${_WARP_ENDPOINT}${PLAIN}"
    echo -e "  凭据文件   : ${CYAN}${WARP_CACHE_FILE} (0600)${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
}

warp_wg_validate_endpoint() {
    local ep
    ep=$(printf '%s' "${1:-}" | tr -d ' \t\r\n"'\''')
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
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] 2>/dev/null || return 1
    echo "${host}:${port}"
}

warp_wg_register() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local cur_ep="" prev_lic=""
    if warp_load_cache_json >/dev/null 2>&1; then
        cur_ep="$_WARP_ENDPOINT"
        prev_lic="$_WARP_LICENSE_KEY"
    fi
    echo -e "${CYAN}>>> 正在生成 Curve25519 密钥对并向 Cloudflare 官方接口申请新 WARP WireGuard 凭据...${PLAIN}"
    _warp_wg_api_register_only "$cur_ep" || return 1

    if [ -n "$prev_lic" ]; then
        echo -e "${CYAN}>>> 检测到原先已绑定 WARP+ 许可证，正在为新设备自动续绑...${PLAIN}"
        warp_set_license "$prev_lic" --mode wg --no-reload || echo -e "${YELLOW}⚠️ 原 WARP+ 许可证自动续绑未成功（可能设备数已满），已保持 WARP Free 凭据可用。${PLAIN}"
    fi

    if [ -f "$CONFIG" ]; then
        _warp_rewrite_config_engine "wg" "40000" 1 || return 1
    fi
    echo -e "${GREEN}✅ 已成功注册并启用全新 WARP WireGuard 凭据 (IPv6: ${_WARP_V6}, Endpoint: ${_WARP_ENDPOINT})！${PLAIN}"
}

warp_set_license() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local lic_key="" force_mode="" no_reload=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode|-m)
                [ "$#" -ge 2 ] || { echo -e "${RED}❌ --mode 缺少参数 (wg|client)！${PLAIN}"; return 1; }
                force_mode="$2"; shift 2 ;;
            --wg) force_mode="wg"; shift ;;
            --client) force_mode="client"; shift ;;
            --no-reload) no_reload=1; shift ;;
            --yes|-y) shift ;;
            -*)
                echo -e "${RED}❌ 未知选项: $1${PLAIN}"; return 1 ;;
            *)
                [ -z "$lic_key" ] && lic_key="$1"
                shift ;;
        esac
    done

    if [ -z "$lic_key" ]; then
        read_tty -r -p "请输入 Cloudflare WARP+ 许可证密钥 (格式如 xxxxxxxx-xxxxxxxx-xxxxxxxx，输入 0 取消): " lic_key || return 1
        lic_key=$(printf '%s' "$lic_key" | tr -d ' \t\r\n"'\''')
        [ -z "$lic_key" ] || [ "$lic_key" = "0" ] && { echo -e "${YELLOW}已取消绑定。${PLAIN}"; return 0; }
    else
        lic_key=$(printf '%s' "$lic_key" | tr -d ' \t\r\n"'\''')
    fi

    if [[ ! "$lic_key" =~ ^[A-Za-z0-9-]{8,64}$ ]]; then
        echo -e "${RED}❌ WARP+ 许可证密钥格式无效 (${lic_key})！应为 8-64 位字母、数字与连字符组合。${PLAIN}"
        return 1
    fi

    local eng="${force_mode:-$(warp_detect_engine_mode)}"
    [ "$eng" = "none" ] && { command -v warp-cli >/dev/null 2>&1 && eng="client" || eng="wg"; }

    if [ "$eng" = "client" ]; then
        local cli
        cli=$(command -v warp-cli || true)
        if [ -z "$cli" ]; then
            echo -e "${RED}❌ 未检测到 warp-cli，请改用 'xm warp mode wg' 后绑定许可证！${PLAIN}"
            return 1
        fi
        if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
            systemctl start warp-svc 2>/dev/null || true
        fi
        _warp_wait_cli_ready "$cli" 12 || true
        local cur_port
        cur_port=$(warp_detect_socks_port "" "$cli")
        _warp_cli_has_registration "$cli" || _warp_cli_reg_new "$cli" >/dev/null 2>&1 || true
        if ! "$cli" --accept-tos registration license "$lic_key" 2>/dev/null && \
           ! "$cli" --accept-tos set-license "$lic_key" 2>/dev/null; then
            echo -e "${RED}❌ warp-cli 绑定 WARP+ 许可证失败，请确认密钥有效且关联设备未超上限 (最多 5 台)！${PLAIN}"
            return 1
        fi
        _warp_save_client_license "$lic_key" || true
        _warp_cli_apply_proxy_settings "$cli" "$cur_port"
        "$cli" --accept-tos connect >/dev/null 2>&1 || true
        _warp_wait_cli_connected "$cli" 12 || true
        if [ -f "$WARP_CACHE_FILE" ] && warp_load_cache_json >/dev/null 2>&1; then
            _WARP_LICENSE_KEY="$lic_key"
            _WARP_ACCOUNT_TYPE="plus"
            warp_save_cache_json
        fi
        echo -e "${GREEN}✅ 官方 warp-cli 已成功绑定 WARP+ 许可证 ($(_warp_mask_secret "$lic_key"))！${PLAIN}"
        _warp_cli_reg_show "$cli" 2>/dev/null || true
        return 0
    fi

    # 内置用户态 WireGuard (wg) 模式绑定 WARP+ 许可证
    warp_load_cache_json >/dev/null 2>&1 || true
    if [ -z "${_WARP_DEVICE_ID:-}" ] || [ -z "${_WARP_ACCESS_TOKEN:-}" ] || ! is_valid_warp_wg_key "${_WARP_PRIV_KEY:-}"; then
        echo -e "${CYAN}>>> 本地凭据缺少 device_id / access_token，正在自动注册新 WARP 设备后再绑定许可证...${PLAIN}"
        _warp_wg_api_register_only "${_WARP_ENDPOINT:-}" || return 1
    fi

    local put_payload put_resp get_resp
    put_payload="{\"license\":\"$(_warp_json_escape "$lic_key")\"}"
    echo -e "${CYAN}>>> 正在向 Cloudflare 官方接口绑定 WARP+ 许可证 ($(_warp_mask_secret "$lic_key"))...${PLAIN}"
    put_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X PUT "${WARP_API_BASE}/reg/${_WARP_DEVICE_ID}/account" \
        -H "Authorization: Bearer ${_WARP_ACCESS_TOKEN}" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$put_payload" 2>/dev/null || true)
    if [ -z "$put_resp" ]; then
        echo -e "${RED}❌ WARP+ 许可证绑定失败（密钥可能无效、已过期或绑定设备数超过 5 台上限）！${PLAIN}"
        return 1
    fi
    if ! _warp_parse_cf_api_response "$put_resp"; then
        echo -e "${RED}❌ WARP+ 许可证绑定被拒绝: ${_CF_API_ERR:-无效密钥}${PLAIN}"
        return 1
    fi

    get_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X GET "${WARP_API_BASE}/reg/${_WARP_DEVICE_ID}" \
        -H "Authorization: Bearer ${_WARP_ACCESS_TOKEN}" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" 2>/dev/null || true)
    if [ -n "$get_resp" ] && _warp_parse_cf_api_response "$get_resp"; then
        [ -n "$_CF_API_V4" ] && _WARP_V4="${_CF_API_V4%%/*}"
        [[ "$_CF_API_V6" == *:* ]] && _WARP_V6="${_CF_API_V6%%/*}"
        is_valid_warp_wg_key "$_CF_API_PUB" && _WARP_PUB_KEY="$_CF_API_PUB"
        [ -n "$_CF_API_EP4" ] && _WARP_EP_V4=$(_warp_normalize_ep_v4 "$_CF_API_EP4")
        [ -n "$_CF_API_EP6" ] && _WARP_EP_V6=$(_warp_normalize_ep_v6 "$_CF_API_EP6")
        if [ -n "$_CF_API_CID" ]; then
            _WARP_CLIENT_ID="$_CF_API_CID"
            _WARP_RESERVED=$(warp_wg_decode_reserved "$_CF_API_CID")
        fi
    fi

    _WARP_LICENSE_KEY="$lic_key"
    _WARP_ACCOUNT_TYPE="plus"
    warp_save_cache_json

    if [ "$no_reload" -eq 0 ] && [ -f "$CONFIG" ] && is_using_builtin_warp_wg; then
        _warp_rewrite_config_engine "wg" "40000" 0 || return 1
    fi
    echo -e "${GREEN}✅ WARP+ 许可证绑定成功 (账户等级: WARP+, 密钥: $(_warp_mask_secret "$lic_key"))！${PLAIN}"
    return 0
}

_warp_ensure_autoconnect_unit() {
    local cli_bin="${1:-}"
    local enable_now="${2:-1}"
    if [ -z "$cli_bin" ]; then
        cli_bin=$(command -v warp-cli 2>/dev/null || echo "/usr/bin/warp-cli")
    fi
    local unit_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    local unit_path="${XM_WARP_AUTOCONNECT_UNIT:-${unit_dir%/}/warp-proxy-autoconnect.service}"
    local need_write=0
    if [ ! -f "$unit_path" ] || \
       ! grep -qF 'PartOf=warp-svc.service' "$unit_path" 2>/dev/null || \
       ! grep -qF 'TimeoutStartSec=30s' "$unit_path" 2>/dev/null || \
       ! grep -qF 'mode proxy' "$unit_path" 2>/dev/null; then
        need_write=1
    fi
    if [ "$need_write" -eq 1 ]; then
        mkdir -p "$(dirname "$unit_path")" 2>/dev/null || return 1
        local tmp_u="${unit_path}.tmp.$$"
        cat > "$tmp_u" << EOF
[Unit]
Description=Cloudflare WARP Proxy Auto Connect
After=network-online.target warp-svc.service
Wants=network-online.target
Requires=warp-svc.service
PartOf=warp-svc.service

[Service]
Type=oneshot
TimeoutStartSec=30s
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=/bin/bash -c 'CLI=\$(command -v warp-cli || echo ${cli_bin}); for _i in \$(seq 1 15); do "\$CLI" --accept-tos status >/dev/null 2>&1 && break; sleep 1; done; "\$CLI" --accept-tos mode proxy >/dev/null 2>&1 || "\$CLI" --accept-tos set-mode proxy >/dev/null 2>&1 || true; exec "\$CLI" --accept-tos connect'
ExecStop=/bin/bash -c 'CLI=\$(command -v warp-cli || echo ${cli_bin}); "\$CLI" --accept-tos disconnect >/dev/null 2>&1 || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target warp-svc.service
EOF
        chmod 644 "$tmp_u" 2>/dev/null || true
        mv -f "$tmp_u" "$unit_path" 2>/dev/null || { rm -f "$tmp_u" 2>/dev/null || true; return 1; }
        if is_systemd || [ -n "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
            command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true
        fi
    fi
    if [ "$enable_now" = "1" ]; then
        if is_systemd || [ -n "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
            if command -v systemctl >/dev/null 2>&1; then
                systemctl enable --now warp-proxy-autoconnect.service >/dev/null 2>&1 || \
                    systemctl enable warp-proxy-autoconnect.service >/dev/null 2>&1 || true
            fi
        fi
    fi
    return 0
}

warp_manage_mode() {
    if [ "${1:-}" = masque ]; then
        shift
        xm_config_locked _mq_apply switch "$@"
        return $?
    fi
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local target="" opt_ep="" opt_lic="" opt_port="" keep_svc=0 auto_yes=0 force_flag=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            wg|wireguard|builtin) target="wg"; shift ;;
            client|cli|socks|socks5|warp-cli) target="client"; shift ;;
            status|info|show) target="status"; shift ;;
            --endpoint|-e)
                [ "$#" -ge 2 ] || { echo -e "${RED}❌ --endpoint 缺少参数！${PLAIN}"; return 1; }
                opt_ep="$2"; shift 2 ;;
            --license|-l)
                [ "$#" -ge 2 ] || { echo -e "${RED}❌ --license 缺少参数！${PLAIN}"; return 1; }
                opt_lic="$2"; shift 2 ;;
            --port|-p)
                [ "$#" -ge 2 ] || { echo -e "${RED}❌ --port 缺少参数！${PLAIN}"; return 1; }
                opt_port="$2"; shift 2 ;;
            --keep-svc) keep_svc=1; shift ;;
            --force) force_flag=1; shift ;;
            --yes|-y) auto_yes=1; shift ;;
            *)
                echo -e "${RED}❌ 未知模式或参数: $1（用法: xm warp mode [wg|client|masque|status]）${PLAIN}"
                return 1 ;;
        esac
    done

    local cur_eng svc_state="未运行"
    cur_eng=$(warp_detect_engine_mode)
    if is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; then
        svc_state="运行中 (warp-svc)"
    fi

    if [ "$target" = "status" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}           Cloudflare WARP 三引擎模式状态         ${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        case "$cur_eng" in
            masque) echo "  当前激活引擎 : Xray MASQUE $(warp_masque_proto)" ;;
            wg)     echo -e "  当前激活引擎 : ${GREEN}wg — Xray 内置用户态 WireGuard (noKernelTun)${PLAIN}" ;;
            client) echo -e "  当前激活引擎 : ${CYAN}client — 官方 warp-cli 本地 SOCKS5 代理${PLAIN}" ;;
            *)      echo -e "  当前激活引擎 : ${YELLOW}未配置 WARP 出站${PLAIN}" ;;
        esac
        echo -e "  warp-svc 进程: ${CYAN}${svc_state}${PLAIN}"
        echo -e "  warp-cli 命令: $(command -v warp-cli >/dev/null 2>&1 && echo "${GREEN}已安装${PLAIN}" || echo "${YELLOW}未安装 (内置 wg 模式无需安装)${PLAIN}")"
        echo -e "  WG 凭据缓存  : $([ -f "$WARP_CACHE_FILE" ] && echo "${GREEN}已就绪 (${WARP_CACHE_FILE})${PLAIN}" || echo "${YELLOW}尚未生成${PLAIN}")"
        echo -e "${BLUE}==================================================${PLAIN}"
        return 0
    fi

    if [ -z "$target" ]; then
        warp_manage_mode status
        echo -e "请选择要切换的 WARP 出站引擎："
        echo -e "  ${GREEN}1.${PLAIN} Xray 内置用户态 WireGuard (${GREEN}wg${PLAIN})     — 免守护进程省 ~100MB 内存，Alpine/Rocky/Debian 全通用 $([ "$cur_eng" = "wg" ] && echo "${YELLOW}👈 [当前]${PLAIN}")"
        echo -e "  ${GREEN}2.${PLAIN} 官方客户端 SOCKS5 代理 (${CYAN}client${PLAIN}) — 使用官方 warp-svc 守护进程 (支持 MASQUE 协议) $([ "$cur_eng" = "client" ] && echo "${YELLOW}👈 [当前]${PLAIN}")"
        echo "  3. Xray MASQUE（默认 H2，可选 H3）"
        echo -e "  ${YELLOW}0.${PLAIN} 取消返回"
        local sel=""
        read_tty -r -p "请选择 [0-3]: " sel || return 0
        sel=$(printf '%s' "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            1|wg) target="wg" ;;
            2|client) target="client" ;;
            3|masque) _mq_menu; return $? ;;
            *) return 0 ;;
        esac
    fi

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到 Xray 配置文件 ($CONFIG)，请先安装 Xray 后再切换出站引擎！${PLAIN}"; return 1; }

    if [ "$target" = "wg" ]; then
        local valid_ep=""
        if [ -n "$opt_ep" ]; then
            if ! valid_ep=$(warp_wg_validate_endpoint "$opt_ep"); then
                echo -e "${RED}❌ --endpoint 格式无效 (${opt_ep})！${PLAIN}"
                return 1
            fi
        fi

        if ! warp_load_cache_json >/dev/null 2>&1; then
            echo -e "${CYAN}>>> 未检测到现成 WireGuard 凭据缓存，正在自动向 Cloudflare 官方接口申请...${PLAIN}"
            _warp_wg_api_register_only "$valid_ep" || return 1
        elif [ -n "$valid_ep" ]; then
            _WARP_ENDPOINT="$valid_ep"
            if [[ "$valid_ep" == \[* ]]; then
                _WARP_EP_V6="$valid_ep"
            else
                _WARP_EP_V4="$valid_ep"
            fi
            warp_save_cache_json
        fi

        if [ -n "$opt_lic" ]; then
            warp_set_license "$opt_lic" --mode wg --no-reload || return 1
            warp_load_cache_json >/dev/null 2>&1 || true
        fi

        _warp_rewrite_config_engine "wg" "40000" 1 || return 1

        if [ "$keep_svc" -eq 0 ] && is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; then
            local stop_svc="y"
            if [ "$auto_yes" -ne 1 ] && { [ -t 0 ] || ( : </dev/tty ) 2>/dev/null; }; then
                read_tty -r -p "是否同时停止并禁用官方 warp-svc 后台服务以立即释放 ~100MB 内存？[Y/n]: " stop_svc || stop_svc="y"
            fi
            if [[ -z "$stop_svc" || "$stop_svc" == "y" || "$stop_svc" == "Y" ]]; then
                command -v warp-cli >/dev/null 2>&1 && warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
                systemctl disable --now warp-proxy-autoconnect.service >/dev/null 2>&1 || true
                systemctl disable --now warp-svc.service >/dev/null 2>&1 || true
                local _x_unit="${XM_XRAY_UNIT_PATH:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}/xray.service}"
                if [ -f "$_x_unit" ] && grep -q 'Wants=.*warp-svc\.service' "$_x_unit" 2>/dev/null; then
                    sed -i 's/^\(Wants=.*\) warp-svc\.service$/\1/; /^Wants=warp-svc\.service$/d' "$_x_unit" 2>/dev/null || true
                    systemctl daemon-reload >/dev/null 2>&1 || true
                fi
                echo -e "${GREEN}✅ 已停止并关闭后台 warp-svc 服务，内存已释放。${PLAIN}"
            fi
        fi
        echo -e "${GREEN}✅ 已无损切换至 Xray 内置用户态 WireGuard 引擎 (Endpoint: ${_WARP_ENDPOINT}，全部分流规则已完整保留)！${PLAIN}"
        return 0
    fi

    # target == client
    if [ "${TUNNEL_MODE:-0}" = "1" ] && ! is_systemd && [ "$force_flag" -eq 0 ] && [ "${XM_WARP_ALLOW_NO_CLI:-0}" != "1" ]; then
        echo -e "${RED}❌ 当前为无 Systemd 纯容器环境，官方 warp-svc 守护进程无法运行，请保持使用 'xm warp mode wg'！${PLAIN}"
        return 1
    fi

    local cli socks_port
    cli=$(command -v warp-cli || true)
    if [ -z "$cli" ] && [ "$force_flag" -eq 0 ] && [ "${XM_WARP_ALLOW_NO_CLI:-0}" != "1" ]; then
        if command -v apt-get >/dev/null 2>&1 && is_systemd && [ "${XM_SKIP_APT_INSTALL:-0}" != "1" ]; then
            if [ "$auto_yes" -eq 1 ] && [ "${EUID:-$(id -u 2>/dev/null || echo 1)}" -eq 0 ]; then
                warp_upgrade_pkg "" || return 1
                cli=$(command -v warp-cli || true)
            elif [ "$auto_yes" -ne 1 ] && { [ -t 0 ] || ( : </dev/tty ) 2>/dev/null; }; then
                local inst_ans=""
                read_tty -r -p "未检测到官方 warp-cli 客户端，是否现在通过 apt 自动安装官方无 GUI 版 cloudflare-warp？[Y/n]: " inst_ans || inst_ans="n"
                if [[ -z "$inst_ans" || "$inst_ans" == "y" || "$inst_ans" == "Y" ]]; then
                    warp_upgrade_pkg "" || return 1
                    cli=$(command -v warp-cli || true)
                fi
            fi
        fi
        if [ -z "$cli" ]; then
            echo -e "${RED}❌ 未安装官方 warp-cli 客户端（非 Debian/Ubuntu 系统请直接使用跨平台的 'xm warp mode wg'）！${PLAIN}"
            return 1
        fi
    fi

    socks_port=$(warp_detect_socks_port "$opt_port" "$cli")
    if [[ ! "$socks_port" =~ ^[0-9]+$ ]] || [ "$socks_port" -lt 1 ] || [ "$socks_port" -gt 65535 ]; then
        echo -e "${RED}❌ 无效 SOCKS5 端口: ${socks_port}${PLAIN}"
        return 1
    fi

    if [ -n "$cli" ]; then
        if is_systemd; then
            systemctl enable --now warp-svc.service >/dev/null 2>&1 || systemctl start warp-svc >/dev/null 2>&1 || true
        fi
        _warp_wait_cli_ready "$cli" 12 || true
        if ! _warp_cli_has_registration "$cli"; then
            _warp_cli_reg_new "$cli" >/dev/null 2>&1 || true
        fi
        if [ -n "$opt_lic" ]; then
            if "$cli" --accept-tos registration license "$opt_lic" >/dev/null 2>&1 || \
               "$cli" --accept-tos set-license "$opt_lic" >/dev/null 2>&1; then
                _warp_save_client_license "$opt_lic" || true
            fi
        fi
        _warp_cli_apply_proxy_settings "$cli" "$socks_port"
        "$cli" --accept-tos connect >/dev/null 2>&1 || true
        _warp_wait_cli_connected "$cli" 12 || true
    fi

    if is_systemd || [ -n "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
        _warp_ensure_autoconnect_unit "${cli:-/usr/bin/warp-cli}" 1 || true
    fi

    _warp_rewrite_config_engine "client" "$socks_port" 1 || return 1
    echo -e "${GREEN}✅ 已无损切换至官方 warp-cli SOCKS5 客户端引擎 (127.0.0.1:${socks_port}，全部分流规则与 WG 凭据缓存已完整保留)！${PLAIN}"
    return 0
}

_warp_pick_free_local_ports() {
    local count="${1:-1}" listen_snap="" p got=0
    if [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        listen_snap=$(awk '
            function hex2dec(h,    i, c, v, n) {
                h = toupper(h); n = 0
                for (i = 1; i <= length(h); i++) {
                    c = substr(h, i, 1); v = index("0123456789ABCDEF", c) - 1
                    if (v >= 0) n = n * 16 + v
                }
                return n
            }
            $4 == "0A" { split($2, a, ":"); printf ":%d \n", hex2dec(a[2]) }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null || true)
    elif command -v ss >/dev/null 2>&1; then
        listen_snap=$(ss -tln 2>/dev/null || true)
    elif [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
        listen_snap=$(netstat -tln 2>/dev/null || true)
    fi
    for p in $(seq 43451 43699); do
        if ! printf '%s\n' "$listen_snap" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            got=$((got + 1))
            [ "$got" -ge "$count" ] && return 0
        fi
    done
    return 1
}

_warp_is_local_port_listening() {
    local p="$1" hex_p=""
    if [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        hex_p=$(printf '%04X' "$p")
        awk -v hp=":${hex_p}$" '$4 == "0A" && toupper($2) ~ hp {found=1; exit} END{exit !found}' /proc/net/tcp /proc/net/tcp6 2>/dev/null && return 0
    elif command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -qE ":${p}[[:space:]]" && return 0
    elif [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | grep -qE ":${p}[[:space:]]" && return 0
    fi
    return 1
}

warp_wg_scan_endpoints() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local apply_now=0 auto_yes=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --apply|-a) apply_now=1; shift ;;
            --yes|-y)   apply_now=1; auto_yes=1; shift ;;
            auto)       shift ;;
            *)          echo -e "${RED}❌ 未知参数: $1（用法: xm warp endpoint auto [--apply]）${PLAIN}"; return 1 ;;
        esac
    done

    if ! warp_load_cache_json >/dev/null 2>&1; then
        echo -e "${RED}❌ 未找到有效的 WireGuard WARP 凭据，请先执行 'xm warp mode wg' 或 'xm warp register'！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; then
        echo -e "${RED}❌ 未找到可执行 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi

    local host_v4=1 host_v6=0
    read -r host_v4 host_v6 <<< "$(_warp_detect_host_stack)"
    local -a cands=()
    if [ -n "${WARP_ENDPOINT_CANDIDATES:-}" ]; then
        local _c
        for _c in $WARP_ENDPOINT_CANDIDATES; do
            cands+=("$_c")
        done
    else
        if [ "$host_v4" -eq 1 ]; then
            cands+=(
                "162.159.192.1:2408" "162.159.192.1:500" "162.159.192.1:1701" "162.159.192.1:4500"
                "162.159.193.1:2408" "162.159.193.1:500"
                "188.114.96.1:2408"  "188.114.96.1:500"
                "188.114.98.1:2408"  "188.114.98.1:4500"
            )
        fi
        if [ "$host_v6" -eq 1 ]; then
            cands+=(
                "[2606:4700:d0::a29f:c001]:2408" "[2606:4700:d0::a29f:c001]:500"
                "[2606:4700:d0::a29f:c001]:1701" "[2606:4700:d0::a29f:c001]:4500"
                "[2606:4700:d1::a29f:c001]:2408" "[2606:4700:d1::a29f:c001]:500"
            )
        fi
    fi

    local total="${#cands[@]}"
    [ "$total" -gt 0 ] || { echo -e "${RED}❌ 无可用候选 Endpoint！${PLAIN}"; return 1; }

    echo -e "${CYAN}>>> 正在并发实测 ${total} 个官方 WARP Endpoint (端口 2408/500/1701/4500 真实 WireGuard 握手与 RTT)...${PLAIN}"
    local scan_out="" best_ep=""
    scan_out=$(
        set +e
        local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid="" _cleaned=0
        _ep_scan_cleanup() {
            [ "$_cleaned" -eq 1 ] && return 0
            _cleaned=1
            if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                kill "$tmp_pid" 2>/dev/null || true
                wait "$tmp_pid" 2>/dev/null || true
            fi
            [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
        }
        trap '_ep_scan_cleanup; exit 130' INT TERM
        trap '_ep_scan_cleanup' EXIT

        tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-warp-scan.XXXXXX" 2>/dev/null || mktemp -d)
        tmp_cfg="${tmp_dir}/scan.json"
        tmp_log="${tmp_dir}/scan.log"

        local -a ports=()
        while IFS= read -r _p; do
            [ -n "$_p" ] && ports+=("$_p")
        done < <(_warp_pick_free_local_ports "$total")
        if [ "${#ports[@]}" -lt "$total" ]; then
            exit 1
        fi

        local res_field=""
        if [[ "${_WARP_RESERVED:-}" =~ ^\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]$ ]]; then
            res_field="\"reserved\":${_WARP_RESERVED},"
        fi
        local e_sk e_pk e_v4 e_v6 wg_ds inbs="" outs="" rules="" idx=0 ep sp e_ep
        wg_ds=$(warp_wg_domain_strategy)
        e_sk=$(_warp_json_escape "$_WARP_PRIV_KEY")
        e_pk=$(_warp_json_escape "$_WARP_PUB_KEY")
        e_v4=$(_warp_json_escape "${_WARP_V4:-172.16.0.2}/32")
        e_v6=$(_warp_json_escape "${_WARP_V6}/128")

        for idx in $(seq 0 $((total - 1))); do
            ep="${cands[$idx]}"
            sp="${ports[$idx]}"
            e_ep=$(_warp_json_escape "$ep")
            inbs="${inbs:+${inbs},}{\"tag\":\"in-${idx}\",\"listen\":\"127.0.0.1\",\"port\":${sp},\"protocol\":\"socks\",\"settings\":{\"udp\":true}}"
            outs="${outs:+${outs},}{\"tag\":\"wg-${idx}\",\"protocol\":\"wireguard\",\"settings\":{\"noKernelTun\":true,\"secretKey\":\"${e_sk}\",\"address\":[\"${e_v4}\",\"${e_v6}\"],${res_field}\"peers\":[{\"publicKey\":\"${e_pk}\",\"endpoint\":\"${e_ep}\",\"keepAlive\":25}],\"mtu\":1280},\"streamSettings\":{\"sockopt\":{\"domainStrategy\":\"${wg_ds}\"}}}"
            rules="${rules:+${rules},}{\"type\":\"field\",\"inboundTag\":[\"in-${idx}\"],\"outboundTag\":\"wg-${idx}\"}"
        done

        printf '{"log":{"loglevel":"error"},"inbounds":[%s],"outbounds":[%s],"routing":{"domainStrategy":"AsIs","rules":[%s]}}\n' "$inbs" "$outs" "$rules" > "$tmp_cfg"
        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            exit 1
        fi
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
        tmp_pid=$!

        local can_chk=0 _i
        if [ -r /proc/net/tcp ] || command -v ss >/dev/null 2>&1 || { [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; }; then
            can_chk=1
        fi
        if [ "$can_chk" -eq 1 ]; then
            for _i in $(seq 1 20); do
                kill -0 "$tmp_pid" 2>/dev/null || break
                _warp_is_local_port_listening "${ports[0]}" && break
                sleep 0.15
            done
        else
            sleep 0.15
        fi

        local trace_url="${WARP_SCAN_TRACE_URL:-https://1.1.1.1/cdn-cgi/trace}"
        [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ] && [ -z "${WARP_SCAN_TRACE_URL:-}" ] && trace_url="https://[2606:4700:4700::1111]/cdn-cgi/trace"

        local -a pids=()
        for idx in $(seq 0 $((total - 1))); do
            ep="${cands[$idx]}"
            sp="${ports[$idx]}"
            (
                local out t_tot ms colo w_st
                out=$(LC_ALL=C XM_WARP_PROBE_ENDPOINT="$ep" XM_WARP_PROBE_DEVID="${_WARP_DEVICE_ID:-}" XM_WARP_PROBE_PRIVKEY="${_WARP_PRIV_KEY:-}" curl -fsS --connect-timeout 3 --max-time 5 -x "socks5h://127.0.0.1:${sp}" -w '\n__TIME__:%{time_total}' "$trace_url" 2>/dev/null || true)
                if printf '%s\n' "$out" | grep -qE '^warp=(on|plus)$'; then
                    t_tot=$(printf '%s\n' "$out" | sed -n 's/^__TIME__://p' | tail -n1)
                    colo=$(printf '%s\n' "$out" | sed -n 's/^colo=//p' | head -n1)
                    w_st=$(printf '%s\n' "$out" | sed -n 's/^warp=//p' | head -n1)
                    ms=$(LC_ALL=C awk -v t="${t_tot:-9}" 'BEGIN { printf "%05d", (t + 0) * 1000 }')
                    printf '%s|%s|%s|%s\n' "$ms" "$ep" "${colo:-CF}" "${w_st:-on}" > "${tmp_dir}/ok_${idx}"
                fi
            ) &
            pids+=("$!")
        done
        for _p in "${pids[@]}"; do
            wait "$_p" 2>/dev/null || true
        done

        if ls "${tmp_dir}"/ok_* >/dev/null 2>&1; then
            sort "${tmp_dir}"/ok_*
            exit 0
        fi
        exit 1
    ) || true

    if [ -n "$scan_out" ]; then
        printf '%s\n' "$scan_out" | awk -F'|' '
            BEGIN { rank = 0 }
            NF == 4 && $1 ~ /^[0-9]+$/ {
                rank++
                if (rank == 1) {
                    print "------------------------------------------------------------"
                    printf "  %-4s %-34s %-10s %-8s\n", "排名", "候选 Endpoint", "握手延迟", "边缘机房"
                    print "------------------------------------------------------------"
                }
                printf "  #%-3d %-34s %4d ms    %s (warp=%s)\n", rank, $2, $1 + 0, $3, $4
            }
            END {
                if (rank > 0) print "------------------------------------------------------------"
            }
        '
        best_ep=$(printf '%s\n' "$scan_out" | head -n1 | cut -d'|' -f2 | tr -d ' \t\r\n')
    fi
    if [ -z "$best_ep" ]; then
        echo -e "${RED}❌ 所有候选官方 Endpoint 握手均超时！请检查宿主机 UDP 出站防火墙限制，或手动输入第三方优选反代 Endpoint。${PLAIN}"
        return 1
    fi

    echo -e "${GREEN}🏆 扫描完成！当前最快可用 WARP Endpoint: ${CYAN}${best_ep}${PLAIN}"
    if [ "$apply_now" -eq 1 ]; then
        warp_wg_set_endpoint "$best_ep"
        return $?
    fi
    if [ "$auto_yes" -eq 0 ] && { [ -t 0 ] || ( : </dev/tty ) 2>/dev/null; }; then
        local ans=""
        read_tty -r -p "是否立即切换并应用最优 Endpoint (${best_ep})？[Y/n]: " ans || ans="n"
        if [[ -z "$ans" || "$ans" == "y" || "$ans" == "Y" ]]; then
            warp_wg_set_endpoint "$best_ep"
            return $?
        fi
    else
        echo -e "${YELLOW}💡 提示: 执行 'xm warp endpoint auto --apply' 可免确认直接应用最优 Endpoint。${PLAIN}"
    fi
    return 0
}

warp_wg_set_endpoint() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local first="${1:-}"
    if [ "$first" = "auto" ] || [ "$first" = "scan" ] || [ "$first" = "--apply" ]; then
        warp_wg_scan_endpoints "$@"
        return $?
    fi

    local input_ep=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --apply|-a|--yes|-y) shift ;;
            *) [ -z "$input_ep" ] && input_ep="$1"; shift ;;
        esac
    done

    warp_load_cache_json >/dev/null 2>&1 || true
    if [ -f "$CONFIG" ] && ! is_using_builtin_warp_wg && [ ! -f "$WARP_CACHE_FILE" ]; then
        echo -e "${RED}❌ 当前处于 client 模式且无内置 WireGuard 配置，请先执行 'xm warp mode wg' 切换至内置 WireGuard 引擎！${PLAIN}"
        return 1
    fi

    local host_v4=1 host_v6=0 def_choice="2" cur_ep="${_WARP_ENDPOINT:-未知}" chosen=""
    read -r host_v4 host_v6 <<< "$(_warp_detect_host_stack)"
    if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
        def_choice="6"
    fi

    if [ -n "$input_ep" ]; then
        if ! chosen=$(warp_wg_validate_endpoint "$input_ep"); then
            echo -e "${RED}❌ Endpoint 格式无效: ${input_ep}（示例: 162.159.192.1:500、auto 或 [2606:4700:d0::a29f:c001]:2408）${PLAIN}"
            return 1
        fi
    else
        local stack_label="IPv4 + IPv6 双栈"
        [ "$host_v4" -eq 1 ] && [ "$host_v6" -eq 0 ] && stack_label="纯 IPv4 宿主机"
        [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ] && stack_label="纯 IPv6 宿主机 (默认推荐 IPv6 节点)"
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "当前 WireGuard Endpoint: ${CYAN}${cur_ep}${PLAIN} | 宿主机网络: ${YELLOW}${stack_label}${PLAIN}"
        echo -e "请选择 Cloudflare WARP 官方接入点 (UDP 2408 被阻断时推荐切 500/1701/4500 或选 a 自动优选)："
        echo -e "  ${GREEN}a.${PLAIN} 自动并发扫描最低延迟可用 Endpoint (auto) ${GREEN}[强烈推荐]${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 162.159.192.1:2408                 ${CYAN}[IPv4 默认端口]${PLAIN}"
        echo -e "  ${GREEN}2.${PLAIN} 162.159.192.1:500                  ${CYAN}[IPv4 防封推荐 - IKEv2 端口]${PLAIN}"
        echo -e "  ${GREEN}3.${PLAIN} 162.159.192.1:1701                 ${CYAN}[IPv4 备选 - L2TP 端口]${PLAIN}"
        echo -e "  ${GREEN}4.${PLAIN} 162.159.192.1:4500                 ${CYAN}[IPv4 备选 - NAT-T 端口]${PLAIN}"
        echo -e "  ${GREEN}5.${PLAIN} [2606:4700:d0::a29f:c001]:2408     ${CYAN}[纯 IPv6 默认端口]${PLAIN}"
        echo -e "  ${GREEN}6.${PLAIN} [2606:4700:d0::a29f:c001]:500      ${CYAN}[纯 IPv6 防封推荐 - 500 端口]${PLAIN}"
        echo -e "  ${GREEN}7.${PLAIN} [2606:4700:d0::a29f:c001]:4500     ${CYAN}[纯 IPv6 备选 - 4500 端口]${PLAIN}"
        echo -e "  ${GREEN}8.${PLAIN} 手动输入自定义优选 WARP Endpoint (IP:端口 或 [IPv6]:端口)"
        echo -e "  ${YELLOW}0.${PLAIN} 取消"
        local c="" raw_ep=""
        read_tty -r -p "请选择 [a/1-8/0，直接回车默认 ${def_choice}]: " c || return 0
        c=$(printf '%s' "$c" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
        [ -z "$c" ] && c="$def_choice"
        case "$c" in
            a|auto) warp_wg_scan_endpoints --apply; return $? ;;
            1) chosen="162.159.192.1:2408" ;;
            2) chosen="162.159.192.1:500" ;;
            3) chosen="162.159.192.1:1701" ;;
            4) chosen="162.159.192.1:4500" ;;
            5) chosen="[2606:4700:d0::a29f:c001]:2408" ;;
            6) chosen="[2606:4700:d0::a29f:c001]:500" ;;
            7) chosen="[2606:4700:d0::a29f:c001]:4500" ;;
            8)
                read_tty -r -p "请输入 Endpoint (如 162.159.193.10:2408 或 [2606:4700:d0::a29f:c001]:500): " raw_ep || return 0
                if ! chosen=$(warp_wg_validate_endpoint "$raw_ep"); then
                    echo -e "${RED}❌ Endpoint 格式无效！${PLAIN}"
                    return 1
                fi
                ;;
            0) return 0 ;;
            *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
        esac
    fi

    if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ] && [[ "$chosen" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+: ]]; then
        echo -e "${YELLOW}⚠️ 警告: 当前宿主机无可用 IPv4 出站，选择 IPv4 Endpoint (${chosen}) 可能导致连接超时，建议使用 IPv6 Endpoint！${PLAIN}"
    fi

    if [ -f "$CONFIG" ] && is_using_builtin_warp_wg; then
        _warp_update_config_wg_endpoint "$chosen" || return 1
    fi
    if [ -f "$WARP_CACHE_FILE" ] || is_valid_warp_wg_key "${_WARP_PRIV_KEY:-}"; then
        _WARP_ENDPOINT="$chosen"
        if [[ "$chosen" == \[* ]]; then
            _WARP_EP_V6="$chosen"
        else
            _WARP_EP_V4="$chosen"
        fi
        warp_save_cache_json
    fi
    echo -e "${GREEN}✅ WireGuard Endpoint 已切换为 ${chosen}！可执行 'xm warp test' 验证连通性。${PLAIN}"
    return 0
}

_warp_run_socks_probe_suite() {
    local socks_port="$1" check_ai="$2" engine_desc="$3"
    local proxy="socks5h://127.0.0.1:${socks_port}"
    local ua="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}      Cloudflare WARP 出口连通性与解锁真机实测    ${PLAIN}"
    echo -e "  测试通道 : ${CYAN}${engine_desc}${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"

    local v4_raw v6_raw v4_ok=0 v6_ok=0 v4_ip="" v4_loc="" v4_colo="" v4_w="" v4_ms=""
    local v6_ip="" v6_loc="" v6_colo="" v6_w="" v6_ms="" t_raw=""

    v4_raw=$(LC_ALL=C curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -w '\n__TIME__:%{time_total}' "${WARP_TEST_V4_URL:-https://1.1.1.1/cdn-cgi/trace}" 2>/dev/null || true)
    if [ -n "$v4_raw" ]; then
        v4_ip=$(printf '%s\n' "$v4_raw" | sed -n 's/^ip=//p' | head -n1)
        v4_loc=$(printf '%s\n' "$v4_raw" | sed -n 's/^loc=//p' | head -n1)
        v4_colo=$(printf '%s\n' "$v4_raw" | sed -n 's/^colo=//p' | head -n1)
        v4_w=$(printf '%s\n' "$v4_raw" | sed -n 's/^warp=//p' | head -n1)
        t_raw=$(printf '%s\n' "$v4_raw" | sed -n 's/^__TIME__://p' | tail -n1)
        v4_ms=$(LC_ALL=C awk -v t="${t_raw:-0}" 'BEGIN { printf "%.0f", (t + 0) * 1000 }')
        [[ "$v4_w" == "on" || "$v4_w" == "plus" ]] && v4_ok=1
    fi

    v6_raw=$(LC_ALL=C curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -w '\n__TIME__:%{time_total}' "${WARP_TEST_V6_URL:-https://[2606:4700:4700::1111]/cdn-cgi/trace}" 2>/dev/null || true)
    if [ -n "$v6_raw" ]; then
        v6_ip=$(printf '%s\n' "$v6_raw" | sed -n 's/^ip=//p' | head -n1)
        v6_loc=$(printf '%s\n' "$v6_raw" | sed -n 's/^loc=//p' | head -n1)
        v6_colo=$(printf '%s\n' "$v6_raw" | sed -n 's/^colo=//p' | head -n1)
        v6_w=$(printf '%s\n' "$v6_raw" | sed -n 's/^warp=//p' | head -n1)
        t_raw=$(printf '%s\n' "$v6_raw" | sed -n 's/^__TIME__://p' | tail -n1)
        v6_ms=$(LC_ALL=C awk -v t="${t_raw:-0}" 'BEGIN { printf "%.0f", (t + 0) * 1000 }')
        [[ "$v6_w" == "on" || "$v6_w" == "plus" ]] && v6_ok=1
    fi

    if [ "$v4_ok" -eq 1 ]; then
        echo -e "  ${GREEN}✅ IPv4 出口${PLAIN} : ${CYAN}${v4_ip}${PLAIN} | 地区: ${GREEN}${v4_loc:-?}${PLAIN} | 机房: ${CYAN}${v4_colo:-?}${PLAIN} | warp=${GREEN}${v4_w}${PLAIN} (${v4_ms}ms)"
    elif [ -n "$v4_w" ]; then
        echo -e "  ${RED}❌ IPv4 出口${PLAIN} : ${v4_ip:-未知} | warp=${RED}${v4_w}${PLAIN} (流量未经过 WARP 隧道！)"
    else
        echo -e "  ${YELLOW}❌ IPv4 出口${PLAIN} : 检测超时或未通"
    fi

    if [ "$v6_ok" -eq 1 ]; then
        echo -e "  ${GREEN}✅ IPv6 出口${PLAIN} : ${CYAN}${v6_ip}${PLAIN} | 地区: ${GREEN}${v6_loc:-?}${PLAIN} | 机房: ${CYAN}${v6_colo:-?}${PLAIN} | warp=${GREEN}${v6_w}${PLAIN} (${v6_ms}ms) ${CYAN}[AI 分流主通道]${PLAIN}"
    elif [ -n "$v6_w" ]; then
        echo -e "  ${RED}❌ IPv6 出口${PLAIN} : ${v6_ip:-未知} | warp=${RED}${v6_w}${PLAIN} (流量未经过 WARP 隧道！)"
    else
        echo -e "  ${YELLOW}❌ IPv6 出口${PLAIN} : 检测超时或未通"
    fi

    if [ "$v4_ok" -eq 0 ] && [ "$v6_ok" -eq 0 ]; then
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "${RED}❌ WARP 隧道未连通！${PLAIN}"
        echo -e "${YELLOW}💡 排障建议: 若使用内置 WireGuard，常见原因为 UDP 2408 端口被封禁，请执行 'xm warp endpoint auto --apply' 自动优选可用端口；若使用 client 模式请执行 'xm warp restart'。${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        return 1
    fi

    if [ "$check_ai" -eq 1 ]; then
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "${CYAN}>>> 正在通过当前 WARP 出口并发探测 AI 与流媒体解锁状态...${PLAIN}"
        local ai_dir _ap
        local -a ai_pids=()
        ai_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-warp-ai.XXXXXX" 2>/dev/null || mktemp -d)

        # 1. ChatGPT / OpenAI
        (
            local tr loc="" ios_out code body
            tr=$(curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" "${WARP_AI_CHATGPT_TRACE_URL:-https://chatgpt.com/cdn-cgi/trace}" 2>/dev/null || true)
            loc=$(printf '%s\n' "$tr" | sed -n 's/^loc=//p' | head -n1 | tr -d ' \t\r\n')
            ios_out=$(curl -sS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '\n__CODE__:%{http_code}' "${WARP_AI_OPENAI_URL:-https://ios.chat.openai.com/public-api/mobile/server_status/v1}" 2>/dev/null || true)
            code=$(printf '%s\n' "$ios_out" | sed -n 's/^__CODE__://p' | tail -n1 | tr -d ' \t\r\n')
            body=$(printf '%s\n' "$ios_out" | grep -v '^__CODE__:' || true)
            if [[ "$loc" =~ ^(CN|HK|MO|RU|BY|IR|KP|CU|SY)$ ]] || printf '%s' "$body" | grep -qiE 'unsupported_country|vpn_not_allowed|request is not allowed'; then
                printf 'FLAG|  %-16s : ❌ 区域或出口受限 (地区: %s, HTTP %s)\n' "ChatGPT/OpenAI" "${loc:-未知}" "${code:-000}" > "${ai_dir}/1_openai"
            elif [ "$code" = "200" ] && printf '%s' "$body" | grep -qi 'normal'; then
                printf 'OK|  %-16s : ✅ 完整解锁 (Web + App 正常 | 出口地区: %s)\n' "ChatGPT/OpenAI" "${loc:-未知}" > "${ai_dir}/1_openai"
            elif [ "$code" = "429" ]; then
                printf 'FLAG|  %-16s : ⚠️ 当前出口 IP 触发风控限流 (HTTP 429 | 地区: %s)\n' "ChatGPT/OpenAI" "${loc:-未知}" > "${ai_dir}/1_openai"
            elif [ -n "$loc" ]; then
                printf 'OK|  %-16s : ✅ 区域支持 (出口地区: %s | 网页与客户端正常)\n' "ChatGPT/OpenAI" "$loc" > "${ai_dir}/1_openai"
            elif [ "$code" = "403" ] && ! printf '%s' "$body" | grep -qiE 'Just a moment|_cf_chl_opt|challenge-platform|<html|<!DOCTYPE'; then
                printf 'FLAG|  %-16s : ⚠️ 当前出口 IP 触发风控验证 (HTTP 403)\n' "ChatGPT/OpenAI" > "${ai_dir}/1_openai"
            else
                printf 'WARN|  %-16s : ⚠️ 探测超时 (HTTP %s)\n' "ChatGPT/OpenAI" "${code:-000}" > "${ai_dir}/1_openai"
            fi
        ) &
        ai_pids+=("$!")

        # 2. Claude (Anthropic)
        (
            local tr loc="" cl_meta code rurl
            tr=$(curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" "${WARP_AI_CLAUDE_TRACE_URL:-https://claude.ai/cdn-cgi/trace}" 2>/dev/null || true)
            loc=$(printf '%s\n' "$tr" | sed -n 's/^loc=//p' | head -n1 | tr -d ' \t\r\n')
            cl_meta=$(curl -sS -o /dev/null --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '%{http_code}|%{redirect_url}' "${WARP_AI_CLAUDE_URL:-https://claude.ai/login}" 2>/dev/null || true)
            code="${cl_meta%%|*}"
            code="${code//[[:space:]]/}"
            rurl="${cl_meta#*|}"
            if [[ "$loc" =~ ^(CN|HK|MO|RU|BY|IR|KP|CU|SY)$ ]] || [[ "$rurl" == *"unavailable"* ]]; then
                printf 'FLAG|  %-16s : ❌ 出口区域不支持 (%s)\n' "Claude AI" "${loc:-未知}" > "${ai_dir}/2_claude"
            elif [ "$code" = "429" ]; then
                printf 'FLAG|  %-16s : ⚠️ 当前出口 IP 触发风控限流 (HTTP 429 | 地区: %s)\n' "Claude AI" "${loc:-未知}" > "${ai_dir}/2_claude"
            elif [ "$code" = "200" ] || [ "$code" = "302" ] || [ "$code" = "307" ] || [ "$code" = "308" ]; then
                printf 'OK|  %-16s : ✅ 区域与入口正常 (出口地区: %s)\n' "Claude AI" "${loc:-未知}" > "${ai_dir}/2_claude"
            elif [ -n "$loc" ]; then
                printf 'OK|  %-16s : ✅ 区域支持 (出口地区: %s | 网页端正常)\n' "Claude AI" "$loc" > "${ai_dir}/2_claude"
            else
                printf 'WARN|  %-16s : ⚠️ 探测超时 (HTTP %s)\n' "Claude AI" "${code:-000}" > "${ai_dir}/2_claude"
            fi
        ) &
        ai_pids+=("$!")

        # 3. Google Gemini
        (
            local gm_out code eff
            gm_out=$(curl -sSL --max-redirs 3 --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '\n__META__:%{http_code}|%{url_effective}' "https://gemini.google.com/?hl=en" 2>/dev/null || true)
            local meta
            meta=$(printf '%s\n' "$gm_out" | sed -n 's/^__META__://p' | tail -n1)
            code="${meta%%|*}"
            eff="${meta#*|}"
            if [[ "$eff" == *"/sorry/"* ]] || [ "$code" = "429" ]; then
                printf 'FLAG|  %-16s : ⚠️ 触发 Google 风控验证 (HTTP %s，建议刷新 WARP IP)\n' "Google Gemini" "${code:-429}" > "${ai_dir}/3_gemini"
            elif [[ "$eff" == *"faq"* ]] || printf '%s' "$gm_out" | grep -qi "isn't currently supported"; then
                printf 'FLAG|  %-16s : ❌ 当前出口地区暂不支持\n' "Google Gemini" > "${ai_dir}/3_gemini"
            elif [ "$code" = "200" ]; then
                printf 'OK|  %-16s : ✅ 正常解锁可用 (HTTP 200)\n' "Google Gemini" > "${ai_dir}/3_gemini"
            else
                printf 'WARN|  %-16s : ⚠️ 响应异常或超时 (HTTP %s)\n' "Google Gemini" "${code:-000}" > "${ai_dir}/3_gemini"
            fi
        ) &
        ai_pids+=("$!")

        # 4. Netflix
        (
            local nf1 nf2 c1 r1 c2 r2 reg=""
            nf1=$(curl -sS -o /dev/null --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '%{http_code}|%{redirect_url}' "https://www.netflix.com/title/70143836" 2>/dev/null || true)
            c1="${nf1%%|*}"; r1="${nf1#*|}"
            reg=$(printf '%s' "$r1" | sed -nE 's#https?://[^/]+/([a-z]{2})(-[a-z]+)?/title/.*#\1#p' | tr '[:lower:]' '[:upper:]')
            if [ "$c1" = "200" ] || { [[ "$c1" =~ ^30[1278]$ ]] && [[ "$r1" == *"/title/"* ]]; }; then
                printf 'OK|  %-16s : ✅ 全解锁 (非自制剧 + 自制剧%s)\n' "Netflix" "${reg:+ | 区域: $reg}" > "${ai_dir}/4_netflix"
            elif [ "$c1" = "403" ]; then
                printf 'FLAG|  %-16s : ❌ 出口被识别为代理或阻断 (HTTP 403)\n' "Netflix" > "${ai_dir}/4_netflix"
            else
                nf2=$(curl -sS -o /dev/null --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '%{http_code}|%{redirect_url}' "https://www.netflix.com/title/80018499" 2>/dev/null || true)
                c2="${nf2%%|*}"; r2="${nf2#*|}"
                [ -z "$reg" ] && reg=$(printf '%s' "$r2" | sed -nE 's#https?://[^/]+/([a-z]{2})(-[a-z]+)?/title/.*#\1#p' | tr '[:lower:]' '[:upper:]')
                if [ "$c2" = "200" ] || [[ "$c2" =~ ^30[1278]$ ]]; then
                    printf 'OK|  %-16s : 🟡 仅解锁自制剧 (Originals Only%s)\n' "Netflix" "${reg:+ | 区域: $reg}" > "${ai_dir}/4_netflix"
                else
                    printf 'WARN|  %-16s : ⚠️ 未解锁或连接超时 (HTTP %s/%s)\n' "Netflix" "${c1:-000}" "${c2:-000}" > "${ai_dir}/4_netflix"
                fi
            fi
        ) &
        ai_pids+=("$!")

        # 5. YouTube Region
        (
            local yt_out reg=""
            yt_out=$(curl -fsSL --max-redirs 2 --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" "https://www.youtube.com/premium" 2>/dev/null || true)
            reg=$(printf '%s' "$yt_out" | grep -oE '"countryCode":"[A-Z]{2}"' | head -n1 | cut -d'"' -f4 || true)
            [ -z "$reg" ] && reg=$(printf '%s' "$yt_out" | grep -oE '"GL":"[A-Z]{2}"' | head -n1 | cut -d'"' -f4 || true)
            if [ -n "$reg" ]; then
                if printf '%s' "$yt_out" | grep -qi 'YouTube Premium is not available in your country'; then
                    printf 'OK|  %-16s : 🟡 正常访问 (定位区域: %s | 该区无 Premium)\n' "YouTube" "$reg" > "${ai_dir}/5_youtube"
                else
                    printf 'OK|  %-16s : ✅ 正常可用 (定位区域: %s | 支持 Premium)\n' "YouTube" "$reg" > "${ai_dir}/5_youtube"
                fi
            elif [ -n "$yt_out" ]; then
                printf 'OK|  %-16s : ✅ 正常可达\n' "YouTube" > "${ai_dir}/5_youtube"
            else
                printf 'WARN|  %-16s : ⚠️ 探测超时\n' "YouTube" > "${ai_dir}/5_youtube"
            fi
        ) &
        ai_pids+=("$!")

        for _ap in "${ai_pids[@]}"; do
            wait "$_ap" 2>/dev/null || true
        done

        local any_flagged=0 f tag="" msg=""
        for f in "${ai_dir}"/*; do
            [ -f "$f" ] || continue
            IFS='|' read -r tag msg < "$f" || true
            [ "$tag" = "FLAG" ] && any_flagged=1
            echo "$msg"
        done
        rm -rf "$ai_dir"

        if [ "$any_flagged" -eq 1 ]; then
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            echo -e "${YELLOW}💡 换 IP 提示: 检测到部分 AI/流媒体服务对当前 WARP 出口有限制，可执行 '${GREEN}xm warp register${YELLOW}' 一键更换全新 WARP 设备与出口 IP（或 '${GREEN}xm warp license <KEY>${YELLOW}' 绑定 WARP+）！${PLAIN}"
        fi
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    if [ "$v4_ok" -eq 1 ] && [ "$v6_ok" -eq 1 ]; then
        return 0
    fi
    return 1
}

warp_test_egress() {
    if _warp_args_want_help "$@"; then warp_print_help; return 0; fi
    local check_ai=0 custom_port=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ai|--unlock|--matrix|-a) check_ai=1; shift ;;
            *)
                if [[ "$1" =~ ^[0-9]+$ ]]; then
                    custom_port="$1"
                    shift
                else
                    echo -e "${RED}❌ 未知参数: $1（用法: xm warp test [--ai] [端口]）${PLAIN}"
                    return 1
                fi
                ;;
        esac
    done

    local eng
    eng=$(warp_detect_engine_mode)
    if [ "$eng" = "wg" ] && [ -z "$custom_port" ]; then
        if ! warp_load_cache_json >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前配置未包含有效内置 WireGuard WARP 凭据，请先执行 'xm warp register'！${PLAIN}"
            return 1
        fi
        if [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; then
            echo -e "${RED}❌ 未找到可执行 Xray 内核 ($XRAY_BIN)！${PLAIN}"
            return 1
        fi

        local ep_cur="${_WARP_ENDPOINT:-未知}"
        if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
            ep_cur=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "'"$ep_cur"'"' "$CONFIG" 2>/dev/null)
        fi
        (
            set +e
            local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid="" p_test="" _cleaned=0
            _wg_test_cleanup() {
                [ "$_cleaned" -eq 1 ] && return 0
                _cleaned=1
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
            }
            trap '_wg_test_cleanup; exit 130' INT TERM
            trap '_wg_test_cleanup' EXIT

            tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-wg-test.XXXXXX" 2>/dev/null || mktemp -d)
            tmp_cfg="${tmp_dir}/wg_test.json"
            tmp_log="${tmp_dir}/wg_test.log"
            p_test=$(_warp_pick_free_local_ports 1)
            [ -z "$p_test" ] && p_test="43499"

            local res_field="" wg_ds
            wg_ds=$(warp_wg_domain_strategy)
            if [[ "${_WARP_RESERVED:-}" =~ ^\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]$ ]]; then
                res_field="\"reserved\":${_WARP_RESERVED},"
            fi
            cat > "$tmp_cfg" << EOF
{"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","listen":"127.0.0.1","port":${p_test},"protocol":"socks","settings":{"udp":true}}],"outbounds":[{"tag":"wg-test-out","protocol":"wireguard","settings":{"noKernelTun":true,"secretKey":"$(_warp_json_escape "$_WARP_PRIV_KEY")","address":["$(_warp_json_escape "${_WARP_V4:-172.16.0.2}/32")","$(_warp_json_escape "${_WARP_V6}/128")"],${res_field}"peers":[{"publicKey":"$(_warp_json_escape "$_WARP_PUB_KEY")","endpoint":"$(_warp_json_escape "$ep_cur")","keepAlive":25}],"mtu":1280},"streamSettings":{"sockopt":{"domainStrategy":"${wg_ds}"}}}],"routing":{"domainStrategy":"AsIs","rules":[{"type":"field","inboundTag":["socks-in"],"outboundTag":"wg-test-out"}]}}
EOF
            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                echo -e "${RED}❌ WireGuard 沙箱配置校验失败！${PLAIN}"
                exit 1
            fi
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            local can_chk=0 _i
            if [ -r /proc/net/tcp ] || command -v ss >/dev/null 2>&1 || { [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; }; then
                can_chk=1
            fi
            if [ "$can_chk" -eq 1 ]; then
                for _i in $(seq 1 20); do
                    kill -0 "$tmp_pid" 2>/dev/null || break
                    _warp_is_local_port_listening "$p_test" && break
                    sleep 0.15
                done
            else
                sleep 0.15
            fi

            _warp_run_socks_probe_suite "$p_test" "$check_ai" "内置用户态 WireGuard (Endpoint: ${ep_cur})"
            exit $?
        )
        return $?
    fi

    local cli port
    cli=$(command -v warp-cli || true)
    if [ -z "$custom_port" ] && [ "$eng" = "none" ] && [ -z "$cli" ]; then
        echo -e "${RED}❌ 当前尚未启用 WARP 出站（可执行 'xm warp mode wg' 免守护进程一键开启内置 WireGuard）！${PLAIN}"
        return 1
    fi
    port=$(warp_detect_socks_port "$custom_port" "$cli")
    _warp_run_socks_probe_suite "$port" "$check_ai" "本地 SOCKS5 代理 (127.0.0.1:${port})"
    return $?
}

warp_wg_test() {
    warp_test_egress "$@"
}

_warp_heal_active_wg_endpoint() {
    local ep="${_WARP_ENDPOINT:-}"
    if [ -f "$CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            local cfg_ep
            cfg_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null || true)
            [ -n "$cfg_ep" ] && ep="$cfg_ep"
        fi
    fi
    [ -n "$ep" ] || ep="162.159.192.1:2408"
    printf '%s' "$ep"
}

_warp_probe_socks_channel() {
    local proxy="$1" probe_kind="${2:-egress}" p_ep="${3:-}" p_devid="${4:-}" p_priv="${5:-}"
    local ua="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    if [ "$probe_kind" = "egress" ]; then
        local tr4 tr6
        tr4=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -fsS --connect-timeout 4 --max-time 6 -x "$proxy" "${WARP_TEST_V4_URL:-https://1.1.1.1/cdn-cgi/trace}" 2>/dev/null || true)
        printf '%s\n' "$tr4" | grep -qE '^warp=(on|plus)$' && return 0
        tr6=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -fsS --connect-timeout 4 --max-time 6 -x "$proxy" "${WARP_TEST_V6_URL:-https://[2606:4700:4700::1111]/cdn-cgi/trace}" 2>/dev/null || true)
        printf '%s\n' "$tr6" | grep -qE '^warp=(on|plus)$' && return 0
        return 1
    fi

    # AI 风控与区域限制精准探测（对齐 warp_test_egress --ai，避免 Cloudflare Turnstile / Bot Challenge 403 误判换 IP）
    local oa_tr oa_loc="" oa_out oa_code="" oa_body=""
    oa_tr=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" "${WARP_AI_CHATGPT_TRACE_URL:-https://chatgpt.com/cdn-cgi/trace}" 2>/dev/null || true)
    oa_loc=$(printf '%s\n' "$oa_tr" | sed -n 's/^loc=//p' | head -n1 | tr -d ' \t\r\n')
    if [[ "$oa_loc" =~ ^(CN|HK|MO|RU|BY|IR|KP|CU|SY)$ ]]; then
        return 1
    fi
    oa_out=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -sS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '\n__CODE__:%{http_code}' "${WARP_AI_OPENAI_URL:-https://ios.chat.openai.com/public-api/mobile/server_status/v1}" 2>/dev/null || true)
    oa_code=$(printf '%s\n' "$oa_out" | sed -n 's/^__CODE__://p' | tail -n1 | tr -d ' \t\r\n')
    oa_body=$(printf '%s\n' "$oa_out" | grep -v '^__CODE__:' || true)
    if printf '%s' "$oa_body" | grep -qiE 'unsupported_country|vpn_not_allowed|request is not allowed'; then
        return 1
    fi
    if [ "$oa_code" = "429" ]; then
        return 1
    fi
    if [ -z "$oa_loc" ] && { [ -z "$oa_code" ] || [ "$oa_code" = "000" ]; }; then
        return 1
    fi

    local cl_tr cl_loc="" cl_meta="" cl_code="" cl_rurl=""
    cl_tr=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -fsS --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" "${WARP_AI_CLAUDE_TRACE_URL:-https://claude.ai/cdn-cgi/trace}" 2>/dev/null || true)
    cl_loc=$(printf '%s\n' "$cl_tr" | sed -n 's/^loc=//p' | head -n1 | tr -d ' \t\r\n')
    if [[ "$cl_loc" =~ ^(CN|HK|MO|RU|BY|IR|KP|CU|SY)$ ]]; then
        return 1
    fi
    cl_meta=$(XM_WARP_PROBE_ENDPOINT="$p_ep" XM_WARP_PROBE_DEVID="$p_devid" XM_WARP_PROBE_PRIVKEY="$p_priv" curl -sS -o /dev/null --connect-timeout 5 --max-time 8 -x "$proxy" -A "$ua" -w '%{http_code}|%{redirect_url}' "${WARP_AI_CLAUDE_URL:-https://claude.ai/login}" 2>/dev/null || true)
    cl_code="${cl_meta%%|*}"
    cl_code="${cl_code//[[:space:]]/}"
    cl_rurl="${cl_meta#*|}"
    if [ "$cl_code" = "429" ] || [[ "$cl_rurl" == *"unavailable"* ]]; then
        return 1
    fi
    if [ -z "$cl_loc" ] && { [ -z "$cl_code" ] || [ "$cl_code" = "000" ]; }; then
        return 1
    fi

    return 0
}

# 在独立沙箱 (wg) 或本地 SOCKS5 (client) 中快速探测当前 WARP 出口连通性及可选 AI (OpenAI/Claude) 风控状态。
# mode="egress" -> 连通返回 0，断流返回 1
# mode="ai"     -> OpenAI & Claude 均未触发区域限制/429/真实 IP 风控返回 0（忽略 Cloudflare Turnstile 403 质询），受限返回 1
_warp_heal_run_probe() {
    local eng="$1" probe_kind="${2:-egress}"

    if [ "$eng" = "wg" ]; then
        warp_load_cache_json >/dev/null 2>&1 || return 1
        [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1 || return 1
        local ep_cur
        ep_cur=$(_warp_heal_active_wg_endpoint)
        (
            set +e
            local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid="" p_test="" _cleaned=0
            _wh_cleanup() {
                [ "$_cleaned" -eq 1 ] && return 0
                _cleaned=1
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
            }
            trap '_wh_cleanup; exit 130' INT TERM
            trap '_wh_cleanup' EXIT

            tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-wg-heal.XXXXXX" 2>/dev/null || mktemp -d)
            tmp_cfg="${tmp_dir}/wg_heal.json"
            tmp_log="${tmp_dir}/wg_heal.log"
            p_test=$(_warp_pick_free_local_ports 1)
            [ -n "$p_test" ] || p_test="43498"

            local res_field="" wg_ds
            wg_ds=$(warp_wg_domain_strategy)
            if [[ "${_WARP_RESERVED:-}" =~ ^\[[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*\]$ ]]; then
                res_field="\"reserved\":${_WARP_RESERVED},"
            fi
            cat > "$tmp_cfg" << EOF
{"log":{"loglevel":"error"},"inbounds":[{"tag":"socks-in","listen":"127.0.0.1","port":${p_test},"protocol":"socks","settings":{"udp":true}}],"outbounds":[{"tag":"wg-heal-out","protocol":"wireguard","settings":{"noKernelTun":true,"secretKey":"$(_warp_json_escape "$_WARP_PRIV_KEY")","address":["$(_warp_json_escape "${_WARP_V4:-172.16.0.2}/32")","$(_warp_json_escape "${_WARP_V6}/128")"],${res_field}"peers":[{"publicKey":"$(_warp_json_escape "$_WARP_PUB_KEY")","endpoint":"$(_warp_json_escape "$ep_cur")","keepAlive":25}],"mtu":1280},"streamSettings":{"sockopt":{"domainStrategy":"${wg_ds}"}}}],"routing":{"domainStrategy":"AsIs","rules":[{"type":"field","inboundTag":["socks-in"],"outboundTag":"wg-heal-out"}]}}
EOF
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1 || exit 1
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            if [ -r /proc/net/tcp ] || command -v ss >/dev/null 2>&1; then
                local _i
                for _i in $(seq 1 15); do
                    kill -0 "$tmp_pid" 2>/dev/null || break
                    _warp_is_local_port_listening "$p_test" && break
                    sleep 0.1
                done
            else
                sleep 0.1
            fi

            _warp_probe_socks_channel "socks5h://127.0.0.1:${p_test}" "$probe_kind" "$ep_cur" "${_WARP_DEVICE_ID:-}" "${_WARP_PRIV_KEY:-}"
            exit $?
        )
        return $?
    fi

    local cli port
    cli=$(command -v warp-cli || true)
    port=$(warp_detect_socks_port "" "$cli")
    _warp_probe_socks_channel "socks5h://127.0.0.1:${port}" "$probe_kind" "socks:${port}" "" ""
    return $?
}

_warp_heal_rotate_credentials() {
    local eng="$1" quiet="${2:-0}"
    if [ "$eng" = "wg" ]; then
        local saved_ep="" saved_lic=""
        if warp_load_cache_json >/dev/null 2>&1; then
            saved_ep=$(_warp_heal_active_wg_endpoint)
            saved_lic="${_WARP_LICENSE_KEY:-}"
        fi
        if [ "$quiet" -eq 1 ]; then
            _warp_wg_api_register_only "$saved_ep" >/dev/null 2>&1 || return 1
        else
            _warp_wg_api_register_only "$saved_ep" || return 1
        fi
        if [ -n "$saved_lic" ]; then
            if ! warp_set_license "$saved_lic" --mode wg --no-reload >/dev/null 2>&1; then
                _WARP_LICENSE_KEY="$saved_lic"
                warp_save_cache_json
            fi
            warp_load_cache_json >/dev/null 2>&1 || true
            if [ -z "${_WARP_LICENSE_KEY:-}" ]; then
                _WARP_LICENSE_KEY="$saved_lic"
                warp_save_cache_json
            fi
        fi
        if [ -f "$CONFIG" ]; then
            if [ "$quiet" -eq 1 ]; then
                _warp_rewrite_config_engine "wg" "40000" 0 >/dev/null 2>&1 || return 1
            else
                _warp_rewrite_config_engine "wg" "40000" 0 || return 1
            fi
        fi
        return 0
    fi

    local cli port saved_lic=""
    cli=$(command -v warp-cli || true)
    [ -n "$cli" ] || return 1
    port=$(warp_detect_socks_port "" "$cli")
    saved_lic=$(_warp_load_client_license)
    if ! "$cli" --accept-tos status >/dev/null 2>&1; then
        is_systemd && systemctl restart warp-svc >/dev/null 2>&1 || true
        _warp_wait_cli_ready "$cli" 12 || return 1
    fi
    "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
    _warp_cli_reg_delete "$cli" >/dev/null 2>&1 || true
    if ! _warp_cli_reg_new "$cli" >/dev/null 2>&1; then
        if is_systemd; then
            systemctl restart warp-svc >/dev/null 2>&1 || true
            _warp_wait_cli_ready "$cli" 12 || return 1
            _warp_cli_reg_delete "$cli" >/dev/null 2>&1 || true
        fi
        _warp_cli_reg_new "$cli" >/dev/null 2>&1 || return 1
    fi
    if [ -n "$saved_lic" ]; then
        "$cli" --accept-tos registration license "$saved_lic" >/dev/null 2>&1 || \
            "$cli" --accept-tos set-license "$saved_lic" >/dev/null 2>&1 || true
        _warp_save_client_license "$saved_lic" || true
    fi
    _warp_cli_apply_proxy_settings "$cli" "$port"
    "$cli" --accept-tos connect >/dev/null 2>&1 || return 1
    _warp_wait_cli_connected "$cli" 12 || true
    return 0
}

warp_self_heal() {
    if _warp_args_want_help "$@"; then
        warp_heal_print_help
        return 0
    fi

    local check_ai=0 quiet=0 force_cd=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ai|-a) check_ai=1; shift ;;
            --quiet|-q|--silent) quiet=1; shift ;;
            --force|-f) force_cd=1; shift ;;
            *)
                echo -e "${RED}❌ 未知选项: $1（运行 'xm warp heal --help' 查看用法）${PLAIN}" >&2
                return 1
                ;;
        esac
    done

    local eng etc_dir lock_file cd_file cd_sec
    eng=$(warp_detect_engine_mode)
    if [ "$eng" = "none" ]; then
        [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ 当前尚未启用 WARP 出站引擎（请先执行 'xm warp mode wg'），已跳过自愈。${PLAIN}"
        return 1
    fi

    etc_dir=$(_warp_etc_dir)
    lock_file="${WARP_HEAL_LOCK_FILE:-${etc_dir}/.warp_heal.lock}"
    cd_file="${WARP_HEAL_COOLDOWN_FILE:-${etc_dir}/.warp_heal_reg.ts}"
    cd_sec="${WARP_HEAL_COOLDOWN_SEC:-600}"
    [[ "$cd_sec" =~ ^[0-9]+$ ]] || cd_sec=600

    mkdir -p "$(dirname "$lock_file")" 2>/dev/null || true
    if [ -f "$lock_file" ]; then
        local lock_pid=""
        IFS= read -r lock_pid < "$lock_file" 2>/dev/null || true
        lock_pid="${lock_pid//[[:space:]]/}"
        if [[ "$lock_pid" =~ ^[0-9]+$ ]] && [ "$lock_pid" != "$$" ] && kill -0 "$lock_pid" 2>/dev/null; then
            [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⏳ 另一个 WARP 自愈进程正在运行 (PID: ${lock_pid}, 锁: ${lock_file})，已安全跳过并发执行。${PLAIN}"
            return 2
        fi
        rm -f "$lock_file" 2>/dev/null || true
    fi
    ( umask 077 && printf '%s\n' "$$" > "$lock_file" ) 2>/dev/null || true

    _wh_unlock() {
        if [ -f "$lock_file" ]; then
            local _lp=""
            IFS= read -r _lp < "$lock_file" 2>/dev/null || true
            _lp="${_lp//[[:space:]]/}"
            [ "$_lp" = "$$" ] && rm -f "$lock_file" 2>/dev/null || true
        fi
    }

    _wh_can_rereg() {
        [ "$quiet" -eq 1 ] && [ "$force_cd" -eq 0 ] || return 0
        [ -f "$cd_file" ] || return 0
        local last_ts="" now_ts=0
        IFS= read -r last_ts < "$cd_file" 2>/dev/null || true
        last_ts="${last_ts//[[:space:]]/}"
        now_ts=$(date +%s 2>/dev/null || echo 0)
        if [[ "$last_ts" =~ ^[0-9]+$ ]] && [ "$now_ts" -gt 0 ] && [ $(( now_ts - last_ts )) -lt "$cd_sec" ]; then
            return 1
        fi
        return 0
    }

    _wh_mark_rereg() {
        local now_ts
        now_ts=$(date +%s 2>/dev/null || echo 0)
        ( umask 077 && printf '%s\n' "$now_ts" > "$cd_file" ) 2>/dev/null || true
    }

    [ "$quiet" -eq 0 ] && echo -e "${CYAN}>>> [WARP 自愈 1/2] 正在探测当前 WARP (${eng}) 出口连通性...${PLAIN}"
    local egress_ok=0
    if _warp_heal_run_probe "$eng" "egress"; then
        egress_ok=1
        [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ WARP 隧道基础连通性正常。${PLAIN}"
    else
        [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ 检测到当前 WARP 出口断流，正在启动故障自愈恢复...${PLAIN}"
        if [ "$eng" = "wg" ]; then
            [ "$quiet" -eq 0 ] && echo -e "${CYAN}>>> 正在并发扫描官方 Anycast 端口 (2408/500/1701/4500) 自动切换最优可用接入点...${PLAIN}"
            if [ "$quiet" -eq 1 ]; then
                warp_wg_scan_endpoints --apply --yes >/dev/null 2>&1 || true
            else
                warp_wg_scan_endpoints --apply --yes || true
            fi
            if _warp_heal_run_probe "wg" "egress"; then
                egress_ok=1
                [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ Endpoint 自动切换自愈成功 (当前接入点: $(_warp_heal_active_wg_endpoint))！${PLAIN}"
            elif _wh_can_rereg; then
                [ "$quiet" -eq 0 ] && echo -e "${CYAN}>>> Endpoint 切换仍未恢复，正在重新注册全新 WARP 凭据 (自动保留已存 WARP+ 许可证)...${PLAIN}"
                if _warp_heal_rotate_credentials "wg" "$quiet"; then
                    _wh_mark_rereg
                    if _warp_heal_run_probe "wg" "egress"; then
                        egress_ok=1
                    else
                        warp_wg_scan_endpoints --apply --yes >/dev/null 2>&1 || true
                        _warp_heal_run_probe "wg" "egress" && egress_ok=1
                    fi
                fi
            fi
        else
            local cli port
            cli=$(command -v warp-cli || true)
            port=$(warp_detect_socks_port "" "$cli")
            is_systemd && systemctl restart warp-svc >/dev/null 2>&1 || true
            if [ -n "$cli" ]; then
                _warp_wait_cli_ready "$cli" 12 || true
            fi
            _warp_ensure_autoconnect_unit "$cli" 1 >/dev/null 2>&1 || true
            if [ -n "$cli" ]; then
                _warp_cli_apply_proxy_settings "$cli" "$port"
                "$cli" --accept-tos connect >/dev/null 2>&1 || true
                _warp_wait_cli_connected "$cli" 12 || true
            fi
            if _warp_heal_run_probe "client" "egress"; then
                egress_ok=1
                [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ warp-svc 重连自愈成功！${PLAIN}"
            elif _wh_can_rereg && _warp_heal_rotate_credentials "client" "$quiet"; then
                _wh_mark_rereg
                _warp_heal_run_probe "client" "egress" && egress_ok=1
            fi
        fi
    fi

    if [ "$egress_ok" -ne 1 ]; then
        [ "$quiet" -eq 0 ] && echo -e "${RED}❌ WARP 出口自愈未能恢复连通，请检查宿主机 UDP 出站网络限制。${PLAIN}"
        _wh_unlock
        unset -f _wh_unlock _wh_can_rereg _wh_mark_rereg 2>/dev/null || true
        return 1
    fi

    if [ "$check_ai" -eq 1 ]; then
        [ "$quiet" -eq 0 ] && echo -e "${CYAN}>>> [WARP 自愈 2/2] 正在验证 OpenAI/ChatGPT 与 Claude 出口抗封禁状态...${PLAIN}"
        if _warp_heal_run_probe "$eng" "ai"; then
            [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ OpenAI/ChatGPT 与 Claude 出口访问正常，无 403/429 风控！${PLAIN}"
        else
            [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ 检测到当前 WARP 出口触发 AI HTTP 403/429 风控限制，正在自动轮换全新设备与出口 IP (保留 WARP+ 许可证)...${PLAIN}"
            if ! _wh_can_rereg; then
                [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⏳ 处于重注册防抖冷却窗口内，暂缓轮换凭据。${PLAIN}"
                _wh_unlock
                unset -f _wh_unlock _wh_can_rereg _wh_mark_rereg 2>/dev/null || true
                return 1
            fi
            if ! _warp_heal_rotate_credentials "$eng" "$quiet"; then
                [ "$quiet" -eq 0 ] && echo -e "${RED}❌ 自动轮换 WARP 凭据失败！${PLAIN}"
                _wh_unlock
                unset -f _wh_unlock _wh_can_rereg _wh_mark_rereg 2>/dev/null || true
                return 1
            fi
            _wh_mark_rereg
            if _warp_heal_run_probe "$eng" "ai"; then
                [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ WARP 出口 IP 轮换成功，OpenAI/Claude 已恢复解锁（WARP+ 许可证已完整保留）！${PLAIN}"
            else
                [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ 已轮换全新 WARP 凭据，但目标 AI 端点仍受限，请稍后再试。${PLAIN}"
                _wh_unlock
                unset -f _wh_unlock _wh_can_rereg _wh_mark_rereg 2>/dev/null || true
                return 1
            fi
        fi
    fi

    _wh_unlock
    unset -f _wh_unlock _wh_can_rereg _wh_mark_rereg 2>/dev/null || true
    return 0
}

warp_manage_watchdog() {
    if _warp_args_want_help "$@"; then
        warp_watchdog_print_help
        return 0
    fi

    local action="" use_ai=0 interval="15" interval_set=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            on|enable|start) action="on"; shift ;;
            off|disable|stop) action="off"; shift ;;
            status|show) action="status"; shift ;;
            --ai|-a) use_ai=1; shift ;;
            --interval|-i)
                if [ "$#" -lt 2 ]; then
                    echo -e "${RED}❌ --interval 缺少分钟数参数 (5..120)！${PLAIN}" >&2
                    return 1
                fi
                interval="$2"; interval_set=1; shift 2
                ;;
            --interval=*)
                interval="${1#*=}"; interval_set=1; shift
                ;;
            *)
                echo -e "${RED}❌ 未知参数: $1（用法: xm warp watchdog [on|off|status] [--ai] [--interval <5..120>]）${PLAIN}" >&2
                return 1
                ;;
        esac
    done
    [ -n "$action" ] || action="status"

    if [[ ! "$interval" =~ ^[0-9]+$ ]] || [ "$interval" -lt 5 ] || [ "$interval" -gt 120 ]; then
        echo -e "${RED}❌ --interval 必须是 5 到 120 之间的整数分钟（当前输入: ${interval}）！${PLAIN}" >&2
        return 1
    fi

    local unit_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    local svc_path="${unit_dir%/}/xray-warp-watchdog.service"
    local tmr_path="${unit_dir%/}/xray-warp-watchdog.timer"
    local cron_tag="# xray-xhttp-warp-watchdog"
    local xm_bin="${XM_CTL_BIN:-/usr/local/bin/xm}"

    case "$action" in
        on)
            local ai_flag=""
            [ "$use_ai" -eq 1 ] && ai_flag=" --ai"
            if is_systemd; then
                mkdir -p "$unit_dir" 2>/dev/null || return 1
                cat > "$svc_path" << EOF
[Unit]
Description=Xray WARP Egress Self-Healing Watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=${xm_bin} warp heal --quiet${ai_flag}
EOF
                cat > "$tmr_path" << EOF
[Unit]
Description=Periodic Timer for Xray WARP Egress Self-Healing Watchdog (${interval}min)

[Timer]
OnBootSec=3min
OnUnitActiveSec=${interval}min
RandomizedDelaySec=30
Persistent=true
Unit=xray-warp-watchdog.service

[Install]
WantedBy=timers.target
EOF
                chmod 644 "$svc_path" "$tmr_path" 2>/dev/null || true
                if command -v crontab >/dev/null 2>&1; then
                    local _ex_c _fl_c
                    _ex_c=$(crontab -l 2>/dev/null || true)
                    if printf '%s\n' "$_ex_c" | grep -qF "$cron_tag"; then
                        _fl_c=$(printf '%s\n' "$_ex_c" | grep -vF "$cron_tag" || true)
                        if [ -n "$_fl_c" ]; then
                            printf '%s\n' "$_fl_c" | crontab - 2>/dev/null || true
                        else
                            crontab -r 2>/dev/null || true
                        fi
                    fi
                fi
                systemctl daemon-reload >/dev/null 2>&1 || true
                systemctl enable --now xray-warp-watchdog.timer >/dev/null 2>&1 || \
                    systemctl enable xray-warp-watchdog.timer >/dev/null 2>&1 || true
                echo -e "${GREEN}✅ 已开启 WARP 自动自愈看门狗 (Systemd Timer: 每 ${interval} 分钟巡检$( [ "$use_ai" -eq 1 ] && printf ' + AI 403/429 自动换 IP' || true ))！${PLAIN}"
                return 0
            fi

            if ! command -v crontab >/dev/null 2>&1; then
                echo -e "${RED}❌ 当前环境无 Systemd 且未安装 crontab，无法配置后台定时看门狗！${PLAIN}" >&2
                return 1
            fi
            local cron_sched
            if [ "$interval" -lt 60 ]; then
                cron_sched="*/${interval} * * * *"
            elif [ "$interval" -eq 60 ]; then
                cron_sched="0 * * * *"
            elif [ "$interval" -eq 120 ]; then
                cron_sched="0 */2 * * *"
            else
                cron_sched="0 * * * *"
            fi
            local cron_line="${cron_sched} PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ${xm_bin} warp heal --quiet${ai_flag} >/dev/null 2>&1 ${cron_tag} (interval=${interval}m)"
            local cur_cron=""
            cur_cron=$(crontab -l 2>/dev/null | grep -vF "$cron_tag" || true)
            if [ -n "$cur_cron" ]; then
                printf '%s\n%s\n' "$cur_cron" "$cron_line" | crontab -
            else
                printf '%s\n' "$cron_line" | crontab -
            fi
            if command -v rc-update >/dev/null 2>&1; then
                if [ -x /etc/init.d/crond ]; then
                    rc-update add crond default >/dev/null 2>&1 || true
                    command -v rc-service >/dev/null 2>&1 && rc-service crond start >/dev/null 2>&1 || true
                elif [ -x /etc/init.d/dcron ]; then
                    rc-update add dcron default >/dev/null 2>&1 || true
                    command -v rc-service >/dev/null 2>&1 && rc-service dcron start >/dev/null 2>&1 || true
                fi
            fi
            echo -e "${GREEN}✅ 已开启 WARP 自动自愈看门狗 (Cron: 每 ${interval} 分钟巡检$( [ "$use_ai" -eq 1 ] && printf ' + AI 403/429 自动换 IP' || true ))！${PLAIN}"
            return 0
            ;;
        off)
            if is_systemd || [ -f "$tmr_path" ] || [ -f "$svc_path" ]; then
                if command -v systemctl >/dev/null 2>&1 && is_systemd; then
                    systemctl stop xray-warp-watchdog.timer xray-warp-watchdog.service >/dev/null 2>&1 || true
                    systemctl disable xray-warp-watchdog.timer xray-warp-watchdog.service >/dev/null 2>&1 || true
                fi
                rm -f "$tmr_path" "$svc_path" 2>/dev/null || true
                command -v systemctl >/dev/null 2>&1 && is_systemd && systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            if command -v crontab >/dev/null 2>&1; then
                local existing filtered
                existing=$(crontab -l 2>/dev/null || true)
                if printf '%s\n' "$existing" | grep -qF "$cron_tag"; then
                    filtered=$(printf '%s\n' "$existing" | grep -vF "$cron_tag" || true)
                    if [ -n "$filtered" ]; then
                        printf '%s\n' "$filtered" | crontab - 2>/dev/null || true
                    else
                        crontab -r 2>/dev/null || true
                    fi
                fi
            fi
            echo -e "${YELLOW}⏹️ 已关闭并清理 WARP 自动自愈看门狗定时任务。${PLAIN}"
            return 0
            ;;
        status)
            local wd_active=0 wd_backend="未开启" wd_int="" wd_ai="关"
            local wd_last="" wd_next="" tmr_show=""
            if is_systemd && [ -f "$tmr_path" ]; then
                if systemctl is-active --quiet xray-warp-watchdog.timer 2>/dev/null || systemctl is-enabled --quiet xray-warp-watchdog.timer 2>/dev/null; then
                    wd_active=1
                    tmr_show=$(systemctl show xray-warp-watchdog.timer -p LastTriggerUSec -p NextElapseUSecRealtime 2>/dev/null || true)
                    wd_last=$(printf '%s\n' "$tmr_show" | sed -n 's/^LastTriggerUSec=//p' | head -n1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                    wd_next=$(printf '%s\n' "$tmr_show" | sed -n 's/^NextElapseUSecRealtime=//p' | head -n1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                fi
                wd_backend="Systemd Timer (xray-warp-watchdog.timer)"
                wd_int=$(sed -n 's/^OnUnitActiveSec=//p' "$tmr_path" 2>/dev/null | head -n1 | tr -d ' \t\r\n')
                grep -q -- '--ai' "$svc_path" 2>/dev/null && wd_ai="开 (--ai 403/429 自动换 IP)"
            elif [ -f "$tmr_path" ]; then
                wd_active=1
                wd_backend="Systemd Timer 文件已就绪"
                wd_int=$(sed -n 's/^OnUnitActiveSec=//p' "$tmr_path" 2>/dev/null | head -n1 | tr -d ' \t\r\n')
                grep -q -- '--ai' "$svc_path" 2>/dev/null && wd_ai="开 (--ai 403/429 自动换 IP)"
            elif command -v crontab >/dev/null 2>&1; then
                local c_entry=""
                c_entry=$(crontab -l 2>/dev/null | grep -F "$cron_tag" | head -n1 || true)
                if [ -n "$c_entry" ]; then
                    wd_active=1
                    wd_backend="Cron 定时任务"
                    wd_int=$(printf '%s' "$c_entry" | sed -nE 's/.*interval=([0-9]+m).*/\1/p')
                    [ -n "$wd_int" ] || wd_int=$(printf '%s' "$c_entry" | awk '{print $1}')
                    printf '%s' "$c_entry" | grep -q -- '--ai' && wd_ai="开 (--ai 403/429 自动换 IP)"
                fi
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}          WARP 无人值守自愈看门狗状态             ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            if [ "$wd_active" -eq 1 ]; then
                echo -e "  运行状态 : ${GREEN}已开启 (ACTIVE)${PLAIN}"
                echo -e "  调度引擎 : ${CYAN}${wd_backend}${PLAIN}"
                echo -e "  巡检周期 : ${CYAN}${wd_int:-15min}${PLAIN}"
                echo -e "  AI 防封  : ${CYAN}${wd_ai}${PLAIN}"
                if [ -n "$tmr_show" ]; then
                    if [ -n "$wd_last" ] && [ "$wd_last" != "n/a" ] && [ "$wd_last" != "0" ]; then
                        echo -e "  上次触发 : ${CYAN}${wd_last}${PLAIN}"
                    else
                        echo -e "  上次触发 : ${YELLOW}尚未触发 (等待首次巡检)${PLAIN}"
                    fi
                    if [ -n "$wd_next" ] && [ "$wd_next" != "n/a" ] && [ "$wd_next" != "0" ]; then
                        echo -e "  下次巡检 : ${CYAN}${wd_next}${PLAIN}"
                    fi
                fi
            else
                echo -e "  运行状态 : ${YELLOW}未开启 (DISABLED)${PLAIN}"
                echo -e "  开启命令 : ${GREEN}xm warp watchdog on [--ai] [--interval 15]${PLAIN}"
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            return 0
            ;;
    esac
}

_warp_is_watchdog_enabled() {
    local unit_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    local tmr_path="${unit_dir%/}/xray-warp-watchdog.timer"
    local cron_tag="# xray-xhttp-warp-watchdog"
    if is_systemd && [ -f "$tmr_path" ]; then
        if systemctl is-active --quiet xray-warp-watchdog.timer 2>/dev/null || \
           systemctl is-enabled --quiet xray-warp-watchdog.timer 2>/dev/null; then
            return 0
        fi
    elif [ -f "$tmr_path" ]; then
        return 0
    fi
    if command -v crontab >/dev/null 2>&1; then
        if crontab -l 2>/dev/null | grep -qF "$cron_tag"; then
            return 0
        fi
    fi
    return 1
}

_warp_watchdog_menu_badge() {
    if _warp_is_watchdog_enabled; then
        printf '%b' "${GREEN}[已开启]${PLAIN}"
    else
        printf '%b' "${YELLOW}[未开启]${PLAIN}"
    fi
}

_warp_interactive_heal_prompt() {
    local _ha=""
    read_tty -r -p "请选择自愈模式 [1=仅检测修复断流 (推荐), 2=同时检测 AI 区域/风控并换 IP, 回车取消]: " _ha || return 2
    _ha=$(printf '%s' "$_ha" | tr -d ' \t\r\n')
    case "$_ha" in
        1) warp_self_heal || true; return 0 ;;
        2) warp_self_heal --ai || true; return 0 ;;
        ""|0) return 2 ;;
        *) echo -e "${RED}❌ 无效选项: ${_ha}${PLAIN}"; return 0 ;;
    esac
}

_warp_interactive_watchdog_prompt() {
    warp_manage_watchdog status || true
    local _wa="" _wint=""
    read_tty -r -p "请输入看门狗操作 [1=开启(含AI自愈), 2=开启(仅连通性), 3=关闭, 回车取消]: " _wa || return 2
    _wa=$(printf '%s' "$_wa" | tr -d ' \t\r\n')
    case "$_wa" in
        ""|0)
            return 2
            ;;
        1|2)
            read_tty -r -p "请输入巡检间隔分钟数 [5-120，回车默认 15]: " _wint || return 2
            _wint=$(printf '%s' "$_wint" | tr -d ' \t\r\n')
            [ -n "$_wint" ] || _wint="15"
            if [[ ! "$_wint" =~ ^[0-9]+$ ]] || [ "$_wint" -lt 5 ] || [ "$_wint" -gt 120 ]; then
                echo -e "${RED}❌ 巡检间隔必须是 5 到 120 之间的整数分钟（当前输入: ${_wint}）！${PLAIN}"
                return 0
            fi
            if [ "$_wa" = "1" ]; then
                warp_manage_watchdog on --ai --interval "$_wint" || true
            else
                warp_manage_watchdog on --interval "$_wint" || true
            fi
            warp_manage_watchdog status || true
            return 0
            ;;
        3)
            warp_manage_watchdog off || true
            warp_manage_watchdog status || true
            return 0
            ;;
        *)
            echo -e "${RED}❌ 无效选项: ${_wa}${PLAIN}"
            return 0
            ;;
    esac
}

warp_interactive_menu() {
    local cli eng choice=""
    while true; do
        cli=$(command -v warp-cli || true)
        eng=$(warp_detect_engine_mode)
        echo ""
        if [ "$eng" = masque ]; then
            warp_manage_mode status
            echo "  1. 测试当前出口   2. 切换引擎或传输   0. 返回"
            read_tty -r -p "请选择 [0-2]: " choice || return 0
            case "$choice" in
                1) _mq_apply current || true ;;
                2) warp_manage_mode || true ;;
                0|"") return 0 ;;
            esac
        elif [ "$eng" = "wg" ]; then
            warp_show_wg_status
            echo -e "${CYAN}Cloudflare WARP 三引擎管理中心 [当前引擎: 内置 WireGuard]:${PLAIN}"
            echo -e "  ${GREEN}1.${PLAIN} 查看内置 WireGuard 详细状态 (status)"
            echo -e "  ${GREEN}2.${PLAIN} 实测 IPv4 & IPv6 双栈出口连通性 (test)"
            echo -e "  ${GREEN}3.${PLAIN} 实测 AI 与流媒体解锁矩阵 [ChatGPT/Claude/Gemini/Netflix/YT] (test --ai)"
            echo -e "  ${GREEN}4.${PLAIN} 自动优选最低延迟 Endpoint / 绕过 UDP 2408 封锁 (endpoint auto)"
            echo -e "  ${GREEN}5.${PLAIN} 手动选择或自定义 WARP Endpoint 端口 (endpoint)"
            echo -e "  ${GREEN}6.${PLAIN} 绑定 WARP+ 许可证密钥 (license)"
            echo -e "  ${GREEN}7.${PLAIN} 重新向 Cloudflare 注册刷新干净出口 IP (register)"
            echo -e "  ${GREEN}8.${PLAIN} 查看设备注册 ID 与凭据摘要 (info)"
            echo -e "  ${GREEN}9.${PLAIN} 无损切换 WARP 出站引擎 [wg / MASQUE / warp-cli] (mode)"
            echo -e "  ${GREEN}10.${PLAIN} 重载 Xray WireGuard 连接 (restart)"
            echo -e "  ${GREEN}11.${PLAIN} 一键自愈断流端口 / AI 403 风控自动换 IP (heal)"
            echo -e "  ${GREEN}12.${PLAIN} 配置后台无人值守定时自愈看门狗 (watchdog) $(_warp_watchdog_menu_badge)"
            echo -e "  ${YELLOW}0.${PLAIN} 返回主菜单"
            read_tty -r -p "请输入选项 [0-12]: " choice || return 0
            choice=$(printf '%s' "$choice" | tr -d ' \t\r\n')
            case "$choice" in
                1) warp_show_wg_status ;;
                2) warp_test_egress || true ;;
                3) warp_test_egress --ai || true ;;
                4) warp_wg_scan_endpoints --apply || true ;;
                5) warp_wg_set_endpoint || true ;;
                6) warp_set_license || true ;;
                7) warp_wg_register || true ;;
                8) warp_show_info_details || true ;;
                9) warp_manage_mode || true ;;
                10) manage_warp restart || true ;;
                11)
                    local _hrc=0
                    _warp_interactive_heal_prompt || _hrc=$?
                    [ "$_hrc" -eq 2 ] && continue
                    ;;
                12)
                    local _wrc=0
                    _warp_interactive_watchdog_prompt || _wrc=$?
                    [ "$_wrc" -eq 2 ] && continue
                    ;;
                0|"") return 0 ;;
                *) echo -e "${RED}输入无效，请输入 0-12！${PLAIN}" ;;
            esac
        elif [ "$eng" = "client" ] && [ -n "$cli" ]; then
            local cur_st cur_p
            cur_st=$("$cli" --accept-tos status 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' || echo '未知')
            cur_p=$(warp_detect_socks_port "" "$cli")
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}      Cloudflare WARP 三引擎管理中心 [warp-cli]   ${PLAIN}"
            echo -e "  当前引擎 : ${CYAN}[warp-cli] 本地 SOCKS5 (127.0.0.1:${cur_p})${PLAIN}"
            echo -e "  连接状态 : ${CYAN}${cur_st:-未知}${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "  ${GREEN}1.${PLAIN} 查看连接状态 (status)"
            echo -e "  ${GREEN}2.${PLAIN} 实测 IPv4 & IPv6 双栈出口连通性 (test)"
            echo -e "  ${GREEN}3.${PLAIN} 实测 AI 与流媒体解锁矩阵 [ChatGPT/Claude/Gemini/Netflix/YT] (test --ai)"
            echo -e "  ${GREEN}4.${PLAIN} 启动 / 断开 / 重启 WARP 连接 (start / stop / restart)"
            echo -e "  ${GREEN}5.${PLAIN} 绑定 WARP+ 许可证密钥 (license)"
            echo -e "  ${GREEN}6.${PLAIN} 重新注册刷新干净 WARP 出口 IP (register)"
            echo -e "  ${GREEN}7.${PLAIN} 修改 SOCKS5 监听端口并同步 Xray (port)"
            echo -e "  ${GREEN}8.${PLAIN} 切换 WARP 引擎 [WireGuard / MASQUE / warp-cli] (mode)"
            echo -e "  ${GREEN}9.${PLAIN} 开关开机自动连接服务 (autostart)"
            echo -e "  ${GREEN}10.${PLAIN} 查看设备注册信息与 warp-svc 日志 (info / logs)"
            echo -e "  ${GREEN}11.${PLAIN} 无 GUI 精简升级官方 cloudflare-warp (update)"
            echo -e "  ${GREEN}12.${PLAIN} 一键自愈断流连接 / AI 403 风控自动换 IP (heal)"
            echo -e "  ${GREEN}13.${PLAIN} 配置后台无人值守定时自愈看门狗 (watchdog) $(_warp_watchdog_menu_badge)"
            echo -e "  ${YELLOW}0.${PLAIN} 返回主菜单"
            read_tty -r -p "请输入选项 [0-13]: " choice || return 0
            choice=$(printf '%s' "$choice" | tr -d ' \t\r\n')
            case "$choice" in
                1) manage_warp status || true ;;
                2) warp_test_egress || true ;;
                3) warp_test_egress --ai || true ;;
                4)
                    local sc=""
                    read_tty -r -p "请选择操作 [1=连接 start, 2=断开 stop, 3=重启 restart, 0=取消，回车默认 3]: " sc || continue
                    sc=$(printf '%s' "$sc" | tr -d ' \t\r\n')
                    case "${sc:-3}" in
                        0) continue ;;
                        1) manage_warp start || true ;;
                        2) manage_warp stop || true ;;
                        3) manage_warp restart || true ;;
                        *) echo -e "${RED}❌ 无效选项: ${sc}${PLAIN}" ;;
                    esac
                    ;;
                5) warp_set_license || true ;;
                6) manage_warp register || true ;;
                7)
                    local np=""
                    read_tty -r -p "请输入新 SOCKS5 监听端口 [1-65535，0 或回车取消]: " np || continue
                    np=$(printf '%s' "$np" | tr -d ' \t\r\n')
                    [ -z "$np" ] || [ "$np" = "0" ] && continue
                    manage_warp port "$np" || true
                    ;;
                8) warp_manage_mode || true ;;
                9)
                    local as=""
                    read_tty -r -p "请选择开机自启操作 [1/on=开启, 2/off=关闭, 回车取消]: " as || continue
                    as=$(printf '%s' "$as" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
                    case "$as" in
                        ""|0) continue ;;
                        1|on) manage_warp autostart on || true ;;
                        2|off) manage_warp autostart off || true ;;
                        *) manage_warp autostart "$as" || true ;;
                    esac
                    ;;
                10)
                    manage_warp info || true
                    manage_warp logs 30 || true
                    ;;
                11) manage_warp update || true ;;
                12)
                    local _chrc=0
                    _warp_interactive_heal_prompt || _chrc=$?
                    [ "$_chrc" -eq 2 ] && continue
                    ;;
                13)
                    local _cwrc=0
                    _warp_interactive_watchdog_prompt || _cwrc=$?
                    [ "$_cwrc" -eq 2 ] && continue
                    ;;
                0|"") return 0 ;;
                *) echo -e "${RED}输入无效，请输入 0-13！${PLAIN}" ;;
            esac
        else
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}          Cloudflare WARP 三引擎管理中心          ${PLAIN}"
            if [ "$eng" = "client" ] && [ -z "$cli" ]; then
                echo -e "  当前状态 : ${YELLOW}配置为 client (socks-warp)，但未检测到 warp-cli（推荐选 1 一键切换内置 WireGuard）${PLAIN}"
            else
                echo -e "  当前状态 : ${YELLOW}尚未启用 WARP 出站引擎${PLAIN}"
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "  ${GREEN}1.${PLAIN} 一键注册并启用 Xray 内置用户态 WireGuard (mode wg) ${GREEN}[推荐·免守护进程·全系统通用]${PLAIN}"
            if command -v warp-cli >/dev/null 2>&1 || { command -v apt-get >/dev/null 2>&1 && is_systemd; }; then
                echo -e "  ${GREEN}2.${PLAIN} 启用官方 warp-cli 本地 SOCKS5 客户端模式 (mode client)"
            fi
            echo -e "  ${YELLOW}0.${PLAIN} 返回主菜单"
            read_tty -r -p "请选择 [0-2]: " choice || return 0
            choice=$(printf '%s' "$choice" | tr -d ' \t\r\n')
            case "$choice" in
                1) warp_manage_mode wg || true ;;
                2) warp_manage_mode client || true ;;
                0|"") return 0 ;;
                *) echo -e "${RED}输入无效！${PLAIN}" ;;
            esac
        fi
        echo ""
        read_tty -r -p "按回车键返回 WARP 菜单..." _wpause || return 0
    done
}

manage_warp_wg() {
    manage_warp "$@"
}

manage_warp() {
    case "${1:-}" in
        heal|self-heal|fix)
            if _warp_args_want_help "$@"; then
                warp_heal_print_help
                return 0
            fi
            ;;
        watchdog|wd|timer)
            if _warp_args_want_help "$@"; then
                warp_watchdog_print_help
                return 0
            fi
            ;;
    esac
    if _warp_args_want_help "$@"; then
        warp_print_help
        return 0
    fi
    if declare -F load_tunnel_meta >/dev/null 2>&1; then
        load_tunnel_meta
    fi

    local sub="${1:-}"
    if [ -z "$sub" ]; then
        if [ "${_CALLER_NAME:-xm}" = "warp" ]; then
            warp_print_help
            return 0
        fi
        warp_interactive_menu
        return $?
    fi
    shift

    local cli eng
    cli=$(command -v warp-cli || true)
    eng=$(warp_detect_engine_mode)

    if [ "$sub" = masque ]; then
        _mq_command "$@"
        return $?
    fi
    if [ "$eng" = masque ]; then
        case "$sub" in
            mode|engine|watchdog|wd|timer) ;;
            status|info|show) warp_manage_mode status; return $? ;;
            heal|self-heal|fix)
                _mq_heal "$@"
                return $? ;;
            test|check|unlock)
                if [ "$#" -gt 0 ]; then echo "MASQUE 仅支持 xm warp test"; return 1; fi
                _mq_apply current
                return $? ;;
            *) echo "该操作不适用于 MASQUE，请使用 xm warp mode 切换引擎"; return 1 ;;
        esac
    fi
    case "$sub" in
        mode|engine)
            warp_manage_mode "$@"
            return $?
            ;;
        license|lic|plus|key)
            warp_set_license "$@"
            return $?
            ;;
        endpoint|ep)
            warp_wg_set_endpoint "$@"
            return $?
            ;;
        test|check|unlock)
            warp_test_egress "$@"
            return $?
            ;;
        heal|self-heal|fix)
            warp_self_heal "$@"
            return $?
            ;;
        watchdog|wd|timer)
            warp_manage_watchdog "$@"
            return $?
            ;;
        status|show)
            if [ "$eng" = "wg" ]; then
                warp_show_wg_status
            elif [ -n "$cli" ]; then
                local _sp _slic _st_rc=0
                _sp=$(warp_detect_socks_port "" "$cli")
                _slic=$(_warp_load_client_license)
                echo -e "${BLUE}==================================================${PLAIN}"
                echo -e "${GREEN}          Cloudflare WARP 官方客户端状态          ${PLAIN}"
                echo -e "${BLUE}==================================================${PLAIN}"
                echo -e "  当前引擎 : ${CYAN}[warp-cli] 本地 SOCKS5 (127.0.0.1:${_sp})${PLAIN}"
                [ -n "$_slic" ] && echo -e "  已存许可 : ${GREEN}WARP+ ($(_warp_mask_secret "$_slic"))${PLAIN}"
                "$cli" --accept-tos status || _st_rc=$?
                echo -e "${BLUE}==================================================${PLAIN}"
                return "$_st_rc"
            elif [ -f "$WARP_CACHE_FILE" ]; then
                warp_show_wg_status
            else
                echo -e "${YELLOW}⚠️ 当前未启用 WARP 出站（可执行 'xm warp mode wg' 一键开启内置 WireGuard）！${PLAIN}"
                return 1
            fi
            ;;
        info)
            warp_show_info_details "$@"
            ;;
        register|reg|renew)
            if [ "$eng" = "wg" ] || [ -z "$cli" ]; then
                warp_wg_register "$@"
                return $?
            fi
            local cur_port saved_lic=""
            if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                systemctl start warp-svc 2>/dev/null || true
            fi
            _warp_wait_cli_ready "$cli" 12 || true
            cur_port=$(warp_detect_socks_port "" "$cli")
            saved_lic=$(_warp_load_client_license)
            if _warp_cli_has_registration "$cli"; then
                echo -e "${CYAN}>>> 检测到已有 WARP 注册信息，正在注销旧设备并重新注册...${PLAIN}"
                "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
                if ! _warp_cli_reg_delete "$cli"; then
                    echo -e "${RED}❌ 注销旧 WARP 注册信息失败！${PLAIN}"
                    return 1
                fi
            fi
            if ! _warp_cli_reg_new "$cli"; then
                echo -e "${RED}❌ 注册新 WARP 设备失败！${PLAIN}"
                return 1
            fi
            if [ -n "$saved_lic" ]; then
                "$cli" --accept-tos registration license "$saved_lic" >/dev/null 2>&1 || \
                    "$cli" --accept-tos set-license "$saved_lic" >/dev/null 2>&1 || true
            fi
            _warp_cli_apply_proxy_settings "$cli" "$cur_port"
            "$cli" --accept-tos connect >/dev/null 2>&1 || true
            _warp_wait_cli_connected "$cli" 12 || true
            echo -e "${GREEN}✅ WARP 已重新注册并恢复 SOCKS5 代理 (127.0.0.1:${cur_port})！${PLAIN}"
            "$cli" --accept-tos status || true
            ;;
        unregister)
            if [ "$eng" = "wg" ] || [ -z "$cli" ]; then
                local auto_y=0
                [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ] && auto_y=1
                if [ "$auto_y" -ne 1 ]; then
                    local cfm=""
                    read_tty -r -p "确认清除本地缓存的内置 WireGuard WARP 凭据 ($WARP_CACHE_FILE)？[y/N]: " cfm || return 0
                    [[ "$cfm" == "y" || "$cfm" == "Y" ]] || return 0
                fi
                rm -f "$WARP_CACHE_FILE"
                echo -e "${GREEN}✅ 已清除本地 WARP WireGuard 凭据缓存 ($WARP_CACHE_FILE)。${PLAIN}"
                return 0
            fi
            rm -f "$(_warp_client_license_file)" 2>/dev/null || true
            "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
            _warp_cli_reg_delete "$cli"
            ;;
        start|connect)
            if [ "$eng" = "wg" ]; then
                declare -F start_xray >/dev/null 2>&1 && start_xray || true
            elif [ -n "$cli" ]; then
                if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                    systemctl start warp-svc 2>/dev/null || true
                fi
                _warp_wait_cli_ready "$cli" 12 || true
                local _start_p
                _start_p=$(warp_detect_socks_port "" "$cli")
                _warp_cli_apply_proxy_settings "$cli" "$_start_p"
                "$cli" --accept-tos connect
                _warp_wait_cli_connected "$cli" 12 || true
            else
                echo -e "${RED}❌ 未检测到已启用的 WARP 引擎，请先执行 'xm warp mode wg'！${PLAIN}"
                return 1
            fi
            ;;
        stop|disconnect)
            if [ "$eng" = "wg" ]; then
                echo -e "${YELLOW}ℹ️ 当前为 Xray 内置用户态 WireGuard 模式，随 Xray 按需分流无需独立后台守护进程。${PLAIN}"
            elif [ -n "$cli" ]; then
                "$cli" --accept-tos disconnect
            fi
            ;;
        restart|reload)
            if [ "$eng" = "wg" ]; then
                restart_xray_only || return 1
                echo -e "${GREEN}✅ 已重载 Xray 内置 WireGuard 出站连接！${PLAIN}"
            elif [ -n "$cli" ]; then
                if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                    systemctl start warp-svc 2>/dev/null || true
                fi
                _warp_wait_cli_ready "$cli" 12 || true
                local _rst_p
                _rst_p=$(warp_detect_socks_port "" "$cli")
                "$cli" --accept-tos disconnect || true
                sleep "${WARP_CLI_POLL_INTERVAL:-1}"
                _warp_cli_apply_proxy_settings "$cli" "$_rst_p"
                "$cli" --accept-tos connect
                _warp_wait_cli_connected "$cli" 12 || true
            else
                echo -e "${RED}❌ 未检测到已启用的 WARP 引擎！${PLAIN}"
                return 1
            fi
            ;;
        port)
            if [ "$eng" = "wg" ]; then
                echo -e "${YELLOW}ℹ️ 当前处于内置 WireGuard (wg) 模式，无需本地 SOCKS5 端口；如需切换远端接入端口请用 'xm warp endpoint'。${PLAIN}"
                return 0
            fi
            [ -n "$cli" ] || { echo -e "${RED}❌ 未检测到 warp-cli！${PLAIN}"; return 1; }
            local target_port="${1:-}"
            if [ -z "$target_port" ] || [[ ! "$target_port" =~ ^[0-9]+$ ]] || [ "$target_port" -lt 1 ] || [ "$target_port" -gt 65535 ]; then
                echo "用法: xm warp port <1-65535> (例如: xm warp port 40000)"
                return 1
            fi
            local conflict=""
            if command -v ss >/dev/null 2>&1; then
                conflict=$(ss -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            elif [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
                conflict=$(netstat -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            fi
            if [ -n "$conflict" ] && ! printf '%s\n' "$conflict" | grep -qE '"warp-svc"|[0-9]+/warp-svc'; then
                echo -e "${RED}❌ TCP 端口 ${target_port} 已被其他进程占用: ${conflict}${PLAIN}"
                return 1
            fi
            if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                systemctl start warp-svc 2>/dev/null || true
            fi
            _warp_wait_cli_ready "$cli" 12 || true
            "$cli" --accept-tos mode proxy >/dev/null 2>&1 || "$cli" --accept-tos set-mode proxy >/dev/null 2>&1 || true
            if ! "$cli" --accept-tos proxy port "$target_port" 2>/dev/null && \
               ! "$cli" --accept-tos set-proxy-port "$target_port"; then
                echo -e "${RED}❌ 设置 WARP SOCKS5 端口为 ${target_port} 失败！${PLAIN}"
                return 1
            fi
            warp_sync_xray_socks_port "$target_port"
            ;;
        autostart)
            if [ "$eng" = "wg" ] && [ -z "$cli" ] && [ -z "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
                echo -e "${GREEN}ℹ️ 内置 WireGuard 模式随 Xray 服务自动启动，无需单独开启 warp-svc 自启。${PLAIN}"
                return 0
            fi
            if ! is_systemd && [ -z "${XM_WARP_AUTOCONNECT_UNIT:-}${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
                echo -e "${YELLOW}⚠️ 当前环境未运行 Systemd，无法管理 warp-proxy-autoconnect.service（建议执行 'xm warp mode wg' 使用内置免守护进程模式）。${PLAIN}"
                return 1
            fi
            case "${1:-}" in
                on)
                    command -v systemctl >/dev/null 2>&1 && systemctl enable --now warp-svc.service >/dev/null 2>&1 || true
                    if ! _warp_ensure_autoconnect_unit "${cli:-/usr/bin/warp-cli}" 0; then
                        echo -e "${RED}❌ 创建 warp-proxy-autoconnect.service 失败！${PLAIN}"
                        return 1
                    fi
                    systemctl enable --now warp-proxy-autoconnect.service
                    echo -e "${GREEN}✅ WARP 开机自启动已开启！${PLAIN}"
                    ;;
                off)
                    if [ -f "${XM_WARP_AUTOCONNECT_UNIT:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}/warp-proxy-autoconnect.service}" ]; then
                        systemctl disable warp-proxy-autoconnect.service
                    fi
                    echo -e "${YELLOW}⏸️ WARP 开机自动连接已关闭（当前活动连接保持不变；如需立即断开可执行 xm warp stop）！${PLAIN}"
                    ;;
                *)
                    echo "用法: xm warp autostart on|off"
                    return 1
                    ;;
            esac
            ;;
        logs|log)
            if [ "$eng" = "wg" ] && ! { is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; }; then
                echo -e "${CYAN}ℹ️ 当前使用 Xray 内置 WireGuard 模式（无 warp-svc 进程），请通过 'xm log xray' 查看 Xray 运行日志。${PLAIN}"
                return 0
            fi
            if command -v journalctl >/dev/null 2>&1 && is_systemd; then
                local log_arg="${1:-100}"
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
            echo -e "${RED}❌ 未知 WARP 子命令: ${sub}${PLAIN}" >&2
            warp_print_help
            return 1
            ;;
    esac
}
