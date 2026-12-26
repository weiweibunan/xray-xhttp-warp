#!/bin/bash
# xm 模块: 防火墙端口放行/持久化辅助 (ufw/firewalld/iptables/nftables) 与 SSH 端口/密钥/StrictModes 防锁死安全中心

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"

_xm_fw_parse_args() {
    _XM_FW_PROTO=""
    _XM_FW_SEGS=()
    local a1 a2 raw_ports=""
    a1=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    a2=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]' | tr -d ' \t\r\n')
    if [ "$a1" = "tcp" ] || [ "$a1" = "udp" ]; then
        _XM_FW_PROTO="$a1"
        raw_ports="$a2"
    elif [ "$a2" = "tcp" ] || [ "$a2" = "udp" ]; then
        _XM_FW_PROTO="$a2"
        raw_ports="$a1"
    else
        return 1
    fi
    [ -n "$raw_ports" ] || return 1
    local IFS=',' seg s e
    for seg in $raw_ports; do
        seg="${seg//:/-}"
        if [[ "$seg" =~ ^[0-9]+$ ]]; then
            [ "$seg" -ge 1 ] && [ "$seg" -le 65535 ] || return 1
            _XM_FW_SEGS+=("$seg")
        elif [[ "$seg" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            s="${BASH_REMATCH[1]}"; e="${BASH_REMATCH[2]}"
            [ "$s" -ge 1 ] && [ "$e" -le 65535 ] && [ "$s" -le "$e" ] || return 1
            _XM_FW_SEGS+=("${s}-${e}")
        else
            return 1
        fi
    done
    [ "${#_XM_FW_SEGS[@]}" -gt 0 ]
}

_xm_fw_resolve_nft_paths() {
    local base_etc="/etc/xray"
    if [ -n "${XM_ETC_DIR:-}" ]; then
        base_etc="$XM_ETC_DIR"
    elif [ -n "${CONFIG:-}" ] && [ "$CONFIG" != "/etc/xray/config.json" ]; then
        base_etc=$(dirname "$CONFIG")
    elif [ -n "${XRAY_CONFIG:-}" ] && [ "$XRAY_CONFIG" != "/etc/xray/config.json" ]; then
        base_etc=$(dirname "$XRAY_CONFIG")
    fi
    if [ -n "${NFT_PORTS_CONF:-}" ] && { [ "$NFT_PORTS_CONF" != "/etc/xray/nft_ports.conf" ] || [ "$base_etc" = "/etc/xray" ]; }; then
        _XM_NFT_CONF="$NFT_PORTS_CONF"
    else
        _XM_NFT_CONF="${base_etc}/nft_ports.conf"
    fi
    if [ -n "${NFT_PORTS_SCRIPT:-}" ] && { [ "$NFT_PORTS_SCRIPT" != "/etc/xray/nft_ports_apply.sh" ] || [ "$base_etc" = "/etc/xray" ]; }; then
        _XM_NFT_SCRIPT="$NFT_PORTS_SCRIPT"
    else
        _XM_NFT_SCRIPT="${base_etc}/nft_ports_apply.sh"
    fi
    _XM_NFT_UNIT="${NFT_PORTS_UNIT:-/etc/systemd/system/xray-nft-ports.service}"
}

_xm_fw_retrigger_hy2_hop() {
    local hop_sh="${HY2_HOP_SCRIPT:-/etc/xray/hy2_hop_apply.sh}"
    if [ -x "$hop_sh" ]; then
        "$hop_sh" start >/dev/null 2>&1 || true
    fi
}

_xm_fw_ensure_nft_persistence() {
    _xm_fw_resolve_nft_paths
    mkdir -p "$(dirname "$_XM_NFT_SCRIPT")"
    cat > "$_XM_NFT_SCRIPT" << 'NFT_APPLY_EOF'
#!/bin/bash
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "/etc/xray")
CONF="${NFT_PORTS_CONF:-${SELF_DIR}/nft_ports.conf}"
ACTION="${1:-start}"

command -v nft >/dev/null 2>&1 || exit 0
[ -f "$CONF" ] || exit 0

nft_rs=$(nft list ruleset 2>/dev/null || true)
[ -n "$nft_rs" ] || exit 0

nft_targets=$(printf '%s\n' "$nft_rs" | awk '
    /^table[[:space:]]+/ { fam=$2; tbl=$3; gsub(/\{/,"",tbl); in_chn=0 }
    /^[[:space:]]*chain[[:space:]]+/ { chn=$2; gsub(/\{/,"",chn); in_chn=1; is_in=0; has_drop=0 }
    in_chn && /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/ {
        is_in=1
        if ($0 ~ /policy[[:space:]]+(drop|reject)/) has_drop=1
    }
    in_chn && is_in && /(^|[[:space:]])(drop|reject)([[:space:];]|$)/ { has_drop=1 }
    in_chn && /^[[:space:]]*\}/ {
        if (is_in && has_drop && (fam == "inet" || fam == "ip" || fam == "ip6") && tbl != "" && tbl != "xray_hy2_hop" && tbl != "firewalld" && tbl !~ /^ufw/ && chn != "") {
            print fam, tbl, chn
        }
        in_chn=0
    }
')
[ -n "$nft_targets" ] || exit 0

if [ "$ACTION" = "stop" ] || [ "$ACTION" = "flush" ]; then
    while read -r proto seg; do
        [[ "$proto" =~ ^(tcp|udp)$ ]] && [[ "$seg" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
        while read -r fam tbl chn; do
            [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
            handles=$(nft -a list chain "$fam" "$tbl" "$chn" 2>/dev/null | awk -v p="$proto" -v s="$seg" '
                $0 ~ ("(^|[[:space:]])" p "[[:space:]]+dport[[:space:]]+" s "[[:space:]]+accept([[:space:];]|$)") {
                    for (i = 1; i <= NF; i++) if ($i == "handle" && (i + 1) <= NF) print $(i + 1)
                }
            ' || true)
            for h in $handles; do
                nft delete rule "$fam" "$tbl" "$chn" handle "$h" >/dev/null 2>&1 || true
            done
        done <<< "$nft_targets"
    done < "$CONF"
    exit 0
fi

nft_ok=0
nft_fail=0
while read -r fam tbl chn; do
    [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
    chain_txt=$(nft list chain "$fam" "$tbl" "$chn" 2>/dev/null || true)
    while read -r proto seg; do
        [[ "$proto" =~ ^(tcp|udp)$ ]] && [[ "$seg" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
        if printf '%s\n' "$chain_txt" | grep -qE "(^|[[:space:]])${proto}[[:space:]]+dport[[:space:]]+${seg}[[:space:]]+accept([[:space:];]|$)"; then
            nft_ok=1
        elif nft insert rule "$fam" "$tbl" "$chn" "$proto" dport "$seg" accept >/dev/null 2>&1; then
            nft_ok=1
        else
            nft_fail=1
        fi
    done < "$CONF"
done <<< "$nft_targets"

if [ "$nft_fail" -eq 1 ]; then
    exit 2
fi
if [ "$nft_ok" -eq 1 ] && [ "${NFT_APPLY_VERBOSE:-0}" = "1" ]; then
    echo "APPLIED"
fi
exit 0
NFT_APPLY_EOF
    chmod 755 "$_XM_NFT_SCRIPT"

    if is_systemd && [ -w "$(dirname "$_XM_NFT_UNIT")" ]; then
        cat > "$_XM_NFT_UNIT" << UNIT_EOF
[Unit]
Description=Xray & SSH Managed nftables Input Port Allowances
After=network-pre.target nftables.service
PartOf=nftables.service
Before=xray.service

[Service]
Type=oneshot
ExecStart=${_XM_NFT_SCRIPT} start
ExecStop=${_XM_NFT_SCRIPT} stop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$(basename "$_XM_NFT_UNIT")" >/dev/null 2>&1 || true
    fi
}

_xm_fw_nft_conf_upsert() {
    local proto="$1" seg="$2"
    _xm_fw_resolve_nft_paths
    mkdir -p "$(dirname "$_XM_NFT_CONF")"
    local tmp_f
    tmp_f=$(umask 077 && mktemp "${_XM_NFT_CONF}.XXXXXX")
    {
        [ -f "$_XM_NFT_CONF" ] && awk 'NF>=2 && ($1=="tcp" || $1=="udp") && $2 ~ /^[0-9]+(-[0-9]+)?$/ {print $1, $2}' "$_XM_NFT_CONF" 2>/dev/null || true
        printf '%s %s\n' "$proto" "$seg"
    } | awk '!seen[$1 " " $2]++' > "$tmp_f"
    chmod 600 "$tmp_f"
    mv -f "$tmp_f" "$_XM_NFT_CONF"
}

_xm_fw_nft_conf_remove() {
    local proto="$1" seg="$2"
    _xm_fw_resolve_nft_paths
    [ -f "$_XM_NFT_CONF" ] || return 0
    local tmp_f
    tmp_f=$(umask 077 && mktemp "${_XM_NFT_CONF}.XXXXXX")
    awk -v p="$proto" -v s="$seg" 'NF>=2 && !($1==p && $2==s) {print $1, $2}' "$_XM_NFT_CONF" 2>/dev/null > "$tmp_f" || true
    chmod 600 "$tmp_f"
    mv -f "$tmp_f" "$_XM_NFT_CONF"
}

open_firewall_port_xm() {
    _LAST_NFT_BLOCKED=0
    if ! _xm_fw_parse_args "${1:-}" "${2:-}"; then
        return 1
    fi
    local proto="$_XM_FW_PROTO" seg seg_c line_num line6_num disp=""
    local -a segs=("${_XM_FW_SEGS[@]}") opened=()
    disp=$(IFS=','; printf '%s' "${segs[*]}")

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        local ufw_ok=0
        for seg in "${segs[@]}"; do
            ufw allow "${seg//-/:}/${proto}" >/dev/null 2>&1 && ufw_ok=1 || true
        done
        [ "$ufw_ok" -eq 1 ] && opened+=("ufw")
        _xm_fw_retrigger_hy2_hop
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local fwd_ok=0
        for seg in "${segs[@]}"; do
            firewall-cmd --add-port="${seg}/${proto}" --permanent >/dev/null 2>&1 && fwd_ok=1 || true
        done
        if [ "$fwd_ok" -eq 1 ] && firewall-cmd --reload >/dev/null 2>&1; then
            opened+=("firewalld")
        fi
        _xm_fw_retrigger_hy2_hop
    else
        if command -v iptables >/dev/null 2>&1; then
            if iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                local v4_changed=0
                for seg in "${segs[@]}"; do
                    seg_c="${seg//-/:}"
                    if ! iptables -C INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; then
                        line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="0.0.0.0/0" && ($5=="0.0.0.0" || $5=="0.0.0.0/0") {print $1; exit}')
                        [ -z "$line_num" ] && line_num=$(iptables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                        if [ -n "$line_num" ]; then
                            iptables -I INPUT "$line_num" -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v4_changed=1 || true
                        else
                            iptables -A INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v4_changed=1 || true
                        fi
                    fi
                done
                if [ "$v4_changed" -eq 1 ]; then
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v iptables-save >/dev/null 2>&1; then
                        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
                    fi
                fi
                opened+=("iptables")
            fi
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            if ip6tables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT .*-j (REJECT|DROP)'; then
                local v6_changed=0
                for seg in "${segs[@]}"; do
                    seg_c="${seg//-/:}"
                    if ! ip6tables -C INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; then
                        line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2 ~ /^(REJECT|DROP)$/ && $4=="::/0" && $5=="::/0" {print $1; exit}')
                        [ -z "$line6_num" ] && line6_num=$(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT" || $2=="DROP" {print $1; exit}')
                        if [ -n "$line6_num" ]; then
                            ip6tables -I INPUT "$line6_num" -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v6_changed=1 || true
                        else
                            ip6tables -A INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null && v6_changed=1 || true
                        fi
                    fi
                done
                if [ "$v6_changed" -eq 1 ]; then
                    if command -v netfilter-persistent >/dev/null 2>&1; then
                        netfilter-persistent save >/dev/null 2>&1 || true
                    elif [ -d /etc/iptables ] && command -v ip6tables-save >/dev/null 2>&1; then
                        ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
                    fi
                fi
                opened+=("ip6tables")
            fi
        fi
        # 独立于 iptables 评估并持久化 nftables 入站规则（解决 iptables+nft 并存主机漏放行与重启/重载丢失问题）
        if command -v nft >/dev/null 2>&1; then
            for seg in "${segs[@]}"; do
                _xm_fw_nft_conf_upsert "$proto" "$seg"
            done
            _xm_fw_ensure_nft_persistence
            local nft_out="" nft_rc=0
            nft_out=$(NFT_APPLY_VERBOSE=1 NFT_PORTS_CONF="$_XM_NFT_CONF" "$_XM_NFT_SCRIPT" start 2>/dev/null) || nft_rc=$?
            if [ "$nft_rc" -eq 0 ]; then
                if printf '%s\n' "$nft_out" | grep -q '^APPLIED$'; then
                    opened+=("nftables")
                fi
            else
                _LAST_NFT_BLOCKED=1
                echo -e "${RED}⚠️ 检测到本机启用了拦截型 nftables 入站规则，但自动插入 ${disp}/${proto} 放行规则失败！${PLAIN}"
            fi
        fi
    fi

    if [ "${#opened[@]}" -gt 0 ]; then
        echo -e "${GREEN}✅ 已在本机防火墙 (${opened[*]}) 放行 ${disp}/${proto}！${PLAIN}"
    elif [ "${_LAST_NFT_BLOCKED:-0}" -ne 1 ]; then
        echo -e "${CYAN}ℹ️ 本机未启用拦截型防火墙规则（无需额外放行 ${disp}/${proto}）。${PLAIN}"
    fi
}

close_firewall_port_xm() {
    if ! _xm_fw_parse_args "${1:-}" "${2:-}"; then
        return 1
    fi
    local proto="$_XM_FW_PROTO" seg seg_c
    local -a segs=("${_XM_FW_SEGS[@]}")

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        for seg in "${segs[@]}"; do
            ufw delete allow "${seg//-/:}/${proto}" >/dev/null 2>&1 || true
        done
        _xm_fw_retrigger_hy2_hop
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local changed=0
        for seg in "${segs[@]}"; do
            firewall-cmd --remove-port="${seg}/${proto}" --permanent >/dev/null 2>&1 && changed=1 || true
        done
        if [ "$changed" -eq 1 ]; then
            firewall-cmd --reload >/dev/null 2>&1 || true
            _xm_fw_retrigger_hy2_hop
        fi
    else
        if command -v iptables >/dev/null 2>&1; then
            local v4_rm=0 _g4=0
            for seg in "${segs[@]}"; do
                seg_c="${seg//-/:}"
                _g4=0
                while [ "$_g4" -lt 16 ] && iptables -D INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; do
                    v4_rm=1
                    _g4=$((_g4 + 1))
                done
            done
            if [ "$v4_rm" -eq 1 ]; then
                if command -v netfilter-persistent >/dev/null 2>&1; then
                    netfilter-persistent save >/dev/null 2>&1 || true
                elif [ -d /etc/iptables ] && command -v iptables-save >/dev/null 2>&1; then
                    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
                fi
            fi
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            local v6_rm=0 _g6=0
            for seg in "${segs[@]}"; do
                seg_c="${seg//-/:}"
                _g6=0
                while [ "$_g6" -lt 16 ] && ip6tables -D INPUT -p "$proto" --dport "$seg_c" -j ACCEPT 2>/dev/null; do
                    v6_rm=1
                    _g6=$((_g6 + 1))
                done
            done
            if [ "$v6_rm" -eq 1 ]; then
                if command -v netfilter-persistent >/dev/null 2>&1; then
                    netfilter-persistent save >/dev/null 2>&1 || true
                elif [ -d /etc/iptables ] && command -v ip6tables-save >/dev/null 2>&1; then
                    ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
                fi
            fi
        fi
        if command -v nft >/dev/null 2>&1; then
            local nft_rs nft_targets fam tbl chn handles h
            nft_rs=$(nft list ruleset 2>/dev/null || true)
            if [ -n "$nft_rs" ]; then
                nft_targets=$(printf '%s\n' "$nft_rs" | awk '
                    /^table[[:space:]]+/ { fam=$2; tbl=$3; gsub(/\{/,"",tbl); in_chn=0 }
                    /^[[:space:]]*chain[[:space:]]+/ { chn=$2; gsub(/\{/,"",chn); in_chn=1; is_in=0 }
                    in_chn && /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+input/ { is_in=1 }
                    in_chn && /^[[:space:]]*\}/ {
                        if (is_in && (fam == "inet" || fam == "ip" || fam == "ip6") && tbl != "" && tbl != "xray_hy2_hop" && tbl != "firewalld" && tbl !~ /^ufw/ && chn != "") {
                            print fam, tbl, chn
                        }
                        in_chn=0
                    }
                ')
                if [ -n "$nft_targets" ]; then
                    for seg in "${segs[@]}"; do
                        while read -r fam tbl chn; do
                            [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
                            handles=$(nft -a list chain "$fam" "$tbl" "$chn" 2>/dev/null | awk -v p="$proto" -v s="$seg" '
                                $0 ~ ("(^|[[:space:]])" p "[[:space:]]+dport[[:space:]]+" s "[[:space:]]+accept([[:space:];]|$)") {
                                    for (i = 1; i <= NF; i++) if ($i == "handle" && (i + 1) <= NF) print $(i + 1)
                                }
                            ' || true)
                            for h in $handles; do
                                nft delete rule "$fam" "$tbl" "$chn" handle "$h" >/dev/null 2>&1 || true
                            done
                        done <<< "$nft_targets"
                    done
                fi
            fi
            for seg in "${segs[@]}"; do
                _xm_fw_nft_conf_remove "$proto" "$seg"
            done
        fi
    fi
}

ssh_find_sshd_bin() {
    if [ -n "${XM_SSHD_BIN:-}" ] && [ -x "$XM_SSHD_BIN" ]; then
        echo "$XM_SSHD_BIN"
        return 0
    fi
    local found="" b
    found=$(command -v sshd 2>/dev/null || true)
    if [ -n "$found" ] && [ -x "$found" ]; then
        echo "$found"
        return 0
    fi
    for b in /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd; do
        if [ -x "$b" ]; then
            echo "$b"
            return 0
        fi
    done
    return 0
}

ssh_ensure_privsep_dir() {
    if [ ! -d /run/sshd ]; then
        mkdir -p /run/sshd 2>/dev/null && chmod 0755 /run/sshd 2>/dev/null || true
    fi
}

ssh_detect_service_name() {
    if is_systemd; then
        if systemctl cat ssh.service >/dev/null 2>&1; then
            echo "ssh"; return 0
        fi
        if systemctl cat sshd.service >/dev/null 2>&1; then
            echo "sshd"; return 0
        fi
    fi
    if [ -x /etc/init.d/ssh ]; then
        echo "ssh"
    elif [ -x /etc/init.d/sshd ]; then
        echo "sshd"
    else
        echo "ssh"
    fi
}

ssh_is_socket_activated() {
    is_systemd || return 1
    systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null
}

_ssh_enum_candidate_auth_files() {
    local root_home="${XM_SSH_ROOT_HOME:-/root}"
    local home_base="${XM_SSH_HOME_BASE:-/home}"
    local f sudo_home="" seen=" "
    if [ -f "${root_home}/.ssh/authorized_keys" ]; then
        printf '%s\n' "${root_home}/.ssh/authorized_keys"
        seen="${seen}${root_home}/.ssh/authorized_keys "
    fi
    for f in "${home_base}"/*/.ssh/authorized_keys; do
        if [ -f "$f" ]; then
            case "$seen" in *" ${f} "*) ;; *)
                printf '%s\n' "$f"
                seen="${seen}${f} "
                ;;
            esac
        fi
    done
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        sudo_home=$(_ssh_home_for_user "$SUDO_USER" 2>/dev/null || true)
        if [ -n "$sudo_home" ] && [ -f "${sudo_home}/.ssh/authorized_keys" ]; then
            f="${sudo_home}/.ssh/authorized_keys"
            case "$seen" in *" ${f} "*) ;; *) printf '%s\n' "$f" ;; esac
        fi
    fi
}

_ssh_user_for_home() {
    local home_dir="$1"
    local root_home="${XM_SSH_ROOT_HOME:-/root}"
    if [ "$home_dir" = "$root_home" ] || [ "$home_dir" = "/root" ]; then
        printf 'root'
    else
        basename "$home_dir"
    fi
}

_ssh_home_for_user() {
    local user="$1"
    local root_home="${XM_SSH_ROOT_HOME:-/root}"
    local home_base="${XM_SSH_HOME_BASE:-/home}"
    if [ "$user" = "root" ]; then
        printf '%s' "$root_home"
        return 0
    fi
    if [ -d "${home_base}/${user}" ]; then
        printf '%s/%s' "${home_base%/}" "$user"
        return 0
    fi
    local pw_home=""
    if command -v getent >/dev/null 2>&1; then
        pw_home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)
    elif [ -r /etc/passwd ]; then
        pw_home=$(awk -F: -v u="$user" '$1==u {print $6; exit}' /etc/passwd 2>/dev/null || true)
    fi
    if [ -n "$pw_home" ] && [ -d "$pw_home" ]; then
        printf '%s' "$pw_home"
        return 0
    fi
    return 1
}

# 解析 authorized_keys 行：输出 "USABLE|<type>|<blob>|<comment>" 或 "STUB|<reason>"（过滤云镜像 command=...Please login as / no-pty / restrict 等受限占位公钥）
_ssh_classify_authorized_keys_stream() {
    LC_ALL=C awk '
        /^[[:space:]]*(#|$)/ { next }
        {
            line = $0
            sub(/\r$/, "", line)
            if (!match(line, /(^|[[:space:]])(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+\/=]+/)) {
                next
            }
            pos = RSTART
            if (substr(line, pos, 1) ~ /[[:space:]]/) pos++
            opts = tolower(substr(line, 1, pos - 1))
            rest = substr(line, pos)

            if (opts ~ /command=.*please[[:space:]]+login[[:space:]]+as/) {
                print "STUB|cloud-init 禁用 root 登录占位公钥 (Please login as ...)"
                next
            }
            if (opts ~ /command=.*(\/false|nologin|exit[[:space:]]+[0-9]+)/) {
                print "STUB|强制退出/禁登命令公钥 (command=...)"
                next
            }
            if (opts ~ /(^|[[:space:],])(no-pty|restrict)([[:space:],=]|$)/) {
                print "STUB|禁止交互终端受限公钥 (no-pty/restrict)"
                next
            }

            n = split(rest, tok, /[[:space:]]+/)
            ktype = tok[1]
            kblob = tok[2]
            kcomment = ""
            for (i = 3; i <= n; i++) {
                kcomment = (kcomment == "" ? tok[i] : kcomment " " tok[i])
            }
            if (length(kblob) < 32) next
            print "USABLE|" ktype "|" kblob "|" kcomment
        }
    '
}

ssh_is_usable_pubkey_line() {
    local line="${1:-}" out=""
    out=$(printf '%s\n' "$line" | _ssh_classify_authorized_keys_stream | head -n1 || true)
    [[ "$out" == USABLE\|* ]]
}

ssh_collect_authorized_keys() {
    local auth_file home_dir user cnt
    while IFS= read -r auth_file; do
        [ -f "$auth_file" ] || continue
        home_dir=$(dirname "$(dirname "$auth_file")")
        user=$(_ssh_user_for_home "$home_dir")
        cnt=$(_ssh_classify_authorized_keys_stream < "$auth_file" 2>/dev/null | awk -F'|' '$1=="USABLE"{c++} END{print c+0}')
        if [ "${cnt:-0}" -gt 0 ]; then
            echo "${user}:${cnt}:${auth_file}"
        fi
    done < <(_ssh_enum_candidate_auth_files)
}

ssh_collect_stub_keys() {
    local auth_file home_dir user cnt
    while IFS= read -r auth_file; do
        [ -f "$auth_file" ] || continue
        home_dir=$(dirname "$(dirname "$auth_file")")
        user=$(_ssh_user_for_home "$home_dir")
        cnt=$(_ssh_classify_authorized_keys_stream < "$auth_file" 2>/dev/null | awk -F'|' '$1=="STUB"{c++} END{print c+0}')
        if [ "${cnt:-0}" -gt 0 ]; then
            echo "${user}:${cnt}:${auth_file}"
        fi
    done < <(_ssh_enum_candidate_auth_files)
}

_ssh_stat_mode() {
    local p="$1" m=""
    m=$(stat -c '%a' "$p" 2>/dev/null || stat -f '%Lp' "$p" 2>/dev/null || true)
    m=$(printf '%s' "$m" | tr -d ' \t\r\n')
    [[ "$m" =~ ^[0-7]{3,4}$ ]] && printf '%s' "$m" || printf ''
}

_ssh_stat_owner() {
    local p="$1" o=""
    o=$(stat -c '%U' "$p" 2>/dev/null || stat -f '%Su' "$p" 2>/dev/null || true)
    printf '%s' "$o" | tr -d ' \t\r\n'
}

# OpenSSH StrictModes (auth.c:auth_secure_path) 权限审计与自动加固:
#   - --check 模式: 严格对齐 OpenSSH auth_secure_path 真实判定逻辑，仅当存在 group/other 写权限 ((mode & 022) != 0)
#     或属主异常时判定为违规（兼容 Ubuntu/Debian/AWS/Oracle cloud-init 默认 0755 ~/.ssh 与 0644 authorized_keys，零误报）
#   - --fix 模式: 主目录剥离 go-w (0755/0700)，并将 ~/.ssh 收紧至 0700、~/.ssh/authorized_keys 收紧至 0600
# 用法: ssh_validate_or_fix_strict_modes [--check|--fix] [--quiet] [路径或用户名...]
ssh_validate_or_fix_strict_modes() {
    local do_fix=1 quiet=0 arg
    local -a targets=()
    [ "${XM_SSH_STRICT_CHECK_ONLY:-0}" = "1" ] && do_fix=0

    for arg in "$@"; do
        case "$arg" in
            help|-h|--help)  ssh_print_help; return 0 ;;
            --check|check|0) do_fix=0 ;;
            --fix|fix|1)     do_fix=1 ;;
            --quiet|-q)      quiet=1 ;;
            *)               [ -n "$arg" ] && targets+=("$arg") ;;
        esac
    done

    local -a homes=()
    local t auth_file h
    if [ "${#targets[@]}" -gt 0 ]; then
        for t in "${targets[@]}"; do
            if [ -f "$t" ]; then
                if [ "$(basename "$t")" = "authorized_keys" ]; then
                    homes+=("$(dirname "$(dirname "$t")")")
                else
                    homes+=("$(dirname "$t")")
                fi
            elif [ -d "$t" ]; then
                if [ "$(basename "$t")" = ".ssh" ]; then
                    homes+=("$(dirname "$t")")
                else
                    homes+=("$t")
                fi
            elif h=$(_ssh_home_for_user "$t"); then
                homes+=("$h")
            fi
        done
    else
        while IFS= read -r auth_file; do
            [ -f "$auth_file" ] || continue
            homes+=("$(dirname "$(dirname "$auth_file")")")
        done < <(_ssh_enum_candidate_auth_files)
    fi

    if [ "${#homes[@]}" -eq 0 ]; then
        [ "$quiet" -eq 0 ] && echo -e "${YELLOW}ℹ️ 未检测到任何已存在的 ~/.ssh/authorized_keys 文件。${PLAIN}"
        return 0
    fi

    local check_owner=0
    if [ "${XM_SSH_FORCE_OWNER_CHECK:-0}" = "1" ]; then
        check_owner=1
    elif [ "${EUID:-$(id -u 2>/dev/null || echo 1000)}" -eq 0 ]; then
        check_owner=1
    fi

    local seen=" " home_dir ssh_dir ak_file user grp mode owner issues=0 unfixed=0 fixed_cnt=0
    for home_dir in "${homes[@]}"; do
        [ -d "$home_dir" ] || continue
        case "$seen" in *" ${home_dir} "*) continue ;; esac
        seen="${seen}${home_dir} "

        ssh_dir="${home_dir}/.ssh"
        ak_file="${ssh_dir}/authorized_keys"
        user=$(_ssh_user_for_home "$home_dir")
        grp=$(id -gn "$user" 2>/dev/null || echo "$user")
        local user_exists=0
        id -u "$user" >/dev/null 2>&1 && user_exists=1
        [ "${XM_SSH_FORCE_OWNER_CHECK:-0}" = "1" ] && user_exists=1

        # 1. Home directory: go-w ((mode & 022) == 0) + owner user or root
        mode=$(_ssh_stat_mode "$home_dir")
        if [ -n "$mode" ] && [ $(( 8#${mode} & 8#022 )) -ne 0 ]; then
            issues=$((issues + 1))
            [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 主目录 ${home_dir} 权限过大 (${mode}，含组/其他用户写权限)！${PLAIN}"
            if [ "$do_fix" -eq 1 ]; then
                chmod go-w "$home_dir" 2>/dev/null || true
                mode=$(_ssh_stat_mode "$home_dir")
                if [ -n "$mode" ] && [ $(( 8#${mode} & 8#022 )) -eq 0 ]; then
                    fixed_cnt=$((fixed_cnt + 1))
                    [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ [StrictModes] 已修复主目录权限: ${home_dir} -> ${mode}${PLAIN}"
                else
                    unfixed=$((unfixed + 1))
                fi
            else
                unfixed=$((unfixed + 1))
            fi
        fi
        if [ "$check_owner" -eq 1 ] && [ "$user_exists" -eq 1 ]; then
            owner=$(_ssh_stat_owner "$home_dir")
            if [ -n "$owner" ] && [ "$owner" != "UNKNOWN" ] && [ "$owner" != "$user" ] && [ "$owner" != "root" ]; then
                issues=$((issues + 1))
                [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 主目录 ${home_dir} 属主异常 (${owner}，期望 ${user})！${PLAIN}"
                if [ "$do_fix" -eq 1 ]; then
                    chown "${user}:${grp}" "$home_dir" 2>/dev/null || true
                    owner=$(_ssh_stat_owner "$home_dir")
                    if [ "$owner" = "$user" ] || [ "$owner" = "root" ]; then
                        fixed_cnt=$((fixed_cnt + 1))
                    else
                        unfixed=$((unfixed + 1))
                    fi
                else
                    unfixed=$((unfixed + 1))
                fi
            fi
        fi

        # 2. ~/.ssh directory: OpenSSH StrictModes rejects (mode & 022) != 0; --fix tightens to 0700
        if [ -d "$ssh_dir" ]; then
            mode=$(_ssh_stat_mode "$ssh_dir")
            if [ -n "$mode" ]; then
                if [ $(( 8#${mode} & 8#022 )) -ne 0 ]; then
                    issues=$((issues + 1))
                    [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 目录 ${ssh_dir} 含组/其他用户写权限 (${mode}，OpenSSH 将拒绝公钥登录)！${PLAIN}"
                    if [ "$do_fix" -eq 1 ]; then
                        chmod 700 "$ssh_dir" 2>/dev/null || true
                        mode=$(_ssh_stat_mode "$ssh_dir")
                        if [ -n "$mode" ] && [ $(( 8#${mode} & 8#022 )) -eq 0 ]; then
                            fixed_cnt=$((fixed_cnt + 1))
                            [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ [StrictModes] 已修复目录权限: ${ssh_dir} -> ${mode}${PLAIN}"
                        else
                            unfixed=$((unfixed + 1))
                        fi
                    else
                        unfixed=$((unfixed + 1))
                    fi
                elif [ "$do_fix" -eq 1 ] && [ $(( 8#${mode} & 8#077 )) -ne 0 ]; then
                    issues=$((issues + 1))
                    chmod 700 "$ssh_dir" 2>/dev/null || true
                    mode=$(_ssh_stat_mode "$ssh_dir")
                    if [ -n "$mode" ] && [ $(( 8#${mode} & 8#077 )) -eq 0 ]; then
                        fixed_cnt=$((fixed_cnt + 1))
                        [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ [StrictModes] 已收紧目录权限: ${ssh_dir} -> ${mode}${PLAIN}"
                    fi
                fi
            fi
            if [ "$check_owner" -eq 1 ] && [ "$user_exists" -eq 1 ]; then
                owner=$(_ssh_stat_owner "$ssh_dir")
                if [ -n "$owner" ] && [ "$owner" != "UNKNOWN" ] && [ "$owner" != "$user" ] && [ "$owner" != "root" ]; then
                    issues=$((issues + 1))
                    [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 目录 ${ssh_dir} 属主异常 (${owner}，期望 ${user})！${PLAIN}"
                    if [ "$do_fix" -eq 1 ]; then
                        chown "${user}:${grp}" "$ssh_dir" 2>/dev/null || true
                        owner=$(_ssh_stat_owner "$ssh_dir")
                        if [ "$owner" = "$user" ] || [ "$owner" = "root" ]; then
                            fixed_cnt=$((fixed_cnt + 1))
                        else
                            unfixed=$((unfixed + 1))
                        fi
                    else
                        unfixed=$((unfixed + 1))
                    fi
                fi
            fi
        fi

        # 3. ~/.ssh/authorized_keys: OpenSSH StrictModes rejects (mode & 022) != 0; --fix tightens to 0600
        if [ -f "$ak_file" ]; then
            mode=$(_ssh_stat_mode "$ak_file")
            if [ -n "$mode" ]; then
                if [ $(( 8#${mode} & 8#022 )) -ne 0 ]; then
                    issues=$((issues + 1))
                    [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 公钥文件 ${ak_file} 含组/其他用户写权限 (${mode}，OpenSSH 将拒绝公钥登录)！${PLAIN}"
                    if [ "$do_fix" -eq 1 ]; then
                        chmod 600 "$ak_file" 2>/dev/null || true
                        mode=$(_ssh_stat_mode "$ak_file")
                        if [ -n "$mode" ] && [ $(( 8#${mode} & 8#022 )) -eq 0 ]; then
                            fixed_cnt=$((fixed_cnt + 1))
                            [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ [StrictModes] 已修复公钥文件权限: ${ak_file} -> ${mode}${PLAIN}"
                        else
                            unfixed=$((unfixed + 1))
                        fi
                    else
                        unfixed=$((unfixed + 1))
                    fi
                elif [ "$do_fix" -eq 1 ] && [ $(( 8#${mode} & 8#077 )) -ne 0 ]; then
                    issues=$((issues + 1))
                    chmod 600 "$ak_file" 2>/dev/null || true
                    mode=$(_ssh_stat_mode "$ak_file")
                    if [ -n "$mode" ] && [ $(( 8#${mode} & 8#077 )) -eq 0 ]; then
                        fixed_cnt=$((fixed_cnt + 1))
                        [ "$quiet" -eq 0 ] && echo -e "${GREEN}✅ [StrictModes] 已收紧公钥文件权限: ${ak_file} -> ${mode}${PLAIN}"
                    fi
                fi
            fi
            if [ "$check_owner" -eq 1 ] && [ "$user_exists" -eq 1 ]; then
                owner=$(_ssh_stat_owner "$ak_file")
                if [ -n "$owner" ] && [ "$owner" != "UNKNOWN" ] && [ "$owner" != "$user" ] && [ "$owner" != "root" ]; then
                    issues=$((issues + 1))
                    [ "$quiet" -eq 0 ] && echo -e "${YELLOW}⚠️ [StrictModes] 公钥文件 ${ak_file} 属主异常 (${owner}，期望 ${user})！${PLAIN}"
                    if [ "$do_fix" -eq 1 ]; then
                        chown "${user}:${grp}" "$ak_file" 2>/dev/null || true
                        owner=$(_ssh_stat_owner "$ak_file")
                        if [ "$owner" = "$user" ] || [ "$owner" = "root" ]; then
                            fixed_cnt=$((fixed_cnt + 1))
                        else
                            unfixed=$((unfixed + 1))
                        fi
                    else
                        unfixed=$((unfixed + 1))
                    fi
                fi
            fi
        fi
    done

    if [ "$unfixed" -gt 0 ]; then
        [ "$quiet" -eq 0 ] && [ "$do_fix" -eq 1 ] && echo -e "${RED}❌ [StrictModes] 仍有 ${unfixed} 项权限/属主隐患未能自动修复，OpenSSH 将拒绝公钥认证！${PLAIN}"
        return 1
    fi
    if [ "$issues" -eq 0 ] && [ "$quiet" -eq 0 ] && [ "$do_fix" -eq 1 ]; then
        echo -e "${GREEN}✅ [StrictModes] 所有账户主目录、~/.ssh (0700) 与 authorized_keys (0600) 权限校验通过！${PLAIN}"
    fi
    return 0
}

_ssh_proc_net_tcp_has_port() {
    local port="$1" hex_p
    [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ] || return 1
    hex_p=$(printf '%04X' "$port" 2>/dev/null || true)
    [ -n "$hex_p" ] || return 1
    LC_ALL=C awk -v hp="$hex_p" '
        FNR > 1 && toupper($4) == "0A" {
            n = split($2, a, ":")
            if (toupper(a[n]) == hp) { found = 1; exit 0 }
        }
        END { exit (found ? 0 : 1) }
    ' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

ssh_check_port_conflict() {
    local port="$1"
    local cfg_file="${CONFIG:-${XRAY_CONFIG:-/etc/xray/config.json}}"
    local tun_file="${TUNNEL_CONF:-/etc/xray/tunnel.conf}"

    # 1. 检查 Xray / Tunnel 配置文件中已分配的 TCP 端口（即使服务当前暂停也阻止冲突）
    if [ -f "$cfg_file" ]; then
        local cfg_hit=""
        if command -v jq >/dev/null 2>&1; then
            cfg_hit=$(jq -r --argjson p "$port" '
                [
                    ((.inbounds // [])[]
                        | select((.tag // "") != "hysteria2-in" and (.tag // "") != "xhttp-h3-in" and (.protocol // "") != "hysteria")
                        | select((.port // 0) == $p)
                        | "Xray 入站 " + (.tag // .protocol // "inbound") + " (TCP " + ($p|tostring) + ")"),
                    ((.outbounds // [])[]
                        | select((.tag // "") == "socks-warp")
                        | select((.settings.port // .settings.servers[0].port // 0) == $p)
                        | "WARP 本地 SOCKS5 代理 (127.0.0.1:" + ($p|tostring) + ")")
                ] | .[0] // empty
            ' "$cfg_file" 2>/dev/null | tr -d '\r\n' || true)
        else
            if grep -qE "\"port\"[[:space:]]*:[[:space:]]*${port}([^0-9]|$)" "$cfg_file" 2>/dev/null; then
                cfg_hit="Xray 配置端口 (${cfg_file}: ${port})"
            fi
        fi
        if [ -n "$cfg_hit" ]; then
            echo "与 ${cfg_hit} 配置冲突"
            return 0
        fi
    fi
    if [ -f "$tun_file" ]; then
        local cf_lp="" cf_mp=""
        cf_lp=$(grep -E '^CF_LOCAL_PORT=' "$tun_file" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        cf_mp=$(grep -E '^CF_METRICS_PORT=' "$tun_file" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        if [ "$port" = "$cf_lp" ]; then
            echo "与 Cloudflare Tunnel 本地回源端口 (127.0.0.1:${cf_lp}) 配置冲突"
            return 0
        fi
        if [ "$port" = "$cf_mp" ]; then
            echo "与 cloudflared 本地 Metrics 端口 (127.0.0.1:${cf_mp}) 配置冲突"
            return 0
        fi
    fi

    # 2. 检查实时内核 TCP 监听套接字 (ss -> netstat -> /proc/net/tcp* 十六进制兜底)
    local line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif _ssh_proc_net_tcp_has_port "$port"; then
        local cur_ssh_ports=""
        cur_ssh_ports=" $(ssh_configured_ports) "
        case "$cur_ssh_ports" in
            *" ${port} "*) return 1 ;;
        esac
        echo "/proc/net/tcp 检测到 TCP ${port} 处于 LISTEN 状态"
        return 0
    else
        return 1
    fi
    [ -z "$line" ] && return 1
    # 排除 sshd 进程及当前 ssh.socket 监听的端口
    if echo "$line" | grep -qE '"sshd"|"sshd-session"|[0-9]+/sshd'; then
        return 1
    fi
    if echo "$line" | grep -q '"systemd"' && ssh_is_socket_activated; then
        local sock_ports
        sock_ports=$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)
        if echo "$sock_ports" | grep -qE ":${port}([[:space:]]|$)" || [ "$port" = "22" ]; then
            return 1
        fi
    fi
    echo "$line"
    return 0
}

ssh_configured_ports() {
    local sshd_bin ports=""
    sshd_bin=$(ssh_find_sshd_bin)
    if [ -n "$sshd_bin" ]; then
        ssh_ensure_privsep_dir
        ports=$("$sshd_bin" -T 2>/dev/null | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//' || true)
    fi
    if [ -z "$ports" ] && [ -f "${XM_SSHD_CONFIG:-/etc/ssh/sshd_config}" ]; then
        ports=$(awk 'tolower($1)=="port" && $2 ~ /^[0-9]+$/ {print $2}' "${XM_SSHD_CONFIG:-/etc/ssh/sshd_config}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//' || true)
    fi
    [ -z "$ports" ] && ports="22"
    printf '%s' "$ports"
}

ssh_live_listen_ports() {
    local ports="" sock_ports="" all_listen="" p
    if command -v ss >/dev/null 2>&1; then
        all_listen=$(ss -tlnp 2>/dev/null || true)
        ports=$(printf '%s\n' "$all_listen" | awk '/"sshd"|"sshd-session"/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' || true)
    elif command -v netstat >/dev/null 2>&1; then
        all_listen=$(netstat -tlnp 2>/dev/null || true)
        ports=$(printf '%s\n' "$all_listen" | awk '/sshd/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' || true)
    fi
    if [ -n "$all_listen" ]; then
        if ssh_is_socket_activated; then
            sock_ports=$(systemctl show ssh.socket -p Listen --value 2>/dev/null | grep -oE ':[0-9]+' | tr -d ':' || true)
            for p in $sock_ports; do
                if printf '%s\n' "$all_listen" | grep -qE ":${p}[[:space:]]"; then
                    ports="${ports}"$'\n'"${p}"
                fi
            done
        fi
        ports=$(printf '%s\n' "$ports" | grep -E '^[0-9]+$' | sort -nu | tr '\n' ' ' | sed 's/ $//')
    else
        for p in $(ssh_configured_ports); do
            if _ssh_proc_net_tcp_has_port "$p"; then
                ports="${ports:+${ports} }${p}"
            fi
        done
    fi
    echo "$ports"
}

_ssh_warn_if_sudo_user_keyless() {
    local key_rows="${1:-}"
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        if ! printf '%s\n' "$key_rows" | grep -q "^${SUDO_USER}:"; then
            local holders
            holders=$(printf '%s\n' "$key_rows" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')
            echo -e "${YELLOW}⚠️ 防锁死警告: 当前 sudo 登录账户 '${SUDO_USER}' 尚未配置任何有效 SSH 公钥！${PLAIN}"
            [ -n "$holders" ] && echo -e "${YELLOW}   (当前仅在账户 [${holders}] 下检测到有效公钥；若关闭密码登录，请确保使用含对应私钥的账户登录或先执行 'xm ssh key add --user ${SUDO_USER}')${PLAIN}"
            return 1
        fi
    fi
    return 0
}

ssh_show_status() {
    local sshd_bin svc
    sshd_bin=$(ssh_find_sshd_bin)
    svc=$(ssh_detect_service_name)
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           SSH 端口、密钥与安全策略状态           ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -n "$sshd_bin" ]; then
        ssh_ensure_privsep_dir
        local eff ports pw kbd pub root_login auth_methods strict_m
        eff=$("$sshd_bin" -T 2>/dev/null || true)
        ports=$(printf '%s\n' "$eff" | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//')
        pw=$(printf '%s\n' "$eff" | awk '$1=="passwordauthentication"{print $2; exit}')
        kbd=$(printf '%s\n' "$eff" | awk '$1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication"{print $2; exit}')
        pub=$(printf '%s\n' "$eff" | awk '$1=="pubkeyauthentication"{print $2; exit}')
        root_login=$(printf '%s\n' "$eff" | awk '$1=="permitrootlogin"{print $2; exit}')
        auth_methods=$(printf '%s\n' "$eff" | awk '$1=="authenticationmethods"{print $2; exit}')
        strict_m=$(printf '%s\n' "$eff" | awk '$1=="strictmodes"{print $2; exit}')
        echo -e "  配置生效端口 : ${CYAN}${ports:-未知}${PLAIN}"
        echo -e "  实际监听端口 : ${CYAN}$(ssh_live_listen_ports | sed 's/^$/未知/')${PLAIN}"
        echo -e "  激活方式     : ${CYAN}$(ssh_is_socket_activated && echo "systemd socket (ssh.socket)" || echo "${svc} service")${PLAIN}"
        echo -e "  密码登录     : $([ "$pw" = "no" ] && echo "${GREEN}已关闭 (no)${PLAIN}" || echo "${RED}开启 (${pw:-yes})${PLAIN}")"
        echo -e "  交互认证     : $([ "$kbd" = "no" ] && echo "${GREEN}已关闭 (no)${PLAIN}" || echo "${YELLOW}${kbd:-未知}${PLAIN}")"
        echo -e "  密钥认证     : $([ "$pub" = "yes" ] && echo "${GREEN}已开启 (yes)${PLAIN}" || echo "${RED}${pub:-未知}${PLAIN}")"
        echo -e "  认证方法限制 : ${CYAN}${auth_methods:-any}${PLAIN}"
        echo -e "  Root 登录    : ${CYAN}${root_login:-未知}${PLAIN} | StrictModes: ${CYAN}${strict_m:-yes}${PLAIN}"
    else
        echo -e "  ${YELLOW}⚠️ 未检测到服务端 sshd 二进制文件 (${svc})。${PLAIN}"
    fi

    local key_rows stub_rows
    key_rows=$(ssh_collect_authorized_keys || true)
    stub_rows=$(ssh_collect_stub_keys || true)
    if [ -n "$key_rows" ]; then
        echo -e "  已配置公钥   :"
        while IFS=: read -r u cnt p; do
            [ -z "$u" ] && continue
            echo -e "    - ${GREEN}${u}${PLAIN} (${cnt} 把有效公钥: ${p})"
        done <<< "$key_rows"
        if ssh_validate_or_fix_strict_modes --check --quiet; then
            echo -e "  目录权限审计 : ${GREEN}StrictModes 合规 (无 group/other 写权限隐患)${PLAIN}"
        else
            echo -e "  目录权限审计 : ${RED}⚠️ 存在 StrictModes 写权限或属主隐患 (请运行 'xm ssh fix-perms' 自动修复)${PLAIN}"
        fi
        _ssh_warn_if_sudo_user_keyless "$key_rows" || true
    else
        echo -e "  已配置公钥   : ${RED}无有效登录公钥（请先添加公钥后再禁用密码登录！）${PLAIN}"
    fi
    if [ -n "$stub_rows" ]; then
        while IFS=: read -r su scnt sp; do
            [ -z "$su" ] && continue
            echo -e "  占位公钥过滤 : ${YELLOW}已自动忽略 ${su} 的 ${scnt} 条云镜像受限占位公钥 (${sp})${PLAIN}"
        done <<< "$stub_rows"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

ssh_write_authorized_key() {
    local target_user="$1" target_home="$2" pubkey="$3"
    local target_group
    target_group=$(id -gn "$target_user" 2>/dev/null || echo "$target_user")
    mkdir -p "${target_home}/.ssh"
    chmod go-w "$target_home" 2>/dev/null || true
    chmod 700 "${target_home}/.ssh"
    touch "${target_home}/.ssh/authorized_keys"
    if ! grep -qxF "$pubkey" "${target_home}/.ssh/authorized_keys" 2>/dev/null; then
        printf '%s\n' "$pubkey" >> "${target_home}/.ssh/authorized_keys"
    fi
    chmod 600 "${target_home}/.ssh/authorized_keys"
    if [ "${EUID:-$(id -u 2>/dev/null || echo 1000)}" -eq 0 ] && id -u "$target_user" >/dev/null 2>&1; then
        chown -R "${target_user}:${target_group}" "${target_home}/.ssh" 2>/dev/null || true
    fi
}

_ssh_resolve_default_target_user() {
    local req_user="${1:-}"
    local root_home="${XM_SSH_ROOT_HOME:-/root}"
    local home_base="${XM_SSH_HOME_BASE:-/home}"
    _SSH_TARGET_USER="root"
    _SSH_TARGET_HOME="$root_home"

    if [ -n "$req_user" ]; then
        if [ "$req_user" = "root" ]; then
            _SSH_TARGET_USER="root"
            _SSH_TARGET_HOME="$root_home"
            mkdir -p "$_SSH_TARGET_HOME" 2>/dev/null || true
            return 0
        fi
        local h=""
        if h=$(_ssh_home_for_user "$req_user"); then
            _SSH_TARGET_USER="$req_user"
            _SSH_TARGET_HOME="$h"
            return 0
        fi
        echo -e "${RED}❌ 用户 '${req_user}' 不存在或缺少主目录！${PLAIN}"
        return 1
    fi

    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] && [ -d "${home_base}/${SUDO_USER}" ]; then
        _SSH_TARGET_USER="$SUDO_USER"
        _SSH_TARGET_HOME="${home_base}/${SUDO_USER}"
    fi
    return 0
}

ssh_key_list() {
    local _a
    for _a in "$@"; do
        case "$_a" in
            help|-h|--help) ssh_print_help; return 0 ;;
        esac
    done
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}           SSH 已配置公钥明细列表                 ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    local auth_file home_dir user any_found=0 idx kind f2 f3 f4 short_b
    while IFS= read -r auth_file; do
        [ -f "$auth_file" ] || continue
        home_dir=$(dirname "$(dirname "$auth_file")")
        user=$(_ssh_user_for_home "$home_dir")
        idx=0
        while IFS='|' read -r kind f2 f3 f4; do
            if [ "$kind" = "USABLE" ]; then
                any_found=1
                idx=$((idx + 1))
                short_b="${f3:0:16}...${f3: -10}"
                echo -e "  [${GREEN}${user} #${idx}${PLAIN}] ${CYAN}${f2}${PLAIN} ${short_b}${f4:+ (${YELLOW}${f4}${PLAIN})}"
                echo -e "      路径: ${auth_file}"
            elif [ "$kind" = "STUB" ]; then
                any_found=1
                echo -e "  [${YELLOW}${user} 忽略${PLAIN}] ${YELLOW}${f2}${PLAIN} (${auth_file})"
            fi
        done < <(_ssh_classify_authorized_keys_stream < "$auth_file" 2>/dev/null)
    done < <(_ssh_enum_candidate_auth_files)

    if [ "$any_found" -eq 0 ]; then
        echo -e "  ${YELLOW}当前未在任何账户下检测到 SSH 公钥（可执行 'xm ssh key add' 或 'xm ssh key gen' 添加）。${PLAIN}"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

ssh_key_add() {
    local req_user="" pubkey=""
    local -a key_parts=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                ssh_print_help
                return 0
                ;;
            --user|-u)
                if [ "$#" -lt 2 ]; then
                    echo -e "${RED}❌ --user 参数缺少用户名！${PLAIN}"
                    return 1
                fi
                req_user="$2"
                shift 2
                ;;
            --user=*)
                req_user="${1#*=}"
                shift
                ;;
            *)
                key_parts+=("$1")
                shift
                ;;
        esac
    done

    _ssh_resolve_default_target_user "$req_user" || return 1
    if [ "${#key_parts[@]}" -gt 0 ]; then
        pubkey="${key_parts[*]}"
    else
        read_tty -r -p "请粘贴要写入账户 '${_SSH_TARGET_USER}' 的 SSH 公钥整行内容 (如 ssh-ed25519 AAAA...): " pubkey || return 1
    fi

    pubkey=$(printf '%s' "$pubkey" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
    if [ -z "$pubkey" ]; then
        echo -e "${RED}❌ 公钥内容不能为空！${PLAIN}"
        return 1
    fi
    if ! ssh_is_usable_pubkey_line "$pubkey"; then
        echo -e "${RED}❌ 公钥格式无效，或包含受限禁登选项 (command=/no-pty/restrict) 与已淘汰算法！${PLAIN}"
        return 1
    fi
    if command -v ssh-keygen >/dev/null 2>&1; then
        if ! printf '%s\n' "$pubkey" | ssh-keygen -l -f - >/dev/null 2>&1; then
            echo -e "${RED}❌ ssh-keygen 校验公钥结构失败，请检查粘贴是否完整！${PLAIN}"
            return 1
        fi
    fi

    ssh_write_authorized_key "$_SSH_TARGET_USER" "$_SSH_TARGET_HOME" "$pubkey"
    ssh_validate_or_fix_strict_modes --fix --quiet "$_SSH_TARGET_HOME" || true
    echo -e "${GREEN}✅ 已将 SSH 公钥写入 ${_SSH_TARGET_HOME}/.ssh/authorized_keys (账户: ${_SSH_TARGET_USER}，权限 0700/0600 已校准)！${PLAIN}"
    return 0
}

ssh_key_gen() {
    local req_user=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                ssh_print_help
                return 0
                ;;
            --user|-u)
                [ "$#" -lt 2 ] && { echo -e "${RED}❌ --user 参数缺少用户名！${PLAIN}"; return 1; }
                req_user="$2"; shift 2 ;;
            --user=*)
                req_user="${1#*=}"; shift ;;
            *)
                echo -e "${RED}❌ 未知参数: $1${PLAIN}"; return 1 ;;
        esac
    done

    _ssh_resolve_default_target_user "$req_user" || return 1
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统未检测到 ssh-keygen 命令，请使用 'xm ssh key add' 粘贴已有公钥！${PLAIN}"
        return 1
    fi

    local tmp_keydir tmp_key key_comment pubkey priv_pem
    tmp_keydir=$(mktemp -d /tmp/xm-keygen.XXXXXX)
    chmod 700 "$tmp_keydir"
    tmp_key="${tmp_keydir}/id_ed25519"
    key_comment="xm-${_SSH_TARGET_USER}@$(hostname -s 2>/dev/null || echo vps)-$(date +%Y%m%d)"
    if ! ssh-keygen -q -t ed25519 -N "" -C "$key_comment" -f "$tmp_key"; then
        rm -rf "$tmp_keydir"
        echo -e "${RED}❌ 生成 Ed25519 密钥对失败！${PLAIN}"
        return 1
    fi
    pubkey=$(tr -d '\r\n' < "${tmp_key}.pub")
    priv_pem=$(cat "$tmp_key")
    rm -rf "$tmp_keydir"

    ssh_write_authorized_key "$_SSH_TARGET_USER" "$_SSH_TARGET_HOME" "$pubkey"
    ssh_validate_or_fix_strict_modes --fix --quiet "$_SSH_TARGET_HOME" || true
    echo -e "${GREEN}✅ 已为 '${_SSH_TARGET_USER}' 生成新 Ed25519 密钥对并写入公钥到 ${_SSH_TARGET_HOME}/.ssh/authorized_keys！${PLAIN}"
    echo -e "${YELLOW}====================================================================${PLAIN}"
    echo -e "${RED}⚠️ 请立即完整复制下面私钥并保存到 Termius / SSH 客户端（不会再次显示）：${PLAIN}"
    echo -e "${CYAN}${priv_pem}${PLAIN}"
    priv_pem=""
    echo -e "${YELLOW}--------------------------------------------------------------------${PLAIN}"
    echo -e "  对应公钥 (已写入服务器): ${GREEN}${pubkey}${PLAIN}"
    echo -e "  Termius 导入方式: Keychain -> Add -> Key -> Paste Private Key (粘入上面完整私钥)"
    echo -e "${YELLOW}====================================================================${PLAIN}"
    return 0
}

ssh_prompt_install_pubkey() {
    SSH_KEYGEN_CONFIRMED=0
    _ssh_resolve_default_target_user "" || return 1
    local target_user="$_SSH_TARGET_USER" target_home="$_SSH_TARGET_HOME"
    local home_base="${XM_SSH_HOME_BASE:-/home}"

    echo -e "${YELLOW}⚠️ 未在 /root/.ssh/authorized_keys 或 /home/*/.ssh/authorized_keys 检测到任何有效 SSH 登录公钥！${PLAIN}"
    echo -e "${RED}若此时直接关闭密码登录，你将彻底无法登录服务器！${PLAIN}"
    local alt_users=() cand
    for cand in ubuntu debian admin opc centos rocky almalinux alpine; do
        if [ "$cand" != "$target_user" ] && id "$cand" >/dev/null 2>&1 && [ -d "${home_base}/${cand}" ]; then
            alt_users+=("$cand")
        fi
    done
    if [ "${#alt_users[@]}" -gt 0 ]; then
        local pick_user=""
        read_tty -r -p "检测到系统同时存在普通账户 (${alt_users[*]})，请输入要写入公钥的登录用户名 [直接回车默认 ${target_user}]: " pick_user || return 1
        pick_user=$(printf '%s' "$pick_user" | tr -d ' \t\r\n')
        if [ -n "$pick_user" ]; then
            _ssh_resolve_default_target_user "$pick_user" || return 1
            target_user="$_SSH_TARGET_USER"
            target_home="$_SSH_TARGET_HOME"
        fi
    fi
    echo ""
    echo -e "${CYAN}请为账户 '${target_user}' 选择公钥配置方式:${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 自动生成一对新 Ed25519 密钥（推荐新 VPS：自动写入公钥，并显示私钥供复制到 Termius）"
    echo -e "  ${GREEN}2.${PLAIN} 手动粘贴一把已有 SSH 公钥（例如从 Termius Keychain 复制）"
    echo -e "  ${GREEN}0.${PLAIN} 取消修改"
    local mode_choice="" saved_ans=""
    read_tty -r -p "请选择 [0-2，默认 1]: " mode_choice || return 1
    mode_choice=$(printf '%s' "$mode_choice" | tr -d ' \t\r\n')
    [ -z "$mode_choice" ] && mode_choice="1"

    case "$mode_choice" in
        1)
            ssh_key_gen --user "$target_user" || return 1
            read_tty -r -p "请先确认已完整保存上方私钥！输入 y 继续应用 SSH 安全修改（其他键暂保留原设置并退出）[y/N]: " saved_ans || saved_ans="n"
            if [[ "$saved_ans" != "y" && "$saved_ans" != "Y" ]]; then
                echo -e "${YELLOW}已保留当前 SSH 端口与密码登录，刚才生成的公钥已保留在 ${target_home}/.ssh/authorized_keys；保存好私钥后再运行 xm ssh 即可。${PLAIN}"
                return 1
            fi
            SSH_KEYGEN_CONFIRMED=1
            return 0
            ;;
        2)
            ssh_key_add --user "$target_user" || return 1
            return 0
            ;;
        0)
            echo -e "${YELLOW}已取消修改，未做任何更改。${PLAIN}"
            return 1
            ;;
        *)
            echo -e "${RED}❌ 无效选项，已取消修改！${PLAIN}"
            return 1
            ;;
    esac
}

ssh_print_help() {
    cat << 'EOF'
用法: xm ssh [子命令|端口号] [选项]
  xm ssh                           打开交互式 SSH 端口、密钥与防锁死安全中心菜单
  xm ssh status                    查看当前 SSH 端口、认证策略、公钥列表与 StrictModes 权限状态
  xm ssh <1-65535> [--yes]         一键修改 SSH 端口、放行持久化防火墙并关闭密码仅允许密钥登录
  xm ssh port [1-65535] [--yes]    仅修改 SSH 监听端口并同步防火墙/SELinux（保留当前密码/密钥认证开关）
  xm ssh key list                  列出本机所有账户的有效 SSH 公钥与已过滤的云镜像受限占位公钥
  xm ssh key add [PUBKEY] [--user <USER>]  为指定账户添加 SSH 公钥并自动校准 StrictModes 权限
  xm ssh key gen [--user <USER>]   生成新 Ed25519 密钥对、写入公钥并一次性输出私钥
  xm ssh password <on|off> [--yes] 开启或关闭 SSH 密码登录（off 强制校验有效公钥与 StrictModes 权限）
  xm ssh fix-perms [--check]       检查并自动修复主目录(go-w)、~/.ssh(0700) 与 authorized_keys(0600) 权限
  xm ssh --help                    显示此帮助说明
EOF
}

# 统一事务化 SSH 配置写入引擎:
#   $1 = target_port ("keep" 或 1-65535)
#   $2 = pw_mode ("off" = 仅密钥加固 | "on" = 开启密码登录 | "keep" = 保持现有密码认证策略)
_ssh_apply_config_transaction() {
    local req_port="${1:-keep}"
    local pw_mode="${2:-off}"
    local sshd_bin svc sshd_cfg="${XM_SSHD_CONFIG:-/etc/ssh/sshd_config}" sshd_dir="${XM_SSHD_CONFIG_DIR:-/etc/ssh/sshd_config.d}"
    sshd_bin=$(ssh_find_sshd_bin)
    svc=$(ssh_detect_service_name)

    if [ -z "$sshd_bin" ] || [ ! -f "$sshd_cfg" ]; then
        echo -e "${RED}❌ 未检测到 OpenSSH 服务端 (${sshd_bin:-sshd}) 或 ${sshd_cfg}，无法配置！${PLAIN}"
        return 1
    fi

    ssh_ensure_privsep_dir
    local cur_eff cur_ports_raw cur_first_port cur_pw supports_kbd=0 cur_root_login=""
    cur_eff=$("$sshd_bin" -T 2>/dev/null || true)
    cur_ports_raw=$(printf '%s\n' "$cur_eff" | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//')
    cur_first_port=$(printf '%s' "$cur_ports_raw" | awk '{print $1}')
    [ -z "$cur_first_port" ] && cur_first_port="22"
    cur_pw=$(printf '%s\n' "$cur_eff" | awk '$1=="passwordauthentication"{print $2; exit}')
    [ -z "$cur_pw" ] && cur_pw="yes"
    printf '%s\n' "$cur_eff" | grep -qi '^kbdinteractiveauthentication ' && supports_kbd=1
    cur_root_login=$(printf '%s\n' "$cur_eff" | awk '$1=="permitrootlogin"{print $2; exit}')

    local new_port="$req_port"
    [ "$new_port" = "keep" ] && new_port="$cur_first_port"

    local target_pw="$pw_mode"
    if [ "$target_pw" = "keep" ]; then
        [ "$cur_pw" = "no" ] && target_pw="off" || target_pw="on"
    fi

    local key_rows="" has_nonroot_key=0 target_root_login="${cur_root_login:-prohibit-password}"
    key_rows=$(ssh_collect_authorized_keys || true)
    while IFS=: read -r u _ _; do
        [ -n "$u" ] && [ "$u" != "root" ] && has_nonroot_key=1
    done <<< "$key_rows"

    if [ "$target_pw" = "off" ]; then
        if [ -z "$key_rows" ]; then
            echo -e "${RED}❌ 未检测到任何账户的有效 authorized_keys 登录公钥（云镜像受限占位公钥不计入），已拒绝关闭密码登录！${PLAIN}"
            return 1
        fi
        if ! ssh_validate_or_fix_strict_modes --fix; then
            echo -e "${RED}❌ OpenSSH StrictModes 权限校验未通过，为防止公钥被 sshd 拒绝导致锁死，已中止关闭密码登录！${PLAIN}"
            return 1
        fi
        target_root_login="prohibit-password"
        if [ "$cur_root_login" = "no" ] && [ "$has_nonroot_key" -eq 1 ]; then
            target_root_login="no"
        fi
    else
        [ -z "$target_root_login" ] && target_root_login="yes"
    fi

    if [ "$req_port" != "keep" ] && [ "$new_port" != "$cur_first_port" ]; then
        local conflict=""
        if conflict=$(ssh_check_port_conflict "$new_port"); then
            echo -e "${RED}❌ 端口 ${new_port}/tcp 已被占用或存在配置冲突: ${conflict}${PLAIN}"
            return 1
        fi
    fi

    # 1. 在重启 SSH 前先开放持久化防火墙与 SELinux 端口
    open_firewall_port_xm tcp "$new_port"
    if [ "${_LAST_NFT_BLOCKED:-0}" -eq 1 ]; then
        echo -e "${RED}❌ 为防止 SSH 端口 (${new_port}/tcp) 被本机 nftables 拦截导致失联，已中止修改！请先在 nftables 手动放行 ${new_port}/tcp 后重试。${PLAIN}"
        return 1
    fi
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ] && command -v semanage >/dev/null 2>&1; then
        semanage port -a -t ssh_port_t -p tcp "$new_port" >/dev/null 2>&1 || semanage port -m -t ssh_port_t -p tcp "$new_port" >/dev/null 2>&1 || true
    fi

    # 2. 完整备份现有 SSH 与 ssh.socket 配置以便异常时自动回滚
    local backup_dir had_socket_dir=0 was_socket_active=0
    backup_dir=$(mktemp -d /tmp/xm-ssh-bak.XXXXXX)
    cp -a "$sshd_cfg" "${backup_dir}/sshd_config"
    if [ -d "$sshd_dir" ]; then
        mkdir -p "${backup_dir}/sshd_config.d"
        cp -a "${sshd_dir}/." "${backup_dir}/sshd_config.d/" 2>/dev/null || true
    fi
    if [ -d /etc/systemd/system/ssh.socket.d ]; then
        had_socket_dir=1
        mkdir -p "${backup_dir}/ssh.socket.d"
        cp -a /etc/systemd/system/ssh.socket.d/. "${backup_dir}/ssh.socket.d/" 2>/dev/null || true
    fi
    ssh_is_socket_activated && was_socket_active=1

    ssh_rollback() {
        cp -af "${backup_dir}/sshd_config" "$sshd_cfg"
        rm -f "${sshd_dir}/00-xm-ssh.conf"
        if [ -d "${backup_dir}/sshd_config.d" ]; then
            rm -rf "$sshd_dir"
            mkdir -p "$sshd_dir"
            cp -a "${backup_dir}/sshd_config.d/." "$sshd_dir/" 2>/dev/null || true
        fi
        rm -f /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
        if [ "$had_socket_dir" -eq 1 ]; then
            rm -rf /etc/systemd/system/ssh.socket.d
            mkdir -p /etc/systemd/system/ssh.socket.d
            cp -a "${backup_dir}/ssh.socket.d/." /etc/systemd/system/ssh.socket.d/ 2>/dev/null || true
        else
            rmdir /etc/systemd/system/ssh.socket.d 2>/dev/null || true
        fi
        if is_systemd; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            if [ "$was_socket_active" -eq 1 ]; then
                systemctl stop "${svc}.service" >/dev/null 2>&1 || true
                systemctl restart ssh.socket >/dev/null 2>&1 || true
                systemctl start "${svc}.service" >/dev/null 2>&1 || true
            else
                systemctl restart "${svc}.service" >/dev/null 2>&1 || true
            fi
        fi
        rm -rf "$backup_dir"
    }

    # 3. 构建规则块并清理旧冲突指令
    local rule_block tmp_file f kbd_key="ChallengeResponseAuthentication"
    [ "$supports_kbd" -eq 1 ] && kbd_key="KbdInteractiveAuthentication"
    if [ "$target_pw" = "off" ]; then
        rule_block=$(cat << EOF
# BEGIN [xm-ssh] Managed by xm ssh
Port ${new_port}
PubkeyAuthentication yes
PasswordAuthentication no
${kbd_key} no
AuthenticationMethods publickey
PermitRootLogin ${target_root_login}
# END [xm-ssh]
EOF
)
    else
        rule_block=$(cat << EOF
# BEGIN [xm-ssh] Managed by xm ssh
Port ${new_port}
PubkeyAuthentication yes
PasswordAuthentication yes
# END [xm-ssh]
EOF
)
    fi

    for f in "$sshd_cfg" "${sshd_dir}"/*.conf; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" = "00-xm-ssh.conf" ] && continue
        tmp_file=$(mktemp)
        awk -v pw_mode="$target_pw" '
            /# BEGIN \[xm-ssh\]/ { in_blk=1; next }
            /# END \[xm-ssh\]/ { in_blk=0; next }
            in_blk { next }
            /^[[:space:]]*#/{ print; next }
            {
                kw = tolower($1)
                sub(/=.*/, "", kw)
            }
            kw == "match" { in_match=1; print; next }
            in_match {
                if (kw ~ /^(passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods)$/) {
                    print "# [xm-ssh replaced in Match] " $0
                    next
                }
                print
                next
            }
            pw_mode == "off" && kw ~ /^(port|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods|permitrootlogin)$/ {
                print "# [xm-ssh replaced] " $0
                next
            }
            pw_mode != "off" && kw ~ /^(port|pubkeyauthentication|passwordauthentication|authenticationmethods)$/ {
                print "# [xm-ssh replaced] " $0
                next
            }
            { print }
        ' "$f" > "$tmp_file"
        chmod --reference="$f" "$tmp_file" 2>/dev/null || chmod 644 "$tmp_file"
        mv -f "$tmp_file" "$f"
    done

    local can_use_dropin=0
    if awk -v dir="${sshd_dir%/}" '
        /^[[:space:]]*#/ { next }
        {
            kw = tolower($1); sub(/=.*/, "", kw)
            val = $2; gsub(/^["'\'']|["'\'']$/, "", val)
        }
        kw == "match" { exit 1 }
        kw == "include" && (val == dir "/*.conf" || val == dir "/*") { found=1; exit 0 }
        END { exit (found ? 0 : 1) }
    ' "$sshd_cfg" 2>/dev/null; then
        can_use_dropin=1
    fi

    if [ "$can_use_dropin" -eq 1 ]; then
        mkdir -p "$sshd_dir"
        printf '%s\n' "$rule_block" > "${sshd_dir}/00-xm-ssh.conf"
        chmod 644 "${sshd_dir}/00-xm-ssh.conf"
    else
        rm -f "${sshd_dir}/00-xm-ssh.conf" 2>/dev/null || true
        tmp_file=$(mktemp)
        {
            printf '%s\n\n' "$rule_block"
            cat "$sshd_cfg"
        } > "$tmp_file"
        chmod 644 "$tmp_file"
        mv -f "$tmp_file" "$sshd_cfg"
    fi

    # 4. 语法与生效参数校验
    local test_args=()
    [ "$sshd_cfg" != "/etc/ssh/sshd_config" ] && test_args=(-f "$sshd_cfg")
    if ! "$sshd_bin" -t "${test_args[@]}" 2>&1; then
        echo -e "${RED}❌ sshd_config 语法校验失败，已自动回滚全部配置！${PLAIN}"
        ssh_rollback
        unset -f ssh_rollback 2>/dev/null || true
        return 1
    fi

    local new_eff eff_ports eff_pw eff_pub eff_kbd eff_auth
    new_eff=$("$sshd_bin" -T "${test_args[@]}" 2>/dev/null || true)
    eff_ports=$(printf '%s\n' "$new_eff" | awk '$1=="port"{print $2}' | tr '\n' ' ' | sed 's/ $//')
    eff_pw=$(printf '%s\n' "$new_eff" | awk '$1=="passwordauthentication"{print $2; exit}')
    eff_pub=$(printf '%s\n' "$new_eff" | awk '$1=="pubkeyauthentication"{print $2; exit}')
    eff_kbd=$(printf '%s\n' "$new_eff" | awk '$1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication"{print $2; exit}')
    eff_auth=$(printf '%s\n' "$new_eff" | awk '$1=="authenticationmethods"{print $2; exit}')

    if [ "$target_pw" = "off" ]; then
        if [ "$eff_ports" != "$new_port" ] || [ "$eff_pw" != "no" ] || [ "$eff_pub" != "yes" ] || [ "${eff_kbd:-no}" != "no" ] || [ "$eff_auth" != "publickey" ]; then
            echo -e "${RED}❌ 生效 SSH 配置校验未达预期 (ports='${eff_ports}', pw='${eff_pw}', kbd='${eff_kbd}', pub='${eff_pub}', auth='${eff_auth}')，已自动回滚！${PLAIN}"
            ssh_rollback
            unset -f ssh_rollback 2>/dev/null || true
            return 1
        fi
    else
        if [ "$eff_ports" != "$new_port" ] || [ "$eff_pw" != "yes" ] || [ "$eff_pub" != "yes" ]; then
            echo -e "${RED}❌ 生效 SSH 配置校验未达预期 (ports='${eff_ports}', pw='${eff_pw}', pub='${eff_pub}')，已自动回滚！${PLAIN}"
            ssh_rollback
            unset -f ssh_rollback 2>/dev/null || true
            return 1
        fi
    fi

    # 5. 应用到 systemd (兼容 Ubuntu 24/26 ssh.socket 激活与传统 ssh/sshd 服务) 或 init
    if is_systemd; then
        if [ "$was_socket_active" -eq 1 ]; then
            mkdir -p /etc/systemd/system/ssh.socket.d
            {
                echo "[Socket]"
                echo "ListenStream="
                echo "ListenStream=0.0.0.0:${new_port}"
                if declare -F xm_has_kernel_ipv6 >/dev/null 2>&1 && xm_has_kernel_ipv6; then
                    echo "BindIPv6Only=ipv6-only"
                    echo "ListenStream=[::]:${new_port}"
                elif [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]; then
                    echo "BindIPv6Only=ipv6-only"
                    echo "ListenStream=[::]:${new_port}"
                fi
            } > /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
            chmod 644 /etc/systemd/system/ssh.socket.d/zz-xm-ssh.conf
            systemctl daemon-reload
            systemctl stop "${svc}.service" 2>/dev/null || true
            if ! systemctl restart ssh.socket; then
                echo -e "${RED}❌ 重启 ssh.socket 失败，正在自动回滚！${PLAIN}"
                ssh_rollback
                unset -f ssh_rollback 2>/dev/null || true
                return 1
            fi
            systemctl start "${svc}.service" 2>/dev/null || true
        else
            systemctl daemon-reload 2>/dev/null || true
            if ! systemctl restart "${svc}.service"; then
                echo -e "${RED}❌ 重启 ${svc}.service 失败，正在自动回滚！${PLAIN}"
                ssh_rollback
                unset -f ssh_rollback 2>/dev/null || true
                return 1
            fi
        fi

        # 6. 校验新端口已真实处于 LISTEN 状态，否则立即回滚
        local port_ready=0 _i
        for _i in 1 2 3 4 5; do
            if { command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${new_port}[[:space:]]"; } || \
               { command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${new_port}[[:space:]]"; } || \
               _ssh_proc_net_tcp_has_port "$new_port"; then
                port_ready=1
                break
            fi
            sleep 1
        done
        if [ "$port_ready" -ne 1 ]; then
            echo -e "${RED}❌ 重启后未检测到新端口 ${new_port} 正在监听，已自动回滚以免失联！${PLAIN}"
            ssh_rollback
            unset -f ssh_rollback 2>/dev/null || true
            return 1
        fi
    else
        if command -v service >/dev/null 2>&1; then
            service "$svc" restart 2>/dev/null || true
        elif [ -x "/etc/init.d/${svc}" ]; then
            "/etc/init.d/${svc}" restart 2>/dev/null || true
        elif command -v pidof >/dev/null 2>&1 && pidof sshd >/dev/null 2>&1; then
            kill -HUP "$(pidof sshd | awk '{print $1}')" 2>/dev/null || true
        elif [ -x /sbin/pidof ] && /sbin/pidof sshd >/dev/null 2>&1; then
            kill -HUP "$(/sbin/pidof sshd | awk '{print $1}')" 2>/dev/null || true
        else
            echo -e "${YELLOW}⚠️ 非 Systemd/受限容器环境，已更新 SSH 配置，请确认容器管理面板的 SSH 守护方式。${PLAIN}"
        fi
    fi

    rm -rf "$backup_dir"
    unset -f ssh_rollback 2>/dev/null || true

    # 若旧非 22 自定义 SSH 端口无活跃会话连接，同步从防火墙持久化规则回收
    local old_p has_estab=0
    for old_p in $cur_ports_raw; do
        [ "$old_p" = "$new_port" ] || [ "$old_p" = "22" ] && continue
        has_estab=0
        if command -v ss >/dev/null 2>&1 && ss -tn state established 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${old_p}$"; then
            has_estab=1
        fi
        if [ "$has_estab" -eq 0 ]; then
            close_firewall_port_xm "$old_p" tcp >/dev/null 2>&1 || true
        fi
    done

    local login_user="root"
    if [ -n "$key_rows" ]; then
        if [ -n "${SUDO_USER:-}" ] && printf '%s\n' "$key_rows" | grep -q "^${SUDO_USER}:"; then
            login_user="$SUDO_USER"
        else
            login_user=$(printf '%s\n' "$key_rows" | awk -F: '$1 != "root" {print $1; exit}')
            [ -z "$login_user" ] && login_user=$(printf '%s\n' "$key_rows" | head -n1 | cut -d: -f1)
        fi
    elif [ -n "${SUDO_USER:-}" ]; then
        login_user="$SUDO_USER"
    fi

    echo -e "${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 SSH 安全配置已成功更新并验证生效！${PLAIN}"
    echo -e "  - 当前 SSH 端口 : ${CYAN}${new_port}/tcp${PLAIN}"
    if [ "$target_pw" = "off" ]; then
        echo -e "  - 密码/交互登录 : ${GREEN}已全部关闭${PLAIN}"
        echo -e "  - 认证方式      : ${GREEN}仅允许 SSH 公钥登录 (AuthenticationMethods publickey)${PLAIN}"
        echo -e "  - Root 登录策略 : ${CYAN}${target_root_login}${PLAIN}"
        echo -e "  - 有效密钥用户  : ${CYAN}$(printf '%s\n' "$key_rows" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')${PLAIN}"
    else
        echo -e "  - 密码登录状态  : ${YELLOW}已开启 (PasswordAuthentication yes + 公钥同时可用)${PLAIN}"
    fi
    echo -e "${YELLOW}--------------------------------------------------${PLAIN}"
    echo -e "${YELLOW}⚠️ 重要提示（防失联必看）：${PLAIN}"
    echo -e "  1. 如使用 Oracle / 阿里云 / 腾讯云 / AWS，请先在**云控制台安全组**放行 TCP ${new_port}！"
    echo -e "  2. 请**不要关闭当前 SSH 窗口**，先新开终端测试以下命令确认能正常登录："
    echo -e "     ${CYAN}ssh -p ${new_port} ${login_user}@<服务器IP>${PLAIN}"
    echo -e "${GREEN}==================================================${PLAIN}"
    return 0
}

apply_ssh_hardening() {
    local new_port="$1"
    _ssh_apply_config_transaction "$new_port" "off"
}

_ssh_prompt_valid_port() {
    local def_port="${1:-38291}" input_port="" conflict=""
    _SSH_PICKED_PORT=""
    while true; do
        read_tty -r -p "请输入新的 SSH 端口 [1-65535，默认 ${def_port}，输入 0 取消]: " input_port || return 1
        input_port=$(printf '%s' "$input_port" | tr -d ' \t\r\n')
        [ "$input_port" = "0" ] && { echo -e "${YELLOW}已取消修改。${PLAIN}"; return 1; }
        [ -z "$input_port" ] && input_port="$def_port"
        if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
            echo -e "${RED}❌ 端口必须是 1-65535 之间的整数！${PLAIN}"
            continue
        fi
        if conflict=$(ssh_check_port_conflict "$input_port"); then
            echo -e "${RED}❌ 端口 ${input_port}/tcp 已被占用或冲突: ${conflict}${PLAIN}"
            continue
        fi
        _SSH_PICKED_PORT="$input_port"
        return 0
    done
}

ssh_run_hardening_flow() {
    local target_port="${1:-}" auto_yes="${2:-0}"
    if [ -z "$target_port" ]; then
        if [ "$auto_yes" -eq 1 ]; then
            target_port="38291"
        else
            _ssh_prompt_valid_port "38291" || return 0
            target_port="$_SSH_PICKED_PORT"
        fi
    fi

    local key_rows=""
    SSH_KEYGEN_CONFIRMED=0
    key_rows=$(ssh_collect_authorized_keys || true)
    if [ -z "$key_rows" ]; then
        if [ "$auto_yes" -eq 1 ]; then
            echo -e "${RED}❌ 未在任何账户检测到有效 SSH 公钥，禁止 --yes 盲目关闭密码登录！${PLAIN}"
            return 1
        fi
        ssh_prompt_install_pubkey || return 1
        key_rows=$(ssh_collect_authorized_keys || true)
    fi

    if ! _ssh_warn_if_sudo_user_keyless "$key_rows"; then
        if [ "$auto_yes" -eq 1 ]; then
            echo -e "${RED}❌ 当前 sudo 用户 '${SUDO_USER}' 无有效公钥，已拒绝在 --yes 非交互模式下自动禁密！${PLAIN}"
            return 1
        fi
        local sudo_ack=""
        read_tty -r -p "确认你持有其他已配置公钥账户的私钥并继续关闭密码登录？[y/N]: " sudo_ack || return 1
        [[ "$sudo_ack" == "y" || "$sudo_ack" == "Y" ]] || { echo -e "${YELLOW}已取消修改。${PLAIN}"; return 0; }
    fi

    if [ "$auto_yes" -ne 1 ] && [ "${SSH_KEYGEN_CONFIRMED:-0}" -ne 1 ]; then
        echo -e "\n${CYAN}即将执行以下 SSH 安全加固：${PLAIN}"
        echo -e "  - 更改 SSH 监听端口为 : ${GREEN}${target_port}/tcp${PLAIN} (自动放行并持久化本机防火墙)"
        echo -e "  - 关闭密码登录        : ${GREEN}是（校准 StrictModes 权限并仅允许公钥登录）${PLAIN}"
        echo -e "${YELLOW}  (若使用云服务器，请确认云面板安全组已放行 ${target_port}/tcp)${PLAIN}"
        local confirm=""
        read_tty -r -p "确认立即应用？[Y/n]: " confirm || return 1
        if [[ "$confirm" == "n" || "$confirm" == "N" ]]; then
            echo -e "${YELLOW}已取消修改。${PLAIN}"
            return 0
        fi
    fi

    apply_ssh_hardening "$target_port"
}

ssh_change_port_only() {
    local target_port="" auto_yes=0 _a
    for _a in "$@"; do
        case "$_a" in
            help|-h|--help) ssh_print_help; return 0 ;;
            --yes|-y) auto_yes=1 ;;
            *)
                if [[ "$_a" =~ ^[0-9]+$ ]] && [ "$_a" -ge 1 ] && [ "$_a" -le 65535 ]; then
                    target_port="$_a"
                elif [ -n "$_a" ]; then
                    echo -e "${RED}❌ 无效端口号或参数: ${_a}${PLAIN}"
                    return 1
                fi
                ;;
        esac
    done

    if [ -z "$target_port" ]; then
        if [ "$auto_yes" -eq 1 ]; then
            target_port="38291"
        else
            _ssh_prompt_valid_port "38291" || return 0
            target_port="$_SSH_PICKED_PORT"
        fi
    fi

    if [ "$auto_yes" -ne 1 ]; then
        local confirm=""
        read_tty -r -p "确认将 SSH 监听端口修改为 ${target_port}/tcp（保持当前认证开关不变）？[Y/n]: " confirm || return 1
        if [[ "$confirm" == "n" || "$confirm" == "N" ]]; then
            echo -e "${YELLOW}已取消修改。${PLAIN}"
            return 0
        fi
    fi

    _ssh_apply_config_transaction "$target_port" "keep"
}

ssh_set_password_auth() {
    local mode="" auto_yes=0 _a
    for _a in "$@"; do
        case "$(printf '%s' "$_a" | tr '[:upper:]' '[:lower:]')" in
            help|-h|--help)   ssh_print_help; return 0 ;;
            on|enable|yes|1)  mode="on" ;;
            off|disable|no|0) mode="off" ;;
            --yes|-y)         auto_yes=1 ;;
            "") ;;
            *)
                echo -e "${RED}❌ 用法: xm ssh password <on|off> [--yes]${PLAIN}"
                return 1
                ;;
        esac
    done

    if [ -z "$mode" ]; then
        echo -e "  ${GREEN}1.${PLAIN} 关闭密码登录 (off，仅允许 SSH 公钥认证，需通过防锁死校验)"
        echo -e "  ${GREEN}2.${PLAIN} 开启密码登录 (on，恢复密码 + 公钥双认证)"
        echo -e "  ${YELLOW}0.${PLAIN} 取消"
        local c=""
        read_tty -r -p "请选择 [0-2]: " c || return 0
        case "$c" in
            1) mode="off" ;;
            2) mode="on" ;;
            *) return 0 ;;
        esac
    fi

    if [ "$mode" = "off" ]; then
        local key_rows=""
        key_rows=$(ssh_collect_authorized_keys || true)
        if [ -z "$key_rows" ]; then
            if [ "$auto_yes" -eq 1 ]; then
                echo -e "${RED}❌ 未检测到任何有效 SSH 公钥，已拒绝关闭密码登录！${PLAIN}"
                return 1
            fi
            ssh_prompt_install_pubkey || return 1
            key_rows=$(ssh_collect_authorized_keys || true)
        fi
        if ! _ssh_warn_if_sudo_user_keyless "$key_rows"; then
            if [ "$auto_yes" -eq 1 ]; then
                echo -e "${RED}❌ 当前 sudo 用户 '${SUDO_USER}' 无有效公钥，已拒绝在 --yes 模式下自动关闭密码登录！${PLAIN}"
                return 1
            fi
            local sudo_ack=""
            read_tty -r -p "确认你持有其他已配置公钥账户的私钥并继续关闭密码登录？[y/N]: " sudo_ack || return 1
            [[ "$sudo_ack" == "y" || "$sudo_ack" == "Y" ]] || return 0
        fi
    fi

    _ssh_apply_config_transaction "keep" "$mode"
}

