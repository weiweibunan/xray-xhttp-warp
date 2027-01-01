#!/bin/bash
# xm 模块: 配置校验、BBR 网络调优、卸载、热更新、无损重装、跨机迁移导出与 SSL 证书

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${TUNNEL_CONF:=/etc/xray/tunnel.conf}"
: "${TUNNEL_ENV:=/etc/xray/tunnel.env}"
: "${ECH_CONF:=/etc/xray/ech.conf}"
: "${GEO_LOG:=/var/log/xray-geo-update.log}"
: "${TUNNEL_MODE:=0}"
: "${ECH_DEFAULT_OUTER_SNI:=cloudflare-ech.com}"

if ! declare -F is_systemd >/dev/null 2>&1; then
    is_systemd() {
        [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
    }
fi

if ! declare -F is_proc_alive >/dev/null 2>&1; then
    is_proc_alive() {
        pgrep -x "$1" >/dev/null 2>&1
    }
fi

if ! declare -F is_tunnel_active >/dev/null 2>&1; then
    is_tunnel_active() {
        [ "${TUNNEL_MODE:-0}" = "1" ] || [ "${CF_TUNNEL_ENABLED:-0}" = "1" ]
    }
fi

if ! declare -F read_tty >/dev/null 2>&1; then
    read_tty() {
        if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
            read "$@" </dev/tty
        else
            read "$@"
        fi
    }
fi

_xm_etc_dir() {
    if [ -n "${XM_ETC_DIR:-}" ]; then
        printf '%s' "${XM_ETC_DIR%/}"
    elif [ -n "${CONFIG:-}" ]; then
        dirname "$CONFIG"
    else
        printf '/etc/xray'
    fi
}

test_config() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm test"
            return 0
            ;;
    esac
    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未找到配置文件 $CONFIG（如为仅安装 WARP 模式则无 Xray 配置文件）！${PLAIN}"
        return 1
    fi
    if [ ! -x "$XRAY_BIN" ]; then
        echo -e "${RED}❌ 未找到可执行的 Xray 内核 ($XRAY_BIN)！${PLAIN}"
        return 1
    fi
    echo -e "${CYAN}>>> 正在测试配置文件语法合法性...${PLAIN}"
    XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG"
}

# 网络缓冲区 / 低延迟 / nf_conntrack 调优（随 xm bbr / xm doctor --fix 一并应用）
#   - 按系统内存自适应分级 (支持 XM_TEST_MEM_MB 覆盖测试)：
#       < 512MB      : max=8MiB (>=7MiB 满足 quic-go 且防小内存 OOM), default=256KiB, tcp=4096 87380 8388608, conntrack=65536
#       512..2047MB  : max=16MiB, default=512KiB, tcp=4096 87380 16777216, conntrack=131072
#       >= 2048MB    : max=32MiB, default=1MiB, tcp=4096 131072 33554432, conntrack=262144
#   - 低延迟抗抖动：tcp_slow_start_after_idle=0（防 XHTTP/CF Tunnel H2 保活突发 cwnd 塌缩）、
#     tcp_notsent_lowat=16384（抑制多路复用发送队列堆积）、tcp_mtu_probing=1（防 1280 MTU 隧道 PMTUD 黑洞）、
#     tcp_fastopen=3、keepalive=60/10/6、somaxconn/syn_backlog/netdev_max_backlog=32768
#   - >=512MB 主机采用“只调高不调低”策略；受限只读容器 /proc/sys 自动容错跳过。
_xm_proc_sys_dir() {
    local d="${XM_PROC_SYS_DIR:-${XM_PROC_SYS_ROOT:-${XM_TEST_PROC_SYS:-}}}"
    if [ -n "$d" ]; then
        printf '%s' "${d%/}"
    elif [ -n "${XM_PROC_ROOT:-}" ]; then
        printf '%s/sys' "${XM_PROC_ROOT%/}"
    else
        printf '/proc/sys'
    fi
}

_xm_sys_module_dir() {
    local d="${XM_SYS_MODULE_DIR:-${XM_SYS_MODULE_ROOT:-${XM_TEST_SYS_MODULE:-}}}"
    if [ -n "$d" ]; then
        printf '%s' "${d%/}"
    elif [ -n "${XM_SYS_ROOT:-}" ]; then
        printf '%s/module' "${XM_SYS_ROOT%/}"
    else
        printf '/sys/module'
    fi
}

_xm_sysctl_dir() {
    if [ -n "${XM_SYSCTL_DIR:-}" ]; then
        printf '%s' "${XM_SYSCTL_DIR%/}"
    elif [ "$(_xm_proc_sys_dir)" != "/proc/sys" ]; then
        printf '%s/_sysctl.d' "$(_xm_proc_sys_dir)"
    else
        printf '/etc/sysctl.d'
    fi
}

_xm_detect_mem_mb() {
    if [[ "${XM_TEST_MEM_MB:-}" =~ ^[0-9]+$ ]] && [ "${XM_TEST_MEM_MB}" -gt 0 ]; then
        printf '%s' "$XM_TEST_MEM_MB"
        return 0
    fi
    local meminfo="${XM_MEMINFO_FILE:-/proc/meminfo}"
    if [ -n "${XM_PROC_ROOT:-}" ] && [ -z "${XM_MEMINFO_FILE:-}" ] && [ -r "${XM_PROC_ROOT%/}/meminfo" ]; then
        meminfo="${XM_PROC_ROOT%/}/meminfo"
    fi
    local line="" kb=""
    if [ -r "$meminfo" ]; then
        while IFS= read -r line; do
            case "$line" in
                MemTotal:*)
                    line="${line#MemTotal:}"
                    read -r kb _ <<< "$line"
                    break
                    ;;
            esac
        done < "$meminfo" 2>/dev/null || true
    fi
    if [[ "$kb" =~ ^[0-9]+$ ]] && [ "$kb" -gt 0 ]; then
        printf '%d' "$(( kb / 1024 ))"
        return 0
    fi
    printf '1024'
}

_xm_sysctl_get() {
    local key="$1" proc_sys="${2:-$(_xm_proc_sys_dir)}"
    local p="${proc_sys}/${key//.//}" val="" IFS=' '
    local -a _parts=()
    if [ -r "$p" ]; then
        IFS= read -r val < "$p" 2>/dev/null || true
        val="${val//$'\r'/}"
        val="${val//$'\t'/ }"
        IFS=' ' read -r -a _parts <<< "$val"
        val="${_parts[*]}"
    fi
    if [ -z "$val" ] && [ "$proc_sys" = "/proc/sys" ] && command -v sysctl >/dev/null 2>&1; then
        val=$(sysctl -n "$key" 2>/dev/null || true)
        val="${val%%$'\n'*}"
        val="${val//$'\r'/}"
        val="${val//$'\t'/ }"
        IFS=' ' read -r -a _parts <<< "$val"
        val="${_parts[*]}"
    fi
    printf '%s' "$val"
}

_xm_sysctl_set() {
    local key="$1" val="$2" proc_sys="${3:-$(_xm_proc_sys_dir)}"
    local p="${proc_sys}/${key//.//}"
    [ -e "$p" ] && [ -w "$p" ] || return 1
    if ( printf '%s\n' "$val" > "$p" ) 2>/dev/null; then
        return 0
    fi
    if [ "$proc_sys" = "/proc/sys" ] && command -v sysctl >/dev/null 2>&1; then
        sysctl -w "${key}=${val}" >/dev/null 2>&1 && return 0
    fi
    return 1
}

apply_conntrack_tuning() {
    local proc_sys sys_mod sysctl_d ct_conf mem_mb ct_target cur_max new_max target_hash cur_hash="" tmp
    local -a ct_lines=()
    proc_sys=$(_xm_proc_sys_dir)
    sys_mod=$(_xm_sys_module_dir)
    sysctl_d=$(_xm_sysctl_dir)
    ct_conf="${sysctl_d}/99-xray-conntrack.conf"

    if [ "$proc_sys" = "/proc/sys" ] && [ ! -e "${proc_sys}/net/netfilter/nf_conntrack_max" ]; then
        local hop_cfg="${HY2_HOP_CONF:-$(_xm_etc_dir)/hy2_hop.conf}"
        if [ -f "$hop_cfg" ] && grep -qE '^HY2_HOP_ENABLED="?1"?' "$hop_cfg" 2>/dev/null; then
            modprobe nf_conntrack 2>/dev/null || true
        fi
    fi

    [ -e "${proc_sys}/net/netfilter/nf_conntrack_max" ] && [ -w "${proc_sys}/net/netfilter/nf_conntrack_max" ] || return 0

    mem_mb=$(_xm_detect_mem_mb)
    if [ "$mem_mb" -lt 512 ]; then
        ct_target=65536
    elif [ "$mem_mb" -lt 2048 ]; then
        ct_target=131072
    else
        ct_target=262144
    fi

    cur_max=$(_xm_sysctl_get "net.netfilter.nf_conntrack_max" "$proc_sys")
    [[ "$cur_max" =~ ^[0-9]+$ ]] || cur_max=0
    new_max="$cur_max"
    [ "$new_max" -lt "$ct_target" ] && new_max="$ct_target"

    if _xm_sysctl_set "net.netfilter.nf_conntrack_max" "$new_max" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_max = $new_max")
    else
        return 0
    fi

    target_hash=$(( new_max / 4 ))
    local hash_file="${sys_mod}/nf_conntrack/parameters/hashsize"
    if [ -e "$hash_file" ] && [ -w "$hash_file" ]; then
        IFS= read -r cur_hash < "$hash_file" 2>/dev/null || cur_hash=0
        cur_hash="${cur_hash//[[:space:]]/}"
        [[ "$cur_hash" =~ ^[0-9]+$ ]] || cur_hash=0
        if [ "$cur_hash" -lt "$target_hash" ]; then
            ( printf '%s\n' "$target_hash" > "$hash_file" ) 2>/dev/null || true
        fi
    fi

    if [ -e "${proc_sys}/net/netfilter/nf_conntrack_udp_timeout" ] && \
       _xm_sysctl_set "net.netfilter.nf_conntrack_udp_timeout" "20" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_udp_timeout = 20")
    fi
    if [ -e "${proc_sys}/net/netfilter/nf_conntrack_udp_timeout_stream" ] && \
       _xm_sysctl_set "net.netfilter.nf_conntrack_udp_timeout_stream" "60" "$proc_sys"; then
        ct_lines+=("net.netfilter.nf_conntrack_udp_timeout_stream = 60")
    fi

    if [ "${#ct_lines[@]}" -gt 0 ]; then
        mkdir -p "$sysctl_d" 2>/dev/null || true
        tmp=$(mktemp)
        {
            echo "# Generated by xm bbr (xray-xhttp-warp): nf_conntrack hop-flood protection (${mem_mb}MB RAM)"
            printf '%s\n' "${ct_lines[@]}"
        } > "$tmp"
        install -m 0644 "$tmp" "$ct_conf" 2>/dev/null || cp -f "$tmp" "$ct_conf" 2>/dev/null || true
        rm -f "$tmp"
        if command -v sysctl >/dev/null 2>&1; then
            sysctl -e -p "$ct_conf" >/dev/null 2>&1 || sysctl -p "$ct_conf" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

apply_net_tuning() {
    local proc_sys sysctl_d conf mem_mb target def_target tcp_def tier_label
    local lowat=16384 backlog=32768
    local key cur cur_w val min def max tmp pair k_name k_val
    local -a lines=()

    proc_sys=$(_xm_proc_sys_dir)
    sysctl_d=$(_xm_sysctl_dir)
    conf="${sysctl_d}/99-xray-tune.conf"
    mem_mb=$(_xm_detect_mem_mb)

    if [ "$mem_mb" -lt 512 ]; then
        target=8388608
        def_target=262144
        tcp_def=87380
        tier_label="<512MB (${mem_mb}MB -> 8MiB max / 256KiB default)"
    elif [ "$mem_mb" -lt 2048 ]; then
        target=16777216
        def_target=524288
        tcp_def=87380
        tier_label="512-2047MB (${mem_mb}MB -> 16MiB max / 512KiB default)"
    else
        target=33554432
        def_target=1048576
        tcp_def=131072
        tier_label=">=2048MB (${mem_mb}MB -> 32MiB max / 1MiB default)"
    fi

    mkdir -p "$sysctl_d" 2>/dev/null || true

    for key in net.core.rmem_max net.core.wmem_max; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if [ "$mem_mb" -lt 512 ]; then
            cur=$target
        else
            [ "$cur" -lt "$target" ] && cur=$target
        fi
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    for key in net.core.rmem_default net.core.wmem_default; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if [ "$mem_mb" -lt 512 ]; then
            cur=$def_target
        else
            [ "$cur" -lt "$def_target" ] && cur=$def_target
        fi
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    for key in net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        val=$(_xm_sysctl_get "$key" "$proc_sys")
        min=""; def=""; max=""
        read -r min def max _ <<< "$val"
        if [ "$mem_mb" -lt 512 ]; then
            min=4096
            def=$tcp_def
            max=$target
        else
            if [[ ! "$min" =~ ^[0-9]+$ ]] || [ "$min" -le 0 ]; then min=4096; fi
            if [[ ! "$def" =~ ^[0-9]+$ ]] || [ "$def" -lt "$tcp_def" ]; then def=$tcp_def; fi
            if [[ ! "$max" =~ ^[0-9]+$ ]] || [ "$max" -lt "$target" ]; then max=$target; fi
        fi
        if _xm_sysctl_set "$key" "$min $def $max" "$proc_sys"; then
            lines+=("$key = $min $def $max")
        fi
    done

    for pair in \
        "net.ipv4.tcp_fastopen:3" \
        "net.ipv4.tcp_slow_start_after_idle:0" \
        "net.ipv4.tcp_notsent_lowat:${lowat}" \
        "net.ipv4.tcp_mtu_probing:1" \
        "net.ipv4.tcp_keepalive_time:60" \
        "net.ipv4.tcp_keepalive_intvl:10" \
        "net.ipv4.tcp_keepalive_probes:6"; do
        k_name="${pair%%:*}"
        k_val="${pair#*:}"
        [ -e "${proc_sys}/${k_name//.//}" ] || continue
        if _xm_sysctl_set "$k_name" "$k_val" "$proc_sys"; then
            lines+=("${k_name} = ${k_val}")
        fi
    done

    for key in net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        cur=$(_xm_sysctl_get "$key" "$proc_sys")
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        [ "$cur" -lt "$backlog" ] && cur=$backlog
        if _xm_sysctl_set "$key" "$cur" "$proc_sys"; then
            lines+=("$key = $cur")
        fi
    done

    apply_conntrack_tuning || true

    if [ "${#lines[@]}" -eq 0 ]; then
        echo -e "${YELLOW}⚠️ 当前环境不支持写入网络内核参数（可能为受限容器），已跳过缓冲区/TFO 调优。${PLAIN}"
        return 0
    fi

    tmp=$(mktemp)
    {
        echo "# Generated by xm bbr (xray-xhttp-warp): adaptive RAM-tier buffer & low-latency tuning (${tier_label})"
        printf '%s\n' "${lines[@]}"
    } > "$tmp"
    install -m 0644 "$tmp" "$conf" 2>/dev/null || cp -f "$tmp" "$conf" 2>/dev/null || true
    rm -f "$tmp"

    if command -v sysctl >/dev/null 2>&1; then
        if [ "$proc_sys" = "/proc/sys" ] && [ -z "${XM_SYSCTL_DIR:-}" ]; then
            sysctl -e -p "$conf" >/dev/null 2>&1 || sysctl -p "$conf" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
        else
            sysctl -e -p "$conf" >/dev/null 2>&1 || sysctl -p "$conf" >/dev/null 2>&1 || true
        fi
    fi

    echo -e "${CYAN}>>> 网络调优已写入 ${conf} [内存档位: ${tier_label}]，当前生效值：${PLAIN}"
    for key in \
        net.core.rmem_max net.core.wmem_max net.core.rmem_default net.core.wmem_default \
        net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_fastopen \
        net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat net.ipv4.tcp_mtu_probing \
        net.ipv4.tcp_keepalive_time net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog \
        net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_udp_timeout_stream; do
        [ -e "${proc_sys}/${key//.//}" ] || continue
        printf '    %-38s %s\n' "$key" "$(_xm_sysctl_get "$key" "$proc_sys")"
    done
    cur=$(_xm_sysctl_get "net.core.rmem_max" "$proc_sys")
    cur_w=$(_xm_sysctl_get "net.core.wmem_max" "$proc_sys")
    if { [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -lt 7340032 ]; } || { [[ "$cur_w" =~ ^[0-9]+$ ]] && [ "$cur_w" -lt 7340032 ]; }; then
        echo -e "${YELLOW}⚠️ rmem_max / wmem_max 未达到 7MB，可能受宿主机/容器限制；QUIC(H3/Hy2/CF Tunnel) 节点可能出现缓冲区不足警告。${PLAIN}"
    else
        echo -e "${GREEN}✅ 自适应 UDP/TCP 缓冲区、TFO、slow_start_after_idle=0、MTU 探测与 conntrack 调优已生效${PLAIN}"
    fi
}

enable_bbr() {
    echo -e "${CYAN}>>> 正在检查并开启系统 TCP BBR + fq 加速与网络参数调优...${PLAIN}"
    local proc_sys sysctl_d sysctl_main bbr_conf current_cc current_qdisc new_cc new_qdisc
    proc_sys=$(_xm_proc_sys_dir)
    sysctl_d=$(_xm_sysctl_dir)
    sysctl_main="${XM_SYSCTL_CONF:-/etc/sysctl.conf}"
    bbr_conf="${sysctl_d}/99-bbr.conf"

    current_cc=$(_xm_sysctl_get "net.ipv4.tcp_congestion_control" "$proc_sys")
    [ -n "$current_cc" ] || current_cc="unknown"
    current_qdisc=$(_xm_sysctl_get "net.core.default_qdisc" "$proc_sys")
    [ -n "$current_qdisc" ] || current_qdisc="unknown"
    if [ "$current_cc" = "bbr" ] && [ "$current_qdisc" = "fq" ] && [ -f "$bbr_conf" ]; then
        echo -e "${GREEN}✅ 系统已启用 BBR + fq 加速！当前算法：${current_cc} (队列: ${current_qdisc})${PLAIN}"
        apply_net_tuning
        return 0
    fi

    [ "$proc_sys" = "/proc/sys" ] && { modprobe tcp_bbr 2>/dev/null || true; }
    mkdir -p "$sysctl_d" 2>/dev/null || true
    if cat > "$bbr_conf" 2>/dev/null << 'BBRCONF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
BBRCONF
    then
        if [ "$proc_sys" = "/proc/sys" ] && [ -f "$sysctl_main" ]; then
            sed -i '/net.core.default_qdisc/d' "$sysctl_main" 2>/dev/null || true
            sed -i '/net.ipv4.tcp_congestion_control/d' "$sysctl_main" 2>/dev/null || true
        fi
        _xm_sysctl_set "net.core.default_qdisc" "fq" "$proc_sys" || true
        _xm_sysctl_set "net.ipv4.tcp_congestion_control" "bbr" "$proc_sys" || true
        if command -v sysctl >/dev/null 2>&1; then
            if [ "$proc_sys" = "/proc/sys" ] && [ -z "${XM_SYSCTL_DIR:-}" ]; then
                sysctl -e -p "$bbr_conf" >/dev/null 2>&1 || sysctl -p "$bbr_conf" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
            else
                sysctl -e -p "$bbr_conf" >/dev/null 2>&1 || sysctl -p "$bbr_conf" >/dev/null 2>&1 || true
            fi
        fi
    fi

    new_cc=$(_xm_sysctl_get "net.ipv4.tcp_congestion_control" "$proc_sys")
    [ -n "$new_cc" ] || new_cc="unknown"
    new_qdisc=$(_xm_sysctl_get "net.core.default_qdisc" "$proc_sys")
    [ -n "$new_qdisc" ] || new_qdisc="unknown"
    if [ "$new_cc" = "bbr" ]; then
        echo -e "${GREEN}🎉 成功开启 TCP BBR 加速！当前算法：${new_cc} (队列: ${new_qdisc})${PLAIN}"
    else
        echo -e "${YELLOW}⚠️ 已尝试写入配置，如容器受宿主机限制，BBR 需宿主机开启。${PLAIN}"
    fi
    apply_net_tuning
}

cleanup_autostart_hooks() {
    local rc tmp_rc
    for rc in /root/.bashrc /etc/profile; do
        [ -f "$rc" ] || continue
        tmp_rc=$(mktemp)
        awk '
            /# BEGIN \[xray-xhttp-warp\]/ { in_new=1; next }
            /# END \[xray-xhttp-warp\]/ { in_new=0; next }
            /# \[xray-xhttp-warp\] Container Autostart Hook/ { in_old=1; next }
            in_new { next }
            in_old {
                if ($0 ~ /^fi[[:space:]]*$/) { in_old=0 }
                next
            }
            { print }
        ' "$rc" > "$tmp_rc" && cat "$tmp_rc" > "$rc"
        rm -f "$tmp_rc"
    done
    if command -v crontab >/dev/null 2>&1; then
        local existing filtered
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -qF "# xray-xhttp-warp-autostart"; then
            filtered=$(echo "$existing" | grep -vF "# xray-xhttp-warp-autostart" || true)
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab - 2>/dev/null || true
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    rm -f /etc/xray/container-watchdog.sh
}

uninstall_xray() {
    local auto_yes=0 purge_cert=0 keep_warp=1 _arg confirm=""
    for _arg in "$@"; do
        case "$_arg" in
            help|-h|--help)
                echo "用法: xm uninstall [--yes|-y] [--purge-cert] [--purge-warp | --keep-warp]"
                echo "默认保留 WARP 和证书。--purge-cert 只删除项目证书文件，--purge-warp 会删除系统 WARP 客户端和注册信息。"
                return 0
                ;;
            --yes|-y) auto_yes=1 ;;
            --purge-cert) purge_cert=1 ;;
            --keep-warp) keep_warp=1 ;;
            --purge-warp) keep_warp=0 ;;
            *) echo "未知卸载参数 $_arg" >&2; return 1 ;;
        esac
    done

    if [ "$auto_yes" -ne 1 ]; then
        read_tty -r -p "⚠️ 确认要彻底卸载 Xray 及隧道服务与配置吗？(y/n): " confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
            echo -e "${YELLOW}已取消卸载。${PLAIN}"
            return 0
        fi
    fi

    load_tunnel_meta
    local _cf_unit_managed=0 _cf_init_managed=0 _cf_has_external=0
    if declare -F is_xm_managed_cloudflared_unit >/dev/null 2>&1; then
        is_xm_managed_cloudflared_unit && _cf_unit_managed=1
    elif [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null; then
        _cf_unit_managed=1
    fi
    if [ -f /etc/systemd/system/cloudflared.service ] && [ "$_cf_unit_managed" -eq 0 ]; then
        _cf_has_external=1
    fi
    if [ -f /etc/init.d/cloudflared ]; then
        if grep -qF '/etc/xray/tunnel.env' /etc/init.d/cloudflared 2>/dev/null; then
            _cf_init_managed=1
        else
            _cf_has_external=1
        fi
    fi
    if [ "$_cf_unit_managed" -eq 0 ] && [ "$_cf_init_managed" -eq 0 ] && [ ! -f "$TUNNEL_CONF" ] && [ ! -f "$TUNNEL_ENV" ]; then
        if [ -d /etc/cloudflared ] || pgrep -x cloudflared >/dev/null 2>&1; then
            _cf_has_external=1
        fi
    fi

    # In WARP-only mode stop_xray disconnects the shared client. Explicit
    # --purge-warp already performs disconnection after confirmation below.
    if ! _core_is_only_warp_mode; then stop_xray; fi
    hy2_hop_teardown
    local vision_tcp
    vision_tcp=$(vision_port 2>/dev/null || true)
    [ -z "$vision_tcp" ] || close_firewall_port_xm tcp "$vision_tcp" || true
    if [ -x /etc/xray/nft_ports_apply.sh ]; then
        /etc/xray/nft_ports_apply.sh stop >/dev/null 2>&1 || /etc/xray/nft_ports_apply.sh flush >/dev/null 2>&1 || true
    fi
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet xray_nft_ports 2>/dev/null || true
        nft delete table inet xray_ports 2>/dev/null || true
    fi
    disable_geo_schedule 1
    pkill -x xray 2>/dev/null || true
    [ "$_cf_has_external" -eq 0 ] && pkill -x cloudflared 2>/dev/null || true
    if is_systemd; then
        systemctl disable xray 2>/dev/null || true
        rm -f /etc/systemd/system/xray.service
        systemctl stop xray-nft-ports.service 2>/dev/null || true
        systemctl disable xray-nft-ports.service 2>/dev/null || true
        rm -f /etc/systemd/system/xray-nft-ports.service
        systemctl stop xray-cert-renew.timer xray-cert-renew.service 2>/dev/null || true
        systemctl disable xray-cert-renew.timer xray-cert-renew.service 2>/dev/null || true
        rm -f /etc/systemd/system/xray-cert-renew.timer /etc/systemd/system/xray-cert-renew.service
        systemctl stop xray-warp-watchdog.timer xray-warp-watchdog.service 2>/dev/null || true
        systemctl disable xray-warp-watchdog.timer xray-warp-watchdog.service 2>/dev/null || true
        rm -f /etc/systemd/system/xray-warp-watchdog.timer /etc/systemd/system/xray-warp-watchdog.service
        if [ "$_cf_unit_managed" -eq 1 ]; then
            systemctl stop cloudflared 2>/dev/null || true
            systemctl disable cloudflared 2>/dev/null || true
            rm -f /etc/systemd/system/cloudflared.service
        fi
        systemctl daemon-reload
    else
        command -v rc-service >/dev/null 2>&1 && [ -x /etc/init.d/xray ] && rc-service xray stop 2>/dev/null || true
        command -v rc-update >/dev/null 2>&1 && [ -x /etc/init.d/xray ] && rc-update del xray default 2>/dev/null || true
        rm -f /etc/init.d/xray /run/xray.pid 2>/dev/null || true
        if [ "$_cf_init_managed" -eq 1 ]; then
            command -v rc-service >/dev/null 2>&1 && rc-service cloudflared stop 2>/dev/null || true
            command -v rc-update >/dev/null 2>&1 && rc-update del cloudflared default 2>/dev/null || true
            rm -f /etc/init.d/cloudflared
        fi
    fi
    local _u_dir_clean="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
    rm -f "${_u_dir_clean%/}/xray-warp-watchdog.timer" "${_u_dir_clean%/}/xray-warp-watchdog.service" \
          /etc/systemd/system/xray-warp-watchdog.timer /etc/systemd/system/xray-warp-watchdog.service 2>/dev/null || true
    if command -v crontab >/dev/null 2>&1; then
        local _wd_ex _wd_fl
        _wd_ex=$(crontab -l 2>/dev/null || true)
        if printf '%s\n' "$_wd_ex" | grep -qF "# xray-xhttp-warp-watchdog"; then
            _wd_fl=$(printf '%s\n' "$_wd_ex" | grep -vF "# xray-xhttp-warp-watchdog" || true)
            if [ -n "$_wd_fl" ]; then
                printf '%s\n' "$_wd_fl" | crontab - 2>/dev/null || true
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    cleanup_autostart_hooks
    local _etc_u
    _etc_u=$(_xm_etc_dir)
    rm -f /etc/xray/.cf_maint.lock /etc/xray/.warp_heal* "${_etc_u}/.warp_heal"* /etc/xray/nft_ports* 2>/dev/null || true
    if [ -d /etc/xray ]; then
        find /etc/xray -mindepth 1 -maxdepth 1 ! -name cert -exec rm -rf {} + 2>/dev/null || true
        rmdir /etc/xray 2>/dev/null || true
    fi
    rm -rf /usr/local/share/xray /usr/local/lib/xm
    rm -f /usr/local/bin/xray \
          /usr/local/bin/xm /usr/bin/xm /usr/local/bin/xinfo \
          /var/log/xray.log /var/log/xray-warp-watchdog.log "$GEO_LOG"
    if [ "$_cf_has_external" -eq 0 ]; then
        rm -f /usr/local/bin/cloudflared /var/log/cloudflared.log
    else
        echo -e "${CYAN}ℹ️ 检测到非 xm 托管的外部 cloudflared 服务，已安全保留。${PLAIN}"
    fi
    local warp_link
    for warp_link in /usr/local/bin/warp /usr/bin/warp; do
        if [ "$(readlink "$warp_link" 2>/dev/null)" = /usr/local/bin/xm ]; then rm -f "$warp_link"; fi
    done

    if [ "$keep_warp" -ne 1 ]; then
        local has_warp=0
        if command -v warp-cli >/dev/null 2>&1 || [ -f /etc/systemd/system/warp-proxy-autoconnect.service ] || [ -d /var/lib/cloudflare-warp ]; then
            has_warp=1
        elif command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='${db:Status-Status}' cloudflare-warp 2>/dev/null | grep -q '^installed$'; then
            has_warp=1
        fi
        if [ "$has_warp" -eq 1 ]; then
            local purge_warp=1
            if [ "$auto_yes" -ne 1 ]; then
                local rm_warp=""
                read_tty -r -p "检测到 Cloudflare 官方 WARP 客户端 (warp-svc)，是否删除系统 WARP 及其注册信息？[y/N]: " rm_warp || rm_warp="n"
                [[ "$rm_warp" == "y" || "$rm_warp" == "Y" ]] || purge_warp=0
            fi
            if [ "$purge_warp" -eq 1 ]; then
                if command -v warp-cli >/dev/null 2>&1; then
                    warp-cli --accept-tos disconnect 2>/dev/null || true
                    warp-cli --accept-tos registration delete 2>/dev/null || warp-cli --accept-tos delete 2>/dev/null || true
                fi
                if is_systemd; then
                    systemctl stop warp-proxy-autoconnect.service warp-svc.service 2>/dev/null || true
                    systemctl disable warp-proxy-autoconnect.service warp-svc.service 2>/dev/null || true
                fi
                pkill -x warp-svc 2>/dev/null || true
                if command -v apt-get >/dev/null 2>&1; then
                    command -v apt-mark >/dev/null 2>&1 && apt-mark unhold cloudflare-warp >/dev/null 2>&1 || true
                    DEBIAN_FRONTEND=noninteractive apt-get purge -y cloudflare-warp 2>/dev/null || true
                fi
                rm -f /etc/systemd/system/warp-proxy-autoconnect.service \
                      /etc/apt/sources.list.d/cloudflare-client.list \
                      /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
                rm -rf /var/lib/cloudflare-warp
                is_systemd && systemctl daemon-reload 2>/dev/null || true
                echo -e "${YELLOW}🗑️ 已一并卸载清理 Cloudflare WARP 服务与凭据。${PLAIN}"
            fi
        fi
    fi

    # Only remove this project's renewal job. Shared acme.sh accounts stay intact.
    if command -v crontab >/dev/null 2>&1; then
        local existing_jobs filtered_jobs
        if existing_jobs=$(crontab -l 2>/dev/null) && [[ "$existing_jobs" == *"# xray-cert-renew"* ]]; then
            filtered_jobs=$(printf '%s\n' "$existing_jobs" | grep -vF '# xray-cert-renew' || true)
            printf '%s\n' "$filtered_jobs" | crontab - || echo "证书定时任务清理失败" >&2
        fi
    fi
    if [ "$purge_cert" = 1 ]; then
        rm -f /etc/xray/cert/cert.crt /etc/xray/cert/private.key /etc/xray/cert/hy2_self.crt /etc/xray/cert/hy2_self.key
        rmdir /etc/xray/cert /etc/xray 2>/dev/null || true
        echo "已清理项目证书，保留共享 acme.sh"
    fi

    echo -e "${GREEN}✅ 服务及管理组件已彻底清理卸载干净！${PLAIN}"
    [ "$auto_yes" -eq 1 ] || exit 0
}

