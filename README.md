# xray-xhttp-warp

> **全官方原生架构**：Cloudflare WARP（默认官方 `warp-svc` SOCKS5，支持切换 **Xray 原生 MASQUE 出站**） + Xray 官方最新内核（VLESS-XHTTP 双栈 + 原生 Hysteria2） + 严格 IPv6 分流（`ForceIPv6` 拯救 ChatGPT / Gemini 脏 IP） + 生产级 Systemd 守护与 `xm` 统一 CLI 管理。
> 
> 🌟 **容器 / NAT 穿透模式**：全面适配 Docker、PRoot、LXC、NAT VPS 等**无 Systemd、无公网入站端口**环境，基于 Cloudflare 官方 Tunnel 隧道实现纯内网回源，优先使用 **Xray 原生 WARP MASQUE（H3/H2，失败自动回退 WireGuard）**，免证书、免开公网端口！

---

## 架构拓扑图

### 1. 标准原生 VPS 模式拓扑
```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"])
    
    subgraph Cloudflare CDN 边缘
        CFEdge["Cloudflare Anycast 节点 (www.shopify.com:443)"]
    end

    subgraph VPS 服务端
        In443["xhttp-cdn-443-in (TCP/H2/H1.1)"]
        In8443["xhttp-h3-in (QUIC/UDP 8443)"]
        
        Router{"Xray 路由分流 (AsIs 零延迟)"}
        
        OutDirect["freedom (直连)"]
        OutBlock["blackhole (拦截 geoip:private)"]
        OutWarpIPv6["freedom (ForceIPv6 强制解析为 IPv6)"]
        SocksOut["socks outbound (127.0.0.1:40000)"]
        
        subgraph Cloudflare WARP 官方守护进程
            WarpSvc["warp-svc (MASQUE 隧道)"]
        end
    end

    TargetDirect["常规国际网站 (原生 VPS 速度)"]
    TargetAI["OpenAI / Gemini / AI Studio (纯 IPv6 干净信誉)"]

    Client -->|直连 或 CDN 优选| In443
    Client -->|极速抗丢包 QUIC| In8443

    In443 --> Router
    In8443 --> Router

    Router -->|私网/回环 IP| OutBlock
    Router -->|常规流量| OutDirect --> TargetDirect
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarpIPv6
    
    OutWarpIPv6 -->|dialerProxy 传递 IPv6| SocksOut
    SocksOut --> WarpSvc
    WarpSvc -->|Cloudflare IPv6 出口| TargetAI
```
> 💡 若在安装时选择或执行 `xm warp mode masque`，上述 `socks outbound -> warp-svc` 会自动替换为 **Xray 内置 `masque` 出站（H3/H2，直连 `162.159.198.2`）**，免运行 `warp-svc` 守护进程，节省约 100 MB 内存。

### 2. 容器 / NAT 穿透模式拓扑 (Cloudflare Tunnel + 原生 MASQUE 分流)
```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"]) -->|CF 优选 IP:443| CFEdge["Cloudflare Anycast 边缘 (自动 TLS)"]
    CFEdge -->|Argo 双向隧道| CFTunnel["cloudflared (主动出站连接)"]
    CFTunnel -->|HTTP 127.0.0.1:8080| Inbound["Xray (xhttp-tunnel-in)"]
    
    Inbound --> Router{"Xray 路由分流 (AsIs)"}
    Router -->|私网/回环 IP| OutBlock["blackhole (拦截 geoip:private)"]
    Router -->|常规流量| OutDirect["freedom (容器直连出站)"] --> TargetDirect["国际互联网络"]
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarp["Xray 原生 MASQUE / WireGuard 兜底 (ForceIPv6)"] --> TargetAI["Cloudflare WARP IPv6 出口 (OpenAI / Gemini 解锁)"]
```

---

## 项目亮点

1. **纯官方组件、无 GUI 白名单精简与原生 MASQUE 双后端**：
   - **标准 VPS 模式**默认部署 Cloudflare 官方无 GUI `cloudflare-warp` (`warp-svc` SOCKS5 40000)，安装时按**核心依赖白名单**过滤剥离桌面托盘 (`warp-taskbar`) 与 GUI 图形依赖，并在安装后校验动态库 (`ldd`) 完整性；同时可选启用 **Xray 原生 `masque` 出站**（本地两步注册 ECDSA P-256 密钥，免装 `warp-svc`，省约 100 MB 内存），支持通过 `xm warp mode masque|socks` 随时无损切换。
   - **容器/NAT 模式**优先使用 Xray 原生 WARP MASQUE（H3/H2）直连出站（Xray 内部用户态完成注册与连接）；若环境不支持或注册受限则自动回退 `warp-cli` / `xray wg` WireGuard 兜底。
