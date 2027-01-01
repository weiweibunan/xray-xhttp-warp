#!/bin/bash
# xm 模块: Cloudflare Tunnel (cloudflared) 安装升级、Token 校验、H2/H3 自动测速优选、优选 CDN 与隧道全生命周期管理

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${CF_BIN:=/usr/local/bin/cloudflared}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${TUNNEL_CONF:=/etc/xray/tunnel.conf}"
: "${TUNNEL_ENV:=/etc/xray/tunnel.env}"
: "${CDN_HOST:=www.shopify.com}"

CF_MAINT_LOCK="${CF_MAINT_LOCK:-/etc/xray/.cf_maint.lock}"
_CF_PROBE_PIDS=()
_CF_PROBE_LOGS=()
_CF_HANDOFF_PID=""
_CF_HANDOFF_MPORT=""
_CF_HANDOFF_LOG=""
_CF_BENCH_ABORTED=0

_cf_acquire_maint_lock() {
    mkdir -p "$(dirname "$CF_MAINT_LOCK")" 2>/dev/null || true
    printf '%s\n' "$$" > "$CF_MAINT_LOCK" 2>/dev/null || true
}

_cf_release_maint_lock() {
    if [ -f "$CF_MAINT_LOCK" ]; then
        local lpid=""
        lpid=$(head -n1 "$CF_MAINT_LOCK" 2>/dev/null | tr -d ' \t\r\n' || true)
        if [ -z "$lpid" ] || [ "$lpid" = "$$" ] || ! kill -0 "$lpid" 2>/dev/null; then
            rm -f "$CF_MAINT_LOCK" 2>/dev/null || true
        fi
    fi
}

is_xm_managed_cloudflared_unit() {
    [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null
}

is_cloudflared_running() {
    if is_systemd; then
        systemctl is-active --quiet cloudflared 2>/dev/null
    elif declare -F is_proc_alive >/dev/null 2>&1; then
        is_proc_alive cloudflared
    elif ps -eo stat=,comm= >/dev/null 2>&1; then
        ps -eo stat=,comm= 2>/dev/null | awk '$1 !~ /^Z/ && $2 == "cloudflared" {f=1} END{exit !f}'
    else
        pgrep -x cloudflared >/dev/null 2>&1
    fi
}

cf_effective_cli_protocol() {
    local proto="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local mode="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    case "$mode" in
        manual)
            case "$proto" in
                http2|quic) echo "$proto" ;;
                *) echo "auto" ;;
            esac
            ;;
        *)
            case "$proto" in
                http2) echo "http2" ;;
                quic|auto|*) echo "auto" ;;
            esac
            ;;
    esac
}

cf_effective_edge_ip_version() {
    local ipv="${1:-${CF_TUNNEL_IP_VERSION:-auto}}"
    case "$ipv" in
        4|6)
            echo "$ipv"
            return 0
            ;;
    esac
    local v4=1 v6=1 stack_out=""
    if declare -F xm_detect_host_ip_stack >/dev/null 2>&1; then
        stack_out=$(xm_detect_host_ip_stack auto 2>/dev/null || true)
    else
        local _v4=0 _v6=0
        curl -fsS4 --connect-timeout 3 --max-time 5 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 && _v4=1
        if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]; then
            curl -fsS6 --connect-timeout 3 --max-time 5 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1 && _v6=1
        fi
        [ "$_v4" -eq 0 ] && [ "$_v6" -eq 0 ] && _v4=1
        stack_out="${_v4} ${_v6}"
    fi
    read -r v4 v6 <<< "$stack_out"
    if [ "${v4:-0}" = "1" ] && [ "${v6:-0}" = "0" ]; then
        echo "4"
    elif [ "${v4:-0}" = "0" ] && [ "${v6:-0}" = "1" ]; then
        echo "6"
    else
        echo "auto"
    fi
}

cf_edge_ip_version_label() {
    local cfg="${1:-${CF_TUNNEL_IP_VERSION:-auto}}"
    local eff="${2:-}"
    case "$cfg" in
        4) echo "IPv4 (手动锁定 --edge-ip-version 4)" ;;
        6) echo "IPv6 (手动锁定 --edge-ip-version 6)" ;;
        *)
            [ -z "$eff" ] && eff=$(cf_effective_edge_ip_version "auto")
            echo "自动适配 (生效: ${eff})"
            ;;
    esac
}

write_cloudflared_unit_local() {
    local raw_proto="${1:-}"
    local edge_ipv="${2:-}"
    local mport="${3:-${CF_METRICS_PORT:-43121}}"
    local eff_proto=""

    if [ -z "$raw_proto" ] || [ "$raw_proto" = "${CF_TUNNEL_PROTOCOL:-}" ]; then
        eff_proto=$(cf_effective_cli_protocol "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}")
    else
        case "$raw_proto" in
            http2|quic|auto) eff_proto="$raw_proto" ;;
            *) eff_proto="auto" ;;
        esac
    fi
    if [ -z "$edge_ipv" ]; then
        edge_ipv=$(cf_effective_edge_ip_version "${CF_TUNNEL_IP_VERSION:-auto}")
    fi
    case "$edge_ipv" in 4|6|auto) ;; *) edge_ipv="auto" ;; esac
    [[ "$mport" =~ ^[0-9]+$ ]] && [ "$mport" -ge 1 ] && [ "$mport" -le 65535 ] || mport="43121"

    mkdir -p /etc/systemd/system
    local tmp_unit
    tmp_unit=$(mktemp /etc/systemd/system/.cloudflared.service.XXXXXX)
    cat > "$tmp_unit" << SERVICE
[Unit]
Description=Cloudflare Tunnel Agent
After=network-online.target xray.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=notify
User=root
EnvironmentFile=/etc/xray/tunnel.env
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate --grace-period 8s --retries 5 --metrics 127.0.0.1:${mport} --edge-ip-version ${edge_ipv} --protocol ${eff_proto} run
Restart=always
RestartSec=5s
TimeoutStartSec=0
TimeoutStopSec=12s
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

detect_cf_arch_local() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv8l|armv7l|armv7|armv6l) echo "arm" ;;
        i386|i686) echo "386" ;;
        *) return 1 ;;
    esac
}

_cf_extract_sha256_from_expanded_assets() {
    local tag="$1" asset_name="$2" html=""
    [ -n "$tag" ] && [ -n "$asset_name" ] || return 1
    html=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://github.com/cloudflare/cloudflared/releases/expanded_assets/${tag}" 2>/dev/null || true)
    [ -n "$html" ] || return 1
    printf '%s\n' "$html" | LC_ALL=C awk -v asset="$asset_name" '
        index($0, "/" asset "\"") || index($0, "/" asset "<") || $0 ~ ("/" asset "([\"<[:space:]]|$)") { hit=1 }
        hit && match(tolower($0), /sha256:[0-9a-f]{64}/) {
            print substr(tolower($0), RSTART + 7, 64)
            exit
        }
        /<\/li>/ { hit=0 }
    '
}

