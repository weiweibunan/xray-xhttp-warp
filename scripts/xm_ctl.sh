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

XM_MODULES=(core tunnel hy2 ech geo_core route masque warp system ssh vision)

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

# Menu and CLI share one 1-based index. Labels are padded by terminal cell width.
_XM_COMMANDS=(
    [1]=info sub uuid
    start stop restart status log loglevel
    vision hy2 tunnel ech
    warp route geo bbr
    cert ssh test doctor
    update-core update-script reinstall migrate
    uninstall
)
_XM_LABELS=(
    [1]="查看节点与链接      "
    "导出聚合订阅        "
    "修改节点 UUID       "
    "启动服务            "
    "停止服务            "
    "重启服务            "
    "查看运行状态        "
    "查看实时日志        "
    "设置日志级别        "
    "VLESS TLS Vision    "
    "Hysteria2           "
    "Cloudflare Tunnel   "
    "TLS ECH 加密        "
    "WARP 三引擎管理     "
    "路由与多出口分流    "
    "GeoIP / Geosite     "
    "BBR 与网络优化      "
    "SSL 证书管理        "
    "SSH 安全管理        "
    "校验配置文件        "
    "健康体检与修复      "
    "更新 Xray 内核      "
    "更新 xm 管理脚本    "
    "保留配置重装        "
    "导出迁移命令        "
    "卸载 Xray 和 WARP   "
)
_XM_GROUPS=(
    [1]="节点与订阅"
    [4]="服务管理"
    [10]="协议与传输"
    [14]="网络与分流"
    [18]="系统与维护"
    [22]="更新与迁移"
    [26]="危险操作"
)

# Keep sudo's original argv and leave the independent warp CLI untouched.
if [ "$_CALLER_NAME" != warp ] && [[ "${1:-}" =~ ^([1-9]|1[0-9]|2[0-6])$ ]]; then
    set -- "${_XM_COMMANDS[$1]}" "${@:2}"
fi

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
    elif [ "${1:-}" = "warp" ]; then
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
    elif [ "${1:-}" = "ssh" ] || [ "${1:-}" = "ssh-port" ]; then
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
    elif [ "${1:-}" = "migrate" ] || [ "${1:-}" = "export" ] || \
         [ "${1:-}" = "tunnel" ] || \
         [ "${1:-}" = "ech" ] || [ "${1:-}" = "tls-ech" ] || \
         [ "${1:-}" = "hy2" ] || [ "${1:-}" = "hysteria" ] || [ "${1:-}" = "hysteria2" ] || \
         [ "${1:-}" = "route" ] || [ "${1:-}" = "routes" ] || \
         [ "${1:-}" = "sub" ] || [ "${1:-}" = "subscription" ] || \
         [ "${1:-}" = "geo" ] || [ "${1:-}" = "geo-cron" ] || \
         [ "${1:-}" = "cert" ] || \
         [ "${1:-}" = "update-script" ] || [ "${1:-}" = "self-update" ] || [ "${1:-}" = "upgrade-script" ] || \
         [ "${1:-}" = "reinstall" ] || [ "${1:-}" = "rebuild" ] || \
         [ "${1:-}" = "uninstall" ] || [ "${1:-}" = "del" ] || \
         [ "${1:-}" = "doctor" ] || [ "${1:-}" = "check" ]; then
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
  xm <1-26> [参数...]           按主菜单序号直接执行对应功能 (如: xm 2, xm 10, xm 21)
  xm <子命令> [参数...]         按功能子命令执行非交互管理

