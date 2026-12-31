# sing-box ShadowTLS v3 + SS-2022 共存版 (`singbox/`)

与 `xray-xhttp-warp` 同系列的轻量 **sing-box ShadowTLS v3 + SS-2022** 部署脚本：外层使用 **ShadowTLS v3 (`strict_mode: true`)** 伪装真实 TLS 1.3 握手（默认 SNI: `gateway.icloud.com`），内部通过 `detour` 转发至仅绑定 `127.0.0.1` 的 **Shadowsocks 2022 (`2022-blake3-aes-128-gcm`)**，**不再向公网暴露裸 SS-2022 端口**，有效避免直连全加密高熵流量触发封 IP。

**不修改现有 Xray 配置**，默认错开端口（`29443/tcp`）并自动复用已有 WARP 与 BBR 优化，无需域名或 TLS 证书。

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh)
```

免交互直接安装（复用现有 WARP；若从旧版裸 SS-2022 升级会自动套上 ShadowTLS v3）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh) --yes
```

常用可选参数：`--tag <版本>`、`--warp-mode auto|socks|wg|off`、`--port-ss <N>`、`--sni <伪装域名>`、`--reset-creds`、`--uninstall`。

## 资源复用与默认端口（避开现有 Xray）

| 项目 | 复用 / 默认值 | 说明 |
| --- | --- | --- |
| TLS 证书 | 无需 | ShadowTLS v3 借用真实 TLS 1.3 站点握手（默认 `gateway.icloud.com`），免域名免证书 |
| WARP 出口 | `127.0.0.1:40000` 或 `/etc/xray/warp-tunnel.json` | 优先复用运行中的 `warp-svc` SOCKS5，其次用 sing-box 原生 `wireguard` endpoint |
| 默认分流 | OpenAI + Gemini → WARP（IPv6 优先，无则回退 IPv4） | 默认使用 SagerNet 官方 `.srs` `rule_set`（`geosite-openai`、`geosite-google-deepmind`，不可达时回退 `domain_suffix`），开启 `cache.db` 与显式 `http_clients`；拦截私网，其余流量 `direct` |
| ShadowTLS v3 | `29443` (仅 TCP) | 对外仅监听 TCP，避开 Xray `443` / `8443` / `18443` / `8080` / `40000`；内层 `ss2022-in` 仅监听 `127.0.0.1` |
| 独立路径/服务 | `/etc/sing-box/` / `sing-box.service` / `sb` | 卸载 `sb uninstall` 不会影响 Xray、WARP 或证书 |

请在云厂商/系统防火墙放行端口：`29443/tcp`（无需放行 UDP，客户端通过 sing-box UoT 将 UDP 封装在 ShadowTLS TCP 流内）。

## 常用管理命令 (`sb`)

- `sb`：打开交互菜单
- `sb info`：查看 ShadowTLS v3 + SS-2022 连接参数、SIP002 `ss://` 链接与防火墙提示
- `sb links` / `sb sub`：输出带 `shadow-tls` v3 插件参数的 SIP002 `ss://` 链接或 Base64 订阅串
- `sb status`：查看内核版本、运行状态、伪装 SNI、复用资源与分流来源
- `sb client`：导出可直接运行的 sing-box 客户端 JSON（本地 `mixed` 监听 `127.0.0.1:10809`，已启用 `udp_over_tcp` 与 uTLS `chrome`）
- `sb client mihomo`：导出可直接粘贴进 Mihomo / Clash Meta 的 YAML 节点配置
- `sb check` / `sb restart` / `sb log`
- `sb update-core`：校验 SHA256 并升级 sing-box 内核（`check` 或启动失败自动回滚）
- `sb update-script`：更新 `sb` 管理脚本
- `sb uninstall [--yes]`：仅卸载 `sing-box` 与 `sb`

## 客户端兼容性说明

- **sing-box / Nekobox / Karing / v2rayN (sing-box 内核)**：推荐直接使用 `sb client` 导出的自定义 JSON（完整支持 ShadowTLS v3 + uTLS + UDP over TCP）。
- **Mihomo / Clash Meta (Clash Verge Rev / FlClash 等)**：直接使用 `sb client mihomo` 导出的 YAML。
- **Shadowrocket / 支持 SIP002 `shadow-tls` 插件的客户端**：可直接扫描或导入 `sb links` / `sb sub`。
