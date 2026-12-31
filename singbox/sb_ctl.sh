#!/bin/bash
# ==============================================================================
# sb - sing-box ShadowTLS v3 + SS-2022 共存管理命令 (xray-xhttp-warp 同系列)
# ==============================================================================

set -euo pipefail

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
CYAN='\033[36m'
PLAIN='\033[0m'

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
SB_BIN="${SB_BIN:-/usr/local/bin/sing-box}"
SB_DIR="${SB_DIR:-/etc/sing-box}"
SB_CONFIG="${SB_CONFIG:-${SB_DIR}/config.json}"
SB_META="${SB_META:-${SB_DIR}/meta.env}"
SB_UNIT="${SB_UNIT:-/etc/systemd/system/sing-box.service}"
SB_CTL="${SB_CTL:-/usr/local/bin/sb}"

is_systemd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null || true)" = "systemd" ]
}

load_meta() {
    if [ ! -f "$SB_META" ]; then
        echo -e "${RED}❌ 未找到 ${SB_META}，请先运行 singbox/install.sh 安装。${PLAIN}" >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$SB_META"
}

format_ss_host() {
    local h="${1:-127.0.0.1}"
    case "$h" in
        \[*\]) printf '%s' "$h" ;;
        *:*) printf '[%s]' "$h" ;;
        *) printf '%s' "$h" ;;
    esac
}

compute_sha256() {
    local f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$f" | awk '{print tolower($1)}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$f" | awk '{print tolower($NF)}'
    else
        printf ''
    fi
}

url_encode() {
    jq -rn --arg v "$1" '$v | @uri'
}

require_stls_meta() {
    if [ -z "${SB_STLS_PASS:-}" ] || [ -z "${SB_STLS_SNI:-}" ]; then
        echo -e "${RED}❌ 当前配置为旧版裸 SS-2022（缺少 ShadowTLS v3 参数），请重新运行 singbox/install.sh --yes 升级！${PLAIN}" >&2
        exit 1
    fi
}

cmd_status() {
    local ver="未安装" state="unknown"
    [ -x "$SB_BIN" ] && ver=$("$SB_BIN" version 2>/dev/null | head -n1 || echo "unknown")
    if is_systemd; then
        state=$(systemctl is-active sing-box.service 2>/dev/null || echo "inactive")
    elif pgrep -x sing-box >/dev/null 2>&1; then
        state="active (non-systemd)"
    else
        state="inactive"
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  sing-box 内核 : ${CYAN}${ver}${PLAIN}"
    echo -e "  运行状态      : ${GREEN}${state}${PLAIN}"
    if [ -f "$SB_META" ]; then
        load_meta
        echo -e "  节点地址      : ${CYAN}${SB_PUBLIC_IP:-127.0.0.1}:${SB_PORT_SS}${PLAIN} (TCP, ShadowTLS v3 + ${SB_SS_METHOD})"
        echo -e "  TLS 伪装 SNI  : ${CYAN}${SB_STLS_SNI:-未配置(请重装升级)}${PLAIN}"
        echo -e "  WARP 出口复用 : ${CYAN}${SB_WARP_MODE}${PLAIN}$([ "${SB_WARP_MODE:-off}" = "socks" ] && echo " (127.0.0.1:${SB_WARP_SOCKS_PORT:-40000})" || true)"
        echo -e "  分流规则来源  : ${CYAN}${SB_ROUTE_SOURCE:-default}${PLAIN}"
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"
}

