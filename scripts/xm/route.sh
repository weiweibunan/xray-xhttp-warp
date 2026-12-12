#!/bin/bash
# xm 模块: 分流路由管理引擎与宿主机 IPv4/IPv6 协议栈自适应

route_normalize_target() {
    local raw="${1:-}"
    case "$raw" in
        v4|ipv4|warp-v4|warp4|warp-ipv4|warp-ipv4-out) echo "warp-ipv4-out" ;;
        v6|ipv6|warp-v6|warp6|warp-ipv6|warp-ipv6-out) echo "warp-ipv6-out" ;;
        v6v4|dual|auto|prefer-v6|v6-prefer|warp-v6v4|warp-dual|warp-auto|warp-v6v4-out) echo "warp-v6v4-out" ;;
        direct|vps) echo "direct" ;;
        block|blackhole|drop|reject) echo "block" ;;
        *) return 1 ;;
    esac
}

route_is_valid_ipv4_cidr() {
    local s="$1" ip="${1%%/*}" cidr="" o
    if [[ "$s" == */* ]]; then
        cidr="${s#*/}"
        [[ "$cidr" =~ ^[0-9]+$ ]] && [ "$cidr" -ge 0 ] && [ "$cidr" -le 32 ] || return 1
    fi
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    for o in $ip; do
        [ "$o" -ge 0 ] && [ "$o" -le 255 ] || return 1
    done
    return 0
}

route_is_valid_ipv6_cidr() {
    local s="$1" addr="${1%%/*}" cidr=""
    if [[ "$s" == */* ]]; then
        cidr="${s#*/}"
        [[ "$cidr" =~ ^[0-9]+$ ]] && [ "$cidr" -ge 0 ] && [ "$cidr" -le 128 ] || return 1
    fi
    [[ "$addr" == *:* ]] || return 1
    [[ "$addr" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$addr" != *:::* ]] || return 1
    # 至少有两段或包含 :: 缩写，避免把 bare "::" 之外的单冒号误判
    [ "${#addr}" -ge 2 ] || return 1
    return 0
}

route_normalize_ports() {
    local spec="$1" seg a b out="" seen="," item
    [ -n "$spec" ] || return 1
    local IFS=','
    for seg in $spec; do
        if [[ "$seg" =~ ^0*([0-9]+)-0*([0-9]+)$ ]]; then
            a=$((10#${BASH_REMATCH[1]}))
            b=$((10#${BASH_REMATCH[2]}))
            [ "$a" -ge 1 ] && [ "$a" -le 65535 ] && [ "$b" -ge 1 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ] || return 1
            [ "$a" -eq "$b" ] && item="$a" || item="${a}-${b}"
        elif [[ "$seg" =~ ^0*([0-9]+)$ ]]; then
            a=$((10#${BASH_REMATCH[1]}))
            [ "$a" -ge 1 ] && [ "$a" -le 65535 ] || return 1
            item="$a"
        else
            return 1
        fi
        if [[ "$seen" != *",${item},"* ]]; then
            seen="${seen}${item},"
            out="${out:+${out},}${item}"
        fi
    done
    [ -n "$out" ] || return 1
    echo "$out"
}

route_is_valid_ports() {
    route_normalize_ports "$1" >/dev/null
}

route_classify_token() {
    local raw norm lowered val
    raw=$(echo "${1:-}" | tr -d ' \t\r\n')
    [ -z "$raw" ] && return 1
    lowered=$(echo "$raw" | tr '[:upper:]' '[:lower:]')

    case "$lowered" in
        domain:*|full:*|geosite:*|keyword:*|regexp:*)
            norm=$(route_normalize_domain "$raw") || return 1
            echo "domain|${norm}"
            return 0
            ;;
        geoip:*)
            val="${lowered#geoip:}"
            [[ "$val" =~ ^!?[a-z0-9][a-z0-9_-]*$ ]] || return 1
            echo "ip|geoip:${val}"
            return 0
            ;;
        ip:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:!?[a-z0-9][a-z0-9_-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "ip|${lowered}"
                return 0
            fi
            return 1
            ;;
        src:*|source:*)
            val="${raw#*:}"
            lowered=$(echo "$val" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^geoip:!?[a-z0-9][a-z0-9_-]*$ ]] || route_is_valid_ipv4_cidr "$val" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "source|${lowered}"
                return 0
            fi
            return 1
            ;;
        port:*)
            val=$(route_normalize_ports "${lowered#port:}") || return 1
            echo "port|${val}"
            return 0
            ;;
        srcport:*|sourceport:*)
            val=$(route_normalize_ports "${lowered#*:}") || return 1
            echo "sourcePort|${val}"
            return 0
            ;;
        net:*|network:*)
            val="${lowered#*:}"
            case "$val" in
                tcp|udp|tcp,udp) echo "network|${val}"; return 0 ;;
                udp,tcp) echo "network|tcp,udp"; return 0 ;;
                *) return 1 ;;
            esac
            ;;
        proto:*|protocol:*)
            val="${lowered#*:}"
            [ -n "$val" ] || return 1
            local p IFS=','
            for p in $val; do
                case "$p" in
                    http|tls|bittorrent|quic) ;;
                    *) return 1 ;;
                esac
            done
            echo "protocol|${val}"
            return 0
            ;;
        in:*|inbound:*|inboundtag:*)
            val="${raw#*:}"
            [[ "$val" =~ ^[a-zA-Z0-9._,-]+$ ]] || return 1
            echo "inboundTag|${val}"
            return 0
            ;;
        *)
            if route_is_valid_ipv4_cidr "$raw" || route_is_valid_ipv6_cidr "$lowered"; then
                echo "ip|${lowered}"
                return 0
            fi
            if norm=$(route_normalize_domain "$raw"); then
                echo "domain|${norm}"
                return 0
            fi
            return 1
            ;;
    esac
}

route_normalize_domain() {
    local item lowered prefix host suffix
    item=$(echo "${1:-}" | tr -d ' \t\r\n')
    [ -z "$item" ] && return 1
    lowered=$(echo "$item" | tr '[:upper:]' '[:lower:]')
    case "$lowered" in
        domain:*|full:*)
            prefix="${lowered%%:*}"
            host="${lowered#*:}"
            host="${host#.}"
            if [[ "$host" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]; then
                echo "${prefix}:${host}"
                return 0
            fi
            return 1
            ;;
        geosite:*|keyword:*)
            prefix="${lowered%%:*}"
            suffix="${lowered#*:}"
            [ -n "$suffix" ] || return 1
            echo "${prefix}:${suffix}"
            return 0
            ;;
        regexp:*)
            suffix="${item#*:}"
            [ -n "$suffix" ] || return 1
            echo "regexp:${suffix}"
            return 0
            ;;
        *)
            item="$lowered"
            item="${item#http://}"
            item="${item#https://}"
            item="${item%%/*}"
            item="${item%%\?*}"
            item="${item%%#*}"
            item="${item%%:*}"
            item="${item#.}"
            if [[ "$item" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9]{2,})$ ]]; then
                echo "domain:${item}"
                return 0
            fi
            return 1
            ;;
    esac
}

route_apply_jq() {
    local jq_expr="$1"
    shift
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法安全修改路由配置！${PLAIN}"
        return 1
    fi

    local tmp_dir tmp_cfg
    tmp_dir=$(mktemp -d)
    tmp_cfg="${tmp_dir}/config.json"
    if ! jq "$@" "$jq_expr" "$CONFIG" > "$tmp_cfg" 2>/dev/null; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 生成新路由配置失败！${PLAIN}"
        return 1
    fi
    if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp_cfg" || true
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 配置校验失败，已自动回滚未做任何更改！${PLAIN}"
        return 1
    fi
    chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$CONFIG"
    rm -rf "$tmp_dir"
    restart_xray_only || return 1
    return 0
}

