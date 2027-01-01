#!/bin/bash
# xm 模块: 基础元数据读取、分享链接/订阅展示、Xray 启停/日志与 UUID 管理

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CF_BIN:=/usr/local/bin/cloudflared}"
: "${CONFIG:=/etc/xray/config.json}"
: "${TUNNEL_CONF:=/etc/xray/tunnel.conf}"
: "${TUNNEL_ENV:=/etc/xray/tunnel.env}"
: "${ECH_CONF:=/etc/xray/ech.conf}"
: "${ECH_DEFAULT_OUTER_SNI:=cloudflare-ech.com}"
: "${ECH_DEFAULT_CF_CONFIG:=cloudflare-ech.com+https://dns.alidns.com/dns-query}"

if ! declare -F is_systemd >/dev/null 2>&1; then
    is_systemd() {
        [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
    }
fi

read_tty() {
    if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
        read "$@" </dev/tty
    else
        read "$@"
    fi
}

is_proc_alive() {
    local target="$1"
    if ps -eo stat=,comm= >/dev/null 2>&1; then
        ps -eo stat=,comm= 2>/dev/null | awk -v t="$target" '$1 !~ /^Z/ && $2 == t {found=1} END{exit !found}'
        return $?
    fi
    pgrep -x "$target" >/dev/null 2>&1
}

first_live_pid() {
    local target="$1"
    if ps -eo pid=,stat=,comm= >/dev/null 2>&1; then
        ps -eo pid=,stat=,comm= 2>/dev/null | awk -v t="$target" '$2 !~ /^Z/ && $3 == t {print $1; exit}'
        return 0
    fi
    pgrep -x "$target" 2>/dev/null | head -n1
}

list_live_procs() {
    local target="$1"
    if ps -eo pid=,stat=,comm=,args= >/dev/null 2>&1; then
        ps -eo pid=,stat=,comm=,args= 2>/dev/null | awk -v t="$target" '$2 !~ /^Z/ && $3 == t {pid=$1; $1=$2=$3=""; sub(/^[[:space:]]+/, ""); print pid, $0}'
        return 0
    fi
    pgrep -a -x "$target" 2>/dev/null || true
}

_extract_tunnel_env_token() {
    local env_file="${1:-$TUNNEL_ENV}"
    [ -f "$env_file" ] || return 0
    grep -E '^TUNNEL_TOKEN=' "$env_file" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true
}

_cf_core_is_managed_unit() {
    if declare -F is_xm_managed_cloudflared_unit >/dev/null 2>&1; then
        is_xm_managed_cloudflared_unit
        return $?
    fi
    [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null
}

_cf_core_effective_proto() {
    if declare -F cf_effective_cli_protocol >/dev/null 2>&1; then
        cf_effective_cli_protocol
        return 0
    fi
    local p="${CF_TUNNEL_PROTOCOL:-auto}" m="${CF_TUNNEL_PROTO_MODE:-auto}"
    if [ "$m" = "manual" ]; then
        case "$p" in
            http2|quic|auto) echo "$p" ;;
            *) echo "auto" ;;
        esac
    else
        case "$p" in
            http2) echo "http2" ;;
            quic|auto|*) echo "auto" ;;
        esac
    fi
}

_cf_core_effective_ip_ver() {
    if declare -F cf_effective_edge_ip_version >/dev/null 2>&1; then
        cf_effective_edge_ip_version
        return 0
    fi
    case "${CF_TUNNEL_IP_VERSION:-auto}" in
        4|6) echo "$CF_TUNNEL_IP_VERSION"; return 0 ;;
    esac
    if declare -F xm_detect_host_ip_stack >/dev/null 2>&1; then
        local v4=1 v6=0
        read -r v4 v6 <<< "$(xm_detect_host_ip_stack auto)"
        if [ "$v4" = "1" ] && [ "$v6" = "0" ]; then
            echo "4"; return 0
        elif [ "$v4" = "0" ] && [ "$v6" = "1" ]; then
            echo "6"; return 0
        fi
    fi
    echo "auto"
}

# 安全加载隧道元配置（自动剥离迁移遗留 Token、修复 0644 权限，并在 tunnel.conf 缺失时从 config.json 兜底推断模式）
load_tunnel_meta() {
    TUNNEL_MODE="0"
    CF_TUNNEL_ENABLED="0"
    CF_TUNNEL_DOMAIN=""
    CF_LOCAL_PORT="8080"
    WARP_ENABLED="1"
    TUNNEL_TOKEN=""
    CF_TUNNEL_PROTOCOL=""
    CF_TUNNEL_PROTO_MODE=""
    CF_TUNNEL_IP_VERSION="auto"
    CF_METRICS_PORT="43121"
    CF_CDN_ENDPOINTS=""

    local had_conf=0 had_legacy_tok=0 legacy_token="" raw_ipv="" raw_mport=""
    if [ -f "$TUNNEL_CONF" ]; then
        had_conf=1
        TUNNEL_MODE=$(grep -E '^TUNNEL_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_TUNNEL_ENABLED=$(grep -E '^CF_TUNNEL_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_TUNNEL_DOMAIN=$(grep -E '^CF_TUNNEL_DOMAIN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_LOCAL_PORT=$(grep -E '^CF_LOCAL_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        WARP_ENABLED=$(grep -E '^WARP_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_TUNNEL_PROTOCOL=$(grep -E '^CF_TUNNEL_PROTOCOL=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        CF_TUNNEL_PROTO_MODE=$(grep -E '^CF_TUNNEL_PROTO_MODE=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        raw_ipv=$(grep -E '^CF_TUNNEL_IP_VERSION=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" | tr '[:upper:]' '[:lower:]' || true)
        raw_mport=$(grep -E '^CF_METRICS_PORT=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        CF_CDN_ENDPOINTS=$(grep -E '^CF_CDN_ENDPOINTS=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        if grep -qE '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null; then
            had_legacy_tok=1
            legacy_token=$(grep -E '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            [ -n "$legacy_token" ] && TUNNEL_TOKEN="$legacy_token"
        fi
    fi

    if [ -f "$TUNNEL_ENV" ]; then
        local env_token
        env_token=$(_extract_tunnel_env_token "$TUNNEL_ENV")
        [ -n "$env_token" ] && TUNNEL_TOKEN="$env_token"
    fi

    # 自动将旧版遗留在 tunnel.conf 中的 CF_TUNNEL_TOKEN 迁移至 0600 tunnel.env 并恢复 tunnel.conf 0644 权限
    if [ "$had_conf" -eq 1 ] && [ "${EUID:-$(id -u)}" -eq 0 ] 2>/dev/null; then
        if [ "$had_legacy_tok" -eq 1 ]; then
            if [ -n "$TUNNEL_TOKEN" ] && [ ! -f "$TUNNEL_ENV" ]; then
                mkdir -p "$(dirname "$TUNNEL_ENV")" 2>/dev/null || true
                local _tmp_env
                _tmp_env=$(umask 077 && mktemp "${TUNNEL_ENV}.XXXXXX" 2>/dev/null || true)
                if [ -n "$_tmp_env" ]; then
                    ( umask 077 && printf 'TUNNEL_TOKEN=%s\n' "$TUNNEL_TOKEN" > "$_tmp_env" )
                    chmod 600 "$_tmp_env" 2>/dev/null || true
                    mv -f "$_tmp_env" "$TUNNEL_ENV" 2>/dev/null || rm -f "$_tmp_env"
                fi
            fi
            local _tmp_conf
            _tmp_conf=$(mktemp "${TUNNEL_CONF}.XXXXXX" 2>/dev/null || true)
            if [ -n "$_tmp_conf" ]; then
                grep -vE '^CF_TUNNEL_TOKEN=' "$TUNNEL_CONF" > "$_tmp_conf" 2>/dev/null || true
                chmod 644 "$_tmp_conf" 2>/dev/null || true
                mv -f "$_tmp_conf" "$TUNNEL_CONF" 2>/dev/null || rm -f "$_tmp_conf"
            fi
        else
            chmod 644 "$TUNNEL_CONF" 2>/dev/null || true
        fi
    fi

    if _cf_core_is_managed_unit; then
        if [ -z "$CF_TUNNEL_PROTOCOL" ]; then
            CF_TUNNEL_PROTOCOL=$(sed -nE 's/.*--protocol[=[:space:]]+(http2|quic|auto).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1)
        fi
        if [ -z "$raw_ipv" ]; then
            raw_ipv=$(sed -nE 's/.*--edge-ip-version[=[:space:]]+(auto|4|6).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1)
        fi
        if [ -z "$raw_mport" ]; then
            raw_mport=$(sed -nE 's/.*--metrics[=[:space:]]+127\.0\.0\.1:([0-9]+).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1)
        fi
    fi

    # 当 tunnel.conf 缺失或字段损坏时，从 config.json 入站结构兜底推断纯隧道模式与附加双模式
    if [ -f "$CONFIG" ]; then
        local _has_xt=0 _has_native=0 _cfg_xt_port=""
        if command -v jq >/dev/null 2>&1; then
            jq -e '(.inbounds // []) | any(.tag == "xhttp-tunnel-in")' "$CONFIG" >/dev/null 2>&1 && _has_xt=1
            jq -e '(.inbounds // []) | any(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-h3-in")' "$CONFIG" >/dev/null 2>&1 && _has_native=1
            [ "$_has_xt" -eq 1 ] && _cfg_xt_port=$(jq -r '(.inbounds // [])[] | select(.tag == "xhttp-tunnel-in") | .port // empty' "$CONFIG" 2>/dev/null | head -n1)
        else
            grep -q '"xhttp-tunnel-in"' "$CONFIG" 2>/dev/null && _has_xt=1
            grep -qE '"(xhttp-cdn-443-in|xhttp-h3-in)"' "$CONFIG" 2>/dev/null && _has_native=1
            if [ "$_has_xt" -eq 1 ]; then
                _cfg_xt_port=$(awk '
                    /"xhttp-tunnel-in"/ {
                        found=1
                        line=$0
                        sub(/.*"xhttp-tunnel-in"/, "", line)
                        if (match(line, /"port"[[:space:]]*:[[:space:]]*[0-9]+/)) {
                            val=substr(line, RSTART, RLENGTH)
                            sub(/.*:[[:space:]]*/, "", val)
                            print val
                            exit
                        }
                        next
                    }
                    found && match($0, /"port"[[:space:]]*:[[:space:]]*[0-9]+/) {
                        val=substr($0, RSTART, RLENGTH)
                        sub(/.*:[[:space:]]*/, "", val)
                        print val
                        exit
                    }
                    found && /"tag"[[:space:]]*:/ { exit }
                ' "$CONFIG" 2>/dev/null)
            fi
        fi
        _cfg_xt_port=$(printf '%s' "$_cfg_xt_port" | tr -d ' \t\r\n')
        if [ "$_has_xt" -eq 1 ] && [ "$_has_native" -eq 0 ]; then
            TUNNEL_MODE="1"
            CF_TUNNEL_ENABLED="1"
        elif [ "$had_conf" -eq 0 ] && [ "$_has_xt" -eq 1 ] && [ "$_has_native" -eq 1 ]; then
            if [ -n "$TUNNEL_TOKEN" ] || _cf_core_is_managed_unit || is_proc_alive cloudflared; then
                CF_TUNNEL_ENABLED="1"
            fi
        fi
        if [ "$_has_xt" -eq 1 ] && { [ "$had_conf" -eq 0 ] || [ -z "$CF_LOCAL_PORT" ]; } && [[ "$_cfg_xt_port" =~ ^[0-9]+$ ]]; then
            CF_LOCAL_PORT="$_cfg_xt_port"
        fi
    fi

    case "$CF_TUNNEL_PROTOCOL" in
        http2|quic|auto) ;;
        *) CF_TUNNEL_PROTOCOL="auto" ;;
    esac
    case "$CF_TUNNEL_PROTO_MODE" in
        manual|auto) ;;
        *) CF_TUNNEL_PROTO_MODE="auto" ;;
    esac
    case "$raw_ipv" in
        4|6|auto) CF_TUNNEL_IP_VERSION="$raw_ipv" ;;
        *) CF_TUNNEL_IP_VERSION="auto" ;;
    esac
    if [[ "$raw_mport" =~ ^[0-9]+$ ]] && [ "$raw_mport" -ge 1 ] && [ "$raw_mport" -le 65535 ]; then
        CF_METRICS_PORT="$raw_mport"
    else
        CF_METRICS_PORT="43121"
    fi
    [ "$TUNNEL_MODE" = "1" ] && TUNNEL_MODE="1" || TUNNEL_MODE="0"
    if [ "$TUNNEL_MODE" = "1" ]; then
        CF_TUNNEL_ENABLED="1"
    else
        [ "$CF_TUNNEL_ENABLED" = "1" ] && CF_TUNNEL_ENABLED="1" || CF_TUNNEL_ENABLED="0"
    fi
    if [[ ! "$CF_LOCAL_PORT" =~ ^[0-9]+$ ]] || [ "$CF_LOCAL_PORT" -lt 1 ] || [ "$CF_LOCAL_PORT" -gt 65535 ]; then
        CF_LOCAL_PORT="8080"
    fi
    [ -z "$WARP_ENABLED" ] && WARP_ENABLED="1"
    return 0
}

cf_tunnel_proto_label() {
    local p="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local m="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local m_txt="自动测速优选"
    [ "$m" = "manual" ] && m_txt="手动指定"
    case "$p" in
        http2) echo "H2 (http2 / TCP+BBR | ${m_txt})" ;;
        quic)
            if [ "$m" = "manual" ]; then
                echo "H3 (quic / UDP | 手动锁定)"
            else
                echo "H3 优先 (quic / UDP 阻断自动降级 H2 | ${m_txt})"
            fi
            ;;
        *)     echo "auto (cloudflared 默认 QUIC 优先)" ;;
    esac
}

cf_tunnel_proto_short_badge() {
    local p="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local m="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local tag="自动"
    [ "$m" = "manual" ] && tag="手动"
    case "$p" in
        http2) echo "H2:${tag}" ;;
        quic)  echo "H3:${tag}" ;;
        *)     echo "auto" ;;
    esac
}

