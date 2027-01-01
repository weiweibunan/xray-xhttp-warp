#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/xm/core.sh
source scripts/xm/route.sh
source scripts/xm/system.sh
source scripts/xm/vision.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
CONFIG="$tmp/config.json"
XRAY_BIN=true
TUNNEL_CONF="$tmp/tunnel.conf"
ECH_CONF="$tmp/ech.conf"
load_tunnel_meta() { TUNNEL_MODE=0; CF_TUNNEL_ENABLED=0; }
load_ech_meta() { CF_ECH_ENABLED=0; }
_core_was_xray_running() { return 0; }
restart_xray_only() { echo restart >> "$tmp/restarts"; return 1; }
show_info() { echo unexpected > "$tmp/success"; }
log_info() { :; }
log_ok() { :; }
log_err() { echo "$*" >&2; }
log_warn() { echo "$*" >&2; }
sed 's/YOUR_UUID_HERE/00000000-0000-4000-8000-000000000001/g' config/config.json.template > "$tmp/base"
cp "$tmp/base" "$CONFIG"
if route_apply_jq '.routing.rules=[]' 2>/dev/null; then exit 1; fi
cmp "$tmp/base" "$CONFIG"
if reset_uuid 00000000-0000-4000-8000-000000000003 >/dev/null 2>&1; then exit 1; fi
[ ! -f "$tmp/success" ]
cmp "$tmp/base" "$CONFIG"
[ "$(wc -l < "$tmp/restarts")" -eq 4 ]
_core_was_xray_running() { return 1; }
route_apply_jq '.log.loglevel="warning"'
jq -e '.log.loglevel=="warning"' "$CONFIG" >/dev/null
[ "$(wc -l < "$tmp/restarts")" -eq 4 ]
# An independent writer cannot start while the first holds the lock.
_hold_lock() {
    touch "$tmp/locked"
    for ((i=0;i<150;i++)); do [ -e "$tmp/release" ] && return 0; sleep .05; done
    return 1
}
xm_config_locked _hold_lock &
pid=$!
for ((i=0;i<100;i++)); do [ ! -e "$tmp/locked" ] || break; sleep .05; done
[ -e "$tmp/locked" ]
if xm_config_locked true 2>/dev/null; then exit 1; fi
touch "$tmp/release"
wait "$pid"
xm_config_locked xm_config_locked true
echo "[OK] Config rollback, stopped service and concurrent writers"

