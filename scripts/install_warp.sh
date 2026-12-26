#!/bin/bash
# ==============================================================================
# Cloudflare WARP 双引擎自适应安装脚本 (官方 warp-svc 客户端 + Xray 内置用户态 WireGuard)
#   - Debian/Ubuntu (Systemd, >=400MB 内存): 默认安装无 GUI 精简官方 warp-svc (127.0.0.1:40000 SOCKS5)
#   - CentOS/Rocky/Alma/Fedora/Alpine、容器/非 Systemd、低内存 (<400MB) 或官方源异常时:
#     自动平滑回退至 Xray 内置用户态 WireGuard (noKernelTun, 零守护进程立省 ~100MB 内存)
#   - 也支持通过 --wg / --mode wg 强制使用轻量内置用户态 WireGuard 模式
# ==============================================================================

set -e

print_install_warp_help() {
    cat << 'EOF'
用法: bash install_warp.sh [选项]

选项:
  --mode <auto|wg|client>   指定 WARP 部署引擎:
                              auto   : 自适应选择 (默认；非 APT/无 Systemd/<400MB 内存或官方包失败时自动回退 wg)
                              wg     : 强制使用 Xray 内置用户态 WireGuard (生成 /etc/xray/warp-tunnel.json，零守护进程)
                              client : 优先安装官方 cloudflare-warp 无 GUI 客户端 (失败时自动回退 wg)
  --wg                      等价于 --mode wg
  --client                  等价于 --mode client
  --license <KEY>           绑定 Cloudflare WARP+ 许可证密钥
  --endpoint <HOST:PORT>    指定内置 WireGuard WARP 对端 Endpoint (如 162.159.192.1:2408 或 [2606:4700:d0::a29f:c001]:2408)
  --port <1-65535>          指定 client 模式本地 SOCKS5 监听端口 (默认 40000)
  --force-new               强制重新向 Cloudflare 注册新 WireGuard 设备凭据
  -h, --help                显示此帮助说明并退出
EOF
}

for _arg in "$@"; do
    case "$_arg" in
        help|-h|--help)
            print_install_warp_help
            exit 0
            ;;
    esac
done

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [ -f "${SCRIPT_DIR}/common.sh" ]; then
    . "${SCRIPT_DIR}/common.sh"
elif [ -f "${SCRIPT_DIR}/scripts/common.sh" ]; then
    . "${SCRIPT_DIR}/scripts/common.sh"
elif [ -f "${XM_LIB_DIR:-/usr/local/lib/xm}/common.sh" ]; then
    . "${XM_LIB_DIR:-/usr/local/lib/xm}/common.sh"
else
    _COMMON_TMP=$(mktemp /tmp/xray-common.XXXXXX.sh)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/scripts/common.sh" -o "$_COMMON_TMP"; then
        rm -f "$_COMMON_TMP"
        echo "❌ 下载公共函数库 scripts/common.sh 失败！" >&2
        exit 1
    fi
    . "$_COMMON_TMP"
    rm -f "$_COMMON_TMP"
fi

WARP_MODE="${OPT_WARP_MODE:-${MIGRATE_WARP_MODE:-auto}}"
WARP_LICENSE="${OPT_WARP_LICENSE:-${MIGRATE_WARP_LICENSE:-}}"
WARP_ENDPOINT="${OPT_WARP_ENDPOINT:-${MIGRATE_WARP_ENDPOINT:-}}"
WARP_PORT_ARG="${MIGRATE_WARP_PORT:-}"
WARP_FORCE_NEW="0"