主菜单与命令行共用编号，自动化脚本建议使用英文命令。

  ── 节点与订阅 ──
  info (1)                      查看节点分享链接与运行详情
  sub [base64|raw|--no-ech](2) 导出全节点聚合订阅串或原始链接列表
  uuid [新UUID] (3)             更换或自定义节点 UUID

  ── 服务管理 ──
  start / stop / restart (4-6)  启动 / 停止 / 重启服务 (reload 仅重载 Xray)
  status (7)                    查看 Xray 与 Cloudflare Tunnel 运行状态
  log [xray|tunnel] (8)         实时查看 Xray 或 Cloudflare Tunnel 日志
  loglevel [级别] (9)          切换 Xray 日志级别 (error|warning|info|debug)

  ── 协议与传输 ──
  vision [子命令] (10)          管理 VLESS + TCP (RAW) + TLS + Vision (status|enable [端口]|link|disable)
  hy2 [子命令] (11)             管理 Hysteria2 节点、端口跳跃自愈与真机自检 (status|test|enable|cc|hop|disable|--help)
  tunnel / 12 [子命令]           管理 Cloudflare Tunnel 隧道、H2/H3 测速、优选 CDN 与协议栈
                                (支持: status|enable|token|proto|ip-version|cdn|restart|log|update-core|disable|--help)
  ech [子命令] (13)             管理 TLS ECH 加密 SNI 设置与 HPKE 密码学自检 (xm ech --help)

  ── 网络与分流 ──
  warp [子命令] (14)            管理三引擎 WARP 分流与自愈 (mode [wg|client|masque]|heal [--ai]|watchdog [on|off|status])
                                (支持: test [--ai]|endpoint [auto]|license|register|status|--help)
  route [test|preset|...] (15)  分流路由管理、规则命中模拟器与场景预设 (xm route --help)
  geo / geo-cron (16)           管理与定时自动更新 geosite/geoip 规则库
  bbr (17)                      开启 TCP BBR + fq 与 UDP/TCP 缓冲区调优

  ── 系统与维护 ──
  cert [status|issue|renew](18) 管理 SSL 与短期 IP 证书 (acme.sh + 6h 自动续期)
  ssh [子命令|端口] (19)        SSH 安全加固与密钥管理中心 (status|port|key|password|fix-perms|--help)
  test (20)                     校验 Xray 配置文件语法
  doctor [--fix] [--deep] [--json] (21) 全栈健康体检、深度出口探测与一键自愈 (别名: xm check)

  ── 更新与迁移 ──
  update-core (22)               升级 Xray 官方最新内核 (隧道启用时同步检查 cloudflared)
  update-script (23)            在线热更新 xm 管理脚本与子模块
  reinstall [--yes] (24)        保持当前参数一键重装并同步最新配置结构
  migrate [--help] (25)         导出跨机迁移 / 明文带参重装一键命令

  ── 危险操作 ──
  uninstall [--yes] (26)        默认卸载 Xray 和 WARP，使用 --keep-warp 保留 WARP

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

    # 3. WARP 三引擎状态
    if warp_is_masque; then
        warp_b=" | WARP:${GREEN}MASQUE $(warp_masque_proto)${PLAIN}"
    elif [[ "$_cfg_txt" == *'"protocol"'*'"wireguard"'* ]] && [[ "$_cfg_txt" != *'"socks-warp"'* ]]; then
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

    echo -e " ${xray_b}${tun_b}${warp_b}${cert_b}${bbr_b}${hy2_warn_b}"
    if [ "$anom" -gt 0 ]; then
        echo -e " ${YELLOW}⚠ 检测到 ${anom} 项异常，选择 21 查看详情，或执行 xm doctor。${PLAIN}"
    fi
}

