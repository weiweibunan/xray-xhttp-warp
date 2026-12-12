#!/bin/bash
# ==============================================================================
# Xray VLESS-XHTTP (H3/TCP/CDN) + IPv6 S5 路由分流安装脚本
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
[ "$#" -gt 0 ] && parse_install_cli_args "$@"
detect_arch

if ! is_systemd; then
    log_err "❌ 原生双节点模式需要 Systemd 环境；容器/无 Systemd 请使用: bash install.sh tunnel"
    exit 1
fi

resolve_or_issue_xray_cert "$SCRIPT_DIR"
CERT="$CERT_PATH"
KEY="$KEY_PATH"
log_ok ">>> [XRAY 1/5] 安装必要系统依赖与默认网络调优..."
install_pkg curl unzip openssl jq ca-certificates
ensure_net_tools
ensure_bbr_and_net_tuning

SOCKS_PORT=""
if [ -n "${MIGRATE_WARP_PORT:-}" ]; then
    SOCKS_PORT="$MIGRATE_WARP_PORT"
elif command -v warp-cli >/dev/null 2>&1; then
    SOCKS_PORT=$(warp-cli --accept-tos settings 2>/dev/null | grep -iE 'WarpProxy on port|proxy port|local proxy port' | grep -oE '[0-9]+' | tail -n1 || true)
