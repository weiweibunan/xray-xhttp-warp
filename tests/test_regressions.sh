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
# Real foreign conflict: nginx on 0.0.0.0:9090 MUST conflict
run_case "nginx-owned 0.0.0.0:9090 IS a conflict" 0 tcp 9090
# Unoccupied port MUST NOT conflict
run_case "unused tcp 18080 not a conflict" 1 tcp 18080
# IPv6 bracketed xray vs foreign process
run_case "xray-owned [::]:443 not a conflict" 1 tcp 443
run_case "caddy-owned [::]:8443 IS a conflict" 0 tcp 8443

echo "=== [3/3] Regression tests: singbox/install.sh generate_config() ==="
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
        WG_PRIV=""; WG_PUB=""; WG_V4=""; WG_V6=""; WG_EP_HOST=""; WG_EP_PORT="2408"; WG_RES_JSON="null"

        WARP_MODE="socks"; WARP_SOCKS_PORT="40000"
        SB_RULE_SETS_JSON='[{"tag":"geosite-openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-openai.srs","update_interval":"1d"},{"tag":"geosite-google-deepmind","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-google-deepmind.srs","update_interval":"1d"}]'
        SB_ROUTE_RULES_JSON='[{"action":"sniff"},{"ip_is_private":true,"action":"reject"},{"rule_set":["geosite-openai","geosite-google-deepmind"],"action":"resolve","strategy":"prefer_ipv6"},{"rule_set":["geosite-openai","geosite-google-deepmind"],"action":"route","outbound":"warp-out"}]'
        generate_config >/dev/null
        jq -e '(has("endpoints") | not) and ([.inbounds[].tag] == ["ss2022-in"]) and ([.outbounds[].tag] == ["direct","warp-out"]) and (.http_clients[0].tag == "default-http") and (.route.default_http_client == "default-http") and (.experimental.cache_file.enabled == true)' "$SB_CONFIG" >/dev/null
        echo "[OK] singbox generate_config socks+rule_set"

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
    )
fi

echo "=== ALL REGRESSION TESTS PASSED ==="
