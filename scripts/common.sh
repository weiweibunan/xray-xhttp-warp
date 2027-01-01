#!/bin/bash
# ==============================================================================
# xray-xhttp-warp 公共安装函数库 (供安装向导与各子安装脚本复用)
# ==============================================================================

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
BLUE="\033[34m"
CYAN="\033[36m"
PLAIN="\033[0m"

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
XRAY_BIN="/usr/local/bin/xray"
XRAY_ASSET_DIR="/usr/local/share/xray"
XRAY_CONFIG="/etc/xray/config.json"
TUNNEL_CONF="/etc/xray/tunnel.conf"
TUNNEL_ENV="/etc/xray/tunnel.env"
ECH_CONF="/etc/xray/ech.conf"
HY2_HOP_CONF="/etc/xray/hy2_hop.conf"
HY2_HOP_SCRIPT="/etc/xray/hy2_hop_apply.sh"
HY2_HOP_UNIT="/etc/systemd/system/xray-hy2-hop.service"
HY2_HOP_DEFAULT_RANGE="20000-20999"
NFT_PORTS_CONF="${NFT_PORTS_CONF:-/etc/xray/nft_ports.conf}"
NFT_PORTS_SCRIPT="${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}"
NFT_PORTS_UNIT="${NFT_PORTS_UNIT:-/etc/systemd/system/xray-nft-ports.service}"
WARP_CACHE_FILE="${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}"
ECH_DEFAULT_OUTER_SNI="cloudflare-ech.com"
ECH_DEFAULT_CF_CONFIG="cloudflare-ech.com+https://dns.alidns.com/dns-query"

log_info() { echo -e "${CYAN}$*${PLAIN}"; }
log_ok()   { echo -e "${GREEN}$*${PLAIN}"; }
log_warn() { echo -e "${YELLOW}$*${PLAIN}"; }
log_err()  { echo -e "${RED}$*${PLAIN}" >&2; }

require_root() {
    if [ "${XM_TEST_NONROOT:-0}" != "1" ] && [ "${EUID:-1}" -ne 0 ] && [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
        log_err "❌ 请使用 root 权限执行此脚本！（提示：非 root 用户请先执行 'sudo -i'，或通过 install.sh 自动 sudo 提权运行）"
        exit 1
    fi
}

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

has_kernel_ipv6() {
    [ "${XM_ASSUME_KERNEL_IPV6:-0}" = "1" ] && return 0
    [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]
}

get_xray_listen_addr() {
    if has_kernel_ipv6; then
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

has_ipv4() {
    if [ "${XM_SKIP_IP_PRECHECK:-0}" != "1" ] && [ -d /proc/sys/net ] && command -v ip >/dev/null 2>&1; then
        local _a4="" _r4=""
        if _a4=$(ip -4 addr show scope global 2>/dev/null); then
            _r4=$(ip -4 route show default 2>/dev/null || true)
            if ! printf '%s\n' "$_a4" | grep -q 'inet ' && [ -z "$_r4" ]; then
                return 1
            fi
        fi
    fi
    local _u
    for _u in \
        "https://1.1.1.1/cdn-cgi/trace" \
        "https://www.cloudflare.com/cdn-cgi/trace" \
        "https://ipv4.icanhazip.com" \
        "https://api4.ipify.org"; do
        if curl -fsS4 --connect-timeout 2 --max-time 4 "$_u" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

has_ipv6() {
    has_kernel_ipv6 || return 1
    if [ "${XM_SKIP_IP_PRECHECK:-0}" != "1" ] && [ -d /proc/sys/net ] && command -v ip >/dev/null 2>&1; then
        local _a6="" _r6=""
        if _a6=$(ip -6 addr show scope global 2>/dev/null); then
            _r6=$(ip -6 route show default 2>/dev/null || true)
            if ! printf '%s\n' "$_a6" | grep -qiE 'inet6 [23][0-9a-f]{0,3}:' && [ -z "$_r6" ]; then
                return 1
            fi
        fi
    fi
    local _u
    for _u in \
        "https://[2606:4700:4700::1111]/cdn-cgi/trace" \
        "https://www.cloudflare.com/cdn-cgi/trace" \
        "https://ipv6.icanhazip.com" \
        "https://api6.ipify.org"; do
        if curl -fsS6 --connect-timeout 2 --max-time 4 "$_u" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

_CACHED_HOST_IP_STACK=""
detect_host_ip_stack() {
    case "${MIGRATE_IP_STACK:-auto}" in
        v4|ipv4|4)      echo "1 0"; return 0 ;;
        v6|ipv6|6)      echo "0 1"; return 0 ;;
        dual|v4v6|both) echo "1 1"; return 0 ;;
    esac
    if [ -n "$_CACHED_HOST_IP_STACK" ]; then
        echo "$_CACHED_HOST_IP_STACK"
        return 0
    fi
    local v4=0 v6=0
    has_ipv4 && v4=1
    has_ipv6 && v6=1
    if [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ]; then
        if command -v ip >/dev/null 2>&1; then
            if ip -4 route show default 2>/dev/null | grep -q . && ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
                v4=1
            fi
            if has_kernel_ipv6 && ip -6 route show default 2>/dev/null | grep -q . && ip -6 addr show scope global 2>/dev/null | grep -qiE 'inet6 [23][0-9a-f]{0,3}:'; then
                v6=1
            fi
        fi
        [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ] && v4=1
    fi
    _CACHED_HOST_IP_STACK="${v4} ${v6}"
    echo "$_CACHED_HOST_IP_STACK"
}

# 按宿主机 IPv4/IPv6 可达性自动选择/转换内置 WireGuard WARP Endpoint（保留用户自定义端口如 4500/500）
select_warp_wg_endpoint() {
    local ep4="${1:-162.159.192.1:2408}"
    local ep6="${2:-[2606:4700:d0::a29f:c001]:2408}"
    local saved="${3:-}"
    local v4=1 v6=0
    read -r v4 v6 <<< "$(detect_host_ip_stack)"

    if [ -n "$saved" ]; then
        local saved_is_v6=0 saved_is_v4=0 custom_port=""
        [[ "$saved" == \[* ]] && saved_is_v6=1
        [[ "$saved" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] && saved_is_v4=1
        custom_port="${saved##*:}"
        [[ "$custom_port" =~ ^[0-9]+$ ]] || custom_port="2408"

        if [ "$saved_is_v6" -eq 0 ] && [ "$saved_is_v4" -eq 0 ]; then
            printf '%s' "$saved"
            return 0
        elif [ "$saved_is_v6" -eq 1 ]; then
            if [ "$v6" -eq 1 ]; then
                printf '%s' "$saved"
                return 0
            elif [ "$v4" -eq 1 ]; then
                printf '%s:%s' "${ep4%:*}" "$custom_port"
                return 0
            fi
        else
            if [ "$v4" -eq 1 ]; then
                printf '%s' "$saved"
                return 0
            elif [ "$v6" -eq 1 ]; then
                printf '%s:%s' "${ep6%:*}" "$custom_port"
                return 0
            fi
        fi
    fi

    if [ "$v4" -eq 0 ] && [ "$v6" -eq 1 ]; then
        printf '%s' "$ep6"
    else
        printf '%s' "$ep4"
    fi
}

# 按宿主机实际可达的 IPv4/IPv6 协议栈动态生成 Xray dns.servers JSON 片段，
# 避免纯 IPv4 宿主机访问 IPv6 DoH（或纯 IPv6 宿主机访问 IPv4 DoH）在 DNS 回退时持续报 network is unreachable。
# 注意：dns.queryStrategy 需保持 UseIP，通过 IPv4 DoH 同样可正常查询目标域名的 AAAA (IPv6) 记录。
build_xray_dns_servers_json() {
    local indent="${1:-      }"
    local v4=0 v6=0 items=() i out=""
    read -r v4 v6 <<< "$(detect_host_ip_stack)"

    if [ "$v4" -eq 1 ]; then
        items+=('"https+local://1.1.1.1/dns-query"')
        items+=('"https+local://8.8.8.8/dns-query"')
    fi
    if [ "$v6" -eq 1 ]; then
        items+=('"https+local://[2606:4700:4700::1111]/dns-query"')
        items+=('"https+local://[2001:4860:4860::8888]/dns-query"')
    fi
    items+=('"localhost"')

    for i in "${!items[@]}"; do
        if [ "$i" -eq 0 ]; then
            out="${items[$i]}"
        else
            out="${out}"$'\n'"${indent}${items[$i]}"
        fi
        if [ "$i" -lt $((${#items[@]} - 1)) ]; then
            out="${out},"
        fi
    done
    printf '%s' "$out"
}

detect_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)
            ARCH_NAME="amd64"
            XRAY_PKG_FILE="Xray-linux-64.zip"
            CF_ARCH_NAME="amd64"
            ;;
        aarch64|arm64)
            ARCH_NAME="arm64"
            XRAY_PKG_FILE="Xray-linux-arm64-v8a.zip"
            CF_ARCH_NAME="arm64"
            ;;
        armv8l|armv7l|armv7)
            ARCH_NAME="arm"
            XRAY_PKG_FILE="Xray-linux-arm32-v7a.zip"
            CF_ARCH_NAME="arm"
            ;;
        armv6l)
            ARCH_NAME="arm"
            XRAY_PKG_FILE="Xray-linux-arm32-v6.zip"
            CF_ARCH_NAME="arm"
            ;;
        i386|i686)
            ARCH_NAME="386"
            XRAY_PKG_FILE="Xray-linux-32.zip"
            CF_ARCH_NAME="386"
            ;;
        *)
            log_err "❌ 不支持的 CPU 架构: $arch"
            return 1
            ;;
    esac
}

install_pkg() {
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$@"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "$@"
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache "$@"
    else
        log_err "❌ 未检测到支持的包管理器 (apt-get/dnf/yum/apk)，请手动安装依赖: $*"
        return 1
    fi
}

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

fetch_to_file() {
    local dest="$1"
    shift
    local url fetch_url
    for url in "$@"; do
        [ -z "$url" ] && continue
        fetch_url="$url"
        if [[ "$fetch_url" == *"raw.githubusercontent.com"* ]] && [[ "$fetch_url" != *"?"* ]]; then
            fetch_url="${fetch_url}?_ts=$(date +%s)"
        fi
        if curl -fsSL --connect-timeout 15 --retry 3 "$fetch_url" -o "$dest"; then
            return 0
        fi
    done
    return 1
}

install_xray_core() {
    detect_arch || return 1
    local tmp_dir zip_file dgst_file expected actual
    tmp_dir=$(mktemp -d)
    zip_file="${tmp_dir}/${XRAY_PKG_FILE}"
    dgst_file="${zip_file}.dgst"

    local base_url="https://github.com/XTLS/Xray-core/releases/latest/download"
    if ! fetch_to_file "$zip_file" "${base_url}/${XRAY_PKG_FILE}"; then
        rm -rf "$tmp_dir"
        log_err "❌ 下载 Xray 内核失败！"
        return 1
    fi

    if fetch_to_file "$dgst_file" "${base_url}/${XRAY_PKG_FILE}.dgst"; then
        expected=$(awk -F'= *' '/^SHA2-256=/{print tolower($2)}' "$dgst_file" | tr -d ' \r\n')
        actual=$(compute_sha256 "$zip_file")
        if [ -n "$expected" ] && [ -n "$actual" ] && [ "$expected" != "$actual" ]; then
            rm -rf "$tmp_dir"
            log_err "❌ Xray 安装包 SHA256 校验失败 (期望: $expected, 实际: $actual)！"
            return 1
        fi
    fi

    if ! unzip -qo "$zip_file" xray -d "$tmp_dir"; then
        rm -rf "$tmp_dir"
        log_err "❌ 解压 Xray 安装包失败！"
        return 1
    fi

    mkdir -p /usr/local/bin /etc/xray "$XRAY_ASSET_DIR"
    install -m 755 "${tmp_dir}/xray" "$XRAY_BIN"
    rm -rf "$tmp_dir"
}

ensure_dat() {
    local force="${1:-}"
    mkdir -p "$XRAY_ASSET_DIR"
    log_info ">>> 规则库来源: https://github.com/Loyalsoldier/v2ray-rules-dat"
    local file target tmp_dir tmp_file sum_file expected actual size
    for file in geosite.dat geoip.dat; do
        target="${XRAY_ASSET_DIR}/${file}"
        tmp_dir=$(mktemp -d)
        tmp_file="${tmp_dir}/${file}"
        sum_file="${tmp_dir}/${file}.sha256sum"
        expected=""

        local gh_url="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/${file}"
        local cdn_url="https://fastly.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/${file}"

        if fetch_to_file "$sum_file" "${gh_url}.sha256sum" "${cdn_url}.sha256sum"; then
            expected=$(awk '{print tolower($1)}' "$sum_file" | tr -d ' \r\n')
        fi

        if [ "$force" != "force" ] && [ -s "$target" ] && [ -n "$expected" ]; then
            actual=$(compute_sha256 "$target")
            if [ "$actual" = "$expected" ]; then
                rm -rf "$tmp_dir"
                log_ok "✅ ${file} 已是最新版本，跳过下载。"
                continue
            fi
        elif [ "$force" != "force" ] && [ -s "$target" ] && [ -z "$expected" ]; then
            size=$(wc -c < "$target" 2>/dev/null || echo 0)
            if [ "$size" -ge 1000000 ]; then
                rm -rf "$tmp_dir"
                continue
            fi
        fi

        if ! fetch_to_file "$tmp_file" "$gh_url" "$cdn_url"; then
            rm -rf "$tmp_dir"
            if [ -s "$target" ]; then
                log_warn "⚠️ 更新 ${file} 失败，保留现有规则库。"
                continue
            fi
            log_err "❌ 下载 ${file} 失败！"
            return 1
        fi

        if [ -n "$expected" ]; then
            actual=$(compute_sha256 "$tmp_file")
            if [ -n "$actual" ] && [ "$actual" != "$expected" ]; then
                rm -rf "$tmp_dir"
                log_err "❌ ${file} SHA256 校验失败，已放弃覆盖！"
                return 1
            fi
        else
            size=$(wc -c < "$tmp_file" 2>/dev/null || echo 0)
            if [ "$size" -lt 500000 ]; then
                rm -rf "$tmp_dir"
                log_err "❌ ${file} 文件异常过小 (${size} bytes)，已放弃覆盖！"
                return 1
            fi
        fi

        chmod 644 "$tmp_file" 2>/dev/null || true
        mv -f "$tmp_file" "$target"
        chmod 644 "$target" 2>/dev/null || true
        rm -f "/usr/local/bin/${file}" "/etc/xray/${file}"
        rm -rf "$tmp_dir"
    done
}

install_cloudflared() {
    detect_arch || return 1
    local cf_bin="/usr/local/bin/cloudflared"
    local asset_name="cloudflared-linux-${CF_ARCH_NAME}"
    local api_json="" latest_tag="" cf_url="" exp_html=""
    local tmp_cf="" expected="" actual="" sz=0

    api_json=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null || true)
    if [ -n "$api_json" ]; then
        if command -v jq >/dev/null 2>&1; then
            latest_tag=$(printf '%s' "$api_json" | jq -r '.tag_name // empty' 2>/dev/null | tr -d ' \r\n' | head -n1 || true)
            expected=$(printf '%s' "$api_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' 2>/dev/null \
                | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n' | head -n1 || true)
        else
            latest_tag=$(printf '%s' "$api_json" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 | tr -d ' \r\n' || true)
        fi
    fi
    if [ -z "$latest_tag" ]; then
        latest_tag=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 10 "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null \
            | sed -nE 's#.*/tag/([^/?#[:space:]]+).*#\1#p' | tr -d ' \r\n' | head -n1 || true)
    fi

    if [ -n "$latest_tag" ]; then
        cf_url="https://github.com/cloudflare/cloudflared/releases/download/${latest_tag}/${asset_name}"
    else
        cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/${asset_name}"
    fi

    mkdir -p "$(dirname "$cf_bin")"
    tmp_cf=$(umask 077 && mktemp "${cf_bin}.tmp.XXXXXX")
    if ! fetch_to_file "$tmp_cf" "$cf_url"; then
        rm -f "$tmp_cf"
        log_err "❌ 下载 cloudflared 失败！"
        return 1
    fi

    if [ -z "$expected" ] && [ -n "$latest_tag" ]; then
        exp_html=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://github.com/cloudflare/cloudflared/releases/expanded_assets/${latest_tag}" 2>/dev/null || true)
        if [ -n "$exp_html" ]; then
            expected=$(printf '%s\n' "$exp_html" | tr '\r\n' ' ' | grep -oE "${asset_name}[^<]{0,600}sha256:[0-9a-fA-F]{64}|sha256:[0-9a-fA-F]{64}[^<]{0,600}${asset_name}" \
                | grep -oE 'sha256:[0-9a-fA-F]{64}' | head -n1 | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' || true)
        fi
    fi
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || expected=""

    actual=$(compute_sha256 "$tmp_cf")
    if [ -z "$actual" ]; then
        rm -f "$tmp_cf"
        log_err "❌ 当前环境缺少 SHA256 校验工具 (sha256sum/shasum/openssl)，已拒绝安装未校验的 cloudflared！"
        return 1
    fi

    if [ -n "$expected" ]; then
        if [ "$expected" != "$actual" ]; then
            rm -f "$tmp_cf"
            log_err "❌ cloudflared SHA256 校验失败 (期望: $expected, 实际: $actual)！"
            return 1
        fi
    else
        sz=$(wc -c < "$tmp_cf" 2>/dev/null || echo 0)
        if [ "$sz" -lt 10000000 ]; then
            rm -f "$tmp_cf"
            log_err "❌ cloudflared 文件大小异常 (${sz} bytes)！"
            return 1
        fi
        log_warn "⚠️ 未能从 GitHub 获取 cloudflared 官方 SHA256 摘要（可能受 API 限流影响），已完成文件大小 (${sz} bytes) 与本地哈希 (${actual}) 核验。"
    fi

    chmod 755 "$tmp_cf"
    if ! "$tmp_cf" --version >/dev/null 2>&1; then
        rm -f "$tmp_cf"
        log_err "❌ cloudflared 二进制可执行性校验失败！"
        return 1
    fi
    mv -f "$tmp_cf" "$cf_bin"
}

is_valid_cf_tunnel_domain() {
    local dom="${1:-}"
    [ -n "$dom" ] && [ "${#dom}" -le 253 ] || return 1
    [[ "$dom" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]
}

normalize_cf_ip_version_arg() {
    local raw
    raw=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    case "$raw" in
        ""|auto|default) echo "auto" ;;
        4|v4|ipv4)       echo "4" ;;
        6|v6|ipv6)       echo "6" ;;
        *)               return 1 ;;
    esac
}