# Read the target entry point as data. Never source a downloaded script to discover modules.
_xm_target_modules() {
    local list
    list=$(sed -nE 's/^XM_MODULES=\(([a-zA-Z0-9_ -]+)\)$/\1/p' "$1")
    [[ " $list " == *" core "* && " $list " == *" system "* && "$list" != *$'\n'* ]] || return 1
    printf '%s\n' "$list"
}

_xm_check_release() {
    local root="$1" list name file
    local -a modules
    list=$(_xm_target_modules "$root/scripts/xm_ctl.sh") || return 1
    read -r -a modules <<< "$list"
    for name in xm_ctl common install_cert "${modules[@]/#/xm/}"; do
        file="$root/scripts/$name.sh"
        [ -s "$file" ] && bash -n "$file" || { echo "模块缺失或语法错误 $name" >&2; return 1; }
    done
}

# One archive keeps the entry point, modules, installer and templates on the same revision.
_xm_stage_release() {
    local root="$1" repo="${2%/}" list name
    local -a modules
    mkdir -p "$root/scripts/xm" || return 1
    if [ "$repo" = "https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main" ]; then
        curl -fsSL --connect-timeout 15 --retry 3 \
            "https://codeload.github.com/weiweibunan/xray-xhttp-warp/tar.gz/refs/heads/main" \
            -o "$root/release.tgz" || return 1
        tar -xzf "$root/release.tgz" --strip-components=1 -C "$root" || return 1
    else
        # Retain support for custom raw mirrors, including immutable commit URLs.
        curl -fsSL --connect-timeout 15 --retry 3 "$repo/scripts/xm_ctl.sh" -o "$root/scripts/xm_ctl.sh" || return 1
        list=$(_xm_target_modules "$root/scripts/xm_ctl.sh") || return 1
        read -r -a modules <<< "$list"
        for name in common install_cert "${modules[@]/#/xm/}"; do
            curl -fsSL --connect-timeout 15 --retry 3 "$repo/scripts/$name.sh" -o "$root/scripts/$name.sh" || return 1
        done
        if [ "${3:-}" = reinstall ]; then
            for name in install scripts/install_xray scripts/install_tunnel scripts/install_warp; do
                curl -fsSL --connect-timeout 15 --retry 3 "$repo/$name.sh" -o "$root/$name.sh" || return 1
            done
        fi
    fi
    _xm_check_release "$root"
}

# Stage on each target filesystem; publish the entry point last. Preserve a local rollback copy.
_xm_publish_release() (
    local root="$1" target="$2" cli="$3" stage next file mode list
    local -a modules changed=()
    _xm_check_release "$root" || return 1
    list=$(_xm_target_modules "$root/scripts/xm_ctl.sh") || return 1
    read -r -a modules <<< "$list"
    mkdir -p "$target" "$(dirname "$cli")" || return 1
    stage=$(mktemp -d "$target/.update.XXXXXX") || return 1
    next=$(mktemp "$cli.XXXXXX") || { rmdir "$stage"; return 1; }
    local done_update=0
    _xm_finish_publish() {
        local f failed=0
        if [ "$done_update" = 0 ]; then
            for f in "${changed[@]}"; do
                if [ -f "$stage/old/$f" ]; then
                    mv -f "$stage/old/$f" "$target/$f" || failed=1
                else
                    rm -f "$target/$f" || failed=1
                fi
            done
        fi
        rm -f "$next"
        if [ "$failed" = 0 ]; then rm -rf -- "$stage"; else echo "请检查备份 $stage/old" >&2; fi
    }
    trap '_xm_finish_publish' EXIT
    mkdir "$stage/old" || return 1
    install -m 755 "$root/scripts/xm_ctl.sh" "$next" || return 1
    for file in "${modules[@]}" common install_cert; do
        mode=644
        if [ "$file" = common ] || [ "$file" = install_cert ]; then
            [ "$file" != install_cert ] || mode=755
            install -m "$mode" "$root/scripts/$file.sh" "$stage/$file.sh" || return 1
        else
            install -m 644 "$root/scripts/xm/$file.sh" "$stage/$file.sh" || return 1
        fi
    done
    for file in "$target"/*.sh; do
        [ ! -f "$file" ] || cp -p "$file" "$stage/old/" || return 1
    done
    if [ -f "$cli" ]; then cp -p "$cli" "$stage/old/xm" || return 1; fi
    for file in "$stage"/*.sh; do
        file=${file##*/}
        changed+=("$file")
        mv -f "$stage/$file" "$target/$file" || return 1
    done
    mv -f "$next" "$cli" || return 1
    done_update=1
    if [ -f "$stage/old/xm" ]; then
        rm -rf -- "$target/.previous"
        mv "$stage/old" "$target/.previous" || echo "更新已完成，但旧版本备份保存失败" >&2
    fi
)

_xm_update_files() (
    local repo="$1" target="$2" cli="$3" action="$4" tmp file
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    if [ "$action" = --rollback ]; then
        mkdir -p "$tmp/scripts/xm" || return 1
        cp "$target/.previous/xm" "$tmp/scripts/xm_ctl.sh" || return 1
        for file in "$target/.previous/"*.sh; do
            case "${file##*/}" in
                common.sh|install_cert.sh) cp "$file" "$tmp/scripts/" || return 1 ;;
                *) cp "$file" "$tmp/scripts/xm/" || return 1 ;;
            esac
        done
    else
        _xm_stage_release "$tmp" "$repo" || return 1
    fi
    _xm_publish_release "$tmp" "$target" "$cli"
)

update_xm_script() {
    local from_menu="${1:-0}" repo="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local target="${XM_LIB_DIR:-/usr/local/lib/xm}"
    [ $# -eq 0 ] || shift
    case "${1:-}" in
        help|-h|--help) echo "用法: xm update-script [--rollback]"; return 0 ;;
        ""|--rollback) ;;
        *) echo "不支持的更新选项" >&2; return 1 ;;
    esac
    mkdir -p "$target" || return 1
    if ! CONFIG="$target/.update" xm_config_locked _xm_update_files "$repo" "$target" /usr/local/bin/xm "${1:-}"; then
        echo "xm 更新或回退失败，请检查下载、模块及备份" >&2
        return 1
    fi
    ln -sf /usr/local/bin/xm /usr/bin/xm 2>/dev/null || true
    ln -sf /usr/local/bin/xm /usr/local/bin/warp 2>/dev/null || true
    ln -sf /usr/local/bin/xm /usr/bin/warp 2>/dev/null || true
    echo "xm 脚本及模块已切换，节点配置保持不变"
    if [ "$from_menu" = 1 ]; then exec /usr/local/bin/xm; fi
    return 0
}