_xm_menu_rows() {
    local i cmd heading number_color label_color status color geo vision
    local cols="${_xm_cols:-80}" compact=0
    if [[ "$cols" =~ ^[1-9][0-9]?$ ]] && (( cols < 60 )); then compact=1; fi
    local dim="\033[90m" title="\033[1;36m"
    local -a ech
    load_ech_meta
    for i in "${!_XM_COMMANDS[@]}"; do
        cmd=${_XM_COMMANDS[i]}
        heading=${_XM_GROUPS[i]:-}
        if [ -n "$heading" ]; then
            color=$title
            [ "$cmd" != uninstall ] || color=$RED
            if [ "$compact" = 1 ]; then
                printf '%b ── %s ──%b\n' "$color" "$heading" "$PLAIN"
            else
                printf '%b ── %s ───────────────────────────────────────────%b\n' "$color" "$heading" "$PLAIN"
            fi
        fi
        status=""
        color=$GREEN
        number_color=$GREEN
        label_color=$PLAIN
        case "$cmd" in
            vision)
                if [ ! -f "$_XM_MOD_DIR/vision.sh" ]; then
                    status="缺少模块，请更新 xm"; color=$YELLOW
                elif vision=$(vision_port 2>/dev/null) && [ -n "$vision" ]; then
                    status="$vision/tcp"
                else
                    status="未启用"; color=$dim
                fi ;;
            hy2)
                if [ "$2" = 1 ]; then
                    status="${_HY2_META_PORT}/udp"
                    if [ "${_HY2_CUR_HOP_LIVE:-1}" = 0 ]; then
                        status+=" · 跳跃异常"; color=$YELLOW
                    fi
                else
                    status="未启用"; color=$dim
                fi ;;
            tunnel)
                if [ "$1" = 1 ]; then
                    status="在线"
                    if [ "$compact" = 0 ]; then status+=" · $(cf_tunnel_proto_short_badge)"; fi
                elif [ "$TUNNEL_MODE" = 1 ] || [ "$CF_TUNNEL_ENABLED" = 1 ]; then
                    status="离线"; color=$RED
                else
                    status="未启用"; color=$dim
                fi ;;
            ech)
                ech=()
                if [ "$TUNNEL_MODE" != 1 ]; then
                    ech_is_direct_enabled && ech+=("直连")
                    ech_is_vision_enabled && ech+=("Vision")
                    if [ "$2" = 1 ] && ech_is_hy2_enabled; then ech+=("Hy2"); fi
                fi
                [ "$CF_ECH_ENABLED" != 1 ] || ech+=("优选")
                if [ "${#ech[@]}" -gt 0 ]; then
                    if [ "$compact" = 1 ]; then status="已启用"; else status="${ech[*]}"; fi
                else
                    status="未启用"; color=$dim
                fi ;;
            warp)
                if warp_is_masque; then
                    status="MASQUE $(warp_masque_proto)"
                elif is_using_builtin_warp_wg; then
                    status="内置 WG"
                elif command -v warp-cli >/dev/null 2>&1; then
                    status="warp-cli"
                elif [ -f "$WARP_CACHE_FILE" ]; then
                    status="WG 凭据已缓存"; color=$YELLOW
                else
                    status="未启用"; color=$dim
                fi ;;
            geo)
                geo=$(geo_cron_status_str || true)
                if [[ "$geo" =~ Timer:\ \*-\*-\*\ ([0-9]{2}:[0-9]{2}):00\) ]]; then
                    status="每日 ${BASH_REMATCH[1]}"
                elif [[ "$geo" =~ Cron:\ ([0-9]+)\ ([0-9]+)\ \*\ \*\ \*\) ]]; then
                    printf -v status '每日 %02d:%02d' "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[1]}))"
                elif [[ "$geo" == 已开启* ]]; then
                    status="定时更新"
                else
                    status="未定时"; color=$dim
                fi ;;
            uninstall) number_color=$RED; label_color=$RED ;;
        esac
        printf ' %b%2d. %b%s%b' "$number_color" "$i" "$label_color" "${_XM_LABELS[i]}" "$PLAIN"
        if [ "$compact" = 0 ]; then
            printf ' %b%-16s%b' "$dim" "($cmd)" "$PLAIN"
        fi
        if [ -n "$status" ]; then printf ' %b[%s]%b' "$color" "$status" "$PLAIN"; fi
        printf '\n'
    done
    printf ' %b 0.%b 退出菜单\n' "$YELLOW" "$PLAIN"
    echo -e "${BLUE}${_xm_rule:-============================================================}${PLAIN}"
}


