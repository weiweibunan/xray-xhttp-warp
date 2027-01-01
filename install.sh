#!/bin/bash
# ==============================================================================
# xray-xhttp-warp 项目综合主安装向导
# ==============================================================================

set -e

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"

_INSTALL_NEEDS_ROOT=1
for _arg in "$@"; do
    case "$_arg" in
        help|-h|--help) _INSTALL_NEEDS_ROOT=0 ;;
    esac
done

# 非 root 用户（如云主机默认的 ubuntu/debian/admin 账号）直接执行 bash <(curl ...) 时自动通过 sudo 提权；
# 若直接写 sudo bash <(curl ...)，sudo 会关闭 /dev/fd 管道句柄导致报 No such file or directory，因此由脚本内部安全中转。
if [ "$_INSTALL_NEEDS_ROOT" -eq 1 ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        echo ">>> 检测到当前为非 root 用户 ($(id -un))，正在通过 sudo 自动提权..."
        _ELEVATE_ENV=()
        for _v in REPO_URL CERT_PATH KEY_PATH CUSTOM_UUID REINSTALL_MODE REINSTALL_NONINTERACTIVE \
                  MIGRATE_CLI_MODE MIGRATE_MODE_TARGET MIGRATE_REISSUE_CERT \
                  MIGRATE_PORT_XC MIGRATE_PATH_XC MIGRATE_PORT_H3 MIGRATE_PATH_H3 \
                  MIGRATE_ECH_KEYS MIGRATE_ECH_DIRECT MIGRATE_ECH_CDN \
                  MIGRATE_VISION_PORT MIGRATE_VISION_ECH_MODE MIGRATE_VISION_ECH_KEYS MIGRATE_HY2_ENABLE MIGRATE_HY2_PORT MIGRATE_HY2_AUTH \
                  MIGRATE_HY2_OBFS MIGRATE_HY2_NO_OBFS MIGRATE_HY2_CC MIGRATE_HY2_BBR_PROFILE MIGRATE_HY2_BRUTAL \
                  MIGRATE_HY2_HOP MIGRATE_HY2_ECH_KEYS MIGRATE_HY2_ECH \
                  MIGRATE_CF_DOMAIN MIGRATE_CF_PORT MIGRATE_CF_TOKEN MIGRATE_CF_PROTO MIGRATE_CF_IP_VERSION MIGRATE_CF_CDN \
                  OPT_CF_IP_VERSION OPT_CF_CDN MIGRATE_PATH_XT \
                  OPT_WARP_MODE OPT_WARP_LICENSE OPT_WARP_ENDPOINT \
                  MIGRATE_WARP_MODE MIGRATE_WARP_LICENSE WARP_INSTALLED_ENGINE \
                  MIGRATE_WARP_ENDPOINT MIGRATE_WARP_PORT MIGRATE_LOGLEVEL \
                  MIGRATE_ROUTING_B64 MIGRATE_ROUTING_JSON MIGRATE_IP_STACK \
                  XM_FORCE_HOST_STACK CDN_HOST; do
            if [ "${!_v+set}" = "set" ]; then
                _ELEVATE_ENV+=("${_v}=${!_v}")
            fi
        done
        _SELF_SRC="${BASH_SOURCE[0]:-}"
        if [ -n "$_SELF_SRC" ] && [ -f "$_SELF_SRC" ] && [[ "$_SELF_SRC" != /dev/fd/* ]] && [[ "$_SELF_SRC" != /proc/*/fd/* ]]; then
            _SELF_ABS=$(cd "$(dirname "$_SELF_SRC")" && pwd)/$(basename "$_SELF_SRC")
            exec sudo env "${_ELEVATE_ENV[@]}" bash "$_SELF_ABS" "$@"
        else
            _TMP_SELF=$(mktemp /tmp/xray-install.XXXXXX.sh)
            trap 'rm -f "$_TMP_SELF"' EXIT
            if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/install.sh?_ts=$(date +%s)" -o "$_TMP_SELF"; then
                rm -f "$_TMP_SELF"
                echo "❌ 下载安装脚本进行 sudo 提权失败！请先执行 'sudo -i' 切换到 root 后重试。" >&2
                exit 1
            fi
            chmod 644 "$_TMP_SELF"
            _rc=0
            sudo env "${_ELEVATE_ENV[@]}" bash "$_TMP_SELF" "$@" || _rc=$?
            rm -f "$_TMP_SELF"
            exit "$_rc"
        fi
    else
        echo "❌ 请使用 root 权限执行此脚本！（提示：可先执行 'su -' 切换到 root 后再运行）" >&2
        exit 1
    fi
fi

TMP_STAGE_DIR=""
cleanup_stage() {
    if [ -n "$TMP_STAGE_DIR" ] && [ -d "$TMP_STAGE_DIR" ]; then
        rm -rf "$TMP_STAGE_DIR"
    fi
    return 0
}
trap cleanup_stage EXIT

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [ -f "${SCRIPT_DIR}/scripts/common.sh" ]; then
    . "${SCRIPT_DIR}/scripts/common.sh"
else
    TMP_STAGE_DIR=$(mktemp -d /tmp/xray-stage.XXXXXX)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/scripts/common.sh?_ts=$(date +%s)" -o "${TMP_STAGE_DIR}/common.sh"; then
        echo "❌ 下载公共函数库 scripts/common.sh 失败！"
        exit 1
    fi
    . "${TMP_STAGE_DIR}/common.sh"
fi

if [ "$_INSTALL_NEEDS_ROOT" -eq 1 ]; then
    require_root
fi

SUBSCRIPT_PATH=""
get_subscript() {
    local name="$1"
    if [ -f "${SCRIPT_DIR}/scripts/${name}" ]; then
        SUBSCRIPT_PATH="${SCRIPT_DIR}/scripts/${name}"
        return 0
    fi
    [ -z "$TMP_STAGE_DIR" ] && TMP_STAGE_DIR=$(mktemp -d /tmp/xray-stage.XXXXXX)
    local dest="${TMP_STAGE_DIR}/${name}"
    if [ ! -f "$dest" ]; then
        if ! fetch_to_file "$dest" "${REPO_URL}/scripts/${name}"; then
            log_err "❌ 下载子脚本 scripts/${name} 失败！"
            return 1
        fi
        chmod +x "$dest"
    fi
    SUBSCRIPT_PATH="$dest"
}

ensure_ctl() {
    if [ -f "${SCRIPT_DIR}/scripts/xm_ctl.sh" ]; then
        install_unified_xm_ctl "$SCRIPT_DIR" || true
    else
        [ -z "$TMP_STAGE_DIR" ] && TMP_STAGE_DIR=$(mktemp -d /tmp/xray-stage.XXXXXX)
        if [ ! -f "${TMP_STAGE_DIR}/xm_ctl.sh" ]; then
            fetch_to_file "${TMP_STAGE_DIR}/xm_ctl.sh" "${REPO_URL}/scripts/xm_ctl.sh" || true
        fi
        install_unified_xm_ctl "$TMP_STAGE_DIR" || true
    fi
}

preflight_xray_cert() {
    if [ -f "${SCRIPT_DIR}/scripts/install_cert.sh" ]; then
        resolve_or_issue_xray_cert "$SCRIPT_DIR"
    else
        get_subscript "install_cert.sh"
        resolve_or_issue_xray_cert "$TMP_STAGE_DIR"
    fi
}

install_cert_only() {
    get_subscript "install_cert.sh"
    bash "$SUBSCRIPT_PATH" "$@"
}

install_warp_only() {
    get_subscript "install_warp.sh"
    bash "$SUBSCRIPT_PATH" "$@"
    ensure_ctl
}

install_xray_only() {
    get_subscript "install_xray.sh"
    bash "$SUBSCRIPT_PATH"
    ensure_ctl
}

install_tunnel_only() {
    get_subscript "install_tunnel.sh"
    bash "$SUBSCRIPT_PATH"
    ensure_ctl
}

install_all() {
    if ! is_systemd; then
        case "$(printf '%s' "${OPT_WARP_MODE:-}" | tr '[:upper:]' '[:lower:]')" in
            ""|auto|client|socks|cli|warp-cli)
                export OPT_WARP_MODE="wg"
                ;;
        esac
        log_info ">>> 检测到非 Systemd 环境（Alpine / OpenRC / 容器）：自动启用内置用户态 WireGuard WARP (--warp-mode wg) 与 OpenRC/自守护部署！"
    fi

    preflight_xray_cert

    echo -e "\n${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}>>> 步骤一：默认开启系统 TCP BBR + fq 与网络参数优化...${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    enable_bbr

    echo -e "\n${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}>>> 步骤二：部署 Cloudflare WARP 双栈出口 (自适应官方客户端 / 内置用户态 WireGuard)...${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    install_warp_only

    echo -e "\n${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}>>> 步骤三：部署 Xray VLESS-XHTTP 与 IPv6 分流网关...${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    install_xray_only

    echo -e "\n${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 全套系统已成功就绪！${PLAIN}"
    echo -e "  - BBR 与网络优化: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知') + 16MB 缓冲/TFO 已默认开启"
    echo -e "  - 规则库自动更新: 默认每天 23:00 自动更新 geosite/geoip (修改: ${CYAN}xm geo-cron${PLAIN})"
    echo -e "  - WARP 管理命令 : ${CYAN}xm warp${PLAIN} (测试: xm warp test | 仍兼容 warp 命令)"
    echo -e "  - 综合管理控制台: ${CYAN}xm${PLAIN} (节点: xm info | 升级脚本: xm update-script)"
    echo -e "${GREEN}==================================================${PLAIN}"
}

reinstall_existing() {
    if [ ! -f "$XRAY_CONFIG" ]; then
        log_err "❌ 未检测到现有部署配置文件 (${XRAY_CONFIG})，无法执行保持参数重装！请先选择模式 1 或 2 进行首次安装。"
        exit 1
    fi

    export REINSTALL_MODE=1
    local tun_mode="0"
    if [ -f "$TUNNEL_CONF" ]; then
        tun_mode=$(grep -E '^TUNNEL_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
    fi
    if [ "$tun_mode" != "1" ] && [ -f "$XRAY_CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            if jq -e '((.inbounds // []) | any(.tag == "xhttp-tunnel-in")) and (((.inbounds // []) | any(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-h3-in")) | not)' "$XRAY_CONFIG" >/dev/null 2>&1; then
                tun_mode="1"
            fi
        elif grep -q '"xhttp-tunnel-in"' "$XRAY_CONFIG" 2>/dev/null && ! grep -qE '"(xhttp-cdn-443-in|xhttp-h3-in)"' "$XRAY_CONFIG" 2>/dev/null; then
            tun_mode="1"
        fi
    fi

    echo -e "\n${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}>>> 启动一键保持当前参数无损重装 (同步最新脚本、内核与配置结构)...${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"

    if [ "$tun_mode" = "1" ]; then
        log_info ">>> 检测到当前为【容器/NAT 穿透模式】，正在保持现有参数重装..."
        install_tunnel_only
    else
        if ! is_systemd; then
            export OPT_WARP_MODE="wg"
            log_info ">>> 检测到非 Systemd 环境（Alpine / OpenRC / 容器），自动使用内置用户态 WireGuard WARP 保持现有参数重装..."
        fi
        log_info ">>> 检测到当前为【标准原生 VPS 模式】，正在保持现有参数重装..."
        enable_bbr
        local _cur_has_wg=0
        if [ -f "$XRAY_CONFIG" ]; then
            if command -v jq >/dev/null 2>&1; then
                jq -e '(.outbounds // []) | any(.protocol == "wireguard")' "$XRAY_CONFIG" >/dev/null 2>&1 && _cur_has_wg=1
            elif grep -q '"wireguard"' "$XRAY_CONFIG" 2>/dev/null; then
                _cur_has_wg=1
            fi
        fi
        if [ "$_cur_has_wg" -eq 1 ] && [ "${OPT_WARP_MODE:-}" != "client" ]; then
            export OPT_WARP_MODE="${OPT_WARP_MODE:-wg}"
            install_warp_only --mode wg || true
        elif [ "${OPT_WARP_MODE:-}" = "wg" ]; then
            install_warp_only --mode wg || true
        elif command -v warp-cli >/dev/null 2>&1 || [ -f /etc/systemd/system/warp-proxy-autoconnect.service ] || [ "${OPT_WARP_MODE:-}" = "client" ]; then
            install_warp_only
        fi
        install_xray_only
    fi

    echo -e "\n${GREEN}====================================================================${PLAIN}"
    echo -e "${GREEN}🎉 一键保持当前参数重装完成！节点参数与高级配置均已完整保留。${PLAIN}"
    echo -e "${GREEN}====================================================================${PLAIN}"
}

uninstall_all() {
    local auto_yes=0 purge_cert=0 _arg confirm=""
    for _arg in "$@"; do
        case "$_arg" in
            --yes|-y) auto_yes=1 ;;
            --purge-cert) purge_cert=1 ;;
        esac
    done

    if [ "$auto_yes" -ne 1 ]; then
        read_tty -r -p "⚠️ 确认要彻底卸载 Xray、Cloudflare Tunnel 与 WARP 全套组件及配置吗？(y/n): " confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            log_warn "已取消卸载。"
            return 0
        fi
    fi

    local _cf_unit_managed=0 _cf_init_managed=0 _cf_has_external=0
    if [ -f /etc/systemd/system/cloudflared.service ]; then
        if grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null; then
            _cf_unit_managed=1
        else
            _cf_has_external=1
        fi
    fi
    if [ -f /etc/init.d/cloudflared ]; then
        if grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
            _cf_init_managed=1
        else
            _cf_has_external=1
        fi
    fi
    if [ "$_cf_unit_managed" -eq 0 ] && [ "$_cf_init_managed" -eq 0 ] && [ ! -f "$TUNNEL_CONF" ] && [ ! -f "$TUNNEL_ENV" ]; then
        if [ -d /etc/cloudflared ] || pgrep -x cloudflared >/dev/null 2>&1; then
            _cf_has_external=1
        fi
    fi

    log_warn ">>> 正在卸载全套服务..."
    if [ -x /usr/local/bin/xm ]; then
        /usr/local/bin/xm uninstall --yes --keep-warp || true
    fi

    if command -v warp-cli >/dev/null 2>&1; then
        warp-cli --accept-tos disconnect 2>/dev/null || true
        warp-cli --accept-tos registration delete 2>/dev/null || warp-cli --accept-tos delete 2>/dev/null || true
    fi
    if is_systemd; then
        systemctl stop warp-proxy-autoconnect.service warp-svc.service xray-nft-ports.service \
            xray-warp-watchdog.timer xray-warp-watchdog.service \
            xray-cert-renew.timer xray-cert-renew.service 2>/dev/null || true
        systemctl disable warp-proxy-autoconnect.service warp-svc.service xray-nft-ports.service \
            xray-warp-watchdog.timer xray-warp-watchdog.service \
            xray-cert-renew.timer xray-cert-renew.service 2>/dev/null || true
        if [ "$_cf_unit_managed" -eq 1 ] || grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null; then
            systemctl stop cloudflared.service 2>/dev/null || true
            systemctl disable cloudflared.service 2>/dev/null || true
            rm -f /etc/systemd/system/cloudflared.service
        fi
    else
        if [ -f /etc/init.d/xray ]; then
            command -v rc-service >/dev/null 2>&1 && rc-service xray stop 2>/dev/null || true
            command -v rc-update >/dev/null 2>&1 && rc-update del xray default 2>/dev/null || true
            rm -f /etc/init.d/xray /run/xray.pid
        fi
        if [ "$_cf_init_managed" -eq 1 ]; then
            command -v rc-service >/dev/null 2>&1 && rc-service cloudflared stop 2>/dev/null || true
            command -v rc-update >/dev/null 2>&1 && rc-update del cloudflared default 2>/dev/null || true
            rm -f /etc/init.d/cloudflared /run/cloudflared.pid
        fi
    fi
    if [ -f /etc/init.d/xray ]; then
        rm -f /etc/init.d/xray /run/xray.pid
    fi
    pkill -x xray 2>/dev/null || true
    [ "$_cf_has_external" -eq 0 ] && pkill -x cloudflared 2>/dev/null || true
    pkill -x warp-svc 2>/dev/null || true
    if command -v apt-get >/dev/null 2>&1; then
        command -v apt-mark >/dev/null 2>&1 && apt-mark unhold cloudflare-warp >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get purge -y cloudflare-warp 2>/dev/null || true
        DEBIAN_FRONTEND=noninteractive apt-get autoremove -y 2>/dev/null || true
    fi

    cleanup_autostart_hooks
    if command -v crontab >/dev/null 2>&1; then
        _EXIST_GEO_CRON=$(crontab -l 2>/dev/null || true)
        if printf '%s\n' "$_EXIST_GEO_CRON" | grep -qE '(# xray-xhttp-warp-geo-update|# xray-xhttp-warp-watchdog|# xray-cert-renew)'; then
            _FILTERED_GEO_CRON=$(printf '%s\n' "$_EXIST_GEO_CRON" | grep -vE '(# xray-xhttp-warp-geo-update|# xray-xhttp-warp-watchdog|# xray-cert-renew)' || true)
            if [ -n "$_FILTERED_GEO_CRON" ]; then
                printf '%s\n' "$_FILTERED_GEO_CRON" | crontab - 2>/dev/null || true
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    hy2_hop_teardown_common 2>/dev/null || true
    if [ -x /etc/xray/nft_ports_apply.sh ]; then
        /etc/xray/nft_ports_apply.sh stop >/dev/null 2>&1 || /etc/xray/nft_ports_apply.sh flush >/dev/null 2>&1 || true
    fi
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet xray_nft_ports 2>/dev/null || true
        nft delete table inet xray_ports 2>/dev/null || true
    fi
    rm -f /etc/systemd/system/warp-proxy-autoconnect.service \
          /etc/systemd/system/xray.service \
          /etc/systemd/system/xray-geo-update.service \
          /etc/systemd/system/xray-geo-update.timer \
          /etc/systemd/system/xray-warp-watchdog.service \
          /etc/systemd/system/xray-warp-watchdog.timer \
          /etc/systemd/system/xray-cert-renew.service \
          /etc/systemd/system/xray-cert-renew.timer \
          /etc/systemd/system/xray-nft-ports.service \
          /etc/apt/sources.list.d/cloudflare-client.list \
          /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg \
          /usr/local/bin/warp /usr/bin/warp \
          /usr/local/bin/xm /usr/bin/xm /usr/local/bin/xinfo \
          /usr/local/bin/xray \
          /var/log/xray.log /var/log/xray-geo-update.log /var/log/xray-warp-watchdog.log \
          /etc/xray/.cf_maint.lock /etc/xray/.warp_heal* /etc/xray/nft_ports*
    if [ "$_cf_has_external" -eq 0 ]; then
        rm -f /usr/local/bin/cloudflared /var/log/cloudflared.log
    else
        log_info "ℹ️ 检测到非本项目托管的外部 cloudflared 服务，已安全保留。"
    fi
    cleanup_xray_dir_preserving_cert 0
    rm -rf /usr/local/share/xray /usr/local/lib/xm /var/lib/cloudflare-warp
    is_systemd && systemctl daemon-reload 2>/dev/null || true

    local _sudo_acme=""
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -d "/home/${SUDO_USER}/.acme.sh" ]; then
        _sudo_acme="/home/${SUDO_USER}/.acme.sh"
    fi
    if [ -d /etc/xray/cert ] || [ -x /root/.acme.sh/acme.sh ] || [ -d /root/.acme.sh ] || [ -n "$_sudo_acme" ]; then
        if [ "$auto_yes" -ne 1 ]; then
            local rm_cert=""
            read_tty -r -p "检测到 SSL 证书 (/etc/xray/cert) 或 acme.sh，是否一并卸载清理？[y/N] (默认回车保留，防重装限频): " rm_cert || rm_cert="n"
            [[ "$rm_cert" == "y" || "$rm_cert" == "Y" ]] && purge_cert=1
        fi
        if [ "$purge_cert" -eq 1 ]; then
            cleanup_xray_dir_preserving_cert 1
            [ -x /root/.acme.sh/acme.sh ] && /root/.acme.sh/acme.sh --uninstall --home /root/.acme.sh >/dev/null 2>&1 || true
            rm -rf /root/.acme.sh
            if [ -n "$_sudo_acme" ]; then
                [ -x "${_sudo_acme}/acme.sh" ] && "${_sudo_acme}/acme.sh" --uninstall --home "$_sudo_acme" >/dev/null 2>&1 || true
                rm -rf "$_sudo_acme"
            fi
            log_warn "🗑️ 已一并卸载清理 SSL 证书与 acme.sh。"
        else
            log_info "ℹ️ 已保留 SSL 证书 (/etc/xray/cert) 与 acme.sh 续期配置（下次安装可直接选择使用）。"
        fi
    fi

    log_ok "✅ 全套服务、配置、凭据与管理命令已清理干净！"
}

show_menu() {
    while true; do
        clear 2>/dev/null || true
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "${GREEN}          xray-xhttp-warp 全官方原生网关一键安装程序                ${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 一键全套安装 (证书 + 默认BBR与网络优化 + WARP + 原生双栈 + 可选CF隧道) [原生VPS推荐]"
        echo -e " ${GREEN}2.${PLAIN} 容器/NAT穿透模式 (Cloudflare 隧道入栈 + 仅部署优选节点) [容器/无端口推荐]"
        echo -e " ${GREEN}3.${PLAIN} 一键保持当前参数重装升级 (同步最新脚本与配置结构) [已装升级推荐]"
        echo -e " ${GREEN}4.${PLAIN} 仅安装 Cloudflare 官方 WARP (SOCKS5 40000 端口)"
        echo -e " ${GREEN}5.${PLAIN} 仅安装 Xray (原生双栈 + 可选CF隧道 + AI 分流网关)"
        echo -e " ${GREEN}6.${PLAIN} 申请 / 管理 SSL 证书 (集成官方 acme.sh)"
        echo -e " ${GREEN}7.${PLAIN} 检查/重跑系统 TCP BBR 与网络参数优化 (安装默认已开启)"
        echo -e "--------------------------------------------------------------------"
        echo -e " ${RED}8.${PLAIN} 彻底卸载清理全套组件"
        echo -e " ${YELLOW}0.${PLAIN} 退出向导"
        echo -e "${BLUE}====================================================================${PLAIN}"
        read_tty -r -p "请输入选项 [0-8]: " choice || exit 0
        case "$choice" in
            1) install_all; break ;;
            2) install_tunnel_only; break ;;
            3) reinstall_existing; break ;;
            4) install_warp_only; break ;;
            5) install_xray_only; break ;;
            6) install_cert_only ;;
            7) enable_bbr; echo ""; read_tty -r -p "按回车键返回主菜单..." _pause || break ;;
            8) uninstall_all; break ;;
            0) exit 0 ;;
            *) log_err "输入无效，请重新输入！"; sleep 1 ;;
        esac
    done
}

case "${1:-}" in
    all) shift; parse_install_cli_args "$@"; install_all ;;
    migrate)
        shift
        parse_install_cli_args "$@"
        if [ "${MIGRATE_MODE_TARGET:-all}" = "tunnel" ]; then
            install_tunnel_only
        else
            install_all
        fi
        ;;
    tunnel|container) shift; parse_install_cli_args "$@"; install_tunnel_only ;;
    reinstall|rebuild) shift; [ "$#" -gt 0 ] && parse_install_cli_args "$@"; reinstall_existing ;;
    warp) shift; install_warp_only "$@" ;;
    xray) shift; parse_install_cli_args "$@"; install_xray_only ;;
    cert) shift; install_cert_only "$@" ;;
    bbr) enable_bbr ;;
    uninstall) shift; uninstall_all "$@" ;;
    help|-h|--help) print_install_cli_help ;;
    *) show_menu ;;
esac