2. **多模式智能适配与集成证书申请**：
   - **原生 VPS 模式**：双栈监听 (443/8443)，具备 CDN 优选、TCP 直连与 H3/QUIC 三种节点；并**可选附加开启 Cloudflare Tunnel 隧道入栈**（新增第 4 个隧道优选节点，`cloudflared -> 127.0.0.1` 免证书内网回源，支持随时通过 `xm tunnel` 动态开关）。**内置集成官方 `acmesh-official/acme.sh`**：支持 80 端口域名证书、Cloudflare/DNSPod/阿里云 DNS API（单域名与泛域名，无需开 80 端口、可全程保留 CF 小黄云）、以及 IP 短期证书，并配置自动续期重载 Xray；安装时若检测到 `/etc/xray/cert/` 已有证书，可自主选择**使用已有证书（默认）**或**重新申请新证书**，卸载时默认保留证书与 `acme.sh` 续期配置（可选一并卸载）。
   - **容器/NAT 穿透模式**：专为无开放端口、无 Systemd 的容器/轻量沙箱（如 Altare、Docker、PRoot）量身定制，通过 `EnvironmentFile` 安全传递 Tunnel Token，免证书、免开公网端口。
3. **严格 IPv6 AI 分流与安全隔离**：
   - 解决痛点：WARP 的 IPv4 段被 OpenAI / Gemini 严格风控，而 WARP 的 **IPv6 段信誉极佳**。
   - 原生与隧道模式均启用 **`ForceIPv6`**，禁止 AI 域名回落到 WARP IPv4；同时默认启用 `geoip:private -> block` 防止本机/内网探测。
4. **全生态双 CLI 管理工具**：
   - 输入 `xm`：查看节点链接、启停服务、切换日志级别、更换 UUID、安全更新内核与 SHA256 校验规则库。
   - 输入 `warp`：管理 WARP 注册、启停、IPv4/IPv6 双栈出口测速、日志与升级。

---

## 快速安装

### 推荐：交互式主向导
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh)
```
> 💡 若当前以 `ubuntu`、`debian`、`admin` 等非 root 普通用户登录，直接运行上述命令会自动调用 `sudo` 提权（请勿直接写成 `sudo bash <(curl ...)`，因 `sudo` 默认会关闭进程替换的文件描述符）；也可先执行 `sudo -i` 切换 root 后再运行。

### 快捷安装指定模式

* **容器/NAT穿透模式（仅部署优选节点 + 隧道入栈）**：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) tunnel
  ```
  > 安装时会交互式提示输入 Cloudflare Tunnel Token 与绑定的隧道域名。

