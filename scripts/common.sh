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
WARP_MASQUE_CACHE="/etc/xray/warp-masque.json"

log_info() { echo -e "${CYAN}$*${PLAIN}"; }
log_ok()   { echo -e "${GREEN}$*${PLAIN}"; }
log_warn() { echo -e "${YELLOW}$*${PLAIN}"; }
log_err()  { echo -e "${RED}$*${PLAIN}" >&2; }

require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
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

has_ipv4() {
    curl -fsS4 --connect-timeout 3 --max-time 5 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1
}

has_ipv6() {
    curl -fsS6 --connect-timeout 3 --max-time 5 https://[2606:4700:4700::1111]/cdn-cgi/trace >/dev/null 2>&1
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
    local url
    for url in "$@"; do
        [ -z "$url" ] && continue
        if curl -fsSL --connect-timeout 15 --retry 3 "$url" -o "$dest"; then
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

        mv -f "$tmp_file" "$target"
        chmod 644 "$target"
        rm -f "/usr/local/bin/${file}" "/etc/xray/${file}"
        rm -rf "$tmp_dir"
    done
}

install_cloudflared() {
    detect_arch || return 1
    local cf_bin="/usr/local/bin/cloudflared"
    local cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH_NAME}"
    local tmp_cf
    tmp_cf=$(mktemp)
    if ! fetch_to_file "$tmp_cf" "$cf_url"; then
        rm -f "$tmp_cf"
        log_err "❌ 下载 cloudflared 失败！"
        return 1
    fi
    install -m 755 "$tmp_cf" "$cf_bin"
    rm -f "$tmp_cf"
}