menu() {
    local _xm_rule _xm_cols
    while true; do
        _xm_cols=${COLUMNS:-80}
        if [ -t 0 ] && command -v stty >/dev/null 2>&1; then
            read -r _ _xm_cols < <(stty size 2>/dev/null) || _xm_cols=${COLUMNS:-80}
        fi
        _xm_rule="============================================================"
        if [[ "$_xm_cols" =~ ^[1-5][0-9]$ ]]; then _xm_rule="${_xm_rule:0:_xm_cols}"; fi
        _XM_CERT_CACHE_END=0
        load_tunnel_meta
        local _cf_live=0 _hy2_on=0
        if [ "$TUNNEL_MODE" = "1" ] || [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            is_cloudflared_running && _cf_live=1
        fi
        hy2_get_current_cc_info && _hy2_on=1
        [ -t 1 ] && clear 2>/dev/null || true
        echo -e "${BLUE}${_xm_rule}${PLAIN}"
        echo -e "${GREEN} Xray 统一综合管理控制台${PLAIN}"
        if [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1; then
            echo -e " 当前模式: ${CYAN}仅 Cloudflare WARP 客户端${PLAIN}"
        elif [ "$TUNNEL_MODE" = "1" ]; then
            echo -e " 当前模式: ${CYAN}容器/NAT + CF 隧道${PLAIN}"
        elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
            echo -e " 当前模式: ${CYAN}原生 VPS + CF 隧道${PLAIN}"
        else
            echo -e " 当前模式: ${CYAN}标准原生 VPS 模式${PLAIN}"
        fi
        echo "${_xm_rule//=/-}"
        xm_render_dashboard_header "$_cf_live" "$_hy2_on" "${_HY2_CUR_HOP_LIVE:-1}"
        _xm_menu_rows "$_cf_live" "$_hy2_on"
        local choice=""
        read_tty -r -p "请输入选项 [0-26]: " choice || break
        choice="${choice//[[:space:]]/}"
        if [[ "$choice" =~ ^([1-9]|1[0-9]|2[0-6])$ ]]; then
            choice="${_XM_COMMANDS[choice]}"
        elif [[ "$choice" != 0 && "$choice" != doctor && "$choice" != check && -n "$choice" ]]; then
            choice=invalid
        fi
        case "$choice" in
            "") continue ;;
            info) show_info ;;
            start) start_xray ;;
            stop) stop_xray ;;
            restart) restart_xray ;;
            status) status_xray ;;
            log) show_log ;;
            uuid) reset_uuid ;;
            tunnel) manage_native_tunnel && continue ;;
            update-core) upgrade_core ;;
            geo) manage_geo && continue ;;
            test) test_config ;;
            bbr) enable_bbr ;;
            loglevel) set_loglevel ;;
            cert) manage_cert && continue ;;
            warp) manage_warp && continue ;;
            update-script) update_xm_script 1 ;;
            reinstall) reinstall_keep_params 1 ;;
            ssh) manage_ssh && continue ;;
            route) manage_routes && continue ;;
            hy2) manage_hy2 && continue ;;
            ech) manage_ech && continue ;;
            sub) show_sub ;;
            migrate) export_migrate_command ;;
            uninstall) uninstall_xray ;;
            vision) manage_vision ;;
            doctor|check)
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
        ""|menu|help|-h|--help|info|start|stop|restart|res|reload|reload-xray|status|uuid|update-core|update-cloudflared|upgrade-cloudflared|update-geo|test|bbr|loglevel)
            xm_print_help
            exit 0
            ;;
        log)
            echo "用法: xm log [xray|tunnel]"
            exit 0
            ;;
        tunnel|token)
            tunnel_print_help
            exit 0
            ;;
        ech|tls-ech)
            ech_print_help
            exit 0
            ;;
        vision) vision_help; exit 0 ;;
        doctor|check)
            doctor_print_help
            exit 0
            ;;
    esac
fi

case "${1:-}" in
    ""|menu) menu ;;
    help|-h|--help) xm_print_help ;;
    info) show_info ;;
    sub|subscription) shift; show_sub "$@" ;;
    start) start_xray ;;
    stop) stop_xray ;;
    restart|res) restart_xray ;;
    reload|reload-xray) restart_xray_only ;;
    status) status_xray ;;
    log) shift; show_log "$@" ;;
    loglevel) set_loglevel "${2:-}" ;;
    uuid) reset_uuid "${2:-}" ;;
    token) shift; update_tunnel_token "$@" ;;
    tunnel) shift; manage_native_tunnel "$@" ;;
    cert) shift; manage_cert "$@" ;;
    warp) shift; manage_warp "$@" ;;
    update-core) upgrade_core ;;
    update-cloudflared|upgrade-cloudflared) upgrade_cloudflared ;;
    update-geo) upgrade_geo ;;
    update-script|self-update|upgrade-script) shift; update_xm_script 0 "$@" ;;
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
    vision) shift; manage_vision "$@" ;;
    uninstall|del) shift; uninstall_xray "$@" ;;
    doctor|check) shift; manage_doctor "$@" ;;
    *)
        echo -e "${RED}❌ 未知命令参数: ${1}（运行 'xm --help' 查看支持的子命令）${PLAIN}" >&2
        exit 1
        ;;
esac