_cf_fetch_latest_release_meta() {
    local asset_name="$1" api_json=""
    _CF_REL_TAG=""
    _CF_REL_SHA256=""

    api_json=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null || true)
    if [ -n "$api_json" ]; then
        if command -v jq >/dev/null 2>&1; then
            _CF_REL_TAG=$(printf '%s' "$api_json" | jq -r '.tag_name // empty' 2>/dev/null | tr -d ' \r\n' | head -n1 || true)
            _CF_REL_SHA256=$(printf '%s' "$api_json" \
                | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' 2>/dev/null \
                | sed 's/^sha256://I' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n' | head -n1 || true)
        else
            _CF_REL_TAG=$(printf '%s' "$api_json" | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 | tr -d ' \r\n' || true)
            _CF_REL_SHA256=$(printf '%s\n' "$api_json" | LC_ALL=C awk -v n="\"${asset_name}\"" '
                index($0, n) { hit=1 }
                hit && match(tolower($0), /sha256:[0-9a-f]{64}/) {
                    print substr(tolower($0), RSTART + 7, 64)
                    exit
                }
            ' || true)
        fi
    fi

    if [ -z "$_CF_REL_TAG" ]; then
        _CF_REL_TAG=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 8 --max-time 12 "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null \
            | sed -nE 's#.*/tag/([^/?#]+).*#\1#p' | tr -d ' \r\n' | head -n1 || true)
    fi

    if [ -z "$_CF_REL_SHA256" ] && [ -n "$_CF_REL_TAG" ]; then
        _CF_REL_SHA256=$(_cf_extract_sha256_from_expanded_assets "$_CF_REL_TAG" "$asset_name" | tr -d ' \r\n' | head -n1 || true)
    fi
    [[ "$_CF_REL_SHA256" =~ ^[0-9a-f]{64}$ ]] || _CF_REL_SHA256=""
}

install_cloudflared_local() {
    local pinned_tag="${1:-}" pinned_sha="${2:-}"
    local cf_arch asset_name cf_url tmp_cf bin_dir expected="" actual="" sz=0
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构 ($(uname -m))，无法自动安装 cloudflared！${PLAIN}"
        return 1
    fi
    asset_name="cloudflared-linux-${cf_arch}"
    if [ -z "$pinned_tag" ] && [ -z "$pinned_sha" ]; then
        _cf_fetch_latest_release_meta "$asset_name"
        pinned_tag="$_CF_REL_TAG"
        pinned_sha="$_CF_REL_SHA256"
    elif [ -n "$pinned_tag" ] && [ -z "$pinned_sha" ]; then
        pinned_sha=$(_cf_extract_sha256_from_expanded_assets "$pinned_tag" "$asset_name" | tr -d ' \r\n' | head -n1 || true)
    fi
    expected=$(printf '%s' "$pinned_sha" | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n')
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || expected=""

    if [ -n "$pinned_tag" ]; then
        cf_url="https://github.com/cloudflare/cloudflared/releases/download/${pinned_tag}/${asset_name}"
    else
        cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/${asset_name}"
    fi

    echo -e "${CYAN}>>> 正在下载并校验官方 cloudflared (${cf_arch}${pinned_tag:+, ${pinned_tag}})...${PLAIN}"
    bin_dir=$(dirname "${CF_BIN:-/usr/local/bin/cloudflared}")
    mkdir -p "$bin_dir"
    tmp_cf=$(umask 077; mktemp "${CF_BIN:-/usr/local/bin/cloudflared}.tmp.XXXXXX")
    if ! curl -fsSL --connect-timeout 15 --retry 3 "$cf_url" -o "$tmp_cf"; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ 下载 cloudflared 失败！${PLAIN}"
        return 1
    fi

    actual=$(compute_sha256 "$tmp_cf")
    if [ -z "$actual" ]; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ 系统缺少 SHA256 哈希校验工具 (sha256sum/shasum/openssl)，拒绝安装未校验二进制！${PLAIN}"
        return 1
    fi

    if [ -n "$expected" ]; then
        if [ "$expected" != "$actual" ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared SHA256 校验失败 (期望: ${expected}, 实际: ${actual})！${PLAIN}"
            return 1
        fi
    else
        sz=$(wc -c < "$tmp_cf" 2>/dev/null || echo 0)
        if [ "$sz" -lt 10000000 ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared 文件大小异常 (${sz} bytes) 且未能获取官方 SHA256 摘要！${PLAIN}"
            return 1
        fi
        echo -e "${YELLOW}⚠️ 未能从 GitHub 获取官方 SHA256 摘要（可能受网络/限流影响），已核验本地 SHA256 (${actual:0:16}...) 与文件体积 (${sz} bytes)。${PLAIN}"
    fi

    chmod 755 "$tmp_cf"
    if ! "$tmp_cf" --version >/dev/null 2>&1; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ cloudflared 二进制可执行性校验失败！${PLAIN}"
        return 1
    fi
    mv -f "$tmp_cf" "$CF_BIN"
}

upgrade_cloudflared() {
    echo -e "${CYAN}>>> 正在检查官方最新 cloudflared 版本...${PLAIN}"
    local cf_arch asset_name cur_ver="" was_running=0
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构: $(uname -m)${PLAIN}"
        return 1
    fi
    asset_name="cloudflared-linux-${cf_arch}"
    if [ -x "$CF_BIN" ]; then
        cur_ver=$("$CF_BIN" --version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n1 || true)
    fi

    _cf_fetch_latest_release_meta "$asset_name"
    if [ -n "$cur_ver" ] && [ -n "$_CF_REL_TAG" ] && [ "${cur_ver#v}" = "${_CF_REL_TAG#v}" ]; then
        echo -e "${GREEN}✅ 当前已是最新版 cloudflared (${cur_ver})，无需重复升级！${PLAIN}"
        return 0
    fi

    load_tunnel_meta
    if is_tunnel_active && is_cloudflared_running; then
        if is_systemd || [ ! -f /etc/xray/.stopped ]; then
            was_running=1
        fi
    fi

    if ! install_cloudflared_local "$_CF_REL_TAG" "$_CF_REL_SHA256"; then
        return 1
    fi

    if [ "$was_running" -eq 1 ]; then
        if ! apply_cf_tunnel_service_restart; then
            echo -e "${RED}❌ cloudflared 内核已更新，但服务重启未通过就绪校验！${PLAIN}"
            return 1
        fi
    fi
    echo -e "${GREEN}✅ cloudflared 升级完成！当前版本：$("$CF_BIN" --version 2>/dev/null | head -n1)${PLAIN}"
}

_cf_list_proc_tcp_listen_ports() {
    local f
    for f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$f" ] || continue
        LC_ALL=C awk '
            function hex2dec(h,   i, v, c) {
                h = tolower(h); v = 0
                for (i = 1; i <= length(h); i++) {
                    c = index("0123456789abcdef", substr(h, i, 1))
                    if (c == 0) return -1
                    v = v * 16 + (c - 1)
                }
                return v
            }
            NR > 1 && $4 == "0A" {
                split($2, a, ":")
                p = hex2dec(a[2])
                if (p > 0) printf "0.0.0.0:%d \n", p
            }
        ' "$f" 2>/dev/null || true
    done
}

is_tcp_port_occupied_by_other() {
    local port="$1" own_port="${2:-}" line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    else
        [ -n "$own_port" ] && [ "$port" = "$own_port" ] && return 1
        line=$(_cf_list_proc_tcp_listen_ports | grep -E ":${port}[[:space:]]" || true)
    fi
    [ -z "$line" ] && return 1
    if [ -n "$own_port" ] && [ "$port" = "$own_port" ]; then
        line=$(printf '%s\n' "$line" | grep -vE '"xray"|[0-9]+/xray' || true)
        [ -z "$line" ] && return 1
    fi
    printf '%s\n' "$line"
    return 0
}

check_cf_local_port_conflict() {
    local cand_port="$1" own_port="${2:-}"
    if [ -n "${CF_METRICS_PORT:-}" ] && [ "$cand_port" = "$CF_METRICS_PORT" ]; then
        printf '与 cloudflared 本地监控端口 (%s) 冲突\n' "$CF_METRICS_PORT"
        return 0
    fi
    if [ "$cand_port" = "43121" ]; then
        printf '端口 43121 保留用于 cloudflared 本地就绪/指标探针\n'
        return 0
    fi
    if [ -f "$CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            local hit_tag="" socks_p=""
            hit_tag=$(jq -r --argjson p "$cand_port" '(.inbounds // [])[] | select(.tag != "xhttp-tunnel-in" and (.port // 0) == $p) | "\(.tag)(\(.port))"' "$CONFIG" 2>/dev/null | head -n1 || true)
            if [ -n "$hit_tag" ]; then
                printf '与现有 Xray 入站 %s 端口冲突\n' "$hit_tag"
                return 0
            fi
            socks_p=$(jq -r '(.outbounds // [])[] | select(.tag == "socks-warp") | (.settings.port // .settings.servers[0].port // empty)' "$CONFIG" 2>/dev/null | head -n1 || true)
            if [ -n "$socks_p" ] && [ "$cand_port" = "$socks_p" ]; then
                printf '与本地 WARP SOCKS5 代理端口 (%s) 冲突\n' "$socks_p"
                return 0
            fi
        else
            local awk_hit=""
            awk_hit=$(LC_ALL=C awk -v cand="$cand_port" '
                /"tag"[[:space:]]*:[[:space:]]*"[^"]+"/ {
                    s = $0; sub(/^.*"tag"[[:space:]]*:[[:space:]]*"/, "", s); sub(/".*$/, "", s)
                    cur_tag = s
                }
                /"port"[[:space:]]*:[[:space:]]*[0-9]+/ {
                    p = $0; sub(/^.*"port"[[:space:]]*:[[:space:]]*/, "", p); sub(/[^0-9].*$/, "", p)
                    if ((p + 0) == (cand + 0) && cur_tag != "" && cur_tag != "xhttp-tunnel-in") {
                        if (cur_tag == "socks-warp") {
                            printf "与本地 WARP SOCKS5 代理端口 (%s) 冲突\n", p
                        } else {
                            printf "与现有 Xray 节点 %s(%s) 端口冲突\n", cur_tag, p
                        }
                        exit
                    }
                }
            ' "$CONFIG" 2>/dev/null || true)
            if [ -n "$awk_hit" ]; then
                printf '%s\n' "$awk_hit"
                return 0
            fi
        fi
    fi
    local occ=""
    if occ=$(is_tcp_port_occupied_by_other "$cand_port" "$own_port"); then
        printf '%s\n' "$occ"
        return 0
    fi
    return 1
}

validate_cf_tunnel_domain() {
    local raw="${1:-}" dom="" lbl=""
    dom=$(printf '%s' "$raw" | sed -E 's#^https?://##I; s#/.*$##; s/:[0-9]+$//' | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
    dom="${dom%.}"
    [ -n "$dom" ] || return 1
    [ "${#dom}" -le 253 ] || return 1
    [[ "$dom" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]] || return 1
    local IFS='.'
    for lbl in $dom; do
        [ "${#lbl}" -ge 1 ] && [ "${#lbl}" -le 63 ] || return 1
    done
    printf '%s' "$dom"
    return 0
}

normalize_cf_xhttp_path() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    raw=$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
    [ -n "$raw" ] || return 1
    [[ "$raw" != *[[:space:]\"\'\\]* ]] || return 1
    [[ "$raw" == /* ]] || raw="/${raw}"
    printf '%s' "$raw"
}

_cf_base64_decode_clean() {
    local b64="$1" pad_mod
    b64=$(printf '%s' "$b64" | tr -d ' \t\r\n' | tr '_-' '/+')
    [ -n "$b64" ] || return 1
    pad_mod=$(( ${#b64} % 4 ))
    if [ "$pad_mod" -eq 2 ]; then
        b64="${b64}=="
    elif [ "$pad_mod" -eq 3 ]; then
        b64="${b64}="
    elif [ "$pad_mod" -eq 1 ]; then
        return 1
    fi
    { printf '%s' "$b64" | base64 -d 2>/dev/null || { command -v openssl >/dev/null 2>&1 && printf '%s' "$b64" | openssl base64 -d -A 2>/dev/null; }; }
}

normalize_and_validate_cf_tunnel_token_xm() {
    local raw="${1:-}" tok="" pad_mod decoded="" sec_b64="" sec_len=0
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    if [[ "$raw" =~ (eyJ[A-Za-z0-9+/=_-]{20,}) ]]; then
        tok="${BASH_REMATCH[1]}"
    else
        tok=$(printf '%s' "$raw" | sed -E 's/^[[:space:]"'\'']+//; s/[[:space:]"'\'']+$//')
    fi
    [ -n "$tok" ] || return 1
    [[ "$tok" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
    tok=$(printf '%s' "$tok" | tr '_-' '/+')
    tok="${tok%%=*}"
    pad_mod=$(( ${#tok} % 4 ))
    if [ "$pad_mod" -eq 2 ]; then
        tok="${tok}=="
    elif [ "$pad_mod" -eq 3 ]; then
        tok="${tok}="
    elif [ "$pad_mod" -eq 1 ]; then
        return 1
    fi

    decoded=$(_cf_base64_decode_clean "$tok" | tr -d '\0' || true)
    [ -n "$decoded" ] || return 1

    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$decoded" | jq -e '
            type == "object"
            and (.a | type == "string" and (gsub("^[[:space:]]+|[[:space:]]+$"; "") | length > 0))
            and (.t | type == "string" and test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
            and (.s | type == "string" and length >= 20 and test("^[A-Za-z0-9+/=_-]+$"))
        ' >/dev/null 2>&1 || return 1
        sec_b64=$(printf '%s' "$decoded" | jq -r '.s' 2>/dev/null || true)
    else
        [[ "$decoded" =~ ^[[:space:]]*\{.*\}[[:space:]]*$ ]] || return 1
        printf '%s' "$decoded" | grep -Eq '"a"[[:space:]]*:[[:space:]]*"[^"[:space:]][^"]*"' || return 1
        printf '%s' "$decoded" | grep -Eq '"t"[[:space:]]*:[[:space:]]*"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"' || return 1
        sec_b64=$(printf '%s' "$decoded" | grep -oE '"s"[[:space:]]*:[[:space:]]*"[A-Za-z0-9+/=_-]{20,}"' | head -n1 | cut -d'"' -f4 || true)
        [ -n "$sec_b64" ] || return 1
    fi

    sec_len=$(_cf_base64_decode_clean "$sec_b64" 2>/dev/null | wc -c 2>/dev/null | tr -d ' \t\r\n' || echo 0)
    [[ "$sec_len" =~ ^[0-9]+$ ]] && [ "$sec_len" -ge 16 ] || return 1

    printf '%s' "$tok"
    return 0
}

decode_cf_tunnel_id() {
    local raw="${1:-${TUNNEL_TOKEN:-}}" norm="" decoded="" tid=""
    norm=$(normalize_and_validate_cf_tunnel_token_xm "$raw" 2>/dev/null) || return 1
    decoded=$(_cf_base64_decode_clean "$norm" | tr -d '\0' || true)
    [ -n "$decoded" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        tid=$(printf '%s' "$decoded" | jq -r '.t // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    else
        tid=$(printf '%s' "$decoded" | grep -oE '"t"[[:space:]]*:[[:space:]]*"[0-9a-fA-F-]{36}"' | head -n1 | grep -oE '[0-9a-fA-F-]{36}' | tr '[:upper:]' '[:lower:]')
    fi
    [[ "$tid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
    printf '%s' "$tid"
}

_cf_is_valid_ipv4_literal() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    for o in $ip; do
        [ "$o" -ge 0 ] && [ "$o" -le 255 ] || return 1
    done
    return 0
}

_cf_is_valid_ipv6_literal() {
    local addr="$1"
    [[ "$addr" == *:* ]] || return 1
    [[ "$addr" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$addr" != *:::* ]] || return 1
    [ "${#addr}" -ge 2 ] || return 1
    return 0
}

normalize_cf_cdn_endpoint_item() {
    local raw="${1:-}" host="" port="" norm_dom=""
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n"'\''')
    raw=$(printf '%s' "$raw" | sed -E 's#^https?://##I; s#/.*$##')
    [ -n "$raw" ] || return 1

    if [[ "$raw" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]+))?$ ]]; then
        host=$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')
        port="${BASH_REMATCH[3]:-}"
        _cf_is_valid_ipv6_literal "$host" || return 1
        host="[${host}]"
    elif [[ "$raw" == *:*:* ]]; then
        host=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
        _cf_is_valid_ipv6_literal "$host" || return 1
        host="[${host}]"
    else
        if [[ "$raw" =~ ^([^:]+):([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        else
            host="$raw"
        fi
        if _cf_is_valid_ipv4_literal "$host"; then
            :
        elif norm_dom=$(validate_cf_tunnel_domain "$host"); then
            host="$norm_dom"
        else
            return 1
        fi
    fi

    if [ -n "$port" ]; then
        [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
        printf '%s:%s' "$host" "$port"
    else
        printf '%s' "$host"
    fi
    return 0
}

normalize_cf_cdn_endpoints() {
    local raw="${1:-}" tok norm out="" seen=","
    raw=$(printf '%s' "$raw" | tr ',;\r\n\t' '     ')
    for tok in $raw; do
        [ -n "$tok" ] || continue
        norm=$(normalize_cf_cdn_endpoint_item "$tok") || return 1
        if [[ "$seen" != *",${norm},"* ]]; then
            seen="${seen}${norm},"
            out="${out:+${out},}${norm}"
        fi
    done
    [ -n "$out" ] || return 1
    printf '%s' "$out"
}

_cf_ensure_udp_buffers_for_quic() {
    local warn_low="${1:-0}" rmax=0 wmax=0 min_req=7340032
    rmax=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    wmax=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
    [[ "$rmax" =~ ^[0-9]+$ ]] || rmax=0
    [[ "$wmax" =~ ^[0-9]+$ ]] || wmax=0
    if { [ "$rmax" -gt 0 ] && [ "$rmax" -lt "$min_req" ]; } || { [ "$wmax" -gt 0 ] && [ "$wmax" -lt "$min_req" ]; }; then
        if declare -F apply_net_tuning >/dev/null 2>&1; then
            apply_net_tuning >/dev/null 2>&1 || true
            rmax=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
            wmax=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
            [[ "$rmax" =~ ^[0-9]+$ ]] || rmax=0
            [[ "$wmax" =~ ^[0-9]+$ ]] || wmax=0
        fi
        if [ "$warn_low" = "1" ] && { { [ "$rmax" -gt 0 ] && [ "$rmax" -lt "$min_req" ]; } || { [ "$wmax" -gt 0 ] && [ "$wmax" -lt "$min_req" ]; }; }; then
            echo -e "${YELLOW}⚠️ 提示: 当前内核 UDP 缓冲区受宿主机限制 (rmem_max=${rmax}, wmem_max=${wmax} < 7MB)，高吞吐下 QUIC 易受限；若测速受限建议改用 http2 (TCP+BBR)。${PLAIN}"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Cloudflare Tunnel H2 (http2 / TCP+BBR) vs H3 (quic / UDP) 实测对比与协议择优
# ------------------------------------------------------------------------------
_cf_now_ms() {
    local t
    t=$(date +%s%3N 2>/dev/null || true)
    if [[ "$t" =~ ^[0-9]+$ ]]; then
        echo "$t"
    else
        echo "$(( $(date +%s) * 1000 ))"
    fi
}

_cf_snapshot_tcp_listen() {
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null || true
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null || true
    else
        _cf_list_proc_tcp_listen_ports
    fi
}

_cf_pick_metrics_port() {
    local excluded=" ${1:-} ${CF_METRICS_PORT:-43121} 43121 "
    local listen_snap="" p
    listen_snap=$(_cf_snapshot_tcp_listen)
    for p in $(seq 43122 43240); do
        [[ "$excluded" == *" ${p} "* ]] && continue
        if ! printf '%s\n' "$listen_snap" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            return 0
        fi
    done
    echo "43241"
}

_cf_resolve_prod_metrics_port() {
    local pref="${1:-${CF_METRICS_PORT:-43121}}"
    [[ "$pref" =~ ^[0-9]+$ ]] && [ "$pref" -ge 1024 ] && [ "$pref" -le 65535 ] || pref="43121"
    local line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${pref}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${pref}[[:space:]]" || true)
    fi
    if [ -z "$line" ] || printf '%s\n' "$line" | grep -qE '"cloudflared"|[0-9]+/cloudflared'; then
        echo "$pref"
        return 0
    fi
    local p listen_snap
    listen_snap=$(_cf_snapshot_tcp_listen)
    for p in $(seq 43121 43199); do
        if ! printf '%s\n' "$listen_snap" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            return 0
        fi
    done
    echo "$pref"
}

_cf_is_bbr_active() {
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    [[ "$cc" == bbr* ]]
}

_cf_is_tunnel_roundtrip_http_code() {
    local code="${1:-000}"
    [[ "$code" =~ ^[234][0-9][0-9]$ ]] || [ "$code" = "500" ] || [ "$code" = "502" ] || [ "$code" = "503" ]
}

_cf_kill_pid() {
    local p="${1:-}" _k
    [ -n "$p" ] || return 0
    kill "$p" 2>/dev/null || true
    for _k in $(seq 1 20); do
        kill -0 "$p" 2>/dev/null || break
        sleep 0.05
    done
    if kill -0 "$p" 2>/dev/null; then
        kill -9 "$p" 2>/dev/null || true
        sleep 0.05
    fi
    wait "$p" 2>/dev/null || true
}

_cf_cleanup_all_probes() {
    local p f
    for p in "${_CF_PROBE_PIDS[@]}" "${_CF_HANDOFF_PID:-}"; do
        [ -n "$p" ] && _cf_kill_pid "$p"
    done
    for f in "${_CF_PROBE_LOGS[@]}" "${_CF_HANDOFF_LOG:-}"; do
        [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
    done
    _CF_PROBE_PIDS=()
    _CF_PROBE_LOGS=()
    _CF_HANDOFF_PID=""
    _CF_HANDOFF_MPORT=""
    _CF_HANDOFF_LOG=""
}

_cf_list_cloudflared_pids() {
    if ps -eo pid=,stat=,comm= >/dev/null 2>&1; then
        ps -eo pid=,stat=,comm= 2>/dev/null | awk '$2 !~ /^Z/ && $3 == "cloudflared" {print $1}'
    else
        pgrep -x cloudflared 2>/dev/null || true
    fi
}

_cf_stop_existing_service_except() {
    local keep_pid="${1:-}"
    if is_systemd; then
        if is_xm_managed_cloudflared_unit || systemctl is-active --quiet cloudflared 2>/dev/null; then
            systemctl stop cloudflared >/dev/null 2>&1 || true
        fi
    else
        if [ -d /run/openrc ] && [ -x /etc/init.d/cloudflared ] && command -v rc-service >/dev/null 2>&1 && [ -z "$keep_pid" ]; then
            rc-service cloudflared stop >/dev/null 2>&1 || true
        fi
        local p
        for p in $(_cf_list_cloudflared_pids); do
            [ -n "$keep_pid" ] && [ "$p" = "$keep_pid" ] && continue
            _cf_kill_pid "$p"
        done
    fi
}

_cf_is_local_or_loopback_ip() {
    local ip="${1:-}" local_ips="${2:-}"
    [ -n "$ip" ] || return 1
    ip=$(printf '%s' "$ip" | tr '[:upper:]' '[:lower:]')
    case "$ip" in
        127.*|0.0.0.0|::1|::|0:0:0:0:0:0:0:1|fe80:*)
            return 0
            ;;
    esac
    if [ -n "$local_ips" ] && printf '%s\n' "$local_ips" | grep -qxF "$ip" 2>/dev/null; then
        return 0
    fi
    return 1
}

_cf_collect_host_ips() {
    local out=""
    if command -v ip >/dev/null 2>&1; then
        out=$(ip -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print tolower($4)}' || true)
    elif command -v hostname >/dev/null 2>&1; then
        out=$(hostname -I 2>/dev/null | tr ' ' '\n' | tr '[:upper:]' '[:lower:]' || true)
    fi
    printf '%s\n' "$out"
}

_cf_prepare_probe_resolve_args() {
    local domain="${1:-}" edge_ipv="${2:-auto}"
    _CF_RESOLVE_ARGS=()
    [ -n "$domain" ] || return 0

    local host_ips resolved_ips="" need_bypass=0 ip
    host_ips=$(_cf_collect_host_ips)

    if [ -r /etc/hosts ]; then
        local hosts_hit=""
        hosts_hit=$(LC_ALL=C awk -v d="$domain" '
            /^[[:space:]]*#/ { next }
            NF >= 2 {
                for (i = 2; i <= NF; i++) {
                    if (tolower($i) == tolower(d)) { print tolower($1); exit }
                }
            }
        ' /etc/hosts 2>/dev/null || true)
        if [ -n "$hosts_hit" ] && _cf_is_local_or_loopback_ip "$hosts_hit" "$host_ips"; then
            need_bypass=1
        fi
    fi

    if [ "$need_bypass" -eq 0 ] && command -v getent >/dev/null 2>&1; then
        resolved_ips=$(getent ahosts "$domain" 2>/dev/null | awk '{print tolower($1)}' | sort -u || true)
        for ip in $resolved_ips; do
            if _cf_is_local_or_loopback_ip "$ip" "$host_ips"; then
                need_bypass=1
                break
            fi
        done
    fi

    [ "$need_bypass" -eq 1 ] || return 0

    local edge_ip="" qtype="A" doh_endpoint="https://1.1.1.1/dns-query"
    if [ "$edge_ipv" = "6" ]; then
        qtype="AAAA"
        doh_endpoint="https://[2606:4700:4700::1111]/dns-query"
    fi

    local doh_json=""
    doh_json=$(curl -fsS --connect-timeout 2 --max-time 3 -H "Accept: application/dns-json" "${doh_endpoint}?name=${domain}&type=${qtype}" 2>/dev/null || true)
    if [ -n "$doh_json" ]; then
        if command -v jq >/dev/null 2>&1; then
            edge_ip=$(printf '%s' "$doh_json" | jq -r '.Answer[]? | select(.type == 1 or .type == 28) | .data // empty' 2>/dev/null | head -n1 | tr '[:upper:]' '[:lower:]' || true)
        else
            edge_ip=$(printf '%s' "$doh_json" | grep -oE '"data"[[:space:]]*:[[:space:]]*"[0-9a-fA-F:.]+"' | head -n1 | cut -d'"' -f4 | tr '[:upper:]' '[:lower:]' || true)
        fi
        if [ -n "$edge_ip" ] && _cf_is_local_or_loopback_ip "$edge_ip" "$host_ips"; then
            edge_ip=""
        fi
    fi

    if [ -z "$edge_ip" ] && command -v getent >/dev/null 2>&1; then
        local fallback_host="${CDN_HOST:-www.cloudflare.com}"
        if [ "$edge_ipv" = "6" ]; then
            edge_ip=$(getent ahostsv6 "$fallback_host" 2>/dev/null | awk '{print tolower($1); exit}' || true)
        else
            edge_ip=$(getent ahostsv4 "$fallback_host" 2>/dev/null | awk '{print tolower($1); exit}' || true)
        fi
    fi
    if [ -z "$edge_ip" ]; then
        [ "$edge_ipv" = "6" ] && edge_ip="2606:4700::6810:84e5" || edge_ip="104.16.132.229"
    fi

    if [[ "$edge_ip" == *:* ]]; then
        _CF_RESOLVE_ARGS=(--resolve "${domain}:443:[${edge_ip}]")
    else
        _CF_RESOLVE_ARGS=(--resolve "${domain}:443:${edge_ip}")
    fi
}

_cf_prewarm_dns() {
    local domain="${1:-}" h
    for h in "region1.v2.argotunnel.com" "region2.v2.argotunnel.com" "$domain"; do
        [ -n "$h" ] || continue
        if command -v getent >/dev/null 2>&1; then
            getent ahosts "$h" >/dev/null 2>&1 || true
        else
            curl -sI --connect-timeout 1 --max-time 1 "https://${h}" >/dev/null 2>&1 || true
        fi
    done
}

_cf_start_probe_connector() {
    local proto="$1" token="$2" excluded_ports="${3:-}" edge_ipv="${4:-auto}"
    _CUR_PID=""
    _CUR_MPORT=""
    _CUR_LOG=""
    _CUR_READY=0
    _CUR_REG_MS=99999

    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || return 130
    [ -x "$CF_BIN" ] || return 1
    [ -n "$token" ] || return 1

    local t0 i
    _CUR_MPORT=$(_cf_pick_metrics_port "$excluded_ports")
    _CUR_LOG=$(umask 077; mktemp "/tmp/cf-probe-${proto}.XXXXXX.log")
    _CF_PROBE_LOGS+=("$_CUR_LOG")

    t0=$(_cf_now_ms)
    env TUNNEL_TOKEN="$token" "$CF_BIN" tunnel --no-autoupdate --grace-period 2s \
        --edge-ip-version "$edge_ipv" --protocol "$proto" \
        --metrics "127.0.0.1:${_CUR_MPORT}" run </dev/null >"$_CUR_LOG" 2>&1 &
    _CUR_PID=$!
    _CF_PROBE_PIDS+=("$_CUR_PID")

    for i in $(seq 1 110); do
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || return 130
        if ! kill -0 "$_CUR_PID" 2>/dev/null; then
            break
        fi
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${_CUR_MPORT}/ready" >/dev/null 2>&1; then
            _CUR_READY=1
            _CUR_REG_MS=$(( $(_cf_now_ms) - t0 ))
            [ "$_CUR_REG_MS" -lt 1 ] && _CUR_REG_MS=1
            break
        fi
        sleep 0.05
    done
    return 0
}

_cf_wait_ha_connections() {
    local bpid="$1" mport="$2" target_ha="${3:-4}" _hi _ha_cnt=0
    for _hi in $(seq 1 28); do
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || return 130
        kill -0 "$bpid" 2>/dev/null || return 1
        _ha_cnt=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | LC_ALL=C awk '/^cloudflared_tunnel_ha_connections[[:space:]]/ {printf "%d", $2; exit}')
        if [ "${_ha_cnt:-0}" -ge "$target_ha" ]; then
            return 0
        fi
        sleep 0.1
    done
    [ "${_ha_cnt:-0}" -ge 2 ] && return 0
    return 0
}

_cf_parse_keepalive_probe_output() {
    local raw_out="${1:-}"
    printf '%s\n' "$raw_out" | LC_ALL=C awk '
        /^CFPROBE / {
            idx++
            if (idx == 1) next
            code = $2
            gsub(/,/, ".", $3)
            gsub(/,/, ".", $4)
            pre = $3 + 0
            st = $4 + 0
            if ((code ~ /^[234][0-9][0-9]$/) || code == "500" || code == "502" || code == "503") {
                diff = st - pre
                if (diff < 0) diff = 0
                ms = int((diff * 1000) + 0.5)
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
            printf "%d %d\n", cnt + 0, avg
        }
    '
}

_cf_measure_keepalive_stream_rtt() {
    local proto="$1" domain="$2" bpid="$3" mport="$4"
    _KA_OK=0
    _KA_RTT_MS=99999
    _KA_LOST_PKTS=0

    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || return 130
    [ -n "$domain" ] || return 0
    kill -0 "$bpid" 2>/dev/null || return 0

    local _wi wcode warm_ok=0 raw_out parsed
    for _wi in 1 2 3 4 5 6; do
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || return 130
        wcode=$(LC_ALL=C curl -sS "${_CF_RESOLVE_ARGS[@]}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 "https://${domain}/__cf_warm_${proto}_${_wi}_$$" 2>/dev/null || echo "000")
        if _cf_is_tunnel_roundtrip_http_code "$wcode"; then
            warm_ok=1
            break
        fi
        [ "$wcode" = "000" ] && [ "$_wi" -ge 2 ] && break
        sleep 0.4
    done

    if [ "$warm_ok" -eq 1 ] && [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ]; then
        raw_out=$(LC_ALL=C curl -sS "${_CF_RESOLVE_ARGS[@]}" \
            -w 'CFPROBE %{http_code} %{time_pretransfer} %{time_starttransfer}\n' \
            --connect-timeout 3 --max-time 14 \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_0_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_1_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_2_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_3_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_4_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_5_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_6_$$" 2>/dev/null || true)

        parsed=$(_cf_parse_keepalive_probe_output "$raw_out")
        _KA_OK="${parsed%% *}"
        _KA_RTT_MS="${parsed#* }"
    fi

    if [ "$proto" = "quic" ] && kill -0 "$bpid" 2>/dev/null && [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ]; then
        _KA_LOST_PKTS=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | LC_ALL=C awk '/^quic_client_lost_packets/ {sum += $2} END {printf "%d", sum + 0}')
    fi
}

cf_tunnel_decide_winner() {
    local h2_rcnt="$1" h2_reg="$2" h2_ok="$3" h2_rtt="$4"
    local h3_rcnt="$5" h3_reg="$6" h3_ok="$7" h3_rtt="$8" h3_lost="${9:-0}"

    if [ "$h2_rcnt" -eq 0 ] && [ "$h3_rcnt" -eq 0 ]; then
        echo "auto"
        return 0
    fi
    if [ "$h2_rcnt" -gt "$h3_rcnt" ]; then
        echo "http2"
        return 0
    fi
    if [ "$h3_rcnt" -gt "$h2_rcnt" ]; then
        echo "quic"
        return 0
    fi

    if [ "$h2_ok" -ge 4 ] && [ "$h3_ok" -ge 4 ]; then
        local h2_score h3_score
        h2_score=$(( (h2_rtt * 75 + h2_reg * 15) / 100 + (6 - h2_ok) * 120 ))
        h3_score=$(( (h3_rtt * 75 + h3_reg * 15) / 100 + (6 - h3_ok) * 120 + h3_lost * 25 ))
        if [ $(( h3_score + 5 )) -lt "$h2_score" ]; then
            echo "quic"
        elif [ $(( h2_score + 5 )) -lt "$h3_score" ]; then
            echo "http2"
        elif _cf_is_bbr_active; then
            echo "http2"
        elif [ "$h3_score" -lt "$h2_score" ]; then
            echo "quic"
        else
            echo "http2"
        fi
    else
        local h3_eff_reg=$(( h3_reg + h3_lost * 25 ))
        if [ $(( h3_eff_reg + 25 )) -lt "$h2_reg" ]; then
            echo "quic"
        elif [ $(( h2_reg + 25 )) -lt "$h3_eff_reg" ]; then
            echo "http2"
        elif _cf_is_bbr_active; then
            echo "http2"
        elif [ "$h3_eff_reg" -lt "$h2_reg" ]; then
            echo "quic"
        else
            echo "http2"
        fi
    fi
}

cf_tunnel_benchmark_protocol() {
    local token="$1" domain="${2:-}" keep_handoff="${3:-0}"
    _CF_BENCH_WINNER="auto"
    _CF_BENCH_ALL_FAILED=0
    _CF_HANDOFF_PID=""
    _CF_HANDOFF_MPORT=""
    _CF_HANDOFF_LOG=""

    _cf_ensure_udp_buffers_for_quic 0
    local edge_ipv
    edge_ipv=$(cf_effective_edge_ip_version "${CF_TUNNEL_IP_VERSION:-auto}")

    echo -e "\n${CYAN}>>> 正在实测对比 Cloudflare Tunnel H2 (http2/TCP+BBR) 与 H3 (quic/UDP) 性能 (ABBA 双轮消偏 | 协议栈:${edge_ipv})...${PLAIN}"
    _cf_prewarm_dns "$domain"
    _cf_prepare_probe_resolve_args "$domain" "$edge_ipv"

    local h2_r1_ok=0 h2_r1_ms=0 h2_r2_ok=0 h2_r2_ms=0
    local h3_r1_ok=0 h3_r1_ms=0 h3_r2_ok=0 h3_r2_ms=0
    local h2_ok=0 h2_rtt=99999 h3_ok=0 h3_rtt=99999 h3_lost=0
    local pid_h3="" mp_h3="" log_h3="" pid_h2="" mp_h2="" log_h2=""

    # 第 1 轮 (A -> B): 纯边缘握手计时，不中断现有隧道服务
    _cf_start_probe_connector "http2" "$token" "" "$edge_ipv" || true
    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
    h2_r1_ok="$_CUR_READY"; h2_r1_ms="$_CUR_REG_MS"
    _cf_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    _cf_start_probe_connector "quic" "$token" "" "$edge_ipv" || true
    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
    h3_r1_ok="$_CUR_READY"; h3_r1_ms="$_CUR_REG_MS"
    _cf_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    # 第 2 轮 (B -> A): 反向顺序抵消热缓存偏差 + Make-Before-Break 无缝换流测 Keep-Alive 纯隧道流 RTT
    _cf_start_probe_connector "quic" "$token" "" "$edge_ipv" || true
    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
    h3_r2_ok="$_CUR_READY"; h3_r2_ms="$_CUR_REG_MS"
    pid_h3="$_CUR_PID"; mp_h3="$_CUR_MPORT"; log_h3="$_CUR_LOG"
    if [ "$h3_r2_ok" -eq 1 ] && [ -n "$domain" ]; then
        _cf_wait_ha_connections "$pid_h3" "$mp_h3" 4 || true
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
        _cf_stop_existing_service_except "$pid_h3"
        sleep 0.25
        _cf_measure_keepalive_stream_rtt "quic" "$domain" "$pid_h3" "$mp_h3" || true
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
        h3_ok="$_KA_OK"; h3_rtt="$_KA_RTT_MS"; h3_lost="$_KA_LOST_PKTS"
    fi

    _cf_start_probe_connector "http2" "$token" "$mp_h3" "$edge_ipv" || true
    [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
    h2_r2_ok="$_CUR_READY"; h2_r2_ms="$_CUR_REG_MS"
    pid_h2="$_CUR_PID"; mp_h2="$_CUR_MPORT"; log_h2="$_CUR_LOG"
    if [ "$h2_r2_ok" -eq 1 ]; then
        _cf_wait_ha_connections "$pid_h2" "$mp_h2" 4 || true
        [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
        _cf_kill_pid "$pid_h3"; pid_h3=""; [ -n "$log_h3" ] && rm -f "$log_h3"; log_h3=""
        _cf_stop_existing_service_except "$pid_h2"
        if [ -n "$domain" ]; then
            sleep 0.25
            _cf_measure_keepalive_stream_rtt "http2" "$domain" "$pid_h2" "$mp_h2" || true
            [ "${_CF_BENCH_ABORTED:-0}" -eq 0 ] || { _cf_cleanup_all_probes; return 130; }
            h2_ok="$_KA_OK"; h2_rtt="$_KA_RTT_MS"
        fi
    fi

    # Make-Before-Break 收尾：若需要无缝交接给生产服务，保留当前就绪的探测连接器直至生产服务 /ready
    if [ "$keep_handoff" = "1" ]; then
        if [ "$h2_r2_ok" -eq 1 ] && [ -n "$pid_h2" ] && kill -0 "$pid_h2" 2>/dev/null; then
            _CF_HANDOFF_PID="$pid_h2"; _CF_HANDOFF_MPORT="$mp_h2"; _CF_HANDOFF_LOG="$log_h2"
            pid_h2=""; log_h2=""
        elif [ "$h3_r2_ok" -eq 1 ] && [ -n "$pid_h3" ] && kill -0 "$pid_h3" 2>/dev/null; then
            _CF_HANDOFF_PID="$pid_h3"; _CF_HANDOFF_MPORT="$mp_h3"; _CF_HANDOFF_LOG="$log_h3"
            pid_h3=""; log_h3=""
        fi
    fi
    [ -n "$pid_h3" ] && _cf_kill_pid "$pid_h3"; [ -n "$log_h3" ] && rm -f "$log_h3"
    [ -n "$pid_h2" ] && _cf_kill_pid "$pid_h2"; [ -n "$log_h2" ] && rm -f "$log_h2"
    _CF_PROBE_PIDS=()
    _CF_PROBE_LOGS=()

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
        echo -e "  ${RED}●${PLAIN} H2 (http2 / TCP+BBR) : ${RED}连接超时或认证失败 (0/2)${PLAIN}"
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

    _CF_BENCH_WINNER=$(cf_tunnel_decide_winner "$h2_rcnt" "$h2_reg" "$h2_ok" "$h2_rtt" "$h3_rcnt" "$h3_reg" "$h3_ok" "$h3_rtt" "$h3_lost")

    if [ "$h2_rcnt" -eq 0 ] && [ "$h3_rcnt" -eq 0 ]; then
        _CF_BENCH_ALL_FAILED=1
        echo -e "${YELLOW}⚠️ H2 与 H3 两项探测均未能注册边缘连接（请核查 Tunnel Token 是否有效或网络出站 7844 端口）。${PLAIN}"
    elif [ "$_CF_BENCH_WINNER" = "http2" ]; then
        if [ "$h3_rcnt" -lt "$h2_rcnt" ]; then
            echo -e "${GREEN}✅ 自动优选结果: H2 (http2) — QUIC/UDP 连接不稳定，已锁定 TCP+BBR 通道！${PLAIN}"
        else
            echo -e "${GREEN}✅ 自动优选结果: H2 (http2 / 内核 TCP+BBR 更快更稳)${PLAIN}"
        fi
    elif [ "$_CF_BENCH_WINNER" = "quic" ]; then
        if [ "$h2_rcnt" -lt "$h3_rcnt" ]; then
            echo -e "${GREEN}✅ 自动优选结果: H3 (quic) — H2 连接异常，已自动选用 QUIC 优选通道（保留运行期 auto 灾备回退）！${PLAIN}"
        else
            echo -e "${GREEN}✅ 自动优选结果: H3 (quic / UDP 综合响应明显更快，底层启用 auto 保留运行期 UDP 阻断自动回退 H2)${PLAIN}"
        fi
    fi
    return 0
}

cf_normalize_proto_choice() {
    local raw
    raw=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    case "$raw" in
        1|auto|bench|benchmark|test) echo "auto_bench" ;;
        2|http2|h2|tcp)              echo "http2" ;;
        3|quic|h3|udp)               echo "quic" ;;
        4|default|cf-auto)           echo "cf_auto" ;;
        keep|current)                echo "keep" ;;
        *)                           return 1 ;;
    esac
}

prompt_cf_tunnel_proto_choice() {
    local keep_default="${1:-0}"
    local cur_p="${CF_TUNNEL_PROTOCOL:-auto}"
    local cur_m="${CF_TUNNEL_PROTO_MODE:-auto}"
    local cur_lbl
    cur_lbl=$(cf_tunnel_proto_label "$cur_p" "$cur_m")
    echo -e "\n${CYAN}请选择 cloudflared 隧道传输协议 (当前: ${cur_lbl}):${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 自动实测对比 H2 (http2) 与 H3 (quic)，哪个更快选哪个 ${GREEN}[推荐]${PLAIN}"
    echo -e "  ${GREEN}2.${PLAIN} 手动指定 ${CYAN}http2${PLAIN} (H2 / TCP 7844，复用系统内核 TCP BBR，低 CPU 抗 UDP 限速)"
    echo -e "  ${GREEN}3.${PLAIN} 手动指定 ${CYAN}quic${PLAIN}  (H3 / UDP 7844，无 TCP 队头阻塞)"
    echo -e "  ${GREEN}4.${PLAIN} 恢复 cloudflared 原生默认 (${CYAN}auto${PLAIN})"
    local p_choice=""
    while true; do
        if [ "$keep_default" = "1" ]; then
            read_tty -r -p "请输入选项 [1-4，直接回车保持当前 (${cur_lbl})]: " p_choice || return 1
            p_choice=$(printf '%s' "$p_choice" | tr -d ' \t\r\n')
            if [ -z "$p_choice" ]; then
                _INPUT_CF_PROTO_CHOICE="keep"
                break
            fi
        else
            read_tty -r -p "请输入选项 [1-4，回车默认 1]: " p_choice || return 1
            p_choice=$(printf '%s' "$p_choice" | tr -d ' \t\r\n')
            [ -z "$p_choice" ] && p_choice="1"
        fi
        if _INPUT_CF_PROTO_CHOICE=$(cf_normalize_proto_choice "$p_choice"); then
            break
        fi
        echo -e "${RED}❌ 输入无效，请输入 1、2、3 或 4！${PLAIN}"
    done
}

prompt_tunnel_fields() {
    local ask_port="${1:-1}"
    local default_port="${2:-${CF_LOCAL_PORT:-8080}}"
    local default_path="${3:-}"
    local has_existing="${4:-0}"
    local ask_proto="${5:-1}"
    local input_token input_domain input_port input_path conflict cur_tid=""

    [ -n "$TUNNEL_TOKEN" ] && cur_tid=$(decode_cf_tunnel_id "$TUNNEL_TOKEN" 2>/dev/null || true)

    while true; do
        if [ -n "$TUNNEL_TOKEN" ]; then
            read_tty -r -p "请输入 Cloudflare Tunnel Token [回车保持现有${cur_tid:+ (TunnelID: ${cur_tid:0:8}...)}]: " input_token || return 1
            [ -z "$input_token" ] && input_token="$TUNNEL_TOKEN"
        else
            read_tty -r -p "请输入 Cloudflare Tunnel Token (隧道密钥): " input_token || return 1
        fi
        _INPUT_CF_TOKEN=$(printf '%s' "$input_token" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        local _norm_cf_tok=""
        if [ -z "$_INPUT_CF_TOKEN" ]; then
            echo -e "${RED}❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！${PLAIN}"
        elif _norm_cf_tok=$(normalize_and_validate_cf_tunnel_token_xm "$_INPUT_CF_TOKEN"); then
            _INPUT_CF_TOKEN="$_norm_cf_tok"
            local new_tid=""
            new_tid=$(decode_cf_tunnel_id "$_INPUT_CF_TOKEN" 2>/dev/null || true)
            [ -n "$new_tid" ] && echo -e "  ${GREEN}✓${PLAIN} Token 校验通过 (Tunnel UUID: ${CYAN}${new_tid}${PLAIN})"
            break
        else
            echo -e "${RED}❌ Tunnel Token 无效！（请勿填成 Cloudflare DNS API Token 或裸 UUID；请复制 Zero Trust -> Networks -> Tunnels -> Configure 中以 eyJh 开头的完整隧道 Token，也可直接粘贴整条 cloudflared service install 命令）${PLAIN}"
        fi
    done

    while true; do
        if [ -n "$CF_TUNNEL_DOMAIN" ] && validate_cf_tunnel_domain "$CF_TUNNEL_DOMAIN" >/dev/null 2>&1; then
            read_tty -r -p "请输入绑定的隧道域名 (如 node.example.com) [回车保持现有: ${CF_TUNNEL_DOMAIN}]: " input_domain || return 1
            [ -z "$input_domain" ] && input_domain="$CF_TUNNEL_DOMAIN"
        else
            read_tty -r -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com): " input_domain || return 1
        fi
        local _norm_dom=""
        if [ -z "$(printf '%s' "$input_domain" | tr -d ' \t\r\n')" ]; then
            echo -e "${RED}❌ 隧道域名不能为空！${PLAIN}"
        elif _norm_dom=$(validate_cf_tunnel_domain "$input_domain"); then
            _INPUT_CF_DOMAIN="$_norm_dom"
            break
        else
            echo -e "${RED}❌ 隧道域名格式无效 (${input_domain})！请填写合法域名（如 node.example.com，切勿填写 IPv4/IPv6 地址）。${PLAIN}"
        fi
    done

    _INPUT_CF_PORT="$default_port"
    if [ "$ask_port" = "1" ]; then
        while true; do
            read_tty -r -p "请输入本地 Xray 隧道监听端口 (127.0.0.1) [默认 ${default_port}]: " input_port || return 1
            input_port=$(printf '%s' "$input_port" | tr -d ' \t\r\n')
            [ -z "$input_port" ] && input_port="$default_port"
            if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须是 1-65535 之间的数字！${PLAIN}"
                continue
            fi
            if conflict=$(check_cf_local_port_conflict "$input_port" "$default_port"); then
                echo -e "${RED}❌ 本地端口 ${input_port} 不可用: ${conflict}${PLAIN}"
                continue
            fi
            _INPUT_CF_PORT="$input_port"
            break
        done
    fi

    _INPUT_CF_PATH="$default_path"
    if [ -n "$default_path" ]; then
        while true; do
            read_tty -r -p "请输入本地隧道 XHTTP 路径 [默认 ${default_path}]: " input_path || return 1
            input_path=$(printf '%s' "$input_path" | tr -d ' \t\r\n')
            [ -z "$input_path" ] && input_path="$default_path"
            local _norm_path=""
            if _norm_path=$(normalize_cf_xhttp_path "$input_path"); then
                _INPUT_CF_PATH="$_norm_path"
                break
            fi
            echo -e "${RED}❌ XHTTP 路径格式无效（不能包含空格、引号或反斜杠）！${PLAIN}"
        done
    fi

    echo -e "${CYAN}💡 Zero Trust 控制台 Public Hostname 请确认指向: ${GREEN}HTTP -> 127.0.0.1:${_INPUT_CF_PORT}${CYAN}（切勿开启 HTTP2 connection）${PLAIN}"

    _INPUT_CF_PROTO_CHOICE="auto_bench"
    if [ "$ask_proto" = "1" ]; then
        prompt_cf_tunnel_proto_choice "$has_existing" || return 1
    fi
}

save_tunnel_meta_and_env() {
    local token="$1" domain="$2" port="$3" mode="${4:-0}" enabled="${5:-1}" warp="${6:-${WARP_ENABLED:-1}}"
    local proto="${7:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local proto_mode="${8:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local ip_ver="${9:-${CF_TUNNEL_IP_VERSION:-auto}}"
    local mport="${10:-${CF_METRICS_PORT:-43121}}"
    local cdn_eps="${11-${CF_CDN_ENDPOINTS:-}}"

    case "$proto" in http2|quic|auto) ;; *) proto="auto" ;; esac
    case "$proto_mode" in manual|auto) ;; *) proto_mode="auto" ;; esac
    case "$ip_ver" in 4|6|auto) ;; *) ip_ver="auto" ;; esac
    [[ "$mport" =~ ^[0-9]+$ ]] && [ "$mport" -ge 1024 ] && [ "$mport" -le 65535 ] || mport="43121"

    CF_TUNNEL_DOMAIN="$domain"
    CF_LOCAL_PORT="$port"
    TUNNEL_MODE="$mode"
    CF_TUNNEL_ENABLED="$enabled"
    WARP_ENABLED="$warp"
    CF_TUNNEL_PROTOCOL="$proto"
    CF_TUNNEL_PROTO_MODE="$proto_mode"
    CF_TUNNEL_IP_VERSION="$ip_ver"
    CF_METRICS_PORT="$mport"
    CF_CDN_ENDPOINTS="$cdn_eps"
    [ -n "$token" ] && TUNNEL_TOKEN="$token"

    mkdir -p "$(dirname "$TUNNEL_CONF")"
    local tmp_conf
    tmp_conf=$(mktemp "${TUNNEL_CONF}.XXXXXX")
    {
        printf 'CF_TUNNEL_DOMAIN="%s"\n' "$domain"
        printf 'CF_LOCAL_PORT="%s"\n' "$port"
        printf 'TUNNEL_MODE="%s"\n' "$mode"
        printf 'CF_TUNNEL_ENABLED="%s"\n' "$enabled"
        printf 'WARP_ENABLED="%s"\n' "$warp"
        printf 'CF_TUNNEL_PROTOCOL="%s"\n' "$proto"
        printf 'CF_TUNNEL_PROTO_MODE="%s"\n' "$proto_mode"
        printf 'CF_TUNNEL_IP_VERSION="%s"\n' "$ip_ver"
        printf 'CF_METRICS_PORT="%s"\n' "$mport"
        printf 'CF_CDN_ENDPOINTS="%s"\n' "$cdn_eps"
    } > "$tmp_conf"
    chmod 644 "$tmp_conf"
    mv -f "$tmp_conf" "$TUNNEL_CONF"

    if [ -n "$token" ]; then
        mkdir -p "$(dirname "$TUNNEL_ENV")"
        (
            umask 077
            local tmp_env
            tmp_env=$(mktemp "${TUNNEL_ENV}.XXXXXX")
            printf 'TUNNEL_TOKEN=%s\n' "$token" > "$tmp_env"
            chmod 600 "$tmp_env"
            mv -f "$tmp_env" "$TUNNEL_ENV"
        )
    fi
}

_cf_create_snapshot() {
    local snap_dir
    snap_dir=$(umask 077; mktemp -d /tmp/xm-cf-snap.XXXXXX)
    [ -f "$CONFIG" ] && cp -pf "$CONFIG" "${snap_dir}/config.json"
    [ -f "$TUNNEL_CONF" ] && cp -pf "$TUNNEL_CONF" "${snap_dir}/tunnel.conf"
    [ -f "$TUNNEL_ENV" ] && cp -pf "$TUNNEL_ENV" "${snap_dir}/tunnel.env"
    if is_xm_managed_cloudflared_unit; then
        cp -pf /etc/systemd/system/cloudflared.service "${snap_dir}/cloudflared.service"
    fi
    if [ -f /etc/init.d/cloudflared ] && grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
        cp -pf /etc/init.d/cloudflared "${snap_dir}/cloudflared.initd"
    fi
    if is_cloudflared_running; then
        printf '1\n' > "${snap_dir}/was_running"
    else
        printf '0\n' > "${snap_dir}/was_running"
    fi
    printf '%s' "$snap_dir"
}

_cf_discard_snapshot() {
    local snap_dir="${1:-}"
    [ -n "$snap_dir" ] && [ -d "$snap_dir" ] && rm -rf "$snap_dir"
}

_cf_restore_snapshot() {
    local snap_dir="${1:-}" restore_cfg="${2:-0}"
    [ -n "$snap_dir" ] && [ -d "$snap_dir" ] || return 0
    _cf_cleanup_all_probes

    local cfg_changed=0 was_running="0"
    [ -f "${snap_dir}/was_running" ] && was_running=$(head -n1 "${snap_dir}/was_running" 2>/dev/null | tr -d ' \r\n')

    if [ "$restore_cfg" = "1" ] && [ -f "${snap_dir}/config.json" ]; then
        if [ ! -f "$CONFIG" ] || ! cmp -s "${snap_dir}/config.json" "$CONFIG"; then
            cp -pf "${snap_dir}/config.json" "$CONFIG"
            chmod 600 "$CONFIG"
            cfg_changed=1
        fi
    fi

    if [ -f "${snap_dir}/tunnel.conf" ]; then
        cp -pf "${snap_dir}/tunnel.conf" "$TUNNEL_CONF"
        chmod 644 "$TUNNEL_CONF"
    else
        rm -f "$TUNNEL_CONF"
    fi

    if [ -f "${snap_dir}/tunnel.env" ]; then
        ( umask 077; cp -pf "${snap_dir}/tunnel.env" "$TUNNEL_ENV"; chmod 600 "$TUNNEL_ENV" )
    else
        rm -f "$TUNNEL_ENV"
    fi

    if is_systemd; then
        if [ -f "${snap_dir}/cloudflared.service" ]; then
            cp -pf "${snap_dir}/cloudflared.service" /etc/systemd/system/cloudflared.service
            chmod 644 /etc/systemd/system/cloudflared.service
            systemctl daemon-reload >/dev/null 2>&1 || true
        elif is_xm_managed_cloudflared_unit; then
            systemctl stop cloudflared >/dev/null 2>&1 || true
            systemctl disable cloudflared >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/cloudflared.service
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
    elif [ -f "${snap_dir}/cloudflared.initd" ]; then
        cp -pf "${snap_dir}/cloudflared.initd" /etc/init.d/cloudflared
        chmod 755 /etc/init.d/cloudflared 2>/dev/null || true
    elif [ -f /etc/init.d/cloudflared ] && grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
        command -v rc-service >/dev/null 2>&1 && rc-service cloudflared stop >/dev/null 2>&1 || true
        command -v rc-update >/dev/null 2>&1 && rc-update del cloudflared default >/dev/null 2>&1 || true
        rm -f /etc/init.d/cloudflared /run/cloudflared.pid 2>/dev/null || true
    fi

    load_tunnel_meta
    [ "$cfg_changed" -eq 1 ] && restart_xray_only >/dev/null 2>&1 || true

    if [ "$was_running" = "1" ] && is_tunnel_active && [ -n "$TUNNEL_TOKEN" ]; then
        apply_cf_tunnel_service_restart >/dev/null 2>&1 || true
    elif [ "$was_running" = "0" ]; then
        stop_cf_tunnel_service_quiet
    fi

    rm -rf "$snap_dir"
    _cf_release_maint_lock
}

stop_cf_tunnel_service_quiet() {
    if is_systemd; then
        if is_xm_managed_cloudflared_unit || is_tunnel_active; then
            systemctl stop cloudflared >/dev/null 2>&1 || true
        fi
    else
        if [ -d /run/openrc ] && [ -x /etc/init.d/cloudflared ] && command -v rc-service >/dev/null 2>&1; then
            rc-service cloudflared stop >/dev/null 2>&1 || true
        fi
        stop_proc_graceful cloudflared
    fi
}

_cf_print_startup_diagnosis() {
    local log_text="$1" eff_proto="$2"
    if printf '%s\n' "$log_text" | grep -qiE 'Unauthorized|authentication|tunnel credentials|Unable toiring|not found|invalid token'; then
        echo -e "${RED}❌ 诊断结论: Tunnel Token 认证被拒绝或该隧道已在 Cloudflare Zero Trust 后台被删除！${PLAIN}"
    elif [ "$eff_proto" = "quic" ] && printf '%s\n' "$log_text" | grep -qiE 'quic|timeout|no recent network activity|datagram|udp'; then
        echo -e "${RED}❌ 诊断结论: QUIC (UDP 7844) 边缘握手超时（宿主机或上层网络可能封禁了出站 UDP 7844）！${PLAIN}"
    fi
}

apply_cf_tunnel_service_restart() {
    _cf_acquire_maint_lock
    local eff_proto edge_ipv mport ready=0 _i
    eff_proto=$(cf_effective_cli_protocol "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}")
    edge_ipv=$(cf_effective_edge_ip_version "${CF_TUNNEL_IP_VERSION:-auto}")
    mport=$(_cf_resolve_prod_metrics_port "${CF_METRICS_PORT:-43121}")
    if [ "$mport" != "${CF_METRICS_PORT:-}" ] && [ -f "$TUNNEL_CONF" ]; then
        save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "${CF_TUNNEL_ENABLED:-1}" "${WARP_ENABLED:-1}" "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}" "${CF_TUNNEL_IP_VERSION:-auto}" "$mport" "${CF_CDN_ENDPOINTS:-}"
    else
        CF_METRICS_PORT="$mport"
    fi

    if [ "$eff_proto" = "quic" ] || [ "$eff_proto" = "auto" ]; then
        local warn_q=0
        [ "$eff_proto" = "quic" ] && warn_q=1
        _cf_ensure_udp_buffers_for_quic "$warn_q"
    fi

    if is_systemd; then
        local old_pid="" cur_pid=""
        old_pid=$(systemctl show -p MainPID --value cloudflared 2>/dev/null || echo 0)
        write_cloudflared_unit_local "$eff_proto" "$edge_ipv" "$mport"
        systemctl daemon-reload
        systemctl enable cloudflared 2>/dev/null || true
        systemctl reset-failed cloudflared >/dev/null 2>&1 || true
        if ! systemctl restart --no-block cloudflared; then
            [ -n "$_CF_HANDOFF_PID" ] && _cf_kill_pid "$_CF_HANDOFF_PID"
            [ -n "$_CF_HANDOFF_LOG" ] && rm -f "$_CF_HANDOFF_LOG"
            _CF_HANDOFF_PID=""; _CF_HANDOFF_MPORT=""; _CF_HANDOFF_LOG=""
            _cf_release_maint_lock
            echo -e "${RED}❌ systemctl 启动 cloudflared 失败！${PLAIN}"
            return 1
        fi

        for _i in $(seq 1 26); do
            cur_pid=$(systemctl show -p MainPID --value cloudflared 2>/dev/null || echo 0)
            if [[ "$cur_pid" =~ ^[0-9]+$ ]] && [ "$cur_pid" -gt 0 ] && [ "$cur_pid" != "$old_pid" ]; then
                if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/ready" >/dev/null 2>&1; then
                    ready=1
                    break
                fi
            fi
            if [ "$_i" -ge 8 ] && systemctl is-failed --quiet cloudflared 2>/dev/null; then
                break
            fi
            sleep 0.25
        done

        [ -n "$_CF_HANDOFF_PID" ] && _cf_kill_pid "$_CF_HANDOFF_PID"
        [ -n "$_CF_HANDOFF_LOG" ] && rm -f "$_CF_HANDOFF_LOG"
        _CF_HANDOFF_PID=""; _CF_HANDOFF_MPORT=""; _CF_HANDOFF_LOG=""

        if [ "$ready" -ne 1 ]; then
            local jlog=""
            jlog=$(journalctl -u cloudflared -n 20 --no-pager 2>/dev/null || true)
            echo -e "${YELLOW}⚠️ cloudflared 未能在限时内就绪 (/ready 探针超时或异常退出)，最近日志：${PLAIN}"
            [ -n "$jlog" ] && printf '%s\n' "$jlog"
            _cf_print_startup_diagnosis "$jlog" "$eff_proto"
            systemctl stop cloudflared >/dev/null 2>&1 || true
            _cf_release_maint_lock
            return 1
        fi
    else
        if [ -d /run/openrc ] && [ -x /etc/init.d/cloudflared ] && command -v rc-service >/dev/null 2>&1 && [ -z "$_CF_HANDOFF_PID" ]; then
            rc-service cloudflared restart >/dev/null 2>&1 || {
                _cf_stop_existing_service_except ""
                start_cloudflared_container
            }
        else
            _cf_stop_existing_service_except "$_CF_HANDOFF_PID"
            start_cloudflared_container
        fi

        for _i in $(seq 1 26); do
            if is_cloudflared_running; then
                if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/ready" >/dev/null 2>&1; then
                    ready=1
                    break
                fi
                if [ "$_i" -ge 10 ] && [ -f /var/log/cloudflared.log ] && tail -n 30 /var/log/cloudflared.log 2>/dev/null | grep -q "Registered tunnel connection"; then
                    ready=1
                    break
                fi
            elif [ "$_i" -ge 6 ]; then
                break
            fi
            sleep 0.25
        done

        [ -n "$_CF_HANDOFF_PID" ] && _cf_kill_pid "$_CF_HANDOFF_PID"
        [ -n "$_CF_HANDOFF_LOG" ] && rm -f "$_CF_HANDOFF_LOG"
        _CF_HANDOFF_PID=""; _CF_HANDOFF_MPORT=""; _CF_HANDOFF_LOG=""

        if [ "$ready" -ne 1 ]; then
            local clog=""
            clog=$(tail -n 20 /var/log/cloudflared.log 2>/dev/null || true)
            echo -e "${YELLOW}⚠️ cloudflared 进程未能就绪，最近日志：${PLAIN}"
            [ -n "$clog" ] && printf '%s\n' "$clog" || echo "  (暂无 /var/log/cloudflared.log 日志输出)"
            _cf_print_startup_diagnosis "$clog" "$eff_proto"
            _cf_stop_existing_service_except ""
            _cf_release_maint_lock
            return 1
        fi
    fi

    _cf_release_maint_lock
    return 0
}

resolve_cf_proto_choice_with_optional_bench() {
    local choice="$1" token="$2" domain="$3" pause_active="${4:-0}" keep_handoff="${5:-1}"
    _RESOLVED_CF_PROTO="auto"
    _RESOLVED_CF_PROTO_MODE="auto"
    _CF_BENCH_ABORTED=0
    case "$choice" in
        keep)
            case "${CF_TUNNEL_PROTOCOL:-auto}" in
                http2|quic|auto) _RESOLVED_CF_PROTO="$CF_TUNNEL_PROTOCOL" ;;
                *) _RESOLVED_CF_PROTO="auto" ;;
            esac
            case "${CF_TUNNEL_PROTO_MODE:-auto}" in
                manual|auto) _RESOLVED_CF_PROTO_MODE="$CF_TUNNEL_PROTO_MODE" ;;
                *) _RESOLVED_CF_PROTO_MODE="auto" ;;
            esac
            ;;
        http2)
            _RESOLVED_CF_PROTO="http2"
            _RESOLVED_CF_PROTO_MODE="manual"
            ;;
        quic)
            _RESOLVED_CF_PROTO="quic"
            _RESOLVED_CF_PROTO_MODE="manual"
            ;;
        cf_auto)
            _RESOLVED_CF_PROTO="auto"
            _RESOLVED_CF_PROTO_MODE="manual"
            ;;
        auto_bench|*)
            _cf_acquire_maint_lock
            trap '_CF_BENCH_ABORTED=1; _cf_cleanup_all_probes; [ "'"$pause_active"'" = "1" ] && apply_cf_tunnel_service_restart >/dev/null 2>&1 || true; _cf_release_maint_lock; trap - INT TERM' INT TERM
            cf_tunnel_benchmark_protocol "$token" "$domain" "$keep_handoff" || true
            trap - INT TERM
            if [ "${_CF_BENCH_ABORTED:-0}" -eq 1 ]; then
                _cf_cleanup_all_probes
                _cf_release_maint_lock
                echo -e "\n${YELLOW}⚠️ 已中止 H2/H3 协议测速，正在恢复原有隧道状态...${PLAIN}"
                return 130
            fi
            _cf_release_maint_lock
            _RESOLVED_CF_PROTO="$_CF_BENCH_WINNER"
            _RESOLVED_CF_PROTO_MODE="auto"
            ;;
    esac
    return 0
}

_cf_sync_xhttp_tunnel_inbound() {
    local uuid="$1" port="$2" path="$3"
    _CF_XRAY_CFG_CHANGED=0
    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq --arg uuid "$uuid" --arg path "$path" --argjson port "$port" '
        .inbounds = ((.inbounds // []) |
            if any(.tag == "xhttp-tunnel-in") then
                map(if .tag == "xhttp-tunnel-in" then
                    .listen = "127.0.0.1" |
                    .port = $port |
                    .protocol = "vless" |
                    .settings.clients = [{"id": $uuid, "flow": ""}] |
                    .settings.decryption = "none" |
                    .streamSettings.network = "xhttp" |
                    .streamSettings.security = "none" |
                    .streamSettings.sockopt = ((.streamSettings.sockopt // {}) + {
                        "tcpFastOpen": true,
                        "tcpKeepAliveIdle": 60,
                        "tcpNoDelay": true,
                        "trustedXForwardedFor": ["CF-Connecting-IP"]
                    }) |
                    .streamSettings.xhttpSettings = (
                        {
                            "mode": "auto",
                            "xPaddingBytes": "100-1000",
                            "scMaxEachPostBytes": 1000000,
                            "scMaxBufferedPosts": 30,
                            "scStreamUpServerSecs": "20-80"
                        }
                        + (.streamSettings.xhttpSettings // {})
                        + {
                            "path": $path,
                            "headers": ({"Server": "nginx"} + ((.streamSettings.xhttpSettings.headers? // null) | if type == "object" then . else {} end))
                        }
                    )
                else . end)
            else
                . + [{
                    "tag": "xhttp-tunnel-in",
                    "listen": "127.0.0.1",
                    "port": $port,
                    "protocol": "vless",
                    "settings": {
                        "clients": [{"id": $uuid, "flow": ""}],
                        "decryption": "none"
                    },
                    "streamSettings": {
                        "network": "xhttp",
                        "security": "none",
                        "sockopt": {
                            "tcpFastOpen": true,
                            "tcpKeepAliveIdle": 60,
                            "tcpNoDelay": true,
                            "trustedXForwardedFor": ["CF-Connecting-IP"]
                        },
                        "xhttpSettings": {
                            "mode": "auto",
                            "path": $path,
                            "xPaddingBytes": "100-1000",
                            "scMaxEachPostBytes": 1000000,
                            "scMaxBufferedPosts": 30,
                            "scStreamUpServerSecs": "20-80",
                            "headers": {
                                "Server": "nginx"
                            }
                        }
                    },
                    "sniffing": {
                        "enabled": true,
                        "destOverride": ["http", "tls", "quic"],
                        "metadataOnly": false
                    }
                }]
            end)
    ' "$CONFIG" > "$tmp_cfg"; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 生成 Xray 隧道入站配置失败！${PLAIN}"
        return 1
    fi

    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 新配置语法测试失败，已取消更改！${PLAIN}"
        return 1
    fi

    if ! cmp -s "$tmp_cfg" "$CONFIG"; then
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG" || { rm -rf "$tmp_dir"; return 1; }
        _CF_XRAY_CFG_CHANGED=1
    fi
    rm -rf "$tmp_dir"
    return 0
}

manage_cf_tunnel_proto() {
    local arg="${1:-}"
    load_tunnel_meta
    if ! is_tunnel_active || [ -z "$TUNNEL_TOKEN" ]; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel 或未配置 Token，请先开启隧道 (xm tunnel enable)！${PLAIN}"
        return 1
    fi
    [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

    local choice=""
    if [ -n "$arg" ]; then
        if ! choice=$(cf_normalize_proto_choice "$arg") || [ "$choice" = "keep" ]; then
            echo -e "${RED}❌ 无效的协议参数: ${arg}${PLAIN}"
            echo "用法: xm tunnel proto [auto|http2|h2|quic|h3|default]"
            return 1
        fi
    else
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}     Cloudflare Tunnel H2 / H3 协议测速与切换     ${PLAIN}"
        echo -e "     当前协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
        echo -e "     实际生效: ${CYAN}--protocol $(cf_effective_cli_protocol)${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 自动实测对比 H2 (http2) 与 H3 (quic) 并择优切换 ${GREEN}[推荐]${PLAIN}"
        echo -e " ${GREEN}2.${PLAIN} 手动锁定 H2 (${CYAN}http2${PLAIN} - TCP 7844 / 复用系统内核 BBR / 低 CPU)"
        echo -e " ${GREEN}3.${PLAIN} 手动锁定 H3 (${CYAN}quic${PLAIN}  - UDP 7844 / 无 TCP 队头阻塞)"
        echo -e " ${GREEN}4.${PLAIN} 恢复 cloudflared 原生默认 (${CYAN}auto${PLAIN})"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c=""
        read_tty -r -p "请输入选项 [0-4]: " c || return 1
        c=$(printf '%s' "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) choice="auto_bench" ;;
            2) choice="http2" ;;
            3) choice="quic" ;;
            4) choice="cf_auto" ;;
            0|"") return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    local snap_dir was_live=0
    is_cloudflared_running && was_live=1
    snap_dir=$(_cf_create_snapshot)

    if ! resolve_cf_proto_choice_with_optional_bench "$choice" "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "$was_live" 1; then
        _cf_restore_snapshot "$snap_dir" 0
        return 1
    fi

    if [ "$choice" = "auto_bench" ] && [ "${_CF_BENCH_ALL_FAILED:-0}" -eq 1 ] && [ "$was_live" -eq 1 ]; then
        echo -e "${YELLOW}⚠️ 探测未获得有效边缘连接，已保留并恢复原有隧道协议配置。${PLAIN}"
        _cf_restore_snapshot "$snap_dir" 0
        return 1
    fi

    save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "1" "${WARP_ENABLED:-1}" "$_RESOLVED_CF_PROTO" "$_RESOLVED_CF_PROTO_MODE" "${CF_TUNNEL_IP_VERSION:-auto}" "${CF_METRICS_PORT:-43121}" "${CF_CDN_ENDPOINTS:-}"

    if ! apply_cf_tunnel_service_restart; then
        if [ "$choice" = "quic" ]; then
            echo -e "${YELLOW}⚠️ 手动切换 H3 (quic / UDP 7844) 未能建立边缘连接，正在自动回退至 H2 (http2 / TCP+BBR)...${PLAIN}"
            save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "1" "${WARP_ENABLED:-1}" "http2" "manual" "${CF_TUNNEL_IP_VERSION:-auto}" "${CF_METRICS_PORT:-43121}" "${CF_CDN_ENDPOINTS:-}"
            if apply_cf_tunnel_service_restart; then
                _cf_discard_snapshot "$snap_dir"
                echo -e "${GREEN}✅ 已自动回退并锁定为稳定通道: $(cf_tunnel_proto_label "$CF_TUNNEL_PROTOCOL" "$CF_TUNNEL_PROTO_MODE")${PLAIN}"
                return 0
            fi
        fi
        echo -e "${RED}❌ 切换协议后隧道未能就绪，正在自动回滚至修改前状态...${PLAIN}"
        _cf_restore_snapshot "$snap_dir" 0
        return 1
    fi

    _cf_discard_snapshot "$snap_dir"
    echo -e "${GREEN}✅ cloudflared 隧道协议已生效: $(cf_tunnel_proto_label "$CF_TUNNEL_PROTOCOL" "$CF_TUNNEL_PROTO_MODE") (CLI: --protocol $(cf_effective_cli_protocol))${PLAIN}"
}

manage_cf_tunnel_ip_version() {
    local arg="${1:-}"
    load_tunnel_meta
    if ! is_tunnel_active; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel，请先执行 xm tunnel enable！${PLAIN}"
        return 1
    fi

    local target="" auto_eff=""
    if [ -n "$arg" ]; then
        arg=$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
        case "$arg" in
            auto|1) target="auto" ;;
            4|v4|ipv4|2) target="4" ;;
            6|v6|ipv6|3) target="6" ;;
            *)
                echo -e "${RED}❌ 无效的协议栈参数: ${arg}${PLAIN}"
                echo "用法: xm tunnel ip-version [auto|4|6]"
                return 1
                ;;
        esac
    else
        auto_eff=$(cf_effective_edge_ip_version "auto")
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}     Cloudflare Tunnel 边缘连接 IP 协议栈设置     ${PLAIN}"
        echo -e "     当前设置: ${CYAN}$(cf_edge_ip_version_label "${CF_TUNNEL_IP_VERSION:-auto}" "$auto_eff")${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 自动按宿主机单双栈连通性适配 (${CYAN}auto${PLAIN}，当前探测生效: ${GREEN}${auto_eff}${PLAIN}) ${GREEN}[推荐]${PLAIN}"
        echo -e " ${GREEN}2.${PLAIN} 强制仅使用 IPv4 连接边缘 (${CYAN}--edge-ip-version 4${PLAIN}，规避残缺 IPv6 黑洞)"
        echo -e " ${GREEN}3.${PLAIN} 强制仅使用 IPv6 连接边缘 (${CYAN}--edge-ip-version 6${PLAIN}，纯 IPv6 VPS 专用)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c=""
        read_tty -r -p "请输入选项 [0-3]: " c || return 1
        c=$(printf '%s' "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) target="auto" ;;
            2) target="4" ;;
            3) target="6" ;;
            0|"") return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    local snap_dir
    snap_dir=$(_cf_create_snapshot)
    save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "${CF_TUNNEL_ENABLED:-1}" "${WARP_ENABLED:-1}" "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}" "$target" "${CF_METRICS_PORT:-43121}" "${CF_CDN_ENDPOINTS:-}"

    if [ -n "$TUNNEL_TOKEN" ] && { is_cloudflared_running || is_systemd; }; then
        if ! apply_cf_tunnel_service_restart; then
            echo -e "${RED}❌ 边缘 IP 协议栈切换为 ${target} 后无法连接 Cloudflare 边缘，已自动回滚原设置！${PLAIN}"
            _cf_restore_snapshot "$snap_dir" 0
            return 1
        fi
    fi

    _cf_discard_snapshot "$snap_dir"
    echo -e "${GREEN}✅ 边缘连接协议栈已更新为: $(cf_edge_ip_version_label "$CF_TUNNEL_IP_VERSION")${PLAIN}"
}

_cf_test_single_cdn_endpoint() {
    local ep="$1" tun_dom="$2"
    local host="" port="443" bare_host="" resolve_ip=""
    if [[ "$ep" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]+))?$ ]]; then
        bare_host="${BASH_REMATCH[1]}"
        host="[${bare_host}]"
        port="${BASH_REMATCH[3]:-443}"
        resolve_ip="$bare_host"
    elif [[ "$ep" =~ ^([^:]+):([0-9]+)$ ]]; then
        bare_host="${BASH_REMATCH[1]}"
        host="$bare_host"
        port="${BASH_REMATCH[2]}"
        _cf_is_valid_ipv4_literal "$bare_host" && resolve_ip="$bare_host"
    else
        bare_host="$ep"
        host="$ep"
        _cf_is_valid_ipv4_literal "$bare_host" && resolve_ip="$bare_host"
    fi

    if [ -z "$resolve_ip" ]; then
        if command -v getent >/dev/null 2>&1; then
            resolve_ip=$(getent ahosts "$bare_host" 2>/dev/null | awk '{print $1; exit}' || true)
        fi
        if [ -z "$resolve_ip" ] && command -v curl >/dev/null 2>&1; then
            resolve_ip=$(LC_ALL=C curl -sI --connect-timeout 3 --max-time 4 -o /dev/null -w '%{remote_ip}' "https://${bare_host}:${port}" 2>/dev/null || true)
        fi
    fi

    if [ -z "$resolve_ip" ]; then
        echo -e "  ${RED}❌ ${host}:${port}${PLAIN} -> DNS 解析失败，无法获取边缘 IP"
        return 1
    fi

    local res_arg="${tun_dom}:${port}:${resolve_ip}"
    [[ "$resolve_ip" == *:* ]] && res_arg="${tun_dom}:${port}:[${resolve_ip}]"

    local body_tmp metrics code tcp_ms tls_ms ttfb_ms
    body_tmp=$(mktemp)
    metrics=$(LC_ALL=C curl -sS --connect-timeout 4 --max-time 8 \
        --resolve "$res_arg" \
        -H "Host: ${tun_dom}" \
        -o "$body_tmp" \
        -w '%{http_code} %{time_connect} %{time_appconnect} %{time_starttransfer}' \
        "https://${tun_dom}:${port}/__cf_cdn_test_$$" 2>/dev/null || echo "000 0 0 0")

    read -r code tcp_ms tls_ms ttfb_ms <<< "$(printf '%s\n' "$metrics" | LC_ALL=C awk '{
        gsub(/,/, ".", $2); gsub(/,/, ".", $3); gsub(/,/, ".", $4);
        printf "%s %d %d %d\n", $1, int($2*1000+0.5), int($3*1000+0.5), int($4*1000+0.5)
    }')"

    local rc=1
    if [ "$code" = "000" ]; then
        echo -e "  ${RED}❌ ${host}:${port}${PLAIN} (${resolve_ip}) -> TCP/TLS 握手超时或端口不支持 HTTPS"
    elif [ "$code" = "421" ]; then
        echo -e "  ${RED}❌ ${host}:${port}${PLAIN} (${resolve_ip}) -> HTTP 421 Misdirected Request (拒绝跨域名 SNI 回源)"
    elif grep -qiE 'error code:[[:space:]]*1034|Edge IP Restricted|Error 1034' "$body_tmp" 2>/dev/null; then
        echo -e "  ${RED}❌ ${host}:${port}${PLAIN} (${resolve_ip}) -> Cloudflare Error 1034 (Edge IP Restricted 跨账号回源受限！)"
    elif [ "$code" = "530" ] || grep -qiE 'error code:[[:space:]]*1033|Argo Tunnel error' "$body_tmp" 2>/dev/null; then
        echo -e "  ${YELLOW}⚠️ ${host}:${port}${PLAIN} (${resolve_ip}) -> HTTP 530 / Tunnel 1033 (边缘 TLS 正常 ${tls_ms}ms，但隧道未连接或 Zero Trust 未绑定 ${tun_dom})"
    elif [ "$code" = "502" ] || [ "$code" = "503" ]; then
        echo -e "  ${YELLOW}⚠️ ${host}:${port}${PLAIN} (${resolve_ip}) -> HTTP ${code} (边缘+隧道已通 TTFB ${ttfb_ms}ms，请检查本地源站 127.0.0.1:${CF_LOCAL_PORT:-8080})"
        rc=0
    elif _cf_is_tunnel_roundtrip_http_code "$code"; then
        echo -e "  ${GREEN}✅ ${host}:${port}${PLAIN} (${resolve_ip}) -> 回源贯通 (HTTP ${code} | TCP:${tcp_ms}ms | TLS:${tls_ms}ms | 全链路TTFB:${CYAN}${ttfb_ms}ms${PLAIN})"
        rc=0
    else
        echo -e "  ${YELLOW}⚠️ ${host}:${port}${PLAIN} (${resolve_ip}) -> HTTP ${code} (TTFB:${ttfb_ms}ms)"
    fi
    rm -f "$body_tmp"
    return "$rc"
}

test_cf_cdn_endpoints() {
    local target_eps="${1:-${CF_CDN_ENDPOINTS:-${CDN_HOST:-www.shopify.com}:443}}"
    local norm_eps=""
    if ! norm_eps=$(normalize_cf_cdn_endpoints "$target_eps"); then
        echo -e "${RED}❌ 优选地址格式无效: ${target_eps}${PLAIN}"
        return 1
    fi
    if ! validate_cf_tunnel_domain "${CF_TUNNEL_DOMAIN:-}" >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️ 当前尚未绑定有效的隧道域名 (CF_TUNNEL_DOMAIN)，无法执行带 SNI/Host 的端到端回源实测！${PLAIN}"
        return 1
    fi
    echo -e "${CYAN}>>> 正在以 SNI/Host=${CF_TUNNEL_DOMAIN} 实测优选边缘节点连通性 (拦截 1034 / 421 / 530)...${PLAIN}"
    local IFS=',' ep any_ok=0 any_fail=0
    for ep in $norm_eps; do
        if _cf_test_single_cdn_endpoint "$ep" "$CF_TUNNEL_DOMAIN"; then
            any_ok=1
        else
            any_fail=1
        fi
    done
    [ "$any_ok" -eq 1 ] && [ "$any_fail" -eq 0 ] && return 0
    [ "$any_ok" -eq 1 ] && return 0
    return 1
}

manage_cf_tunnel_cdn() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    load_tunnel_meta

    case "$sub" in
        status|list|show)
            echo -e "当前 Cloudflare 优选地址: ${CYAN}${CF_CDN_ENDPOINTS:-默认 (${CDN_HOST}:443)}${PLAIN}"
            return 0
            ;;
        reset|default|clear|off)
            save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "${CF_TUNNEL_ENABLED:-0}" "${WARP_ENABLED:-1}" "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}" "${CF_TUNNEL_IP_VERSION:-auto}" "${CF_METRICS_PORT:-43121}" ""
            echo -e "${GREEN}✅ 已恢复默认优选域名 (${CDN_HOST}:443)！执行 xm info / xm sub 可获取最新链接。${PLAIN}"
            return 0
            ;;
        test)
            test_cf_cdn_endpoints "${*:-${CF_CDN_ENDPOINTS:-${CDN_HOST}:443}}"
            return $?
            ;;
        set)
            local raw_eps="$*" norm_eps=""
            if [ -z "$raw_eps" ] || ! norm_eps=$(normalize_cf_cdn_endpoints "$raw_eps"); then
                echo -e "${RED}❌ 无效的优选域名/IP 列表！示例: xm tunnel cdn set www.visa.com.sg,104.16.132.229:2053,[2606:4700::6810:84e5]:443${PLAIN}"
                return 1
            fi
            save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "${CF_TUNNEL_ENABLED:-0}" "${WARP_ENABLED:-1}" "${CF_TUNNEL_PROTOCOL:-auto}" "${CF_TUNNEL_PROTO_MODE:-auto}" "${CF_TUNNEL_IP_VERSION:-auto}" "${CF_METRICS_PORT:-43121}" "$norm_eps"
            echo -e "${GREEN}✅ 已保存自定义 Cloudflare 优选地址列表: ${CYAN}${norm_eps}${PLAIN}"
            validate_cf_tunnel_domain "${CF_TUNNEL_DOMAIN:-}" >/dev/null 2>&1 && test_cf_cdn_endpoints "$norm_eps" || true
            return 0
            ;;
        "")
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}     Cloudflare 优选域名 / IP 管理与防 1034 实测  ${PLAIN}"
            echo -e "     当前优选: ${CYAN}${CF_CDN_ENDPOINTS:-默认 (${CDN_HOST}:443)}${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 自定义优选域名/IP 列表 (支持多个逗号分隔、自定义 HTTPS 端口与 IPv6)"
            echo -e " ${GREEN}2.${PLAIN} 实测当前优选节点回源连通性与 TTFB (拦截 Error 1034 / 421 / 530)"
            echo -e " ${GREEN}3.${PLAIN} 选用常用公共优选域名预设 (Visa / Cloudflare / Shopify) 并实测"
            echo -e " ${GREEN}4.${PLAIN} 恢复默认优选地址 (${CDN_HOST}:443)"
            echo -e " ${YELLOW}0.${PLAIN} 返回"
            echo -e "${BLUE}==================================================${PLAIN}"
            local c=""
            read_tty -r -p "请输入选项 [0-4]: " c || return 1
            c=$(printf '%s' "$c" | tr -d ' \t\r\n')
            case "$c" in
                1)
                    echo -e "${CYAN}💡 支持格式: 域名、IPv4、IPv6，可附带 Cloudflare HTTPS 端口 (443/2053/2083/2087/2096/8443)${PLAIN}"
                    echo -e "${CYAN}   多地址示例: www.visa.com.sg, 104.16.132.229:2053, [2606:4700::6810:84e5]:443 (xm sub 将自动展开为多节点)${PLAIN}"
                    local in_eps="" norm_eps=""
                    read_tty -r -p "请输入优选地址列表 (回车取消): " in_eps || return 0
                    [ -z "$(printf '%s' "$in_eps" | tr -d ' \t\r\n')" ] && return 0
                    if ! norm_eps=$(normalize_cf_cdn_endpoints "$in_eps"); then
                        echo -e "${RED}❌ 格式无效，请检查域名/IP 与端口号！${PLAIN}"
                        return 1
                    fi
                    manage_cf_tunnel_cdn set "$norm_eps"
                    ;;
                2)
                    test_cf_cdn_endpoints "${CF_CDN_ENDPOINTS:-${CDN_HOST}:443}"
                    ;;
                3)
                    echo -e "  ${GREEN}1)${PLAIN} www.visa.com.sg:443                 (Visa 亚太公共 Anycast，兼容性高)"
                    echo -e "  ${GREEN}2)${PLAIN} www.visa.com.hk:443,www.visa.co.jp:443 (Visa 港日双优选聚合)"
                    echo -e "  ${GREEN}3)${PLAIN} cf.090227.xyz:443                   (社区动态优选域名)"
                    echo -e "  ${GREEN}4)${PLAIN} www.shopify.com:443                 (仓库默认)"
                    local pc="" preset=""
                    read_tty -r -p "请选择预设 [1-4，回车取消]: " pc || return 0
                    case "$(printf '%s' "$pc" | tr -d ' \t\r\n')" in
                        1) preset="www.visa.com.sg:443" ;;
                        2) preset="www.visa.com.hk:443,www.visa.co.jp:443" ;;
                        3) preset="cf.090227.xyz:443" ;;
                        4) preset="www.shopify.com:443" ;;
                        *) return 0 ;;
                    esac
                    manage_cf_tunnel_cdn set "$preset"
                    ;;
                4)
                    manage_cf_tunnel_cdn reset
                    ;;
                0|"")
                    return 0
                    ;;
                *)
                    echo -e "${RED}输入无效！${PLAIN}"
                    return 1
                    ;;
            esac
            ;;
        *)
            local norm_eps=""
            if norm_eps=$(normalize_cf_cdn_endpoints "$sub $*"); then
                manage_cf_tunnel_cdn set "$norm_eps"
                return $?
            fi
            echo "用法: xm tunnel cdn [set <地址1,地址2...>|test [地址]|reset|status]"
            return 1
            ;;
    esac
}

restart_cf_tunnel_only() {
    load_tunnel_meta
    if ! is_tunnel_active || [ -z "$TUNNEL_TOKEN" ]; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel 或缺少 Token！${PLAIN}"
        return 1
    fi
    [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }
    echo -e "${CYAN}>>> 正在单独重启 cloudflared 隧道服务（不中断 Xray 现有直连/Hy2 连接）...${PLAIN}"
    if apply_cf_tunnel_service_restart; then
        echo -e "${GREEN}✅ cloudflared 隧道服务已重启并通过边缘就绪校验！${PLAIN}"
        return 0
    fi
    return 1
}

show_cf_tunnel_log() {
    echo -e "${CYAN}>>> 查看 Cloudflare Tunnel 实时日志 (按 Ctrl+C 返回，不会退出管理面板)...${PLAIN}"
    if is_systemd; then
        ( trap ':' INT; journalctl -u cloudflared -f -n 50 ) || true
    else
        if [ -f /var/log/cloudflared.log ]; then
            ( trap ':' INT; tail -n 50 -f /var/log/cloudflared.log ) || true
        else
            echo -e "${YELLOW}⚠️ 未找到日志文件 /var/log/cloudflared.log${PLAIN}"
        fi
    fi
}

_cf_detect_live_metrics_port() {
    local mport="${CF_METRICS_PORT:-43121}" args_line="" p=""
    if declare -F list_live_procs >/dev/null 2>&1; then
        args_line=$(list_live_procs cloudflared | head -n1 || true)
    elif ps -eo args= >/dev/null 2>&1; then
        args_line=$(ps -eo comm=,args= 2>/dev/null | awk '$1=="cloudflared"{print; exit}' || true)
    fi
    if [ -n "$args_line" ]; then
        p=$(printf '%s\n' "$args_line" | sed -nE 's/.*--metrics[=[:space:]]+127\.0\.0\.1:([0-9]+).*/\1/p' | head -n1 || true)
        [ -n "$p" ] && mport="$p"
    fi
    echo "$mport"
}

show_cf_tunnel_status() {
    load_tunnel_meta
    local has_xt="0" cur_port="" cur_path=""
    if [ -f "$CONFIG" ]; then
        cur_port=$(get_inbound_field "xhttp-tunnel-in" "port")
        cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -n "$cur_path" ] && has_xt="1"
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "${GREEN}          容器/NAT 穿透模式 Cloudflare Tunnel 实时状态面板          ${PLAIN}"
    else
        echo -e "${GREEN}          标准 VPS Cloudflare Tunnel 附加隧道实时状态面板           ${PLAIN}"
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"

    if [ "$TUNNEL_MODE" != "1" ] && [ "$CF_TUNNEL_ENABLED" != "1" ] && [ "$has_xt" != "1" ]; then
        echo -e "  隧道启用状态  : ${YELLOW}未启用${PLAIN}"
        echo -e "  开启提示      : 运行 ${GREEN}xm tunnel enable${PLAIN}（或 ${GREEN}xm 12${PLAIN}）可随时开启第 4 个隧道优选节点。"
        echo -e "${BLUE}====================================================================${PLAIN}"
        return 0
    fi

    local cf_ver="未安装" tun_id="未配置或格式无效" run_state="" ready_state="${YELLOW}未探测${PLAIN}"
    local mport metrics_raw="" ha_cnt="" colos="" quic_rtt="" quic_lost=""
    [ -x "$CF_BIN" ] && cf_ver=$("$CF_BIN" --version 2>/dev/null | head -n1 || echo "未知")
    if [ -n "$TUNNEL_TOKEN" ]; then
        tun_id=$(decode_cf_tunnel_id "$TUNNEL_TOKEN" 2>/dev/null || echo "无法解析")
    fi

    local is_live=0 is_ready=0
    if is_cloudflared_running; then
        is_live=1
        run_state="${GREEN}运行中${PLAIN}"
        mport=$(_cf_detect_live_metrics_port)
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/ready" >/dev/null 2>&1; then
            is_ready=1
            ready_state="${GREEN}已就绪 (200 OK | 127.0.0.1:${mport}/ready)${PLAIN}"
        else
            ready_state="${YELLOW}握手中 / 未就绪 (127.0.0.1:${mport}/ready)${PLAIN}"
        fi
        metrics_raw=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 2 "http://127.0.0.1:${mport}/metrics" 2>/dev/null || true)
        if [ -n "$metrics_raw" ]; then
            ha_cnt=$(printf '%s\n' "$metrics_raw" | LC_ALL=C awk '/^cloudflared_tunnel_ha_connections[[:space:]]/ {printf "%d", $2; exit}')
            colos=$(printf '%s\n' "$metrics_raw" | LC_ALL=C awk '
                /^cloudflared_tunnel_server_locations\{/ {
                    val = $NF + 0
                    if (val > 0 && match($0, /(edge_location|location|colo)="[^"]+"/)) {
                        s = substr($0, RSTART, RLENGTH)
                        sub(/^[^"]+"/, "", s); sub(/"$/, "", s)
                        if (s != "" && !seen[s]++) out = (out == "" ? s : out ", " s)
                    }
                }
                END { print out }
            ')
            quic_rtt=$(printf '%s\n' "$metrics_raw" | LC_ALL=C awk '
                /^# HELP quic_client_smoothed_rtt / { if ( tolower($0) ~ /second|sec|\(s\)/ && tolower($0) !~ /millisecond|\(ms\)/ ) in_sec=1 }
                /^quic_client_smoothed_rtt(\{| )/ {
                    v = $NF + 0
                    if (v > 0) { sum += v; n++ }
                }
                END {
                    if (n > 0) {
                        avg = sum / n
                        if (in_sec || (avg > 0 && avg < 1)) avg = avg * 1000
                        printf "%.1f ms", avg
                    }
                }
            ')
            quic_lost=$(printf '%s\n' "$metrics_raw" | LC_ALL=C awk '/^quic_client_lost_packets(\{| )/ {sum += $NF} END {if (NR > 0) printf "%d", sum + 0}')
        fi
    else
        run_state="${RED}未运行!${PLAIN}"
        ready_state="${RED}离线${PLAIN}"
    fi

    local eff_port="${cur_port:-${CF_LOCAL_PORT:-8080}}"
    echo -e "  隧道进程状态  : ${run_state}"
    echo -e "  边缘就绪探针  : ${ready_state}"
    echo -e "  内核客户端版  : ${CYAN}${cf_ver}${PLAIN}"
    echo -e "  Tunnel UUID   : ${CYAN}${tun_id}${PLAIN}"
    echo -e "  隧道绑定域名  : ${CYAN}${CF_TUNNEL_DOMAIN:-未设置}${PLAIN}"
    echo -e "  传输回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN} (CLI: ${GREEN}--protocol $(cf_effective_cli_protocol)${PLAIN})"
    echo -e "  边缘 IP 协议栈: ${CYAN}$(cf_edge_ip_version_label)${PLAIN}"
    echo -e "  优选 CDN 地址 : ${CYAN}${CF_CDN_ENDPOINTS:-默认 (${CDN_HOST}:443)}${PLAIN}"
    echo -e "  本地 Xray 监听: ${CYAN}127.0.0.1:${eff_port}${PLAIN} (路径: ${CYAN}${cur_path:-未知}${PLAIN})"
    echo -e "  Zero Trust配置: ${GREEN}HTTP -> 127.0.0.1:${eff_port}${PLAIN} ${YELLOW}(切勿开启 HTTP2 connection)${PLAIN}"
    if [ -n "$ha_cnt" ]; then
        echo -e "  HA 边缘连接数 : ${GREEN}${ha_cnt}${PLAIN} 条活跃隧道连接${colos:+ (接入边缘机房: ${CYAN}${colos}${PLAIN})}"
    fi
    if [ -n "$quic_rtt" ]; then
        echo -e "  QUIC 实时遥测 : 平滑 RTT ${CYAN}${quic_rtt}${PLAIN}${quic_lost:+ | 累计丢包重传: ${quic_lost}}"
    fi

    if [ "$is_live" -eq 0 ] || [ "$is_ready" -eq 0 ]; then
        echo -e "\n${YELLOW}>>> cloudflared 最近运行日志 (排障参考):${PLAIN}"
        if is_systemd; then
            journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
        else
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || echo "  (未找到 /var/log/cloudflared.log)"
        fi
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"
}

configure_cf_tunnel_flow() { xm_config_locked configure_cf_tunnel_flow_locked "$@"; }

configure_cf_tunnel_flow_locked() {
    local sub_cmd="${1:-enable}"
    [ $# -gt 0 ] && shift
    load_tunnel_meta

    if [ "$sub_cmd" = "token" ] && ! is_tunnel_active && [ "$#" -eq 0 ]; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel。若要在标准 VPS 模式开启附加隧道，请运行 xm tunnel enable（或 xm 12）。${PLAIN}"
        return 1
    fi

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 未检测到 jq，请先安装 jq (apt/yum/apk install jq) 后重试！${PLAIN}"
        return 1
    fi

    local cli_tok="" cli_dom="" cli_port="" cli_path="" cli_proto="" cli_ipv="" cli_cdn="" has_cli_cdn=0 auto_yes=0
    while [ $# -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                tunnel_print_help
                return 0
                ;;
            --token|-t)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --token 缺少参数！${PLAIN}"; return 1; }
                cli_tok="$2"; shift 2 ;;
            --domain|-d)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --domain 缺少参数！${PLAIN}"; return 1; }
                cli_dom="$2"; shift 2 ;;
            --port|-p)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --port 缺少参数！${PLAIN}"; return 1; }
                cli_port="$2"; shift 2 ;;
            --path)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --path 缺少参数！${PLAIN}"; return 1; }
                cli_path="$2"; shift 2 ;;
            --proto|--protocol)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --proto 缺少参数！${PLAIN}"; return 1; }
                cli_proto="$2"; shift 2 ;;
            --ip-version|--edge-ip-version)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --ip-version 缺少参数！${PLAIN}"; return 1; }
                cli_ipv="$2"; shift 2 ;;
            --cdn|--cdn-endpoints)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --cdn 缺少参数！${PLAIN}"; return 1; }
                cli_cdn="$2"; has_cli_cdn=1; shift 2 ;;
            --yes|-y)
                auto_yes=1; shift ;;
            *)
                if [ "$sub_cmd" = "token" ] && [ -z "$cli_tok" ] && [[ "$1" != -* ]]; then
                    cli_tok="$1"; shift
                else
                    echo -e "${RED}❌ 未知参数: $1（执行 'xm tunnel --help' 查看用法）${PLAIN}"
                    return 1
                fi
                ;;
        esac
    done

    local uuid="" cur_port="" cur_path="" default_port default_path has_existing=0
    if declare -F get_inbound_field >/dev/null 2>&1; then
        uuid=$(get_inbound_field "" "uuid" 2>/dev/null || true)
    fi
    if [ -z "$uuid" ]; then
        uuid=$(jq -r '(.inbounds // [])[] | (.settings.clients // [])[]? | .id // empty' "$CONFIG" 2>/dev/null | grep -E '^[0-9a-fA-F-]{36}$' | head -n1 || true)
    fi
    if [ -z "$uuid" ]; then
        echo -e "${RED}❌ 未能从 $CONFIG 解析到现有 UUID！${PLAIN}"
        return 1
    fi
    cur_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
    default_port="${cur_port:-${CF_LOCAL_PORT:-8080}}"
    if [ "$TUNNEL_MODE" = "1" ]; then
        default_path="${cur_path:-/${uuid}-xc}"
    else
        default_path="${cur_path:-/${uuid}-xt}"
    fi
    if is_tunnel_active && [ -f "$TUNNEL_CONF" ]; then
        has_existing=1
    fi

    local final_tok="" final_dom="" final_port="" final_path="" final_proto_choice=""
    local final_ipv="${CF_TUNNEL_IP_VERSION:-auto}" final_cdn="${CF_CDN_ENDPOINTS:-}"

    if [ -n "$cli_ipv" ]; then
        case "$(printf '%s' "$cli_ipv" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')" in
            auto) final_ipv="auto" ;;
            4|v4|ipv4) final_ipv="4" ;;
            6|v6|ipv6) final_ipv="6" ;;
            *) echo -e "${RED}❌ 无效的 --ip-version 参数: ${cli_ipv} (支持 auto|4|6)${PLAIN}"; return 1 ;;
        esac
    fi

    if [ "$has_cli_cdn" -eq 1 ]; then
        case "$(printf '%s' "$cli_cdn" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')" in
            ""|default|reset|off|clear) final_cdn="" ;;
            *)
                if ! final_cdn=$(normalize_cf_cdn_endpoints "$cli_cdn"); then
                    echo -e "${RED}❌ 无效的 --cdn 优选地址参数: ${cli_cdn}${PLAIN}"
                    return 1
                fi
                ;;
        esac
    fi

    local non_interactive=0
    if [ "$auto_yes" -eq 1 ] || [ -n "$cli_tok" ] || [ -n "$cli_dom" ] || [ -n "$cli_port" ] || [ -n "$cli_path" ] || [ -n "$cli_proto" ]; then
        non_interactive=1
    fi

    if [ "$non_interactive" -eq 1 ]; then
        local raw_tok="${cli_tok:-$TUNNEL_TOKEN}"
        if [ -z "$raw_tok" ] || ! final_tok=$(normalize_and_validate_cf_tunnel_token_xm "$raw_tok"); then
            echo -e "${RED}❌ 缺少有效的 Cloudflare Tunnel Token（请通过 --token 传入以 eyJ 开头的隧道凭据）！${PLAIN}"
            return 1
        fi
        local raw_dom="${cli_dom:-$CF_TUNNEL_DOMAIN}"
        if [ -z "$raw_dom" ] || ! final_dom=$(validate_cf_tunnel_domain "$raw_dom"); then
            echo -e "${RED}❌ 缺少有效的隧道域名（请通过 --domain 传入合法域名，勿填 IP 地址）！${PLAIN}"
            return 1
        fi
        final_port="${cli_port:-$default_port}"
        if [[ ! "$final_port" =~ ^[0-9]+$ ]] || [ "$final_port" -lt 1 ] || [ "$final_port" -gt 65535 ]; then
            echo -e "${RED}❌ 无效的本地端口: ${final_port}（需 1-65535）${PLAIN}"
            return 1
        fi
        local p_conflict=""
        if p_conflict=$(check_cf_local_port_conflict "$final_port" "$default_port"); then
            echo -e "${RED}❌ 本地端口 ${final_port} 冲突: ${p_conflict}${PLAIN}"
            return 1
        fi
        if ! final_path=$(normalize_cf_xhttp_path "${cli_path:-$default_path}"); then
            echo -e "${RED}❌ 无效的 --path 参数: ${cli_path}${PLAIN}"
            return 1
        fi
        if [ -n "$cli_proto" ]; then
            if ! final_proto_choice=$(cf_normalize_proto_choice "$cli_proto"); then
                echo -e "${RED}❌ 无效的 --proto 参数: ${cli_proto} (支持 auto|http2|quic|default|keep)${PLAIN}"
                return 1
            fi
        elif [ "$has_existing" -eq 1 ]; then
            final_proto_choice="keep"
        else
            final_proto_choice="auto_bench"
        fi
    else
        echo -e "${BLUE}==================================================${PLAIN}"
        if [ "$TUNNEL_MODE" = "1" ]; then
            echo -e "${GREEN}     修改 / 更新 Cloudflare Tunnel 隧道配置       ${PLAIN}"
        else
            echo -e "${GREEN}     开启 / 更新 Cloudflare Tunnel 附加隧道       ${PLAIN}"
        fi
        echo -e "${BLUE}==================================================${PLAIN}"
        prompt_tunnel_fields 1 "$default_port" "$default_path" "$has_existing" 1 || return 1
        final_tok="$_INPUT_CF_TOKEN"
        final_dom="$_INPUT_CF_DOMAIN"
        final_port="$_INPUT_CF_PORT"
        final_path="$_INPUT_CF_PATH"
        final_proto_choice="$_INPUT_CF_PROTO_CHOICE"
    fi

    [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

    local snap_dir was_live=0 target_mode="0"
    [ "$TUNNEL_MODE" = "1" ] && target_mode="1"
    is_cloudflared_running && was_live=1
    snap_dir=$(_cf_create_snapshot)

    if ! _cf_sync_xhttp_tunnel_inbound "$uuid" "$final_port" "$final_path"; then
        _cf_restore_snapshot "$snap_dir" 1
        return 1
    fi

    # 先重载 Xray 使 127.0.0.1:$final_port 立即处于真实监听状态，确保后续 Keep-Alive RTT 测速回源不撞 502
    if [ "${_CF_XRAY_CFG_CHANGED:-0}" -eq 1 ]; then
        if ! restart_xray_only; then
            echo -e "${RED}❌ Xray 重载新隧道入站失败，已自动回滚配置！${PLAIN}"
            _cf_restore_snapshot "$snap_dir" 1
            return 1
        fi
    fi

    CF_TUNNEL_IP_VERSION="$final_ipv"
    if ! resolve_cf_proto_choice_with_optional_bench "$final_proto_choice" "$final_tok" "$final_dom" "$was_live" 1; then
        _cf_restore_snapshot "$snap_dir" 1
        return 1
    fi

    if [ "$final_proto_choice" = "auto_bench" ] && [ "${_CF_BENCH_ALL_FAILED:-0}" -eq 1 ] && [ "$was_live" -eq 1 ]; then
        echo -e "${RED}❌ 新 Tunnel 配置无法建立任何 H2/H3 边缘连接，为防断联已自动回滚至修改前可用配置！${PLAIN}"
        _cf_restore_snapshot "$snap_dir" 1
        return 1
    fi

    save_tunnel_meta_and_env "$final_tok" "$final_dom" "$final_port" "$target_mode" "1" "${WARP_ENABLED:-1}" "$_RESOLVED_CF_PROTO" "$_RESOLVED_CF_PROTO_MODE" "$final_ipv" "${CF_METRICS_PORT:-43121}" "$final_cdn"

    if ! apply_cf_tunnel_service_restart; then
        echo -e "${RED}❌ cloudflared 隧道未能通过边缘就绪校验，正在自动回滚至修改前配置...${PLAIN}"
        _cf_restore_snapshot "$snap_dir" 1
        return 1
    fi

    _cf_discard_snapshot "$snap_dir"
    echo -e "${GREEN}✅ Cloudflare Tunnel 隧道配置与传输协议已生效！${PLAIN}"
    show_info
}

update_tunnel_token() {
    configure_cf_tunnel_flow "token" "$@"
}

tunnel_print_help() {
    cat << 'EOF'
====================================================================
      Cloudflare Tunnel 隧道管理与协议优选 (xm tunnel / xm 12)
====================================================================
用法:
  xm tunnel / xm 12                           打开 Cloudflare Tunnel 交互管理子菜单
  xm tunnel status                           查看隧道实时运行状态、/ready 探针、边缘机房与 RTT 遥测
  xm tunnel enable [选项]                    开启或更新隧道配置 (容器模式与标准 VPS 双模式通用)
  xm tunnel token [<Token>|选项]             更新隧道 Token / 域名 / 端口 / 路径 / 传输协议
  xm tunnel proto [auto|http2|quic|default]  ABBA 双轮实测对比 H2/H3 择优，或手动锁定协议
  xm tunnel ip-version [auto|4|6]            设置连接 Cloudflare 边缘的 IP 协议栈 (auto 单双栈自适应)
  xm tunnel cdn [set <列表>|test|reset]      自定义优选域名/IP(:端口) 列表或实测拦截 1034/421/530
  xm tunnel restart                          仅重启 cloudflared 隧道服务 (不重启 Xray、不断直连/Hy2)
  xm tunnel log                              实时查看 cloudflared 运行日志 (Ctrl+C 安全返回)
  xm tunnel update-core                      检查并原子升级官方最新 cloudflared 客户端内核
  xm tunnel disable [--yes|-y]               (标准 VPS 模式) 关闭并移除附加 Cloudflare Tunnel
  xm tunnel --help / -h / help               显示本帮助信息

非交互 enable / update / token 可选参数:
  --token <eyJ...>                           指定 Cloudflare Tunnel Token
  --domain <node.example.com>                指定绑定的隧道域名 (禁止填裸 IP)
  --port <1-65535>                           指定本地 Xray 回源监听端口 (127.0.0.1，默认 8080)
  --path </custom-path>                      指定本地 XHTTP 路径
  --proto <auto|http2|quic|default|keep>     指定传输协议策略
  --ip-version <auto|4|6>                    指定边缘连接协议栈
  --cdn <host[:port],...|default>            指定一个或多个优选 CDN 地址
  --yes / -y                                 免交互确认使用现有/默认值补齐其余项
====================================================================
EOF
}

_cf_disable_optional_tunnel() { xm_config_locked _cf_disable_optional_tunnel_locked "$@"; }

_cf_disable_optional_tunnel_locked() {
    local auto_yes=0 _a
    for _a in "$@"; do
        case "$_a" in
            help|-h|--help) tunnel_print_help; return 0 ;;
            --yes|-y) auto_yes=1 ;;
        esac
    done

    load_tunnel_meta
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "${YELLOW}💡 当前处于纯容器/NAT 穿透模式，Cloudflare Tunnel 为基础入栈不可关闭（如需更新凭据请用 xm tunnel token）。${PLAIN}"
        return 1
    fi

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    local cur_path
    cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
    if [ "$CF_TUNNEL_ENABLED" != "1" ] && [ -z "$cur_path" ] && [ ! -f "$TUNNEL_ENV" ]; then
        echo -e "${YELLOW}💡 当前标准 VPS 未开启 Cloudflare Tunnel 附加隧道，无需关闭。${PLAIN}"
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法安全修改 $CONFIG 移除隧道入站！${PLAIN}"
        return 1
    fi
    if [ "$auto_yes" -ne 1 ]; then
        local confirm=""
        read_tty -r -p "⚠️ 确认关闭并移除标准 VPS 的 Cloudflare Tunnel 附加隧道吗？[y/N]: " confirm || return 0
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            echo -e "${YELLOW}已取消操作。${PLAIN}"
            return 0
        fi
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq '.inbounds = ((.inbounds // []) | map(select(.tag != "xhttp-tunnel-in")))' "$CONFIG" > "$tmp_cfg"
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        echo -e "${RED}❌ 移除隧道入站后配置校验失败，已保留原配置与隧道服务！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi
    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"

    if is_systemd; then
        if is_xm_managed_cloudflared_unit; then
            systemctl stop cloudflared 2>/dev/null || true
            systemctl disable cloudflared 2>/dev/null || true
            rm -f /etc/systemd/system/cloudflared.service
            systemctl daemon-reload
        fi
    else
        stop_cf_tunnel_service_quiet
        if [ -f /etc/init.d/cloudflared ] && grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
            command -v rc-update >/dev/null 2>&1 && rc-update del cloudflared default >/dev/null 2>&1 || true
            rm -f /etc/init.d/cloudflared /run/cloudflared.pid 2>/dev/null || true
        fi
    fi

    rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" "$CF_MAINT_LOCK" /var/log/cloudflared.log
    load_tunnel_meta
    echo -e "${GREEN}✅ 已关闭并移除 Cloudflare Tunnel 附加隧道，恢复纯标准原生 VPS 模式！${PLAIN}"
    show_info
}