ssh_interactive_menu() {
    local choice="" ports="" pw_badge="" key_cnt=0 key_rows=""
    while true; do
        ports=$(ssh_configured_ports)
        key_rows=$(ssh_collect_authorized_keys || true)
        key_cnt=$(printf '%s\n' "$key_rows" | awk -F: 'NF>=2 {s+=$2} END{print s+0}')
        pw_badge="${YELLOW}未知${PLAIN}"
        local sshd_bin
        sshd_bin=$(ssh_find_sshd_bin)
        if [ -n "$sshd_bin" ]; then
            ssh_ensure_privsep_dir
            local cur_pw
            cur_pw=$("$sshd_bin" -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2; exit}' || true)
            [ "$cur_pw" = "no" ] && pw_badge="${GREEN}已关闭(仅密钥)${PLAIN}" || pw_badge="${RED}已开启${PLAIN}"
        fi

        echo ""
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}         SSH 端口、密钥与防锁死安全中心           ${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "  当前端口: ${CYAN}${ports}/tcp${PLAIN} | 密码登录: ${pw_badge} | 有效公钥: ${CYAN}${key_cnt} 把${PLAIN}"
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 一键端口修改 + 仅密钥登录加固 (推荐防爆破)"
        echo -e " ${GREEN}2.${PLAIN} 仅修改 SSH 监听端口 (自动同步防火墙 + SELinux)"
        echo -e " ${GREEN}3.${PLAIN} 查看已配置 SSH 公钥明细 (key list)"
        echo -e " ${GREEN}4.${PLAIN} 添加已有 SSH 公钥 (key add)"
        echo -e " ${GREEN}5.${PLAIN} 生成新 Ed25519 密钥对并写入公钥 (key gen)"
        echo -e " ${GREEN}6.${PLAIN} 开启 / 关闭 SSH 密码登录 (password on/off)"
        echo -e " ${GREEN}7.${PLAIN} 检查并自动修复 StrictModes 目录/公钥权限 (fix-perms)"
        echo -e " ${GREEN}8.${PLAIN} 查看完整 SSH 安全策略状态 (status)"
        echo -e " ${YELLOW}0.${PLAIN} 返回上级菜单"
        echo -e "${BLUE}==================================================${PLAIN}"
        read_tty -r -p "请输入选项 [0-8]: " choice || return 0
        choice=$(printf '%s' "$choice" | tr -d ' \t\r\n')
        case "$choice" in
            1) ssh_run_hardening_flow "" 0 || true ;;
            2) ssh_change_port_only || true ;;
            3) ssh_key_list ;;
            4) ssh_key_add || true ;;
            5) ssh_key_gen || true ;;
            6) ssh_set_password_auth || true ;;
            7) ssh_validate_or_fix_strict_modes --fix || true ;;
            8) ssh_show_status ;;
            0|"") return 0 ;;
            *) echo -e "${RED}❌ 无效选项，请输入 0-8！${PLAIN}" ;;
        esac
    done
}