cmd_info() {
    load_meta
    require_stls_meta
    local ss_host link
    ss_host=$(format_ss_host "${SB_PUBLIC_IP:-127.0.0.1}")
    link=$(cmd_links)

    local state="inactive"
    if is_systemd; then
        state=$(systemctl is-active sing-box.service 2>/dev/null || echo "inactive")
    elif pgrep -x sing-box >/dev/null 2>&1; then
        state="active"
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}      sing-box ShadowTLS v3 + SS-2022 节点信息 (与 Xray 共存版)     ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  服务状态   : ${CYAN}${state}${PLAIN} | 内核: ${CYAN}v${SB_VERSION:-unknown}${PLAIN}"
    echo -e "  WARP 分流  : ${CYAN}${SB_WARP_MODE}${PLAIN} | 规则来源: ${CYAN}${SB_ROUTE_SOURCE:-default}${PLAIN}"
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "  ${GREEN}ShadowTLS v3 + Shadowsocks 2022 (${SB_SS_METHOD}, TCP ${SB_PORT_SS})${PLAIN}"
    echo -e "      地址: ${ss_host}:${SB_PORT_SS} | 伪装 SNI: ${SB_STLS_SNI}"
    echo -e "      SS-2022 密钥: ${SB_SS_PASS}"
    echo -e "      ShadowTLS v3 密码: ${SB_STLS_PASS}"
    echo -e "      ${link}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  SIP002 链接: ${CYAN}sb links${PLAIN} | Base64 订阅: ${CYAN}sb sub${PLAIN}"
    echo -e "  客户端配置: ${CYAN}sb client${PLAIN} (sing-box JSON) | ${CYAN}sb client mihomo${PLAIN} (Clash Meta YAML)"
    echo -e "  防火墙放行端口: ${YELLOW}${SB_PORT_SS}/tcp${PLAIN} (无需放行 UDP，已通过 UoT 封装在 TLS 内)"
}

cmd_links() {
    load_meta
    require_stls_meta
    local ss_host ss_b64 plugin_enc
    ss_host=$(format_ss_host "${SB_PUBLIC_IP:-127.0.0.1}")
    ss_b64=$(printf '%s:%s' "$SB_SS_METHOD" "$SB_SS_PASS" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '=')
    plugin_enc=$(url_encode "shadow-tls;host=${SB_STLS_SNI};password=${SB_STLS_PASS};version=3")
    printf 'ss://%s@%s:%s/?plugin=%s#SB-STLS3-SS2022-%s\n' "$ss_b64" "$ss_host" "$SB_PORT_SS" "$plugin_enc" "$SB_PORT_SS"
}

cmd_sub() {
    cmd_links | base64 | tr -d '\r\n'
    echo ""
}

cmd_client() {
    load_meta
    require_stls_meta
    local target="${1:-singbox}"
    case "$target" in
        singbox|ss|all|"")
            jq -n \
                --arg ip "${SB_PUBLIC_IP:-127.0.0.1}" \
                --argjson p_ss "$SB_PORT_SS" \
                --arg ss_method "$SB_SS_METHOD" \
                --arg ss_pass "$SB_SS_PASS" \
                --arg stls_pass "$SB_STLS_PASS" \
                --arg stls_sni "$SB_STLS_SNI" '
                {
                    log: { level: "info", timestamp: true },
                    inbounds: [{ type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 10809 }],
                    outbounds: [
                        {
                            type: "shadowsocks",
                            tag: "ss2022-out",
                            method: $ss_method,
                            password: $ss_pass,
                            udp_over_tcp: true,
                            detour: "shadowtls-out"
                        },
                        {
                            type: "shadowtls",
                            tag: "shadowtls-out",
                            server: $ip,
                            server_port: $p_ss,
                            version: 3,
                            password: $stls_pass,
                            tls: {
                                enabled: true,
                                server_name: $stls_sni,
                                utls: {
                                    enabled: true,
                                    fingerprint: "chrome"
                                }
                            }
                        },
                        { type: "direct", tag: "direct" }
                    ],
                    route: { final: "ss2022-out" }
                }
            '
            ;;
        mihomo|clash)
            cat << EOF
proxies:
  - name: "SB-STLS3-SS2022-${SB_PORT_SS}"
    type: ss
    server: "${SB_PUBLIC_IP:-127.0.0.1}"
    port: ${SB_PORT_SS}
    cipher: "${SB_SS_METHOD}"
    password: "${SB_SS_PASS}"
    udp: true
    plugin: shadow-tls
    plugin-opts:
      host: "${SB_STLS_SNI}"
      password: "${SB_STLS_PASS}"
      version: 3
    client-fingerprint: chrome
EOF
            ;;
        *)
            echo "用法: sb client [singbox|mihomo]" >&2
            exit 1
            ;;
    esac
}