reinstall_keep_params() {
    local from_menu="0"
    if [ "${1:-}" = "0" ] || [ "${1:-}" = "1" ]; then
        from_menu="$1"
        shift
    fi
    local auto_yes=0 req_warp_mode=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            help|-h|--help)
                echo "用法: xm reinstall [--yes|-y] [--warp-mode <auto|wg|client>]"
                return 0
                ;;
            --yes|-y)
                auto_yes=1
                shift
                ;;
            --warp-mode)
                if [ "$#" -lt 2 ]; then
                    echo -e "${RED}❌ 参数 $1 缺少对应的模式 (auto|wg|client)！${PLAIN}" >&2
                    return 1
                fi
                req_warp_mode="$2"
                shift 2
                ;;
            --warp-mode=*)
                req_warp_mode="${1#*=}"
                shift
                ;;
            *)
                shift
                ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        echo -e "${RED}❌ 未检测到现有部署配置文件 (${CONFIG})，无法执行保持参数重装！${PLAIN}"
        return 1
    fi

    load_tunnel_meta
    local mode_label uuid cur_warp_engine="client" warp_engine_label="官方 warp-cli (SOCKS5)"
    uuid=$(get_inbound_field "" "uuid")
    if [ -f "$CONFIG" ]; then
        if command -v jq >/dev/null 2>&1; then
            jq -e '(.outbounds // []) | any(.protocol == "wireguard")' "$CONFIG" >/dev/null 2>&1 && cur_warp_engine="wg"
        elif grep -q '"wireguard"' "$CONFIG" 2>/dev/null; then
            cur_warp_engine="wg"
        fi
    fi
    [ -n "$req_warp_mode" ] && cur_warp_engine="$req_warp_mode"
    case "$cur_warp_engine" in
        wg|wireguard) cur_warp_engine="wg"; warp_engine_label="Xray 内置用户态 WireGuard (免守护进程)" ;;
        auto) warp_engine_label="自动适配 (auto)" ;;
        *) cur_warp_engine="client"; warp_engine_label="官方 warp-cli (SOCKS5)" ;;
    esac
    if [ "$TUNNEL_MODE" = "1" ]; then
        mode_label="容器/NAT 穿透模式 (Cloudflare Tunnel)"
        cur_warp_engine="wg"
        warp_engine_label="Xray 内置用户态 WireGuard"
    elif [ "$CF_TUNNEL_ENABLED" = "1" ]; then
        mode_label="标准原生 VPS + CF 隧道双模式"
    else
        mode_label="标准原生 VPS 模式"
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}          一键保持当前参数重装 (同步最新脚本与配置结构)             ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  当前运行模式 : ${CYAN}${mode_label}${PLAIN}"
    echo -e "  当前 WARP引擎: ${CYAN}${warp_engine_label}${PLAIN}"
    echo -e "  保留用户 UUID: ${CYAN}${uuid:-现有UUID}${PLAIN}"
    echo -e "  保留配置项   : ${GREEN}端口 / 路径 / SSL 证书 / 隧道 Token / WARP / Hy2 / ECH / 自定义路由${PLAIN}"
    echo -e "  更新内容     : ${YELLOW}拉取最新安装脚本、Xray 与规则库，按最新标准模板重建 config.json 与服务${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"

    if [ "$auto_yes" -ne 1 ]; then
        local confirm=""
        read_tty -r -p "确认立即拉取最新脚本并保持当前参数无损重装？[Y/n]: " confirm || return 0
        if [[ "$confirm" == "n" || "$confirm" == "N" ]]; then
            echo -e "${YELLOW}已取消重装。${PLAIN}"
            return 0
        fi
    fi

    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local stage_dir rc=0 s
    stage_dir=$(mktemp -d /tmp/xm-reinstall.XXXXXX)
    mkdir -p "${stage_dir}/scripts/xm"

    if [ -n "${XM_REINSTALL_LOCAL_DIR:-}" ] && [ -f "${XM_REINSTALL_LOCAL_DIR}/install.sh" ]; then
        cp -f "${XM_REINSTALL_LOCAL_DIR}/install.sh" "${stage_dir}/install.sh"
        cp -f "${XM_REINSTALL_LOCAL_DIR}"/scripts/*.sh "${stage_dir}/scripts/"
        if [ -d "${XM_REINSTALL_LOCAL_DIR}/scripts/xm" ]; then
            cp -f "${XM_REINSTALL_LOCAL_DIR}"/scripts/xm/*.sh "${stage_dir}/scripts/xm/"
        fi
    else
        echo -e "${CYAN}>>> 正在从 GitHub 拉取最新安装组件 (${repo_url})...${PLAIN}"
        if ! _xm_stage_release "$stage_dir" "$repo_url" reinstall; then
            rm -rf "$stage_dir"
            echo "目标版本不完整，已中止重装" >&2
            return 1
        fi
    fi
    if ! _xm_check_release "$stage_dir"; then
        rm -rf "$stage_dir"
        return 1
    fi

    for s in "${stage_dir}/install.sh" "${stage_dir}"/scripts/*.sh "${stage_dir}"/scripts/xm/*.sh; do
        [ -f "$s" ] || continue
        if ! bash -n "$s" 2>/dev/null; then
            rm -rf "$stage_dir"
            echo -e "${RED}❌ 脚本语法校验失败 ($(basename "$s"))，已安全中止重装！${PLAIN}"
            return 1
        fi
        chmod +x "$s"
    done

    OPT_WARP_MODE="$cur_warp_engine" REPO_URL="$repo_url" REINSTALL_MODE=1 REINSTALL_NONINTERACTIVE="$auto_yes" bash "${stage_dir}/install.sh" reinstall || rc=$?
    rm -rf "$stage_dir"
    [ "$rc" -eq 0 ] || return "$rc"

    if [ "$from_menu" = "1" ] && [ -x /usr/local/bin/xm ]; then
        echo ""
        read_tty -r -p "按回车键加载新版 xm 管理控制台..." _rpause || exit 0
        exec /usr/local/bin/xm
    fi
    return 0
}

xm_shell_quote() {
    local s="${1:-}"
    s="${s//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

migrate_print_help() {
    cat << 'EOF'
用法:
  xm migrate [选项]

功能:
  读取当前节点的有效参数（UUID、XHTTP 端口与路径、直连/优选 ECH 密钥对与开关、
  Hysteria2 端口/认证密码/Salamander 混淆密码/BBR 档位/UDP 端口跳跃/独立 ECH 密钥对、
  Cloudflare Tunnel 域名/Token/已锁定回源协议/边缘 IP 协议栈/自定义优选地址列表、
  WARP 自定义接入点或端口、Xray 日志级别，以及自定义分流策略与规则 --routing-b64），
  导出一条完整可读的在线明文安装/跨机迁移命令。

选项:
  --reissue-cert   附带 --reissue-cert（默认开启：执行时先弹出证书申请菜单，签完后其余配置全自动完成）
  --keep-cert      不附带 --reissue-cert（目标机已有 /etc/xray/cert 有效证书时直接复用，无证书时再弹菜单）
  --rebench-cf     隧道协议导出为 --cf-proto auto 在目标机重新测速（默认直接保留当前已锁定的 http2/quic/default 协议）
  --no-warp-license 不在迁移命令中附带 WARP+ 许可证密钥 (--warp-license)
  --no-routing     不导出自定义分流规则（目标机使用标准默认分流）
  --oneline        输出为单行命令（默认按参数分组以 \ 换行格式化，方便阅读和手工修改）
  --raw            仅输出纯命令本身（不打印外框与说明文字，方便脚本重定向）
  -h, --help       显示本帮助信息
EOF
}

_format_migrate_cf_proto_arg() {
    local proto="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local mode="${2:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    local rebench="${3:-0}"
    if [ "$rebench" = "1" ]; then
        echo "auto"
    elif [ "$proto" = "http2" ]; then
        echo "http2"
    elif [ "$proto" = "quic" ] && [ "$mode" = "manual" ]; then
        echo "quic"
    elif [ "$proto" = "quic" ] || [ "$mode" = "manual" ]; then
        echo "default"
    else
        echo "auto"
    fi
}

export_migrate_command() {
    local reissue_cert=1 include_routing=1 include_warp_license=1 oneline=0 raw_only=0 rebench_cf=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --reissue-cert) reissue_cert=1; shift ;;
            --keep-cert) reissue_cert=0; shift ;;
            --rebench-cf) rebench_cf=1; shift ;;
            --no-warp-license) include_warp_license=0; shift ;;
            --no-routing) include_routing=0; shift ;;
            --oneline|--single-line) oneline=1; shift ;;
            --raw|-q|--quiet) raw_only=1; shift ;;
            help|-h|--help) migrate_print_help; return 0 ;;
            *)
                echo -e "${RED}❌ 未知选项: $1（运行 'xm migrate --help' 查看用法）${PLAIN}" >&2
                return 1
                ;;
        esac
    done

    if [ ! -f "$CONFIG" ]; then
        if command -v warp-cli >/dev/null 2>&1; then
            echo -e "${YELLOW}ℹ️ 当前为仅安装官方 WARP 模式（无 Xray 节点配置 ${CONFIG}）；如需在新机仅安装 WARP，请直接执行: bash <(curl -fsSL ${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}/install.sh) warp${PLAIN}" >&2
        else
            echo -e "${RED}❌ 未检测到现有部署配置文件 (${CONFIG})，无法导出迁移命令！${PLAIN}" >&2
        fi
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法解析 ${CONFIG}！${PLAIN}" >&2
        return 1
    fi

    if declare -F load_tunnel_meta >/dev/null 2>&1; then load_tunnel_meta; fi
    if declare -F load_ech_meta >/dev/null 2>&1; then load_ech_meta; fi

    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local install_url="${repo_url}/install.sh"
    local url_expr
    if [[ "$install_url" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        url_expr="$install_url"
    else
        url_expr=$(xm_shell_quote "$install_url")
    fi

    local uuid
    uuid=$(get_inbound_field "" "uuid")
    if [ -z "$uuid" ]; then
        echo -e "${RED}❌ 未能从 ${CONFIG} 中提取有效 UUID！${PLAIN}" >&2
        return 1
    fi

    local -a cmd_groups=()
    local vision_tcp=""
    local has_hy2=0 hy2_port="" hy2_auth="" hy2_obfs="" hy2_cc="" hy2_bbr_prof="" hy2_b_up="" hy2_b_down="" hy2_brutal_pair="" hy2_cc_badge="BBR:standard" hy2_hop_range="" hy2_ech_keys="" dir_ech_keys=""
    local has_opt_cf=0 has_custom_route=0 route_b64="" route_ds="AsIs" route_cnt=0

    if [ "$include_routing" -eq 1 ]; then
        local export_rt_json
        export_rt_json=$(jq -c '
            ((([(.outbounds // [])[].tag] | index("warp-v6v4-out")) != null) or (([(.outbounds // [])[].tag] | index("warp-ipv6-out")) != null) or (([(.outbounds // [])[].tag] | index("warp-out")) != null)) as $has_warp
            | (
                [{"type":"field","outboundTag":"block","ip":["geoip:private"]}]
                + (if $has_warp then [{"type":"field","outboundTag":"warp-v6v4-out","domain":["geosite:openai","geosite:google-deepmind"]}] else [] end)
                + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
              ) as $def_rules
            | (([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("auto-ipstack-"))] | length) > 0) as $had_auto_stack
            | ([(.routing.rules // [])[]
                | select(((.ruleTag // "") | startswith("auto-ipstack-")) | not)
                | ({"type":"field"} + .)
                | if (.outboundTag == "warp-out" or .outboundTag == "socks-warp") then .outboundTag = "warp-v6v4-out" else . end
              ]) as $user_rules
            | (if ($had_auto_stack and ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ([ $user_rules[] | select((.ip // null) != null and .ip != ["geoip:private"]) ] | length == 0)) then
                 "AsIs"
               else (.routing.domainStrategy // "AsIs") end) as $eff_ds
            | (if ($eff_ds == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([ $user_rules[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) ] | length == 0) then
                 $user_rules + [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
               else $user_rules end) as $norm_rules
            | if ($eff_ds != "AsIs") or ($norm_rules != $def_rules) then
                {domainStrategy: $eff_ds, rules: $norm_rules}
              else empty end
        ' "$CONFIG" 2>/dev/null || true)
        if [ -n "$export_rt_json" ]; then
            route_b64=$(printf '%s' "$export_rt_json" | base64 2>/dev/null | tr -d ' \t\r\n' || true)
            if [ -z "$route_b64" ] && command -v openssl >/dev/null 2>&1; then
                route_b64=$(printf '%s' "$export_rt_json" | openssl base64 -A 2>/dev/null | tr -d ' \t\r\n' || true)
            fi
            if [ -n "$route_b64" ]; then
                has_custom_route=1
                route_ds=$(printf '%s' "$export_rt_json" | jq -r '.domainStrategy // "AsIs"' | tr -d '\r')
                route_cnt=$(printf '%s' "$export_rt_json" | jq -r '(.rules // []) | length' | tr -d '\r')
            fi
        fi
    fi

    local cur_loglevel="error" has_wg_warp=0 has_socks_warp=0 wg_ep="" socks_port="" warp_lic="" warp_cache_path="" cf_proto_export=""
    cur_loglevel=$(jq -r '.log.loglevel // "error"' "$CONFIG" 2>/dev/null | tr -d '\r' || echo "error")
    jq -e '(.outbounds // []) | any(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1 && has_wg_warp=1
    jq -e '(.outbounds // []) | any(.tag=="socks-warp")' "$CONFIG" >/dev/null 2>&1 && has_socks_warp=1
    wg_ep=$(jq -r '([(.outbounds // [])[] | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    socks_port=$(jq -r '([(.outbounds // [])[] | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    for warp_cache_path in "${WARP_CACHE_FILE:-}" "$(_xm_etc_dir)/warp-tunnel.json" "/etc/xray/warp-tunnel.json"; do
        if [ -n "$warp_cache_path" ] && [ -f "$warp_cache_path" ]; then
            warp_lic=$(jq -r '.license_key // empty' "$warp_cache_path" 2>/dev/null | tr -d '\r' || true)
            if [ -z "$wg_ep" ] && [ "$has_wg_warp" -eq 1 ]; then
                wg_ep=$(jq -r '.endpoint // empty' "$warp_cache_path" 2>/dev/null | tr -d '\r' || true)
            fi
            break
        fi
    done
    if [ -z "$warp_lic" ]; then
        local _clic_path=""
        for _clic_path in "${WARP_CLIENT_LICENSE_FILE:-}" "$(_xm_etc_dir)/.warp_client_license" "/etc/xray/.warp_client_license"; do
            if [ -n "$_clic_path" ] && [ -f "$_clic_path" ]; then
                warp_lic=$(head -n1 "$_clic_path" 2>/dev/null | tr -d ' \t\r\n"'\''' || true)
                [ -n "$warp_lic" ] && break
            fi
        done
    fi

    if [ "$TUNNEL_MODE" = "1" ]; then
        local local_port path_xt
        local_port=$(get_inbound_field "xhttp-tunnel-in" "port")
        [ -z "$local_port" ] && local_port="${CF_LOCAL_PORT:-8080}"
        path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
        [ -z "$path_xt" ] && path_xt="/${uuid}-xc"
        cf_proto_export=$(_format_migrate_cf_proto_arg "$CF_TUNNEL_PROTOCOL" "$CF_TUNNEL_PROTO_MODE" "$rebench_cf")

        cmd_groups+=("bash <(curl -fsSL ${url_expr}) tunnel")
        cmd_groups+=("--uuid $(xm_shell_quote "$uuid")")
        if is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN"; then
            cmd_groups+=("--cf-domain $(xm_shell_quote "$CF_TUNNEL_DOMAIN") --cf-port ${local_port} --path-xt $(xm_shell_quote "$path_xt")")
        elif [ -n "$CF_TUNNEL_DOMAIN" ]; then
            echo -e "${YELLOW}⚠️ 当前隧道域名 (${CF_TUNNEL_DOMAIN}) 格式无效，导出命令已跳过 --cf-domain。${PLAIN}" >&2
        fi
        [ -n "$TUNNEL_TOKEN" ] && cmd_groups+=("--cf-token $(xm_shell_quote "$TUNNEL_TOKEN")")
        cmd_groups+=("--cf-proto ${cf_proto_export}")
        if [ "${CF_TUNNEL_IP_VERSION:-auto}" = "4" ] || [ "${CF_TUNNEL_IP_VERSION:-auto}" = "6" ]; then
            cmd_groups+=("--cf-ip-version ${CF_TUNNEL_IP_VERSION}")
        fi
        if [ -n "${CF_CDN_ENDPOINTS:-}" ]; then
            cmd_groups+=("--cf-cdn $(xm_shell_quote "$CF_CDN_ENDPOINTS")")
        fi
        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cmd_groups+=("--ech-cdn $(xm_shell_quote "$CF_ECH_CONFIG")")
        else
            cmd_groups+=("--ech-cdn off")
        fi
        if [ -n "$wg_ep" ] && [ "$wg_ep" != "162.159.192.1:2408" ] && [ "$wg_ep" != "[2606:4700:d0::a29f:c001]:2408" ]; then
            cmd_groups+=("--warp-endpoint $(xm_shell_quote "$wg_ep")")
        fi
        if [ "$include_warp_license" -eq 1 ] && [ -n "$warp_lic" ]; then
            cmd_groups+=("--warp-license $(xm_shell_quote "$warp_lic")")
        fi
    else
        local port_xc path_xc port_h3 path_h3 hy2_json has_xt_inb=0
        port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")
        [ -z "$port_xc" ] && port_xc="443"
        path_xc=$(get_inbound_field "xhttp-cdn-443-in" "path")
        [ -z "$path_xc" ] && path_xc="/${uuid}-xc"

        port_h3=$(get_inbound_field "xhttp-h3-in" "port")
        [ -z "$port_h3" ] && port_h3="8443"
        path_h3=$(get_inbound_field "xhttp-h3-in" "path")
        [ -z "$path_h3" ] && path_h3="/${uuid}-xu"

        jq -e '(.inbounds // []) | any(.tag == "xhttp-tunnel-in")' "$CONFIG" >/dev/null 2>&1 && has_xt_inb=1

        if declare -F ech_get_inbound_keys >/dev/null 2>&1; then
            dir_ech_keys=$(ech_get_inbound_keys "xhttp-cdn-443-in")
            [ -z "$dir_ech_keys" ] && dir_ech_keys=$(ech_get_inbound_keys "xhttp-direct-in")
            [ -z "$dir_ech_keys" ] && dir_ech_keys=$(ech_get_inbound_keys "xhttp-h3-in")
        else
            dir_ech_keys=$(jq -r '([(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in" or .tag=="xhttp-direct-in" or .tag=="xhttp-h3-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
        fi

        hy2_json=$(jq -c '(.inbounds // [])[] | select(.tag=="hysteria2-in")' "$CONFIG" 2>/dev/null | tr -d '\r' | head -n1 || true)
        if [ -n "$hy2_json" ]; then
            has_hy2=1
            hy2_port=$(printf '%s' "$hy2_json" | jq -r '.port // empty' | tr -d '\r')
            hy2_auth=$(printf '%s' "$hy2_json" | jq -r '.settings.clients[0].auth // .settings.users[0].auth // empty' | tr -d '\r')
            hy2_obfs=$(printf '%s' "$hy2_json" | jq -r '(.streamSettings.finalmask.udp // [])[]? | select(.type=="salamander") | .settings.password // empty' | tr -d '\r' | head -n1)
            hy2_cc=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.congestion // empty' | tr -d '\r')
            hy2_bbr_prof=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.bbrProfile // empty' | tr -d '\r')
            hy2_b_up=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalUp // empty' | grep -oE '[0-9]+' | head -n1 || true)
            hy2_b_down=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.finalmask.quicParams.brutalDown // empty' | grep -oE '[0-9]+' | head -n1 || true)
            if [ "$hy2_cc" = "reno" ]; then
                hy2_cc_badge="Reno"
            elif [ "$hy2_cc" != "bbr" ] && [ -n "$hy2_b_up" ] && [ -n "$hy2_b_down" ]; then
                hy2_brutal_pair="${hy2_b_up}/${hy2_b_down}"
                hy2_cc_badge="Brutal:${hy2_brutal_pair}M"
            elif [[ "$hy2_bbr_prof" =~ ^(conservative|aggressive)$ ]]; then
                hy2_cc_badge="BBR:${hy2_bbr_prof}"
            else
                hy2_cc_badge="BBR:standard"
            fi
            hy2_ech_keys=$(printf '%s' "$hy2_json" | jq -r '.streamSettings.tlsSettings.echServerKeys // empty' | tr -d '\r')
            if declare -F hy2_load_hop_meta >/dev/null 2>&1; then
                hy2_load_hop_meta
                [ "${HY2_HOP_ENABLED:-0}" = "1" ] && [ -n "${HY2_HOP_RANGE:-}" ] && hy2_hop_range="$HY2_HOP_RANGE"
            else
                local _hc_mig="${HY2_HOP_CONF:-$(_xm_etc_dir)/hy2_hop.conf}"
                if [ -f "$_hc_mig" ] && grep -qE '^HY2_HOP_ENABLED=["'\'']?1' "$_hc_mig" 2>/dev/null; then
                    hy2_hop_range=$(grep -E '^HY2_HOP_RANGE=' "$_hc_mig" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
                fi
            fi
        fi

        cmd_groups+=("bash <(curl -fsSL ${url_expr}) all")
        [ "$reissue_cert" -eq 1 ] && cmd_groups+=("--reissue-cert")
        cmd_groups+=("--uuid $(xm_shell_quote "$uuid")")
        cmd_groups+=("--port-xc ${port_xc} --path-xc $(xm_shell_quote "$path_xc")")
        cmd_groups+=("--port-h3 ${port_h3} --path-h3 $(xm_shell_quote "$path_h3")")
        vision_tcp=$(jq -r '.inbounds[]? | select(.tag=="vision-in") | .port' "$CONFIG" | tr -d '\r')
        if [ -n "$vision_tcp" ]; then
            [[ "$vision_tcp" =~ ^[1-9][0-9]{0,4}$ ]] && (( vision_tcp <= 65535 )) || return 1
            cmd_groups+=("--vision --vision-port ${vision_tcp}")
        fi

        if [ -n "$dir_ech_keys" ] && [ "$DIRECT_ECH_DISABLED" != "1" ]; then
            cmd_groups+=("--ech-keys $(xm_shell_quote "$dir_ech_keys")")
        else
            cmd_groups+=("--ech-direct off")
        fi

        if [ "$CF_ECH_ENABLED" = "1" ] && [ -n "$CF_ECH_CONFIG" ]; then
            cmd_groups+=("--ech-cdn $(xm_shell_quote "$CF_ECH_CONFIG")")
        else
            cmd_groups+=("--ech-cdn off")
        fi

        if [ "$has_hy2" -eq 1 ]; then
            cmd_groups+=("--hy2 --hy2-port ${hy2_port} --hy2-auth $(xm_shell_quote "$hy2_auth")")
            if [ -n "$hy2_obfs" ]; then
                cmd_groups+=("--hy2-obfs $(xm_shell_quote "$hy2_obfs")")
            else
                cmd_groups+=("--hy2-no-obfs")
            fi
            if [ "$hy2_cc" = "reno" ]; then
                cmd_groups+=("--hy2-reno")
            elif [ -n "$hy2_brutal_pair" ]; then
                cmd_groups+=("--hy2-brutal $(xm_shell_quote "$hy2_brutal_pair")")
            elif [[ "$hy2_bbr_prof" =~ ^(conservative|aggressive)$ ]]; then
                cmd_groups+=("--hy2-bbr-profile ${hy2_bbr_prof}")
            else
                cmd_groups+=("--hy2-bbr")
            fi
            if [ -n "$hy2_hop_range" ]; then
                cmd_groups+=("--hy2-hop $(xm_shell_quote "$hy2_hop_range")")
            else
                cmd_groups+=("--hy2-no-hop")
            fi
            if [ -n "$hy2_ech_keys" ] && [ "$HY2_ECH_DISABLED" != "1" ]; then
                cmd_groups+=("--hy2-ech-keys $(xm_shell_quote "$hy2_ech_keys")")
            else
                cmd_groups+=("--hy2-ech off")
            fi
        fi

        if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt_inb" -eq 1 ]; then
            if is_valid_cf_tunnel_domain "$CF_TUNNEL_DOMAIN" && [ -n "$TUNNEL_TOKEN" ]; then
                local opt_port opt_path_xt
                opt_port=$(get_inbound_field "xhttp-tunnel-in" "port")
                [ -z "$opt_port" ] && opt_port="${CF_LOCAL_PORT:-8080}"
                opt_path_xt=$(get_inbound_field "xhttp-tunnel-in" "path")
                [ -z "$opt_path_xt" ] && opt_path_xt="/${uuid}-xt"
                cf_proto_export=$(_format_migrate_cf_proto_arg "$CF_TUNNEL_PROTOCOL" "$CF_TUNNEL_PROTO_MODE" "$rebench_cf")
                has_opt_cf=1
                cmd_groups+=("--cf-domain $(xm_shell_quote "$CF_TUNNEL_DOMAIN") --cf-port ${opt_port} --path-xt $(xm_shell_quote "$opt_path_xt")")
                cmd_groups+=("--cf-token $(xm_shell_quote "$TUNNEL_TOKEN")")
                cmd_groups+=("--cf-proto ${cf_proto_export}")
                if [ "${CF_TUNNEL_IP_VERSION:-auto}" = "4" ] || [ "${CF_TUNNEL_IP_VERSION:-auto}" = "6" ]; then
                    cmd_groups+=("--cf-ip-version ${CF_TUNNEL_IP_VERSION}")
                fi
                if [ -n "${CF_CDN_ENDPOINTS:-}" ]; then
                    cmd_groups+=("--cf-cdn $(xm_shell_quote "$CF_CDN_ENDPOINTS")")
                fi
            else
                echo -e "${YELLOW}⚠️ 检测到附加隧道配置但缺少合法绑定域名或 Token，导出命令已跳过附加隧道参数。${PLAIN}" >&2
            fi
        fi

        if [ "$has_wg_warp" -eq 1 ]; then
            cmd_groups+=("--warp-mode wg")
            if [ -n "$wg_ep" ] && [ "$wg_ep" != "162.159.192.1:2408" ] && [ "$wg_ep" != "[2606:4700:d0::a29f:c001]:2408" ]; then
                cmd_groups+=("--warp-endpoint $(xm_shell_quote "$wg_ep")")
            fi
        elif [ "$has_socks_warp" -eq 1 ]; then
            cmd_groups+=("--warp-mode client")
            if [ -n "$socks_port" ] && [ "$socks_port" != "40000" ]; then
                cmd_groups+=("--warp-port ${socks_port}")
            fi
        fi
        if [ "$include_warp_license" -eq 1 ] && [ -n "$warp_lic" ]; then
            cmd_groups+=("--warp-license $(xm_shell_quote "$warp_lic")")
        fi
    fi

    if [ -n "$cur_loglevel" ] && [ "$cur_loglevel" != "error" ]; then
        cmd_groups+=("--loglevel ${cur_loglevel}")
    fi

    if [ "$has_custom_route" -eq 1 ] && [ -n "$route_b64" ]; then
        cmd_groups+=("--routing-b64 $(xm_shell_quote "$route_b64")")
    fi

    local formatted="" idx total="${#cmd_groups[@]}"
    if [ "$oneline" -eq 1 ]; then
        formatted="${cmd_groups[0]}"
        for ((idx = 1; idx < total; idx++)); do
            formatted+=" ${cmd_groups[$idx]}"
        done
    else
        formatted="${cmd_groups[0]}"
        for ((idx = 1; idx < total; idx++)); do
            formatted+=" \\"$'\n'"  ${cmd_groups[$idx]}"
        done
    fi

    if [ "$raw_only" -eq 1 ]; then
        printf '%s\n' "$formatted"
        return 0
    fi

    local masked_lic=""
    if [ "$include_warp_license" -eq 1 ] && [ -n "$warp_lic" ]; then
        if [ "${#warp_lic}" -gt 8 ]; then
            masked_lic="${warp_lic:0:4}-****-${warp_lic: -4}"
        else
            masked_lic="****"
        fi
    fi

    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}          跨机迁移 / 明文带参重新安装 一键命令导出                  ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "  节点 UUID    : ${CYAN}${uuid}${PLAIN}"
    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "  导出模式     : ${CYAN}容器/NAT 穿透模式 (tunnel | 协议导出: --cf-proto ${cf_proto_export} | 边缘IP: ${CF_TUNNEL_IP_VERSION:-auto})${PLAIN}"
        [ -n "${CF_CDN_ENDPOINTS:-}" ] && echo -e "  优选地址列表 : ${GREEN}${CF_CDN_ENDPOINTS}${PLAIN}"
        [ -n "$wg_ep" ] && [ "$wg_ep" != "162.159.192.1:2408" ] && [ "$wg_ep" != "[2606:4700:d0::a29f:c001]:2408" ] && echo -e "  WARP 接入点  : ${GREEN}${wg_ep}${PLAIN}"
        [ -n "$masked_lic" ] && echo -e "  WARP+ 许可证 : ${GREEN}已包含 (${masked_lic})${PLAIN}"
    else
        echo -e "  证书策略     : $([ "$reissue_cert" -eq 1 ] && echo "${YELLOW}重新申请证书 (--reissue-cert: 弹出证书菜单，签完自动完成后续安装)${PLAIN}" || echo "${GREEN}优先复用现有证书 (--keep-cert)${PLAIN}")"
        [ -z "$vision_tcp" ] || echo "  Vision TCP    : $vision_tcp"
        echo -e "  XHTTP 端口   : ${CYAN}TCP/CDN=${port_xc}, H3/UDP=${port_h3}${PLAIN}"
        echo -e "  TLS ECH 密钥 : $([ -n "$dir_ech_keys" ] && [ "$DIRECT_ECH_DISABLED" != "1" ] && echo "${GREEN}已原样保留直连密钥对${PLAIN}" || echo "${YELLOW}直连已关闭${PLAIN}") | 优选: $([ "$CF_ECH_ENABLED" = "1" ] && echo "${GREEN}开启${PLAIN}" || echo "${YELLOW}关闭${PLAIN}")"
        if [ "$has_hy2" -eq 1 ]; then
            echo -e "  Hysteria2    : ${GREEN}已包含 (${hy2_port}/udp | ${hy2_cc_badge} | $([ -n "$hy2_hop_range" ] && echo "跳跃:${hy2_hop_range}" || echo '无跳跃') | $([ -n "$hy2_obfs" ] && echo 'Salamander混淆保持' || echo '无混淆') | $([ -n "$hy2_ech_keys" ] && [ "$HY2_ECH_DISABLED" != "1" ] && echo '独立ECH密钥保持' || echo 'ECH关闭'))${PLAIN}"
        else
            echo -e "  Hysteria2    : ${CYAN}当前未启用${PLAIN}"
        fi
        if [ "$has_opt_cf" -eq 1 ]; then
            echo -e "  附加隧道     : ${GREEN}已包含 Cloudflare Tunnel (${CF_TUNNEL_DOMAIN} | --cf-proto ${cf_proto_export} | 边缘IP: ${CF_TUNNEL_IP_VERSION:-auto})${PLAIN}"
            [ -n "${CF_CDN_ENDPOINTS:-}" ] && echo -e "  优选地址列表 : ${GREEN}${CF_CDN_ENDPOINTS}${PLAIN}"
        fi
        if [ "$has_wg_warp" -eq 1 ]; then
            echo -e "  WARP 引擎    : ${GREEN}Xray 内置用户态 WireGuard (--warp-mode wg${wg_ep:+ | Endpoint: ${wg_ep}})${PLAIN}"
        else
            echo -e "  WARP 引擎    : ${CYAN}官方 warp-cli (SOCKS5 127.0.0.1:${socks_port:-40000})${PLAIN}"
        fi
        [ -n "$masked_lic" ] && echo -e "  WARP+ 许可证 : ${GREEN}已包含 (${masked_lic})${PLAIN}"
    fi
    [ -n "$cur_loglevel" ] && [ "$cur_loglevel" != "error" ] && echo -e "  日志级别     : ${GREEN}${cur_loglevel}${PLAIN}"
    if [ "$include_routing" -eq 0 ]; then
        echo -e "  分流规则     : ${YELLOW}已按 --no-routing 跳过导出 (目标机将使用默认标准分流)${PLAIN}"
    elif [ "$has_custom_route" -eq 1 ]; then
        echo -e "  分流规则     : ${GREEN}已包含自定义分流 (domainStrategy=${route_ds}, 共 ${route_cnt} 条规则 -> --routing-b64)${PLAIN}"
    else
        echo -e "  分流规则     : ${CYAN}默认标准分流 (目标机自动初始化)${PLAIN}"
    fi
    echo -e "  协议栈适配   : ${GREEN}自动兼容跨协议栈迁机 (纯IPv4 ↔ 纯IPv6 ↔ 双栈自动探测并补齐单栈 WARP 兜底)${PLAIN}"
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "${CYAN}📋 复制以下完整明文命令到新服务器（或重装后的本机）直接粘贴执行：${PLAIN}\n"
    printf '%s\n' "$formatted"
    echo ""
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "${YELLOW}💡 提示：命令含密钥与密码，请勿公开分享；若目标机已有有效证书不想重签，可删掉 --reissue-cert（或执行 xm migrate --keep-cert）。${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
}

_system_is_bare_ip_literal() {
    local h="${1:-}"
    h="${h#[}"
    h="${h%]}"
    [ -n "$h" ] || return 1
    if [[ "$h" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        return 0
    fi
    [[ "$h" == *:* ]]
}

_system_cert_has_dns_san() {
    local cert_file="${1:-}"
    [ -n "$cert_file" ] && [ -f "$cert_file" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1

    local san_ext="" dns_tokens="" token="" dval="" has_ip=0 has_dns=0
    san_ext=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null | tr '\r\n' ' ' || true)
    if ! printf '%s\n' "$san_ext" | grep -qiE 'Subject Alternative Name|DNS:|IP Address:|IP:'; then
        san_ext=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; print}' | tr '\r\n' ' ' || true)
    fi
    if printf '%s\n' "$san_ext" | grep -qiE 'Subject Alternative Name|DNS:|IP Address:|IP:'; then
        if printf '%s\n' "$san_ext" | grep -qiE 'IP Address:|(^|[[:space:],])IP:'; then
            has_ip=1
        fi
        dns_tokens=$(printf '%s\n' "$san_ext" | grep -oE 'DNS:[^,[:space:]]+' || true)
        while IFS= read -r token; do
            [ -n "$token" ] || continue
            dval="${token#DNS:}"
            dval="${dval//[[:space:],]/}"
            if [ -n "$dval" ] && ! _system_is_bare_ip_literal "$dval"; then
                has_dns=1
                break
            fi
        done <<< "$dns_tokens"

        if [ "$has_ip" -eq 1 ]; then
            local _iss="" _sub=""
            _iss=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//' | tr -d ' \t\r\n' || true)
            _sub=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' | tr -d ' \t\r\n' || true)
            if [ -z "$_iss" ] || [ "$_iss" = "$_sub" ]; then
                return 1
            fi
        fi
        [ "$has_dns" -eq 1 ] && return 0
        return 1
    fi

    local subj="" cn=""
    subj=$(openssl x509 -in "$cert_file" -noout -subject -nameopt RFC2253 2>/dev/null || openssl x509 -in "$cert_file" -noout -subject 2>/dev/null || true)
    cn=$(printf '%s\n' "$subj" | sed 's/^subject=[[:space:]]*//' | sed -nE 's/.*(^|[,/[:space:]])CN[[:space:]]*=[[:space:]]*([^,/\r\n]+).*/\2/p' | head -n1 | tr -d ' \t\r\n"'\''' || true)
    if [ -n "$cn" ] && ! _system_is_bare_ip_literal "$cn"; then
        return 0
    fi
    return 1
}

