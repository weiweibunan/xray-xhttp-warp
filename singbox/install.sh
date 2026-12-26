#!/bin/bash
# ==============================================================================
# sing-box 多协议共存一键安装脚本 (xray-xhttp-warp 同系列)
# 支持协议: NaiveProxy (H2/H3) / MASQUE (RFC 9484 CONNECT-IP) / Hysteria2 / SS-2022
# 默认复用现有 /etc/xray/cert 证书、WARP (SOCKS5 或 WireGuard) 与 BBR 调优
# 默认使用独立端口 (24443/25443/28443/29443)，不修改现有 Xray 配置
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

XRAY_CONFIG="${XRAY_CONFIG:-/etc/xray/config.json}"
XRAY_CERT="${XRAY_CERT:-/etc/xray/cert/cert.crt}"
XRAY_KEY="${XRAY_KEY:-/etc/xray/cert/private.key}"
XRAY_WARP_CACHE="${XRAY_WARP_CACHE:-/etc/xray/warp-tunnel.json}"

# CLI / env defaults
OPT_YES="${OPT_YES:-0}"
OPT_TAG="${SINGBOX_TAG:-}"
OPT_CERT="${CERT_PATH:-}"
OPT_KEY="${KEY_PATH:-}"
OPT_SNI="${SB_SNI:-}"
OPT_WARP_MODE="${OPT_WARP_MODE:-auto}" # auto|socks|wg|off
OPT_ROUTE_MODE="${OPT_ROUTE_MODE:-auto}" # auto|inherit|default
OPT_PORT_NAIVE="${PORT_NAIVE:-}"
OPT_PORT_MASQUE="${PORT_MASQUE:-}"
OPT_PORT_HY2="${PORT_HY2:-}"
OPT_PORT_SS="${PORT_SS:-}"
OPT_RESET_CREDS=0
DO_UNINSTALL=0

log_info() { echo -e "${CYAN}$*${PLAIN}"; }
log_ok()   { echo -e "${GREEN}$*${PLAIN}"; }
log_warn() { echo -e "${YELLOW}$*${PLAIN}"; }
log_err()  { echo -e "${RED}$*${PLAIN}" >&2; }

print_help() {
    cat << 'EOF'
用法:
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh) [选项]

选项:
  --yes, -y                    免交互使用默认值（或复用现有配置/证书/WARP）
  --tag <版本>                 指定 sing-box 版本（默认自动拉取最新测试版 prerelease，如 v1.15.0-beta.6）
  --cert <路径>                指定 TLS 证书路径（默认自动复用 /etc/xray/cert/cert.crt）
  --key <路径>                 指定 TLS 私钥路径（默认自动复用 /etc/xray/cert/private.key）
  --sni <域名>                 覆盖 TLS server_name（默认从证书 SAN/CN 自动读取）
  --warp-mode <auto|socks|wg|off>  WARP 出口复用模式（默认 auto: 优先本机 warp-svc，其次 warp-tunnel.json）
  --route-mode <auto|inherit|default>  分流模式（默认 auto: 若存在 /etc/xray/config.json 则继承分流并转为 rule_set）
  --port-naive <端口>          NaiveProxy TCP+UDP 端口（默认 24443）
  --port-masque <端口>         MASQUE TCP+UDP 端口（默认 25443）
  --port-hy2 <端口>            Hysteria2 UDP 端口（默认 28443）
  --port-ss <端口>             Shadowsocks-2022 TCP+UDP 端口（默认 29443）
  --reset-creds                重新生成所有协议密码/密钥（默认重装保留现有凭证）
  --uninstall                  仅卸载 sing-box 与 sb，不影响 Xray / WARP / 证书
  -h, --help                   显示本帮助信息
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --yes|-y) OPT_YES=1; shift ;;
            --tag) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少版本号"; exit 1; }; OPT_TAG="$2"; shift 2 ;;
            --tag=*) OPT_TAG="${1#*=}"; shift ;;
            --cert) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少路径"; exit 1; }; OPT_CERT="$2"; shift 2 ;;
            --cert=*) OPT_CERT="${1#*=}"; shift ;;
            --key) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少路径"; exit 1; }; OPT_KEY="$2"; shift 2 ;;
            --key=*) OPT_KEY="${1#*=}"; shift ;;
            --sni) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少域名"; exit 1; }; OPT_SNI="$2"; shift 2 ;;
            --sni=*) OPT_SNI="${1#*=}"; shift ;;
            --warp-mode) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少模式"; exit 1; }; OPT_WARP_MODE="$2"; shift 2 ;;
            --warp-mode=*) OPT_WARP_MODE="${1#*=}"; shift ;;
            --route-mode) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少模式"; exit 1; }; OPT_ROUTE_MODE="$2"; shift 2 ;;
            --route-mode=*) OPT_ROUTE_MODE="${1#*=}"; shift ;;
            --port-naive) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少端口"; exit 1; }; OPT_PORT_NAIVE="$2"; shift 2 ;;
            --port-naive=*) OPT_PORT_NAIVE="${1#*=}"; shift ;;
            --port-masque) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少端口"; exit 1; }; OPT_PORT_MASQUE="$2"; shift 2 ;;
            --port-masque=*) OPT_PORT_MASQUE="${1#*=}"; shift ;;
            --port-hy2) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少端口"; exit 1; }; OPT_PORT_HY2="$2"; shift 2 ;;
            --port-hy2=*) OPT_PORT_HY2="${1#*=}"; shift ;;
            --port-ss) [ "$#" -ge 2 ] || { log_err "❌ $1 缺少端口"; exit 1; }; OPT_PORT_SS="$2"; shift 2 ;;
            --port-ss=*) OPT_PORT_SS="${1#*=}"; shift ;;
            --reset-creds) OPT_RESET_CREDS=1; shift ;;
            --uninstall|uninstall) DO_UNINSTALL=1; shift ;;
            -h|--help|help) print_help; exit 0 ;;
            *) log_err "❌ 未知参数: $1（运行 --help 查看用法）"; exit 1 ;;
        esac
    done
}