is_tunnel_active() {
    [ "$TUNNEL_MODE" = "1" ] || [ "$CF_TUNNEL_ENABLED" = "1" ]
}

is_valid_cf_tunnel_domain() {
    local d
    d=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    [ -n "$d" ] && [ "${#d}" -le 253 ] || return 1
    [[ "$d" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]
}

_cf_normalize_single_cdn_endpoint() {
    local raw="${1:-}" def_port="${2:-443}" host="" port=""
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n"'\''')
    [ -n "$raw" ] || return 1
    [[ "$def_port" =~ ^[0-9]+$ ]] && [ "$def_port" -ge 1 ] && [ "$def_port" -le 65535 ] || def_port="443"

    if [[ "$raw" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$raw" =~ ^\[([0-9a-fA-F:]+)\]$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="$def_port"
    elif [[ "$raw" == *:*:* ]]; then
        [[ "$raw" =~ ^[0-9a-fA-F:]+$ ]] || return 1
        host="[${raw}]"
        port="$def_port"
    elif [[ "$raw" =~ ^([^:/?#]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        [[ "$raw" != *[:/?#*]* ]] || return 1
        host="$raw"
        port="$def_port"
    fi

    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] 2>/dev/null || return 1
    if [[ "$host" != \[*\] ]]; then
        host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
        [[ "$host" =~ ^[a-z0-9._-]+$ ]] || return 1
    fi
    printf '%s:%s\n' "$host" "$port"
    return 0
}

cf_iter_cdn_endpoints() {
    local def_port="${1:-443}" raw_list="${CF_CDN_ENDPOINTS:-}" item norm count=0
    local seen_list=","
    if [ -n "$raw_list" ]; then
        local IFS=','
        local -a raw_items=()
        read -r -a raw_items <<< "$raw_list"
        for item in ${raw_items[@]+"${raw_items[@]}"}; do
            norm=$(_cf_normalize_single_cdn_endpoint "$item" "$def_port") || continue
            [[ "$seen_list" == *",${norm},"* ]] && continue
            seen_list="${seen_list}${norm},"
            printf '%s\n' "$norm"
            count=$((count + 1))
        done
    fi
    if [ "$count" -eq 0 ]; then
        norm=$(_cf_normalize_single_cdn_endpoint "${CDN_HOST:-www.shopify.com}" "$def_port") || norm="www.shopify.com:${def_port}"
        printf '%s\n' "$norm"
    fi
}

_core_uri_encode() {
    if declare -F ech_uri_encode >/dev/null 2>&1; then
        ech_uri_encode "${1:-}"
        return $?
    fi
    local raw="${1:-}"
    [ -n "$raw" ] || return 0
    if command -v jq >/dev/null 2>&1; then
        jq -rn --arg v "$raw" '$v|@uri' | tr -d '\r\n'
    else
        printf '%s' "$raw" | LC_ALL=C od -An -vtu1 2>/dev/null | LC_ALL=C awk '
            {
                for (i = 1; i <= NF; i++) {
                    c = $i + 0
                    if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 95 || c == 126) {
                        printf "%c", c
                    } else {
                        printf "%%%02X", c
                    }
                }
            }
            END { printf "\n" }
        '
    fi
}

_core_get_inbound_ech_keys() {
    if declare -F ech_get_inbound_keys >/dev/null 2>&1; then
        ech_get_inbound_keys "$1"
        return $?
    fi
    local tag="$1"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.echServerKeys // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 || true
}

_build_cf_tunnel_vless_uri() {
    local uuid="$1" endpoint="$2" domain="$3" raw_path="$4" ech_qs="${5:-}" remark="${6:-XHTTP-CF-Tunnel-优选}"
    [ -n "$uuid" ] || return 1
    is_valid_cf_tunnel_domain "$domain" || return 1
    local ep_norm path_enc dom_enc
    ep_norm=$(_cf_normalize_single_cdn_endpoint "$endpoint" "443") || return 1
    [ -z "$raw_path" ] && raw_path="/${uuid}-xc"
    [[ "$raw_path" == /* ]] || raw_path="/${raw_path}"
    path_enc=$(_core_uri_encode "$raw_path" | sed 's/%2F/\//gi')
    dom_enc=$(_core_uri_encode "$domain")
    printf 'vless://%s@%s?encryption=none&security=tls&sni=%s&host=%s&type=xhttp&path=%s&mode=auto%s#%s\n' \
        "$uuid" "$ep_norm" "$dom_enc" "$dom_enc" "$path_enc" "$ech_qs" "$remark"
}

load_tunnel_meta

load_ech_meta() {
    CF_ECH_ENABLED="1"
    CF_ECH_CONFIG="$ECH_DEFAULT_CF_CONFIG"
    DIRECT_ECH_DISABLED="0"
    HY2_ECH_DISABLED="0"
    VISION_ECH_MODE=follow
    if [ -f "$ECH_CONF" ]; then
        local en cfg d_dis h_dis
        en=$(grep -E '^CF_ECH_ENABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)
        cfg=$(grep -E '^CF_ECH_CONFIG=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)
        d_dis=$(grep -E '^DIRECT_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)
        h_dis=$(grep -E '^HY2_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)
        VISION_ECH_MODE=$(grep -E '^VISION_ECH_MODE=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)
        case "$VISION_ECH_MODE" in on|off) ;; *) VISION_ECH_MODE=follow ;; esac
        [ -n "$en" ] && CF_ECH_ENABLED="$en"
        [ -n "$cfg" ] && CF_ECH_CONFIG="$cfg"
        [ -n "$d_dis" ] && DIRECT_ECH_DISABLED="$d_dis"
        [ -n "$h_dis" ] && HY2_ECH_DISABLED="$h_dis"
    fi
    [ "$CF_ECH_ENABLED" = "0" ] || CF_ECH_ENABLED="1"
    [ "$DIRECT_ECH_DISABLED" = "1" ] || DIRECT_ECH_DISABLED="0"
    [ "$HY2_ECH_DISABLED" = "1" ] || HY2_ECH_DISABLED="0"
    [ -z "$CF_ECH_CONFIG" ] && CF_ECH_CONFIG="$ECH_DEFAULT_CF_CONFIG"
    return 0
}

save_ech_meta() {
    mkdir -p "$(dirname "$ECH_CONF")"
    local tmp_ech
    tmp_ech=$(mktemp "$(dirname "$ECH_CONF")/.ech.XXXXXX.conf") || return 1
    {
        printf 'CF_ECH_ENABLED="%s"\n' "${CF_ECH_ENABLED:-1}"
        printf 'CF_ECH_CONFIG="%s"\n' "${CF_ECH_CONFIG:-$ECH_DEFAULT_CF_CONFIG}"
        printf 'DIRECT_ECH_DISABLED="%s"\n' "${DIRECT_ECH_DISABLED:-0}"
        printf 'HY2_ECH_DISABLED="%s"\n' "${HY2_ECH_DISABLED:-0}"
        printf 'VISION_ECH_MODE="%s"\n' "${VISION_ECH_MODE:-follow}"
    } > "$tmp_ech" && chmod 600 "$tmp_ech" && mv -f "$tmp_ech" "$ECH_CONF" || {
        rm -f -- "$tmp_ech"
        return 1
    }
}

load_ech_meta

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

_get_single_inbound_field() {
    local tag="$1"
    local field="$2"
    [ -f "$CONFIG" ] || return 0
    if command -v jq >/dev/null 2>&1; then
        case "$field" in
            port) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .port // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 ;;
            path) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.xhttpSettings.path // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 ;;
            cert) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 ;;
            key)  jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].keyFile // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 ;;
            uuid) jq -r '(.inbounds // [])[] | select((.protocol // "") == "vless" or (.settings.clients? != null)) | (.settings.clients // [])[] | .id // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | grep -E '^[0-9a-fA-F-]{36}$' | head -n1 || true ;;
        esac
    else
        case "$field" in
            uuid)
                grep -oE '"id"[[:space:]]*:[[:space:]]*"[0-9a-fA-F-]{36}"' "$CONFIG" 2>/dev/null | head -n1 | grep -oE '[0-9a-fA-F-]{36}' || true
                ;;
            cert)
                grep -oE '"certificateFile"[[:space:]]*:[[:space:]]*"[^"]+"' "$CONFIG" 2>/dev/null | head -n1 | cut -d'"' -f4 | tr -d '\r' || true
                ;;
            key)
                grep -oE '"keyFile"[[:space:]]*:[[:space:]]*"[^"]+"' "$CONFIG" 2>/dev/null | head -n1 | cut -d'"' -f4 | tr -d '\r' || true
                ;;
            port)
                awk -v tag="\"$tag\"" '
                    index($0, tag) > 0 {
                        found=1
                        line=substr($0, index($0, tag) + length(tag))
                        if (match(line, /"port"[[:space:]]*:[[:space:]]*[0-9]+/)) {
                            val=substr(line, RSTART, RLENGTH)
                            sub(/.*:[[:space:]]*/, "", val)
                            print val
                            exit
                        }
                        next
                    }
                    found {
                        if (match($0, /"port"[[:space:]]*:[[:space:]]*[0-9]+/)) {
                            val=substr($0, RSTART, RLENGTH)
                            sub(/.*:[[:space:]]*/, "", val)
                            print val
                            exit
                        }
                        if ($0 ~ /"tag"[[:space:]]*:/) { exit }
                    }
                ' "$CONFIG" 2>/dev/null | tr -d '\r'
                ;;
            path)
                awk -v tag="\"$tag\"" '
                    index($0, tag) > 0 {
                        found=1
                        line=substr($0, index($0, tag) + length(tag))
                        if (match(line, /"path"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
                            val=substr(line, RSTART, RLENGTH)
                            sub(/^"path"[[:space:]]*:[[:space:]]*"/, "", val)
                            sub(/"$/, "", val)
                            print val
                            exit
                        }
                        next
                    }
                    found {
                        if (match($0, /"path"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
                            val=substr($0, RSTART, RLENGTH)
                            sub(/^"path"[[:space:]]*:[[:space:]]*"/, "", val)
                            sub(/"$/, "", val)
                            print val
                            exit
                        }
                        if ($0 ~ /"tag"[[:space:]]*:/) { exit }
                    }
                ' "$CONFIG" 2>/dev/null | tr -d '\r'
                ;;
        esac
    fi
}

get_inbound_field() {
    local tag="$1"
    local field="$2"
    local res=""
    res=$(_get_single_inbound_field "$tag" "$field")
    if [ -z "$res" ] && [ "$tag" = "xhttp-cdn-443-in" ]; then
        res=$(_get_single_inbound_field "xhttp-direct-in" "$field")
    fi
    printf '%s' "$res"
}

_core_is_only_warp_mode() {
    local u_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1 && \
        [ ! -f "${u_dir%/}/xray.service" ] && [ ! -f "/etc/init.d/xray" ] && [ ! -f "$TUNNEL_CONF" ]
}

_CACHED_PUBLIC_IP=""
fetch_public_ip() {
    if [ -n "$_CACHED_PUBLIC_IP" ]; then
        echo "$_CACHED_PUBLIC_IP"
        return 0
    fi
    local cache_file="${TMPDIR:-/tmp}/.xm-pubip-${EUID:-0}" now=0 mtime=0 ip=""
    if [ -s "$cache_file" ]; then
        now=$(date +%s 2>/dev/null || echo 0)
        mtime=$(date -r "$cache_file" +%s 2>/dev/null || stat -c %Y "$cache_file" 2>/dev/null || echo 0)
        if [ "$now" -gt 0 ] && [ "$mtime" -gt 0 ] && [ $((now - mtime)) -ge 0 ] && [ $((now - mtime)) -lt 120 ]; then
            ip=$(head -n1 "$cache_file" 2>/dev/null | tr -d ' \r\n')
            if [ -n "$ip" ]; then
                _CACHED_PUBLIC_IP="$ip"
                echo "$ip"
                return 0
            fi
        fi
    fi
    if ! command -v ip >/dev/null 2>&1 || ip -4 route show default 2>/dev/null | grep -q .; then
        ip=$(curl -fsS4 --connect-timeout 3 --max-time 5 https://icanhazip.com 2>/dev/null || \
             curl -fsS4 --connect-timeout 3 --max-time 5 https://api.ipify.org 2>/dev/null || true)
    fi
    if [ -z "$ip" ]; then
        ip=$(curl -fsS6 --connect-timeout 3 --max-time 5 https://icanhazip.com 2>/dev/null || \
             curl -fsS6 --connect-timeout 3 --max-time 5 https://api64.ipify.org 2>/dev/null || true)
    fi
    ip=$(echo "$ip" | tr -d ' \r\n')
    if [ -n "$ip" ]; then
        ( umask 077 && printf '%s\n' "$ip" > "$cache_file" ) 2>/dev/null || true
    else
        ip="127.0.0.1"
    fi
    _CACHED_PUBLIC_IP="$ip"
    echo "$ip"
}

xm_has_kernel_ipv6() {
    [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]
}

xm_get_xray_listen_addr() {
    if xm_has_kernel_ipv6; then
        printf '::'
    else
        printf '0.0.0.0'
    fi
}

format_host_for_url() {
    local host="$1"
    if [[ "$host" == *:* ]] && [[ "$host" != \[*\] ]]; then
        echo "[${host}]"
    else
        echo "$host"
    fi
}

is_bare_ip_literal() {
    local s="${1:-}" o
    s=$(printf '%s' "$s" | tr -d '[] \t\r\n')
    [ -n "$s" ] || return 1
    if [[ "$s" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS='.'
        for o in $s; do
            [ "$o" -ge 0 ] && [ "$o" -le 255 ] 2>/dev/null || return 1
        done
        return 0
    fi
    [[ "$s" == *:* ]] && [[ "$s" =~ ^[0-9a-fA-F:.]+$ ]] && [[ "$s" != *:::* ]] && [ "${#s}" -ge 2 ]
}

extract_sni_from_cert() {
    local cert_file="$1"
    [ -f "$cert_file" ] || return 0
    local san_raw san_list first_concrete first_any cn
    san_raw=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null || true)
    if ! printf '%s\n' "$san_raw" | grep -qE 'DNS:|IP Address:'; then
        san_raw=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi
    san_list=$(printf '%s\n' "$san_raw" | tr -d '\r' | grep -oE '(DNS:[^,[:space:]]+|IP Address:[^,[:space:]]+)' | sed -E 's/^(DNS:|IP Address:)//' || true)
    first_concrete=$(printf '%s\n' "$san_list" | grep -v '^\*\.' | head -n1 || true)
    first_any=$(printf '%s\n' "$san_list" | head -n1 || true)
    if [ -n "$first_concrete" ]; then
        echo "$first_concrete"
        return 0
    fi
    cn=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \r\n' || true)
    if [ -n "$cn" ] && [[ "$cn" != \*.* ]]; then
        echo "$cn"
        return 0
    fi
    [ -n "$first_any" ] && echo "$first_any"
}

show_info() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm info"
            return 0
            ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        if _core_is_only_warp_mode; then
            local _wport="40000"
            if declare -F warp_detect_socks_port >/dev/null 2>&1; then
                _wport=$(warp_detect_socks_port "" "$(command -v warp-cli || true)" 2>/dev/null || echo "40000")
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "  运行模式      : ${CYAN}仅安装官方 Cloudflare WARP 本地代理模式 (Only-WARP)${PLAIN}"
            echo -e "  本地 SOCKS5   : ${GREEN}127.0.0.1:${_wport}${PLAIN}"
            echo -e "  管理命令      : ${CYAN}xm warp${PLAIN} (状态/测速/换IP/自愈)"
            echo -e "${BLUE}==================================================${PLAIN}"
            return 0
        fi
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"
        return 1
    fi
    load_tunnel_meta
    load_ech_meta

    local uuid x_status cf_status
    uuid=$(get_inbound_field "" "uuid")

    if is_systemd; then
        local x_act cf_act
        x_act=$(systemctl is-active xray 2>/dev/null || true)
        cf_act=$(systemctl is-active cloudflared 2>/dev/null || true)
        [ -z "$x_act" ] && x_act="inactive"
        [ -z "$cf_act" ] && cf_act="inactive"
        [ "$x_act" = "active" ] && x_status="${GREEN}运行中 (active)${PLAIN}" || x_status="${RED}未运行 ($x_act)${PLAIN}"
        [ "$cf_act" = "active" ] && cf_status="${GREEN}运行中 (active)${PLAIN}" || cf_status="${RED}未运行 ($cf_act)${PLAIN}"
    else
        if is_proc_alive xray; then
            x_status="${GREEN}运行中 (PID: $(first_live_pid xray))${PLAIN}"
        elif _core_has_openrc_xray && rc-service xray status >/dev/null 2>&1; then
            x_status="${GREEN}运行中 (OpenRC active)${PLAIN}"
        else
            x_status="${RED}未运行${PLAIN}"
        fi
        if is_proc_alive cloudflared; then
            cf_status="${GREEN}运行中 (PID: $(first_live_pid cloudflared))${PLAIN}"
        elif _core_has_openrc_cloudflared && rc-service cloudflared status >/dev/null 2>&1; then
            cf_status="${GREEN}运行中 (OpenRC active)${PLAIN}"
        else
            cf_status="${RED}未运行${PLAIN}"
        fi
    fi

    # ---------------- 容器/隧道穿透模式 ----------------
    if [ "$TUNNEL_MODE" = "1" ]; then
        local path_xc port_local domain_disp warp_desc domain_ok=0
        path_xc=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
        port_local=$(get_inbound_field "xhttp-tunnel-in" "port")
        [ -z "$port_local" ] && port_local="$CF_LOCAL_PORT"

        if is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN"; then
            domain_ok=1
            domain_disp="${CYAN}${CF_TUNNEL_DOMAIN}${PLAIN}"
        else
            domain_disp="${RED}${CF_TUNNEL_DOMAIN:-未绑定有效域名} (请执行 xm 12 配置合法域名)${PLAIN}"
        fi

        if grep -q '"masque"' "$CONFIG"; then
            warp_desc="WARP (Xray MASQUE)"
        elif [ "$WARP_ENABLED" = "1" ]; then
            warp_desc="${YELLOW}AI/泛分流 -> warp-v6v4-out (v6优先) | 按需 -> warp-ipv6-out (严格v6) / warp-ipv4-out (WARP WireGuard)${PLAIN}"
        else
            warp_desc="${YELLOW}已退化为容器直连 (未检测到有效 WARP 凭据)${PLAIN}"
        fi

        local cf_ech_qs="" cf_ech_state="${YELLOW}未开启${PLAIN}"
        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cf_ech_qs="&ech=$(_core_uri_encode "$CF_ECH_CONFIG")"
            cf_ech_state="${GREEN}已开启${PLAIN} (${CYAN}${CF_ECH_CONFIG}${PLAIN})"
        fi

        local -a _tun_eps=()
        local _ep
        while IFS= read -r _ep; do
            [ -n "$_ep" ] && _tun_eps+=("$_ep")
        done < <(cf_iter_cdn_endpoints 443)
        local _cdn_disp="${_tun_eps[*]}"
        [ -z "${CF_CDN_ENDPOINTS:-}" ] && _cdn_disp="${_tun_eps[0]} (默认，可通过 xm 12 -> cdn 自定义优选 IP/域名)"

        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "  运行模式      : ${CYAN}容器/NAT 穿透模式 (Cloudflare Tunnel 隧道入栈)${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
        echo -e "  隧道服务状态  : $cf_status"
        echo -e "  隧道回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
        echo -e "  分流出站配置  : $warp_desc"
        echo -e "  隧道绑定域名  : ${domain_disp}"
        echo -e "  优选连接地址  : ${CYAN}${_cdn_disp}${PLAIN}"
        echo -e "  本地监听端口  : ${CYAN}127.0.0.1:${port_local}${PLAIN} (免证书/本地回环)"
        echo -e "  用户 UUID     : ${CYAN}${uuid}${PLAIN}"
        echo -e "  优选 ECH 订阅 : ${cf_ech_state}"
        echo -e "${BLUE}====================================================================${PLAIN}"
        if [ "$domain_ok" -eq 1 ]; then
            echo -e "${GREEN}🌐 节点：【VLESS - XHTTP - Cloudflare 优选节点】${PLAIN}(免公网端口/全CDN加速/抗封锁)"
            local _idx=1 _total="${#_tun_eps[@]}" _rem _uri _tag
            for _ep in "${_tun_eps[@]}"; do
                if [ "$_total" -gt 1 ]; then
                    _tag=$(printf '%s' "$_ep" | tr -d '[]' | tr ':' '-')
                    _rem="XHTTP-CF-Tunnel-优选-${_idx}-${_tag}"
                else
                    _rem="XHTTP-CF-Tunnel-优选"
                fi
                _uri=$(_build_cf_tunnel_vless_uri "$uuid" "$_ep" "$CF_TUNNEL_DOMAIN" "$path_xc" "$cf_ech_qs" "$_rem") && echo -e "${YELLOW}${_uri}${PLAIN}"
                _idx=$((_idx + 1))
            done
        else
            echo -e "${RED}⚠️ 尚未配置合法的 Cloudflare 隧道域名（禁止使用裸 IP 作为 CDN SNI），无法生成可用链接！${PLAIN}"
            echo -e "${YELLOW}👉 请运行 'xm 12' (或 'xm tunnel') 绑定有效隧道域名后重试。${PLAIN}"
        fi
        echo -e "${BLUE}====================================================================${PLAIN}"
        echo -e "💡 ${CYAN}优选节点使用贴士：${PLAIN}"
        echo -e "  1. 可执行 ${GREEN}xm 12${PLAIN} (${GREEN}xm tunnel cdn${PLAIN}) 自定义与实测多个 Cloudflare 优选 IP/域名及端口（如 443/2053/8443）。"
        echo -e "  2. 确保 Cloudflare Zero Trust 中已为 ${CYAN}${CF_TUNNEL_DOMAIN:-隧道域名}${PLAIN} 配置 Public Hostname 指向："
        echo -e "     - Service Type : ${GREEN}HTTP${PLAIN} ${YELLOW}(勿选 HTTPS，且切勿开启 HTTP2 connection)${PLAIN}"
        echo -e "     - URL          : ${GREEN}127.0.0.1:${port_local}${PLAIN} ${YELLOW}(请填 127.0.0.1，勿填 localhost 以免触发 IPv6 [::1] 拒连)${PLAIN}"
        echo -e "  3. 一键导出订阅: ${GREEN}xm sub${PLAIN} (Clash.Meta/Mihomo 等非 Xray 内核客户端可用 ${GREEN}xm sub --no-ech${PLAIN})"
        echo -e "${BLUE}====================================================================${PLAIN}"
        return 0
    fi

    # ---------------- 标准原生 VPS 模式 ----------------
    local cert_file ip sni sni_eff dir_sni_qs="" cdn_sni="" node_addr path_h3 path_xc port_h3 port_xc
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    if [ -z "$cert_file" ]; then
        [ -f "/etc/xray/cert/cert.crt" ] && cert_file="/etc/xray/cert/cert.crt"
    fi
    ip=$(fetch_public_ip)
    sni=$(extract_sni_from_cert "$cert_file")

    if [ -z "$sni" ]; then
        sni="$ip"
        node_addr=$(format_host_for_url "$ip")
    elif [[ "$sni" == \*.* ]]; then
        sni_eff="www.${sni#\*.}"
        echo -e "${YELLOW}⚠️ 检测到泛域名证书 (${sni})，直连地址使用服务器 IP，分享链接 SNI/Host 已默认填充为 ${sni_eff}（可按需改为实际解析子域）。${PLAIN}"
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi
    sni_eff="${sni_eff:-$sni}"
    local is_ip_cert=0
    if is_bare_ip_literal "$sni_eff"; then
        is_ip_cert=1
        dir_sni_qs=""
        cdn_sni=$(format_host_for_url "$sni_eff")
    else
        local sni_enc
        sni_enc=$(_core_uri_encode "$sni_eff")
        dir_sni_qs="&sni=${sni_enc}&host=${sni_enc}"
        cdn_sni="$sni_enc"
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path")
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path")
    port_h3=$(get_inbound_field "xhttp-h3-in" "port")
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")

    [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    [ -z "$port_h3" ] && port_h3=8443
    [ -z "$port_xc" ] && port_xc=443

    local path_h3_enc path_xc_enc
    path_h3_enc=$(_core_uri_encode "$path_h3" | sed 's/%2F/\//gi')
    path_xc_enc=$(_core_uri_encode "$path_xc" | sed 's/%2F/\//gi')

    local path_xt port_xt
    path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
    port_xt=$(get_inbound_field "xhttp-tunnel-in" "port")

    local tcp_ech_keys h3_ech_keys tcp_ech_cfg="" h3_ech_cfg=""
    local direct_tcp_ech_qs="" direct_h3_ech_qs="" cf_ech_qs=""
    local ech_dir_txt="${YELLOW}关闭${PLAIN}" ech_hy2_txt="${YELLOW}关闭${PLAIN}" ech_cf_txt="${YELLOW}关闭${PLAIN}"

    tcp_ech_keys=$(_core_get_inbound_ech_keys "xhttp-cdn-443-in")
    [ -z "$tcp_ech_keys" ] && tcp_ech_keys=$(_core_get_inbound_ech_keys "xhttp-direct-in")
    h3_ech_keys=$(_core_get_inbound_ech_keys "xhttp-h3-in")
    if [ "$is_ip_cert" -eq 1 ]; then
        direct_tcp_ech_qs=""
        direct_h3_ech_qs=""
        ech_dir_txt="${YELLOW}IP证书免ECH${PLAIN}"
    else
        if [ -n "$tcp_ech_keys" ] && declare -F ech_derive_config_list >/dev/null 2>&1; then
            tcp_ech_cfg=$(ech_derive_config_list "$tcp_ech_keys" 2>/dev/null || true)
            [ -n "$tcp_ech_cfg" ] && direct_tcp_ech_qs="&ech=$(_core_uri_encode "$tcp_ech_cfg")"
        fi
        if [ -n "$h3_ech_keys" ]; then
            if [ "$h3_ech_keys" = "$tcp_ech_keys" ] && [ -n "$tcp_ech_cfg" ]; then
                h3_ech_cfg="$tcp_ech_cfg"
            elif declare -F ech_derive_config_list >/dev/null 2>&1; then
                h3_ech_cfg=$(ech_derive_config_list "$h3_ech_keys" 2>/dev/null || true)
            fi
            [ -n "$h3_ech_cfg" ] && direct_h3_ech_qs="&ech=$(_core_uri_encode "$h3_ech_cfg")"
        fi
        if [ -n "$tcp_ech_cfg" ] || [ -n "$h3_ech_cfg" ]; then
            ech_dir_txt="${GREEN}开启${PLAIN}"
        fi
    fi
    if command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        if declare -F ech_is_hy2_enabled >/dev/null 2>&1; then
            ech_is_hy2_enabled && ech_hy2_txt="${GREEN}开启${PLAIN}"
        elif [ -n "$(_core_get_inbound_ech_keys "hysteria2-in")" ]; then
            ech_hy2_txt="${GREEN}开启${PLAIN}"
        fi
    else
        ech_hy2_txt="${CYAN}未建节点${PLAIN}"
    fi
    if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
        cf_ech_qs="&ech=$(_core_uri_encode "$CF_ECH_CONFIG")"
        ech_cf_txt="${GREEN}开启${PLAIN}"
    fi

    local warp_route_desc="${YELLOW}全局直连 -> direct (当前未启用 WARP 分流)${PLAIN}"
    if [ -f "$CONFIG" ]; then
        if grep -q '"masque"' "$CONFIG"; then
            warp_route_desc="AI/分流 -> WARP (Xray MASQUE) | 其余 -> direct"
        elif grep -q '"wireguard"' "$CONFIG" 2>/dev/null || grep -q '"warp-v6v4-out"' "$CONFIG" 2>/dev/null || grep -q '"warp-ipv6-out"' "$CONFIG" 2>/dev/null; then
            warp_route_desc="${YELLOW}AI/泛分流 -> warp-v6v4-out (v6优先) | 按需 -> warp-ipv6-out (严格v6) / warp-ipv4-out | 其余 -> direct${PLAIN}"
        elif grep -q '"socks-warp"' "$CONFIG" 2>/dev/null; then
            warp_route_desc="${YELLOW}AI/分流 -> socks-warp (官方 warp-cli 本地 SOCKS5) | 其余 -> direct${PLAIN}"
        fi
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        echo -e "  运行模式      : ${CYAN}标准原生 VPS + CF 隧道双模式${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
        echo -e "  隧道服务状态  : $cf_status"
        echo -e "  隧道回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
    else
        echo -e "  运行模式      : ${CYAN}标准原生 VPS 模式${PLAIN}"
        echo -e "  Xray 服务状态 : $x_status"
    fi
    echo -e "  服务器公网 IP : ${CYAN}${ip}${PLAIN}"
    echo -e "  SNI 证书域名  : ${CYAN}${sni}${PLAIN}"
    echo -e "  用户 UUID     : ${CYAN}${uuid}${PLAIN}"
    echo -e "  TLS ECH 状态  : 直连[${ech_dir_txt}] | Hy2[${ech_hy2_txt}] | 优选[${ech_cf_txt}]"
    echo -e "  分流出站配置  : ${warp_route_desc}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ "$is_ip_cert" -eq 1 ]; then
        echo -e "${YELLOW}ℹ️  节点 1 (CDN 优选) 已自动略过：当前使用裸 IP 证书 (${sni_eff})，Cloudflare CDN 禁止裸 IP 作为回源 SNI/Host (Error 1003)；如需 CDN 优选请绑定域名证书或开启 xm 12 隧道。${PLAIN}"
    else
        local cdn_host_url
        cdn_host_url=$(format_host_for_url "${CDN_HOST:-www.shopify.com}")
        echo -e "${GREEN}🌐 节点 1：【VLESS - XHTTP - CDN 优选节点】${PLAIN}(防封/CDN加速)"
        echo -e "${YELLOW}vless://${uuid}@${cdn_host_url}:${port_xc}?encryption=none&security=tls&sni=${cdn_sni}&host=${cdn_sni}&type=xhttp&path=${path_xc_enc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify${PLAIN}"
    fi
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🛡️ 节点 2：【VLESS - XHTTP - TCP ${port_xc} 直连】${PLAIN}(无 CDN 延迟损耗)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls${dir_sni_qs}&type=xhttp&path=${path_xc_enc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}${PLAIN}"
    echo -e "--------------------------------------------------"
    echo -e "${GREEN}🚀 节点 3：【VLESS - XHTTP - H3 ${port_h3} 直连】${PLAIN}(QUIC/UDP 抗丢包)"
    echo -e "${YELLOW}vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls${dir_sni_qs}&alpn=h3&type=xhttp&path=${path_h3_enc}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}${PLAIN}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        [ -z "$port_xt" ] && port_xt="${CF_LOCAL_PORT:-8080}"
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}☁️  节点 4：【VLESS - XHTTP - Cloudflare Tunnel 优选】${PLAIN}(免端口/内网回源)"
        if is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN"; then
            local -a _tun_eps=()
            local _ep _idx=1 _total _rem _uri _tag
            while IFS= read -r _ep; do
                [ -n "$_ep" ] && _tun_eps+=("$_ep")
            done < <(cf_iter_cdn_endpoints 443)
            _total="${#_tun_eps[@]}"
            for _ep in "${_tun_eps[@]}"; do
                if [ "$_total" -gt 1 ]; then
                    _tag=$(printf '%s' "$_ep" | tr -d '[]' | tr ':' '-')
                    _rem="XHTTP-CF-Tunnel-优选-${_idx}-${_tag}"
                else
                    _rem="XHTTP-CF-Tunnel-优选"
                fi
                _uri=$(_build_cf_tunnel_vless_uri "$uuid" "$_ep" "$CF_TUNNEL_DOMAIN" "$path_xt" "$cf_ech_qs" "$_rem") && echo -e "${YELLOW}${_uri}${PLAIN}"
                _idx=$((_idx + 1))
            done
            echo -e "  💡 Zero Trust Public Hostname (${CYAN}${CF_TUNNEL_DOMAIN}${PLAIN}) 请指向: ${GREEN}HTTP -> 127.0.0.1:${port_xt}${PLAIN} ${YELLOW}(勿填 localhost / 勿开启 HTTP2 connection)${PLAIN}"
        else
            echo -e "  ${RED}⚠️ 附加隧道尚未绑定合法域名 (${CF_TUNNEL_DOMAIN:-未设置})，请运行 'xm 12' 更新绑定域名以生成有效隧道节点！${PLAIN}"
        fi
    fi
    local vision_uri=""
    if declare -F vision_build_share_uri >/dev/null && vision_uri=$(vision_build_share_uri "$ip" 2>/dev/null); then
        echo -e "\n${GREEN}附加节点：【VLESS + TCP (RAW) + TLS + Vision】${PLAIN}"
        printf '%s\n' "$vision_uri"
    fi
    local hy2_uri="" hy2_port=""
    if declare -F hy2_build_share_uri >/dev/null 2>&1; then
        hy2_uri=$(hy2_build_share_uri "$ip" 2>/dev/null || true)
    fi
    if [ -n "$hy2_uri" ]; then
        hy2_port=$(get_inbound_field "hysteria2-in" "port")
        local _HY2_CUR_BADGE="BBR"
        declare -F hy2_get_current_cc_info >/dev/null 2>&1 && hy2_get_current_cc_info
        echo -e "--------------------------------------------------"
        echo -e "${GREEN}⚡ 附加节点：【Hysteria2 - UDP 加速 (${hy2_port:-18443}/udp)】${PLAIN}(当前: ${CYAN}${_HY2_CUR_BADGE}${PLAIN} / 防断流抗丢包 / 共用分流规则)"
        echo -e "${YELLOW}${hy2_uri}${PLAIN}"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "💡 一键导入全部节点: 执行 ${GREEN}xm sub${PLAIN} 获取合并 Base64 订阅串（Clash.Meta/Mihomo 可用 ${GREEN}xm sub --no-ech${PLAIN}）"
}

collect_share_uris() {
    local no_ech="${1:-0}"
    [ -f "$CONFIG" ] || return 1
    load_tunnel_meta
    load_ech_meta

    local uuid cf_ech_qs=""
    uuid=$(get_inbound_field "" "uuid")
    [ -n "$uuid" ] || return 1
    if [ "$no_ech" != "1" ] && [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
        cf_ech_qs="&ech=$(_core_uri_encode "$CF_ECH_CONFIG")"
    fi

    if [ "$TUNNEL_MODE" = "1" ]; then
        local path_xc
        path_xc=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
        if ! is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN"; then
            echo -e "${RED}❌ 尚未配置合法的 Cloudflare 隧道绑定域名 (${CF_TUNNEL_DOMAIN:-空})，请先执行 'xm 12' 绑定域名！${PLAIN}" >&2
            return 1
        fi
        local -a _tun_eps=()
        local _ep _idx=1 _total _rem _tag
        while IFS= read -r _ep; do
            [ -n "$_ep" ] && _tun_eps+=("$_ep")
        done < <(cf_iter_cdn_endpoints 443)
        _total="${#_tun_eps[@]}"
        for _ep in "${_tun_eps[@]}"; do
            if [ "$_total" -gt 1 ]; then
                _tag=$(printf '%s' "$_ep" | tr -d '[]' | tr ':' '-')
                _rem="XHTTP-CF-Tunnel-优选-${_idx}-${_tag}"
            else
                _rem="XHTTP-CF-Tunnel-优选"
            fi
            _build_cf_tunnel_vless_uri "$uuid" "$_ep" "$CF_TUNNEL_DOMAIN" "$path_xc" "$cf_ech_qs" "$_rem"
            _idx=$((_idx + 1))
        done
        return 0
    fi

    local cert_file ip sni sni_eff="" dir_sni_qs="" cdn_sni="" node_addr path_h3 path_xc port_h3 port_xc path_xt
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    [ -z "$cert_file" ] && [ -f "/etc/xray/cert/cert.crt" ] && cert_file="/etc/xray/cert/cert.crt"
    ip=$(fetch_public_ip)
    sni=$(extract_sni_from_cert "$cert_file")
    if [ -z "$sni" ]; then
        sni="$ip"
        node_addr=$(format_host_for_url "$ip")
    elif [[ "$sni" == \*.* ]]; then
        sni_eff="www.${sni#\*.}"
        node_addr=$(format_host_for_url "$ip")
    else
        node_addr=$(format_host_for_url "$sni")
    fi
    sni_eff="${sni_eff:-$sni}"
    local is_ip_cert=0
    if is_bare_ip_literal "$sni_eff"; then
        is_ip_cert=1
        dir_sni_qs=""
        cdn_sni=$(format_host_for_url "$sni_eff")
    else
        local sni_enc
        sni_enc=$(_core_uri_encode "$sni_eff")
        dir_sni_qs="&sni=${sni_enc}&host=${sni_enc}"
        cdn_sni="$sni_enc"
    fi

    path_h3=$(get_inbound_field "xhttp-h3-in" "path"); [ -z "$path_h3" ] && path_h3="/${uuid}-xu"
    path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path"); [ -z "$path_xc" ] && path_xc="/${uuid}-xc"
    port_h3=$(get_inbound_field "xhttp-h3-in" "port"); [ -z "$port_h3" ] && port_h3=8443
    port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port"); [ -z "$port_xc" ] && port_xc=443
    path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")

    local path_h3_enc path_xc_enc
    path_h3_enc=$(_core_uri_encode "$path_h3" | sed 's/%2F/\//gi')
    path_xc_enc=$(_core_uri_encode "$path_xc" | sed 's/%2F/\//gi')

    local tcp_ech_keys h3_ech_keys tcp_ech_cfg="" h3_ech_cfg="" direct_tcp_ech_qs="" direct_h3_ech_qs=""
    if [ "$no_ech" != "1" ] && [ "$is_ip_cert" -eq 0 ]; then
        tcp_ech_keys=$(_core_get_inbound_ech_keys "xhttp-cdn-443-in")
        [ -z "$tcp_ech_keys" ] && tcp_ech_keys=$(_core_get_inbound_ech_keys "xhttp-direct-in")
        h3_ech_keys=$(_core_get_inbound_ech_keys "xhttp-h3-in")
        if [ -n "$tcp_ech_keys" ] && declare -F ech_derive_config_list >/dev/null 2>&1; then
            tcp_ech_cfg=$(ech_derive_config_list "$tcp_ech_keys" 2>/dev/null || true)
            [ -n "$tcp_ech_cfg" ] && direct_tcp_ech_qs="&ech=$(_core_uri_encode "$tcp_ech_cfg")"
        fi
        if [ -n "$h3_ech_keys" ]; then
            if [ "$h3_ech_keys" = "$tcp_ech_keys" ] && [ -n "$tcp_ech_cfg" ]; then
                h3_ech_cfg="$tcp_ech_cfg"
            elif declare -F ech_derive_config_list >/dev/null 2>&1; then
                h3_ech_cfg=$(ech_derive_config_list "$h3_ech_keys" 2>/dev/null || true)
            fi
            [ -n "$h3_ech_cfg" ] && direct_h3_ech_qs="&ech=$(_core_uri_encode "$h3_ech_cfg")"
        fi
    fi

    if [ "$is_ip_cert" -eq 0 ]; then
        local cdn_host_url
        cdn_host_url=$(format_host_for_url "${CDN_HOST:-www.shopify.com}")
        echo "vless://${uuid}@${cdn_host_url}:${port_xc}?encryption=none&security=tls&sni=${cdn_sni}&host=${cdn_sni}&type=xhttp&path=${path_xc_enc}&mode=auto${cf_ech_qs}#XHTTP-CDN-Shopify"
    fi
    echo "vless://${uuid}@${node_addr}:${port_xc}?encryption=none&security=tls${dir_sni_qs}&type=xhttp&path=${path_xc_enc}&mode=auto${direct_tcp_ech_qs}#XHTTP-TCP-Direct-${port_xc}"
    echo "vless://${uuid}@${node_addr}:${port_h3}?encryption=none&security=tls${dir_sni_qs}&alpn=h3&type=xhttp&path=${path_h3_enc}&mode=auto${direct_h3_ech_qs}#XHTTP-H3-Direct-${port_h3}"
    if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ -n "$path_xt" ]; then
        [ -z "$path_xt" ] && path_xt="/${uuid}-xt"
        if is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN"; then
            local -a _tun_eps=()
            local _ep _idx=1 _total _rem _tag
            while IFS= read -r _ep; do
                [ -n "$_ep" ] && _tun_eps+=("$_ep")
            done < <(cf_iter_cdn_endpoints 443)
            _total="${#_tun_eps[@]}"
            for _ep in "${_tun_eps[@]}"; do
                if [ "$_total" -gt 1 ]; then
                    _tag=$(printf '%s' "$_ep" | tr -d '[]' | tr ':' '-')
                    _rem="XHTTP-CF-Tunnel-优选-${_idx}-${_tag}"
                else
                    _rem="XHTTP-CF-Tunnel-优选"
                fi
                _build_cf_tunnel_vless_uri "$uuid" "$_ep" "$CF_TUNNEL_DOMAIN" "$path_xt" "$cf_ech_qs" "$_rem"
                _idx=$((_idx + 1))
            done
        fi
    fi
    if declare -F vision_build_share_uri >/dev/null; then
        vision_build_share_uri "$ip" "$no_ech" 2>/dev/null || true
    fi
    local hy2_uri=""
    if declare -F hy2_build_share_uri >/dev/null 2>&1; then
        hy2_uri=$(hy2_build_share_uri "$ip" 2>/dev/null || true)
    fi
    if [ -n "$hy2_uri" ]; then
        if [ "$no_ech" = "1" ]; then
            hy2_uri=$(printf '%s\n' "$hy2_uri" | sed -E 's/\?ech=[^&#]*&/?/; s/\?ech=[^&#]*(#|$)/\1/; s/&ech=[^&#]*//g')
        fi
        echo "$hy2_uri"
    fi
    return 0
}

show_sub() {
    local fmt="" no_ech=0 _arg
    for _arg in "$@"; do
        case "$_arg" in
            "") ;;
            --no-ech|--no-cf-ech|no-ech)
                no_ech=1
                ;;
            raw|--raw|plain)
                fmt="raw"
                ;;
            base64|b64|--b64|-q)
                fmt="base64"
                ;;
            info|show)
                fmt="info"
                ;;
            help|-h|--help)
                echo "用法: xm sub [base64|raw] [--no-ech]"
                return 0
                ;;
            *)
                echo "用法: xm sub [base64|raw] [--no-ech]"
                return 1
                ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}" >&2
        return 1
    fi
    local uris count b64
    if ! uris=$(collect_share_uris "$no_ech") || [ -z "$uris" ]; then
        echo -e "${RED}❌ 未能从 $CONFIG 提取有效节点分享链接！${PLAIN}" >&2
        return 1
    fi
    b64=$(printf '%s\n' "$uris" | base64 | tr -d ' \r\n')
    case "$fmt" in
        raw)
            printf '%s\n' "$uris"
            return 0
            ;;
        base64)
            printf '%s\n' "$b64"
            return 0
            ;;
        ""|info)
            count=$(printf '%s\n' "$uris" | grep -c . || echo 0)
            local ech_badge=""
            [ "$no_ech" -eq 1 ] && ech_badge=" | 已剥离 &ech= (兼容 Clash.Meta/Mihomo)"
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "${GREEN}      Xray 全节点聚合订阅导出 (共 ${count} 个活跃节点${ech_badge})      ${PLAIN}"
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "${CYAN}[1] 原始节点链接列表 (每行一条):${PLAIN}"
            echo -e "${YELLOW}${uris}${PLAIN}"
            echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
            echo -e "${CYAN}[2] 一键聚合 Base64 订阅串 (整段复制后在客户端粘贴即可一次导入全部节点):${PLAIN}"
            echo -e "${GREEN}${b64}${PLAIN}"
            echo -e "${BLUE}====================================================================${PLAIN}"
            echo -e "💡 纯文本输出参数: ${CYAN}xm sub base64 [--no-ech]${PLAIN} | ${CYAN}xm sub raw [--no-ech]${PLAIN}"
            return 0
            ;;
    esac
}

