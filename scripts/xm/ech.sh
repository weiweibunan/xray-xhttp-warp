#!/bin/bash
# xm 模块: TLS ECH (Encrypted Client Hello) 密钥对、优选配置与双栈穿透测试

# ==============================================================================
# TLS ECH (Encrypted Client Hello) 独立开关与管理模块
#   1) direct : 直连 XHTTP / Vision 节点服务端 (xhttp-cdn-443-in / xhttp-direct-in + xhttp-h3-in) echServerKeys
#   2) vision : 默认跟随直连，也可独立开关和轮换
#   3) hy2    : Hysteria2 节点服务端 (hysteria2-in) 独立 echServerKeys
#   4) cdn    : 优选节点客户端 ECH 订阅参数 (/etc/xray/ech.conf，不改动服务端)
# ==============================================================================

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${ECH_CONF:=/etc/xray/ech.conf}"
: "${ECH_DEFAULT_OUTER_SNI:=cloudflare-ech.com}"
: "${ECH_DEFAULT_CF_CONFIG:=cloudflare-ech.com+https://dns.alidns.com/dns-query}"

ech_uri_encode() {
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

ech_extract_public_name() {
    local cfg_b64="${1:-}"
    [ -n "$cfg_b64" ] || return 1
    printf '%s' "$cfg_b64" | base64 -d 2>/dev/null | od -An -vtu1 2>/dev/null | awk '
        {
            for (i = 1; i <= NF; i++) {
                b[++n] = $i + 0
            }
        }
        END {
            if (n < 12) exit 1
            idx = 10
            if (idx + 1 > n) exit 1
            pk_len = b[idx] * 256 + b[idx + 1]
            idx += 2 + pk_len
            if (idx + 1 > n) exit 1
            cs_len = b[idx] * 256 + b[idx + 1]
            idx += 2 + cs_len
            idx += 1
            if (idx > n) exit 1
            pn_len = b[idx]
            idx += 1
            if (pn_len <= 0 || idx + pn_len - 1 > n) exit 1
            out = ""
            for (k = 0; k < pn_len; k++) {
                c = b[idx + k]
                if (c < 32 || c > 126) exit 1
                out = out sprintf("%c", c)
            }
            print out
        }
    '
}

ech_get_inbound_keys() {
    local tag="$1"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.echServerKeys // empty' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 || true
}

_ech_resolve_direct_tcp_tag() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo "xhttp-cdn-443-in"; return 0; }
    local found=""
    found=$(jq -r '(.inbounds // [])[] | select(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in") | .tag' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 || true)
    echo "${found:-xhttp-cdn-443-in}"
}

