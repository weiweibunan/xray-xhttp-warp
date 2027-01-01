#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== [1/3] bash -n syntax check (all .sh files) ==="
mapfile -t SH_FILES < <(find . -name '*.sh' -not -path './.git/*' | sort)
if [ "${#SH_FILES[@]}" -eq 0 ]; then
    echo "FAIL: no .sh files found" >&2
    exit 1
fi
for f in "${SH_FILES[@]}"; do
    bash -n "$f"
done
echo "[OK] bash -n passed (${#SH_FILES[@]} files)"

echo "=== [2/3] Regression tests: check_port_conflict() ==="
MOCK_BIN="$(mktemp -d)"
trap 'rm -rf "$MOCK_BIN"' EXIT

cat > "$MOCK_BIN/ss" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == -u* ]]; then
    [[ "$1" == *l* || "$1" == *a* ]] || exit 0
    echo 'UNCONN 0 0 0.0.0.0:443 0.0.0.0:* users:(("other",pid=123,fd=5))'
    echo 'UNCONN 0 0 [::]:8443 [::]:* users:(("xray",pid=456,fd=5))'
    exit 0
fi
cat <<'OUT'
State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
LISTEN 0      4096   127.0.0.1:8080     0.0.0.0:*         users:(("xray",pid=1234,fd=7))
LISTEN 0      4096   0.0.0.0:9090       0.0.0.0:*         users:(("nginx",pid=5678,fd=6))
LISTEN 0      4096   [::]:443           [::]:*            users:(("xray",pid=1234,fd=8))
LISTEN 0      4096   [::]:8443          [::]:*            users:(("caddy",pid=9012,fd=5))
OUT
EOF
chmod +x "$MOCK_BIN/ss"

# Extract check_port_conflict() directly from scripts/common.sh without executing side effects
FUNC_DEF="$(awk '/^check_port_conflict\(\) \{/{flag=1} flag{print} flag && /^\}$/{exit}' scripts/common.sh)"
if [ -z "$FUNC_DEF" ]; then
    echo "FAIL: check_port_conflict() not found in scripts/common.sh" >&2
    exit 1
fi

eval "$FUNC_DEF"

run_case() {
    local label="$1" expected_rc="$2" proto="$3" port="$4"
    local out="" rc=0
    out="$(PATH="$MOCK_BIN:$PATH" check_port_conflict "$proto" "$port")" || rc=$?
    if [ "$rc" -ne "$expected_rc" ]; then
        echo "FAIL [$label]: expected rc=$expected_rc, got rc=$rc (out='$out')" >&2
        exit 1
    fi
    echo "[OK] $label (rc=$rc)"
}

# Regression for e012b5d: xray-owned xhttp-tunnel-in on 127.0.0.1:8080 must NOT conflict
run_case "xray-owned 127.0.0.1:8080 not a conflict" 1 tcp 8080
run_case "UDP listener on 443 conflicts" 0 udp 443
run_case "xray UDP listener is ignored" 1 udp 8443
# Real foreign conflict: nginx on 0.0.0.0:9090 MUST conflict
run_case "nginx-owned 0.0.0.0:9090 IS a conflict" 0 tcp 9090
# Unoccupied port MUST NOT conflict
run_case "unused tcp 18080 not a conflict" 1 tcp 18080
# IPv6 bracketed xray vs foreign process
run_case "xray-owned [::]:443 not a conflict" 1 tcp 443
run_case "caddy-owned [::]:8443 IS a conflict" 0 tcp 8443

echo "=== [3/3] Regression tests: singbox ShadowTLS v3 + SS-2022 ==="
if ! command -v jq >/dev/null 2>&1; then
    echo "[SKIP] jq not installed"
