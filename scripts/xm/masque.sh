#!/usr/bin/env bash
# Native Xray MASQUE. Only an explicit register command creates a device.
_mq_register() (
    set -o pipefail
    umask 077
    local dir cache tmp api id status key serial
    dir=$(_warp_etc_dir)
    cache="$dir/warp-masque.json"
    api=https://api.cloudflareclient.com/v0a4471/reg
    [ "${1:-}" = --accept-tos ] && [ "$#" = 1 ] || {
        echo "请先阅读 https://www.cloudflare.com/application/terms/ ，同意后执行 xm warp masque register --accept-tos"
        return 1
    }
    [ -s "$CONFIG" ] && jq -e '.outbounds[]? | select(.tag=="warp-out" or .tag=="socks-warp")' "$CONFIG" >/dev/null ||
        { echo "请先配置 WARP 出站"; return 1; }
    [ ! -e "$cache" ] || { echo "已有 MASQUE 凭据，跳过注册。"; return 0; }
    tmp=$(mktemp -d "$dir/.mq.XXXXXX") || return 1
    trap 'rm -rf "$tmp"' EXIT
    local -a http=(-q -sS --connect-timeout 10 --max-time 25 -w '%{http_code}'
        -H 'User-Agent: WARP for Android' -H 'CF-Client-Version: a-6.35-4471'
        -H 'Content-Type: application/json; charset=UTF-8')
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$tmp/dev" || return 1
    openssl ec -in "$tmp/dev" -outform DER 2>/dev/null | openssl base64 -A > "$tmp/key" || return 1
    key=$(openssl pkey -in "$tmp/dev" -pubout -outform DER | openssl base64 -A) || return 1
    jq -n --arg k "$key" '{key:$k,key_type:"secp256r1",tunnel_type:"masque"}' > "$tmp/bind" || return 1
    serial=$(openssl rand -hex 8) || return 1
    key=$(openssl genpkey -algorithm X25519 | openssl pkey -pubout -outform DER | tail -c 32 | openssl base64 -A) || return 1
    jq -n --arg k "$key" --arg s "$serial" --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
        '{key:$k,install_id:"",fcm_token:"",tos:$t,model:"PC",serial_number:$s,os_version:"",
          key_type:"curve25519",tunnel_type:"wireguard",locale:"en_US"}' > "$tmp/reg" || return 1
    status=$(curl "${http[@]}" -o "$tmp/device" --data-binary "@$tmp/reg" "$api") || return 1
    [ "$status" = 200 ] || { echo "WARP 注册失败 HTTP $status"; return 1; }
    id=$(jq -er '.id | select(test("^[a-zA-Z0-9-]+$"))' "$tmp/device" | tr -d '\r') || return 1
    jq -er '.token | select(length>0 and (test("[\r\n]")|not)) | "Authorization: Bearer "+.' "$tmp/device" > "$tmp/auth" || return 1
    status=$(curl "${http[@]}" -o "$tmp/result" -X PATCH -H "@$tmp/auth" --data-binary "@$tmp/bind" "$api/$id") || return 1
    [ "$status" = 200 ] || { echo "MASQUE 绑定失败 HTTP $status"; return 1; }
    jq -e --rawfile k "$tmp/key" '
        select(.tunnel_type=="masque") | .config | .peers[0] as $p |
        {private_key:$k,endpoint_pub_key:$p.public_key,ipv4:.interface.addresses.v4,
         ipv6:.interface.addresses.v6,endpoint_v4:($p.endpoint.v4|split(":")[0])}
        | select(all(.[]; type=="string" and length>0))' "$tmp/result" > "$tmp/profile" || return 1
    chmod 600 "$tmp/profile" && mv "$tmp/profile" "$cache" || return 1
    echo "MASQUE 已注册，凭据仅保存在本机。"
)