_core_etc_dir() {
    if [ -n "${XM_ETC_DIR:-}" ]; then
        printf '%s' "$XM_ETC_DIR"
    elif [ -n "${CONFIG:-}" ] && [ "$CONFIG" != "/etc/xray/config.json" ]; then
        dirname "$CONFIG"
    else
        printf '/etc/xray'
    fi
}

_core_stopped_flag() {
    printf '%s' "${XM_STOPPED_FLAG:-$(_core_etc_dir)/.stopped}"
}

_core_maint_lock_file() {
    printf '%s' "${XM_MAINT_LOCK_FILE:-$(_core_etc_dir)/.cf_maint.lock}"
}

_core_xray_log_path() {
    if [ -n "${XRAY_LOG_FILE:-}" ]; then
        printf '%s' "$XRAY_LOG_FILE"
    elif [ -n "${XM_LOG_DIR:-}" ]; then
        printf '%s/xray.log' "$XM_LOG_DIR"
    else
        printf '/var/log/xray.log'
    fi
}

_core_openrc_xray_init_path() {
    if [ -n "${XRAY_OPENRC_INIT:-}" ]; then
        printf '%s' "$XRAY_OPENRC_INIT"
    elif [ -n "${XM_INITD_DIR:-}" ]; then
        printf '%s/xray' "$XM_INITD_DIR"
    else
        printf '/etc/init.d/xray'
    fi
}

