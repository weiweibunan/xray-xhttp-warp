# sing-box SS-2022 共存版 (`singbox/`)

与 `xray-xhttp-warp` 同系列的轻量 **sing-box SS-2022** 部署脚本（仅保留 `Shadowsocks 2022` `2022-blake3-aes-128-gcm`，TCP+UDP），**不修改现有 Xray 配置**，默认错开端口（`29443`）并自动复用已有 WARP、分流规则集合与 BBR 优化，无需 TLS 证书。

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh)
```

免交互直接安装（复用现有 WARP 与 `/etc/xray/config.json` 分流）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh) --yes
```

常用可选参数：`--tag <版本>`、`--warp-mode auto|socks|wg|off`、`--route-mode auto|inherit|default`、`--port-ss <N>`、`--reset-creds`、`--uninstall`。

## 资源复用与默认端口（避开现有 Xray）

| 项目 | 复用 / 默认值 | 说明 |
| --- | --- | --- |
| TLS 证书 | 无需 | 纯 AEAD SS-2022，无需域名或证书 |
| WARP 出口 | `127.0.0.1:40000` 或 `/etc/xray/warp-tunnel.json` | 优先复用运行中的 `warp-svc` SOCKS5，其次用 sing-box 原生 `wireguard` endpoint |
| AI / 分流继承 | 自动继承 `/etc/xray/config.json` `routing.rules` | 将 `geosite:*` / `geoip:*` 转为 SagerNet 官方远程二进制 `.srs` `rule_set`（自动 HEAD 校验剔除 404，开启 `cache.db` 缓存与显式 `http_clients`）；无 Xray 配置时默认 `geosite-openai` / `geosite-google-deepmind` / `geosite-anthropic` |
| SS-2022 | `29443` (TCP + UDP) | 避开 Xray `443` / `8443` / `18443` / `8080` / `40000` |
| 独立路径/服务 | `/etc/sing-box/` / `sing-box.service` / `sb` | 卸载 `sb uninstall` 不会影响 Xray、WARP 或证书 |

请在云厂商/系统防火墙放行端口：`29443/tcp+udp`。

## 常用管理命令 (`sb`)

- `sb`：打开交互菜单
- `sb info`：查看 SS-2022 连接参数、`ss://` 链接与防火墙提示
- `sb links` / `sb sub`：输出可直接粘贴进 v2rayN 的 `ss://` 链接或 Base64 订阅串
- `sb sync-route`：保留现有密钥与端口，重新从 `/etc/xray/config.json` 继承分流并转为 `rule_set`
- `sb status`：查看内核版本、运行状态、复用资源、分流来源与端口
- `sb client`：导出可直接运行的 sing-box 客户端 JSON（本地 `mixed` 监听 `127.0.0.1:10809`）
- `sb check` / `sb restart` / `sb log`
- `sb update-core`：校验 SHA256 并升级 sing-box 内核（`check` 或启动失败自动回滚）
- `sb update-script`：更新 `sb` 管理脚本
- `sb uninstall [--yes]`：仅卸载 `sing-box` 与 `sb`

## 客户端兼容性说明

- **Shadowsocks 2022 (`2022-blake3-aes-128-gcm`)**：主流客户端（v2rayN / sing-box / Mihomo / Shadowrocket / Karing）原生通用。
