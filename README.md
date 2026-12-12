# xray-xhttp-warp

> **全官方原生架构**：Cloudflare 官方 WARP（SOCKS5 MASQUE 模式 / 轻量 WireGuard 模式） + Xray 官方最新内核（VLESS-XHTTP 双栈，**全节点默认开启 TLS ECH 加密 SNI**） + WARP 三模式分流（严格 `ForceIPv6` 拯救 ChatGPT / Gemini 脏 IP + `ForceIPv6v4` 兼容泛域名 + `ForceIPv4` 按需指定） + 生产级 Systemd 守护与双 CLI 管理命令。
> 
> 🌟 **容器 / NAT 穿透模式**：全面适配 Docker、PRoot、LXC、NAT VPS 等**无 Systemd、无公网入站端口**环境，基于 Cloudflare 官方 Tunnel 隧道实现纯内网回源，仅部署极速优选节点，免证书、免开公网端口！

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

### 2. 容器 / NAT 穿透模式拓扑 (Cloudflare Tunnel + WireGuard WARP 分流)
```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"]) -->|CF 优选 IP:443| CFEdge["Cloudflare Anycast 边缘 (自动 TLS)"]
    CFEdge -->|Argo 双向隧道| CFTunnel["cloudflared (主动出站连接)"]
    CFTunnel -->|HTTP 127.0.0.1:8080| Inbound["Xray (xhttp-tunnel-in)"]
    
    Inbound --> Router{"Xray 路由分流 (AsIs)"}
    Router -->|私网/回环 IP| OutBlock["blackhole (拦截 geoip:private)"]
    Router -->|常规流量| OutDirect["freedom (容器直连出站)"] --> TargetDirect["国际互联网络"]
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarp["WireGuard (noKernelTun + ForceIPv6)"] --> TargetAI["Cloudflare WARP IPv6 出口 (OpenAI / Gemini 解锁)"]
```

---

## 项目亮点

1. **纯官方组件与无 GUI 白名单精简部署**：
   - 原生模式 100% 使用 Cloudflare 官方 `cloudflare-warp` 与官方 `XTLS/Xray-core`；安装与升级 WARP 时按**核心依赖白名单**过滤，自动剥离桌面托盘 (`warp-taskbar`) 与所有非必需 GUI 图形依赖，并在安装后校验守护进程动态库 (`ldd`) 完整性，避免污染无头服务器并保持 `apt` 依赖健康。
   - 隧道模式在 Debian/Ubuntu Systemd 环境优先使用官方无 GUI `cloudflare-warp` 获取凭据；在精简容器/无 D-Bus 环境下自动改用 `xray wg` + Cloudflare 官方注册接口获取真实独立凭据。
2. **多模式智能适配、H2/H3 隧道自动测速优选、无损重装迁移与集成证书申请**：
   - **原生 VPS 模式**：双栈监听 (443/8443)，具备 CDN 优选、TCP 直连与 H3/QUIC 三种节点；并**可选附加开启 Cloudflare Tunnel 隧道入栈**（新增第 4 个隧道优选节点，`cloudflared -> 127.0.0.1` 免证书内网回源，支持随时通过 `xm 8` / `xm tunnel` 动态开关）。**支持 `xm reinstall` 一键保持当前全部参数无损重装升级**（自动保留模式、UUID、端口、路径、证书、隧道协议与优选地址、WARP、Hysteria2、TLS ECH 与自定义分流规则）。**内置集成官方 `acmesh-official/acme.sh`**：支持 80 端口域名证书、Cloudflare/DNSPod/阿里云 DNS API（单域名与泛域名，无需开 80 端口、可全程保留 CF 小黄云）、以及 IP 短期证书，续期仅无损重载 Xray（不中断 CF 隧道）；安装时默认复用已有证书，卸载时默认保留证书与 `acme.sh` 续期配置（并自动识别保护宿主机上非 `xm` 托管的外部 `cloudflared` 服务）。
   - **容器/NAT 穿透模式 & 智能隧道传输调优**：专为无开放端口、无 Systemd 的容器/轻量沙箱（如 Altare、Docker、LXC/OpenRC、PRoot）量身定制，通过 `0600` `EnvironmentFile` 安全传递 Tunnel Token，免证书、免开公网端口；内置 **ABBA 双轮消偏 + Make-Before-Break 无缝换流测速**，自动对比 H2 (`http2`/内核 TCP+BBR) 与 H3 (`quic`/UDP，胜出时保留运行期 UDP 7844 突发阻断自动降级 H2 能力)，自适应探测宿主机单双栈 (`--edge-ip-version auto|4|6`)，内置本地 `--metrics` 实时遥测（连接机房三字码、HA 连接数、QUIC RTT）与多 `host[:port]` Cloudflare 优选 IP/域名防 `1034/421` 实测持久化。