* **标准 VPS 模式（全套原生组件）**：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) all
  ```
  > 安装时会交互式提示选择 WARP 接入方式（默认官方 `warp-svc` SOCKS5，可选 Xray 原生 MASQUE；支持 `WARP_BACKEND=masque` 免装客户端），以及是否额外开启 **Cloudflare Tunnel 附加隧道**（默认否 `[y/N]`，也可用 `xm tunnel` 随时开启/关闭）。支持环境变量指定已有证书：`CERT_PATH=/path/to/fullchain.pem KEY_PATH=/path/to/privkey.pem`。

---

## 快捷管理命令

> 💡 所有管理功能已统一整合进 **`xm`** 控制台与命令行；原 `warp` 命令作为兼容软链接保留（`warp test` 等价于 `xm warp test`）。非 root 普通用户直接执行时会自动按需 `sudo` 提权。

### 1. Xray 统一管理器 (`xm`)

| 命令 | 说明 |
| :--- | :--- |
| `xm` | 打开交互式管理控制台菜单（含第 15 项 WARP 管理、第 16 项一键更新脚本） |
| `xm info` | 查看节点配置与一键 `vless://` 分享链接 |
| `xm restart` | 安全测试配置并重启服务 |
| `xm status` | 查看 Xray 及隧道运行状态 |
| `xm log` | 实时查看日志（默认 `loglevel` 为 `error` 仅记录错误，需看连接明细请先调为 `info`） |
| `xm loglevel <级别>` | 一键切换 Xray 日志级别（`error` / `warning` / `info` / `debug`） |
| `xm uuid [UUID]` | 更换或自定义指定用户 UUID（无参数时支持回车随机新建或输入旧 UUID 复用） |
| `xm tunnel` | （原生 VPS 模式）可选开启、更新、查看或关闭附加 Cloudflare Tunnel 隧道 |
| `xm hy2` | （原生 VPS 模式）可选开启、更新、查看或关闭 Hysteria2 协议节点（默认 `18443/udp`，支持自定义端口 / Salamander 混淆 / Brutal 带宽） |
| `xm token` | 更新 Cloudflare Tunnel Token 密钥与域名（纯隧道模式 / 已开启附加隧道时） |
| `xm cert` | 证书管理（`xm cert status` 查看、`xm cert issue` 申请/更换并应用、`xm cert renew` 强制续期） |
| `xm bbr` | 一键开启/检查系统 TCP BBR 拥塞控制加速 |
| `xm ssh [端口]` | 修改 SSH 端口（默认 `38291`）、放行本机防火墙并开启仅密钥登录（无公钥时支持自动生成 Ed25519 密钥对或粘贴公钥） |
| `xm route` | 管理 Xray 多模式分流与 `warp-ipv4-out` 出口（支持域名/URL/IP/CIDR/GeoIP/GeoSite/端口/协议/组合规则、优先级调整 `move` 及解析策略） |
| `xm update-core` | 比对版本并校验 SHA256 升级 Xray 官方最新核心 |
| `xm update-geo` | 从 [Loyalsoldier/v2ray-rules-dat](https://github.com/Loyalsoldier/v2ray-rules-dat) 校验 SHA256 增量升级 `geosite.dat` / `geoip.dat` |
| `xm geo-cron` | 设置/查看/关闭规则库定时自动更新（`daily` / `weekly` / `days <N>` / `off`） |
| `xm update-script` | 从 GitHub 在线更新 `xm`（含 `warp` 兼容入口）管理脚本自身，不影响运行中配置 |
| `xm test` | 校验 `/etc/xray/config.json` 语法正确性 |
| `xm uninstall` | 彻底卸载服务与清理配置 |

### 2. 集成 WARP 子命令 (`xm warp` / 兼容 `warp`)

| 命令 | 说明 |
| :--- | :--- |
| `xm warp` | 按当前后端自动打开交互式菜单（官方 `warp-svc` 或 **Xray 原生 MASQUE**） |
| `xm warp mode [masque\|socks]` | 一键切换 WARP 后端（支持从官方 `warp-svc` 无损切换至 Xray 原生 MASQUE 省内存，或切回） |
| `xm warp status` | 查看当前连接状态与端点/节点信息（兼容 `warp status`） |
| `xm warp test [端口]` | 测试 IPv4 & IPv6 双栈出口（**MASQUE 模式自动启动临时沙箱实例测试并在退出后清理**） |
| `xm warp proto [h3\|h2]` | （原生 MASQUE）切换传输协议：**H3 (QUIC/UDP)** 或 **H2 (HTTP/2 TCP)** |
| `xm warp endpoint [地址]` | （原生 MASQUE）修改端点 IP 或 `IP:端口`（如 `162.159.198.2:443`） |
| `xm warp register` | 重新向 Cloudflare 注册设备（MASQUE 模式自动本地生成新 P-256 密钥并热更新） |
| `xm warp restart` | 重启官方 WARP 隧道（MASQUE 模式重载 Xray） |
| `xm warp port <端口>` | （官方客户端）修改 WARP SOCKS5 监听端口并同步更新 `/etc/xray/config.json` |
| `xm warp logs [行数]` | 查看 WARP / Xray 后台日志 |
| `xm warp update` | （官方客户端）以无 GUI 白名单精简方式升级 `cloudflare-warp` 软件包 |

---

## 节点链接用途对照

* **🌐 优选节点：【VLESS - XHTTP - Cloudflare 优选节点】(隧道/原生模式均支持)**
  * 连接地址：`www.shopify.com`（或任何 Cloudflare 优选 IP/反代域名）
  * 特点：IP 隐藏在 Cloudflare 后面，防墙、救砖、晚高峰优化；原生模式同时可选额外挂载第 4 个 **CF Tunnel 优选节点**（`127.0.0.1` 免证书内网回源，无需暴露公网端口）。
* **🛡️ 直连节点：【VLESS - XHTTP - TCP 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (443)
  * 特点：直接连 VPS 443 端口，无 CDN 中转延迟损耗。
* **🚀 极速节点：【VLESS - XHTTP - H3 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (8443)
  * 特点：基于 QUIC/UDP，跨国高丢包网络（如移动宽带）下体验最佳。

---

## 项目目录结构

```text
xray-xhttp-warp/
├── LICENSE                            # MIT 开源许可证
├── README.md                          # 项目说明文档
├── install.sh                         # 主安装向导脚本
├── scripts/
│   ├── common.sh                      # 公共安装函数库（架构检测、校验下载、原子写配置等）
│   ├── install_cert.sh                # 集成官方 acme.sh 证书申请、安装与自动续期脚本
│   ├── install_tunnel.sh              # 容器/NAT穿透模式自动化安装脚本
│   ├── install_warp.sh                # Cloudflare 官方 WARP SOCKS5 自动化安装脚本
│   ├── install_xray.sh                # Xray 原生双节点 + WARP IPv6/IPv4 双出口分流主装机脚本
│   └── xm_ctl.sh                      # /usr/local/bin/xm 统一管理工具（单文件自包含，集成 warp）
├── systemd/
│   ├── cloudflared.service            # Cloudflare Tunnel 官方服务配置（EnvironmentFile 模式）
│   ├── warp-proxy-autoconnect.service # WARP 开机自动连接服务
│   └── xray.service                   # Xray 官方守护进程服务
└── config/
    ├── config.json.template           # 标准双节点配置文件模板
    └── config_tunnel.json.template    # 容器穿透模式配置文件模板
```

---

## 许可证
本项目基于 [MIT License](LICENSE) 开源。