while [ "$#" -gt 0 ]; do
    _opt="$1"
    _val=""
    _has_eq=0
    if [[ "$_opt" == --*=* ]]; then
        _val="${_opt#*=}"
        _opt="${_opt%%=*}"
        _has_eq=1
    fi
    case "$_opt" in
        help|-h|--help)
            print_install_warp_help
            exit 0
            ;;
        --wg|--wireguard)
            WARP_MODE="wg"
            shift
            ;;
        --client)
            WARP_MODE="client"
            shift
            ;;
        --mode|--warp-mode)
            if [ "$_has_eq" -eq 0 ]; then
                [ "$#" -lt 2 ] && { log_err "❌ 参数 ${_opt} 缺少对应的值！"; exit 1; }
                _val="$2"; shift
            fi
            if ! WARP_MODE=$(normalize_warp_mode_arg "$_val"); then
                log_err "❌ 无效的 WARP 模式: ${_val}（仅支持 auto、wg 或 client）！"
                exit 1
            fi
            shift
            ;;
        --license|--warp-license)
            if [ "$_has_eq" -eq 0 ]; then
                [ "$#" -lt 2 ] && { log_err "❌ 参数 ${_opt} 缺少许可证密钥！"; exit 1; }
                _val="$2"; shift
            fi
            if ! WARP_LICENSE=$(validate_warp_license_arg "$_val"); then
                log_err "❌ 无效的 WARP+ 许可证密钥格式: ${_val}！"
                exit 1
            fi
            shift
            ;;
        --endpoint|--warp-endpoint)
            if [ "$_has_eq" -eq 0 ]; then
                [ "$#" -lt 2 ] && { log_err "❌ 参数 ${_opt} 缺少 Endpoint 地址！"; exit 1; }
                _val="$2"; shift
            fi
            if ! WARP_ENDPOINT=$(validate_warp_endpoint_arg "$_val"); then
                log_err "❌ 无效的 WARP Endpoint 格式: ${_val}（示例: 162.159.192.1:2408 或 [2606:4700:d0::a29f:c001]:2408）！"
                exit 1
            fi
            shift
            ;;
        --port|--warp-port|--socks-port)
            if [ "$_has_eq" -eq 0 ]; then
                [ "$#" -lt 2 ] && { log_err "❌ 参数 ${_opt} 缺少端口号！"; exit 1; }
                _val="$2"; shift
            fi
            if [[ ! "$_val" =~ ^[0-9]+$ ]] || [ "$_val" -lt 1 ] || [ "$_val" -gt 65535 ]; then
                log_err "❌ 无效的 SOCKS5 端口号: ${_val}（需 1-65535）！"
                exit 1
            fi
            WARP_PORT_ARG="$_val"
            shift
            ;;
        --force-new|--re-register)
            WARP_FORCE_NEW="1"
            shift
            ;;
        *)
            log_err "❌ 未知参数: ${_opt}（执行 'bash install_warp.sh --help' 查看帮助）"
            exit 1
            ;;
    esac
done

if ! WARP_MODE=$(normalize_warp_mode_arg "$WARP_MODE"); then
    WARP_MODE="auto"
fi

require_root
if [ "${XM_TEST_NONROOT:-0}" != "1" ]; then
    detect_arch
fi