fi
if [ -z "$SOCKS_PORT" ] && [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    SOCKS_PORT=$(jq -r '.outbounds[]? | select(.tag=="socks-warp") | .settings.servers[0].port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
fi
[ -z "$SOCKS_PORT" ] && SOCKS_PORT=40000
if ! command -v warp-cli >/dev/null 2>&1 || ! systemctl is-active --quiet warp-svc 2>/dev/null; then
    log_warn "⚠️ 未检测到运行中的 WARP SOCKS5 服务 (127.0.0.1:${SOCKS_PORT})，OpenAI/Gemini 分流需先运行 install.sh warp 安装并启动 WARP。"
fi
PORT_H3=""
PORT_XC=""
SAVED_PATH_H3=""
SAVED_PATH_XC=""
SAVED_PATH_XT=""
SAVED_ECH_H3=""
SAVED_ECH_XC=""
HAS_SAVED_XT="0"
if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    PORT_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    PORT_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_PATH_XT=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-tunnel-in") | .streamSettings.xhttpSettings.path // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_ECH_H3=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-h3-in") | .streamSettings.tlsSettings.echServerKeys // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    SAVED_ECH_XC=$(jq -r '(.inbounds // [])[] | select(.tag=="xhttp-cdn-443-in") | .streamSettings.tlsSettings.echServerKeys // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    [ -n "$SAVED_PATH_XT" ] && HAS_SAVED_XT="1"
fi
[ -z "$PORT_H3" ] && PORT_H3=8443
[ -z "$PORT_XC" ] && PORT_XC=443
[ -n "${MIGRATE_PORT_H3:-}" ] && PORT_H3="$MIGRATE_PORT_H3"
[ -n "${MIGRATE_PORT_XC:-}" ] && PORT_XC="$MIGRATE_PORT_XC"

resolve_free_port tcp "$PORT_XC" "TCP" "如 2053/2083/2096" || exit 1
PORT_XC="$RESOLVED_PORT"
resolve_free_port udp "$PORT_H3" "H3/UDP" "如 2087/8444" || exit 1
PORT_H3="$RESOLVED_PORT"

HY2_PORT=""
if [ "${MIGRATE_HY2_ENABLE:-0}" = "1" ]; then
    if [ -n "${MIGRATE_HY2_PORT:-}" ]; then
        HY2_PORT="$MIGRATE_HY2_PORT"
    elif [ "$PORT_H3" = "18443" ]; then
        HY2_PORT=28443
    else
        HY2_PORT=18443
    fi
    if [ "$HY2_PORT" = "$PORT_H3" ]; then
        log_err "❌ Hysteria2 UDP 端口 (${HY2_PORT}) 不能与 XHTTP-H3 UDP 端口 (${PORT_H3}) 相同！"
        exit 1
    fi
    resolve_free_port udp "$HY2_PORT" "Hysteria2 UDP" "如 18443/28443" || exit 1
    HY2_PORT="$RESOLVED_PORT"
    if [ "$HY2_PORT" = "$PORT_H3" ]; then
        log_err "❌ Hysteria2 UDP 端口 (${HY2_PORT}) 不能与 XHTTP-H3 UDP 端口 (${PORT_H3}) 相同！"
        exit 1
    fi
fi

if ! openssl x509 -in "$CERT" -noout >/dev/null 2>&1; then
    log_err "❌ 证书文件格式无效: $CERT"
    exit 1
fi

# 可选：标准原生 VPS 同时启用 Cloudflare Tunnel 隧道入栈节点
OPT_CF_TUNNEL=false
PREV_CF_ENABLED=""
[ -f "$TUNNEL_CONF" ] && PREV_CF_ENABLED=$(grep -E '^CF_TUNNEL_ENABLED=' "$TUNNEL_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \r" || true)

if [ "${REINSTALL_MODE:-0}" = "1" ]; then
    if [ "$PREV_CF_ENABLED" = "1" ] || [ "$HAS_SAVED_XT" = "1" ]; then
        if load_saved_tunnel_params 8080; then
            OPT_CF_TUNNEL=true
            log_ok "✅ [一键重装] 自动保留附加 Cloudflare Tunnel (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
        else
            OPT_CF_TUNNEL=false
            log_warn "⚠️ [一键重装] 检测到附加隧道标记但缺少有效已保存 Token/域名，已自动跳过附加隧道恢复（重装后可执行 'xm 8' 重新配置）。"
        fi
    fi
elif [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    if [ -n "${MIGRATE_CF_TOKEN:-}" ] && [ -n "${MIGRATE_CF_DOMAIN:-}" ]; then
        OPT_CF_TUNNEL=true
        CF_TOKEN="$MIGRATE_CF_TOKEN"
        CF_DOMAIN="$MIGRATE_CF_DOMAIN"
        LOCAL_PORT="${MIGRATE_CF_PORT:-8080}"
        CF_PROTO_CHOICE="${MIGRATE_CF_PROTO:-auto_bench}"
        CF_IP_VERSION="${OPT_CF_IP_VERSION:-${MIGRATE_CF_IP_VERSION:-auto}}"
        CF_CDN_ENDPOINTS="${OPT_CF_CDN:-${MIGRATE_CF_CDN:-}}"
        CF_METRICS_PORT="${CF_METRICS_PORT:-43121}"
        log_ok "✅ [参数迁移] 自动启用附加 Cloudflare Tunnel (${CF_DOMAIN} -> 127.0.0.1:${LOCAL_PORT})"
    else
        OPT_CF_TUNNEL=false
    fi
else
    echo -e "\n${BLUE}--------------------------------------------------${PLAIN}"
    if [ "$PREV_CF_ENABLED" = "1" ]; then
        read_tty -r -p "检测到此前已额外开启 Cloudflare Tunnel 隧道节点，是否继续保留/更新？[Y/n]: " cf_choice || cf_choice="y"
        [[ "$cf_choice" != "n" && "$cf_choice" != "N" ]] && OPT_CF_TUNNEL=true
    else
        read_tty -r -p "是否在原有节点(CDN优选/TCP/H3)基础上，额外新增 Cloudflare Tunnel 隧道节点？(可选) [y/N]: " cf_choice || cf_choice="n"
        [[ "$cf_choice" == "y" || "$cf_choice" == "Y" ]] && OPT_CF_TUNNEL=true
    fi
    if [ "$OPT_CF_TUNNEL" = "true" ]; then
        prompt_tunnel_params 8080
    fi
fi

if [ "$OPT_CF_TUNNEL" = "true" ]; then
    [ -n "${OPT_CF_IP_VERSION:-}" ] && CF_IP_VERSION="$OPT_CF_IP_VERSION"
    [ -n "${OPT_CF_CDN+set}" ] && CF_CDN_ENDPOINTS="$OPT_CF_CDN"
    while true; do
        if [[ ! "$LOCAL_PORT" =~ ^[0-9]+$ ]] || [ "$LOCAL_PORT" -lt 1 ] || [ "$LOCAL_PORT" -gt 65535 ]; then
            log_warn "⚠️ 隧道本地端口无效 (${LOCAL_PORT})，必须是 1-65535 之间的数字！"
        elif [ "$LOCAL_PORT" = "$PORT_XC" ] || [ "$LOCAL_PORT" = "$PORT_H3" ] || [ "$LOCAL_PORT" = "${HY2_PORT:-}" ] || [ "$LOCAL_PORT" = "$SOCKS_PORT" ] || is_xray_config_port_used_common "$LOCAL_PORT" "$XRAY_CONFIG" || check_port_conflict tcp "$LOCAL_PORT" >/dev/null; then
            log_warn "⚠️ 隧道本地端口 ${LOCAL_PORT} 与其他入站/代理端口冲突或已被占用！"
        else
            break
        fi
        if [ "${REINSTALL_MODE:-0}" = "1" ] || { [ ! -t 0 ] && ! ( : </dev/tty ) 2>/dev/null; }; then
            if _AUTO_CF_PORT=$(pick_free_loopback_tcp_port_common 18080 "$PORT_XC $PORT_H3 ${HY2_PORT:-} $SOCKS_PORT"); then
                log_warn "⚠️ 已自动切换空闲本地隧道端口: ${_AUTO_CF_PORT}（请同步检查 Zero Trust Public Hostname 端口指向）"
                LOCAL_PORT="$_AUTO_CF_PORT"
                break
            fi
            log_err "❌ 隧道本地监听端口 (${LOCAL_PORT}) 冲突且无法自动分配空闲端口！"
            exit 1
        fi
        if ! read_tty -r -p "请输入空闲本地监听端口 [如 8080/18080]: " LOCAL_PORT; then
            log_err "❌ 隧道本地监听端口 (${LOCAL_PORT}) 冲突且当前无法交互输入，请改用其他 --cf-port！"
            exit 1
        fi
        LOCAL_PORT=$(printf '%s' "$LOCAL_PORT" | tr -d ' \t\r\n')
    done
    log_info ">>> 下载并校验安装 Cloudflare 官方 cloudflared 客户端..."
    install_cloudflared
fi

resolve_install_uuid "$XRAY_CONFIG"
UUID="$RESOLVED_UUID"

log_ok ">>> [XRAY 2/5] 下载并校验官方最新 Xray 内核..."
install_xray_core

log_ok ">>> [XRAY 3/5] 下载并校验 geosite.dat 与 geoip.dat 规则库..."
ensure_dat

[ -z "$UUID" ] && UUID=$(generate_uuid)

if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    PATH_H3="${MIGRATE_PATH_H3:-/${UUID}-xu}"
    PATH_XC="${MIGRATE_PATH_XC:-/${UUID}-xc}"
    PATH_XT="${MIGRATE_PATH_XT:-/${UUID}-xt}"
else
    PATH_H3="${SAVED_PATH_H3:-/${UUID}-xu}"
    PATH_XC="${SAVED_PATH_XC:-/${UUID}-xc}"
    PATH_XT="${SAVED_PATH_XT:-/${UUID}-xt}"
fi

ECH_H3_JSON=""
ECH_XC_JSON=""
if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    if [ "${MIGRATE_ECH_DIRECT:-}" != "off" ]; then
        if [ -n "${MIGRATE_ECH_KEYS:-}" ]; then
            if ! validate_ech_server_keys "$MIGRATE_ECH_KEYS"; then
                log_err "❌ 传入的 --ech-keys 校验失败（非有效的 Xray ECH 密钥对）！"
                exit 1
            fi
            ECH_KEYS_H3="$MIGRATE_ECH_KEYS"
            ECH_KEYS_XC="$MIGRATE_ECH_KEYS"
        else
            GEN_ECH_KEYS=$(generate_ech_server_keys || true)
            ECH_KEYS_H3="$GEN_ECH_KEYS"
            ECH_KEYS_XC="$GEN_ECH_KEYS"
        fi
        [ -n "$ECH_KEYS_H3" ] && ECH_H3_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_H3}\""
        [ -n "$ECH_KEYS_XC" ] && ECH_XC_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_XC}\""
    fi
