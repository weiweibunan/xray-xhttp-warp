#!/bin/bash
# xm 模块: Hysteria2 独立 QUIC 入站、证书识别、UDP 端口跳跃与 BBR/Brutal 调优

hy2_uri_encode() {
    local raw="${1:-}"
    if command -v jq >/dev/null 2>&1; then
        jq -rn --arg v "$raw" '$v|@uri'
    else
        echo "$raw"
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
        pin=$(compute_sha256 "$tmp_der")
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
    local cert_file key_file
    cert_file=$(get_inbound_field "xhttp-cdn-443-in" "cert")
    if [ -n "$cert_file" ] && [ -f "$cert_file" ]; then
        key_file=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.tlsSettings.certificates[0].keyFile // empty' "$CONFIG" 2>/dev/null | head -n1)
        if [ -n "$key_file" ] && [ -f "$key_file" ]; then
            HY2_CERT_FILE="$cert_file"
            HY2_KEY_FILE="$key_file"
            return 0
        fi
    fi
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
        read_tty -p "请选择 [0-2，默认 1]: " c || return 1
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
    local san_ext=""
    if [[ "$ip" == *:* ]] || [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        san_ext="subjectAltName=DNS:www.bing.com,IP:${ip}"
    else
        san_ext="subjectAltName=DNS:${ip}"
    fi
    if openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=www.bing.com" -addext "$san_ext" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1 || \
       openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 -nodes \
        -subj "/CN=www.bing.com" -keyout /etc/xray/cert/hy2_self.key -out /etc/xray/cert/hy2_self.crt >/dev/null 2>&1; then
        chmod 600 /etc/xray/cert/hy2_self.key
        chmod 644 /etc/xray/cert/hy2_self.crt
        HY2_CERT_FILE="/etc/xray/cert/hy2_self.crt"
        HY2_KEY_FILE="/etc/xray/cert/hy2_self.key"
        echo -e "${GREEN}✅ 已生成 Hysteria2 自签名证书: /etc/xray/cert/hy2_self.crt${PLAIN}"
        return 0
    fi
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

hy2_remove_firewall_hop_range() {
    local old_range="${1:-}"
    [ -n "$old_range" ] || return 0
    local IFS=',' seg seg_colon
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
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
CONF="/etc/xray/hy2_hop.conf"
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
    local IFS=',' seg seg_c
    local -a SEGS=()
    read -r -a SEGS <<< "$RG"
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

    local IFS=',' seg seg_colon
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

    if is_systemd; then
        cat > "$HY2_HOP_UNIT" << UNIT_EOF
[Unit]
Description=Xray Hysteria2 UDP Port Hopping Redirect Rules
After=network-pre.target ufw.service firewalld.service netfilter-persistent.service iptables.service ip6tables.service nftables.service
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

hy2_build_share_uri() {
    local ip_arg="${1:-}"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1
    local hy2_json
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$hy2_json" ] || return 1

    local port auth obfs_pw cert_file sni ip host_addr sni_qs insecure_flag=0 qs=""
    port=$(echo "$hy2_json" | jq -r '.port // empty')
    auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // .streamSettings.hysteriaSettings.auth // empty')
    obfs_pw=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
    cert_file=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // empty')
    [ -z "$port" ] || [ -z "$auth" ] && return 1

    ip="${ip_arg:-$(fetch_public_ip)}"
    sni=$(extract_sni_from_cert "$cert_file")
    local pin_sha256="" is_ca_ip_cert=0
    if hy2_cert_is_trusted_domain "$cert_file" "$sni"; then
        host_addr=$(format_host_for_url "$sni")
        sni_qs="$sni"
        insecure_flag=0
    elif hy2_cert_is_ca_signed "$cert_file"; then
        # CA 签发的泛域名证书 (*.example.com) 或 Let's Encrypt 正式短期 IP 证书
        host_addr=$(format_host_for_url "$ip")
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
        host_addr=$(format_host_for_url "$ip")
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
    local hy2_ech_keys hy2_ech_cfg=""
    hy2_ech_keys=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$hy2_ech_keys" ] && [ "$is_ca_ip_cert" -eq 0 ]; then
        hy2_ech_cfg=$(ech_derive_config_list "$hy2_ech_keys" 2>/dev/null || true)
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
    _HY2_CUR_BADGE="未开启"
    _HY2_CUR_DETAIL="未开启 Hysteria2 节点"
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1
    local hy2_json cc_mode bbr_prof brutal_up brutal_down up_num down_num
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$hy2_json" ] || return 1

    cc_mode=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' 2>/dev/null || true)
    bbr_prof=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' 2>/dev/null || true)
    brutal_up=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null || true)
    brutal_down=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null || true)
    up_num=$(printf '%s' "$brutal_up" | grep -oE '[0-9]+' | head -n1 || true)
    down_num=$(printf '%s' "$brutal_down" | grep -oE '[0-9]+' | head -n1 || true)

    if [ "$cc_mode" = "reno" ]; then
        _HY2_CUR_KEY="reno"
        _HY2_CUR_BADGE="Reno"
        _HY2_CUR_DETAIL="Reno 传统丢包退避 (极度保守)"
    elif [ "$cc_mode" != "bbr" ] && { [ -n "$brutal_up" ] || [ -n "$brutal_down" ]; }; then
        _HY2_CUR_KEY="brutal"
        if [ -n "$up_num" ] && [ -n "$down_num" ]; then
            _HY2_CUR_BADGE="Brutal ${up_num}/${down_num}Mbps"
        else
            _HY2_CUR_BADGE="Brutal ${brutal_up:-?}/${brutal_down:-?}"
        fi
        _HY2_CUR_DETAIL="Brutal 恒定发包 (上行 ${brutal_up:-默认} / 下行 ${brutal_down:-默认})"
    elif [ "$cc_mode" = "bbr" ]; then
        case "$bbr_prof" in
            conservative)
                _HY2_CUR_KEY="conservative"
                _HY2_CUR_BADGE="BBR-conservative"
                _HY2_CUR_DETAIL="BBR - conservative (保守稳健 / 超调抑制与队列排空)"
                ;;
            aggressive)
                _HY2_CUR_KEY="aggressive"
                _HY2_CUR_BADGE="BBR-aggressive"
                _HY2_CUR_DETAIL="BBR - aggressive (激进抢占 / 3.0x 爬坡与 2.5x 窗口)"
                ;;
            *)
                _HY2_CUR_KEY="standard"
                _HY2_CUR_BADGE="BBR-standard"
                _HY2_CUR_DETAIL="BBR - standard (默认综合均衡，防测速断流)"
                ;;
        esac
    else
        _HY2_CUR_KEY="default"
        _HY2_CUR_BADGE="默认协商"
        _HY2_CUR_DETAIL="默认协商 (未显式锁定 BBR，建议锁定 BBR-standard)"
    fi
    return 0
}