3. **WARP 三模式精细分流、动态协议栈 DNS 与安全隔离**：
   - 解决痛点：WARP 的 IPv4 段易触发 OpenAI / Gemini 风控，而 WARP 的 **IPv6 段信誉极佳**；同时部分泛分流集合（如 `geosite:google` 中的 `android.clients.google.com`）包含无 AAAA 记录的纯 IPv4 子域。
   - 原生与隧道模式均内置三个 WARP 出口：`warp-ipv6-out`（严格 `ForceIPv6`，默认用于 OpenAI / Gemini，禁止 AI 流量回落 IPv4）、`warp-v6v4-out`（`ForceIPv6v4`，IPv6 优先且无 AAAA 时自动回退 WARP IPv4，推荐用于 Google / 泛分流规则）、`warp-ipv4-out`（严格 `ForceIPv4`）；同时默认启用 `geoip:private -> block` 防止本机/内网探测。
   - **宿主机协议栈自适应 DNS**：安装与 `xm reinstall` 会自动探测 VPS 是否具备 IPv4 / IPv6 出口，仅写入可达协议栈的 DoH 上游（同时保持 `queryStrategy: "UseIP"` 正常解析 AAAA 记录），杜绝纯 IPv4 机器报 IPv6 DoH `network is unreachable`。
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
  > 安装前请先在 **Cloudflare Zero Trust -> Networks -> Tunnels -> Public Hostname** 中将隧道域名指向：
  > - **Service Type**: `HTTP`（**切勿选 `HTTPS`**，且切勿在 Additional application settings 开启 **`HTTP2 connection`**，因本地回源为明文 HTTP 而非 TLS）
  > - **URL**: `127.0.0.1:8080`（务必填字面量 **`127.0.0.1:<本地端口>`**，切勿填 `localhost`，避免优先解析 IPv6 `[::1]` 触发 `ECONNREFUSED` 延迟或 `502`）

* **标准 VPS 模式（全套原生组件）**：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) all
  ```
  > 安装过程会询问是否额外开启 **Cloudflare Tunnel 附加隧道**（默认否 `[y/N]`，也可用 `xm 8` / `xm tunnel` 随时开启/关闭）。支持通过环境变量指定已有证书：`CERT_PATH=/path/to/fullchain.pem KEY_PATH=/path/to/privkey.pem`，以及非交互隧道参数 `--cf-proto <auto|http2|quic|default>`、`--cf-ip-version <auto|4|6>`、`--cf-cdn <host[:port],...>`。

* **一键保持当前参数重装升级（推荐旧环境升级配置结构）**：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) reinstall
  ```
  > 已安装 `xm` 的机器也可直接执行 `xm reinstall -y`。全程免交互保留现有运行模式、UUID、自定义端口与路径、SSL 证书、CF 隧道（含已锁定协议与自定义优选地址）、WARP 参数、Hysteria2、TLS ECH 与自定义路由，按最新脚本与模板重建配置。

* **跨机迁移 / 导出完整明文带参重装命令**：
  ```bash
  xm migrate
  ```
  > 在原机器执行 `xm migrate`（支持 `--keep-cert` / `--rebench-cf` / `--no-routing` / `--oneline` / `--raw`），自动读取当前 UUID、端口与 XHTTP 路径、TLS ECH 服务端密钥对、Hysteria2 端口/认证密码/Salamander 混淆密码/拥塞控制与 BBR 档位/UDP 端口跳跃范围/独立 ECH 密钥对、Cloudflare Tunnel 参数（默认保留已测速锁定的 `http2`/`quic`/`default` 协议、`--cf-ip-version` 及 `--cf-cdn` 多优选地址列表）、自定义 WARP 接入点/端口与日志级别，以及剥离单栈临时规则后的纯净自定义分流规则（`--routing-b64`），生成一条完整可读的在线安装命令。目标机执行时会自动探测 **纯 IPv4 / 纯 IPv6 / 双栈** 网络环境，自适应校准 DNS、监听地址、`direct` 出站策略与单栈 WARP 兜底分流。