cmd_update_core() {
    local arch m tag ver target_name dl_url dl_sha cur_ver=""
    m=$(uname -m)
    case "$m" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) echo -e "${RED}❌ 不支持的架构: ${m}${PLAIN}"; return 1 ;;
    esac
    local list_json rel_json
    list_json=$(curl -fsSL --connect-timeout 15 --retry 3 "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20")
    rel_json=$(printf '%s' "$list_json" | jq -c '([.[] | select(.prerelease == true and .draft == false)][0]) // ([.[] | select(.draft == false)][0]) // empty')
    tag=$(printf '%s' "$rel_json" | jq -r '.tag_name // empty')
    ver="${tag#v}"
    [ -x "$SB_BIN" ] && cur_ver=$("$SB_BIN" version 2>/dev/null | awk '/^sing-box version/{print $3}' | head -n1 | tr -d '\r\n' || true)
    if [ -n "$cur_ver" ] && [ "$cur_ver" = "$ver" ]; then
        echo -e "${GREEN}✅ 当前已是最新测试版 sing-box v${cur_ver}${PLAIN}"
        return 0
    fi
    target_name="sing-box-${ver}-linux-${arch}.tar.gz"
    dl_url=$(printf '%s' "$rel_json" | jq -r --arg n "$target_name" '(.assets // [])[] | select(.name == $n) | .browser_download_url' | head -n1)
    dl_sha=$(printf '%s' "$rel_json" | jq -r --arg n "$target_name" '(.assets // [])[] | select(.name == $n) | (.digest // empty)' | head -n1 | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n')
    [ -n "$dl_url" ] || { echo -e "${RED}❌ 未找到安装包 ${target_name}${PLAIN}"; return 1; }

    local tmp_dir tar_file bin_found actual="" prev_bin="${SB_BIN}.prev.$$"
    tmp_dir=$(mktemp -d)
    tar_file="${tmp_dir}/sing-box.tar.gz"
    echo -e "${CYAN}>>> 正在下载 sing-box ${tag} (${target_name})...${PLAIN}"
    curl -fsSL --connect-timeout 15 --retry 3 "$dl_url" -o "$tar_file"
    if [[ "$dl_sha" =~ ^[0-9a-f]{64}$ ]]; then
        actual=$(compute_sha256 "$tar_file")
        if [ "$actual" != "$dl_sha" ]; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ SHA256 校验失败，已放弃升级！${PLAIN}"
            return 1
        fi
    fi
    tar -xzf "$tar_file" -C "$tmp_dir"
    bin_found=$(find "$tmp_dir" -type f -name sing-box | head -n1)
    install -m 755 "$bin_found" "${SB_BIN}.new"
    rm -rf "$tmp_dir"

    if [ -f "$SB_CONFIG" ] && ! "${SB_BIN}.new" check -c "$SB_CONFIG"; then
        rm -f "${SB_BIN}.new"
        echo -e "${RED}❌ 新版 sing-box 与当前配置不兼容，已保留旧版本！${PLAIN}"
        return 1
    fi
    [ -f "$SB_BIN" ] && cp -fp "$SB_BIN" "$prev_bin"
    mv -f "${SB_BIN}.new" "$SB_BIN"
    if is_systemd; then
        if ! systemctl restart sing-box.service; then
            echo -e "${RED}❌ 新内核启动失败，正在回滚...${PLAIN}"
            [ -f "$prev_bin" ] && mv -f "$prev_bin" "$SB_BIN" && systemctl restart sing-box.service || true
            return 1
        fi
    fi
    rm -f "$prev_bin"
    [ -f "$SB_META" ] && sed -i "s/^SB_VERSION=.*/SB_VERSION=$(printf '%q' "$ver")/" "$SB_META" 2>/dev/null || true
    echo -e "${GREEN}✅ sing-box 已升级至 v${ver}${PLAIN}"
}

cmd_update_script() {
    local tmp
    tmp=$(mktemp)
    echo -e "${CYAN}>>> 正在更新 sb 管理脚本...${PLAIN}"
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/singbox/sb_ctl.sh?_ts=$(date +%s)" -o "$tmp"; then
        rm -f "$tmp"
        echo -e "${RED}❌ 下载失败！${PLAIN}"
        return 1
    fi
    if ! bash -n "$tmp"; then
        rm -f "$tmp"
        echo -e "${RED}❌ 语法校验失败，已放弃覆盖！${PLAIN}"
        return 1
    fi
    install -m 755 "$tmp" "$SB_CTL"
    rm -f "$tmp"
    ln -sf "$SB_CTL" /usr/bin/sb 2>/dev/null || true
    echo -e "${GREEN}✅ sb 已更新至最新版！${PLAIN}"
}