eval "$(awk '/^parse_install_cli_args\(\) \{/{p=1} p{print} p && /^}$/{exit}' scripts/common.sh)"
eval "$(awk '/^merge_preserved_xray_state\(\) \{/{p=1} p{print} p && /^}$/{exit}' scripts/common.sh)"
unset MIGRATE_VISION_PORT SKIP_VISION
(
    eval "$(sed -n '/^resolve_vision_install_port() {/,/^}/p' scripts/install_xray.sh)"
    XRAY_CONFIG="$tmp/not-installed"
    PORT_XC=443
    SOCKS_PORT=40000
    REINSTALL_MODE=0
    check_port_conflict() { [ "$2" = "${busy:-}" ]; }
    resolve_vision_install_port
    [ "$VISION_PORT" = 9443 ]
    TMP_CFG_DIR="$tmp"
    TMP_CFG="$tmp/new.json"
    SCRIPT_DIR=scripts
    jq '(.inbounds[] | select(.streamSettings.security=="tls").streamSettings.tlsSettings.echServerKeys)="test-key"' "$tmp/base" > "$TMP_CFG"
    eval "$(sed -n '/^if .*VISION_PORT.*XRAY_CONFIG.*then$/,/^fi$/p' scripts/install_xray.sh)"
    jq -e '.inbounds[-1] | .tag=="vision-in" and .port==9443 and .streamSettings.tlsSettings.echServerKeys=="test-key"' "$TMP_CFG" >/dev/null
    busy=9443
    resolve_vision_install_port
    [ -z "$VISION_PORT" ]
    parse_install_cli_args --vision
    if resolve_vision_install_port 2>/dev/null; then exit 1; fi
    parse_install_cli_args --no-vision
    busy=""
    resolve_vision_install_port
    [ -z "$VISION_PORT" ]
    parse_install_cli_args --vision-port 19443
    resolve_vision_install_port
    [ "$VISION_PORT" = 19443 ]
    unset MIGRATE_VISION_PORT
    XRAY_CONFIG="$tmp/base"
    resolve_vision_install_port
    [ -z "$VISION_PORT" ]
    XRAY_CONFIG="$TMP_CFG"
    resolve_vision_install_port
    [ "$VISION_PORT" = 9443 ]
    CONFIG="$tmp/base"
    export_migrate_command --raw --oneline --no-warp-license > "$tmp/export-off"
    grep -q -- '--no-vision' "$tmp/export-off"
    echo "[OK] Fresh Vision defaults, ECH inheritance, conflicts, opt-out and migration"
)
_vision_render 19443 "$tmp/base" > "$CONFIG"
export_migrate_command --raw --oneline --no-warp-license > "$tmp/export"
grep -q -- '--vision --vision-port 19443' "$tmp/export"
(
    parse_install_cli_args --vision
    [ "$MIGRATE_VISION_PORT" = 9443 ]
    parse_install_cli_args --vision --vision-port 19443
    [ "$MIGRATE_VISION_PORT" = 19443 ]
    _vision_render "$MIGRATE_VISION_PORT" "$tmp/base" > "$tmp/import"
    cmp "$CONFIG" "$tmp/import"
    parse_install_cli_args --vision-ech-keys samplekey
    _vision_render 19443 "$tmp/base" > "$tmp/import"
    jq -e '.inbounds[-1].streamSettings.tlsSettings.echServerKeys=="samplekey"' "$tmp/import" >/dev/null
    parse_install_cli_args --vision-ech off
    _vision_render 19443 "$tmp/base" > "$tmp/import"
    jq -e '.inbounds[-1].streamSettings.tlsSettings.echServerKeys==null' "$tmp/import" >/dev/null
    parse_install_cli_args --vision-port=12345
    [ "$MIGRATE_VISION_PORT" = 12345 ]
)
for p in 0 bad 0001 65536; do
    if (parse_install_cli_args --vision-port "$p") 2>/dev/null; then exit 1; fi
done
REINSTALL_MODE=1
jq '(.inbounds[]|select(.tag=="xhttp-cdn-443-in").port)=19443' "$tmp/base" > "$tmp/conflict"
cp "$tmp/conflict" "$tmp/untouched"
if merge_preserved_xray_state "$CONFIG" "$tmp/conflict" native 443 2>/dev/null; then exit 1; fi
cmp "$tmp/conflict" "$tmp/untouched"
if _vision_render 19443 "$tmp/conflict" >/dev/null 2>&1; then exit 1; fi
echo "[OK] Vision export/import, invalid ports and reinstall conflicts"