elif ! is_ech_explicitly_disabled direct; then
    ECH_KEYS_H3="${SAVED_ECH_H3:-}"
    ECH_KEYS_XC="${SAVED_ECH_XC:-}"
    if [ -z "$ECH_KEYS_H3" ] && [ -z "$ECH_KEYS_XC" ]; then
        GEN_ECH_KEYS=$(generate_ech_server_keys || true)
        ECH_KEYS_H3="$GEN_ECH_KEYS"
        ECH_KEYS_XC="$GEN_ECH_KEYS"
    else
        ECH_KEYS_H3="${ECH_KEYS_H3:-$ECH_KEYS_XC}"
        ECH_KEYS_XC="${ECH_KEYS_XC:-$ECH_KEYS_H3}"
    fi
    [ -n "$ECH_KEYS_H3" ] && ECH_H3_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_H3}\""
    [ -n "$ECH_KEYS_XC" ] && ECH_XC_JSON=",
          \"echServerKeys\": \"${ECH_KEYS_XC}\""
fi

TUNNEL_INBOUND_JSON=""
if [ "$OPT_CF_TUNNEL" = "true" ]; then
    TUNNEL_INBOUND_JSON=",{
      \"tag\": \"xhttp-tunnel-in\",
      \"listen\": \"127.0.0.1\",
      \"port\": ${LOCAL_PORT},
      \"protocol\": \"vless\",
      \"settings\": {
        \"clients\": [
          {
            \"id\": \"${UUID}\",
            \"flow\": \"\"
          }
        ],
        \"decryption\": \"none\"
      },
      \"streamSettings\": {
        \"network\": \"xhttp\",
        \"security\": \"none\",
        \"sockopt\": {
          \"trustedXForwardedFor\": [
            \"CF-Connecting-IP\"
          ]
        },
        \"xhttpSettings\": {
          \"mode\": \"auto\",
          \"path\": \"${PATH_XT}\"
        }
      },
      \"sniffing\": {
        \"enabled\": true,
        \"destOverride\": [\"http\", \"tls\", \"quic\"],
        \"metadataOnly\": false
      }
    }"