_system_is_cert_key_usable() {
    local cert_f="$1" key_f="$2" min_sec="${3:-0}"
    [ -n "$cert_f" ] && [ -s "$cert_f" ] && [ -n "$key_f" ] && [ -s "$key_f" ] || return 1
    [[ "$min_sec" =~ ^[0-9]+$ ]] || min_sec=0
    command -v openssl >/dev/null 2>&1 || return 0
    openssl x509 -in "$cert_f" -noout -checkend "$min_sec" >/dev/null 2>&1 || return 1
    _doctor_check_cert_key_match "$cert_f" "$key_f"
}

_system_ensure_cert_renew_timer() {
    local unit_dir="${1:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}}"
    local resolved_acme="${2:-}"
    if [ -z "$resolved_acme" ] && declare -F _doctor_resolve_acme_bin >/dev/null 2>&1; then
        resolved_acme=$(_doctor_resolve_acme_bin 2>/dev/null || true)
    fi
    local acme_bin="${resolved_acme:-${ACME_BIN:-${ACME_HOME:-/root/.acme.sh}/acme.sh}}"
    local acme_home="${ACME_HOME:-$(dirname "$acme_bin")}"
    if is_systemd || [ -n "${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ] || [ "$#" -ge 1 ]; then
        mkdir -p "$unit_dir" 2>/dev/null || return 1
        local svc_p="${unit_dir%/}/xray-cert-renew.service"
        local tmr_p="${unit_dir%/}/xray-cert-renew.timer"
        cat > "$svc_p" << EOF
[Unit]
Description=Xray SSL and Short-Lived IP Certificate Auto-Renewal (acme.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ -x "${acme_bin}" ] && "${acme_bin}" --cron --home "${acme_home}" >/dev/null 2>&1 || true'
EOF
        cat > "$tmr_p" << 'EOF'
[Unit]
Description=6-Hour Renewal Timer for Xray SSL and Short-Lived IP Certificates

[Timer]
OnCalendar=*-*-* 00/6:15:00
RandomizedDelaySec=900
Persistent=true
Unit=xray-cert-renew.service

[Install]
WantedBy=timers.target
EOF
        chmod 644 "$svc_p" "$tmr_p" 2>/dev/null || true
        if command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl enable --now xray-cert-renew.timer >/dev/null 2>&1 || \
                systemctl enable xray-cert-renew.timer >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if command -v crontab >/dev/null 2>&1 && [ -x "$acme_bin" ]; then
        local cur_c="" c_line="15 */6 * * * \"${acme_bin}\" --cron --home \"${acme_home}\" > /dev/null 2>&1 # xray-cert-renew"
        cur_c=$(crontab -l 2>/dev/null | grep -vF '# xray-cert-renew' || true)
        if [ -n "$cur_c" ]; then
            printf '%s\n%s\n' "$cur_c" "$c_line" | crontab - 2>/dev/null || true
        else
            printf '%s\n' "$c_line" | crontab - 2>/dev/null || true
        fi
    fi
    return 0
}

cert_show_status() {
    local active_cert="" active_key="" etc_dir
    etc_dir=$(_xm_etc_dir)
    if [ -f "$CONFIG" ] && declare -F get_inbound_field >/dev/null 2>&1; then
        active_cert=$(get_inbound_field "xhttp-cdn-443-in" "cert" 2>/dev/null || true)
    fi
    [ -z "$active_cert" ] && [ -f "${etc_dir}/cert/cert.crt" ] && active_cert="${etc_dir}/cert/cert.crt"
    [ -z "$active_cert" ] && [ -f "/etc/xray/cert/cert.crt" ] && active_cert="/etc/xray/cert/cert.crt"
    active_key=$(_doctor_resolve_key_file "$active_cert")

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}              SSL 证书状态检查                    ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -n "$active_cert" ] && [ -f "$active_cert" ]; then
        local subj_str san_str s_raw e_raw s_ep="" e_ep="" now_ep=0 is_short=0 exp_badge="" match_badge="" sni_badge=""
        subj_str=$(openssl x509 -in "$active_cert" -noout -subject 2>/dev/null || echo '未知')
        san_str=$(openssl x509 -in "$active_cert" -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ' | sed 's/X509v3 Subject Alternative Name://; s/No extensions in certificate/无 SAN 扩展/' || true)
        s_raw=$(openssl x509 -in "$active_cert" -noout -startdate 2>/dev/null | cut -d= -f2 || true)
        e_raw=$(openssl x509 -in "$active_cert" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
        now_ep=$(date +%s 2>/dev/null || echo 0)
        s_ep=$(_doctor_asn1_date_to_epoch "$s_raw" || true)
        e_ep=$(_doctor_asn1_date_to_epoch "$e_raw" || true)
        if [ -n "$s_ep" ] && [ -n "$e_ep" ] && [ $((e_ep - s_ep)) -le 864000 ]; then
            is_short=1
        elif ! _system_cert_has_dns_san "$active_cert"; then
            is_short=1
        fi

        if ! openssl x509 -in "$active_cert" -noout -checkend 0 >/dev/null 2>&1; then
            exp_badge="${RED}${e_raw:-未知} (❌ 已过期 EXPIRED)${PLAIN}"
        elif [ -n "$e_ep" ] && [ "$now_ep" -gt 0 ]; then
            local rem=$((e_ep - now_ep))
            local d=$((rem / 86400)) h=$(( (rem % 86400) / 3600 ))
            if { [ "$is_short" -eq 1 ] && [ "$rem" -lt 172800 ]; } || { [ "$is_short" -eq 0 ] && [ "$rem" -lt 1209600 ]; }; then
                exp_badge="${YELLOW}${e_raw} (⚠️ 仅剩 ${d} 天 ${h} 小时，即将到期)${PLAIN}"
            else
                exp_badge="${GREEN}${e_raw} (剩余 ${d} 天 ${h} 小时)${PLAIN}"
            fi
        else
            exp_badge="${GREEN}${e_raw:-未知}${PLAIN}"
        fi

        if [ -n "$active_key" ] && [ -f "$active_key" ]; then
            if _doctor_check_cert_key_match "$active_cert" "$active_key"; then
                match_badge="${GREEN}✅ 匹配 (${active_key})${PLAIN}"
            else
                match_badge="${RED}❌ 公私钥不匹配 (${active_key})${PLAIN}"
            fi
        else
            match_badge="${YELLOW}⚠️ 未找到私钥文件${PLAIN}"
        fi

        if _system_cert_has_dns_san "$active_cert"; then
            sni_badge="${GREEN}域名证书 (rejectUnknownSni=true 防扫描保护)${PLAIN}"
        else
            sni_badge="${CYAN}裸 IP 短期证书 (rejectUnknownSni=false 直连兼容)${PLAIN}"
        fi

        local timer_badge="${YELLOW}未配置${PLAIN}"
        local u_dir="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}"
        local acme_bin_st=""
        acme_bin_st=$(_doctor_resolve_acme_bin "$active_cert" 2>/dev/null || true)
        if is_systemd && systemctl is-active --quiet xray-cert-renew.timer 2>/dev/null; then
            timer_badge="${GREEN}xray-cert-renew.timer 运行中 (每 6 小时自动巡检)${PLAIN}"
        elif [ -f "${u_dir%/}/xray-cert-renew.timer" ]; then
            timer_badge="${CYAN}xray-cert-renew.timer 已部署${PLAIN}"
        elif _doctor_has_active_acme_cron "$acme_bin_st"; then
            timer_badge="${GREEN}cron 定时续期已配置${PLAIN}"
        fi

        echo -e "  当前证书路径 : ${CYAN}${active_cert}${PLAIN}"
        echo -e "  证书类型模式 : ${sni_badge}"
        echo -e "  公私钥校验   : ${match_badge}"
        echo -e "  证书主题     : ${subj_str}"
        echo -e "  SAN 扩展域名 : ${san_str}"
        echo -e "  过期时间     : ${exp_badge}"
        echo -e "  自动续期守护 : ${timer_badge}"
    else
        echo -e "  ${YELLOW}⚠️ 当前未检测到已安装证书。${PLAIN}"
    fi
    local acme_bin=""
    acme_bin=$(_doctor_resolve_acme_bin "${active_cert:-}" 2>/dev/null || true)
    [ -z "$acme_bin" ] && acme_bin="${ACME_BIN:-/root/.acme.sh/acme.sh}"
    if [ -x "$acme_bin" ]; then
        echo -e "\n${CYAN}>>> acme.sh 托管列表 ($(dirname "$acme_bin"))：${PLAIN}"
        "$acme_bin" --home "$(dirname "$acme_bin")" --list 2>/dev/null || "$acme_bin" --list
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

cert_apply_to_config() { xm_config_locked cert_apply_to_config_locked "$@"; }

cert_apply_to_config_locked() {
    local etc_dir only_warp_mode=0 _x_unit_chk="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}/xray.service"
    etc_dir=$(_xm_etc_dir)
    if [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1 && \
       [ ! -f "$_x_unit_chk" ] && [ ! -f "/etc/init.d/xray" ] && [ ! -f "$TUNNEL_CONF" ]; then
        only_warp_mode=1
    fi
    local new_cert="${1:-${etc_dir}/cert/cert.crt}"
    local new_key="${2:-${etc_dir}/cert/private.key}"
    local no_reload="${3:-0}"
    [ ! -f "$new_cert" ] && [ -z "${1:-}" ] && [ -f "/etc/xray/cert/cert.crt" ] && new_cert="/etc/xray/cert/cert.crt"
    [ ! -f "$new_key" ] && [ -z "${2:-}" ] && [ -f "/etc/xray/cert/private.key" ] && new_key="/etc/xray/cert/private.key"

    if declare -F load_tunnel_meta >/dev/null 2>&1; then
        load_tunnel_meta
    fi
    [ "${TUNNEL_MODE:-0}" = "1" ] && return 0
    [ -f "$CONFIG" ] && [ -f "$new_cert" ] && [ -f "$new_key" ] || return 1

    if ! _system_is_cert_key_usable "$new_cert" "$new_key" 0; then
        echo -e "${RED}❌ 拒绝应用证书 (${new_cert})：证书已过期、格式损坏或与私钥不匹配！${PLAIN}" >&2
        return 1
    fi

    local has_dns_san="false"
    if _system_cert_has_dns_san "$new_cert"; then
        has_dns_san="true"
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if command -v jq >/dev/null 2>&1; then
        if jq --arg c "$new_cert" --arg k "$new_key" --argjson has_dns "$has_dns_san" '
            .inbounds |= map(
                if ((.streamSettings.security // "") == "tls") or ((.streamSettings.tlsSettings.certificates? | length) > 0) then
                    (if (.streamSettings.tlsSettings.certificates? | length) > 0 then
                        .streamSettings.tlsSettings.certificates[0].certificateFile = $c
                        | .streamSettings.tlsSettings.certificates[0].keyFile = $k
                     else . end)
                    | (if (.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in" or .tag == "xhttp-h3-in" or .tag == "hysteria2-in" or ((.streamSettings.security // "") == "tls")) then
                        .streamSettings.tlsSettings.rejectUnknownSni = $has_dns
                        | .streamSettings.tlsSettings.minVersion = (if (.tag == "xhttp-h3-in" or .tag == "hysteria2-in" or ((.streamSettings.tlsSettings.alpn // []) == ["h3"])) then "1.3" else (.streamSettings.tlsSettings.minVersion // "1.2") end)
                       else . end)
                else . end
            )
        ' "$CONFIG" > "$tmp_cfg" 2>/dev/null && \
           { [ ! -x "${XRAY_BIN:-}" ] || XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; }; then
            xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
            rm -rf "$tmp_dir"
            if [ "$no_reload" != "1" ]; then
                declare -F show_info >/dev/null 2>&1 && show_info
            fi
            return 0
        fi
    fi
    rm -rf "$tmp_dir"
    return 1
}

_cert_run_subcommand() {
    local sub="$1" repo_url="$2"
    case "$sub" in
        status)
            cert_show_status
            ;;
        renew)
            local _r_cert="" acme_bin=""
            _r_cert=$(_doctor_resolve_cert_file 2>/dev/null || true)
            acme_bin=$(_doctor_resolve_acme_bin "$_r_cert" 2>/dev/null || true)
            [ -z "$acme_bin" ] && acme_bin="${ACME_BIN:-/root/.acme.sh/acme.sh}"
            if [ ! -x "$acme_bin" ]; then
                echo -e "${RED}❌ 未检测到 acme.sh，请先使用 xm cert issue 申请证书！${PLAIN}"
                return 1
            fi
            _system_ensure_cert_renew_timer "" "$acme_bin" >/dev/null 2>&1 || true
            "$acme_bin" --cron --home "$(dirname "$acme_bin")" --force || "$acme_bin" --cron --force || return 1
            if { is_systemd && systemctl is-active --quiet xray 2>/dev/null; } || { declare -F is_proc_alive >/dev/null 2>&1 && is_proc_alive xray; }; then
                declare -F restart_xray_only >/dev/null 2>&1 && restart_xray_only
            fi
            ;;
        issue|standalone|dns|ip)
            local cached_lib="${XM_LIB_DIR:-/usr/local/lib/xm}"
            local self_dir="${_XM_SELF_REAL_DIR:-}"
            local cert_runner="" tmp_dir="" rc=0
            if [ -f "${cached_lib}/install_cert.sh" ] && [ -f "${cached_lib}/common.sh" ]; then
                cert_runner="${cached_lib}/install_cert.sh"
            elif [ -n "$self_dir" ] && [ -f "${self_dir}/install_cert.sh" ] && [ -f "${self_dir}/common.sh" ]; then
                cert_runner="${self_dir}/install_cert.sh"
            else
                local _cb="?_ts=$(date +%s)"
                tmp_dir=$(mktemp -d)
                if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/common.sh${_cb}" -o "${tmp_dir}/common.sh" || \
                   ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/install_cert.sh${_cb}" -o "${tmp_dir}/install_cert.sh"; then
                    rm -rf "$tmp_dir"
                    echo -e "${RED}❌ 下载证书申请模块失败！${PLAIN}"
                    return 1
                fi
                chmod +x "${tmp_dir}/install_cert.sh"
                cert_runner="${tmp_dir}/install_cert.sh"
            fi
            bash "$cert_runner" "$sub" || rc=$?
            [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
            if [ "$rc" -eq 0 ]; then cert_apply_to_config || return 1; fi
            return "$rc"
            ;;
        *)
            echo "用法: xm cert [status|issue|renew]"
            return 1
            ;;
    esac
}

manage_cert() {
    local sub="${1:-}" _arg
    for _arg in "$@"; do
        case "$_arg" in
            help|-h|--help)
                echo "用法: xm cert [status|issue|renew]"
                return 0
                ;;
        esac
    done
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    load_tunnel_meta

    if [ "$TUNNEL_MODE" = "1" ]; then
        echo -e "${YELLOW}💡 当前处于容器/NAT 穿透模式 (Cloudflare Tunnel)：公网 TLS 由 Cloudflare 边缘自动托管，本地回环 (127.0.0.1:${CF_LOCAL_PORT:-8080}) 无需配置 SSL 证书。${PLAIN}"
        if [ "$sub" = "status" ]; then
            cert_show_status
            return 0
        fi
        local _tun_cert_ans=""
        read_tty -r -p "是否仍要单独调用 acme.sh 申请/管理证书文件至 /etc/xray/cert（不会改动当前隧道配置）？[y/N]: " _tun_cert_ans || return 0
        if [[ "$_tun_cert_ans" != "y" && "$_tun_cert_ans" != "Y" ]]; then
            return 0
        fi
    fi

    if [ -z "$sub" ]; then
        while true; do
            echo ""
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}           SSL 证书管理 (官方 acme.sh)            ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 查看当前证书状态与到期时间 (status)"
            echo -e " ${GREEN}2.${PLAIN} 申请 / 更换 SSL 证书并自动应用 (issue)"
            echo -e " ${GREEN}3.${PLAIN} 立即检查/强制续期托管证书 (renew)"
            echo -e " ${YELLOW}0.${PLAIN} 返回主菜单"
            echo -e "${BLUE}==================================================${PLAIN}"
            local c=""
            read_tty -r -p "请输入选项 [0-3]: " c || return 0
            c=$(printf '%s' "$c" | tr -d ' \t\r\n')
            case "$c" in
                1) _cert_run_subcommand "status" "$repo_url" || true ;;
                2) _cert_run_subcommand "issue" "$repo_url" || true ;;
                3) _cert_run_subcommand "renew" "$repo_url" || true ;;
                0|"") return 0 ;;
                *) echo -e "${RED}❌ 输入无效，请输入 0-3！${PLAIN}" ;;
            esac
        done
    fi

    _cert_run_subcommand "$sub" "$repo_url"
}