_core_openrc_cloudflared_init_path() {
    if [ -n "${CLOUDFLARED_OPENRC_INIT:-}" ]; then
        printf '%s' "$CLOUDFLARED_OPENRC_INIT"
    elif [ -n "${XM_INITD_DIR:-}" ]; then
        printf '%s/cloudflared' "$XM_INITD_DIR"
    else
        printf '/etc/init.d/cloudflared'
    fi
}

_core_has_openrc_xray() {
    local init_f
    init_f=$(_core_openrc_xray_init_path)
    [ -x "$init_f" ] && command -v rc-service >/dev/null 2>&1
}

_core_has_openrc_cloudflared() {
    local init_f
    init_f=$(_core_openrc_cloudflared_init_path)
    [ -x "$init_f" ] && command -v rc-service >/dev/null 2>&1 && grep -qF '/etc/xray/tunnel.env' "$init_f" 2>/dev/null
}

_core_is_xray_running_non_systemd() {
    if is_proc_alive xray; then
        return 0
    fi
    if _core_has_openrc_xray && rc-service xray status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

_rotate_xray_log_file() {
    local log_file="${1:-$(_core_xray_log_path)}" log_sz=0
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || true
    if [ -f "$log_file" ]; then
        log_sz=$(wc -c < "$log_file" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        if [[ "$log_sz" =~ ^[0-9]+$ ]] && [ "$log_sz" -gt 2097152 ]; then
            local tmp_log
            tmp_log=$(umask 077 && mktemp "${log_file}.XXXXXX" 2>/dev/null || true)
            if [ -n "$tmp_log" ]; then
                tail -c 524288 "$log_file" > "$tmp_log" 2>/dev/null || true
                chmod 600 "$tmp_log" 2>/dev/null || true
                mv -f "$tmp_log" "$log_file" 2>/dev/null || rm -f "$tmp_log"
            fi
        fi
    else
        ( umask 077 && : > "$log_file" ) 2>/dev/null || true
    fi
    chmod 600 "$log_file" 2>/dev/null || true
}

start_xray_container() {
    local log_file
    log_file=$(_core_xray_log_path)
    _rotate_xray_log_file "$log_file"
    if _core_has_openrc_xray; then
        if rc-service xray start >/dev/null 2>&1; then
            chmod 600 "$log_file" 2>/dev/null || true
            return 0
        fi
    fi
    if ! is_proc_alive xray; then
        ( umask 077 && XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" nohup "$XRAY_BIN" run -c "$CONFIG" </dev/null >>"$log_file" 2>&1 & )
    fi
    chmod 600 "$log_file" 2>/dev/null || true
}

write_xray_unit_local() {
    local unit="${1:-${XRAY_SYSTEMD_UNIT:-${XM_SYSTEMD_DIR:+${XM_SYSTEMD_DIR}/xray.service}}}"
    [ -z "$unit" ] && unit="/etc/systemd/system/xray.service"
    local xray_bin="${XRAY_UNIT_BIN:-/usr/local/bin/xray}"
    local cfg_path="${XRAY_UNIT_CONFIG:-/etc/xray/config.json}"
    local asset_dir="${XRAY_UNIT_ASSET_DIR:-/usr/local/share/xray}"
    local warp_dep="" tmp_unit=""

    if [ -f "$CONFIG" ] && grep -q '"socks-warp"' "$CONFIG" 2>/dev/null; then
        warp_dep=" warp-svc.service"
    elif [ ! -f "$CONFIG" ] && [ -f "$unit" ] && grep -q 'warp-svc\.service' "$unit" 2>/dev/null; then
        warp_dep=" warp-svc.service"
    fi

    mkdir -p "$(dirname "$unit")" 2>/dev/null || return 1
    tmp_unit=$(mktemp "${unit}.XXXXXX" 2>/dev/null) || return 1
    cat > "$tmp_unit" << SERVICE
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
StartLimitIntervalSec=0
After=network-online.target nss-lookup.target${warp_dep}
Wants=network-online.target${warp_dep}

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
Environment="XRAY_LOCATION_ASSET=${asset_dir}"
ExecStartPre=${xray_bin} run -test -config ${cfg_path}
ExecStart=${xray_bin} run -config ${cfg_path}
Restart=always
RestartSec=3s
RestartPreventExitStatus=23
TimeoutStopSec=10s
LimitNPROC=65535
LimitNOFILE=524288
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
SERVICE
    chmod 644 "$tmp_unit" 2>/dev/null || true
    mv -f "$tmp_unit" "$unit" 2>/dev/null || { rm -f "$tmp_unit" 2>/dev/null || true; return 1; }
    return 0
}

_sync_systemd_xray_unit() {
    local unit="${XRAY_SYSTEMD_UNIT:-${XM_SYSTEMD_DIR:+${XM_SYSTEMD_DIR}/xray.service}}"
    [ -z "$unit" ] && unit="/etc/systemd/system/xray.service"
    local need_sync=0
    if [ -f "$unit" ]; then
        grep -qE '^[[:space:]]*StartLimitIntervalSec=0([[:space:]]|$)' "$unit" 2>/dev/null || need_sync=1
        grep -qE '^[[:space:]]*OOMScoreAdjust=-500([[:space:]]|$)' "$unit" 2>/dev/null || need_sync=1
        grep -qE '^[[:space:]]*ExecStartPre=' "$unit" 2>/dev/null || need_sync=1
        grep -qE '^[[:space:]]*Restart=always([[:space:]]|$)' "$unit" 2>/dev/null || need_sync=1
        grep -qE '^[[:space:]]*LimitNOFILE=524288([[:space:]]|$)' "$unit" 2>/dev/null || need_sync=1
        if [ -f "$CONFIG" ]; then
            if grep -q '"socks-warp"' "$CONFIG" 2>/dev/null; then
                grep -q 'warp-svc\.service' "$unit" 2>/dev/null || need_sync=1
            else
                grep -q 'warp-svc\.service' "$unit" 2>/dev/null && need_sync=1
            fi
        fi
    elif [ -n "${XRAY_SYSTEMD_UNIT:-}${XM_SYSTEMD_DIR:-}" ]; then
        need_sync=1
    fi

    if [ "$need_sync" -eq 1 ]; then
        if write_xray_unit_local "$unit"; then
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

ensure_tunnel_env_file() {
    if [ -n "$TUNNEL_TOKEN" ] && [ ! -f "$TUNNEL_ENV" ]; then
        mkdir -p "$(dirname "$TUNNEL_ENV")"
        local tmp_env
        tmp_env=$(umask 077 && mktemp "${TUNNEL_ENV}.XXXXXX") || return 1
        ( umask 077 && printf 'TUNNEL_TOKEN=%s\n' "$TUNNEL_TOKEN" > "$tmp_env" )
        chmod 600 "$tmp_env" 2>/dev/null || true
        mv -f "$tmp_env" "$TUNNEL_ENV"
    elif [ -f "$TUNNEL_ENV" ]; then
        chmod 600 "$TUNNEL_ENV" 2>/dev/null || true
    fi
}

start_cloudflared_container() {
    ensure_tunnel_env_file
    local tok="" proto ip_ver mport="${CF_METRICS_PORT:-43121}" log_file="/var/log/cloudflared.log" log_sz=0
    tok=$(_extract_tunnel_env_token "$TUNNEL_ENV")
    [ -z "$tok" ] && tok="${TUNNEL_TOKEN:-}"
    [ -n "$tok" ] || return 1
    [[ "$tok" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1

    proto=$(_cf_core_effective_proto)
    ip_ver=$(_cf_core_effective_ip_ver)
    [[ "$mport" =~ ^[0-9]+$ ]] && [ "$mport" -ge 1 ] && [ "$mport" -le 65535 ] || mport="43121"

    mkdir -p /var/log 2>/dev/null || true
    if [ -f "$log_file" ]; then
        log_sz=$(wc -c < "$log_file" 2>/dev/null || echo 0)
        if [[ "$log_sz" =~ ^[0-9]+$ ]] && [ "$log_sz" -gt 2097152 ]; then
            local tmp_log
            tmp_log=$(umask 077 && mktemp "${log_file}.XXXXXX" 2>/dev/null || true)
            if [ -n "$tmp_log" ]; then
                tail -c 524288 "$log_file" > "$tmp_log" 2>/dev/null || true
                chmod 600 "$tmp_log" 2>/dev/null || true
                mv -f "$tmp_log" "$log_file" 2>/dev/null || rm -f "$tmp_log"
            fi
        fi
    else
        ( umask 077 && : > "$log_file" ) 2>/dev/null || true
    fi
    chmod 600 "$log_file" 2>/dev/null || true

    if _core_has_openrc_cloudflared; then
        rc-service cloudflared restart >/dev/null 2>&1 && return 0
    fi

    env TUNNEL_TOKEN="$tok" nohup "$CF_BIN" tunnel --no-autoupdate \
        --edge-ip-version "$ip_ver" --protocol "$proto" \
        --grace-period 4s --metrics "127.0.0.1:${mport}" \
        --loglevel info run </dev/null >>"$log_file" 2>&1 &
}

_sync_and_run_systemd_cloudflared() {
    local act="${1:-restart}"
    ensure_tunnel_env_file
    local unit="/etc/systemd/system/cloudflared.service"
    local eff_proto eff_ipv eff_mport="${CF_METRICS_PORT:-43121}" need_sync=0
    eff_proto=$(_cf_core_effective_proto)
    eff_ipv=$(_cf_core_effective_ip_ver)
    [[ "$eff_mport" =~ ^[0-9]+$ ]] || eff_mport="43121"

    if [ ! -f "$unit" ]; then
        need_sync=1
    elif _cf_core_is_managed_unit; then
        grep -qE -- "--protocol[=[:space:]]+${eff_proto}([[:space:]]|$)" "$unit" 2>/dev/null || need_sync=1
        grep -qE -- "--edge-ip-version[=[:space:]]+${eff_ipv}([[:space:]]|$)" "$unit" 2>/dev/null || need_sync=1
        grep -qE -- "--metrics[=[:space:]]+127\.0\.0\.1:${eff_mport}([[:space:]]|$)" "$unit" 2>/dev/null || need_sync=1
    fi
    if [ "$need_sync" -eq 1 ] && declare -F write_cloudflared_unit_local >/dev/null 2>&1; then
        if [ ! -f "$unit" ] || _cf_core_is_managed_unit; then
            write_cloudflared_unit_local "$eff_proto"
            systemctl daemon-reload
        fi
    fi

    systemctl reset-failed cloudflared >/dev/null 2>&1 || true
    if ! systemctl "$act" --no-block cloudflared 2>/dev/null; then
        return 1
    fi
    local _i _st=""
    for _i in $(seq 1 12); do
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${eff_mport}/ready" >/dev/null 2>&1 || \
           systemctl is-active --quiet cloudflared 2>/dev/null; then
            return 0
        fi
        _st=$(systemctl show -p ActiveState --value cloudflared 2>/dev/null || true)
        if [ "$_i" -ge 3 ] && { [ "$_st" = "failed" ] || [ "$_st" = "inactive" ]; }; then
            return 1
        fi
        sleep 0.5
    done
    systemctl is-active --quiet cloudflared 2>/dev/null
}

stop_proc_graceful() {
    local proc_name="$1" i
    if [ "$proc_name" = "xray" ] && _core_has_openrc_xray; then
        rc-service xray stop >/dev/null 2>&1 || true
    elif [ "$proc_name" = "cloudflared" ] && _core_has_openrc_cloudflared; then
        rc-service cloudflared stop >/dev/null 2>&1 || true
    fi
    pkill -x "$proc_name" 2>/dev/null || true
    for i in $(seq 1 25); do
        is_proc_alive "$proc_name" || return 0
        sleep 0.2
    done
    pkill -9 -x "$proc_name" 2>/dev/null || true
    sleep 0.2
}

_core_ensure_hy2_hop_live() {
    if declare -F hy2_ensure_hop_rules_live >/dev/null 2>&1; then
        hy2_ensure_hop_rules_live || true
    elif [ -f "${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}" ] && [ -x "${HY2_HOP_SCRIPT:-/etc/xray/hy2_hop_apply.sh}" ]; then
        if grep -qE '^HY2_HOP_ENABLED=["'\'']?1' "${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}" 2>/dev/null; then
            "${HY2_HOP_SCRIPT:-/etc/xray/hy2_hop_apply.sh}" start >/dev/null 2>&1 || true
        fi
    fi
}

_core_show_hy2_hop_status() {
    local hop_conf="${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}" hop_en="" hop_rg="" hop_tg=""
    if declare -F hy2_load_hop_meta >/dev/null 2>&1; then
        hy2_load_hop_meta 2>/dev/null || true
        hop_en="${HY2_HOP_ENABLED:-0}"
        hop_rg="${HY2_HOP_RANGE:-}"
        hop_tg="${HY2_HOP_TARGET:-}"
    elif [ -f "$hop_conf" ]; then
        hop_en=$(grep -E '^HY2_HOP_ENABLED=' "$hop_conf" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        hop_rg=$(grep -E '^HY2_HOP_RANGE=' "$hop_conf" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        hop_tg=$(grep -E '^HY2_HOP_TARGET=' "$hop_conf" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    [ "$hop_en" = "1" ] || return 0

    echo -e "\n${CYAN}>>> Hysteria2 端口跳跃内核转发状态:${PLAIN}"
    local is_live=0
    if declare -F hy2_is_hop_rule_live >/dev/null 2>&1; then
        hy2_is_hop_rule_live && is_live=1
    else
        if { command -v nft >/dev/null 2>&1 && nft list table inet xray_hy2_hop >/dev/null 2>&1; } || \
           { command -v iptables >/dev/null 2>&1 && iptables -t nat -S XRAY_HY2_HOP 2>/dev/null | grep -q 'REDIRECT'; } || \
           { command -v ip6tables >/dev/null 2>&1 && ip6tables -t nat -S XRAY_HY2_HOP 2>/dev/null | grep -q 'REDIRECT'; }; then
            is_live=1
        fi
    fi
    if [ "$is_live" -eq 1 ]; then
        echo -e "  ${GREEN}✅ 内核 NAT 转发已生效${PLAIN} (${CYAN}${hop_rg:-20000-20999}/udp -> ${hop_tg:-hy2}/udp${PLAIN})"
    else
        echo -e "  ${RED}⚠️ 跳跃规则未生效！${PLAIN}(内核 NAT 规则缺失，可执行 ${GREEN}xm restart${PLAIN} 或 ${GREEN}xm hy2${PLAIN} 自动修复)"
    fi
}

start_xray() {
    case "${1:-}" in
        help|-h|--help) echo "用法: xm start"; return 0 ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        if _core_is_only_warp_mode; then
            local _cli
            _cli=$(command -v warp-cli || true)
            is_systemd && systemctl start warp-svc 2>/dev/null || true
            if [ -n "$_cli" ]; then
                "$_cli" --accept-tos mode proxy >/dev/null 2>&1 || "$_cli" --accept-tos set-mode proxy >/dev/null 2>&1 || true
                "$_cli" --accept-tos connect >/dev/null 2>&1 || true
            fi
            echo -e "${GREEN}✅ 当前为仅安装 WARP 模式，已启动 WARP 本地 SOCKS5 代理服务！${PLAIN}"
            return 0
        fi
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，无法启动 Xray！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ]; then
        echo -e "${RED}❌ 未找到可执行的 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi
    load_tunnel_meta
    rm -f "$(_core_stopped_flag)" /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        _sync_systemd_xray_unit
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl start xray; then
            echo -e "${RED}❌ Xray 服务启动失败！${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        sleep 1
        if ! systemctl is-active --quiet xray; then
            echo -e "${RED}❌ Xray 服务未能保持运行状态，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active; then
            if ! _sync_and_run_systemd_cloudflared start; then
                echo -e "${YELLOW}⚠️ Xray 已启动，但 cloudflared 隧道尚未就绪或启动异常，最近日志：${PLAIN}"
                journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
            fi
        fi
    else
        local xlog used_openrc=0
        xlog=$(_core_xray_log_path)
        _rotate_xray_log_file "$xlog"
        if _core_has_openrc_xray && rc-service xray start >/dev/null 2>&1; then
            used_openrc=1
        else
            start_xray_container
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared; then
            start_cloudflared_container
        fi
        if [ "$used_openrc" -eq 1 ]; then
            sleep 0.2
        else
            sleep 1
        fi
        if ! _core_is_xray_running_non_systemd; then
            if [ "$used_openrc" -eq 1 ]; then
                start_xray_container
                sleep 0.5
            fi
        fi
        if ! _core_is_xray_running_non_systemd; then
            echo -e "${RED}❌ Xray 进程启动失败，最近日志：${PLAIN}"
            tail -n 10 "$xlog" 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared && ! { _core_has_openrc_cloudflared && rc-service cloudflared status >/dev/null 2>&1; }; then
            echo -e "${YELLOW}⚠️ Xray 已启动，但 cloudflared 进程未运行，最近日志：${PLAIN}"
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi
    _core_ensure_hy2_hop_live
    echo -e "${GREEN}✅ 服务已启动！${PLAIN}"
}

stop_xray() {
    case "${1:-}" in
        help|-h|--help) echo "用法: xm stop"; return 0 ;;
    esac
    if _core_is_only_warp_mode; then
        local _cli
        _cli=$(command -v warp-cli || true)
        [ -n "$_cli" ] && "$_cli" --accept-tos disconnect >/dev/null 2>&1 || true
        echo -e "${YELLOW}⏸️ 当前为仅安装 WARP 模式，已断开 WARP 代理连接！${PLAIN}"
        return 0
    fi
    load_tunnel_meta
    if is_systemd; then
        systemctl stop xray 2>/dev/null || true
        if is_tunnel_active || _cf_core_is_managed_unit; then
            systemctl stop cloudflared 2>/dev/null || true
        fi
    else
        local sflag
        sflag=$(_core_stopped_flag)
        mkdir -p "$(dirname "$sflag")" 2>/dev/null || true
        : > "$sflag" 2>/dev/null || true
        if [ "$sflag" != "/etc/xray/.stopped" ] && [ -d /etc/xray ] && [ -w /etc/xray ]; then
            : > /etc/xray/.stopped 2>/dev/null || true
        fi
        stop_proc_graceful xray
        if is_tunnel_active || [ -f "$TUNNEL_CONF" ] || [ -f "$TUNNEL_ENV" ]; then
            stop_proc_graceful cloudflared
        fi
    fi
    echo -e "${YELLOW}⏸️ 服务已停止！${PLAIN}"
}

restart_xray_only() {
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，无法重载 Xray！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ]; then
        echo -e "${RED}❌ 未找到可执行的 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 配置语法测试失败，请勿重启，请先检查配置！${PLAIN}"
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" || true
        return 1
    fi
    rm -f "$(_core_stopped_flag)" /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        _sync_systemd_xray_unit
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl restart xray || ! { sleep 1; systemctl is-active --quiet xray; }; then
            echo -e "${RED}❌ Xray 服务重启失败，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
    else
        local xlog
        xlog=$(_core_xray_log_path)
        _rotate_xray_log_file "$xlog"
        if _core_has_openrc_xray && rc-service xray restart >/dev/null 2>&1; then
            sleep 0.2
            if ! _core_is_xray_running_non_systemd; then
                stop_proc_graceful xray
                start_xray_container
                sleep 0.5
            fi
        else
            stop_proc_graceful xray
            start_xray_container
            sleep 1
        fi
        if ! _core_is_xray_running_non_systemd; then
            echo -e "${RED}❌ Xray 进程重启失败，最近日志：${PLAIN}"
            tail -n 10 "$xlog" 2>/dev/null || true
            return 1
        fi
    fi
    _core_ensure_hy2_hop_live
    echo -e "${GREEN}✅ Xray 服务已成功重载！${PLAIN}"
}

restart_xray() {
    case "${1:-}" in
        help|-h|--help) echo "用法: xm restart"; return 0 ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        if _core_is_only_warp_mode; then
            local _cli
            _cli=$(command -v warp-cli || true)
            is_systemd && systemctl restart warp-svc 2>/dev/null || true
            if [ -n "$_cli" ]; then
                local _wi
                for _wi in $(seq 1 10); do
                    "$_cli" --accept-tos status >/dev/null 2>&1 && break
                    sleep 0.5
                done
                "$_cli" --accept-tos mode proxy >/dev/null 2>&1 || "$_cli" --accept-tos set-mode proxy >/dev/null 2>&1 || true
                "$_cli" --accept-tos connect >/dev/null 2>&1 || true
            fi
            echo -e "${GREEN}✅ 当前为仅安装 WARP 模式，已重启 WARP 本地代理服务！${PLAIN}"
            return 0
        fi
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，无法重启 Xray！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ]; then
        echo -e "${RED}❌ 未找到可执行的 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 配置语法测试失败，请勿重启，请先检查配置！${PLAIN}"
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" || true
        return 1
    fi
    load_tunnel_meta
    rm -f "$(_core_stopped_flag)" /etc/xray/.stopped 2>/dev/null || true
    if is_systemd; then
        _sync_systemd_xray_unit
        systemctl reset-failed xray >/dev/null 2>&1 || true
        if ! systemctl restart xray || ! { sleep 1; systemctl is-active --quiet xray; }; then
            echo -e "${RED}❌ Xray 服务重启失败，最近日志：${PLAIN}"
            journalctl -u xray -n 10 --no-pager 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active; then
            if ! _sync_and_run_systemd_cloudflared restart; then
                echo -e "${YELLOW}⚠️ Xray 已重启，但 cloudflared 隧道重启异常或尚未就绪，最近日志：${PLAIN}"
                journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
            fi
        fi
    else
        local mlock xlog used_openrc=0
        mlock=$(_core_maint_lock_file)
        xlog=$(_core_xray_log_path)
        mkdir -p "$(dirname "$mlock")" 2>/dev/null || true
        printf '%s\n' "$$" > "$mlock" 2>/dev/null || true
        _rotate_xray_log_file "$xlog"
        if _core_has_openrc_xray && rc-service xray restart >/dev/null 2>&1; then
            used_openrc=1
            if is_tunnel_active || [ -f "$TUNNEL_CONF" ] || [ -f "$TUNNEL_ENV" ]; then
                stop_proc_graceful cloudflared
            fi
        else
            stop_proc_graceful xray
            if is_tunnel_active || [ -f "$TUNNEL_CONF" ] || [ -f "$TUNNEL_ENV" ]; then
                stop_proc_graceful cloudflared
            fi
            start_xray_container
        fi
        if is_tunnel_active; then
            start_cloudflared_container
        fi
        rm -f "$mlock" /etc/xray/.cf_maint.lock 2>/dev/null || true
        if [ "$used_openrc" -eq 1 ]; then
            sleep 0.2
            if ! _core_is_xray_running_non_systemd; then
                stop_proc_graceful xray
                start_xray_container
                sleep 0.5
            fi
        else
            sleep 1
        fi
        if ! _core_is_xray_running_non_systemd; then
            echo -e "${RED}❌ Xray 进程重启失败，最近日志：${PLAIN}"
            tail -n 10 "$xlog" 2>/dev/null || true
            return 1
        fi
        if is_tunnel_active && ! is_proc_alive cloudflared && ! { _core_has_openrc_cloudflared && rc-service cloudflared status >/dev/null 2>&1; }; then
            echo -e "${YELLOW}⚠️ Xray 已重启，但 cloudflared 进程未运行，最近日志：${PLAIN}"
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
        fi
    fi
    _core_ensure_hy2_hop_live
    echo -e "${GREEN}✅ 服务已成功重启！${PLAIN}"
}

status_xray() {
    case "${1:-}" in
        help|-h|--help) echo "用法: xm status"; return 0 ;;
    esac
    if _core_is_only_warp_mode; then
        echo -e "${CYAN}>>> 当前为仅安装 WARP 模式，正在查看 WARP 服务状态:${PLAIN}"
        is_systemd && systemctl status warp-svc --no-pager 2>/dev/null || true
        warp-cli --accept-tos status 2>/dev/null || true
        return 0
    fi
    load_tunnel_meta
    if is_systemd; then
        echo -e "${CYAN}>>> Xray 服务状态 (Systemd):${PLAIN}"
        systemctl status xray --no-pager || true
        if is_tunnel_active; then
            echo -e "\n${CYAN}>>> Cloudflare Tunnel 状态 (Systemd):${PLAIN}"
            systemctl status cloudflared --no-pager || true
            if ! systemctl is-active --quiet cloudflared 2>/dev/null; then
                echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
            fi
        fi
        _core_show_hy2_hop_status
    elif _core_has_openrc_xray; then
        echo -e "${CYAN}>>> Xray 服务状态 (OpenRC):${PLAIN}"
        rc-service xray status || true
        local live_x live_cf
        live_x=$(list_live_procs xray)
        [ -n "$live_x" ] && echo "$live_x"
        if is_tunnel_active; then
            echo -e "\n${CYAN}>>> Cloudflare Tunnel 状态 (OpenRC):${PLAIN}"
            if _core_has_openrc_cloudflared; then
                rc-service cloudflared status || true
            fi
            live_cf=$(list_live_procs cloudflared)
            if [ -n "$live_cf" ]; then
                echo "$live_cf"
            elif ! { _core_has_openrc_cloudflared && rc-service cloudflared status >/dev/null 2>&1; }; then
                echo "cloudflared 未运行"
                if [ -s /var/log/cloudflared.log ]; then
                    echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                    tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
                fi
            fi
        fi
        echo -e "\n${CYAN}>>> 本地监听端口:${PLAIN}"
        if command -v ss >/dev/null 2>&1; then
            ss -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        elif command -v netstat >/dev/null 2>&1; then
            netstat -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        else
            echo "未检测到 ss / netstat 工具（跳过端口展示）"
        fi
        _core_show_hy2_hop_status
    else
        echo -e "${CYAN}>>> 进程运行状态 (容器环境):${PLAIN}"
        local live_x live_cf
        live_x=$(list_live_procs xray)
        [ -n "$live_x" ] && echo "$live_x" || echo "xray 未运行"
        if is_tunnel_active; then
            live_cf=$(list_live_procs cloudflared)
            if [ -n "$live_cf" ]; then
                echo "$live_cf"
            else
                echo "cloudflared 未运行"
                if [ -s /var/log/cloudflared.log ]; then
                    echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                    tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
                fi
            fi
        fi
        echo -e "\n${CYAN}>>> 本地监听端口:${PLAIN}"
        if command -v ss >/dev/null 2>&1; then
            ss -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        elif command -v netstat >/dev/null 2>&1; then
            netstat -tulnp 2>/dev/null | grep -E 'xray|cloudflared' || true
        else
            echo "未检测到 ss / netstat 工具（跳过端口展示）"
        fi
        _core_show_hy2_hop_status
    fi
}

_follow_log_safe_int() {
    local _prev_int
    _prev_int=$(trap -p INT 2>/dev/null || true)
    trap ':' INT
    ( trap ':' INT; "$@" ) || true
    if [ -n "$_prev_int" ]; then
        eval "$_prev_int"
    else
        trap - INT
    fi
}

show_log() {
    local target="${1:-}"
    load_tunnel_meta

    case "$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')" in
        help|-h|--help)
            echo "用法: xm log [xray|tunnel]"
            return 0
            ;;
        "" ) ;;
        xray|x|1) target="xray" ;;
        tunnel|cf|cloudflared|2) target="tunnel" ;;
        *)
            echo "用法: xm log [xray|tunnel]"
            return 1
            ;;
    esac

    if [ -z "$target" ]; then
        if is_tunnel_active; then
            local log_choice=""
            echo -e "请选择要查看的日志："
            echo -e " 1) Xray 运行日志"
            echo -e " 2) Cloudflare 隧道日志"
            read_tty -r -p "请输入选项 [1-2, 默认 1]: " log_choice || return 0
            if [ "$log_choice" = "2" ]; then
                target="tunnel"
            else
                target="xray"
            fi
        else
            target="xray"
        fi
    fi

    if [ "$target" = "tunnel" ]; then
        if ! is_tunnel_active && ! _cf_core_is_managed_unit && [ ! -f /var/log/cloudflared.log ]; then
            echo -e "${YELLOW}⚠️ 当前尚未开启 Cloudflare Tunnel 隧道服务！${PLAIN}"
            return 1
        fi
        echo -e "${CYAN}>>> 查看 Cloudflare 隧道日志 (按 Ctrl+C 退出实时追踪)...${PLAIN}"
        if is_systemd; then
            _follow_log_safe_int journalctl -u cloudflared -f -n 50
        elif [ -f /var/log/cloudflared.log ]; then
            _follow_log_safe_int tail -n 50 -f /var/log/cloudflared.log
        else
            echo "未找到日志文件 /var/log/cloudflared.log"
        fi
        return 0
    fi

    if _core_is_only_warp_mode && [ "$target" != "tunnel" ]; then
        echo -e "${CYAN}>>> 当前为仅安装 WARP 模式，正在查看 warp-svc 服务日志 (按 Ctrl+C 退出)...${PLAIN}"
        if is_systemd; then
            _follow_log_safe_int journalctl -u warp-svc -f -n 50
        else
            echo "当前环境无 systemd journalctl 日志，可执行 xm warp status 查看状态。"
        fi
        return 0
    fi

    local cur_level="error"
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        cur_level=$(jq -r '.log.loglevel // "error"' "$CONFIG" 2>/dev/null | tr -d '\r' || echo "error")
    fi
    [ "$cur_level" = "error" ] && echo -e "${YELLOW}💡 当前 Xray 日志级别为 error（仅记录报错）；如需看连接记录，可先运行 xm loglevel info。${PLAIN}"

    local xlog
    xlog=$(_core_xray_log_path)
    echo -e "${CYAN}>>> 查看 Xray 运行日志 (按 Ctrl+C 退出实时追踪)...${PLAIN}"
    if is_systemd; then
        _follow_log_safe_int journalctl -u xray -f -n 50
    elif [ -f "$xlog" ]; then
        _follow_log_safe_int tail -n 50 -f "$xlog"
    else
        echo "未找到日志文件 ${xlog}"
    fi
}

