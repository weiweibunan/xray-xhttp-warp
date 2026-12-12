#!/bin/bash
# xm 模块: Cloudflare WARP 客户端 (warp-cli) 与容器内置 WireGuard 管理

warp_print_help() {
    echo "=================================================="
    echo "       Cloudflare WARP 管理 (已集成至 xm warp)    "
    echo "=================================================="
    echo "xm warp               打开交互式 WARP 管理菜单"
    echo "xm warp status        查看当前连接状态 (兼容 warp status)"
    echo "xm warp test [端口]   测试 IPv4 & IPv6 出口 (兼容 warp test)"
    echo "xm warp info          查看注册信息与设备 ID"
    echo "xm warp start         启动连接 (connect)"
    echo "xm warp stop          断开连接 (disconnect)"
    echo "xm warp restart       重启连接"
    echo "xm warp port 40000    修改 SOCKS5 端口并同步 Xray 配置"
    echo "xm warp register      注册 WARP 客户端"
    echo "xm warp unregister    注销当前注册设备"
    echo "xm warp autostart on|off  开关开机自动连接服务"
    echo "xm warp logs [行数]   查看 warp-svc 后台日志"
    echo "xm warp update        无 GUI 精简升级官方 cloudflare-warp"
    echo "=================================================="
}

warp_detect_socks_port() {
    local custom="${1:-}" cli="${2:-}"
    if [ -n "$custom" ]; then
        echo "$custom"
        return 0
    fi
    local port=""
    if [ -n "$cli" ]; then
        port=$("$cli" --accept-tos settings 2>/dev/null | grep -iE 'WarpProxy on port|proxy port|local proxy port' | grep -oE '[0-9]+' | tail -n1 || true)
    fi
    if [ -z "$port" ] && [ -f "$CONFIG" ]; then
        port=$(grep -A6 '"socks-warp"' "$CONFIG" 2>/dev/null | grep -oE '"port"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+' | head -n1 || true)
    fi
    echo "${port:-40000}"
}

