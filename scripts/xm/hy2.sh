#!/bin/bash
# xm 模块: Hysteria2 独立 QUIC 入站、证书识别、UDP 端口跳跃与 BBR/Brutal 调优

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${HY2_HOP_CONF:=/etc/xray/hy2_hop.conf}"
: "${HY2_HOP_SCRIPT:=/etc/xray/hy2_hop_apply.sh}"
: "${HY2_HOP_UNIT:=/etc/systemd/system/xray-hy2-hop.service}"
: "${HY2_HOP_DEFAULT_RANGE:=20000-20999}"
: "${NFT_PORTS_CONF:=/etc/xray/nft_ports.conf}"
: "${NFT_PORTS_SCRIPT:=/etc/xray/nft_ports_apply.sh}"

hy2_print_help() {
    cat << 'EOF'
用法:
  xm hy2                                   打开 Hysteria2 交互管理菜单 (等价于 xm 11)
  xm hy2 status                            查看 Hysteria2 节点状态、内核跳跃规则与分享链接
  xm hy2 test [--fix]                      真机沙箱自检 Hysteria2 本地 QUIC 握手与端口跳跃规则 (--fix 自动修复丢失跳跃规则)
  xm hy2 enable [选项]                     开启或更新 Hysteria2 节点配置
      --port|-p <1-65535>                  指定 Hysteria2 主监听 UDP 端口
      --auth|-a <密码>                     指定 Hysteria2 认证密码
      --obfs <密码> | --no-obfs            开启指定密码的 Salamander UDP 混淆，或显式关闭混淆
      --bbr [standard|conservative|aggressive] | --reno | --brutal <上行/下行>
                                           设置服务端 QUIC 拥塞控制算法与 BBR 档位
      --hop [20000-20999] | --no-hop       开启/指定 UDP 端口跳跃范围，或显式关闭端口跳跃
      --ech-keys <KEYS> | --no-ech         设置或关闭 Hysteria2 独立服务端 ECH 密钥
      --yes|-y                             免交互使用默认/当前参数直接应用
  xm hy2 cc [standard|conservative|aggressive|reno|brutal <UP/DOWN>]
                                           快捷切换服务端拥塞控制算法或 BBR 档位
  xm hy2 hop [on|off|heal|status|20000-20999]
                                           管理 UDP 端口跳跃转发 (heal 可一键修复被防火墙冲刷的内核规则)
  xm hy2 disable [--yes]                   关闭并移除 Hysteria2 节点、防火墙规则与端口跳跃服务
  xm hy2 --help | -h | help                显示本帮助信息
EOF
}

_hy2_json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