doctor_print_help() {
    cat << 'EOF'
用法:
  xm doctor [--fix] [--deep] [--interactive] [--json]
  xm check  [--fix] [--deep] [--interactive] [--json]

功能:
  一键穿透体检全栈 8 大核心模块，并支持自动自愈修复：
    1. 内核 TCP BBR、内存分级 UDP/TCP 缓冲、低延迟参数 (slow_start_after_idle/notsent_lowat) 与 nf_conntrack 饱和度
    2. Xray 内核可执行性、config.json 语法校验、服务存活与监听端口
    3. GeoSite / GeoIP 分流规则库完整性
    4. SSL / 短期 IP 证书公私钥匹配、剩余有效期、rejectUnknownSni 防探测一致性、ECH 密钥同步与自动续期守护
    5. 持久化 nftables 防火墙放行与 Hysteria2 端口跳跃内核 NAT 转发状态
    6. Cloudflare Tunnel 边缘连接 (/ready & HA 连接数) 与残留维护锁
    7. WARP 双引擎凭据文件 0600 权限、进程就绪度，以及 --deep 真实出口连通性探针与自动自愈
    8. OpenSSH StrictModes 目录与公钥权限安全审计

选项:
  --fix          自动修复可自愈的异常项（拉起服务、同步 rejectUnknownSni/ECH/续期定时器、补刷 NAT/缓冲、修正权限等）并复检
  --deep         执行端到端深度网络探针（实测 WARP 真实出口连通性，配合 --fix 自动调用 xm warp heal 切换优选 Endpoint / 自愈恢复）
  --interactive  交互式体检（检测到可修复提示项时，直接询问是否立即一键自动修复）
  --json         输出标准 JSON 结构报告（含 status、summary 与 checks 数组，便于自动化监控采集）
  -h, --help     显示本帮助信息
EOF
}

_doctor_json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s=$(printf '%s' "$s" | tr -d '\r\n')
    printf '%s' "$s"
}

_doctor_stat_octal() {
    local p="$1" m=""
    m=$(stat -c '%a' "$p" 2>/dev/null || stat -f '%Lp' "$p" 2>/dev/null || true)
    m=$(printf '%s' "$m" | tr -d ' \t\r\n')
    [[ "$m" =~ ^[0-7]{3,4}$ ]] && printf '%s' "$m" || printf ''
}

