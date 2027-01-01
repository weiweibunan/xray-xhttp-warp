#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/xm/core.sh
source scripts/xm/vision.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
CONFIG="$tmp/config.json"
sed "s/YOUR_UUID_HERE/00000000-0000-4000-8000-000000000001/g" config/config.json.template | jq 'del(.inbounds[].streamSettings.tlsSettings.echServerKeys)' > "$tmp/base"
cp "$tmp/base" "$CONFIG"
XRAY_BIN=true
TUNNEL_CONF="$tmp/tunnel.conf"
ECH_CONF="$tmp/ech.conf"
fetch_public_ip() { echo '2001:db8::1'; }
openssl() { return 0; }
extract_sni_from_cert() { echo example.com; }
ssh_check_port_conflict() { [ "$1" = 443 ]; }
_hy2_is_local_tcp_port_bound() { [ "$1" = 8080 ]; }
_core_was_xray_running() { return 0; }
restart_xray_only() { [ "$(vision_port)" != 9444 ]; }
open_firewall_port_xm() { echo "open $*" >> "$tmp/fw"; }
close_firewall_port_xm() { echo "close $*" >> "$tmp/fw"; }

for port in 0 65536 443 8080 bad; do
    if manage_vision enable "$port" >/dev/null 2>&1; then exit 1; fi
done
cmp "$CONFIG" "$tmp/base"
manage_vision enable >/dev/null
jq -e '.inbounds[-1] | .port == 9443 and .settings.clients[0].flow == "xtls-rprx-vision"
    and .streamSettings.network == "raw" and .streamSettings.security == "tls"
    and (.streamSettings | has("xhttpSettings") | not)' "$CONFIG" >/dev/null
uri=$(manage_vision link)
[[ "$uri" == 'vless://00000000-0000-4000-8000-000000000001@[2001:db8::1]:9443?'*'type=tcp&flow=xtls-rprx-vision'*'sni=example.com#'* ]]
load_tunnel_meta() { TUNNEL_MODE=0; CF_TUNNEL_ENABLED=0; }
echo CF_ECH_ENABLED=0 > "$ECH_CONF"
collect_share_uris 1 > "$tmp/sub"
grep -Fx "$uri" "$tmp/sub" >/dev/null
# Exercise the installer merge without sourcing its installation side effects.
eval "$(awk '/^merge_preserved_xray_state\(\) \{/{p=1} p{print} p && /^}$/{exit}' scripts/common.sh)"
log_info() { :; }
log_ok() { :; }
log_warn() { echo "$*" >&2; }
REINSTALL_MODE=1
sed 's/000000000001/000000000002/g' "$tmp/base" > "$tmp/fresh"
merge_preserved_xray_state "$CONFIG" "$tmp/fresh" native 443
jq -e '.inbounds[-1] | .tag == "vision-in" and .port == 9443 and
    .settings.clients[0].id == "00000000-0000-4000-8000-000000000002"' "$tmp/fresh" >/dev/null