xm_detect_host_ip_stack() {
    case "${1:-auto}" in
        v4|ipv4|4) echo "1 0"; return 0 ;;
        v6|ipv6|6) echo "0 1"; return 0 ;;
        dual|v4v6|both) echo "1 1"; return 0 ;;
    esac
    local v4=0 v6=0 _u
    for _u in \
        "https://1.1.1.1/cdn-cgi/trace" \
        "https://www.cloudflare.com/cdn-cgi/trace" \
        "https://cloudflare.com/cdn-cgi/trace" \
        "https://ipv4.icanhazip.com" \
        "https://api4.ipify.org" \
        "https://1.0.0.1/cdn-cgi/trace"; do
        if curl -fsS4 --connect-timeout 2 --max-time 4 "$_u" >/dev/null 2>&1; then
            v4=1
            break
        fi
    done
    if xm_has_kernel_ipv6; then
        for _u in \
            "https://[2606:4700:4700::1111]/cdn-cgi/trace" \
            "https://www.cloudflare.com/cdn-cgi/trace" \
            "https://cloudflare.com/cdn-cgi/trace" \
            "https://ipv6.icanhazip.com" \
            "https://api6.ipify.org" \
            "https://[2606:4700:4700::1001]/cdn-cgi/trace"; do
            if curl -fsS6 --connect-timeout 2 --max-time 4 "$_u" >/dev/null 2>&1; then
                v6=1
                break
            fi
        done
    fi
    if [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ]; then
        if command -v ip >/dev/null 2>&1; then
            if ip -4 route show default 2>/dev/null | grep -q . && ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
                v4=1
            elif ip -4 route show default 2>/dev/null | grep -q .; then
                v4=1
            fi
            if xm_has_kernel_ipv6 && ip -6 route show default 2>/dev/null | grep -q .; then
                if ip -6 addr show scope global 2>/dev/null | grep -qiE 'inet6 [23][0-9a-f]{0,3}:' || ! ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '; then
                    v6=1
                fi
            fi
        fi
        [ "$v4" -eq 0 ] && [ "$v6" -eq 0 ] && v4=1
    fi
    echo "${v4} ${v6}"
}

route_jq_prelude() {
    cat << 'JQ'
def uniq_keep:
  reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
def sync_ip_catchall:
  if (.routing.domainStrategy == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
    .routing.rules |= map(select((.outboundTag == "direct" and .network == "tcp,udp" and (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | not))
  elif (.routing.domainStrategy == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0) then
    .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
  else
    .
  end;
JQ
}

route_list() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法解析路由列表！${PLAIN}"
        return 1
    fi
    local strategy
    strategy=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null)
    echo -e "${CYAN}=== 当前出站 (Outbounds) ===${PLAIN}"
    jq -r '.outbounds[]? | "  - \(.tag) (\(.protocol)\(if .streamSettings.sockopt.domainStrategy? then ", \(.streamSettings.sockopt.domainStrategy)" else "" end)\(if .streamSettings.sockopt.dialerProxy? then " -> \(.streamSettings.sockopt.dialerProxy)" else "" end))"' "$CONFIG"
    echo -e "${CYAN}=== 当前分流规则 (domainStrategy: ${YELLOW}${strategy}${CYAN}) ===${PLAIN}"
    jq -r '(.routing.rules // []) | to_entries[] |
      [
        (if .value.domain? then "domain=[" + (.value.domain | join(", ")) + "]" else empty end),
        (if .value.ip? then "ip=[" + (.value.ip | join(", ")) + "]" else empty end),
        (if .value.source? then "source=[" + (.value.source | join(", ")) + "]" else empty end),
        (if .value.protocol? then "protocol=[" + (.value.protocol | join(", ")) + "]" else empty end),
        (if .value.inboundTag? then "inbound=[" + (.value.inboundTag | join(", ")) + "]" else empty end),
        (if .value.port? then "port=" + (.value.port | tostring) else empty end),
        (if .value.sourcePort? then "sourcePort=" + (.value.sourcePort | tostring) else empty end),
        (if .value.network? then "network=" + .value.network else empty end)
      ] as $parts
      | "  [\(.key + 1)] -> \(.value.outboundTag): \(if ($parts | length) > 0 then ($parts | join(" & ")) else "all" end)\(if ((.value.ruleTag // "") | startswith("auto-ipstack-")) then " (单栈自适应兜底)" elif (.value.outboundTag=="direct" and (.value.network? == "tcp,udp") and ($parts | length) == 1) then " (默认兜底)" elif (.value.outboundTag=="block" and (.value.ip? == ["geoip:private"]) and ($parts | length) == 1) then " (默认保护)" else "" end)"' "$CONFIG"
    if jq -e '((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length == 0)' "$CONFIG" >/dev/null 2>&1; then
        echo "  [*] -> direct: 未匹配流量默认直连 (outbounds[0])"
    fi
}

route_tokenize_args() {
    local arg part lowered
    for arg in "$@"; do
        lowered=$(echo "$arg" | tr '[:upper:]' '[:lower:]')
        case "$lowered" in
            port:*|srcport:*|sourceport:*|net:*|network:*|proto:*|protocol:*|in:*|inbound:*|inboundtag:*|regexp:*)
                echo "$arg"
                ;;
            *)
                local -a _parts=()
                IFS=',' read -r -a _parts <<< "$arg"
                for part in "${_parts[@]}"; do
                    [ -n "$part" ] && echo "$part"
                done
                ;;
        esac
    done
}