# Serialize the entire read/modify/write cycle. A nested writer shares the outer lock.
xm_config_locked() (
    if [ "${_xm_locked_config:-}" = "$CONFIG" ]; then
        "$@"
        return $?
    fi
    local _xm_locked_config="$CONFIG" lock="${CONFIG}.lock" fd
    if command -v flock >/dev/null 2>&1; then
        exec {fd}>"$lock" || return 1
        flock -n "$fd" || { echo "配置正在更新，请稍后重试" >&2; return 1; }
        # Do not let a restarted daemon inherit the lock.
        (exec {fd}>&-; "$@")
    else
        mkdir "$lock.d" 2>/dev/null || { echo "配置正在更新，请稍后重试 ($lock.d)" >&2; return 1; }
        trap 'rmdir "$lock.d" 2>/dev/null || true' EXIT
        "$@"
    fi
)

# Publish on the same filesystem, and retain the previous file through the restart.
# Callers perform their own validation before invoking this helper.
xm_commit_config() (
    local candidate="$1" dir active=0
    [ -s "$candidate" ] && [ -s "$CONFIG" ] || return 1
    dir=$(mktemp -d "$(dirname "$CONFIG")/.xm-change.XXXXXX") || return 1
    trap 'rm -rf -- "$dir"' EXIT
    _core_was_xray_running && active=1
    cp -p "$CONFIG" "$dir/previous" &&
        install -m 600 "$candidate" "$dir/new" &&
        mv -f "$dir/new" "$CONFIG" || { echo "配置写入失败" >&2; return 1; }
    if [ "$active" = 1 ] && ! restart_xray_only; then
        if ! mv -f "$dir/previous" "$CONFIG"; then
            trap - EXIT
            echo "回滚失败，备份保存在 $dir/previous" >&2
            return 1
        fi
        echo "重启失败，已恢复原配置" >&2
        restart_xray_only || echo "原服务未恢复，请执行 xm status 检查" >&2
        return 1
    fi
)