fi

log_ok ">>> [XRAY 4/5] 生成并校验 /etc/xray/config.json 配置文件..."
TMP_CFG_DIR=$(mktemp -d)
TMP_CFG="${TMP_CFG_DIR}/config.json"
trap 'rm -rf "${TMP_CFG_DIR:-}"; cleanup_cf_bench_handoff_probe 2>/dev/null || true' EXIT

DNS_SERVERS_JSON=$(build_xray_dns_servers_json)
LISTEN_ADDR=$(get_xray_listen_addr)
XRAY_LOGLEVEL="${MIGRATE_LOGLEVEL:-error}"
case "$XRAY_LOGLEVEL" in error|warning|info|debug|none) ;; *) XRAY_LOGLEVEL="error" ;; esac
if [ "$XRAY_LOGLEVEL" = "error" ] || [ "$XRAY_LOGLEVEL" = "none" ]; then
    XRAY_LOG_JSON="\"access\": \"none\",
    \"loglevel\": \"${XRAY_LOGLEVEL}\""
else
    XRAY_LOG_JSON="\"loglevel\": \"${XRAY_LOGLEVEL}\""
fi

cat > "$TMP_CFG" << JSON
{
  "log": {
    ${XRAY_LOG_JSON}
  },
  "dns": {
    "servers": [
      ${DNS_SERVERS_JSON}
    ],
    "queryStrategy": "UseIP"
  },
  "inbounds": [
    {
      "tag": "xhttp-h3-in",
      "listen": "${LISTEN_ADDR}",
      "port": ${PORT_H3},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "xhttpSettings": {
          "mode": "auto",
          "path": "${PATH_H3}"
        },
        "tlsSettings": {
          "alpn": [
            "h3"
          ],
          "certificates": [
            {
              "certificateFile": "${CERT}",
              "keyFile": "${KEY}"
            }
          ]${ECH_H3_JSON}
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "metadataOnly": false
      }
    },
    {
      "tag": "xhttp-cdn-443-in",
      "listen": "${LISTEN_ADDR}",
      "port": ${PORT_XC},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "sockopt": {
          "trustedXForwardedFor": [
            "CF-Connecting-IP"
          ]
        },
        "xhttpSettings": {
          "mode": "auto",
          "path": "${PATH_XC}"
        },
        "tlsSettings": {
          "alpn": [
            "h2",
            "http/1.1"
          ],
          "certificates": [
            {
              "certificateFile": "${CERT}",
              "keyFile": "${KEY}"
            }
          ]${ECH_XC_JSON}
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "metadataOnly": false
      }
    }${TUNNEL_INBOUND_JSON}
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "warp-ipv6-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "ForceIPv6",
          "dialerProxy": "socks-warp"
        }
      }
    },
    {
      "tag": "warp-v6v4-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "ForceIPv6v4",
          "dialerProxy": "socks-warp"
        }
      }
    },
    {
      "tag": "warp-ipv4-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "ForceIPv4",
          "dialerProxy": "socks-warp"
        }
      }
    },
    {
      "tag": "socks-warp",
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": ${SOCKS_PORT}
          }
        ]
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "outboundTag": "block",
        "ip": [
          "geoip:private"
        ]
      },
      {
        "type": "field",
        "outboundTag": "warp-ipv6-out",
        "domain": [
          "geosite:openai",
          "geosite:google-deepmind"
        ]
      },
      {
        "type": "field",
        "outboundTag": "direct",
        "network": "tcp,udp"
      }
    ]
  }
}
JSON