_doctor_validate_json_file() {
    local f="$1"
    [ -s "$f" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        jq empty < "$f" >/dev/null 2>&1
        return $?
    fi
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then
        python3 -m json.tool < "$f" >/dev/null 2>&1
        return $?
    fi
    grep -q '{' "$f" 2>/dev/null && grep -q '}' "$f" 2>/dev/null
}

_doctor_resolve_cert_file() {
    local cert_f="" etc_dir
    etc_dir=$(_xm_etc_dir)
    if [ -f "$CONFIG" ]; then
        if declare -F get_inbound_field >/dev/null 2>&1; then
            cert_f=$(get_inbound_field "xhttp-cdn-443-in" "cert" 2>/dev/null | tr -d '\r' || true)
        fi
        if [ -z "$cert_f" ] && command -v jq >/dev/null 2>&1; then
            cert_f=$(jq -r '([(.inbounds // [])[] | select(((.streamSettings.security // "") == "tls") or ((.streamSettings.tlsSettings.certificates? | length) > 0)) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
        fi
        if [ -z "$cert_f" ]; then
            cert_f=$(grep -oE '"certificateFile"[[:space:]]*:[[:space:]]*"[^"]+"' "$CONFIG" 2>/dev/null | head -n1 | cut -d'"' -f4 | tr -d '\r' || true)
        fi
    fi
    if [ -z "$cert_f" ] && [ -f "${etc_dir}/cert/cert.crt" ]; then
        cert_f="${etc_dir}/cert/cert.crt"
    fi
    if [ -z "$cert_f" ] && [ -f "/etc/xray/cert/cert.crt" ]; then
        cert_f="/etc/xray/cert/cert.crt"
    fi
    printf '%s' "$cert_f"
}

_doctor_resolve_key_file() {
    local cert_f="${1:-}" key_f="" etc_dir
    etc_dir=$(_xm_etc_dir)
    if [ -f "$CONFIG" ]; then
        if declare -F get_inbound_field >/dev/null 2>&1; then
            key_f=$(get_inbound_field "xhttp-cdn-443-in" "key" 2>/dev/null | tr -d '\r' || true)
        fi
        if [ -z "$key_f" ] && command -v jq >/dev/null 2>&1; then
            key_f=$(jq -r '([(.inbounds // [])[] | select(((.streamSettings.security // "") == "tls") or ((.streamSettings.tlsSettings.certificates? | length) > 0)) | .streamSettings.tlsSettings.certificates[0].keyFile // empty][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
        fi
        if [ -z "$key_f" ]; then
            key_f=$(grep -oE '"keyFile"[[:space:]]*:[[:space:]]*"[^"]+"' "$CONFIG" 2>/dev/null | head -n1 | cut -d'"' -f4 | tr -d '\r' || true)
        fi
    fi
    if [ -z "$key_f" ] && [ -n "$cert_f" ] && [ -f "$(dirname "$cert_f")/private.key" ]; then
        key_f="$(dirname "$cert_f")/private.key"
    fi
    if [ -z "$key_f" ] && [ -f "${etc_dir}/cert/private.key" ]; then
        key_f="${etc_dir}/cert/private.key"
    fi
    if [ -z "$key_f" ] && [ -f "/etc/xray/cert/private.key" ]; then
        key_f="/etc/xray/cert/private.key"
    fi
    printf '%s' "$key_f"
}

_doctor_extract_cert_primary_domain() {
    local cert_f="${1:-}" san_raw="" dom="" cn=""
    [ -n "$cert_f" ] && [ -f "$cert_f" ] && command -v openssl >/dev/null 2>&1 || return 1
    san_raw=$(openssl x509 -in "$cert_f" -noout -ext subjectAltName 2>/dev/null | tr '\r\n' ' ' || true)
    dom=$(printf '%s\n' "$san_raw" | grep -oE 'DNS:[^,[:space:]]+' | head -n1 | sed 's/^DNS://; s/^\*\.//' | tr -d ' \t\r\n' || true)
    if [ -n "$dom" ] && ! _system_is_bare_ip_literal "$dom"; then
        printf '%s' "$dom"
        return 0
    fi
    cn=$(openssl x509 -in "$cert_f" -noout -subject 2>/dev/null | sed -nE 's/.*(^|[,/[:space:]])CN[[:space:]]*=[[:space:]]*([^,/\r\n]+).*/\2/p' | head -n1 | sed 's/^\*\.//' | tr -d ' \t\r\n"'\''' || true)
    if [ -n "$cn" ] && ! _system_is_bare_ip_literal "$cn"; then
        printf '%s' "$cn"
        return 0
    fi
    return 1
}

_doctor_acme_home_has_domain() {
    local acme_home="${1:-}" dom="${2:-}" d=""
    [ -n "$acme_home" ] && [ -d "$acme_home" ] && [ -n "$dom" ] || return 1
    for d in "${acme_home%/}/${dom}" "${acme_home%/}/${dom}_ecc" "${acme_home%/}/"*"${dom}"*; do
        if [ -d "$d" ]; then
            return 0
        fi
    done
    return 1
}

_doctor_is_public_acme_cert() {
    local cert_f="${1:-}" acme_bin="${2:-}" dom="" iss="" acme_home=""
    [ -n "$cert_f" ] && [ -f "$cert_f" ] && command -v openssl >/dev/null 2>&1 || return 1
    iss=$(openssl x509 -in "$cert_f" -noout -issuer 2>/dev/null || true)
    printf '%s' "$iss" | grep -qiE "Let's Encrypt|ZeroSSL|Google Trust Services|Buypass|SSL\.com" || return 1
    [ -n "$acme_bin" ] || return 1
    acme_home=$(dirname "$acme_bin")
    dom=$(_doctor_extract_cert_primary_domain "$cert_f" || true)
    [ -n "$dom" ] && _doctor_acme_home_has_domain "$acme_home" "$dom"
}

_doctor_resolve_acme_bin() {
    local cert_f="${1:-}"
    if [ -n "${ACME_BIN+x}" ]; then
        if [ -n "$ACME_BIN" ] && [ -x "$ACME_BIN" ]; then
            printf '%s' "$ACME_BIN"
            return 0
        fi
        return 1
    fi
    if [ -n "${ACME_HOME+x}" ]; then
        if [ -n "$ACME_HOME" ] && [ -x "${ACME_HOME%/}/acme.sh" ]; then
            printf '%s' "${ACME_HOME%/}/acme.sh"
            return 0
        fi
        return 1
    fi

    local search_root="${XM_ACME_SEARCH_ROOT:-}" sudo_home="" cand="" cert_dom=""
    local -a cands=()
    if [ -n "$cert_f" ]; then
        cert_dom=$(_doctor_extract_cert_primary_domain "$cert_f" 2>/dev/null || true)
    fi

    if [ -n "$search_root" ]; then
        search_root="${search_root%/}"
        [ -x "${search_root}/root/.acme.sh/acme.sh" ] && cands+=("${search_root}/root/.acme.sh/acme.sh")
        if [ -n "${SUDO_USER:-}" ] && [ -x "${search_root}/home/${SUDO_USER}/.acme.sh/acme.sh" ]; then
            cands+=("${search_root}/home/${SUDO_USER}/.acme.sh/acme.sh")
        fi
        for cand in "${search_root}"/home/*/.acme.sh/acme.sh; do
            [ -x "$cand" ] && cands+=("$cand")
        done
    else
        [ -x "/root/.acme.sh/acme.sh" ] && cands+=("/root/.acme.sh/acme.sh")
        if [ -n "${HOME:-}" ] && [ -x "${HOME%/}/.acme.sh/acme.sh" ]; then
            cands+=("${HOME%/}/.acme.sh/acme.sh")
        fi
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            if command -v getent >/dev/null 2>&1; then
                sudo_home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6 || true)
            fi
            [ -z "$sudo_home" ] && sudo_home="/home/${SUDO_USER}"
            [ -x "${sudo_home%/}/.acme.sh/acme.sh" ] && cands+=("${sudo_home%/}/.acme.sh/acme.sh")
        fi
        for cand in /home/*/.acme.sh/acme.sh; do
            [ -x "$cand" ] && cands+=("$cand")
        done
        if command -v acme.sh >/dev/null 2>&1; then
            cand=$(command -v acme.sh)
            [ -n "$cand" ] && [ -x "$cand" ] && cands+=("$cand")
        fi
    fi

    if [ "${#cands[@]}" -eq 0 ]; then
        return 1
    fi
    if [ -n "$cert_dom" ]; then
        for cand in "${cands[@]}"; do
            if _doctor_acme_home_has_domain "$(dirname "$cand")" "$cert_dom"; then
                printf '%s' "$cand"
                return 0
            fi
        done
    fi
    printf '%s' "${cands[0]}"
    return 0
}

_doctor_stream_has_acme_cron() {
    awk '
        /^[[:space:]]*#/ { next }
        (/acme\.sh/ && /(--cron|--renew)/) || /xray-cert-renew/ { found = 1; exit 0 }
        END { exit(found ? 0 : 1) }
    ' 2>/dev/null
}

_doctor_has_active_acme_cron() {
    local acme_bin="${1:-}" cron_root="${XM_CRON_SEARCH_ROOT:-}" owner_user="" f=""
    if command -v crontab >/dev/null 2>&1; then
        if crontab -l 2>/dev/null | _doctor_stream_has_acme_cron; then
            return 0
        fi
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            if crontab -u "$SUDO_USER" -l 2>/dev/null | _doctor_stream_has_acme_cron; then
                return 0
            fi
        fi
        if [[ "$acme_bin" =~ /home/([^/]+)/\.acme\.sh/acme\.sh$ ]]; then
            owner_user="${BASH_REMATCH[1]}"
            if [ -n "$owner_user" ] && [ "$owner_user" != "${SUDO_USER:-}" ]; then
                if crontab -u "$owner_user" -l 2>/dev/null | _doctor_stream_has_acme_cron; then
                    return 0
                fi
            fi
        fi
    fi

    local base="${cron_root%/}"
    for f in \
        "${base}/etc/crontab" \
        "${base}"/etc/cron.d/* \
        "${base}"/etc/cron.daily/* \
        "${base}"/var/spool/cron/crontabs/* \
        "${base}"/var/spool/cron/*; do
        [ -f "$f" ] && [ -r "$f" ] || continue
        case "$(basename "$f")" in
            .*|*~|*.dpkg-*|*.rpm*|*.bak) continue ;;
        esac
        if _doctor_stream_has_acme_cron < "$f"; then
            return 0
        fi
    done
    return 1
}

_doctor_check_sni_sync() {
    local cert_f="$1" exp_bool="false" bad_tags=""
    [ -f "$CONFIG" ] && [ -f "$cert_f" ] && command -v jq >/dev/null 2>&1 || return 0
    if _system_cert_has_dns_san "$cert_f"; then
        exp_bool="true"
    fi
    bad_tags=$(jq -r --argjson exp "$exp_bool" '
        [(.inbounds // [])[]
         | select(((.streamSettings.security // "") == "tls") or ((.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in" or .tag == "xhttp-h3-in" or .tag == "hysteria2-in") and (.streamSettings.tlsSettings != null)))
         | select((.streamSettings.tlsSettings.rejectUnknownSni // false) != $exp)
         | (.tag // "tls-in")] | join(",")
    ' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    if [ -n "$bad_tags" ]; then
        printf '期望 rejectUnknownSni=%s，失步入站: %s' "$exp_bool" "$bad_tags"
        return 1
    fi
    return 0
}

_doctor_check_ech_parity() {
    [ "${TUNNEL_MODE:-0}" = "1" ] && return 0
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 0

    local d_flag="" h_flag=""
    if [ -n "${ECH_CONF:-}" ] && [ -f "$ECH_CONF" ]; then
        d_flag=$(grep -E '^DIRECT_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        h_flag=$(grep -E '^HY2_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi

    local has_tcp=0 has_h3=0 has_hy2=0 tcp_ek="" h3_ek="" hy2_ek="" distinct_dir_cnt=0 _ech_meta=""
    _ech_meta=$(jq -r '
        [
            ([(.inbounds // [])[] | select((.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in") and ((.streamSettings.security // "") == "tls"))] | length),
            ([(.inbounds // [])[] | select(.tag == "xhttp-h3-in" and ((.streamSettings.security // "") == "tls"))] | length),
            ([(.inbounds // [])[] | select(.tag == "hysteria2-in" and ((.streamSettings.security // "") == "tls"))] | length),
            ([(.inbounds // [])[] | select((.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in" or .tag == "xhttp-h3-in") and ((.streamSettings.security // "") == "tls")) | (.streamSettings.tlsSettings.echServerKeys // "")] | unique | length),
            (([(.inbounds // [])[] | select(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-"),
            (([(.inbounds // [])[] | select(.tag == "xhttp-h3-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-"),
            (([(.inbounds // [])[] | select(.tag == "hysteria2-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-")
        ] | @tsv
    ' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    if [ -n "$_ech_meta" ]; then
        IFS=$'\t' read -r has_tcp has_h3 has_hy2 distinct_dir_cnt tcp_ek h3_ek hy2_ek <<< "$_ech_meta" || true
        [ "$tcp_ek" = "-" ] && tcp_ek=""
        [ "$h3_ek" = "-" ] && h3_ek=""
        [ "$hy2_ek" = "-" ] && hy2_ek=""
    fi

    local -a probs=()
    if [ "$d_flag" = "1" ]; then
        if [ -n "$tcp_ek" ] || [ -n "$h3_ek" ]; then
            probs+=("直连 ECH 已关闭但入站残留 echServerKeys")
        fi
    else
        if [ "$distinct_dir_cnt" -gt 1 ]; then
            if [ -z "$tcp_ek" ] || [ -z "$h3_ek" ]; then
                probs+=("直连 TCP 与 xhttp-h3-in 入站 echServerKeys 缺失失步")
            else
                probs+=("直连 TCP 与 xhttp-h3-in 入站 echServerKeys 密钥不一致")
            fi
        elif [ "$((has_tcp + has_h3))" -gt 0 ] && [ -z "$tcp_ek" ] && [ -z "$h3_ek" ] && [ "$d_flag" = "0" ]; then
            probs+=("ech.conf 已启用直连 ECH 但直连入站缺失 echServerKeys")
        fi
    fi

    if [ "$has_hy2" -gt 0 ]; then
        if [ "$h_flag" = "1" ] && [ -n "$hy2_ek" ]; then
            probs+=("Hy2 ECH 已关闭但 hysteria2-in 残留 echServerKeys")
        elif [ "$h_flag" = "0" ] && [ -z "$hy2_ek" ]; then
            probs+=("ech.conf 已启用 Hy2 ECH 但 hysteria2-in 缺失 echServerKeys")
        fi
    fi

    if [ "${#probs[@]}" -gt 0 ]; then
        local joined="" p
        for p in "${probs[@]}"; do
            joined+="${joined:+; }${p}"
        done
        printf '%s' "$joined"
        return 1
    fi
    return 0
}

_doctor_fix_ech_parity() { xm_config_locked _doctor_fix_ech_parity_locked "$@"; }

_doctor_fix_ech_parity_locked() {
    [ "${TUNNEL_MODE:-0}" = "1" ] && return 0
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1

    local d_flag="" h_flag=""
    if [ -n "${ECH_CONF:-}" ] && [ -f "$ECH_CONF" ]; then
        d_flag=$(grep -E '^DIRECT_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        h_flag=$(grep -E '^HY2_ECH_DISABLED=' "$ECH_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi

    local tcp_ek="" h3_ek="" hy2_ek="" seed_ek="" dir_target="" hy2_target="__KEEP__" _ech_fmeta=""
    _ech_fmeta=$(jq -r '
        [
            (([(.inbounds // [])[] | select(.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-"),
            (([(.inbounds // [])[] | select(.tag == "xhttp-h3-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-"),
            (([(.inbounds // [])[] | select(.tag == "hysteria2-in") | .streamSettings.tlsSettings.echServerKeys // empty | select(length > 0)][0]) // "-")
        ] | @tsv
    ' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
    if [ -n "$_ech_fmeta" ]; then
        IFS=$'\t' read -r tcp_ek h3_ek hy2_ek <<< "$_ech_fmeta" || true
        [ "$tcp_ek" = "-" ] && tcp_ek=""
        [ "$h3_ek" = "-" ] && h3_ek=""
        [ "$hy2_ek" = "-" ] && hy2_ek=""
    fi
    seed_ek="${tcp_ek:-${h3_ek:-$hy2_ek}}"

    if [ -z "$seed_ek" ] && { [ "$d_flag" = "0" ] || [ "$h_flag" = "0" ]; }; then
        if declare -F ech_generate_pair >/dev/null 2>&1 && ech_generate_pair "${ECH_DEFAULT_OUTER_SNI:-cloudflare-ech.com}" >/dev/null 2>&1; then
            seed_ek="${_ECH_GEN_KEYS:-}"
        elif [ -x "$XRAY_BIN" ]; then
            local raw_gen=""
            raw_gen=$("$XRAY_BIN" tls ech --serverName "${ECH_DEFAULT_OUTER_SNI:-cloudflare-ech.com}" 2>/dev/null || true)
            seed_ek=$(printf '%s\n' "$raw_gen" | awk -F': *' 'tolower($1) ~ /server key/ {print $2; exit}' | tr -d ' \t\r\n')
        fi
    fi

    if [ "$d_flag" = "1" ]; then
        dir_target="__DEL__"
    elif [ -n "${tcp_ek:-$h3_ek}" ] || [ "$d_flag" = "0" ]; then
        dir_target="${tcp_ek:-${h3_ek:-$seed_ek}}"
        [ -n "$dir_target" ] || dir_target="__KEEP__"
    else
        dir_target="__KEEP__"
    fi

    if [ "$h_flag" = "1" ]; then
        hy2_target="__DEL__"
    elif [ "$h_flag" = "0" ] && [ -z "$hy2_ek" ]; then
        hy2_target="${seed_ek:-__KEEP__}"
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if jq --arg dt "$dir_target" --arg ht "$hy2_target" '
        .inbounds |= map(
            if (.tag == "xhttp-cdn-443-in" or .tag == "xhttp-direct-in" or .tag == "xhttp-h3-in") and ((.streamSettings.security // "") == "tls") then
                if $dt == "__DEL__" then
                    .streamSettings.tlsSettings |= del(.echServerKeys)
                elif $dt != "__KEEP__" then
                    .streamSettings.tlsSettings.echServerKeys = $dt
                else . end
            elif .tag == "hysteria2-in" and ((.streamSettings.security // "") == "tls") then
                if $ht == "__DEL__" then
                    .streamSettings.tlsSettings |= del(.echServerKeys)
                elif $ht != "__KEEP__" then
                    .streamSettings.tlsSettings.echServerKeys = $ht
                else . end
            else . end
        )
    ' "$CONFIG" > "$tmp_cfg" 2>/dev/null && \
       { [ ! -x "${XRAY_BIN:-}" ] || XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; }; then
        xm_commit_config "$tmp_cfg" || { rm -rf "$tmp_dir"; return 1; }
        rm -rf "$tmp_dir"
        return 0
    fi
    rm -rf "$tmp_dir"
    return 1
}

_doctor_snapshot_tcp_listeners() {
    if [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        LC_ALL=C awk '
            function hex2dec(h,   i, v, c) {
                h = toupper(h); v = 0
                for (i = 1; i <= length(h); i++) {
                    c = index("0123456789ABCDEF", substr(h, i, 1))
                    if (c == 0) return -1
                    v = v * 16 + (c - 1)
                }
                return v
            }
            FNR > 1 && toupper($4) == "0A" {
                n = split($2, a, ":")
                p = hex2dec(a[n])
                if (p > 0) printf ":%d\n", p
            }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null || true
    elif command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | awk '{print $4}'
    elif [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | awk '{print $4}'
    fi
}

_doctor_is_local_tcp_listening() {
    local port="$1"
    local snap
    snap=$(_doctor_snapshot_tcp_listeners)
    [ -n "$snap" ] && printf '%s\n' "$snap" | grep -qE "[:.]${port}$"
}

_doctor_pick_free_local_port() {
    if declare -F _warp_pick_free_local_ports >/dev/null 2>&1; then
        local wp
        wp=$(_warp_pick_free_local_ports 1 2>/dev/null || true)
        if [[ "$wp" =~ ^[0-9]+$ ]]; then
            printf '%s' "$wp"
            return 0
        fi
    fi
    local snap p
    snap=$(_doctor_snapshot_tcp_listeners)
    for p in $(seq 43510 43590); do
        if [ -z "$snap" ] || ! printf '%s\n' "$snap" | grep -qE "[:.]${p}$"; then
            printf '%s' "$p"
            return 0
        fi
    done
    printf '43589'
}

_doctor_probe_trace_via_socks() {
    local sp="$1" ch_label="$2"
    local v4_url="${WARP_TEST_V4_URL:-${WARP_SCAN_TRACE_URL:-https://1.1.1.1/cdn-cgi/trace}}"
    local v6_url="${WARP_TEST_V6_URL:-https://[2606:4700:4700::1111]/cdn-cgi/trace}"
    local u out w_st="" colo="" ip_v=""
    for u in "$v4_url" "$v6_url"; do
        [ -n "$u" ] || continue
        out=$(XM_WARP_PROBE_ENDPOINT="$ch_label" curl -fsS --connect-timeout 4 --max-time 6 -x "socks5h://127.0.0.1:${sp}" "$u" 2>/dev/null || true)
        if printf '%s\n' "$out" | grep -qE '^warp=(on|plus)$'; then
            w_st=$(printf '%s\n' "$out" | sed -n 's/^warp=//p' | head -n1 | tr -d '\r\n')
            colo=$(printf '%s\n' "$out" | sed -n 's/^colo=//p' | head -n1 | tr -d '\r\n')
            ip_v=$(printf '%s\n' "$out" | sed -n 's/^ip=//p' | head -n1 | tr -d '\r\n')
            printf '%s|%s|%s|%s' "$w_st" "$colo" "$ip_v" "$ch_label"
            return 0
        fi
    done
    return 1
}

_doctor_probe_live_warp_egress() {
    local uses_wg="$1" uses_socks="$2" wcache="${3:-}"
    if [ "$uses_wg" -eq 1 ]; then
        [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || return 1
        [ -x "$XRAY_BIN" ] || return 1
        local p_probe
        p_probe=$(_doctor_pick_free_local_port)
        (
            set +e
            local tmp_dir="" tmp_cfg="" tmp_log="" tmp_pid="" ep_cur="" _cleaned=0
            _doc_wg_cleanup() {
                [ "$_cleaned" -eq 1 ] && return 0
                _cleaned=1
                if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                    kill "$tmp_pid" 2>/dev/null || true
                    wait "$tmp_pid" 2>/dev/null || true
                fi
                [ -n "$tmp_dir" ] && rm -rf "$tmp_dir"
            }
            trap '_doc_wg_cleanup; exit 130' INT TERM
            trap '_doc_wg_cleanup' EXIT

            tmp_dir=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/xm-doc-wg.XXXXXX" 2>/dev/null || mktemp -d)
            tmp_cfg="${tmp_dir}/probe.json"
            tmp_log="${tmp_dir}/probe.log"

            ep_cur=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
            if ! jq --argjson sp "$p_probe" '
                ([.outbounds[]? | select(.protocol=="wireguard")][0]) as $w
                | if ($w == null) or (($w.settings.secretKey // "") == "") or (($w.settings.peers[0].publicKey // "") == "") or (($w.settings.peers[0].endpoint // "") == "") then
                    error("missing_wg")
                  else
                    {
                        log: {loglevel: "error"},
                        inbounds: [{tag: "doc-socks-in", listen: "127.0.0.1", port: $sp, protocol: "socks", settings: {udp: true}}],
                        outbounds: [($w | .tag = "doc-wg-out")],
                        routing: {domainStrategy: "AsIs", rules: [{type: "field", inboundTag: ["doc-socks-in"], outboundTag: "doc-wg-out"}]}
                    }
                  end
            ' "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
                if [ -n "$wcache" ] && [ -f "$wcache" ]; then
                    ep_cur=$(jq -r '.endpoint // empty' "$wcache" 2>/dev/null | tr -d '\r' || true)
                    jq --argjson sp "$p_probe" '
                        if ((.private_key // "") == "") or ((.peer_public_key // "") == "") or ((.endpoint // "") == "") then
                            error("missing_cache_wg")
                        else
                            {
                                log: {loglevel: "error"},
                                inbounds: [{tag: "doc-socks-in", listen: "127.0.0.1", port: $sp, protocol: "socks", settings: {udp: true}}],
                                outbounds: [{
                                    tag: "doc-wg-out",
                                    protocol: "wireguard",
                                    settings: (
                                        {
                                            noKernelTun: true,
                                            secretKey: .private_key,
                                            address: [((.ipv4 // "172.16.0.2") + "/32"), ((.ipv6 // "2606:4700:110::2") + "/128")],
                                            peers: [{publicKey: .peer_public_key, endpoint: .endpoint, keepAlive: 25}],
                                            mtu: 1280
                                        } + (if (.reserved | type) == "array" and (.reserved | length) == 3 then {reserved: .reserved} else {} end)
                                    )
                                }],
                                routing: {domainStrategy: "AsIs", rules: [{type: "field", inboundTag: ["doc-socks-in"], outboundTag: "doc-wg-out"}]}
                            }
                        end
                    ' "$wcache" > "$tmp_cfg" 2>/dev/null || exit 1
                else
                    exit 1
                fi
            fi
            chmod 600 "$tmp_cfg" 2>/dev/null || true
            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                exit 1
            fi
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
            tmp_pid=$!

            if [ -r /proc/net/tcp ] || command -v ss >/dev/null 2>&1 || { [ "$(uname -s 2>/dev/null || true)" = "Linux" ] && command -v netstat >/dev/null 2>&1; }; then
                local _t
                for _t in $(seq 1 15); do
                    kill -0 "$tmp_pid" 2>/dev/null || break
                    _doctor_is_local_tcp_listening "$p_probe" && break
                    sleep 0.1
                done
            else
                sleep 0.1
            fi
            _doctor_probe_trace_via_socks "$p_probe" "${ep_cur:-wg}"
            exit $?
        )
        return $?
    elif [ "$uses_socks" -eq 1 ]; then
        local sp=40000
        if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
            sp=$(jq -r '([.outbounds[]? | select(.tag=="socks-warp") | (.settings.port // .settings.servers[0].port // empty)][0]) // empty' "$CONFIG" 2>/dev/null | tr -d '\r' || true)
        fi
        if [ -z "$sp" ] && declare -F warp_detect_socks_port >/dev/null 2>&1; then
            sp=$(warp_detect_socks_port "" "$(command -v warp-cli || true)" 2>/dev/null || echo 40000)
        fi
        [[ "$sp" =~ ^[0-9]+$ ]] || sp=40000
        _doctor_probe_trace_via_socks "$sp" "127.0.0.1:${sp}"
        return $?
    fi
    return 0
}

_doctor_check_cert_key_match() {
    local cert_f="$1" key_f="$2" c_pub="" k_pub=""
    [ -f "$cert_f" ] && [ -f "$key_f" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 0
    c_pub=$(openssl x509 -in "$cert_f" -noout -pubkey 2>/dev/null | tr -d ' \t\r\n' || true)
    k_pub=$( (openssl pkey -in "$key_f" -pubout 2>/dev/null || openssl ec -in "$key_f" -pubout 2>/dev/null || openssl rsa -in "$key_f" -pubout 2>/dev/null) | tr -d ' \t\r\n' || true)
    [ -n "$c_pub" ] && [ -n "$k_pub" ] && [ "$c_pub" = "$k_pub" ]
}

_doctor_asn1_date_to_epoch() {
    local raw="${1:-}" mon_s="" d="" t="" y="" hh="" mm="" ss="" m=0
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
    local _y=$((10#$y)) _m=$((10#$m)) _d=$((10#$d)) _hh=$((10#$hh)) _mm=$((10#$mm)) _ss=$((10#$ss))
    [ "$_m" -le 2 ] && _y=$((_y - 1))
    local _era=$(( (_y >= 0 ? _y : _y - 399) / 400 ))
    local _yoe=$(( _y - _era * 400 ))
    local _mp=$(( _m > 2 ? _m - 3 : _m + 9 ))
    local _doy=$(( (153 * _mp + 2) / 5 + _d - 1 ))
    local _doe=$(( _yoe * 365 + _yoe / 4 - _yoe / 100 + _doy ))
    local _days=$(( _era * 146097 + _doe - 719468 ))
    printf '%d' "$(( _days * 86400 + _hh * 3600 + _mm * 60 + _ss ))"
}

_doctor_is_xray_alive() {
    if is_systemd; then
        systemctl is-active --quiet xray 2>/dev/null
        return $?
    fi
    is_proc_alive xray
}

_doctor_is_cf_alive() {
    if declare -F is_cloudflared_running >/dev/null 2>&1; then
        is_cloudflared_running
        return $?
    fi
    if is_systemd; then
        systemctl is-active --quiet cloudflared 2>/dev/null
        return $?
    fi
    is_proc_alive cloudflared
}

manage_doctor() {
    local do_fix=0 json_mode=0 deep_mode=0 interactive_mode=0 _darg
    for _darg in "$@"; do
        case "$_darg" in
            help|-h|--help)
                doctor_print_help
                return 0
                ;;
        esac
    done
    for _darg in "$@"; do
        case "$_darg" in
            "") ;;
            --fix|fix|--heal|heal)
                do_fix=1
                ;;
            --deep|deep)
                deep_mode=1
                ;;
            --interactive|interactive|-i)
                interactive_mode=1
                ;;
            --json|json)
                json_mode=1
                ;;
            *)
                echo -e "${RED}❌ 未知选项: ${_darg}（运行 'xm doctor --help' 查看用法）${PLAIN}" >&2
                return 1
                ;;
        esac
    done

    if declare -F load_tunnel_meta >/dev/null 2>&1; then load_tunnel_meta 2>/dev/null || true; fi
    if declare -F load_ech_meta >/dev/null 2>&1; then load_ech_meta 2>/dev/null || true; fi

    local etc_dir only_warp_mode=0 _x_unit_chk="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}/xray.service"
    etc_dir=$(_xm_etc_dir)
    if [ ! -f "$CONFIG" ] && command -v warp-cli >/dev/null 2>&1 && \
       [ ! -f "$_x_unit_chk" ] && [ ! -f "/etc/init.d/xray" ] && [ ! -f "$TUNNEL_CONF" ]; then
        only_warp_mode=1
    fi

    local -a chk_ids=() chk_titles=() chk_statuses=() chk_fixed=() chk_details=() chk_hints=()
    local ok_cnt=0 warn_cnt=0 fail_cnt=0 fixed_cnt=0

    _doc_record() {
        local cid="$1" ctitle="$2" cst="$3" cfix="$4" cdet="$5" chint="${6:-}"
        chk_ids+=("$cid")
        chk_titles+=("$ctitle")
        chk_statuses+=("$cst")
        chk_fixed+=("$cfix")
        chk_details+=("$cdet")
        chk_hints+=("$chint")
        case "$cst" in
            ok) ok_cnt=$((ok_cnt + 1)) ;;
            warn) warn_cnt=$((warn_cnt + 1)) ;;
            fail) fail_cnt=$((fail_cnt + 1)) ;;
        esac
        if [ "$cfix" = "true" ]; then
            fixed_cnt=$((fixed_cnt + 1))
        fi
        return 0
    }

    # --- [1/8] 内核 BBR、自适应 UDP/TCP 缓冲、低延迟参数与 nf_conntrack 容量 ---
    local st1="ok" fx1="false" det1="" hint1="" now_ep=0 proc_sys1
    proc_sys1=$(_xm_proc_sys_dir)
    now_ep=$(date +%s 2>/dev/null || echo 0)
    if [ "$now_ep" -gt 0 ] && [ "$now_ep" -lt 1700000000 ]; then
        st1="fail"
        det1="系统时钟严重落后 (epoch=${now_ep})，会导致 TLS/ECH/WireGuard/ACME 全部握手失败"
        hint1="请启用 chrony / systemd-timesyncd 同步 NTP 时间"
    elif [ -e "${proc_sys1}/net/core/rmem_max" ] || \
         [ -e "${proc_sys1}/net/ipv4/tcp_slow_start_after_idle" ] || \
         [ -e "${proc_sys1}/net/ipv4/tcp_notsent_lowat" ] || \
         [ -e "${proc_sys1}/net/netfilter/nf_conntrack_max" ]; then
        local _kn_issues_before=0 _kn_issues_after=0 _kn_p=""
        local cc="" rmem=0 wmem=0 ss_idle="" lowat="" ct_max=0 ct_cnt=0 ct_pct=0
        local -a _kn_probs=() _kn_soft_notes=() _kn_ok_parts=()

        _doctor_probe_kernel_net() {
            _kn_probs=()
            _kn_soft_notes=()
            _kn_ok_parts=()
            cc=""; rmem=0; wmem=0; ss_idle=""; lowat=""; ct_max=0; ct_cnt=0; ct_pct=0

            if [ -e "${proc_sys1}/net/ipv4/tcp_congestion_control" ]; then
                cc=$(_xm_sysctl_get "net.ipv4.tcp_congestion_control" "$proc_sys1")
                [ -n "$cc" ] || cc="unknown"
                if [ "$cc" != "bbr" ]; then
                    _kn_probs+=("拥塞控制=${cc} (建议 bbr)")
                else
                    _kn_ok_parts+=("BBR 已开启")
                fi
            fi

            if [ -e "${proc_sys1}/net/core/rmem_max" ] || [ -e "${proc_sys1}/net/core/wmem_max" ]; then
                rmem=$(_xm_sysctl_get "net.core.rmem_max" "$proc_sys1")
                wmem=$(_xm_sysctl_get "net.core.wmem_max" "$proc_sys1")
                [[ "$rmem" =~ ^[0-9]+$ ]] || rmem=0
                [[ "$wmem" =~ ^[0-9]+$ ]] || wmem=0
                if { [ -e "${proc_sys1}/net/core/rmem_max" ] && [ "$rmem" -lt 7340032 ]; } || \
                   { [ -e "${proc_sys1}/net/core/wmem_max" ] && [ "$wmem" -lt 7340032 ]; }; then
                    _kn_probs+=("UDP缓冲偏小 rmem_max=${rmem}/wmem_max=${wmem} (建议 >=7340032)")
                else
                    _kn_ok_parts+=("UDP缓冲=${rmem}")
                fi
            fi

            if [ -e "${proc_sys1}/net/ipv4/tcp_slow_start_after_idle" ]; then
                ss_idle=$(_xm_sysctl_get "net.ipv4.tcp_slow_start_after_idle" "$proc_sys1")
                if [ "$ss_idle" != "0" ]; then
                    _kn_soft_notes+=("tcp_slow_start_after_idle=${ss_idle:-unknown}")
                else
                    _kn_ok_parts+=("slow_start_after_idle=0")
                fi
            fi

            if [ -e "${proc_sys1}/net/ipv4/tcp_notsent_lowat" ]; then
                lowat=$(_xm_sysctl_get "net.ipv4.tcp_notsent_lowat" "$proc_sys1")
                if [[ ! "$lowat" =~ ^[0-9]+$ ]] || [ "$lowat" -le 0 ] || [ "$lowat" -gt 32768 ]; then
                    _kn_soft_notes+=("tcp_notsent_lowat=${lowat:-unknown}")
                else
                    _kn_ok_parts+=("notsent_lowat=${lowat}")
                fi
            fi

            if [ -e "${proc_sys1}/net/netfilter/nf_conntrack_max" ]; then
                ct_max=$(_xm_sysctl_get "net.netfilter.nf_conntrack_max" "$proc_sys1")
                [[ "$ct_max" =~ ^[0-9]+$ ]] || ct_max=0
                if [ -e "${proc_sys1}/net/netfilter/nf_conntrack_count" ]; then
                    ct_cnt=$(_xm_sysctl_get "net.netfilter.nf_conntrack_count" "$proc_sys1")
                    [[ "$ct_cnt" =~ ^[0-9]+$ ]] || ct_cnt=0
                fi
                if [ "$ct_max" -gt 0 ]; then
                    ct_pct=$(( ct_cnt * 100 / ct_max ))
                    if [ "$ct_pct" -ge 75 ]; then
                        _kn_probs+=("nf_conntrack 饱和度过高 ${ct_cnt}/${ct_max} (${ct_pct}% >= 75%)")
                    else
                        _kn_ok_parts+=("nf_conntrack=${ct_cnt}/${ct_max} (${ct_pct}%)")
                    fi
                fi
            fi
        }

        _doctor_probe_kernel_net
        _kn_issues_before=$(( ${#_kn_probs[@]} + ${#_kn_soft_notes[@]} ))
        if [ "$_kn_issues_before" -gt 0 ] && [ "$do_fix" -eq 1 ]; then
            enable_bbr >/dev/null 2>&1 || apply_net_tuning >/dev/null 2>&1 || true
            apply_conntrack_tuning >/dev/null 2>&1 || true
            _doctor_probe_kernel_net
            _kn_issues_after=$(( ${#_kn_probs[@]} + ${#_kn_soft_notes[@]} ))
            if [ "$_kn_issues_after" -lt "$_kn_issues_before" ]; then
                fx1="true"
            fi
        fi
        unset -f _doctor_probe_kernel_net 2>/dev/null || true

        if [ "${#_kn_probs[@]}" -eq 0 ]; then
            st1="ok"
            det1=""
            for _kn_p in "${_kn_ok_parts[@]}"; do
                det1+="${det1:+, }${_kn_p}"
            done
            [ -n "$det1" ] || det1="内核网络参数与系统时钟正常"
            if [ "${#_kn_soft_notes[@]}" -gt 0 ]; then
                det1="${det1}；可运行 xm bbr 同步最新 TFO/低延迟参数"
            fi
        else
            st1="warn"
            det1=""
            for _kn_p in "${_kn_probs[@]}"; do
                det1+="${det1:+; }${_kn_p}"
            done
            hint1="可执行 xm doctor --fix 或 xm bbr 自动应用低延迟内核调优与 nf_conntrack 扩容"
        fi
    else
        st1="ok"
        det1="系统时钟正常 (当前环境无 /proc/sys 内核可写接口，已跳过 sysctl 缓冲检查)"
    fi
    _doc_record "kernel_net" "内核 BBR、低延迟缓冲与 conntrack 容量" "$st1" "$fx1" "$det1" "$hint1"

    # --- [2/8] Xray 内核、config.json 语法与运行状态 ---
    local st2="ok" fx2="false" det2="" hint2=""
    if [ "$only_warp_mode" -eq 1 ]; then
        st2="ok"
        det2="当前为仅安装官方 WARP 模式 (Only-WARP，未部署 Xray 服务)"
    elif [ ! -f "$CONFIG" ]; then
        st2="fail"
        det2="未找到配置文件 ${CONFIG}"
        hint2="请先执行安装或运行 xm reinstall 重建配置"
    elif ! _doctor_validate_json_file "$CONFIG"; then
        st2="fail"
        det2="配置文件 ${CONFIG} JSON 语法损坏"
        hint2="请检查配置文件语法或执行 xm reinstall 无损重建配置"
    elif [ ! -x "$XRAY_BIN" ]; then
        st2="fail"
        det2="未找到可执行的 Xray 内核二进制 (${XRAY_BIN})"
        hint2="请执行 xm update-core 或 xm reinstall 重新安装内核"
    elif ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$CONFIG" >/dev/null 2>&1; then
        st2="fail"
        det2="Xray 配置未通过内核 run -test 预检 (${CONFIG})"
        hint2="请运行 xm test 查看报错明细或执行 xm reinstall 重建配置"
    else
        [ "$do_fix" -eq 1 ] && chmod 600 "$CONFIG" 2>/dev/null || true
        if ! _doctor_is_xray_alive; then
            if [ "$do_fix" -eq 1 ]; then
                rm -f "${etc_dir}/.stopped" /etc/xray/.stopped 2>/dev/null || true
                start_xray >/dev/null 2>&1 || restart_xray_only >/dev/null 2>&1 || true
                if _doctor_is_xray_alive; then
                    fx2="true"
                fi
            fi
        fi
        if _doctor_is_xray_alive; then
            local xver
            xver=$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $2}' | tr -d '\r\n' || echo "OK")
            st2="ok"
            det2="Xray 运行中 (v${xver#v})，配置语法校验通过"
        else
            st2="fail"
            det2="配置语法合法，但 Xray 服务当前未运行"
            hint2="请执行 xm doctor --fix 或 xm start 启动服务"
        fi
    fi
    _doc_record "xray_service" "Xray 内核、配置语法与服务状态" "$st2" "$fx2" "$det2" "$hint2"

    # --- [3/8] GeoSite / GeoIP 规则库完整性 ---
    local st3="ok" fx3="false" det3="" hint3=""
    local gs_f="${XRAY_ASSET_DIR}/geosite.dat" gi_f="${XRAY_ASSET_DIR}/geoip.dat"
    if [ "$only_warp_mode" -eq 1 ]; then
        st3="ok"
        det3="仅安装 WARP 模式无需 GeoSite/GeoIP 规则库"
    else
        if [ ! -s "$gs_f" ] || [ ! -s "$gi_f" ]; then
            if [ "$do_fix" -eq 1 ] && declare -F upgrade_geo >/dev/null 2>&1; then
                upgrade_geo >/dev/null 2>&1 || true
                if [ -s "$gs_f" ] && [ -s "$gi_f" ]; then
                    fx3="true"
                fi
            fi
        fi
        if [ -s "$gs_f" ] && [ -s "$gi_f" ]; then
            local gs_sz gi_sz
            gs_sz=$(ls -lh "$gs_f" 2>/dev/null | awk '{print $5}' || echo "OK")
            gi_sz=$(ls -lh "$gi_f" 2>/dev/null | awk '{print $5}' || echo "OK")
            st3="ok"
            det3="规则库完整 (geosite.dat=${gs_sz}, geoip.dat=${gi_sz})"
        else
            if [ -f "$CONFIG" ] && grep -qE 'geosite:|geoip:' "$CONFIG" 2>/dev/null; then
                st3="fail"
            else
                st3="warn"
            fi
            det3="缺少分流规则文件 (${XRAY_ASSET_DIR}/geosite.dat 或 geoip.dat)"
            hint3="请执行 xm doctor --fix 或 xm update-geo 自动补齐"
        fi
    fi
    _doc_record "geo_assets" "GeoSite / GeoIP 规则库完整性" "$st3" "$fx3" "$det3" "$hint3"

    # --- [4/8] SSL / 短期 IP 证书有效性、rejectUnknownSni 防探测一致性与 ECH 密钥同步 ---
    local st4="ok" fx4="false" det4="" hint4=""
    if [ "$only_warp_mode" -eq 1 ]; then
        st4="ok"
        det4="仅安装 WARP 模式无需本地 SSL 证书"
    elif [ "$TUNNEL_MODE" = "1" ]; then
        st4="ok"
        det4="容器/隧道穿透模式由 Cloudflare 边缘自动托管公网 TLS，本地免证书"
    else
        local cert4="" key4=""
        cert4=$(_doctor_resolve_cert_file)
        key4=$(_doctor_resolve_key_file "$cert4")

        if [ -z "$cert4" ] || [ ! -f "$cert4" ] || [ -z "$key4" ] || [ ! -f "$key4" ]; then
            st4="fail"
            det4="未找到有效的 SSL 证书或私钥文件 (${cert4:-cert.crt})"
            hint4="请执行 xm cert issue 申请或重新签发证书"
        elif ! _doctor_check_cert_key_match "$cert4" "$key4"; then
            st4="fail"
            det4="SSL 证书与私钥公钥不匹配 (${cert4} <-> ${key4})"
            hint4="请执行 xm cert issue 重新签发并应用证书"
        else
            local s_raw4 e_raw4 s_ep4="" e_ep4="" san4="" is_short4=0 rem4=0 need_renew4=0 need_reload4=0
            s_raw4=$(openssl x509 -in "$cert4" -noout -startdate 2>/dev/null | cut -d= -f2 || true)
            e_raw4=$(openssl x509 -in "$cert4" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
            san4=$(openssl x509 -in "$cert4" -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ' || true)
            s_ep4=$(_doctor_asn1_date_to_epoch "$s_raw4" || true)
            e_ep4=$(_doctor_asn1_date_to_epoch "$e_raw4" || true)
            if [ -n "$s_ep4" ] && [ -n "$e_ep4" ] && [ $((e_ep4 - s_ep4)) -le 864000 ]; then
                is_short4=1
            elif printf '%s' "$san4" | grep -q 'IP Address:' && ! printf '%s' "$san4" | grep -q 'DNS:'; then
                is_short4=1
            fi

            if ! openssl x509 -in "$cert4" -noout -checkend 0 >/dev/null 2>&1; then
                need_renew4=2
            elif [ -n "$e_ep4" ] && [ "$now_ep" -gt 0 ]; then
                rem4=$((e_ep4 - now_ep))
                if [ "$is_short4" -eq 1 ] && [ "$rem4" -lt 172800 ]; then
                    need_renew4=1
                elif [ "$is_short4" -eq 0 ] && [ "$rem4" -lt 1209600 ]; then
                    need_renew4=1
                fi
            fi

            local timer_missing4=0 has_acme_cron4=0 cron_covers_domain4=0 is_acme_ca4=0
            local u_dir4="${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}" acme_bin4=""
            acme_bin4=$(_doctor_resolve_acme_bin "$cert4" || true)
            if _doctor_has_active_acme_cron "$acme_bin4"; then
                has_acme_cron4=1
            fi
            if _doctor_is_public_acme_cert "$cert4" "$acme_bin4"; then
                is_acme_ca4=1
            fi
            if [ -n "$acme_bin4" ]; then
                if is_systemd || [ -n "${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
                    if [ ! -f "${u_dir4%/}/xray-cert-renew.timer" ]; then
                        timer_missing4=1
                    elif is_systemd; then
                        if ! systemctl is-enabled --quiet xray-cert-renew.timer 2>/dev/null || \
                           ! systemctl is-active --quiet xray-cert-renew.timer 2>/dev/null; then
                            timer_missing4=1
                        fi
                    fi
                fi
            fi

            if [ "$do_fix" -eq 1 ] && [ "$timer_missing4" -eq 1 ] && [ -n "$acme_bin4" ]; then
                if _system_ensure_cert_renew_timer "$u_dir4" "$acme_bin4" >/dev/null 2>&1 && [ -f "${u_dir4%/}/xray-cert-renew.timer" ]; then
                    if ! is_systemd || systemctl is-enabled --quiet xray-cert-renew.timer 2>/dev/null; then
                        timer_missing4=0
                        fx4="true"
                    fi
                fi
            fi

            if [ "$timer_missing4" -eq 1 ] && [ "$is_short4" -eq 0 ] && [ "$has_acme_cron4" -eq 1 ] && _system_cert_has_dns_san "$cert4"; then
                cron_covers_domain4=1
            fi

            if [ "$do_fix" -eq 1 ] && [ "$need_renew4" -gt 0 ] && [ -n "$acme_bin4" ]; then
                "$acme_bin4" --cron --home "$(dirname "$acme_bin4")" --force >/dev/null 2>&1 || "$acme_bin4" --cron --force >/dev/null 2>&1 || true
                if openssl x509 -in "$cert4" -noout -checkend 172800 >/dev/null 2>&1; then
                    need_reload4=1
                    fx4="true"
                    need_renew4=0
                    e_raw4=$(openssl x509 -in "$cert4" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
                    e_ep4=$(_doctor_asn1_date_to_epoch "$e_raw4" || true)
                    if [ -n "$e_ep4" ] && [ "$now_ep" -gt 0 ]; then
                        rem4=$((e_ep4 - now_ep))
                    fi
                fi
            fi

            local sni_desync4=0 sni_msg4=""
            if ! sni_msg4=$(_doctor_check_sni_sync "$cert4"); then
                sni_desync4=1
                if [ "$do_fix" -eq 1 ]; then
                    if cert_apply_to_config "$cert4" "$key4" 1 >/dev/null 2>&1 && sni_msg4=$(_doctor_check_sni_sync "$cert4"); then
                        sni_desync4=0
                        need_reload4=0
                        fx4="true"
                    fi
                fi
            fi

            local ech_desync4=0 ech_msg4=""
            if ! ech_msg4=$(_doctor_check_ech_parity); then
                ech_desync4=1
                if [ "$do_fix" -eq 1 ]; then
                    if _doctor_fix_ech_parity >/dev/null 2>&1 && ech_msg4=$(_doctor_check_ech_parity); then
                        ech_desync4=0
                        need_reload4=0
                        fx4="true"
                    fi
                fi
            fi

            if [ "$need_reload4" -eq 1 ] && _doctor_is_xray_alive; then
                if declare -F restart_xray_only >/dev/null 2>&1; then
                    restart_xray_only >/dev/null 2>&1 || true
                fi
            fi

            if ! openssl x509 -in "$cert4" -noout -checkend 0 >/dev/null 2>&1; then
                st4="fail"
                det4="SSL 证书已过期 (${e_raw4:-expired})"
                hint4="请立即运行 xm cert renew 或 xm cert issue 重新签发"
            else
                local d4=$((rem4 / 86400)) h4=$(( (rem4 % 86400) / 3600 ))
                local -a _tls_warns=() _tls_hints=()
                local sni_state4="false" renew_note4="" cert_ok_prefix4=""
                if _system_cert_has_dns_san "$cert4"; then sni_state4="true"; fi
                if [ "$cron_covers_domain4" -eq 1 ]; then
                    renew_note4="，续期: acme.sh cron 已就绪"
                elif [ -n "$acme_bin4" ] && [ "$timer_missing4" -eq 0 ] && [ -f "${u_dir4%/}/xray-cert-renew.timer" ]; then
                    renew_note4="，续期: xray-cert-renew.timer 已就绪"
                elif [ "$has_acme_cron4" -eq 1 ]; then
                    renew_note4="，续期: acme.sh cron 已就绪"
                fi
                if [ "$is_acme_ca4" -eq 1 ] && [ -z "$renew_note4" ]; then
                    renew_note4="，acme.sh 托管证书"
                fi

                if [ "$need_renew4" -eq 1 ]; then
                    if [ "$is_short4" -eq 1 ]; then
                        _tls_warns+=("短期 IP 证书即将到期 (仅剩 ${d4} 天 ${h4} 小时 [<48h])")
                    else
                        _tls_warns+=("SSL 证书即将到期 (仅剩 ${d4} 天 ${h4} 小时 [<14天])")
                    fi
                    _tls_hints+=("运行 xm cert renew 检查续期")
                fi
                if [ "$timer_missing4" -eq 1 ] && [ "$cron_covers_domain4" -eq 0 ]; then
                    if [ "$is_short4" -eq 1 ]; then
                        _tls_warns+=("短期 IP 证书尚未启用 6 小时自动续期定时器 (xray-cert-renew.timer)")
                    else
                        _tls_warns+=("尚未启用自动续期守护 (未检测到 xray-cert-renew.timer 或 acme.sh cron 续期任务)")
                    fi
                    _tls_hints+=("执行 xm doctor --fix 自动部署并启用续期定时器")
                fi
                if [ "$sni_desync4" -eq 1 ]; then
                    if [ "$need_renew4" -eq 0 ] && { [ "$timer_missing4" -eq 0 ] || [ "$cron_covers_domain4" -eq 1 ]; }; then
                        cert_ok_prefix4="证书与自动续期正常 (剩余 ${d4} 天 ${h4} 小时${renew_note4})；"
                    fi
                    if [ "$sni_state4" = "true" ]; then
                        _tls_warns+=("${cert_ok_prefix4}旧版 config.json 尚未同步新版防裸 IP 扫描项 rejectUnknownSni=true (${sni_msg4})")
                    else
                        _tls_warns+=("${cert_ok_prefix4}当前裸 IP 证书下 TLS 入站尚未同步 rejectUnknownSni=false (${sni_msg4})")
                    fi
                    _tls_hints+=("直接确认修复或执行 xm doctor --fix 自动同步 rejectUnknownSni 防探测配置")
                fi
                if [ "$ech_desync4" -eq 1 ]; then
                    _tls_warns+=("TLS 入站 ECH 密钥失步 (${ech_msg4})")
                    _tls_hints+=("执行 xm doctor --fix 自动同步 echServerKeys")
                fi

                if [ "${#_tls_warns[@]}" -gt 0 ]; then
                    st4="warn"
                    local _tw="" _th=""
                    for _tw in "${_tls_warns[@]}"; do
                        det4+="${det4:+; }${_tw}"
                    done
                    for _th in "${_tls_hints[@]}"; do
                        hint4+="${hint4:+；}${_th}"
                    done
                else
                    st4="ok"
                    det4="公私钥匹配，证书有效 (剩余 ${d4} 天 ${h4} 小时，rejectUnknownSni=${sni_state4}${renew_note4})"
                fi
            fi
        fi
    fi
    _doc_record "tls_cert" "SSL / 短期 IP 证书、SNI 防探测与 ECH 同步" "$st4" "$fx4" "$det4" "$hint4"

    # --- [5/8] nftables 持久化与 Hysteria2 端口跳跃内核 NAT ---
    local st5="ok" fx5="false" det5="" hint5=""
    local hop_c5="${HY2_HOP_CONF:-${etc_dir}/hy2_hop.conf}" hop_s5="${HY2_HOP_SCRIPT:-${etc_dir}/hy2_hop_apply.sh}"
    local nft_s5="${NFT_PORTS_SCRIPT:-${etc_dir}/nft_ports_apply.sh}"
    local hop_en5="0" hop_rg5=""
    if [ -f "$hop_c5" ]; then
        hop_en5=$(grep -E '^HY2_HOP_ENABLED=' "$hop_c5" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
        hop_rg5=$(grep -E '^HY2_HOP_RANGE=' "$hop_c5" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if [ "$hop_en5" = "1" ]; then
        local hop_live5=0
        if declare -F hy2_is_hop_rule_live >/dev/null 2>&1; then
            if hy2_is_hop_rule_live; then hop_live5=1; fi
        elif { command -v nft >/dev/null 2>&1 && nft list table inet xray_hy2_hop >/dev/null 2>&1; } || \
             { command -v iptables >/dev/null 2>&1 && iptables -t nat -S XRAY_HY2_HOP 2>/dev/null | grep -q 'REDIRECT'; }; then
            hop_live5=1
        fi
        if [ "$hop_live5" -eq 0 ] && [ "$do_fix" -eq 1 ]; then
            if [ -x "$nft_s5" ]; then
                "$nft_s5" start >/dev/null 2>&1 || "$nft_s5" >/dev/null 2>&1 || true
            fi
            if declare -F hy2_ensure_hop_rules_live >/dev/null 2>&1; then
                if hy2_ensure_hop_rules_live >/dev/null 2>&1; then hop_live5=1; fi
            elif [ -x "$hop_s5" ]; then
                if "$hop_s5" start >/dev/null 2>&1; then hop_live5=1; fi
            fi
            if [ "$hop_live5" -eq 1 ]; then fx5="true"; fi
        fi
        if [ "$hop_live5" -eq 1 ]; then
            st5="ok"
            det5="Hysteria2 端口跳跃内核 NAT 转发已生效 (${hop_rg5:-20000-20999}/udp)"
        else
            st5="warn"
            det5="Hysteria2 端口跳跃配置已开启 (${hop_rg5})，但内核 NAT 规则缺失"
            hint5="请执行 xm doctor --fix 或 xm hy2 hop heal 自动补刷"
        fi
    else
        if [ "$do_fix" -eq 1 ] && [ -x "$nft_s5" ]; then
            "$nft_s5" start >/dev/null 2>&1 || "$nft_s5" >/dev/null 2>&1 || true
        fi
        st5="ok"
        det5="防火墙状态正常 (当前未启用 Hysteria2 端口段跳跃)"
    fi
    _doc_record "firewall_hy2" "防火墙持久化与 Hy2 端口跳跃 NAT" "$st5" "$fx5" "$det5" "$hint5"

    # --- [6/8] Cloudflare Tunnel 边缘连接与残留维护锁 ---
    local st6="ok" fx6="false" det6="" hint6=""
    local mlock6="${etc_dir}/.cf_maint.lock" stale_lock6=0
    if [ -f "$mlock6" ]; then
        local lpid6
        lpid6=$(head -n1 "$mlock6" 2>/dev/null | tr -d ' \t\r\n' || true)
        if [ -z "$lpid6" ] || [[ ! "$lpid6" =~ ^[0-9]+$ ]] || ! kill -0 "$lpid6" 2>/dev/null; then
            stale_lock6=1
            if [ "$do_fix" -eq 1 ]; then
                rm -f "$mlock6" 2>/dev/null || true
                if [ ! -f "$mlock6" ]; then
                    stale_lock6=0
                    fx6="true"
                fi
            fi
        fi
    fi

    if is_tunnel_active; then
        local cf_up6=0
        if _doctor_is_cf_alive; then cf_up6=1; fi
        if [ "$cf_up6" -eq 0 ] && [ "$do_fix" -eq 1 ]; then
            if is_systemd; then
                _sync_and_run_systemd_cloudflared restart >/dev/null 2>&1 || true
            else
                start_cloudflared_container >/dev/null 2>&1 || true
                sleep 0.5
            fi
            if _doctor_is_cf_alive; then
                cf_up6=1
                fx6="true"
            fi
        fi
        if [ "$cf_up6" -eq 0 ]; then
            local lock_note6=""
            if [ "$stale_lock6" -eq 1 ]; then
                lock_note6="，且存在残留锁 ${mlock6}"
            fi
            st6="fail"
            det6="Cloudflare Tunnel (cloudflared) 未运行${lock_note6}"
            hint6="请执行 xm doctor --fix 或 xm 8 restart 重启隧道"
        elif [ "$stale_lock6" -eq 1 ]; then
            st6="warn"
            det6="cloudflared 运行中，但检测到失效进程遗留的维护锁 (${mlock6})"
            hint6="请执行 xm doctor --fix 自动清理残留维护锁"
        else
            local ha_note=""
            local mport6="${CF_METRICS_PORT:-43121}"
            if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport6}/ready" >/dev/null 2>&1; then
                local ha_c6
                ha_c6=$(LC_ALL=C curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport6}/metrics" 2>/dev/null | awk '/^cloudflared_tunnel_ha_connections[[:space:]]/{printf "%d", $2; exit}' || true)
                ha_note=" (/ready 就绪${ha_c6:+, HA连接=${ha_c6}})"
            fi
            st6="ok"
            det6="cloudflared 运行中 (${CF_TUNNEL_DOMAIN:-已启用})${ha_note}"
        fi
    else
        if [ "$stale_lock6" -eq 1 ]; then
            st6="warn"
            det6="检测到残留的隧道维护锁文件 (${mlock6})"
            hint6="请执行 xm doctor --fix 自动清理残留维护锁"
        else
            st6="ok"
            det6="当前未启用 Cloudflare Tunnel，无残留维护锁"
        fi
    fi
    _doc_record "cf_tunnel" "Cloudflare Tunnel 与维护锁健康度" "$st6" "$fx6" "$det6" "$hint6"

    # --- [7/8] WARP 双引擎凭据权限与服务就绪度 ---
    local st7="ok" fx7="false" det7="" hint7=""
    local uses_wg7=0 uses_socks7=0 wfile7="${WARP_CACHE_FILE:-${etc_dir}/warp-tunnel.json}" clic7="${WARP_CLIENT_LICENSE_FILE:-${etc_dir}/.warp_client_license}"
    if [ "$only_warp_mode" -eq 1 ]; then
        uses_socks7=1
    elif [ -f "$CONFIG" ]; then
        if grep -q '"wireguard"' "$CONFIG" 2>/dev/null; then uses_wg7=1; fi
        if grep -q '"socks-warp"' "$CONFIG" 2>/dev/null; then uses_socks7=1; fi
    fi
    local bad_wperm7=0 wmode7="" _wf7=""
    for _wf7 in "$wfile7" "$clic7"; do
        [ -f "$_wf7" ] || continue
        local _m7=""
        _m7=$(_doctor_stat_octal "$_wf7")
        [ "$_wf7" = "$wfile7" ] && wmode7="$_m7"
        if [ -n "$_m7" ] && [ $(( 8#$_m7 & 8#077 )) -ne 0 ]; then
            bad_wperm7=1
            if [ "$do_fix" -eq 1 ]; then
                if chmod 600 "$_wf7" 2>/dev/null; then
                    local wmode_after=""
                    wmode_after=$(_doctor_stat_octal "$_wf7")
                    if [ -n "$wmode_after" ] && [ $(( 8#$wmode_after & 8#077 )) -eq 0 ]; then
                        [ "$_wf7" = "$wfile7" ] && wmode7="$wmode_after"
                        fx7="true"
                    elif [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
                        [ "$_wf7" = "$wfile7" ] && wmode7="600"
                        fx7="true"
                    fi
                fi
            fi
        fi
    done
    if [ "$bad_wperm7" -eq 1 ] && [ "$fx7" = "true" ]; then
        bad_wperm7=0
        for _wf7 in "$wfile7" "$clic7"; do
            [ -f "$_wf7" ] || continue
            local _m7chk=""
            _m7chk=$(_doctor_stat_octal "$_wf7")
            if [ -n "$_m7chk" ] && [ $(( 8#$_m7chk & 8#077 )) -ne 0 ] && [[ "${OSTYPE:-}" != msys* && "${OSTYPE:-}" != cygwin* ]]; then
                bad_wperm7=1
            fi
        done
    fi

    if [ "$uses_wg7" -eq 1 ]; then
        if [ "$bad_wperm7" -eq 1 ]; then
            st7="warn"
            det7="内置 WireGuard WARP 已启用，但凭据文件 ${wfile7} 权限过宽 (${wmode7}，应为 600)"
            hint7="请执行 xm doctor --fix 自动收紧为 0600 权限"
        else
            st7="ok"
            det7="内置用户态 WireGuard WARP 已就绪${wmode7:+ (凭据权限 ${wmode7})}"
        fi
    elif [ "$uses_socks7" -eq 1 ]; then
        local warp_alive7=0
        if is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; then
            warp_alive7=1
        elif is_proc_alive warp-svc; then
            warp_alive7=1
        fi
        if [ "$warp_alive7" -eq 0 ] && [ "$do_fix" -eq 1 ] && [ "$deep_mode" -eq 0 ]; then
            if is_systemd; then systemctl restart warp-svc >/dev/null 2>&1 || true; fi
            if command -v warp-cli >/dev/null 2>&1; then
                local _wci
                for _wci in $(seq 1 10); do
                    warp-cli --accept-tos status >/dev/null 2>&1 && break
                    sleep 0.5
                done
                warp-cli --accept-tos mode proxy >/dev/null 2>&1 || warp-cli --accept-tos set-mode proxy >/dev/null 2>&1 || true
                warp-cli --accept-tos connect >/dev/null 2>&1 || true
            fi
            if { is_systemd && systemctl is-active --quiet warp-svc 2>/dev/null; } || is_proc_alive warp-svc; then
                warp_alive7=1
                fx7="true"
            fi
        fi
        if [ "$warp_alive7" -eq 0 ]; then
            st7="warn"
            det7="当前配置使用 socks-warp，但 warp-svc 守护进程未运行"
            hint7="可执行 xm doctor --fix 启动 warp-svc，或执行 xm warp mode wg 切换免守护进程内置 WireGuard"
        elif [ "$bad_wperm7" -eq 1 ]; then
            st7="warn"
            det7="warp-svc 运行中，但缓存文件 ${wfile7} 权限过宽 (${wmode7}，应为 600)"
            hint7="请执行 xm doctor --fix 自动收紧为 0600 权限"
        else
            st7="ok"
            det7="官方 warp-svc 守护进程运行正常"
        fi
    else
        if [ "$bad_wperm7" -eq 1 ]; then
            st7="warn"
            det7="WARP 缓存凭据文件 ${wfile7} 权限过宽 (${wmode7}，应为 600)"
            hint7="请执行 xm doctor --fix 自动收紧为 0600 权限"
        else
            st7="ok"
            det7="当前为纯直连出站配置 (未启用 WARP 分流)"
        fi
    fi

    if [ "$deep_mode" -eq 1 ] && { [ "$uses_wg7" -eq 1 ] || [ "$uses_socks7" -eq 1 ]; }; then
        local deep_res7="" deep_ok7=0 healed_via_fn7=0
        if [ "$uses_wg7" -eq 1 ] || [ "${warp_alive7:-0}" -eq 1 ]; then
            if deep_res7=$(_doctor_probe_live_warp_egress "$uses_wg7" "$uses_socks7" "$wfile7" 2>/dev/null); then
                deep_ok7=1
            fi
        fi
        if [ "$deep_ok7" -eq 0 ] && [ "$do_fix" -eq 1 ]; then
            if ! declare -F warp_self_heal >/dev/null 2>&1; then
                local _self_mod_dir=""
                _self_mod_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)
                if [ -n "$_self_mod_dir" ] && [ -f "${_self_mod_dir}/warp.sh" ]; then
                    . "${_self_mod_dir}/warp.sh" 2>/dev/null || true
                elif [ -f "${XM_LIB_DIR:-/usr/local/lib/xm}/warp.sh" ]; then
                    . "${XM_LIB_DIR:-/usr/local/lib/xm}/warp.sh" 2>/dev/null || true
                fi
            fi
            if declare -F warp_self_heal >/dev/null 2>&1; then
                if warp_self_heal --quiet >/dev/null 2>&1; then
                    healed_via_fn7=1
                    fx7="true"
                    if deep_res7=$(_doctor_probe_live_warp_egress "$uses_wg7" "$uses_socks7" "$wfile7" 2>/dev/null); then
                        deep_ok7=1
                    else
                        deep_ok7=1
                    fi
                fi
            fi
        fi

        if [ "$deep_ok7" -eq 1 ]; then
            local dw7="" dc7="" dip7="" dep7="" deep_badge7=""
            if [ -n "$deep_res7" ]; then
                IFS='|' read -r dw7 dc7 dip7 dep7 <<< "$deep_res7"
                deep_badge7="warp=${dw7:-on}${dc7:+, 机房=${dc7}}${dep7:+, 通道=${dep7}}"
            elif [ "$healed_via_fn7" -eq 1 ]; then
                deep_badge7="已通过 xm warp heal 自动自愈恢复连通"
            fi
            if [ "$bad_wperm7" -eq 0 ]; then
                st7="ok"
                hint7=""
                if [ "$uses_wg7" -eq 1 ]; then
                    det7="内置用户态 WireGuard WARP 深度实测连通 (${deep_badge7:-warp=on})"
                else
                    det7="官方 warp-svc 深度实测连通 (${deep_badge7:-warp=on})"
                fi
            else
                det7="${det7} [深度探针已连通: ${deep_badge7:-warp=on}]"
            fi
        else
            st7="warn"
            if [ "$do_fix" -eq 1 ]; then
                det7="WARP 深度出口探针未连通，且自动自愈 (xm warp heal) 未能恢复可用隧道"
                hint7="请检查宿主机 UDP 出站防火墙或执行 xm warp heal 查看详细排障日志"
            else
                det7="WARP 本地配置存在，但 --deep 真实出口连通性探针失败 (可能为 UDP 2408 阻断或出口失联)"
                hint7="请执行 xm doctor --deep --fix 或 xm warp heal 自动扫描切换可用 Endpoint 并自愈"
            fi
        fi
    fi
    _doc_record "warp_egress" "WARP 双引擎凭据与服务就绪度" "$st7" "$fx7" "$det7" "$hint7"

    # --- [8/8] OpenSSH StrictModes 目录与公钥权限安全 ---
    local st8="ok" fx8="false" det8="" hint8=""
    if declare -F ssh_validate_or_fix_strict_modes >/dev/null 2>&1; then
        if ssh_validate_or_fix_strict_modes --check --quiet >/dev/null 2>&1; then
            st8="ok"
            det8="SSH authorized_keys 与主目录满足 OpenSSH StrictModes 权限规范"
        else
            if [ "$do_fix" -eq 1 ]; then
                if ssh_validate_or_fix_strict_modes --fix --quiet >/dev/null 2>&1 && \
                   ssh_validate_or_fix_strict_modes --check --quiet >/dev/null 2>&1; then
                    st8="ok"
                    fx8="true"
                    det8="已自动修复 SSH 主目录 / .ssh / authorized_keys 的 StrictModes 权限"
                else
                    st8="warn"
                    det8="检测到 SSH StrictModes 目录或公钥权限过宽且存在未自动修复项"
                    hint8="请执行 xm ssh fix-perms 查看详情并修复"
                fi
            else
                st8="warn"
                det8="检测到 SSH 主目录 / .ssh / authorized_keys 权限不符合 StrictModes (可能导致公钥登录被拒)"
                hint8="请执行 xm doctor --fix 或 xm ssh fix-perms 一键修复"
            fi
        fi
    else
        st8="ok"
        det8="SSH StrictModes 检查模块未加载或无异常"
    fi
    _doc_record "ssh_strict_modes" "OpenSSH StrictModes 密钥权限安全" "$st8" "$fx8" "$det8" "$hint8"
    unset -f _doc_record 2>/dev/null || true

    local overall="ok"
    if [ "$warn_cnt" -gt 0 ]; then overall="warn"; fi
    if [ "$fail_cnt" -gt 0 ]; then overall="fail"; fi

    local total_cnt="${#chk_ids[@]}" i=0
    if [ "$json_mode" -eq 1 ]; then
        local checks_json=""
        for ((i = 0; i < total_cnt; i++)); do
            local j_id j_title j_st j_fx j_det j_hint item_j
            j_id=$(_doctor_json_escape "${chk_ids[$i]}")
            j_title=$(_doctor_json_escape "${chk_titles[$i]}")
            j_st=$(_doctor_json_escape "${chk_statuses[$i]}")
            j_fx="${chk_fixed[$i]}"
            j_det=$(_doctor_json_escape "${chk_details[$i]}")
            j_hint=$(_doctor_json_escape "${chk_hints[$i]}")
            item_j="{\"id\":\"${j_id}\",\"title\":\"${j_title}\",\"status\":\"${j_st}\",\"fixed\":${j_fx},\"detail\":\"${j_det}\",\"hint\":\"${j_hint}\"}"
            checks_json+="${checks_json:+,}${item_j}"
        done
        local raw_doc_json
        raw_doc_json="{\"status\":\"${overall}\",\"summary\":{\"total\":${total_cnt},\"ok\":${ok_cnt},\"warn\":${warn_cnt},\"fail\":${fail_cnt},\"fixed\":${fixed_cnt}},\"checks\":[${checks_json}]}"
        if command -v jq >/dev/null 2>&1; then
            printf '%s\n' "$raw_doc_json" | jq .
        else
            printf '%s\n' "$raw_doc_json"
        fi
        if [ "$fail_cnt" -eq 0 ]; then
            return 0
        fi
        return 1
    fi

    local _doc_mode_tag=""
    if [ "$deep_mode" -eq 1 ] && [ "$do_fix" -eq 1 ]; then
        _doc_mode_tag=" (深度自愈 --deep --fix)"
    elif [ "$deep_mode" -eq 1 ]; then
        _doc_mode_tag=" (深度探针 --deep)"
    elif [ "$do_fix" -eq 1 ]; then
        _doc_mode_tag=" (自愈模式 --fix)"
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"
    echo -e "${GREEN}          xm doctor 全栈健康诊断与自愈中心${_doc_mode_tag}          ${PLAIN}"
    echo -e "${BLUE}====================================================================${PLAIN}"
    for ((i = 0; i < total_cnt; i++)); do
        local badge="" fx_tag=""
        if [ "${chk_fixed[$i]}" = "true" ]; then
            fx_tag=" ${CYAN}[已自动修复]${PLAIN}"
        fi
        case "${chk_statuses[$i]}" in
            ok)   badge="${GREEN}[ ✅ 正常 ]${PLAIN}" ;;
            warn) badge="${YELLOW}[ ⚠️ 预警 ]${PLAIN}" ;;
            fail) badge="${RED}[ ❌ 故障 ]${PLAIN}" ;;
        esac
        echo -e "  ${badge} ${CYAN}$((i + 1)). ${chk_titles[$i]}${PLAIN}${fx_tag}"
        echo -e "             ${chk_details[$i]}"
        if [ -n "${chk_hints[$i]}" ] && [ "${chk_statuses[$i]}" != "ok" ]; then
            echo -e "             ${YELLOW}👉 建议: ${chk_hints[$i]}${PLAIN}"
        fi
    done
    echo -e "${BLUE}--------------------------------------------------------------------${PLAIN}"
    echo -e "  诊断汇总: ${GREEN}正常 ${ok_cnt}${PLAIN} | ${YELLOW}预警 ${warn_cnt}${PLAIN} | ${RED}故障 ${fail_cnt}${PLAIN}$([ "$fixed_cnt" -gt 0 ] && printf " | ${CYAN}本次自愈修复 ${fixed_cnt}${PLAIN}" || true)"
    if [ "$do_fix" -eq 0 ] && { [ "$warn_cnt" -gt 0 ] || [ "$fail_cnt" -gt 0 ]; }; then
        echo -e "  💡 一键自动修复可自愈项: ${GREEN}xm doctor --fix${PLAIN} (深度出口自愈: ${GREEN}xm doctor --deep --fix${PLAIN} | JSON: ${CYAN}xm doctor --json${PLAIN})"
    fi
    echo -e "${BLUE}====================================================================${PLAIN}"

    if [ "$interactive_mode" -eq 1 ] && [ "$do_fix" -eq 0 ] && { [ "$warn_cnt" -gt 0 ] || [ "$fail_cnt" -gt 0 ]; }; then
        local _fix_ans=""
        echo ""
        if read_tty -r -p "是否立即一键自动修复以上提示项 (等价于 xm doctor --fix)？[Y/n]: " _fix_ans; then
            _fix_ans=$(printf '%s' "$_fix_ans" | tr -d ' \t\r\n')
            if [[ -z "$_fix_ans" || "$_fix_ans" == "y" || "$_fix_ans" == "Y" ]]; then
                echo ""
                if [ "$deep_mode" -eq 1 ]; then
                    manage_doctor --fix --deep
                else
                    manage_doctor --fix
                fi
                return $?
            fi
            return 2
        fi
    fi

    if [ "$fail_cnt" -eq 0 ]; then
        return 0
    fi
    return 1
}