prompt_tunnel_params() {
    local default_port="${1:-8080}"
    local def_token="" def_domain="" def_port=""
    if [ -f "$TUNNEL_ENV" ]; then
        def_token=$(grep -E '^TUNNEL_TOKEN=' "$TUNNEL_ENV" 2>/dev/null | cut -d'=' -f2- | tr -d "\"' \r" || true)
    elif [ -f "$TUNNEL_CONF" ]; then
        def_token=$(grep -E '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d "\"' \r" || true)
    fi
    if [ -f "$TUNNEL_CONF" ]; then
        def_domain=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d "\"' \r" || true)
        def_port=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d "\"' \r" || true)
    fi
    [ -n "$def_port" ] && default_port="$def_port"

    local input_token input_domain input_port
    while true; do
        if [ -n "$def_token" ]; then
            read_tty -p "请输入 Cloudflare Tunnel Token [回车保持现有]: " input_token || return 1
            [ -z "$input_token" ] && input_token="$def_token"
        else
            read_tty -p "请输入 Cloudflare Tunnel Token (隧道密钥): " input_token || return 1
        fi
        CF_TOKEN=$(echo "$input_token" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        if [ -z "$CF_TOKEN" ]; then
            log_err "❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！"
        elif [[ ! "$CF_TOKEN" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
            log_err "❌ Token 格式非法（请仅输入纯 Token，不要包含 cloudflared 命令、引号或空白字符），请重新检查！"
        else
            break
        fi
    done

    while true; do
        if [ -n "$def_domain" ]; then
            read_tty -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com) [回车保持现有]: " input_domain || return 1
            [ -z "$input_domain" ] && input_domain="$def_domain"
        else
            read_tty -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com): " input_domain || return 1
        fi
        CF_DOMAIN=$(echo "$input_domain" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//' | tr -d ' \r\n"'\''' | tr '[:upper:]' '[:lower:]')
        if [ -z "$CF_DOMAIN" ]; then
            log_err "❌ 域名不能为空！"
        elif [[ ! "$CF_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            log_err "❌ 域名格式无效 (${CF_DOMAIN})，请仅输入合法域名！"
        else
            break
        fi
    done

    while true; do
        read_tty -p "请输入本地 Xray 隧道监听端口 [默认 ${default_port}]: " input_port || return 1
        if [ -z "$input_port" ]; then
            LOCAL_PORT="$default_port"
            break
        fi
        if [[ "$input_port" =~ ^[0-9]+$ ]] && [ "$input_port" -ge 1 ] && [ "$input_port" -le 65535 ]; then
            LOCAL_PORT="$input_port"
            break
        fi
        log_err "❌ 端口必须是 1-65535 之间的数字！"
    done
}

write_cloudflared_systemd_unit() {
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

[Install]
WantedBy=multi-user.target
SERVICE
}

enable_bbr() {
    log_info "\n>>> 检查并开启系统 TCP BBR 加速..."
    local current_cc new_cc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [ "$current_cc" = "bbr" ]; then
        log_ok "✅ 系统已启用 BBR 加速！当前算法：${current_cc}"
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
        log_ok "🎉 成功开启 TCP BBR 加速！当前算法：${new_cc}"
    else
        log_warn "⚠️ 已写入 /etc/sysctl.d/99-bbr.conf；若为受限容器环境，BBR 需在宿主机开启。"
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
        jq -r '(.inbounds // [])[] | (.settings.clients // [])[] | .id // empty' "$cfg" 2>/dev/null | grep -E '^[0-9a-fA-F-]{36}$' | head -n1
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
    local flag line
    [ "$proto" = "udp" ] && flag="-ulnp" || flag="-tlnp"
    if command -v ss >/dev/null 2>&1; then
        line=$(ss "$flag" 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat "$flag" 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    else
        return 1
    fi
    [ -z "$line" ] && return 1
    if echo "$line" | grep -qE '"xray"|[0-9]+/xray'; then
        return 1
    fi
    echo "$line"
    return 0
}

resolve_free_port() {
    local proto="$1"
    local port="$2"
    local label="${3:-$proto}"
    local hint="${4:-}"
    local conflict input
    while conflict=$(check_port_conflict "$proto" "$port"); do
        log_warn "⚠️ 检测到 ${label} ${port} 端口已被其他进程占用: ${conflict}"
        while true; do
            read_tty -p "请输入自定义 ${label} 监听端口 (${hint}，直接回车中止安装): " input || return 1
            [ -z "$input" ] && { log_err "❌ 已中止安装，请先释放 ${port} 端口或指定有效端口。"; return 1; }
            input=$(echo "$input" | tr -d ' \r\n')
            if [[ "$input" =~ ^[0-9]+$ ]] && [ "$input" -ge 1 ] && [ "$input" -le 65535 ]; then
                port="$input"
                break
            fi
            log_err "❌ 端口必须是 1-65535 之间的数字！"
        done
    done
    RESOLVED_PORT="$port"
}

open_firewall_port() {
    local proto="$1"
    local port="$2"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --add-port="${port}/${proto}" --permanent >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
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
            fi
        fi
    fi
}

atomic_write_xray_config() {
    local tmp_cfg="$1"
    local target_cfg="$2"
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg"; then
        log_err "❌ Xray 配置语法校验失败，已保留原配置不受影响！"
        rm -f "$tmp_cfg"
        return 1
    fi
    mkdir -p "$(dirname "$target_cfg")"
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$target_cfg"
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
    fi

    install -m 755 "$tmp_file" "$dest_path"
    rm -f "$tmp_file"
    if [ -n "$symlink_path" ]; then
        ln -sf "$dest_path" "$symlink_path" 2>/dev/null || true
    fi
}

install_unified_xm_ctl() {
    local caller_dir="${1:-}"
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

    if [ -n "$cert" ] && [ -n "$key" ] && [ -f "$cert" ] && [ -f "$key" ]; then
        export CERT_PATH="$cert" KEY_PATH="$key"
        return 0
    fi

    local default_cert="/etc/xray/cert/cert.crt"
    local default_key="/etc/xray/cert/private.key"
    local has_saved_cert=0 choice="" action=""

    while true; do
        has_saved_cert=0
        [ -f "$default_cert" ] && [ -f "$default_key" ] && has_saved_cert=1
        choice=""
        action=""

        if [ "$has_saved_cert" -eq 1 ]; then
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
                if command -v openssl >/dev/null 2>&1 && ! openssl x509 -in "$default_cert" -noout >/dev/null 2>&1; then
                    log_warn "⚠️ 现有证书文件格式无效，请选择 2 重新申请或 3 手动指定！"
                    continue
                fi
                export CERT_PATH="$default_cert" KEY_PATH="$default_key"
                log_ok "✅ 已选择使用已有证书: ${default_cert}"
                return 0
                ;;
            issue)
                local cert_script="" tmp_dir=""
                if [ -n "$caller_dir" ] && [ -f "${caller_dir}/install_cert.sh" ]; then
                    cert_script="${caller_dir}/install_cert.sh"
                elif [ -n "$caller_dir" ] && [ -f "${caller_dir}/scripts/install_cert.sh" ]; then
                    cert_script="${caller_dir}/scripts/install_cert.sh"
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
                if bash "$cert_script" issue && [ -f "$default_cert" ] && [ -f "$default_key" ]; then
                    [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
                    export CERT_PATH="$default_cert" KEY_PATH="$default_key"
                    return 0
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
                log_warn "⚠️ 证书尚未就绪，请重试或选择其他方式。"
                ;;
            manual)
                local input_cert input_key
                read_tty -p "请输入证书公钥路径 (cert.crt / fullchain.pem): " input_cert
                read_tty -p "请输入证书私钥路径 (private.key / privkey.pem): " input_key
                if [ -f "$input_cert" ] && [ -f "$input_key" ]; then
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

is_valid_warp_masque_cache() {
    local f="${1:-$WARP_MASQUE_CACHE}"
    [ -f "$f" ] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    local priv pub v4 v6 ep4 ep6
    priv=$(jq -r '.private_key // empty' "$f" 2>/dev/null || true)
    pub=$(jq -r '.public_key // empty' "$f" 2>/dev/null || true)
    v4=$(jq -r '.v4 // empty' "$f" 2>/dev/null || true)
    v6=$(jq -r '.v6 // empty' "$f" 2>/dev/null || true)
    ep4=$(jq -r '.endpoint_v4 // empty' "$f" 2>/dev/null || true)
    ep6=$(jq -r '.endpoint_v6 // empty' "$f" 2>/dev/null || true)
    [ -n "$priv" ] && [ -n "$pub" ] && [ -n "$v4" ] && [[ "$v6" == *:* ]] && { [ -n "$ep4" ] || [ -n "$ep6" ]; }
}

# 基于 Cloudflare 官方注册接口进行本地 P-256 密钥注册并切换至 MASQUE 协议：
# Step 1: POST /v0a4471/reg 获取设备 id 与临时 token
# Step 2: PATCH /v0a4471/reg/{id} 绑定本地 ECDSA P-256 (secp256r1) 公钥并启用 masque
register_warp_masque_credentials() {
    local req_alpn="${1:-}"
    local force_new="${2:-0}"
    local alpn=""

    if [ "$force_new" != "1" ] && is_valid_warp_masque_cache "$WARP_MASQUE_CACHE"; then
        MASQUE_DEVICE_ID=$(jq -r '.device_id // empty' "$WARP_MASQUE_CACHE" 2>/dev/null || true)
        MASQUE_PRIVATE_KEY=$(jq -r '.private_key // empty' "$WARP_MASQUE_CACHE" 2>/dev/null || true)
        MASQUE_PUBLIC_KEY=$(jq -r '.public_key // empty' "$WARP_MASQUE_CACHE" 2>/dev/null || true)
        MASQUE_V4=$(jq -r '.v4 // "172.16.0.2"' "$WARP_MASQUE_CACHE" 2>/dev/null || echo "172.16.0.2")
        MASQUE_V6=$(jq -r '.v6 // empty' "$WARP_MASQUE_CACHE" 2>/dev/null || true)
        MASQUE_EP_V4=$(jq -r '.endpoint_v4 // "162.159.198.2"' "$WARP_MASQUE_CACHE" 2>/dev/null || echo "162.159.198.2")
        MASQUE_EP_V6=$(jq -r '.endpoint_v6 // "2606:4700:103::2"' "$WARP_MASQUE_CACHE" 2>/dev/null || echo "2606:4700:103::2")
        MASQUE_PORT=$(jq -r '.port // 443' "$WARP_MASQUE_CACHE" 2>/dev/null || echo "443")
        local cached_alpn
        cached_alpn=$(jq -r '.alpn // "h3"' "$WARP_MASQUE_CACHE" 2>/dev/null || echo "h3")
        MASQUE_ALPN="${req_alpn:-${cached_alpn:-h3}}"
        export MASQUE_DEVICE_ID MASQUE_PRIVATE_KEY MASQUE_PUBLIC_KEY MASQUE_V4 MASQUE_V6 MASQUE_EP_V4 MASQUE_EP_V6 MASQUE_PORT MASQUE_ALPN
        return 0
    fi

    alpn="${req_alpn:-h3}"
    local miss="" cmd
    for cmd in openssl curl jq; do
        command -v "$cmd" >/dev/null 2>&1 || miss="${miss} ${cmd}"
    done
    if [ -n "$miss" ]; then
        log_err "❌ 注册 WARP MASQUE 缺少必需工具:${miss}"
        return 1
    fi

    local tmp_dir rand_wg serial ts reg1_body http1 dev_id dev_token
    tmp_dir=$(mktemp -d)
    rand_wg=$(head -c 32 /dev/urandom | base64 | tr -d '\r\n')
    serial=$(openssl rand -hex 8)
    ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
    reg1_body=$(jq -cn \
        --arg key "$rand_wg" \
        --arg tos "$ts" \
        --arg serial "$serial" \
        '{key:$key, install_id:"", fcm_token:"", tos:$tos, model:"PC", serial_number:$serial, os_version:"", key_type:"curve25519", tunnel_type:"wireguard", locale:"en_US"}')

    http1=$(curl -sS --connect-timeout 15 --max-time 25 --retry 2 \
        -o "${tmp_dir}/reg1.json" -w '%{http_code}' \
        -X POST "https://api.cloudflareclient.com/v0a4471/reg" \
        -H "User-Agent: WARP for Android" \
        -H "CF-Client-Version: a-6.35-4471" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -d "$reg1_body" 2>/dev/null || echo "000")
    if [ "$http1" != "200" ]; then
        rm -rf "$tmp_dir"
        log_warn "⚠️ Cloudflare WARP 第一步注册失败 (HTTP ${http1})。"
        return 1
    fi

    dev_id=$(jq -r '.id // empty' "${tmp_dir}/reg1.json" 2>/dev/null || true)
    dev_token=$(jq -r '.token // empty' "${tmp_dir}/reg1.json" 2>/dev/null || true)
    if [ -z "$dev_id" ] || [ -z "$dev_token" ]; then
        rm -rf "$tmp_dir"
        log_warn "⚠️ Cloudflare WARP 注册响应缺少设备 ID 或 Token。"
        return 1
    fi

    if ! openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "${tmp_dir}/priv.pem" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        log_warn "⚠️ 本地生成 ECDSA P-256 密钥失败！"
        return 1
    fi
    local priv_b64 pub_b64 patch_body http2
    priv_b64=$(openssl pkey -in "${tmp_dir}/priv.pem" -outform DER 2>/dev/null | base64 | tr -d '\r\n' || true)
    pub_b64=$(openssl pkey -in "${tmp_dir}/priv.pem" -pubout -outform DER 2>/dev/null | base64 | tr -d '\r\n' || true)
    if [ -z "$priv_b64" ] || [ -z "$pub_b64" ]; then
        rm -rf "$tmp_dir"
        log_warn "⚠️ 导出 P-256 DER 密钥失败！"
        return 1
    fi

    patch_body=$(jq -cn --arg key "$pub_b64" '{key:$key, key_type:"secp256r1", tunnel_type:"masque"}')
    http2=$(curl -sS --connect-timeout 15 --max-time 25 --retry 2 \
        -o "${tmp_dir}/reg2.json" -w '%{http_code}' \
        -X PATCH "https://api.cloudflareclient.com/v0a4471/reg/${dev_id}" \
        -H "User-Agent: WARP for Android" \
        -H "CF-Client-Version: a-6.35-4471" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "Authorization: Bearer ${dev_token}" \
        -d "$patch_body" 2>/dev/null || echo "000")
    if [ "$http2" != "200" ]; then
        rm -rf "$tmp_dir"
        log_warn "⚠️ Cloudflare WARP 第二步绑定 MASQUE 密钥失败 (HTTP ${http2})。"
        return 1
    fi

    local v4 v6 ep_v4_raw ep_v6_raw ep_v4 ep_v6 pub_srv
    v4=$(jq -r '.config.interface.addresses.v4 // empty' "${tmp_dir}/reg2.json" 2>/dev/null || true)
    v6=$(jq -r '.config.interface.addresses.v6 // empty' "${tmp_dir}/reg2.json" 2>/dev/null || true)
    ep_v4_raw=$(jq -r '.config.peers[0].endpoint.v4 // empty' "${tmp_dir}/reg2.json" 2>/dev/null || true)
    ep_v6_raw=$(jq -r '.config.peers[0].endpoint.v6 // empty' "${tmp_dir}/reg2.json" 2>/dev/null || true)
    pub_srv=$(jq -r '.config.peers[0].public_key // empty' "${tmp_dir}/reg2.json" 2>/dev/null || true)
    rm -rf "$tmp_dir"

    [ -z "$v4" ] && v4="172.16.0.2"
    ep_v4=$(echo "$ep_v4_raw" | sed -E 's/:[0-9]+$//' | tr -d ' \r\n')
    ep_v6=$(echo "$ep_v6_raw" | sed -E 's/^\[//; s/\](:[0-9]+)?$//' | tr -d ' \r\n')
    [ -z "$ep_v4" ] && ep_v4="162.159.198.2"
    [ -z "$ep_v6" ] && ep_v6="2606:4700:103::2"

    if [ -z "$pub_srv" ] || [[ "$v6" != *:* ]]; then
        log_warn "⚠️ Cloudflare MASQUE 注册返回字段不完整。"
        return 1
    fi

    mkdir -p /etc/xray
    local tmp_cache
    tmp_cache=$(mktemp /etc/xray/.warp-masque.XXXXXX.json)
    jq -n \
        --arg device_id "$dev_id" \
        --arg private_key "$priv_b64" \
        --arg public_key "$pub_srv" \
        --arg v4 "$v4" \
        --arg v6 "$v6" \
        --arg ep_v4 "$ep_v4" \
        --arg ep_v6 "$ep_v6" \
        --arg alpn "$alpn" \
        '{device_id:$device_id, private_key:$private_key, public_key:$public_key, v4:$v4, v6:$v6, endpoint_v4:$ep_v4, endpoint_v6:$ep_v6, port:443, alpn:$alpn}' \
        > "$tmp_cache"
    chmod 600 "$tmp_cache"
    mv -f "$tmp_cache" "$WARP_MASQUE_CACHE"

    MASQUE_DEVICE_ID="$dev_id"
    MASQUE_PRIVATE_KEY="$priv_b64"
    MASQUE_PUBLIC_KEY="$pub_srv"
    MASQUE_V4="$v4"
    MASQUE_V6="$v6"
    MASQUE_EP_V4="$ep_v4"
    MASQUE_EP_V6="$ep_v6"
    MASQUE_PORT="443"
    MASQUE_ALPN="$alpn"
    export MASQUE_DEVICE_ID MASQUE_PRIVATE_KEY MASQUE_PUBLIC_KEY MASQUE_V4 MASQUE_V6 MASQUE_EP_V4 MASQUE_EP_V6 MASQUE_PORT MASQUE_ALPN
    return 0
}

build_warp_masque_outbound_json() {
    local alpn="${1:-${MASQUE_ALPN:-h3}}"
    local ep="${MASQUE_EP_V4:-162.159.198.2}"
    local port="${MASQUE_PORT:-443}"
    if ! has_ipv4 && has_ipv6 && [ -n "${MASQUE_EP_V6:-}" ]; then
        ep="$MASQUE_EP_V6"
    fi
    jq -cn \
        --arg ep "$ep" \
        --argjson port "$port" \
        --arg alpn "$alpn" \
        --arg priv "$MASQUE_PRIVATE_KEY" \
        --arg pub "$MASQUE_PUBLIC_KEY" \
        --arg v4 "${MASQUE_V4}/32" \
        --arg v6 "${MASQUE_V6}/128" \
        '{
            tag: "warp-masque",
            protocol: "masque",
            settings: {
                address: $ep,
                port: $port
            },
            streamSettings: {
                network: "masque",
                security: "tls",
                tlsSettings: {
                    serverName: "consumer-masque.cloudflareclient.com",
                    alpn: [$alpn]
                },
                masqueSettings: {
                    warp: {
                        privateKey: $priv,
                        publicKey: $pub,
                        address: [$v4, $v6]
                    }
                }
            }
        }'
}
