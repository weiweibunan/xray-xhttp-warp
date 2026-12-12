#!/bin/bash
# ==============================================================================
# Xray (XHTTP + 隧道穿透 / IPv6 S5 分流) 统一管理命令 (/usr/local/bin/xm)
# 模块化架构主入口（子模块目录: /usr/local/lib/xm/*.sh 或同级 xm/*.sh）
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

XM_MODULES=(core tunnel hy2 ech geo_core route warp system ssh)

_xm_resolve_self_real_dir() {
    local src="${BASH_SOURCE[0]:-$0}" dir=""
    while [ -L "$src" ]; do
        dir=$(cd -P "$(dirname "$src")" 2>/dev/null && pwd) || break
        src=$(readlink "$src")
        [[ "$src" != /* ]] && src="${dir}/${src}"
    done
    cd -P "$(dirname "$src")" 2>/dev/null && pwd
}

_XM_SELF_REAL_DIR=$(_xm_resolve_self_real_dir)
if [ -n "${XM_LIB_DIR:-}" ]; then
    _XM_MOD_DIR="$XM_LIB_DIR"
elif [ -n "$_XM_SELF_REAL_DIR" ] && [ -d "${_XM_SELF_REAL_DIR}/xm" ]; then
    _XM_MOD_DIR="${_XM_SELF_REAL_DIR}/xm"
else
    _XM_MOD_DIR="/usr/local/lib/xm"
fi

_xm_all_modules_present() {
    local _m
    for _m in "${XM_MODULES[@]}"; do
        [ -f "${_XM_MOD_DIR}/${_m}.sh" ] || return 1
    done
    return 0
}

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
if _xm_all_modules_present || [ -w "$_XM_MOD_DIR" ] || [ -w "$(dirname "$_XM_MOD_DIR")" ]; then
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
fi

if [ "$_NEEDS_ROOT" -eq 1 ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ] && [[ "${BASH_SOURCE[0]}" != /dev/fd/* ]] && [[ "${BASH_SOURCE[0]}" != /proc/*/fd/* ]]; then
        echo ">>> 检测到当前为非 root 用户 ($(id -un))，正在通过 sudo 自动提权..." >&2
        _ELEVATE_ENV=()
        for _v in REPO_URL CERT_PATH KEY_PATH XM_LIB_DIR; do
            [ "${!_v+set}" = "set" ] && _ELEVATE_ENV+=("${_v}=${!_v}")
        done
        _SELF_ABS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
        exec sudo env "${_ELEVATE_ENV[@]}" bash "$_SELF_ABS" "${_XM_ARGS[@]}"
    fi
    echo -e "${RED}❌ 请使用 root 权限执行此命令！（提示：非 root 用户请先执行 'sudo -i' 或使用 sudo 运行）${PLAIN}" >&2
    exit 1
fi

# 自动加载模块化组件；兼容旧版单文件 xm 执行过一次 update-script 后的首次平滑自愈拉取
_xm_load_modules() {
    local _m _repo _stage _cb
    if ! _xm_all_modules_present; then
        _repo="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
        _stage=$(mktemp -d /tmp/xm-mod-bootstrap.XXXXXX)
        [[ "$_repo" == http://* || "$_repo" == https://* ]] && _cb="?_ts=$(date +%s)" || _cb=""
        echo -e "${CYAN}>>> 检测到缺少 xm 子模块，正在从 GitHub 自动补齐 (${_XM_MOD_DIR})...${PLAIN}" >&2
        for _m in "${XM_MODULES[@]}"; do
            if [ -f "${_XM_MOD_DIR}/${_m}.sh" ]; then
                continue
            fi
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${_repo}/scripts/xm/${_m}.sh${_cb}" -o "${_stage}/${_m}.sh" || \
               ! bash -n "${_stage}/${_m}.sh" 2>/dev/null; then
                rm -rf "$_stage"
                echo -e "${RED}❌ 下载或校验模块 scripts/xm/${_m}.sh 失败，请检查网络连接后重试！${PLAIN}" >&2
                exit 1
            fi
        done
        mkdir -p "$_XM_MOD_DIR"
        for _m in "${XM_MODULES[@]}"; do
            if [ -f "${_stage}/${_m}.sh" ]; then
                install -m 644 "${_stage}/${_m}.sh" "${_XM_MOD_DIR}/${_m}.sh"
            fi
        done
        rm -rf "$_stage"
    fi

    for _m in "${XM_MODULES[@]}"; do
        # shellcheck disable=SC1090
        . "${_XM_MOD_DIR}/${_m}.sh"
    done
}

_xm_load_modules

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
