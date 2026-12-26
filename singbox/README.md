# sing-box 多协议共存版 (`singbox/`)

与 `xray-xhttp-warp` 同系列的轻量 **sing-box 最新测试版**（自动拉取 GitHub `prerelease`，如 `v1.15.0-beta.6`）多协议部署脚本，**不修改现有 Xray 配置**，默认错开端口并自动复用已有证书、WARP 与 BBR 优化。

支持协议（单核原生，无 Caddy / 额外守护进程）：
- **NaiveProxy**（`type: "naive"`，HTTP/2 + HTTP/3，`quic_congestion_control: "bbr"`）
- **MASQUE**（`type: "masque-server"` endpoint，RFC 9484 `CONNECT-IP`，H1/H2/H3）
- **Hysteria2**（`type: "hysteria2"`，Salamander 混淆 + BBR）
- **Shadowsocks 2022**（`type: "shadowsocks"`，`2022-blake3-aes-128-gcm`）

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh)
```

免交互直接安装（复用现有 `/etc/xray/cert` 与 WARP）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh) --yes
```

常用可选参数：`--tag v1.15.0-beta.6`、`--cert <crt> --key <key>`、`--sni <domain>`、`--warp-mode auto|socks|wg|off`、`--route-mode auto|inherit|default`、`--port-naive <N>`、`--port-masque <N>`、`--port-hy2 <N>`、`--port-ss <N>`、`--reset-creds`、`--uninstall`。

## 资源复用与默认端口（避开现有 Xray）

| 项目 | 复用 / 默认值 | 说明 |
| --- | --- | --- |
| TLS 证书 | `/etc/xray/cert/cert.crt` + `private.key` | 缺失时可通过 `--cert/--key` 指定，或生成 `/etc/sing-box/cert/` 自签测试证书 |
| WARP 出口 | `127.0.0.1:40000` 或 `/etc/xray/warp-tunnel.json` | 优先复用运行中的 `warp-svc` SOCKS5，其次用 sing-box 原生 `wireguard` endpoint |
| AI / 分流继承 | 自动继承 `/etc/xray/config.json` `routing.rules` | 将 `geosite:*` / `geoip:*` 转为 SagerNet 官方远程二进制 `.srs` `rule_set`（自动 HEAD 校验剔除 404，开启 `cache.db` 缓存）；保留 `warp-v6v4-out`(`prefer_ipv6`) / `warp-ipv6-out`(`ipv6_only`) / `warp-ipv4-out`(`ipv4_only`) 与单栈 `auto-ipstack-*` (`resolve`) 策略；无 Xray 配置时默认 `geosite-openai` / `geosite-google-deepmind` / `geosite-anthropic` |
| NaiveProxy | `24443` (TCP + UDP) | 避开 Xray `443` / `8443` |
| MASQUE | `25443` (TCP + UDP) | 虚拟双栈网段 `10.8.0.1/24`, `fd00:10:8::1/64`（纯 IPv4 宿主机亦可经 WARP 访问 IPv6） |
| Hysteria2 | `28443` (UDP) | 避开 Xray Hy2 默认 `18443` |
| SS-2022 | `29443` (TCP + UDP) | 避开 `40000` / `8080` |
| 独立路径/服务 | `/etc/sing-box/` / `sing-box.service` / `sb` | 卸载 `sb uninstall` 不会影响 Xray、WARP 或证书 |

请在云厂商/系统防火墙放行对应端口：`24443/tcp+udp`、`25443/tcp+udp`、`28443/udp`、`29443/tcp+udp`。

## 常用管理命令 (`sb`)

- `sb`：打开交互菜单
- `sb info`：查看 4 个协议的连接参数、链接与防火墙提示
- `sb links` / `sb sub`：输出 4 条可直接粘贴进 v2rayN 的链接（Naive H2/H3 + Hy2 + SS-2022）或 Base64 订阅串
- `sb sync-route`：保留现有凭证，重新从 `/etc/xray/config.json` 继承分流并转为 `rule_set`
- `sb status`：查看内核版本、运行状态、复用资源、分流来源与端口
- `sb client [naive|masque|hy2|ss|all]`：导出可直接运行的 **sing-box `v1.15.0-beta`** 客户端 JSON（本地 `mixed` 监听 `127.0.0.1:10809`）
- `sb check` / `sb restart` / `sb log`
- `sb update-core`：校验 SHA256 并升级到最新 sing-box 测试版（`check` 或启动失败自动回滚）
- `sb update-script`：更新 `sb` 管理脚本
- `sb uninstall [--yes]`：仅卸载 `sing-box` 与 `sb`

## 客户端兼容性说明

- **Hysteria2 / SS-2022**：主流客户端（sing-box / Mihomo / v2rayN / Shadowrocket / Karing）通用。
- **NaiveProxy**：需 `sing-box 1.13+` 或官方 `naiveproxy` 客户端；注意 `sing-box` 内置 `naive` inbound 不自带 Caddy 网站回落伪装。
- **MASQUE (`CONNECT-IP`)**：目前为 **`sing-box v1.15.0-beta`** 预发布特性，客户端也需使用 `sing-box v1.15.0-beta`（直接用 `sb client masque` 导出的配置即可）。