(
    source scripts/xm/ech.sh
    source scripts/xm/system.sh

    ech_generate_pair() { _ECH_GEN_SNI="$1"; _ECH_GEN_KEYS="secret-$1"; _ECH_GEN_CFG="public-$1+/="; }
    ech_derive_config_list() { echo "public-${1#secret-}+/="; }
    ech_extract_public_name() { echo outer.example; }
    ech_apply_inbound_keys direct on first.example >/dev/null
    first=$(manage_vision link)
    [[ "$first" == *'&ech=public-first.example%2B%2F%3D#'* && "$first" != *secret* ]]
    collect_share_uris 0 > "$tmp/with"
    grep -Fx "$first" "$tmp/with" >/dev/null
    collect_share_uris 1 > "$tmp/without"
    grep -Fx "$uri" "$tmp/without" >/dev/null
    (extract_sni_from_cert() { echo 192.0.2.1; }; [[ "$(manage_vision link)" != *'&ech='* ]])
    ech_apply_inbound_keys direct on second.example >/dev/null
    [[ "$(manage_vision link)" == *'&ech=public-second.example%2B%2F%3D#'* ]]
    jq 'del(.inbounds[-1].streamSettings.tlsSettings.echServerKeys)' "$CONFIG" > "$tmp/legacy"
    cp "$tmp/legacy" "$CONFIG"
    if _doctor_check_ech_parity >/dev/null; then exit 1; fi
    jq '(.inbounds[] | select(.tag=="xhttp-h3-in").streamSettings.tlsSettings.echServerKeys)="independent-h3"
        | .inbounds += [{tag:"hysteria2-in",streamSettings:{security:"tls",tlsSettings:{echServerKeys:"independent-hy2"}}}]' "$CONFIG" > "$tmp/split"
    cp "$tmp/split" "$CONFIG"
    _doctor_fix_ech_parity
    [ "$(ech_get_inbound_keys xhttp-h3-in)" = independent-h3 ]
    [ "$(ech_get_inbound_keys hysteria2-in)" = independent-hy2 ]
    _doctor_check_ech_parity
    [ "$(ech_get_inbound_keys vision-in)" = secret-second.example ]
    (
        _system_cert_has_dns_san() { [ "$1" = domain ]; }
        CONFIG="$tmp/ip"
        jq 'del(.inbounds[].streamSettings.tlsSettings.echServerKeys)' "$tmp/split" > "$CONFIG"
        cp "$CONFIG" "$tmp/unchanged"
        echo HY2_ECH_DISABLED=0 >> "$ECH_CONF"
        _doctor_check_ech_parity ip
        _doctor_fix_ech_parity ip
        cmp "$CONFIG" "$tmp/unchanged"
        if _doctor_check_ech_parity domain >/dev/null; then exit 1; fi
        count=0
        ech_generate_pair() { count=$((count+1)); _ECH_GEN_KEYS="fresh-$count"; }
        _doctor_fix_ech_parity domain
        _doctor_check_ech_parity domain
        [ -n "$(ech_get_inbound_keys vision-in)" ]
        [ "$(ech_get_inbound_keys vision-in)" != "$(ech_get_inbound_keys hysteria2-in)" ]
    )
    (
        ech_apply_inbound_keys() { echo "$1 $2" >> "$tmp/calls"; [ "$1" != direct ]; }
        ech_set_cdn() { echo cdn >> "$tmp/calls"; }
        for args in 'rotate all' 'all on' 'all off'; do
            read -r verb op <<< "$args"
            if manage_ech "$verb" "$op" > "$tmp/output" 2>&1; then exit 1; fi
            grep -q '直连 ECH 失败' "$tmp/output"
            grep -q 'Hy2 ECH 成功' "$tmp/output"
        done
        [ "$(grep -c ^cdn "$tmp/calls")" = 2 ]
        ech_apply_inbound_keys() { return 0; }
        manage_ech rotate all >/dev/null
        ech_set_cdn() { return 1; }
        if manage_ech all off >/dev/null 2>&1; then exit 1; fi
    )
    echo 'tls: unrecognized name' > "$tmp/log"
    _ech_check_rejection 000 "$tmp/log" 0 mock >/dev/null
    for code in 200 204 301 403 500; do
        if _ech_check_rejection "$code" "$tmp/log" 0 mock >/dev/null; then exit 1; fi
    done
    offset=$(wc -c < "$tmp/log")
    echo "i/o timeout" >> "$tmp/log"
    rc=0
    _ech_check_rejection 000 "$tmp/log" "$offset" mock >/dev/null || rc=$?
    [ "$rc" = 2 ]
    cp "$tmp/legacy" "$CONFIG"
    _doctor_fix_ech_parity
    echo "[OK] Independent ECH keys, IP certificates, batch errors and TLS rejection evidence"
    _vision_render 9446 > "$tmp/render"
    jq -e '.inbounds[-1].streamSettings.tlsSettings.echServerKeys == "secret-second.example"' "$tmp/render" >/dev/null
    cp "$tmp/base" "$tmp/reinstall"
    merge_preserved_xray_state "$tmp/legacy" "$tmp/reinstall" native 443
    jq -e '.inbounds[-1].streamSettings.tlsSettings.echServerKeys == "secret-second.example"' "$tmp/reinstall" >/dev/null
    _ech_extract_sni_safe() { echo example.com; }
    ech_build_test_client_config "$tmp/test.json" wrong 127.0.0.1 vision
    jq -e '(.outbounds|length)==3 and all(.outbounds[]; .settings.flow=="xtls-rprx-vision" and .streamSettings.network=="raw" and .settings.port==9443)
        and [.outbounds[].streamSettings.tlsSettings.echConfigList] == ["public-second.example+/=",null,"wrong"]
        and (.routing.rules|length)==3' "$tmp/test.json" >/dev/null
    (
        open_firewall_port_xm() { :; }
        close_firewall_port_xm() { :; }
        read_tty() { read -r "${!#}"; }
        ech_menu <<< $'2\n2\n0' > "$tmp/menu"
        sed -E $'s/\033\\[[0-9;]*m//g' "$tmp/menu" > "$tmp/plain"
        for label in '1.*XHTTP' '2.*Vision' '3.*Hysteria2' '4.*优选节点'; do
            [ "$(grep -c "^  $label" "$tmp/plain")" -ge 4 ]
        done
        grep -q '^  2\. TCP Vision .*独立关闭' "$tmp/plain"
        (
            ech_show_status() { :; }
            ech_is_direct_enabled() { return 0; }
            ech_is_hy2_enabled() { return 0; }
            load_ech_meta() { CF_ECH_ENABLED=1; }
            ech_apply_inbound_keys() { echo "$1 $2" >> "$tmp/actions"; }
            ech_set_cdn() { echo "cdn $1" >> "$tmp/actions"; }
            ech_test() { echo test >> "$tmp/actions"; }
            manage_ech() { echo "$*" >> "$tmp/actions"; }
            ech_menu <<< $'1\n3\n4\n5\n6\n4\n\n7\n8\n2\n0' >/dev/null
            printf '%s\n' 'direct off' 'hy2 off' 'cdn off' 'cdn set' 'vision on' test 'all off' | cmp - "$tmp/actions"
        )
        [ "$(manage_vision link)" = "$uri" ]
        [ "$(ech_get_inbound_keys xhttp-cdn-443-in)" = secret-second.example ]
        _doctor_check_ech_parity
        manage_ech direct on --sni third.example >/dev/null
        [ -z "$(ech_get_inbound_keys vision-in)" ]
        manage_ech vision on --sni separate.example >/dev/null
        [ "$(ech_get_inbound_keys vision-in)" = secret-separate.example ]
        manage_ech rotate vision --sni fourth.example >/dev/null
        [ "$(ech_get_inbound_keys xhttp-cdn-443-in)" = secret-third.example ]
        manage_ech direct off >/dev/null
        _doctor_fix_ech_parity
        _doctor_check_ech_parity
        [[ "$(manage_vision link)" == *'&ech=public-fourth.example%2B%2F%3D#'* ]]
        manage_vision enable 19445 >/dev/null
        [ "$(ech_get_inbound_keys vision-in)" = secret-fourth.example ]
        cp "$tmp/base" "$tmp/reinstall"
        merge_preserved_xray_state "$CONFIG" "$tmp/reinstall" native 443
        jq -e '.inbounds[-1].streamSettings.tlsSettings.echServerKeys == "secret-fourth.example"' "$tmp/reinstall" >/dev/null
        manage_ech vision follow >/dev/null
        [ -z "$(ech_get_inbound_keys vision-in)" ]
        manage_ech direct on --sni shared.example >/dev/null
        [ "$(ech_get_inbound_keys vision-in)" = secret-shared.example ]
        manage_vision enable 9443 >/dev/null
        echo "[OK] xm 13 Vision independent ECH, rotation, doctor, port, reinstall and follow"
    )
    ech_apply_inbound_keys direct off >/dev/null
    [ "$(manage_vision link)" = "$uri" ]
    _doctor_check_ech_parity
    echo "[OK] Vision ECH rotation, subscription, repair, reinstall and probes"
)
cp "$CONFIG" "$tmp/good"
if manage_vision enable 9444 >/dev/null 2>&1; then exit 1; fi
cmp "$CONFIG" "$tmp/good"
if XRAY_BIN=false manage_vision disable >/dev/null 2>&1; then exit 1; fi
cmp "$CONFIG" "$tmp/good"
manage_vision enable 9445 >/dev/null
[ "$(vision_port)" = 9445 ]
manage_vision disable >/dev/null
jq -es '.[0] == .[1]' "$CONFIG" "$tmp/base" >/dev/null
printf '%s\n' 'open tcp 9443' 'close tcp 9443' 'open tcp 9445' 'close tcp 9445' | cmp - "$tmp/fw"
cp config/config_tunnel.json.template "$CONFIG"
if manage_vision enable >/dev/null 2>&1; then exit 1; fi
cmp "$CONFIG" config/config_tunnel.json.template
echo "[OK] Vision lifecycle, subscription, port conflicts, rollback and tunnel isolation"