else
    SB_TMP="$(mktemp -d)"
    trap 'rm -rf "$MOCK_BIN" "$SB_TMP"' EXIT
    sed '$d' singbox/install.sh > "$SB_TMP/inst_lib.sh"
    (
        export SB_BIN="true" SB_DIR="$SB_TMP/sb" SB_CONFIG="$SB_TMP/sb/config.json" SB_META="$SB_TMP/sb/meta.env"
        mkdir -p "$SB_DIR"
        # shellcheck source=/dev/null
        source "$SB_TMP/inst_lib.sh"
        SB_PORT_SS="29443"
        SS_METHOD="2022-blake3-aes-128-gcm"
        SS_PASS="AAAAAAAAAAAAAAAAAAAAAA=="
        STLS_PASS="BBBBBBBBBBBBBBBBBBBBBB"
        STLS_SNI="gateway.icloud.com"
        WG_PRIV=""; WG_PUB=""; WG_V4=""; WG_V6=""; WG_EP_HOST=""; WG_EP_PORT="2408"; WG_RES_JSON="null"

        WARP_MODE="socks"; WARP_SOCKS_PORT="40000"
        SB_RULE_SETS_JSON='[{"tag":"geosite-openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-openai.srs","update_interval":"1d"},{"tag":"geosite-google-deepmind","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-google-deepmind.srs","update_interval":"1d"}]'
        SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"},{"rule_set":["geosite-openai","geosite-google-deepmind"],"action":"resolve","strategy":"prefer_ipv6"},{"rule_set":["geosite-openai","geosite-google-deepmind"],"action":"route","outbound":"warp-out"}]'
        generate_config >/dev/null
        jq -e '
            (has("endpoints") | not)
            and ([.inbounds[].tag] == ["shadowtls-in","ss2022-in"])
            and (.inbounds[0].type == "shadowtls")
            and (.inbounds[0].listen == "::")
            and (.inbounds[0].listen_port == 29443)
            and (.inbounds[0].version == 3)
            and (.inbounds[0].strict_mode == true)
            and (.inbounds[0].detour == "ss2022-in")
            and (.inbounds[0].users[0].password == "BBBBBBBBBBBBBBBBBBBBBB")
            and (.inbounds[0].handshake.server == "gateway.icloud.com")
            and (.inbounds[0].handshake.server_port == 443)
            and (.inbounds[1].type == "shadowsocks")
            and (.inbounds[1].listen == "127.0.0.1")
            and (.inbounds[1] | has("listen_port") | not)
            and (.inbounds[1].network == "tcp")
            and ([.outbounds[].tag] == ["direct","warp-out"])
            and (.http_clients[0].tag == "default-http")
            and (.route.default_http_client == "default-http")
            and (.experimental.cache_file.enabled == true)
        ' "$SB_CONFIG" >/dev/null
        echo "[OK] singbox generate_config ShadowTLS v3 + socks+rule_set"

        WARP_MODE="off"
        SB_RULE_SETS_JSON='[]'
        SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"}]'
        generate_config >/dev/null
        jq -e '(has("endpoints") | not) and (has("http_clients") | not) and (has("experimental") | not) and ([.outbounds[].tag] == ["direct"])' "$SB_CONFIG" >/dev/null
        echo "[OK] singbox generate_config off"

        WARP_MODE="wg"
        WG_PRIV="0000000000000000000000000000000000000000000="
        WG_PUB="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
        WG_V4="172.16.0.2"; WG_V6="fd01::2"; WG_EP_HOST="162.159.192.1"; WG_EP_PORT=2408; WG_RES_JSON="null"
        generate_config >/dev/null
        jq -e '([.endpoints[].tag] == ["warp-out"]) and ([.outbounds[].tag] == ["direct"])' "$SB_CONFIG" >/dev/null
        echo "[OK] singbox generate_config wg"

        # Test sb_ctl.sh links, sing-box client JSON, and Mihomo YAML
        cat > "$SB_META" << 'EOF'
SB_VERSION=1.15.0-beta.1
SB_PUBLIC_IP=203.0.113.10
SB_WARP_MODE=socks
SB_WARP_SOCKS_PORT=40000
SB_ROUTE_SOURCE='default'
SB_PORT_SS=29443
SB_SS_METHOD=2022-blake3-aes-128-gcm
SB_SS_PASS=AAAAAAAAAAAAAAAAAAAAAA==
SB_STLS_PASS=BBBBBBBBBBBBBBBBBBBBBB
SB_STLS_SNI=gateway.icloud.com
EOF
        link_out=$(bash singbox/sb_ctl.sh links)
        [[ "$link_out" == *"?plugin=shadow-tls%3Bhost%3Dgateway.icloud.com%3Bpassword%3DBBBBBBBBBBBBBBBBBBBBBB%3Bversion%3D3#SB-STLS3-SS2022-29443" ]]
        echo "[OK] sb_ctl links SIP002 shadow-tls v3"

        bash singbox/sb_ctl.sh client | jq -e '
            (.outbounds[0].type == "shadowsocks")
            and (.outbounds[0].detour == "shadowtls-out")
            and (.outbounds[0].udp_over_tcp == true)
            and (.outbounds[1].type == "shadowtls")
            and (.outbounds[1].version == 3)
            and (.outbounds[1].password == "BBBBBBBBBBBBBBBBBBBBBB")
            and (.outbounds[1].tls.server_name == "gateway.icloud.com")
            and (.outbounds[1].tls.utls.enabled == true)
        ' >/dev/null
        echo "[OK] sb_ctl client sing-box JSON"

        mihomo_out=$(bash singbox/sb_ctl.sh client mihomo)
        grep -q 'plugin: shadow-tls' <<< "$mihomo_out"
        grep -q 'host: "gateway.icloud.com"' <<< "$mihomo_out"
        grep -q 'version: 3' <<< "$mihomo_out"
        echo "[OK] sb_ctl client mihomo YAML"

        # Legacy bare SS-2022 meta.env must refuse and prompt upgrade
        grep -v '^SB_STLS_' "$SB_META" > "${SB_META}.old"
        mv -f "${SB_META}.old" "$SB_META"
        if bash singbox/sb_ctl.sh links >/dev/null 2>&1; then
            echo "[FAIL] legacy meta.env without ShadowTLS should fail" >&2
            exit 1
        fi
        echo "[OK] sb_ctl rejects legacy bare SS-2022 meta.env"
    )
fi

if command -v jq >/dev/null; then
    bash tests/test_vision.sh
    bash tests/test_reliability.sh
fi

bash tests/test_menu.sh
echo "=== ALL REGRESSION TESTS PASSED ==="