_hy2_extract_inbound_meta() {
    _HY2_META_FOUND=0
    _HY2_META_PORT=""
    _HY2_META_AUTH=""
    _HY2_META_OBFS=""
    _HY2_META_CERT=""
    _HY2_META_KEY=""
    _HY2_META_ECH_KEYS=""
    _HY2_META_CC=""
    _HY2_META_BBR_PROF=""
    _HY2_META_BRUTAL_UP=""
    _HY2_META_BRUTAL_DOWN=""
    [ -f "$CONFIG" ] || return 1

    local raw=""
    if command -v jq >/dev/null 2>&1; then
        raw=$(jq -r '
            [(.inbounds // [])[] | select(.tag=="hysteria2-in")][0] as $h
            | if $h == null then empty else
                "1",
                ($h.port // "" | tostring),
                ($h.settings.clients[0].auth // $h.settings.users[0].auth // $h.streamSettings.hysteriaSettings.auth // ""),
                (([($h.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // ""][0]) // ""),
                ($h.streamSettings.tlsSettings.certificates[0].certificateFile // ""),
                ($h.streamSettings.tlsSettings.certificates[0].keyFile // ""),
                ($h.streamSettings.tlsSettings.echServerKeys // ""),
                ($h.streamSettings.finalmask.quicParams.congestion // ""),
                ($h.streamSettings.finalmask.quicParams.bbrProfile // ""),
                ($h.streamSettings.finalmask.quicParams.brutalUp // ""),
                ($h.streamSettings.finalmask.quicParams.brutalDown // "")
              end
        ' "$CONFIG" 2>/dev/null || true)
    else
        raw=$(awk '
            function json_str(src, key,    pat, s, i, ch, out) {
                pat = "\"" key "\"[[:space:]]*:[[:space:]]*\""
                if (!match(src, pat)) return ""
                s = substr(src, RSTART + RLENGTH)
                out = ""
                for (i = 1; i <= length(s); i++) {
                    ch = substr(s, i, 1)
                    if (ch == "\\") {
                        i++
                        ch = substr(s, i, 1)
                        if (ch == "n") out = out "\n"
                        else if (ch == "r") out = out "\r"
                        else if (ch == "t") out = out "\t"
                        else out = out ch
                    } else if (ch == "\"") {
                        break
                    } else {
                        out = out ch
                    }
                }
                return out
            }
            function json_num(src, key,    pat, s) {
                pat = "\"" key "\"[[:space:]]*:[[:space:]]*[0-9]+"
                if (!match(src, pat)) return ""
                s = substr(src, RSTART, RLENGTH)
                sub(/^.*:[[:space:]]*/, "", s)
                return s
            }
            {
                full = full $0 "\n"
            }
            END {
                in_str = 0
                esc = 0
                depth = 0
                blk = ""
                found_blk = ""
                len = length(full)
                for (i = 1; i <= len; i++) {
                    c = substr(full, i, 1)
                    if (in_str) {
                        if (depth >= 2) blk = blk c
                        if (esc) {
                            esc = 0
                        } else if (c == "\\") {
                            esc = 1
                        } else if (c == "\"") {
                            in_str = 0
                        }
                        continue
                    }
                    if (c == "\"") {
                        in_str = 1
                        if (depth >= 2) blk = blk c
                    } else if (c == "{") {
                        depth++
                        if (depth == 2) blk = "{"
                        else if (depth > 2) blk = blk c
                    } else if (c == "}") {
                        if (depth >= 2) blk = blk c
                        if (depth == 2) {
                            if (blk ~ /"tag"[[:space:]]*:[[:space:]]*"hysteria2-in"/) {
                                found_blk = blk
                                break
                            }
                            blk = ""
                        }
                        if (depth > 0) depth--
                    } else if (depth >= 2) {
                        blk = blk c
                    }
                }
                if (found_blk == "") exit 0
                obfs = ""
                if (match(found_blk, /"type"[[:space:]]*:[[:space:]]*"salamander"/)) {
                    obfs = json_str(substr(found_blk, RSTART), "password")
                }
                print "1"
                print json_num(found_blk, "port")
                print json_str(found_blk, "auth")
                print obfs
                print json_str(found_blk, "certificateFile")
                print json_str(found_blk, "keyFile")
                print json_str(found_blk, "echServerKeys")
                print json_str(found_blk, "congestion")
                print json_str(found_blk, "bbrProfile")
                print json_str(found_blk, "brutalUp")
                print json_str(found_blk, "brutalDown")
            }
        ' "$CONFIG" 2>/dev/null || true)
    fi

    raw="${raw//$'\r'/}"
    [ -n "$raw" ] || return 1
    local _flag=""
    {
        IFS= read -r _flag || true
        IFS= read -r _HY2_META_PORT || true
        IFS= read -r _HY2_META_AUTH || true
        IFS= read -r _HY2_META_OBFS || true
        IFS= read -r _HY2_META_CERT || true
        IFS= read -r _HY2_META_KEY || true
        IFS= read -r _HY2_META_ECH_KEYS || true
        IFS= read -r _HY2_META_CC || true
        IFS= read -r _HY2_META_BBR_PROF || true
        IFS= read -r _HY2_META_BRUTAL_UP || true
        IFS= read -r _HY2_META_BRUTAL_DOWN || true
    } <<< "$raw"
    [ "$_flag" = "1" ] || return 1
    _HY2_META_FOUND=1
    return 0
}

hy2_uri_encode() {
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

hy2_random_secret() {
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16
}

hy2_check_udp_port_conflict() {
    local port="$1" h3_port="${2:-}" cur_hy2_port="${3:-}" line=""
    if [ -n "$h3_port" ] && [ "$port" = "$h3_port" ]; then
        echo "与原生 XHTTP-H3 UDP 端口 (${h3_port}) 冲突"
        return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    else
        return 1
    fi
    [ -z "$line" ] && return 1
    if [ -n "$cur_hy2_port" ] && [ "$port" = "$cur_hy2_port" ]; then
        line=$(printf '%s\n' "$line" | grep -vE '"xray"|[0-9]+/xray' || true)
        [ -z "$line" ] && return 1
    fi
    echo "$line"
    return 0
}

hy2_pick_default_port() {
    local h3_port="${1:-}" xc_port="${2:-}" xt_port="${3:-}" socks_port="${4:-}" cur_port="${5:-}"
    local cand=""
    for cand in 18443 24443 34443 2087 2096 8444; do
        [ -n "$xc_port" ] && [ "$cand" = "$xc_port" ] && continue
        [ -n "$xt_port" ] && [ "$cand" = "$xt_port" ] && continue
        [ -n "$socks_port" ] && [ "$cand" = "$socks_port" ] && continue
        if [ "$cand" = "443" ] || [ "$cand" = "8443" ] || [ "$cand" = "8080" ] || [ "$cand" = "40000" ]; then
            continue
        fi
        if ! hy2_check_udp_port_conflict "$cand" "$h3_port" "$cur_port" >/dev/null 2>&1; then
            echo "$cand"
            return 0
        fi
    done
    echo "18443"
    return 0
}

cert_compute_der_sha256() {
    local cert_file="${1:-}" tmp_der pin=""
    [ -n "$cert_file" ] && [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1 || return 1
    tmp_der=$(mktemp)
    if openssl x509 -in "$cert_file" -outform der -out "$tmp_der" 2>/dev/null; then
        if declare -F compute_sha256 >/dev/null 2>&1; then
            pin=$(compute_sha256 "$tmp_der")
        elif command -v sha256sum >/dev/null 2>&1; then
            pin=$(sha256sum "$tmp_der" | awk '{print tolower($1)}')
        elif command -v openssl >/dev/null 2>&1; then
            pin=$(openssl dgst -sha256 "$tmp_der" | awk '{print tolower($NF)}')
        fi
    fi
    rm -f "$tmp_der"
    [ -n "$pin" ] || return 1
    printf '%s' "$pin"
}

hy2_cert_is_ca_signed() {
    local cert_file="$1" issuer="" subj=""
    [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1 || return 1
    issuer=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)
    subj=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' || true)
    [ -n "$issuer" ] && [ "$issuer" != "$subj" ]
}

_hy2_is_bare_ip() {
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

_hy2_cert_has_dns_san() {
    local cert_file="${1:-}"
    [ -n "$cert_file" ] && [ -f "$cert_file" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1

    local san_raw="" has_dns=0 has_ip=0
    san_raw=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null || true)
    if ! printf '%s\n' "$san_raw" | grep -qE 'DNS:|IP Address:'; then
        san_raw=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' || true)
    fi

    if printf '%s\n' "$san_raw" | grep -q 'DNS:'; then
        has_dns=1
    fi
    if printf '%s\n' "$san_raw" | grep -q 'IP Address:'; then
        has_ip=1
    fi

    # Self-signed cert carrying an IP SAN (e.g. hy2_self.crt with dummy DNS:www.bing.com,IP:<vps_ip>)
    if [ "$has_ip" -eq 1 ] && ! hy2_cert_is_ca_signed "$cert_file"; then
        return 1
    fi
    if [ "$has_dns" -eq 1 ]; then
        return 0
    fi
    if [ "$has_ip" -eq 1 ]; then
        return 1
    fi

    local cn=""
    cn=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p' | sed -E 's#[,/].*$##' | tr -d ' \t\r\n' || true)
    if [ -n "$cn" ] && ! _hy2_is_bare_ip "$cn" && [[ "$cn" == *.* ]]; then
        return 0
    fi
    return 1
}

hy2_cert_is_trusted_domain() {
    local cert_file="$1" sni="${2:-}"
    [ -n "$sni" ] || return 1
    [[ "$sni" == \*.* ]] && return 1
    [[ "$sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 1
    [[ "$sni" == *:* ]] && return 1
    hy2_cert_is_ca_signed "$cert_file"
}

hy2_ensure_cert() {
    local force_self="${1:-0}" ip="${2:-127.0.0.1}"
    local cert_file="" key_file="" _tag
    for _tag in "xhttp-cdn-443-in" "xhttp-direct-in"; do
        cert_file=$(get_inbound_field "$_tag" "cert" 2>/dev/null || true)
        if [ -n "$cert_file" ] && [ -f "$cert_file" ]; then
            key_file=$(jq -r --arg t "$_tag" '(.inbounds // [])[] | select(.tag==$t) | .streamSettings.tlsSettings.certificates[0].keyFile // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
            if [ -n "$key_file" ] && [ -f "$key_file" ]; then
                HY2_CERT_FILE="$cert_file"
                HY2_KEY_FILE="$key_file"
                return 0
            fi
        fi
    done
    if [ -f "/etc/xray/cert/cert.crt" ] && [ -f "/etc/xray/cert/private.key" ]; then
        HY2_CERT_FILE="/etc/xray/cert/cert.crt"
        HY2_KEY_FILE="/etc/xray/cert/private.key"
        return 0
    fi
    if [ -f "/etc/xray/cert/hy2_self.crt" ] && [ -f "/etc/xray/cert/hy2_self.key" ]; then
        HY2_CERT_FILE="/etc/xray/cert/hy2_self.crt"
        HY2_KEY_FILE="/etc/xray/cert/hy2_self.key"
        return 0
    fi

    if [ "$force_self" != "1" ]; then
        echo -e "${YELLOW}⚠️ 未检测到 /etc/xray/cert/cert.crt 域名证书。${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 生成自签名 EC 证书 (即开即用，分享链接自动带 insecure=1)"
        echo -e "  ${GREEN}2.${PLAIN} 前往申请正式域名证书 (xm cert issue)"
        echo -e "  ${GREEN}0.${PLAIN} 取消"
        local c=""
        read_tty -r -p "请选择 [0-2，默认 1]: " c || return 1
        c=$(echo "$c" | tr -d ' \t\r\n')
        [ -z "$c" ] && c="1"
        case "$c" in
            1) ;;
            2)
                manage_cert issue || return 1
                if [ -f "/etc/xray/cert/cert.crt" ] && [ -f "/etc/xray/cert/private.key" ]; then
                    HY2_CERT_FILE="/etc/xray/cert/cert.crt"
                    HY2_KEY_FILE="/etc/xray/cert/private.key"
                    return 0
                fi
                return 1
                ;;
            *) return 1 ;;
        esac
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少 openssl，无法生成自签名证书！${PLAIN}"
        return 1
    fi
    mkdir -p /etc/xray/cert
    local san_val="" _tmp_ocnf=""
    if [[ "$ip" == *:* ]] || [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        san_val="DNS:www.bing.com,IP:${ip}"
    else
        san_val="DNS:${ip}"
    fi
    _tmp_ocnf=$(mktemp)
    cat > "$_tmp_ocnf" << EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = v3_ext
[dn]
CN = www.bing.com
[v3_ext]
subjectAltName = ${san_val}
EOF
    if OPENSSL_CONF="$_tmp_ocnf" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -config "$_tmp_ocnf" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1 || \
       OPENSSL_CONF="$_tmp_ocnf" openssl req -x509 -newkey rsa:2048 -days 3650 -nodes \
        -config "$_tmp_ocnf" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1; then
        rm -f "$_tmp_ocnf"
        chmod 600 /etc/xray/cert/hy2_self.key
        chmod 644 /etc/xray/cert/hy2_self.crt
        HY2_CERT_FILE="/etc/xray/cert/hy2_self.crt"
        HY2_KEY_FILE="/etc/xray/cert/hy2_self.key"
        echo -e "${GREEN}✅ 已生成 Hysteria2 自签名证书: /etc/xray/cert/hy2_self.crt${PLAIN}"
        return 0
    fi
    rm -f "$_tmp_ocnf"
    echo -e "${RED}❌ 生成自签名证书失败！${PLAIN}"
    return 1
}

hy2_load_hop_meta() {
    HY2_HOP_ENABLED="0"
    HY2_HOP_DISABLED="0"
    HY2_HOP_RANGE=""
    HY2_HOP_TARGET=""
    if [ -f "$HY2_HOP_CONF" ]; then
        local _en _dis _rg _tg
        _en=$(grep -E '^HY2_HOP_ENABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _dis=$(grep -E '^HY2_HOP_DISABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _rg=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        _tg=$(grep -E '^HY2_HOP_TARGET=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        [ "$_en" = "1" ] && HY2_HOP_ENABLED="1"
        if [ "$_dis" = "1" ] || [ "$_en" = "0" ]; then
            HY2_HOP_DISABLED="1"
        fi
        [ -n "$_rg" ] && HY2_HOP_RANGE="$_rg"
        [ -n "$_tg" ] && HY2_HOP_TARGET="$_tg"
    fi
}

hy2_normalize_hop_range() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d ' \t\r\n"' | tr ':' '-')
    case "$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')" in
        ""|keep) printf '%s' ""; return 0 ;;
        0|off|no|n|none|disable|disabled|false) printf '%s' "off"; return 0 ;;
        1|on|yes|y|true|default) raw="$HY2_HOP_DEFAULT_RANGE" ;;
    esac
    local IFS=',' seg s e out=""
    for seg in $raw; do
        if [[ ! "$seg" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            return 1
        fi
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

hy2_validate_hop_conflicts() {
    local norm_range="$1" h3_port="${2:-}" hy2_port="${3:-}"
    local IFS=',' seg s e
    for seg in $norm_range; do
        s="${seg%-*}"
        e="${seg#*-}"
        if [[ "$h3_port" =~ ^[0-9]+$ ]] && [ "$h3_port" -ge "$s" ] && [ "$h3_port" -le "$e" ]; then
            echo "范围 ${seg} 包含了 XHTTP-H3 正在监听的 ${h3_port}/udp，会劫持 H3 流量（请避开 ${h3_port}，推荐 ${HY2_HOP_DEFAULT_RANGE}）"
            return 1
        fi
        if command -v ss >/dev/null 2>&1; then
            local hit=""
            hit=$(ss -H -ulpn 2>/dev/null | awk -v s="$s" -v e="$e" -v hp="${hy2_port:-0}" '
                {
                    n = split($4, a, ":");
                    p = a[n] + 0;
                    if (p >= s && p <= e && p != hp && $0 !~ /"xray"/) {
                        print p " (" $6 ")";
                        exit;
                    }
                }
            ' || true)
            if [ -n "$hit" ]; then
                echo "范围 ${seg} 内存在其他非 Xray 进程正在监听的 UDP 端口: ${hit}"
                return 1
            fi
        fi
    done
    return 0
}

hy2_is_udp_port_used_by_other_inbound() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]+$ ]] && [ -f "$CONFIG" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        jq -e --argjson p "$p" '
            (.inbounds // []) | any(
                .tag != "hysteria2-in" and (.port // 0) == $p and
                ((.protocol == "hysteria") or (.tag == "xhttp-h3-in") or ((.streamSettings.network // "") == "hysteria") or ((.streamSettings.tlsSettings.alpn // []) | index("h3")))
            )
        ' "$CONFIG" >/dev/null 2>&1
        return $?
    fi
    if declare -F get_inbound_field >/dev/null 2>&1; then
        local h3_p
        h3_p=$(get_inbound_field "xhttp-h3-in" "port" 2>/dev/null || true)
        [ -n "$h3_p" ] && [ "$h3_p" = "$p" ] && return 0
    fi
    return 1
}

hy2_close_udp_port() {
    local port="${1:-}"
    [[ "$port" =~ ^[0-9]+$ ]] || return 0
    hy2_is_udp_port_used_by_other_inbound "$port" && return 0
    if declare -F close_firewall_port_xm >/dev/null 2>&1; then
        close_firewall_port_xm "$port" udp >/dev/null 2>&1 || true
    elif command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "${port}/udp" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        if firewall-cmd --remove-port="${port}/udp" --permanent >/dev/null 2>&1; then
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

hy2_open_firewall_hop_range() {
    local norm_range="${1:-}" target_port="${2:-}"
    [ -n "$norm_range" ] || return 0
    local IFS=',' seg seg_colon
    if declare -F open_firewall_port_xm >/dev/null 2>&1; then
        [[ "$target_port" =~ ^[0-9]+$ ]] && open_firewall_port_xm udp "$target_port" >/dev/null 2>&1 || true
        for seg in $norm_range; do
            open_firewall_port_xm udp "$seg" >/dev/null 2>&1 || true
        done
    else
        if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
            for seg in $norm_range; do
                seg_colon="${seg//-/:}"
                ufw allow "${seg_colon}/udp" >/dev/null 2>&1 || true
            done
        elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
            for seg in $norm_range; do
                firewall-cmd --add-port="${seg}/udp" --permanent >/dev/null 2>&1 || true
            done
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
        if [ -x "${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}" ]; then
            "${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}" >/dev/null 2>&1 || true
        fi
    fi
}

hy2_remove_firewall_hop_range() {
    local old_range="${1:-}"
    [ -n "$old_range" ] || return 0
    local IFS=',' seg seg_colon
    if declare -F close_firewall_port_xm >/dev/null 2>&1; then
        for seg in $old_range; do
            close_firewall_port_xm "$seg" udp >/dev/null 2>&1 || true
        done
        return 0
    fi
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in $old_range; do
            seg_colon="${seg//-/:}"
            ufw delete allow "${seg_colon}/udp" >/dev/null 2>&1 || true
        done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local changed=0
        for seg in $old_range; do
            if firewall-cmd --remove-port="${seg}/udp" --permanent >/dev/null 2>&1; then
                changed=1
            fi
        done
        [ "$changed" -eq 1 ] && firewall-cmd --reload >/dev/null 2>&1 || true
    fi
}

_hy2_xtables_hop_family_live() {
    local b="$1" exp_tg="${2:-}" xt_chain="" xt_pre=""
    command -v "$b" >/dev/null 2>&1 || return 1
    xt_chain=$("$b" -t nat -S XRAY_HY2_HOP 2>/dev/null || true)
    [ -n "$xt_chain" ] || return 1
    printf '%s\n' "$xt_chain" | grep -qiE '(-j|--jump)[[:space:]]+REDIRECT' || return 1
    if [[ "$exp_tg" =~ ^[0-9]+$ ]] && printf '%s\n' "$xt_chain" | grep -q -- '--to-ports'; then
        printf '%s\n' "$xt_chain" | grep -qE -- "--to-ports[[:space:]]+${exp_tg}([[:space:]]|$)" || return 1
    fi
    xt_pre=$("$b" -t nat -S PREROUTING 2>/dev/null || true)
    if [ -n "$xt_pre" ]; then
        printf '%s\n' "$xt_pre" | grep -q 'XRAY_HY2_HOP' || return 1
    fi
    return 0
}

hy2_is_hop_rule_live() {
    local exp_tg="${1:-}" nft_out=""
    if [ -z "$exp_tg" ]; then
        hy2_load_hop_meta
        exp_tg="${HY2_HOP_TARGET:-}"
    fi
    if command -v nft >/dev/null 2>&1; then
        nft_out=$(nft list table inet xray_hy2_hop 2>/dev/null || true)
        if [ -n "$nft_out" ] && printf '%s\n' "$nft_out" | grep -qi 'redirect'; then
            if [[ "$exp_tg" =~ ^[0-9]+$ ]] && printf '%s\n' "$nft_out" | grep -qiE 'redirect[[:space:]]+to[[:space:]]*:[0-9]+'; then
                if printf '%s\n' "$nft_out" | grep -qiE "redirect[[:space:]]+to[[:space:]]*:${exp_tg}([^0-9]|$)"; then
                    return 0
                fi
            else
                return 0
            fi
        fi
    fi
    if _hy2_xtables_hop_family_live iptables "$exp_tg"; then
        return 0
    fi
    if _hy2_xtables_hop_family_live ip6tables "$exp_tg"; then
        if ! command -v iptables >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1 || ! ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
            return 0
        fi
    fi
    return 1
}

_hy2_apply_conntrack_tuning() {
    if declare -F apply_conntrack_tuning >/dev/null 2>&1; then
        apply_conntrack_tuning >/dev/null 2>&1 || true
        return 0
    fi
    local proc_nf="${XM_PROC_NETFILTER_DIR:-}"
    if [ -z "$proc_nf" ]; then
        if [ -n "${XM_TEST_PROC_SYS:-}" ]; then
            proc_nf="${XM_TEST_PROC_SYS}/net/netfilter"
        elif [ -n "${XM_PROC_SYS_ROOT:-}" ]; then
            proc_nf="${XM_PROC_SYS_ROOT}/net/netfilter"
        else
            proc_nf="/proc/sys/net/netfilter"
        fi
    fi
    local hash_file="${XM_NF_HASHSIZE_FILE:-${XM_TEST_SYS_HASHSIZE:-/sys/module/nf_conntrack/parameters/hashsize}}"
    local meminfo_file="${XM_MEMINFO_FILE:-/proc/meminfo}"
    local mem_mb=0 mem_kb=0 target_max=131072 target_hash=32768 cur_max=0 cur_hash=0

    if [[ "${XM_TEST_MEM_MB:-}" =~ ^[0-9]+$ ]] && [ "$XM_TEST_MEM_MB" -gt 0 ]; then
        mem_mb="$XM_TEST_MEM_MB"
    elif [ -r "$meminfo_file" ]; then
        mem_kb=$(awk '/^MemTotal:/{print $2; exit}' "$meminfo_file" 2>/dev/null || echo 0)
        if [[ "$mem_kb" =~ ^[0-9]+$ ]] && [ "$mem_kb" -gt 0 ]; then
            mem_mb=$((mem_kb / 1024))
        fi
    fi
    [ "$mem_mb" -gt 0 ] || mem_mb=1024

    if [ "$mem_mb" -lt 512 ]; then
        target_max=65536
    elif [ "$mem_mb" -lt 2048 ]; then
        target_max=131072
    else
        target_max=262144
    fi
    target_hash=$((target_max / 4))

    if [ ! -e "${proc_nf}/nf_conntrack_max" ]; then
        if [ -n "${XM_TEST_MEM_MB:-}" ] && command -v sysctl >/dev/null 2>&1; then
            cur_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null | tr -d ' \t\r\n' || echo 0)
            [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
            if [ "$cur_max" -lt "$target_max" ]; then
                sysctl -qw "net.netfilter.nf_conntrack_max=${target_max}" >/dev/null 2>&1 || true
            fi
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout=20" >/dev/null 2>&1 || true
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout_stream=60" >/dev/null 2>&1 || true
        fi
        return 0
    fi

    cur_max=$(tr -d ' \t\r\n' < "${proc_nf}/nf_conntrack_max" 2>/dev/null || echo 0)
    [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
    if [ "$cur_max" -lt "$target_max" ]; then
        printf '%s\n' "$target_max" > "${proc_nf}/nf_conntrack_max" 2>/dev/null || \
            sysctl -qw "net.netfilter.nf_conntrack_max=${target_max}" >/dev/null 2>&1 || true
    fi
    if [ -e "$hash_file" ]; then
        cur_hash=$(tr -d ' \t\r\n' < "$hash_file" 2>/dev/null || echo 0)
        [[ "$cur_hash" =~ ^[0-9]+$ ]] || cur_hash=0
        if [ "$cur_hash" -lt "$target_hash" ]; then
            printf '%s\n' "$target_hash" > "$hash_file" 2>/dev/null || true
        fi
    fi
    if [ -e "${proc_nf}/nf_conntrack_udp_timeout" ]; then
        printf '20\n' > "${proc_nf}/nf_conntrack_udp_timeout" 2>/dev/null || \
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout=20" >/dev/null 2>&1 || true
    fi
    if [ -e "${proc_nf}/nf_conntrack_udp_timeout_stream" ]; then
        printf '60\n' > "${proc_nf}/nf_conntrack_udp_timeout_stream" 2>/dev/null || \
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout_stream=60" >/dev/null 2>&1 || true
    fi
    return 0
}

hy2_ensure_hop_rules_live() {
    hy2_load_hop_meta
    [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] || return 0

    local cfg_port="" target_port=""
    if _hy2_extract_inbound_meta && [[ "$_HY2_META_PORT" =~ ^[0-9]+$ ]]; then
        cfg_port="$_HY2_META_PORT"
    fi
    target_port="${cfg_port:-$HY2_HOP_TARGET}"
    [[ "$target_port" =~ ^[0-9]+$ ]] || return 1

    if [ -n "$cfg_port" ] && [ "$HY2_HOP_TARGET" != "$cfg_port" ]; then
        local _prev_hop_tg="$HY2_HOP_TARGET"
        if [ -d "$(dirname "$HY2_HOP_CONF")" ]; then
            (
                umask 077
                cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="1"
HY2_HOP_DISABLED="0"
HY2_HOP_RANGE="${HY2_HOP_RANGE}"
HY2_HOP_TARGET="${cfg_port}"
EOF
            ) 2>/dev/null || true
            chmod 600 "$HY2_HOP_CONF" 2>/dev/null || true
        fi
        HY2_HOP_TARGET="$cfg_port"
        if [[ "$_prev_hop_tg" =~ ^[0-9]+$ ]] && [ "$_prev_hop_tg" != "$cfg_port" ]; then
            hy2_close_udp_port "$_prev_hop_tg"
        fi
        if declare -F open_firewall_port_xm >/dev/null 2>&1; then
            open_firewall_port_xm udp "$cfg_port" >/dev/null 2>&1 || true
        fi
    fi

    if [ ! -x "$HY2_HOP_SCRIPT" ] || ! grep -q 'tune_conntrack' "$HY2_HOP_SCRIPT" 2>/dev/null; then
        hy2_write_hop_apply_script 2>/dev/null || true
    fi

    if hy2_is_hop_rule_live "$target_port"; then
        _hy2_apply_conntrack_tuning
        return 0
    fi

    if [ ! -x "$HY2_HOP_SCRIPT" ]; then
        hy2_write_hop_apply_script || return 1
    fi
    if [ -x "${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}" ]; then
        "${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}" >/dev/null 2>&1 || true
    fi
    "$HY2_HOP_SCRIPT" start >/dev/null 2>&1 || return 1
    _hy2_apply_conntrack_tuning
    hy2_is_hop_rule_live "$target_port"
}

hy2_clear_netfilter_hop_now() {
    local b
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
}

hy2_write_hop_apply_script() {
    mkdir -p "$(dirname "$HY2_HOP_SCRIPT")"
    cat > "$HY2_HOP_SCRIPT" << 'HOP_SCRIPT'
#!/bin/bash
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
CONF="${HY2_HOP_CONF:-/etc/xray/hy2_hop.conf}"
NFT_APPLY="${NFT_PORTS_SCRIPT:-/etc/xray/nft_ports_apply.sh}"
ACTION="${1:-start}"

clear_rules() {
    local b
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
}

apply_xtables_family() {
    local b="$1"
    [ "$b" = "ip6tables" ] && [ ! -f /proc/net/if_inet6 ] && return 1
    command -v "$b" >/dev/null 2>&1 || return 1
    "$b" -t nat -L PREROUTING >/dev/null 2>&1 || return 1
    "$b" -t nat -N XRAY_HY2_HOP 2>/dev/null || true
    "$b" -t nat -F XRAY_HY2_HOP
    local seg seg_c
    local -a SEGS=()
    IFS=',' read -r -a SEGS <<< "$RG"
    for seg in "${SEGS[@]}"; do
        seg_c="${seg//-/:}"
        "$b" -t nat -A XRAY_HY2_HOP -p udp --dport "$seg_c" -j REDIRECT --to-ports "$TG" || return 1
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

tune_conntrack() {
    local proc_nf="${XM_PROC_NETFILTER_DIR:-}"
    if [ -z "$proc_nf" ]; then
        if [ -n "${XM_TEST_PROC_SYS:-}" ]; then
            proc_nf="${XM_TEST_PROC_SYS}/net/netfilter"
        elif [ -n "${XM_PROC_SYS_ROOT:-}" ]; then
            proc_nf="${XM_PROC_SYS_ROOT}/net/netfilter"
        else
            proc_nf="/proc/sys/net/netfilter"
            [ -e "${proc_nf}/nf_conntrack_max" ] || modprobe nf_conntrack 2>/dev/null || true
        fi
    fi
    local hash_file="${XM_NF_HASHSIZE_FILE:-${XM_TEST_SYS_HASHSIZE:-/sys/module/nf_conntrack/parameters/hashsize}}"
    local meminfo_file="${XM_MEMINFO_FILE:-/proc/meminfo}"
    local mem_mb=0 mem_kb=0 target_max=131072 target_hash=32768 cur_max=0 cur_hash=0

    if [[ "${XM_TEST_MEM_MB:-}" =~ ^[0-9]+$ ]] && [ "$XM_TEST_MEM_MB" -gt 0 ]; then
        mem_mb="$XM_TEST_MEM_MB"
    elif [ -r "$meminfo_file" ]; then
        mem_kb=$(awk '/^MemTotal:/{print $2; exit}' "$meminfo_file" 2>/dev/null || echo 0)
        if [[ "$mem_kb" =~ ^[0-9]+$ ]] && [ "$mem_kb" -gt 0 ]; then
            mem_mb=$((mem_kb / 1024))
        fi
    fi
    [ "$mem_mb" -gt 0 ] || mem_mb=1024

    if [ "$mem_mb" -lt 512 ]; then
        target_max=65536
    elif [ "$mem_mb" -lt 2048 ]; then
        target_max=131072
    else
        target_max=262144
    fi
    target_hash=$((target_max / 4))

    if [ ! -e "${proc_nf}/nf_conntrack_max" ]; then
        if [ -n "${XM_TEST_MEM_MB:-}" ] && command -v sysctl >/dev/null 2>&1; then
            cur_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null | tr -d ' \t\r\n' || echo 0)
            [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
            if [ "$cur_max" -lt "$target_max" ]; then
                sysctl -qw "net.netfilter.nf_conntrack_max=${target_max}" >/dev/null 2>&1 || true
            fi
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout=20" >/dev/null 2>&1 || true
            sysctl -qw "net.netfilter.nf_conntrack_udp_timeout_stream=60" >/dev/null 2>&1 || true
        fi
        return 0
    fi

    cur_max=$(cat "${proc_nf}/nf_conntrack_max" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
    [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
    if [ "$cur_max" -lt "$target_max" ]; then
        if [ -n "${XM_PROC_NETFILTER_DIR:-}${XM_TEST_PROC_SYS:-}${XM_PROC_SYS_ROOT:-}" ]; then
            printf '%s\n' "$target_max" > "${proc_nf}/nf_conntrack_max" 2>/dev/null || true
        else
            printf '%s\n' "$target_max" > "${proc_nf}/nf_conntrack_max" 2>/dev/null || \
                sysctl -qw "net.netfilter.nf_conntrack_max=${target_max}" >/dev/null 2>&1 || true
        fi
    fi

    if [ -e "$hash_file" ]; then
        cur_hash=$(cat "$hash_file" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
        [[ "$cur_hash" =~ ^[0-9]+$ ]] || cur_hash=0
        if [ "$cur_hash" -lt "$target_hash" ]; then
            printf '%s\n' "$target_hash" > "$hash_file" 2>/dev/null || true
        fi
    fi

    if [ -e "${proc_nf}/nf_conntrack_udp_timeout" ]; then
        if [ -n "${XM_PROC_NETFILTER_DIR:-}${XM_TEST_PROC_SYS:-}${XM_PROC_SYS_ROOT:-}" ]; then
            printf '20\n' > "${proc_nf}/nf_conntrack_udp_timeout" 2>/dev/null || true
        else
            printf '20\n' > "${proc_nf}/nf_conntrack_udp_timeout" 2>/dev/null || \
                sysctl -qw "net.netfilter.nf_conntrack_udp_timeout=20" >/dev/null 2>&1 || true
        fi
    fi

    if [ -e "${proc_nf}/nf_conntrack_udp_timeout_stream" ]; then
        if [ -n "${XM_PROC_NETFILTER_DIR:-}${XM_TEST_PROC_SYS:-}${XM_PROC_SYS_ROOT:-}" ]; then
            printf '60\n' > "${proc_nf}/nf_conntrack_udp_timeout_stream" 2>/dev/null || true
        else
            printf '60\n' > "${proc_nf}/nf_conntrack_udp_timeout_stream" 2>/dev/null || \
                sysctl -qw "net.netfilter.nf_conntrack_udp_timeout_stream=60" >/dev/null 2>&1 || true
        fi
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

if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    apply_xtables_family iptables && APPLIED=1
    apply_xtables_family ip6tables && APPLIED=1
fi

if [ "$APPLIED" -ne 1 ]; then
    clear_rules
    exit 1
fi
[ -x "$NFT_APPLY" ] && "$NFT_APPLY" >/dev/null 2>&1 || true
tune_conntrack
exit 0
HOP_SCRIPT
    chmod 700 "$HY2_HOP_SCRIPT"
}

hy2_hop_teardown() {
    hy2_load_hop_meta
    local prev_range="$HY2_HOP_RANGE"
    if is_systemd && [ -f "$HY2_HOP_UNIT" ]; then
        systemctl stop xray-hy2-hop.service >/dev/null 2>&1 || true
        systemctl disable xray-hy2-hop.service >/dev/null 2>&1 || true
        rm -f "$HY2_HOP_UNIT"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    hy2_clear_netfilter_hop_now
    [ -n "$prev_range" ] && hy2_remove_firewall_hop_range "$prev_range"
    rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
}

hy2_hop_disable() {
    hy2_hop_teardown
    mkdir -p "$(dirname "$HY2_HOP_CONF")"
    cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="0"
HY2_HOP_DISABLED="1"
HY2_HOP_RANGE=""
HY2_HOP_TARGET=""
EOF
    chmod 600 "$HY2_HOP_CONF"
}

hy2_hop_setup() {
    local raw_range="$1" target_port="$2" h3_port="${3:-}"
    local norm_range conflict_msg=""
    if ! norm_range=$(hy2_normalize_hop_range "$raw_range") || [ -z "$norm_range" ] || [ "$norm_range" = "off" ]; then
        echo -e "${RED}❌ 端口跳跃范围格式无效 (${raw_range})！请使用 1024-65535 之间的 起始-结束 端口段（如 ${HY2_HOP_DEFAULT_RANGE}）。${PLAIN}"
        return 1
    fi
    [ -z "$h3_port" ] && [ -f "$CONFIG" ] && h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    if ! conflict_msg=$(hy2_validate_hop_conflicts "$norm_range" "$h3_port" "$target_port"); then
        echo -e "${RED}❌ 端口跳跃范围冲突: ${conflict_msg}${PLAIN}"
        return 1
    fi

    hy2_load_hop_meta
    local prev_en="$HY2_HOP_ENABLED" prev_rg="$HY2_HOP_RANGE" prev_tg="$HY2_HOP_TARGET"
    if [ -n "$prev_rg" ] && [ "$prev_rg" != "$norm_range" ]; then
        hy2_remove_firewall_hop_range "$prev_rg"
    fi

    hy2_open_firewall_hop_range "$norm_range" "$target_port"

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
    hy2_write_hop_apply_script

    if ! "$HY2_HOP_SCRIPT" start; then
        hy2_remove_firewall_hop_range "$norm_range"
        if [ "$prev_en" = "1" ] && [ -n "$prev_rg" ] && [ -n "$prev_tg" ]; then
            (
                umask 077
                cat > "$HY2_HOP_CONF" << EOF
HY2_HOP_ENABLED="1"
HY2_HOP_DISABLED="0"
HY2_HOP_RANGE="${prev_rg}"
HY2_HOP_TARGET="${prev_tg}"
EOF
            )
            chmod 600 "$HY2_HOP_CONF"
            "$HY2_HOP_SCRIPT" start >/dev/null 2>&1 || true
        else
            rm -f "$HY2_HOP_CONF" "$HY2_HOP_SCRIPT"
        fi
        echo -e "${RED}❌ 当前系统内核不支持 iptables/nftables NAT PREROUTING REDIRECT（常见于受限容器），无法开启服务端端口段转发！${PLAIN}"
        echo -e "${YELLOW}💡 替代方案: 在客户端 v2rayN 节点的“跳跃端口”填入 ${target_port}-${target_port}，即可免服务端转发开启本地源端口自动跳跃。${PLAIN}"
        return 1
    fi

    _hy2_apply_conntrack_tuning

    if declare -F is_systemd >/dev/null 2>&1 && is_systemd; then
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
    return 0
}

_hy2_derive_ech_config_list() {
    local keys="${1:-}"
    [ -n "$keys" ] || return 1
    if declare -F ech_derive_config_list >/dev/null 2>&1; then
        ech_derive_config_list "$keys" 2>/dev/null
        return $?
    fi
    [ -x "$XRAY_BIN" ] || return 1
    local raw cfg
    raw=$("$XRAY_BIN" tls ech -i "$keys" 2>/dev/null || true)
    cfg=$(printf '%s\n' "$raw" | awk '/^ECH config list:/{f=1;next} /^ECH server keys:/{f=2;next} f==1 && NF{print; exit}' | tr -d ' \r\n')
    [ -n "$cfg" ] || return 1
    printf '%s\n' "$cfg"
}

_hy2_extract_sni_from_cert() {
    local cert_file="${1:-}"
    [ -n "$cert_file" ] && [ -f "$cert_file" ] || return 0
    if declare -F extract_sni_from_cert >/dev/null 2>&1; then
        extract_sni_from_cert "$cert_file"
        return 0
    fi
    command -v openssl >/dev/null 2>&1 || return 0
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

_hy2_format_host_for_url() {
    local host="${1:-}"
    if declare -F format_host_for_url >/dev/null 2>&1; then
        format_host_for_url "$host"
        return 0
    fi
    if [[ "$host" == *:* ]] && [[ "$host" != \[*\] ]]; then
        printf '[%s]\n' "$host"
    else
        printf '%s\n' "$host"
    fi
}

hy2_build_share_uri() {
    local ip_arg="${1:-}"
    _hy2_extract_inbound_meta || return 1

    local port="$_HY2_META_PORT" auth="$_HY2_META_AUTH" obfs_pw="$_HY2_META_OBFS" cert_file="$_HY2_META_CERT"
    local sni ip host_addr sni_qs insecure_flag=0 qs=""
    [ -z "$port" ] || [ -z "$auth" ] && return 1

    if [ -n "$ip_arg" ]; then
        ip="$ip_arg"
    elif declare -F fetch_public_ip >/dev/null 2>&1; then
        ip=$(fetch_public_ip)
    else
        ip="127.0.0.1"
    fi
    sni=$(_hy2_extract_sni_from_cert "$cert_file")
    local pin_sha256="" is_ca_ip_cert=0
    if hy2_cert_is_trusted_domain "$cert_file" "$sni"; then
        host_addr=$(_hy2_format_host_for_url "$sni")
        sni_qs="$sni"
        insecure_flag=0
    elif hy2_cert_is_ca_signed "$cert_file"; then
        # CA 签发的泛域名证书 (*.example.com) 或 Let's Encrypt 正式短期 IP 证书
        host_addr=$(_hy2_format_host_for_url "$ip")
        if [[ "$sni" == \*.* ]]; then
            sni_qs="www.${sni#\*.}"
        else
            # 正式 CA IP 证书：走系统根证书 + SAN IP 校验，不写死 pinSHA256 以免 3 天自动续期后指纹变化断连
            sni_qs=""
            is_ca_ip_cert=1
        fi
        insecure_flag=0
    else
        # 自签名证书 (hy2_self.crt)
        host_addr=$(_hy2_format_host_for_url "$ip")
        if [[ "$sni" == \*.* ]]; then
            sni_qs="www.${sni#\*.}"
        elif [ -n "$sni" ] && [[ ! "$sni" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [[ "$sni" != *:* ]]; then
            sni_qs="$sni"
        else
            sni_qs="www.bing.com"
        fi
        insecure_flag=1
        pin_sha256=$(cert_compute_der_sha256 "$cert_file" || true)
    fi

    [ -n "$sni_qs" ] && qs="${qs:+${qs}&}sni=$(hy2_uri_encode "$sni_qs")"
    if [ "$insecure_flag" -eq 1 ]; then
        qs="${qs:+${qs}&}insecure=1"
        [ -n "$pin_sha256" ] && qs="${qs:+${qs}&}pinSHA256=${pin_sha256}"
    fi
    local hy2_ech_keys="$_HY2_META_ECH_KEYS" hy2_ech_cfg=""
    if [ -n "$hy2_ech_keys" ] && [ "$is_ca_ip_cert" -eq 0 ]; then
        hy2_ech_cfg=$(_hy2_derive_ech_config_list "$hy2_ech_keys" || true)
        [ -n "$hy2_ech_cfg" ] && qs="${qs:+${qs}&}ech=$(hy2_uri_encode "$hy2_ech_cfg")"
    fi
    if [ -n "$obfs_pw" ]; then
        qs="${qs:+${qs}&}obfs=salamander&obfs-password=$(hy2_uri_encode "$obfs_pw")"
    fi
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        qs="${qs:+${qs}&}mport=$(hy2_uri_encode "$HY2_HOP_RANGE")"
    fi

    local auth_enc
    auth_enc=$(hy2_uri_encode "$auth")
    if [ -n "$qs" ]; then
        echo "hysteria2://${auth_enc}@${host_addr}:${port}?${qs}#Hysteria2-${port}"
    else
        echo "hysteria2://${auth_enc}@${host_addr}:${port}#Hysteria2-${port}"
    fi
}

hy2_get_current_cc_info() {
    _HY2_CUR_KEY="none"
    _HY2_CUR_CC_BADGE="未开启"
    _HY2_CUR_BADGE="未开启"
    _HY2_CUR_DETAIL="未开启 Hysteria2 节点"
    _HY2_CUR_HOP_LIVE=1
    _hy2_extract_inbound_meta || return 1

    local cc_mode="$_HY2_META_CC" bbr_prof="$_HY2_META_BBR_PROF"
    local brutal_up="$_HY2_META_BRUTAL_UP" brutal_down="$_HY2_META_BRUTAL_DOWN"
    local up_num down_num
    up_num=$(printf '%s' "$brutal_up" | grep -oE '[0-9]+' | head -n1 || true)
    down_num=$(printf '%s' "$brutal_down" | grep -oE '[0-9]+' | head -n1 || true)

    if [ "$cc_mode" = "reno" ]; then
        _HY2_CUR_KEY="reno"
        _HY2_CUR_CC_BADGE="Reno"
        _HY2_CUR_DETAIL="Reno 传统丢包退避 (极度保守)"
    elif [ "$cc_mode" != "bbr" ] && { [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; }; then
        _HY2_CUR_KEY="brutal"
        if [ -n "$up_num" ] && [ -n "$down_num" ]; then
            _HY2_CUR_CC_BADGE="Brutal ${up_num}/${down_num}Mbps"
        else
            _HY2_CUR_CC_BADGE="Brutal ${brutal_up:-?}/${brutal_down:-?}"
        fi
        _HY2_CUR_DETAIL="Brutal 恒定发包 (上行 ${brutal_up:-默认} / 下行 ${brutal_down:-默认})"
    elif [ "$cc_mode" = "bbr" ]; then
        case "$bbr_prof" in
            conservative)
                _HY2_CUR_KEY="conservative"
                _HY2_CUR_CC_BADGE="BBR-conservative"
                _HY2_CUR_DETAIL="BBR - conservative (保守稳健 / 超调抑制与队列排空)"
                ;;
            aggressive)
                _HY2_CUR_KEY="aggressive"
                _HY2_CUR_CC_BADGE="BBR-aggressive"
                _HY2_CUR_DETAIL="BBR - aggressive (激进抢占 / 3.0x 爬坡与 2.5x 窗口)"
                ;;
            *)
                _HY2_CUR_KEY="standard"
                _HY2_CUR_CC_BADGE="BBR-standard"
                _HY2_CUR_DETAIL="BBR - standard (默认综合均衡，防测速断流)"
                ;;
        esac
    else
        _HY2_CUR_KEY="default"
        _HY2_CUR_CC_BADGE="默认协商"
        _HY2_CUR_DETAIL="默认协商 (未显式锁定 BBR，建议锁定 BBR-standard)"
    fi

    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        if hy2_is_hop_rule_live "$_HY2_META_PORT"; then
            _HY2_CUR_HOP_LIVE=1
            _HY2_CUR_BADGE="${_HY2_CUR_CC_BADGE} | 跳跃:${HY2_HOP_RANGE}"
        else
            _HY2_CUR_HOP_LIVE=0
            _HY2_CUR_BADGE="${_HY2_CUR_CC_BADGE} [跳跃规则未生效!]"
        fi
    else
        _HY2_CUR_HOP_LIVE=1
        _HY2_CUR_BADGE="$_HY2_CUR_CC_BADGE"
    fi
    return 0
}

_hy2_print_conntrack_status_line() {
    local ct_dir="${XM_PROC_NETFILTER_DIR:-}"
    if [ -z "$ct_dir" ]; then
        if [ -n "${XM_TEST_PROC_SYS:-}" ]; then
            ct_dir="${XM_TEST_PROC_SYS}/net/netfilter"
        elif [ -n "${XM_PROC_SYS_ROOT:-}" ]; then
            ct_dir="${XM_PROC_SYS_ROOT}/net/netfilter"
        else
            ct_dir="/proc/sys/net/netfilter"
        fi
    fi
    local ct_max_f="${ct_dir}/nf_conntrack_max" ct_cnt_f="${ct_dir}/nf_conntrack_count"
    [ -r "$ct_max_f" ] || return 0

    local ct_max="" ct_cnt="0" ct_pct=0 ct_udp_s="" ct_extra=""
    ct_max=$(tr -d ' \t\r\n' < "$ct_max_f" 2>/dev/null || true)
    [[ "$ct_max" =~ ^[0-9]+$ ]] && [ "$ct_max" -gt 0 ] || return 0
    if [ -r "$ct_cnt_f" ]; then
        ct_cnt=$(tr -d ' \t\r\n' < "$ct_cnt_f" 2>/dev/null || echo 0)
    fi
    [[ "$ct_cnt" =~ ^[0-9]+$ ]] || ct_cnt=0
    ct_pct=$(( ct_cnt * 100 / ct_max ))
    if [ -r "${ct_dir}/nf_conntrack_udp_timeout_stream" ]; then
        ct_udp_s=$(tr -d ' \t\r\n' < "${ct_dir}/nf_conntrack_udp_timeout_stream" 2>/dev/null || true)
        [[ "$ct_udp_s" =~ ^[0-9]+$ ]] && ct_extra=" | UDP流超时: ${ct_udp_s}s"
    fi
    if [ "$ct_pct" -ge 75 ]; then
        echo -e "  连接追踪   : ${YELLOW}${ct_cnt} / ${ct_max} (${ct_pct}%) [⚠️ nf_conntrack 负载偏高 >=75%，可执行 xm bbr 或 xm hy2 hop heal 扩容]${PLAIN}"
    else
        echo -e "  连接追踪   : ${GREEN}${ct_cnt} / ${ct_max} (${ct_pct}%)${PLAIN}${CYAN}${ct_extra}${PLAIN}"
    fi
    return 0
}

hy2_show_status() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           Hysteria2 协议节点状态                 ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if ! _hy2_extract_inbound_meta; then
        echo -e "  节点状态   : ${YELLOW}未开启${PLAIN}"
        _hy2_print_conntrack_status_line
        echo -e "  开启提示   : 执行 ${GREEN}xm hy2 enable${PLAIN} 即可一键开启 Hysteria2 节点。"
        echo -e "${BLUE}==================================================${PLAIN}"
        return 0
    fi
    local port="${_HY2_META_PORT:-未知}" auth="${_HY2_META_AUTH:-未知}" obfs_pw="$_HY2_META_OBFS"
    local cert_file="${_HY2_META_CERT:-未知}" cc_mode="$_HY2_META_CC" bbr_prof="$_HY2_META_BBR_PROF"
    local brutal_up="$_HY2_META_BRUTAL_UP" brutal_down="$_HY2_META_BRUTAL_DOWN"
    local share_uri pin_sha256="" ech_keys_hy2="$_HY2_META_ECH_KEYS" ech_cfg_hy2="" ech_outer_hy2=""
    if [ -n "$ech_keys_hy2" ]; then
        ech_cfg_hy2=$(_hy2_derive_ech_config_list "$ech_keys_hy2" || true)
        if [ -n "$ech_cfg_hy2" ] && declare -F ech_extract_public_name >/dev/null 2>&1; then
            ech_outer_hy2=$(ech_extract_public_name "$ech_cfg_hy2" 2>/dev/null || true)
        fi
    fi
    share_uri=$(hy2_build_share_uri || true)
    if [ -f "$cert_file" ] && command -v openssl >/dev/null 2>&1; then
        if ! hy2_cert_is_ca_signed "$cert_file"; then
            pin_sha256=$(cert_compute_der_sha256 "$cert_file" || true)
        fi
    fi

    hy2_load_hop_meta
    echo -e "  节点状态   : ${GREEN}已开启 (Xray 原生 Hysteria2)${PLAIN}"
    echo -e "  UDP 端口   : ${CYAN}${port}/udp${PLAIN}"
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        if hy2_is_hop_rule_live "$port"; then
            echo -e "  端口跳跃   : ${GREEN}已开启·内核规则已生效${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${port}/udp${PLAIN}，分享链接已自动附带 ${YELLOW}&mport=${HY2_HOP_RANGE}${PLAIN})"
        else
            echo -e "  端口跳跃   : ${RED}[跳跃规则未生效!]${PLAIN} 配置为 ${CYAN}${HY2_HOP_RANGE}/udp -> ${port}/udp${PLAIN}，但内核 PREROUTING 规则缺失或已失步"
            echo -e "  自愈修复   : 执行 ${GREEN}xm hy2 hop heal${PLAIN} 或 ${GREEN}xm restart${PLAIN} 即可一键重载恢复跳跃转发规则"
        fi
    else
        echo -e "  端口跳跃   : ${YELLOW}未开启${PLAIN} (固定单端口，可执行 ${CYAN}xm hy2 hop on${PLAIN} 开启 ${HY2_HOP_DEFAULT_RANGE} 跳跃防单流 QoS)"
    fi
    _hy2_print_conntrack_status_line
    echo -e "  认证密码   : ${CYAN}${auth}${PLAIN}"
    if [ -n "$obfs_pw" ]; then
        echo -e "  UDP 混淆   : ${GREEN}salamander${PLAIN} (密码: ${CYAN}${obfs_pw}${PLAIN})"
    else
        echo -e "  UDP 混淆   : ${YELLOW}未开启 (标准 QUIC 伪装)${PLAIN}"
    fi
    if [ "$cc_mode" = "reno" ]; then
        echo -e "  拥塞控制   : ${CYAN}Reno 传统丢包退避${PLAIN} (极保守；跨洋有丢包时建议 ${GREEN}xm hy2 cc standard${PLAIN})"
    elif [ "$cc_mode" != "bbr" ] && { [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; }; then
        echo -e "  拥塞控制   : ${YELLOW}Brutal 恒定发包${PLAIN} (上行 ${CYAN}${brutal_up:-默认}${PLAIN} / 下行 ${CYAN}${brutal_down:-默认}${PLAIN}；若测速断流可执行 ${GREEN}xm hy2 cc standard${PLAIN})"
    elif [ "$cc_mode" = "bbr" ]; then
        local _prof_label="${bbr_prof:-standard}" _prof_note="默认综合均衡"
        case "$_prof_label" in
            conservative) _prof_note="保守稳健 / 超调抑制" ;;
            aggressive)   _prof_note="激进爬坡 / 强抢带宽" ;;
            *)            _prof_label="standard"; _prof_note="默认综合均衡" ;;
        esac
        echo -e "  拥塞控制   : ${GREEN}BBR 自适应 [${_prof_label}]${PLAIN} (${_prof_note}，服务端已锁定防断流)"
    else
        echo -e "  拥塞控制   : ${YELLOW}默认协商 (未显式锁定 BBR，建议执行 ${GREEN}xm hy2 cc standard${YELLOW} 锁定 BBR)${PLAIN}"
    fi
    echo -e "  TLS 证书   : ${CYAN}${cert_file}${PLAIN}"
    if [ -n "$ech_keys_hy2" ]; then
        echo -e "  TLS ECH    : ${GREEN}已开启${PLAIN} (外层 SNI: ${CYAN}${ech_outer_hy2:-未知}${PLAIN}，分享链接已附带 &ech=)"
    else
        echo -e "  TLS ECH    : ${YELLOW}未开启${PLAIN} (可执行 ${CYAN}xm ech hy2 on${PLAIN} 单独开启)"
    fi
    if [ -n "$pin_sha256" ]; then
        echo -e "  自签指纹   : ${CYAN}${pin_sha256}${PLAIN} ${YELLOW}(Xray 26.11+ 客户端请填 pinnedPeerCertSha256)${PLAIN}"
    fi
    [ -n "$share_uri" ] && echo -e "  分享链接   : ${YELLOW}${share_uri}${PLAIN}"
    echo -e "  真机自检   : 执行 ${GREEN}xm hy2 test${PLAIN} 可本地一键验证 QUIC 握手与端口跳跃规则"
    echo -e "  客户端提示 : ${CYAN}v2rayN 等客户端建议将 Hysteria 上下行带宽填 0/0 以双端启用 BBR 防断流${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
}

hy2_enable() { xm_config_locked hy2_enable_locked "$@"; }

hy2_enable_locked() {
    case "${1:-}" in
        help|-h|--help) hy2_print_help; return 0 ;;
    esac
    load_tunnel_meta
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "${RED}❌ 当前处于容器/Cloudflare Tunnel 穿透模式！${PLAIN}"
        echo -e "${YELLOW}💡 Cloudflare Tunnel 仅支持 HTTP/TCP 代理，无法转发 Hysteria2 所需的公网 UDP 流量；请先在具备公网 UDP 端口的原生 VPS 上运行 xm hy2。${PLAIN}"
        return 1
    fi
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先完成 Xray 安装！${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，请先安装 jq (apt/yum install -y jq) 后重试！${PLAIN}"
        return 1
    fi

    local cli_port="" cli_auth="" cli_obfs="" cli_cc="" cli_bbr_prof="" cli_brutal="" cli_ech_keys="" cli_hop="" no_obfs=0 no_ech=0 no_hop=0 auto_yes=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --port|-p) [ $# -ge 2 ] || { echo -e "${RED}❌ --port 缺少参数！${PLAIN}"; return 1; }; cli_port="$2"; shift 2 ;;
            --auth|-a) [ $# -ge 2 ] || { echo -e "${RED}❌ --auth 缺少参数！${PLAIN}"; return 1; }; cli_auth="$2"; shift 2 ;;
            --obfs) [ $# -ge 2 ] || { echo -e "${RED}❌ --obfs 缺少参数！${PLAIN}"; return 1; }; cli_obfs="$2"; shift 2 ;;
            --no-obfs) no_obfs=1; shift ;;
            --hop|--mport)
                if [ $# -ge 2 ] && [[ "$2" != --* ]]; then
                    cli_hop="$2"; shift 2
                else
                    cli_hop="$HY2_HOP_DEFAULT_RANGE"; shift
                fi
                ;;
            --no-hop) no_hop=1; cli_hop="off"; shift ;;
            --bbr)
                cli_cc="bbr"
                if [ $# -ge 2 ] && [[ "$2" =~ ^(standard|conservative|aggressive|STANDARD|CONSERVATIVE|AGGRESSIVE)$ ]]; then
                    cli_bbr_prof="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
                    shift 2
                else
                    cli_bbr_prof="${cli_bbr_prof:-standard}"
                    shift
                fi
                ;;
            --bbr-profile)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --bbr-profile 缺少参数！${PLAIN}"; return 1; }
                cli_cc="bbr"
                cli_bbr_prof="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
                shift 2
                ;;
            --reno) cli_cc="reno"; cli_bbr_prof=""; cli_brutal=""; shift ;;
            --cc)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --cc 缺少参数！${PLAIN}"; return 1; }
                case "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" in
                    bbr|standard) cli_cc="bbr"; cli_bbr_prof="standard" ;;
                    conservative) cli_cc="bbr"; cli_bbr_prof="conservative" ;;
                    aggressive)   cli_cc="bbr"; cli_bbr_prof="aggressive" ;;
                    reno)         cli_cc="reno"; cli_bbr_prof="" ;;
                    *)            cli_cc="brutal"; cli_brutal="$2" ;;
                esac
                shift 2
                ;;
            --brutal) [ $# -ge 2 ] || { echo -e "${RED}❌ --brutal 缺少参数！${PLAIN}"; return 1; }; cli_cc="brutal"; cli_brutal="$2"; shift 2 ;;
            --ech-keys) [ $# -ge 2 ] || { echo -e "${RED}❌ --ech-keys 缺少参数！${PLAIN}"; return 1; }; cli_ech_keys="$2"; shift 2 ;;
            --no-ech) no_ech=1; shift ;;
            --yes|-y) auto_yes=1; shift ;;
            help|-h|--help) hy2_print_help; return 0 ;;
            *) echo -e "${RED}❌ 未知参数: $1${PLAIN}"; return 1 ;;
        esac
    done

    local cur_hy2_json cur_port cur_auth cur_obfs cur_cc cur_bbr_prof cur_up cur_down cur_ech_keys h3_port xc_port xt_port socks_port default_port ip
    cur_hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    cur_port=$(printf '%s\n' "$cur_hy2_json" | jq -r '.port // empty' 2>/dev/null || true)
    cur_auth=$(printf '%s\n' "$cur_hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty' 2>/dev/null || true)
    cur_obfs=$(printf '%s\n' "$cur_hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' 2>/dev/null | head -n1 || true)
    cur_cc=$(printf '%s\n' "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' 2>/dev/null || true)
    cur_bbr_prof=$(printf '%s\n' "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' 2>/dev/null || true)
    cur_up=$(printf '%s\n' "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_down=$(printf '%s\n' "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_ech_keys=$(printf '%s\n' "$cur_hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty' 2>/dev/null || true)
    if [ "$no_ech" -eq 1 ]; then
        cur_ech_keys=""
        load_ech_meta
        HY2_ECH_DISABLED="1"
        save_ech_meta
    elif [ -n "$cli_ech_keys" ]; then
        if ! ech_derive_config_list "$cli_ech_keys" >/dev/null 2>&1; then
            echo -e "${RED}❌ --ech-keys 格式无效，无法通过 xray tls ech 校验！${PLAIN}"
            return 1
        fi
        cur_ech_keys="$cli_ech_keys"
        load_ech_meta
        HY2_ECH_DISABLED="0"
        save_ech_meta
    elif [ -z "$cur_hy2_json" ] && [ -z "$cur_ech_keys" ]; then
        load_ech_meta
        if [ "$HY2_ECH_DISABLED" != "1" ]; then
            local _inh_sni="$ECH_DEFAULT_OUTER_SNI" _dir_k="" _dir_c="" _dir_o=""
            if declare -F ech_get_inbound_keys >/dev/null 2>&1; then
                _dir_k=$(ech_get_inbound_keys "xhttp-cdn-443-in" 2>/dev/null || true)
                [ -z "$_dir_k" ] && _dir_k=$(ech_get_inbound_keys "xhttp-direct-in" 2>/dev/null || true)
                if [ -n "$_dir_k" ] && declare -F ech_derive_config_list >/dev/null 2>&1 && declare -F ech_extract_public_name >/dev/null 2>&1; then
                    _dir_c=$(ech_derive_config_list "$_dir_k" 2>/dev/null || true)
                    [ -n "$_dir_c" ] && _dir_o=$(ech_extract_public_name "$_dir_c" 2>/dev/null || true)
                    [ -n "$_dir_o" ] && _inh_sni="$_dir_o"
                fi
            fi
            if ech_generate_pair "$_inh_sni" >/dev/null 2>&1; then
                cur_ech_keys="$_ECH_GEN_KEYS"
            fi
        fi
    fi
    h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    xc_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
    [ -z "$xc_port" ] && xc_port=$(get_inbound_field "xhttp-direct-in" "port")
    xt_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    socks_port=$(jq -r '(.outbounds // [])[] | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)' "$CONFIG" 2>/dev/null | head -n1 || true)
    ip=$(fetch_public_ip)

    if [ -n "$cur_port" ]; then
        default_port="$cur_port"
    else
        default_port=$(hy2_pick_default_port "$h3_port" "$xc_port" "$xt_port" "$socks_port" "$cur_port")
    fi

    local hy2_port="" hy2_auth="" hy2_obfs="" brutal_up="" brutal_down="" conflict=""
    if [ -n "$cli_port" ]; then
        if [[ ! "$cli_port" =~ ^[0-9]+$ ]] || [ "$cli_port" -lt 1 ] || [ "$cli_port" -gt 65535 ]; then
            echo -e "${RED}❌ 无效 UDP 端口: ${cli_port}${PLAIN}"; return 1
        fi
        if conflict=$(hy2_check_udp_port_conflict "$cli_port" "$h3_port" "$cur_port"); then
            echo -e "${RED}❌ UDP 端口 ${cli_port} 不可用: ${conflict}${PLAIN}"; return 1
        fi
        hy2_port="$cli_port"
    elif [ "$auto_yes" -eq 1 ]; then
        if conflict=$(hy2_check_udp_port_conflict "$default_port" "$h3_port" "$cur_port"); then
            echo -e "${RED}❌ 默认 UDP 端口 ${default_port} 不可用: ${conflict}${PLAIN}"; return 1
        fi
        hy2_port="$default_port"
    else
        echo -e "${CYAN}📌 当前已有入站端口: XHTTP-TCP=${xc_port:-443}/tcp, XHTTP-H3=${h3_port:-8443}/udp${xt_port:+, Tunnel=${xt_port}/tcp}${PLAIN}"
        if [ -n "$cur_port" ]; then
            echo -e "   (当前 Hysteria2 使用 ${GREEN}${cur_port}/udp${PLAIN}，直接回车保持不变)"
        else
            echo -e "   (为避免与 443/8443 等已有端口冲突，默认使用独立 UDP 端口 ${GREEN}${default_port}/udp${PLAIN})"
        fi
        while true; do
            local input_port=""
            read_tty -r -p "请输入 Hysteria2 UDP 监听端口 [1-65535，默认 ${default_port}，输入 0 取消]: " input_port || return 1
            input_port=$(echo "$input_port" | tr -d ' \r\n')
            [ "$input_port" = "0" ] && { echo -e "${YELLOW}已取消操作。${PLAIN}"; return 0; }
            [ -z "$input_port" ] && input_port="$default_port"
            if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须是 1-65535 之间的整数！${PLAIN}"
                continue
            fi
            if conflict=$(hy2_check_udp_port_conflict "$input_port" "$h3_port" "$cur_port"); then
                echo -e "${RED}❌ UDP 端口 ${input_port} 已被占用: ${conflict}${PLAIN}"
                continue
            fi
            hy2_port="$input_port"
            break
        done
    fi
    if [ "$hy2_port" = "${xc_port:-443}" ] || [ "$hy2_port" = "443" ]; then
        echo -e "${YELLOW}ℹ️  提示: ${hy2_port}/tcp 已用于 XHTTP 直连，此处仅额外监听 ${hy2_port}/udp（若同时使用 Nginx/Caddy HTTP/3 请改选其他端口）。${PLAIN}"
    fi

    if [ -n "$cli_auth" ]; then
        hy2_auth="$cli_auth"
    elif [ "$auto_yes" -eq 1 ]; then
        hy2_auth="${cur_auth:-$(hy2_random_secret)}"
    else
        local def_auth_hint="回车随机生成"
        [ -n "$cur_auth" ] && def_auth_hint="回车保持现有"
        local input_auth=""
        read_tty -r -p "请输入 Hysteria2 认证密码 [${def_auth_hint}]: " input_auth || return 1
        input_auth=$(printf '%s' "$input_auth" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if [ -n "$input_auth" ]; then
            hy2_auth="$input_auth"
        else
            hy2_auth="${cur_auth:-$(hy2_random_secret)}"
        fi
    fi

    if [ "$no_obfs" -eq 1 ]; then
        hy2_obfs=""
    elif [ -n "$cli_obfs" ]; then
        hy2_obfs="$cli_obfs"
    elif [ "$auto_yes" -eq 1 ]; then
        hy2_obfs="$cur_obfs"
    else
        local obfs_ans="" obfs_def="y/N"
        [ -n "$cur_obfs" ] && obfs_def="Y/n"
        read_tty -r -p "是否启用 Salamander UDP 混淆？(抗 UDP QoS，部分精简客户端需单独支持) [${obfs_def}]: " obfs_ans || obfs_ans=""
        if { [ -n "$cur_obfs" ] && [[ "$obfs_ans" != "n" && "$obfs_ans" != "N" ]]; } || { [ -z "$cur_obfs" ] && [[ "$obfs_ans" == "y" || "$obfs_ans" == "Y" ]]; }; then
            local input_obfs="" o_hint="回车随机生成"
            [ -n "$cur_obfs" ] && o_hint="回车保持现有"
            read_tty -r -p "请输入 Salamander 混淆密码 [${o_hint}]: " input_obfs || return 1
            input_obfs=$(printf '%s' "$input_obfs" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [ -n "$input_obfs" ]; then
                hy2_obfs="$input_obfs"
            else
                hy2_obfs="${cur_obfs:-$(hy2_random_secret)}"
            fi
        else
            hy2_obfs=""
        fi
    fi

    local target_cc="bbr" target_bbr_prof="standard" brutal_raw=""
    if [ "$cur_cc" = "reno" ]; then
        target_cc="reno"; target_bbr_prof=""
    elif [ "$cur_cc" != "bbr" ] && [ -n "$cur_up" ] && [ -n "$cur_down" ]; then
        target_cc="brutal"; brutal_raw="${cur_up}/${cur_down}"; target_bbr_prof=""
    elif [[ "$cur_bbr_prof" =~ ^(standard|conservative|aggressive)$ ]]; then
        target_cc="bbr"; target_bbr_prof="$cur_bbr_prof"
    fi

    if [ -n "$cli_cc" ]; then
        case "$cli_cc" in
            bbr)
                target_cc="bbr"
                target_bbr_prof="${cli_bbr_prof:-standard}"
                if [[ ! "$target_bbr_prof" =~ ^(standard|conservative|aggressive)$ ]]; then
                    echo -e "${RED}❌ 无效的 BBR 档位 (${target_bbr_prof})，仅支持 standard、conservative 或 aggressive！${PLAIN}"
                    return 1
                fi
                brutal_raw=""
                ;;
            reno)
                target_cc="reno"; target_bbr_prof=""; brutal_raw=""
                ;;
            brutal)
                case "$cli_brutal" in
                    0|off|OFF|bbr|BBR|standard|STANDARD)
                        target_cc="bbr"; target_bbr_prof="standard"; brutal_raw="" ;;
                    conservative|CONSERVATIVE|aggressive|AGGRESSIVE)
                        target_cc="bbr"; target_bbr_prof="$(printf '%s' "$cli_brutal" | tr '[:upper:]' '[:lower:]')"; brutal_raw="" ;;
                    reno|RENO)
                        target_cc="reno"; target_bbr_prof=""; brutal_raw="" ;;
                    *)
                        target_cc="brutal"; target_bbr_prof=""; brutal_raw="$cli_brutal" ;;
                esac
                ;;
        esac
    elif [ "$auto_yes" -ne 1 ]; then
        local _cur_desc="BBR (${target_bbr_prof:-standard})"
        local _m1="" _m2="" _m3="" _m4="" _mb=""
        [ "$target_cc" = "reno" ] && _cur_desc="Reno"
        [ "$target_cc" = "brutal" ] && _cur_desc="Brutal ${brutal_raw} Mbps"
        if [ -n "$cur_hy2_json" ]; then
            case "${target_cc}:${target_bbr_prof}" in
                bbr:conservative) _m2=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                bbr:aggressive)   _m3=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                reno:*)           _m4=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
                brutal:*)         _mb=" ${YELLOW}👈 [当前方案: ${brutal_raw} Mbps]${PLAIN}" ;;
                *)                _m1=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            esac
        fi
        echo -e "${CYAN}📌 选择 Hysteria2 服务端拥塞控制算法 / BBR 档位:${PLAIN}"
        if [ -n "$cur_hy2_json" ]; then
            echo -e "   当前方案: ${GREEN}${_cur_desc}${PLAIN}"
        fi
        echo -e "   ${GREEN}1)${PLAIN} BBR - standard     ${GREEN}[默认推荐]${PLAIN} 综合吞吐与延迟最均衡，防测速后断流（常规 VPS 首选）${_m1}"
        echo -e "   ${GREEN}2)${PLAIN} BBR - conservative ${CYAN}[保守稳健]${PLAIN} 开启超调抑制与队列排空（晚高峰 QoS 敏感 / 限速小鸡推荐）${_m2}"
        echo -e "   ${GREEN}3)${PLAIN} BBR - aggressive   ${YELLOW}[激进抢占]${PLAIN} 3.0x 爬坡与 2.5x 窗口（高随机丢包且带宽宽裕线路适用）${_m3}"
        echo -e "   ${GREEN}4)${PLAIN} Reno 传统算法      ${CYAN}[极度保守]${PLAIN} 遇丢包立即减半降速（仅零丢包专线或兼容性排障适用）${_m4}"
        echo -e "   ${GREEN}*)${PLAIN} Brutal 恒定发包    直接输入 ${YELLOW}上行/下行${PLAIN} 数字（如 ${YELLOW}30/200${PLAIN}，须 ≤ 真实瓶颈 80%）${_mb}"
        local cc_in=""
        if [ -n "$cur_hy2_json" ]; then
            read_tty -r -p "请输入选项 [1-4 或 上行/下行，直接回车保持 ${_cur_desc}]: " cc_in || cc_in=""
        else
            read_tty -r -p "请输入选项 [1-4 或 上行/下行，直接回车默认 1 (BBR-standard)]: " cc_in || cc_in=""
        fi
        cc_in=$(echo "$cc_in" | tr -d ' \t\r\n')
        case "$cc_in" in
            "") ;;
            1|0|off|OFF|bbr|BBR|standard|STANDARD)
                target_cc="bbr"; target_bbr_prof="standard"; brutal_raw="" ;;
            2|conservative|CONSERVATIVE)
                target_cc="bbr"; target_bbr_prof="conservative"; brutal_raw="" ;;
            3|aggressive|AGGRESSIVE)
                target_cc="bbr"; target_bbr_prof="aggressive"; brutal_raw="" ;;
            4|reno|RENO)
                target_cc="reno"; target_bbr_prof=""; brutal_raw="" ;;
            *)
                target_cc="brutal"; target_bbr_prof=""; brutal_raw="$cc_in" ;;
        esac
    fi

    if [ "$target_cc" = "brutal" ]; then
        if [[ "$brutal_raw" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
            local _b_up_num="${BASH_REMATCH[1]}" _b_down_num="${BASH_REMATCH[2]}"
            brutal_up="${_b_up_num} mbps"
            brutal_down="${_b_down_num} mbps"
            if [ "$_b_up_num" -gt 100 ] || [ "$_b_down_num" -gt 500 ]; then
                echo -e "${YELLOW}💡 提示: Brutal 带宽建议不超过两端真实物理瓶颈的 80%（家宽上行通常仅 30~50M），虚高易触发运营商 QoS 导致测速后断流；若遇断流可执行 'xm hy2 cc standard' 切回默认 BBR。${PLAIN}"
            fi
        else
            echo -e "${RED}❌ 拥塞控制参数无效 (${brutal_raw})，应输入 1-4、standard/conservative/aggressive/reno 或 上行/下行 数字（如 30/200）！${PLAIN}"
            return 1
        fi
    fi

    hy2_load_hop_meta
    local cur_hop_range="" target_hop_action="keep" target_hop_range=""
    [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && cur_hop_range="$HY2_HOP_RANGE"

    if [ "$no_hop" -eq 1 ]; then
        target_hop_action="off"
    elif [ -n "$cli_hop" ]; then
        local _nh=""
        if ! _nh=$(hy2_normalize_hop_range "$cli_hop") || [ -z "$_nh" ]; then
            echo -e "${RED}❌ --hop 端口跳跃范围无效 (${cli_hop})，示例: --hop ${HY2_HOP_DEFAULT_RANGE} 或 --hop off${PLAIN}"
            return 1
        fi
        if [ "$_nh" = "off" ]; then
            target_hop_action="off"
        else
            local _cmsg=""
            if ! _cmsg=$(hy2_validate_hop_conflicts "$_nh" "$h3_port" "$hy2_port"); then
                echo -e "${RED}❌ --hop 端口跳跃范围冲突: ${_cmsg}${PLAIN}"
                return 1
            fi
            target_hop_action="set"
            target_hop_range="$_nh"
        fi
    elif [ "$auto_yes" -ne 1 ]; then
        while true; do
            local hop_in="" _nh="" _cmsg=""
            if [ -n "$cur_hop_range" ]; then
                read_tty -r -p "UDP 端口跳跃范围 (防运营商单流 QoS) [回车保持现有 ${cur_hop_range}，输入 0 关闭]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="set"
                    target_hop_range="$cur_hop_range"
                    break
                fi
            elif [ "$HY2_HOP_DISABLED" = "1" ]; then
                read_tty -r -p "UDP 端口跳跃当前已关闭 [直接回车保持关闭，输入 y 开启默认 ${HY2_HOP_DEFAULT_RANGE} 或填范围]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="off"
                    break
                fi
            else
                read_tty -r -p "是否开启 UDP 端口跳跃？(自动配 PREROUTING 转发并下发 &mport=) [直接回车默认开启 ${HY2_HOP_DEFAULT_RANGE}，输入 0 关闭或填其他范围]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="set"
                    target_hop_range="$HY2_HOP_DEFAULT_RANGE"
                    break
                fi
            fi
            if ! _nh=$(hy2_normalize_hop_range "$hop_in") || [ -z "$_nh" ]; then
                echo -e "${RED}❌ 格式无效！请输入 1024-65535 之间的端口段（如 ${HY2_HOP_DEFAULT_RANGE}）、y（默认段）或 0（关闭）。${PLAIN}"
                continue
            fi
            if [ "$_nh" = "off" ]; then
                target_hop_action="off"
                break
            fi
            if ! _cmsg=$(hy2_validate_hop_conflicts "$_nh" "$h3_port" "$hy2_port"); then
                echo -e "${RED}❌ 端口跳跃范围冲突: ${_cmsg}${PLAIN}"
                continue
            fi
            target_hop_action="set"
            target_hop_range="$_nh"
            break
        done
    elif [ -n "$cur_hop_range" ]; then
        target_hop_action="set"
        target_hop_range="$cur_hop_range"
    elif [ "$HY2_HOP_DISABLED" != "1" ]; then
        target_hop_action="set"
        target_hop_range="$HY2_HOP_DEFAULT_RANGE"
    fi

    HY2_CERT_FILE=""
    HY2_KEY_FILE=""
    hy2_ensure_cert "$auto_yes" "$ip" || return 1

    local finalmask_json="{}"
    if [ -n "$hy2_obfs" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg pw "$hy2_obfs" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
    fi
    if [ "$target_cc" = "reno" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" '$fm + {quicParams:{congestion:"reno"}}')
    elif [ "$target_cc" = "brutal" ] && [ -n "$brutal_up" ] && [ -n "$brutal_down" ]; then
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg up "$brutal_up" --arg down "$brutal_down" '$fm + {quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}')
    else
        finalmask_json=$(jq -cn --argjson fm "$finalmask_json" --arg prof "${target_bbr_prof:-standard}" '$fm + {quicParams:{congestion:"bbr",bbrProfile:$prof}}')
    fi

    local hy2_inbound_json
    local hy2_listen_addr hy2_reject_sni="false"
    hy2_listen_addr=$(xm_get_xray_listen_addr)
    if _hy2_cert_has_dns_san "$HY2_CERT_FILE"; then
        hy2_reject_sni="true"
    fi
    hy2_inbound_json=$(jq -cn \
        --arg listen_addr "$hy2_listen_addr" \
        --argjson port "$hy2_port" \
        --arg auth "$hy2_auth" \
        --arg cert "$HY2_CERT_FILE" \
        --arg key "$HY2_KEY_FILE" \
        --arg ech_keys "$cur_ech_keys" \
        --argjson reject_sni "$hy2_reject_sni" \
        --argjson fm "$finalmask_json" '
        {
            "tag": "hysteria2-in",
            "listen": $listen_addr,
            "port": $port,
            "protocol": "hysteria",
            "settings": {
                "version": 2,
                "clients": [{"auth": $auth}]
            },
            "streamSettings": (
                {
                    "network": "hysteria",
                    "security": "tls",
                    "tlsSettings": (
                        {
                            "alpn": ["h3"],
                            "minVersion": "1.3",
                            "rejectUnknownSni": $reject_sni,
                            "certificates": [{"certificateFile": $cert, "keyFile": $key}]
                        } + (if ($ech_keys | length) > 0 then {"echServerKeys": $ech_keys} else {} end)
                    ),
                    "hysteriaSettings": {
                        "version": 2,
                        "udpIdleTimeout": 60
                    }
                } + (if ($fm | length) > 0 then {"finalmask": $fm} else {} end)
            ),
            "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "metadataOnly": false
            }
        }
    ')

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson hy2 "$hy2_inbound_json" '
        .inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")) + [$hy2])
    ' "$CONFIG" > "$tmp_cfg"

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        if echo "$err_out" | grep -qiE 'unknown protocol|hysteria'; then
            echo -e "${YELLOW}⚠️ 当前 Xray 内核校验 Hysteria2 失败，可能版本过旧（原生 Hysteria2 需要新版 Xray-core）：${PLAIN}"
            echo "$err_out"
            if [ "$auto_yes" -ne 1 ]; then
                local up_ans=""
                read_tty -r -p "是否立即升级 Xray 官方最新内核后重试？[Y/n]: " up_ans || up_ans="n"
                if [[ -z "$up_ans" || "$up_ans" == "y" || "$up_ans" == "Y" ]]; then
                    if upgrade_core && XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                        :
                    else
                        rm -rf "$tmp_dir"
                        echo -e "${RED}❌ 升级后配置校验仍失败，已保留原配置！${PLAIN}"
                        return 1
                    fi
                else
                    rm -rf "$tmp_dir"
                    return 1
                fi
            else
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 请先运行 xm update-core 升级 Xray 内核后重试！${PLAIN}"
                return 1
            fi
        else
            rm -rf "$tmp_dir"
            echo -e "${RED}❌ Xray 配置校验失败，已回滚未做更改：${PLAIN}"
            echo "$err_out"
            return 1
        fi
    fi

    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"

    if [ -n "$cur_port" ] && [ "$cur_port" != "$hy2_port" ]; then
        hy2_close_udp_port "$cur_port"
    fi
    open_firewall_port_xm udp "$hy2_port"
    if [ "$target_hop_action" = "off" ]; then
        hy2_hop_disable
    elif [ "$target_hop_action" = "set" ] && [ -n "$target_hop_range" ]; then
        hy2_hop_setup "$target_hop_range" "$hy2_port" "$h3_port" || true
    else
        hy2_ensure_hop_rules_live >/dev/null 2>&1 || true
    fi
    hy2_ensure_hop_rules_live >/dev/null 2>&1 || true
    echo -e "${GREEN}✅ Hysteria2 节点配置已生效（自动共享当前 WARP AI / xm route 分流规则）！${PLAIN}"
    hy2_show_status
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp 及跳跃段 ${HY2_HOP_RANGE}/udp${PLAIN}"
    else
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp${PLAIN}"
    fi
}

hy2_disable() { xm_config_locked hy2_disable_locked "$@"; }

hy2_disable_locked() {
    local flag="${1:-}"
    case "$flag" in
        help|-h|--help) hy2_print_help; return 0 ;;
    esac
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法移除 Hysteria2 入站！${PLAIN}"
        return 1
    fi
    if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前未开启 Hysteria2 节点，无需关闭。${PLAIN}"
        return 0
    fi
    local old_hy2_port=""
    old_hy2_port=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | .port // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
    if [ "$flag" != "--yes" ] && [ "$flag" != "-y" ]; then
        local confirm=""
        read_tty -r -p "⚠️ 确认关闭并移除 Hysteria2 节点吗？[y/N]: " confirm || return 0
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            echo -e "${YELLOW}已取消操作。${PLAIN}"
            return 0
        fi
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq '.inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")))' "$CONFIG" > "$tmp_cfg"
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 移除 Hysteria2 后配置校验失败，已保留原配置！${PLAIN}"
        return 1
    fi
    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"
    hy2_hop_teardown
    [ -n "$old_hy2_port" ] && hy2_close_udp_port "$old_hy2_port"
    rm -f /etc/xray/cert/hy2_self.crt /etc/xray/cert/hy2_self.key
    echo -e "${GREEN}✅ 已关闭并移除 Hysteria2 节点、防火墙规则及端口跳跃规则（原有 XHTTP 与分流规则不受影响）！${PLAIN}"
}

hy2_set_cc() { xm_config_locked hy2_set_cc_locked "$@"; }

hy2_set_cc_locked() {
    case "${1:-}" in
        help|-h|--help) hy2_print_help; return 0 ;;
    esac
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法修改 Hysteria2 拥塞控制！${PLAIN}"
        return 1
    fi
    if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启节点。${PLAIN}"
        return 1
    fi

    hy2_get_current_cc_info || true
    local prev_badge="${_HY2_CUR_CC_BADGE:-$_HY2_CUR_BADGE}" prev_key="${_HY2_CUR_KEY}" prev_detail="${_HY2_CUR_DETAIL}"

    local arg1="${1:-}" arg2="${2:-}"
    if [ -z "$arg1" ]; then
        local m1="" m2="" m3="" m4="" m5=""
        case "$prev_key" in
            standard)     m1=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            conservative) m2=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            aggressive)   m3=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
            brutal)       m4=" ${YELLOW}👈 [当前方案: ${prev_badge}]${PLAIN}" ;;
            reno)         m5=" ${YELLOW}👈 [当前方案]${PLAIN}" ;;
        esac
        echo ""
        echo -e "${CYAN}选择 Hysteria2 服务端拥塞控制算法 / BBR 档位:${PLAIN}"
        echo -e "  当前方案: ${GREEN}${prev_detail}${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} BBR - standard     ${GREEN}[默认推荐]${PLAIN} 综合性能最均衡，高吞吐且不触发测速断流（常规 VPS 首选）${m1}"
        echo -e "  ${GREEN}2.${PLAIN} BBR - conservative ${CYAN}[保守稳健]${PLAIN} 超调检测+队列排空，突发最小（晚高峰敏感线路 / 限速小鸡推荐）${m2}"
        echo -e "  ${GREEN}3.${PLAIN} BBR - aggressive   ${YELLOW}[激进抢占]${PLAIN} 3.0x 爬坡与 2.5x 窗口，抗随机丢包强（大带宽宽裕线路适用）${m3}"
        echo -e "  ${GREEN}4.${PLAIN} Brutal 恒定发包    ${YELLOW}[指定带宽]${PLAIN} 按固定 Mbps 发送，无视丢包（须填物理瓶颈 80%，虚高易断流）${m4}"
        echo -e "  ${GREEN}5.${PLAIN} Reno 传统算法      ${CYAN}[极度保守]${PLAIN} 遇丢包立即窗口减半（仅零丢包专线或兼容性排障适用）${m5}"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local sel=""
        if [ "$prev_key" = "default" ]; then
            read_tty -r -p "请选择 [1-5，当前为默认协商，直接回车锁定 1 (BBR-standard)，输入 0 取消]: " sel || return 0
        else
            read_tty -r -p "请选择 [1-5，直接回车保持当前 (${prev_badge})，输入 0 取消]: " sel || return 0
        fi
        sel=$(echo "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            0) return 0 ;;
            "")
                if [ "$prev_key" = "default" ]; then
                    arg1="standard"
                else
                    echo -e "${CYAN}ℹ️ 已保持当前拥塞控制方案: ${prev_detail}${PLAIN}"
                    return 0
                fi
                ;;
            1) arg1="standard" ;;
            2) arg1="conservative" ;;
            3) arg1="aggressive" ;;
            4)
                read_tty -r -p "请输入 Brutal 上行/下行带宽 Mbps（如 30/200）: " arg2 || return 0
                arg2=$(echo "$arg2" | tr -d ' \t\r\n')
                arg1="brutal"
                ;;
            5) arg1="reno" ;;
            *) arg1="$sel" ;;
        esac
    fi

    local qp_json="" desc=""
    case "$(printf '%s' "$arg1" | tr '[:upper:]' '[:lower:]')" in
        bbr)
            local prof="standard"
            if [ -n "$arg2" ]; then
                prof="$(printf '%s' "$arg2" | tr '[:upper:]' '[:lower:]')"
            fi
            if [[ ! "$prof" =~ ^(standard|conservative|aggressive)$ ]]; then
                echo -e "${RED}❌ 无效的 BBR 档位 (${arg2})，仅支持 standard、conservative 或 aggressive！${PLAIN}"
                return 1
            fi
            qp_json=$(jq -cn --arg p "$prof" '{congestion:"bbr",bbrProfile:$p}')
            desc="BBR (${prof})"
            ;;
        standard|conservative|aggressive)
            local prof="$(printf '%s' "$arg1" | tr '[:upper:]' '[:lower:]')"
            qp_json=$(jq -cn --arg p "$prof" '{congestion:"bbr",bbrProfile:$p}')
            desc="BBR (${prof})"
            ;;
        reno)
            qp_json='{"congestion":"reno"}'
            desc="Reno 传统拥塞控制"
            ;;
        brutal)
            if [[ ! "$arg2" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
                echo -e "${RED}❌ Brutal 带宽格式无效 (${arg2:-未提供})，用法: xm hy2 cc brutal <上行/下行>（如 30/200）！${PLAIN}"
                return 1
            fi
            local _u="${BASH_REMATCH[1]}" _d="${BASH_REMATCH[2]}"
            qp_json=$(jq -cn --arg up "${_u} mbps" --arg down "${_d} mbps" '{congestion:"brutal",brutalUp:$up,brutalDown:$down}')
            desc="Brutal (上行 ${_u} Mbps / 下行 ${_d} Mbps)"
            if [ "$_u" -gt 100 ] || [ "$_d" -gt 500 ]; then
                echo -e "${YELLOW}💡 提示: Brutal 带宽建议不超过真实物理瓶颈的 80%，虚高易触发运营商 QoS 断流。${PLAIN}"
            fi
            ;;
        *)
            if [[ "$arg1" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
                local _u="${BASH_REMATCH[1]}" _d="${BASH_REMATCH[2]}"
                qp_json=$(jq -cn --arg up "${_u} mbps" --arg down "${_d} mbps" '{congestion:"brutal",brutalUp:$up,brutalDown:$down}')
                desc="Brutal (上行 ${_u} Mbps / 下行 ${_d} Mbps)"
            else
                echo -e "${RED}❌ 未知拥塞控制参数: ${arg1}（支持 standard | conservative | aggressive | reno | brutal <上行/下行>）${PLAIN}"
                return 1
            fi
            ;;
    esac

    local tmp_dir tmp_cfg err_out="" _cc_reject_sni="false"
    if [ -n "${_HY2_META_CERT:-}" ] && _hy2_cert_has_dns_san "$_HY2_META_CERT"; then
        _cc_reject_sni="true"
    fi
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson qp "$qp_json" --argjson reject_sni "$_cc_reject_sni" '
        .inbounds |= map(
            if .tag == "hysteria2-in" then
                .streamSettings.finalmask = ((.streamSettings.finalmask // {}) + {quicParams: $qp})
                | if (.streamSettings.tlsSettings? | type) == "object" then
                    .streamSettings.tlsSettings.minVersion = "1.3"
                    | .streamSettings.tlsSettings.rejectUnknownSni = $reject_sni
                  else . end
            else . end
        )
    ' "$CONFIG" > "$tmp_cfg"

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已保留原配置：${PLAIN}"
        echo "$err_out"
        return 1
    fi
    xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"
    echo -e "${GREEN}✅ Hysteria2 服务端拥塞控制已切换: ${prev_badge} -> ${desc}${PLAIN}"
    hy2_show_status
}

hy2_manage_hop() {
    case "${1:-}" in
        help|-h|--help) hy2_print_help; return 0 ;;
    esac
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! _hy2_extract_inbound_meta; then
        echo -e "${YELLOW}💡 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启节点。${PLAIN}"
        return 1
    fi
    local hy2_port="$_HY2_META_PORT" h3_port="" arg="${1:-}"
    if declare -F get_inbound_field >/dev/null 2>&1; then
        h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    fi
    [ -n "$hy2_port" ] || { echo -e "${RED}❌ 无法读取当前 Hysteria2 监听端口！${PLAIN}"; return 1; }

    hy2_load_hop_meta
    case "$arg" in
        status|show|info)
            hy2_show_status
            return 0
            ;;
        heal|repair|sync|apply|reload)
            if [ "$HY2_HOP_ENABLED" != "1" ] || [ -z "$HY2_HOP_RANGE" ]; then
                echo -e "${YELLOW}ℹ️ 当前未开启 Hysteria2 端口跳跃（无需修复）；如需开启请执行 'xm hy2 hop on'。${PLAIN}"
                return 0
            fi
            if hy2_ensure_hop_rules_live; then
                echo -e "${GREEN}✅ 已重装并验证 Hysteria2 端口跳跃内核规则 (${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp)！${PLAIN}"
                hy2_show_status
                return 0
            fi
            echo -e "${RED}❌ 重装端口跳跃内核规则失败，请检查当前内核 NAT PREROUTING 支持情况！${PLAIN}"
            return 1
            ;;
    esac

    if [ -z "$arg" ]; then
        echo ""
        echo -e "${CYAN}Hysteria2 UDP 端口跳跃管理 (服务端 PREROUTING REDIRECT + 订阅自动附带 &mport=):${PLAIN}"
        if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
            if hy2_is_hop_rule_live "$hy2_port"; then
                echo -e "  当前状态: ${GREEN}已开启·内核规则已生效${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp${PLAIN})"
            else
                echo -e "  当前状态: ${RED}[跳跃规则未生效!]${PLAIN} 配置为 ${CYAN}${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp${PLAIN} (内核规则已丢失)"
            fi
        else
            echo -e "  当前状态: ${YELLOW}未开启${PLAIN} (仅固定监听 ${CYAN}${hy2_port}/udp${PLAIN})"
        fi
        echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改跳跃端口段 (默认推荐 ${GREEN}${HY2_HOP_DEFAULT_RANGE}${PLAIN}，防运营商五元组/单端口限流断流)"
        echo -e "  ${GREEN}2.${PLAIN} 关闭端口跳跃并清理转发规则"
        echo -e "  ${GREEN}3.${PLAIN} 一键自愈/重载丢失的内核跳跃转发规则 (heal)"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local sel=""
        read_tty -r -p "请选择 [0-3，直接回车默认 1，输入 0 取消]: " sel || return 0
        sel=$(echo "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            0) return 0 ;;
            ""|1)
                local def_rg="${HY2_HOP_RANGE:-$HY2_HOP_DEFAULT_RANGE}" in_rg=""
                read_tty -r -p "请输入 UDP 跳跃端口范围 [默认 ${def_rg}，支持多段如 20000-20499,20600-20999]: " in_rg || return 0
                in_rg=$(echo "$in_rg" | tr -d ' \t\r\n')
                arg="${in_rg:-$def_rg}"
                ;;
            2) arg="off" ;;
            3) hy2_manage_hop heal; return $? ;;
            *) arg="$sel" ;;
        esac
    fi

    local norm=""
    if ! norm=$(hy2_normalize_hop_range "$arg") || [ -z "$norm" ]; then
        echo -e "${RED}❌ 无效的端口跳跃参数: ${arg}（用法: xm hy2 hop [on | off | heal | 20000-20999]）${PLAIN}"
        return 1
    fi

    if [ "$norm" = "off" ]; then
        hy2_hop_disable
        echo -e "${GREEN}✅ 已关闭 Hysteria2 UDP 端口跳跃并清理全部转发规则（请重新导入订阅链接更新客户端）。${PLAIN}"
        hy2_show_status
        return 0
    fi

    if hy2_hop_setup "$norm" "$hy2_port" "$h3_port"; then
        echo -e "${GREEN}✅ 已开启 Hysteria2 UDP 端口跳跃: ${norm}/udp -> ${hy2_port}/udp（防火墙与 Systemd 开机自愈已写入）！${PLAIN}"
        hy2_show_status
        echo -e "${YELLOW}💡 重要提醒: ① 请在云服务商安全组放行 UDP 端口段 ${norm}；② 客户端刷新一次订阅 (xm sub / xm info) 即可自动获取 &mport=${norm}（建议客户端跳跃间隔保持 20~30 秒）。${PLAIN}"
        return 0
    fi
    return 1
}