normalize_cf_cdn_endpoints() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '\r\n"'\''')
    local trimmed
    trimmed=$(printf '%s' "$raw" | tr -d ' \t')
    case "$(printf '%s' "$trimmed" | tr '[:upper:]' '[:lower:]')" in
        ""|default|reset|none|off)
            printf '%s' ""
            return 0
            ;;
    esac

    local normalized="" item host="" port=""
    local IFS=','
    raw=$(printf '%s' "$raw" | tr '; ' ',,')
    for item in $raw; do
        item=$(printf '%s' "$item" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s#^https?://##; s#/.*$##')
        [ -z "$item" ] && continue
        [[ "$item" =~ ^[][A-Za-z0-9.:-]+$ ]] || return 1
        host=""
        port=""
        if [[ "$item" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]+))?$ ]]; then
            host="[${BASH_REMATCH[1]}]"
            port="${BASH_REMATCH[3]:-}"
        elif [[ "$item" == *:*:* ]]; then
            [[ "$item" =~ ^[0-9a-fA-F:]+$ ]] || return 1
            host="[${item}]"
        elif [[ "$item" =~ ^([^:]+):([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        else
            host="$item"
        fi

        if [[ "$host" != \[*\] ]]; then
            if [[ ! "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && ! is_valid_cf_tunnel_domain "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"; then
                return 1
            fi
            host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
        else
            host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
        fi

        if [ -n "$port" ]; then
            if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
                return 1
            fi
            item="${host}:${port}"
        else
            item="${host}"
        fi
        normalized="${normalized:+${normalized},}${item}"
    done
    [ -n "$normalized" ] || return 1
    printf '%s' "$normalized"
}

detect_cf_edge_ip_version() {
    local v4=1 v6=0
    if declare -F detect_host_ip_stack >/dev/null 2>&1; then
        read -r v4 v6 <<< "$(detect_host_ip_stack)"
    elif declare -F xm_detect_host_ip_stack >/dev/null 2>&1; then
        read -r v4 v6 <<< "$(xm_detect_host_ip_stack)"
    fi
    if [ "$v4" -eq 1 ] && [ "$v6" -eq 0 ]; then
        echo "4"
    elif [ "$v4" -eq 0 ] && [ "$v6" -eq 1 ]; then
        echo "6"
    else
        echo "auto"
    fi
}

cf_effective_edge_ip_version() {
    local pref="${1:-${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-${CF_TUNNEL_IP_VERSION:-auto}}}}"
    case "$pref" in
        4|v4|ipv4) echo "4" ;;
        6|v6|ipv6) echo "6" ;;
        *) detect_cf_edge_ip_version ;;
    esac
}

cf_effective_cli_protocol() {
    local p="${1:-${CF_PROTO:-${CF_TUNNEL_PROTOCOL:-auto}}}"
    local m="${2:-${CF_PROTO_MODE:-${CF_TUNNEL_PROTO_MODE:-auto}}}"
    if [ "$m" = "manual" ]; then
        case "$p" in
            http2|quic|auto) echo "$p" ;;
            *) echo "auto" ;;
        esac
    else
        case "$p" in
            http2) echo "http2" ;;
            *) echo "auto" ;;
        esac
    fi
}

is_cloudflared_running() {
    if is_systemd; then
        systemctl is-active --quiet cloudflared 2>/dev/null
        return $?
    fi
    if ps -eo stat=,comm= >/dev/null 2>&1; then
        ps -eo stat=,comm= 2>/dev/null | awk '$1 !~ /^Z/ && $2 == "cloudflared" {found=1} END{exit !found}'
        return $?
    fi
    pgrep -x cloudflared >/dev/null 2>&1
}

is_xm_managed_cloudflared_unit() {
    [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null
}

read_saved_cf_tunnel_token() {
    local tok=""
    if [ -f "$TUNNEL_ENV" ]; then
        tok=$(grep -E '^TUNNEL_TOKEN=' "$TUNNEL_ENV" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if [ -z "$tok" ] && [ -f "$TUNNEL_CONF" ]; then
        tok=$(grep -E '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    printf '%s' "$tok"
}

normalize_and_validate_cf_tunnel_token() {
    local raw="${1:-}" tok="" pad_mod decoded="" sec_b64=""
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    # 支持用户直接粘贴整条 "sudo cloudflared service install eyJh..." 命令，自动提取 eyJ 开头 Token
    if [[ "$raw" =~ (eyJ[A-Za-z0-9+/=_-]{20,}) ]]; then
        tok="${BASH_REMATCH[1]}"
    else
        tok=$(printf '%s' "$raw" | sed -E 's/^[[:space:]"'\'']+//; s/[[:space:]"'\'']+$//')
    fi
    [ -n "$tok" ] || return 1
    [[ "$tok" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
    # cloudflared ParseToken 使用严格标准 Base64 (StdEncoding)，自动转换 URL-safe 字符并补齐 '=' padding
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
        printf '%s' "$decoded" | jq -e '
            type == "object"
            and ((.a | type) == "string") and ((.a | length) > 0)
            and ((.t | type) == "string") and (.t | test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
            and ((.s | type) == "string") and ((.s | length) >= 16)
        ' >/dev/null 2>&1 || return 1
        sec_b64=$(printf '%s' "$decoded" | jq -r '.s' 2>/dev/null || true)
    else
        printf '%s' "$decoded" | grep -qE '"a"[[:space:]]*:[[:space:]]*"[^"]+"' || return 1
        printf '%s' "$decoded" | grep -qE '"t"[[:space:]]*:[[:space:]]*"[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}"' || return 1
        sec_b64=$(printf '%s' "$decoded" | grep -oE '"s"[[:space:]]*:[[:space:]]*"[A-Za-z0-9+/=_-]{16,}"' | head -n1 | cut -d'"' -f4 || true)
        [ -n "$sec_b64" ] || return 1
    fi
    decode_base64_str "$sec_b64" >/dev/null 2>&1 || return 1
    printf '%s' "$tok"
    return 0
}

decode_cf_tunnel_id() {
    local tok="" decoded="" tid=""
    tok=$(normalize_and_validate_cf_tunnel_token "${1:-}") || return 1
    decoded=$(printf '%s' "$tok" | base64 -d 2>/dev/null || { command -v openssl >/dev/null 2>&1 && printf '%s' "$tok" | openssl base64 -d -A 2>/dev/null; } || true)
    [ -n "$decoded" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        tid=$(printf '%s' "$decoded" | jq -r '.t // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n')
    else
        tid=$(printf '%s' "$decoded" | grep -oE '"t"[[:space:]]*:[[:space:]]*"[0-9a-fA-F-]{36}"' | head -n1 | cut -d'"' -f4 | tr '[:upper:]' '[:lower:]')
    fi
    [[ "$tid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
    printf '%s' "$tid"
}

write_tunnel_conf_and_env_common() {
    local token="$1"
    local domain="$2"
    local port="$3"
    local tmode="${4:-0}"
    local enabled="${5:-1}"
    local warp="${6:-1}"
    local proto="${7:-auto}"
    local proto_mode="${8:-auto}"
    local ip_ver="${9:-auto}"
    local mport="${10:-43121}"
    local cdn_eps="${11:-}"

    case "$proto" in http2|quic|auto) ;; *) proto="auto" ;; esac
    case "$proto_mode" in manual|auto) ;; *) proto_mode="auto" ;; esac
    case "$ip_ver" in 4|6|auto) ;; *) ip_ver="auto" ;; esac
    [[ "$mport" =~ ^[0-9]+$ ]] && [ "$mport" -ge 1024 ] && [ "$mport" -le 65535 ] || mport="43121"

    mkdir -p "$(dirname "$TUNNEL_CONF")" "$(dirname "$TUNNEL_ENV")"
    local tmp_conf tmp_env
    tmp_conf=$(mktemp "${TUNNEL_CONF}.XXXXXX")
    cat > "$tmp_conf" << EOF
TUNNEL_MODE="${tmode}"
CF_TUNNEL_ENABLED="${enabled}"
WARP_ENABLED="${warp}"
CF_TUNNEL_DOMAIN="${domain}"
CF_LOCAL_PORT="${port}"
CF_TUNNEL_PROTOCOL="${proto}"
CF_TUNNEL_PROTO_MODE="${proto_mode}"
CF_TUNNEL_IP_VERSION="${ip_ver}"
CF_METRICS_PORT="${mport}"
CF_CDN_ENDPOINTS="${cdn_eps}"
EOF
    chmod 644 "$tmp_conf"
    mv -f "$tmp_conf" "$TUNNEL_CONF"

    (
        umask 077
        tmp_env=$(mktemp "${TUNNEL_ENV}.XXXXXX")
        printf 'TUNNEL_TOKEN=%s\n' "$token" > "$tmp_env"
        chmod 600 "$tmp_env"
        mv -f "$tmp_env" "$TUNNEL_ENV"
    )
}

load_saved_tunnel_params() {
    local default_port="${1:-8080}"
    CF_TOKEN=""
    CF_DOMAIN=""
    LOCAL_PORT=""
    CF_PROTO=""
    CF_PROTO_MODE=""
    CF_PROTO_CHOICE="auto_bench"
    CF_IP_VERSION="auto"
    CF_METRICS_PORT="43121"
    CF_CDN_ENDPOINTS=""

    CF_TOKEN=$(read_saved_cf_tunnel_token)
    if [ -f "$TUNNEL_CONF" ]; then
        CF_DOMAIN=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        LOCAL_PORT=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_PROTO=$(grep -E '^CF_TUNNEL_PROTOCOL=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_PROTO_MODE=$(grep -E '^CF_TUNNEL_PROTO_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_IP_VERSION=$(grep -E '^CF_TUNNEL_IP_VERSION=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_METRICS_PORT=$(grep -E '^CF_METRICS_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_CDN_ENDPOINTS=$(grep -E '^CF_CDN_ENDPOINTS=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"'\r\n" || true)
    fi
    if [ -f /etc/systemd/system/cloudflared.service ]; then
        if [ -z "$CF_PROTO" ]; then
            CF_PROTO=$(sed -nE 's/.*--protocol[=[:space:]]+(http2|quic|auto).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1 || true)
        fi
        if [ -z "$CF_IP_VERSION" ]; then
            CF_IP_VERSION=$(sed -nE 's/.*--edge-ip-version[=[:space:]]+(4|6|auto).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1 || true)
        fi
        if [ -z "$CF_METRICS_PORT" ]; then
            CF_METRICS_PORT=$(sed -nE 's/.*--metrics[=[:space:]]+127\.0\.0\.1:([0-9]+).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1 || true)
        fi
    fi
    case "$CF_IP_VERSION" in 4|6|auto) ;; *) CF_IP_VERSION="auto" ;; esac
    [[ "$CF_METRICS_PORT" =~ ^[0-9]+$ ]] && [ "$CF_METRICS_PORT" -ge 1024 ] && [ "$CF_METRICS_PORT" -le 65535 ] || CF_METRICS_PORT="43121"
    if [ -n "$CF_CDN_ENDPOINTS" ]; then
        CF_CDN_ENDPOINTS=$(normalize_cf_cdn_endpoints "$CF_CDN_ENDPOINTS" 2>/dev/null || printf '%s' "")
    fi
    case "$CF_PROTO" in
        http2|quic)
            [ "$CF_PROTO_MODE" = "manual" ] || CF_PROTO_MODE="auto"
            CF_PROTO_CHOICE="keep"
            ;;
        auto)
            if [ "$CF_PROTO_MODE" = "manual" ]; then
                CF_PROTO_CHOICE="keep"
            else
                CF_PROTO_CHOICE="auto_bench"
            fi
            ;;
        *)
            CF_PROTO=""
            CF_PROTO_MODE="auto"
            CF_PROTO_CHOICE="auto_bench"
            ;;
    esac
    if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
        local cfg_port
        cfg_port=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-tunnel-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
        [ -n "$cfg_port" ] && LOCAL_PORT="$cfg_port"
    fi
    [ -z "$LOCAL_PORT" ] && LOCAL_PORT="$default_port"

    local norm_tok=""
    if norm_tok=$(normalize_and_validate_cf_tunnel_token "$CF_TOKEN"); then
        CF_TOKEN="$norm_tok"
    else
        return 1
    fi
    is_valid_cf_tunnel_domain "$CF_DOMAIN" || return 1
    [[ "$LOCAL_PORT" =~ ^[0-9]+$ ]] && [ "$LOCAL_PORT" -ge 1 ] && [ "$LOCAL_PORT" -le 65535 ] || return 1
    return 0
}

normalize_cf_tunnel_proto_arg() {
    local raw
    raw=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    case "$raw" in
        1|auto|bench|benchmark|test) echo "auto_bench" ;;
        2|http2|h2|tcp)              echo "http2" ;;
        3|quic|h3|udp)               echo "quic" ;;
        4|default|cf-auto)           echo "cf_auto" ;;
        *)                           return 1 ;;
    esac
}

prompt_tunnel_params() {
    local default_port="${1:-8080}"
    local def_token="" def_domain="" def_port="" def_proto="" def_mode="" def_tid=""
    def_token=$(read_saved_cf_tunnel_token)
    if [ -f "$TUNNEL_CONF" ]; then
        def_domain=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        def_port=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        def_proto=$(grep -E '^CF_TUNNEL_PROTOCOL=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        def_mode=$(grep -E '^CF_TUNNEL_PROTO_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_IP_VERSION=$(grep -E '^CF_TUNNEL_IP_VERSION=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_METRICS_PORT=$(grep -E '^CF_METRICS_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_CDN_ENDPOINTS=$(grep -E '^CF_CDN_ENDPOINTS=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"'\r\n" || true)
    fi
    case "${CF_IP_VERSION:-}" in 4|6|auto) ;; *) CF_IP_VERSION="auto" ;; esac
    [[ "${CF_METRICS_PORT:-}" =~ ^[0-9]+$ ]] && [ "$CF_METRICS_PORT" -ge 1024 ] && [ "$CF_METRICS_PORT" -le 65535 ] || CF_METRICS_PORT="43121"
    [ -n "$def_port" ] && default_port="$def_port"
    if [ -n "$def_token" ]; then
        def_tid=$(decode_cf_tunnel_id "$def_token" 2>/dev/null || true)
    fi

    local input_token input_domain input_port
    while true; do
        if [ -n "$def_token" ]; then
            if [ -n "$def_tid" ]; then
                read_tty -r -p "请输入 Cloudflare Tunnel Token [回车保持现有 TunnelID=${def_tid}]: " input_token || return 1
            else
                read_tty -r -p "请输入 Cloudflare Tunnel Token [回车保持现有]: " input_token || return 1
            fi
            [ -z "$input_token" ] && input_token="$def_token"
        else
            read_tty -r -p "请输入 Cloudflare Tunnel Token (隧道密钥): " input_token || return 1
        fi
        CF_TOKEN=$(printf '%s' "$input_token" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        local norm_tok=""
        if [ -z "$CF_TOKEN" ]; then
            log_err "❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！"
        elif norm_tok=$(normalize_and_validate_cf_tunnel_token "$CF_TOKEN"); then
            CF_TOKEN="$norm_tok"
            break
        else
            log_err "❌ Tunnel Token 无效！（注意：不要填成 Cloudflare DNS API Token 或隧道 UUID；请复制 Zero Trust -> Networks -> Tunnels -> Configure 中以 eyJh 开头的完整隧道 Token，也可直接粘贴整条 cloudflared service install 命令）"
        fi
    done

    while true; do
        if [ -n "$def_domain" ]; then
            read_tty -r -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com) [回车保持现有: ${def_domain}]: " input_domain || return 1
            [ -z "$input_domain" ] && input_domain="$def_domain"
        else
            read_tty -r -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com): " input_domain || return 1
        fi
        CF_DOMAIN=$(printf '%s' "$input_domain" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//' | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
        if [ -z "$CF_DOMAIN" ]; then
            log_err "❌ 域名不能为空！"
        elif ! is_valid_cf_tunnel_domain "$CF_DOMAIN"; then
            log_err "❌ 域名格式无效 (${CF_DOMAIN})，请输入合法域名（禁止填写纯 IPv4/IPv6 地址）！"
        else
            break
        fi
    done

    while true; do
        read_tty -r -p "请输入本地 Xray 隧道监听端口 [默认 ${default_port}]: " input_port || return 1
        if [ -z "$input_port" ]; then
            LOCAL_PORT="$default_port"
            break
        fi
        input_port=$(printf '%s' "$input_port" | tr -d ' \t\r\n')
        if [[ "$input_port" =~ ^[0-9]+$ ]] && [ "$input_port" -ge 1 ] && [ "$input_port" -le 65535 ]; then
            LOCAL_PORT="$input_port"
            break
        fi
        log_err "❌ 端口必须是 1-65535 之间的数字！"
    done

    echo -e "\n${CYAN}请选择 cloudflared 隧道传输协议:${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 自动实测对比 H2 (http2) 与 H3 (quic)，哪个更快选哪个 ${GREEN}[默认推荐]${PLAIN}"
    echo -e "  ${GREEN}2.${PLAIN} 手动指定 ${CYAN}http2${PLAIN} (H2 / TCP 7844，复用系统内核 TCP BBR，低 CPU 抗 UDP 限速)"
    echo -e "  ${GREEN}3.${PLAIN} 手动指定 ${CYAN}quic${PLAIN}  (H3 / UDP 7844，无 TCP 队头阻塞)"
    echo -e "  ${GREEN}4.${PLAIN} 使用 cloudflared 原生默认 (${CYAN}auto${PLAIN}，QUIC 优先并支持运行期自动回退 H2)"
    local input_proto="" has_saved_proto=0
    case "$def_proto" in
        http2|quic) has_saved_proto=1 ;;
        auto) [ "$def_mode" = "manual" ] && has_saved_proto=1 ;;
    esac
    while true; do
        if [ "$has_saved_proto" -eq 1 ]; then
            read_tty -r -p "请输入选项 [1-4，直接回车保持当前 ${def_proto} (${def_mode:-auto})]: " input_proto || return 1
            if [ -z "$input_proto" ]; then
                CF_PROTO="$def_proto"
                CF_PROTO_MODE="${def_mode:-auto}"
                CF_PROTO_CHOICE="keep"
                break
            fi
        else
            read_tty -r -p "请输入选项 [1-4，回车默认 1]: " input_proto || return 1
            [ -z "$input_proto" ] && input_proto="1"
        fi
        if CF_PROTO_CHOICE=$(normalize_cf_tunnel_proto_arg "$input_proto"); then
            break
        fi
        log_err "❌ 输入无效，请输入 1、2、3 或 4！"
    done
}

_CF_COMMON_PROBE_PIDS=()
_CF_COMMON_PROBE_LOGS=()
_CF_BENCH_HANDOFF_PID=""
_CF_BENCH_HANDOFF_LOG=""

_cf_common_now_ms() {
    local t
    t=$(date +%s%3N 2>/dev/null || true)
    if [[ "$t" =~ ^[0-9]+$ ]]; then
        echo "$t"
    else
        echo "$(( $(date +%s) * 1000 ))"
    fi
}

_cf_common_list_listening_tcp_ports() {
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | awk '{print $4}'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | awk '{print $4}'
    elif [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        LC_ALL=C awk '
            function hex2dec(h,   i, v, c) {
                h = toupper(h); v = 0
                for (i = 1; i <= length(h); i++) {
                    c = index("0123456789ABCDEF", substr(h, i, 1))
                    if (c == 0) return -1
                    v = v * 16 + (c - 1)
                }
                return v
            }
            FNR > 1 && toupper($4) == "0A" {
                n = split($2, a, ":")
                p = hex2dec(a[n])
                if (p > 0) printf "127.0.0.1:%d\n", p
            }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null || true
    fi
}

_cf_common_pick_metrics_port() {
    local exclude=" ${1:-} ${CF_METRICS_PORT:-43121} "
    local snap p
    snap=$(_cf_common_list_listening_tcp_ports)
    for p in $(seq 43122 43240); do
        case "$exclude" in *" ${p} "*|*",${p},"*|*" ${p},"*|*",${p} "*) continue ;; esac
        if [ -n "$snap" ] && printf '%s\n' "$snap" | grep -qE "[:.]${p}$"; then
            continue
        fi
        echo "$p"
        return 0
    done
    echo "43239"
}

pick_free_cf_metrics_port_common() {
    local preferred="${1:-43121}" p line=""
    [[ "$preferred" =~ ^[0-9]+$ ]] && [ "$preferred" -ge 1024 ] && [ "$preferred" -le 65535 ] || preferred="43121"
    for p in "$preferred" $(seq 43121 43199); do
        if command -v ss >/dev/null 2>&1; then
            line=$(ss -tlnp 2>/dev/null | grep -E ":${p}[[:space:]]" || true)
            if [ -z "$line" ] || printf '%s\n' "$line" | grep -qE '"cloudflared"|[0-9]+/cloudflared'; then
                echo "$p"
                return 0
            fi
        elif command -v netstat >/dev/null 2>&1; then
            line=$(netstat -tlnp 2>/dev/null | grep -E ":${p}[[:space:]]" || true)
            if [ -z "$line" ] || printf '%s\n' "$line" | grep -qE '"cloudflared"|[0-9]+/cloudflared'; then
                echo "$p"
                return 0
            fi
        elif ! check_port_conflict tcp "$p" >/dev/null 2>&1; then
            echo "$p"
            return 0
        fi
    done
    echo "$preferred"
}

_cf_common_kill_pid() {
    local p="${1:-}" _k
    [ -n "$p" ] || return 0
    kill "$p" 2>/dev/null || true
    for _k in $(seq 1 20); do
        kill -0 "$p" 2>/dev/null || break
        sleep 0.05
    done
    kill -9 "$p" 2>/dev/null || true
    return 0
}

cleanup_cf_bench_handoff_probe() {
    if [ -n "${_CF_BENCH_HANDOFF_PID:-}" ]; then
        _cf_common_kill_pid "$_CF_BENCH_HANDOFF_PID"
        _CF_BENCH_HANDOFF_PID=""
    fi
    if [ -n "${_CF_BENCH_HANDOFF_LOG:-}" ]; then
        rm -f "$_CF_BENCH_HANDOFF_LOG"
        _CF_BENCH_HANDOFF_LOG=""
    fi
    local _p _l
    for _p in "${_CF_COMMON_PROBE_PIDS[@]:-}"; do
        [ -n "$_p" ] && _cf_common_kill_pid "$_p"
    done
    for _l in "${_CF_COMMON_PROBE_LOGS[@]:-}"; do
        [ -n "$_l" ] && rm -f "$_l"
    done
    _CF_COMMON_PROBE_PIDS=()
    _CF_COMMON_PROBE_LOGS=()
    rm -f /etc/xray/.cf_maint.lock 2>/dev/null || true
    return 0
}

_cf_common_stop_existing_except() {
    local keep_pid="${1:-}"
    if is_systemd; then
        systemctl stop cloudflared >/dev/null 2>&1 || true
    else
        local p pids=""
        if ps -eo pid=,stat=,comm= >/dev/null 2>&1; then
            pids=$(ps -eo pid=,stat=,comm= 2>/dev/null | awk '$2 !~ /^Z/ && $3 == "cloudflared" {print $1}')
        elif command -v pgrep >/dev/null 2>&1; then
            pids=$(pgrep -x cloudflared 2>/dev/null || true)
        fi
        for p in $pids; do
            if [ -n "$keep_pid" ] && [ "$p" = "$keep_pid" ]; then
                continue
            fi
            _cf_common_kill_pid "$p"
        done
    fi
    return 0
}

_cf_common_prewarm_dns() {
    local domain="${1:-}" h
    for h in region1.v2.argotunnel.com region2.v2.argotunnel.com "$domain"; do
        [ -n "$h" ] || continue
        if command -v getent >/dev/null 2>&1; then
            getent ahosts "$h" >/dev/null 2>&1 || true
        else
            curl -sI --connect-timeout 1 --max-time 1 "https://${h}" >/dev/null 2>&1 || true
        fi
    done
}

_cf_common_build_probe_resolve_args() {
    local domain="${1:-}"
    _CF_PROBE_CURL_ARGS=()
    [ -n "$domain" ] || return 0

    local local_ips=" 127.0.0.1 127.0.1.1 ::1 0.0.0.0 :: "
    if command -v ip >/dev/null 2>&1; then
        local _if_ips
        _if_ips=$(ip -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print tolower($4)}' | tr '\n' ' ')
        local_ips="${local_ips}${_if_ips} "
    fi

    local resolved="" bypass_needed=0 rip=""
    if command -v getent >/dev/null 2>&1; then
        resolved=$(getent ahosts "$domain" 2>/dev/null | awk '{print tolower($1)}' | sort -u || true)
    elif [ -r /etc/hosts ]; then
        resolved=$(awk -v d="$domain" '!/^[[:space:]]*#/ && NF >= 2 {for (i=2;i<=NF;i++) if (tolower($i)==tolower(d)) print tolower($1)}' /etc/hosts 2>/dev/null || true)
    fi

    for rip in $resolved; do
        case "$rip" in
            127.*|0.*|::1|::|fe80:*)
                bypass_needed=1
                break
                ;;
        esac
        case "$local_ips" in
            *" ${rip} "*)
                bypass_needed=1
                break
                ;;
        esac
    done

    if [ "$bypass_needed" -eq 1 ]; then
        local hv4=1 hv6=0 edge_ip="" cand=""
        read -r hv4 hv6 <<< "$(detect_host_ip_stack)"
        if command -v getent >/dev/null 2>&1; then
            for cand in $(getent ahosts www.cloudflare.com 2>/dev/null | awk '{print tolower($1)}' || true); do
                case "$local_ips" in *" ${cand} "*) continue ;; esac
                if [ "$hv4" -eq 1 ] && [[ "$cand" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$cand" != 127.* ]]; then
                    edge_ip="$cand"
                    break
                elif [ "$hv4" -eq 0 ] && [ "$hv6" -eq 1 ] && [[ "$cand" == *:* ]] && [[ "$cand" != ::1 ]] && [[ "$cand" != fe80:* ]]; then
                    edge_ip="$cand"
                    break
                fi
            done
        fi
        if [ -z "$edge_ip" ]; then
            if [ "$hv4" -eq 0 ] && [ "$hv6" -eq 1 ]; then
                edge_ip="2606:4700::6810:84e5"
            else
                edge_ip="104.16.132.229"
            fi
        fi
        _CF_PROBE_CURL_ARGS=(--resolve "${domain}:443:${edge_ip}")
    fi
}

_cf_common_start_connector() {
    local proto="$1" token="$2" excl_ports="${3:-}"
    _CUR_PID=""
    _CUR_MPORT=""
    _CUR_LOG=""
    _CUR_READY=0
    _CUR_REG_MS=99999

    local cf_bin="/usr/local/bin/cloudflared"
    [ -x "$cf_bin" ] || return 1
    [ -n "$token" ] || return 1

    local t0 i edge_ipv
    edge_ipv=$(cf_effective_edge_ip_version)
    _CUR_MPORT=$(_cf_common_pick_metrics_port "$excl_ports")
    _CUR_LOG=$(mktemp "/tmp/cf-probe-${proto}.XXXXXX.log")
    _CF_COMMON_PROBE_LOGS+=("$_CUR_LOG")

    t0=$(_cf_common_now_ms)
    env TUNNEL_TOKEN="$token" "$cf_bin" tunnel --no-autoupdate --edge-ip-version "$edge_ipv" \
        --protocol "$proto" --metrics "127.0.0.1:${_CUR_MPORT}" run </dev/null >"$_CUR_LOG" 2>&1 &
    _CUR_PID=$!
    _CF_COMMON_PROBE_PIDS+=("$_CUR_PID")

    for i in $(seq 1 110); do
        kill -0 "$_CUR_PID" 2>/dev/null || break
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${_CUR_MPORT}/ready" >/dev/null 2>&1; then
            _CUR_READY=1
            _CUR_REG_MS=$(( $(_cf_common_now_ms) - t0 ))
            [ "$_CUR_REG_MS" -lt 1 ] && _CUR_REG_MS=1
            break
        fi
        sleep 0.05
    done
    return 0
}

_cf_common_wait_ha() {
    local bpid="$1" mport="$2" target_ha="${3:-4}" _hi _ha_cnt=0
    for _hi in $(seq 1 25); do
        kill -0 "$bpid" 2>/dev/null || return 1
        _ha_cnt=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | LC_ALL=C awk '/^cloudflared_tunnel_ha_connections[[:space:]]/ {printf "%d", $2; exit}')
        if [ "${_ha_cnt:-0}" -ge "$target_ha" ]; then
            return 0
        fi
        sleep 0.1
    done
    [ "${_ha_cnt:-0}" -ge 2 ]
}

_cf_common_measure_keepalive_rtt() {
    local proto="$1" domain="$2" bpid="$3" mport="$4"
    _KA_OK=0
    _KA_RTT_MS=99999
    _KA_LOST_PKTS=0

    [ -n "$domain" ] || return 0
    kill -0 "$bpid" 2>/dev/null || return 0

    _cf_common_build_probe_resolve_args "$domain"

    local _wi wcode warm_ok=0 raw_out parsed
    for _wi in 1 2 3 4 5 6; do
        wcode=$(LC_ALL=C curl -sS "${_CF_PROBE_CURL_ARGS[@]}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 "https://${domain}/__cf_warm_${proto}_${_wi}_$$" 2>/dev/null || echo "000")
        if [[ "$wcode" =~ ^[234][0-9][0-9]$ ]] || [ "$wcode" = "500" ] || [ "$wcode" = "502" ] || [ "$wcode" = "503" ]; then
            warm_ok=1
            break
        fi
        [ "$wcode" = "000" ] && [ "$_wi" -ge 2 ] && break
        sleep 0.4
    done

    if [ "$warm_ok" -eq 1 ]; then
        raw_out=$(LC_ALL=C curl -sS "${_CF_PROBE_CURL_ARGS[@]}" \
            -w 'CFPROBE %{http_code} %{time_pretransfer} %{time_starttransfer}\n' \
            --connect-timeout 3 --max-time 14 \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_0_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_1_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_2_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_3_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_4_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_5_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_6_$$" 2>/dev/null || true)

        parsed=$(printf '%s\n' "$raw_out" | LC_ALL=C awk '
            /^CFPROBE / {
                idx++
                if (idx == 1) next
                code = $2
                pre = $3 + 0
                st = $4 + 0
                if ((code ~ /^[234][0-9][0-9]$/) || code == "500" || code == "502" || code == "503") {
                    ms = int(((st - pre) * 1000) + 0.5)
                    if (ms < 1) ms = 1
                    cnt++
                    sum += ms
                    if (ms > max_ms) max_ms = ms
                }
            }
            END {
                if (cnt >= 4) {
                    avg = int(((sum - max_ms) / (cnt - 1)) + 0.5)
                } else if (cnt > 0) {
                    avg = int((sum / cnt) + 0.5)
                } else {
                    avg = 99999
                }
                if (avg < 1) avg = 1
                printf "%d %d\n", cnt, avg
            }
        ')
        _KA_OK="${parsed%% *}"
        _KA_RTT_MS="${parsed#* }"
    fi

    if [ "$proto" = "quic" ] && kill -0 "$bpid" 2>/dev/null; then
        _KA_LOST_PKTS=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | LC_ALL=C awk '/^quic_client_lost_packets/ {sum += $2} END {printf "%d", sum + 0}')
    fi
}

benchmark_cf_tunnel_protocol_common() {
    local token="$1" domain="${2:-}"
    _CF_BENCH_WINNER="auto"
    cleanup_cf_bench_handoff_probe

    # H3/QUIC 测速前确认 UDP 缓冲区已调优，防止默认 208KB 缓冲区人为造成 QUIC 丢包失真
    local _rmem_cur _wmem_cur
    _rmem_cur=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    _wmem_cur=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
    if [[ "$_rmem_cur" =~ ^[0-9]+$ ]] && [[ "$_wmem_cur" =~ ^[0-9]+$ ]]; then
        if [ "$_rmem_cur" -lt 7340032 ] || [ "$_wmem_cur" -lt 7340032 ]; then
            apply_net_tuning >/dev/null 2>&1 || true
        fi
    fi

    mkdir -p /etc/xray 2>/dev/null || true
    printf '%s\n' "$$" > /etc/xray/.cf_maint.lock 2>/dev/null || true

    local _was_cf_active=0
    is_cloudflared_running && _was_cf_active=1
    trap '
        cleanup_cf_bench_handoff_probe
        if [ "'"$_was_cf_active"'" -eq 1 ] && is_systemd && is_xm_managed_cloudflared_unit; then
            systemctl restart --no-block cloudflared >/dev/null 2>&1 || true
        fi
        trap - INT TERM
        kill -s INT "$$"
    ' INT TERM

    log_info ">>> 正在实测对比 Cloudflare Tunnel H2 (http2/TCP+BBR) 与 H3 (quic/UDP) 性能 (ABBA 双轮消偏)..."
    _cf_common_prewarm_dns "$domain"

    local cc_cur="" bbr_on=0
    cc_cur=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    [[ "$cc_cur" == bbr* ]] && bbr_on=1

    local h2_r1_ok=0 h2_r1_ms=0 h2_r2_ok=0 h2_r2_ms=0
    local h3_r1_ok=0 h3_r1_ms=0 h3_r2_ok=0 h3_r2_ms=0
    local h2_ok=0 h2_rtt=99999 h3_ok=0 h3_rtt=99999 h3_lost=0
    local pid_h3="" mp_h3="" log_h3="" pid_h2="" mp_h2="" log_h2=""

    _cf_common_start_connector "http2" "$token" || true
    h2_r1_ok="$_CUR_READY"; h2_r1_ms="$_CUR_REG_MS"
    _cf_common_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    _cf_common_start_connector "quic" "$token" || true
    h3_r1_ok="$_CUR_READY"; h3_r1_ms="$_CUR_REG_MS"
    _cf_common_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    _cf_common_start_connector "quic" "$token" || true
    h3_r2_ok="$_CUR_READY"; h3_r2_ms="$_CUR_REG_MS"
    pid_h3="$_CUR_PID"; mp_h3="$_CUR_MPORT"; log_h3="$_CUR_LOG"
    if [ "$h3_r2_ok" -eq 1 ] && [ -n "$domain" ]; then
        _cf_common_wait_ha "$pid_h3" "$mp_h3" 4 || true
        _cf_common_stop_existing_except "$pid_h3"
        sleep 0.3
        _cf_common_measure_keepalive_rtt "quic" "$domain" "$pid_h3" "$mp_h3"
        h3_ok="$_KA_OK"; h3_rtt="$_KA_RTT_MS"; h3_lost="$_KA_LOST_PKTS"
    fi

    _cf_common_start_connector "http2" "$token" "$mp_h3" || true
    h2_r2_ok="$_CUR_READY"; h2_r2_ms="$_CUR_REG_MS"
    pid_h2="$_CUR_PID"; mp_h2="$_CUR_MPORT"; log_h2="$_CUR_LOG"
    if [ "$h2_r2_ok" -eq 1 ] && [ -n "$domain" ]; then
        _cf_common_wait_ha "$pid_h2" "$mp_h2" 4 || true
        _cf_common_kill_pid "$pid_h3"; pid_h3=""; rm -f "$log_h3"; log_h3=""
        _cf_common_stop_existing_except "$pid_h2"
        sleep 0.3
        _cf_common_measure_keepalive_rtt "http2" "$domain" "$pid_h2" "$mp_h2"
        h2_ok="$_KA_OK"; h2_rtt="$_KA_RTT_MS"
    fi

    # 保留最后一个存活就绪的探针连接器，待生产服务启动并通过 /ready 后再由 cleanup_cf_bench_handoff_probe 无缝交接，避免 0 连接 530 空窗期
    if [ "$h2_r2_ok" -eq 1 ] && [ -n "$pid_h2" ] && kill -0 "$pid_h2" 2>/dev/null; then
        [ -n "$pid_h3" ] && { _cf_common_kill_pid "$pid_h3"; rm -f "$log_h3"; }
        _CF_BENCH_HANDOFF_PID="$pid_h2"
        _CF_BENCH_HANDOFF_LOG="$log_h2"
    elif [ "$h3_r2_ok" -eq 1 ] && [ -n "$pid_h3" ] && kill -0 "$pid_h3" 2>/dev/null; then
        [ -n "$pid_h2" ] && { _cf_common_kill_pid "$pid_h2"; rm -f "$log_h2"; }
        _CF_BENCH_HANDOFF_PID="$pid_h3"
        _CF_BENCH_HANDOFF_LOG="$log_h3"
    else
        [ -n "$pid_h3" ] && { _cf_common_kill_pid "$pid_h3"; rm -f "$log_h3"; }
        [ -n "$pid_h2" ] && { _cf_common_kill_pid "$pid_h2"; rm -f "$log_h2"; }
    fi
    _CF_COMMON_PROBE_PIDS=()
    _CF_COMMON_PROBE_LOGS=()
    trap - INT TERM

    local h2_rcnt=$(( h2_r1_ok + h2_r2_ok ))
    local h3_rcnt=$(( h3_r1_ok + h3_r2_ok ))
    local h2_reg=99999 h3_reg=99999
    if [ "$h2_rcnt" -eq 2 ]; then
        h2_reg=$(( (h2_r1_ms + h2_r2_ms) / 2 ))
    elif [ "$h2_r1_ok" -eq 1 ]; then
        h2_reg="$h2_r1_ms"
    elif [ "$h2_r2_ok" -eq 1 ]; then
        h2_reg="$h2_r2_ms"
    fi
    if [ "$h3_rcnt" -eq 2 ]; then
        h3_reg=$(( (h3_r1_ms + h3_r2_ms) / 2 ))
    elif [ "$h3_r1_ok" -eq 1 ]; then
        h3_reg="$h3_r1_ms"
    elif [ "$h3_r2_ok" -eq 1 ]; then
        h3_reg="$h3_r2_ms"
    fi

    if [ "$h2_rcnt" -gt 0 ]; then
        if [ "$h2_ok" -ge 4 ]; then
            echo -e "  ${GREEN}●${PLAIN} H2 (http2 / TCP+BBR) : 双轮握手均值 ${CYAN}${h2_reg}ms${PLAIN} (${h2_rcnt}/2) | 隧道纯流往返 ${CYAN}${h2_rtt}ms${PLAIN} (${h2_ok}/6 复用连接)"
        else
            echo -e "  ${GREEN}●${PLAIN} H2 (http2 / TCP+BBR) : 双轮握手均值 ${CYAN}${h2_reg}ms${PLAIN} (${h2_rcnt}/2)"
        fi
    else
        echo -e "  ${RED}●${PLAIN} H2 (http2 / TCP+BBR) : ${RED}连接超时或失败 (0/2)${PLAIN}"
    fi

    if [ "$h3_rcnt" -gt 0 ]; then
        local lost_note=""
        [ "$h3_lost" -gt 0 ] && lost_note=", QUIC重传:${h3_lost}"
        if [ "$h3_ok" -ge 4 ]; then
            echo -e "  ${GREEN}●${PLAIN} H3 (quic  / UDP)     : 双轮握手均值 ${CYAN}${h3_reg}ms${PLAIN} (${h3_rcnt}/2) | 隧道纯流往返 ${CYAN}${h3_rtt}ms${PLAIN} (${h3_ok}/6 复用连接${lost_note})"
        else
            echo -e "  ${GREEN}●${PLAIN} H3 (quic  / UDP)     : 双轮握手均值 ${CYAN}${h3_reg}ms${PLAIN} (${h3_rcnt}/2${lost_note})"
        fi
    else
        echo -e "  ${YELLOW}●${PLAIN} H3 (quic  / UDP)     : ${YELLOW}连接失败或 UDP 7844 受限 (0/2)${PLAIN}"
    fi

    if [ "$h2_rcnt" -eq 0 ] && [ "$h3_rcnt" -eq 0 ]; then
        _CF_BENCH_WINNER="auto"
        log_warn "⚠️ 两项探测均未在限时内就绪，已回退为 cloudflared 默认 auto 模式。"
    elif [ "$h2_rcnt" -gt "$h3_rcnt" ]; then
        _CF_BENCH_WINNER="http2"
        log_ok "✅ 自动优选结果: H2 (http2) — QUIC/UDP 连接不稳定，已锁定 TCP+BBR 通道！"
    elif [ "$h3_rcnt" -gt "$h2_rcnt" ]; then
        _CF_BENCH_WINNER="quic"
        log_ok "✅ 自动优选结果: H3 (quic) — H2 连接异常，已选用 QUIC 优先通道（支持运行期自动降级 H2）！"
    else
        if [ "$h2_ok" -ge 4 ] && [ "$h3_ok" -ge 4 ]; then
            local h2_score h3_score
            h2_score=$(( (h2_rtt * 75 + h2_reg * 15) / 100 + (6 - h2_ok) * 120 ))
            h3_score=$(( (h3_rtt * 75 + h3_reg * 15) / 100 + (6 - h3_ok) * 120 + h3_lost * 25 ))
            if [ $(( h3_score + 5 )) -lt "$h2_score" ]; then
                _CF_BENCH_WINNER="quic"
            elif [ $(( h2_score + 5 )) -lt "$h3_score" ]; then
                _CF_BENCH_WINNER="http2"
            elif [ "$bbr_on" -eq 1 ]; then
                _CF_BENCH_WINNER="http2"
            elif [ "$h3_score" -lt "$h2_score" ]; then
                _CF_BENCH_WINNER="quic"
            else
                _CF_BENCH_WINNER="http2"
            fi
        else
            local h3_eff_reg=$(( h3_reg + h3_lost * 25 ))
            if [ $(( h3_eff_reg + 25 )) -lt "$h2_reg" ]; then
                _CF_BENCH_WINNER="quic"
            elif [ $(( h2_reg + 25 )) -lt "$h3_eff_reg" ]; then
                _CF_BENCH_WINNER="http2"
            elif [ "$bbr_on" -eq 1 ]; then
                _CF_BENCH_WINNER="http2"
            elif [ "$h3_eff_reg" -lt "$h2_reg" ]; then
                _CF_BENCH_WINNER="quic"
            else
                _CF_BENCH_WINNER="http2"
            fi
        fi
        if [ "$_CF_BENCH_WINNER" = "http2" ]; then
            log_ok "✅ 自动优选结果: H2 (http2 / 内核 TCP+BBR 更快更稳)"
        else
            log_ok "✅ 自动优选结果: H3 (quic / UDP 综合响应明显更快，运行期支持自动降级 H2 灾备)"
        fi
    fi
}

resolve_install_cf_tunnel_protocol() {
    local choice="${1:-auto_bench}" token="$2" domain="${3:-}"
    case "$choice" in
        keep)
            case "${CF_PROTO:-}" in http2|quic|auto) ;; *) CF_PROTO="auto" ;; esac
            case "${CF_PROTO_MODE:-}" in manual|auto) ;; *) CF_PROTO_MODE="auto" ;; esac
            ;;
        http2)
            CF_PROTO="http2"
            CF_PROTO_MODE="manual"
            ;;
        quic)
            local _rmem_q _wmem_q
            _rmem_q=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
            _wmem_q=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
            if [[ "$_rmem_q" =~ ^[0-9]+$ ]] && [[ "$_wmem_q" =~ ^[0-9]+$ ]]; then
                if [ "$_rmem_q" -lt 7340032 ] || [ "$_wmem_q" -lt 7340032 ]; then
                    apply_net_tuning >/dev/null 2>&1 || true
                    _rmem_q=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
                fi
                if [ "$_rmem_q" -gt 0 ] && [ "$_rmem_q" -lt 2500000 ]; then
                    log_warn "⚠️ 当前容器/内核 UDP 缓冲区上限较小 (${_rmem_q} bytes < 2.5MB)，高并发大流量下若出现 QUIC 丢包限速可改用 xm tunnel proto http2。"
                fi
            fi
            CF_PROTO="quic"
            CF_PROTO_MODE="manual"
            ;;
        cf_auto)
            CF_PROTO="auto"
            CF_PROTO_MODE="manual"
            ;;
        auto_bench|*)
            benchmark_cf_tunnel_protocol_common "$token" "$domain"
            CF_PROTO="$_CF_BENCH_WINNER"
            CF_PROTO_MODE="auto"
            ;;
    esac
}

write_cf_tunnel_systemd_unit_common() {
    local proto="${1:-${CF_PROTO:-auto}}"
    local proto_mode="${2:-${CF_PROTO_MODE:-auto}}"
    local ip_ver="${3:-${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}}"
    local mport="${4:-${CF_METRICS_PORT:-43121}}"
    local cli_proto edge_ipv tmp_unit

    cli_proto=$(cf_effective_cli_protocol "$proto" "$proto_mode")
    edge_ipv=$(cf_effective_edge_ip_version "$ip_ver")
    [[ "$mport" =~ ^[0-9]+$ ]] && [ "$mport" -ge 1024 ] && [ "$mport" -le 65535 ] || mport="43121"

    tmp_unit=$(mktemp /etc/systemd/system/.cloudflared.service.XXXXXX)
    cat > "$tmp_unit" << SERVICE
[Unit]
Description=Cloudflare Tunnel Agent
After=network-online.target xray.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=notify
TimeoutStartSec=0
TimeoutStopSec=12s
User=root
EnvironmentFile=/etc/xray/tunnel.env
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate --grace-period 8s --retries 5 --edge-ip-version ${edge_ipv} --protocol ${cli_proto} --metrics 127.0.0.1:${mport} run
Restart=always
RestartSec=5s
LimitNOFILE=524288
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_RAW
PrivateTmp=true
ProtectHome=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
SERVICE
    chmod 644 "$tmp_unit"
    mv -f "$tmp_unit" /etc/systemd/system/cloudflared.service
}

write_cloudflared_systemd_unit() {
    write_cf_tunnel_systemd_unit_common "${1:-${CF_PROTO:-auto}}" "${2:-${CF_PROTO_MODE:-auto}}" "${3:-${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}}" "${4:-${CF_METRICS_PORT:-43121}}"
}

rotate_and_secure_xray_log_common() {
    local log_file="${1:-${XRAY_LOG_FILE:-/var/log/xray.log}}"
    local max_bytes="${2:-2097152}"
    local keep_bytes="${3:-524288}"
    local log_dir
    log_dir=$(dirname "$log_file")
    [ -d "$log_dir" ] || mkdir -p "$log_dir" 2>/dev/null || true
    if [ -f "$log_file" ]; then
        local sz=0
        sz=$(wc -c < "$log_file" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        [[ "$sz" =~ ^[0-9]+$ ]] || sz=0
        if [ "$sz" -gt "$max_bytes" ]; then
            local tmp_log="${log_file}.rot.$$"
            if ( umask 077 && tail -c "$keep_bytes" "$log_file" > "$tmp_log" ) 2>/dev/null; then
                chmod 600 "$tmp_log" 2>/dev/null || true
                mv -f "$tmp_log" "$log_file" 2>/dev/null || rm -f "$tmp_log" 2>/dev/null || true
            else
                rm -f "$tmp_log" 2>/dev/null || true
            fi
        fi
    else
        ( umask 077 && : > "$log_file" ) 2>/dev/null || true
    fi
    chmod 600 "$log_file" 2>/dev/null || true
}

write_xray_systemd_unit_common() {
    local unit_path="${XM_XRAY_UNIT_PATH:-${XM_SYSTEMD_UNIT_DIR:+${XM_SYSTEMD_UNIT_DIR%/}/xray.service}}"
    [ -n "$unit_path" ] || unit_path="${XM_SYSTEMD_DIR:+${XM_SYSTEMD_DIR%/}/xray.service}"
    [ -n "$unit_path" ] || unit_path="/etc/systemd/system/xray.service"
    local want_warp_svc="" a
    for a in "$@"; do
        case "$a" in
            "") ;;
            */*|*.service)
                unit_path="$a"
                ;;
            --warp-svc|warp-svc|client|socks|socks-warp|with-warp-svc|1|true|yes)
                want_warp_svc="1"
                ;;
            --no-warp-svc|no-warp-svc|wg|none|direct|tunnel|0|false|no)
                want_warp_svc="0"
                ;;
        esac
    done
    if [ -z "$want_warp_svc" ]; then
        if [ "${TUNNEL_MODE:-0}" = "1" ]; then
            want_warp_svc="0"
        elif [ -n "${USE_BUILTIN_WARP_WG:-}" ]; then
            if [ "$USE_BUILTIN_WARP_WG" = "0" ]; then
                want_warp_svc="1"
            else
                want_warp_svc="0"
            fi
        elif [ -f "${XRAY_CONFIG:-/etc/xray/config.json}" ] && grep -q '"socks-warp"' "${XRAY_CONFIG:-/etc/xray/config.json}" 2>/dev/null; then
            want_warp_svc="1"
        else
            want_warp_svc="0"
        fi
    fi

    local xray_bin="${XRAY_BIN:-/usr/local/bin/xray}"
    local xray_cfg="${XRAY_CONFIG:-${CONFIG:-/etc/xray/config.json}}"
    local asset_dir="${XRAY_ASSET_DIR:-/usr/local/share/xray}"
    local after_line="After=network-online.target nss-lookup.target"
    local wants_line="Wants=network-online.target"
    if [ "$want_warp_svc" = "1" ]; then
        after_line="After=network-online.target nss-lookup.target warp-svc.service"
        wants_line="Wants=network-online.target warp-svc.service"
    fi

    mkdir -p "$(dirname "$unit_path")" 2>/dev/null || return 1
    local tmp_unit="${unit_path}.tmp.$$"
    cat > "$tmp_unit" << SERVICE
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
OOMScoreAdjust=-500
Environment="XRAY_LOCATION_ASSET=${asset_dir}"
ExecStartPre=${xray_bin} run -test -config ${xray_cfg}
ExecStart=${xray_bin} run -config ${xray_cfg}
Restart=always
RestartSec=3s
RestartPreventExitStatus=23
TimeoutStopSec=10s
LimitNPROC=65535
LimitNOFILE=524288

[Install]
WantedBy=multi-user.target
SERVICE
    chmod 644 "$tmp_unit" 2>/dev/null || true
    mv -f "$tmp_unit" "$unit_path"
}

write_xray_openrc_init_common() {
    local init_path="${XM_XRAY_OPENRC_PATH:-${XM_INITD_DIR:+${XM_INITD_DIR%/}/xray}}"
    [ -n "$init_path" ] || init_path="/etc/init.d/xray"
    if [ "$#" -ge 1 ] && [ -n "${1:-}" ]; then
        case "$1" in
            */*) init_path="$1" ;;
        esac
    fi

    local xray_bin="${XRAY_BIN:-/usr/local/bin/xray}"
    local xray_cfg="${XRAY_CONFIG:-${CONFIG:-/etc/xray/config.json}}"
    local asset_dir="${XRAY_ASSET_DIR:-/usr/local/share/xray}"
    local log_file="${XRAY_LOG_FILE:-/var/log/xray.log}"

    mkdir -p "$(dirname "$init_path")" 2>/dev/null || return 1
    local tmp_init="${init_path}.tmp.$$"
    cat > "$tmp_init" << OPENRC_XRAY
#!/sbin/openrc-run
description="Xray Service"
export XRAY_LOCATION_ASSET="${asset_dir}"
command="${xray_bin}"
command_args="run -config ${xray_cfg}"
command_background="yes"
pidfile="/run/xray.pid"
output_log="${log_file}"
error_log="${log_file}"
rc_ulimit="-n 524288"

depend() {
    need net
    after firewall
}

start_pre() {
    export XRAY_LOCATION_ASSET="\${XRAY_LOCATION_ASSET:-${asset_dir}}"
    local _ld _sz=0 _tmp=""
    _ld=\$(dirname "\$output_log")
    [ -d "\$_ld" ] || mkdir -p "\$_ld" 2>/dev/null || true
    if [ -f "\$output_log" ]; then
        _sz=\$(wc -c < "\$output_log" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        case "\$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
        if [ "\$_sz" -gt 2097152 ]; then
            _tmp="\${output_log}.rot.\$\$"
            if ( umask 077 && tail -c 524288 "\$output_log" > "\$_tmp" ) 2>/dev/null; then
                chmod 600 "\$_tmp" 2>/dev/null || true
                mv -f "\$_tmp" "\$output_log" 2>/dev/null || rm -f "\$_tmp" 2>/dev/null || true
            else
                rm -f "\$_tmp" 2>/dev/null || true
            fi
        fi
    else
        ( umask 077 && : > "\$output_log" ) 2>/dev/null || true
    fi
    chmod 600 "\$output_log" 2>/dev/null || true
    rm -f /etc/xray/.stopped 2>/dev/null || true
    if ! "\$command" run -test -config "${xray_cfg}" >/dev/null 2>&1; then
        "\$command" run -test -config "${xray_cfg}"
        return 1
    fi
    return 0
}
OPENRC_XRAY
    chmod 755 "$tmp_init" 2>/dev/null || true
    mv -f "$tmp_init" "$init_path"
}

write_warp_autoconnect_unit_common() {
    local cli_bin="${1:-$(command -v warp-cli 2>/dev/null || echo /usr/bin/warp-cli)}"
    local unit_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    local unit_path="${2:-${XM_WARP_AUTOCONNECT_UNIT:-${unit_dir%/}/warp-proxy-autoconnect.service}}"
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
    mv -f "$tmp_u" "$unit_path"
}

wait_cf_metrics_ready_common() {
    local mport="${1:-43121}" timeout_sec="${2:-7}" ticks i
    ticks=$(( timeout_sec * 10 ))
    for i in $(seq 1 "$ticks"); do
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/ready" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

start_and_verify_cf_tunnel_systemd_common() {
    local mport="${1:-${CF_METRICS_PORT:-43121}}" timeout_sec="${2:-7}"
    systemctl daemon-reload
    systemctl enable cloudflared >/dev/null 2>&1 || true
    systemctl reset-failed cloudflared >/dev/null 2>&1 || true
    # Type=notify + TimeoutStartSec=0 下必须使用 --no-block 异步触发，再由本地 /ready 探针限时校验，防止 UDP 7844 黑洞或失效 Token 永久挂死终端
    if ! systemctl restart --no-block cloudflared; then
        log_warn "⚠️ cloudflared 服务启动指令执行异常，最近日志："
        journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
        return 1
    fi
    if wait_cf_metrics_ready_common "$mport" "$timeout_sec"; then
        return 0
    fi
    if [ "${CF_PROTO_MODE:-}" = "manual" ] && [ "${CF_PROTO:-}" = "quic" ]; then
        log_warn "⚠️ H3/QUIC (UDP 7844) 在 ${timeout_sec}s 内未能与 Cloudflare 边缘完成握手（当前网络可能封锁出站 UDP 7844），自动回退至 H2 (http2 / TCP)..."
        CF_PROTO="http2"
        CF_PROTO_MODE="manual"
        if [ -f "$TUNNEL_CONF" ]; then
            sed -i -E 's/^CF_TUNNEL_PROTOCOL=.*/CF_TUNNEL_PROTOCOL="http2"/' "$TUNNEL_CONF" 2>/dev/null || true
        fi
        write_cf_tunnel_systemd_unit_common "http2" "manual" "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" "$mport"
        systemctl daemon-reload
        systemctl reset-failed cloudflared >/dev/null 2>&1 || true
        systemctl restart --no-block cloudflared >/dev/null 2>&1 || true
        if wait_cf_metrics_ready_common "$mport" "$timeout_sec"; then
            log_ok "✅ 已自动回退至 H2 (http2 / TCP+BBR) 并成功注册边缘隧道！"
            return 0
        fi
    fi
    log_warn "⚠️ cloudflared 未能在 ${timeout_sec}s 内完成边缘注册，后台将继续自动重连；最近日志："
    journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
    return 1
}

# 网络缓冲区 / 低延迟 / nf_conntrack 调优（安装时默认应用，亦可通过 xm bbr / xm doctor --fix 重跑）
#   - 按系统内存自适应分级 (支持 XM_TEST_MEM_MB 覆盖测试)：
#       < 512MB      : max=8MiB (>=7MiB 满足 quic-go 且防小内存 OOM), default=256KiB, tcp=4096 87380 8388608, conntrack=65536
#       512..2047MB  : max=16MiB, default=512KiB, tcp=4096 87380 16777216, conntrack=131072
#       >= 2048MB    : max=32MiB, default=1MiB, tcp=4096 131072 33554432, conntrack=262144
#   - 低延迟抗抖动：tcp_slow_start_after_idle=0（防 XHTTP/CF Tunnel H2 保活突发 cwnd 塌缩）、
#     tcp_notsent_lowat=16384（抑制多路复用发送队列堆积）、tcp_mtu_probing=1（防 1280 MTU 隧道 PMTUD 黑洞）、
#     tcp_fastopen=3、keepalive=60/10/6、somaxconn/syn_backlog/netdev_max_backlog=32768
#   - >=512MB 主机采用“只调高不调低”策略；受限只读容器 /proc/sys 自动容错跳过。
_xm_proc_sys_dir() {
    local d="${XM_PROC_SYS_DIR:-${XM_PROC_SYS_ROOT:-${XM_TEST_PROC_SYS:-}}}"
    if [ -n "$d" ]; then
        printf '%s' "${d%/}"
    elif [ -n "${XM_PROC_ROOT:-}" ]; then
        printf '%s/sys' "${XM_PROC_ROOT%/}"
    else
        printf '/proc/sys'
    fi
}

_xm_sys_module_dir() {
    local d="${XM_SYS_MODULE_DIR:-${XM_SYS_MODULE_ROOT:-${XM_TEST_SYS_MODULE:-}}}"
    if [ -n "$d" ]; then
        printf '%s' "${d%/}"
    elif [ -n "${XM_SYS_ROOT:-}" ]; then
        printf '%s/module' "${XM_SYS_ROOT%/}"
    else
        printf '/sys/module'
    fi
}

_xm_sysctl_dir() {
    if [ -n "${XM_SYSCTL_DIR:-}" ]; then
        printf '%s' "${XM_SYSCTL_DIR%/}"
    elif [ "$(_xm_proc_sys_dir)" != "/proc/sys" ]; then
        printf '%s/_sysctl.d' "$(_xm_proc_sys_dir)"
    else
        printf '/etc/sysctl.d'
    fi
}

_xm_detect_mem_mb() {
    if [[ "${XM_TEST_MEM_MB:-}" =~ ^[0-9]+$ ]] && [ "${XM_TEST_MEM_MB}" -gt 0 ]; then
        printf '%s' "$XM_TEST_MEM_MB"
        return 0
    fi
    local meminfo="${XM_MEMINFO_FILE:-/proc/meminfo}"
    if [ -n "${XM_PROC_ROOT:-}" ] && [ -z "${XM_MEMINFO_FILE:-}" ] && [ -r "${XM_PROC_ROOT%/}/meminfo" ]; then
        meminfo="${XM_PROC_ROOT%/}/meminfo"
    fi
    local line="" kb=""
    if [ -r "$meminfo" ]; then
        while IFS= read -r line; do
            case "$line" in
                MemTotal:*)
                    line="${line#MemTotal:}"
                    read -r kb _ <<< "$line"
                    break
                    ;;
            esac
        done < "$meminfo" 2>/dev/null || true
    fi
    if [[ "$kb" =~ ^[0-9]+$ ]] && [ "$kb" -gt 0 ]; then
        printf '%d' "$(( kb / 1024 ))"
        return 0
    fi
    printf '1024'
}

_xm_sysctl_get() {
    local key="$1" proc_sys="${2:-$(_xm_proc_sys_dir)}"
    local p="${proc_sys}/${key//.//}" val="" IFS=' '
    local -a _parts=()
    if [ -r "$p" ]; then
        IFS= read -r val < "$p" 2>/dev/null || true
        val="${val//$'\r'/}"
        val="${val//$'\t'/ }"
        IFS=' ' read -r -a _parts <<< "$val"
        val="${_parts[*]}"
    fi
    if [ -z "$val" ] && [ "$proc_sys" = "/proc/sys" ] && command -v sysctl >/dev/null 2>&1; then
        val=$(sysctl -n "$key" 2>/dev/null || true)
        val="${val%%$'\n'*}"
        val="${val//$'\r'/}"
        val="${val//$'\t'/ }"
        IFS=' ' read -r -a _parts <<< "$val"
        val="${_parts[*]}"
    fi
    printf '%s' "$val"
}

_xm_sysctl_set() {
    local key="$1" val="$2" proc_sys="${3:-$(_xm_proc_sys_dir)}"
    local p="${proc_sys}/${key//.//}"
    [ -e "$p" ] && [ -w "$p" ] || return 1
    if ( printf '%s\n' "$val" > "$p" ) 2>/dev/null; then
        return 0
    fi
    if [ "$proc_sys" = "/proc/sys" ] && command -v sysctl >/dev/null 2>&1; then
        sysctl -w "${key}=${val}" >/dev/null 2>&1 && return 0
    fi
    return 1
}

apply_conntrack_tuning() {
    local proc_sys sys_mod sysctl_d ct_conf mem_mb ct_target cur_max new_max target_hash cur_hash="" tmp
    local -a ct_lines=()
    proc_sys=$(_xm_proc_sys_dir)
    sys_mod=$(_xm_sys_module_dir)
    sysctl_d=$(_xm_sysctl_dir)
    ct_conf="${sysctl_d}/99-xray-conntrack.conf"

    if [ "$proc_sys" = "/proc/sys" ] && [ ! -e "${proc_sys}/net/netfilter/nf_conntrack_max" ]; then
        local hop_cfg="${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}"
        if [ -f "$hop_cfg" ] && grep -qE '^HY2_HOP_ENABLED="?1"?' "$hop_cfg" 2>/dev/null; then
            modprobe nf_conntrack 2>/dev/null || true
        fi
    fi

    [ -e "${proc_sys}/net/netfilter/nf_conntrack_max" ] && [ -w "${proc_sys}/net/netfilter/nf_conntrack_max" ] || return 0

    mem_mb=$(_xm_detect_mem_mb)
    if [ "$mem_mb" -lt 512 ]; then
        ct_target=65536
    elif [ "$mem_mb" -lt 2048 ]; then
        ct_target=131072
    else
        ct_target=262144
    fi

    cur_max=$(_xm_sysctl_get "net.netfilter.nf_conntrack_max" "$proc_sys")
    [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
    new_max="$cur_max"
    [ "$new_max" -lt "$ct_target" ] && new_max="$ct_target"

    if _xm_sysctl_set "net.netfilter.nf_conntrack_max" "$new_max" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_max = $new_max")
    else
        return 0
    fi

    target_hash=$(( new_max / 4 ))
    local hash_file="${sys_mod}/nf_conntrack/parameters/hashsize"
    if [ -e "$hash_file" ] && [ -w "$hash_file" ]; then
        IFS= read -r cur_hash < "$hash_file" 2>/dev/null || cur_hash=0
        cur_hash="${cur_hash//[[:space:]]/}"
        [[ "$cur_hash" =~ ^[0-9]+$ ]] || cur_hash=0
        if [ "$cur_hash" -lt "$target_hash" ]; then
            ( printf '%s\n' "$target_hash" > "$hash_file" ) 2>/dev/null || true
        fi
    fi

    if [ -e "${proc_sys}/net/netfilter/nf_conntrack_udp_timeout" ] && \
       _xm_sysctl_set "net.netfilter.nf_conntrack_udp_timeout" "20" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_udp_timeout = 20")
    fi
    if [ -e "${proc_sys}/net/netfilter/nf_conntrack_udp_timeout_stream" ] && \
       _xm_sysctl_set "net.netfilter.nf_conntrack_udp_timeout_stream" "60" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_udp_timeout_stream = 60")
    fi

    if [ "${#ct_lines[@]}" -gt 0 ]; then
        mkdir -p "$sysctl_d" 2>/dev/null || true
        tmp=$(mktemp)
        {
            echo "# Generated by xray-xhttp-warp: nf_conntrack hop-flood protection (${mem_mb}MB RAM)"
            printf '%s\n' "${ct_lines[@]}"
        } > "$tmp"
        install -m 0644 "$tmp" "$ct_conf" 2>/dev/null || cp -f "$tmp" "$ct_conf" 2>/dev/null || true
        rm -f "$tmp"
        if command -v sysctl >/dev/null 2>&1; then
            sysctl -e -p "$ct_conf" >/dev/null 2>&1 || sysctl -p "$ct_conf" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

apply_net_tuning() {
    local proc_sys sysctl_d conf mem_mb target def_target tcp_def tier_label
    local lowat=16384 backlog=32768
    local key cur wcur val min def max tmp pair k_name k_val
    local -a lines=()

    proc_sys=$(_xm_proc_sys_dir)
    sysctl_d=$(_xm_sysctl_dir)
    conf="${sysctl_d}/99-xray-tune.conf"
    mem_mb=$(_xm_detect_mem_mb)

    if [ "$mem_mb" -lt 512 ]; then
        target=8388608
        def_target=262144
        tcp_def=87380
        tier_label="<512MB (${mem_mb}MB -> 8MiB max / 256KiB default)"
    elif [ "$mem_mb" -lt 2048 ]; then
        target=16777216
        def_target=524288
        tcp_def=87380
        tier_label="512-2047MB (${mem_mb}MB -> 16MiB max / 512KiB default)"
    else
        target=33554432
        def_target=1048576
        tcp_def=131072
        tier_label=">=2048MB (${mem_mb}MB -> 32MiB max / 1MiB default)"
    fi

    mkdir -p "$sysctl_d" 2>/dev/null || true

    for key in net.core.rmem_max net.core.wmem_max; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if [ "$mem_mb" -lt 512 ]; then
            cur=$target
        else
            [ "$cur" -lt "$target" ] && cur=$target
        fi
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    for key in net.core.rmem_default net.core.wmem_default; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if [ "$mem_mb" -lt 512 ]; then
            cur=$def_target
        else
            [ "$cur" -lt "$def_target" ] && cur=$def_target
        fi
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    for key in net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        val=$(_xm_sysctl_get "$key" "$proc_sys")
        min=""; def=""; max=""
        read -r min def max _ <<< "$val"
        if [ "$mem_mb" -lt 512 ]; then
            min=4096
            def=$tcp_def
            max=$target
        else
            if [[ ! "$min" =~ ^[0-9]+$ ]] || [ "$min" -le 0 ]; then min=4096; fi
            if [[ ! "$def" =~ ^[0-9]+$ ]] || [ "$def" -lt "$tcp_def" ]; then def=$tcp_def; fi
            if [[ ! "$max" =~ ^[0-9]+$ ]] || [ "$max" -lt "$target" ]; then max=$target; fi
        fi
        if _xm_sysctl_set "$key" "$min $def $max" "$proc_sys"; then
            lines+=("$key = $min $def $max")
        fi
    done

    for pair in \
        "net.ipv4.tcp_fastopen:3" \
        "net.ipv4.tcp_slow_start_after_idle:0" \
        "net.ipv4.tcp_notsent_lowat:${lowat}" \
        "net.ipv4.tcp_mtu_probing:1" \
        "net.ipv4.tcp_keepalive_time:60" \
        "net.ipv4.tcp_keepalive_intvl:10" \
        "net.ipv4.tcp_keepalive_probes:6"; do
        k_name="${pair%%:*}"
        k_val="${pair#*:}"
        [ -e "${proc_sys}/${k_name//.//}" ] || continue
        if _xm_sysctl_set "$k_name" "$k_val" "$proc_sys"; then
            lines+=("${k_name} = ${k_val}")
        fi
    done

    for key in net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        [ "$cur" -lt "$backlog" ] && cur=$backlog
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    apply_conntrack_tuning || true

    if [ "${#lines[@]}" -eq 0 ]; then
        log_warn "⚠️ 当前环境不支持写入网络内核参数（可能为受限容器），已跳过缓冲区/TFO 调优。"
        return 0
    fi

    tmp=$(mktemp)
    {
        echo "# Generated by xray-xhttp-warp: adaptive RAM-tier buffer & low-latency tuning (${tier_label})"
        printf '%s\n' "${lines[@]}"
    } > "$tmp"
    install -m 0644 "$tmp" "$conf" 2>/dev/null || cp -f "$tmp" "$conf" 2>/dev/null || true
    rm -f "$tmp"

    if command -v sysctl >/dev/null 2>&1; then
        if [ "$proc_sys" = "/proc/sys" ] && [ -z "${XM_SYSCTL_DIR:-}" ]; then
            sysctl -e -p "$conf" >/dev/null 2>&1 || sysctl -p "$conf" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
        else
            sysctl -e -p "$conf" >/dev/null 2>&1 || sysctl -p "$conf" >/dev/null 2>&1 || true
        fi
    fi

    log_info ">>> 网络调优已写入 ${conf} [内存档位: ${tier_label}]，当前生效值："
    for key in \
        net.core.rmem_max net.core.wmem_max net.core.rmem_default net.core.wmem_default \
        net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_fastopen \
        net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat net.ipv4.tcp_mtu_probing \
        net.ipv4.tcp_keepalive_time net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog \
        net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_udp_timeout_stream; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        printf '    %-38s %s\n' "$key" "$(_xm_sysctl_get "$key" "$proc_sys")"
    done
    cur=$(_xm_sysctl_get "net.core.rmem_max" "$proc_sys")
    wcur=$(_xm_sysctl_get "net.core.wmem_max" "$proc_sys")
    if { [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -lt 7340032 ]; } || { [[ "$wcur" =~ ^[0-9]+$ ]] && [ "$wcur" -lt 7340032 ]; }; then
        log_warn "⚠️ rmem_max (${cur}) 或 wmem_max (${wcur}) 未达到 7MB，可能受宿主机/容器限制；QUIC(H3/Hy2) 节点可能出现缓冲区不足警告。"
    else
        log_ok "✅ 自适应 UDP/TCP 缓冲区、TFO、slow_start_after_idle=0、MTU 探测与 conntrack 调优已生效"
    fi
}

enable_bbr() {
    log_info "\n>>> 检查并默认开启系统 TCP BBR + fq 加速与网络参数优化..."
    local proc_sys sysctl_d sysctl_main bbr_conf current_cc current_qdisc new_cc new_qdisc
    proc_sys=$(_xm_proc_sys_dir)
    sysctl_d=$(_xm_sysctl_dir)
    sysctl_main="${XM_SYSCTL_CONF:-/etc/sysctl.conf}"
    bbr_conf="${sysctl_d}/99-bbr.conf"

    current_cc=$(_xm_sysctl_get "net.ipv4.tcp_congestion_control" "$proc_sys")
    [ -n "$current_cc" ] || current_cc="unknown"
    current_qdisc=$(_xm_sysctl_get "net.core.default_qdisc" "$proc_sys")
    [ -n "$current_qdisc" ] || current_qdisc="unknown"

    if [ "$current_cc" = "bbr" ] && [ "$current_qdisc" = "fq" ] && [ -f "$bbr_conf" ]; then
        log_ok "✅ 系统已启用 BBR + fq 加速！当前算法：${current_cc} (队列: ${current_qdisc})"
    else
        [ "$proc_sys" = "/proc/sys" ] && { modprobe tcp_bbr 2>/dev/null || true; }
        mkdir -p "$sysctl_d" 2>/dev/null || true
        if cat > "$bbr_conf" 2>/dev/null << 'BBRCONF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
BBRCONF
        then
            if [ "$proc_sys" = "/proc/sys" ] && [ -f "$sysctl_main" ]; then
                sed -i '/net.core.default_qdisc/d' "$sysctl_main" 2>/dev/null || true
                sed -i '/net.ipv4.tcp_congestion_control/d' "$sysctl_main" 2>/dev/null || true
            fi
            _xm_sysctl_set "net.core.default_qdisc" "fq" "$proc_sys" || true
            _xm_sysctl_set "net.ipv4.tcp_congestion_control" "bbr" "$proc_sys" || true
            if command -v sysctl >/dev/null 2>&1; then
                if [ "$proc_sys" = "/proc/sys" ] && [ -z "${XM_SYSCTL_DIR:-}" ]; then
                    sysctl -e -p "$bbr_conf" >/dev/null 2>&1 || sysctl -p "$bbr_conf" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
                else
                    sysctl -e -p "$bbr_conf" >/dev/null 2>&1 || sysctl -p "$bbr_conf" >/dev/null 2>&1 || true
                fi
            fi
        fi

        new_cc=$(_xm_sysctl_get "net.ipv4.tcp_congestion_control" "$proc_sys")
        [ -n "$new_cc" ] || new_cc="unknown"
        new_qdisc=$(_xm_sysctl_get "net.core.default_qdisc" "$proc_sys")
        [ -n "$new_qdisc" ] || new_qdisc="unknown"
        if [ "$new_cc" = "bbr" ]; then
            log_ok "🎉 已开启 TCP BBR 加速！当前算法：${new_cc} (队列: ${new_qdisc})"
        else
            log_warn "⚠️ 已尝试配置 BBR；若为受限容器环境，BBR 需在宿主机开启。"
        fi
    fi

    apply_net_tuning
    export _BBR_NET_TUNED=1
}

ensure_bbr_and_net_tuning() {
    if [ "${_BBR_NET_TUNED:-0}" != "1" ]; then
        enable_bbr || true
    fi
}

generate_uuid() {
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

resolve_install_uuid() {
    local cfg="${1:-$XRAY_CONFIG}"
    local norm="" input=""

    if [ -n "${CUSTOM_UUID:-}" ]; then
        if norm=$(normalize_uuid_input "$CUSTOM_UUID"); then
            RESOLVED_UUID="$norm"
            log_ok "✅ 将使用指定的自定义 UUID: ${RESOLVED_UUID}"
            return 0
        fi
        log_err "❌ 环境变量 CUSTOM_UUID 格式无效: ${CUSTOM_UUID}（需标准 36 位 UUID 格式）"
        return 1
    fi

    local existing=""
    existing=$(extract_uuid_from_config "$cfg" 2>/dev/null || true)
    if [ -n "$existing" ]; then
        RESOLVED_UUID="$existing"
        log_info "ℹ️ 检测到现有配置中的 UUID，将继续复用: ${RESOLVED_UUID}"
        return 0
    fi

    if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
        RESOLVED_UUID=$(generate_uuid)
        log_ok "✅ [参数迁移] 未指定 --uuid，已自动生成新 UUID: ${RESOLVED_UUID}"
        return 0
    fi

    while true; do
        input=""
        if ! read_tty -p "请输入要复用的旧 UUID [直接回车随机生成新 UUID]: " input; then
            RESOLVED_UUID=$(generate_uuid)
            return 0
        fi
        input=$(echo "$input" | tr -d ' \t\r\n')
        if [ -z "$input" ]; then
            RESOLVED_UUID=$(generate_uuid)
            log_ok "✅ 将随机生成新 UUID: ${RESOLVED_UUID}"
            return 0
        fi
        if norm=$(normalize_uuid_input "$input"); then
            RESOLVED_UUID="$norm"
            log_ok "✅ 将使用自定义 UUID: ${RESOLVED_UUID}"
            return 0
        fi
        log_err "❌ UUID 格式无效（需标准 36 位格式，如 6cde9526-5069-4cab-8cf8-672f78a559c6），请重新输入或直接回车随机生成！"
    done
}

extract_uuid_from_config() {
    local cfg="$1"
    [ -f "$cfg" ] || return 0
    if command -v jq >/dev/null 2>&1; then
        jq -r '(.inbounds // [])[] | select((.protocol // "vless") == "vless") | (.settings.clients // [])[] | .id // empty' "$cfg" 2>/dev/null | grep -E '^[0-9a-fA-F-]{36}$' | head -n1
    else
        grep -oE '"id"[[:space:]]*:[[:space:]]*"[0-9a-fA-F-]{36}"' "$cfg" 2>/dev/null | head -n1 | grep -oE '[0-9a-fA-F-]{36}'
    fi
}

ensure_net_tools() {
    if command -v ss >/dev/null 2>&1 || command -v netstat >/dev/null 2>&1; then
        return 0
    fi
    if command -v apt-get >/dev/null 2>&1 || command -v apk >/dev/null 2>&1; then
        install_pkg iproute2 || true
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        install_pkg iproute || true
    fi
}

check_port_conflict() {
    local proto="$1"
    local port="$2"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    local flag line="" hex_port proc_net have_tool=0 tool_out=""
    proc_net="${XM_PROC_NET_DIR:-${XM_PROC_ROOT:+${XM_PROC_ROOT%/}/net}}"
    [ -n "$proc_net" ] || proc_net="/proc/net"
    if command -v ss >/dev/null 2>&1; then
        [ "$proto" = "udp" ] && flag="-ulnp" || flag="-tlnp"
        if tool_out=$(LC_ALL=C ss "$flag" 2>/dev/null); then
            have_tool=1
            line=$(printf '%s\n' "$tool_out" | awk -v tp="$port" '
                $1 == "State" || $1 == "Netid" { next }
                /"xray"|[0-9]+\/xray([^a-zA-Z0-9_-]|$)/ { next }
                {
                    loc = ($1 ~ /^(tcp|udp)/) ? $5 : $4
                    n = split(loc, a, ":")
                    if (n >= 2 && a[n] == tp) {
                        print $0
                        exit
                    }
                }
            ' || true)
        fi
    elif command -v netstat >/dev/null 2>&1; then
        [ "$proto" = "udp" ] && flag="-uanp" || flag="-tlnp"
        if tool_out=$(LC_ALL=C netstat "$flag" 2>/dev/null); then
            have_tool=1
            line=$(printf '%s\n' "$tool_out" | awk -v pr="$proto" -v tp="$port" '
                tolower($1) ~ ("^" pr "6?$") && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                    if (pr == "tcp" && $6 != "LISTEN") next
                    if ($0 ~ /"xray"|[0-9]+\/xray([^a-zA-Z0-9_-]|$)/) next
                    n = split($4, a, ":")
                    if (n >= 2 && a[n] == tp) {
                        print $0
                        exit
                    }
                }
            ' || true)
        fi
    fi

    if [ -z "$line" ] && { [ "$have_tool" -eq 0 ] || [ "$proc_net" != "/proc/net" ]; }; then
        hex_port=$(printf '%04X' "$port" 2>/dev/null || true)
        if [ -n "$hex_port" ]; then
            local -a pfiles=()
            local pf
            if [ "$proto" = "udp" ]; then
                for pf in "${proc_net}/udp" "${proc_net}/udp6"; do
                    [ -r "$pf" ] && pfiles+=("$pf")
                done
                if [ "${#pfiles[@]}" -gt 0 ]; then
                    line=$(LC_ALL=C awk -v hp=":${hex_port}$" 'FNR > 1 && toupper($2) ~ hp {print "proc-udp:" $2; exit}' "${pfiles[@]}" 2>/dev/null || true)
                fi
            else
                for pf in "${proc_net}/tcp" "${proc_net}/tcp6"; do
                    [ -r "$pf" ] && pfiles+=("$pf")
                done
                if [ "${#pfiles[@]}" -gt 0 ]; then
                    line=$(LC_ALL=C awk -v hp=":${hex_port}$" 'FNR > 1 && toupper($4) == "0A" && toupper($2) ~ hp {print "proc-tcp:" $2; exit}' "${pfiles[@]}" 2>/dev/null || true)
                fi
            fi
            if [ -n "$line" ] && [ "$proc_net" = "/proc/net" ] && is_xray_any_config_port_common "$port" && pgrep -x xray >/dev/null 2>&1; then
                line=""
            fi
        fi
    fi

    [ -z "$line" ] && return 1
    if printf '%s\n' "$line" | grep -qE '"xray"|[0-9]+/xray([^a-zA-Z0-9_-]|$)'; then
        return 1
    fi
    echo "$line"
    return 0
}

check_udp_port_conflict() {
    check_port_conflict udp "$1"
}

is_xray_any_config_port_common() {
    local port="$1"
    local cfg="${2:-$XRAY_CONFIG}"
    [ -f "$cfg" ] && command -v jq >/dev/null 2>&1 || return 1
    jq -e --argjson p "$port" '
        (
            [(.inbounds // [])[] | .port // empty]
            + [(.outbounds // [])[] | select(.tag == "socks-warp") | (.settings.port // .settings.servers[0].port // empty)]
        ) | any(. == $p)
    ' "$cfg" >/dev/null 2>&1
}

is_xray_config_port_used_common() {
    local port="$1"
    local cfg="${2:-$XRAY_CONFIG}"
    [ -f "$cfg" ] && command -v jq >/dev/null 2>&1 || return 1
    jq -e --argjson p "$port" '
        (
            [(.inbounds // [])[] | select(.tag != "xhttp-tunnel-in") | .port // empty]
            + [(.outbounds // [])[] | select(.tag == "socks-warp") | (.settings.port // .settings.servers[0].port // empty)]
        ) | any(. == $p)
    ' "$cfg" >/dev/null 2>&1
}

pick_free_loopback_tcp_port_common() {
    local start_p="${1:-18080}" exclude_list=" ${2:-} " p
    for p in $(seq "$start_p" $((start_p + 100))); do
        case "$exclude_list" in *" ${p} "*) continue ;; esac
        is_xray_config_port_used_common "$p" && continue
        check_port_conflict tcp "$p" >/dev/null 2>&1 && continue
        echo "$p"
        return 0
    done
    return 1
}

pick_free_udp_port_common() {
    local exclude_list=" ${1:-} " p
    for p in 8443 8444 2053 2083 2087 2096 $(seq 8445 8545); do
        case "$exclude_list" in *" ${p} "*) continue ;; esac
        is_xray_config_port_used_common "$p" && continue
        check_port_conflict udp "$p" >/dev/null 2>&1 && continue
        echo "$p"
        return 0
    done
    return 1
}

resolve_free_port() {
    local proto="$1"
    local port="$2"
    local label="${3:-$proto}"
    local hint="${4:-}"
    local conflict input
    while conflict=$(check_port_conflict "$proto" "$port"); do
        log_warn "⚠️ 检测到 ${label} ${port} 端口已被其他进程占用: ${conflict}"
        if [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; then
            if [ "$proto" = "tcp" ] && input=$(pick_free_loopback_tcp_port_common 18080 "$port"); then
                log_warn "⚠️ 当前为非交互终端环境，已自动改用空闲端口: ${input}"
                RESOLVED_PORT="$input"
                return 0
            elif [ "$proto" = "udp" ] && input=$(pick_free_udp_port_common "$port ${PORT_H3:-} ${HY2_PORT:-}"); then
                log_warn "⚠️ 当前为非交互终端环境，已自动改用空闲 UDP 端口: ${input}"
                RESOLVED_PORT="$input"
                return 0
            fi
            log_err "❌ ${label} ${port} 端口已被占用且当前无交互终端！"
            return 1
        fi
        while true; do
            read_tty -r -p "请输入自定义 ${label} 监听端口 (${hint}，直接回车中止安装): " input || return 1
            [ -z "$input" ] && { log_err "❌ 已中止安装，请先释放 ${port} 端口或指定有效端口。"; return 1; }
            input=$(printf '%s' "$input" | tr -d ' \t\r\n')
            if [[ "$input" =~ ^[0-9]+$ ]] && [ "$input" -ge 1 ] && [ "$input" -le 65535 ]; then
                port="$input"
                break
            fi
            log_err "❌ 端口必须是 1-65535 之间的数字！"
        done
    done
    RESOLVED_PORT="$port"
}

_fw_common_parse_args() {
    _FW_PROTO=""
    _FW_SEGS=()
    local a1 a2 raw_ports=""
    a1=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    a2=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    if [ "$a1" = "tcp" ] || [ "$a1" = "udp" ]; then
        _FW_PROTO="$a1"
        raw_ports="$a2"
    elif [ "$a2" = "tcp" ] || [ "$a2" = "udp" ]; then
        _FW_PROTO="$a2"
        raw_ports="$a1"
    else
        return 1
    fi
    [ -n "$raw_ports" ] || return 1
    local IFS=',' seg s e
    for seg in $raw_ports; do
        seg="${seg//:/-}"
        if [[ "$seg" =~ ^[0-9]+$ ]]; then
            [ "$seg" -ge 1 ] && [ "$seg" -le 65535 ] || return 1
            _FW_SEGS+=("$seg")
        elif [[ "$seg" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            s="${BASH_REMATCH[1]}"; e="${BASH_REMATCH[2]}"
            [ "$s" -ge 1 ] && [ "$e" -le 65535 ] && [ "$s" -le "$e" ] || return 1
            _FW_SEGS+=("${s}-${e}")
        else
            return 1
        fi
    done
    [ "${#_FW_SEGS[@]}" -gt 0 ]
}

_fw_common_resolve_nft_paths() {
    local base_etc="/etc/xray"
    if [ -n "${XM_ETC_DIR:-}" ]; then
        base_etc="$XM_ETC_DIR"
    elif [ -n "${XRAY_CONFIG:-}" ] && [ "$XRAY_CONFIG" != "/etc/xray/config.json" ]; then
        base_etc=$(dirname "$XRAY_CONFIG")
    elif [ -n "${CONFIG:-}" ] && [ "$CONFIG" != "/etc/xray/config.json" ]; then
        base_etc=$(dirname "$CONFIG")
    fi
    if [ -n "${NFT_PORTS_CONF:-}" ] && { [ "$NFT_PORTS_CONF" != "/etc/xray/nft_ports.conf" ] || [ "$base_etc" = "/etc/xray" ]; }; then
        _FW_NFT_CONF="$NFT_PORTS_CONF"
    else
        _FW_NFT_CONF="${base_etc}/nft_ports.conf"
    fi
    if [ -n "${NFT_PORTS_SCRIPT:-}" ] && { [ "$NFT_PORTS_SCRIPT" != "/etc/xray/nft_ports_apply.sh" ] || [ "$base_etc" = "/etc/xray" ]; }; then
        _FW_NFT_SCRIPT="$NFT_PORTS_SCRIPT"
    else
        _FW_NFT_SCRIPT="${base_etc}/nft_ports_apply.sh"
    fi
    _FW_NFT_UNIT="${NFT_PORTS_UNIT:-/etc/systemd/system/xray-nft-ports.service}"
}

_fw_common_retrigger_hy2_hop() {
    local hop_sh="${HY2_HOP_SCRIPT:-/etc/xray/hy2_hop_apply.sh}"
    if [ -x "$hop_sh" ]; then
        "$hop_sh" start >/dev/null 2>&1 || true
    fi
}

_fw_common_ensure_nft_persistence() {
    _fw_common_resolve_nft_paths
    mkdir -p "$(dirname "$_FW_NFT_SCRIPT")"
    cat > "$_FW_NFT_SCRIPT" << 'NFT_APPLY_EOF'
#!/bin/bash
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "/etc/xray")
CONF="${NFT_PORTS_CONF:-${SELF_DIR}/nft_ports.conf}"
ACTION="${1:-start}"

command -v nft >/dev/null 2>&1 || exit 0
[ -f "$CONF" ] || exit 0

nft_rs=$(nft list ruleset 2>/dev/null || true)
[ -n "$nft_rs" ] || exit 0

nft_targets=$(printf '%s\n' "$nft_rs" | awk '
    /^table[[:space:]]+/ { fam=$2; tbl=$3; gsub(/\{/,"",tbl); in_chn=0 }
    /^[[:space:]]*chain[[:space:]]+/ { chn=$2; gsub(/\{/,"",chn); in_chn=1; is_in=0; has_drop=0 }
    in_chn && /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/ {
        is_in=1
        if ($0 ~ /policy[[:space:]]+(drop|reject)/) has_drop=1
    }
    in_chn && is_in && /(^|[[:space:]])(drop|reject)([[:space:];]|$)/ { has_drop=1 }
    in_chn && /^[[:space:]]*\}/ {
        if (is_in && has_drop && (fam == "inet" || fam == "ip" || fam == "ip6") && tbl != "" && tbl != "xray_hy2_hop" && tbl != "firewalld" && tbl !~ /^ufw/ && chn != "") {
            print fam, tbl, chn
        }
        in_chn=0
    }
')
[ -n "$nft_targets" ] || exit 0

if [ "$ACTION" = "stop" ] || [ "$ACTION" = "flush" ]; then
    while read -r proto seg; do
        [[ "$proto" =~ ^(tcp|udp)$ ]] && [[ "$seg" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
        while read -r fam tbl chn; do
            [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
            handles=$(nft -a list chain "$fam" "$tbl" "$chn" 2>/dev/null | awk -v p="$proto" -v s="$seg" '
                $0 ~ ("(^|[[:space:]])" p "[[:space:]]+dport[[:space:]]+" s "[[:space:]]+accept([[:space:];]|$)") {
                    for (i = 1; i <= NF; i++) if ($i == "handle" && (i + 1) <= NF) print $(i + 1)
                }
            ' || true)
            for h in $handles; do
                nft delete rule "$fam" "$tbl" "$chn" handle "$h" >/dev/null 2>&1 || true
            done
        done <<< "$nft_targets"
    done < "$CONF"
    exit 0
fi

nft_ok=0
nft_fail=0
while read -r fam tbl chn; do
    [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
    chain_txt=$(nft list chain "$fam" "$tbl" "$chn" 2>/dev/null || true)
    while read -r proto seg; do
        [[ "$proto" =~ ^(tcp|udp)$ ]] && [[ "$seg" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
        if printf '%s\n' "$chain_txt" | grep -qE "(^|[[:space:]])${proto}[[:space:]]+dport[[:space:]]+${seg}[[:space:]]+accept([[:space:];]|$)"; then
            nft_ok=1
        elif nft insert rule "$fam" "$tbl" "$chn" "$proto" dport "$seg" accept >/dev/null 2>&1; then
            nft_ok=1
        else
            nft_fail=1
        fi
    done < "$CONF"
done <<< "$nft_targets"

if [ "$nft_fail" -eq 1 ]; then
    exit 2
fi
if [ "$nft_ok" -eq 1 ] && [ "${NFT_APPLY_VERBOSE:-0}" = "1" ]; then
    echo "APPLIED"
fi
exit 0
NFT_APPLY_EOF
    chmod 755 "$_FW_NFT_SCRIPT"

    if is_systemd && [ -w "$(dirname "$_FW_NFT_UNIT")" ]; then
        cat > "$_FW_NFT_UNIT" << UNIT_EOF
[Unit]
Description=Xray & SSH Managed nftables Input Port Allowances
After=network-pre.target nftables.service
PartOf=nftables.service
Before=xray.service

[Service]
Type=oneshot
ExecStart=${_FW_NFT_SCRIPT} start
ExecStop=${_FW_NFT_SCRIPT} stop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$(basename "$_FW_NFT_UNIT")" >/dev/null 2>&1 || true
    fi
}

_fw_common_nft_conf_upsert() {
    local proto="$1" seg="$2"
    _fw_common_resolve_nft_paths
    mkdir -p "$(dirname "$_FW_NFT_CONF")"
    local tmp_f
    tmp_f=$(umask 077 && mktemp "${_FW_NFT_CONF}.XXXXXX")
    {
        [ -f "$_FW_NFT_CONF" ] && awk 'NF>=2 && ($1=="tcp" || $1=="udp") && $2 ~ /^[0-9]+(-[0-9]+)?$/ {print $1, $2}' "$_FW_NFT_CONF" 2>/dev/null || true
        printf '%s %s\n' "$proto" "$seg"
    } | awk '!seen[$1 " " $2]++' > "$tmp_f"
    chmod 600 "$tmp_f"
    mv -f "$tmp_f" "$_FW_NFT_CONF"
}

_fw_common_nft_conf_remove() {
    local proto="$1" seg="$2"
    _fw_common_resolve_nft_paths
    [ -f "$_FW_NFT_CONF" ] || return 0
    local tmp_f
    tmp_f=$(umask 077 && mktemp "${_FW_NFT_CONF}.XXXXXX")
    awk -v p="$proto" -v s="$seg" 'NF>=2 && !($1==p && $2==s) {print $1, $2}' "$_FW_NFT_CONF" 2>/dev/null > "$tmp_f" || true
    chmod 600 "$tmp_f"
    mv -f "$tmp_f" "$_FW_NFT_CONF"
}

open_firewall_port() {
    _fw_common_parse_args "${1:-}" "${2:-}" || return 1
    local proto="$_FW_PROTO" seg seg_c line_num line6_num
    local -a segs=("${_FW_SEGS[@]}")

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in "${segs[@]}"; do
            ufw allow "${seg//-/:}/${proto}" >/dev/null 2>&1 || true
        done
        _fw_common_retrigger_hy2_hop
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for seg in "${segs[@]}"; do
            firewall-cmd --add-port="${seg}/${proto}" --permanent >/dev/null 2>&1 || true
        done
        firewall-cmd --reload >/dev/null 2>&1 || true
        _fw_common_retrigger_hy2_hop
    else
        if command -v iptables >/dev/null 2>&1; then
            if iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                local v4_changed=0
                for seg in "${segs[@]}"; do
                    seg_c="${seg//-/:}"
                    if ! iptables -C INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; then
                        line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="0.0.0.0/0" && ($5=="0.0.0.0" || $5=="0.0.0.0/0") {print $1; exit}')
                        [ -z "$line_num" ] && line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                        if [ -n "$line_num" ]; then
                            iptables -I INPUT "$line_num" -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v4_changed=1 || true
                        else
                            iptables -A INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v4_changed=1 || true
                        fi
                    fi
                done
                if [ "$v4_changed" -eq 1 ]; then
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v iptables-save >/dev/null 2>&1; then
                        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
                    fi
                fi
            fi
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            if ip6tables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                local v6_changed=0
                for seg in "${segs[@]}"; do
                    seg_c="${seg//-/:}"
                    if ! ip6tables -C INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; then
                        line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="::/0" && $5=="::/0" {print $1; exit}')
                        [ -z "$line6_num" ] && line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                        if [ -n "$line6_num" ]; then
                            ip6tables -I INPUT "$line6_num" -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v6_changed=1 || true
                        else
                            ip6tables -A INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v6_changed=1 || true
                        fi
                    fi
                done
                if [ "$v6_changed" -eq 1 ]; then
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v ip6tables-save >/dev/null 2>&1; then
                        ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
                    fi
                fi
            fi
        fi
        # 独立于 iptables 评估并持久化 nftables 入站放行规则（防止双栈/多基链环境下 nft 主表拦截及重载/重启丢失）
        if command -v nft >/dev/null 2>&1; then
            for seg in "${segs[@]}"; do
                _fw_common_nft_conf_upsert "$proto" "$seg"
            done
            _fw_common_ensure_nft_persistence
            NFT_PORTS_CONF="$_FW_NFT_CONF" "$_FW_NFT_SCRIPT" start >/dev/null 2>&1 || true
        fi
    fi
}

close_firewall_port() {
    _fw_common_parse_args "${1:-}" "${2:-}" || return 1
    local proto="$_FW_PROTO" seg seg_c
    local -a segs=("${_FW_SEGS[@]}")

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in "${segs[@]}"; do
            ufw delete allow "${seg//-/:}/${proto}" >/dev/null 2>&1 || true
        done
        _fw_common_retrigger_hy2_hop
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local changed=0
        for seg in "${segs[@]}"; do
            firewall-cmd --remove-port="${seg}/${proto}" --permanent >/dev/null 2>&1 && changed=1 || true
        done
        if [ "$changed" -eq 1 ]; then
            firewall-cmd --reload >/dev/null 2>&1 || true
            _fw_common_retrigger_hy2_hop
        fi
    else
        if command -v iptables >/dev/null 2>&1; then
            local v4_rm=0 _g4=0
            for seg in "${segs[@]}"; do
                seg_c="${seg//-/:}"
                _g4=0
                while [ "$_g4" -lt 16 ] && iptables -D INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; do
                    v4_rm=1
                    _g4=$((_g4 + 1))
                done
            done
            if [ "$v4_rm" -eq 1 ]; then
                if command -v netfilter-persistent >/dev/null 2>&1; then
                    netfilter-persistent save >/dev/null 2>&1 || true
                elif [ -d /etc/iptables ] && command -v iptables-save >/dev/null 2>&1; then
                    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
                fi
            fi
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            local v6_rm=0 _g6=0
            for seg in "${segs[@]}"; do
                seg_c="${seg//-/:}"
                _g6=0
                while [ "$_g6" -lt 16 ] && ip6tables -D INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; do
                    v6_rm=1
                    _g6=$((_g6 + 1))
                done
            done
            if [ "$v6_rm" -eq 1 ]; then
                if command -v netfilter-persistent >/dev/null 2>&1; then
                    netfilter-persistent save >/dev/null 2>&1 || true
                elif [ -d /etc/iptables ] && command -v ip6tables-save >/dev/null 2>&1; then
                    ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
                fi
            fi
        fi
        if command -v nft >/dev/null 2>&1; then
            local nft_rs nft_targets fam tbl chn handles h
            nft_rs=$(nft list ruleset 2>/dev/null || true)
            if [ -n "$nft_rs" ]; then
                nft_targets=$(printf '%s\n' "$nft_rs" | awk '
                    /^table[[:space:]]+/ { fam=$2; tbl=$3; gsub(/\{/,"",tbl); in_chn=0 }
                    /^[[:space:]]*chain[[:space:]]+/ { chn=$2; gsub(/\{/,"",chn); in_chn=1; is_in=0 }
                    in_chn && /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/ { is_in=1 }
                    in_chn && /^[[:space:]]*\}/ {
                        if (is_in && (fam == "inet" || fam == "ip" || fam == "ip6") && tbl != "" && tbl != "xray_hy2_hop" && tbl != "firewalld" && tbl !~ /^ufw/ && chn != "") {
                            print fam, tbl, chn
                        }
                        in_chn=0
                    }
                ')
                if [ -n "$nft_targets" ]; then
                    for seg in "${segs[@]}"; do
                        while read -r fam tbl chn; do
                            [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
                            handles=$(nft -a list chain "$fam" "$tbl" "$chn" 2>/dev/null | awk -v p="$proto" -v s="$seg" '
                                $0 ~ ("(^|[[:space:]])" p "[[:space:]]+dport[[:space:]]+" s "[[:space:]]+accept([[:space:];]|$)") {
                                    for (i = 1; i <= NF; i++) if ($i == "handle" && (i + 1) <= NF) print $(i + 1)
                                }
                            ' || true)
                            for h in $handles; do
                                nft delete rule "$fam" "$tbl" "$chn" handle "$h" >/dev/null 2>&1 || true
                            done
                        done <<< "$nft_targets"
                    done
                fi
            fi
            for seg in "${segs[@]}"; do
                _fw_common_nft_conf_remove "$proto" "$seg"
            done
        fi
    fi
}

hy2_normalize_hop_range_common() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n"' | tr ':' '-')
    case "$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')" in
        "") printf '%s' ""; return 0 ;;
        0|off|no|n|none|disable|disabled|false) printf '%s' "off"; return 0 ;;
        1|on|yes|y|true|default) raw="$HY2_HOP_DEFAULT_RANGE" ;;
    esac
    local IFS=',' seg s e out=""
    for seg in $raw; do
        [[ "$seg" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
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

hy2_hop_teardown_common() {
    local prev_range="" b seg
    if [ -f "$HY2_HOP_CONF" ]; then
        prev_range=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if is_systemd && [ -f "$HY2_HOP_UNIT" ]; then
        systemctl stop xray-hy2-hop.service >/dev/null 2>&1 || true
        systemctl disable xray-hy2-hop.service >/dev/null 2>&1 || true
        rm -f "$HY2_HOP_UNIT"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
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
    if [ -n "$prev_range" ]; then
        close_firewall_port "$prev_range" udp || true
    fi
    rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
}

hy2_hop_disable_common() {
    hy2_hop_teardown_common
    mkdir -p "$(dirname "$HY2_HOP_CONF")"
    (
        umask 077
        cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="0"
HY2_HOP_DISABLED="1"
HY2_HOP_RANGE=""
HY2_HOP_TARGET=""
EOF
    )
    chmod 600 "$HY2_HOP_CONF"
}

hy2_hop_setup_common() {
    local raw_range="$1" target_port="$2" h3_port="${3:-0}"
    local norm_range="" IFS=',' seg s e
    if ! norm_range=$(hy2_normalize_hop_range_common "$raw_range") || [ -z "$norm_range" ] || [ "$norm_range" = "off" ]; then
        log_warn "⚠️ 端口跳跃范围无效 (${raw_range})，已跳过端口跳跃配置。"
        return 1
    fi
    for seg in $norm_range; do
        s="${seg%-*}"; e="${seg#*-}"
        if [[ "$h3_port" =~ ^[0-9]+$ ]] && [ "$h3_port" -ge "$s" ] && [ "$h3_port" -le "$e" ]; then
            log_warn "⚠️ 跳跃范围 ${seg} 包含 XHTTP-H3 端口 ${h3_port}/udp，为防止劫持 H3 流量已跳过端口跳跃配置。"
            return 1
        fi
    done

    local prev_rg=""
    if [ -f "$HY2_HOP_CONF" ]; then
        prev_rg=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if [ -n "$prev_rg" ] && [ "$prev_rg" != "$norm_range" ]; then
        close_firewall_port "$prev_rg" udp || true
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

    cat > "$HY2_HOP_SCRIPT" << 'HOP_SCRIPT'
#!/bin/bash
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
CONF="${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}"
ACTION="${1:-start}"

clear_rules() {
    local b _g
    for b in iptables ip6tables; do
        command -v "$b" >/dev/null 2>&1 || continue
        _g=0
        while [ "$_g" -lt 16 ] && "$b" -t nat -D PREROUTING -p udp -j XRAY_HY2_HOP 2>/dev/null; do _g=$((_g + 1)); done
        "$b" -t nat -F XRAY_HY2_HOP 2>/dev/null || true
        "$b" -t nat -X XRAY_HY2_HOP 2>/dev/null || true
        _g=0
        while [ "$_g" -lt 16 ] && "$b" -D INPUT -p udp -j XRAY_HY2_HOP_IN 2>/dev/null; do _g=$((_g + 1)); done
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
    local IFS=',' seg
    local -a SEGS=()
    read -r -a SEGS <<< "$RG"
    for seg in "${SEGS[@]}"; do
        "$b" -t nat -A XRAY_HY2_HOP -p udp --dport "${seg//-/:}" -j REDIRECT --to-ports "$TG" || return 1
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
    # 仅将公网全局单播 IPv6 (2000::/3) 计为必须启用 IPv6 NAT，排除 Docker/Tailscale 的 fd00::/fc00:: ULA 地址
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

# 若 nft 不可用但单协议栈 iptables 已能工作，回退保留可用的单栈转发而非彻底放弃
if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    apply_xtables_family iptables && APPLIED=1
    apply_xtables_family ip6tables && APPLIED=1
fi

if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    exit 1
fi
if [ -w /proc/sys/net/netfilter/nf_conntrack_max ]; then
    _kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 1048576)
    [[ "$_kb" =~ ^[0-9]+$ ]] || _kb=1048576
    _mb=$(( _kb / 1024 ))
    if [ "$_mb" -lt 512 ]; then _ct=65536
    elif [ "$_mb" -lt 2048 ]; then _ct=131072
    else _ct=262144; fi
    _cur=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)
    [[ "$_cur" =~ ^[0-9]+$ ]] || _cur=0
    [ "$_cur" -lt "$_ct" ] && _cur="$_ct"
    ( printf '%s\n' "$_cur" > /proc/sys/net/netfilter/nf_conntrack_max ) 2>/dev/null || true
    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        _th=$(( _cur / 4 ))
        _ch=$(tr -d ' \t\r\n' < /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || echo 0)
        [[ "$_ch" =~ ^[0-9]+$ ]] || _ch=0
        [ "$_ch" -lt "$_th" ] && { ( printf '%s\n' "$_th" > /sys/module/nf_conntrack/parameters/hashsize ) 2>/dev/null || true; }
    fi
    [ -w /proc/sys/net/netfilter/nf_conntrack_udp_timeout ] && { ( printf '20\n' > /proc/sys/net/netfilter/nf_conntrack_udp_timeout ) 2>/dev/null || true; }
    [ -w /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream ] && { ( printf '60\n' > /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream ) 2>/dev/null || true; }
fi
exit 0
HOP_SCRIPT
    chmod 700 "$HY2_HOP_SCRIPT"

    if ! "$HY2_HOP_SCRIPT" start; then
        rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
        log_warn "⚠️ 当前内核不支持 NAT PREROUTING REDIRECT，已自动跳过服务端端口跳跃转发。"
        return 1
    fi
    apply_conntrack_tuning || true

    open_firewall_port udp "$target_port" || true
    open_firewall_port udp "$norm_range" || true

    if is_systemd; then
        cat > "$HY2_HOP_UNIT" << UNIT_EOF
[Unit]
Description=Xray Hysteria2 UDP Port Hopping Redirect Rules
After=network-pre.target ufw.service firewalld.service netfilter-persistent.service iptables.service ip6tables.service nftables.service
PartOf=firewalld.service nftables.service netfilter-persistent.service ufw.service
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
    log_ok "✅ 已应用 Hysteria2 UDP 端口跳跃转发: ${norm_range}/udp -> ${target_port}/udp"
    return 0
}

generate_ech_server_keys() {
    local outer_sni="${1:-$ECH_DEFAULT_OUTER_SNI}"
    [ -x "$XRAY_BIN" ] || return 1
    local raw keys
    raw=$("$XRAY_BIN" tls ech --serverName "$outer_sni" 2>/dev/null || true)
    keys=$(printf '%s\n' "$raw" | awk '/^ECH server keys:/{f=2;next} f==2 && NF{print; exit}' | tr -d ' \r\n')
    [ -n "$keys" ] || return 1
    printf '%s' "$keys"
}

validate_ech_server_keys() {
    local keys="${1:-}"
    [ -n "$keys" ] && [ -x "$XRAY_BIN" ] || return 1
    local raw cfg
    raw=$("$XRAY_BIN" tls ech -i "$keys" 2>/dev/null || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    [ -n "$cfg" ]
}

normalize_xhttp_path() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    [ -n "$raw" ] || return 1
    [[ "$raw" != *[[:space:]\"\'\\]* ]] || return 1
    [[ "$raw" == /* ]] || raw="/${raw}"
    printf '%s' "$raw"
}

print_install_cli_help() {
    cat << 'EOF'
用法:
  bash install.sh [all|tunnel|reinstall|warp|xray|cert|bbr|uninstall] [迁移/无人值守参数...]

明文迁移与非交互安装参数 (支持由 'xm migrate' 一键导出):
  --reissue-cert              强制弹出 SSL 证书申请菜单重新签发证书，签完后其余配置全自动完成
  --keep-cert                 优先直接复用本机 /etc/xray/cert 现有有效证书（不存在时再弹出申请菜单）
  --uuid <UUID>               指定 36 位标准节点 UUID
  --port-xc <端口>            指定 XHTTP TCP/CDN 监听端口 (默认 443)
  --path-xc <路径>            指定 XHTTP TCP/CDN 路径 (如 /<UUID>-xc)
  --port-h3 <端口>            指定 XHTTP H3/UDP 监听端口 (默认 8443)
  --path-h3 <路径>            指定 XHTTP H3/UDP 路径 (如 /<UUID>-xu)
  --ech-keys <密钥串>         指定直连 XHTTP / Vision 服务端 ECH 密钥对 (echServerKeys)
  --ech-direct <on|off>       开启或关闭直连 XHTTP 节点 ECH
  --ech-cdn <配置串|off>      指定优选 CDN 订阅客户端 ECH 参数或设为 off 关闭
  --hy2 / --no-hy2            启用或不启用 Hysteria2 UDP 节点 (默认锁定 BBR standard 防断流)
  --vision                    启用直连 VLESS RAW + TLS + Vision，原生新装默认开启 9443/tcp
  --no-vision                 不安装 Vision，迁移时保留关闭状态
  --vision-port <端口>        指定 Vision TCP 端口并启用节点
  --vision-ech off|follow     迁移时关闭 Vision ECH 或跟随 XHTTP
  --vision-ech-keys <密钥串>  迁移独立的 Vision ECH 服务端密钥
  --hy2-port <端口>           指定 Hysteria2 UDP 监听端口 (如 18443)
  --hy2-auth <密码>           指定 Hysteria2 认证密码
  --hy2-obfs <密码>           指定 Hysteria2 Salamander UDP 混淆密码
  --hy2-no-obfs               启用 Hysteria2 但关闭 Salamander UDP 混淆
  --hy2-bbr                   Hysteria2 使用 BBR standard 默认预设
  --hy2-bbr-profile <档位>    指定 Hysteria2 BBR 档位: standard (默认) | conservative | aggressive
  --hy2-reno                  Hysteria2 使用传统 Reno 拥塞控制算法
  --hy2-brutal <上行/下行>    可选开启 Hysteria2 Brutal 带宽限速 Mbps (如 30/200；填 0 或 bbr 用默认 BBR)
  --hy2-hop <端口段|on|off>   指定 Hysteria2 UDP 端口跳跃范围并下发 &mport= (默认自动开启 20000-20999)
  --hy2-no-hop                关闭 Hysteria2 UDP 端口跳跃 (覆盖默认开启)
  --hy2-ech-keys <密钥串>     指定 Hysteria2 节点独立服务端 ECH 密钥对 (echServerKeys)
  --hy2-ech <on|off>          开启或关闭 Hysteria2 节点 ECH
  --cf-domain <域名>          (隧道模式/附加隧道) 指定 Cloudflare Tunnel 绑定域名
  --cf-port <端口>            (隧道模式/附加隧道) 指定本地回源监听端口 (默认 8080)
  --cf-token <Token>          (隧道模式/附加隧道) 指定 Cloudflare Tunnel Token
  --cf-proto <auto|http2|quic|default> (隧道模式/附加隧道) 隧道回源协议: auto(实测择优) | http2(H2/TCP+BBR) | quic(H3/UDP) | default(原生auto)
  --cf-ip-version <auto|4|6>  (隧道模式/附加隧道) 指定 cloudflared 连接边缘的 IP 协议栈: auto(按本机连通性自动适配) | 4 | 6
  --cf-cdn <地址列表>         (隧道模式/附加隧道) 指定优选 CDN 域名/IP 列表 (逗号分隔多个 host[:port]，默认回退 www.shopify.com:443)
  --path-xt <路径>            (隧道模式/附加隧道) 指定隧道节点 XHTTP 路径
  --warp-mode <auto|wg|client> 指定 WARP 出站引擎: auto(自适应) | wg(Xray内置用户态WireGuard，跨发行版省内存) | client(官方warp-svc)
  --warp-license <密钥>       指定 Cloudflare WARP+ 许可证密钥并自动绑定
  --warp-endpoint <地址:端口> (原生/隧道通用) 指定内置 WireGuard WARP 对端 Endpoint (如 162.159.192.1:2408)
  --warp-port <端口>          (原生 client 模式) 指定本地 WARP SOCKS5 代理端口 (默认 40000)
  --loglevel <级别>           指定 Xray 运行日志级别: error (默认) | warning | info | debug | none
  --routing-b64 <Base64>      指定自定义分流规则紧凑 Base64 串 (.routing: domainStrategy + rules，由 xm migrate 自动导出)
  --routing-json <JSON>       指定自定义分流规则原始 JSON 对象 (与 --routing-b64 等价，便于手工编写)
  --ip-stack <auto|v4|v6|dual> 指定目标机 IP 协议栈适配策略 (默认 auto 自动探测单栈/双栈并补齐出口兜底)
EOF
}

parse_install_cli_args() {
    [ "$#" -gt 0 ] || return 0
    local opt="" val="" has_eq=0 norm=""
    while [ "$#" -gt 0 ]; do
        opt="$1"
        has_eq=0
        val=""
        if [[ "$opt" == --*=* ]]; then
            val="${opt#*=}"
            opt="${opt%%=*}"
            has_eq=1
        fi

        _need_val() {
            if [ "$has_eq" -eq 1 ]; then
                printf '%s' "$val"
                return 0
            fi
            if [ "$#" -lt 2 ]; then
                log_err "❌ 参数 ${opt} 缺少对应的值！"
                exit 1
            fi
            printf '%s' "$2"
        }

        case "$opt" in
            --help|-h)
                print_install_cli_help
                exit 0
                ;;
            --mode)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                case "$val" in
                    all|native) export MIGRATE_CLI_MODE=1 MIGRATE_MODE_TARGET="all" ;;
                    tunnel|container) export MIGRATE_CLI_MODE=1 MIGRATE_MODE_TARGET="tunnel" ;;
                    *) log_err "❌ --mode 参数值无效 (${val})，仅支持 all 或 tunnel！"; exit 1 ;;
                esac
                shift
                ;;
            --reissue-cert)
                export MIGRATE_CLI_MODE=1 MIGRATE_REISSUE_CERT=1
                shift
                ;;
            --keep-cert)
                export MIGRATE_CLI_MODE=1 MIGRATE_REISSUE_CERT=0
                shift
                ;;
            --uuid)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_uuid_input "$val"); then
                    log_err "❌ --uuid 格式无效: ${val}（需标准 36 位 UUID 格式）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 CUSTOM_UUID="$norm"
                shift
                ;;
            --port-xc)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log_err "❌ --port-xc 端口无效: ${val}（需 1-65535）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_PORT_XC="$val"
                shift
                ;;
            --path-xc)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_xhttp_path "$val"); then
                    log_err "❌ --path-xc 路径格式无效: ${val}"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_PATH_XC="$norm"
                shift
                ;;
            --port-h3)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log_err "❌ --port-h3 端口无效: ${val}（需 1-65535）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_PORT_H3="$val"
                shift
                ;;
            --path-h3)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_xhttp_path "$val"); then
                    log_err "❌ --path-h3 路径格式无效: ${val}"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_PATH_H3="$norm"
                shift
                ;;
            --ech-keys)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n')
                if [[ ! "$val" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
                    log_err "❌ --ech-keys 格式无效！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_ECH_KEYS="$val" MIGRATE_ECH_DIRECT="on"
                shift
                ;;
            --ech-direct)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                case "$val" in
                    on|1|true) export MIGRATE_CLI_MODE=1 MIGRATE_ECH_DIRECT="on" ;;
                    off|0|false) export MIGRATE_CLI_MODE=1 MIGRATE_ECH_DIRECT="off" MIGRATE_ECH_KEYS="" ;;
                    *) log_err "❌ --ech-direct 仅支持 on 或 off！"; exit 1 ;;
                esac
                shift
                ;;
            --ech-cdn)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d '\r\n"')
                [ -z "$val" ] && { log_err "❌ --ech-cdn 参数不能为空！"; exit 1; }
                export MIGRATE_CLI_MODE=1 MIGRATE_ECH_CDN="$val"
                shift
                ;;
            --no-vision)
                [ "$has_eq" -eq 0 ] || { log_err "--no-vision 不接受参数"; exit 1; }
                export SKIP_VISION=1 MIGRATE_VISION_PORT=""
                shift
                ;;
            --vision)
                [ "$has_eq" -eq 0 ] || { log_err "请用 --vision-port 指定端口"; exit 1; }
                export SKIP_VISION=0 MIGRATE_VISION_PORT="${MIGRATE_VISION_PORT:-9443}"
                shift
                ;;
            --vision-port)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! [[ "$val" =~ ^[1-9][0-9]{0,4}$ ]] || (( val > 65535 )); then
                    log_err "Vision 端口无效，请输入 1 到 65535 的整数"
                    exit 1
                fi
                export SKIP_VISION=0 MIGRATE_VISION_PORT="$val"
                shift
                ;;
            --hy2)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1
                shift
                ;;
            --no-hy2)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=0
                shift
                ;;
            --hy2-port)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log_err "❌ --hy2-port 端口无效: ${val}（需 1-65535）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_PORT="$val"
                shift
                ;;
            --hy2-auth)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d '\r\n')
                [ -z "$val" ] && { log_err "❌ --hy2-auth 密码不能为空！"; exit 1; }
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_AUTH="$val"
                shift
                ;;
            --hy2-obfs)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d '\r\n')
                [ -z "$val" ] && { log_err "❌ --hy2-obfs 混淆密码不能为空！"; exit 1; }
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_OBFS="$val" MIGRATE_HY2_NO_OBFS=0
                shift
                ;;
            --hy2-no-obfs)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_NO_OBFS=1 MIGRATE_HY2_OBFS=""
                shift
                ;;
            --hy2-bbr)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="bbr" MIGRATE_HY2_BBR_PROFILE="standard" MIGRATE_HY2_BRUTAL=""
                shift
                ;;
            --hy2-bbr-profile)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
                case "$val" in
                    standard|conservative|aggressive)
                        export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="bbr" MIGRATE_HY2_BBR_PROFILE="$val" MIGRATE_HY2_BRUTAL=""
                        ;;
                    *)
                        log_err "❌ --hy2-bbr-profile 档位无效 (${val})，仅支持 standard、conservative 或 aggressive！"
                        exit 1
                        ;;
                esac
                shift
                ;;
            --hy2-reno)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="reno" MIGRATE_HY2_BBR_PROFILE="" MIGRATE_HY2_BRUTAL=""
                shift
                ;;
            --hy2-brutal)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n')
                case "$val" in
                    0|off|OFF|bbr|BBR|standard|STANDARD)
                        export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="bbr" MIGRATE_HY2_BBR_PROFILE="standard" MIGRATE_HY2_BRUTAL=""
                        ;;
                    conservative|CONSERVATIVE|aggressive|AGGRESSIVE)
                        export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="bbr" MIGRATE_HY2_BBR_PROFILE="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')" MIGRATE_HY2_BRUTAL=""
                        ;;
                    reno|RENO)
                        export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="reno" MIGRATE_HY2_BBR_PROFILE="" MIGRATE_HY2_BRUTAL=""
                        ;;
                    *)
                        if [[ ! "$val" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
                            log_err "❌ --hy2-brutal 格式无效 (${val})，应为 上行/下行 Mbps 数字（如 30/200）或 bbr/0！"
                            exit 1
                        fi
                        export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_CC="brutal" MIGRATE_HY2_BBR_PROFILE="" MIGRATE_HY2_BRUTAL="$val"
                        ;;
                esac
                shift
                ;;
            --vision-ech-keys)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                [[ "$val" =~ ^[A-Za-z0-9+/=_-]+$ ]] || { log_err "Vision ECH 密钥格式无效"; exit 1; }
                export MIGRATE_CLI_MODE=1 MIGRATE_VISION_ECH_MODE=on MIGRATE_VISION_ECH_KEYS="$val"
                shift
                ;;
            --vision-ech)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                [[ "$val" == off || "$val" == follow ]] || { log_err "请选择 off 或 follow"; exit 1; }
                export MIGRATE_CLI_MODE=1 MIGRATE_VISION_ECH_MODE="$val" MIGRATE_VISION_ECH_KEYS=""
                shift
                ;;
            --hy2-ech-keys)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n')
                if [[ ! "$val" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
                    log_err "❌ --hy2-ech-keys 格式无效！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_ECH_KEYS="$val" MIGRATE_HY2_ECH="on"
                shift
                ;;
            --hy2-ech)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                case "$val" in
                    on|1|true) export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ECH="on" ;;
                    off|0|false) export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ECH="off" MIGRATE_HY2_ECH_KEYS="" ;;
                    *) log_err "❌ --hy2-ech 仅支持 on 或 off！"; exit 1 ;;
                esac
                shift
                ;;
            --hy2-hop|--hy2-mport)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(hy2_normalize_hop_range_common "$val") || [ -z "$norm" ]; then
                    log_err "❌ --hy2-hop 端口跳跃范围无效: ${val}（示例: 20000-20999、on 或 off）"
                    exit 1
                fi
                if [ "$norm" = "off" ]; then
                    export MIGRATE_CLI_MODE=1 MIGRATE_HY2_HOP="off"
                else
                    export MIGRATE_CLI_MODE=1 MIGRATE_HY2_ENABLE=1 MIGRATE_HY2_HOP="$norm"
                fi
                shift
                ;;
            --hy2-no-hop)
                export MIGRATE_CLI_MODE=1 MIGRATE_HY2_HOP="off"
                shift
                ;;
            --cf-domain)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//' | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
                if ! is_valid_cf_tunnel_domain "$val"; then
                    log_err "❌ --cf-domain 域名格式无效: ${val}（需合法域名，禁止填纯 IP 地址）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_CF_DOMAIN="$val"
                shift
                ;;
            --cf-port)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log_err "❌ --cf-port 端口无效: ${val}（需 1-65535）"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_CF_PORT="$val"
                shift
                ;;
            --cf-token)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_and_validate_cf_tunnel_token "$val"); then
                    log_err "❌ --cf-token 不是有效的 Cloudflare Tunnel Token（需以 eyJ 开头的隧道凭据，勿填 DNS API Token 或 UUID）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_CF_TOKEN="$norm"
                shift
                ;;
            --cf-proto|--cf-protocol)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_cf_tunnel_proto_arg "$val"); then
                    log_err "❌ --cf-proto 协议无效: ${val}（可选: auto, http2/h2, quic/h3, default）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_CF_PROTO="$norm"
                shift
                ;;
            --cf-ip-version|--edge-ip-version)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_cf_ip_version_arg "$val"); then
                    log_err "❌ --cf-ip-version 参数无效: ${val}（仅支持 auto、4 或 6）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 OPT_CF_IP_VERSION="$norm" MIGRATE_CF_IP_VERSION="$norm"
                shift
                ;;
            --cf-cdn)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_cf_cdn_endpoints "$val"); then
                    log_err "❌ --cf-cdn 优选地址格式无效: ${val}（示例: www.visa.com:443,104.16.132.229:2053）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 OPT_CF_CDN="$norm" MIGRATE_CF_CDN="$norm"
                shift
                ;;
            --path-xt)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_xhttp_path "$val"); then
                    log_err "❌ --path-xt 路径格式无效: ${val}"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_PATH_XT="$norm"
                shift
                ;;
            --warp-mode)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(normalize_warp_mode_arg "$val"); then
                    log_err "❌ --warp-mode 参数无效: ${val}（仅支持 auto、wg 或 client）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 OPT_WARP_MODE="$norm" MIGRATE_WARP_MODE="$norm"
                shift
                ;;
            --warp-license)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(validate_warp_license_arg "$val"); then
                    log_err "❌ --warp-license 密钥格式无效: ${val}！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 OPT_WARP_LICENSE="$norm" MIGRATE_WARP_LICENSE="$norm"
                shift
                ;;
            --warp-endpoint)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if ! norm=$(validate_warp_endpoint_arg "$val"); then
                    log_err "❌ --warp-endpoint 格式无效: ${val}（示例: 162.159.192.1:2408 或 [2606:4700:d0::a29f:c001]:2408）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 OPT_WARP_ENDPOINT="$norm" MIGRATE_WARP_ENDPOINT="$norm"
                shift
                ;;
            --warp-port|--socks-port)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ] || [ "$val" -gt 65535 ]; then
                    log_err "❌ --warp-port 端口无效: ${val}（需 1-65535）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_WARP_PORT="$val"
                shift
                ;;
            --loglevel|--log-level)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
                case "$val" in
                    error|warning|info|debug|none)
                        export MIGRATE_CLI_MODE=1 MIGRATE_LOGLEVEL="$val"
                        ;;
                    *)
                        log_err "❌ --loglevel 日志级别无效: ${val}（仅支持 error、warning、info、debug 或 none）！"
                        exit 1
                        ;;
                esac
                shift
                ;;
            --routing-b64)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n')
                if [ -z "$val" ] || [[ ! "$val" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
                    log_err "❌ --routing-b64 格式无效（需有效的 Base64 编码字符串）！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_ROUTING_B64="$val" MIGRATE_ROUTING_JSON=""
                shift
                ;;
            --routing-json)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d '\r\n')
                if [ -z "$val" ]; then
                    log_err "❌ --routing-json 参数不能为空！"
                    exit 1
                fi
                export MIGRATE_CLI_MODE=1 MIGRATE_ROUTING_JSON="$val" MIGRATE_ROUTING_B64=""
                shift
                ;;
            --ip-stack)
                val=$(_need_val "$@"); [ "$has_eq" -eq 0 ] && shift
                val=$(printf '%s' "$val" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
                case "$val" in
                    auto) export MIGRATE_CLI_MODE=1 MIGRATE_IP_STACK="auto"; _CACHED_HOST_IP_STACK="" ;;
                    v4|ipv4|4) export MIGRATE_CLI_MODE=1 MIGRATE_IP_STACK="v4"; _CACHED_HOST_IP_STACK="" ;;
                    v6|ipv6|6) export MIGRATE_CLI_MODE=1 MIGRATE_IP_STACK="v6"; _CACHED_HOST_IP_STACK="" ;;
                    dual|v4v6|both) export MIGRATE_CLI_MODE=1 MIGRATE_IP_STACK="dual"; _CACHED_HOST_IP_STACK="" ;;
                    *) log_err "❌ --ip-stack 参数无效 (${val})，仅支持 auto、v4、v6 或 dual！"; exit 1 ;;
                esac
                shift
                ;;
            *)
                log_err "❌ 未知安装参数: ${opt}（执行 'bash install.sh --help' 查看支持的参数）"
                exit 1
                ;;
        esac
    done
    unset -f _need_val 2>/dev/null || true
}

write_migrated_ech_conf() {
    mkdir -p "$(dirname "$ECH_CONF")"
    local cf_en="1" cf_cfg="${ECH_DEFAULT_CF_CONFIG}" dir_dis="0" hy2_dis="0"
    if [ -f "$ECH_CONF" ]; then
        local _e _c _d _h
        _e=$(grep -E '^CF_ECH_ENABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
        _c=$(grep -E '^CF_ECH_CONFIG=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
        _d=$(grep -E '^DIRECT_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
        _h=$(grep -E '^HY2_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
        [ -n "$_e" ] && cf_en="$_e"
        [ -n "$_c" ] && cf_cfg="$_c"
        [ -n "$_d" ] && dir_dis="$_d"
        [ -n "$_h" ] && hy2_dis="$_h"
    fi
    if [ -n "${MIGRATE_ECH_CDN:-}" ]; then
        case "${MIGRATE_ECH_CDN}" in
            off|0|false|none)
                cf_en="0"
                ;;
            *)
                cf_en="1"
                cf_cfg="${MIGRATE_ECH_CDN}"
                ;;
        esac
    fi
    if [ "${MIGRATE_ECH_DIRECT:-}" = "off" ]; then
        dir_dis="1"
    elif [ "${MIGRATE_ECH_DIRECT:-}" = "on" ] || [ -n "${MIGRATE_ECH_KEYS:-}" ]; then
        dir_dis="0"
    fi
    if [ "${MIGRATE_HY2_ECH:-}" = "off" ]; then
        hy2_dis="1"
    elif [ "${MIGRATE_HY2_ECH:-}" = "on" ] || [ -n "${MIGRATE_HY2_ECH_KEYS:-}" ]; then
        hy2_dis="0"
    fi
    (
        umask 077
        cat > "$ECH_CONF" << EOF
CF_ECH_ENABLED="${cf_en}"
CF_ECH_CONFIG="${cf_cfg}"
DIRECT_ECH_DISABLED="${dir_dis}"
HY2_ECH_DISABLED="${hy2_dis}"
VISION_ECH_MODE="${MIGRATE_VISION_ECH_MODE:-follow}"
EOF
    )
    chmod 600 "$ECH_CONF"
}

is_ech_explicitly_disabled() {
    local kind="$1" key_name="" val=""
    case "$kind" in
        direct) key_name="DIRECT_ECH_DISABLED" ;;
        hy2)    key_name="HY2_ECH_DISABLED" ;;
        *)      return 1 ;;
    esac
    [ -f "$ECH_CONF" ] || return 1
    val=$(grep -E "^${key_name}=" "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r\n" || true)
    [ "$val" = "1" ]
}

ensure_default_ech_conf() {
    mkdir -p "$(dirname "$ECH_CONF")"
    if [ ! -f "$ECH_CONF" ]; then
        (
            umask 077
            cat > "$ECH_CONF" << EOF
CF_ECH_ENABLED="1"
CF_ECH_CONFIG="${ECH_DEFAULT_CF_CONFIG}"
DIRECT_ECH_DISABLED="0"
HY2_ECH_DISABLED="0"
EOF
        )
        chmod 600 "$ECH_CONF"
    fi
}

decode_base64_str() {
    local raw="${1:-}" pad_mod
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n' | tr '_-' '/+')
    [ -n "$raw" ] || return 1
    pad_mod=$(( ${#raw} % 4 ))
    if [ "$pad_mod" -eq 2 ]; then
        raw="${raw}=="
    elif [ "$pad_mod" -eq 3 ]; then
        raw="${raw}="
    elif [ "$pad_mod" -eq 1 ]; then
        return 1
    fi
    if printf '%s' "$raw" | base64 -d 2>/dev/null; then
        return 0
    fi
    if command -v openssl >/dev/null 2>&1 && printf '%s' "$raw" | openssl base64 -d -A 2>/dev/null; then
        return 0
    fi
    return 1
}

# 在 --routing-b64 / --routing-json 参数迁移模式下还原自定义分流规则，自动兼容跨模式出站标签并执行 Xray 语法沙箱校验
apply_migrated_routing() {
    local new_cfg="$1"
    [ -n "${MIGRATE_ROUTING_B64:-}${MIGRATE_ROUTING_JSON:-}" ] || return 0
    [ -f "$new_cfg" ] && command -v jq >/dev/null 2>&1 || return 0

    local raw_json="" norm_rt=""
    if [ -n "${MIGRATE_ROUTING_B64:-}" ]; then
        if ! raw_json=$(decode_base64_str "$MIGRATE_ROUTING_B64") || [ -z "$raw_json" ]; then
            log_warn "⚠️ [参数迁移] --routing-b64 Base64 解码失败，已自动回退使用默认标准分流。"
            return 0
        fi
    else
        raw_json="${MIGRATE_ROUTING_JSON:-}"
    fi

    norm_rt=$(printf '%s' "$raw_json" | jq -c '
        if (type == "object") and (has("routing") and (.routing | type == "object")) then .routing else . end
    ' 2>/dev/null || true)

    if [ -z "$norm_rt" ] || ! printf '%s' "$norm_rt" | jq -e '
        (type == "object")
        and ((.rules // null) | type == "array")
        and (((.domainStrategy // "AsIs") as $ds | ["AsIs", "IPIfNonMatch", "IPOnDemand"] | index($ds)) != null)
    ' >/dev/null 2>&1; then
        log_warn "⚠️ [参数迁移] 自定义分流规则 JSON 结构无效（需包含合法 domainStrategy 与 rules 数组），已回退使用默认标准分流。"
        return 0
    fi

    local merged_tmp="${new_cfg}.routing.json" dropped_cnt=0 final_ds="" final_cnt=0
    dropped_cnt=$(jq -r --argjson rt "$norm_rt" '
        ([(.outbounds // [])[].tag]) as $valid_outs
        | [($rt.rules // [])[]
            | (if .outboundTag == "warp-out" then .outboundTag = "warp-v6v4-out" else . end)
            | select(
                (((.outboundTag // "") == "") and ((.balancerTag // "") != ""))
                or (((.outboundTag // "") as $ot | ($valid_outs | index($ot))) != null)
                | not
              )
          ] | length
    ' "$new_cfg" 2>/dev/null || echo 0)

    if jq --argjson rt "$norm_rt" '
        ([(.outbounds // [])[].tag]) as $valid_outs
        | .routing.domainStrategy = ($rt.domainStrategy // "AsIs")
        | .routing.rules = (
            [($rt.rules // [])[]
              | ({"type": "field"} + .)
              | (if .outboundTag == "warp-out" then .outboundTag = "warp-v6v4-out" else . end)
              | select(
                  (((.outboundTag // "") == "") and ((.balancerTag // "") != ""))
                  or (((.outboundTag // "") as $ot | ($valid_outs | index($ot))) != null)
                )
            ]
          )
        | if (.routing.domainStrategy == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
            .routing.rules |= map(select((.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | not))
          elif (.routing.domainStrategy == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0) then
            .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
          else . end
    ' "$new_cfg" > "$merged_tmp" 2>/dev/null && \
       XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$merged_tmp" >/dev/null 2>&1; then
        chmod 600 "$merged_tmp" 2>/dev/null || true
        mv -f "$merged_tmp" "$new_cfg"
        final_ds=$(jq -r '.routing.domainStrategy // "AsIs"' "$new_cfg" 2>/dev/null || echo "AsIs")
        final_cnt=$(jq -r '(.routing.rules // []) | length' "$new_cfg" 2>/dev/null || echo 0)
        if [ "${dropped_cnt:-0}" -gt 0 ]; then
            log_warn "⚠️ [参数迁移] 目标环境当前未启用对应出站，已自动跳过 ${dropped_cnt} 条不兼容分流规则。"
        fi
        log_ok "✅ [参数迁移] 已还原自定义分流规则 (domainStrategy=${final_ds}, 共 ${final_cnt} 条规则)"
    else
        rm -f "$merged_tmp"
        log_warn "⚠️ [参数迁移] 自定义分流规则未通过 Xray 内核语法校验，已自动回退使用默认标准分流。"
    fi
}

# 判断主机/SNI 字符串是否为裸 IPv4 或 IPv6 字面量
is_bare_ip_literal() {
    local h="${1:-}"
    h="${h#[}"
    h="${h%]}"
    [ -n "$h" ] || return 1
    if [[ "$h" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        return 0
    fi
    if [[ "$h" == *:* ]]; then
        return 0
    fi
    return 1
}

# 校验 X.509 证书与私钥是否同时合法、未在 min_sec 秒内过期且公钥严格匹配
is_cert_key_pair_usable() {
    local cert_file="${1:-}"
    local key_file="${2:-}"
    local min_sec="${3:-0}"
    [ -n "$cert_file" ] && [ -s "$cert_file" ] && [ -n "$key_file" ] && [ -s "$key_file" ] || return 1
    [[ "$min_sec" =~ ^[0-9]+$ ]] || min_sec=0
    if ! command -v openssl >/dev/null 2>&1; then
        return 0
    fi
    openssl x509 -in "$cert_file" -noout -checkend "$min_sec" >/dev/null 2>&1 || return 1
    local cert_pub="" key_pub=""
    cert_pub=$(openssl x509 -in "$cert_file" -noout -pubkey 2>/dev/null | tr -d ' \t\r\n' || true)
    key_pub=$( (openssl pkey -in "$key_file" -pubout 2>/dev/null || openssl ec -in "$key_file" -pubout 2>/dev/null || openssl rsa -in "$key_file" -pubout 2>/dev/null) | tr -d ' \t\r\n' || true)
    [ -n "$cert_pub" ] && [ -n "$key_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

# 使用独立临时 OpenSSL 配置文件生成自签名证书（彻底免疫损坏的宿主机 OPENSSL_CONF 与路径转义问题）
generate_self_signed_xray_cert() {
    local out_cert="$1"
    local out_key="$2"
    local host_or_cn="${3:-www.bing.com}"
    local days="${4:-3650}"
    [ -n "$out_cert" ] && [ -n "$out_key" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    [[ "$days" =~ ^[0-9]+$ ]] && [ "$days" -gt 0 ] || days=3650

    local cn="$host_or_cn" san_line=""
    if is_bare_ip_literal "$host_or_cn"; then
        cn="www.bing.com"
        local clean_ip="${host_or_cn#[}"
        clean_ip="${clean_ip%]}"
        san_line="DNS:www.bing.com,IP:${clean_ip}"
    else
        san_line="DNS:${host_or_cn}"
    fi

    mkdir -p "$(dirname "$out_cert")" "$(dirname "$out_key")" 2>/dev/null || return 1
    local tmp_cnf
    tmp_cnf=$(mktemp)
    cat > "$tmp_cnf" << EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_self
prompt = no

[req_dn]
CN = ${cn}

[v3_self]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = ${san_line}
EOF

    local ok=0
    if ( umask 077 && OPENSSL_CONF="$tmp_cnf" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -days "$days" -nodes -config "$tmp_cnf" -extensions v3_self \
        -keyout "$out_key" -out "$out_cert" >/dev/null 2>&1 ) || \
       ( umask 077 && OPENSSL_CONF="$tmp_cnf" openssl req -x509 -newkey rsa:2048 \
        -days "$days" -nodes -config "$tmp_cnf" -extensions v3_self \
        -keyout "$out_key" -out "$out_cert" >/dev/null 2>&1 ); then
        ok=1
    fi
    rm -f "$tmp_cnf"
    [ "$ok" -eq 1 ] || return 1
    chmod 600 "$out_key" 2>/dev/null || true
    chmod 644 "$out_cert" 2>/dev/null || true
    is_cert_key_pair_usable "$out_cert" "$out_key" 0
}

_resolve_acme_home_common() {
    if [ -n "${ACME_HOME:-}" ]; then
        printf '%s' "${ACME_HOME%/}"
        return 0
    fi
    if [ -x "/root/.acme.sh/acme.sh" ]; then
        printf '/root/.acme.sh'
        return 0
    fi
    local cand=""
    for cand in \
        ${SUDO_USER:+"/home/${SUDO_USER}/.acme.sh/acme.sh"} \
        ${HOME:+"${HOME%/}/.acme.sh/acme.sh"} \
        /home/*/.acme.sh/acme.sh; do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        dirname "$cand"
        return 0
    done
    printf '/root/.acme.sh'
}

write_cert_renew_systemd_units_common() {
    local unit_dir="${1:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}}"
    local acme_home
    acme_home="$(_resolve_acme_home_common)"
    local acme_bin="${ACME_BIN:-${acme_home}/acme.sh}"
    mkdir -p "$unit_dir" 2>/dev/null || return 1
    local svc_path="${unit_dir%/}/xray-cert-renew.service"
    local tmr_path="${unit_dir%/}/xray-cert-renew.timer"
    local tmp_s="${svc_path}.tmp.$$" tmp_t="${tmr_path}.tmp.$$"

    cat > "$tmp_s" << EOF
[Unit]
Description=Xray SSL and Short-Lived IP Certificate Auto-Renewal (acme.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=/bin/sh -c '[ -x "${acme_bin}" ] && "${acme_bin}" --cron --home "${acme_home}" >/dev/null 2>&1 || true'
EOF

    cat > "$tmp_t" << 'EOF'
[Unit]
Description=6-Hour Renewal Timer for Xray SSL and Short-Lived IP Certificates

[Timer]
OnCalendar=*-*-* 00/6:15:00
RandomizedDelaySec=900
Persistent=true
Unit=xray-cert-renew.service

[Install]
WantedBy=timers.target
EOF

    chmod 644 "$tmp_s" "$tmp_t" 2>/dev/null || true
    mv -f "$tmp_s" "$svc_path" || { rm -f "$tmp_s" "$tmp_t" 2>/dev/null || true; return 1; }
    mv -f "$tmp_t" "$tmr_path" || { rm -f "$tmp_t" 2>/dev/null || true; return 1; }
    return 0
}

# 检测 X.509 证书是否包含至少一个非 IP 的 DNS: SAN（或无 SAN 扩展时具有非 IP 域名 CN）。
# 域名证书返回 0（可安全开启 rejectUnknownSni: true），裸 IP 证书返回 1（需设 rejectUnknownSni: false）。
cert_has_dns_san() {
    local cert_file="${1:-}"
    [ -n "$cert_file" ] && [ -f "$cert_file" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1

    local san_ext="" dns_tokens="" token="" dval="" has_ip=0 has_dns=0
    san_ext=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null | tr '\r\n' ' ' || true)
    if ! printf '%s\n' "$san_ext" | grep -qiE 'Subject Alternative Name|DNS:|IP Address:|IP:'; then
        san_ext=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' | tr '\r\n' ' ' || true)
    fi
    if printf '%s\n' "$san_ext" | grep -qiE 'Subject Alternative Name|DNS:|IP Address:|IP:'; then
        if printf '%s\n' "$san_ext" | grep -qiE 'IP Address:|(^|[[:space:],])IP:'; then
            has_ip=1
        fi
        dns_tokens=$(printf '%s\n' "$san_ext" | grep -oE 'DNS:[^,[:space:]]+' || true)
        while IFS= read -r token; do
            [ -n "$token" ] || continue
            dval="${token#DNS:}"
            dval="${dval//[[:space:],]/}"
            if [ -n "$dval" ] && ! is_bare_ip_literal "$dval"; then
                has_dns=1
                break
            fi
        done <<< "$dns_tokens"

        if [ "$has_ip" -eq 1 ]; then
            local _iss="" _sub=""
            _iss=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//' | tr -d ' \t\r\n' || true)
            _sub=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' | tr -d ' \t\r\n' || true)
            if [ -z "$_iss" ] || [ "$_iss" = "$_sub" ]; then
                return 1
            fi
        fi
        [ "$has_dns" -eq 1 ] && return 0
        return 1
    fi

    local subj="" cn=""
    subj=$(openssl x509 -in "$cert_file" -noout -subject -nameopt RFC2253 2>/dev/null || openssl x509 -in "$cert_file" -noout -subject 2>/dev/null || true)
    cn=$(printf '%s\n' "$subj" | sed 's/^subject=[[:space:]]*//' | sed -nE 's/.*(^|[,/[:space:]])CN[[:space:]]*=[[:space:]]*([^,/\r\n]+).*/\2/p' | head -n1 | tr -d ' \t\r\n"'\''' || true)
    if [ -n "$cn" ] && ! is_bare_ip_literal "$cn"; then
        return 0
    fi
    return 1
}

# 重跑安装脚本生成新配置时，迁移旧配置中的高级自定义项（Hysteria2 节点、ECH 密钥、自定义分流/XHTTP 参数），
# 并同步升级/保留 TFO sockopt、域名感知 rejectUnknownSni、TLS minVersion 与抗 DPI xhttpSettings，
# 校验失败时自动回退全新基础配置，确保重装既不丢高级设置也绝不破坏可用性。
merge_preserved_xray_state() {
    local old_cfg="$1"
    local new_cfg="$2"
    local mode="${3:-native}"
    local h3_port="${4:-0}"
    local new_cert="${5:-}"
    local new_key="${6:-}"

    [ -f "$old_cfg" ] && [ -f "$new_cfg" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -e . "$old_cfg" >/dev/null 2>&1 || return 0

    local eff_cert="$new_cert" cert_checked="false" has_dns_san="true"
    if [ -z "$eff_cert" ] || [ ! -f "$eff_cert" ]; then
        eff_cert=$(jq -r '(.inbounds // [])[] | select((.streamSettings.security // "") == "tls" and .tag != "hysteria2-in") | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$new_cfg" 2>/dev/null | head -n1 || true)
    fi
    if [ -z "$eff_cert" ] || [ ! -f "$eff_cert" ]; then
        eff_cert=$(jq -r '(.inbounds // [])[] | select((.streamSettings.security // "") == "tls" and .tag != "hysteria2-in") | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$old_cfg" 2>/dev/null | head -n1 || true)
    fi
    if [ -n "$eff_cert" ] && [ -f "$eff_cert" ] && command -v openssl >/dev/null 2>&1; then
        cert_checked="true"
        if cert_has_dns_san "$eff_cert"; then
            has_dns_san="true"
        else
            has_dns_san="false"
        fi
    fi

    local has_vision=0
    if [ "$mode" = native ] && [ "${SKIP_VISION:-0}" != 1 ] && [ -z "${MIGRATE_VISION_PORT:-}" ] && jq -e 'any(.inbounds[]?; .tag == "vision-in")' "$old_cfg" >/dev/null; then
        has_vision=1
    fi
    local has_hy2=0 has_ech=0 has_custom_route=0 has_custom_log=0 has_custom_xhttp=0 needs_schema_upgrade=0
    local def_hy2_ech="" hy2_cert_checked="false" hy2_has_dns_san="$has_dns_san"
    if [ "$mode" = "native" ] && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$old_cfg" >/dev/null 2>&1; then
        has_hy2=1
        local old_hy2_cert="" eff_hy2_cert=""
        old_hy2_cert=$(jq -r '(.inbounds // [])[] | select(.tag == "hysteria2-in") | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$old_cfg" 2>/dev/null | head -n1 || true)
        if [ -n "$new_cert" ] && [ -n "$new_key" ] && [ "$old_hy2_cert" != "/etc/xray/cert/hy2_self.crt" ]; then
            eff_hy2_cert="$new_cert"
        else
            eff_hy2_cert="$old_hy2_cert"
        fi
        if [ -n "$eff_hy2_cert" ] && [ -f "$eff_hy2_cert" ] && command -v openssl >/dev/null 2>&1; then
            hy2_cert_checked="true"
            if cert_has_dns_san "$eff_hy2_cert"; then
                hy2_has_dns_san="true"
            else
                hy2_has_dns_san="false"
            fi
        elif [ "$cert_checked" = "true" ] && [ "$old_hy2_cert" != "/etc/xray/cert/hy2_self.crt" ]; then
            hy2_cert_checked="true"
            hy2_has_dns_san="$has_dns_san"
        fi
        if [ "$hy2_has_dns_san" = "true" ] && ! is_ech_explicitly_disabled hy2 && ! jq -e '(.inbounds // [])[] | select(.tag == "hysteria2-in") | ((.streamSettings.tlsSettings.echServerKeys // "") != "")' "$old_cfg" >/dev/null 2>&1; then
            def_hy2_ech=$(generate_ech_server_keys || true)
        fi
    fi
    if [ "$has_dns_san" = "true" ] && jq -s -e '
        .[0] as $old | .[1] as $new
        | [($old.inbounds // [])[]
            | select(.tag != "hysteria2-in")
            | (.streamSettings.tlsSettings.echServerKeys // "") as $ok
            | select($ok != "")
            | .tag as $t
            | ([($new.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.echServerKeys // ""][0] // "") as $nk
            | select($ok != $nk)
          ] | length > 0
    ' "$old_cfg" "$new_cfg" >/dev/null 2>&1; then
        has_ech=1
    fi
    if jq -e '((.log.loglevel // "error") != "error")' "$old_cfg" >/dev/null 2>&1; then
        has_custom_log=1
    fi
    if jq -e '
        [(.inbounds // [])[]
          | select((.streamSettings.network // "") == "xhttp")
          | .streamSettings.xhttpSettings // {}
          | select(((.host // "") != "") or (((.mode // "auto") != "auto") and ((.mode // "") != "")))
        ] | length > 0
    ' "$old_cfg" >/dev/null 2>&1; then
        has_custom_xhttp=1
    fi
    if jq -e --argjson cert_checked "$cert_checked" --argjson has_dns_san "$has_dns_san" '
        (
          [(.inbounds // [])[]
            | (
                (((.streamSettings.network // "") == "xhttp") and (
                  ((.streamSettings.xhttpSettings.xPaddingBytes // "") == "")
                  or ((.streamSettings.xhttpSettings.scMaxEachPostBytes // 0) == 0)
                  or ((.streamSettings.xhttpSettings.headers.Server // "") == "")
                  or ((.tag != "xhttp-h3-in" and ((.streamSettings.tlsSettings.alpn // []) != ["h3"])) and ((.streamSettings.sockopt.tcpFastOpen // false) != true))
                ))
                or (((.streamSettings.security // "") == "tls") and (
                  ((.streamSettings.tlsSettings.minVersion // "") == "")
                  or ((.streamSettings.tlsSettings | has("rejectUnknownSni")) | not)
                  or ($cert_checked and ((.streamSettings.tlsSettings.rejectUnknownSni // null) != $has_dns_san))
                  or ($cert_checked and ($has_dns_san | not) and ((.streamSettings.tlsSettings.echServerKeys // "") != ""))
                ))
              )
            | select(. == true)
          ] | length > 0
        )
        or (
          [(.outbounds // [])[] | select(.tag == "direct" and .protocol == "freedom") | ((.streamSettings.sockopt.tcpFastOpen // false) != true)] | any
        )
    ' "$new_cfg" >/dev/null 2>&1; then
        needs_schema_upgrade=1
    fi
    if jq -e '
        ((([(.outbounds // [])[].tag] | index("warp-v6v4-out")) != null) or (([(.outbounds // [])[].tag] | index("warp-ipv6-out")) != null) or (([(.outbounds // [])[].tag] | index("warp-out")) != null)) as $has_warp
        | (
            [{"type":"field","outboundTag":"block","ip":["geoip:private"]}]
            + (if $has_warp then [{"type":"field","outboundTag":"warp-v6v4-out","domain":["geosite:openai","geosite:google-deepmind"]}] else [] end)
            + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
          ) as $def_rules
        | ([(.routing.rules // [])[]
            | select(((.ruleTag // "") | startswith("auto-ipstack-")) | not)
            | ({"type":"field"} + .)
            | if .outboundTag == "warp-out" then .outboundTag = "warp-v6v4-out" else . end
          ]) as $user_rules
        | (([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("auto-ipstack-"))] | length) > 0) as $had_auto_stack
        | (if ($had_auto_stack and ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ([ $user_rules[] | select((.ip // null) != null and .ip != ["geoip:private"]) ] | length == 0)) then
             "AsIs"
           else (.routing.domainStrategy // "AsIs") end) as $eff_ds
        | (if ($eff_ds == "AsIs") and ([ $user_rules[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) ] | length == 0) then
             $user_rules + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
           else $user_rules end) as $norm_rules
        | ($eff_ds != "AsIs") or ($norm_rules != $def_rules)
    ' "$old_cfg" >/dev/null 2>&1; then
        has_custom_route=1
    fi

    [ "$has_vision" -eq 0 ] && [ "$has_hy2" -eq 0 ] && [ "$has_ech" -eq 0 ] && [ "$has_custom_route" -eq 0 ] && [ "$has_custom_log" -eq 0 ] && [ "$has_custom_xhttp" -eq 0 ] && [ "$needs_schema_upgrade" -eq 0 ] && return 0

    local items_desc=() ans="y" migrate_user_state="true"
    [ "$has_vision" -eq 1 ] && items_desc+=("TLS Vision 节点")
    [ "$has_hy2" -eq 1 ] && items_desc+=("Hysteria2 节点")
    [ "$has_ech" -eq 1 ] && items_desc+=("TLS ECH 服务端密钥")
    [ "$has_custom_route" -eq 1 ] && items_desc+=("自定义分流规则")
    [ "$has_custom_log" -eq 1 ] && items_desc+=("自定义日志级别")
    [ "$has_custom_xhttp" -eq 1 ] && items_desc+=("自定义 XHTTP 参数")
    if [ "${#items_desc[@]}" -gt 0 ]; then
        log_info "ℹ️ 检测到现有配置中包含已开启的高级设置: ${items_desc[*]}"
        if [ "${REINSTALL_MODE:-0}" != "1" ]; then
            read_tty -p "是否自动迁移并保留上述现有高级配置？[Y/n]: " ans || ans="y"
            if [[ "$ans" == "n" || "$ans" == "N" ]]; then
                log_warn "ℹ️ 已按选择使用全新默认分流与节点配置。"
                [ "$needs_schema_upgrade" -eq 1 ] || return 0
                migrate_user_state="false"
            fi
        fi
    fi

    if [ "$has_vision" = 1 ] && [ "$migrate_user_state" = true ]; then
        if ! jq -es '
            (first(.[0].inbounds[] | select(.tag=="vision-in")) | .port) as $port
            | .[1] | any(.inbounds[]; .tag=="xhttp-cdn-443-in" or .tag=="xhttp-direct-in")
            and (any(.inbounds[]; .port==$port and .tag!="xhttp-h3-in" and .tag!="hysteria2-in") | not)
            and (any(.outbounds[]?; .tag=="socks-warp" and .settings.port==$port) | not)
        ' "$old_cfg" "$new_cfg" >/dev/null; then
            log_err "无法保留 Vision，缺少直连入站或 TCP 端口冲突。请先调整端口。"
            return 1
        fi
    fi
    local vis_mode=follow
    if [ -f "${ECH_CONF:-}" ]; then
        vis_mode=$(grep '^VISION_ECH_MODE=' "$ECH_CONF" | head -n1 | cut -d= -f2 | tr -d '" \r' || true)
    fi
    local merged_tmp="${new_cfg}.merged.json"
    if jq -s \
        --arg vis_mode "$vis_mode" --argjson keep_vision "$has_vision" \
        --arg mode "$mode" \
        --argjson h3p "${h3_port:-0}" \
        --arg ncert "$new_cert" \
        --arg nkey "$new_key" \
        --arg def_hy2_ech "$def_hy2_ech" \
        --argjson cert_checked "$cert_checked" \
        --argjson has_dns_san "$has_dns_san" \
        --argjson hy2_cert_checked "$hy2_cert_checked" \
        --argjson hy2_has_dns_san "$hy2_has_dns_san" \
        --argjson migrate_user "$migrate_user_state" '
        .[0] as $old | .[1] as $new
        | ([($new.outbounds // [])[].tag]) as $valid_outs
        | (if $h3p > 0 then $h3p else ([($new.inbounds // [])[] | select(.tag == "xhttp-h3-in") | .port // 0][0] // 0) end) as $eff_h3p
        | $new
        | if $migrate_user then
            ($old.log.loglevel // "error") as $old_lvl
            | .log.loglevel = $old_lvl
            | (if ($old_lvl == "error" or $old_lvl == "none") then .log.access = "none" else del(.log.access) end)
          else . end
        | .inbounds |= map(
            . as $inb
            | ([($old.inbounds // [])[] | select(.tag == $inb.tag)][0] // {}) as $old_inb
            | ($old_inb.streamSettings.tlsSettings.echServerKeys // "") as $ek
            | ($old_inb.streamSettings.xhttpSettings // {}) as $old_xh
            | (($inb.tag == "xhttp-h3-in") or ($inb.tag == "hysteria2-in") or ((.streamSettings.tlsSettings.alpn // []) == ["h3"])) as $is_quic
            | (if ((.streamSettings.security // "") == "tls") then
                (if $migrate_user and ($ek != "") and (($cert_checked | not) or $has_dns_san) then
                   .streamSettings.tlsSettings.echServerKeys = $ek
                 elif $cert_checked and ($has_dns_san | not) then
                   .streamSettings.tlsSettings |= del(.echServerKeys)
                 else . end)
                | .streamSettings.tlsSettings.minVersion = (if $is_quic then "1.3" else (.streamSettings.tlsSettings.minVersion // "1.2") end)
                | .streamSettings.tlsSettings.rejectUnknownSni = (if $cert_checked then $has_dns_san else (.streamSettings.tlsSettings.rejectUnknownSni // true) end)
              else . end)
            | (if ((.streamSettings.network // "") == "xhttp") then
                .streamSettings.xhttpSettings = (
                  {
                    "mode": "auto",
                    "xPaddingBytes": "100-1000",
                    "scMaxEachPostBytes": 1000000,
                    "scMaxBufferedPosts": 30,
                    "scStreamUpServerSecs": "20-80"
                  }
                  + (.streamSettings.xhttpSettings // {})
                  + (if $migrate_user and (($old_xh.host // "") != "") and ((.streamSettings.xhttpSettings.host // "") == "") then {"host": $old_xh.host} else {} end)
                  + (if $migrate_user and (($old_xh.mode // "") != "") and ($old_xh.mode != "auto") then {"mode": $old_xh.mode} else {} end)
                  | .headers = (
                      {"Server": "nginx"}
                      + (.headers // {})
                      + (if ($inb.tag == "xhttp-cdn-443-in" and $eff_h3p > 0) then {"Alt-Svc": ("h3=\":" + ($eff_h3p | tostring) + "\"; ma=86400")} else {} end)
                    )
                )
                | (if ($is_quic | not) then
                    .streamSettings.sockopt = (
                      {"tcpFastOpen": true, "tcpKeepAliveIdle": 60, "tcpNoDelay": true}
                      + (if ($inb.tag == "xhttp-cdn-443-in" or $inb.tag == "xhttp-tunnel-in") then {"trustedXForwardedFor": ["CF-Connecting-IP"]} else {} end)
                      + (.streamSettings.sockopt // {})
                    )
                  else . end)
              else . end)
          )
        | .outbounds |= map(
            if (.tag == "direct" and .protocol == "freedom") then
              .streamSettings = ((.streamSettings // {}) | .sockopt = ({"tcpFastOpen": true, "tcpKeepAliveIdle": 60, "tcpNoDelay": true} + (.sockopt // {})))
            else . end
          )
        | if $migrate_user and ($mode == "native") then
            ([($old.inbounds // [])[] | select(.tag == "hysteria2-in")][0] // null) as $hy2
            | if ($hy2 != null) and (($hy2.port // 0) != $eff_h3p) then
                ($hy2
                  | (if ($ncert != "" and $nkey != "" and ((.streamSettings.tlsSettings.certificates[0].certificateFile // "") != "/etc/xray/cert/hy2_self.crt")) then
                      .streamSettings.tlsSettings.certificates[0].certificateFile = $ncert
                      | .streamSettings.tlsSettings.certificates[0].keyFile = $nkey
                    else . end)
                  | (if $hy2_cert_checked and ($hy2_has_dns_san | not) then
                      .streamSettings.tlsSettings |= del(.echServerKeys)
                    elif ((.streamSettings.tlsSettings.echServerKeys // "") == "") and ($def_hy2_ech != "") and ((($hy2_cert_checked | not) or $hy2_has_dns_san)) then
                      .streamSettings.tlsSettings.echServerKeys = $def_hy2_ech
                    else . end)
                  | .streamSettings.tlsSettings.minVersion = "1.3"
                  | .streamSettings.tlsSettings.rejectUnknownSni = (if $hy2_cert_checked then $hy2_has_dns_san else (.streamSettings.tlsSettings.rejectUnknownSni // true) end)
                  | (if ((.streamSettings.finalmask.quicParams // null) == null) or ((.streamSettings.finalmask.quicParams | length) == 0) then
                      .streamSettings.finalmask = ((.streamSettings.finalmask // {}) + {"quicParams": {"congestion": "bbr", "bbrProfile": "standard"}})
                    else . end)
                ) as $hy2_fixed
                | .inbounds = ((.inbounds | map(select(.tag != "hysteria2-in"))) + [$hy2_fixed])
              else . end
          else . end
        | if $migrate_user and ($mode == "native") then
            (first($old.inbounds[]? | select(.tag == "vision-in")) // null) as $vis
            | (first(.inbounds[] | select(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in")) // null) as $src
            | if ($keep_vision == 1) and $vis and $src then
                .inbounds += [($vis | .listen = $src.listen
                    | .settings.clients[0].id = $src.settings.clients[0].id
                    | .streamSettings.tlsSettings.certificates = $src.streamSettings.tlsSettings.certificates
                    | .streamSettings.tlsSettings.rejectUnknownSni = ($src.streamSettings.tlsSettings.rejectUnknownSni // false)
                    | if $vis_mode=="on" then .
                      elif $vis_mode=="off" then del(.streamSettings.tlsSettings.echServerKeys)
                      elif ($src.streamSettings.tlsSettings.echServerKeys // "") != "" then
                        .streamSettings.tlsSettings.echServerKeys = $src.streamSettings.tlsSettings.echServerKeys
                      else del(.streamSettings.tlsSettings.echServerKeys) end)]
              else . end
          else . end
        | if $migrate_user and ($old.routing? != null) then
            .routing.domainStrategy = ($old.routing.domainStrategy // "AsIs")
            | (if ($old.routing.balancers? != null) then .routing.balancers = $old.routing.balancers else . end)
            | .routing.rules = (
                [($old.routing.rules // [])[]
                  | ({"type": "field"} + .)
                  | (if .outboundTag == "warp-out" then .outboundTag = "warp-v6v4-out" else . end)
                  | select(
                      (((.outboundTag // "") == "") and ((.balancerTag // "") != ""))
                      or (((.outboundTag // "") as $ot | ($valid_outs | index($ot))) != null)
                    )
                ]
              )
            | if (.routing.domainStrategy == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
                .routing.rules |= map(select((.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | not))
              elif (.routing.domainStrategy == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0) then
                .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
              else . end
          else . end
    ' "$old_cfg" "$new_cfg" > "$merged_tmp" 2>/dev/null && \
       XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$merged_tmp" >/dev/null 2>&1; then
        chmod 600 "$merged_tmp" 2>/dev/null || true
        mv -f "$merged_tmp" "$new_cfg"
        [ "${#items_desc[@]}" -gt 0 ] && [ "$migrate_user_state" = "true" ] && log_ok "✅ 已自动迁移并保留: ${items_desc[*]}"
    else
        rm -f "$merged_tmp"
        if [ "$has_vision" = 1 ] && [ "$migrate_user_state" = true ]; then
            log_err "Vision 配置合并或验证失败，已取消覆盖"
            return 1
        fi
        [ "${#items_desc[@]}" -gt 0 ] && log_warn "⚠️ 旧高级配置与当前新参数不兼容，已自动回退使用标准基础配置（原连接不受影响）。"
    fi
}

# 按目标宿主机实际 IPv4/IPv6 单栈或双栈网络环境，自适应校准 DNS、监听地址、direct 出站策略以及单栈 WARP 兜底分流规则
adapt_xray_config_to_host_stack() {
    local cfg_file="$1"
    [ -f "$cfg_file" ] && command -v jq >/dev/null 2>&1 || return 0

    local host_v4=1 host_v6=0 listen_addr="::" dns_json="" stack_tmp="${cfg_file}.stack.json"
    read -r host_v4 host_v6 <<< "$(detect_host_ip_stack)"
    listen_addr=$(get_xray_listen_addr)
    dns_json="[$(build_xray_dns_servers_json "")]"

    local converted_ips=0 has_direct_dom_on_v6=0
    converted_ips=$(jq -r --argjson hv4 "$host_v4" --argjson hv6 "$host_v6" '
        def is_pure_v4_cidr: (type == "string") and test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+(/[0-9]+)?$");
        def is_pure_v6_cidr: (type == "string") and contains(":") and (startswith("geoip:") | not) and (startswith("ext:") | not);
        ([(.outbounds // [])[].tag]) as $outs
        | if ($hv4 == 0 and $hv6 == 1 and (($outs | index("warp-ipv4-out")) != null)) then
            [(.routing.rules // [])[] | select((((.ruleTag // "") | startswith("auto-ipstack-")) | not) and .outboundTag == "direct" and ((.ip // null) | type == "array")) | .ip[] | select(is_pure_v4_cidr)] | length
          elif ($hv4 == 1 and $hv6 == 0 and (($outs | index("warp-ipv6-out")) != null)) then
            [(.routing.rules // [])[] | select((((.ruleTag // "") | startswith("auto-ipstack-")) | not) and .outboundTag == "direct" and ((.ip // null) | type == "array")) | .ip[] | select(is_pure_v6_cidr)] | length
          else 0 end
    ' "$cfg_file" 2>/dev/null || echo 0)

    if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
        if jq -e '
            [(.routing.rules // [])[]
              | select((((.ruleTag // "") | startswith("auto-ipstack-")) | not) and .outboundTag == "direct")
              | select(((.domain // []) | length > 0) or ((.ip // []) | any(startswith("geoip:"))))
            ] | length > 0
        ' "$cfg_file" >/dev/null 2>&1; then
            has_direct_dom_on_v6=1
        fi
    fi

    if jq \
        --argjson hv4 "$host_v4" \
        --argjson hv6 "$host_v6" \
        --arg listen_addr "$listen_addr" \
        --argjson dns_servers "$dns_json" '
        def is_pure_v4_cidr:
          (type == "string") and test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+(/[0-9]+)?$");
        def is_pure_v6_cidr:
          (type == "string") and contains(":") and (startswith("geoip:") | not) and (startswith("ext:") | not);
        def is_direct_catchall:
          (.outboundTag == "direct")
          and (.network == "tcp,udp")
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
        | .inbounds |= map(
            if (.listen == "::" or .listen == "0.0.0.0") then .listen = $listen_addr else . end
          )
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
            elif .protocol == "wireguard" and ((.settings.peers // []) | length > 0) then
              (.settings.peers[0].endpoint // "") as $ep
              | ($ep | startswith("[")) as $ep_v6
              | ($ep | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:[0-9]+$")) as $ep_v4
              | (($ep | split(":") | last) // "2408") as $p_raw
              | (if ($p_raw | test("^[0-9]+$")) then $p_raw else "2408" end) as $p
              | if ($ep_v6 and $hv6 == 0 and $hv4 == 1) then
                  .settings.peers[0].endpoint = ("162.159.192.1:" + $p)
                elif ($ep_v4 and $hv4 == 0 and $hv6 == 1) then
                  .settings.peers[0].endpoint = ("[2606:4700:d0::a29f:c001]:" + $p)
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
    ' "$cfg_file" > "$stack_tmp" 2>/dev/null && \
       XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$stack_tmp" >/dev/null 2>&1; then
        chmod 600 "$stack_tmp" 2>/dev/null || true
        mv -f "$stack_tmp" "$cfg_file"
        if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            log_ok "🌐 [协议栈适配] 检测到当前 VPS 为【纯 IPv6 单栈】：直连已锁定 IPv6，纯 IPv4 站点/IP 将自动经 WARP IPv4 兜底访问。"
            if [ "${converted_ips:-0}" -gt 0 ]; then
                log_info "ℹ️ [协议栈适配] 已自动将 ${converted_ips} 条原直连纯 IPv4 地址改走 warp-ipv4-out，避免单栈断流。"
            fi
            if [ "$has_direct_dom_on_v6" -eq 1 ]; then
                log_warn "⚠️ [协议栈提示] 检测到自定义 direct 域名/GeoIP 规则；若其中包含无 IPv6 的纯 IPv4 站点，可通过 'xm route' 改走 warp-ipv4-out / warp-v6v4-out。"
            fi
        elif [ "$host_v4" -eq 1 ] && [ "$host_v6" -eq 0 ]; then
            log_ok "🌐 [协议栈适配] 检测到当前 VPS 为【纯 IPv4 单栈】：直连已锁定 UseIPv4，纯 IPv6 目标将自动经 WARP IPv6 兜底访问。"
            if [ "${converted_ips:-0}" -gt 0 ]; then
                log_info "ℹ️ [协议栈适配] 已自动将 ${converted_ips} 条原直连纯 IPv6 地址改走 warp-ipv6-out，避免单栈断流。"
            fi
        else
            log_ok "🌐 [协议栈适配] 检测到当前 VPS 为【IPv4 + IPv6 双栈】：直连已启用原生双栈 UseIP（无需单栈兜底绕行）。"
        fi
    else
        rm -f "$stack_tmp"
    fi
    return 0
}

# Serialize installer writes with xm. Only touch the old service if activation was attempted.
install_config_begin() {
    local lock="${XRAY_CONFIG}.lock"
    mkdir -p "$(dirname "$XRAY_CONFIG")" || return 1
    if command -v flock >/dev/null 2>&1; then
        exec {XRAY_INSTALL_FD}>"$lock" || return 1
        flock -n "$XRAY_INSTALL_FD" || { echo "配置正在更新，请稍后重试" >&2; return 1; }
        XRAY_INSTALL_LOCK=flock
    else
        mkdir "$lock.d" 2>/dev/null || { echo "配置正在更新，请稍后重试" >&2; return 1; }
        XRAY_INSTALL_LOCK=directory
    fi
    XRAY_INSTALL_BACKUP=""
    XRAY_INSTALL_ECH_BACKUP=""
    XRAY_INSTALL_PUBLISHED=0
    XRAY_INSTALL_ACTIVATING=0
}

install_config_finish() {
    local result="$1" backup="${XRAY_INSTALL_BACKUP:-}"
    [ -n "${XRAY_INSTALL_LOCK:-}" ] || return 0
    local ech_backup="${XRAY_INSTALL_ECH_BACKUP:-}"
    if [ "$result" = ok ] || [ "${XRAY_INSTALL_PUBLISHED:-0}" != 1 ]; then
        [ -z "$ech_backup" ] || rm -f -- "$ech_backup"
    else
        # Restore both files before reactivating the previous service.
        if [ -n "$ech_backup" ]; then
            mv -f -- "$ech_backup" "$ECH_CONF" || log_err "请手动恢复 ECH 配置备份 $ech_backup"
        else
            rm -f -- "$ECH_CONF" || log_err "未能移除本次新建的 ECH 配置"
        fi
        if [ -z "$backup" ]; then
            rm -f -- "$XRAY_CONFIG" || log_err "未能移除本次新建的 Xray 配置"
        fi
    fi
    if [ -n "$backup" ] && [ -f "$backup" ]; then
        if [ "$result" = ok ]; then
            rm -f "$backup"
        elif mv -f "$backup" "$XRAY_CONFIG"; then
            log_warn "启动前检查或服务启动失败，已还原原配置"
            if [ "${XRAY_INSTALL_ACTIVATING:-0}" = 1 ] && [ "${XRAY_INSTALL_WAS_RUNNING:-0}" = 1 ]; then
                if is_systemd; then
                    systemctl restart xray || log_err "原配置已恢复，请检查服务状态"
                elif command -v rc-service >/dev/null 2>&1 && [ -x /etc/init.d/xray ]; then
                    rc-service xray restart || log_err "原配置已恢复，请检查服务状态"
                elif ! pgrep -x xray >/dev/null; then
                    XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -config "$XRAY_CONFIG" </dev/null >>/var/log/xray.log 2>&1 &
                fi
            fi
        else
            log_err "请手动恢复配置备份 $backup"
        fi
    fi
    if [ "$XRAY_INSTALL_LOCK" = flock ]; then
        flock -u "$XRAY_INSTALL_FD" || true
        exec {XRAY_INSTALL_FD}>&-
    else
        rmdir "$XRAY_CONFIG.lock.d" 2>/dev/null || true
    fi
    XRAY_INSTALL_LOCK=""
}

atomic_write_xray_config() {
    local tmp_cfg="$1" target_cfg="$2" next old
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg"; then
        log_err "❌ Xray 配置语法校验失败，已保留原配置不受影响！"
        return 1
    fi
    mkdir -p "$(dirname "$target_cfg")" || return 1
    if [ -n "${XRAY_INSTALL_LOCK:-}" ] && [ -f "$ECH_CONF" ]; then
        old=$(mktemp "$ECH_CONF.previous.XXXXXX") || return 1
        cp -p "$ECH_CONF" "$old" || { rm -f "$old"; return 1; }
        XRAY_INSTALL_ECH_BACKUP="$old"
    fi
    if [ -n "${XRAY_INSTALL_LOCK:-}" ] && [ -f "$target_cfg" ]; then
        old=$(mktemp "$target_cfg.previous.XXXXXX") || return 1
        cp -p "$target_cfg" "$old" || { rm -f "$old"; return 1; }
        XRAY_INSTALL_BACKUP="$old"
        XRAY_INSTALL_WAS_RUNNING=0
        if is_systemd; then
            systemctl is-active --quiet xray && XRAY_INSTALL_WAS_RUNNING=1
        elif pgrep -x xray >/dev/null 2>&1; then
            XRAY_INSTALL_WAS_RUNNING=1
        fi
    fi
    next=$(mktemp "$target_cfg.new.XXXXXX") || return 1
    install -m 600 "$tmp_cfg" "$next" && mv -f "$next" "$target_cfg" || { rm -f "$next"; return 1; }
    XRAY_INSTALL_PUBLISHED=1
}


install_ctl_script() {
    local script_name="$1"
    local dest_path="$2"
    local symlink_path="$3"
    local caller_dir="${4:-}"
    local tmp_file
    tmp_file=$(mktemp)

    if [ -n "$caller_dir" ] && [ -f "${caller_dir}/${script_name}" ]; then
        cp -f "${caller_dir}/${script_name}" "$tmp_file"
    elif [ -n "$caller_dir" ] && [ -f "${caller_dir}/scripts/${script_name}" ]; then
        cp -f "${caller_dir}/scripts/${script_name}" "$tmp_file"
    else
        if ! fetch_to_file "$tmp_file" "${REPO_URL}/scripts/${script_name}"; then
            rm -f "$tmp_file"
            log_warn "⚠️ 下载 ${script_name} 失败。"
            return 1
        fi
        if [[ "$caller_dir" == /tmp/* ]] && [ -d "$caller_dir" ]; then
            cp -f "$tmp_file" "${caller_dir}/${script_name}" 2>/dev/null || true
        fi
    fi

    install -m 755 "$tmp_file" "$dest_path"
    rm -f "$tmp_file"
    if [ -n "$symlink_path" ]; then
        ln -sf "$dest_path" "$symlink_path" 2>/dev/null || true
    fi
}

XM_MODULE_LIST=(core tunnel hy2 ech geo_core route masque warp system ssh vision)

install_unified_xm_ctl() {
    local caller_dir="${1:-}"
    local target_mod_dir="${XM_LIB_DIR:-/usr/local/lib/xm}"
    local stage_mod_dir _m
    stage_mod_dir=$(mktemp -d)

    for _m in "${XM_MODULE_LIST[@]}"; do
        if [ -n "$caller_dir" ] && [ -f "${caller_dir}/xm/${_m}.sh" ]; then
            cp -f "${caller_dir}/xm/${_m}.sh" "${stage_mod_dir}/${_m}.sh"
        elif [ -n "$caller_dir" ] && [ -f "${caller_dir}/scripts/xm/${_m}.sh" ]; then
            cp -f "${caller_dir}/scripts/xm/${_m}.sh" "${stage_mod_dir}/${_m}.sh"
        else
            if ! fetch_to_file "${stage_mod_dir}/${_m}.sh" "${REPO_URL}/scripts/xm/${_m}.sh"; then
                rm -rf "$stage_mod_dir"
                log_warn "⚠️ 下载 xm 模块 scripts/xm/${_m}.sh 失败。"
                return 1
            fi
            if [[ "$caller_dir" == /tmp/* ]] && [ -d "$caller_dir" ]; then
                mkdir -p "${caller_dir}/xm" 2>/dev/null || true
                cp -f "${stage_mod_dir}/${_m}.sh" "${caller_dir}/xm/${_m}.sh" 2>/dev/null || true
            fi
        fi
        if ! bash -n "${stage_mod_dir}/${_m}.sh" 2>/dev/null; then
            rm -rf "$stage_mod_dir"
            log_warn "⚠️ xm 模块 scripts/xm/${_m}.sh 语法校验失败。"
            return 1
        fi
    done

    mkdir -p "$target_mod_dir"
    for _m in "${XM_MODULE_LIST[@]}"; do
        install -m 644 "${stage_mod_dir}/${_m}.sh" "${target_mod_dir}/${_m}.sh"
    done

    local _aux _aux_mode
    for _aux in common.sh install_cert.sh; do
        [ "$_aux" = "install_cert.sh" ] && _aux_mode="755" || _aux_mode="644"
        if [ -n "$caller_dir" ] && [ -f "${caller_dir}/${_aux}" ]; then
            cp -f "${caller_dir}/${_aux}" "${stage_mod_dir}/${_aux}"
        elif [ -n "$caller_dir" ] && [ -f "${caller_dir}/scripts/${_aux}" ]; then
            cp -f "${caller_dir}/scripts/${_aux}" "${stage_mod_dir}/${_aux}"
        else
            fetch_to_file "${stage_mod_dir}/${_aux}" "${REPO_URL}/scripts/${_aux}" 2>/dev/null || true
        fi
        if [ -s "${stage_mod_dir}/${_aux}" ] && bash -n "${stage_mod_dir}/${_aux}" 2>/dev/null; then
            install -m "$_aux_mode" "${stage_mod_dir}/${_aux}" "${target_mod_dir}/${_aux}"
        fi
    done
    rm -rf "$stage_mod_dir"

    install_ctl_script "xm_ctl.sh" "/usr/local/bin/xm" "/usr/bin/xm" "$caller_dir" || return 1
    ln -sf "/usr/local/bin/xm" "/usr/local/bin/warp" 2>/dev/null || true
    ln -sf "/usr/local/bin/xm" "/usr/bin/warp" 2>/dev/null || true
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

cleanup_xray_dir_preserving_cert() {
    local purge_cert="${1:-0}"
    if [ "$purge_cert" = "1" ]; then
        rm -rf /etc/xray
        return 0
    fi
    if [ -d /etc/xray ]; then
        find /etc/xray -mindepth 1 -maxdepth 1 ! -name cert -exec rm -rf {} + 2>/dev/null || true
        rmdir /etc/xray 2>/dev/null || true
    fi
}

resolve_or_issue_xray_cert() {
    local caller_dir="${1:-}"
    local cert="${CERT_PATH:-}"
    local key="${KEY_PATH:-}"
    local acme_home
    acme_home="$(_resolve_acme_home_common)"
    local acme_bin="${ACME_BIN:-${acme_home}/acme.sh}"

    if [ "${MIGRATE_REISSUE_CERT:-0}" = "1" ] && [ "${_CERT_REISSUED_DONE:-0}" != "1" ]; then
        cert=""
        key=""
    fi

    if [ -n "$cert" ] && [ -n "$key" ] && [ -f "$cert" ] && [ -f "$key" ]; then
        if is_cert_key_pair_usable "$cert" "$key" 0; then
            export CERT_PATH="$cert" KEY_PATH="$key"
            return 0
        fi
        if [ -x "$acme_bin" ]; then
            log_warn "⚠️ 检测到指定证书已过期或公私钥不匹配，正在尝试通过 acme.sh 自动续期..."
            "$acme_bin" --cron --force --home "$acme_home" >/dev/null 2>&1 || true
            if is_cert_key_pair_usable "$cert" "$key" 0; then
                export CERT_PATH="$cert" KEY_PATH="$key"
                log_ok "✅ 证书已自动续期并通过校验: ${CERT_PATH}"
                return 0
            fi
        fi
        if [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; then
            log_err "❌ 指定的 TLS 证书已过期或与私钥不匹配 (${cert})，已拒绝部署损坏证书！"
            return 1
        fi
        log_warn "⚠️ 指定的 TLS 证书已过期或与私钥不匹配 (${cert})，请重新申请或重新指定。"
        cert=""
        key=""
    fi

    local default_cert="/etc/xray/cert/cert.crt"
    local default_key="/etc/xray/cert/private.key"

    if [ "${REINSTALL_MODE:-0}" = "1" ]; then
        local cfg_cert="" cfg_key=""
        if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
            cfg_cert=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in" or .tag=="xhttp-h3-in") | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
            cfg_key=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in" or .tag=="xhttp-h3-in") | .streamSettings.tlsSettings.certificates[0].keyFile // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
        fi
        [ -z "$cfg_cert" ] && cfg_cert="$default_cert"
        [ -z "$cfg_key" ] && cfg_key="$default_key"
        if [ -f "$cfg_cert" ] && [ -f "$cfg_key" ]; then
            if is_cert_key_pair_usable "$cfg_cert" "$cfg_key" 0; then
                export CERT_PATH="$cfg_cert" KEY_PATH="$cfg_key"
                log_ok "✅ [一键重装] 自动复用现有有效 TLS 证书: ${CERT_PATH}"
                return 0
            fi
            if [ -x "$acme_bin" ]; then
                log_warn "⚠️ [一键重装] 检测到现有证书已过期或异常，正在尝试 acme.sh --cron --force 自动续期..."
                "$acme_bin" --cron --force --home "$acme_home" >/dev/null 2>&1 || true
                if is_cert_key_pair_usable "$cfg_cert" "$cfg_key" 0; then
                    export CERT_PATH="$cfg_cert" KEY_PATH="$cfg_key"
                    log_ok "✅ [一键重装] 已自动续期并复用现有 TLS 证书: ${CERT_PATH}"
                    return 0
                fi
            fi
            if [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; then
                log_err "❌ [一键重装] 现有 TLS 证书已过期或公私钥不匹配 (${cfg_cert})，且无交互终端无法重签，已中止以防覆盖损坏证书！"
                return 1
            fi
            log_warn "⚠️ [一键重装] 现有 TLS 证书已过期或公私钥不匹配 (${cfg_cert})，请选择重新申请或指定新证书。"
        elif [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; then
            log_err "❌ [一键重装] 未检测到有效 TLS 证书文件 (${cfg_cert}) 且当前无交互终端！"
            return 1
        fi
    fi

    local _auto_issue_once=0
    if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
        if [ "${MIGRATE_REISSUE_CERT:-0}" = "1" ] && [ "${_CERT_REISSUED_DONE:-0}" != "1" ]; then
            log_info ">>> [迁移安装] 已启用 --reissue-cert，即将打开 SSL 证书申请菜单（签发完成后其余节点配置将自动完成）..."
            _auto_issue_once=1
        elif [ -f "$default_cert" ] && [ -f "$default_key" ]; then
            if ! is_cert_key_pair_usable "$default_cert" "$default_key" 0 && [ -x "$acme_bin" ]; then
                "$acme_bin" --cron --force --home "$acme_home" >/dev/null 2>&1 || true
            fi
            if is_cert_key_pair_usable "$default_cert" "$default_key" 0; then
                export CERT_PATH="$default_cert" KEY_PATH="$default_key"
                log_ok "✅ [迁移安装] 自动复用本机已有有效 TLS 证书: ${CERT_PATH}"
                return 0
            else
                log_warn "⚠️ [迁移安装] 本机已有证书已过期或公私钥不匹配，即将打开 SSL 证书申请菜单..."
                _auto_issue_once=1
            fi
        else
            log_info ">>> [迁移安装] 本机尚未检测到有效 TLS 证书，即将打开 SSL 证书申请菜单（签发完成后其余节点配置将自动完成）..."
            _auto_issue_once=1
        fi
    fi

    local has_saved_cert=0 choice="" action=""

    while true; do
        has_saved_cert=0
        [ -f "$default_cert" ] && [ -f "$default_key" ] && has_saved_cert=1
        choice=""
        action=""

        if [ "$_auto_issue_once" -eq 1 ]; then
            _auto_issue_once=0
            action="issue"
        elif [ "$has_saved_cert" -eq 1 ]; then
            local cert_info="" cert_end=""
            if command -v openssl >/dev/null 2>&1; then
                cert_info=$(openssl x509 -in "$default_cert" -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ' | sed 's/X509v3 Subject Alternative Name://; s/^[[:space:]]*//; s/[[:space:]]*$//' || true)
                [ -z "$cert_info" ] && cert_info=$(openssl x509 -in "$default_cert" -noout -subject 2>/dev/null | sed 's/^subject=//; s/^[[:space:]]*//' || true)
                cert_end=$(openssl x509 -in "$default_cert" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
                if [ -n "$cert_end" ] && ! openssl x509 -in "$default_cert" -noout -checkend 0 >/dev/null 2>&1; then
                    cert_end="${cert_end} (⚠️ 已过期)"
                fi
            fi
            log_ok "✅ 检测到服务器上已有 TLS 证书: ${default_cert}"
            [ -n "$cert_info" ] && echo -e "  - 证书域名 : ${CYAN}${cert_info}${PLAIN}"
            [ -n "$cert_end" ] && echo -e "  - 有效期限 : ${CYAN}${cert_end}${PLAIN}"
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 使用已有证书 (直接复用，默认) [推荐]"
            echo -e " ${GREEN}2.${PLAIN} 重新申请新 SSL 证书 (集成官方 acme.sh)"
            echo -e " ${GREEN}3.${PLAIN} 手动输入其他证书与私钥路径"
            echo -e " ${YELLOW}0.${PLAIN} 退出安装"
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            read_tty -p "请选择证书处理方式 [0-3，默认 1]: " choice || return 1
            [ -z "$choice" ] && choice="1"
            case "$choice" in
                1) action="use_saved" ;;
                2) action="issue" ;;
                3) action="manual" ;;
                0) action="exit" ;;
                *) action="invalid" ;;
            esac
        else
            log_warn "⚠️ 未在默认路径 /etc/xray/cert 检测到 TLS 证书，原生模式必须配置域名证书。"
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 一键申请免费 SSL 证书 (集成官方 acme.sh) [推荐]"
            echo -e " ${GREEN}2.${PLAIN} 手动输入服务器上已有的证书与私钥路径"
            echo -e " ${YELLOW}0.${PLAIN} 退出安装"
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            read_tty -p "请选择证书来源 [0-2]: " choice || return 1
            case "$choice" in
                1) action="issue" ;;
                2) action="manual" ;;
                0) action="exit" ;;
                *) action="invalid" ;;
            esac
        fi

        case "$action" in
            use_saved)
                if ! is_cert_key_pair_usable "$default_cert" "$default_key" 0; then
                    log_warn "⚠️ 现有证书文件已过期、格式无效或与私钥不匹配，请选择 2 重新申请或 3 手动指定！"
                    continue
                fi
                export CERT_PATH="$default_cert" KEY_PATH="$default_key"
                log_ok "✅ 已选择使用已有有效证书: ${default_cert}"
                return 0
                ;;
            issue)
                local cert_script="" tmp_dir="" cached_lib="${XM_LIB_DIR:-/usr/local/lib/xm}"
                if [ -n "$caller_dir" ] && [ -f "${caller_dir}/install_cert.sh" ]; then
                    cert_script="${caller_dir}/install_cert.sh"
                elif [ -n "$caller_dir" ] && [ -f "${caller_dir}/scripts/install_cert.sh" ]; then
                    cert_script="${caller_dir}/scripts/install_cert.sh"
                elif [ -f "${cached_lib}/install_cert.sh" ] && [ -f "${cached_lib}/common.sh" ]; then
                    cert_script="${cached_lib}/install_cert.sh"
                else
                    tmp_dir=$(mktemp -d)
                    if ! fetch_to_file "${tmp_dir}/common.sh" "${REPO_URL}/scripts/common.sh" || \
                       ! fetch_to_file "${tmp_dir}/install_cert.sh" "${REPO_URL}/scripts/install_cert.sh"; then
                        rm -rf "$tmp_dir"
                        log_err "❌ 下载证书申请模块失败！"
                        return 1
                    fi
                    chmod +x "${tmp_dir}/install_cert.sh"
                    cert_script="${tmp_dir}/install_cert.sh"
                fi
                if bash "$cert_script" issue && is_cert_key_pair_usable "$default_cert" "$default_key" 0; then
                    [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
                    export _CERT_REISSUED_DONE=1 CERT_PATH="$default_cert" KEY_PATH="$default_key"
                    return 0
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
                log_warn "⚠️ 证书尚未就绪或未通过校验，请重试或选择其他方式。"
                ;;
            manual)
                local input_cert input_key
                read_tty -p "请输入证书公钥路径 (cert.crt / fullchain.pem): " input_cert
                read_tty -p "请输入证书私钥路径 (private.key / privkey.pem): " input_key
                if [ -f "$input_cert" ] && [ -f "$input_key" ]; then
                    if ! is_cert_key_pair_usable "$input_cert" "$input_key" 0; then
                        log_err "❌ 指定的证书已过期、格式无效或与私钥公钥不匹配，请重新指定！"
                        continue
                    fi
                    export CERT_PATH="$input_cert" KEY_PATH="$input_key"
                    return 0
                fi
                log_err "❌ 指定的文件不存在，请重新输入！"
                ;;
            exit)
                log_warn "已取消安装。"
                return 1
                ;;
            *)
                log_err "输入无效！"
                ;;
        esac
    done
}

# 配置 Cloudflare 官方 WARP APT 软件源与 GPG 密钥
setup_cloudflare_warp_repo() {
    command -v apt-get >/dev/null 2>&1 || return 1
    if ! command -v gpg >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        install_pkg curl gnupg ca-certificates || return 1
    fi

    mkdir -p /usr/share/keyrings /etc/apt/sources.list.d
    local tmp_gpg codename=""
    tmp_gpg=$(mktemp)
    if ! fetch_to_file "$tmp_gpg" "https://pkg.cloudflareclient.com/pubkey.gpg"; then
        rm -f "$tmp_gpg"
        log_err "❌ 下载 Cloudflare 官方 APT 公钥失败！"
        return 1
    fi
    if ! gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg < "$tmp_gpg"; then
        rm -f "$tmp_gpg"
        log_err "❌ 导入 Cloudflare 官方 APT 公钥失败！"
        return 1
    fi
    rm -f "$tmp_gpg"

    . /etc/os-release 2>/dev/null || true
    codename="${VERSION_CODENAME:-}"
    if [ -z "$codename" ] && command -v lsb_release >/dev/null 2>&1; then
        codename=$(lsb_release -cs 2>/dev/null || true)
    fi
    [ -z "$codename" ] && codename="bookworm"
    if ! curl -fsI --connect-timeout 5 "https://pkg.cloudflareclient.com/dists/${codename}/Release" >/dev/null 2>&1; then
        if [ "${ID:-}" = "ubuntu" ] || [[ "${ID_LIKE:-}" == *ubuntu* ]]; then
            codename="noble"
        else
            codename="bookworm"
        fi
        log_warn "⚠️ Cloudflare 官方源暂未提供当前代号仓库，已自动回退使用 ${codename}。"
    fi
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${codename} main" \
        > /etc/apt/sources.list.d/cloudflare-client.list
}

# 按白名单拆分 cloudflare-warp 的 Depends 字段，输出两行: KEPT|... 和 DROPPED|...
_filter_warp_depends() {
    awk -v raw="$1" '
        function is_allowed_dep(item, pkg) {
            pkg = item
            sub(/[[:space:]]*\([^)]*\)/, "", pkg)
            sub(/:[A-Za-z0-9_-]+$/, "", pkg)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", pkg)
            return (pkg ~ /^(libc6|libc-bin|libgcc(-s1|1)|libstdc\+\+6|zlib1g|libzstd1|libdbus-1-3|dbus|libsystemd0|systemd|iproute2|nftables|iptables|libcap2(-bin)?|libpcap[0-9.]*(t64)?|libnl-[0-9-]+|libmnl0|gnupg2?|ca-certificates|libnss3(-tools)?|libnspr4|libssl[0-9.]*(t64)?|openssl|libtss2-[a-z0-9.-]+|libsqlite3-[0-9.]+(t64)?|libcurl[0-9][a-z0-9.-]*|curl)$/)
        }
        BEGIN {
            n = split(raw, deps, /,[[:space:]]*/)
            kept_out = ""; drop_out = ""
            for (i = 1; i <= n; i++) {
                d = deps[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
                if (d == "") continue
                m = split(d, alts, /[[:space:]]*\|[[:space:]]*/)
                kept_alt = ""
                for (j = 1; j <= m; j++) {
                    a = alts[j]
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", a)
                    if (is_allowed_dep(a)) {
                        kept_alt = (kept_alt == "" ? a : kept_alt " | " a)
                    }
                }
                if (kept_alt != "") {
                    kept_out = (kept_out == "" ? kept_alt : kept_out ", " kept_alt)
                } else {
                    drop_out = (drop_out == "" ? d : drop_out ", " d)
                }
            }
            print "KEPT|" kept_out
            print "DROPPED|" drop_out
        }
    '
}

# 从官方 signed APT 仓库下载 cloudflare-warp .deb 并剥离桌面 GUI 组件及图形硬依赖，
# 采用白名单保留无头运行必需依赖，避免无头服务器拉取 150+ 个 GTK/WebKitGTK/Mesa/X11/Wayland 包。
install_cloudflare_warp_headless() {
    command -v apt-get >/dev/null 2>&1 || return 1
    command -v dpkg-deb >/dev/null 2>&1 || return 1

    DEBIAN_FRONTEND=noninteractive apt-get update -y || return 1

    local cur_status="" cur_ver="" cur_deps="" cur_dropped="" cand_ver="" had_gui_deps="0"
    cur_status=$(dpkg-query -W -f='${db:Status-Status}' cloudflare-warp 2>/dev/null || true)
    if [ "$cur_status" = "installed" ]; then
        cur_ver=$(dpkg-query -W -f='${Version}' cloudflare-warp 2>/dev/null || true)
        cur_deps=$(dpkg-query -W -f='${Depends}' cloudflare-warp 2>/dev/null || true)
        cur_dropped=$(_filter_warp_depends "$cur_deps" | awk -F'|' '/^DROPPED\|/{print substr($0, 9)}')
        [ -n "$cur_dropped" ] && had_gui_deps="1"
    fi

    cand_ver=$(LC_ALL=C apt-cache policy cloudflare-warp 2>/dev/null | awk '/Candidate:/{print $2; exit}')
    if [ "$cur_status" = "installed" ] && [ -n "$cur_ver" ] && [ -n "$cand_ver" ] && [ "$cand_ver" != "(none)" ] && [ "$cur_ver" = "$cand_ver" ] && [ "$had_gui_deps" = "0" ]; then
        apt-mark hold cloudflare-warp >/dev/null 2>&1 || true
        log_ok "✅ cloudflare-warp (${cur_ver}，无 GUI 精简版) 已是最新版本！"
        return 0
    fi

    local base_tmp="/tmp"
    [ -d /var/tmp ] && [ -w /var/tmp ] && base_tmp="/var/tmp"
    local work_dir
    work_dir=$(mktemp -d "${base_tmp}/warp-headless.XXXXXX")
    chmod 755 "$work_dir"

    log_info ">>> 正在从 Cloudflare 官方源下载并按白名单构建无 GUI 精简版 cloudflare-warp..."
    if ! (cd "$work_dir" && DEBIAN_FRONTEND=noninteractive apt-get -o APT::Sandbox::User=root download cloudflare-warp); then
        rm -rf "$work_dir"
        log_err "❌ 下载官方 cloudflare-warp 软件包失败！"
        return 1
    fi

    local raw_deb pkg_dir headless_deb inst_kb s
    raw_deb=$(find "$work_dir" -maxdepth 1 -name 'cloudflare-warp_*.deb' | head -n1)
    if [ -z "$raw_deb" ] || [ ! -f "$raw_deb" ]; then
        rm -rf "$work_dir"
        log_err "❌ 未找到下载的 cloudflare-warp .deb 包！"
        return 1
    fi

    pkg_dir="${work_dir}/pkg"
    if ! dpkg-deb -R "$raw_deb" "$pkg_dir"; then
        rm -rf "$work_dir"
        log_err "❌ 解包 cloudflare-warp .deb 失败！"
        return 1
    fi
    rm -f "$raw_deb"

    # 移除桌面托盘程序、Flutter/GTK 运行时与桌面入口文件（不影响 warp-svc / warp-cli）
    rm -rf \
        "${pkg_dir}/bin/warp-taskbar" \
        "${pkg_dir}/usr/bin/warp-taskbar" \
        "${pkg_dir}/usr/lib/warp" \
        "${pkg_dir}/usr/lib/systemd/user" \
        "${pkg_dir}/etc/xdg/autostart" \
        "${pkg_dir}/usr/share/applications" \
        "${pkg_dir}/usr/share/icons" \
        "${pkg_dir}/usr/share/dbus-1/services/com.cloudflare.WarpTaskbar.service"

    local raw_ctrl_deps="" dep_filter_out="" kept_deps="" dropped_deps=""
    raw_ctrl_deps=$(awk '
        /^Depends:/ { in_dep=1; sub(/^Depends:[[:space:]]*/, ""); printf "%s", $0; next }
        in_dep && /^[[:space:]]+/ { sub(/^[[:space:]]+/, ""); printf " %s", $0; next }
        in_dep { exit }
    ' "${pkg_dir}/DEBIAN/control")
    dep_filter_out=$(_filter_warp_depends "$raw_ctrl_deps")
    kept_deps=$(printf '%s\n' "$dep_filter_out" | awk '/^KEPT\|/{print substr($0, 6); exit}')
    dropped_deps=$(printf '%s\n' "$dep_filter_out" | awk '/^DROPPED\|/{print substr($0, 9); exit}')

    awk -v kept="$kept_deps" '
        BEGIN { replaced=0; in_dep=0 }
        /^Depends:/ {
            in_dep=1
            if (kept != "" && !replaced) { print "Depends: " kept; replaced=1 }
            next
        }
        in_dep && /^[[:space:]]+/ { next }
        { in_dep=0 }
        /^Installed-Size:/ { next }
        { print }
    ' "${pkg_dir}/DEBIAN/control" > "${work_dir}/control.new"
    inst_kb=$(du -sk --exclude="${pkg_dir}/DEBIAN" "$pkg_dir" 2>/dev/null | awk '{print $1}')
    [ -n "$inst_kb" ] && echo "Installed-Size: ${inst_kb}" >> "${work_dir}/control.new"
    mv -f "${work_dir}/control.new" "${pkg_dir}/DEBIAN/control"

    [ -n "$kept_deps" ] && log_info ">>> 白名单保留核心依赖: ${kept_deps}"
    [ -n "$dropped_deps" ] && log_info ">>> 已过滤非白名单依赖: ${dropped_deps}"

    if [ -f "${pkg_dir}/DEBIAN/md5sums" ]; then
        grep -vE ' ((usr/)?bin/warp-taskbar|usr/lib/warp/|usr/lib/systemd/user/|etc/xdg/autostart/|usr/share/applications/|usr/share/icons/|usr/share/dbus-1/services/com\.cloudflare\.WarpTaskbar\.service)' \
            "${pkg_dir}/DEBIAN/md5sums" > "${work_dir}/md5sums.new" || true
        mv -f "${work_dir}/md5sums.new" "${pkg_dir}/DEBIAN/md5sums"
    fi

    for s in preinst postinst prerm postrm; do
        if [ -f "${pkg_dir}/DEBIAN/${s}" ]; then
            sed -E -i 's/^([[:space:]]*)(for_each_regular_user (cleanup_legacy_desktop_entries|migrate_flutter_data|enable_or_restart_warp_taskbar_service|enable_warp_taskbar_service|disable_warp_taskbar_service|remove_gui_user_data)|update_desktop_database)[[:space:]]*$/\1:/' "${pkg_dir}/DEBIAN/${s}"
            chmod 755 "${pkg_dir}/DEBIAN/${s}"
        fi
    done

    headless_deb="${work_dir}/cloudflare-warp-headless.deb"
    # 使用 -Znone 跳过耗时的 xz 二次压缩，避免低内存小鸡 tmpfs 爆满或长时间卡死
    if ! dpkg-deb -b -Znone --root-owner-group "$pkg_dir" "$headless_deb"; then
        rm -rf "$work_dir"
        log_err "❌ 重新打包无 GUI 版 cloudflare-warp 失败！"
        return 1
    fi
    rm -rf "$pkg_dir"

    apt-mark unhold cloudflare-warp >/dev/null 2>&1 || true
    local install_ok=1
    if [ "$cur_status" = "installed" ] && [ "$cur_ver" = "$cand_ver" ]; then
        # 同版本替换（例如将旧版带 GUI 依赖的官方包原位替换为无 GUI 精简版）
        if dpkg -i --force-confdef --force-confold "$headless_deb" && DEBIAN_FRONTEND=noninteractive apt-get install -y -f --no-install-recommends; then
            install_ok=0
        fi
    else
        if DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$headless_deb"; then
            install_ok=0
        fi
    fi
    rm -rf "$work_dir"

    if [ "$install_ok" -ne 0 ]; then
        log_err "❌ 安装无 GUI 精简版 cloudflare-warp 失败！"
        return 1
    fi

    # 锁定包版本，防止 apt upgrade 重新拉取带 GUI 依赖的上游包；升级请使用 'xm warp update'
    apt-mark hold cloudflare-warp >/dev/null 2>&1 || true

    # 安装后校验保留二进制的动态链接库完整性，防止未来新版新增核心库时漏判
    local bin_name bin_path missing_libs
    for bin_name in warp-svc warp-cli warp-diag warp-dex; do
        bin_path=""
        if [ -x "/bin/${bin_name}" ]; then
            bin_path="/bin/${bin_name}"
        elif [ -x "/usr/bin/${bin_name}" ]; then
            bin_path="/usr/bin/${bin_name}"
        fi
        [ -n "$bin_path" ] || continue
        missing_libs=$(ldd "$bin_path" 2>/dev/null | grep "not found" || true)
        if [ -n "$missing_libs" ]; then
            log_err "❌ ${bin_path} 缺少动态依赖库，可能与上游新版新增依赖不兼容："
            log_err "$missing_libs"
            [ -n "$dropped_deps" ] && log_warn "👉 本次被白名单过滤的上游依赖: ${dropped_deps}"
            return 1
        fi
    done

    if [ "$had_gui_deps" = "1" ]; then
        log_info "💡 已将 cloudflare-warp 替换为无 GUI 精简版；如需清理此前遗留的图形包可执行: apt-get autoremove -y"
    fi
    return 0
}

# ==============================================================================
# 跨发行版内置用户态 WireGuard WARP 注册与 WARP+ 许可证绑定公共辅助库
# ==============================================================================

normalize_warp_mode_arg() {
    local raw
    raw=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n"'\''')
    case "$raw" in
        ""|auto|default)                       printf 'auto' ;;
        wg|wireguard|builtin|userspace)        printf 'wg' ;;
        client|cli|socks|socks5|official|svc)  printf 'client' ;;
        *)                                     return 1 ;;
    esac
}

validate_warp_endpoint_arg() {
    local ep host="" port=""
    ep=$(printf '%s' "${1:-}" | tr -d ' \t\r\n"'\''')
    [ -n "$ep" ] || return 1
    if [[ "$ep" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$ep" =~ ^([A-Za-z0-9._-]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    printf '%s:%s' "$host" "$port"
}

validate_warp_license_arg() {
    local lic
    lic=$(printf '%s' "${1:-}" | tr -d ' \t\r\n"'\''')
    [[ "$lic" =~ ^[A-Za-z0-9-]{8,64}$ ]] || return 1
    printf '%s' "$lic"
}

_warp_resolve_cache_file_common() {
    if [ -n "${WARP_CACHE_FILE:-}" ] && [ "$WARP_CACHE_FILE" != "/etc/xray/warp-tunnel.json" ]; then
        printf '%s' "$WARP_CACHE_FILE"
    elif [ -n "${XM_ETC_DIR:-}" ]; then
        printf '%s/warp-tunnel.json' "${XM_ETC_DIR%/}"
    elif [ -n "${XRAY_CONFIG:-}" ] && [ "$XRAY_CONFIG" != "/etc/xray/config.json" ]; then
        printf '%s/warp-tunnel.json' "$(dirname "$XRAY_CONFIG")"
    else
        printf '%s' "${WARP_CACHE_FILE:-/etc/xray/warp-tunnel.json}"
    fi
}

is_valid_warp_wg_key_common() {
    [[ "${1:-}" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

warp_decode_client_id_reserved_common() {
    local b64="${1:-}" bytes=""
    b64=$(printf '%s' "$b64" | tr -d ' \t\r\n"')
    if [ -z "$b64" ]; then
        printf '[0, 0, 0]'
        return 0
    fi
    bytes=$( (printf '%s' "$b64" | base64 -d 2>/dev/null || printf '%s' "$b64" | openssl base64 -d -A 2>/dev/null) | od -An -tu1 2>/dev/null | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//' || true)
    set -- $bytes
    if [ "$#" -ge 3 ]; then
        printf '[%d, %d, %d]' "$1" "$2" "$3"
    else
        printf '[0, 0, 0]'
    fi
}

# 纯 POSIX awk JSON 扁平路径提取器（无 jq 环境下同样精准解析 Cloudflare WARP API 响应与本地缓存）
_warp_json_extract_paths_common() {
    LC_ALL=C awk '
    { buf = buf $0 "\n" }
    END {
        n = length(buf); i = 1; d = 0; expect_val = 0
        while (i <= n) {
            c = substr(buf, i, 1)
            if (c ~ /[ \t\r\n]/) { i++; continue }
            if (c == "{") { d++; stk[d] = ""; mode[d] = "obj"; expect_val = 0; i++; continue }
            if (c == "[") { d++; stk[d] = ""; mode[d] = "arr"; expect_val = 1; i++; continue }
            if (c == "}" || c == "]") { delete stk[d]; delete mode[d]; d--; expect_val = 0; i++; continue }
            if (c == ":") { expect_val = 1; i++; continue }
            if (c == ",") { expect_val = (mode[d] == "arr" ? 1 : 0); i++; continue }
            if (c == "\"") {
                val = ""; i++
                while (i <= n) {
                    ch = substr(buf, i, 1)
                    if (ch == "\\") {
                        nx = substr(buf, i + 1, 1)
                        if (nx == "\"" || nx == "\\" || nx == "/") val = val nx
                        else val = val ch nx
                        i += 2; continue
                    }
                    if (ch == "\"") { i++; break }
                    val = val ch; i++
                }
                if (mode[d] == "obj" && !expect_val) {
                    stk[d] = val
                } else {
                    p = ""
                    for (k = 1; k <= d; k++) if (stk[k] != "") p = (p == "" ? stk[k] : p "." stk[k])
                    print p "=" val
                    expect_val = 0
                }
                continue
            }
            val = ""
            while (i <= n) {
                ch = substr(buf, i, 1)
                if (ch ~ /[ \t\r\n,}\]]/) break
                val = val ch; i++
            }
            p = ""
            for (k = 1; k <= d; k++) if (stk[k] != "") p = (p == "" ? stk[k] : p "." stk[k])
            if (p != "" && val != "") print p "=" val
            expect_val = 0
        }
    }'
}

_warp_kv_get_common() {
    local kv="$1" key="$2"
    printf '%s\n' "$kv" | awk -v k="${key}=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }'
}

# 生成标准 Curve25519 (X25519) WireGuard 密钥对：优先 xray wg -> wg genkey -> openssl X25519
warp_generate_wg_keypair_common() {
    WARP_GEN_PRIV_KEY=""
    WARP_GEN_PUB_KEY=""
    local wg_out="" priv="" pub="" xray_cmd=""

    if [ -x "${XRAY_BIN:-/usr/local/bin/xray}" ]; then
        xray_cmd="${XRAY_BIN:-/usr/local/bin/xray}"
    elif command -v xray >/dev/null 2>&1; then
        xray_cmd=$(command -v xray)
    fi

    if [ -n "$xray_cmd" ]; then
        wg_out=$("$xray_cmd" wg 2>/dev/null || true)
        priv=$(printf '%s\n' "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d ' \t\r\n')
        pub=$(printf '%s\n' "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d ' \t\r\n')
    fi

    if { ! is_valid_warp_wg_key_common "$priv" || ! is_valid_warp_wg_key_common "$pub"; } && command -v wg >/dev/null 2>&1; then
        priv=$(wg genkey 2>/dev/null | tr -d ' \t\r\n' || true)
        [ -n "$priv" ] && pub=$(printf '%s' "$priv" | wg pubkey 2>/dev/null | tr -d ' \t\r\n' || true)
    fi

    if { ! is_valid_warp_wg_key_common "$priv" || ! is_valid_warp_wg_key_common "$pub"; } && command -v openssl >/dev/null 2>&1; then
        local tmp_pem
        tmp_pem=$(umask 077 && mktemp)
        if openssl genpkey -algorithm X25519 -out "$tmp_pem" >/dev/null 2>&1; then
            priv=$(openssl pkey -in "$tmp_pem" -outform DER 2>/dev/null | tail -c 32 | base64 2>/dev/null | tr -d ' \t\r\n' || true)
            pub=$(openssl pkey -in "$tmp_pem" -pubout -outform DER 2>/dev/null | tail -c 32 | base64 2>/dev/null | tr -d ' \t\r\n' || true)
        fi
        rm -f "$tmp_pem"
    fi

    if is_valid_warp_wg_key_common "$priv" && is_valid_warp_wg_key_common "$pub"; then
        WARP_GEN_PRIV_KEY="$priv"
        WARP_GEN_PUB_KEY="$pub"
        return 0
    fi
    return 1
}

warp_save_tunnel_cache_common() {
    local cache_file
    cache_file=$(_warp_resolve_cache_file_common)
    mkdir -p "$(dirname "$cache_file")"

    local priv="${WARP_WG_PRIVATE_KEY:-}"
    local pub="${WARP_WG_PUBLIC_KEY:-bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=}"
    local v4="${WARP_WG_V4:-172.16.0.2}"
    local v6="${WARP_WG_V6:-}"
    local res="${WARP_WG_RESERVED:-[0, 0, 0]}"
    local cid="${WARP_WG_CLIENT_ID:-}"
    local ep="${WARP_WG_ENDPOINT:-162.159.192.1:2408}"
    local ep4="${WARP_WG_EP_V4:-162.159.192.1:2408}"
    local ep6="${WARP_WG_EP_V6:-[2606:4700:d0::a29f:c001]:2408}"
    local did="${WARP_WG_DEVICE_ID:-}"
    local tok="${WARP_WG_ACCESS_TOKEN:-}"
    local lic="${WARP_WG_LICENSE_KEY:-}"
    local atype="${WARP_WG_ACCOUNT_TYPE:-free}"

    [[ "$res" =~ ^\[[0-9]+,[[:space:]]*[0-9]+,[[:space:]]*[0-9]+\]$ ]] || res="[0, 0, 0]"
    [ "$atype" = "plus" ] || atype="free"

    local tmp_f
    tmp_f=$(umask 077 && mktemp "${cache_file}.XXXXXX")
    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg priv "$priv" \
            --arg pub "$pub" \
            --arg v4 "$v4" \
            --arg v6 "$v6" \
            --argjson res "$res" \
            --arg cid "$cid" \
            --arg ep "$ep" \
            --arg ep4 "$ep4" \
            --arg ep6 "$ep6" \
            --arg did "$did" \
            --arg tok "$tok" \
            --arg lic "$lic" \
            --arg atype "$atype" \
            '{
                engine: "wg",
                private_key: $priv,
                secret_key: $priv,
                public_key: $pub,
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
        LC_ALL=C awk \
            -v priv="$priv" -v pub="$pub" -v v4="$v4" -v v6="$v6" -v res="$res" \
            -v cid="$cid" -v ep="$ep" -v ep4="$ep4" -v ep6="$ep6" \
            -v did="$did" -v tok="$tok" -v lic="$lic" -v atype="$atype" '
            function jstr(s,   t) {
                t = s
                gsub(/\\/, "\\\\", t)
                gsub(/"/, "\\\"", t)
                gsub(/\r/, "", t)
                gsub(/\n/, "", t)
                return "\"" t "\""
            }
            BEGIN {
                print "{"
                print "  \"engine\": \"wg\","
                print "  \"private_key\": " jstr(priv) ","
                print "  \"secret_key\": " jstr(priv) ","
                print "  \"public_key\": " jstr(pub) ","
                print "  \"v4\": " jstr(v4) ","
                print "  \"v6\": " jstr(v6) ","
                print "  \"reserved\": " res ","
                print "  \"client_id\": " jstr(cid) ","
                print "  \"endpoint\": " jstr(ep) ","
                print "  \"endpoint_v4\": " jstr(ep4) ","
                print "  \"endpoint_v6\": " jstr(ep6) ","
                print "  \"device_id\": " jstr(did) ","
                print "  \"access_token\": " jstr(tok) ","
                print "  \"license_key\": " jstr(lic) ","
                print "  \"account_type\": " jstr(atype)
                print "}"
            }
        ' > "$tmp_f"
    fi
    chmod 600 "$tmp_f"
    mv -f "$tmp_f" "$cache_file"
}

warp_load_tunnel_cache_common() {
    local cache_file
    cache_file=$(_warp_resolve_cache_file_common)
    [ -s "$cache_file" ] || return 1

    local kv
    kv=$(_warp_json_extract_paths_common < "$cache_file" 2>/dev/null || true)
    [ -n "$kv" ] || return 1

    WARP_WG_PRIVATE_KEY=$(_warp_kv_get_common "$kv" "private_key")
    [ -z "$WARP_WG_PRIVATE_KEY" ] && WARP_WG_PRIVATE_KEY=$(_warp_kv_get_common "$kv" "secret_key")
    WARP_WG_PUBLIC_KEY=$(_warp_kv_get_common "$kv" "public_key")
    [ -z "$WARP_WG_PUBLIC_KEY" ] && WARP_WG_PUBLIC_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    WARP_WG_V4=$(_warp_kv_get_common "$kv" "v4")
    [ -z "$WARP_WG_V4" ] && WARP_WG_V4="172.16.0.2"
    WARP_WG_V6=$(_warp_kv_get_common "$kv" "v6")
    WARP_WG_CLIENT_ID=$(_warp_kv_get_common "$kv" "client_id")
    WARP_WG_EP_V4=$(_warp_kv_get_common "$kv" "endpoint_v4")
    [ -z "$WARP_WG_EP_V4" ] && WARP_WG_EP_V4="162.159.192.1:2408"
    WARP_WG_EP_V6=$(_warp_kv_get_common "$kv" "endpoint_v6")
    [ -z "$WARP_WG_EP_V6" ] && WARP_WG_EP_V6="[2606:4700:d0::a29f:c001]:2408"
    WARP_WG_ENDPOINT=$(_warp_kv_get_common "$kv" "endpoint")
    WARP_WG_DEVICE_ID=$(_warp_kv_get_common "$kv" "device_id")
    WARP_WG_ACCESS_TOKEN=$(_warp_kv_get_common "$kv" "access_token")
    WARP_WG_LICENSE_KEY=$(_warp_kv_get_common "$kv" "license_key")
    WARP_WG_ACCOUNT_TYPE=$(_warp_kv_get_common "$kv" "account_type")
    [ "$WARP_WG_ACCOUNT_TYPE" = "plus" ] || WARP_WG_ACCOUNT_TYPE="free"

    local res_arr=""
    res_arr=$(printf '%s\n' "$kv" | awk '/^reserved=[0-9]+$/ { a[++n] = substr($0, 10) } END { if (n >= 3) printf "[%d, %d, %d]", a[1], a[2], a[3] }')
    if [ -n "$res_arr" ]; then
        WARP_WG_RESERVED="$res_arr"
    else
        WARP_WG_RESERVED=$(warp_decode_client_id_reserved_common "$WARP_WG_CLIENT_ID")
    fi

    if [ -z "$WARP_WG_ENDPOINT" ]; then
        WARP_WG_ENDPOINT=$(select_warp_wg_endpoint "$WARP_WG_EP_V4" "$WARP_WG_EP_V6" "")
    fi

    is_valid_warp_wg_key_common "$WARP_WG_PRIVATE_KEY" && is_valid_warp_wg_key_common "$WARP_WG_PUBLIC_KEY" && [[ "$WARP_WG_V6" == *:* ]]
}

_warp_normalize_peer_endpoints_common() {
    local raw_ep4="${1:-}" raw_ep6="${2:-}"
    if [ -n "$raw_ep4" ]; then
        raw_ep4="${raw_ep4%:0}"
        [[ "$raw_ep4" == *:* ]] || raw_ep4="${raw_ep4}:2408"
        WARP_WG_EP_V4="$raw_ep4"
    else
        WARP_WG_EP_V4="162.159.192.1:2408"
    fi
    if [ -n "$raw_ep6" ]; then
        raw_ep6="${raw_ep6%:0}"
        if [[ "$raw_ep6" != \[* ]]; then
            raw_ep6="[${raw_ep6}]:2408"
        elif [[ "$raw_ep6" != *]:* ]]; then
            raw_ep6="${raw_ep6}:2408"
        fi
        WARP_WG_EP_V6="$raw_ep6"
    else
        WARP_WG_EP_V6="[2606:4700:d0::a29f:c001]:2408"
    fi
}

warp_register_wg_account_common() {
    local custom_ep="${1:-}"
    local force_new="${2:-0}"
    local norm_custom_ep=""
    if [ -n "$custom_ep" ]; then
        if ! norm_custom_ep=$(validate_warp_endpoint_arg "$custom_ep"); then
            log_err "❌ 自定义 WARP Endpoint 格式无效: ${custom_ep}"
            return 1
        fi
    fi

    if [ "$force_new" != "1" ] && warp_load_tunnel_cache_common; then
        local updated_ep
        if [ -n "$norm_custom_ep" ]; then
            updated_ep="$norm_custom_ep"
        else
            updated_ep=$(select_warp_wg_endpoint "$WARP_WG_EP_V4" "$WARP_WG_EP_V6" "$WARP_WG_ENDPOINT")
        fi
        if [ "$updated_ep" != "$WARP_WG_ENDPOINT" ]; then
            WARP_WG_ENDPOINT="$updated_ep"
            warp_save_tunnel_cache_common
        fi
        return 0
    fi

    if ! warp_generate_wg_keypair_common; then
        log_err "❌ 生成 Curve25519 (X25519) WireGuard 密钥对失败（请确认已安装 openssl、wg 或 xray）！"
        return 1
    fi

    local install_id tos payload resp api_base="${WARP_API_BASE:-https://api.cloudflareclient.com/v0a2158}"
    install_id=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 22 || date +%s%N | head -c 22)
    [ -z "$install_id" ] && install_id="xmWarpInstallId1234567"
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00 2>/dev/null || echo "2026-01-01T00:00:00.000+00:00")
    payload=$(printf '{"key":"%s","install_id":"%s","fcm_token":"%s:APA91b%s","warp_enabled":true,"tos":"%s","type":"Android","locale":"en_US"}' \
        "$WARP_GEN_PUB_KEY" "$install_id" "$install_id" "$install_id" "$tos")

    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "${api_base%/}/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)
    if [ -z "$resp" ]; then
        log_err "❌ 请求 Cloudflare WARP 官方注册接口 (${api_base%/}/reg) 失败！"
        return 1
    fi

    local kv v4 v6 srv_pub ep4 ep6 cid did tok lic wp at_raw quota
    kv=$(printf '%s\n' "$resp" | _warp_json_extract_paths_common 2>/dev/null || true)
    did=$(_warp_kv_get_common "$kv" "id")
    tok=$(_warp_kv_get_common "$kv" "token")
    v4=$(_warp_kv_get_common "$kv" "config.interface.addresses.v4")
    v6=$(_warp_kv_get_common "$kv" "config.interface.addresses.v6")
    srv_pub=$(_warp_kv_get_common "$kv" "config.peers.public_key")
    ep4=$(_warp_kv_get_common "$kv" "config.peers.endpoint.v4")
    ep6=$(_warp_kv_get_common "$kv" "config.peers.endpoint.v6")
    cid=$(_warp_kv_get_common "$kv" "config.client_id")
    lic=$(_warp_kv_get_common "$kv" "account.license")
    wp=$(_warp_kv_get_common "$kv" "account.warp_plus")
    at_raw=$(_warp_kv_get_common "$kv" "account.account_type")
    quota=$(_warp_kv_get_common "$kv" "account.quota")

    [ -z "$v4" ] && v4="172.16.0.2"
    [ -z "$srv_pub" ] && srv_pub="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    if [[ "$v6" != *:* ]]; then
        log_err "❌ Cloudflare WARP 注册响应未包含有效 IPv6 地址！"
        return 1
    fi

    WARP_WG_PRIVATE_KEY="$WARP_GEN_PRIV_KEY"
    WARP_WG_PUBLIC_KEY="$srv_pub"
    WARP_WG_V4="$v4"
    WARP_WG_V6="$v6"
    WARP_WG_CLIENT_ID="$cid"
    WARP_WG_RESERVED=$(warp_decode_client_id_reserved_common "$cid")
    _warp_normalize_peer_endpoints_common "$ep4" "$ep6"
    if [ -n "$norm_custom_ep" ]; then
        WARP_WG_ENDPOINT="$norm_custom_ep"
    else
        WARP_WG_ENDPOINT=$(select_warp_wg_endpoint "$WARP_WG_EP_V4" "$WARP_WG_EP_V6" "")
    fi
    WARP_WG_DEVICE_ID="$did"
    WARP_WG_ACCESS_TOKEN="$tok"
    WARP_WG_LICENSE_KEY="$lic"
    if [ "$wp" = "true" ] || [ "$at_raw" = "unlimited" ] || { [[ "$quota" =~ ^[0-9]+$ ]] && [ "$quota" -gt 0 ]; }; then
        WARP_WG_ACCOUNT_TYPE="plus"
    else
        WARP_WG_ACCOUNT_TYPE="free"
    fi

    warp_save_tunnel_cache_common
    return 0
}

warp_bind_wg_license_common() {
    local raw_lic="${1:-}"
    local custom_ep="${2:-}"
    local lic=""
    if ! lic=$(validate_warp_license_arg "$raw_lic"); then
        log_err "❌ WARP+ 许可证密钥格式无效: ${raw_lic}"
        return 1
    fi

    if ! warp_load_tunnel_cache_common || [ -z "${WARP_WG_DEVICE_ID:-}" ] || [ -z "${WARP_WG_ACCESS_TOKEN:-}" ]; then
        log_info ">>> 本地缓存缺少 WARP 设备 ID 或访问令牌，正在先自动注册新设备..."
        warp_register_wg_account_common "$custom_ep" 1 || return 1
    fi

    if [ -z "${WARP_WG_DEVICE_ID:-}" ] || [ -z "${WARP_WG_ACCESS_TOKEN:-}" ]; then
        log_err "❌ 无法获取有效的 WARP device_id / access_token，无法绑定许可证！"
        return 1
    fi

    local api_base="${WARP_API_BASE:-https://api.cloudflareclient.com/v0a2158}"
    local put_payload put_resp get_resp
    put_payload=$(printf '{"license":"%s"}' "$lic")
    put_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X PUT "${api_base%/}/reg/${WARP_WG_DEVICE_ID}/account" \
        -H "Authorization: Bearer ${WARP_WG_ACCESS_TOKEN}" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$put_payload" 2>/dev/null || true)
    if [ -z "$put_resp" ]; then
        log_err "❌ 绑定 WARP+ 许可证请求失败（请检查密钥是否有效及可用设备配额是否未超限）！"
        return 1
    fi

    local put_kv wp="" at_raw="" quota="" resp_lic=""
    put_kv=$(printf '%s\n' "$put_resp" | _warp_json_extract_paths_common 2>/dev/null || true)
    wp=$(_warp_kv_get_common "$put_kv" "account.warp_plus")
    [ -z "$wp" ] && wp=$(_warp_kv_get_common "$put_kv" "warp_plus")
    at_raw=$(_warp_kv_get_common "$put_kv" "account.account_type")
    [ -z "$at_raw" ] && at_raw=$(_warp_kv_get_common "$put_kv" "account_type")
    quota=$(_warp_kv_get_common "$put_kv" "account.quota")
    [ -z "$quota" ] && quota=$(_warp_kv_get_common "$put_kv" "quota")
    resp_lic=$(_warp_kv_get_common "$put_kv" "account.license")
    [ -z "$resp_lic" ] && resp_lic=$(_warp_kv_get_common "$put_kv" "license")
    if [ -z "$wp" ] && [ -z "$at_raw" ] && [ -z "$resp_lic" ] && printf '%s' "$put_resp" | grep -qi '"errors"'; then
        log_err "❌ Cloudflare 拒绝了该 WARP+ 许可证密钥！"
        return 1
    fi

    # 拉取最新设备配置以同步升级后的 client_id / reserved 与隧道地址
    get_resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X GET "${api_base%/}/reg/${WARP_WG_DEVICE_ID}" \
        -H "Authorization: Bearer ${WARP_WG_ACCESS_TOKEN}" \
        -H "User-Agent: okhttp/3.12.1" 2>/dev/null || true)
    if [ -n "$get_resp" ]; then
        local get_kv nv4 nv6 npub nep4 nep6 ncid gwp gat gq
        get_kv=$(printf '%s\n' "$get_resp" | _warp_json_extract_paths_common 2>/dev/null || true)
        nv4=$(_warp_kv_get_common "$get_kv" "config.interface.addresses.v4")
        nv6=$(_warp_kv_get_common "$get_kv" "config.interface.addresses.v6")
        npub=$(_warp_kv_get_common "$get_kv" "config.peers.public_key")
        nep4=$(_warp_kv_get_common "$get_kv" "config.peers.endpoint.v4")
        nep6=$(_warp_kv_get_common "$get_kv" "config.peers.endpoint.v6")
        ncid=$(_warp_kv_get_common "$get_kv" "config.client_id")
        gwp=$(_warp_kv_get_common "$get_kv" "account.warp_plus")
        gat=$(_warp_kv_get_common "$get_kv" "account.account_type")
        gq=$(_warp_kv_get_common "$get_kv" "account.quota")
        [ -n "$nv4" ] && WARP_WG_V4="$nv4"
        [[ "$nv6" == *:* ]] && WARP_WG_V6="$nv6"
        is_valid_warp_wg_key_common "$npub" && WARP_WG_PUBLIC_KEY="$npub"
        if [ -n "$ncid" ]; then
            WARP_WG_CLIENT_ID="$ncid"
            WARP_WG_RESERVED=$(warp_decode_client_id_reserved_common "$ncid")
        fi
        if [ -n "$nep4" ] || [ -n "$nep6" ]; then
            _warp_normalize_peer_endpoints_common "${nep4:-$WARP_WG_EP_V4}" "${nep6:-$WARP_WG_EP_V6}"
        fi
        [ -n "$gwp" ] && wp="$gwp"
        [ -n "$gat" ] && at_raw="$gat"
        [ -n "$gq" ] && quota="$gq"
    fi

    if [ -n "$custom_ep" ]; then
        local nep=""
        nep=$(validate_warp_endpoint_arg "$custom_ep" || true)
        [ -n "$nep" ] && WARP_WG_ENDPOINT="$nep"
    fi

    WARP_WG_LICENSE_KEY="${resp_lic:-$lic}"
    if [ "$wp" = "true" ] || [ "$at_raw" = "unlimited" ] || { [[ "$quota" =~ ^[0-9]+$ ]] && [ "$quota" -gt 0 ]; } || [ -n "$resp_lic" ]; then
        WARP_WG_ACCOUNT_TYPE="plus"
    else
        WARP_WG_ACCOUNT_TYPE="plus"
    fi

    warp_save_tunnel_cache_common
    return 0
}
