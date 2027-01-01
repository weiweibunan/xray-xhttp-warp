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
NFT_PORTS_CONF="/etc/xray/nft_ports.conf"
NFT_PORTS_SCRIPT="/etc/xray/nft_ports_apply.sh"
NFT_PORTS_UNIT="/etc/systemd/system/xray-nft-ports.service"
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

XM_MODULES=(core tunnel hy2 ech geo_core route warp system ssh vision)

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
        [ "$_m" != vision ] || continue
        [ -f "${_XM_MOD_DIR}/${_m}.sh" ] || return 1
    done
    return 0
}

is_systemd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
}

_NEEDS_ROOT=1
_xm_args_want_help() {
    local _prev="" _a _idx=0
    for _a in "$@"; do
        _idx=$((_idx + 1))
        case "$_prev" in
            --auth|-a|--obfs|--token|--license|--key|--ech-keys|--interval|--sni|-s|--user|-u|--build-only|--wrong-ech)
                _prev=""
                continue
                ;;
        esac
        case "$_a" in
            -h|--help) return 0 ;;
            help) [ "$_idx" -le 4 ] && return 0 ;;
        esac
        _prev="$_a"
    done
    return 1
}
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
    if _xm_args_want_help "$@"; then
        _NEEDS_ROOT=0
    elif [ "$_CALLER_NAME" = "warp" ]; then
        case "${1:-}" in
            ""|help|-h|--help) _NEEDS_ROOT=0 ;;
            status|info|test) _can_unpriv_warp_cli && _NEEDS_ROOT=0 ;;
            *)
                case "${2:-}" in
                    help|-h|--help) _NEEDS_ROOT=0 ;;
                    *)
                        case "${3:-}" in
                            help|-h|--help) _NEEDS_ROOT=0 ;;
                        esac
                        ;;
                esac
                ;;
        esac
    elif [ "${1:-}" = "warp" ] || [ "${1:-}" = "15" ]; then
        case "${2:-}" in
            help|-h|--help) _NEEDS_ROOT=0 ;;
            status|info|test) _can_unpriv_warp_cli && _NEEDS_ROOT=0 ;;
            *)
                case "${3:-}" in
                    help|-h|--help) _NEEDS_ROOT=0 ;;
                    *)
                        case "${4:-}" in
                            help|-h|--help) _NEEDS_ROOT=0 ;;
                        esac
                        ;;
                esac
                ;;
        esac
    elif [ "${1:-}" = "ssh" ] || [ "${1:-}" = "ssh-port" ] || [ "${1:-}" = "18" ]; then
        case "${2:-}" in
            help|-h|--help|status|info|show) _NEEDS_ROOT=0 ;;
            *)
                case "${3:-}" in
                    help|-h|--help) _NEEDS_ROOT=0 ;;
                    *)
                        case "${4:-}" in
                            help|-h|--help) _NEEDS_ROOT=0 ;;
                        esac
                        ;;
                esac
                ;;
        esac
    elif [ "${1:-}" = "migrate" ] || [ "${1:-}" = "export" ] || [ "${1:-}" = "23" ] || \
         [ "${1:-}" = "tunnel" ] || [ "${1:-}" = "8" ] || \
         [ "${1:-}" = "ech" ] || [ "${1:-}" = "tls-ech" ] || [ "${1:-}" = "21" ] || \
         [ "${1:-}" = "hy2" ] || [ "${1:-}" = "hysteria" ] || [ "${1:-}" = "hysteria2" ] || [ "${1:-}" = "20" ] || \
         [ "${1:-}" = "route" ] || [ "${1:-}" = "routes" ] || [ "${1:-}" = "19" ] || \
         [ "${1:-}" = "sub" ] || [ "${1:-}" = "subscription" ] || [ "${1:-}" = "22" ] || \
         [ "${1:-}" = "geo" ] || [ "${1:-}" = "geo-cron" ] || [ "${1:-}" = "10" ] || \
         [ "${1:-}" = "cert" ] || [ "${1:-}" = "14" ] || \
         [ "${1:-}" = "update-script" ] || [ "${1:-}" = "self-update" ] || [ "${1:-}" = "upgrade-script" ] || [ "${1:-}" = "16" ] || \
         [ "${1:-}" = "reinstall" ] || [ "${1:-}" = "rebuild" ] || [ "${1:-}" = "17" ] || \
         [ "${1:-}" = "uninstall" ] || [ "${1:-}" = "del" ] || [ "${1:-}" = "24" ] || \
         [ "${1:-}" = "doctor" ] || [ "${1:-}" = "check" ] || [ "${1:-}" = "25" ] || [ "${1:-}" = "d" ]; then
        case "${2:-}" in
            help|-h|--help) _NEEDS_ROOT=0 ;;
            *)
                case "${3:-}" in
                    help|-h|--help) _NEEDS_ROOT=0 ;;
                    *)
                        case "${4:-}" in
                            help|-h|--help) _NEEDS_ROOT=0 ;;
                        esac
                        ;;
                esac
                ;;
        esac
    fi
