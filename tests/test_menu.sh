#!/usr/bin/env bash
# Exercise the real menu and CLI dispatch with stub modules only, including uninstall.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ctl=scripts/xm_ctl.sh
commands=(info sub uuid start stop restart status log loglevel vision hy2 tunnel ech warp route geo bbr cert ssh test doctor update-core update-script reinstall migrate uninstall)
handlers=(show_info show_sub reset_uuid start_xray stop_xray restart_xray status_xray show_log set_loglevel manage_vision manage_hy2 manage_native_tunnel manage_ech manage_warp manage_routes manage_geo enable_bbr manage_cert manage_ssh test_config manage_doctor upgrade_core update_xm_script reinstall_keep_params export_migrate_command uninstall_xray)
# Exclude elevation, module initialization and the real dashboard probes.
{
    sed '/^_NEEDS_ROOT=1/,$d' "$ctl"
    sed -n '/^_xm_menu_rows() {/,/^if \[ "\$_CALLER_NAME" = "warp" \]; then/{ /^if \[ "\$_CALLER_NAME" = "warp" \]; then/!p; }' "$ctl"
    cat <<'MOCK'
    _XM_MOD_DIR=scripts/xm
    _xm_args_want_help() { return 1; }
    read_tty() { read -r "${!#}"; }
    load_tunnel_meta() { TUNNEL_MODE=0; CF_TUNNEL_ENABLED=1; }
    load_ech_meta() { CF_ECH_ENABLED=1; }
    is_cloudflared_running() { return 0; }
    cf_tunnel_proto_short_badge() { echo H3; }
    hy2_get_current_cc_info() { _HY2_META_PORT=18443; }
    vision_port() { echo 9443; }
    ech_is_vision_enabled() { return 0; }
    ech_is_direct_enabled() { return 0; }
    ech_is_hy2_enabled() { return 0; }
    warp_is_masque() { return 1; }
    is_using_builtin_warp_wg() { return 0; }
    geo_cron_status_str() { echo '已开启 (Systemd Timer: *-*-* 23:00:00)'; }
    xm_render_dashboard_header() { :; }
MOCK
    for fn in "${handlers[@]}"; do
        printf '%s() { echo "CALLED %s $*"; exit 0; }\n' "$fn" "$fn"
    done
    sed -n '/^if _xm_args_want_help "\$@"; then/,$p' "$ctl"
} > "$tmp/xm"
COLUMNS=80 bash "$tmp/xm" <<< 0 | sed -E $'s/\033\\[[0-9;]*m//g' > "$tmp/screen"
[ "$(grep -c ' ── ' "$tmp/screen")" -eq 7 ]
grep -q '9443/tcp' "$tmp/screen"
grep -E '13\..*Vision' "$tmp/screen" >/dev/null
grep -q '18443/udp' "$tmp/screen"
grep -q '每日 23:00' "$tmp/screen"
COLUMNS=40 bash "$tmp/xm" <<< 0 > "$tmp/narrow"
grep -q '9443/tcp' "$tmp/narrow"
grep -q '危险操作' "$tmp/narrow"
if grep -q '(update-script)' "$tmp/narrow"; then exit 1; fi
for idx in "${!commands[@]}"; do
    n=$((idx+1))
    grep -Eq "^ +$n\\..*\\(${commands[idx]}\\)" "$tmp/screen"
    cli=$(bash "$tmp/xm" "$n" arg)
    [[ "$cli" == "CALLED ${handlers[idx]} "* ]]
    [ "$cli" = "$(bash "$tmp/xm" "${commands[idx]}" arg)" ]
done
for n in 5 10 13 21 24 26; do
    menu_result=$(bash "$tmp/xm" <<< "$n" | tail -1)
    [[ "$menu_result" == "CALLED ${handlers[n-1]} "* ]]
done
if bash "$tmp/xm" d >/dev/null 2>&1; then exit 1; fi
for key in d D; do
    printf '%s\n\n0\n' "$key" | bash "$tmp/xm" > "$tmp/rejected"
    if grep -q 'CALLED' "$tmp/rejected"; then exit 1; fi
done
echo "[OK] Seven groups, 26 numeric aliases, status badges and doctor shortcut removal"
