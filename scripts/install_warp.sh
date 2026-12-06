#!/bin/bash
# ==============================================================================
# Cloudflare 官方原生 WARP 客户端安装与 SOCKS5 模式配置脚本
# 支持系统：Debian 11/12/13, Ubuntu 20.04/22.04/24.04 (需 Systemd)
# 架构：AMD64, ARM64
# 默认端口：40000 (监听 127.0.0.1)
# ==============================================================================

set -e

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [ -f "${SCRIPT_DIR}/common.sh" ]; then
    . "${SCRIPT_DIR}/common.sh"
elif [ -f "${SCRIPT_DIR}/scripts/common.sh" ]; then
    . "${SCRIPT_DIR}/scripts/common.sh"
else
    _COMMON_TMP=$(mktemp /tmp/xray-common.XXXXXX.sh)
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/scripts/common.sh" -o "$_COMMON_TMP"; then
        rm -f "$_COMMON_TMP"
        echo "❌ 下载公共函数库 scripts/common.sh 失败！"
        exit 1
    fi
    . "$_COMMON_TMP"
    rm -f "$_COMMON_TMP"
fi

require_root
detect_arch

if ! is_systemd; then
    log_err "❌ 官方 WARP 守护服务 (warp-svc) 需要 Systemd 环境！"
    log_warn "👉 容器/无 Systemd 环境请运行: bash install.sh tunnel"
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    log_err "❌ 当前脚本仅支持 Debian/Ubuntu (apt-get) 系统安装官方 cloudflare-warp 包！"
    exit 1
fi

log_ok ">>> [WARP 1/5] 安装必要基础依赖..."
install_pkg curl gnupg ca-certificates

log_ok ">>> [WARP 2/5] 添加 Cloudflare 官方软件源 GPG Key..."
setup_cloudflare_warp_repo

log_ok ">>> [WARP 3/5] 安装官方 cloudflare-warp 无 GUI 精简客户端..."
install_cloudflare_warp_headless

log_ok ">>> [WARP 4/5] 启动官方服务并配置 SOCKS5 模式 (MASQUE)..."
systemctl enable --now warp-svc

# 轮询等待 warp-svc IPC 就绪（最多 15 秒）
WARP_READY=false
for _i in $(seq 1 15); do
    if warp-cli --accept-tos status >/dev/null 2>&1; then
        WARP_READY=true
        break
    fi
    sleep 1
done
if [ "$WARP_READY" != "true" ]; then
    log_warn "⚠️ 等待 warp-svc 响应超时，将继续尝试注册与配置..."
fi

SOCKS_PORT=$(warp-cli --accept-tos settings 2>/dev/null | grep -iE 'WarpProxy on port|proxy port|local proxy port' | grep -oE '[0-9]+' | tail -n1 || true)
if [ -z "$SOCKS_PORT" ] && [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    SOCKS_PORT=$(jq -r '.outbounds[]? | select(.tag=="socks-warp") | .settings.servers[0].port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
fi
[ -z "$SOCKS_PORT" ] && SOCKS_PORT=40000

# 注册 WARP（若已注册则跳过）
warp-cli --accept-tos registration show >/dev/null 2>&1 || warp-cli --accept-tos registration new

# 优先设置 MASQUE 隧道协议，记录实际生效情况
PROTO_ACTUAL="MASQUE"
if ! warp-cli --accept-tos tunnel protocol set MASQUE 2>/dev/null; then
    PROTO_ACTUAL="WireGuard (MASQUE 不可用已回退)"
    log_warn "⚠️ 设置 MASQUE 协议失败，将使用客户端默认隧道协议。"
fi

# 设置为 SOCKS5 代理模式并保持/设置端口
warp-cli --accept-tos mode proxy
warp-cli --accept-tos proxy port "${SOCKS_PORT}"
warp-cli --accept-tos connect

# 创建开机自动连接服务
WARP_CLI=$(command -v warp-cli)
cat > /etc/systemd/system/warp-proxy-autoconnect.service << EOF
[Unit]
Description=Cloudflare WARP Proxy Auto Connect
After=network-online.target warp-svc.service
Wants=network-online.target
Requires=warp-svc.service

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'for _i in {1..15}; do ${WARP_CLI} --accept-tos status >/dev/null 2>&1 && break; sleep 1; done; exec ${WARP_CLI} --accept-tos connect'
ExecStop=${WARP_CLI} --accept-tos disconnect
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable warp-proxy-autoconnect.service
systemctl restart warp-proxy-autoconnect.service

# 安装统一管理命令 xm（含 warp 兼容软链接）
install_unified_xm_ctl "$SCRIPT_DIR"

log_ok ">>> [WARP 5/5] 验证 SOCKS5 (127.0.0.1:${SOCKS_PORT}) 连通性..."
WARP_V4_OK=false
WARP_V6_OK=false
for _try in 1 2 3; do
    sleep 2
    if [ "$WARP_V4_OK" != "true" ] && curl -fsS -x "socks5h://127.0.0.1:${SOCKS_PORT}" --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | grep -q "warp=on"; then
        WARP_V4_OK=true
    fi
    if [ "$WARP_V6_OK" != "true" ] && curl -fsS -x "socks5h://127.0.0.1:${SOCKS_PORT}" --max-time 8 "https://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | grep -q "warp=on"; then
        WARP_V6_OK=true
    fi
    if [ "$WARP_V4_OK" = "true" ] && [ "$WARP_V6_OK" = "true" ]; then
        break
    fi
done

if [ "$WARP_V6_OK" = "true" ] || [ "$WARP_V4_OK" = "true" ]; then
    echo -e "${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 Cloudflare 官方 WARP SOCKS5 部署成功！${PLAIN}"
    echo -e "监听地址 : 127.0.0.1:${SOCKS_PORT}"
    echo -e "隧道协议 : ${PROTO_ACTUAL}"
    echo -e "IPv4出口 : $([ "$WARP_V4_OK" = "true" ] && echo "${GREEN}正常 (warp=on)${PLAIN}" || echo "${YELLOW}暂未通${PLAIN}")"
    echo -e "IPv6出口 : $([ "$WARP_V6_OK" = "true" ] && echo "${GREEN}正常 (warp=on)${PLAIN}" || echo "${YELLOW}暂未通${PLAIN}")"
    echo -e "管理指令 : xm warp status | 测试指令: xm warp test (兼容 warp test)"
    echo -e "${GREEN}==================================================${PLAIN}"
else
    log_warn "⚠️ WARP 已配置并启动，当前测试暂时超时，请稍后执行 'xm warp test' 验证。"
fi