ech_derive_config_list() {
    local server_keys="${1:-}"
    [ -n "$server_keys" ] || return 1
    local raw="" cfg=""
    if [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1; then
        raw=$("$XRAY_BIN" tls ech -i "$server_keys" 2>/dev/null || true)
        cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
        if [ -n "$cfg" ]; then
            echo "$cfg"
            return 0
        fi
    fi
    # 纯二进制无内核兜底：Xray echServerKeys 结构为 [2B sk_len][sk_bytes][ECHConfigList]
    local skip_pos=""
    skip_pos=$(printf '%s' "$server_keys" | base64 -d 2>/dev/null | LC_ALL=C od -An -vtu1 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[++n] = $i + 0 }
        END {
            if (n < 46) exit 1
            sk_len = b[1] * 256 + b[2]
            off = 2 + sk_len
            if (sk_len <= 0 || off + 12 > n) exit 1
            list_len = b[off + 1] * 256 + b[off + 2]
            if (off + 2 + list_len != n) exit 1
            if (b[off + 3] != 254 || b[off + 4] != 13) exit 1
            print off + 1
        }
    ' || true)
    if [[ "$skip_pos" =~ ^[0-9]+$ ]] && [ "$skip_pos" -gt 2 ]; then
        cfg=$(printf '%s' "$server_keys" | base64 -d 2>/dev/null | tail -c "+${skip_pos}" | base64 | tr -d ' \r\n')
        if [ -n "$cfg" ]; then
            echo "$cfg"
            return 0
        fi
    fi
    return 1
}

ech_validate_outer_sni() {
    local sni="$1"
    sni=$(printf '%s' "$sni" | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
    if [[ ! "$sni" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        return 1
    fi
    printf '%s\n' "$sni"
}

ech_generate_pair() {
    local req_sni="${1:-$ECH_DEFAULT_OUTER_SNI}"
    local outer_sni
    if ! outer_sni=$(ech_validate_outer_sni "$req_sni"); then
        echo -e "${RED}❌ 外层公开 SNI 域名格式无效 (${req_sni})，请提供合法域名（如 cloudflare-ech.com）！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; then
        echo -e "${RED}❌ 未找到 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi
    local raw cfg keys
    raw=$("$XRAY_BIN" tls ech --serverName "$outer_sni" 2>&1 || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    keys=$(printf '%s\n' "$raw" | awk '/^ECH server keys:/{f=2;next} f==2 && NF{print; exit}' | tr -d ' \r\n')
    if [ -z "$cfg" ] || [ -z "$keys" ]; then
        echo -e "${RED}❌ 生成 ECH 密钥失败（当前 Xray 版本可能不支持 'xray tls ech'，可执行 xm update-core 升级内核）！${PLAIN}"
        [ -n "$raw" ] && echo "$raw"
        return 1
    fi
    _ECH_GEN_SNI="$outer_sni"
    _ECH_GEN_CFG="$cfg"
    _ECH_GEN_KEYS="$keys"
    return 0
}

# 生成保持相同外层 SNI (默认 cloudflare-ech.com) 但拥有不同 X25519 HPKE 公钥的错误 ECHConfigList (用于 RFC 9849 HPKE 负向密码学拦截测试)
ech_generate_wrong_config_list() {
    local active_cfg="${1:-}" req_sni="${2:-$ECH_DEFAULT_OUTER_SNI}" outer_sni="" _try
    outer_sni=$(ech_validate_outer_sni "$req_sni" 2>/dev/null || echo "cloudflare-ech.com")
    if [ -x "$XRAY_BIN" ] || command -v "$XRAY_BIN" >/dev/null 2>&1; then
        for _try in 1 2 3; do
            if ech_generate_pair "$outer_sni" >/dev/null 2>&1 && [ -n "${_ECH_GEN_CFG:-}" ] && [ "$_ECH_GEN_CFG" != "$active_cfg" ]; then
                echo "$_ECH_GEN_CFG"
                return 0
            fi
        done
    fi
    # 无 Xray 二进制时的单元测试兜底：构造标准 RFC 9849 (0xfe0d) DHKEM(X25519) 错公钥 ECHConfigList
    local rand_bytes hex_stream wrong_b64=""
    rand_bytes=$(head -c 33 /dev/urandom 2>/dev/null | LC_ALL=C od -An -vtu1 2>/dev/null | tr '\n' ' ' || true)
    hex_stream=$(LC_ALL=C awk -v sni="$outer_sni" -v rb="$rand_bytes" '
        BEGIN {
            nr = split(rb, r, " ")
            cid = (nr >= 1 ? ((r[1] + 17) % 256) : 77)
            for (i = 1; i <= 32; i++) {
                pk[i] = (nr >= i + 1 ? (r[i + 1] + 0) : ((i * 37 + 91) % 256))
            }
            pk[1] = int(pk[1] / 8) * 8
            pk[32] = (pk[32] % 64) + 64
            pn_len = length(sni)
            # cipher_suites: HKDF-SHA256(0x0001)+AES-128-GCM(0x0001), HKDF-SHA256(0x0001)+ChaCha20Poly1305(0x0003) (8 bytes)
            body_len = 1 + 2 + 2 + 32 + 2 + 8 + 1 + 1 + pn_len + 2
            total_len = 4 + body_len
            out[++k] = int(total_len / 256); out[++k] = total_len % 256
            out[++k] = 254; out[++k] = 13
            out[++k] = int(body_len / 256); out[++k] = body_len % 256
            out[++k] = cid
            out[++k] = 0; out[++k] = 32
            out[++k] = 0; out[++k] = 32
            for (i = 1; i <= 32; i++) out[++k] = pk[i]
            out[++k] = 0; out[++k] = 8
            out[++k] = 0; out[++k] = 1; out[++k] = 0; out[++k] = 1
            out[++k] = 0; out[++k] = 1; out[++k] = 0; out[++k] = 3
            out[++k] = 0
            out[++k] = pn_len
            for (i = 1; i <= pn_len; i++) {
                ch = substr(sni, i, 1)
                idx = index("abcdefghijklmnopqrstuvwxyz0123456789.-", ch)
                if (idx >= 1 && idx <= 26) c = 96 + idx
                else if (idx >= 27 && idx <= 36) c = 48 + (idx - 27)
                else if (ch == ".") c = 46
                else c = 45
                out[++k] = c
            }
            out[++k] = 0; out[++k] = 0
            for (i = 1; i <= k; i++) printf "\\x%02x", out[i]
        }
    ')
    if [ -n "$hex_stream" ]; then
        wrong_b64=$(printf '%b' "$hex_stream" | base64 | tr -d ' \r\n')
        if [ -n "$wrong_b64" ] && [ "$wrong_b64" != "$active_cfg" ]; then
            echo "$wrong_b64"
            return 0
        fi
    fi
    return 1
}

ech_is_direct_enabled() {
    [ -n "$(ech_get_inbound_keys "$(_ech_resolve_direct_tcp_tag)")" ] || [ -n "$(ech_get_inbound_keys "xhttp-h3-in")" ]
}

ech_is_hy2_enabled() {
    [ -n "$(ech_get_inbound_keys "hysteria2-in")" ]
}

ech_apply_inbound_keys() { xm_config_locked ech_apply_inbound_keys_locked "$@"; }

ech_apply_inbound_keys_locked() {
    local mode="$1" action="$2" outer_sni="${3:-$ECH_DEFAULT_OUTER_SNI}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 当前系统缺少 jq，无法更新 ECH 配置！${PLAIN}"; return 1; }
    load_tunnel_meta

    load_ech_meta
    local tags_json="" mode_label=""
    case "$mode" in
        direct)
            if [ "$TUNNEL_MODE" = "1" ]; then
                echo -e "${YELLOW}ℹ️  当前处于容器/CF 隧道穿透模式（无公网直连 TLS 入站），请使用优选节点 ECH 开关 (xm ech cdn on)。${PLAIN}"
                return 1
            fi
            if ! jq -e '(.inbounds // []) | any(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in" or .tag == "xhttp-h3-in")' "$CONFIG" >/dev/null 2>&1; then
                echo -e "${RED}❌ 未检测到直连 XHTTP 入站 (xhttp-cdn-443-in / xhttp-h3-in)！${PLAIN}"
                return 1
            fi
            tags_json='["xhttp-cdn-443-in", "xhttp-direct-in", "xhttp-h3-in", "vision-in"]'
            mode_label="直连 XHTTP + Vision"
            if [ "$VISION_ECH_MODE" != follow ]; then
                tags_json='["xhttp-cdn-443-in","xhttp-direct-in","xhttp-h3-in"]'
                mode_label="直连 XHTTP"
            fi
            ;;
        vision)
            if [ "$TUNNEL_MODE" = 1 ] || ! jq -e 'any(.inbounds[]?; .tag=="vision-in" and .streamSettings.security=="tls")' "$CONFIG" >/dev/null; then
                echo "无 Vision TLS 入站，请先在原生模式执行 xm vision enable" >&2
                return 1
            fi
            tags_json='["vision-in"]'
            mode_label="TCP Vision"
            ;;
        hy2)
            if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                if [ "$action" != "on" ]; then
                    load_ech_meta
                    HY2_ECH_DISABLED="1"
                    save_ech_meta || return 1
                    echo -e "${GREEN}✅ 当前尚未开启 Hysteria2 节点，已预设关闭 Hysteria2 TLS ECH（后续开启 Hy2 时将保持关闭）。${PLAIN}"
                    return 0
                fi
                echo -e "${YELLOW}⚠️ 当前尚未开启 Hysteria2 节点，请先执行 ${CYAN}xm hy2 enable${YELLOW} 开启节点后再开启 ECH！${PLAIN}"
                return 1
            fi
            tags_json='["hysteria2-in"]'
            mode_label="Hysteria2 独立节点"
            if [ "$action" = "on" ]; then
                local hy2_obfs
                hy2_obfs=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | (.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
                [ -n "$hy2_obfs" ] && echo -e "${CYAN}ℹ️  提示: 当前 Hysteria2 已开启 Salamander UDP 混淆（全局报文加密），ECH 仍会正常挂载到内层 TLS 握手。${PLAIN}"
            fi
            ;;
        *)
            echo -e "${RED}❌ 未知目标类型: ${mode}${PLAIN}"
            return 1
            ;;
    esac

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"

    if [ "$action" = follow ]; then
        jq --arg tcp "$(_ech_resolve_direct_tcp_tag)" '
            (first(.inbounds[] | select(.tag==$tcp) | .streamSettings.tlsSettings.echServerKeys) // "") as $k
            | (.inbounds[] | select(.tag=="vision-in").streamSettings.tlsSettings) |=
              (if $k=="" then del(.echServerKeys) else .echServerKeys=$k end)
        ' "$CONFIG" > "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    elif [ "$action" = "on" ]; then
        ech_generate_pair "$outer_sni" || { rm -rf "$tmp_dir"; return 1; }
        jq --argjson tags "$tags_json" --arg k "$_ECH_GEN_KEYS" '
            .inbounds |= map(
                if (.tag as $t | $tags | index($t)) and ((.streamSettings.security // "") == "tls") then
                    .streamSettings.tlsSettings.echServerKeys = $k
                else
                    .
                end
            )
        ' "$CONFIG" > "$tmp_cfg"
    else
        jq --argjson tags "$tags_json" '
            .inbounds |= map(
                if (.tag as $t | $tags | index($t)) and (.streamSettings.tlsSettings? != null) then
                    .streamSettings.tlsSettings |= del(.echServerKeys)
                else
                    .
                end
            )
        ' "$CONFIG" > "$tmp_cfg"
    fi

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        rm -rf "$tmp_dir"
        if echo "$err_out" | grep -qiE 'ech|unknown field'; then
            echo -e "${YELLOW}⚠️ 当前 Xray 内核校验 ECH 配置失败（需 Xray 新版内核），请先执行 xm update-core 升级内核：${PLAIN}"
        else
            echo -e "${RED}❌ Xray 配置校验失败，已保留原配置：${PLAIN}"
        fi
        echo "$err_out"
        return 1
    fi

    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"
    load_ech_meta
    if [ "$mode" = "direct" ]; then
        [ "$action" = "on" ] && DIRECT_ECH_DISABLED="0" || DIRECT_ECH_DISABLED="1"
    elif [ "$mode" = vision ]; then
        VISION_ECH_MODE="$action"
    elif [ "$mode" = "hy2" ]; then
        [ "$action" = "on" ] && HY2_ECH_DISABLED="0" || HY2_ECH_DISABLED="1"
    fi
    save_ech_meta || return 1

    if [ "$action" = follow ]; then
        echo "Vision ECH 已恢复跟随 XHTTP，请更新订阅"
    elif [ "$action" = "on" ]; then
        echo -e "${GREEN}✅ 已开启 ${mode_label} TLS ECH（外层公开 SNI: ${_ECH_GEN_SNI}，非 ECH 连接仍向下兼容）！${PLAIN}"
        echo -e "  客户端 ECHConfigList: ${CYAN}${_ECH_GEN_CFG}${PLAIN}"
        local _chk_cert="" _chk_sni=""
        if [ "$mode" = "hy2" ]; then
            _chk_cert=$(_ech_get_inbound_field_safe "hysteria2-in" "cert")
        else
            _chk_cert=$(_ech_get_inbound_field_safe "$(_ech_resolve_direct_tcp_tag)" "cert")
        fi
        if [ -n "$_chk_cert" ] && [ -f "$_chk_cert" ]; then
            _chk_sni=$(_ech_extract_sni_safe "$_chk_cert")
            if [[ "$_chk_sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_chk_sni" == *:* ]]; then
                echo -e "  ${YELLOW}ℹ️ 提示: 当前入站使用裸 IP 证书 (${_chk_sni})，RFC 6066 不支持裸 IP 内层 SNI；服务端保持兼容，签发域名证书后分享链接将自动附带 &ech=。${PLAIN}"
            fi
        fi
    else
        echo -e "${GREEN}✅ 已关闭 ${mode_label} TLS ECH（节点已恢复普通 TLS 握手）！${PLAIN}"
    fi
}

ech_validate_client_cfg() {
    local val="$1"
    val=$(printf '%s' "$val" | tr -d ' \t\r\n"'\''')
    [ -n "$val" ] || return 1
    if [[ "$val" =~ ^[^[:space:]\"\'#]+$ ]]; then
        if [[ "$val" == *"://"* ]]; then
            local url_part="${val#*+}"
            if [[ "$url_part" =~ ^(https|http|udp|h2c):// ]]; then
                printf '%s\n' "$val"
                return 0
            fi
            return 1
        elif printf '%s' "$val" | base64 -d >/dev/null 2>&1; then
            printf '%s\n' "$val"
            return 0
        fi
    fi
    return 1
}

ech_set_cdn() { xm_config_locked _ech_set_cdn_locked "$@"; }

_ech_set_cdn_locked() {
    local action="${1:-}" custom="${2:-}"
    load_ech_meta

    case "$action" in
        on|enable)
            if [ -n "$custom" ]; then
                local norm_cfg
                if ! norm_cfg=$(ech_validate_client_cfg "$custom"); then
                    echo -e "${RED}❌ 无效的优选节点 ECH 参数 (${custom})，示例: cloudflare-ech.com+https://dns.alidns.com/dns-query${PLAIN}"
                    return 1
                fi
                CF_ECH_CONFIG="$norm_cfg"
            fi
            CF_ECH_ENABLED="1"
            save_ech_meta || return 1
            echo -e "${GREEN}✅ 已开启优选节点客户端 ECH 订阅参数（不改动服务端 config.json）：${PLAIN}"
            echo -e "  当前参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            echo -e "  提示    : 执行 ${CYAN}xm info${PLAIN} 获取带 &ech= 参数的最新优选节点链接。"
            ;;
        off|disable)
            CF_ECH_ENABLED="0"
            save_ech_meta || return 1
            echo -e "${GREEN}✅ 已关闭优选节点客户端 ECH 订阅参数（xm info 将不再附带 &ech=）。${PLAIN}"
            ;;
        set|""|config)
            echo -e "${BLUE}--------------------------------------------------${PLAIN}"
            echo -e "当前优选客户端 ECH 参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            echo -e "请选择优选节点的 ECH DoH 查询配置："
            echo -e "  ${GREEN}1.${PLAIN} cloudflare-ech.com+https://dns.alidns.com/dns-query ${CYAN}[阿里 DoH，国内推荐]${PLAIN}"
            echo -e "  ${GREEN}2.${PLAIN} cloudflare-ech.com+https://223.5.5.5/dns-query     ${CYAN}[阿里 IP DoH，免本地 DNS]${PLAIN}"
            echo -e "  ${GREEN}3.${PLAIN} cloudflare-ech.com+https://doh.pub/dns-query       ${CYAN}[腾讯 DNSPod DoH]${PLAIN}"
            echo -e "  ${GREEN}4.${PLAIN} cloudflare-ech.com+https://1.1.1.1/dns-query       ${CYAN}[Cloudflare 官方，海外适用]${PLAIN}"
            echo -e "  ${GREEN}5.${PLAIN} 手动输入自定义 ECH 配置（如其他 DoH 或固定 Base64）"
            echo -e "  ${GREEN}0.${PLAIN} 取消"
            local c="" chosen=""
            read_tty -r -p "请选择 [0-5，默认 1]: " c || return 0
            c=$(echo "$c" | tr -d ' \t\r\n')
            [ -z "$c" ] && c="1"
            case "$c" in
                1) chosen="cloudflare-ech.com+https://dns.alidns.com/dns-query" ;;
                2) chosen="cloudflare-ech.com+https://223.5.5.5/dns-query" ;;
                3) chosen="cloudflare-ech.com+https://doh.pub/dns-query" ;;
                4) chosen="cloudflare-ech.com+https://1.1.1.1/dns-query" ;;
                5)
                    local raw_in=""
                    read_tty -r -p "请输入完整 echConfigList 参数: " raw_in || return 0
                    if ! chosen=$(ech_validate_client_cfg "$raw_in"); then
                        echo -e "${RED}❌ 参数格式无效！${PLAIN}"
                        return 1
                    fi
                    ;;
                0) return 0 ;;
                *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
            esac
            CF_ECH_CONFIG="$chosen"
            CF_ECH_ENABLED="1"
            save_ech_meta || return 1
            echo -e "${GREEN}✅ 已保存并开启优选节点 ECH 参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            ;;
        *)
            echo "用法: xm ech cdn <on|off|set> [自定义echConfigList]"
            return 1
            ;;
    esac
}

ech_show_status() {
    load_tunnel_meta
    load_ech_meta

    local tcp_tag tcp_k h3_k hy2_k has_hy2=0 cert_file="" ip_only=0
    local tcp_c="" h3_c="" hy2_c="" tcp_outer="" h3_outer="" hy2_outer=""
    tcp_tag=$(_ech_resolve_direct_tcp_tag)
    tcp_k=$(ech_get_inbound_keys "$tcp_tag")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")
    cert_file=$(_ech_get_inbound_field_safe "$tcp_tag" cert 2>/dev/null || true)
    if [ -f "$cert_file" ] && declare -F _system_cert_has_dns_san >/dev/null &&
        openssl x509 -in "$cert_file" -noout >/dev/null 2>&1 && ! _system_cert_has_dns_san "$cert_file"; then
        ip_only=1
    fi
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        has_hy2=1
    fi

    [ -n "$tcp_k" ] && tcp_c=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
    if [ -n "$h3_k" ]; then
        if [ "$h3_k" = "$tcp_k" ] && [ -n "$tcp_c" ]; then
            h3_c="$tcp_c"
        else
            h3_c=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
        fi
    fi
    [ -n "$hy2_k" ] && hy2_c=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)

    [ -n "$tcp_c" ] && tcp_outer=$(ech_extract_public_name "$tcp_c" 2>/dev/null || true)
    [ -n "$h3_c" ] && h3_outer=$(ech_extract_public_name "$h3_c" 2>/dev/null || true)
    [ -n "$hy2_c" ] && hy2_outer=$(ech_extract_public_name "$hy2_c" 2>/dev/null || true)

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}         TLS ECH (加密 SNI) 状态面板        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"

    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "  1. 直连 XHTTP (TCP/H3) : ${CYAN}不适用 (当前为 CF 隧道穿透模式)${PLAIN}"
    elif [ "$ip_only" = 1 ]; then
        echo "  1. 直连 XHTTP (TCP+H3) : ECH 不适用（无域名证书）"
    elif [ -n "$tcp_c" ] && [ -n "$h3_c" ]; then
        if [ "$tcp_k" = "$h3_k" ]; then
            echo -e "  1. 直连 XHTTP (TCP+H3) : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${tcp_outer:-未知}${PLAIN})"
            echo -e "     ECHConfigList       : ${CYAN}${tcp_c}${PLAIN}"
        else
            echo -e "  1. 直连 XHTTP (TCP+H3) : ${GREEN}已开启 (TCP 与 H3 使用独立密钥)${PLAIN}"
            echo -e "     TCP 外层 / Config   : ${CYAN}${tcp_outer:-未知}${PLAIN} | ${tcp_c}"
            echo -e "     H3  外层 / Config   : ${CYAN}${h3_outer:-未知}${PLAIN} | ${h3_c}"
        fi
    elif [ -n "$tcp_c" ] || [ -n "$h3_c" ]; then
        local part_c="${tcp_c:-$h3_c}" part_o="${tcp_outer:-$h3_outer}"
        echo -e "  1. 直连 XHTTP (部分)   : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${part_o:-未知}${PLAIN})"
        echo -e "     ECHConfigList       : ${CYAN}${part_c}${PLAIN}"
    else
        echo -e "  1. 直连 XHTTP (TCP+H3) : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech direct on${PLAIN})"
    fi

    local vis_k
    if jq -e 'any(.inbounds[]?; .tag == "vision-in")' "$CONFIG" >/dev/null 2>&1; then
        vis_k=$(ech_get_inbound_keys vision-in)
        if [ "$ip_only" = 1 ]; then
            echo "  2. TCP Vision          : ECH 不适用（无域名证书）"
        elif [ "$VISION_ECH_MODE" = on ] && [ -n "$vis_k" ]; then
            local vis_cfg vis_outer
            vis_cfg=$(ech_derive_config_list "$vis_k" 2>/dev/null || true)
            vis_outer=$(ech_extract_public_name "$vis_cfg" 2>/dev/null || true)
            echo "  2. TCP Vision          : 独立开启（外层 SNI ${vis_outer:-未知}）"
        elif [ "$VISION_ECH_MODE" = off ] && [ -z "$vis_k" ]; then
            echo "  2. TCP Vision          : 独立关闭"
        elif [ "$VISION_ECH_MODE" != follow ] || [ "$vis_k" != "$tcp_k" ]; then
            echo -e "  2. TCP Vision          : ${YELLOW}未同步，请执行 xm doctor --fix${PLAIN}"
        elif [ -n "$vis_k" ]; then
            echo -e "  2. TCP Vision          : ${GREEN}已开启（跟随 XHTTP）${PLAIN}"
        else
            echo "  2. TCP Vision          : 已关闭（跟随 XHTTP）"
        fi
    elif [ "$TUNNEL_MODE" = 1 ]; then
        echo "  2. TCP Vision          : 不适用（纯隧道模式）"
    else
        echo "  2. TCP Vision          : 未启用节点（可在 xm 10 开启）"
    fi

    if [ "$has_hy2" -eq 0 ]; then
        echo -e "  3. Hysteria2 独立开关  : ${CYAN}未开启 Hy2 节点${PLAIN} (先执行 ${CYAN}xm hy2 enable${PLAIN})"
    elif [ "$ip_only" = 1 ]; then
        echo "  3. Hysteria2 独立开关  : ECH 不适用（无域名证书）"
    elif [ -n "$hy2_c" ]; then
        echo -e "  3. Hysteria2 独立开关  : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${hy2_outer:-未知}${PLAIN})"
        echo -e "     Hy2 ECHConfigList   : ${CYAN}${hy2_c}${PLAIN}"
    else
        echo -e "  3. Hysteria2 独立开关  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech hy2 on${PLAIN})"
    fi

    if [ "$CF_ECH_ENABLED" = "1" ]; then
        echo -e "  4. 优选节点客户端订阅  : ${GREEN}已开启${PLAIN} (不改服务端，仅 xm info 自动附带 &ech=)"
        echo -e "     订阅参数            : ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
    else
        echo -e "  4. 优选节点客户端订阅  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech cdn on${PLAIN})"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

_ech_snapshot_tcp_listeners() {
    local proc_net="${XM_PROC_NET_DIR:-/proc/net}"
    if [ -r "${proc_net}/tcp" ] || [ -r "${proc_net}/tcp6" ]; then
        LC_ALL=C awk '
            function hex2dec(h,    i, c, v, n) {
                h = toupper(h); n = 0
                for (i = 1; i <= length(h); i++) {
                    c = substr(h, i, 1)
                    v = index("0123456789ABCDEF", c) - 1
                    if (v >= 0) n = n * 16 + v
                }
                return n
            }
            toupper($4) == "0A" {
                split($2, a, ":")
                if (a[2] != "") printf ":%d \n", hex2dec(a[2])
            }
        ' "${proc_net}/tcp" "${proc_net}/tcp6" 2>/dev/null && return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null || true
        return 0
    fi
    if [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null || true
    fi
}

ech_is_local_tcp_port_bound() {
    local p="${1:-}" hex_p="" proc_net="${XM_PROC_NET_DIR:-/proc/net}"
    [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || return 1
    if [ -r "${proc_net}/tcp" ] || [ -r "${proc_net}/tcp6" ]; then
        hex_p=$(printf '%04X' "$p")
        LC_ALL=C awk -v hp=":${hex_p}$" 'toupper($4) == "0A" && toupper($2) ~ hp {found=1; exit} END{exit !found}' "${proc_net}/tcp" "${proc_net}/tcp6" 2>/dev/null && return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -qE ":${p}([[:space:]]|$)" && return 0
    elif [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | grep -qE ":${p}([[:space:]]|$)" && return 0
    fi
    return 1
}

_ech_is_local_tcp_port_bound() {
    ech_is_local_tcp_port_bound "$@"
}

ech_pick_free_local_port() {
    local used=" ${1:-} " p listen=""
    listen=$(_ech_snapshot_tcp_listeners || true)
    for p in $(seq 43101 43250); do
        [[ "$used" == *" ${p} "* ]] && continue
        if ! printf '%s\n' "$listen" | grep -qE ":${p}([[:space:]]|$)"; then
            echo "$p"
            return 0
        fi
    done
    echo "43199"
}

_ech_detect_loopback_addr() {
    if [ -n "${ECH_TEST_LOOP_ADDR:-}" ]; then
        printf '%s\n' "$ECH_TEST_LOOP_ADDR"
        return 0
    fi
    if command -v ip >/dev/null 2>&1 && ! ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1' && ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; then
        printf '::1\n'
        return 0
    fi
    printf '127.0.0.1\n'
}

_ech_format_host_for_url() {
    local h="${1:-127.0.0.1}"
    if declare -F format_host_for_url >/dev/null 2>&1; then
        format_host_for_url "$h"
        return 0
    fi
    if [[ "$h" == *:* ]] && [[ "$h" != \[*\] ]]; then
        printf '[%s]\n' "$h"
    else
        printf '%s\n' "$h"
    fi
}

_ech_get_inbound_field_safe() {
    local tag="${1:-}" field="${2:-}"
    if declare -F get_inbound_field >/dev/null 2>&1; then
        get_inbound_field "$tag" "$field"
        return 0
    fi
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 0
    case "$field" in
        port) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .port // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
        path) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.xhttpSettings.path // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
        cert) jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$CONFIG" 2>/dev/null | head -n1 ;;
        uuid) jq -r '(.inbounds // [])[] | (.settings.clients // [])[] | .id // empty' "$CONFIG" 2>/dev/null | grep -E '^[0-9a-fA-F-]{36}$' | head -n1 ;;
    esac
}

_ech_extract_sni_safe() {
    local cert_f="${1:-}"
    [ -n "$cert_f" ] && [ -f "$cert_f" ] || return 0
    if declare -F extract_sni_from_cert >/dev/null 2>&1; then
        extract_sni_from_cert "$cert_f"
        return 0
    fi
    command -v openssl >/dev/null 2>&1 || return 0
    local san_raw san_list first_concrete first_any cn
    san_raw=$(openssl x509 -in "$cert_f" -noout -ext subjectAltName 2>/dev/null || true)
    if ! printf '%s\n' "$san_raw" | grep -qE 'DNS:|IP Address:'; then
        san_raw=$(openssl x509 -in "$cert_f" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi
    san_list=$(printf '%s\n' "$san_raw" | tr -d '\r' | grep -oE '(DNS:[^,[:space:]]+|IP Address:[^,[:space:]]+)' | sed -E 's/^(DNS:|IP Address:)//' || true)
    first_concrete=$(printf '%s\n' "$san_list" | grep -v '^\*\.' | head -n1 || true)
    first_any=$(printf '%s\n' "$san_list" | head -n1 || true)
    if [ -n "$first_concrete" ]; then
        echo "$first_concrete"
        return 0
    fi
    cn=$(openssl x509 -in "$cert_f" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \r\n' || true)
    if [ -n "$cn" ] && [[ "$cn" != \*.* ]]; then
        echo "$cn"
        return 0
    fi
    [ -n "$first_any" ] && echo "$first_any"
}

_ech_cert_is_trusted_domain_safe() {
    local cert_f="${1:-}" sni="${2:-}"
    [ -n "$cert_f" ] && [ -f "$cert_f" ] && [ -n "$sni" ] || return 1
    if declare -F hy2_cert_is_trusted_domain >/dev/null 2>&1; then
        hy2_cert_is_trusted_domain "$cert_f" "$sni"
        return $?
    fi
    [[ "$sni" == \*.* ]] && return 1
    [[ "$sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$sni" == *:* ]] && return 1
    command -v openssl >/dev/null 2>&1 || return 1
    local subj iss
    subj=$(openssl x509 -in "$cert_f" -noout -subject 2>/dev/null || true)
    iss=$(openssl x509 -in "$cert_f" -noout -issuer 2>/dev/null || true)
    [ -n "$iss" ] && [ "${subj#*=}" != "${iss#*=}" ]
}

_ech_cert_der_sha256_safe() {
    local cert_f="${1:-}"
    [ -n "$cert_f" ] && [ -f "$cert_f" ] || return 1
    if declare -F cert_compute_der_sha256 >/dev/null 2>&1; then
        cert_compute_der_sha256 "$cert_f"
        return $?
    fi
    command -v openssl >/dev/null 2>&1 || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        openssl x509 -in "$cert_f" -outform DER 2>/dev/null | sha256sum | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        openssl x509 -in "$cert_f" -outform DER 2>/dev/null | shasum -a 256 | awk '{print tolower($1)}'
    else
        openssl x509 -in "$cert_f" -outform DER 2>/dev/null | openssl dgst -sha256 | awk '{print tolower($NF)}'
    fi
}

ech_build_doh_https_query_b64() {
    local domain="$1"
    {
        printf '%b' '\x00\x00\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00'
        local IFS='.' lbl
        for lbl in $domain; do
            printf "\\$(printf '%03o' "${#lbl}")"
            printf '%s' "$lbl"
        done
        printf '%b' '\x00\x00\x41\x00\x01'
    } | base64 | tr -d '=\r\n' | tr '+/' '-_'
}

# 解析 RFC 1035 / RFC 9460 DNS 二进制报文，严格校验:
#   1) QR==1 且 RCODE==0 (拒绝 NXDOMAIN=3 / SERVFAIL=2 / REFUSED=5)
#   2) ANCOUNT >= 1
#   3) Answer 段存在 TYPE==65 (HTTPS RR)、CLASS==1 (IN)、SvcPriority>0 的记录，且 SvcParams 含 Key 5 (0x0005, ech) 非空载荷
ech_verify_doh_wire_response() {
    local resp_file="${1:-}"
    [ -n "$resp_file" ] && [ -s "$resp_file" ] || { echo "empty_file"; return 1; }
    LC_ALL=C od -An -vtu1 "$resp_file" 2>/dev/null | LC_ALL=C awk '
        function skip_name(p,    steps, l) {
            steps = 0
            while (steps < 128) {
                if (p > n) return -1
                l = b[p]
                if (l == 0) return p + 1
                if (l >= 192) {
                    if (p + 1 > n) return -1
                    return p + 2
                }
                if (l > 63) return -1
                p += 1 + l
                steps++
            }
            return -1
        }
        {
            for (i = 1; i <= NF; i++) {
                b[++n] = $i + 0
            }
        }
        END {
            if (n < 12) { print "truncated_header"; exit 1 }
            qr = int(b[3] / 128)
            if (qr != 1) { print "not_response"; exit 1 }
            rcode = b[4] % 16
            if (rcode != 0) { printf "rcode:%d\n", rcode; exit 1 }
            qdcount = b[5] * 256 + b[6]
            ancount = b[7] * 256 + b[8]
            if (ancount < 1) { print "ancount:0"; exit 1 }

            pos = 13
            for (q = 1; q <= qdcount; q++) {
                pos = skip_name(pos)
                if (pos < 0 || pos + 3 > n) { print "truncated_question"; exit 1 }
                pos += 4
            }

            has_https = 0
            has_ech = 0
            ech_bytes = 0
            for (a = 1; a <= ancount; a++) {
                pos = skip_name(pos)
                if (pos < 0 || pos + 9 > n) { print "truncated_rr_header"; exit 1 }
                rtype = b[pos] * 256 + b[pos + 1]
                rclass = b[pos + 2] * 256 + b[pos + 3]
                rdlen = b[pos + 8] * 256 + b[pos + 9]
                rdata_start = pos + 10
                rdata_end = rdata_start + rdlen - 1
                if (rdata_end > n) { print "truncated_rdata"; exit 1 }

                if (rtype == 65 && rclass == 1 && rdlen >= 3) {
                    has_https = 1
                    svc_prio = b[rdata_start] * 256 + b[rdata_start + 1]
                    p2 = skip_name(rdata_start + 2)
                    if (svc_prio > 0 && p2 > 0 && p2 <= rdata_end + 1) {
                        bad_svc = 0
                        while (p2 <= rdata_end) {
                            if (p2 + 3 > rdata_end) { bad_svc = 1; break }
                            skey = b[p2] * 256 + b[p2 + 1]
                            slen = b[p2 + 2] * 256 + b[p2 + 3]
                            sval_start = p2 + 4
                            if (sval_start + slen - 1 > rdata_end) { bad_svc = 1; break }
                            if (skey == 5 && slen >= 2) {
                                has_ech = 1
                                ech_bytes = slen
                            }
                            p2 = sval_start + slen
                        }
                        if (bad_svc) { has_ech = 0 }
                    }
                }
                pos = rdata_end + 1
            }

            if (!has_https) { print "no_https_rr"; exit 1 }
            if (!has_ech) { print "no_ech_svcparam"; exit 1 }
            printf "ok:%d:%d\n", ancount, ech_bytes
            exit 0
        }
    '
}

_ECH_TEST_SPECS=()
_ECH_TEST_FIRST_PORT=0
_ECH_TEST_LAST_PORT=0
_ECH_TEST_LOOP_ADDR="127.0.0.1"

_ech_normalize_test_sni_and_pin() {
    local _cert="${1:-}" _raw_sni="${2:-}"
    _TEST_PIN=""
    _TEST_SNI="$_raw_sni"
    if [[ "$_TEST_SNI" == \*.* ]]; then
        _TEST_SNI="www.${_TEST_SNI#\*.}"
    fi
    if [ -n "$_cert" ] && [ -f "$_cert" ]; then
        if ! _ech_cert_is_trusted_domain_safe "$_cert" "$_raw_sni" || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]] || [ -z "$_TEST_SNI" ]; then
            _TEST_PIN=$(_ech_cert_der_sha256_safe "$_cert" || true)
        fi
    fi
    if [ -z "$_TEST_SNI" ] || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]]; then
        _TEST_SNI="localhost"
    fi
}

# 构建 RFC 9849 HPKE 正向 (echForceQuery:"full") + 无 ECH 向下兼容 + 负向错密钥 (同外层 SNI cloudflare-ech.com + echForceQuery:"full") 沙箱客户端配置
ech_build_test_client_config() {
    local out_cfg="${1:-}" override_wrong_ech="${2:-}" req_loop_addr="${3:-}"
    [ -n "$out_cfg" ] && [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1

    _ECH_TEST_SPECS=()
    _ECH_TEST_FIRST_PORT=0
    _ECH_TEST_LAST_PORT=0
    local loop_addr="$req_loop_addr"
    [ -z "$loop_addr" ] && loop_addr=$(_ech_detect_loopback_addr)
    _ECH_TEST_LOOP_ADDR="$loop_addr"

    local tcp_tag tcp_k h3_k hy2_k uuid vision_k
    tcp_tag=$(_ech_resolve_direct_tcp_tag)
    tcp_k=$(ech_get_inbound_keys "$tcp_tag")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")
    uuid=$(_ech_get_inbound_field_safe "" "uuid")

    vision_k=$(ech_get_inbound_keys vision-in)
    if [ "${4:-}" = vision ]; then
        tcp_k=""; h3_k=""; hy2_k=""
    fi
    if [ -z "$tcp_k$h3_k$hy2_k$vision_k" ]; then
        return 1
    fi

    local inbounds_json="[]" outbounds_json="[]" rules_json="[]" used_ports=""

    if [ -n "$tcp_k" ] && [ -n "$uuid" ]; then
        local tcp_cfg tcp_outer tcp_wrong tcp_cert tcp_sni tcp_pin tcp_port tcp_path tcp_mode p_ok p_compat p_bad
        tcp_cfg=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
        [ -n "$tcp_cfg" ] || return 1
        tcp_outer=$(ech_extract_public_name "$tcp_cfg" 2>/dev/null || echo "$ECH_DEFAULT_OUTER_SNI")
        [ -z "$tcp_outer" ] && tcp_outer="$ECH_DEFAULT_OUTER_SNI"
        if [ -n "$override_wrong_ech" ] && [ "$override_wrong_ech" != "$tcp_cfg" ]; then
            tcp_wrong="$override_wrong_ech"
        else
            tcp_wrong=$(ech_generate_wrong_config_list "$tcp_cfg" "$tcp_outer" 2>/dev/null || true)
        fi
        tcp_cert=$(_ech_get_inbound_field_safe "$tcp_tag" "cert")
        [ -z "$tcp_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && tcp_cert="/etc/xray/cert/cert.crt"
        _ech_normalize_test_sni_and_pin "$tcp_cert" "$(_ech_extract_sni_safe "$tcp_cert")"
        tcp_sni="$_TEST_SNI"; tcp_pin="$_TEST_PIN"
        tcp_port=$(_ech_get_inbound_field_safe "$tcp_tag" "port")
        tcp_path=$(_ech_get_inbound_field_safe "$tcp_tag" "path")
        tcp_mode=$(jq -r --arg t "$tcp_tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.xhttpSettings.mode // "auto"' "$CONFIG" 2>/dev/null | head -n1 || echo "auto")
        [ -z "$tcp_mode" ] && tcp_mode="auto"

        p_ok=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_ok}"
        p_compat=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_compat}"
        [ "$_ECH_TEST_FIRST_PORT" -eq 0 ] && _ECH_TEST_FIRST_PORT="$p_ok"

        inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_ok" '$arr + [{tag:"in-tcp-ech", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
        outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg mode "$tcp_mode" --arg ech "$tcp_cfg" --arg pin "$tcp_pin" '
            $arr + [{tag:"out-tcp-ech", protocol:"vless", settings:{address:$addr, port:$port, id:$uuid, encryption:"none"}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h2","http/1.1"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:$mode, path:$path}}}]
        ')
        rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-ech"], outboundTag:"out-tcp-ech"}]')
        _ECH_TEST_SPECS+=("expect_ok:${p_ok}:直连 XHTTP TCP (${tcp_port:-443}) + HPKE ECH (outer=${tcp_outer})")

        inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_compat" '$arr + [{tag:"in-tcp-noech", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
        outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg mode "$tcp_mode" --arg pin "$tcp_pin" '
            $arr + [{tag:"out-tcp-noech", protocol:"vless", settings:{address:$addr, port:$port, id:$uuid, encryption:"none"}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h2","http/1.1"]} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:$mode, path:$path}}}]
        ')
        rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-noech"], outboundTag:"out-tcp-noech"}]')
        _ECH_TEST_SPECS+=("expect_ok:${p_compat}:直连 XHTTP TCP (${tcp_port:-443}) 无 ECH 向下兼容")

        if [ -n "$tcp_wrong" ]; then
            p_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_bad}"
            inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_bad" '$arr + [{tag:"in-tcp-bad", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
            outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg mode "$tcp_mode" --arg ech "$tcp_wrong" --arg pin "$tcp_pin" '
                $arr + [{tag:"out-tcp-bad", protocol:"vless", settings:{address:$addr, port:$port, id:$uuid, encryption:"none"}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h2","http/1.1"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:$mode, path:$path}}}]
            ')
            rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-bad"], outboundTag:"out-tcp-bad"}]')
            _ECH_TEST_SPECS+=("expect_fail:${p_bad}:直连 XHTTP TCP 错误 HPKE 密钥拦截 (outer=${tcp_outer}, echForceQuery=full)")
        fi
    fi

    if [ -n "$vision_k" ]; then
        local v_cert v_port v_id v_cfg v_outer v_wrong v_case v_p v_ech v_expect v_label
        IFS=$'\t' read -r v_port v_id v_cert < <(jq -r '
            .inbounds[] | select(.tag == "vision-in") |
            [.port, .settings.clients[0].id, .streamSettings.tlsSettings.certificates[0].certificateFile] | @tsv
        ' "$CONFIG" | tr -d '\r') || return 1
        _ech_normalize_test_sni_and_pin "$v_cert" "$(_ech_extract_sni_safe "$v_cert")"
        v_cfg=$(ech_derive_config_list "$vision_k") || return 1
        [ -n "$v_cfg" ] || return 1
        v_outer=$(ech_extract_public_name "$v_cfg" 2>/dev/null || echo "$ECH_DEFAULT_OUTER_SNI")
        v_wrong="$override_wrong_ech"
        if [ -z "$v_wrong" ] || [ "$v_wrong" = "$v_cfg" ]; then
            v_wrong=$(ech_generate_wrong_config_list "$v_cfg" "$v_outer") || return 1
        fi
        [ -n "$v_wrong" ] && [ "$v_wrong" != "$v_cfg" ] || return 1
        for v_case in ech noech bad; do
            v_expect=expect_ok
            case "$v_case" in
                ech) v_ech="$v_cfg"; v_label="ECH (outer=$v_outer)" ;;
                noech) v_ech=""; v_label="无 ECH 向下兼容" ;;
                bad) v_ech="$v_wrong"; v_label="错误 ECH 密钥"; v_expect=expect_fail ;;
            esac
            v_p=$(ech_pick_free_local_port "$used_ports") || return 1
            used_ports+=" $v_p"
            [ "$_ECH_TEST_FIRST_PORT" -eq 0 ] && _ECH_TEST_FIRST_PORT="$v_p"
            inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$v_p" --arg c "$v_case" '
                $arr + [{tag:("in-vision-"+$c), listen:$l, port:$p, protocol:"socks"}]') || return 1
            outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "$v_port" \
                --arg id "$v_id" --arg sni "$_TEST_SNI" --arg pin "$_TEST_PIN" --arg ech "$v_ech" --arg c "$v_case" '
                $arr + [{tag:("out-vision-"+$c), protocol:"vless",
                    settings:{address:$addr, port:$port, id:$id, encryption:"none", flow:"xtls-rprx-vision"},
                    streamSettings:{network:"raw", security:"tls", tlsSettings:(
                        {serverName:$sni, fingerprint:"chrome", minVersion:"1.3"}
                        + (if $ech != "" then {echConfigList:$ech} else {} end)
                        + (if $pin != "" then {pinnedPeerCertSha256:$pin} else {} end))}}]') || return 1
            rules_json=$(jq -cn --argjson arr "$rules_json" --arg c "$v_case" '
                $arr + [{type:"field", inboundTag:[("in-vision-"+$c)], outboundTag:("out-vision-"+$c)}]') || return 1
            _ECH_TEST_SPECS+=("${v_expect}:${v_p}:Vision (${v_port}/tcp) ${v_label}")
        done
    fi

    if [ -n "$h3_k" ] && [ -n "$uuid" ]; then
        local h3_cfg h3_outer h3_wrong h3_cert h3_sni h3_pin h3_port h3_path h3_mode p_h3 p_h3_bad
        h3_cfg=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
        [ -n "$h3_cfg" ] || return 1
        h3_outer=$(ech_extract_public_name "$h3_cfg" 2>/dev/null || echo "$ECH_DEFAULT_OUTER_SNI")
        [ -z "$h3_outer" ] && h3_outer="$ECH_DEFAULT_OUTER_SNI"
        if [ -n "$override_wrong_ech" ] && [ "$override_wrong_ech" != "$h3_cfg" ]; then
            h3_wrong="$override_wrong_ech"
        else
            h3_wrong=$(ech_generate_wrong_config_list "$h3_cfg" "$h3_outer" 2>/dev/null || true)
        fi
        h3_cert=$(_ech_get_inbound_field_safe "xhttp-h3-in" "cert")
        [ -z "$h3_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && h3_cert="/etc/xray/cert/cert.crt"
        _ech_normalize_test_sni_and_pin "$h3_cert" "$(_ech_extract_sni_safe "$h3_cert")"
        h3_sni="$_TEST_SNI"; h3_pin="$_TEST_PIN"
        h3_port=$(_ech_get_inbound_field_safe "xhttp-h3-in" "port")
        h3_path=$(_ech_get_inbound_field_safe "xhttp-h3-in" "path")
        h3_mode=$(jq -r '(.inbounds // [])[] | select(.tag == "xhttp-h3-in") | .streamSettings.xhttpSettings.mode // "auto"' "$CONFIG" 2>/dev/null | head -n1 || echo "auto")
        [ -z "$h3_mode" ] && h3_mode="auto"

        p_h3=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_h3}"
        [ "$_ECH_TEST_FIRST_PORT" -eq 0 ] && _ECH_TEST_FIRST_PORT="$p_h3"

        inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_h3" '$arr + [{tag:"in-h3-ech", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
        outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${h3_port:-443}" --arg uuid "$uuid" --arg sni "$h3_sni" --arg path "$h3_path" --arg mode "$h3_mode" --arg ech "$h3_cfg" --arg pin "$h3_pin" '
            $arr + [{tag:"out-h3-ech", protocol:"vless", settings:{address:$addr, port:$port, id:$uuid, encryption:"none"}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:$mode, path:$path}}}]
        ')
        rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-h3-ech"], outboundTag:"out-h3-ech"}]')
        _ECH_TEST_SPECS+=("expect_ok:${p_h3}:直连 XHTTP H3 (${h3_port:-443}/udp) + HPKE ECH (outer=${h3_outer})")

        if [ -n "$h3_wrong" ]; then
            p_h3_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_h3_bad}"
            inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_h3_bad" '$arr + [{tag:"in-h3-bad", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
            outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${h3_port:-443}" --arg uuid "$uuid" --arg sni "$h3_sni" --arg path "$h3_path" --arg mode "$h3_mode" --arg ech "$h3_wrong" --arg pin "$h3_pin" '
                $arr + [{tag:"out-h3-bad", protocol:"vless", settings:{address:$addr, port:$port, id:$uuid, encryption:"none"}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:$mode, path:$path}}}]
            ')
            rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-h3-bad"], outboundTag:"out-h3-bad"}]')
            _ECH_TEST_SPECS+=("expect_fail:${p_h3_bad}:直连 XHTTP H3 错误 HPKE 密钥拦截 (outer=${h3_outer}, echForceQuery=full)")
        fi
    fi

    if [ -n "$hy2_k" ]; then
        local hy2_json hy2_cfg hy2_outer hy2_wrong hy2_port hy2_auth hy2_cert hy2_sni hy2_pin hy2_obfs hy2_qp hy2_fm_json="{}" p_hy2 p_hy2_bad
        hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
        if [ -n "$hy2_json" ]; then
            hy2_cfg=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)
            [ -n "$hy2_cfg" ] || return 1
            hy2_outer=$(ech_extract_public_name "$hy2_cfg" 2>/dev/null || echo "$ECH_DEFAULT_OUTER_SNI")
            [ -z "$hy2_outer" ] && hy2_outer="$ECH_DEFAULT_OUTER_SNI"
            if [ -n "$override_wrong_ech" ] && [ "$override_wrong_ech" != "$hy2_cfg" ]; then
                hy2_wrong="$override_wrong_ech"
            else
                hy2_wrong=$(ech_generate_wrong_config_list "$hy2_cfg" "$hy2_outer" 2>/dev/null || true)
            fi
            hy2_port=$(printf '%s' "$hy2_json" | jq -r '.port // empty')
            hy2_auth=$(printf '%s' "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty')
            hy2_cert=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
            hy2_obfs=$(printf '%s' "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
            hy2_qp=$(printf '%s' "$hy2_json" | jq -c '.streamSettings.finalmask.quicParams // {"congestion":"bbr","bbrProfile":"standard"}')
            _ech_normalize_test_sni_and_pin "$hy2_cert" "$(_ech_extract_sni_safe "$hy2_cert")"
            hy2_sni="$_TEST_SNI"; hy2_pin="$_TEST_PIN"
            hy2_fm_json=$(jq -cn --argjson qp "$hy2_qp" '{quicParams:$qp}')
            [ -n "$hy2_obfs" ] && hy2_fm_json=$(jq -cn --argjson fm "$hy2_fm_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander", settings:{password:$pw}}]}')

            p_hy2=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2}"
            [ "$_ECH_TEST_FIRST_PORT" -eq 0 ] && _ECH_TEST_FIRST_PORT="$p_hy2"

            inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_hy2" '$arr + [{tag:"in-hy2-ech", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
            outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$hy2_cfg" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                $arr + [{tag:"out-hy2-ech", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
            ')
            rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-ech"], outboundTag:"out-hy2-ech"}]')
            _ECH_TEST_SPECS+=("expect_ok:${p_hy2}:Hysteria2 (${hy2_port:-18443}/udp) + HPKE ECH (outer=${hy2_outer})")

            if [ -n "$hy2_wrong" ]; then
                p_hy2_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2_bad}"
                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --arg l "$loop_addr" --argjson p "$p_hy2_bad" '$arr + [{tag:"in-hy2-bad", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$hy2_wrong" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                    $arr + [{tag:"out-hy2-bad", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech, echForceQuery:"full"} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-bad"], outboundTag:"out-hy2-bad"}]')
                _ECH_TEST_SPECS+=("expect_fail:${p_hy2_bad}:Hysteria2 错误 HPKE 密钥拦截 (outer=${hy2_outer}, echForceQuery=full)")
            fi
        fi
    fi

    [ "${#_ECH_TEST_SPECS[@]}" -gt 0 ] || return 1
    local _last_spec="${_ECH_TEST_SPECS[${#_ECH_TEST_SPECS[@]}-1]}" _last_rest=""
    _last_rest="${_last_spec#*:}"
    _ECH_TEST_LAST_PORT="${_last_rest%%:*}"
    mkdir -p "$(dirname "$out_cfg")"
    (
        umask 077
        jq -cn --argjson inbs "$inbounds_json" --argjson outs "$outbounds_json" --argjson rules "$rules_json" '
            {log:{loglevel:"info"}, inbounds:$inbs, outbounds:$outs, routing:{domainStrategy:"AsIs", rules:$rules}}
        ' > "$out_cfg"
    )
    chmod 600 "$out_cfg" 2>/dev/null || true
    return 0
}

# A response of any HTTP status means the TLS connection got through.
# Inspect only log lines from this probe; generic timeouts are inconclusive.
_ech_check_rejection() {
    local code="$1" log="$2" offset="$3" label="$4"
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then
        echo -e "  ${RED}异常${PLAIN} [$label] 错误密钥仍收到 HTTP $code"
        return 1
    fi
    if [ "$code" = 000 ] && tail -c "+$((offset + 1))" "$log" | grep -Ei 'tls: (server rejected ECH|unrecognized name|encrypted client hello rejected)|ECH (was )?rejected|ECH_REJECTED' >/dev/null; then
        echo -e "  ${GREEN}通过${PLAIN} [$label] 检测到 TLS 拒绝握手"
        return 0
    fi
    echo -e "  ${YELLOW}无法确认${PLAIN} [$label] 缺少 TLS 拒绝记录，请检查网络及沙箱日志"
    return 2
}

ech_test() {
    local build_only="" wrong_override="" scope=""
    while [ $# -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                ech_print_help
                return 0
                ;;
            --vision-only) scope=vision; shift ;;
            --build-only)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --build-only 缺少输出文件路径！${PLAIN}"; return 1; }
                build_only="$2"
                shift 2
                ;;
            --wrong-ech)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --wrong-ech 缺少参数！${PLAIN}"; return 1; }
                wrong_override="$2"
                shift 2
                ;;
            *)
                echo -e "${RED}❌ 未知参数: $1（运行 'xm ech --help' 查看用法）${PLAIN}"
                return 1
                ;;
        esac
    done

    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    if [ -n "$build_only" ]; then
        ech_build_test_client_config "$build_only" "$wrong_override" "" "$scope"
        return $?
    fi

    declare -F load_tunnel_meta >/dev/null 2>&1 && load_tunnel_meta || : "${TUNNEL_MODE:=0}"
    declare -F load_ech_meta >/dev/null 2>&1 && load_ech_meta || { : "${CF_ECH_ENABLED:=0}"; : "${CF_ECH_CONFIG:=$ECH_DEFAULT_CF_CONFIG}"; }

    local tcp_tag tcp_k h3_k hy2_k vision_k any_enabled=0 overall_rc=0
    tcp_tag=$(_ech_resolve_direct_tcp_tag)
    tcp_k=$(ech_get_inbound_keys "$tcp_tag")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")

    vision_k=$(ech_get_inbound_keys vision-in)
    if [ "$scope" = vision ] && [ -z "$vision_k" ]; then
        echo "Vision ECH 未启用"
        return 1
    fi
    if [ -n "$tcp_k$h3_k$hy2_k$vision_k" ] || [ "${CF_ECH_ENABLED:-0}" = "1" ]; then
        any_enabled=1
    fi
    if [ "$any_enabled" -eq 0 ]; then
        echo -e "${YELLOW}ℹ️ 当前 3 个 ECH 开关均未开启，无需测试。请先开启 direct / hy2 / cdn 中任意一项。${PLAIN}"
        return 0
    fi

    if [ -n "$tcp_k$h3_k$hy2_k$vision_k" ]; then
        if [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; then
            echo -e "${RED}❌ 未找到可执行 Xray 内核 ($XRAY_BIN)！${PLAIN}"
            return 1
        fi
        echo -e "${CYAN}>>> 正在启动临时沙箱客户端验证 RFC 9849 HPKE ECH 握手、延迟与错密钥密码学拦截...${PLAIN}"
        (
            set +e
            local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid="" _ech_cleaned=0
            _ech_test_cleanup() {
                [ "$_ech_cleaned" -eq 1 ] && return 0
                _ech_cleaned=1
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
            }
            trap '_ech_test_cleanup; exit 130' INT TERM
            trap '_ech_test_cleanup' EXIT

            tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-ech-test.XXXXXX" 2>/dev/null || mktemp -d)
            tmp_cfg="${tmp_dir}/client.json"
            tmp_log="${tmp_dir}/client.log"

            if ! ech_build_test_client_config "$tmp_cfg" "$wrong_override" "" "$scope"; then
                echo -e "${RED}❌ 沙箱 ECH 测试配置生成失败！${PLAIN}"
                exit 1
            fi

            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$tmp_cfg" >/dev/null 2>&1; then
                echo -e "${RED}❌ 沙箱测试配置校验失败！${PLAIN}"
                XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$tmp_cfg" || true
                exit 1
            fi

            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -config "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            local ready=0 _i can_check_port=0 proc_net="${XM_PROC_NET_DIR:-/proc/net}"
            if [ -r "${proc_net}/tcp" ] || [ -r "${proc_net}/tcp6" ] || command -v ss >/dev/null 2>&1 || { [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; }; then
                can_check_port=1
            fi
            if [ "$can_check_port" -eq 1 ] && [ "$_ECH_TEST_FIRST_PORT" -gt 0 ]; then
                for _i in $(seq 1 25); do
                    kill -0 "$tmp_pid" 2>/dev/null || break
                    if ech_is_local_tcp_port_bound "$_ECH_TEST_FIRST_PORT" && { [ "${_ECH_TEST_LAST_PORT:-0}" -le 0 ] || ech_is_local_tcp_port_bound "$_ECH_TEST_LAST_PORT"; }; then
                        ready=1
                        break
                    fi
                    sleep 0.15
                done
            else
                sleep 0.25
                kill -0 "$tmp_pid" 2>/dev/null && ready=1
            fi
            if [ "$ready" -ne 1 ] && ! kill -0 "$tmp_pid" 2>/dev/null; then
                echo -e "${RED}❌ 沙箱进程启动失败，日志如下：${PLAIN}"
                tail -n 20 "$tmp_log" 2>/dev/null || true
                exit 1
            fi

            local proxy_host probe_url fallback_url active_probe_url
            proxy_host=$(_ech_format_host_for_url "$_ECH_TEST_LOOP_ADDR")
            probe_url="${ECH_TEST_URL:-https://www.cloudflare.com/cdn-cgi/trace}"
            fallback_url="https://1.1.1.1/cdn-cgi/trace"
            if [ "$_ECH_TEST_LOOP_ADDR" = "::1" ] || { command -v ip >/dev/null 2>&1 && ! ip -4 route show default 2>/dev/null | grep -q .; }; then
                fallback_url="https://[2606:4700:4700::1111]/cdn-cgi/trace"
            fi
            active_probe_url="$probe_url"

            local spec expect rest port label res="" code="" t_sec="" rtt_ms="" fail=0
            for spec in "${_ECH_TEST_SPECS[@]}"; do
                expect="${spec%%:*}"
                rest="${spec#*:}"
                port="${rest%%:*}"
                label="${rest#*:}"
                if [ "$expect" = "expect_ok" ]; then
                    res=$(curl -sS --noproxy "" -x "socks5h://${proxy_host}:${port}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$probe_url" 2>/dev/null || true)
                    code="${res%% *}"
                    t_sec="${res#* }"
                    if [ "$code" != "200" ] && [ "$code" != "204" ] && [ -z "${ECH_TEST_URL:-}" ]; then
                        res=$(curl -sS --noproxy "" -x "socks5h://${proxy_host}:${port}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$fallback_url" 2>/dev/null || true)
                        code="${res%% *}"
                        t_sec="${res#* }"
                        if [ "$code" = "200" ] || [ "$code" = "204" ]; then
                            active_probe_url="$fallback_url"
                        fi
                    elif [ "$code" = "200" ] || [ "$code" = "204" ]; then
                        active_probe_url="$probe_url"
                    fi
                    [ -z "$code" ] && code="000"
                    rtt_ms=$(LC_ALL=C awk -v t="${t_sec:-0}" 'BEGIN { printf "%.0f", (t + 0) * 1000 }' 2>/dev/null || echo "?")
                    if [ "$code" = "200" ] || [ "$code" = "204" ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [${label}] (HTTP ${code}, ${rtt_ms}ms)"
                    else
                        echo -e "  ${RED}❌ 失败${PLAIN} [${label}] (HTTP ${code})"
                        fail=1
                    fi
                else
                    local log_offset
                    log_offset=$(wc -c < "$tmp_log") || { fail=1; continue; }
                    res=$(curl -sS --noproxy "" -x "socks5h://${proxy_host}:${port}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 4 --max-time 6 "$active_probe_url" 2>/dev/null || true)
                    code="${res%% *}"
                    _ech_check_rejection "${code:-000}" "$tmp_log" "$log_offset" "$label" || fail=1
                fi
            done
            if [ "$fail" -ne 0 ] && [ -s "$tmp_log" ]; then
                echo -e "${YELLOW}--- 沙箱日志末尾 ---${PLAIN}"
                tail -n 20 "$tmp_log" || true
            fi
            exit "$fail"
        ) || overall_rc=1
    fi

    if [ "$scope" != vision ] && [ "${CF_ECH_ENABLED:-0}" = "1" ]; then
        echo -e "${CYAN}>>> 正在检测优选节点客户端 ECH 订阅参数 (${CF_ECH_CONFIG})...${PLAIN}"
        if [[ "$CF_ECH_CONFIG" == *"://"* ]]; then
            local q_dom="cloudflare-ech.com" doh_url="$CF_ECH_CONFIG"
            if [[ "$CF_ECH_CONFIG" == *"+"* ]]; then
                q_dom="${CF_ECH_CONFIG%%+*}"
                doh_url="${CF_ECH_CONFIG#*+}"
            fi
            if [[ "$doh_url" == https://* ]]; then
                local q_b64 resp_tmp="" resp_sz wire_res="" ech_sz=""
                q_b64=$(ech_build_doh_https_query_b64 "$q_dom")
                resp_tmp=$(mktemp "${TMPDIR:-/tmp}/xm-ech-doh.XXXXXX" 2>/dev/null || mktemp)
                if curl -fsS --connect-timeout 5 --max-time 8 -H "Accept: application/dns-message" "${doh_url}?dns=${q_b64}" -o "$resp_tmp" 2>/dev/null; then
                    resp_sz=$(wc -c < "$resp_tmp" 2>/dev/null || echo 0)
                    if wire_res=$(ech_verify_doh_wire_response "$resp_tmp"); then
                        ech_sz="${wire_res##*:}"
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [DoH HTTPS/ECH 记录校验] (${doh_url} 返回 ${q_dom} 合法 Type65 HTTPS RR，ECH SvcParam ${ech_sz} bytes / 总长 ${resp_sz} bytes)"
                    else
                        echo -e "  ${RED}❌ 失败${PLAIN} [DoH HTTPS/ECH 记录校验] (${doh_url} 响应未包含有效 HTTPS ECH 记录: ${wire_res:-解析失败}, ${resp_sz} bytes)"
                        overall_rc=1
                    fi
                else
                    echo -e "  ${YELLOW}⚠️ 警告${PLAIN} [DoH HTTPS/ECH 记录查询] 当前 VPS 访问 ${doh_url} 失败（请在实际国内客户端侧验证 DoH 连通性）"
                fi
                rm -f "$resp_tmp" 2>/dev/null || true
            else
                echo -e "  ${CYAN}ℹ️${PLAIN} 非 HTTPS DoH 地址 (${doh_url})，请直接在客户端侧联网验证。"
            fi
        else
            local cf_outer
            if cf_outer=$(ech_extract_public_name "$CF_ECH_CONFIG" 2>/dev/null); then
                echo -e "  ${GREEN}✅ 通过${PLAIN} [固定 ECHConfigList 校验] (外层公开 SNI: ${cf_outer})"
            else
                echo -e "  ${RED}❌ 失败${PLAIN} [固定 ECHConfigList 校验] (无法解析为有效 ECH 配置)"
                overall_rc=1
            fi
        fi
    fi

    return "$overall_rc"
}

ech_print_help() {
    echo "=================================================="
    echo "        TLS ECH (加密 SNI) 开关与管理 (xm ech)    "
    echo "=================================================="
    echo "xm ech                        打开 TLS ECH 交互管理菜单"
    echo "xm ech test --vision-only     仅验证 Vision 的 ECH、普通 TLS 兼容及错误密钥拒绝"
    echo "xm ech status                 查看直连 / Vision / Hy2 / 优选状态与配置"
    echo "xm ech direct on|off [--sni]  开关 XHTTP 和跟随的 Vision ECH"
    echo "xm ech vision on|off|follow|rotate|test|status  单独管理 TCP Vision ECH"
    echo "xm ech hy2 on|off [--sni]     单独开关 Hysteria2 服务端 ECH"
    echo "xm ech cdn on|off [参数]      开关优选节点客户端 ECH 订阅参数"
    echo "xm ech cdn set                交互选择优选节点 ECH DoH 源"
    echo "xm ech rotate [direct|vision|hy2|all] [--sni]  轮换 ECH 密钥或修改外层 SNI"
    echo "xm ech all on|off [--sni]     快捷全开或全关所有 ECH"
    echo "xm ech test [--build-only <文件>]  沙箱自检 RFC 9849 HPKE ECH 握手延迟与错密钥拦截"
    echo "=================================================="
}

ech_parse_sni_opt() {
    _ECH_OPT_SNI="$ECH_DEFAULT_OUTER_SNI"
    while [ $# -gt 0 ]; do
        case "$1" in
            --sni|-s)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --sni 缺少域名参数！${PLAIN}"; return 1; }
                _ECH_OPT_SNI="$2"
                shift 2
                ;;
            *)
                echo -e "${RED}❌ 未知参数: $1${PLAIN}"
                return 1
                ;;
        esac
    done
    return 0
}

ech_is_vision_enabled() {
    [ -n "$(ech_get_inbound_keys vision-in)" ]
}

ech_vision_menu() {
    local choice="" sni=""
    if ! jq -e 'any(.inbounds[]?; .tag=="vision-in")' "$CONFIG" >/dev/null; then
        echo "请先通过 xm 10 启用 Vision"
        return 1
    fi
    echo "  1. 独立开启或轮换密钥   2. 独立关闭   3. 恢复跟随 XHTTP"
    echo "  4. 仅测试 Vision ECH   0. 返回"
    read_tty -r -p "请选择 [0-4]: " choice || return 0
    case "$choice" in
        1) read_tty -r -p "外层公开 SNI [${ECH_DEFAULT_OUTER_SNI}]: " sni || return 0
           ech_apply_inbound_keys vision on "${sni:-$ECH_DEFAULT_OUTER_SNI}" ;;
        2) ech_apply_inbound_keys vision off ;;
        3) ech_apply_inbound_keys vision follow ;;
        4) ech_test --vision-only ;;
        0|"") return 0 ;;
        *) echo "无效选项"; return 1 ;;
    esac
}

ech_menu() {
    load_tunnel_meta
    if [ "$TUNNEL_MODE" != "1" ] && [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先完成 Xray 安装！${PLAIN}"
        return 1
    fi
    while true; do
        echo ""
        load_tunnel_meta
        load_ech_meta
        ech_show_status
        echo -e "${CYAN}TLS ECH 操作菜单:${PLAIN}"
        if [ "$TUNNEL_MODE" = "1" ]; then
            if [ "$CF_ECH_ENABLED" = "1" ]; then
                echo -e "  ${GREEN}1.${PLAIN} 关闭 优选/隧道节点客户端 ECH 订阅参数 ${GREEN}[当前: 开]${PLAIN}"
            else
                echo -e "  ${GREEN}1.${PLAIN} 开启 优选/隧道节点客户端 ECH 订阅参数 ${YELLOW}[当前: 关]${PLAIN}"
            fi
            echo -e "  ${GREEN}2.${PLAIN} 更换优选/隧道节点 ECH DoH 源 / 自定义参数"
            echo -e "  ${GREEN}3.${PLAIN} 一键检测优选节点 ECH 配置与 DoH HTTPS 记录 (test)"
            echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
            local tc=""
            read_tty -r -p "请选择 [0-3]: " tc || return 0
            tc=$(echo "$tc" | tr -d ' \t\r\n')
            case "$tc" in
                1)
                    if [ "$CF_ECH_ENABLED" = "1" ]; then
                        ech_set_cdn off
                    else
                        ech_set_cdn set
                    fi
                    ;;
                2) ech_set_cdn set ;;
                3) ech_test || true ;;
                0|"") return 0 ;;
                *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
            esac
            continue
        fi

        if ech_is_direct_enabled; then
            echo -e "  ${GREEN}1.${PLAIN} 关闭 XHTTP ECH（含跟随的 Vision） ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}1.${PLAIN} 开启 XHTTP ECH（含跟随的 Vision） ${YELLOW}[当前: 关]${PLAIN}"
        fi
        echo -e "  ${GREEN}2.${PLAIN} VLESS + TCP + TLS + Vision ECH（独立开关 / 跟随 / 测试）"
        if ech_is_hy2_enabled; then
            echo -e "  ${GREEN}3.${PLAIN} 关闭 Hysteria2 节点独立 ECH ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}3.${PLAIN} 开启 Hysteria2 节点独立 ECH ${YELLOW}[当前: 关]${PLAIN}"
        fi
        if [ "$CF_ECH_ENABLED" = "1" ]; then
            echo -e "  ${GREEN}4.${PLAIN} 关闭 优选节点客户端 ECH 订阅参数 ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}4.${PLAIN} 开启 优选节点客户端 ECH 订阅参数 ${YELLOW}[当前: 关]${PLAIN}"
        fi
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "  ${GREEN}5.${PLAIN} 更换优选节点 ECH DoH 源 / 自定义参数"
        echo -e "  ${GREEN}6.${PLAIN} 轮换 ECH 密钥或修改外层 SNI"
        echo -e "  ${GREEN}7.${PLAIN} 测试 ECH 握手与兼容性 (test)"
        echo -e "  ${GREEN}8.${PLAIN} 全部开启 / 关闭 ECH"
        echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
        local c="" sni_in=""
        read_tty -r -p "请选择 [0-8]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1)
                if ech_is_direct_enabled; then
                    ech_apply_inbound_keys direct off || true
                else
                    read_tty -r -p "外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                    ech_apply_inbound_keys direct on "${sni_in:-$ECH_DEFAULT_OUTER_SNI}" || true
                fi
                ;;
            2) ech_vision_menu || true ;;
            3)
                if ech_is_hy2_enabled; then
                    ech_apply_inbound_keys hy2 off || true
                else
                    read_tty -r -p "Hy2 外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                    ech_apply_inbound_keys hy2 on "${sni_in:-$ECH_DEFAULT_OUTER_SNI}" || true
                fi
                ;;
            4)
                if [ "$CF_ECH_ENABLED" = "1" ]; then
                    ech_set_cdn off
                else
                    ech_set_cdn set
                fi
                ;;
            5) ech_set_cdn set ;;
            6)
                echo -e "  1) 轮换直连 XHTTP ECH   2) 轮换 Hysteria2 ECH   3) 批量轮换   4) 仅轮换 Vision ECH"
                local rc=""
                read_tty -r -p "请选择 [1-4，默认 3]: " rc || continue
                [ -z "$rc" ] && rc="3"
                read_tty -r -p "新外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                sni_in="${sni_in:-$ECH_DEFAULT_OUTER_SNI}"
                case "$rc" in
                    1) ech_apply_inbound_keys direct on "$sni_in" || true ;;
                    2) ech_apply_inbound_keys hy2 on "$sni_in" || true ;;
                    4) ech_apply_inbound_keys vision on "$sni_in" || true ;;
                    3) manage_ech rotate all --sni "$sni_in" || echo "部分 ECH 操作失败，请查看上方结果" ;;
                esac
                ;;
            7) ech_test || true ;;
            8)
                local ac=""
                read_tty -r -p "快捷操作: 1) 全部开启   2) 全部关闭   0) 取消: " ac || continue
                case "$ac" in
                    1) manage_ech all on || true ;;
                    2) manage_ech all off || true ;;
                esac
                ;;
            0|"") return 0 ;;
            *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
        esac
    done
}

# Apply each requested group under one config lock. Persist its preference only
# after its own change succeeds. Later successes must not mask earlier errors.
_ech_batch() {
    local op="$1" sni="${2:-$ECH_DEFAULT_OUTER_SNI}" action="$1" rc=0 has_hy2
    [ "$op" != rotate ] || action=on
    has_hy2=$(jq -r 'any(.inbounds[]?; .tag=="hysteria2-in")' "$CONFIG" | tr -d '\r')
    if [[ "$has_hy2" != true && "$has_hy2" != false ]]; then
        echo "无法读取 Xray 入站配置" >&2
        return 1
    fi
    if [ "$TUNNEL_MODE" = 1 ]; then
        echo "直连 ECH 跳过（纯隧道模式）"
    elif ech_apply_inbound_keys direct "$action" "$sni"; then
        echo "直连 ECH 成功"
    else
        echo "直连 ECH 失败" >&2
        rc=1
    fi
    load_ech_meta
    if [ "$TUNNEL_MODE" != 1 ] && [ "$VISION_ECH_MODE" != follow ] &&
        jq -e 'any(.inbounds[]?; .tag=="vision-in")' "$CONFIG" >/dev/null &&
        { [ "$op" != rotate ] || ech_is_vision_enabled; }; then
        ech_apply_inbound_keys vision "$action" "$sni" || { echo "Vision ECH 失败" >&2; rc=1; }
    fi
    if [ "$has_hy2" = true ]; then
        if ech_apply_inbound_keys hy2 "$action" "$sni"; then
            echo "Hy2 ECH 成功"
        else
            echo "Hy2 ECH 失败" >&2
            rc=1
        fi
    else
        echo "Hy2 ECH 跳过（未安装节点）"
        if [ "$op" != rotate ]; then
            load_ech_meta
            [ "$action" = on ] && HY2_ECH_DISABLED=0 || HY2_ECH_DISABLED=1
            save_ech_meta || { echo "Hy2 ECH 偏好保存失败" >&2; rc=1; }
        fi
    fi
    if [ "$op" != rotate ]; then
        ech_set_cdn "$action" || { echo "优选 ECH 失败" >&2; rc=1; }
    fi
    return "$rc"
}

manage_ech() {
    local _earg
    for _earg in "$@"; do
        case "$_earg" in
            help|-h|--help)
                ech_print_help
                return 0
                ;;
        esac
    done
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        "")
            ech_menu
            ;;
        status|show|info)
            ech_show_status
            ;;
        vision)
            local action="${1:-status}"
            [ $# -eq 0 ] || shift
            case "$action" in
                on|enable|rotate) ech_parse_sni_opt "$@" || return 1
                    ech_apply_inbound_keys vision on "$_ECH_OPT_SNI" ;;
                off|follow) [ $# -eq 0 ] || return 1; ech_apply_inbound_keys vision "$action" ;;
                test) ech_test --vision-only "$@" ;;
                status|show) ech_show_status ;;
                *) echo "用法: xm ech vision on|off|follow|rotate|test|status"; return 1 ;;
            esac
            ;;
        direct|xhttp)
            local act="${1:-status}"
            [ $# -gt 0 ] && shift
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    ech_apply_inbound_keys direct on "$_ECH_OPT_SNI"
                    ;;
                off|disable)
                    ech_apply_inbound_keys direct off
                    ;;
                status|show)
                    ech_show_status
                    ;;
                *)
                    echo "用法: xm ech direct <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        hy2|hysteria|hysteria2)
            local act="${1:-status}"
            [ $# -gt 0 ] && shift
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI"
                    ;;
                off|disable)
                    ech_apply_inbound_keys hy2 off
                    ;;
                status|show)
                    ech_show_status
                    ;;
                *)
                    echo "用法: xm ech hy2 <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        cdn|cf|tunnel)
            ech_set_cdn "${1:-set}" "${2:-}"
            ;;
        rotate)
            local target="all"
            if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
                target="$1"
                shift
            fi
            ech_parse_sni_opt "$@" || return 1
            load_tunnel_meta
            case "$target" in
                vision) ech_apply_inbound_keys vision on "$_ECH_OPT_SNI" ;;
                direct) ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" ;;
                hy2) ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" ;;
                all) xm_config_locked _ech_batch rotate "$_ECH_OPT_SNI" ;;
                *)
                    echo "用法: xm ech rotate [direct|vision|hy2|all] [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        all)
            local act="${1:-}"
            [ $# -gt 0 ] && shift
            load_tunnel_meta
            case "$act" in
                on|enable)
                    ech_parse_sni_opt "$@" || return 1
                    xm_config_locked _ech_batch on "$_ECH_OPT_SNI"
                    ;;
                off|disable)
                    xm_config_locked _ech_batch off
                    ;;
                *)
                    echo "用法: xm ech all <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        test|verify|check)
            ech_test "$@"
            ;;
        help|-h|--help)
            ech_print_help
            ;;
        *)
            ech_print_help
            return 1
            ;;
    esac
}
