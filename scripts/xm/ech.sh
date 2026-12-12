#!/bin/bash
# xm 模块: TLS ECH (Encrypted Client Hello) 密钥对、优选配置与双栈穿透测试

# ==============================================================================
# TLS ECH (Encrypted Client Hello) 独立开关与管理模块
#   1) direct : 直连 XHTTP 节点服务端 (xhttp-cdn-443-in + xhttp-h3-in) echServerKeys
#   2) hy2    : Hysteria2 节点服务端 (hysteria2-in) 独立 echServerKeys
#   3) cdn    : 优选节点客户端 ECH 订阅参数 (/etc/xray/ech.conf，不改动服务端)
# ==============================================================================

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
    jq -r --arg t "$tag" '(.inbounds // [])[] | select(.tag == $t) | .streamSettings.tlsSettings.echServerKeys // empty' "$CONFIG" 2>/dev/null | head -n1 || true
}

ech_derive_config_list() {
    local server_keys="$1"
    [ -n "$server_keys" ] && [ -x "$XRAY_BIN" ] || return 1
    local raw cfg
    raw=$("$XRAY_BIN" tls ech -i "$server_keys" 2>/dev/null || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    [ -n "$cfg" ] || return 1
    echo "$cfg"
}

ech_validate_outer_sni() {
    local sni="$1"
    sni=$(echo "$sni" | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
    if [[ ! "$sni" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        return 1
    fi
    echo "$sni"
}

ech_generate_pair() {
    local req_sni="${1:-$ECH_DEFAULT_OUTER_SNI}"
    local outer_sni
    if ! outer_sni=$(ech_validate_outer_sni "$req_sni"); then
        echo -e "${RED}❌ 外层公开 SNI 域名格式无效 (${req_sni})，请提供合法域名（如 cloudflare-ech.com）！${PLAIN}"
        return 1
    fi
    [ -x "$XRAY_BIN" ] || { echo -e "${RED}❌ 未找到 Xray 内核 ($XRAY_BIN)！${PLAIN}"; return 1; }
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

ech_is_direct_enabled() {
    [ -n "$(ech_get_inbound_keys "xhttp-cdn-443-in")" ] || [ -n "$(ech_get_inbound_keys "xhttp-h3-in")" ]
}

ech_is_hy2_enabled() {
    [ -n "$(ech_get_inbound_keys "hysteria2-in")" ]
}

ech_apply_inbound_keys() {
    local mode="$1" action="$2" outer_sni="${3:-$ECH_DEFAULT_OUTER_SNI}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 当前系统缺少 jq，无法更新 ECH 配置！${PLAIN}"; return 1; }
    load_tunnel_meta

    local tags_json="" mode_label=""
    case "$mode" in
        direct)
            if [ "$TUNNEL_MODE" = "1" ]; then
                echo -e "${YELLOW}ℹ️  当前处于容器/CF 隧道穿透模式（无公网直连 TLS 入站），请使用优选节点 ECH 开关 (xm ech cdn on)。${PLAIN}"
                return 1
            fi
            if ! jq -e '(.inbounds // []) | any(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-h3-in")' "$CONFIG" >/dev/null 2>&1; then
                echo -e "${RED}❌ 未检测到直连 XHTTP 入站 (xhttp-cdn-443-in / xhttp-h3-in)！${PLAIN}"
                return 1
            fi
            tags_json='["xhttp-cdn-443-in", "xhttp-h3-in"]'
            mode_label="直连 XHTTP (TCP + H3)"
            ;;
        hy2)
            if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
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

    if [ "$action" = "on" ]; then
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

    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    load_ech_meta
    if [ "$mode" = "direct" ]; then
        [ "$action" = "on" ] && DIRECT_ECH_DISABLED="0" || DIRECT_ECH_DISABLED="1"
    elif [ "$mode" = "hy2" ]; then
        [ "$action" = "on" ] && HY2_ECH_DISABLED="0" || HY2_ECH_DISABLED="1"
    fi
    save_ech_meta
    restart_xray_only

    if [ "$action" = "on" ]; then
        echo -e "${GREEN}✅ 已开启 ${mode_label} TLS ECH（外层公开 SNI: ${_ECH_GEN_SNI}，非 ECH 连接仍向下兼容）！${PLAIN}"
        echo -e "  客户端 ECHConfigList: ${CYAN}${_ECH_GEN_CFG}${PLAIN}"
    else
        echo -e "${GREEN}✅ 已关闭 ${mode_label} TLS ECH（节点已恢复普通 TLS 握手）！${PLAIN}"
    fi
}

ech_validate_client_cfg() {
    local val="$1"
    val=$(echo "$val" | tr -d ' \t\r\n"'\''')
    [ -n "$val" ] || return 1
    if [[ "$val" =~ ^[^[:space:]\"\'#]+$ ]]; then
        if [[ "$val" == *"://"* ]]; then
            local url_part="${val#*+}"
            if [[ "$url_part" =~ ^(https|http|udp|h2c):// ]]; then
                echo "$val"
                return 0
            fi
            return 1
        elif printf '%s' "$val" | base64 -d >/dev/null 2>&1; then
            echo "$val"
            return 0
        fi
    fi
    return 1
}

ech_set_cdn() {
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
            save_ech_meta
            echo -e "${GREEN}✅ 已开启优选节点客户端 ECH 订阅参数（不改动服务端 config.json）：${PLAIN}"
            echo -e "  当前参数: ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
            echo -e "  提示    : 执行 ${CYAN}xm info${PLAIN} 获取带 &ech= 参数的最新优选节点链接。"
            ;;
        off|disable)
            CF_ECH_ENABLED="0"
            save_ech_meta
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
            save_ech_meta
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

    local tcp_k h3_k hy2_k has_hy2=0
    local tcp_c="" h3_c="" hy2_c="" tcp_outer="" h3_outer="" hy2_outer=""
    tcp_k=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")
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
    echo -e "${GREEN}         TLS ECH (加密 SNI) 三开关状态面板        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"

    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "  1. 直连 XHTTP (TCP/H3) : ${CYAN}不适用 (当前为 CF 隧道穿透模式)${PLAIN}"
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

    if [ "$has_hy2" -eq 0 ]; then
        echo -e "  2. Hysteria2 独立开关  : ${CYAN}未开启 Hy2 节点${PLAIN} (先执行 ${CYAN}xm hy2 enable${PLAIN})"
    elif [ -n "$hy2_c" ]; then
        echo -e "  2. Hysteria2 独立开关  : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${hy2_outer:-未知}${PLAIN})"
        echo -e "     Hy2 ECHConfigList   : ${CYAN}${hy2_c}${PLAIN}"
    else
        echo -e "  2. Hysteria2 独立开关  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech hy2 on${PLAIN})"
    fi

    if [ "$CF_ECH_ENABLED" = "1" ]; then
        echo -e "  3. 优选节点客户端订阅  : ${GREEN}已开启${PLAIN} (不改服务端，仅 xm info 自动附带 &ech=)"
        echo -e "     订阅参数            : ${CYAN}${CF_ECH_CONFIG}${PLAIN}"
    else
        echo -e "  3. 优选节点客户端订阅  : ${YELLOW}未开启${PLAIN} (开启命令: ${CYAN}xm ech cdn on${PLAIN})"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

ech_pick_free_local_port() {
    local used=" ${1:-} " p listen=""
    if command -v ss >/dev/null 2>&1; then
        listen=$(ss -tln 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        listen=$(netstat -tln 2>/dev/null || true)
    fi
    for p in $(seq 43101 43250); do
        [[ "$used" == *" ${p} "* ]] && continue
        if ! printf '%s\n' "$listen" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            return 0
        fi
    done
    echo "43199"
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

ech_test() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    load_tunnel_meta
    load_ech_meta

    local tcp_k h3_k hy2_k any_enabled=0 overall_rc=0
    tcp_k=$(ech_get_inbound_keys "xhttp-cdn-443-in")
    h3_k=$(ech_get_inbound_keys "xhttp-h3-in")
    hy2_k=$(ech_get_inbound_keys "hysteria2-in")

    if [ -n "$tcp_k" ] || [ -n "$h3_k" ] || [ -n "$hy2_k" ] || [ "$CF_ECH_ENABLED" = "1" ]; then
        any_enabled=1
    fi
    if [ "$any_enabled" -eq 0 ]; then
        echo -e "${YELLOW}ℹ️ 当前 3 个 ECH 开关均未开启，无需测试。请先开启 direct / hy2 / cdn 中任意一项。${PLAIN}"
        return 0
    fi

    if [ -n "$tcp_k" ] || [ -n "$h3_k" ] || [ -n "$hy2_k" ]; then
        echo -e "${CYAN}>>> 正在启动临时沙箱客户端验证本地直连 / Hy2 ECH 握手与错密钥拦截...${PLAIN}"
        (
            set +e
            tmp_dir=$(mktemp -d /tmp/xm-ech-test.XXXXXX)
            tmp_cfg="${tmp_dir}/client.json"
            tmp_log="${tmp_dir}/client.log"
            tmp_pid=""
            _ech_test_cleanup() {
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                rm -rf "$tmp_dir"
            }
            trap _ech_test_cleanup EXIT

            local wrong_ech=""
            ech_generate_pair "mismatch-ech.example" >/dev/null 2>&1 && wrong_ech="$_ECH_GEN_CFG"

            local inbounds_json="[]" outbounds_json="[]" rules_json="[]"
            local test_specs=() first_port=0 used_ports=""
            local uuid loop_addr="127.0.0.1"
            if command -v ip >/dev/null 2>&1 && ! ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1' && ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; then
                loop_addr="::1"
            fi
            uuid=$(get_inbound_field "" "uuid")

            _ech_normalize_test_sni_and_pin() {
                local _cert="$1" _raw_sni="$2"
                _TEST_PIN=""
                _TEST_SNI="$_raw_sni"
                if [[ "$_TEST_SNI" == \*.* ]]; then
                    _TEST_SNI="www.${_TEST_SNI#\*.}"
                fi
                if ! hy2_cert_is_trusted_domain "$_cert" "$_raw_sni" || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]] || [ -z "$_TEST_SNI" ]; then
                    _TEST_PIN=$(cert_compute_der_sha256 "$_cert" || true)
                fi
                if [ -z "$_TEST_SNI" ] || [[ "$_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_TEST_SNI" == *:* ]]; then
                    _TEST_SNI="localhost"
                fi
            }

            if [ -n "$tcp_k" ] && [ -n "$uuid" ]; then
                local tcp_cfg tcp_cert tcp_sni tcp_pin tcp_port tcp_path p_ok p_compat p_bad
                tcp_cfg=$(ech_derive_config_list "$tcp_k" 2>/dev/null || true)
                tcp_cert=$(get_inbound_field "xhttp-cdn-443-in" "cert")
                [ -z "$tcp_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && tcp_cert="/etc/xray/cert/cert.crt"
                _ech_normalize_test_sni_and_pin "$tcp_cert" "$(extract_sni_from_cert "$tcp_cert")"
                tcp_sni="$_TEST_SNI"; tcp_pin="$_TEST_PIN"
                tcp_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
                tcp_path=$(get_inbound_field "xhttp-cdn-443-in" "path")

                p_ok=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_ok}"
                p_compat=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_compat}"
                [ "$first_port" -eq 0 ] && first_port="$p_ok"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_ok" '$arr + [{tag:"in-tcp-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$tcp_cfg" --arg pin "$tcp_pin" '
                    $arr + [{tag:"out-tcp-ech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-ech"], outboundTag:"out-tcp-ech"}]')
                test_specs+=("expect_ok:${p_ok}:直连 XHTTP TCP (${tcp_port:-443}) + 正确 ECH")

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_compat" '$arr + [{tag:"in-tcp-noech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg pin "$tcp_pin" '
                    $arr + [{tag:"out-tcp-noech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-noech"], outboundTag:"out-tcp-noech"}]')
                test_specs+=("expect_ok:${p_compat}:直连 XHTTP TCP (${tcp_port:-443}) 无 ECH 向下兼容")

                if [ -n "$wrong_ech" ]; then
                    p_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_bad" '$arr + [{tag:"in-tcp-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${tcp_port:-443}" --arg uuid "$uuid" --arg sni "$tcp_sni" --arg path "$tcp_path" --arg ech "$wrong_ech" --arg pin "$tcp_pin" '
                        $arr + [{tag:"out-tcp-bad", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-tcp-bad"], outboundTag:"out-tcp-bad"}]')
                    test_specs+=("expect_fail:${p_bad}:直连 XHTTP TCP 错误 ECH 严格拦截测试")
                fi
            fi

            if [ -n "$h3_k" ] && [ -n "$uuid" ]; then
                local h3_cfg h3_cert h3_sni h3_pin h3_port h3_path p_h3
                h3_cfg=$(ech_derive_config_list "$h3_k" 2>/dev/null || true)
                h3_cert=$(get_inbound_field "xhttp-h3-in" "cert")
                [ -z "$h3_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && h3_cert="/etc/xray/cert/cert.crt"
                _ech_normalize_test_sni_and_pin "$h3_cert" "$(extract_sni_from_cert "$h3_cert")"
                h3_sni="$_TEST_SNI"; h3_pin="$_TEST_PIN"
                h3_port=$(get_inbound_field "xhttp-h3-in" "port")
                h3_path=$(get_inbound_field "xhttp-h3-in" "path")

                p_h3=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_h3}"
                [ "$first_port" -eq 0 ] && first_port="$p_h3"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_h3" '$arr + [{tag:"in-h3-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${h3_port:-8443}" --arg uuid "$uuid" --arg sni "$h3_sni" --arg path "$h3_path" --arg ech "$h3_cfg" --arg pin "$h3_pin" '
                    $arr + [{tag:"out-h3-ech", protocol:"vless", settings:{vnext:[{address:$addr, port:$port, users:[{id:$uuid, encryption:"none"}]}]}, streamSettings:{network:"xhttp", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), xhttpSettings:{mode:"auto", path:$path}}}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-h3-ech"], outboundTag:"out-h3-ech"}]')
                test_specs+=("expect_ok:${p_h3}:直连 XHTTP H3 (${h3_port:-8443}/udp) + 正确 ECH")
            fi

            if [ -n "$hy2_k" ]; then
                local hy2_json hy2_cfg hy2_port hy2_auth hy2_cert hy2_sni hy2_pin hy2_obfs hy2_fm_json="{}" p_hy2 p_hy2_bad
                hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
                hy2_cfg=$(ech_derive_config_list "$hy2_k" 2>/dev/null || true)
                hy2_port=$(echo "$hy2_json" | jq -r '.port // empty')
                hy2_auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty')
                hy2_cert=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
                hy2_obfs=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
                _ech_normalize_test_sni_and_pin "$hy2_cert" "$(extract_sni_from_cert "$hy2_cert")"
                hy2_sni="$_TEST_SNI"; hy2_pin="$_TEST_PIN"
                hy2_fm_json='{"quicParams":{"congestion":"bbr","bbrProfile":"standard"}}'
                [ -n "$hy2_obfs" ] && hy2_fm_json=$(jq -cn --argjson fm "$hy2_fm_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander", settings:{password:$pw}}]}')

                p_hy2=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2}"
                [ "$first_port" -eq 0 ] && first_port="$p_hy2"

                inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2" '$arr + [{tag:"in-hy2-ech", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$hy2_cfg" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                    $arr + [{tag:"out-hy2-ech", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                ')
                rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-ech"], outboundTag:"out-hy2-ech"}]')
                test_specs+=("expect_ok:${p_hy2}:Hysteria2 (${hy2_port:-18443}/udp) + 正确 ECH")

                if [ -n "$wrong_ech" ]; then
                    p_hy2_bad=$(ech_pick_free_local_port "$used_ports"); used_ports="${used_ports} ${p_hy2_bad}"
                    inbounds_json=$(jq -cn --argjson arr "$inbounds_json" --argjson p "$p_hy2_bad" '$arr + [{tag:"in-hy2-bad", listen:"127.0.0.1", port:$p, protocol:"socks", settings:{udp:true}}]')
                    outbounds_json=$(jq -cn --argjson arr "$outbounds_json" --arg addr "$loop_addr" --argjson port "${hy2_port:-18443}" --arg auth "$hy2_auth" --arg sni "$hy2_sni" --arg ech "$wrong_ech" --arg pin "$hy2_pin" --argjson fm "$hy2_fm_json" '
                        $arr + [{tag:"out-hy2-bad", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:({network:"hysteria", security:"tls", tlsSettings:({serverName:$sni, alpn:["h3"], echConfigList:$ech} + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)), hysteriaSettings:{version:2, auth:$auth}} + (if ($fm | length) > 0 then {finalmask:$fm} else {} end))}]
                    ')
                    rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-bad"], outboundTag:"out-hy2-bad"}]')
                    test_specs+=("expect_fail:${p_hy2_bad}:Hysteria2 错误 ECH 严格拦截测试")
                fi
            fi
            unset -f _ech_normalize_test_sni_and_pin 2>/dev/null || true

            jq -cn --argjson inbs "$inbounds_json" --argjson outs "$outbounds_json" --argjson rules "$rules_json" '
                {log:{loglevel:"warning"}, inbounds:$inbs, outbounds:$outs, routing:{domainStrategy:"AsIs", rules:$rules}}
            ' > "$tmp_cfg"

            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                echo -e "${RED}❌ 沙箱测试配置校验失败！${PLAIN}"
                XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
                exit 1
            fi

            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            local ready=0 _i
            for _i in $(seq 1 20); do
                kill -0 "$tmp_pid" 2>/dev/null || break
                if (command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${first_port}[[:space:]]") || \
                   (command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${first_port}[[:space:]]"); then
                    ready=1
                    break
                fi
                sleep 0.15
            done
            if [ "$ready" -ne 1 ] && ! kill -0 "$tmp_pid" 2>/dev/null; then
                echo -e "${RED}❌ 沙箱进程启动失败，日志如下：${PLAIN}"
                tail -n 20 "$tmp_log" 2>/dev/null || true
                exit 1
            fi

            local spec expect port label code fail=0
            for spec in "${test_specs[@]}"; do
                expect="${spec%%:*}"
                local rest="${spec#*:}"
                port="${rest%%:*}"
                label="${rest#*:}"
                code=$(curl -sS -x "socks5h://127.0.0.1:${port}" -o /dev/null -w '%{http_code}' --connect-timeout 6 --max-time 10 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null || true)
                [ -z "$code" ] && code="000"
                if [ "$expect" = "expect_ok" ]; then
                    if [ "$code" = "200" ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [${label}] (HTTP 200)"
                    else
                        echo -e "  ${RED}❌ 失败${PLAIN} [${label}] (HTTP ${code})"
                        fail=1
                    fi
                else
                    if [ "$code" != "200" ]; then
                        echo -e "  ${GREEN}✅ 通过${PLAIN} [${label}] (已按预期拒绝握手: HTTP ${code})"
                    else
                        echo -e "  ${RED}❌ 异常${PLAIN} [${label}] (错密钥竟仍连通: HTTP 200)"
                        fail=1
                    fi
                fi
            done
            if [ "$fail" -ne 0 ] && [ -s "$tmp_log" ]; then
                echo -e "${YELLOW}--- 沙箱日志末尾 ---${PLAIN}"
                tail -n 20 "$tmp_log" || true
            fi
            exit "$fail"
        ) || overall_rc=1
    fi

    if [ "$CF_ECH_ENABLED" = "1" ]; then
        echo -e "${CYAN}>>> 正在检测优选节点客户端 ECH 订阅参数 (${CF_ECH_CONFIG})...${PLAIN}"
        if [[ "$CF_ECH_CONFIG" == *"://"* ]]; then
            local q_dom="cloudflare-ech.com" doh_url="$CF_ECH_CONFIG"
            if [[ "$CF_ECH_CONFIG" == *"+"* ]]; then
                q_dom="${CF_ECH_CONFIG%%+*}"
                doh_url="${CF_ECH_CONFIG#*+}"
            fi
            if [[ "$doh_url" == https://* ]]; then
                local q_b64 resp_tmp resp_sz wire_res="" ech_sz=""
                q_b64=$(ech_build_doh_https_query_b64 "$q_dom")
                resp_tmp=$(mktemp)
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
                rm -f "$resp_tmp"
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
    echo "xm ech status                 查看直连 / Hy2 / 优选三开关状态与配置"
    echo "xm ech direct on|off [--sni]  开关直连 XHTTP (TCP+H3) 服务端 ECH"
    echo "xm ech hy2 on|off [--sni]     单独开关 Hysteria2 服务端 ECH"
    echo "xm ech cdn on|off [参数]      开关优选节点客户端 ECH 订阅参数"
    echo "xm ech cdn set                交互选择优选节点 ECH DoH 源"
    echo "xm ech rotate [direct|hy2|all] [--sni]  轮换 ECH 密钥或修改外层 SNI"
    echo "xm ech all on|off [--sni]     快捷全开或全关三项 ECH"
    echo "xm ech test                   沙箱自检已开启的 ECH 握手与兼容性"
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

ech_menu() {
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
            echo -e "  ${GREEN}1.${PLAIN} 关闭 直连 XHTTP 节点 ECH (TCP + H3) ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}1.${PLAIN} 开启 直连 XHTTP 节点 ECH (TCP + H3) ${YELLOW}[当前: 关]${PLAIN}"
        fi
        if ech_is_hy2_enabled; then
            echo -e "  ${GREEN}2.${PLAIN} 关闭 Hysteria2 节点独立 ECH ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}2.${PLAIN} 开启 Hysteria2 节点独立 ECH ${YELLOW}[当前: 关]${PLAIN}"
        fi
        if [ "$CF_ECH_ENABLED" = "1" ]; then
            echo -e "  ${GREEN}3.${PLAIN} 关闭 优选节点客户端 ECH 订阅参数 ${GREEN}[当前: 开]${PLAIN}"
        else
            echo -e "  ${GREEN}3.${PLAIN} 开启 优选节点客户端 ECH 订阅参数 ${YELLOW}[当前: 关]${PLAIN}"
        fi
        echo -e "  ${GREEN}4.${PLAIN} 更换优选节点 ECH DoH 源 / 自定义参数"
        echo -e "  ${GREEN}5.${PLAIN} 轮换直连/Hy2 ECH 密钥或自定义外层公开 SNI"
        echo -e "  ${GREEN}6.${PLAIN} 一键沙箱测试 ECH 握手与兼容性 (test)"
        echo -e "  ${GREEN}7.${PLAIN} 快捷全开 / 全部关闭所有 ECH 开关"
        echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
        local c="" sni_in=""
        read_tty -r -p "请选择 [0-7]: " c || return 0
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
            2)
                if ech_is_hy2_enabled; then
                    ech_apply_inbound_keys hy2 off || true
                else
                    read_tty -r -p "Hy2 外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                    ech_apply_inbound_keys hy2 on "${sni_in:-$ECH_DEFAULT_OUTER_SNI}" || true
                fi
                ;;
            3)
                if [ "$CF_ECH_ENABLED" = "1" ]; then
                    ech_set_cdn off
                else
                    ech_set_cdn set
                fi
                ;;
            4) ech_set_cdn set ;;
            5)
                echo -e "  1) 轮换直连 XHTTP ECH   2) 轮换 Hysteria2 ECH   3) 全部已开启服务端轮换"
                local rc=""
                read_tty -r -p "请选择 [1-3，默认 3]: " rc || continue
                [ -z "$rc" ] && rc="3"
                read_tty -r -p "新外层公开 SNI [直接回车默认 ${ECH_DEFAULT_OUTER_SNI}]: " sni_in || sni_in=""
                sni_in="${sni_in:-$ECH_DEFAULT_OUTER_SNI}"
                case "$rc" in
                    1) ech_apply_inbound_keys direct on "$sni_in" || true ;;
                    2) ech_apply_inbound_keys hy2 on "$sni_in" || true ;;
                    3)
                        [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$sni_in" || true
                        jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1 && ech_apply_inbound_keys hy2 on "$sni_in" || true
                        ;;
                esac
                ;;
            6) ech_test || true ;;
            7)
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

manage_ech() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        "")
            ech_menu
            ;;
        status|show|info)
            ech_show_status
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
                direct) ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" ;;
                hy2) ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" ;;
                all)
                    [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" || true
                    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                        ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" || true
                    fi
                    ;;
                *)
                    echo "用法: xm ech rotate [direct|hy2|all] [--sni 外层域名]"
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
                    [ "$TUNNEL_MODE" != "1" ] && ech_apply_inbound_keys direct on "$_ECH_OPT_SNI" || true
                    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
                        ech_apply_inbound_keys hy2 on "$_ECH_OPT_SNI" || true
                    fi
                    ech_set_cdn on
                    ;;
                off|disable)
                    [ "$TUNNEL_MODE" != "1" ] && ech_is_direct_enabled && ech_apply_inbound_keys direct off || true
                    ech_is_hy2_enabled && ech_apply_inbound_keys hy2 off || true
                    ech_set_cdn off
                    ;;
                *)
                    echo "用法: xm ech all <on|off> [--sni 外层域名]"
                    return 1
                    ;;
            esac
            ;;
        test|verify|check)
            ech_test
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
