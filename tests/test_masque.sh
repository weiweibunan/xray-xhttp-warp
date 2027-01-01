#!/usr/bin/env bash
# Real Xray parser, ephemeral keys, no network or Cloudflare device.
set -eo pipefail
cd "$(dirname "$0")/.."
source scripts/xm/core.sh
source scripts/xm/masque.sh
source scripts/xm/warp.sh
umask 077
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
CONFIG="$d/config.json"
WARP_CACHE_FILE="$d/warp-tunnel.json"
TUNNEL_CONF="$d/tunnel.conf"
XM_ETC_DIR="$d"
TUNNEL_MODE=1
load_tunnel_meta() { :; }
_core_was_xray_running() { return 1; }
curl() { echo warp=off; }
cat > "$CONFIG" <<'EOF'
{"outbounds":[{"protocol":"freedom","tag":"direct"},
 {"protocol":"freedom","tag":"warp-v6v4-out","streamSettings":{"sockopt":{"dialerProxy":"socks-warp"}}},
 {"tag":"socks-warp","protocol":"socks","settings":{"address":"127.0.0.1","port":40000}}],
 "routing":{"rules":[{"type":"field","network":"tcp","outboundTag":"socks-warp"}]}}
EOF
openssl ecparam -name prime256v1 -genkey -noout -out "$d/key"
openssl ec -in "$d/key" -outform DER 2>/dev/null | openssl base64 -A > "$d/priv"
openssl pkey -in "$d/key" -pubout > "$d/pub"
jq -n --rawfile k "$d/priv" --rawfile p "$d/pub" \
    '{private_key:$k,endpoint_pub_key:$p,ipv4:"172.16.0.2",ipv6:"2606:4700:110::1"}' > "$d/warp-masque.json"
XM_TEST_HOST_STACK=v6 _mq_render h2 "$d/warp-masque.json" | jq -e '.settings.address=="2606:4700:103::2"' >/dev/null
if manage_warp masque register; then exit 1; fi
if manage_warp masque test h2; then exit 1; fi
_mq_probe() {
    local p
    p=$(jq -r .streamSettings.tlsSettings.alpn[0] "$1" | tr -d '\r')
    echo "$p" >> "$d/order"
    [ "$p" = "$live" ]
}
live=h3
manage_warp mode masque
[ "$(paste -sd, "$d/order")" = h2,h3 ]
[ "$(warp_detect_engine_mode)" = masque ]
[ "$(warp_masque_proto)" = h3 ]
jq -e '.routing.rules[0].outboundTag=="warp-out" and .outbounds[1].streamSettings.sockopt.dialerProxy=="warp-out"' "$CONFIG" >/dev/null
cp "$CONFIG" "$d/before"
if manage_warp mode masque h2; then exit 1; fi
cmp "$CONFIG" "$d/before"
live=h2
manage_warp heal --quiet
[ "$(warp_masque_proto)" = h2 ]
[ "$(_warp_cache_key "$(printf '%041d' 0)-_")" = "$(printf '%041d' 0)+/=" ]
_WARP_PRIV_KEY=$(openssl rand -base64 32 | tr -d '\r\n')
_WARP_PUB_KEY=$(openssl rand -base64 32 | tr -d '\r\n')
_WARP_V6=2606:4700:110::1
_warp_rewrite_config_engine wg 40000 0
[ "$(warp_detect_engine_mode)" = wg ]
manage_warp mode masque h2
[ -s "$WARP_CACHE_FILE" ]
_warp_rewrite_config_engine client 40000 0
[ "$(warp_detect_engine_mode)" = client ]
echo "MASQUE switch tests passed"