# 非 root 自动 sudo 提权（兼容 bash <(curl ...)）
elevate_if_needed() {
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        return 0
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        log_err "❌ 请使用 root 权限执行此脚本！"
        exit 1
    fi
    log_info ">>> 检测到非 root 用户 ($(id -un))，正在通过 sudo 自动提权..."
    local -a env_args=()
    local v
    for v in REPO_URL SINGBOX_TAG CERT_PATH KEY_PATH SB_SNI OPT_WARP_MODE OPT_ROUTE_MODE OPT_YES \
             PORT_NAIVE PORT_MASQUE PORT_HY2 PORT_SS; do
        if [ "${!v+set}" = "set" ]; then
            env_args+=("${v}=${!v}")
        fi
    done
    local self_src="${BASH_SOURCE[0]:-}"
    if [ -n "$self_src" ] && [ -f "$self_src" ] && [[ "$self_src" != /dev/fd/* ]] && [[ "$self_src" != /proc/*/fd/* ]]; then
        exec sudo env "${env_args[@]}" bash "$self_src" "$@"
    else
        local tmp_self rc=0
        tmp_self=$(mktemp /tmp/sb-install.XXXXXX.sh)
        curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/singbox/install.sh?_ts=$(date +%s)" -o "$tmp_self" || {
            rm -f "$tmp_self"
            log_err "❌ 下载安装脚本进行 sudo 提权失败！请先执行 sudo -i 后重试。"
            exit 1
        }
        chmod 644 "$tmp_self"
        sudo env "${env_args[@]}" bash "$tmp_self" "$@" || rc=$?
        rm -f "$tmp_self"
        exit "$rc"
    fi
}

is_systemd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null || true)" = "systemd" ]
}

read_tty() {
    if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
        read "$@" </dev/tty
    else
        read "$@"
    fi
}

validate_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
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

detect_arch() {
    local m
    m=$(uname -m)
    case "$m" in
        x86_64|amd64) SB_ARCH="amd64" ;;
        aarch64|arm64) SB_ARCH="arm64" ;;
        *)
            log_err "❌ 暂不支持的 CPU 架构: ${m}（仅支持 amd64 / arm64）"
            exit 1
            ;;
    esac
}

install_deps() {
    local missing=()
    local cmd
    for cmd in curl tar jq openssl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    [ "${#missing[@]}" -eq 0 ] && return 0

    log_info ">>> 安装缺失依赖: ${missing[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "${missing[@]}" ca-certificates
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "${missing[@]}" ca-certificates
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache "${missing[@]}" ca-certificates bash iproute2
    else
        log_err "❌ 未识别包管理器，请手动安装: ${missing[*]}"
        exit 1
    fi
}

# 检查 TCP/UDP 端口是否被非 sing-box 进程占用（if/elif 互斥，避免 /proc/net 误回退）
is_port_busy() {
    local proto="$1" port="$2" flag="" out="" line=""
    if command -v ss >/dev/null 2>&1; then
        [ "$proto" = "udp" ] && flag="-unp" || flag="-tlnp"
        out=$(LC_ALL=C ss "$flag" 2>/dev/null || true)
        line=$(printf '%s\n' "$out" | awk -v tp="$port" '
            $1 == "State" || $1 == "Netid" { next }
            /"sing-box"|[0-9]+\/sing-box([^a-zA-Z0-9_-]|$)/ { next }
            {
                loc = ($1 ~ /^(tcp|udp)/) ? $5 : $4
                n = split(loc, a, ":")
                if (n >= 2 && a[n] == tp) { print $0; exit }
            }
        ' || true)
    elif command -v netstat >/dev/null 2>&1; then
        [ "$proto" = "udp" ] && flag="-uanp" || flag="-tlnp"
        out=$(LC_ALL=C netstat "$flag" 2>/dev/null || true)
        line=$(printf '%s\n' "$out" | awk -v pr="$proto" -v tp="$port" '
            tolower($1) ~ ("^" pr "6?$") && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                if (pr == "tcp" && $6 != "LISTEN") next
                if ($0 ~ /"sing-box"|[0-9]+\/sing-box([^a-zA-Z0-9_-]|$)/) next
                n = split($4, a, ":")
                if (n >= 2 && a[n] == tp) { print $0; exit }
            }
        ' || true)
    else
        return 1
    fi
    [ -n "$line" ] && printf '%s\n' "$line" && return 0
    return 1
}

check_and_pick_port() {
    local label="$1" proto="$2" port="$3" used="$4"
    local mode=""
    if ! validate_port "$port"; then
        log_err "❌ ${label} 端口无效: ${port}"
        exit 1
    fi
    case " $used " in
        *" ${port} "*)
            log_err "❌ ${label} 端口 (${port}) 与本脚本其他协议端口重复！"
            exit 1
            ;;
    esac
    local busy=0 conflict=""
    for mode in ${proto//,/ }; do
        if conflict=$(is_port_busy "$mode" "$port"); then
            busy=1
            break
        fi
    done
    if [ "$busy" -eq 1 ]; then
        log_err "❌ ${label} 端口 ${port} (${proto}) 已被其他进程占用: ${conflict}"
        log_warn "   请使用 --port-* 参数指定其他空闲端口后重试。"
        exit 1
    fi
}

extract_cert_sni() {
    local cf="$1" san="" cn=""
    san=$(openssl x509 -in "$cf" -noout -ext subjectAltName 2>/dev/null || true)
    if ! grep -qE 'DNS:|IP Address:' <<< "$san"; then
        san=$(openssl x509 -in "$cf" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi
    cn=$(printf '%s\n' "$san" | grep -oE 'DNS:[^, ]+' | head -n1 | sed 's/^DNS://' || true)
    if [ -z "$cn" ]; then
        cn=$(openssl x509 -in "$cf" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \r\n' || true)
    fi
    printf '%s' "$cn"
}

cert_is_self_signed() {
    local cf="$1" subj="" iss=""
    subj=$(openssl x509 -in "$cf" -noout -subject 2>/dev/null | tr -d '\r' || true)
    iss=$(openssl x509 -in "$cf" -noout -issuer 2>/dev/null | tr -d '\r' || true)
    [ -n "$subj" ] && [ "$subj" = "$iss" ]
}

cert_sha256_pin() {
    local cf="$1"
    openssl x509 -in "$cf" -outform DER 2>/dev/null | openssl dgst -sha256 -binary 2>/dev/null | base64 2>/dev/null | tr -d ' \t\r\n' || true
}

resolve_cert() {
    SELF_SIGNED_CERT=0
    CERT_SOURCE=""
    if [ -n "$OPT_CERT" ] || [ -n "$OPT_KEY" ]; then
        [ -f "$OPT_CERT" ] && [ -f "$OPT_KEY" ] || {
            log_err "❌ 指定的证书或私钥不存在: ${OPT_CERT} / ${OPT_KEY}"
            exit 1
        }
        CERT_FILE="$OPT_CERT"
        KEY_FILE="$OPT_KEY"
        CERT_SOURCE="custom"
    elif [ -f "$XRAY_CERT" ] && [ -f "$XRAY_KEY" ]; then
        CERT_FILE="$XRAY_CERT"
        KEY_FILE="$XRAY_KEY"
        CERT_SOURCE="reused-xray"
        log_ok "✅ 复用现有 Xray TLS 证书: ${CERT_FILE}"
    elif [ -f "${SB_DIR}/cert/cert.crt" ] && [ -f "${SB_DIR}/cert/private.key" ]; then
        CERT_FILE="${SB_DIR}/cert/cert.crt"
        KEY_FILE="${SB_DIR}/cert/private.key"
        CERT_SOURCE="existing-sb"
        log_ok "✅ 复用现有 sing-box 证书: ${CERT_FILE}"
    else
        local sni_gen="${OPT_SNI:-}"
        if [ -z "$sni_gen" ] && [ "$OPT_YES" -eq 0 ]; then
            read_tty -r -p "未检测到 /etc/xray/cert 证书，请输入用于自签测试证书的域名 [默认 example.com]: " sni_gen || true
        fi
        sni_gen="${sni_gen:-example.com}"
        mkdir -p "${SB_DIR}/cert"
        local cnf
        cnf=$(mktemp)
        printf '[req]\ndistinguished_name=dn\n[dn]\n' > "$cnf"
        OPENSSL_CONF="$cnf" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -days 365 -subj "/CN=${sni_gen}" -addext "subjectAltName=DNS:${sni_gen}" \
            -keyout "${SB_DIR}/cert/private.key" -out "${SB_DIR}/cert/cert.crt" >/dev/null 2>&1
        rm -f "$cnf"
        chmod 600 "${SB_DIR}/cert/private.key"
        chmod 644 "${SB_DIR}/cert/cert.crt"
        CERT_FILE="${SB_DIR}/cert/cert.crt"
        KEY_FILE="${SB_DIR}/cert/private.key"
        CERT_SOURCE="self-signed"
        SELF_SIGNED_CERT=1
        log_warn "⚠️ 已在 ${SB_DIR}/cert/ 生成测试自签证书 (CN=${sni_gen})，建议后续用 --cert/--key 替换为正式域名证书。"
    fi

    openssl x509 -in "$CERT_FILE" -noout >/dev/null 2>&1 || {
        log_err "❌ 证书格式无效: ${CERT_FILE}"
        exit 1
    }
    if cert_is_self_signed "$CERT_FILE"; then
        SELF_SIGNED_CERT=1
    fi
    if [ -n "$OPT_SNI" ]; then
        SB_SNI="$OPT_SNI"
    else
        SB_SNI=$(extract_cert_sni "$CERT_FILE")
        [ -n "$SB_SNI" ] || SB_SNI="example.com"
    fi
}

fetch_public_ip() {
    local ip=""
    for url in "https://api.ipify.org" "https://icanhazip.com" "https://ipv4.icanhazip.com"; do
        ip=$(curl -fsSL -4 --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \t\r\n' || true)
        [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { printf '%s' "$ip"; return 0; }
    done
    for url in "https://api64.ipify.org" "https://ipv6.icanhazip.com"; do
        ip=$(curl -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \t\r\n' || true)
        [ -n "$ip" ] && { printf '%s' "$ip"; return 0; }
    done
    printf '%s' "$SB_SNI"
}

resolve_singbox_release() {
    local rel_json="" tag="" asset_name="sing-box-%s-linux-${SB_ARCH}.tar.gz"
    local ver="" target_name=""
    if [ -n "$OPT_TAG" ]; then
        tag="v${OPT_TAG#v}"
        rel_json=$(curl -fsSL --connect-timeout 15 --retry 3 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/${tag}") || {
            log_err "❌ 无法获取 sing-box 版本信息: ${tag}"
            exit 1
        }
    else
        # 默认拉取最新测试版 (prerelease)，支持 MASQUE server (v1.15.0-beta+)
        local list_json=""
        list_json=$(curl -fsSL --connect-timeout 15 --retry 3 "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20") || {
            log_err "❌ 请求 GitHub API 获取 sing-box 版本失败！"
            exit 1
        }
        rel_json=$(printf '%s' "$list_json" | jq -c '([.[] | select(.prerelease == true and .draft == false)][0]) // ([.[] | select(.draft == false)][0]) // empty')
        [ -n "$rel_json" ] || {
            log_err "❌ 未能从 GitHub API 解析出有效 sing-box 测试版！"
            exit 1
        }
        tag=$(printf '%s' "$rel_json" | jq -r '.tag_name // empty')
    fi
    ver="${tag#v}"
    # shellcheck disable=SC2059
    target_name=$(printf "$asset_name" "$ver")
    SB_VER="$ver"
    SB_TAG="$tag"
    SB_DL_URL=$(printf '%s' "$rel_json" | jq -r --arg n "$target_name" '(.assets // [])[] | select(.name == $n) | .browser_download_url' | head -n1 || true)
    SB_DL_SHA=$(printf '%s' "$rel_json" | jq -r --arg n "$target_name" '(.assets // [])[] | select(.name == $n) | (.digest // empty)' | head -n1 | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n' || true)
    [ -n "$SB_DL_URL" ] || {
        log_err "❌ 版本 ${tag} 中未找到安装包: ${target_name}"
        exit 1
    }
}

install_singbox_binary() {
    detect_arch
    resolve_singbox_release
    local cur_ver=""
    if [ -x "$SB_BIN" ]; then
        cur_ver=$("$SB_BIN" version 2>/dev/null | awk '/^sing-box version/{print $3}' | head -n1 | tr -d '\r\n' || true)
    fi
    if [ -n "$cur_ver" ] && [ "$cur_ver" = "$SB_VER" ]; then
        log_ok "✅ sing-box 已是目标版本: v${cur_ver}，跳过下载。"
        return 0
    fi
    log_info ">>> 下载并校验 sing-box ${SB_TAG} (linux-${SB_ARCH})..."
    local tmp_dir tar_file actual="" bin_found=""
    tmp_dir=$(mktemp -d)
    tar_file="${tmp_dir}/sing-box.tar.gz"
    if ! curl -fsSL --connect-timeout 15 --retry 3 "$SB_DL_URL" -o "$tar_file" || [ ! -s "$tar_file" ]; then
        rm -rf "$tmp_dir"
        log_err "❌ 下载 sing-box ${SB_TAG} 失败！"
        exit 1
    fi
    if [[ "$SB_DL_SHA" =~ ^[0-9a-f]{64}$ ]]; then
        actual=$(compute_sha256 "$tar_file")
        if [ -z "$actual" ] || [ "$actual" != "$SB_DL_SHA" ]; then
            rm -rf "$tmp_dir"
            log_err "❌ sing-box 安装包 SHA256 校验失败 (期望: ${SB_DL_SHA}, 实际: ${actual:-空})！"
            exit 1
        fi
        log_ok "✅ SHA256 校验通过"
    fi
    if ! tar -xzf "$tar_file" -C "$tmp_dir"; then
        rm -rf "$tmp_dir"
        log_err "❌ 解压 sing-box 安装包失败！"
        exit 1
    fi
    bin_found=$(find "$tmp_dir" -type f -name sing-box | head -n1 || true)
    if [ -z "$bin_found" ] || [ ! -s "$bin_found" ]; then
        rm -rf "$tmp_dir"
        log_err "❌ 解压后未找到 sing-box 可执行文件！"
        exit 1
    fi
    mkdir -p "$(dirname "$SB_BIN")"
    install -m 755 "$bin_found" "${SB_BIN}.new"
    if ! "${SB_BIN}.new" version >/dev/null 2>&1; then
        rm -f "${SB_BIN}.new"
        rm -rf "$tmp_dir"
        log_err "❌ sing-box 二进制自检失败！"
        exit 1
    fi
    mv -f "${SB_BIN}.new" "$SB_BIN"
    rm -rf "$tmp_dir"
    log_ok "✅ sing-box ${SB_TAG} 安装完成！"
}

detect_warp_egress() {
    WARP_MODE="off"
    WARP_SOCKS_PORT="40000"
    WG_PRIV=""
    WG_PUB=""
    WG_V4=""
    WG_V6=""
    WG_EP_HOST=""
    WG_EP_PORT="2408"
    WG_RES_JSON="null"

    local req
    req=$(printf '%s' "$OPT_WARP_MODE" | tr '[:upper:]' '[:lower:]')
    if [ "$req" = "off" ] || [ "$req" = "none" ]; then
        log_warn "ℹ️ 按参数跳过 WARP 出口复用，所有流量将走 direct 直连。"
        return 0
    fi

    # 优先检测本机已运行的 warp-svc SOCKS5 (兼容 Xray 26.12 扁平与旧嵌套格式)
    if [ "$req" = "auto" ] || [ "$req" = "socks" ] || [ "$req" = "client" ]; then
        local sp=""
        if [ -f "$XRAY_CONFIG" ]; then
            sp=$(jq -r '([.outbounds[]? | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$XRAY_CONFIG" 2>/dev/null || true)
        fi
        [[ "$sp" =~ ^[0-9]+$ ]] && [ "$sp" -ge 1 ] && [ "$sp" -le 65535 ] || sp="40000"
        local warp_live=0
        if is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; then
            warp_live=1
        elif command -v ss >/dev/null 2>&1 && grep -qE "127\.0\.0\.1:${sp}([[:space:]]|$)" <<< "$(ss -tln 2>/dev/null || true)"; then
            warp_live=1
        fi
        if [ "$warp_live" -eq 1 ]; then
            WARP_MODE="socks"
            WARP_SOCKS_PORT="$sp"
            log_ok "✅ 复用现有本机 WARP SOCKS5 出口: 127.0.0.1:${WARP_SOCKS_PORT}"
            return 0
        fi
        if [ "$req" = "socks" ] || [ "$req" = "client" ]; then
            log_warn "⚠️ 未检测到运行中的 warp-svc (127.0.0.1:${sp})，AI 分流暂退回 direct 直连。"
            return 0
        fi
    fi

    # 其次复用 /etc/xray/warp-tunnel.json (sing-box 原生 wireguard endpoint)
    if [ "$req" = "auto" ] || [ "$req" = "wg" ] || [ "$req" = "wireguard" ]; then
        if [ -f "$XRAY_WARP_CACHE" ]; then
            local ep=""
            WG_PRIV=$(jq -r '.private_key // .secret_key // empty' "$XRAY_WARP_CACHE" 2>/dev/null || true)
            WG_PUB=$(jq -r '.public_key // .peer_public_key // "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="' "$XRAY_WARP_CACHE" 2>/dev/null || true)
            WG_V4=$(jq -r '.v4 // .ipv4 // "172.16.0.2"' "$XRAY_WARP_CACHE" 2>/dev/null || true)
            WG_V6=$(jq -r '.v6 // .ipv6 // empty' "$XRAY_WARP_CACHE" 2>/dev/null || true)
            ep=$(jq -r '.endpoint // .endpoint_v4 // "162.159.192.1:2408"' "$XRAY_WARP_CACHE" 2>/dev/null || true)
            WG_RES_JSON=$(jq -c 'if (.reserved | type) == "array" and (.reserved | length) == 3 then .reserved else null end' "$XRAY_WARP_CACHE" 2>/dev/null || echo "null")
            if [ -n "$WG_PRIV" ] && [ -n "$WG_V6" ]; then
                if [[ "$ep" == \[*\]* ]]; then
                    WG_EP_HOST=$(printf '%s' "$ep" | sed -E 's/^\[([^]]+)\].*$/\1/')
                    WG_EP_PORT=$(printf '%s' "$ep" | sed -E 's/^\[[^]]+\]:([0-9]+)$/\1/')
                else
                    WG_EP_HOST="${ep%:*}"
                    WG_EP_PORT="${ep##*:}"
                fi
                [[ "$WG_EP_PORT" =~ ^[0-9]+$ ]] || WG_EP_PORT="2408"
                WARP_MODE="wg"
                log_ok "✅ 复用现有 WARP WireGuard 凭据 (${XRAY_WARP_CACHE} -> ${WG_EP_HOST}:${WG_EP_PORT})"
                return 0
            fi
        fi
    fi

    log_warn "ℹ️ 未检测到可用本机 WARP (warp-svc 或 ${XRAY_WARP_CACHE})，所有流量将走 direct 直连。"
}

check_bbr_status() {
    local cc=""
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [ "$cc" = "bbr" ]; then
        log_ok "✅ 复用系统已启用的 TCP BBR 与内核网络调优 (当前: bbr)"
    else
        log_info "ℹ️ 当前 TCP 拥塞控制为 ${cc}（如需开启 BBR 可运行 xm bbr 或自行配置 sysctl）"
    fi
}

load_or_init_creds() {
    NAIVE_USER=""
    NAIVE_PASS=""
    MASQUE_USER=""
    MASQUE_PASS=""
    HY2_PASS=""
    HY2_OBFS=""
    SS_METHOD="2022-blake3-aes-128-gcm"
    SS_PASS=""
    local prev_naive="" prev_masque="" prev_hy2="" prev_ss=""

    if [ -f "$SB_META" ]; then
        # shellcheck disable=SC1090
        source "$SB_META" || true
        prev_naive="${SB_PORT_NAIVE:-}"
        prev_masque="${SB_PORT_MASQUE:-}"
        prev_hy2="${SB_PORT_HY2:-}"
        prev_ss="${SB_PORT_SS:-}"
        if [ "$OPT_RESET_CREDS" -eq 1 ]; then
            NAIVE_USER=""; NAIVE_PASS=""
            MASQUE_USER=""; MASQUE_PASS=""
            HY2_PASS=""; HY2_OBFS=""
            SS_PASS=""
        else
            NAIVE_USER="${SB_NAIVE_USER:-}"
            NAIVE_PASS="${SB_NAIVE_PASS:-}"
            MASQUE_USER="${SB_MASQUE_USER:-}"
            MASQUE_PASS="${SB_MASQUE_PASS:-}"
            HY2_PASS="${SB_HY2_PASS:-}"
            HY2_OBFS="${SB_HY2_OBFS:-}"
            SS_METHOD="${SB_SS_METHOD:-2022-blake3-aes-128-gcm}"
            SS_PASS="${SB_SS_PASS:-}"
        fi
    fi

    SB_PORT_NAIVE="${OPT_PORT_NAIVE:-${prev_naive:-24443}}"
    SB_PORT_MASQUE="${OPT_PORT_MASQUE:-${prev_masque:-25443}}"
    SB_PORT_HY2="${OPT_PORT_HY2:-${prev_hy2:-28443}}"
    SB_PORT_SS="${OPT_PORT_SS:-${prev_ss:-29443}}"

    [ -n "$NAIVE_USER" ] || NAIVE_USER="sb_$(openssl rand -hex 4)"
    [ -n "$NAIVE_PASS" ] || NAIVE_PASS=$(openssl rand -base64 18 | tr -d '/+=\r\n' | head -c 20)
    [ -n "$MASQUE_USER" ] || MASQUE_USER="mq_$(openssl rand -hex 4)"
    [ -n "$MASQUE_PASS" ] || MASQUE_PASS=$(openssl rand -base64 18 | tr -d '/+=\r\n' | head -c 20)
    [ -n "$HY2_PASS" ] || HY2_PASS=$(openssl rand -base64 18 | tr -d '/+=\r\n' | head -c 20)
    [ -n "$HY2_OBFS" ] || HY2_OBFS=$(openssl rand -base64 18 | tr -d '/+=\r\n' | head -c 16)
    [ -n "$SS_PASS" ] || SS_PASS=$("$SB_BIN" generate rand --base64 16 | tr -d '\r\n')
}

build_default_routing() {
    local warp_mode="$1"
    if [ "$warp_mode" = "off" ]; then
        ROUTE_SOURCE="default (direct)"
        SB_RULE_SETS_JSON="[]"
        SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"}]'
        return 0
    fi
    local -a def_tags=("geosite-openai" "geosite-google-deepmind" "geosite-anthropic")
    local -a ok_rs=()
    local -a ok_tags=()
    local tag url
    for tag in "${def_tags[@]}"; do
        url="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/${tag}.srs"
        if curl -fsSI --connect-timeout 5 --max-time 8 "$url" >/dev/null 2>&1; then
            ok_tags+=("$tag")
            ok_rs+=("{\"tag\":\"${tag}\",\"type\":\"remote\",\"format\":\"binary\",\"url\":\"${url}\",\"update_interval\":\"1d\"}")
        fi
    done
    if [ "${#ok_tags[@]}" -gt 0 ]; then
        ROUTE_SOURCE="default (rule_set: ${ok_tags[*]})"
        SB_RULE_SETS_JSON=$(printf '%s\n' "${ok_rs[@]}" | jq -sc '.')
        local tags_json
        tags_json=$(printf '%s\n' "${ok_tags[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')
        SB_ROUTE_RULES_JSON=$(jq -nc --argjson ts "$tags_json" '
            [
                { action: "sniff" },
                { ip_is_private: true, action: "reject" },
                { rule_set: $ts, action: "resolve", strategy: "prefer_ipv6" },
                { rule_set: $ts, action: "route", outbound: "warp-out" }
            ]
        ')
    else
        ROUTE_SOURCE="default (domain_suffix fallback)"
        SB_RULE_SETS_JSON="[]"
        SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"},{"domain_suffix":["openai.com","chatgpt.com","oaistatic.com","oaiusercontent.com","anthropic.com","claude.ai","gemini.google.com","generativelanguage.googleapis.com","aistudio.google.com","deepmind.google","notebooklm.google.com"],"action":"resolve","strategy":"prefer_ipv6"},{"domain_suffix":["openai.com","chatgpt.com","oaistatic.com","oaiusercontent.com","anthropic.com","claude.ai","gemini.google.com","generativelanguage.googleapis.com","aistudio.google.com","deepmind.google","notebooklm.google.com"],"action":"route","outbound":"warp-out"}]'
    fi
}

build_routing_config() {
    SB_RULE_SETS_JSON="[]"
    SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"}]'
    ROUTE_SOURCE="default"

    local req
    req=$(printf '%s' "$OPT_ROUTE_MODE" | tr '[:upper:]' '[:lower:]')
    if [ "$req" = "default" ] || { [ "$req" = "auto" ] && [ ! -f "$XRAY_CONFIG" ]; }; then
        build_default_routing "$WARP_MODE"
        log_ok "✅ 分流规则来源: ${ROUTE_SOURCE}"
        return 0
    fi
    if [ ! -f "$XRAY_CONFIG" ]; then
        log_warn "⚠️ 指定了 --route-mode inherit 但未找到 ${XRAY_CONFIG}，回退默认 rule_set 分流。"
        build_default_routing "$WARP_MODE"
        return 0
    fi

    # 将 Xray routing.rules 翻译为 sing-box rules + 候选 rule_set 标签列表
    local raw_trans=""
    raw_trans=$(jq -c --arg warp_mode "$WARP_MODE" '
        def norm_out($t):
          if $t == "block" or $t == "blackhole" then "reject"
          elif $t == "direct" then "direct"
          elif ($t == "warp-v6v4-out" or $t == "warp-ipv6-out" or $t == "warp-ipv4-out" or $t == "warp-out" or $t == "socks-warp") then
            (if $warp_mode != "off" then "warp-out" else "SKIP" end)
          else "SKIP" end;

        def out_strategy($t):
          if $t == "warp-v6v4-out" or $t == "warp-out" or $t == "socks-warp" then "prefer_ipv6"
          elif $t == "warp-ipv6-out" then "ipv6_only"
          elif $t == "warp-ipv4-out" then "ipv4_only"
          else "" end;

        def or_combine($parts):
          if ($parts | length) == 0 then null
          elif ($parts | length) == 1 then $parts[0]
          else { type: "logical", mode: "or", rules: $parts } end;

        def and_combine($parts):
          if ($parts | length) == 0 then null
          elif ($parts | length) == 1 then $parts[0]
          else { type: "logical", mode: "and", rules: $parts } end;

        def parse_domains($arr):
          reduce ($arr[] | tostring) as $d (
            {rs: [], suf: [], full: [], kw: [], rx: []};
            if ($d | startswith("geosite:")) then
              ($d | sub("^geosite:"; "") | ascii_downcase | split("@")[0]) as $name
              | if ($name | test("^[a-z0-9._-]+$")) then .rs += ["geosite-" + $name] else . end
            elif ($d | startswith("domain:")) then .suf += [($d | sub("^domain:"; ""))]
            elif ($d | startswith("full:")) then .full += [($d | sub("^full:"; ""))]
            elif ($d | startswith("keyword:")) then .kw += [($d | sub("^keyword:"; ""))]
            elif ($d | startswith("regexp:")) then .rx += [($d | sub("^regexp:"; ""))]
            elif ($d | startswith("ext:")) then .
            else .kw += [$d] end
          )
          | . as $p
          | (
              (if ($p.rs | length) > 0 then [{ rule_set: ($p.rs | unique) }] else [] end)
              + (if ($p.suf | length) > 0 then [{ domain_suffix: ($p.suf | unique) }] else [] end)
              + (if ($p.full | length) > 0 then [{ domain: ($p.full | unique) }] else [] end)
              + (if ($p.kw | length) > 0 then [{ domain_keyword: ($p.kw | unique) }] else [] end)
              + (if ($p.rx | length) > 0 then [{ domain_regex: ($p.rx | unique) }] else [] end)
            )
          | { cond: or_combine(.), tags: ($p.rs | unique) };

        def parse_ips($arr):
          reduce ($arr[] | tostring) as $ip (
            {priv: false, rs: [], cidr: []};
            if $ip == "geoip:private" then .priv = true
            elif ($ip | startswith("geoip:")) then
              ($ip | sub("^geoip:"; "") | ascii_downcase) as $name
              | if ($name | test("^[a-z0-9._-]+$")) then .rs += ["geoip-" + $name] else . end
            elif ($ip | startswith("ext:")) then .
            elif ($ip | test("^[0-9a-fA-F.:]+(/[0-9]+)?$")) then .cidr += [$ip]
            else . end
          )
          | . as $p
          | (
              (if $p.priv then [{ ip_is_private: true }] else [] end)
              + (if ($p.rs | length) > 0 then [{ rule_set: ($p.rs | unique) }] else [] end)
              + (if ($p.cidr | length) > 0 then [{ ip_cidr: ($p.cidr | unique) }] else [] end)
            )
          | { cond: or_combine(.), tags: ($p.rs | unique) };

        def parse_ports($p):
          ($p | tostring | split(",") | map(gsub("\\s+"; "") | select(length > 0))) as $toks
          | reduce $toks[] as $t (
              {eq: [], rng: []};
              if ($t | test("^[0-9]+$")) then .eq += [($t | tonumber)]
              elif ($t | test("^[0-9]+-[0-9]+$")) then .rng += [($t | sub("-"; ":"))]
              else . end
            )
          | (
              (if (.eq | length) > 0 then [{ port: (.eq | unique) }] else [] end)
              + (if (.rng | length) > 0 then [{ port_range: (.rng | unique) }] else [] end)
            )
          | or_combine(.);

        (.routing.domainStrategy // "AsIs") as $rds
        | (.routing.rules // []) as $xrules
        | ([$xrules[] | select(((.ruleTag // "") == "auto-ipstack-direct") and (.ip == ["::/0"]))] | length > 0) as $v6_host
        | (if $v6_host then "prefer_ipv6" else "prefer_ipv4" end) as $resolve_ds
        | reduce $xrules[] as $r (
            { rules: [{ action: "sniff" }], tags: [], skipped: 0, resolved: false };
            ($r.outboundTag // "") as $raw_out
            | norm_out($raw_out) as $nout
            | (($r.ruleTag // "") | startswith("auto-ipstack-")) as $is_auto_stack
            | (($r.network // "") == "tcp,udp" and ([$r | keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1) as $is_catchall
            | if $nout == "SKIP" or ($r.balancerTag? != null) or ($r.inboundTag? != null) then
                (if $nout == "SKIP" or ($r.inboundTag? != null) then .skipped += 1 else . end)
              elif $is_catchall and $nout == "direct" then
                .
              else
                (if ($r.domain? | type == "array") and ($r.domain | length > 0) then parse_domains($r.domain) else {cond: null, tags: []} end) as $dc
                | (if ($r.ip? | type == "array") and ($r.ip | length > 0) then parse_ips($r.ip) else {cond: null, tags: []} end) as $ic
                | (if ($r.port? != null) then parse_ports($r.port) else null end) as $pc
                | (if ($r.network? != null) then { network: ($r.network | tostring | ascii_downcase | split(",") | map(gsub("\\s+"; "") | select(. == "tcp" or . == "udp"))) } else null end) as $nc
                | (if ($r.protocol? | type == "array") then
                     ($r.protocol | map(ascii_downcase | select(. == "http" or . == "tls" or . == "quic" or . == "stun" or . == "dns" or . == "bittorrent" or . == "dtls" or . == "ssh" or . == "rdp" or . == "ntp"))) as $ps
                     | if ($ps | length) > 0 then { protocol: ($ps | unique) } else null end
                   else null end) as $prc
                | ([$dc.cond, $ic.cond, $pc, $nc, $prc] | map(select(. != null))) as $all_c
                | and_combine($all_c) as $cond
                | if $cond == null then
                    .skipped += 1
                  else
                    (if ($is_auto_stack and ($rds == "IPIfNonMatch" or $rds == "IPOnDemand") and (.resolved | not)) then
                       .rules += [{ action: "resolve", strategy: $resolve_ds }] | .resolved = true
                     else . end)
                    | ($dc.tags + $ic.tags) as $new_tags
                    | .tags = ((.tags + $new_tags) | unique)
                    | (if $nout == "reject" then
                         .rules += [($cond + { action: "reject" })]
                       else
                         (if ($is_auto_stack | not) and (out_strategy($raw_out) != "") then
                            .rules += [($cond + { action: "resolve", strategy: out_strategy($raw_out) })]
                          else . end)
                         | .rules += [($cond + { action: "route", outbound: $nout })]
                       end)
                  end
              end
          )
        | (if ([.rules[] | select(.ip_is_private == true)] | length) == 0 then
             .rules = ([.rules[0]] + [{ ip_is_private: true, action: "reject" }] + .rules[1:])
           else . end)
    ' "$XRAY_CONFIG" 2>/dev/null || true)

    if [ -z "$raw_trans" ]; then
        log_warn "⚠️ 解析 ${XRAY_CONFIG} 分流规则失败，回退默认 rule_set 分流。"
        build_default_routing "$WARP_MODE"
        return 0
    fi

    # 校验每个引用的 SagerNet .srs 是否真实存在 (HTTP 200)，避免 404 导致 sing-box 启动失败
    local -a ok_rs=() bad_tags=() all_tags=()
    local tag url repo_rs skipped_cnt
    mapfile -t all_tags < <(printf '%s' "$raw_trans" | jq -r '.tags[]? // empty' | tr -d '\r')
    skipped_cnt=$(printf '%s' "$raw_trans" | jq -r '.skipped // 0')
    for tag in "${all_tags[@]}"; do
        [ -n "$tag" ] || continue
        if [[ "$tag" == geoip-* ]]; then
            repo_rs="sing-geoip"
        else
            repo_rs="sing-geosite"
        fi
        url="https://raw.githubusercontent.com/SagerNet/${repo_rs}/rule-set/${tag}.srs"
        if curl -fsSI --connect-timeout 5 --max-time 8 "$url" >/dev/null 2>&1; then
            ok_rs+=("{\"tag\":\"${tag}\",\"type\":\"remote\",\"format\":\"binary\",\"url\":\"${url}\",\"update_interval\":\"1d\"}")
        else
            bad_tags+=("$tag")
            log_warn "⚠️ SagerNet 官方规则集合中不存在或无法访问: ${tag}.srs，已自动剔除该引用。"
        fi
    done

    local bad_json="[]"
    [ "${#bad_tags[@]}" -gt 0 ] && bad_json=$(printf '%s\n' "${bad_tags[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')
    [ "${#ok_rs[@]}" -gt 0 ] && SB_RULE_SETS_JSON=$(printf '%s\n' "${ok_rs[@]}" | jq -sc '.') || SB_RULE_SETS_JSON="[]"

    SB_ROUTE_RULES_JSON=$(printf '%s' "$raw_trans" | jq -c --argjson bad "$bad_json" '
        def prune($bad):
          if type == "object" then
            if .type == "logical" and (.rules | type == "array") then
              ([.rules[] | prune($bad)]) as $raw_sub
              | ([ $raw_sub[] | select(. != null) ]) as $sub
              | if (.mode == "and") and (($sub | length) != ($raw_sub | length)) then null
                elif ($sub | length) == 0 then null
                elif ($sub | length) == 1 then
                  ($sub[0] + (if has("action") then {action: .action} else {} end) + (if has("outbound") then {outbound: .outbound} else {} end) + (if has("strategy") then {strategy: .strategy} else {} end))
                else .rules = $sub end
            elif has("rule_set") and (.rule_set | type == "array") then
              (.rule_set | map(select(. as $t | ($bad | index($t)) == null))) as $kept
              | if ($kept | length) == 0 then null else .rule_set = $kept end
            else . end
          else . end;

        def rule_has_cond:
          has("rule_set") or has("domain_suffix") or has("domain") or has("domain_keyword") or has("domain_regex")
          or has("ip_is_private") or has("ip_cidr") or has("port") or has("port_range")
          or has("network") or has("protocol") or (.type == "logical");

        [.rules[] | if (.action == "sniff" or ((.action == "resolve") and (rule_has_cond | not))) then . else (prune($bad) | select(. != null)) end]
    ')

    local rs_cnt rule_cnt
    rs_cnt=$(printf '%s' "$SB_RULE_SETS_JSON" | jq 'length')
    rule_cnt=$(printf '%s' "$SB_ROUTE_RULES_JSON" | jq 'length')
    ROUTE_SOURCE="inherited (${XRAY_CONFIG}, ${rs_cnt} rule_set, ${rule_cnt} rules$([ "${skipped_cnt:-0}" -gt 0 ] && printf ', skipped %s' "$skipped_cnt" || true))"
    log_ok "✅ 已继承 Xray 分流并转换为 sing-box rule_set: ${rs_cnt} 个规则集合 / ${rule_cnt} 条规则"
}

generate_config() {
    local tmp_cfg
    tmp_cfg=$(umask 077 && mktemp "${SB_DIR}/config.json.XXXXXX")

    jq -n \
        --arg sni "$SB_SNI" \
        --arg cert "$CERT_FILE" \
        --arg key "$KEY_FILE" \
        --arg cache_db "${SB_DIR}/cache.db" \
        --argjson p_naive "$SB_PORT_NAIVE" \
        --arg n_user "$NAIVE_USER" \
        --arg n_pass "$NAIVE_PASS" \
        --argjson p_masque "$SB_PORT_MASQUE" \
        --arg m_user "$MASQUE_USER" \
        --arg m_pass "$MASQUE_PASS" \
        --argjson p_hy2 "$SB_PORT_HY2" \
        --arg h_pass "$HY2_PASS" \
        --arg h_obfs "$HY2_OBFS" \
        --argjson p_ss "$SB_PORT_SS" \
        --arg ss_method "$SS_METHOD" \
        --arg ss_pass "$SS_PASS" \
        --arg warp_mode "$WARP_MODE" \
        --argjson warp_sp "$WARP_SOCKS_PORT" \
        --arg wg_priv "$WG_PRIV" \
        --arg wg_pub "$WG_PUB" \
        --arg wg_v4 "${WG_V4%/32}" \
        --arg wg_v6 "${WG_V6%/128}" \
        --arg wg_ep_h "$WG_EP_HOST" \
        --argjson wg_ep_p "$WG_EP_PORT" \
        --argjson wg_res "$WG_RES_JSON" \
        --argjson rule_sets "$SB_RULE_SETS_JSON" \
        --argjson route_rules "$SB_ROUTE_RULES_JSON" '
        [
            {
                type: "masque-server",
                tag: "masque-in",
                listen: "::",
                listen_port: $p_masque,
                mtu: 1280,
                version: [1, 2, 3],
                address: ["10.8.0.1/24", "fd00:10:8::1/64"],
                users: [{ username: $m_user, password: $m_pass }],
                tls: {
                    enabled: true,
                    server_name: $sni,
                    certificate_path: $cert,
                    key_path: $key
                }
            }
        ] + (
            if $warp_mode == "wg" then [
                {
                    type: "wireguard",
                    tag: "warp-out",
                    system: false,
                    mtu: 1280,
                    address: [($wg_v4 + "/32"), ($wg_v6 + "/128")],
                    private_key: $wg_priv,
                    peers: [
                        ({
                            address: $wg_ep_h,
                            port: $wg_ep_p,
                            public_key: $wg_pub,
                            persistent_keepalive_interval: 25
                        } + (if ($wg_res | type) == "array" and ($wg_res | length) == 3 then { reserved: $wg_res } else {} end))
                    ]
                }
            ] else [] end
        ) as $endpoints
        | [
            { type: "direct", tag: "direct" }
        ] + (
            if $warp_mode == "socks" then [
                { type: "socks", tag: "warp-out", server: "127.0.0.1", server_port: $warp_sp }
            ] else [] end
        ) as $outbounds
        | {
            log: { level: "warn", timestamp: true },
            http_clients: (
                if ($rule_sets | length) > 0 then [
                    { tag: "default-http", engine: "go" }
                ] else [] end
            ),
            experimental: (
                if ($rule_sets | length) > 0 then {
                    cache_file: { enabled: true, path: $cache_db }
                } else {} end
            ),
            dns: {
                servers: [{ tag: "local", type: "local" }],
                strategy: "prefer_ipv4"
            },
            endpoints: $endpoints,
            inbounds: [
                {
                    type: "naive",
                    tag: "naive-in",
                    listen: "::",
                    listen_port: $p_naive,
                    users: [{ username: $n_user, password: $n_pass }],
                    quic_congestion_control: "bbr",
                    tls: {
                        enabled: true,
                        server_name: $sni,
                        certificate_path: $cert,
                        key_path: $key
                    }
                },
                {
                    type: "hysteria2",
                    tag: "hy2-in",
                    listen: "::",
                    listen_port: $p_hy2,
                    obfs: { type: "salamander", password: $h_obfs },
                    users: [{ password: $h_pass }],
                    bbr_profile: "standard",
                    tls: {
                        enabled: true,
                        server_name: $sni,
                        alpn: ["h3"],
                        certificate_path: $cert,
                        key_path: $key
                    }
                },
                {
                    type: "shadowsocks",
                    tag: "ss2022-in",
                    listen: "::",
                    listen_port: $p_ss,
                    method: $ss_method,
                    password: $ss_pass
                }
            ],
            outbounds: $outbounds,
            route: ({
                default_domain_resolver: "local",
                rules: $route_rules,
                final: "direct"
            } + (if ($rule_sets | length) > 0 then { default_http_client: "default-http", rule_set: $rule_sets } else {} end))
        }
        | if (.http_clients | length) == 0 then del(.http_clients) else . end
        | if (.experimental | length) == 0 then del(.experimental) else . end
    ' > "$tmp_cfg"

    if ! "$SB_BIN" check -c "$tmp_cfg"; then
        rm -f "$tmp_cfg"
        log_err "❌ sing-box 配置校验失败，已保留原配置！"
        exit 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$SB_CONFIG"
    log_ok "✅ 已生成并校验 ${SB_CONFIG}"
}

save_meta() {
    local pin="" pub_ip=""
    [ "$SELF_SIGNED_CERT" -eq 1 ] && pin=$(cert_sha256_pin "$CERT_FILE")
    pub_ip=$(fetch_public_ip)
    local tmp_meta
    tmp_meta=$(umask 077 && mktemp "${SB_DIR}/meta.env.XXXXXX")
    {
        printf 'SB_VERSION=%q\n' "$SB_VER"
        printf 'SB_SNI=%q\n' "$SB_SNI"
        printf 'SB_PUBLIC_IP=%q\n' "$pub_ip"
        printf 'SB_CERT_FILE=%q\n' "$CERT_FILE"
        printf 'SB_KEY_FILE=%q\n' "$KEY_FILE"
        printf 'SB_CERT_SOURCE=%q\n' "$CERT_SOURCE"
        printf 'SB_SELF_SIGNED=%q\n' "$SELF_SIGNED_CERT"
        printf 'SB_CERT_PIN_SHA256=%q\n' "$pin"
        printf 'SB_WARP_MODE=%q\n' "$WARP_MODE"
        printf 'SB_WARP_SOCKS_PORT=%q\n' "$WARP_SOCKS_PORT"
        printf 'SB_ROUTE_SOURCE=%q\n' "${ROUTE_SOURCE:-default}"
        printf 'SB_PORT_NAIVE=%q\n' "$SB_PORT_NAIVE"
        printf 'SB_NAIVE_USER=%q\n' "$NAIVE_USER"
        printf 'SB_NAIVE_PASS=%q\n' "$NAIVE_PASS"
        printf 'SB_PORT_MASQUE=%q\n' "$SB_PORT_MASQUE"
        printf 'SB_MASQUE_USER=%q\n' "$MASQUE_USER"
        printf 'SB_MASQUE_PASS=%q\n' "$MASQUE_PASS"
        printf 'SB_PORT_HY2=%q\n' "$SB_PORT_HY2"
        printf 'SB_HY2_PASS=%q\n' "$HY2_PASS"
        printf 'SB_HY2_OBFS=%q\n' "$HY2_OBFS"
        printf 'SB_PORT_SS=%q\n' "$SB_PORT_SS"
        printf 'SB_SS_METHOD=%q\n' "$SS_METHOD"
        printf 'SB_SS_PASS=%q\n' "$SS_PASS"
    } > "$tmp_meta"
    chmod 600 "$tmp_meta"
    mv -f "$tmp_meta" "$SB_META"
}

write_systemd_and_start() {
    if ! is_systemd; then
        log_warn "⚠️ 当前非 Systemd 环境，未创建 systemd 服务；可手动执行: ${SB_BIN} run -c ${SB_CONFIG}"
        return 0
    fi
    local after_line="After=network-online.target nss-lookup.target"
    [ "$WARP_MODE" = "socks" ] && after_line="${after_line} warp-svc.service"
    cat > "$SB_UNIT" << EOF
[Unit]
Description=sing-box Multi-Protocol Service (NaiveProxy/MASQUE/Hy2/SS-2022)
Documentation=https://sing-box.sagernet.org
${after_line}
Wants=network-online.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
OOMScoreAdjust=-500
ExecStartPre=${SB_BIN} check -c ${SB_CONFIG}
ExecStart=${SB_BIN} run -c ${SB_CONFIG}
Restart=always
RestartSec=3s
LimitNPROC=65535
LimitNOFILE=524288

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sing-box.service >/dev/null 2>&1 || true
    systemctl restart sing-box.service
    sleep 1
    if ! systemctl is-active --quiet sing-box.service; then
        log_err "❌ sing-box 服务启动失败！最近日志："
        journalctl -u sing-box.service -n 25 --no-pager || true
        exit 1
    fi
    log_ok "✅ sing-box.service 已启动并运行中 (active)"
}

install_sb_ctl() {
    local script_dir=""
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)
    local tmp_ctl
    tmp_ctl=$(mktemp)
    if [ -n "$script_dir" ] && [ -f "${script_dir}/sb_ctl.sh" ]; then
        cp -f "${script_dir}/sb_ctl.sh" "$tmp_ctl"
    else
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/singbox/sb_ctl.sh?_ts=$(date +%s)" -o "$tmp_ctl"; then
            rm -f "$tmp_ctl"
            log_warn "⚠️ 下载管理脚本 sb_ctl.sh 失败，可稍后重试。"
            return 0
        fi
    fi
    if bash -n "$tmp_ctl"; then
        install -m 755 "$tmp_ctl" "$SB_CTL"
        ln -sf "$SB_CTL" /usr/bin/sb 2>/dev/null || true
        log_ok "✅ 管理命令 sb 已安装至 ${SB_CTL}"
    else
        log_warn "⚠️ sb_ctl.sh 语法校验失败，已跳过安装。"
    fi
    rm -f "$tmp_ctl"
}

uninstall_sb() {
    if [ "$OPT_YES" -ne 1 ]; then
        local confirm=""
        read_tty -r -p "确认仅卸载 sing-box 与 sb？（不会影响 Xray / WARP / /etc/xray/cert）[y/N]: " confirm || exit 0
        [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { log_warn "已取消卸载。"; exit 0; }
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
    log_ok "✅ sing-box 与 sb 已卸载干净（Xray / WARP / 证书均完好保留）。"
}

main() {
    parse_args "$@"
    elevate_if_needed "$@"
    if [ "$DO_UNINSTALL" -eq 1 ]; then
        uninstall_sb
        exit 0
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}   sing-box 多协议共存安装向导 (NaiveProxy / MASQUE / Hy2 / SS-2022) ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"

    install_deps
    mkdir -p "$SB_DIR"
    check_bbr_status
    resolve_cert
    detect_warp_egress
    install_singbox_binary
    load_or_init_creds

    local used_ports=""
    check_and_pick_port "NaiveProxy" "tcp,udp" "$SB_PORT_NAIVE" "$used_ports"; used_ports+=" ${SB_PORT_NAIVE}"
    check_and_pick_port "MASQUE" "tcp,udp" "$SB_PORT_MASQUE" "$used_ports"; used_ports+=" ${SB_PORT_MASQUE}"
    check_and_pick_port "Hysteria2" "udp" "$SB_PORT_HY2" "$used_ports"; used_ports+=" ${SB_PORT_HY2}"
    check_and_pick_port "SS-2022" "tcp,udp" "$SB_PORT_SS" "$used_ports"

    build_routing_config
    generate_config
    save_meta
    write_systemd_and_start
    install_sb_ctl

    echo ""
    if [ -x "$SB_CTL" ]; then
        "$SB_CTL" info
    fi
}

main "$@"