route_build_spec_json() {
    local -a tokens=("$@")
    local tok res field val bad=()
    local -a arr_domain=() arr_ip=() arr_source=() arr_protocol=() arr_inbound=()
    local s_port="" s_srcport="" s_network="" p IFS_bak="$IFS"

    for tok in "${tokens[@]}"; do
        [ -z "$tok" ] && continue
        if ! res=$(route_classify_token "$tok"); then
            bad+=("$tok")
            continue
        fi
        field="${res%%|*}"
        val="${res#*|}"
        case "$field" in
            domain) arr_domain+=("$val") ;;
            ip) arr_ip+=("$val") ;;
            source) arr_source+=("$val") ;;
            protocol)
                IFS=','
                for p in $val; do [ -n "$p" ] && arr_protocol+=("$p"); done
                IFS="$IFS_bak"
                ;;
            inboundTag)
                IFS=','
                for p in $val; do [ -n "$p" ] && arr_inbound+=("$p"); done
                IFS="$IFS_bak"
                ;;
            port) s_port="${s_port:+${s_port},}${val}" ;;
            sourcePort) s_srcport="${s_srcport:+${s_srcport},}${val}" ;;
            network)
                if [ -z "$s_network" ] || [ "$s_network" = "$val" ]; then
                    s_network="$val"
                else
                    s_network="tcp,udp"
                fi
                ;;
        esac
    done

    if [ ${#bad[@]} -gt 0 ]; then
        echo -e "${RED}❌ 无法识别的规则条件: ${bad[*]}${PLAIN}" >&2
        echo -e "${YELLOW}💡 支持格式: 域名(paytr.com) / full: / keyword: / regexp: / geosite: / IP或CIDR / geoip:cn / port:80,443 / srcport: / proto:bittorrent / net:udp / in:xhttp-tunnel-in(或 xhttp-cdn-443-in,xhttp-h3-in,hysteria2-in) / src:来源IP${PLAIN}" >&2
        return 1
    fi

    local spec="{}"
    local arr_json
    if [ ${#arr_domain[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_domain[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {domain:$v}')
    fi
    if [ ${#arr_ip[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_ip[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {ip:$v}')
    fi
    if [ ${#arr_source[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_source[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {source:$v}')
    fi
    if [ ${#arr_protocol[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_protocol[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {protocol:$v}')
    fi
    if [ ${#arr_inbound[@]} -gt 0 ]; then
        arr_json=$(printf '%s\n' "${arr_inbound[@]}" | jq -R . | jq -s 'reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')
        spec=$(jq -cn --argjson s "$spec" --argjson v "$arr_json" '$s + {inboundTag:$v}')
    fi
    [ -n "$s_port" ] && s_port=$(route_normalize_ports "$s_port") && spec=$(jq -cn --argjson s "$spec" --arg v "$s_port" '$s + {port:$v}')
    [ -n "$s_srcport" ] && s_srcport=$(route_normalize_ports "$s_srcport") && spec=$(jq -cn --argjson s "$spec" --arg v "$s_srcport" '$s + {sourcePort:$v}')
    [ -n "$s_network" ] && spec=$(jq -cn --argjson s "$spec" --arg v "$s_network" '$s + {network:$v}')

    [ "$spec" = "{}" ] && return 1
    printf '%s\n' "$spec"
}

route_maybe_prompt_ip_strategy() {
    local interactive="${1:-0}" spec_json="$2"
    ROUTE_NEW_STRATEGY=""
    [ -f "$CONFIG" ] || return 0
    echo "$spec_json" | jq -e '(.ip | length // 0) > 0' >/dev/null 2>&1 || return 0
    local cur_strategy
    cur_strategy=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
    [ "$cur_strategy" != "AsIs" ] && return 0

    if [ "$interactive" -eq 1 ]; then
        local ans=""
        echo -e "${YELLOW}💡 提示: 当前 routing.domainStrategy 为 AsIs（访问域名时不会先 DNS 解析再去匹配 IP/GeoIP 规则）。${PLAIN}"
        read_tty -p "是否一并将解析策略切换为 IPIfNonMatch (推荐)？[Y/n]: " ans || ans="n"
        if [[ -z "$ans" || "$ans" == "y" || "$ans" == "Y" ]]; then
            ROUTE_NEW_STRATEGY="IPIfNonMatch"
        fi
    else
        echo -e "${YELLOW}💡 提示: 当前 domainStrategy 为 AsIs；如需让域名也经 DNS 解析命中 IP/GeoIP 规则，可执行: xm route strategy IPIfNonMatch${PLAIN}"
    fi
}

route_set_strategy() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    local val="${1:-}" lowered="" target=""
    if [ -z "$val" ]; then
        local cur
        cur=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
        echo -e "${CYAN}当前域名解析策略: ${YELLOW}${cur}${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} AsIs         (默认：仅直接匹配域名，不对域名执行额外 DNS 解析)"
        echo -e "  ${GREEN}2.${PLAIN} IPIfNonMatch (推荐用于 GeoIP：域名未命中时解析 IP 再匹配 IP 规则)"
        echo -e "  ${GREEN}3.${PLAIN} IPOnDemand   (优先解析域名 IP 后进入路由规则匹配)"
        echo -e "  ${GREEN}0.${PLAIN} 取消返回"
        local c=""
        read_tty -p "请选择策略 [0-3]: " c || return 0
        c=$(echo "$c" | tr -d ' \t\r\n')
        case "$c" in
            1) target="AsIs" ;;
            2) target="IPIfNonMatch" ;;
            3) target="IPOnDemand" ;;
            0|""|q|Q) echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"; return 0 ;;
            *) echo -e "${RED}❌ 无效选项！${PLAIN}"; return 1 ;;
        esac
    else
        lowered=$(echo "$val" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
        case "$lowered" in
            asis) target="AsIs" ;;
            ipifnonmatch) target="IPIfNonMatch" ;;
            ipondemand) target="IPOnDemand" ;;
            *) echo -e "${RED}❌ 不支持的策略: ${val} (可选: AsIs, IPIfNonMatch, IPOnDemand)${PLAIN}"; return 1 ;;
        esac
    fi

    local cur has_catchall=0
    cur=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
    jq -e '([(.routing.rules // [])[] | select(.outboundTag == "direct" and .network == "tcp,udp" and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length) > 0' "$CONFIG" >/dev/null 2>&1 && has_catchall=1
    if [ "$cur" = "$target" ] && { [ "$target" != "IPIfNonMatch" ] || [ "$has_catchall" -eq 0 ]; }; then
        echo -e "${YELLOW}ℹ️ 当前解析策略已是 ${target}，无需修改。${PLAIN}"
        return 0
    fi
    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    .routing.domainStrategy = $st | sync_ip_catchall
JQ
)
    if route_apply_jq "$jq_prog" --arg st "$target"; then
        echo -e "${GREEN}✅ routing.domainStrategy 已切换为 ${target} 并重载 Xray！${PLAIN}"
        if [ "$target" = "IPIfNonMatch" ] && [ "$has_catchall" -eq 1 ]; then
            echo -e "${CYAN}ℹ️ 已自动移除阻塞 IPIfNonMatch 二次 DNS 匹配的末位 direct (tcp,udp) 规则（未匹配流量仍默认走 outbounds[0]: direct）。${PLAIN}"
        fi
    fi
}

route_prompt_target() {
    local target_raw=""
    read_tty -p "选择目标出口 [v6v4=WARP IPv6优先(推荐) / v6=WARP严格纯IPv6 / v4=WARP纯IPv4 / direct=VPS直连 / block=屏蔽拦截，0/q 返回] (默认 v6v4): " target_raw || return 1
    target_raw=$(echo "$target_raw" | tr -d ' \t\r\n')
    case "$target_raw" in
        0|q|Q|quit|exit)
            echo -e "${YELLOW}已取消，返回路由菜单。${PLAIN}" >&2
            return 1
            ;;
        "") target_raw="v6v4" ;;
    esac
    route_normalize_target "$target_raw" || {
        echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}" >&2
        return 1
    }
}