cmd_uninstall() {
    local yes=0
    [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ] && yes=1
    if [ "$yes" -ne 1 ]; then
        local ans=""
        read -r -p "确认仅卸载 sing-box 与 sb？（不影响 Xray / WARP / 证书）[y/N]: " ans || return 0
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "已取消。"; return 0; }
    fi
    if is_systemd; then
        systemctl stop sing-box.service 2>/dev/null || true
        systemctl disable sing-box.service 2>/dev/null || true
        rm -f "$SB_UNIT"
        systemctl daemon-reload 2>/dev/null || true
    else
        pkill -x sing-box 2>/dev/null || true
    fi
    rm -rf "$SB_DIR" "$SB_BIN" "$SB_CTL" /usr/bin/sb
    echo -e "${GREEN}✅ sing-box 与 sb 已卸载干净（Xray / WARP / 证书完好保留）。${PLAIN}"
}

cmd_menu() {
    while true; do
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "${GREEN}        sing-box ShadowTLS v3 + SS-2022 管理控制台 (sb)             ${PLAIN}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "  1. 查看节点信息与链接 (sb info)"
        echo -e "  2. 查看 SIP002 链接 / Base64 订阅 (sb links / sb sub)"
        echo -e "  3. 查看服务状态 (sb status)"
        echo -e "  4. 导出 sing-box 客户端 JSON (sb client)"
        echo -e "  5. 导出 Mihomo / Clash Meta YAML (sb client mihomo)"
        echo -e "  6. 校验配置文件 (sb check)"
        echo -e "  7. 重启 sing-box (sb restart)"
        echo -e "  8. 查看实时日志 (sb log)"
        echo -e "  9. 升级 sing-box 测试版内核 (sb update-core)"
        echo -e " 10. 更新 sb 管理脚本 (sb update-script)"
        echo -e " 11. 仅卸载 sing-box 与 sb (sb uninstall)"
        echo -e "  0. 退出"
        echo -e "${BLUE}====================================================================${PLAIN}"
        read -r -p "请选择 [0-11]: " choice || exit 0
        case "$choice" in
            1) cmd_info ;;
            2) cmd_links; echo "--- Base64 订阅 ---"; cmd_sub ;;
            3) cmd_status ;;
            4) cmd_client singbox ;;
            5) cmd_client mihomo ;;
            6) "$SB_BIN" check -c "$SB_CONFIG" ;;
            7) is_systemd && systemctl restart sing-box.service && echo -e "${GREEN}✅ 已重启${PLAIN}" ;;
            8) is_systemd && journalctl -u sing-box.service -f -n 50 || true ;;
            9) cmd_update_core ;;
            10) cmd_update_script ;;
            11) cmd_uninstall; exit 0 ;;
            0) exit 0 ;;
            *) echo -e "${RED}输入无效${PLAIN}" ;;
        esac
    done
}

case "${1:-menu}" in
    status) cmd_status ;;
    info) cmd_info ;;
    links) cmd_links ;;
    sub) cmd_sub ;;
    client) shift; cmd_client "${1:-singbox}" ;;
    check) "$SB_BIN" check -c "$SB_CONFIG" ;;
    start) is_systemd && systemctl start sing-box.service ;;
    stop) is_systemd && systemctl stop sing-box.service ;;
    restart) is_systemd && systemctl restart sing-box.service && echo -e "${GREEN}✅ 已重启${PLAIN}" ;;
    log|logs) is_systemd && journalctl -u sing-box.service -f -n 50 || true ;;
    update-core) cmd_update_core ;;
    update-script) cmd_update_script ;;
    uninstall) shift; cmd_uninstall "${1:-}" ;;
    menu|"") cmd_menu ;;
    -h|--help|help)
        echo "用法: sb [info|links|sub|status|client|check|start|stop|restart|log|update-core|update-script|uninstall]"
        ;;
    *)
        echo -e "${RED}未知命令: $1${PLAIN}" >&2
        exit 1
        ;;
esac