_detect_host_mem_mb() {
    if [[ "${XM_MOCK_MEM_MB:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "$XM_MOCK_MEM_MB"
        return 0
    fi
    if [ -r /proc/meminfo ]; then
        awk '/^MemTotal:/ { printf "%d", int($2 / 1024); exit }' /proc/meminfo 2>/dev/null || printf '0'
    else
        printf '0'
    fi
}

_maybe_install_xm_ctl() {
    if [ "${XM_SKIP_INSTALL_CTL:-0}" = "1" ]; then
        return 0
    fi
    if [ "${XM_TEST_NONROOT:-0}" = "1" ] && [ -z "${XM_LIB_DIR:-}" ]; then
        return 0
    fi
    install_unified_xm_ctl "$SCRIPT_DIR" || true
}

install_warp_builtin_wg() {
    local reason="${1:-}"
    if [ -n "$reason" ]; then
        log_warn "⚠️ ${reason}，已自动平滑切换至 Xray 内置用户态 WireGuard WARP 模式（免 warp-svc 守护进程，立省 ~100MB 内存）！"
    else
        log_ok ">>> [WARP-WG 1/3] 已选择 Xray 内置用户态 WireGuard WARP 模式 (跨全发行版通用 / 零守护进程)..."
    fi

    if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        install_pkg curl openssl ca-certificates jq || install_pkg curl openssl ca-certificates || true
    fi

    # 若此前尝试启动过 warp-svc 但失败，及时停用回收内存与残留状态
    if is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; then
        systemctl stop warp-proxy-autoconnect.service warp-svc.service >/dev/null 2>&1 || true
        systemctl disable warp-proxy-autoconnect.service warp-svc.service >/dev/null 2>&1 || true
    fi

    log_ok ">>> [WARP-WG 2/3] 生成 Curve25519 密钥并获取/校验 Cloudflare WARP WireGuard 凭据..."
    if ! warp_register_wg_account_common "$WARP_ENDPOINT" "$WARP_FORCE_NEW"; then
        log_err "❌ 内置用户态 WireGuard WARP 凭据注册失败，请检查服务器出站网络是否可访问 api.cloudflareclient.com！"
        return 1
    fi

    if [ -n "$WARP_LICENSE" ]; then
        log_info ">>> 正在为内置 WireGuard WARP 绑定 WARP+ 许可证密钥..."
        if warp_bind_wg_license_common "$WARP_LICENSE" "$WARP_ENDPOINT"; then
            log_ok "✅ WARP+ 许可证绑定成功 (account_type=${WARP_WG_ACCOUNT_TYPE:-plus})！"
        else
            log_warn "⚠️ WARP+ 许可证绑定未成功，已保留免费版 WARP 凭据（稍后可通过 'xm warp license <KEY>' 重试）。"
        fi
    fi

    warp_load_tunnel_cache_common >/dev/null 2>&1 || true
    export WARP_INSTALLED_ENGINE="wg"

    log_ok ">>> [WARP-WG 3/3] 同步 xm 管理工具并保存内置 WireGuard 凭据..."
    _maybe_install_xm_ctl

    local cache_path
    cache_path=$(_warp_resolve_cache_file_common)
    echo -e "${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 Cloudflare WARP 内置用户态 WireGuard 凭据已就绪！${PLAIN}"
    echo -e "运行引擎 : ${CYAN}Xray 内置用户态 WireGuard (wg / noKernelTun)${PLAIN}"
    echo -e "凭据路径 : ${CYAN}${cache_path}${PLAIN} (权限 0600)"
    echo -e "账户类型 : $([ "${WARP_WG_ACCOUNT_TYPE:-free}" = "plus" ] && echo "${GREEN}WARP+ (plus)${PLAIN}" || echo "${CYAN}WARP Free (free)${PLAIN}")"
    echo -e "隧道地址 : ${CYAN}${WARP_WG_V4:-172.16.0.2}/32, ${WARP_WG_V6:-未知}/128${PLAIN}"
    echo -e "Endpoint : ${CYAN}${WARP_WG_ENDPOINT:-未知}${PLAIN}"
    [ -n "${WARP_WG_DEVICE_ID:-}" ] && echo -e "设备 ID  : ${CYAN}${WARP_WG_DEVICE_ID}${PLAIN}"
    echo -e "管理指令 : xm warp status | xm warp mode | xm warp endpoint auto | xm warp test --ai"
    echo -e "${GREEN}==================================================${PLAIN}"
    return 0
}

_CLIENT_SKIP_REASON=""
try_install_warp_official_client() {
    _CLIENT_SKIP_REASON=""
    if ! is_systemd; then
        _CLIENT_SKIP_REASON="当前环境非 Systemd (如容器/OpenRC)"
        return 1
    fi
    if [ "${XM_SIMULATE_NO_APT:-0}" = "1" ] || ! command -v apt-get >/dev/null 2>&1; then
        _CLIENT_SKIP_REASON="当前系统非 Debian/Ubuntu (无 apt-get，如 CentOS/Rocky/Alma/Fedora/Alpine)"
        return 1
    fi
    if [ "$WARP_MODE" = "auto" ]; then
        local mem_mb
        mem_mb=$(_detect_host_mem_mb)
        if [[ "$mem_mb" =~ ^[0-9]+$ ]] && [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -lt 400 ]; then
            _CLIENT_SKIP_REASON="检测到主机内存较小 (${mem_mb}MB < 400MB)"
            return 1
        fi
    fi

    log_ok ">>> [WARP 1/5] 安装必要基础依赖..."
    if ! install_pkg curl gnupg ca-certificates; then
        _CLIENT_SKIP_REASON="安装基础依赖包 (curl/gnupg/ca-certificates) 失败"
        return 1
    fi

    log_ok ">>> [WARP 2/5] 添加 Cloudflare 官方软件源 GPG Key..."
    if ! setup_cloudflare_warp_repo; then
        _CLIENT_SKIP_REASON="配置 Cloudflare 官方 APT 软件源失败"
        return 1
    fi

    log_ok ">>> [WARP 3/5] 安装官方 cloudflare-warp 无 GUI 精简客户端..."
    if ! install_cloudflare_warp_headless; then
        _CLIENT_SKIP_REASON="安装官方 cloudflare-warp 软件包失败"
        return 1
    fi

    log_ok ">>> [WARP 4/5] 启动官方服务并配置 SOCKS5 模式 (MASQUE)..."
    if ! systemctl enable --now warp-svc >/dev/null 2>&1; then
        _CLIENT_SKIP_REASON="启动 warp-svc Systemd 服务失败"
        return 1
    fi

    local warp_ready=false _i
    for _i in $(seq 1 15); do
        if warp-cli --accept-tos status >/dev/null 2>&1; then
            warp_ready=true
            break
        fi
        sleep 1
    done
    if [ "$warp_ready" != "true" ]; then
        _CLIENT_SKIP_REASON="等待 warp-svc IPC 就绪超时"
        return 1
    fi

    local socks_port="$WARP_PORT_ARG"
    if [ -z "$socks_port" ]; then
        socks_port=$(warp-cli --accept-tos settings 2>/dev/null | LC_ALL=C awk '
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
    if [ -z "$socks_port" ] && [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
        socks_port=$(jq -r '([.outbounds[]? | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
    fi
    [[ "$socks_port" =~ ^[0-9]+$ ]] && [ "$socks_port" -ge 1 ] && [ "$socks_port" -le 65535 ] || socks_port=40000

    if ! warp-cli --accept-tos registration show >/dev/null 2>&1; then
        if ! warp-cli --accept-tos registration new >/dev/null 2>&1; then
            warp-cli --accept-tos registration delete >/dev/null 2>&1 || true
            if ! warp-cli --accept-tos registration new >/dev/null 2>&1; then
                _CLIENT_SKIP_REASON="warp-cli 设备注册失败"
                return 1
            fi
        fi
    fi

    if [ -n "$WARP_LICENSE" ]; then
        if warp-cli --accept-tos registration license "$WARP_LICENSE" >/dev/null 2>&1 || \
           warp-cli --accept-tos set-license "$WARP_LICENSE" >/dev/null 2>&1; then
            local _clic_f="${WARP_CLIENT_LICENSE_FILE:-${XM_ETC_DIR:-/etc/xray}/.warp_client_license}"
            mkdir -p "$(dirname "$_clic_f")" 2>/dev/null || true
            ( umask 077 && printf '%s\n' "$WARP_LICENSE" > "$_clic_f" ) 2>/dev/null || true
            chmod 600 "$_clic_f" 2>/dev/null || true
            log_ok "✅ 已成功绑定并持久化保存 WARP+ 许可证密钥！"
        else
            log_warn "⚠️ warp-cli 绑定 WARP+ 许可证失败，将继续使用免费版配额。"
        fi
    fi

    local proto_actual="MASQUE"
    if ! warp-cli --accept-tos tunnel protocol set MASQUE 2>/dev/null; then
        proto_actual="WireGuard (MASQUE 不可用已回退)"
        log_warn "⚠️ 设置 MASQUE 协议失败，将使用客户端默认隧道协议。"
    fi

    if ! warp-cli --accept-tos mode proxy >/dev/null 2>&1 && ! warp-cli --accept-tos set-mode proxy >/dev/null 2>&1; then
        _CLIENT_SKIP_REASON="设置 warp-cli proxy 模式失败"
        return 1
    fi
    warp-cli --accept-tos proxy port "${socks_port}" >/dev/null 2>&1 || warp-cli --accept-tos set-proxy-port "${socks_port}" >/dev/null 2>&1 || true
    warp-cli --accept-tos connect >/dev/null 2>&1 || { _CLIENT_SKIP_REASON="warp-cli 启动连接失败"; return 1; }

    local warp_cli_bin
    warp_cli_bin=$(command -v warp-cli || echo "/usr/bin/warp-cli")
    if declare -F write_warp_autoconnect_unit_common >/dev/null 2>&1; then
        write_warp_autoconnect_unit_common "$warp_cli_bin"
    else
        cat > /etc/systemd/system/warp-proxy-autoconnect.service << EOF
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
ExecStart=/bin/bash -c 'CLI=\$(command -v warp-cli || echo ${warp_cli_bin}); for _i in \$(seq 1 15); do "\$CLI" --accept-tos status >/dev/null 2>&1 && break; sleep 1; done; "\$CLI" --accept-tos mode proxy >/dev/null 2>&1 || "\$CLI" --accept-tos set-mode proxy >/dev/null 2>&1 || true; exec "\$CLI" --accept-tos connect'
ExecStop=/bin/bash -c 'CLI=\$(command -v warp-cli || echo ${warp_cli_bin}); "\$CLI" --accept-tos disconnect >/dev/null 2>&1 || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target warp-svc.service
EOF
        chmod 644 /etc/systemd/system/warp-proxy-autoconnect.service 2>/dev/null || true
    fi

    systemctl daemon-reload
    systemctl enable warp-proxy-autoconnect.service >/dev/null 2>&1 || true
    systemctl restart warp-proxy-autoconnect.service >/dev/null 2>&1 || true

    _maybe_install_xm_ctl
    export WARP_INSTALLED_ENGINE="client"

    log_ok ">>> [WARP 5/5] 验证 SOCKS5 (127.0.0.1:${socks_port}) 连通性..."
    local warp_v4_ok=false warp_v6_ok=false _try
    for _try in 1 2 3; do
        sleep 2
        if [ "$warp_v4_ok" != "true" ] && curl -fsS -x "socks5h://127.0.0.1:${socks_port}" --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | grep -qE "warp=(on|plus)"; then
            warp_v4_ok=true
        fi
        if [ "$warp_v6_ok" != "true" ] && curl -fsS -x "socks5h://127.0.0.1:${socks_port}" --max-time 8 "https://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | grep -qE "warp=(on|plus)"; then
            warp_v6_ok=true
        fi
        if [ "$warp_v4_ok" = "true" ] && [ "$warp_v6_ok" = "true" ]; then
            break
        fi
    done

    if [ "$warp_v6_ok" = "true" ] || [ "$warp_v4_ok" = "true" ]; then
        echo -e "${GREEN}==================================================${PLAIN}"
        echo -e "${GREEN}🎉 Cloudflare 官方 WARP SOCKS5 部署成功！${PLAIN}"
        echo -e "运行引擎 : ${CYAN}官方客户端守护进程 (client / warp-svc)${PLAIN}"
        echo -e "监听地址 : 127.0.0.1:${socks_port}"
        echo -e "隧道协议 : ${proto_actual}"
        echo -e "IPv4出口 : $([ "$warp_v4_ok" = "true" ] && echo "${GREEN}正常 (warp=on/plus)${PLAIN}" || echo "${YELLOW}暂未通${PLAIN}")"
        echo -e "IPv6出口 : $([ "$warp_v6_ok" = "true" ] && echo "${GREEN}正常 (warp=on/plus)${PLAIN}" || echo "${YELLOW}暂未通${PLAIN}")"
        echo -e "管理指令 : xm warp status | 切换轻量WG: xm warp mode wg | 解锁检测: xm warp test --ai"
        echo -e "${GREEN}==================================================${PLAIN}"
    else
        log_warn "⚠️ WARP 客户端已启动，当前连通性测试暂时超时，可稍后执行 'xm warp test --ai' 或通过 'xm warp mode wg' 切换内置 WireGuard。"
    fi
    return 0
}

if [ "$WARP_MODE" = "wg" ]; then
    install_warp_builtin_wg ""
else
    if ! try_install_warp_official_client; then
        install_warp_builtin_wg "${_CLIENT_SKIP_REASON:-官方 WARP 客户端当前不可用}"
    fi
fi