if [ "${MIGRATE_HY2_ENABLE:-0}" = "1" ]; then
    HY2_AUTH="${MIGRATE_HY2_AUTH:-}"
    [ -z "$HY2_AUTH" ] && HY2_AUTH=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 22)
    HY2_OBFS=""
    if [ "${MIGRATE_HY2_NO_OBFS:-0}" != "1" ] && [ -n "${MIGRATE_HY2_OBFS:-}" ]; then
        HY2_OBFS="$MIGRATE_HY2_OBFS"
    fi
    HY2_ECH_KEYS=""
    if [ "${MIGRATE_HY2_ECH:-}" != "off" ]; then
        if [ -n "${MIGRATE_HY2_ECH_KEYS:-}" ]; then
            if ! validate_ech_server_keys "$MIGRATE_HY2_ECH_KEYS"; then
                log_err "❌ 传入的 --hy2-ech-keys 校验失败（非有效的 Xray ECH 密钥对）！"
                exit 1
            fi
            HY2_ECH_KEYS="$MIGRATE_HY2_ECH_KEYS"
        else
            HY2_ECH_KEYS=$(generate_ech_server_keys || true)
        fi
    fi
    HY2_BBR_PROF="${MIGRATE_HY2_BBR_PROFILE:-standard}"
    case "$HY2_BBR_PROF" in
        standard|conservative|aggressive) ;;
        *) HY2_BBR_PROF="standard" ;;
    esac
    HY2_FM_JSON=$(jq -cn --arg prof "$HY2_BBR_PROF" '{quicParams:{congestion:"bbr",bbrProfile:$prof}}')
    HY2_CC_DESC="BBR(${HY2_BBR_PROF})"
    if [ -n "$HY2_OBFS" ]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" --arg pw "$HY2_OBFS" '$fm + {udp:[{type:"salamander",settings:{password:$pw}}]}')
    fi
    if [ "${MIGRATE_HY2_CC:-}" = "reno" ]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" '$fm + {quicParams:{congestion:"reno"}}')
        HY2_CC_DESC="Reno拥塞控制"
    elif [[ "${MIGRATE_HY2_BRUTAL:-}" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
        HY2_FM_JSON=$(jq -cn --argjson fm "$HY2_FM_JSON" --arg up "${BASH_REMATCH[1]} mbps" --arg down "${BASH_REMATCH[2]} mbps" '$fm + {quicParams:{congestion:"brutal",brutalUp:$up,brutalDown:$down}}')
        HY2_CC_DESC="Brutal(${MIGRATE_HY2_BRUTAL}Mbps)"
    fi
    jq \
        --arg listen_addr "$LISTEN_ADDR" \
        --argjson port "$HY2_PORT" \
        --arg auth "$HY2_AUTH" \
        --arg cert "$CERT" \
        --arg key "$KEY" \
        --arg ech_keys "$HY2_ECH_KEYS" \
        --argjson fm "$HY2_FM_JSON" '
        .inbounds = ((.inbounds // []) | map(select(.tag != "hysteria2-in")) + [{
            "tag": "hysteria2-in",
            "listen": $listen_addr,
            "port": $port,
            "protocol": "hysteria",
            "settings": {
                "version": 2,
                "clients": [{"auth": $auth}]
            },
            "streamSettings": (
                {
                    "network": "hysteria",
                    "security": "tls",
                    "tlsSettings": (
                        {
                            "alpn": ["h3"],
                            "certificates": [{"certificateFile": $cert, "keyFile": $key}]
                        } + (if ($ech_keys | length) > 0 then {"echServerKeys": $ech_keys} else {} end)
                    ),
                    "hysteriaSettings": {
                        "version": 2,
                        "udpIdleTimeout": 60
                    }
                } + (if ($fm | length) > 0 then {"finalmask": $fm} else {} end)
            ),
            "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "metadataOnly": false
            }
        }])
    ' "$TMP_CFG" > "${TMP_CFG}.hy2" && mv -f "${TMP_CFG}.hy2" "$TMP_CFG"
    log_ok "✅ [参数迁移] 已还原 Hysteria2 节点 (${HY2_PORT}/udp + ${HY2_CC_DESC}$( [ -n "$HY2_OBFS" ] && printf ' + Salamander混淆' || printf ' (无混淆)' )$( [ -n "$HY2_ECH_KEYS" ] && printf ' + 独立ECH密钥' || true ))"