_core_was_xray_running() {
    if is_systemd; then
        systemctl is-active --quiet xray 2>/dev/null
        return $?
    fi
    [ -f "$(_core_stopped_flag)" ] && return 1
    _core_is_xray_running_non_systemd
}

set_loglevel() { xm_config_locked set_loglevel_locked "$@"; }

set_loglevel_locked() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm loglevel [error|warning|info|debug|none]"
            return 0
            ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG（如为仅安装 WARP 模式则无需配置 Xray 日志级别）！${PLAIN}"
        return 1
    fi
    local target="${1:-}"
    if [ -z "$target" ]; then
        read_tty -r -p "请输入目标日志级别 (error / warning / info / debug，回车取消): " target || return 0
        target=$(printf '%s' "$target" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
        if [ -z "$target" ] || [ "$target" = "0" ] || [ "$target" = "q" ]; then
            echo -e "${YELLOW}操作已取消。${PLAIN}"
            return 0
        fi
    else
        target=$(printf '%s' "$target" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
    fi
    case "$target" in
        error|warning|info|debug|none) ;;
        *) echo -e "${RED}❌ 无效日志级别: ${target}${PLAIN}"; return 1 ;;
    esac

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if command -v jq >/dev/null 2>&1; then
        jq --arg lvl "$target" '.log = (.log // {}) | .log.loglevel = $lvl | if ($lvl == "error" or $lvl == "none") then .log.access = "none" else del(.log.access) end' "$CONFIG" > "$tmp_cfg"
    else
        sed -E "s/\"loglevel\"[[:space:]]*:[[:space:]]*\"[^\"]+\"/\"loglevel\": \"${target}\"/" "$CONFIG" > "$tmp_cfg"
    fi
    if [ ! -x "$XRAY_BIN" ] || XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
        rm -rf "$tmp_dir"
        echo -e "${GREEN}✅ 日志级别已切换为: ${target}${PLAIN}"
    else
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 切换日志级别失败！${PLAIN}"
        return 1
    fi
}