_mq_render() {
    jq -e --arg proto "$1" --arg stack "$(_warp_detect_host_stack)" '
        def cidr($n): split("/")[0]+"/"+$n;
        (.streamSettings.masqueSettings.warp // .) as $w |
        (if $stack=="0 1" then
            (if $proto=="h2" then .endpoint_h2_v6 else .endpoint_v6 end) |
            select(. != "") // "2606:4700:103::2"
         else
            (if $proto=="h2" then .endpoint_h2_v4 else .endpoint_v4 end) |
            select(. != "") // "162.159.198.2"
         end) as $ip |
        {tag:"warp-out",protocol:"masque",settings:{address:$ip,port:443},
         streamSettings:{network:"masque",security:"tls",
           tlsSettings:{serverName:"consumer-masque.cloudflareclient.com",alpn:[$proto]},
           masqueSettings:{warp:{
             privateKey:($w.privateKey // $w.private_key),
             publicKey:(($w.publicKey // $w.endpoint_pub_key // $w.public_key) |
               gsub("-----[A-Z ]+-----|[[:space:]]";"")),
             address:($w.address // [(($w.ipv4 // $w.v4)|cidr("32")),(($w.ipv6 // $w.v6)|cidr("128"))])
           }}}} | select(.streamSettings.masqueSettings.warp | (.privateKey and .publicKey and (.address|length>0)))' "$2" 2>/dev/null
}

_mq_probe() (
    local file="$1" tmp port pid="" trace attempt secret
    umask 077
    tmp=$(mktemp -d) || return 1
    trap 'if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT
    port=$((20000+RANDOM))
    secret=$(openssl rand -hex 16) || return 1
    jq --argjson port "$port" --arg pass "$secret" '
      {log:{loglevel:"error"},inbounds:[{listen:"127.0.0.1",port:$port,protocol:"socks",
       settings:{auth:"password",accounts:[{user:"xm",pass:$pass}]}}],outbounds:[
       {protocol:"freedom",tag:"warp-v6v4-out",streamSettings:{sockopt:{domainStrategy:"ForceIPv6v4",dialerProxy:"warp-out"}}},.]}' "$file" > "$tmp/test.json" || return 1
    "$XRAY_BIN" run -test -c "$tmp/test.json" >/dev/null 2>&1 || { echo "MASQUE 配置校验失败，请检查凭据和内核版本"; return 1; }
    "$XRAY_BIN" run -c "$tmp/test.json" > "$tmp/log" 2>&1 &
    pid=$!
    for attempt in 1 2; do
        sleep 1
        kill -0 "$pid" 2>/dev/null || break
        if trace=$(curl -q -fsS --connect-timeout 7 --max-time 12 --noproxy "" \
            --proxy-user "xm:$secret" --socks5-hostname "127.0.0.1:$port" https://1.1.1.1/cdn-cgi/trace) &&
            kill -0 "$pid" 2>/dev/null && printf '%s\n' "$trace" | tr -d '\r' | grep -Ex 'warp=(on|plus)'; then
            return 0
        fi
    done
    echo "未能确认 Cloudflare WARP 出口。"
    return 1
)

_mq_apply() (
    umask 077
    local action=$1 proto=${2:-h2} cache tmp
    local tool
    for tool in jq curl openssl; do
        command -v "$tool" >/dev/null || { echo "缺少 $tool"; return 1; }
    done
    [ "$#" -le 2 ] && [[ "$proto" =~ ^h[23]$ ]] || { echo "请选择 h2 或 h3"; return 1; }
    cache="$(_warp_etc_dir)/warp-masque.json"
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf "$tmp"' EXIT
    if [ "$action" = current ]; then
        jq -e '.outbounds[]|select(.tag=="warp-out" and .protocol=="masque")' "$CONFIG" > "$tmp/out" || return 1
    else
        [ -s "$cache" ] || { echo "请先执行 xm warp masque register，或导入 warp-masque.json"; return 1; }
        _mq_render "$proto" "$cache" > "$tmp/out" || { echo "MASQUE 凭据无效"; return 1; }
    fi
    if [ "$action" != switch ]; then
        _mq_probe "$tmp/out"
        return $?
    fi
    jq -e --slurpfile mq "$tmp/out" '
        def managed: (.tag=="warp-out" and (.protocol=="wireguard" or .protocol=="masque"))
                  or (.tag=="socks-warp" and .protocol=="socks");
        select(([.outbounds[]|select(.tag=="socks-warp" or .tag=="warp-out")]|length)==1)
        | select(($mq|length)==1 and ([.outbounds[]|select(managed)]|length)==1)
        | .outbounds |= map(if managed then $mq[0]
            elif .streamSettings.sockopt.dialerProxy=="socks-warp"
            then .streamSettings.sockopt.dialerProxy="warp-out" else . end)
        | (.routing.rules[]? | select(.outboundTag=="socks-warp").outboundTag)="warp-out"
        ' "$CONFIG" > "$tmp/new.json" || { echo "请先配置唯一的 WARP 出站"; return 1; }
    XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -c "$tmp/new.json" >/dev/null 2>&1 ||
        { echo "配置校验失败，请检查 Xray 版本"; return 1; }
    echo "正在验证 MASQUE $proto 出口…"
    if ! _mq_probe "$tmp/out"; then
        if [ "$#" = 1 ]; then
            echo "H2 未通过，尝试 H3"
            _mq_apply switch h3
            return $?
        fi
        echo "保持当前配置"
        return 1
    fi
    if [ ! -s "$WARP_CACHE_FILE" ] && jq -e '.outbounds[]|select(.tag=="warp-out" and .protocol=="wireguard")' "$CONFIG" >/dev/null; then
        warp_load_cache_json && warp_save_cache_json && [ -s "$WARP_CACHE_FILE" ] ||
            { echo "无法保留原 WireGuard 凭据，取消切换"; return 1; }
    fi
    xm_commit_config "$tmp/new.json" || return 1
    echo "已切换至 Xray MASQUE $proto"
)

_mq_command() {
    case "${1:-}" in
        register) shift; xm_config_locked _mq_register "$@" ;;
        test) shift; _mq_apply test "$@" ;;
        *) echo "xm warp masque register --accept-tos | xm warp masque test [h2|h3]"; return 1 ;;
    esac
}

_mq_menu() {
    local choice answer
    if [ ! -s "$(_warp_etc_dir)/warp-masque.json" ]; then
        echo "https://www.cloudflare.com/application/terms/"
        read_tty -r -p "同意条款并注册一台免费 WARP 设备？[y/N] " answer || return 1
        [[ "$answer" =~ ^[Yy]$ ]] || return 1
        _mq_command register --accept-tos || return 1
    fi
    read_tty -r -p "MASQUE 传输 回车自动（H2 优先） 1. H2 2. H3 0. 返回 " choice || return 1
    case "$choice" in
        "") warp_manage_mode masque ;;
        1) warp_manage_mode masque h2 ;;
        2) warp_manage_mode masque h3 ;;
        *) return 0 ;;
    esac
}

_mq_heal() {
    local opt
    for opt in "$@"; do
        case "$opt" in
            --quiet) ;;
            --ai) echo "MASQUE 仅检查 WARP 连通性，不自动更换设备" ;;
            *) return 1 ;;
        esac
    done
    xm_config_locked _mq_heal_locked
}

_mq_heal_locked() {
    warp_is_masque || return 1
    _mq_apply current && return 0
    if [ "$(warp_masque_proto)" = h2 ]; then
        _mq_apply switch h3
    else
        _mq_apply switch h2
    fi
}