---

## 快捷管理命令

> 💡 所有管理功能已统一整合进 **`xm`** 控制台与命令行；原 `warp` 命令作为兼容软链接保留（`warp test` 等价于 `xm warp test`）。非 root 普通用户直接执行时会自动按需 `sudo` 提权。

### 1. Xray 统一管理器 (`xm`)

| 命令 | 说明 |
| :--- | :--- |
| `xm` / `xm --help` | 打开交互式管理控制台菜单（支持 `xm 1` ~ `xm 24` 数字快捷调用，如 `xm 8` 等价于 `xm tunnel`；`xm --help` 免提权查看用法） |
| `xm info` | 查看节点配置与一键 `vless://` / `hysteria2://` 分享链接 |
| `xm sub [base64\|raw] [--no-ech]` | 一键导出当前全部活跃节点的合并 Base64 订阅串（已配置多优选地址时自动展开多节点；附带 `--no-ech` 可剥离 `&ech=` 参数以兼容 Clash.Meta / Mihomo / sing-box 等非 Xray 内核客户端） |
| `xm start` / `xm stop` | 一键启动或停止 Xray（及已启用的 Cloudflare Tunnel）服务 |
| `xm restart` / `xm reload` | 安全校验配置并重启全部服务（`xm reload` 仅无损重载 Xray，不中断 Cloudflare Tunnel） |
| `xm status` | 查看 Xray 及隧道服务运行状态 |
| `xm log [xray\|tunnel]` | 实时查看 Xray 或 Cloudflare 隧道日志（支持 `Ctrl+C` 安全返回菜单；默认 Xray `loglevel` 为 `error`，需看连接明细请先 `xm loglevel info`） |
| `xm loglevel <级别>` | 一键切换 Xray 日志级别（`error` / `warning` / `info` / `debug`） |
| `xm uuid [UUID]` | 更换或自定义指定用户 UUID（无参数时支持回车随机新建或输入旧 UUID 复用，自动同步入站路径） |
| `xm tunnel` / `xm 8` | （容器/NAT 模式与原生 VPS 双模式通用）Cloudflare Tunnel 全功能管理：`enable\|disable` 开关/更新配置（支持 `--token --domain --port --proto --path --ip-version --cdn --yes` 非交互调用）、`status` 查看实时 `/ready` 遥测（HA 连接数、边缘机房三字码、QUIC RTT、Tunnel UUID）、`proto [auto\|http2\|quic\|default]` ABBA 双轮 H2/H3 测速择优与手动切换、`cdn` 自定义/实测多个 `host[:port]` 优选 IP·域名（自动拦截 `1034`/`421`/`530`）、`ip-version [auto\|4\|6]` 边缘连接协议栈控制、`restart` 仅重启 `cloudflared`（不断直连/Hy2）、`log` 隧道日志、`update-core` 升级内核 |
| `xm hy2` | （原生 VPS 模式）可选开启、更新、查看或关闭 Hysteria2 协议节点（默认 `18443/udp` + **默认锁定 `BBR (standard)`** + **默认开启 `20000-20999` UDP 端口跳跃并下发 `&mport=`**；交互调整或执行 `xm hy2 cc` / `xm hy2 bbr` 时实时显示当前生效 BBR 方案，支持 `<standard\|conservative\|aggressive\|reno\|brutal UP/DOWN>` 与 `xm hy2 hop <on\|off\|20000-20999>` 一键切换） |
| `xm ech` | TLS ECH (加密 SNI) 三开关独立管理（**默认全开**，订阅自动附带 `&ech=`；可随时按需控制直连 `xm ech direct on\|off`、Hy2 `xm ech hy2 on\|off`、优选 `xm ech cdn on\|off`，支持 `rotate` 轮换与 `test` 沙箱握手 + RFC 9460 Type65 HTTPS DoH 报文自检） |
| `xm token` | 快捷更新 Cloudflare Tunnel Token 密钥、绑定域名与传输协议 |
| `xm cert` | 证书管理（`xm cert status` 查看、`xm cert issue` 申请/更换并应用、`xm cert renew` 强制续期） |
| `xm bbr` | 检查/重跑系统 TCP BBR + fq 与网络参数调优（**安装与重装时已默认自动开启**：`rmem_max`/`wmem_max`/`tcp_rmem`/`tcp_wmem` ≥16MB、`rmem_default`/`wmem_default` ≥1MB 以满足 QUIC/H3/CF Tunnel 缓冲需求、`tcp_fastopen=3`、`tcp_notsent_lowat=131072`；仅调高不调低，写入 `/etc/sysctl.d/99-xray-tune.conf`，受限容器自动跳过） |
| `xm ssh [端口]` | 修改 SSH 端口（默认 `38291`）、放行本机防火墙并开启仅密钥登录（无公钥时支持自动生成 Ed25519 密钥对或粘贴公钥） |
| `xm route` | 管理 Xray 多模式分流与 WARP 三出口（`v6v4` IPv6优先回退IPv4 / `v6` 严格纯IPv6 / `v4` 纯IPv4 / `direct` / `block`，支持按入站分流如 `in:xhttp-tunnel-in`、组合规则 `combo`、优先级 `move`、解析策略及 `xm route stack` 单双栈自适应校准并联动刷新隧道边缘协议栈） |
| `xm update-core` | 比对版本并校验 SHA256 升级 Xray 官方最新核心（启用隧道时同步检查升级 `cloudflared`） |
| `xm update-cloudflared` | 单独比对版本并校验官方 SHA256 原子热升级 `cloudflared` 隧道客户端 |
| `xm update-geo` | 从 [Loyalsoldier/v2ray-rules-dat](https://github.com/Loyalsoldier/v2ray-rules-dat) 校验 SHA256 增量升级 `geosite.dat` / `geoip.dat` |
| `xm geo-cron` | 查看/修改/关闭规则库定时自动更新（**安装时已默认开启每天 `23:00` 自动更新**，需要其他时间或关闭时再通过 `daily [小时]` / `weekly` / `days <N>` / `off` 自行更改；重装时自动保留用户自定义计划） |
| `xm update-script` | 从 GitHub 在线更新 `xm`（含 `warp` 兼容入口）管理脚本自身，不影响运行中配置与自定义优选地址 |
| `xm reinstall [-y]` | 拉取最新全套脚本，保持当前 UUID、端口、证书、隧道（含已锁定协议与优选地址）、WARP、Hy2、ECH 与自定义路由参数不变，一键重建同步最新配置结构 |
| `xm migrate [选项]` | 导出当前节点的完整明文在线重装/跨机迁移命令（完整保留 UUID、端口/路径、ECH 密钥对、Hy2 密码/混淆/跳跃、隧道协议/边缘协议栈/优选地址、WARP 自定义端口或接入点、日志级别及自定义分流 `--routing-b64`；支持 `--keep-cert` / `--rebench-cf` / `--no-routing` / `--oneline` / `--raw`） |
| `xm test` | 校验 `/etc/xray/config.json` 语法正确性 |
| `xm uninstall` | 彻底卸载服务与清理配置（自动识别并保留非 `xm` 托管的宿主机外部 `cloudflared` 服务） |

### 2. 集成 WARP 子命令 (`xm warp` / 兼容 `warp`)

| 命令 | 说明 |
| :--- | :--- |
| `xm warp` | 打开交互式 WARP 管理菜单（兼容命令 `warp` 打印 CLI 用法） |
| `xm warp status` | 查看当前连接状态与接入点（兼容 `warp status`） |
| `xm warp test [端口]` | 测试双栈 WARP 出口状态（原生测 SOCKS5，容器模式自动启动轻量沙箱实测内置 WireGuard） |
| `xm warp endpoint [地址]` | （容器/穿透模式）一键切换内置 WireGuard WARP Endpoint 端口（如 `500`/`1701`/`4500` 绕过 UDP 2408 封锁） |
| `xm warp restart` | 重启官方 WARP 隧道连接或重载内置 WireGuard（兼容 `warp restart`） |
| `xm warp port <端口>` | （原生模式）修改 WARP SOCKS5 监听端口并同步更新 `/etc/xray/config.json` |
| `xm warp register` | 重新向 Cloudflare 注册客户端或刷新容器内置 WireGuard 凭据 |
| `xm warp logs [行数]` | 查看 WARP 官方后台日志 |
| `xm warp update` | 以无 GUI 白名单精简方式升级官方 `cloudflare-warp` 客户端包（兼容 `warp update`） |

---

## 节点链接用途对照

* **🌐 优选节点：【VLESS - XHTTP - CDN / Cloudflare Tunnel 优选节点】(隧道模式默认 / 原生模式节点 1 & 可选节点 4)**
  * 连接地址：可通过 `xm 8` (`xm tunnel cdn`) 自定义单个或多个 Cloudflare 优选 IP/优选域名与官方 HTTPS 端口（如 `443/2053/2083/2087/2096/8443`，支持 IPv6 自动方括号封装与 `xm sub` 多节点展开）。
  * 特点：源站隐藏在 Cloudflare 后面，防墙、救砖、晚高峰优化；**节点 4 (CF Tunnel 优选)** 由 `cloudflared -> HTTP://127.0.0.1:8080` 免证书纯内网回源，无需暴露公网入站端口。客户端建议保持 `mode=auto`（自动选用 `packet-up` 适配 CDN 请求体限制）；若使用 Clash.Meta (Mihomo) / sing-box 等不支持 Xray `domain+DoH` 动态 ECH 语法的客户端，可使用 `xm sub --no-ech` 导出或执行 `xm ech cdn off`。
* **🛡️ 直连节点：【VLESS - XHTTP - TCP 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 443)
  * 特点：直接连 VPS TCP 端口，无 CDN 中转延迟损耗，默认开启服务端 TLS ECH 加密 SNI。