hy2_show_status() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG！${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 缺少 jq，无法解析 Hysteria2 状态！${PLAIN}"
        return 1
    fi
    local hy2_json
    hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           Hysteria2 协议节点状态                 ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -z "$hy2_json" ]; then
        echo -e "  节点状态   : ${YELLOW}未开启${PLAIN}"
        echo -e "  开启提示   : 执行 ${GREEN}xm hy2 enable${PLAIN} 即可一键开启 Hysteria2 节点。"
        echo -e "${BLUE}==================================================${PLAIN}"
        return 0
    fi
    local port auth obfs_pw cert_file cc_mode bbr_prof brutal_up brutal_down share_uri pin_sha256="" sni_chk=""
    local ech_keys_hy2 ech_cfg_hy2="" ech_outer_hy2=""
    port=$(echo "$hy2_json" | jq -r '.port // "未知"')
    auth=$(echo "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // .streamSettings.hysteriaSettings.auth // "未知"')
    obfs_pw=$(echo "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | head -n1)
    cert_file=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.certificates[0].certificateFile // "未知"')
    cc_mode=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty')
    bbr_prof=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty')
    brutal_up=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty')
    brutal_down=$(echo "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty')
    ech_keys_hy2=$(echo "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty')
    if [ -n "$ech_keys_hy2" ]; then
        ech_cfg_hy2=$(ech_derive_config_list "$ech_keys_hy2" 2>/dev/null || true)
        [ -n "$ech_cfg_hy2" ] && ech_outer_hy2=$(ech_extract_public_name "$ech_cfg_hy2" 2>/dev/null || true)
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
        echo -e "  端口跳跃   : ${GREEN}已开启${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${port}/udp${PLAIN}，分享链接已自动附带 ${YELLOW}&mport=${HY2_HOP_RANGE}${PLAIN})"
    else
        echo -e "  端口跳跃   : ${YELLOW}未开启${PLAIN} (固定单端口，可执行 ${CYAN}xm hy2 hop on${PLAIN} 开启 ${HY2_HOP_DEFAULT_RANGE} 跳跃防单流 QoS)"
    fi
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
    echo -e "  客户端提示 : ${CYAN}v2rayN 等客户端建议将 Hysteria 上下行带宽填 0/0 以双端启用 BBR 防断流${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
}

hy2_enable() {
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
            *) echo -e "${RED}❌ 未知参数: $1${PLAIN}"; return 1 ;;
        esac
    done

    local cur_hy2_json cur_port cur_auth cur_obfs cur_cc cur_bbr_prof cur_up cur_down cur_ech_keys h3_port xc_port xt_port socks_port default_port ip
    cur_hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | head -n1 || true)
    cur_port=$(echo "$cur_hy2_json" | jq -r '.port // empty' 2>/dev/null || true)
    cur_auth=$(echo "$cur_hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty' 2>/dev/null || true)
    cur_obfs=$(echo "$cur_hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' 2>/dev/null | head -n1 || true)
    cur_cc=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' 2>/dev/null || true)
    cur_bbr_prof=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' 2>/dev/null || true)
    cur_up=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_down=$(echo "$cur_hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)
    cur_ech_keys=$(echo "$cur_hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty' 2>/dev/null || true)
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
        if [ "$HY2_ECH_DISABLED" != "1" ] && ech_generate_pair "$ECH_DEFAULT_OUTER_SNI" >/dev/null 2>&1; then
            cur_ech_keys="$_ECH_GEN_KEYS"
        fi
    fi
    h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    xc_port=$(get_inbound_field "xhttp-cdn-443-in" "port")
    xt_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    socks_port=$(jq -r '(.outbounds // [])[] | select(.tag=="socks-warp") | .settings.servers[0].port // empty' "$CONFIG" 2>/dev/null | head -n1 || true)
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
            read_tty -p "请输入 Hysteria2 UDP 监听端口 [1-65535，默认 ${default_port}，输入 0 取消]: " input_port || return 1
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
        read_tty -p "请输入 Hysteria2 认证密码 [${def_auth_hint}]: " input_auth || return 1
        input_auth=$(echo "$input_auth" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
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
        read_tty -p "是否启用 Salamander UDP 混淆？(抗 UDP QoS，部分精简客户端需单独支持) [${obfs_def}]: " obfs_ans || obfs_ans=""
        if { [ -n "$cur_obfs" ] && [[ "$obfs_ans" != "n" && "$obfs_ans" != "N" ]]; } || { [ -z "$cur_obfs" ] && [[ "$obfs_ans" == "y" || "$obfs_ans" == "Y" ]]; }; then
            local input_obfs="" o_hint="回车随机生成"
            [ -n "$cur_obfs" ] && o_hint="回车保持现有"
            read_tty -p "请输入 Salamander 混淆密码 [${o_hint}]: " input_obfs || return 1
            input_obfs=$(echo "$input_obfs" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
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
            read_tty -p "请输入选项 [1-4 或 上行/下行，直接回车保持 ${_cur_desc}]: " cc_in || cc_in=""
        else
            read_tty -p "请输入选项 [1-4 或 上行/下行，直接回车默认 1 (BBR-standard)]: " cc_in || cc_in=""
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
                read_tty -p "UDP 端口跳跃范围 (防运营商单流 QoS) [回车保持现有 ${cur_hop_range}，输入 0 关闭]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="set"
                    target_hop_range="$cur_hop_range"
                    break
                fi
            elif [ "$HY2_HOP_DISABLED" = "1" ]; then
                read_tty -p "UDP 端口跳跃当前已关闭 [直接回车保持关闭，输入 y 开启默认 ${HY2_HOP_DEFAULT_RANGE} 或填范围]: " hop_in || hop_in=""
                hop_in=$(echo "$hop_in" | tr -d ' \t\r\n')
                if [ -z "$hop_in" ]; then
                    target_hop_action="off"
                    break
                fi
            else
                read_tty -p "是否开启 UDP 端口跳跃？(自动配 PREROUTING 转发并下发 &mport=) [直接回车默认开启 ${HY2_HOP_DEFAULT_RANGE}，输入 0 关闭或填其他范围]: " hop_in || hop_in=""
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
    local hy2_listen_addr
    hy2_listen_addr=$(xm_get_xray_listen_addr)
    hy2_inbound_json=$(jq -cn \
        --arg listen_addr "$hy2_listen_addr" \
        --argjson port "$hy2_port" \
        --arg auth "$hy2_auth" \
        --arg cert "$HY2_CERT_FILE" \
        --arg key "$HY2_KEY_FILE" \
        --arg ech_keys "$cur_ech_keys" \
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
                read_tty -p "是否立即升级 Xray 官方最新内核后重试？[Y/n]: " up_ans || up_ans="n"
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

    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"

    open_firewall_port_xm udp "$hy2_port"
    if [ "$target_hop_action" = "off" ]; then
        hy2_hop_disable
    elif [ "$target_hop_action" = "set" ] && [ -n "$target_hop_range" ]; then
        hy2_hop_setup "$target_hop_range" "$hy2_port" "$h3_port" || true
    fi
    restart_xray_only
    echo -e "${GREEN}✅ Hysteria2 节点配置已生效（自动共享当前 WARP AI / xm route 分流规则）！${PLAIN}"
    hy2_show_status
    hy2_load_hop_meta
    if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp 及跳跃段 ${HY2_HOP_RANGE}/udp${PLAIN}"
    else
        echo -e "${YELLOW}💡 云服务器请确认安全组/外层防火墙已放行 UDP 端口: ${hy2_port}/udp${PLAIN}"
    fi
}

hy2_disable() {
    local flag="${1:-}"
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法移除 Hysteria2 入站！${PLAIN}"
        return 1
    fi
    if ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前未开启 Hysteria2 节点，无需关闭。${PLAIN}"
        return 0
    fi
    if [ "$flag" != "--yes" ] && [ "$flag" != "-y" ]; then
        local confirm=""
        read_tty -p "⚠️ 确认关闭并移除 Hysteria2 节点吗？[y/N]: " confirm || return 0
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
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    hy2_hop_teardown
    rm -f /etc/xray/cert/hy2_self.crt /etc/xray/cert/hy2_self.key
    restart_xray_only
    echo -e "${GREEN}✅ 已关闭并移除 Hysteria2 节点及端口跳跃规则（原有 XHTTP 与分流规则不受影响）！${PLAIN}"
}

hy2_set_cc() {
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
    local prev_badge="${_HY2_CUR_BADGE}" prev_key="${_HY2_CUR_KEY}" prev_detail="${_HY2_CUR_DETAIL}"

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
            read_tty -p "请选择 [1-5，当前为默认协商，直接回车锁定 1 (BBR-standard)，输入 0 取消]: " sel || return 0
        else
            read_tty -p "请选择 [1-5，直接回车保持当前 (${prev_badge})，输入 0 取消]: " sel || return 0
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
                read_tty -p "请输入 Brutal 上行/下行带宽 Mbps（如 30/200）: " arg2 || return 0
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

    local tmp_dir tmp_cfg err_out=""
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson qp "$qp_json" '
        .inbounds |= map(
            if .tag == "hysteria2-in" then
                .streamSettings.finalmask = ((.streamSettings.finalmask // {}) + {quicParams: $qp})
            else . end
        )
    ' "$CONFIG" > "$tmp_cfg"

    if ! err_out=$(XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" 2>&1); then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已保留原配置：${PLAIN}"
        echo "$err_out"
        return 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    restart_xray_only
    echo -e "${GREEN}✅ Hysteria2 服务端拥塞控制已切换: ${prev_badge} -> ${desc}${PLAIN}"
    hy2_show_status
}

hy2_manage_hop() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1 || ! jq -e '(.inbounds // []) | any(.tag == "hysteria2-in")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}💡 当前尚未开启 Hysteria2 节点，请先执行 'xm hy2 enable' 开启节点。${PLAIN}"
        return 1
    fi
    local hy2_port h3_port arg="${1:-}"
    hy2_port=$(get_inbound_field "hysteria2-in" "port")
    h3_port=$(get_inbound_field "xhttp-h3-in" "port")
    [ -n "$hy2_port" ] || { echo -e "${RED}❌ 无法读取当前 Hysteria2 监听端口！${PLAIN}"; return 1; }

    hy2_load_hop_meta
    if [ "$arg" = "status" ] || [ "$arg" = "show" ] || [ "$arg" = "info" ]; then
        hy2_show_status
        return 0
    fi

    if [ -z "$arg" ]; then
        echo ""
        echo -e "${CYAN}Hysteria2 UDP 端口跳跃管理 (服务端 PREROUTING REDIRECT + 订阅自动附带 &mport=):${PLAIN}"
        if [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ]; then
            echo -e "  当前状态: ${GREEN}已开启${PLAIN} (${CYAN}${HY2_HOP_RANGE}/udp -> ${hy2_port}/udp${PLAIN})"
        else
            echo -e "  当前状态: ${YELLOW}未开启${PLAIN} (仅固定监听 ${CYAN}${hy2_port}/udp${PLAIN})"
        fi
        echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改跳跃端口段 (默认推荐 ${GREEN}${HY2_HOP_DEFAULT_RANGE}${PLAIN}，防运营商五元组/单端口限流断流)"
        echo -e "  ${GREEN}2.${PLAIN} 关闭端口跳跃并清理转发规则"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local sel=""
        read_tty -p "请选择 [1-2，直接回车默认 1，输入 0 取消]: " sel || return 0
        sel=$(echo "$sel" | tr -d ' \t\r\n')
        case "$sel" in
            0) return 0 ;;
            ""|1)
                local def_rg="${HY2_HOP_RANGE:-$HY2_HOP_DEFAULT_RANGE}" in_rg=""
                read_tty -p "请输入 UDP 跳跃端口范围 [默认 ${def_rg}，支持多段如 20000-20499,20600-20999]: " in_rg || return 0
                in_rg=$(echo "$in_rg" | tr -d ' \t\r\n')
                arg="${in_rg:-$def_rg}"
                ;;
            2) arg="off" ;;
            *) arg="$sel" ;;
        esac
    fi

    local norm=""
    if ! norm=$(hy2_normalize_hop_range "$arg") || [ -z "$norm" ]; then
        echo -e "${RED}❌ 无效的端口跳跃参数: ${arg}（用法: xm hy2 hop [on | off | 20000-20999]）${PLAIN}"
        return 1
    fi

    if [ "$norm" = "off" ]; then
        hy2_hop_disable
        echo -e "${GREEN}✅ 已关闭 Hysteria2 UDP 端口跳跃并清理全部转发规则（请重新导入订阅链接更新客户端）。${PLAIN}"
        hy2_show_status
        return 0
    fi

    if hy2_hop_setup "$norm" "$hy2_port" "$h3_port"; then
        echo -e "${GREEN}✅ 已开启 Hysteria2 UDP 端口跳跃: ${norm}/udp -> ${hy2_port}/udp（Systemd 开机持久化已写入）！${PLAIN}"
        hy2_show_status
        echo -e "${YELLOW}💡 重要提醒: ① 请在云服务商安全组放行 UDP 端口段 ${norm}；② 客户端刷新一次订阅 (xm sub / xm info) 即可自动获取 &mport=${norm}（建议客户端跳跃间隔保持 20~30 秒）。${PLAIN}"
        return 0
    fi
    return 1
}

manage_hy2() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        status|info|show)
            hy2_show_status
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
            while true; do
                echo ""
                hy2_show_status || true
                echo ""
                hy2_load_hop_meta
                local _hop_badge="${YELLOW}[当前: 关]${PLAIN}" _cc_badge="${YELLOW}[当前: 未开启]${PLAIN}"
                [ "$HY2_HOP_ENABLED" = "1" ] && [ -n "$HY2_HOP_RANGE" ] && _hop_badge="${GREEN}[当前: ${HY2_HOP_RANGE}]${PLAIN}"
                if hy2_get_current_cc_info; then
                    _cc_badge="${GREEN}[当前: ${_HY2_CUR_BADGE}]${PLAIN}"
                fi
                echo -e "${CYAN}Hysteria2 协议节点管理:${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 开启 / 修改 Hysteria2 完整节点配置 (端口 / 密码 / Salamander / 拥塞控制 / 端口跳跃)"
                echo -e "  ${GREEN}2.${PLAIN} 关闭并移除 Hysteria2 节点"
                if ech_is_hy2_enabled; then
                    echo -e "  ${GREEN}3.${PLAIN} 关闭 Hysteria2 独立 TLS ECH 加密 SNI ${GREEN}[当前: 开]${PLAIN}"
                else
                    echo -e "  ${GREEN}3.${PLAIN} 开启 Hysteria2 独立 TLS ECH 加密 SNI ${YELLOW}[当前: 关]${PLAIN}"
                fi
                echo -e "  ${GREEN}4.${PLAIN} 切换拥塞控制算法与 BBR 档位 (standard / conservative / aggressive / Brutal / Reno) ${_cc_badge}"
                echo -e "  ${GREEN}5.${PLAIN} 管理 UDP 端口跳跃 (自动 PREROUTING 转发 + 订阅下发 &mport=) ${_hop_badge}"
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local c=""
                read_tty -p "请选择 [0-5]: " c || return 0
                c=$(echo "$c" | tr -d ' \t\r\n')
                case "$c" in
                    1) hy2_enable || true ;;
                    2) hy2_disable || true ;;
                    3)
                        if ech_is_hy2_enabled; then
                            ech_apply_inbound_keys hy2 off || true
                        else
                            ech_apply_inbound_keys hy2 on || true
                        fi
                        ;;
                    4) hy2_set_cc || true ;;
                    5) hy2_manage_hop || true ;;
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            echo "用法:"
            echo "  xm hy2                                   打开 Hysteria2 交互管理菜单"
            echo "  xm hy2 status                            查看 Hysteria2 状态与分享链接"
            echo "  xm hy2 cc [standard|conservative|aggressive|reno|brutal UP/DOWN]"
            echo "                                           快捷切换服务端拥塞控制算法或 BBR 档位"
            echo "  xm hy2 hop [on|off|20000-20999]          开启/修改/关闭 UDP 端口跳跃转发并自动更新订阅 &mport="
            echo "  xm hy2 enable [选项]                     开启/更新 Hysteria2 (--bbr [档位] | --hop 20000-20999 | --no-hop --port P --auth PW --obfs OPW --yes)"
            echo "  xm hy2 disable [--yes]                   关闭并移除 Hysteria2 节点及端口跳跃规则"
            return 1
            ;;
    esac
}