warp_sync_xray_socks_port() {
    local new_port="$1"
    [ -f "$CONFIG" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    jq -e '.outbounds[]? | select(.tag == "socks-warp")' "$CONFIG" >/dev/null 2>&1 || return 0

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    jq --argjson p "$new_port" '
        .outbounds |= map(if .tag == "socks-warp" and (.settings.servers | length) > 0 then .settings.servers[0].port = $p else . end)
    ' "$CONFIG" > "$tmp_cfg"
    if XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$CONFIG"
        rm -rf "$tmp_dir"
        restart_xray_only
        echo -e "${GREEN}✅ 已同步更新 Xray socks-warp 出站端口为 ${new_port} 并重载服务。${PLAIN}"
    else
        rm -rf "$tmp_dir"
        echo -e "${YELLOW}⚠️ 同步更新 $CONFIG 失败，请手动检查端口配置。${PLAIN}"
    fi
}

warp_upgrade_pkg() {
    local cli="$1"
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统不支持 apt-get 更新！${PLAIN}"
        return 1
    fi
    local repo_url="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
    local script_dir tmp_common="" rc=0
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    if [ -f "${script_dir}/common.sh" ]; then
        (
            . "${script_dir}/common.sh"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
    elif [ -f "${script_dir}/scripts/common.sh" ]; then
        (
            . "${script_dir}/scripts/common.sh"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
    else
        tmp_common=$(mktemp /tmp/xm-warp-common.XXXXXX.sh)
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${repo_url}/scripts/common.sh" -o "$tmp_common"; then
            rm -f "$tmp_common"
            echo -e "${RED}❌ 下载公共函数库 scripts/common.sh 失败！${PLAIN}"
            return 1
        fi
        (
            . "$tmp_common"
            setup_cloudflare_warp_repo && install_cloudflare_warp_headless
        ) || rc=$?
        rm -f "$tmp_common"
    fi
    [ "$rc" -eq 0 ] || return "$rc"

    systemctl restart warp-svc 2>/dev/null || true
    for _i in $(seq 1 15); do
        "$cli" --accept-tos status >/dev/null 2>&1 && break
        sleep 1
    done
    "$cli" --accept-tos connect 2>/dev/null || true
}

warp_wg_decode_reserved() {
    local b64="$1"
    [ -z "$b64" ] && return 0
    local bytes
    bytes=$(printf '%s' "$b64" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true)
    set -- $bytes
    if [ "$#" -eq 3 ]; then
        echo "[${1}, ${2}, ${3}]"
    fi
}

warp_show_container_wireguard() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}    WARP 内置 WireGuard 出站状态 (容器/穿透模式)  ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 && jq -e '.outbounds[]? | select(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1; then
        local wg_ep wg_addrs wg_outs wg_rules
        wg_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "未知"' "$CONFIG" 2>/dev/null)
        wg_addrs=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | (.settings.address // []) | join(", ")][0]) // "未知"' "$CONFIG" 2>/dev/null)
        wg_outs=$(jq -r '[.outbounds[]? | select(.tag=="warp-ipv6-out" or .tag=="warp-v6v4-out" or .tag=="warp-ipv4-out") | "\(.tag)(\(.streamSettings.sockopt.domainStrategy // "AsIs"))"] | join(", ")' "$CONFIG" 2>/dev/null)
        wg_rules=$(jq -r '[(.routing.rules // [])[] | select(.outboundTag | startswith("warp-")) | "\(.outboundTag): \((.domain // .ip // ["custom"]) | join(","))"] | join(" | ")' "$CONFIG" 2>/dev/null)
        echo -e "  运行方式 : ${CYAN}Xray 内置用户态 WireGuard (noKernelTun)${PLAIN} — 免 warp-svc"
        echo -e "  隧道地址 : ${CYAN}${wg_addrs}${PLAIN}"
        echo -e "  Endpoint : ${CYAN}${wg_ep}${PLAIN}"
        echo -e "  可用出口 : ${GREEN}${wg_outs:-warp-out}${PLAIN}"
        echo -e "  当前分流 : ${YELLOW}${wg_rules:-未配置}${PLAIN}"
    else
        echo -e "  当前状态 : ${YELLOW}未启用内置 WireGuard WARP 出站${PLAIN}"
        echo -e "  启用方式 : 执行 ${GREEN}xm warp register${PLAIN} 可一键向 Cloudflare 注册并启用 WARP 分流！"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

warp_wg_test() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    local wg_out
    wg_out=$(jq -c '([.outbounds[]? | select(.protocol=="wireguard")][0]) // empty' "$CONFIG" 2>/dev/null || true)
    if [ -z "$wg_out" ]; then
        echo -e "${RED}❌ 当前配置未包含 WireGuard WARP 出站，请先执行 'xm warp register' 注册启用！${PLAIN}"
        return 1
    fi
    local ep
    ep=$(echo "$wg_out" | jq -r '.settings.peers[0].endpoint // "未知"')
    echo -e "${CYAN}>>> 正在启动轻量沙箱测试内置 WireGuard WARP (Endpoint: ${ep}) 双栈连通性...${PLAIN}"
    (
        set +e
        local tmp_dir tmp_cfg tmp_log tmp_pid="" p_test v4_out="" v6_out="" rc_test=0
        tmp_dir=$(mktemp -d /tmp/xm-wg-test.XXXXXX)
        tmp_cfg="${tmp_dir}/wg_test.json"
        tmp_log="${tmp_dir}/wg_test.log"
        _wg_test_cleanup() {
            if [ -n "$tmp_pid" ] && kill -0 "$tmp_pid" 2>/dev/null; then
                kill "$tmp_pid" 2>/dev/null || true
                wait "$tmp_pid" 2>/dev/null || true
            fi
            rm -rf "$tmp_dir"
        }
        trap _wg_test_cleanup EXIT

        p_test=$(ech_pick_free_local_port "")
        jq -cn --argjson p "$p_test" --argjson wg "$wg_out" '
            ($wg | .tag = "wg-test-out") as $wgo
            | {
                log: {loglevel: "warning"},
                inbounds: [{tag: "socks-in", listen: "127.0.0.1", port: $p, protocol: "socks", settings: {udp: true}}],
                outbounds: [$wgo],
                routing: {domainStrategy: "AsIs", rules: [{type: "field", inboundTag: ["socks-in"], outboundTag: "wg-test-out"}]}
              }
        ' > "$tmp_cfg"

        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
            echo -e "${RED}❌ WireGuard 沙箱配置校验失败！${PLAIN}"
            exit 1
        fi
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -c "$tmp_cfg" >"$tmp_log" 2>&1 &
        tmp_pid=$!

        local _i
        for _i in $(seq 1 20); do
            kill -0 "$tmp_pid" 2>/dev/null || break
            if (command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":${p_test}[[:space:]]") || \
               (command -v netstat >/dev/null 2>&1 && netstat -tln 2>/dev/null | grep -qE ":${p_test}[[:space:]]"); then
                break
            fi
            sleep 0.15
        done

        echo "--- IPv4 检测 ---"
        v4_out=$(curl -fsS --connect-timeout 6 --max-time 10 -x "socks5h://127.0.0.1:${p_test}" "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | grep -E '^(ip|loc|warp)=' || true)
        if [ -n "$v4_out" ]; then
            echo "$v4_out"
        else
            echo -e "${YELLOW}IPv4 检测超时或未通${PLAIN}"
            rc_test=1
        fi

        echo "--- IPv6 检测 (AI 分流核心通道) ---"
        v6_out=$(curl -fsS --connect-timeout 6 --max-time 10 -x "socks5h://127.0.0.1:${p_test}" "https://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | grep -E '^(ip|loc|warp)=' || true)
        if [ -n "$v6_out" ]; then
            echo "$v6_out"
        else
            echo -e "${YELLOW}IPv6 检测超时或未通${PLAIN}"
            rc_test=1
        fi

        if [ -z "$v4_out" ] && [ -z "$v6_out" ]; then
            echo -e "${YELLOW}💡 提示: 若双栈均超时，常见原因是容器宿主机封禁了默认 UDP 2408 端口；可执行 'xm warp endpoint' 切换为 500 / 1701 / 4500 端口重试！${PLAIN}"
            exit 1
        fi
        exit "$rc_test"
    )
}

warp_wg_validate_endpoint() {
    local ep
    ep=$(echo "${1:-}" | tr -d ' \t\r\n"'\''')
    [ -n "$ep" ] || return 1
    local host="" port=""
    if [[ "$ep" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$ep" =~ ^([a-zA-Z0-9._-]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    echo "${host}:${port}"
}

warp_wg_set_endpoint() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    if ! jq -e '.outbounds[]? | select(.protocol=="wireguard")' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前配置未包含 WireGuard WARP 出站，请先执行 'xm warp register'！${PLAIN}"
        return 1
    fi
    local input_ep="${1:-}" chosen="" cur_ep
    cur_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // "未知"' "$CONFIG" 2>/dev/null)

    if [ -n "$input_ep" ]; then
        if ! chosen=$(warp_wg_validate_endpoint "$input_ep"); then
            echo -e "${RED}❌ Endpoint 格式无效: ${input_ep}（示例: 162.159.192.1:500 或 [2606:4700:d0::a29f:c001]:2408）${PLAIN}"
            return 1
        fi
    else
        echo -e "${BLUE}--------------------------------------------------${PLAIN}"
        echo -e "当前 WireGuard Endpoint: ${CYAN}${cur_ep}${PLAIN}"
        echo -e "请选择 Cloudflare WARP 官方接入点 (UDP 2408 被阻断时推荐切 500/1701/4500)："
        echo -e "  ${GREEN}1.${PLAIN} 162.159.192.1:2408                 ${CYAN}[IPv4 默认端口]${PLAIN}"
        echo -e "  ${GREEN}2.${PLAIN} 162.159.192.1:500                  ${CYAN}[IPv4 防封推荐 - IKEv2 端口]${PLAIN}"
        echo -e "  ${GREEN}3.${PLAIN} 162.159.192.1:1701                 ${CYAN}[IPv4 备选 - L2TP 端口]${PLAIN}"
        echo -e "  ${GREEN}4.${PLAIN} 162.159.192.1:4500                 ${CYAN}[IPv4 备选 - NAT-T 端口]${PLAIN}"
        echo -e "  ${GREEN}5.${PLAIN} [2606:4700:d0::a29f:c001]:2408     ${CYAN}[纯 IPv6 容器默认]${PLAIN}"
        echo -e "  ${GREEN}6.${PLAIN} [2606:4700:d0::a29f:c001]:500      ${CYAN}[纯 IPv6 容器 500 端口]${PLAIN}"
        echo -e "  ${GREEN}7.${PLAIN} 手动输入自定义优选 WARP Endpoint (IP:端口 或 域名:端口)"
        echo -e "  ${GREEN}0.${PLAIN} 取消"
        local c="" raw_ep=""
        read_tty -p "请选择 [0-7，默认 2]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        [ -z "$c" ] && c="2"
        case "$c" in
            1) chosen="162.159.192.1:2408" ;;
            2) chosen="162.159.192.1:500" ;;
            3) chosen="162.159.192.1:1701" ;;
            4) chosen="162.159.192.1:4500" ;;
            5) chosen="[2606:4700:d0::a29f:c001]:2408" ;;
            6) chosen="[2606:4700:d0::a29f:c001]:500" ;;
            7)
                read_tty -p "请输入 Endpoint (如 162.159.193.10:2408): " raw_ep || return 0
                if ! chosen=$(warp_wg_validate_endpoint "$raw_ep"); then
                    echo -e "${RED}❌ Endpoint 格式无效！${PLAIN}"
                    return 1
                fi
                ;;
            0) return 0 ;;
            *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
        esac
    fi

    if route_apply_jq '(.outbounds // []) |= map(if .protocol == "wireguard" and (.settings.peers | length) > 0 then .settings.peers[0].endpoint = $ep else . end)' --arg ep "$chosen"; then
        if [ -f "$WARP_CACHE_FILE" ]; then
            local tmp_cache
            tmp_cache=$(mktemp)
            if [[ "$chosen" == \[* ]]; then
                jq --arg ep "$chosen" '.endpoint_v6 = $ep' "$WARP_CACHE_FILE" > "$tmp_cache" 2>/dev/null && chmod 600 "$tmp_cache" && mv -f "$tmp_cache" "$WARP_CACHE_FILE" || rm -f "$tmp_cache"
            else
                jq --arg ep "$chosen" '.endpoint_v4 = $ep' "$WARP_CACHE_FILE" > "$tmp_cache" 2>/dev/null && chmod 600 "$tmp_cache" && mv -f "$tmp_cache" "$WARP_CACHE_FILE" || rm -f "$tmp_cache"
            fi
        fi
        echo -e "${GREEN}✅ WireGuard Endpoint 已切换为 ${chosen} 并重载 Xray！可执行 'xm warp test' 验证连通性。${PLAIN}"
    fi
}

warp_wg_register() {
    [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1 || { echo -e "${RED}❌ 缺少 $CONFIG 或 jq！${PLAIN}"; return 1; }
    [ -x "$XRAY_BIN" ] || { echo -e "${RED}❌ 未找到 Xray 内核 ($XRAY_BIN)！${PLAIN}"; return 1; }

    echo -e "${CYAN}>>> 正在生成 Curve25519 密钥对并向 Cloudflare 官方接口申请新 WARP WireGuard 凭据...${PLAIN}"
    local wg_out priv_key pub_key install_id tos payload resp
    wg_out=$("$XRAY_BIN" wg 2>/dev/null || true)
    priv_key=$(echo "$wg_out" | awk '/^(Private|PrivateKey)/{print $NF}' | head -n1 | tr -d '\r')
    pub_key=$(echo "$wg_out" | awk '/^(Public|Password)/{print $NF}' | head -n1 | tr -d '\r')
    if [ -z "$priv_key" ] || [ -z "$pub_key" ]; then
        echo -e "${RED}❌ 调用 'xray wg' 生成密钥对失败！${PLAIN}"
        return 1
    fi

    install_id=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 22)
    tos=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)
    payload=$(jq -n --arg key "$pub_key" --arg iid "$install_id" --arg fcm "${install_id}:APA91b${install_id}" --arg tos "$tos" \
        '{key:$key, install_id:$iid, fcm_token:$fcm, warp_enabled:true, tos:$tos, type:"Android", locale:"en_US"}')

    resp=$(curl -fsSL --connect-timeout 15 --retry 2 \
        -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        --data "$payload" 2>/dev/null || true)
    if [ -z "$resp" ]; then
        echo -e "${RED}❌ 请求 Cloudflare 官方注册接口失败，请检查容器出站网络！${PLAIN}"
        return 1
    fi

    local v4 v6 srv_pub ep4 ep6 cid res_json
    v4=$(echo "$resp" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
    v6=$(echo "$resp" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
    srv_pub=$(echo "$resp" | jq -r '.config.peers[0].public_key // empty' 2>/dev/null || true)
    ep4=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v4 // empty' 2>/dev/null || true)
    ep6=$(echo "$resp" | jq -r '.config.peers[0].endpoint.v6 // empty' 2>/dev/null || true)
    cid=$(echo "$resp" | jq -r '.config.client_id // empty' 2>/dev/null || true)

    [ -z "$srv_pub" ] && srv_pub="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
    [ -z "$v4" ] && v4="172.16.0.2"
    if [[ "$v6" != *:* ]]; then
        echo -e "${RED}❌ 注册响应未返回有效 WARP IPv6 地址！${PLAIN}"
        return 1
    fi
    if [ -n "$ep4" ]; then
        ep4="${ep4%:0}"
        [[ "$ep4" == *:* ]] || ep4="${ep4}:2408"
    else
        ep4="162.159.192.1:2408"
    fi
    if [ -n "$ep6" ]; then
        ep6="${ep6%:0}"
        [[ "$ep6" == \[* ]] || ep6="[${ep6}]:2408"
        [[ "$ep6" == *]:* ]] || ep6="${ep6}:2408"
    else
        ep6="[2606:4700:d0::a29f:c001]:2408"
    fi
    res_json=$(warp_wg_decode_reserved "$cid")
    [ -z "$res_json" ] && res_json="null"

    mkdir -p "$(dirname "$WARP_CACHE_FILE")"
    (
        umask 077
        jq -n --arg sk "$priv_key" --arg v4 "$v4" --arg v6 "$v6" --arg pk "$srv_pub" --arg ep4 "$ep4" --arg ep6 "$ep6" --arg cid "$cid" \
            '{secret_key:$sk, v4:$v4, v6:$v6, public_key:$pk, endpoint_v4:$ep4, endpoint_v6:$ep6, client_id:$cid}' > "$WARP_CACHE_FILE"
    )
    chmod 600 "$WARP_CACHE_FILE"

    local host_v4 host_v6 chosen_ep cur_ep
    read -r host_v4 host_v6 <<< "$(xm_detect_host_ip_stack)"
    cur_ep=$(jq -r '([.outbounds[]? | select(.protocol=="wireguard") | .settings.peers[0].endpoint // empty][0]) // empty' "$CONFIG" 2>/dev/null || true)
    if [ -n "$cur_ep" ]; then
        local cur_is_v6=0 cur_is_v4=0 cur_port="${cur_ep##*:}"
        [[ "$cur_ep" == \[* ]] && cur_is_v6=1
        [[ "$cur_ep" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] && cur_is_v4=1
        [[ "$cur_port" =~ ^[0-9]+$ ]] || cur_port="2408"
        if [ "$cur_is_v6" -eq 1 ] && [ "$host_v6" -eq 0 ] && [ "$host_v4" -eq 1 ]; then
            chosen_ep="${ep4%:*}:${cur_port}"
        elif [ "$cur_is_v4" -eq 1 ] && [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            chosen_ep="${ep6%:*}:${cur_port}"
        else
            chosen_ep="$cur_ep"
        fi
    elif [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
        chosen_ep="$ep6"
    else
        chosen_ep="$ep4"
    fi

    local wg_obj jq_prog
    wg_obj=$(jq -cn --arg sk "$priv_key" --arg v4 "${v4}/32" --arg v6 "${v6}/128" --arg pk "$srv_pub" --arg ep "$chosen_ep" --argjson res "$res_json" '
        {
            tag: "warp-out",
            protocol: "wireguard",
            settings: (
                {
                    noKernelTun: true,
                    secretKey: $sk,
                    address: [$v4, $v6],
                    peers: [{publicKey: $pk, endpoint: $ep, keepAlive: 25}],
                    mtu: 1280
                } + (if $res != null then {reserved: $res} else {} end)
            )
        }
    ')
    jq_prog=$(
        cat << 'JQ'
    (([.outbounds[]? | select(.protocol == "wireguard") | .tag][0]) // "warp-out") as $wg_tag
    | [
        {"tag":"warp-ipv6-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6","dialerProxy":$wg_tag}}},
        {"tag":"warp-v6v4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6v4","dialerProxy":$wg_tag}}},
        {"tag":"warp-ipv4-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4","dialerProxy":$wg_tag}}}
      ] as $wrappers
    | ($wrappers + [$wgo]) as $warp_bundle
    | if ([.outbounds[]? | select(.protocol == "wireguard")] | length) > 0 then
        .outbounds |= map(if .protocol == "wireguard" then (.settings = $wgo.settings) else . end)
        | ([.outbounds[]?.tag]) as $existing_tags
        | ([$wrappers[] | select(.tag as $t | ($existing_tags | index($t)) == null)]) as $missing_wrappers
        | if ($missing_wrappers | length) > 0 then
            .outbounds = (reduce .outbounds[] as $o ([]; if $o.tag == $wg_tag then . + $missing_wrappers + [$o] else . + [$o] end))
          else . end
      else
        .outbounds = (
          ((.outbounds // []) | map(select(.tag != "warp-ipv6-out" and .tag != "warp-v6v4-out" and .tag != "warp-ipv4-out" and .tag != "warp-out")))
          | if ([.[] | select(.tag == "block")] | length) > 0 then
              reduce .[] as $o ([]; if $o.tag == "block" then . + $warp_bundle + [$o] else . + [$o] end)
            else
              . + $warp_bundle
            end
        )
      end
    | if ([(.routing.rules // [])[] | select(.outboundTag | startswith("warp-"))] | length) == 0 then
        .routing.rules = (
          (.routing.rules // [])
          | ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0]) as $ins
          | {"type":"field","outboundTag":"warp-ipv6-out","domain":["geosite:openai","geosite:google-deepmind"]} as $ai_rule
          | if $ins != null then .[:$ins] + [$ai_rule] + .[$ins:] else . + [$ai_rule] end
        )
      else . end
JQ
    )
    if route_apply_jq "$jq_prog" --argjson wgo "$wg_obj"; then
        if [ -f "$TUNNEL_CONF" ]; then
            sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED="1"/' "$TUNNEL_CONF" 2>/dev/null || true
        fi
        echo -e "${GREEN}✅ 已成功注册并启用全新 WARP WireGuard 凭据 (IPv6: ${v6}, Endpoint: ${chosen_ep})！${PLAIN}"
    fi
}

warp_wg_print_help() {
    echo "=================================================="
    echo "   内置 WireGuard WARP 管理 (容器/穿透模式 xm warp)"
    echo "=================================================="
    echo "xm warp                    打开内置 WireGuard WARP 管理菜单"
    echo "xm warp status             查看内置 WireGuard 状态、地址与分流"
    echo "xm warp test               启动轻量沙箱实测 WARP IPv4/IPv6 出口"
    echo "xm warp endpoint [地址]    切换 WARP Endpoint 端口 (如 500/1701/4500)"
    echo "xm warp register           向 Cloudflare 重新申请并应用新 WireGuard 凭据"
    echo "xm warp restart            重载 Xray 内置 WireGuard 隧道"
    echo "=================================================="
}

warp_wg_menu() {
    while true; do
        echo ""
        warp_show_container_wireguard
        echo -e "${CYAN}内置 WireGuard WARP 操作菜单:${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 查看内置 WireGuard 状态与凭据 (status)"
        echo -e "  ${GREEN}2.${PLAIN} 沙箱实测 IPv4 & IPv6 双栈出口 (test)"
        echo -e "  ${GREEN}3.${PLAIN} 切换 WARP Endpoint 接入端口 (endpoint，防 UDP 2408 被封)"
        echo -e "  ${GREEN}4.${PLAIN} 重新向 Cloudflare 注册生成新 WireGuard 凭据 (register)"
        echo -e "  ${GREEN}5.${PLAIN} 重载 Xray WireGuard 连接 (restart)"
        echo -e "  ${YELLOW}0.${PLAIN} 返回"
        local c=""
        read_tty -p "请输入选项 [0-5]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) warp_show_container_wireguard ;;
            2) warp_wg_test || true ;;
            3) warp_wg_set_endpoint || true ;;
            4) warp_wg_register || true ;;
            5) restart_xray_only || true ;;
            0|"") return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}" ;;
        esac
        echo ""
        read_tty -p "按回车键继续..." _wgpause || break
    done
}

manage_warp_wg() {
    local sub="${1:-}"
    case "$sub" in
        "")
            if [ "$_CALLER_NAME" = "warp" ]; then
                warp_wg_print_help
            else
                warp_wg_menu
            fi
            ;;
        status|info|show) warp_show_container_wireguard ;;
        test|check) warp_wg_test ;;
        endpoint|ep) warp_wg_set_endpoint "${2:-}" ;;
        register|reg|renew) warp_wg_register ;;
        restart|reload) restart_xray_only ;;
        help|-h|--help) warp_wg_print_help ;;
        *)
            warp_wg_print_help
            return 1
            ;;
    esac
}

warp_menu() {
    local cli="$1"
    while true; do
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}        Cloudflare 官方 WARP SOCKS5 管理          ${PLAIN}"
        echo -e "        当前状态: ${CYAN}$("$cli" --accept-tos status 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' || echo '未知')${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 查看连接状态 (status)"
        echo -e " ${GREEN}2.${PLAIN} 测试 IPv4 & IPv6 双栈出口 (test)"
        echo -e " ${GREEN}3.${PLAIN} 启动 / 连接 WARP (start)"
        echo -e " ${GREEN}4.${PLAIN} 断开 WARP 连接 (stop)"
        echo -e " ${GREEN}5.${PLAIN} 重启 WARP 连接 (restart)"
        echo -e " ${GREEN}6.${PLAIN} 查看注册信息与设备 ID (info)"
        echo -e " ${GREEN}7.${PLAIN} 修改 SOCKS5 监听端口并同步 Xray (port)"
        echo -e " ${GREEN}8.${PLAIN} 开关开机自动连接服务 (autostart)"
        echo -e " ${GREEN}9.${PLAIN} 查看 warp-svc 实时/最近日志 (logs)"
        echo -e " ${GREEN}10.${PLAIN} 无 GUI 精简升级官方 cloudflare-warp (update)"
        echo -e " ${YELLOW}11.${PLAIN} 重新注册 WARP 客户端 (register)"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local wc
        read_tty -p "请输入选项 [0-11]: " wc || return 0
        case "$wc" in
            1) manage_warp status ;;
            2) manage_warp test ;;
            3) manage_warp start ;;
            4) manage_warp stop ;;
            5) manage_warp restart ;;
            6) manage_warp info ;;
            7)
                local np
                read_tty -p "请输入新 SOCKS5 监听端口 [1-65535，默认 40000]: " np || continue
                [ -z "$np" ] && np="40000"
                manage_warp port "$np"
                ;;
            8)
                local as
                read_tty -p "开启还是关闭开机自启？(on/off): " as || continue
                manage_warp autostart "$as"
                ;;
            9) manage_warp logs 50 ;;
            10) manage_warp update ;;
            11) manage_warp register ;;
            0) return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}" ;;
        esac
        echo ""
        read_tty -p "按回车键继续..." _wpause || break
    done
}

is_using_builtin_warp_wg() {
    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if jq -e '([.outbounds[]? | select(.protocol=="wireguard")] | length > 0) and ([.outbounds[]? | select(.tag=="socks-warp")] | length == 0)' "$CONFIG" >/dev/null 2>&1; then
            return 0
        fi
        if [ "$TUNNEL_MODE" = "1" ] && ! jq -e '.outbounds[]? | select(.tag=="socks-warp")' "$CONFIG" >/dev/null 2>&1; then
            return 0
        fi
    elif [ "$TUNNEL_MODE" = "1" ]; then
        return 0
    fi
    return 1
}

manage_warp() {
    local sub="${1:-}"
    local cli
    cli=$(command -v warp-cli || true)
    load_tunnel_meta

    case "$sub" in
        help|-h|--help)
            if is_using_builtin_warp_wg || [ "$TUNNEL_MODE" = "1" ] || { [ -z "$cli" ] && [ -f "$WARP_CACHE_FILE" ]; }; then
                warp_wg_print_help
            else
                warp_print_help
            fi
            return 0
            ;;
    esac

    if is_using_builtin_warp_wg || [ -z "$cli" ]; then
        if is_using_builtin_warp_wg || [ "$TUNNEL_MODE" = "1" ] || [ -f "$WARP_CACHE_FILE" ]; then
            manage_warp_wg "$@"
            return $?
        fi
        echo -e "${RED}❌ 未检测到 warp-cli 客户端，请先安装 WARP (bash install.sh warp)！${PLAIN}"
        return 1
    fi

    if [ -z "$sub" ]; then
        warp_menu "$cli"
        return $?
    fi

    case "$sub" in
        help|-h|--help) warp_print_help ;;
        register)
            local cur_port
            cur_port=$(warp_detect_socks_port "" "$cli")
            if "$cli" --accept-tos registration show >/dev/null 2>&1; then
                echo -e "${CYAN}>>> 检测到已有 WARP 注册信息，正在注销旧设备并重新注册...${PLAIN}"
                "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
                if ! "$cli" --accept-tos registration delete; then
                    echo -e "${RED}❌ 注销旧 WARP 注册信息失败！${PLAIN}"
                    return 1
                fi
            fi
            if ! "$cli" --accept-tos registration new; then
                echo -e "${RED}❌ 注册新 WARP 设备失败！${PLAIN}"
                return 1
            fi
            "$cli" --accept-tos tunnel protocol set MASQUE >/dev/null 2>&1 || true
            "$cli" --accept-tos mode proxy >/dev/null 2>&1 || true
            "$cli" --accept-tos proxy port "$cur_port" >/dev/null 2>&1 || true
            "$cli" --accept-tos connect >/dev/null 2>&1 || true
            for _i in $(seq 1 8); do
                if "$cli" --accept-tos status 2>/dev/null | grep -qi "Connected"; then
                    break
                fi
                sleep 1
            done
            echo -e "${GREEN}✅ WARP 已重新注册并恢复 SOCKS5 代理 (127.0.0.1:${cur_port})！${PLAIN}"
            "$cli" --accept-tos status || true
            ;;
        unregister)
            "$cli" --accept-tos disconnect >/dev/null 2>&1 || true
            "$cli" --accept-tos registration delete
            ;;
        start|connect) "$cli" --accept-tos connect ;;
        stop|disconnect) "$cli" --accept-tos disconnect ;;
        restart)
            if is_systemd && ! systemctl is-active --quiet warp-svc 2>/dev/null; then
                systemctl start warp-svc 2>/dev/null || true
                for _i in $(seq 1 10); do
                    "$cli" --accept-tos status >/dev/null 2>&1 && break
                    sleep 1
                done
            fi
            "$cli" --accept-tos disconnect || true
            sleep 1
            "$cli" --accept-tos connect
            ;;
        status) "$cli" --accept-tos status ;;
        info) "$cli" --accept-tos registration show ;;
        port)
            local target_port="${2:-}"
            if [ -z "$target_port" ] || [[ ! "$target_port" =~ ^[0-9]+$ ]] || [ "$target_port" -lt 1 ] || [ "$target_port" -gt 65535 ]; then
                echo "用法: xm warp port <1-65535> (例如: xm warp port 40000)"
                return 1
            fi
            local conflict=""
            if command -v ss >/dev/null 2>&1; then
                conflict=$(ss -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            elif command -v netstat >/dev/null 2>&1; then
                conflict=$(netstat -tlnp 2>/dev/null | grep -E ":${target_port}[[:space:]]" || true)
            fi
            if [ -n "$conflict" ] && ! echo "$conflict" | grep -qE '"warp-svc"|[0-9]+/warp-svc'; then
                echo -e "${RED}❌ TCP 端口 ${target_port} 已被其他进程占用: ${conflict}${PLAIN}"
                return 1
            fi
            if ! "$cli" --accept-tos proxy port "$target_port"; then
                echo -e "${RED}❌ 设置 WARP SOCKS5 端口为 ${target_port} 失败！${PLAIN}"
                return 1
            fi
            warp_sync_xray_socks_port "$target_port"
            ;;
        test)
            local port
            port=$(warp_detect_socks_port "${2:-}" "$cli")
            echo -e "${CYAN}>>> 正在通过 SOCKS5 代理 (127.0.0.1:${port}) 测试 Cloudflare 双栈连通性与 WARP 出口...${PLAIN}"
            echo "--- IPv4 检测 ---"
            curl -fsS --connect-timeout 5 --max-time 10 -x "socks5h://127.0.0.1:${port}" https://1.1.1.1/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' || echo "IPv4 检测超时或未通"
            echo "--- IPv6 检测 (AI 分流核心通道) ---"
            curl -fsS --connect-timeout 5 --max-time 10 -x "socks5h://127.0.0.1:${port}" "https://[2606:4700:4700::1111]/cdn-cgi/trace" | grep -E '^(ip|loc|warp)=' || echo "IPv6 检测超时或未通"
            ;;
        autostart)
            case "${2:-}" in
                on)
                    systemctl enable --now warp-proxy-autoconnect.service
                    echo -e "${GREEN}✅ WARP 开机自启动已开启！${PLAIN}"
                    ;;
                off)
                    systemctl disable warp-proxy-autoconnect.service
                    echo -e "${YELLOW}⏸️ WARP 开机自动连接已关闭（当前活动连接保持不变；如需立即断开可执行 xm warp stop）！${PLAIN}"
                    ;;
                *)
                    echo "用法: xm warp autostart on|off"
                    return 1
                    ;;
            esac
            ;;
        logs)
            if command -v journalctl >/dev/null 2>&1 && is_systemd; then
                local log_arg="${2:-100}"
                if [ "$log_arg" = "-f" ] || [ "$log_arg" = "follow" ]; then
                    journalctl -u warp-svc -f -n 50
                elif [[ "$log_arg" =~ ^[1-9][0-9]*$ ]]; then
                    journalctl -u warp-svc -n "$log_arg" --no-pager
                else
                    echo "用法: xm warp logs [行数|-f]"
                    return 1
                fi
            else
                echo -e "${RED}❌ 当前环境未运行 Systemd，无法查看 journalctl 日志。${PLAIN}"
                return 1
            fi
            ;;
        update)
            warp_upgrade_pkg "$cli"
            ;;
        *)
            warp_print_help
            return 1
            ;;
    esac
}