fi

if [ "$_NEEDS_ROOT" -eq 1 ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ] && [[ "${BASH_SOURCE[0]}" != /dev/fd/* ]] && [[ "${BASH_SOURCE[0]}" != /proc/*/fd/* ]]; then
        echo ">>> 检测到当前为非 root 用户 ($(id -un))，正在通过 sudo 自动提权..." >&2
        _ELEVATE_ENV=()
        for _v in REPO_URL CERT_PATH KEY_PATH XM_LIB_DIR HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy; do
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
                if [ "$_m" = vision ]; then
                    rm -f "$_stage/vision.sh"
                    continue
                fi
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
        if [ "$_m" = vision ] && [ ! -f "$_XM_MOD_DIR/vision.sh" ]; then
            vision_port() { return 1; }
            vision_help() { echo "请运行 xm update-script 补齐 Vision 模块" >&2; }
            manage_vision() { vision_help; return 1; }
            continue
        fi
        # shellcheck disable=SC1090
        . "${_XM_MOD_DIR}/${_m}.sh"
    done
}

_xm_load_modules

xm_print_help() {
    cat << 'EOF'
====================================================================
      Xray (XHTTP + Cloudflare Tunnel + WARP) 统一管理命令 (xm)
====================================================================
用法:
  xm                            打开交互式综合管理主菜单 (含实时健康状态仪表盘)
  xm <1-26> [参数...]           按主菜单序号直接执行对应功能 (如: xm 8, xm 19, xm 25)
  xm <子命令> [参数...]         按功能子命令执行非交互管理

核心子命令 (括号内为等价数字快捷方式):
  info (1)                      查看节点分享链接与运行详情
  start / stop / restart (2-4)  启动 / 停止 / 重启服务 (reload 仅重载 Xray)
  status (5)                    查看 Xray 与 Cloudflare Tunnel 运行状态
  log [xray|tunnel] (6)         实时查看 Xray 或 Cloudflare Tunnel 日志
  uuid [新UUID] (7)             更换或自定义节点 UUID
  tunnel / 8 [子命令]           管理 Cloudflare Tunnel 隧道、H2/H3 测速、优选 CDN 与协议栈
                                (支持: status|enable|token|proto|ip-version|cdn|restart|log|update-core|disable|--help)
  update-core (9)               升级 Xray 官方最新内核 (隧道启用时同步检查 cloudflared)
  geo / geo-cron (10)           管理与定时自动更新 geosite/geoip 规则库
  test (11)                     校验 Xray 配置文件语法
  bbr (12)                      开启 TCP BBR + fq 与 UDP/TCP 缓冲区调优
  loglevel [级别] (13)          切换 Xray 日志级别 (error|warning|info|debug)
  cert [status|issue|renew](14) 管理 SSL 与短期 IP 证书 (acme.sh + 6h 自动续期)
  warp [子命令] (15)            管理双引擎 WARP 分流与自愈 (mode [wg|client]|heal [--ai]|watchdog [on|off|status])
                                (支持: test [--ai]|endpoint [auto]|license|register|status|--help)
  update-script [--rollback] (16)            在线热更新 xm 管理脚本与子模块
  reinstall [--yes] (17)        保持当前参数一键重装并同步最新配置结构
  ssh [子命令|端口] (18)        SSH 安全加固与密钥管理中心 (status|port|key|password|fix-perms|--help)
  route [test|preset|...] (19)  分流路由管理、规则命中模拟器与场景预设 (xm route --help)
  hy2 [子命令] (20)             管理 Hysteria2 节点、端口跳跃自愈与真机自检 (status|test|enable|cc|hop|disable|--help)
  ech [子命令] (21)             管理 TLS ECH 加密 SNI 三开关与 HPKE 密码学自检 (xm ech --help)
  sub [base64|raw|--no-ech](22) 导出全节点聚合订阅串或原始链接列表
  migrate [--help] (23)         导出跨机迁移 / 明文带参重装一键命令
  uninstall [--yes] (24)        卸载 Xray，默认保留证书、acme.sh 和 WARP 客户端
  doctor [--fix] [--deep] [--json] (25) 全栈健康体检、深度出口探测与一键自愈 (快捷键: d，别名: xm check)
  vision [子命令] (26)          管理 VLESS + TCP (RAW) + TLS + Vision (status|enable [端口]|link|disable)
  help / -h / --help            显示本帮助信息
====================================================================
EOF
}

# 将 UTC 年月日时分秒零子进程转换为 Unix Epoch 秒并写入目标变量
_xm_ymd_hms_to_epoch_var() {
    local _out_var="$1" _y=$((10#$2)) _m=$((10#$3)) _d=$((10#$4)) _hh=$((10#$5)) _mm=$((10#$6)) _ss=$((10#$7))
    [ "$_m" -le 2 ] && _y=$((_y - 1))
    local _era=$(( (_y >= 0 ? _y : _y - 399) / 400 ))
    local _yoe=$(( _y - _era * 400 ))
    local _mp=$(( _m > 2 ? _m - 3 : _m + 9 ))
    local _doy=$(( (153 * _mp + 2) / 5 + _d - 1 ))
    local _doe=$(( _yoe * 365 + _yoe / 4 - _yoe / 100 + _doy ))
    local _days=$(( _era * 146097 + _doe - 719468 ))
    printf -v "$_out_var" '%d' "$(( _days * 86400 + _hh * 3600 + _mm * 60 + _ss ))"
}

# 将 OpenSSL ASN1 时间串 (如 "May 21 04:19:00 2026 GMT") 零子进程转换为 UTC Epoch 秒 (兜底回退用)
_xm_asn1_date_to_epoch() {
    local raw="${1:-}" mon_s="" d="" t="" y="" hh="" mm="" ss="" m=0 _ep=0
    raw="${raw#*=}"
    read -r mon_s d t y _ <<< "$raw"
    case "$mon_s" in
        Jan) m=1 ;; Feb) m=2 ;; Mar) m=3 ;; Apr) m=4 ;; May) m=5 ;; Jun) m=6 ;;
        Jul) m=7 ;; Aug) m=8 ;; Sep) m=9 ;; Oct) m=10 ;; Nov) m=11 ;; Dec) m=12 ;;
        *) return 1 ;;
    esac
    [[ "$d" =~ ^[0-9]+$ ]] && [[ "$y" =~ ^[0-9]{4}$ ]] || return 1
    IFS=':' read -r hh mm ss <<< "$t"
    [[ "$hh" =~ ^[0-9]+$ ]] && [[ "$mm" =~ ^[0-9]+$ ]] && [[ "$ss" =~ ^[0-9]+$ ]] || return 1
    _xm_ymd_hms_to_epoch_var _ep "$y" "$m" "$d" "$hh" "$mm" "$ss"
    printf '%d' "$_ep"
}

declare -A _XM_B64_MAP=()
_XM_CERT_B64=""
_XM_CERT_MAX_BYTES=0
_XM_DER_BYTE=0
_XM_DER_NEXT=0
_XM_DER_LEN=0

_xm_init_b64_map() {
    [ "${#_XM_B64_MAP[@]}" -gt 0 ] && return 0
    local alpha="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" i
    for ((i = 0; i < 64; i++)); do
        _XM_B64_MAP["${alpha:i:1}"]=$i
    done
    _XM_B64_MAP["="]=0
}

_xm_cert_byte_at() {
    local idx="$1" gi rem v0 v1 v2 v3 trip
    [ "$idx" -ge 0 ] && [ "$idx" -lt "$_XM_CERT_MAX_BYTES" ] || return 1
    gi=$(( (idx / 3) * 4 ))
    rem=$(( idx % 3 ))
    v0="${_XM_B64_MAP[${_XM_CERT_B64:gi:1}]:--1}"
    v1="${_XM_B64_MAP[${_XM_CERT_B64:gi+1:1}]:--1}"
    v2="${_XM_B64_MAP[${_XM_CERT_B64:gi+2:1}]:--1}"
    v3="${_XM_B64_MAP[${_XM_CERT_B64:gi+3:1}]:--1}"
    [ "$v0" -ge 0 ] && [ "$v1" -ge 0 ] && [ "$v2" -ge 0 ] && [ "$v3" -ge 0 ] || return 1
    trip=$(( (v0 << 18) | (v1 << 12) | (v2 << 6) | v3 ))
    case "$rem" in
        0) _XM_DER_BYTE=$(( (trip >> 16) & 255 )) ;;
        1)
            [ "${_XM_CERT_B64:gi+2:1}" != "=" ] || return 1
            _XM_DER_BYTE=$(( (trip >> 8) & 255 ))
            ;;
        2)
            [ "${_XM_CERT_B64:gi+3:1}" != "=" ] || return 1
            _XM_DER_BYTE=$(( trip & 255 ))
            ;;
    esac
}

_xm_der_read_len() {
    local pos="$1" b0 nb k v=0
    _xm_cert_byte_at "$pos" || return 1
    b0="$_XM_DER_BYTE"
    if [ "$b0" -lt 128 ]; then
        _XM_DER_LEN="$b0"
        _XM_DER_NEXT=$((pos + 1))
        return 0
    fi
    nb=$((b0 & 127))
    [ "$nb" -ge 1 ] && [ "$nb" -le 3 ] || return 1
    for ((k = 1; k <= nb; k++)); do
        _xm_cert_byte_at $((pos + k)) || return 1
        v=$(( (v << 8) | _XM_DER_BYTE ))
    done
    _XM_DER_LEN="$v"
    _XM_DER_NEXT=$((pos + 1 + nb))
}

_xm_der_parse_time_tlv() {
    local pos="$1" out_var="$2" tag s="" k ch yy yyyy
    _xm_cert_byte_at "$pos" || return 1
    tag="$_XM_DER_BYTE"
    [ "$tag" -eq 23 ] || [ "$tag" -eq 24 ] || return 1
    _xm_der_read_len $((pos + 1)) || return 1
    for ((k = 0; k < _XM_DER_LEN; k++)); do
        _xm_cert_byte_at $((_XM_DER_NEXT + k)) || return 1
        ch="$_XM_DER_BYTE"
        if [ "$ch" -ge 48 ] && [ "$ch" -le 57 ]; then
            s+=$((ch - 48))
        elif [ "$ch" -eq 90 ]; then
            s+="Z"
        else
            s+="?"
        fi
    done
    _XM_DER_NEXT=$((_XM_DER_NEXT + _XM_DER_LEN))
    if [ "$tag" -eq 23 ] && [[ "$s" =~ ^([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
        yy=$((10#${BASH_REMATCH[1]}))
        [ "$yy" -ge 50 ] && yyyy=$((1900 + yy)) || yyyy=$((2000 + yy))
        _xm_ymd_hms_to_epoch_var "$out_var" "$yyyy" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}" "${BASH_REMATCH[6]}"
        return 0
    elif [ "$tag" -eq 24 ] && [[ "$s" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
        _xm_ymd_hms_to_epoch_var "$out_var" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}" "${BASH_REMATCH[6]}"
        return 0
    fi
    return 1
}

# 纯 Bash 零子进程按需解析 X.509 PEM 证书 RFC 5280 ASN.1 DER Validity (UTCTime / GeneralizedTime)
_xm_fast_parse_cert_epochs() {
    local cfile="$1" raw="" n=0 pos=0 step=0 rc=1
    _XM_CERT_CACHE_START=0
    _XM_CERT_CACHE_END=0
    [ -r "$cfile" ] || return 1
    IFS= read -r -d '' raw < "$cfile" || true
    [[ "$raw" == *"-----BEGIN CERTIFICATE-----"* ]] || return 1
    raw="${raw#*-----BEGIN CERTIFICATE-----}"
    raw="${raw%%-----END CERTIFICATE-----*}"
    _XM_CERT_B64="${raw//[[:space:]]/}"
    n=$(( (${#_XM_CERT_B64} / 4) * 4 ))
    if [ "$n" -ge 64 ]; then
        _xm_init_b64_map
        _XM_CERT_MAX_BYTES=$(( (n / 4) * 3 ))
        if _xm_cert_byte_at 0 && [ "$_XM_DER_BYTE" -eq 48 ] && _xm_der_read_len 1; then
            pos="$_XM_DER_NEXT"
            if _xm_cert_byte_at "$pos" && [ "$_XM_DER_BYTE" -eq 48 ] && _xm_der_read_len $((pos + 1)); then
                pos="$_XM_DER_NEXT"
                if _xm_cert_byte_at "$pos" && [ "$_XM_DER_BYTE" -eq 160 ]; then
                    _xm_der_read_len $((pos + 1)) && pos=$((_XM_DER_NEXT + _XM_DER_LEN)) || pos=-1
                fi
                for step in 2 48 48; do
                    [ "$pos" -ge 0 ] || break
                    if _xm_cert_byte_at "$pos" && [ "$_XM_DER_BYTE" -eq "$step" ] && _xm_der_read_len $((pos + 1)); then
                        pos=$((_XM_DER_NEXT + _XM_DER_LEN))
                    else
                        pos=-1
                    fi
                done
                if [ "$pos" -ge 0 ] && _xm_cert_byte_at "$pos" && [ "$_XM_DER_BYTE" -eq 48 ] && _xm_der_read_len $((pos + 1)); then
                    pos="$_XM_DER_NEXT"
                    if _xm_der_parse_time_tlv "$pos" _XM_CERT_CACHE_START; then
                        pos="$_XM_DER_NEXT"
                        if _xm_der_parse_time_tlv "$pos" _XM_CERT_CACHE_END && [ "$_XM_CERT_CACHE_END" -gt 0 ]; then
                            rc=0
                        fi
                    fi
                fi
            fi
        fi
    fi
    _XM_CERT_B64=""
    return "$rc"
}

_XM_CERT_CACHE_FILE=""
_XM_CERT_CACHE_START=0
_XM_CERT_CACHE_END=0

# <50ms 纯本地零网络阻塞实时健康仪表盘状态栏
xm_render_dashboard_header() {
    local cf_live="${1:-0}" hy2_on="${2:-0}" hy2_hop_live="${3:-1}"
    local anom=0 _sysd=0 _cfg_txt=""
    local xray_b="" tun_b="" warp_b="" cert_b="" bbr_b=""

    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        _sysd=1
    fi
    if [ -r "$CONFIG" ]; then
        IFS= read -r -d '' _cfg_txt < "$CONFIG" || true
    fi

    # 1. Xray 状态
    if [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1; then
        xray_b="Xray:${CYAN}仅WARP模式${PLAIN}"
    elif [ ! -f "$CONFIG" ]; then
        xray_b="Xray:${RED}○未配置!${PLAIN}"
        anom=$((anom + 1))
    else
        local x_up=0
        if [ "$_sysd" -eq 1 ]; then
            systemctl is-active --quiet xray 2>/dev/null && x_up=1
        elif declare -F is_proc_alive >/dev/null 2>&1; then
            is_proc_alive xray && x_up=1
        fi
        if [ "$x_up" -eq 1 ]; then
            xray_b="Xray:${GREEN}●运行中${PLAIN}"
        else
            xray_b="Xray:${RED}○未运行!${PLAIN}"
            anom=$((anom + 1))
        fi
    fi

    # 2. Tunnel 状态 (仅在容器隧道或双模式开启时展示)
    if [ "${TUNNEL_MODE:-0}" = "1" ] || [ "${CF_TUNNEL_ENABLED:-0}" = "1" ]; then
        if [ "$cf_live" -eq 1 ]; then
            tun_b=" | Tunnel:${GREEN}●在线${PLAIN}"
        else
            tun_b=" | Tunnel:${RED}○离线!${PLAIN}"
            anom=$((anom + 1))
        fi
    fi

    # 3. WARP 双引擎状态
    if [[ "$_cfg_txt" == *'"protocol"'*'"wireguard"'* ]] && [[ "$_cfg_txt" != *'"socks-warp"'* ]]; then
        warp_b=" | WARP:${GREEN}●WG${PLAIN}"
    elif [[ "$_cfg_txt" == *'"socks-warp"'* ]]; then
        if ! command -v warp-cli >/dev/null 2>&1; then
            warp_b=" | WARP:${RED}○cli缺失!${PLAIN}"
            anom=$((anom + 1))
        elif [ "$_sysd" -eq 1 ] && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
            warp_b=" | WARP:${RED}○cli停运!${PLAIN}"
            anom=$((anom + 1))
        else
            warp_b=" | WARP:${GREEN}●cli${PLAIN}"
        fi
    elif [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1; then
        if [ "$_sysd" -eq 1 ] && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
            warp_b=" | WARP:${RED}○cli停运!${PLAIN}"
            anom=$((anom + 1))
        else
            warp_b=" | WARP:${GREEN}●cli${PLAIN}"
        fi
    else
        warp_b=" | WARP:${YELLOW}○未开${PLAIN}"
    fi

    # 4. SSL 证书倒计时 (纯容器隧道模式与仅 WARP 模式省略)
    if [ "${TUNNEL_MODE:-0}" != "1" ] && [ -f "$CONFIG" ]; then
        local cpath=""
        if [[ "$_cfg_txt" =~ \"certificateFile\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
            cpath="${BASH_REMATCH[1]}"
        elif [ -f "/etc/xray/cert/cert.crt" ]; then
            cpath="/etc/xray/cert/cert.crt"
        fi
        if [ -z "$cpath" ] || [ ! -f "$cpath" ]; then
            cert_b=" | SSL证书:${RED}○缺失!${PLAIN}"
            anom=$((anom + 1))
        else
            if [ "$_XM_CERT_CACHE_FILE" != "$cpath" ] || [ "$_XM_CERT_CACHE_END" -le 0 ]; then
                if ! _xm_fast_parse_cert_epochs "$cpath" && command -v openssl >/dev/null 2>&1; then
                    local _dates="" _sl="" _el=""
                    _dates=$(openssl x509 -in "$cpath" -noout -startdate -enddate 2>/dev/null || true)
                    _sl=$(printf '%s\n' "$_dates" | grep '^notBefore=' | head -n1 || true)
                    _el=$(printf '%s\n' "$_dates" | grep '^notAfter=' | head -n1 || true)
                    _XM_CERT_CACHE_START=$(_xm_asn1_date_to_epoch "$_sl" 2>/dev/null || echo 0)
                    _XM_CERT_CACHE_END=$(_xm_asn1_date_to_epoch "$_el" 2>/dev/null || echo 0)
                fi
                _XM_CERT_CACHE_FILE="$cpath"
            fi
            if [ "$_XM_CERT_CACHE_END" -gt 0 ]; then
                local _now_ts=0 _rem_s=0 _tot_d=90
                printf -v _now_ts '%(%s)T' -1 2>/dev/null || _now_ts=$(date +%s)
                _rem_s=$(( _XM_CERT_CACHE_END - _now_ts ))
                [ "$_XM_CERT_CACHE_START" -gt 0 ] && _tot_d=$(( (_XM_CERT_CACHE_END - _XM_CERT_CACHE_START) / 86400 ))
                if [ "$_rem_s" -le 0 ]; then
                    cert_b=" | SSL证书:${RED}○已过期!${PLAIN}"
                    anom=$((anom + 1))
                elif [ "$_rem_s" -lt 172800 ]; then
                    cert_b=" | SSL证书:${RED}⚠剩$(( _rem_s / 3600 ))h!${PLAIN}"
                    anom=$((anom + 1))
                elif [ "$_tot_d" -gt 10 ] && [ $(( _rem_s / 86400 )) -lt 14 ]; then
                    cert_b=" | SSL证书:${YELLOW}⚠剩$(( _rem_s / 86400 ))天${PLAIN}"
                    anom=$((anom + 1))
                else
                    cert_b=" | SSL证书:${GREEN}●剩$(( _rem_s / 86400 ))天${PLAIN}"
                fi
            else
                cert_b=" | SSL证书:${YELLOW}⚠解析异常${PLAIN}"
                anom=$((anom + 1))
            fi
        fi
    fi

    # 5. BBR 拥塞控制状态 (直读 /proc 零子进程)
    local _bbr_cc=""
    if [ -r /proc/sys/net/ipv4/tcp_congestion_control ]; then
        IFS= read -r _bbr_cc < /proc/sys/net/ipv4/tcp_congestion_control || true
        if [[ "$_bbr_cc" == bbr* ]]; then
            bbr_b=" | BBR:${GREEN}●开启${PLAIN}"
        else
            bbr_b=" | BBR:${YELLOW}○${_bbr_cc:-未开}${PLAIN}"
            anom=$((anom + 1))
        fi
    else
        bbr_b=" | BBR:${CYAN}●内核托管${PLAIN}"
    fi

    # 6. Hy2 跳跃内核规则失步告警
    local hy2_warn_b=""
    if [ "$hy2_on" -eq 1 ] && [ "$hy2_hop_live" = "0" ]; then
        hy2_warn_b=" | Hy2跳跃:${RED}⚠未生效${PLAIN}"
        anom=$((anom + 1))
    fi

    echo -e " 状态: ${xray_b}${tun_b}${warp_b}${cert_b}${bbr_b}${hy2_warn_b}"
    if [ "$anom" -gt 0 ]; then
        echo -e " ${YELLOW}⚠ 检测到 ${anom} 项异常，输入 ${GREEN}d${YELLOW} (或执行 ${GREEN}xm doctor --fix${YELLOW}) 可一键体检并自动修复！${PLAIN}"
    fi
}

menu() {
    while true; do
        _XM_CERT_CACHE_END=0
        load_tunnel_meta
        local _cf_live=0 _hy2_on=0
        if [ "$TUNNEL_MODE" = "1" ] || [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            is_cloudflared_running && _cf_live=1
        fi
        hy2_get_current_cc_info && _hy2_on=1
        [ -t 1 ] && clear 2>/dev/null || true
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
        echo -e "--------------------------------------------------"
        xm_render_dashboard_header "$_cf_live" "$_hy2_on" "${_HY2_CUR_HOP_LIVE:-1}"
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
            if [ "$_cf_live" -eq 1 ]; then
                echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 隧道与 H2/H3 协议 (tunnel) ${GREEN}[运行中 | $(cf_tunnel_proto_short_badge)]${PLAIN}"
            else
                echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 隧道与 H2/H3 协议 (tunnel) ${RED}[未运行! | $(cf_tunnel_proto_short_badge)]${PLAIN}"
            fi
        elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            if [ "$_cf_live" -eq 1 ]; then
                echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 附加隧道 (tunnel) ${GREEN}[运行中 | $(cf_tunnel_proto_short_badge)]${PLAIN}"
            else
                echo -e " ${GREEN}8.${PLAIN} 管理 Cloudflare Tunnel 附加隧道 (tunnel) ${RED}[已开启·未运行! | $(cf_tunnel_proto_short_badge)]${PLAIN}"
            fi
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
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 双引擎分流 (warp) ${GREEN}[内置WG]${PLAIN}"
        elif [ -f "$CONFIG" ] && grep -q '"socks-warp"' "$CONFIG" 2>/dev/null && command -v warp-cli >/dev/null 2>&1; then
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 双引擎分流 (warp) ${CYAN}[warp-cli]${PLAIN}"
        elif command -v warp-cli >/dev/null 2>&1; then
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 双引擎分流 (warp) ${CYAN}[warp-cli]${PLAIN}"
        elif [ -f "$WARP_CACHE_FILE" ]; then
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 双引擎分流 (warp) ${YELLOW}[WG凭据已缓存]${PLAIN}"
        else
            echo -e " ${GREEN}15.${PLAIN} 管理 Cloudflare WARP 双引擎分流 (warp) ${YELLOW}[未启用]${PLAIN}"
        fi
        echo -e " ${GREEN}16.${PLAIN} 仅更新 xm 管理脚本 (update-script)"
        echo -e " ${GREEN}17.${PLAIN} 一键保持当前参数重装同步最新配置 (reinstall)"
        echo -e " ${GREEN}18.${PLAIN} SSH 端口修改与仅密钥登录加固 (ssh)"
        echo -e " ${GREEN}19.${PLAIN} 管理分流路由与 WARP 多出口 (route)"
        if [ "$_hy2_on" -eq 1 ]; then
            if [ "${_HY2_CUR_HOP_LIVE:-1}" = "0" ]; then
                echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${YELLOW}[已开启 | ${_HY2_CUR_BADGE}]${PLAIN}"
            else
                echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${GREEN}[已开启 | ${_HY2_CUR_BADGE}]${PLAIN}"
            fi
        else
            echo -e " ${GREEN}20.${PLAIN} 管理 Hysteria2 协议节点 (hy2) ${YELLOW}[未开启]${PLAIN}"
        fi
        load_ech_meta
        local _ech_badges=()
        if [ "$TUNNEL_MODE" = "1" ]; then
            [ "$CF_ECH_ENABLED" = "1" ] && _ech_badges+=("优选:开") || _ech_badges+=("优选:关")
        else
            ech_is_direct_enabled && _ech_badges+=("直连:开") || _ech_badges+=("直连:关")
            ech_is_hy2_enabled && _ech_badges+=("Hy2:开") || _ech_badges+=("Hy2:关")
            [ "$CF_ECH_ENABLED" = "1" ] && _ech_badges+=("优选:开") || _ech_badges+=("优选:关")
        fi
        echo -e " ${GREEN}21.${PLAIN} 管理 TLS ECH 加密 SNI (ech) ${CYAN}[${_ech_badges[*]}]${PLAIN}"
        echo -e " ${GREEN}22.${PLAIN} 导出全节点 Base64 聚合订阅 (sub)"
        echo -e " ${GREEN}23.${PLAIN} 导出跨机迁移/明文重装一键命令 (migrate)"
        echo -e "--------------------------------------------------"
        echo -e " ${RED}24.${PLAIN} 彻底卸载清理组件 (uninstall)"
        echo -e " ${GREEN}25.${PLAIN} 全栈健康体检与一键自愈 (doctor) ${CYAN}[快捷键: d]${PLAIN}"
        local _vision_port
        if [ -f "$_XM_MOD_DIR/vision.sh" ]; then
            _vision_port=$(vision_port 2>/dev/null || true)
        else
            _vision_port="缺少模块，请执行 xm update-script"
        fi
        echo -e " ${GREEN}26.${PLAIN} 管理 VLESS + TCP (RAW) + TLS + Vision (vision) [${_vision_port:-未开启}]"
        echo -e " ${YELLOW}0.${PLAIN} 退出菜单"
        echo -e "${BLUE}==================================================${PLAIN}"
        local choice=""
        read_tty -r -p "请输入选项 [0-26 / d]: " choice || break
        choice="${choice//[[:space:]]/}"
        case "$choice" in
            "") continue ;;
            1) show_info ;;
            2) start_xray ;;
            3) stop_xray ;;
            4) restart_xray ;;
            5) status_xray ;;
            6) show_log ;;
            7) reset_uuid ;;
            8) manage_native_tunnel && continue ;;
            9) upgrade_core ;;
            10) manage_geo && continue ;;
            11) test_config ;;
            12) enable_bbr ;;
            13) set_loglevel ;;
            14) manage_cert && continue ;;
            15) manage_warp && continue ;;
            16) update_xm_script 1 ;;
            17) reinstall_keep_params 1 ;;
            18) manage_ssh && continue ;;
            19) manage_routes && continue ;;
            20) manage_hy2 && continue ;;
            21) manage_ech && continue ;;
            22) show_sub ;;
            23) export_migrate_command ;;
            24) uninstall_xray ;;
            26) manage_vision ;;
            25|d|D|doctor|check)
                local _doc_rc=0
                manage_doctor --interactive || _doc_rc=$?
                [ "$_doc_rc" -eq 2 ] && continue
                ;;
            0) exit 0 ;;
            *) echo -e "${RED}输入无效，请重新输入！${PLAIN}" ;;
        esac
        echo ""
        read_tty -r -p "按回车键返回主菜单..." _pause || break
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

if _xm_args_want_help "$@"; then
    case "${1:-}" in
        ""|menu|help|-h|--help|1|info|2|start|3|stop|4|restart|res|reload|reload-xray|5|status|7|uuid|9|update-core|update-cloudflared|upgrade-cloudflared|update-geo|11|test|12|bbr|13|loglevel)
            xm_print_help
            exit 0
            ;;
        6|log)
            echo "用法: xm log [xray|tunnel]"
            exit 0
            ;;
        8|tunnel|token)
            tunnel_print_help
            exit 0
            ;;
        21|ech|tls-ech)
            ech_print_help
            exit 0
            ;;
        26|vision) vision_help; exit 0 ;;
        25|doctor|check|d)
            doctor_print_help
            exit 0
            ;;
    esac
fi

case "${1:-}" in
    ""|menu) menu ;;
    help|-h|--help) xm_print_help ;;
    1|info) show_info ;;
    22|sub|subscription) shift; show_sub "$@" ;;
    2|start) start_xray ;;
    3|stop) stop_xray ;;
    4|restart|res) restart_xray ;;
    reload|reload-xray) restart_xray_only ;;
    5|status) status_xray ;;
    6|log) shift; show_log "$@" ;;
    13|loglevel) set_loglevel "${2:-}" ;;
    7|uuid) reset_uuid "${2:-}" ;;
    token) shift; update_tunnel_token "$@" ;;
    8|tunnel) shift; manage_native_tunnel "$@" ;;
    14|cert) shift; manage_cert "$@" ;;
    15|warp) shift; manage_warp "$@" ;;
    9|update-core) upgrade_core ;;
    update-cloudflared|upgrade-cloudflared) upgrade_cloudflared ;;
    update-geo) upgrade_geo ;;
    16|update-script|self-update|upgrade-script) shift; update_xm_script 0 "$@" ;;
    17|reinstall|rebuild) shift; reinstall_keep_params 0 "$@" ;;
    23|migrate|export) shift; export_migrate_command "$@" ;;
    10|geo) shift; manage_geo "$@" ;;
    geo-cron) shift; set_geo_schedule_cli "$@" ;;
    11|test) test_config ;;
    12|bbr) enable_bbr ;;
    18|ssh|ssh-port) shift; manage_ssh "$@" ;;
    19|route|routes) shift; manage_routes "$@" ;;
    20|hy2|hysteria|hysteria2) shift; manage_hy2 "$@" ;;
    21|ech|tls-ech) shift; manage_ech "$@" ;;
    26|vision) shift; manage_vision "$@" ;;
    24|uninstall|del) shift; uninstall_xray "$@" ;;
    25|doctor|check|d) shift; manage_doctor "$@" ;;
    *)
        echo -e "${RED}❌ 未知命令参数: ${1}（运行 'xm --help' 查看支持的子命令）${PLAIN}" >&2
        exit 1
        ;;
esac