fi

if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    apply_migrated_routing "$TMP_CFG"
else
    merge_preserved_xray_state "$XRAY_CONFIG" "$TMP_CFG" "native" "$PORT_H3" "$CERT" "$KEY"
fi
adapt_xray_config_to_host_stack "$TMP_CFG"
atomic_write_xray_config "$TMP_CFG" "$XRAY_CONFIG"
if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
    write_migrated_ech_conf
else
    ensure_default_ech_conf
fi

log_ok ">>> [XRAY 5/5] 配置 Systemd 服务与开机自启动..."
cat > /etc/systemd/system/xray.service << SERVICE
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target warp-svc.service
Wants=warp-svc.service

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment="XRAY_LOCATION_ASSET=${XRAY_ASSET_DIR}"
ExecStart=/usr/local/bin/xray run -c /etc/xray/config.json
Restart=on-failure
RestartSec=5s
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable xray
systemctl restart xray
sleep 1
if ! systemctl is-active --quiet xray; then
    log_err "❌ Xray 服务启动失败，最近日志如下："
    journalctl -u xray -n 15 --no-pager || true
    exit 1
fi

if [ "$OPT_CF_TUNNEL" = "true" ]; then
    # Xray 本地源站 127.0.0.1:${LOCAL_PORT} 就绪后再执行双模式协议测速优选并无缝交接至生产 cloudflared 服务
    CF_METRICS_PORT=$(pick_free_cf_metrics_port_common "${CF_METRICS_PORT:-43121}")
    resolve_install_cf_tunnel_protocol "${CF_PROTO_CHOICE:-auto_bench}" "$CF_TOKEN" "$CF_DOMAIN"

    write_tunnel_conf_and_env_common \
        "$CF_TOKEN" "$CF_DOMAIN" "$LOCAL_PORT" "0" "1" "1" \
        "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
        "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
        "$CF_METRICS_PORT" \
        "${OPT_CF_CDN:-${CF_CDN_ENDPOINTS:-}}"

    write_cf_tunnel_systemd_unit_common \
        "${CF_PROTO:-auto}" "${CF_PROTO_MODE:-auto}" \
        "${OPT_CF_IP_VERSION:-${CF_IP_VERSION:-auto}}" \
        "$CF_METRICS_PORT"

    start_and_verify_cf_tunnel_systemd_common "$CF_METRICS_PORT" 7 || true
    cleanup_cf_bench_handoff_probe