generate_random_uuid() {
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

reset_uuid() { xm_config_locked reset_uuid_locked "$@"; }

reset_uuid_locked() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm uuid [自定义UUID]"
            return 0
            ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG（如为仅安装 WARP 模式则无需配置 VLESS UUID）！${PLAIN}"
        return 1
    fi
    local old_uuid old_lower new_uuid="" input="" mode_desc="" confirm=""
    old_uuid=$(get_inbound_field "" "uuid")
    if [ -z "$old_uuid" ]; then
        echo -e "${RED}❌ 未能从 $CONFIG 解析到现有 UUID，已取消操作以防破坏配置！${PLAIN}"
        return 1
    fi
    old_lower=$(echo "$old_uuid" | tr '[:upper:]' '[:lower:]')

    if [ -n "${1:-}" ]; then
        if ! new_uuid=$(normalize_uuid_input "$1"); then
            echo -e "${RED}❌ UUID 格式无效: ${1}${PLAIN}"
            echo -e "${YELLOW}💡 示例: xm uuid 6cde9526-5069-4cab-8cf8-672f78a559c6${PLAIN}"
            return 1
        fi
        if [ "$new_uuid" = "$old_lower" ]; then
            echo -e "${YELLOW}ℹ️ 当前 UUID 已是 ${new_uuid}，无需更换。${PLAIN}"
            return 0
        fi
        mode_desc="命令行指定"
        confirm="y"
        echo -e "当前 UUID : ${YELLOW}$old_uuid${PLAIN}"
        echo -e "新 UUID   : ${GREEN}$new_uuid${PLAIN} (${mode_desc})"
    else
        echo -e "当前 UUID : ${YELLOW}$old_uuid${PLAIN}"
        while true; do
            input=""
            if ! read_tty -r -p "请输入自定义 UUID [直接回车随机生成新 UUID，输入 q 取消]: " input; then
                echo -e "${YELLOW}操作已取消。${PLAIN}"
                return 0
            fi
            input=$(echo "$input" | tr -d ' \t\r\n')
            case "$input" in
                q|Q)
                    echo -e "${YELLOW}操作已取消。${PLAIN}"
                    return 0
                    ;;
                "")
                    new_uuid=$(generate_random_uuid)
                    mode_desc="随机新建"
                    break
                    ;;
                *)
                    if new_uuid=$(normalize_uuid_input "$input"); then
                        mode_desc="自定义输入"
                        break
                    fi
                    echo -e "${RED}❌ UUID 格式无效（需标准 36 位格式，如 6cde9526-5069-4cab-8cf8-672f78a559c6），请重新输入！${PLAIN}"
                    ;;
            esac
        done
        if [ "$new_uuid" = "$old_lower" ]; then
            echo -e "${YELLOW}ℹ️ 输入的 UUID 与当前相同 (${new_uuid})，无需更换。${PLAIN}"
            return 0
        fi
        echo -e "目标 UUID : ${GREEN}$new_uuid${PLAIN} (${mode_desc})"
        read_tty -r -p "确认更换 UUID 并自动更新配置与路径？(y/n): " confirm || confirm="n"
    fi

    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        local tmp_dir tmp_cfg
        tmp_dir=$(mktemp -d)
        tmp_cfg="${tmp_dir}/config.json"
        if command -v jq >/dev/null 2>&1; then
            jq --arg old_l "$old_lower" --arg new "$new_uuid" '
                (.inbounds // []) |= map(
                    if (.protocol // "") == "vless" then
                        (if (.settings.clients? | type) == "array" then
                            .settings.clients |= map(if has("id") then .id = $new else . end)
                         else . end)
                        | (if (.streamSettings.xhttpSettings.path? | type) == "string" then
                            .streamSettings.xhttpSettings.path |= gsub($old_l; $new; "i")
                         else . end)
                    else . end
                )
            ' "$CONFIG" > "$tmp_cfg"
        elif [ "$old_lower" != "$old_uuid" ]; then
            sed -e "s/${old_uuid}/${new_uuid}/g" -e "s/${old_lower}/${new_uuid}/g" "$CONFIG" > "$tmp_cfg"
        else
            sed "s/${old_uuid}/${new_uuid}/g" "$CONFIG" > "$tmp_cfg"
        fi
        if [ -x "$XRAY_BIN" ] && ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ 新配置校验失败，已回滚！${PLAIN}"
            return 1
        fi
        xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
        rm -rf "$tmp_dir"
        echo -e "${GREEN}✅ UUID 更换成功！新节点信息如下：${PLAIN}"
        show_info
    else
        echo -e "${YELLOW}操作已取消。${PLAIN}"
    fi
}
