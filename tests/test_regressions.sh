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

echo "=== [3/3] Xray Vision, reliability and menu tests ==="
if command -v jq >/dev/null 2>&1; then
    bash tests/test_vision.sh
    bash tests/test_reliability.sh
else
    echo "[SKIP] jq missing, skipping Vision and reliability tests"
fi
bash tests/test_menu.sh
echo "=== ALL REGRESSION TESTS PASSED ==="