_cf_tunnel_interactive_menu() {
    while true; do
        load_tunnel_meta
        local has_xt="0" cur_port="" cur_path="" run_badge=""
        if [ -f "$CONFIG" ]; then
            cur_port=$(get_inbound_field "xhttp-tunnel-in" "port")
            cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
            [ -n "$cur_path" ] && has_xt="1"
        fi
        if is_cloudflared_running; then
            run_badge="${GREEN}运行中${PLAIN}"
        else
            run_badge="${RED}未运行!${PLAIN}"
        fi

        echo ""
        echo -e "${BLUE}====================================================================${PLAIN}"
        if [ "$TUNNEL_MODE" = "1" ]; then
            echo -e "${GREEN}          容器/NAT 模式 Cloudflare Tunnel 隧道管理 (xm 12)           ${PLAIN}"
            echo -e "  当前状态: ${run_badge} | 域名: ${CYAN}${CF_TUNNEL_DOMAIN:-未设置} -> 127.0.0.1:${cur_port:-${CF_LOCAL_PORT:-8080}}${PLAIN}"
            echo -e "  传输协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN} | 边缘栈: ${CYAN}${CF_TUNNEL_IP_VERSION:-auto}${PLAIN}"
            echo -e "  优选地址: ${CYAN}${CF_CDN_ENDPOINTS:-默认 (${CDN_HOST}:443)}${PLAIN}"
        else
            echo -e "${GREEN}          标准 VPS Cloudflare Tunnel 附加隧道管理 (xm 12)            ${PLAIN}"
            if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt" = "1" ]; then
                echo -e "  当前状态: ${GREEN}已开启${PLAIN} (${run_badge}) | ${CYAN}${CF_TUNNEL_DOMAIN:-未设置} -> 127.0.0.1:${cur_port:-${CF_LOCAL_PORT:-8080}}${PLAIN}"
                echo -e "  传输协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN} | 边缘栈: ${CYAN}${CF_TUNNEL_IP_VERSION:-auto}${PLAIN}"
                echo -e "  优选地址: ${CYAN}${CF_CDN_ENDPOINTS:-默认 (${CDN_HOST}:443)}${PLAIN}"
            else
                echo -e "  当前状态: ${YELLOW}未开启 (仅原生直连/CDN 节点)${PLAIN}"
            fi
        fi
        echo -e "${BLUE}====================================================================${PLAIN}"
        if [ "$TUNNEL_MODE" = "1" ]; then
            echo -e " ${GREEN}1.${PLAIN} 修改 / 更新隧道配置 (Token / 域名 / 本地端口 / XHTTP 路径 / 协议)"
        else
            echo -e " ${GREEN}1.${PLAIN} 开启 / 更新 Cloudflare Tunnel 附加隧道 (enable / update)"
        fi
        echo -e " ${GREEN}2.${PLAIN} 查看隧道实时状态与边缘连接遥测 (status)"
        echo -e " ${GREEN}3.${PLAIN} 测速优选 / 切换 H2(http2)·H3(quic) 传输协议 (proto)"
        echo -e " ${GREEN}4.${PLAIN} 设置边缘连接 IP 协议栈 auto/IPv4/IPv6 (ip-version)"
        echo -e " ${GREEN}5.${PLAIN} 设置 / 实测 Cloudflare 优选域名·IP 防 1034 (cdn)"
        echo -e " ${GREEN}6.${PLAIN} 仅重启 cloudflared 隧道服务 (restart，不中断直连 Xray)"
        echo -e " ${GREEN}7.${PLAIN} 查看 cloudflared 实时运行日志 (log)"
        echo -e " ${GREEN}8.${PLAIN} 升级 cloudflared 客户端内核 (update-core)"
        if [ "$TUNNEL_MODE" != "1" ]; then
            echo -e " ${RED}9.${PLAIN} 关闭并移除 Cloudflare Tunnel 附加隧道 (disable)"
        fi
        echo -e " ${YELLOW}0.${PLAIN} 返回主菜单"
        echo -e "${BLUE}====================================================================${PLAIN}"

        local max_opt="9" c=""
        [ "$TUNNEL_MODE" = "1" ] && max_opt="8"
        read_tty -r -p "请输入选项 [0-${max_opt}]: " c || return 0
        c=$(printf '%s' "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) configure_cf_tunnel_flow "enable" || true ;;
            2) show_cf_tunnel_status || true ;;
            3) manage_cf_tunnel_proto || true ;;
            4) manage_cf_tunnel_ip_version || true ;;
            5) manage_cf_tunnel_cdn || true ;;
            6) restart_cf_tunnel_only || true ;;
            7) show_cf_tunnel_log || true ;;
            8) upgrade_cloudflared || true ;;
            9)
                if [ "$TUNNEL_MODE" != "1" ]; then
                    _cf_disable_optional_tunnel || true
                else
                    echo -e "${RED}无效选项，请重新输入！${PLAIN}"
                fi
                ;;
            0|"") return 0 ;;
            *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
        esac
    done
}

