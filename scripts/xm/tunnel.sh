#!/bin/bash
# xm 模块: Cloudflare Tunnel (cloudflared) 安装升级、Token 校验、H2/H3 自动测速优选与附加隧道管理

write_cloudflared_unit_local() {
    local proto="${1:-${CF_TUNNEL_PROTOCOL:-auto}}"
    case "$proto" in
        http2|quic|auto) ;;
        *) proto="auto" ;;
    esac
    cat > /etc/systemd/system/cloudflared.service << SERVICE
[Unit]
Description=Cloudflare Tunnel Agent
After=network-online.target xray.service
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=/etc/xray/tunnel.env
ExecStart=/usr/local/bin/cloudflared tunnel --no-autoupdate --edge-ip-version auto --protocol ${proto} run
Restart=on-failure
RestartSec=5s
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
SERVICE
}

detect_cf_arch_local() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l|armv7) echo "arm" ;;
        i386|i686) echo "386" ;;
        *) return 1 ;;
    esac
}

install_cloudflared_local() {
    local cf_arch asset_name cf_url tmp_cf expected="" actual="" sz=0
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构 ($(uname -m))，无法自动安装 cloudflared！${PLAIN}"
        return 1
    fi
    asset_name="cloudflared-linux-${cf_arch}"
    cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/${asset_name}"
    echo -e "${CYAN}>>> 正在下载并校验官方 cloudflared (${cf_arch})...${PLAIN}"
    tmp_cf=$(mktemp)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "$cf_url" -o "$tmp_cf"; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ 下载 cloudflared 失败！${PLAIN}"
        return 1
    fi
    if command -v jq >/dev/null 2>&1; then
        expected=$(curl -fsSL --connect-timeout 8 --max-time 12 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null \
            | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' 2>/dev/null \
            | sed 's/^sha256://' | tr '[:upper:]' '[:lower:]' | tr -d ' \r\n' | head -n1 || true)
    fi
    if [ -n "$expected" ]; then
        actual=$(compute_sha256 "$tmp_cf")
        if [ -n "$actual" ] && [ "$expected" != "$actual" ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared SHA256 校验失败 (期望: ${expected}, 实际: ${actual})！${PLAIN}"
            return 1
        fi
    else
        sz=$(wc -c < "$tmp_cf" 2>/dev/null || echo 0)
        if [ "$sz" -lt 10000000 ]; then
            rm -f "$tmp_cf"
            echo -e "${RED}❌ cloudflared 文件大小异常 (${sz} bytes)！${PLAIN}"
            return 1
        fi
    fi
    chmod 755 "$tmp_cf"
    if ! "$tmp_cf" --version >/dev/null 2>&1; then
        rm -f "$tmp_cf"
        echo -e "${RED}❌ cloudflared 二进制可执行性校验失败！${PLAIN}"
        return 1
    fi
    install -m 755 "$tmp_cf" "$CF_BIN"
    rm -f "$tmp_cf"
}

upgrade_cloudflared() {
    echo -e "${CYAN}>>> 正在检查官方最新 cloudflared 版本...${PLAIN}"
    local cf_arch cur_ver="" latest_tag=""
    if ! cf_arch=$(detect_cf_arch_local); then
        echo -e "${RED}❌ 不支持的系统架构: $(uname -m)${PLAIN}"
        return 1
    fi
    if [ -x "$CF_BIN" ]; then
        cur_ver=$("$CF_BIN" --version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n1 || true)
    fi
    latest_tag=$(curl -fsSL --connect-timeout 10 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" 2>/dev/null | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 || true)
    if [ -z "$latest_tag" ]; then
        latest_tag=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 10 "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null | sed -nE 's#.*/tag/([^/?#]+).*#\1#p' || true)
    fi
    if [ -n "$cur_ver" ] && [ -n "$latest_tag" ] && [ "${cur_ver#v}" = "${latest_tag#v}" ]; then
        echo -e "${GREEN}✅ 当前已是最新版 cloudflared (${cur_ver})，无需重复升级！${PLAIN}"
        return 0
    fi
    if ! install_cloudflared_local; then
        return 1
    fi
    load_tunnel_meta
    if is_tunnel_active; then
        apply_cf_tunnel_service_restart || true
    fi
    echo -e "${GREEN}✅ cloudflared 升级完成！当前版本：$("$CF_BIN" --version 2>/dev/null | head -n1)${PLAIN}"
}

is_tcp_port_occupied_by_other() {
    local port="$1" own_port="${2:-}" line=""
    if command -v ss >/dev/null 2>&1; then
        line=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v netstat >/dev/null 2>&1; then
        line=$(netstat -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    fi
    [ -z "$line" ] && return 1
    if [ -n "$own_port" ] && [ "$port" = "$own_port" ]; then
        line=$(printf '%s\n' "$line" | grep -vE '"xray"|[0-9]+/xray' || true)
        [ -z "$line" ] && return 1
    fi
    echo "$line"
    return 0
}

normalize_and_validate_cf_tunnel_token_xm() {
    local raw="${1:-}" tok="" pad_mod decoded=""
    raw=$(printf '%s' "$raw" | tr -d '\r\n')
    if [[ "$raw" =~ (eyJ[A-Za-z0-9+/=_-]{20,}) ]]; then
        tok="${BASH_REMATCH[1]}"
    else
        tok=$(printf '%s' "$raw" | sed -E 's/^[[:space:]"'\'']+//; s/[[:space:]"'\'']+$//')
    fi
    [ -n "$tok" ] || return 1
    [[ "$tok" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
    tok=$(printf '%s' "$tok" | tr '_-' '/+')
    pad_mod=$(( ${#tok} % 4 ))
    if [ "$pad_mod" -eq 2 ]; then
        tok="${tok}=="
    elif [ "$pad_mod" -eq 3 ]; then
        tok="${tok}="
    elif [ "$pad_mod" -eq 1 ]; then
        return 1
    fi
    decoded=$(printf '%s' "$tok" | base64 -d 2>/dev/null || { command -v openssl >/dev/null 2>&1 && printf '%s' "$tok" | openssl base64 -d -A 2>/dev/null; } || true)
    [ -n "$decoded" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$decoded" | jq -e 'type=="object" and ((.a // "") != "") and ((.t // "") != "") and ((.s // "") != "")' >/dev/null 2>&1 || return 1
    else
        printf '%s' "$decoded" | grep -q '"a"' && printf '%s' "$decoded" | grep -q '"t"' && printf '%s' "$decoded" | grep -q '"s"' || return 1
    fi
    printf '%s' "$tok"
    return 0
}

# ------------------------------------------------------------------------------
# Cloudflare Tunnel H2 (http2 / TCP+BBR) vs H3 (quic / UDP) 实测对比与协议择优
# 采用：
#   1. DNS 预热 + ABBA 双轮对称交错握手 (H2 -> H3 -> H3 -> H2) 消除先后顺序与缓存偏差
#   2. Make-Before-Break 无缝换流（先拉起新测试连接器并就绪，再停旧连接器，避免 0 连接触发 CF 530 缓存抖动）
#   3. 单进程 7-URL HTTP Keep-Alive 复用连接测量纯隧道流耗时 (time_starttransfer - time_pretransfer)，剥离外层 DNS/TLS 握手噪音并剔除单次毛刺峰值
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

_cf_pick_metrics_port() {
    local p
    for p in $(seq 43120 43240); do
        if command -v ss >/dev/null 2>&1; then
            ss -tln 2>/dev/null | grep -qE ":${p}[[:space:]]" || { echo "$p"; return 0; }
        elif command -v netstat >/dev/null 2>&1; then
            netstat -tln 2>/dev/null | grep -qE ":${p}[[:space:]]" || { echo "$p"; return 0; }
        else
            echo "$p"
            return 0
        fi
    done
    echo "43199"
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
    kill -9 "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
}

_cf_stop_existing_service_except() {
    local keep_pid="${1:-}"
    if is_systemd; then
        systemctl stop cloudflared >/dev/null 2>&1 || true
    else
        local p
        for p in $(pgrep -x cloudflared 2>/dev/null || true); do
            [ -n "$keep_pid" ] && [ "$p" = "$keep_pid" ] && continue
            _cf_kill_pid "$p"
        done
    fi
}

_cf_prewarm_dns() {
    local domain="${1:-}" h
    for h in region1.v2.argotunnel.com region2.v2.argotunnel.com $domain; do
        [ -n "$h" ] || continue
        if command -v getent >/dev/null 2>&1; then
            getent ahosts "$h" >/dev/null 2>&1 || true
        else
            curl -sI --connect-timeout 1 --max-time 1 "https://${h}" >/dev/null 2>&1 || true
        fi
    done
}

_cf_start_probe_connector() {
    local proto="$1" token="$2"
    _CUR_PID=""
    _CUR_MPORT=""
    _CUR_LOG=""
    _CUR_READY=0
    _CUR_REG_MS=99999

    [ -x "$CF_BIN" ] || return 1
    [ -n "$token" ] || return 1

    local t0 i
    _CUR_MPORT=$(_cf_pick_metrics_port)
    _CUR_LOG=$(mktemp /tmp/cf-probe-${proto}.XXXXXX.log)

    t0=$(_cf_now_ms)
    TUNNEL_TOKEN="$token" "$CF_BIN" tunnel --no-autoupdate --edge-ip-version auto \
        --protocol "$proto" --metrics "127.0.0.1:${_CUR_MPORT}" run >"$_CUR_LOG" 2>&1 &
    _CUR_PID=$!

    for i in $(seq 1 110); do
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
    local bpid="$1" mport="$2" target_ha="${3:-2}" _hi _ha_cnt
    for _hi in $(seq 1 25); do
        kill -0 "$bpid" 2>/dev/null || return 1
        _ha_cnt=$(curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | awk '/^cloudflared_tunnel_ha_connections[[:space:]]/ {printf "%d", $2; exit}')
        if [ "${_ha_cnt:-0}" -ge "$target_ha" ]; then
            return 0
        fi
        sleep 0.1
    done
    return 0
}

_cf_measure_keepalive_stream_rtt() {
    local proto="$1" domain="$2" bpid="$3" mport="$4"
    _KA_OK=0
    _KA_RTT_MS=99999
    _KA_LOST_PKTS=0

    [ -n "$domain" ] || return 0
    kill -0 "$bpid" 2>/dev/null || return 0

    local _wi wcode warm_ok=0 raw_out parsed
    for _wi in 1 2 3 4 5 6; do
        wcode=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 "https://${domain}/__cf_warm_${proto}_${_wi}_$$" 2>/dev/null || echo "000")
        if _cf_is_tunnel_roundtrip_http_code "$wcode"; then
            warm_ok=1
            break
        fi
        [ "$wcode" = "000" ] && [ "$_wi" -ge 2 ] && break
        sleep 0.4
    done

    if [ "$warm_ok" -eq 1 ]; then
        # 单次 curl 连续请求 7 个路径复用同一条 TLS Keep-Alive 连接：
        # 第 1 个请求负责建连热身（丢弃），第 2~7 个请求用 (time_starttransfer - time_pretransfer) 提取纯隧道内部流往返 RTT，并剔除单次最高毛刺
        raw_out=$(curl -sS \
            -w 'CFPROBE %{http_code} %{time_pretransfer} %{time_starttransfer}\n' \
            --connect-timeout 3 --max-time 14 \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_0_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_1_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_2_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_3_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_4_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_5_$$" \
            -o /dev/null "https://${domain}/__cf_ka_${proto}_6_$$" 2>/dev/null || true)

        parsed=$(printf '%s\n' "$raw_out" | awk '
            /^CFPROBE / {
                idx++
                if (idx == 1) next
                code = $2
                pre = $3 + 0
                st = $4 + 0
                if ((code ~ /^[234][0-9][0-9]$/) || code == "500" || code == "502" || code == "503") {
                    ms = int(((st - pre) * 1000) + 0.5)
                    if (ms < 1) ms = int((st * 1000) + 0.5)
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
                printf "%d %d\n", cnt, avg
            }
        ')
        _KA_OK="${parsed%% *}"
        _KA_RTT_MS="${parsed#* }"
    fi

    if [ "$proto" = "quic" ] && kill -0 "$bpid" 2>/dev/null; then
        _KA_LOST_PKTS=$(curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:${mport}/metrics" 2>/dev/null \
            | awk '/^quic_client_lost_packets/ {sum += $2} END {printf "%d", sum + 0}')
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

    # 仅当 H2 与 H3 双方都拿到了至少 4/6 有效 Keep-Alive 隧道样本时，才使用隧道往返 RTT 评分；
    # 若任一方因域名未绑定或 CF 边缘路由切换 530 未拿到样本，绝不误判为协议故障，统一公平对比双轮 ABBA 边缘握手均值！
    if [ "$h2_ok" -ge 4 ] && [ "$h3_ok" -ge 4 ]; then
        local h2_score h3_score
        h2_score=$(( (h2_rtt * 75 + h2_reg * 15) / 100 + (6 - h2_ok) * 120 ))
        h3_score=$(( (h3_rtt * 75 + h3_reg * 15) / 100 + (6 - h3_ok) * 120 + h3_lost * 25 ))
        # 5ms 稳定死区：QUIC 需显著快于 H2 超过 5 分才选 QUIC，差距 ≤5ms 时优先选复用内核 BBR 且低 CPU 的 H2，杜绝临界抖动来回跳变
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
    local token="$1" domain="${2:-}"
    _CF_BENCH_WINNER="auto"

    echo -e "\n${CYAN}>>> 正在实测对比 Cloudflare Tunnel H2 (http2/TCP+BBR) 与 H3 (quic/UDP) 性能 (ABBA 双轮消偏)...${PLAIN}"
    _cf_prewarm_dns "$domain"

    local h2_r1_ok=0 h2_r1_ms=0 h2_r2_ok=0 h2_r2_ms=0
    local h3_r1_ok=0 h3_r1_ms=0 h3_r2_ok=0 h3_r2_ms=0
    local h2_ok=0 h2_rtt=99999 h3_ok=0 h3_rtt=99999 h3_lost=0
    local pid_h3="" mp_h3="" log_h3="" pid_h2="" mp_h2="" log_h2=""

    # 第 1 轮 (A -> B): 纯边缘握手计时，不中断现有隧道服务
    _cf_start_probe_connector "http2" "$token" || true
    h2_r1_ok="$_CUR_READY"; h2_r1_ms="$_CUR_REG_MS"
    _cf_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    _cf_start_probe_connector "quic" "$token" || true
    h3_r1_ok="$_CUR_READY"; h3_r1_ms="$_CUR_REG_MS"
    _cf_kill_pid "$_CUR_PID"; rm -f "$_CUR_LOG"

    # 第 2 轮 (B -> A): 反向顺序抵消热缓存偏差 + Make-Before-Break 无缝换流测 Keep-Alive 纯隧道流 RTT
    _cf_start_probe_connector "quic" "$token" || true
    h3_r2_ok="$_CUR_READY"; h3_r2_ms="$_CUR_REG_MS"
    pid_h3="$_CUR_PID"; mp_h3="$_CUR_MPORT"; log_h3="$_CUR_LOG"
    if [ "$h3_r2_ok" -eq 1 ] && [ -n "$domain" ]; then
        _cf_wait_ha_connections "$pid_h3" "$mp_h3" 2 || true
        _cf_stop_existing_service_except "$pid_h3"
        sleep 0.3
        _cf_measure_keepalive_stream_rtt "quic" "$domain" "$pid_h3" "$mp_h3"
        h3_ok="$_KA_OK"; h3_rtt="$_KA_RTT_MS"; h3_lost="$_KA_LOST_PKTS"
    fi

    _cf_start_probe_connector "http2" "$token" || true
    h2_r2_ok="$_CUR_READY"; h2_r2_ms="$_CUR_REG_MS"
    pid_h2="$_CUR_PID"; mp_h2="$_CUR_MPORT"; log_h2="$_CUR_LOG"
    if [ "$h2_r2_ok" -eq 1 ] && [ -n "$domain" ]; then
        _cf_wait_ha_connections "$pid_h2" "$mp_h2" 2 || true
        _cf_kill_pid "$pid_h3"; pid_h3=""; rm -f "$log_h3"
        _cf_stop_existing_service_except "$pid_h2"
        sleep 0.3
        _cf_measure_keepalive_stream_rtt "http2" "$domain" "$pid_h2" "$mp_h2"
        h2_ok="$_KA_OK"; h2_rtt="$_KA_RTT_MS"
    fi

    _cf_kill_pid "$pid_h3"; [ -n "$log_h3" ] && rm -f "$log_h3"
    _cf_kill_pid "$pid_h2"; [ -n "$log_h2" ] && rm -f "$log_h2"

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
        echo -e "  ${RED}●${PLAIN} H2 (http2 / TCP+BBR) : ${RED}连接超时或失败 (0/2)${PLAIN}"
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

    if [ "$_CF_BENCH_WINNER" = "http2" ]; then
        if [ "$h3_rcnt" -lt "$h2_rcnt" ]; then
            echo -e "${GREEN}✅ 自动优选结果: H2 (http2) — QUIC/UDP 连接不稳定，已锁定 TCP+BBR 通道！${PLAIN}"
        else
            echo -e "${GREEN}✅ 自动优选结果: H2 (http2 / 内核 TCP+BBR 更快更稳)${PLAIN}"
        fi
    elif [ "$_CF_BENCH_WINNER" = "quic" ]; then
        echo -e "${GREEN}✅ 自动优选结果: H3 (quic / UDP 综合响应明显更快)${PLAIN}"
    else
        echo -e "${YELLOW}⚠️ 两项探测均未在限时内就绪，已回退为 cloudflared 默认 auto 模式。${PLAIN}"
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
        *)                           return 1 ;;
    esac
}

prompt_cf_tunnel_proto_choice() {
    local cur_p="${CF_TUNNEL_PROTOCOL:-auto}"
    local cur_m="${CF_TUNNEL_PROTO_MODE:-auto}"
    echo -e "\n${CYAN}请选择 cloudflared 隧道传输协议 (当前: $(cf_tunnel_proto_label "$cur_p" "$cur_m")):${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 自动实测对比 H2 (http2) 与 H3 (quic)，哪个更快选哪个 ${GREEN}[默认推荐]${PLAIN}"
    echo -e "  ${GREEN}2.${PLAIN} 手动指定 ${CYAN}http2${PLAIN} (H2 / TCP 7844，复用系统内核 TCP BBR，低 CPU 抗 UDP 限速)"
    echo -e "  ${GREEN}3.${PLAIN} 手动指定 ${CYAN}quic${PLAIN}  (H3 / UDP 7844，无 TCP 队头阻塞)"
    local p_choice=""
    while true; do
        read_tty -p "请输入选项 [1-3，回车默认 1]: " p_choice || return 1
        [ -z "$p_choice" ] && p_choice="1"
        if _INPUT_CF_PROTO_CHOICE=$(cf_normalize_proto_choice "$p_choice"); then
            break
        fi
        echo -e "${RED}❌ 输入无效，请输入 1、2 或 3！${PLAIN}"
    done
}

prompt_tunnel_fields() {
    local ask_port="${1:-0}"
    local default_port="${2:-${CF_LOCAL_PORT:-8080}}"
    local port_xc="${3:-}"
    local port_h3="${4:-}"
    local ask_proto="${5:-1}"
    local input_token input_domain input_port conflict

    while true; do
        if [ -n "$TUNNEL_TOKEN" ]; then
            read_tty -p "请输入 Cloudflare Tunnel Token [回车保持现有]: " input_token || return 1
            [ -z "$input_token" ] && input_token="$TUNNEL_TOKEN"
        else
            read_tty -p "请输入 Cloudflare Tunnel Token (隧道密钥): " input_token || return 1
        fi
        _INPUT_CF_TOKEN=$(echo "$input_token" | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        local _norm_cf_tok=""
        if [ -z "$_INPUT_CF_TOKEN" ]; then
            echo -e "${RED}❌ Token 不能为空，请从 Cloudflare Zero Trust 控制台复制！${PLAIN}"
        elif _norm_cf_tok=$(normalize_and_validate_cf_tunnel_token_xm "$_INPUT_CF_TOKEN"); then
            _INPUT_CF_TOKEN="$_norm_cf_tok"
            break
        else
            echo -e "${RED}❌ Tunnel Token 无效！（注意：请勿填成 Cloudflare DNS API Token 或隧道 UUID；请复制 Zero Trust -> Networks -> Tunnels -> Configure 中以 eyJh 开头的完整隧道 Token，也可直接粘贴整条 cloudflared service install 命令）${PLAIN}"
        fi
    done

    while true; do
        if [ -n "$CF_TUNNEL_DOMAIN" ]; then
            read_tty -p "请输入绑定的隧道域名 (如 node.example.com) [回车保持现有: ${CF_TUNNEL_DOMAIN}]: " input_domain || return 1
            [ -z "$input_domain" ] && input_domain="$CF_TUNNEL_DOMAIN"
        else
            read_tty -p "请输入 Cloudflare 绑定的隧道域名 (如 node.example.com): " input_domain || return 1
        fi
        _INPUT_CF_DOMAIN=$(echo "$input_domain" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//' | tr -d ' \r\n"'\''' | tr '[:upper:]' '[:lower:]')
        if [ -z "$_INPUT_CF_DOMAIN" ]; then
            echo -e "${RED}❌ 隧道域名不能为空！${PLAIN}"
        elif [[ ! "$_INPUT_CF_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            echo -e "${RED}❌ 隧道域名格式无效 (${_INPUT_CF_DOMAIN})，请重新输入！${PLAIN}"
        else
            break
        fi
    done

    _INPUT_CF_PORT="$default_port"
    if [ "$ask_port" = "1" ]; then
        while true; do
            read_tty -p "请输入本地 Xray 隧道监听端口 [默认 ${default_port}]: " input_port || return 1
            [ -z "$input_port" ] && input_port="$default_port"
            if [[ ! "$input_port" =~ ^[0-9]+$ ]] || [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                echo -e "${RED}❌ 端口必须是 1-65535 之间的数字！${PLAIN}"
                continue
            fi
            if [ "$input_port" = "$port_xc" ] || [ "$input_port" = "$port_h3" ]; then
                echo -e "${RED}❌ 本地隧道端口 (${input_port}) 不能与原生入站端口 (${port_xc}/${port_h3}) 冲突！${PLAIN}"
                continue
            fi
            conflict=$(is_tcp_port_occupied_by_other "$input_port" "$default_port" || true)
            if [ -n "$conflict" ]; then
                echo -e "${RED}❌ TCP 端口 ${input_port} 已被其他进程占用: ${conflict}${PLAIN}"
                continue
            fi
            _INPUT_CF_PORT="$input_port"
            break
        done
    fi

    _INPUT_CF_PROTO_CHOICE="auto_bench"
    if [ "$ask_proto" = "1" ]; then
        prompt_cf_tunnel_proto_choice || return 1
    fi
}

save_tunnel_meta_and_env() {
    local token="$1" domain="$2" port="$3" mode="${4:-0}" enabled="${5:-1}" warp="${6:-1}"
    local proto="${7:-${CF_TUNNEL_PROTOCOL:-auto}}"
    local proto_mode="${8:-${CF_TUNNEL_PROTO_MODE:-auto}}"
    case "$proto" in http2|quic|auto) ;; *) proto="auto" ;; esac
    case "$proto_mode" in manual|auto) ;; *) proto_mode="auto" ;; esac
    CF_TUNNEL_PROTOCOL="$proto"
    CF_TUNNEL_PROTO_MODE="$proto_mode"

    mkdir -p "$(dirname "$TUNNEL_CONF")"
    cat > "$TUNNEL_CONF" << EOF
CF_TUNNEL_DOMAIN="${domain}"
CF_LOCAL_PORT="${port}"
TUNNEL_MODE="${mode}"
CF_TUNNEL_ENABLED="${enabled}"
WARP_ENABLED="${warp}"
CF_TUNNEL_PROTOCOL="${proto}"
CF_TUNNEL_PROTO_MODE="${proto_mode}"
EOF
    chmod 600 "$TUNNEL_CONF"

    cat > "$TUNNEL_ENV" << EOF
TUNNEL_TOKEN=${token}
EOF
    chmod 600 "$TUNNEL_ENV"
}

stop_cf_tunnel_service_quiet() {
    if is_systemd; then
        systemctl stop cloudflared >/dev/null 2>&1 || true
    else
        stop_proc_graceful cloudflared
    fi
}

apply_cf_tunnel_service_restart() {
    if is_systemd; then
        write_cloudflared_unit_local "$CF_TUNNEL_PROTOCOL"
        systemctl daemon-reload
        systemctl enable cloudflared 2>/dev/null || true
        systemctl reset-failed cloudflared >/dev/null 2>&1 || true
        if ! systemctl restart cloudflared || ! { sleep 1; systemctl is-active --quiet cloudflared; }; then
            echo -e "${YELLOW}⚠️ cloudflared 启动异常，最近错误日志：${PLAIN}"
            journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
            return 1
        fi
    else
        stop_proc_graceful cloudflared
        start_cloudflared_container
        sleep 1
        if ! is_proc_alive cloudflared; then
            echo -e "${YELLOW}⚠️ cloudflared 进程启动异常，最近错误日志：${PLAIN}"
            tail -n 15 /var/log/cloudflared.log 2>/dev/null || true
            return 1
        fi
    fi
    return 0
}

resolve_cf_proto_choice_with_optional_bench() {
    local choice="$1" token="$2" domain="$3" pause_active="${4:-0}"
    _RESOLVED_CF_PROTO="auto"
    _RESOLVED_CF_PROTO_MODE="auto"
    case "$choice" in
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
            if [ "$pause_active" = "1" ]; then
                trap 'apply_cf_tunnel_service_restart >/dev/null 2>&1 || true; trap - INT TERM' INT TERM
            fi
            cf_tunnel_benchmark_protocol "$token" "$domain"
            if [ "$pause_active" = "1" ]; then
                trap - INT TERM
            fi
            _RESOLVED_CF_PROTO="$_CF_BENCH_WINNER"
            _RESOLVED_CF_PROTO_MODE="auto"
            ;;
    esac
}

manage_cf_tunnel_proto() {
    local arg="${1:-}"
    load_tunnel_meta
    if ! is_tunnel_active || [ -z "$TUNNEL_TOKEN" ]; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel 或未配置 Token，请先开启隧道 (xm tunnel enable / xm token)！${PLAIN}"
        return 1
    fi
    [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

    local choice=""
    if [ -n "$arg" ]; then
        if ! choice=$(cf_normalize_proto_choice "$arg"); then
            echo -e "${RED}❌ 无效的协议参数: ${arg}${PLAIN}"
            echo "用法: xm tunnel proto [auto|http2|h2|quic|h3|default]"
            return 1
        fi
    else
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}     Cloudflare Tunnel H2 / H3 协议测速与切换     ${PLAIN}"
        echo -e "     当前协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 自动实测对比 H2 (http2) 与 H3 (quic) 并择优切换 ${GREEN}[推荐]${PLAIN}"
        echo -e " ${GREEN}2.${PLAIN} 手动指定 H2 (${CYAN}http2${PLAIN} - TCP 7844 / 复用系统内核 BBR / 低 CPU)"
        echo -e " ${GREEN}3.${PLAIN} 手动指定 H3 (${CYAN}quic${PLAIN}  - UDP 7844 / 无 TCP 队头阻塞)"
        echo -e " ${GREEN}4.${PLAIN} 恢复 cloudflared 原生默认 (${CYAN}auto${PLAIN})"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c=""
        read_tty -p "请输入选项 [0-4]: " c || return 1
        case "$c" in
            1) choice="auto_bench" ;;
            2) choice="http2" ;;
            3) choice="quic" ;;
            4) choice="cf_auto" ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    resolve_cf_proto_choice_with_optional_bench "$choice" "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" 1
    save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "1" "${WARP_ENABLED:-1}" "$_RESOLVED_CF_PROTO" "$_RESOLVED_CF_PROTO_MODE"
    apply_cf_tunnel_service_restart || return 1
    echo -e "${GREEN}✅ cloudflared 隧道协议已切换为: $(cf_tunnel_proto_label "$CF_TUNNEL_PROTOCOL" "$CF_TUNNEL_PROTO_MODE")${PLAIN}"
}

update_tunnel_token() {
    load_tunnel_meta
    if ! is_tunnel_active; then
        echo -e "${YELLOW}⚠️ 当前尚未启用 Cloudflare Tunnel。若要在标准 VPS 模式开启附加隧道，请运行 xm tunnel enable。${PLAIN}"
        return 1
    fi

    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}     更新 Cloudflare Tunnel 隧道密钥与协议        ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    prompt_tunnel_fields 0 "${CF_LOCAL_PORT:-8080}" "" "" 1 || return 1

    [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

    TUNNEL_TOKEN="$_INPUT_CF_TOKEN"
    CF_TUNNEL_DOMAIN="$_INPUT_CF_DOMAIN"
    CF_TUNNEL_ENABLED="1"

    resolve_cf_proto_choice_with_optional_bench "$_INPUT_CF_PROTO_CHOICE" "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" 1
    save_tunnel_meta_and_env "$TUNNEL_TOKEN" "$CF_TUNNEL_DOMAIN" "${CF_LOCAL_PORT:-8080}" "${TUNNEL_MODE:-0}" "1" "${WARP_ENABLED:-1}" "$_RESOLVED_CF_PROTO" "$_RESOLVED_CF_PROTO_MODE"

    apply_cf_tunnel_service_restart || true
    echo -e "${GREEN}✅ Cloudflare 隧道配置与传输协议已更新并重启！${PLAIN}"
    show_info
}

manage_native_tunnel() {
    local sub="${1:-}"
    local flag="${2:-}"
    load_tunnel_meta

    if [ "$TUNNEL_MODE" = "1" ]; then
        if [ -z "$sub" ]; then
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}     容器/NAT 模式 Cloudflare Tunnel 隧道管理     ${PLAIN}"
            echo -e "     绑定域名: ${CYAN}${CF_TUNNEL_DOMAIN:-未知} -> 127.0.0.1:${CF_LOCAL_PORT:-8080}${PLAIN}"
            echo -e "     回源协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 修改 / 更新 Tunnel Token 与域名 (token)"
            echo -e " ${GREEN}2.${PLAIN} 测速优选 / 手动切换 H2(http2)·H3(quic) 协议 (proto)"
            echo -e " ${GREEN}3.${PLAIN} 查看隧道运行状态 (status)"
            echo -e " ${GREEN}4.${PLAIN} 升级 cloudflared 客户端内核 (update-core)"
            echo -e " ${YELLOW}0.${PLAIN} 返回"
            echo -e "${BLUE}==================================================${PLAIN}"
            local tc=""
            read_tty -p "请输入选项 [0-4]: " tc || return 1
            case "$tc" in
                1) sub="update" ;;
                2) sub="proto" ;;
                3) sub="status" ;;
                4) sub="update-core" ;;
                0) return 0 ;;
                *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
            esac
        fi
        case "$sub" in
            status) status_xray; return $? ;;
            proto|protocol) manage_cf_tunnel_proto "$flag"; return $? ;;
            http2|h2|quic|h3|bench|test) manage_cf_tunnel_proto "$sub"; return $? ;;
            update-core|upgrade) upgrade_cloudflared; return $? ;;
            enable|update|token) update_tunnel_token; return $? ;;
            *)
                echo -e "${YELLOW}💡 当前处于纯容器/NAT 穿透模式，隧道为基础入栈不可关闭。${PLAIN}"
                echo "用法: xm tunnel [token|proto [auto|http2|quic]|status|update-core]"
                return 1
                ;;
        esac
    fi

    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG，请先安装 Xray！${PLAIN}"; return 1; }

    local has_xt="0" cur_port cur_path
    cur_port=$(get_inbound_field "xhttp-tunnel-in" "port")
    cur_path=$(get_inbound_field "xhttp-tunnel-in" "path")
    [ -n "$cur_path" ] && has_xt="1"

    if [ -z "$sub" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}     标准 VPS Cloudflare Tunnel 附加隧道管理      ${PLAIN}"
        if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt" = "1" ]; then
            echo -e "     当前状态: ${GREEN}已开启${PLAIN} (${CYAN}${CF_TUNNEL_DOMAIN:-未知} -> 127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN})"
            echo -e "     回源协议: ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
        else
            echo -e "     当前状态: ${YELLOW}未开启 (仅原生 443/8443 双栈)${PLAIN}"
        fi
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 开启 / 更新 Cloudflare Tunnel 附加隧道 (enable)"
        echo -e " ${GREEN}2.${PLAIN} 查看附加隧道状态与配置 (status)"
        echo -e " ${GREEN}3.${PLAIN} 测速优选 / 手动切换 H2(http2)·H3(quic) 协议 (proto)"
        echo -e " ${GREEN}4.${PLAIN} 升级 cloudflared 客户端内核 (update-core)"
        echo -e " ${RED}5.${PLAIN} 关闭并移除 Cloudflare Tunnel 附加隧道 (disable)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c
        read_tty -p "请输入选项 [0-5]: " c || return 1
        case "$c" in
            1) sub="enable" ;;
            2) sub="status" ;;
            3) sub="proto" ;;
            4) sub="update-core" ;;
            5) sub="disable" ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
    fi

    case "$sub" in
        status)
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}       标准 VPS Cloudflare Tunnel 状态            ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            if [ "$CF_TUNNEL_ENABLED" = "1" ] || [ "$has_xt" = "1" ]; then
                echo -e "  附加隧道状态  : ${GREEN}已启用${PLAIN}"
                echo -e "  隧道绑定域名  : ${CYAN}${CF_TUNNEL_DOMAIN:-未设置}${PLAIN}"
                echo -e "  隧道回源协议  : ${CYAN}$(cf_tunnel_proto_label)${PLAIN}"
                echo -e "  本地回源监听  : ${CYAN}127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN}"
                echo -e "  隧道入站路径  : ${CYAN}${cur_path:-未知}${PLAIN}"
                echo -e "  Zero Trust配置: ${GREEN}HTTP -> 127.0.0.1:${cur_port:-$CF_LOCAL_PORT}${PLAIN}"
                if is_systemd; then
                    echo -e "\n${CYAN}>>> cloudflared 服务状态:${PLAIN}"
                    systemctl status cloudflared --no-pager || true
                    if ! systemctl is-active --quiet cloudflared 2>/dev/null; then
                        echo -e "\n${YELLOW}>>> cloudflared 最近错误日志:${PLAIN}"
                        journalctl -u cloudflared -n 15 --no-pager 2>/dev/null || true
                    fi
                else
                    echo -e "\n${CYAN}>>> cloudflared 进程状态:${PLAIN}"
                    local live_cf_st
                    live_cf_st=$(list_live_procs cloudflared)
                    [ -n "$live_cf_st" ] && echo "$live_cf_st" || echo "cloudflared 未运行"
                fi
            else
                echo -e "  附加隧道状态  : ${YELLOW}未启用${PLAIN}"
                echo -e "  提示          : 运行 ${GREEN}xm tunnel enable${PLAIN} 可随时开启第 4 个隧道优选节点。"
            fi
            echo -e "${BLUE}==================================================${PLAIN}"
            ;;
        proto|protocol)
            manage_cf_tunnel_proto "$flag"
            ;;
        http2|h2|quic|h3|bench|test)
            manage_cf_tunnel_proto "$sub"
            ;;
        enable|update|on)
            if ! command -v jq >/dev/null 2>&1; then
                echo -e "${RED}❌ 未检测到 jq，请先安装 jq (apt/yum install -y jq) 后重试！${PLAIN}"
                return 1
            fi
            local uuid port_xc port_h3 default_port xt_path tmp_dir tmp_cfg
            uuid=$(get_inbound_field "" "uuid")
            if [ -z "$uuid" ]; then
                echo -e "${RED}❌ 未能从 $CONFIG 解析到现有 UUID！${PLAIN}"
                return 1
            fi
            port_xc=$(get_inbound_field "xhttp-cdn-443-in" "port")
            port_h3=$(get_inbound_field "xhttp-h3-in" "port")
            default_port="${cur_port:-${CF_LOCAL_PORT:-8080}}"

            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}     开启 / 更新 Cloudflare Tunnel 附加隧道       ${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            prompt_tunnel_fields 1 "$default_port" "$port_xc" "$port_h3" 1 || return 1

            [ ! -x "$CF_BIN" ] && { install_cloudflared_local || return 1; }

            xt_path="${cur_path:-/${uuid}-xt}"
            tmp_dir=$(mktemp -d)
            tmp_cfg="${tmp_dir}/config.json"
            jq --arg uuid "$uuid" --arg path "$xt_path" --argjson port "$_INPUT_CF_PORT" '
                .inbounds = ((.inbounds // []) |
                    if any(.tag == "xhttp-tunnel-in") then
                        map(if .tag == "xhttp-tunnel-in" then
                            .listen = "127.0.0.1" |
                            .port = $port |
                            .streamSettings.security = "none" |
                            .streamSettings.xhttpSettings.path = $path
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
                                "sockopt": {"trustedXForwardedFor": ["CF-Connecting-IP"]},
                                "xhttpSettings": {"mode": "auto", "path": $path}
                            },
                            "sniffing": {
                                "enabled": true,
                                "destOverride": ["http", "tls", "quic"],
                                "metadataOnly": false
                            }
                        }]
                    end)
            ' "$CONFIG" > "$tmp_cfg"

            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
                rm -rf "$tmp_dir"
                echo -e "${RED}❌ 新配置语法测试失败，已取消更改！${PLAIN}"
                return 1
            fi
            chmod 600 "$tmp_cfg"
            mv -f "$tmp_cfg" "$CONFIG"
            rm -rf "$tmp_dir"

            resolve_cf_proto_choice_with_optional_bench "$_INPUT_CF_PROTO_CHOICE" "$_INPUT_CF_TOKEN" "$_INPUT_CF_DOMAIN" 1
            save_tunnel_meta_and_env "$_INPUT_CF_TOKEN" "$_INPUT_CF_DOMAIN" "$_INPUT_CF_PORT" "0" "1" "${WARP_ENABLED:-1}" "$_RESOLVED_CF_PROTO" "$_RESOLVED_CF_PROTO_MODE"
            if is_systemd; then
                write_cloudflared_unit_local "$CF_TUNNEL_PROTOCOL"
                systemctl daemon-reload
                systemctl enable cloudflared 2>/dev/null || true
            fi
            restart_xray || return 1
            echo -e "${GREEN}✅ 标准 VPS 的 Cloudflare Tunnel 附加隧道已开启/更新！${PLAIN}"
            show_info
            ;;
        disable|off|remove)
            if [ "$CF_TUNNEL_ENABLED" != "1" ] && [ "$has_xt" != "1" ] && [ ! -f "$TUNNEL_ENV" ]; then
                echo -e "${YELLOW}💡 当前标准 VPS 未开启 Cloudflare Tunnel 附加隧道，无需关闭。${PLAIN}"
                return 0
            fi
            if ! command -v jq >/dev/null 2>&1; then
                echo -e "${RED}❌ 当前系统缺少 jq，无法安全修改 $CONFIG 移除隧道入站！${PLAIN}"
                return 1
            fi
            if [ "$flag" != "--yes" ]; then
                local confirm=""
                read_tty -p "⚠️ 确认关闭并移除标准 VPS 的 Cloudflare Tunnel 附加隧道吗？(y/n): " confirm || return 0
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
            chmod 600 "$tmp_cfg"
            mv -f "$tmp_cfg" "$CONFIG"
            rm -rf "$tmp_dir"

            if is_systemd; then
                systemctl stop cloudflared 2>/dev/null || true
                systemctl disable cloudflared 2>/dev/null || true
                rm -f /etc/systemd/system/cloudflared.service
                systemctl daemon-reload
            else
                stop_proc_graceful cloudflared
            fi

            rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" /var/log/cloudflared.log
            restart_xray || return 1
            echo -e "${GREEN}✅ 已关闭并移除 Cloudflare Tunnel 附加隧道，恢复纯标准原生 VPS 模式！${PLAIN}"
            show_info
            ;;
        update-core|upgrade)
            upgrade_cloudflared
            ;;
        *)
            echo "用法: xm tunnel [enable|status|proto [auto|http2|quic]|disable|update-core]"
            return 1
            ;;
    esac
}