* **🚀 极速节点：【VLESS - XHTTP - H3 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 8443/udp)
  * 特点：基于 QUIC/UDP，跨国高丢包网络（如移动宽带）下抗丢包体验出色。
* **⚡ 附加节点：【Hysteria2 - UDP 加速】(原生 VPS 模式可选，`xm hy2`)**
  * 连接地址：你的真实域名/IP (默认 `18443/udp` + `20000-20999/udp` 自动端口跳跃 `&mport=`)
  * 特点：原生集成 Xray Hysteria2 入站，默认锁定 `BBR (standard)` 防测速断流，支持独立 TLS ECH 与 Salamander UDP 混淆，并共享全部 WARP AI / `xm route` 分流规则。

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
│   ├── install_xray.sh                # Xray 原生双节点 + WARP 三模式出口分流主装机脚本
│   ├── xm_ctl.sh                      # /usr/local/bin/xm 轻量主入口（自动加载 /usr/local/lib/xm 子模块）
│   └── xm/                            # xm 模块化功能组件库
│       ├── core.sh                    # 基础元数据、分享链接/订阅输出、Xray 启停与日志管理
│       ├── tunnel.sh                  # Cloudflare Tunnel 安装升级、Token 校验与附加隧道管理
│       ├── hy2.sh                     # Hysteria2 QUIC 入站、证书识别、端口跳跃与 BBR/Brutal 调优
│       ├── ech.sh                     # TLS ECH 密钥对、优选配置与双栈握手测试
│       ├── geo_core.sh                # Xray 内核升级、GeoSite/GeoIP 规则库与定时更新
│       ├── route.sh                   # 分流路由管理引擎与宿主机 IPv4/IPv6 协议栈自适应
│       ├── warp.sh                    # Cloudflare WARP 客户端与容器内置 WireGuard 管理
│       ├── system.sh                  # 配置校验、BBR 网络优化、热更新、无损重装、迁移导出与 SSL 证书
│       └── ssh.sh                     # 防火墙端口放行辅助与 SSH 端口/仅密钥登录安全加固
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