manage_ssh() {
    local sub="${1:-}"
    case "$sub" in
        "")
            ssh_interactive_menu
            return 0
            ;;
        help|-h|--help)
            ssh_print_help
            return 0
            ;;
        status|info|show)
            ssh_show_status
            return 0
            ;;
        port)
            shift
            ssh_change_port_only "$@"
            return $?
            ;;
        key|keys)
            shift
            local ksub="${1:-list}"
            [ "$#" -gt 0 ] && shift
            case "$ksub" in
                list|ls) ssh_key_list "$@" ;;
                add)     ssh_key_add "$@" ;;
                gen|new) ssh_key_gen "$@" ;;
                help|-h|--help) ssh_print_help ;;
                *)
                    echo -e "${RED}❌ 未知密钥子命令: ${ksub}（支持 list | add | gen）${PLAIN}"
                    return 1
                    ;;
            esac
            return $?
            ;;
        password|passwd|pw)
            shift
            ssh_set_password_auth "$@"
            return $?
            ;;
        fix-perms|perms|strict-modes)
            shift
            ssh_validate_or_fix_strict_modes "$@"
            return $?
            ;;
    esac

    # 向后兼容快捷参数: xm ssh <PORT> [--yes] 或 xm ssh --yes
    local target_port="" auto_yes=0 _a
    for _a in "$@"; do
        case "$_a" in
            help|-h|--help) ssh_print_help; return 0 ;;
            --yes|-y) auto_yes=1 ;;
            *)
                if [[ "$_a" =~ ^[0-9]+$ ]] && [ "$_a" -ge 1 ] && [ "$_a" -le 65535 ]; then
                    target_port="$_a"
                elif [ -n "$_a" ]; then
                    echo -e "${RED}❌ 无效参数或端口: ${_a}${PLAIN}"
                    ssh_print_help
                    return 1
                fi
                ;;
        esac
    done

    ssh_show_status
    ssh_run_hardening_flow "$target_port" "$auto_yes"
}