# Exercise both the installer's success path and failed activation without touching a service.
(
    eval "$(awk '/^install_config_begin\(\) \{/{p=1} /^install_ctl_script\(\) \{/{exit} p{print}' scripts/common.sh)"
    XRAY_CONFIG="$CONFIG"
    is_systemd() { return 0; }
    systemctl() { echo "$*" >> "$tmp/services"; }
    cp "$CONFIG" "$tmp/pre-install"
    echo old > "$ECH_CONF"
    install_config_begin
    if xm_config_locked true 2>/dev/null; then exit 1; fi
    atomic_write_xray_config "$tmp/base" "$XRAY_CONFIG"
    echo changed > "$ECH_CONF"
    XRAY_INSTALL_ACTIVATING=1
    install_config_finish failed 2>/dev/null
    cmp "$CONFIG" "$tmp/pre-install"
    grep -qx old "$ECH_CONF"
    grep -q '^restart xray$' "$tmp/services"
    install_config_begin
    atomic_write_xray_config "$tmp/base" "$XRAY_CONFIG"
    echo committed > "$ECH_CONF"
    install_config_finish ok
    grep -qx committed "$ECH_CONF"
    if compgen -G "$ECH_CONF.previous.*" >/dev/null; then exit 1; fi
    cmp "$CONFIG" "$tmp/base"
    XRAY_CONFIG="$tmp/fresh.json"; ECH_CONF="$tmp/fresh.conf"
    install_config_begin
    atomic_write_xray_config "$tmp/base" "$XRAY_CONFIG"
    echo new > "$ECH_CONF"
    install_config_finish failed
    [ ! -e "$XRAY_CONFIG" ] && [ ! -e "$ECH_CONF" ] || exit 1
    xm_config_locked true
)
echo "[OK] Installer lock and failed activation recovery"

target="$tmp/lib"
cli="$tmp/xm"
mkdir -p "$target" "$tmp/release-files/scripts/xm"
cp scripts/xm/*.sh "$tmp/release-files/scripts/xm/"
cp scripts/{common,install_cert,xm_ctl}.sh "$tmp/release-files/scripts/"
sed 's/ ssh vision)/ ssh)/' scripts/xm_ctl.sh > "$cli"
cp "$cli" "$tmp/original"
cp scripts/xm/*.sh scripts/{common,install_cert}.sh "$target/"
rm "$target/vision.sh"
XM_LIB_DIR="$target" REPO_URL=file:///missing bash scripts/xm_ctl.sh --help > "$tmp/offline"
grep -q update-script "$tmp/offline"
echo '# old' >> "$target/core.sh"
cp "$target/core.sh" "$tmp/oldcore"
# Stage a broken target, then simulate an entry point replacement failure.
mv() {
    if [ "${!#}" = "$cli" ]; then return 1; fi
    command mv "$@"
}
command mv "$tmp/release-files/scripts/xm/vision.sh" "$tmp/hidden"
if _xm_publish_release "$tmp/release-files" "$target" "$cli" 2>/dev/null; then exit 1; fi
cmp "$tmp/oldcore" "$target/core.sh"
command mv "$tmp/hidden" "$tmp/release-files/scripts/xm/vision.sh"
if _xm_publish_release "$tmp/release-files" "$target" "$cli" 2>/dev/null; then exit 1; fi
unset -f mv
cmp "$tmp/original" "$cli"
cmp "$tmp/oldcore" "$target/core.sh"
[ ! -f "$target/vision.sh" ]
_xm_publish_release "$tmp/release-files" "$target" "$cli"
cmp scripts/xm/vision.sh "$target/vision.sh"
cmp scripts/xm_ctl.sh "$cli"
[ ! -e "$target/.previous" ]
if compgen -G "$target/.update.*" >/dev/null; then exit 1; fi
[[ "$(update_xm_script 0 --help)" == "用法: xm update-script" ]]
echo "[OK] Failed updates recover automatically, successful updates retain no backups"

# Stub the removal boundary before testing options. No service or package is touched.
uninstall_body=$(declare -f _xm_uninstall_components)
[[ "$uninstall_body" == *'_core_is_only_warp_mode'* ]]
[[ "$uninstall_body" != *'/root/.acme.sh'* && "$uninstall_body" != *'autoremove'* ]]
_xm_uninstall_components() { printf '%s' "$*"; }
read_tty() { confirm=y; }
[ "$(uninstall_xray)" = "0 0 0" ]
[ "$(uninstall_xray --yes)" = "1 0 0" ]
[ "$(uninstall_xray --yes --keep-warp)" = "1 0 1" ]
[ "$(uninstall_xray --keep-warp --purge-cert)" = "0 1 1" ]
echo "[OK] Uninstall removes WARP by default and respects --keep-warp"