else
    # 未启用可选隧道时仅清理本脚本托管的 cloudflared.service（含 /etc/xray/tunnel.env），绝不误杀用户自有外部 cloudflared 服务
    if [ -f /etc/systemd/system/cloudflared.service ] && grep -qF '/etc/xray/tunnel.env' /etc/systemd/system/cloudflared.service 2>/dev/null; then
        systemctl stop cloudflared 2>/dev/null || true
        systemctl disable cloudflared 2>/dev/null || true
        rm -f /etc/systemd/system/cloudflared.service
        systemctl daemon-reload 2>/dev/null || true
    fi
    rm -f "$TUNNEL_CONF" "$TUNNEL_ENV" /etc/xray/.cf_maint.lock
fi

# 放行端口 (兼容 ufw / firewalld / iptables)
open_firewall_port tcp "$PORT_XC"
open_firewall_port udp "$PORT_H3"
if command -v jq >/dev/null 2>&1; then
    _PRESERVED_HY2_PORT=$(jq -r '(.inbounds // [])[] | select(.tag=="hysteria2-in") | .port // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    if [ -n "$_PRESERVED_HY2_PORT" ]; then
        open_firewall_port udp "$_PRESERVED_HY2_PORT"
        if [ "${MIGRATE_CLI_MODE:-0}" = "1" ]; then
            if [ "${MIGRATE_HY2_HOP:-}" = "off" ]; then
                hy2_hop_disable_common
            else
                hy2_hop_setup_common "${MIGRATE_HY2_HOP:-$HY2_HOP_DEFAULT_RANGE}" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
            fi
        elif [ -f "$HY2_HOP_CONF" ]; then
            _SAVED_HOP_EN=$(grep -E '^HY2_HOP_ENABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            _SAVED_HOP_DIS=$(grep -E '^HY2_HOP_DISABLED=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            _SAVED_HOP_RG=$(grep -E '^HY2_HOP_RANGE=' "$HY2_HOP_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
            if [ "$_SAVED_HOP_DIS" = "1" ] || [ "$_SAVED_HOP_EN" = "0" ]; then
                hy2_hop_disable_common
            else
                hy2_hop_setup_common "${_SAVED_HOP_RG:-$HY2_HOP_DEFAULT_RANGE}" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
            fi
        else
            hy2_hop_setup_common "$HY2_HOP_DEFAULT_RANGE" "$_PRESERVED_HY2_PORT" "$PORT_H3" || true
        fi
    else
        hy2_hop_teardown_common
    fi
fi

# 安装 xm 统一管理命令并建立全局软链接（含 warp 兼容入口）
install_unified_xm_ctl "$SCRIPT_DIR"

# 默认开启每天 23:00 自动更新 geosite/geoip（若用户已自定义或已手动关闭则保留原设置）
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm geo-cron ensure-default || true
fi

# 打印节点信息
if [ -x /usr/local/bin/xm ]; then
    /usr/local/bin/xm info
fi