route_add() {
    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target
    if [ -z "$target_raw" ]; then
        target=$(route_prompt_target) || return 0
    else
        target=$(route_normalize_target "$target_raw") || {
            echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}"
            return 1
        }
    fi

    local cli_mode=0 raw_inputs=() tokens=() spec_json=""
    if [ $# -gt 0 ]; then
        cli_mode=1
        raw_inputs=("$@")
    fi

    while true; do
        tokens=()
        if [ "$cli_mode" -eq 0 ]; then
            local line=""
            read_tty -p "请输入规则 (空格/逗号分隔, 如 paytr.com 1.2.3.4 geoip:cn port:443 proto:bittorrent; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
        fi

        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "${raw_inputs[@]}")

        if [ ${#tokens[@]} -eq 0 ]; then
            [ "$cli_mode" -eq 1 ] && { echo -e "${RED}❌ 未提供有效的规则条件！${PLAIN}"; return 1; }
            continue
        fi

        if spec_json=$(route_build_spec_json "${tokens[@]}"); then
            if echo "$spec_json" | jq -e '(keys | length) > 1 and (has("network") or has("port") or has("sourcePort") or has("protocol"))' >/dev/null 2>&1; then
                echo -e "${RED}❌ xm route add 会将不同类型的条件拆分成多条【或 (OR)】独立规则（例如单独阻断全部 udp 或全部 443 端口），存在误封风险！${PLAIN}" >&2
                echo -e "${YELLOW}💡 若要设置【同时满足 (AND)】的组合规则，请改用: xm route combo ${target} ${tokens[*]}${PLAIN}" >&2
                [ "$cli_mode" -eq 1 ] && return 1
                continue
            fi
            break
        fi
        [ "$cli_mode" -eq 1 ] && return 1
    done

    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg tag "$target" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前配置缺少出站 [${target}]！${PLAIN}"
            echo -e "${YELLOW}💡 若当前为旧版配置文件，请执行 'xm reinstall' 一键保持参数重装，即可自动升级为最新配置结构。${PLAIN}"
            return 1
        fi
    fi

    ROUTE_NEW_STRATEGY=""
    route_maybe_prompt_ip_strategy "$((1 - cli_mode))" "$spec_json"

    if [ -z "$ROUTE_NEW_STRATEGY" ] && jq -e --arg tag "$target" --argjson spec "$spec_json" '
        . as $root
        | ($spec | to_entries) | all(. as $e |
          if ($e.value | type == "array") then
            ([($root.routing.rules // [])[] | select(.outboundTag == $tag and (.[$e.key] | type == "array") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | .[$e.key][]] as $cur | ($e.value | all(. as $v | ($cur | index($v)) != null)))
          else
            any(($root.routing.rules // [])[]; .outboundTag == $tag and (.[$e.key] == $e.value) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))
          end
        )
    ' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}ℹ️ 以下规则已在 [${target}] 中，无需重复添加。${PLAIN}"
        return 0
    fi

    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    def insert_idx($t; $key):
      if $t == "block" or ($t == "direct" and ($key == "domain" or $key == "inboundTag")) then
        ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0])
      else
        ([to_entries[] | select(((.value.ruleTag // "") | startswith("auto-ipstack-")) or (.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null))) | .key] | .[0])
      end;
    (if $new_strategy != "" then .routing.domainStrategy = $new_strategy else . end)
    | .routing.rules |= (
        reduce ($spec | to_entries[]) as $item (. // [];
          ($item.key) as $k
          | ($item.value) as $v
          | if ($v | type == "array") then
              map(
                if (((.ruleTag // "") | startswith("auto-ipstack-")) | not) and .outboundTag != $tag and (.[$k] | type == "array") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1) then
                  .[$k] |= (. - $v)
                else . end
              )
              | map(select((.[$k] | type != "array") or (.[$k] | length > 0)))
              | ([to_entries[] | select((((.value.ruleTag // "") | startswith("auto-ipstack-")) | not) and .value.outboundTag == $tag and (.value[$k] | type == "array") and (([.value | keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) | .key] | .[0]) as $idx
              | if $idx != null then
                  .[$idx][$k] = ((.[$idx][$k] + $v) | uniq_keep)
                else
                  ({ "type": "field", "outboundTag": $tag, ($k): ($v | uniq_keep) }) as $new_rule
                  | insert_idx($tag; $k) as $ins
                  | if $ins != null then .[:$ins] + [$new_rule] + .[$ins:] else . + [$new_rule] end
                end
            else
              if any(.[]; .outboundTag == $tag and (.[$k] == $v) and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1)) then
                .
              else
                ({ "type": "field", "outboundTag": $tag, ($k): $v }) as $new_rule
                | insert_idx($tag; $k) as $ins
                | if $ins != null then .[:$ins] + [$new_rule] + .[$ins:] else . + [$new_rule] end
              end
            end
        )
      )
    | sync_ip_catchall
JQ
)

    if route_apply_jq "$jq_prog" --arg tag "$target" --argjson spec "$spec_json" --arg new_strategy "$ROUTE_NEW_STRATEGY"; then
        echo -e "${GREEN}✅ 已将规则加入 [${target}] (${spec_json}) 并重载 Xray！${PLAIN}"
        if [ "$target" = "warp-ipv6-out" ] && echo "$spec_json" | jq -e '(.domain // []) | any(startswith("geosite:") and (. != "geosite:openai" and . != "geosite:google-deepmind" and . != "geosite:anthropic" and . != "geosite:google-gemini" and . != "geosite:category-ai-!cn"))' >/dev/null 2>&1; then
            echo -e "${YELLOW}💡 提示: warp-ipv6-out 为严格纯 IPv6 (ForceIPv6)，遇到无 IPv6 记录的子域名（如 geosite:google 中的 android.clients.google.com）会直接断联。${PLAIN}"
            echo -e "${YELLOW}   若需“优先 IPv6、无 IPv6 自动回退 IPv4”，推荐改用: xm route add v6v4 <规则>${PLAIN}"
        fi
        if echo "$spec_json" | jq -e '(.domain | length // 0) > 0' >/dev/null 2>&1; then
            local earlier_geo_idx
            earlier_geo_idx=$(jq -r --arg tag "$target" --argjson spec "$spec_json" '
                ((.routing.rules // []) | to_entries) as $all
                | ([$all[] | select(.value.outboundTag == $tag and ((.value.domain // []) | any(. as $d | (($spec.domain // []) | index($d)) != null))) | .key] | last // 999999) as $my_idx
                | [$all[] | select(.key < $my_idx and .value.outboundTag != $tag and ((.value.domain // []) | any(startswith("geosite:"))))]
                | .[0].key // empty
            ' "$CONFIG" 2>/dev/null || true)
            if [ -n "$earlier_geo_idx" ]; then
                echo -e "${CYAN}💡 提示: 排在前面的规则 [$((earlier_geo_idx + 1))] 包含 geosite 宽泛匹配；若当前域名与其重叠且需优先命中 [${target}]，可执行 xm route move <新序号> $((earlier_geo_idx + 1))。${PLAIN}"
            fi
        fi
    fi
}

route_combo() {
    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target
    if [ -z "$target_raw" ]; then
        target=$(route_prompt_target) || return 0
    else
        target=$(route_normalize_target "$target_raw") || {
            echo -e "${RED}❌ 不支持的出口标识: ${target_raw} (可选: v6v4, v6, v4, direct, block)${PLAIN}"
            return 1
        }
    fi

    local cli_mode=0 raw_inputs=() tokens=() spec_json=""
    if [ $# -gt 0 ]; then
        cli_mode=1
        raw_inputs=("$@")
    fi

    while true; do
        tokens=()
        if [ "$cli_mode" -eq 0 ]; then
            local line=""
            echo -e "${CYAN}💡 组合规则将同一条规则内的所有条件设为【同时满足 (AND)】${PLAIN}"
            echo -e "${CYAN}   示例: net:udp port:443 (屏蔽QUIC) | in:xhttp-tunnel-in geoip:!cn (仅CF隧道走指定出口) | in:xhttp-h3-in geoip:cn${PLAIN}"
            read_tty -r -p "请输入组合条件 (空格分隔; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
        fi

        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "${raw_inputs[@]}")

        if [ ${#tokens[@]} -eq 0 ]; then
            [ "$cli_mode" -eq 1 ] && { echo -e "${RED}❌ 未提供有效组合条件！${PLAIN}"; return 1; }
            continue
        fi

        if spec_json=$(route_build_spec_json "${tokens[@]}"); then
            break
        fi
        [ "$cli_mode" -eq 1 ] && return 1
    done

    if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg tag "$target" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前配置缺少出站 [${target}]！${PLAIN}"
            echo -e "${YELLOW}💡 若当前为旧版配置文件，请执行 'xm reinstall' 一键保持参数重装，即可自动升级为最新配置结构。${PLAIN}"
            return 1
        fi
    fi

    ROUTE_NEW_STRATEGY=""
    route_maybe_prompt_ip_strategy "$((1 - cli_mode))" "$spec_json"

    local new_rule_json
    new_rule_json=$(jq -cn --arg tag "$target" --argjson spec "$spec_json" '{"type":"field","outboundTag":$tag} + $spec')
    if [ -z "$ROUTE_NEW_STRATEGY" ] && jq -e --argjson nr "$new_rule_json" 'any(.routing.rules[]?; . == $nr)' "$CONFIG" >/dev/null 2>&1; then
        echo -e "${YELLOW}ℹ️ 该组合规则已存在，无需重复添加。${PLAIN}"
        return 0
    fi

    local has_domain_or_in=0
    echo "$spec_json" | jq -e '.domain? != null or .inboundTag? != null' >/dev/null 2>&1 && has_domain_or_in=1

    local jq_prog
    jq_prog=$(
        route_jq_prelude
        cat << 'JQ'
    (if $new_strategy != "" then .routing.domainStrategy = $new_strategy else . end)
    | .routing.rules |= (
        (. // [])
        | if any(.[]; . == $nr) then . else
            (if ($tag == "block" or ($tag == "direct" and $prio == "1")) then
               ([to_entries[] | select(.value.outboundTag != "block") | .key] | .[0])
             else
               ([to_entries[] | select(((.value.ruleTag // "") | startswith("auto-ipstack-")) or (.value.outboundTag == "direct" and (.value.domain == null) and (.value.ip == null) and (.value.port == null) and (.value.sourcePort == null) and (.value.protocol == null) and (.value.inboundTag == null) and (.value.source == null))) | .key] | .[0])
             end) as $ins
            | if $ins != null then .[:$ins] + [$nr] + .[$ins:] else . + [$nr] end
          end
      )
    | sync_ip_catchall
JQ
)

    if route_apply_jq "$jq_prog" --arg tag "$target" --argjson nr "$new_rule_json" --arg new_strategy "$ROUTE_NEW_STRATEGY" --arg prio "$has_domain_or_in"; then
        echo -e "${GREEN}✅ 已添加组合规则 -> [${target}] (${spec_json}) 并重载 Xray！${PLAIN}"
    fi
}

route_del() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法修改分流规则！${PLAIN}"
        return 1
    fi

    local target_raw="${1:-}"
    [ $# -gt 0 ] && shift
    local target=""
    if [ -n "$target_raw" ]; then
        if target=$(route_normalize_target "$target_raw" 2>/dev/null); then
            :
        else
            set -- "$target_raw" "$@"
            target=""
        fi
    fi

    local item_specs="[]" rule_objs="[]" rule_indices="[]"
    if [ $# -gt 0 ]; then
        local tokens=() tok lowered cls field val rnum
        while IFS= read -r t; do
            [ -n "$t" ] && tokens+=("$t")
        done < <(route_tokenize_args "$@")

        for tok in "${tokens[@]}"; do
            lowered=$(echo "$tok" | tr '[:upper:]' '[:lower:]')
            if [[ "$lowered" =~ ^rule:([1-9][0-9]*)$ ]]; then
                rnum=$((BASH_REMATCH[1] - 1))
                rule_indices=$(jq -cn --argjson a "$rule_indices" --argjson i "$rnum" '$a + [$i] | unique')
                continue
            fi
            if cls=$(route_classify_token "$tok" 2>/dev/null); then
                field="${cls%%|*}"
                val="${cls#*|}"
                case "$field" in
                    protocol|inboundTag)
                        local p IFS_bak="$IFS" IFS=','
                        for p in $val; do
                            [ -n "$p" ] && item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$p" '$a + [{tag:$tag, field:$f, val:$v}]')
                        done
                        IFS="$IFS_bak"
                        ;;
                    domain|ip|source)
                        item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                        ;;
                    port|sourcePort|network)
                        item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                        ;;
                esac
            fi
            # 兼容历史直接传入裸字符串（如 domain:0）按所有数组字段字面值匹配移除
            item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg v "$tok" '$a + [{tag:$tag, field:"domain", val:$v}, {tag:$tag, field:"ip", val:$v}, {tag:$tag, field:"source", val:$v}, {tag:$tag, field:"protocol", val:$v}, {tag:$tag, field:"inboundTag", val:$v}]')
        done
    else
        local entries=() row idx=1 obj disp
        while IFS= read -r row; do
            [ -n "$row" ] && entries+=("$row")
        done < <(jq -c --arg tag "$target" '
          (.routing.rules // []) | to_entries[] |
          select($tag == "" or .value.outboundTag == $tag) |
          (.value | [keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")]) as $mkeys |
          if ($mkeys | length) == 1 and (.value[$mkeys[0]] | type == "array") then
            ($mkeys[0]) as $f |
            .value.outboundTag as $out |
            .value[$f][] |
            {kind:"item", tag:$out, field:$f, val:., disp:("(\($out) | \($f)) \(.)" + (if ($out=="warp-ipv6-out" and (.=="geosite:openai" or .=="geosite:google-deepmind")) then " [默认AI]" elif ($out=="block" and .=="geoip:private") then " [默认保护]" else "" end))}
          else
            .value as $r |
            [
              (if $r.domain? then "domain=[" + ($r.domain | join(", ")) + "]" else empty end),
              (if $r.ip? then "ip=[" + ($r.ip | join(", ")) + "]" else empty end),
              (if $r.source? then "source=[" + ($r.source | join(", ")) + "]" else empty end),
              (if $r.protocol? then "protocol=[" + ($r.protocol | join(", ")) + "]" else empty end),
              (if $r.inboundTag? then "inbound=[" + ($r.inboundTag | join(", ")) + "]" else empty end),
              (if $r.port? then "port=" + ($r.port | tostring) else empty end),
              (if $r.sourcePort? then "sourcePort=" + ($r.sourcePort | tostring) else empty end),
              (if $r.network? then "network=" + $r.network else empty end)
            ] as $parts |
            {kind:"rule", rule:$r, disp:("(\($r.outboundTag) | \(if ($mkeys | length) > 1 then "组合规则" else ($mkeys[0] // "rule") end)) \(if ($parts|length)>0 then ($parts|join(" & ")) else "all" end)" + (if ($r.outboundTag=="direct" and $r.network?=="tcp,udp" and ($mkeys|length)==1) then " [默认兜底]" else "" end))}
          end
        ' "$CONFIG")

        if [ ${#entries[@]} -eq 0 ]; then
            echo -e "${YELLOW}ℹ️ 当前没有可移除的分流规则。${PLAIN}"
            return 0
        fi

        echo -e "${CYAN}当前可移除的分流规则条目:${PLAIN}"
        idx=1
        for row in "${entries[@]}"; do
            disp=$(echo "$row" | jq -r '.disp')
            echo -e "  ${GREEN}[${idx}]${PLAIN} ${disp}"
            idx=$((idx + 1))
        done

        local line="" raw_inputs=() tokens=() tok sel_idx sel_row invalid=0 kind
        while true; do
            item_specs="[]"
            rule_objs="[]"
            invalid=0
            read_tty -p "请输入要移除的序号或规则值 (空格分隔; 回车或 0/q 取消): " line || return 0
            line=$(echo "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$line" in
                ""|0|q|Q|quit|exit)
                    echo -e "${YELLOW}已取消，未做任何修改。${PLAIN}"
                    return 0
                    ;;
            esac
            read -r -a raw_inputs <<< "$line"
            tokens=()
            while IFS= read -r t; do
                [ -n "$t" ] && tokens+=("$t")
            done < <(route_tokenize_args "${raw_inputs[@]}")

            for tok in "${tokens[@]}"; do
                if [[ "$tok" =~ ^[1-9][0-9]*$ ]]; then
                    sel_idx=$((tok - 1))
                    if [ "$sel_idx" -ge 0 ] && [ "$sel_idx" -lt "${#entries[@]}" ]; then
                        sel_row="${entries[$sel_idx]}"
                        kind=$(echo "$sel_row" | jq -r '.kind')
                        if [ "$kind" = "item" ]; then
                            item_specs=$(jq -cn --argjson a "$item_specs" --argjson r "$sel_row" '$a + [{tag:$r.tag, field:$r.field, val:$r.val}]')
                        else
                            rule_objs=$(jq -cn --argjson a "$rule_objs" --argjson r "$sel_row" '$a + [$r.rule]')
                        fi
                    else
                        echo -e "${RED}❌ 序号超出范围: ${tok} (可选 1-${#entries[@]})${PLAIN}"
                        invalid=1
                    fi
                else
                    local cls field val
                    if cls=$(route_classify_token "$tok" 2>/dev/null); then
                        field="${cls%%|*}"
                        val="${cls#*|}"
                        case "$field" in
                            protocol|inboundTag)
                                local p IFS_bak="$IFS" IFS=','
                                for p in $val; do
                                    [ -n "$p" ] && item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$p" '$a + [{tag:$tag, field:$f, val:$v}]')
                                done
                                IFS="$IFS_bak"
                                ;;
                            *)
                                item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg f "$field" --arg v "$val" '$a + [{tag:$tag, field:$f, val:$v}]')
                                ;;
                        esac
                    fi
                    item_specs=$(jq -cn --argjson a "$item_specs" --arg tag "$target" --arg v "$tok" '$a + [{tag:$tag, field:"domain", val:$v}, {tag:$tag, field:"ip", val:$v}, {tag:$tag, field:"source", val:$v}, {tag:$tag, field:"protocol", val:$v}, {tag:$tag, field:"inboundTag", val:$v}]')
                fi
            done
            [ "$invalid" -eq 1 ] && continue
            if [ "$item_specs" != "[]" ] || [ "$rule_objs" != "[]" ]; then
                break
            fi
        done
    fi

    local jq_filter='
    .routing.rules |= (
      (. // [])
      | to_entries
      | map(select(.key as $k | ($rindices | index($k)) == null))
      | map(.value)
      | map(select(. as $r | ($robjs | index($r)) == null))
      | map(
          . as $r
          | ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) as $mcnt
          | if $mcnt == 1 then
              ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | .[0]) as $f
              | .outboundTag as $out
              | if (.[$f] | type == "array") then
                  .[$f] |= map(select(. as $v | (any($specs[]; (.tag == "" or .tag == $out) and .field == $f and .val == $v) | not)))
                elif ($f == "port" or $f == "sourcePort") then
                  ((.[$f] | tostring) | split(",")) as $segs
                  | ($segs | map(select(. as $s | (any($specs[]; (.tag == "" or .tag == $out) and .field == $f and ((.val | split(",")) | index($s) != null)) | not)))) as $kept
                  | if ($kept | length) == 0 then empty
                    else .[$f] = ($kept | join(","))
                    end
                elif any($specs[]; (.tag == "" or .tag == $out) and .field == $f and (.val == ($r[$f] | tostring))) then
                  empty
                else . end
            else . end
        )
      | map(
          ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) as $mcnt
          | if $mcnt == 1 then
              ([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | .[0]) as $f
              | select((.[$f] | type != "array") or (.[$f] | length > 0))
            else . end
        )
    )'

    local changed=0
    if jq -e --argjson specs "$item_specs" --argjson robjs "$rule_objs" --argjson rindices "$rule_indices" \
       "(.routing.rules // []) as \$orig | ($jq_filter) | (.routing.rules // []) != \$orig" "$CONFIG" >/dev/null 2>&1; then
        changed=1
    fi
    if [ "$changed" -eq 0 ]; then
        echo -e "${YELLOW}⚠️ 未在当前分流规则中找到匹配项（未修改配置，无需重启）。${PLAIN}"
        return 0
    fi

    if route_apply_jq "$jq_filter" --argjson specs "$item_specs" --argjson robjs "$rule_objs" --argjson rindices "$rule_indices"; then
        echo -e "${GREEN}✅ 已移除匹配的分流规则并重载 Xray！${PLAIN}"
    fi
}

route_move() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法调整规则顺序！${PLAIN}"
        return 1
    fi
    local total
    total=$(jq '(.routing.rules // []) | length' "$CONFIG" 2>/dev/null || echo 0)
    if [ "$total" -lt 2 ]; then
        echo -e "${YELLOW}ℹ️ 当前规则不足两条，无需调整顺序。${PLAIN}"
        return 0
    fi

    local from_idx="${1:-}" to_idx="${2:-}"
    if [ -z "$from_idx" ] || [ -z "$to_idx" ]; then
        route_list
        echo ""
        read_tty -p "请输入要移动的规则原序号 [1-${total}，回车取消]: " from_idx || return 0
        from_idx=$(echo "$from_idx" | tr -d ' \t\r\n')
        [ -z "$from_idx" ] || [ "$from_idx" = "0" ] && return 0
        read_tty -p "请输入目标位置序号 [1-${total}]: " to_idx || return 0
        to_idx=$(echo "$to_idx" | tr -d ' \t\r\n')
    fi

    if [[ ! "$from_idx" =~ ^[1-9][0-9]*$ ]] || [[ ! "$to_idx" =~ ^[1-9][0-9]*$ ]] || [ "$from_idx" -gt "$total" ] || [ "$to_idx" -gt "$total" ]; then
        echo -e "${RED}❌ 序号无效，请输入 1-${total} 之间的整数！${PLAIN}"
        return 1
    fi
    if [ "$from_idx" -eq "$to_idx" ]; then
        echo -e "${YELLOW}ℹ️ 原序号与目标序号相同，无需移动。${PLAIN}"
        return 0
    fi

    local f0=$((from_idx - 1)) t0=$((to_idx - 1))
    local jq_prog='
        .routing.rules |= (
            .[$f] as $item
            | (.[0:$f] + .[$f+1:]) as $rest
            | ($rest[0:$t] + [$item] + $rest[$t:])
        )
    '
    if route_apply_jq "$jq_prog" --argjson f "$f0" --argjson t "$t0"; then
        echo -e "${GREEN}✅ 已将规则 [${from_idx}] 移动至 [${to_idx}] 并重载 Xray！${PLAIN}"
        route_list
    fi
}

route_adapt_stack() {
    [ -f "$CONFIG" ] || { echo -e "${RED}❌ 未找到配置文件 $CONFIG${PLAIN}"; return 1; }
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}❌ 当前系统缺少 jq，无法校准协议栈配置！${PLAIN}"
        return 1
    fi
    local mode_arg="${1:-auto}"
    mode_arg=$(printf '%s' "$mode_arg" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]')
    case "$mode_arg" in
        ""|auto) mode_arg="auto" ;;
        v4|ipv4|4) mode_arg="v4" ;;
        v6|ipv6|6) mode_arg="v6" ;;
        dual|v4v6|both) mode_arg="dual" ;;
        *)
            echo -e "${RED}❌ 不支持的协议栈模式: ${mode_arg}（可选: auto, v4, v6, dual）${PLAIN}"
            return 1
            ;;
    esac

    [ "$mode_arg" = "auto" ] && echo -e "${CYAN}>>> 正在探测当前 VPS IPv4 / IPv6 公网连通性并校准出站与分流兜底...${PLAIN}"
    local host_v4=1 host_v6=0 listen_addr="::" dns_json=""
    read -r host_v4 host_v6 <<< "$(xm_detect_host_ip_stack "$mode_arg")"
    listen_addr=$(xm_get_xray_listen_addr)

    local dns_items=()
    if [ "$host_v4" -eq 1 ]; then
        dns_items+=('"https+local://1.1.1.1/dns-query"' '"https+local://8.8.8.8/dns-query"')
    fi
    if [ "$host_v6" -eq 1 ]; then
        dns_items+=('"https+local://[2606:4700:4700::1111]/dns-query"' '"https+local://[2001:4860:4860::8888]/dns-query"')
    fi
    dns_items+=('"localhost"')
    local IFS=','
    dns_json="[${dns_items[*]}]"
    unset IFS

    local jq_prog='
        def is_pure_v4_cidr: (type == "string") and test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+(/[0-9]+)?$");
        def is_pure_v6_cidr: (type == "string") and contains(":") and (startswith("geoip:") | not) and (startswith("ext:") | not);
        def is_direct_catchall:
          (.outboundTag == "direct") and (.network == "tcp,udp")
          and (((.ruleTag // "") | startswith("auto-ipstack-")) | not)
          and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1);
        def has_non_direct_catchall:
          ([(.routing.rules // [])[] | select((.outboundTag != "direct") and (.network == "tcp,udp") and (([keys[] | select(. != "type" and . != "outboundTag" and . != "balancerTag" and . != "ruleTag")] | length) == 1))] | length) > 0;

        ([(.outbounds // [])[].tag]) as $valid_outs
        | (($valid_outs | index("warp-ipv4-out")) != null) as $has_w4
        | (($valid_outs | index("warp-ipv6-out")) != null) as $has_w6
        | (if ($hv4 == 1 and $hv6 == 1) then "UseIP"
           elif ($hv4 == 1 and $hv6 == 0) then "UseIPv4"
           elif ($hv4 == 0 and $hv6 == 1) then (if $has_w4 then "UseIPv6" else "AsIs" end)
           else "UseIP" end) as $direct_ds
        | .dns = ((.dns // {}) | .servers = $dns_servers | .queryStrategy = "UseIP")
        | .inbounds |= map(if (.listen == "::" or .listen == "0.0.0.0") then .listen = $listen_addr else . end)
        | .outbounds |= map(
            if .tag == "direct" then
              if $direct_ds == "AsIs" then
                if (.streamSettings.sockopt? != null) then
                  .streamSettings.sockopt |= del(.domainStrategy)
                  | if (.streamSettings.sockopt | length) == 0 then .streamSettings |= del(.sockopt) else . end
                  | if (.streamSettings | length) == 0 then del(.streamSettings) else . end
                else . end
              else
                .streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {"domainStrategy": $direct_ds}))
              end
            elif (.protocol == "wireguard") and ((.settings.peers // []) | length > 0) then
              (.settings.peers[0].endpoint // "") as $ep
              | ($ep | startswith("[")) as $ep_v6
              | ($ep | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:[0-9]+$")) as $ep_v4
              | (($ep | split(":") | last) // "2408") as $p_raw
              | (if ($p_raw | test("^[0-9]+$")) then $p_raw else "2408" end) as $ep_port
              | if ($ep_v6 and $hv6 == 0 and $hv4 == 1) then
                  .settings.peers[0].endpoint = ("162.159.192.1:" + $ep_port)
                elif ($ep_v4 and $hv4 == 0 and $hv6 == 1) then
                  .settings.peers[0].endpoint = ("[2606:4700:d0::a29f:c001]:" + $ep_port)
                else . end
            else . end
          )
        | (([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("auto-ipstack-"))] | length) > 0) as $had_prev_auto
        | .routing.rules = [(.routing.rules // [])[] | select(((.ruleTag // "") | startswith("auto-ipstack-")) | not)]
        | (if ($had_prev_auto and ($hv4 == 1 and $hv6 == 1) and ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ([(.routing.rules // [])[] | select((.ip // null) != null and .ip != ["geoip:private"])] | length == 0)) then
             .routing.domainStrategy = "AsIs"
           else . end)
        | if ($hv4 == 0 and $hv6 == 1 and $has_w4) then
            .routing.rules = (
              reduce (.routing.rules // [])[] as $r ([];
                if ($r.outboundTag == "direct") and (($r.ip // null) | type == "array") then
                  ([$r.ip[] | select(is_pure_v4_cidr)]) as $v4s
                  | ([$r.ip[] | select(is_pure_v4_cidr | not)]) as $rest
                  | if ($v4s | length) == 0 then . + [$r]
                    elif ($rest | length) == 0 then . + [($r | .outboundTag = "warp-ipv4-out")]
                    else . + [($r | .ip = $rest), ($r | .outboundTag = "warp-ipv4-out" | .ip = $v4s)] end
                else . + [$r] end
              )
            )
          elif ($hv4 == 1 and $hv6 == 0 and $has_w6) then
            .routing.rules = (
              reduce (.routing.rules // [])[] as $r ([];
                if ($r.outboundTag == "direct") and (($r.ip // null) | type == "array") then
                  ([$r.ip[] | select(is_pure_v6_cidr)]) as $v6s
                  | ([$r.ip[] | select(is_pure_v6_cidr | not)]) as $rest
                  | if ($v6s | length) == 0 then . + [$r]
                    elif ($rest | length) == 0 then . + [($r | .outboundTag = "warp-ipv6-out")]
                    else . + [($r | .ip = $rest), ($r | .outboundTag = "warp-ipv6-out" | .ip = $v6s)] end
                else . + [$r] end
              )
            )
          else . end
        | if has_non_direct_catchall then
            .routing.rules |= map(select(is_direct_catchall | not))
          elif ($hv4 == 0 and $hv6 == 1 and $has_w4) then
            (if ((.routing.domainStrategy // "AsIs") == "AsIs") then .routing.domainStrategy = "IPIfNonMatch" else . end)
            | .routing.rules |= map(select(is_direct_catchall | not))
            | .routing.rules += [
                {"type":"field","ruleTag":"auto-ipstack-direct","outboundTag":"direct","ip":["::/0"]},
                {"type":"field","ruleTag":"auto-ipstack-warp","outboundTag":"warp-ipv4-out","ip":["0.0.0.0/0"]}
              ]
          elif ($hv4 == 1 and $hv6 == 0 and $has_w6) then
            (if ((.routing.domainStrategy // "AsIs") == "AsIs") then .routing.domainStrategy = "IPIfNonMatch" else . end)
            | .routing.rules |= map(select(is_direct_catchall | not))
            | .routing.rules += [
                {"type":"field","ruleTag":"auto-ipstack-direct","outboundTag":"direct","ip":["0.0.0.0/0"]},
                {"type":"field","ruleTag":"auto-ipstack-warp","outboundTag":"warp-ipv6-out","ip":["::/0"]}
              ]
          else
            if ((.routing.domainStrategy // "AsIs") == "IPIfNonMatch") and ((.outbounds[0].tag // "") == "direct") then
              .routing.rules |= map(select(is_direct_catchall | not))
            elif ((.routing.domainStrategy // "AsIs") == "AsIs") and ((.outbounds[0].tag // "") == "direct") and ([(.routing.rules // [])[] | select(is_direct_catchall)] | length == 0) then
              .routing.rules += [{"type":"field","outboundTag":"direct","network":"tcp,udp"}]
            else . end
          end
    '
    if route_apply_jq "$jq_prog" --argjson hv4 "$host_v4" --argjson hv6 "$host_v6" --arg listen_addr "$listen_addr" --argjson dns_servers "$dns_json"; then
        if [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
            echo -e "${GREEN}✅ 已按【纯 IPv6 单栈】完成校准：direct=UseIPv6 + 纯 IPv4 站点/IP 自动经 WARP IPv4 兜底访问！${PLAIN}"
        elif [ "$host_v4" -eq 1 ] && [ "$host_v6" -eq 0 ]; then
            echo -e "${GREEN}✅ 已按【纯 IPv4 单栈】完成校准：direct=UseIPv4 + 纯 IPv6 目标自动经 WARP IPv6 兜底访问！${PLAIN}"
        else
            echo -e "${GREEN}✅ 已按【IPv4 + IPv6 双栈】完成校准：direct=UseIP 原生双栈直连（已移除单栈绕行兜底）！${PLAIN}"
        fi

        # 联动刷新处于 auto 协议栈模式的 cloudflared --edge-ip-version
        load_tunnel_meta
        if is_tunnel_active && [ "${CF_TUNNEL_IP_VERSION:-auto}" = "auto" ]; then
            local _target_cf_ipv="auto"
            if [ "$host_v4" -eq 1 ] && [ "$host_v6" -eq 0 ]; then
                _target_cf_ipv="4"
            elif [ "$host_v4" -eq 0 ] && [ "$host_v6" -eq 1 ]; then
                _target_cf_ipv="6"
            fi
            if is_systemd && _cf_core_is_managed_unit; then
                local _cur_u_ipv=""
                _cur_u_ipv=$(sed -nE 's/.*--edge-ip-version[=[:space:]]+(auto|4|6).*/\1/p' /etc/systemd/system/cloudflared.service 2>/dev/null | head -n1)
                if [ -n "$_cur_u_ipv" ] && [ "$_cur_u_ipv" != "$_target_cf_ipv" ]; then
                    if declare -F write_cloudflared_unit_local >/dev/null 2>&1; then
                        local _saved_ipv="$CF_TUNNEL_IP_VERSION"
                        CF_TUNNEL_IP_VERSION="$_target_cf_ipv"
                        write_cloudflared_unit_local "$(_cf_core_effective_proto)"
                        CF_TUNNEL_IP_VERSION="$_saved_ipv"
                        systemctl daemon-reload 2>/dev/null || true
                        if systemctl is-active --quiet cloudflared 2>/dev/null; then
                            systemctl restart --no-block cloudflared 2>/dev/null || true
                            echo -e "${GREEN}✅ 已联动刷新 cloudflared 边缘连接协议栈 (--edge-ip-version ${_target_cf_ipv})！${PLAIN}"
                        fi
                    fi
                fi
            elif ! is_systemd && [ ! -f /etc/xray/.stopped ] && is_proc_alive cloudflared; then
                local _cur_cf_args=""
                _cur_cf_args=$(list_live_procs cloudflared)
                if ! printf '%s\n' "$_cur_cf_args" | grep -qE -- "--edge-ip-version[=[:space:]]+${_target_cf_ipv}([[:space:]]|$)"; then
                    mkdir -p /etc/xray 2>/dev/null || true
                    printf '%s\n' "$$" > /etc/xray/.cf_maint.lock 2>/dev/null || true
                    stop_proc_graceful cloudflared
                    local _saved_ipv="$CF_TUNNEL_IP_VERSION"
                    CF_TUNNEL_IP_VERSION="$_target_cf_ipv"
                    start_cloudflared_container || true
                    CF_TUNNEL_IP_VERSION="$_saved_ipv"
                    rm -f /etc/xray/.cf_maint.lock 2>/dev/null || true
                    echo -e "${GREEN}✅ 已联动刷新 cloudflared 边缘连接协议栈 (--edge-ip-version ${_target_cf_ipv})！${PLAIN}"
                fi
            fi
        fi

        route_list
    fi
}

route_print_help() {
    echo "用法:"
    echo "  xm route list                                          查看出站、解析策略与所有分流规则"
    echo "  xm route add <v6v4|v6|v4|direct|block> <规则...>       添加独立条件 (如: geosite:google 1.2.3.4 in:xhttp-tunnel-in)"
    echo "  xm route combo <v6v4|v6|v4|direct|block> <条件...>     添加组合条件 AND 规则 (如: v6v4 in:xhttp-tunnel-in geoip:!cn)"
    echo "  xm route del [出口] <规则...|rule:序号>                移除分流规则 (支持 rule:2 / 域名 / IP / port:443)"
    echo "  xm route move <原序号> <目标序号>                      调整规则匹配优先级顺序"
    echo "  xm route strategy <AsIs|IPIfNonMatch|IPOnDemand>       切换 routing.domainStrategy"
    echo "  xm route stack [auto|v4|v6|dual]                       按宿主机单栈/双栈自适应校准直连策略与 WARP 兜底"
}

manage_routes() {
    local _rarg
    for _rarg in "$@"; do
        case "$_rarg" in
            help|-h|--help)
                route_print_help
                return 0
                ;;
        esac
    done
    local action="${1:-}"
    [ $# -gt 0 ] && shift
    case "$action" in
        help|-h|--help)
            route_print_help
            return 0
            ;;
        list|ls|show)
            route_list
            ;;
        add)
            route_add "$@"
            ;;
        combo|and)
            route_combo "$@"
            ;;
        del|rm|remove|delete)
            route_del "$@"
            ;;
        move|mv|order)
            route_move "$@"
            ;;
        strategy|dns)
            route_set_strategy "${1:-}"
            ;;
        stack|adapt|adapt-stack|ip-stack)
            route_adapt_stack "${1:-auto}"
            ;;
        "")
            while true; do
                echo ""
                route_list || true
                local cur_st
                cur_st=$(jq -r '.routing.domainStrategy // "AsIs"' "$CONFIG" 2>/dev/null || echo "AsIs")
                echo ""
                echo -e "${CYAN}分流路由管理 (支持 域名/URL/IP/CIDR/GeoIP/GeoSite/端口/协议/入站/组合):${PLAIN}"
                echo -e "  ${GREEN}1.${PLAIN} 添加分流规则 -> WARP IPv6优先/回退IPv4 (${CYAN}warp-v6v4-out${PLAIN}，推荐泛规则/Google)"
                echo -e "  ${GREEN}2.${PLAIN} 添加分流规则 -> WARP 严格纯 IPv6       (${CYAN}warp-ipv6-out${PLAIN}，推荐 AI 防风控)"
                echo -e "  ${GREEN}3.${PLAIN} 添加分流规则 -> WARP 严格纯 IPv4       (${CYAN}warp-ipv4-out${PLAIN})"
                echo -e "  ${GREEN}4.${PLAIN} 添加分流规则 -> VPS 直连               (${CYAN}direct${PLAIN})"
                echo -e "  ${GREEN}5.${PLAIN} 添加屏蔽规则 -> 拦截黑洞               (${CYAN}block${PLAIN}，如广告/BT)"
                echo -e "  ${GREEN}6.${PLAIN} 添加组合条件规则 (多条件 AND，如 net:udp port:443 屏蔽 QUIC)"
                echo -e "  ${GREEN}7.${PLAIN} 移除分流规则（支持序号/规则内容）"
                echo -e "  ${GREEN}8.${PLAIN} 切换域名解析策略 (当前: ${YELLOW}${cur_st}${PLAIN})"
                echo -e "  ${GREEN}9.${PLAIN} 调整分流规则优先级顺序 (move)"
                echo -e "  ${GREEN}10.${PLAIN} 按当前 VPS IPv4/IPv6 单双栈自适应校准 DNS、直连策略与兜底分流 (stack)"
                echo -e "  ${GREEN}0.${PLAIN} 返回主菜单"
                local choice=""
                read_tty -p "请选择 [0-10]: " choice || return 0
                choice=$(echo "$choice" | tr -d ' \t\r\n')
                case "$choice" in
                    1) route_add "v6v4" || true ;;
                    2) route_add "v6" || true ;;
                    3) route_add "v4" || true ;;
                    4) route_add "direct" || true ;;
                    5) route_add "block" || true ;;
                    6) route_combo || true ;;
                    7) route_del || true ;;
                    8) route_set_strategy || true ;;
                    9) route_move || true ;;
                    10) route_adapt_stack "auto" || true ;;
                    0|"") return 0 ;;
                    *) echo -e "${RED}无效选项，请重新输入！${PLAIN}" ;;
                esac
            done
            ;;
        *)
            route_print_help
            return 1
            ;;
    esac
}