_hy2_snapshot_tcp_listeners() {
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
            toupper($4) == "0A" { split($2, a, ":"); if (a[2] != "") printf ":%d \n", hex2dec(a[2]) }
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

_hy2_is_local_tcp_port_bound() {
    local p="${1:-}" hex_p="" proc_net="${XM_PROC_NET_DIR:-/proc/net}"
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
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

hy2_pick_free_local_port() {
    local used=" ${1:-} " p listen_snap=""
    listen_snap=$(_hy2_snapshot_tcp_listeners || true)
    for p in $(seq 43301 43450); do
        [[ "$used" == *" ${p} "* ]] && continue
        if ! printf '%s\n' "$listen_snap" | grep -qE ":${p}[[:space:]]"; then
            echo "$p"
            return 0
        fi
    done
    echo "43399"
}

_hy2_normalize_test_sni_and_pin() {
    local _cert="${1:-}" _raw_sni="${2:-}"
    _HY2_TEST_PIN=""
    _HY2_TEST_SNI="$_raw_sni"
    if [[ "$_HY2_TEST_SNI" == \*.* ]]; then
        _HY2_TEST_SNI="www.${_HY2_TEST_SNI#\*.}"
    fi
    if [ -n "$_cert" ] && [ -f "$_cert" ]; then
        if ! hy2_cert_is_trusted_domain "$_cert" "$_raw_sni" || [[ "$_HY2_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_HY2_TEST_SNI" == *:* ]] || [ -z "$_HY2_TEST_SNI" ]; then
            _HY2_TEST_PIN=$(cert_compute_der_sha256 "$_cert" || true)
        fi
    fi
    if [ -z "$_HY2_TEST_SNI" ] || [[ "$_HY2_TEST_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$_HY2_TEST_SNI" == *:* ]]; then
        _HY2_TEST_SNI="www.bing.com"
    fi
}

hy2_build_test_client_config() {
    local out_cfg="${1:-}" addr="${2:-}" port="${3:-}" socks_port="${4:-}"
    local hop_socks_port="${5:-}" hop_addr="${6:-}" hop_port="${7:-}"
    [ -n "$out_cfg" ] || return 1
    _hy2_extract_inbound_meta || return 1

    [ -z "$addr" ] && addr="127.0.0.1"
    [ -z "$port" ] && port="$_HY2_META_PORT"
    [ -z "$socks_port" ] && socks_port="43301"
    [[ "$port" =~ ^[0-9]+$ ]] && [[ "$socks_port" =~ ^[0-9]+$ ]] && [ -n "$_HY2_META_AUTH" ] || return 1

    local raw_sni="" hy2_sni="" hy2_pin="" hy2_ech_cfg=""
    [ -n "$_HY2_META_CERT" ] && [ -f "$_HY2_META_CERT" ] && raw_sni=$(_hy2_extract_sni_from_cert "$_HY2_META_CERT")
    _hy2_normalize_test_sni_and_pin "$_HY2_META_CERT" "$raw_sni"
    hy2_sni="$_HY2_TEST_SNI"
    hy2_pin="$_HY2_TEST_PIN"
    if [ -n "$_HY2_META_ECH_KEYS" ]; then
        hy2_ech_cfg=$(_hy2_derive_ech_config_list "$_HY2_META_ECH_KEYS" || true)
    fi

    local cc_mode="${_HY2_META_CC:-bbr}" bbr_prof="${_HY2_META_BBR_PROF:-standard}"
    local brutal_up="$_HY2_META_BRUTAL_UP" brutal_down="$_HY2_META_BRUTAL_DOWN"
    local obfs_pw="$_HY2_META_OBFS"
    [ -z "$bbr_prof" ] && bbr_prof="standard"

    mkdir -p "$(dirname "$out_cfg")"
    if command -v jq >/dev/null 2>&1; then
        local qp_json fm_json tls_json inbs_json outs_json rules_json
        if [ "$cc_mode" = "reno" ]; then
            qp_json='{"congestion":"reno"}'
        elif [ "$cc_mode" != "bbr" ] && [ -n "$brutal_up" ] && [ -n "$brutal_down" ]; then
            qp_json=$(jq -cn --arg u "$brutal_up" --arg d "$brutal_down" '{congestion:"brutal",brutalUp:$u,brutalDown:$d}')
        else
            qp_json=$(jq -cn --arg p "$bbr_prof" '{congestion:"bbr",bbrProfile:$p}')
        fi
        fm_json=$(jq -cn --argjson qp "$qp_json" '{quicParams:$qp}')
        if [ -n "$obfs_pw" ]; then
            fm_json=$(jq -cn --argjson fm "$fm_json" --arg pw "$obfs_pw" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
        fi
        tls_json=$(jq -cn --arg sni "$hy2_sni" --arg ech "$hy2_ech_cfg" --arg pin "$hy2_pin" '
            {serverName:$sni, alpn:["h3"]}
            + (if ($ech | length) > 0 then {echConfigList:$ech} else {} end)
            + (if ($pin | length) > 0 then {pinnedPeerCertSha256:$pin} else {} end)
        ')
        inbs_json=$(jq -cn --arg l "$addr" --argjson p "$socks_port" '[{tag:"in-hy2-direct", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
        outs_json=$(jq -cn --arg addr "$addr" --argjson port "$port" --arg auth "$_HY2_META_AUTH" --argjson tls "$tls_json" --argjson fm "$fm_json" '
            [{tag:"out-hy2-direct", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:{network:"hysteria", security:"tls", tlsSettings:$tls, hysteriaSettings:{version:2, auth:$auth}, finalmask:$fm}}]
        ')
        rules_json='[{"type":"field","inboundTag":["in-hy2-direct"],"outboundTag":"out-hy2-direct"}]'

        if [[ "$hop_socks_port" =~ ^[0-9]+$ ]] && [ -n "$hop_addr" ] && [[ "$hop_port" =~ ^[0-9]+$ ]]; then
            inbs_json=$(jq -cn --argjson arr "$inbs_json" --arg l "$addr" --argjson p "$hop_socks_port" '$arr + [{tag:"in-hy2-hop", listen:$l, port:$p, protocol:"socks", settings:{udp:true}}]')
            outs_json=$(jq -cn --argjson arr "$outs_json" --arg addr "$hop_addr" --argjson port "$hop_port" --arg auth "$_HY2_META_AUTH" --argjson tls "$tls_json" --argjson fm "$fm_json" '
                $arr + [{tag:"out-hy2-hop", protocol:"hysteria", settings:{version:2, address:$addr, port:$port}, streamSettings:{network:"hysteria", security:"tls", tlsSettings:$tls, hysteriaSettings:{version:2, auth:$auth}, finalmask:$fm}}]
            ')
            rules_json=$(jq -cn --argjson arr "$rules_json" '$arr + [{type:"field", inboundTag:["in-hy2-hop"], outboundTag:"out-hy2-hop"}]')
        fi

        jq -cn --argjson inbs "$inbs_json" --argjson outs "$outs_json" --argjson rules "$rules_json" '
            {log:{loglevel:"warning"}, inbounds:$inbs, outbounds:$outs, routing:{domainStrategy:"AsIs", rules:$rules}}
        ' > "$out_cfg"
    else
        local e_addr e_auth e_sni e_ech e_pin e_obfs e_prof e_up e_down
        local qp_str fm_str tls_extra="" hop_inb="" hop_out="" hop_rule=""
        e_addr=$(_hy2_json_escape "$addr")
        e_auth=$(_hy2_json_escape "$_HY2_META_AUTH")
        e_sni=$(_hy2_json_escape "$hy2_sni")
        e_ech=$(_hy2_json_escape "$hy2_ech_cfg")
        e_pin=$(_hy2_json_escape "$hy2_pin")
        e_obfs=$(_hy2_json_escape "$obfs_pw")
        e_prof=$(_hy2_json_escape "$bbr_prof")
        e_up=$(_hy2_json_escape "$brutal_up")
        e_down=$(_hy2_json_escape "$brutal_down")

        if [ "$cc_mode" = "reno" ]; then
            qp_str='{"congestion":"reno"}'
        elif [ "$cc_mode" != "bbr" ] && [ -n "$brutal_up" ] && [ -n "$brutal_down" ]; then
            qp_str="{\"congestion\":\"brutal\",\"brutalUp\":\"${e_up}\",\"brutalDown\":\"${e_down}\"}"
        else
            qp_str="{\"congestion\":\"bbr\",\"bbrProfile\":\"${e_prof}\"}"
        fi
        if [ -n "$obfs_pw" ]; then
            fm_str="{\"quicParams\":${qp_str},\"udp\":[{\"type\":\"salamander\",\"settings\":{\"password\":\"${e_obfs}\"}}]}"
        else
            fm_str="{\"quicParams\":${qp_str}}"
        fi
        [ -n "$hy2_ech_cfg" ] && tls_extra="${tls_extra},\"echConfigList\":\"${e_ech}\""
        [ -n "$hy2_pin" ] && tls_extra="${tls_extra},\"pinnedPeerCertSha256\":\"${e_pin}\""

        if [[ "$hop_socks_port" =~ ^[0-9]+$ ]] && [ -n "$hop_addr" ] && [[ "$hop_port" =~ ^[0-9]+$ ]]; then
            local e_haddr
            e_haddr=$(_hy2_json_escape "$hop_addr")
            hop_inb=",{\"tag\":\"in-hy2-hop\",\"listen\":\"${e_addr}\",\"port\":${hop_socks_port},\"protocol\":\"socks\",\"settings\":{\"udp\":true}}"
            hop_out=",{\"tag\":\"out-hy2-hop\",\"protocol\":\"hysteria\",\"settings\":{\"version\":2,\"address\":\"${e_haddr}\",\"port\":${hop_port}},\"streamSettings\":{\"network\":\"hysteria\",\"security\":\"tls\",\"tlsSettings\":{\"serverName\":\"${e_sni}\",\"alpn\":[\"h3\"]${tls_extra}},\"hysteriaSettings\":{\"version\":2,\"auth\":\"${e_auth}\"},\"finalmask\":${fm_str}}}"
            hop_rule=",{\"type\":\"field\",\"inboundTag\":[\"in-hy2-hop\"],\"outboundTag\":\"out-hy2-hop\"}"
        fi

        cat > "$out_cfg" << EOF
{"log":{"loglevel":"warning"},"inbounds":[{"tag":"in-hy2-direct","listen":"${e_addr}","port":${socks_port},"protocol":"socks","settings":{"udp":true}}${hop_inb}],"outbounds":[{"tag":"out-hy2-direct","protocol":"hysteria","settings":{"version":2,"address":"${e_addr}","port":${port}},"streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":"${e_sni}","alpn":["h3"]${tls_extra}},"hysteriaSettings":{"version":2,"auth":"${e_auth}"},"finalmask":${fm_str}}}${hop_out}],"routing":{"domainStrategy":"AsIs","rules":[{"type":"field","inboundTag":["in-hy2-direct"],"outboundTag":"out-hy2-direct"}${hop_rule}]}}
EOF
    fi
    chmod 600 "$out_cfg" 2>/dev/null || true
    return 0
}

_hy2_detect_non_loopback_ip() {
    local ip4="" ip6=""
    if command -v ip >/dev/null 2>&1; then
        ip4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4, a, "/"); if (a[1] != "" && a[1] !~ /^127\./) {print a[1]; exit}}' || true)
        if [ -n "$ip4" ]; then
            printf '4 %s\n' "$ip4"
            return 0
        fi
        if [ -s /proc/net/if_inet6 ]; then
            ip6=$(ip -6 -o addr show scope global 2>/dev/null | awk '{split($4, a, "/"); if (a[1] != "" && tolower(a[1]) != "::1") {print a[1]; exit}}' || true)
            if [ -n "$ip6" ]; then
                printf '6 %s\n' "$ip6"
                return 0
            fi
        fi
    fi
    return 1
}

hy2_test() {
    local auto_heal=0 build_only=""
    while [ $# -gt 0 ]; do
        case "$1" in
            help|-h|--help) hy2_print_help; return 0 ;;
            --fix|--auto-heal|--heal) auto_heal=1; shift ;;
            --build-only)
                [ $# -ge 2 ] || { echo -e "${RED}❌ --build-only 缺少输出文件路径！${PLAIN}"; return 1; }
                build_only="$2"; shift 2
                ;;
            *)
                echo -e "${RED}❌ 未知参数: $1（运行 'xm hy2 --help' 查看用法）${PLAIN}"
                return 1
                ;;
        esac
    done

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    if ! _hy2_extract_inbound_meta; then
        echo -e "${YELLOW}⚠️ 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启后再执行自检。${PLAIN}"
        return 1
    fi

    local hy2_port="$_HY2_META_PORT" h3_port=""
    if declare -F get_inbound_field >/dev/null 2>&1; then
        h3_port=$(get_inbound_field "xhttp-h3-in" "port" 2>/dev/null || true)
    fi
    if [ -n "$build_only" ]; then
        hy2_build_test_client_config "$build_only" "127.0.0.1" "$hy2_port" "43301"
        return $?
    fi

    if [ ! -x "$XRAY_BIN" ] && ! command -v "$XRAY_BIN" >/dev/null 2>&1; then
        echo -e "${RED}❌ 未找到可执行 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}     Hysteria2 QUIC 握手与端口跳跃真机自检        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"

    local hop_rc=0
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        if [ "$auto_heal" -eq 1 ] && ! hy2_is_hop_rule_live "$hy2_port"; then
            echo -e "${CYAN}>>> 检测到 --fix，正在尝试自动重装丢失的端口跳跃内核规则...${PLAIN}"
            hy2_ensure_hop_rules_live || true
        fi
        if hy2_is_hop_rule_live "$hy2_port"; then
            echo -e "  ${GREEN}✅ 通过${PLAIN} [端口跳跃 PREROUTING 内核规则] (${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp 转发已生效)"
        else
            echo -e "  ${RED}❌ 失败${PLAIN} [端口跳跃 PREROUTING 内核规则] (配置为 ${HY2_HOP_RANGE}，但内核 NAT 规则缺失或端口失步；请执行 ${CYAN}xm hy2 hop heal${PLAIN} 或 ${CYAN}xm hy2 test --fix${PLAIN})"
            hop_rc=1
        fi
        local conflict_msg=""
        if conflict_msg=$(hy2_validate_hop_conflicts "$HY2_HOP_RANGE" "$h3_port" "$hy2_port"); then
            echo -e "  ${GREEN}✅ 通过${PLAIN} [跳跃端口段冲突审计] (${HY2_HOP_RANGE}/udp 无第三方进程或 H3 端口冲突)"
        else
            echo -e "  ${RED}❌ 失败${PLAIN} [跳跃端口段冲突审计] (${conflict_msg})"
            hop_rc=1
        fi
    else
        echo -e "  ${CYAN}ℹ️ 跳过${PLAIN} [端口跳跃规则审计] (当前未开启端口跳跃，仅使用固定端口 ${hy2_port}/udp)"
    fi

    local feat_tags=()
    [ -n "$_HY2_META_OBFS" ] && feat_tags+=("Salamander")
    [ -n "$_HY2_META_ECH_KEYS" ] && feat_tags+=("ECH")
    [ -n "$_HY2_META_CC" ] && feat_tags+=("CC:${_HY2_META_CC}${_HY2_META_BBR_PROF:+-${_HY2_META_BBR_PROF}}")
    local feat_desc="标准 QUIC+TLS"
    [ "${#feat_tags[@]}" -gt 0 ] && feat_desc=$(IFS='+'; echo "${feat_tags[*]}")

    echo -e "${CYAN}>>> 正在启动临时沙箱客户端实测本地 Hysteria2 QUIC 握手 (${feat_desc})...${PLAIN}"
    local sandbox_rc=0
    (
        set +e
        local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid=""
        local _probe_mode="" _probe_bin="" _probe_ip="" _probe_port="" _hy2_cleaned=0

        _hy2_cleanup_output_probe() {
            if [ "$_probe_mode" = "xtables" ] && [ -n "$_probe_bin" ]; then
                while "$_probe_bin" -t nat -D OUTPUT -d "${_probe_ip}" -p udp --dport "${_probe_port}" -j REDIRECT --to-ports "${hy2_port}" 2>/dev/null; do :; done
            elif [ "$_probe_mode" = "nft" ]; then
                nft delete table inet xray_hy2_hop_probe 2>/dev/null || true
            fi
            _probe_mode=""
        }

        _hy2_test_cleanup() {
            [ "$_hy2_cleaned" -eq 1 ] && return 0
            _hy2_cleaned=1
            _hy2_cleanup_output_probe
            if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                kill "$tmp_pid" 2>/dev/null || true
                wait "$tmp_pid" 2>/dev/null || true
            fi
            [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
        }
        trap '_hy2_test_cleanup; exit 130' INT TERM
        trap '_hy2_test_cleanup' EXIT

        tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/xm-hy2-test.XXXXXX" 2>/dev/null || mktemp -d)
        tmp_cfg="${tmp_dir}/client.json"
        tmp_log="${tmp_dir}/client.log"

        local loop_addr="127.0.0.1"
        if command -v ip >/dev/null 2>&1 && ! ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1' && ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; then
            loop_addr="::1"
        fi

        local p_direct="" p_hop="" used_ports=""
        p_direct=$(hy2_pick_free_local_port "")
        used_ports="$p_direct"

        local host_fam="" host_ip="" first_seg="" hop_probe_port=""
        if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && [ "$hop_rc" -eq 0 ]; then
            first_seg="${HY2_HOP_RANGE%%,*}"
            hop_probe_port="${first_seg%%-*}"
            if [[ "$hop_probe_port" =~ ^[0-9]+$ ]] && [ "${EUID:-$(id -u)}" -eq 0 ] 2>/dev/null; then
                read -r host_fam host_ip <<< "$(_hy2_detect_non_loopback_ip || true)"
                if [ "$host_fam" = "4" ] && [ -n "$host_ip" ]; then
                    if command -v iptables >/dev/null 2>&1 && iptables -t nat -I OUTPUT 1 -d "${host_ip}" -p udp --dport "${hop_probe_port}" -j REDIRECT --to-ports "${hy2_port}" >/dev/null 2>&1; then
                        _probe_mode="xtables"; _probe_bin="iptables"; _probe_ip="$host_ip"; _probe_port="$hop_probe_port"
                    elif command -v nft >/dev/null 2>&1 && nft -f - >/dev/null 2>&1 << NFT_PROBE
table inet xray_hy2_hop_probe {
    chain output {
        type nat hook output priority -100; policy accept;
        ip daddr ${host_ip} udp dport ${hop_probe_port} redirect to :${hy2_port}
    }
}
NFT_PROBE
                    then
                        _probe_mode="nft"; _probe_ip="$host_ip"; _probe_port="$hop_probe_port"
                    fi
                elif [ "$host_fam" = "6" ] && [ -n "$host_ip" ]; then
                    if command -v ip6tables >/dev/null 2>&1 && ip6tables -t nat -I OUTPUT 1 -d "${host_ip}" -p udp --dport "${hop_probe_port}" -j REDIRECT --to-ports "${hy2_port}" >/dev/null 2>&1; then
                        _probe_mode="xtables"; _probe_bin="ip6tables"; _probe_ip="$host_ip"; _probe_port="$hop_probe_port"
                    elif command -v nft >/dev/null 2>&1 && nft -f - >/dev/null 2>&1 << NFT_PROBE6
table inet xray_hy2_hop_probe {
    chain output {
        type nat hook output priority -100; policy accept;
        ip6 daddr ${host_ip} udp dport ${hop_probe_port} redirect to :${hy2_port}
    }
}
NFT_PROBE6
                    then
                        _probe_mode="nft"; _probe_ip="$host_ip"; _probe_port="$hop_probe_port"
                    fi
                fi
                if [ -n "$_probe_mode" ]; then
                    p_hop=$(hy2_pick_free_local_port "$used_ports")
                fi
            fi
        fi

        if ! hy2_build_test_client_config "$tmp_cfg" "$loop_addr" "$hy2_port" "$p_direct" "$p_hop" "$host_ip" "$hop_probe_port"; then
            echo -e "  ${RED}❌ 失败${PLAIN} [沙箱客户端配置生成] (无法从 $CONFIG 提取完整 Hysteria2 参数)"
            exit 1
        fi

        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            echo -e "  ${RED}❌ 失败${PLAIN} [沙箱客户端配置语法校验]"
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
            exit 1
        fi

        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
        tmp_pid=$!

        local ready=0 _i can_check_port=0
        if [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ] || command -v ss >/dev/null 2>&1 || { [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; }; then
            can_check_port=1
        fi
        if [ "$can_check_port" -eq 1 ]; then
            for _i in $(seq 1 20); do
                kill -0 "$tmp_pid" 2>/dev/null || break
                if _hy2_is_local_tcp_port_bound "$p_direct"; then
                    ready=1
                    break
                fi
                sleep 0.15
            done
        else
            sleep 0.15
            kill -0 "$tmp_pid" 2>/dev/null && ready=1
        fi
        if [ "$ready" -ne 1 ] && ! kill -0 "$tmp_pid" 2>/dev/null; then
            echo -e "  ${RED}❌ 失败${PLAIN} [沙箱客户端启动] 进程异常退出，日志末尾："
            tail -n 20 "$tmp_log" 2>/dev/null || true
            exit 1
        fi

        local proxy_host
        proxy_host=$(_hy2_format_host_for_url "$loop_addr")
        local probe_url="${HY2_TEST_URL:-https://www.cloudflare.com/cdn-cgi/trace}"
        local fallback_url="https://1.1.1.1/cdn-cgi/trace"
        [ "$loop_addr" = "::1" ] && fallback_url="https://[2606:4700:4700::1111]/cdn-cgi/trace"

        local fail=0 res="" code="" t_sec="" rtt_ms=""
        res=$(curl -sS -x "socks5h://${proxy_host}:${p_direct}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$probe_url" 2>/dev/null || true)
        code="${res%% *}"
        t_sec="${res#* }"
        if [ "$code" != "200" ] && [ "$code" != "204" ] && [ -z "${HY2_TEST_URL:-}" ]; then
            res=$(curl -sS -x "socks5h://${proxy_host}:${p_direct}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$fallback_url" 2>/dev/null || true)
            code="${res%% *}"
            t_sec="${res#* }"
        fi
        [ -z "$code" ] && code="000"
        rtt_ms=$(awk -v t="${t_sec:-0}" 'BEGIN { printf "%.0f", (t + 0) * 1000 }' 2>/dev/null || echo "?")

        if [ "$code" = "200" ] || [ "$code" = "204" ]; then
            echo -e "  ${GREEN}✅ 通过${PLAIN} [主端口 QUIC 握手实测] (${loop_addr}:${hy2_port}/udp | ${feat_desc} -> HTTP ${code}, ${rtt_ms}ms)"
        else
            echo -e "  ${RED}❌ 失败${PLAIN} [主端口 QUIC 握手实测] (${loop_addr}:${hy2_port}/udp -> HTTP ${code}；请确认 Xray 服务正在运行且出口网络正常)"
            fail=1
        fi

        if [ -n "$p_hop" ] && [ -n "$_probe_mode" ]; then
            local h_res="" h_code="" h_sec="" h_ms=""
            h_res=$(curl -sS -x "socks5h://${proxy_host}:${p_hop}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$probe_url" 2>/dev/null || true)
            h_code="${h_res%% *}"
            h_sec="${h_res#* }"
            if [ "$h_code" != "200" ] && [ "$h_code" != "204" ] && [ -z "${HY2_TEST_URL:-}" ]; then
                h_res=$(curl -sS -x "socks5h://${proxy_host}:${p_hop}" -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 6 --max-time 10 "$fallback_url" 2>/dev/null || true)
                h_code="${h_res%% *}"
                h_sec="${h_res#* }"
            fi
            _hy2_cleanup_output_probe
            [ -z "$h_code" ] && h_code="000"
            h_ms=$(awk -v t="${h_sec:-0}" 'BEGIN { printf "%.0f", (t + 0) * 1000 }' 2>/dev/null || echo "?")
            if [ "$h_code" = "200" ] || [ "$h_code" = "204" ]; then
                echo -e "  ${GREEN}✅ 通过${PLAIN} [跳跃端口转发握手实测] (${host_ip}:${hop_probe_port}/udp -> ${hy2_port}/udp -> HTTP ${h_code}, ${h_ms}ms)"
            else
                echo -e "  ${RED}❌ 失败${PLAIN} [跳跃端口转发握手实测] (${host_ip}:${hop_probe_port}/udp -> ${hy2_port}/udp -> HTTP ${h_code}；请检查本机防火墙 INPUT 过滤链或监听地址)"
                fail=1
            fi
        elif [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && [ "$hop_rc" -eq 0 ]; then
            echo -e "  ${CYAN}ℹ️ 提示${PLAIN} [跳跃端口外网路径] 内核 PREROUTING 转发规则已就绪（云主机请同时确认安全组已放行 ${HY2_HOP_RANGE}/udp）"
        fi

        if [ "$fail" -ne 0 ] && [ -s "$tmp_log" ]; then
            echo -e "${YELLOW}--- 沙箱客户端日志末尾 ---${PLAIN}"
            tail -n 20 "$tmp_log" 2>/dev/null || true
        fi
        exit "$fail"
    ) || sandbox_rc=1

    echo -e "${BLUE}==================================================${PLAIN}"
    if [ "$hop_rc" -eq 0 ] && [ "$sandbox_rc" -eq 0 ]; then
        echo -e "${GREEN}🎉 Hysteria2 节点自检全部通过！${PLAIN}"
        return 0
    fi
    echo -e "${RED}⚠️ Hysteria2 自检存在未通过项，请根据上方提示修复后重试。${PLAIN}"
    return 1
}

manage_hy2() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        help|-h|--help)
            hy2_print_help
            return 0
            ;;
        status|info|show)
            hy2_show_status
            ;;
        test|check|self-test|probe)
            hy2_test "$@"
            ;;
        heal|repair)
            hy2_manage_hop heal
            ;;
        enable|on|update|add)
            hy2_enable "$@"
            ;;
        cc|congestion|bbr|profile)
            if [ "$sub" = "bbr" ] && [ $# -gt 0 ]; then
                hy2_set_cc "bbr" "$1"
            else
                hy2_set_cc "$@"
            fi
            ;;
        hop|mport|porthop)
            hy2_manage_hop "$@"
            ;;
        disable|off|remove|del)
            hy2_disable "$@"
            ;;
        "")
            [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先完成 Xray 安装！${PLAIN}"; return 1; }
            while true; do
                echo ""
                hy2_show_status || true
                echo ""
                hy2_load_hop_meta
                local _hop_badge="${YELLOW}[当前: 关]${PLAIN}" _cc_badge="${YELLOW}[当前: 未开启]${PLAIN}" _hy2_p=""
                if _hy2_extract_inbound_meta; then
                    _hy2_p="$_HY2_META_PORT"
                fi
                if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
                    if hy2_is_hop_rule_live "$_hy2_p"; then
                        _hop_badge="${GREEN}[当前: ${HY2_HOP_RANGE}]${PLAIN}"
                    else
                        _hop_badge="${RED}[跳跃规则未生效!]${PLAIN}"
                    fi
                fi
                if hy2_get_current_cc_info; then
                    _cc_badge="${GREEN}[当前: ${_HY2_CUR_CC_BADGE:-$_HY2_CUR_BADGE}]${PLAIN}"
                fi
                echo -e "${CYAN}Hysteria2 协议节点管理:${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改 Hysteria2 完整节点配置 (端口 / 密码 / Salamander / 拥塞控制 / 端口跳跃)"
                echo -e "  ${GREEN}2.${PLAIN} 关闭并移除 Hysteria2 节点"
                if declare -F ech_is_hy2_enabled >/dev/null 2>&1 && ech_is_hy2_enabled; then
                    echo -e "  ${GREEN}3.${PLAIN} 关闭 Hysteria2 独立 TLS ECH 加密 SNI ${GREEN}[当前: 开]${PLAIN}"
                else
                    echo -e "  ${GREEN}3.${PLAIN} 开启 Hysteria2 独立 TLS ECH 加密 SNI ${YELLOW}[当前: 关]${PLAIN}"
                fi
                echo -e "  ${GREEN}4.${PLAIN} 切换拥塞控制算法与 BBR 档位 (standard / conservative / aggressive / Brutal / Reno) ${_cc_badge}"
                echo -e "  ${GREEN}5.${PLAIN} 管理 UDP 端口跳跃 (自动 PREROUTING 转发 + 订阅下发 &mport=) ${_hop_badge}"
                echo -e "  ${GREEN}6.${PLAIN} 真机自检 Hysteria2 QUIC 握手与端口跳跃规则 (test)"
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local c=""
                read_tty -r -p "请选择 [0-6]: " c || return 0
                c=$(echo "$c" | tr -d ' \t\r\n')
                case "$c" in
                    1) hy2_enable || true ;;
                    2) hy2_disable || true ;;
                    3)
                        if declare -F ech_is_hy2_enabled >/dev/null 2>&1 && ech_is_hy2_enabled; then
                            ech_apply_inbound_keys hy2 off || true
                        else
                            ech_apply_inbound_keys hy2 on || true
                        fi
                        ;;
                    4) hy2_set_cc || true ;;
                    5) hy2_manage_hop || true ;;
                    6) hy2_test || true ;;
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            echo -e "${RED}❌ 未知子命令: ${sub}${PLAIN}" >&2
            hy2_print_help
            return 1
            ;;
    esac
}