manage_native_tunnel() {
    local _targ
    for _targ in "$@"; do
        case "$_targ" in
            help|-h|--help)
                tunnel_print_help
                return 0
                ;;
        esac
    done
    local sub="${1:-}"
    [ $# -gt 0 ] && shift

    load_tunnel_meta

    if [ -z "$sub" ]; then
        [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"; return 1; }
        _cf_tunnel_interactive_menu
        return $?
    fi

    case "$sub" in
        status|info|show)
            show_cf_tunnel_status
            ;;
        enable|update|on|token)
            configure_cf_tunnel_flow "$sub" "$@"
            ;;
        proto|protocol)
            manage_cf_tunnel_proto "${1:-}"
            ;;
        http2|h2|quic|h3|bench|test|default)
            manage_cf_tunnel_proto "$sub"
            ;;
        ip-version|ipver|ipv|edge-ip-version)
            manage_cf_tunnel_ip_version "${1:-}"
            ;;
        cdn|endpoint|endpoints)
            manage_cf_tunnel_cdn "$@"
            ;;
        restart|reload)
            restart_cf_tunnel_only
            ;;
        log|logs)
            show_cf_tunnel_log
            ;;
        update-core|upgrade)
            upgrade_cloudflared
            ;;
        disable|off|remove)
            _cf_disable_optional_tunnel "$@"
            ;;
        *)
            echo -e "${RED}❌ 未知子命令: ${sub}${PLAIN}" >&2
            tunnel_print_help >&2
            return 1
            ;;
    esac
}
