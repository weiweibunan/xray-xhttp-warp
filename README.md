# xray-xhttp-warp

> **全官方双引擎架构**：Cloudflare 官方 WARP（**`warp-svc` MASQUE 守护进程 / Xray 内置用户态 WireGuard 双引擎自由切换**，跨 Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine 全发行版通用） + Xray 官方最新内核（VLESS-XHTTP 双栈 + 可选 Hysteria2 端口跳跃，**全节点默认开启 TLS ECH 加密 SNI**） + WARP 三模式分流（严格 `ForceIPv6` 拯救 ChatGPT / Claude / Gemini 脏 IP + `ForceIPv6v4` 兼容泛域名 + `ForceIPv4` 按需指定） + 全栈自愈体检中心 (`xm doctor`) 与防锁死运维体系。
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
        InHy2["hysteria2-in (可选 QUIC + UDP 端口跳跃)"]

        Router{"Xray 路由分流 (AsIs 零延迟)"}

        OutDirect["freedom (直连)"]
        OutBlock["blackhole (拦截 geoip:private)"]
        OutWarpIPv6["freedom (ForceIPv6 强制解析为 IPv6)"]
        WarpEngine["内置用户态 WireGuard (noKernelTun) 或 socks-warp (127.0.0.1:40000)"]
    end

    TargetDirect["常规国际网站 (原生 VPS 速度)"]
    TargetAI["OpenAI / Claude / Gemini (纯 IPv6 干净信誉)"]

    Client -->|直连 或 CDN 优选| In443
    Client -->|极速抗丢包 QUIC| In8443
    Client -->|UDP 端口跳跃加速| InHy2

    In443 --> Router
    In8443 --> Router
    InHy2 --> Router

    Router -->|私网/回环 IP| OutBlock
    Router -->|常规流量| OutDirect --> TargetDirect
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarpIPv6

    OutWarpIPv6 -->|dialerProxy 传递 IPv6| WarpEngine
    WarpEngine -->|Cloudflare WARP IPv6 出口| TargetAI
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
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarp["WireGuard (noKernelTun + ForceIPv6)"] --> TargetAI["Cloudflare WARP IPv6 出口 (AI / 流媒体解锁)"]
```

---

## 项目亮点

1. **跨全发行版双引擎 WARP、WARP+ 许可绑定、自动 Endpoint 优选与 AI 解锁真机探测**：
   - **双引擎无损切换 (`xm warp mode [wg|client]`)**：Debian/Ubuntu 默认支持无 GUI 白名单精简版官方 `cloudflare-warp` (`warp-svc`)；在 **Alpine / Rocky / Alma / CentOS / Fedora**、非 Systemd 环境或 `<400MB` 低内存小鸡上自动平滑启用 **Xray 内置用户态 WireGuard (`noKernelTun: true`)**，无需后台守护进程立省 ~100MB 内存，且支持原生机器随时在 `wg` 与 `client` 间双向无损切换（完整保留自定义分流规则）。
   - **WARP+ 绑定、并发端口优选与 AI 矩阵 (`xm warp license` / `endpoint auto` / `test --ai`)**：支持一键绑定 WARP+ 许可证密钥；内置并发沙箱扫描 `2408 / 500 / 1701 / 4500` 多端口与官方优选段，一键绕过宿主机 UDP 2408 封锁；`xm warp test --ai` 实测双栈 WARP 出口对 **ChatGPT/OpenAI、Claude、Gemini、Netflix、YouTube** 的真实解锁状态。
2. **多模式智能适配、H2/H3 隧道自动测速优选、无损重装迁移与集成证书申请**：
   - **原生 VPS & 双模式附加隧道**：原生部署双栈监听 (`443` TCP + `8443` H3/QUIC)，可选附加开启 Cloudflare Tunnel 内网回源（内置 **ABBA 双轮消偏 + Make-Before-Break H2/H3 测速**、`--metrics` 实时遥测与多 `host[:port]` Cloudflare 优选 IP/域名防 `1034/421` 实测持久化）；内置集成官方 `acme.sh`（支持 80 端口域名证书、DNS API 与短期 IP 证书）。
   - **无损重装与跨机迁移 (`xm reinstall` / `xm migrate`)**：一键保持当前全部参数（运行模式、UUID、端口与路径、证书、CF 隧道协议与优选列表、WARP 引擎模式与接入点/许可证、Hysteria2、TLS ECH 与自定义路由）无损升级或导出完整明文跨机重装命令。
3. **全栈健康自愈 (`xm doctor`)、防火墙持久化、Hy2 跳跃自愈与防锁死 SSH 安全中心**：
   - **全栈健康体检与一键自愈 (`xm doctor [--fix] [--json]`) & `<50ms` 控制台实时仪表盘**：`xm` 主菜单顶部零网络阻塞实时展示 Xray / Tunnel / WARP / SSL 证书剩余天数 / BBR 状态；`xm doctor` 一键扫描内核 BBR 与 QUIC 缓冲、Xray 语法与运行状态、`geosite`/`geoip` 规则库、SSL / 短期 IP 证书有效性、`nftables` 持久化与 Hy2 实时内核 NAT 跳跃规则、Cloudflare Tunnel `/ready` 与孤儿锁、WARP 双引擎状态及 SSH `StrictModes` 权限，支持 `--fix` 自动修复并复验、`--json` 输出机器可读报告。
   - **`nftables` 持久化、Hysteria2 跳跃自愈与 `xm ssh` 防锁死中心**：独立于 `iptables` 持久化 `nftables` 入站放行规则（`xray-nft-ports.service` 重启/重载不丢端口）；实时核验内核 NAT 跳跃规则并在重载冲刷后自动自愈，提供 `xm hy2 test` 本地真 QUIC 握手自检；`xm ssh` 集成 OpenSSH `StrictModes` 目录/公钥权限自动修复、云镜像 `Please login as...` 占位公钥识别与 `$SUDO_USER` 无钥防锁死保护。
4. **多源高可用协议栈探测、路由规则命中模拟器 (`xm route test`) 与一键场景预设 (`xm route preset`)**：
   - 多探测源（Cloudflare + `icanhazip` + `ipify` + 内核全局单播路由兜底）精准识别纯 IPv4 / 纯 IPv6 / 双栈主机，防止单一探测 IP 被阻断导致误判；内置 `warp-ipv6-out` (`ForceIPv6`)、`warp-v6v4-out` (`ForceIPv6v4`)、`warp-ipv4-out` (`ForceIPv4`) 三套策略出口。
   - 支持 **`xm route test <域名|IP|URL>`** 按 `.routing.rules` 从上到下逐条模拟域名、精确 IPv4/IPv6 CIDR、端口、协议与 `domainStrategy` 二次解析命中序号及最终出站；支持 **`xm route preset`** 一键应用 `ai`（AI 全家桶）、`streaming`（国际流媒体）、`anti-bt`（屏蔽 BT 防版权投诉）、`cn-direct`（大陆直连）、`global-warp`（全局 WARP 隐藏源站 IP）或 `default`（恢复默认）。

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

* **标准 VPS 模式（全套原生组件，全发行版自适应 WARP 引擎）**：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) all
  ```
  > 支持非交互附加参数：`--warp-mode <auto|wg|client>`（强制或自适应选择内置用户态 WireGuard / 官方守护进程）、`--warp-license <WARP+密钥>`、`--warp-endpoint <HOST:PORT>`、`--cf-proto <auto|http2|quic|default>`、`--cf-ip-version <auto|4|6>`、`--cf-cdn <host[:port],...>`，以及环境变量 `CERT_PATH` / `KEY_PATH`。

* **一键保持当前参数重装升级**：
  ```bash
  xm reinstall -y
  ```
  > 全程免交互保留现有运行模式、UUID、自定义端口与路径、SSL 证书、CF 隧道协议与优选地址列表、WARP 引擎模式 (`wg`/`client`) 与接入点/许可证、Hysteria2、TLS ECH 与自定义路由。

* **跨机迁移 / 导出完整明文带参重装命令**：
  ```bash
  xm migrate
  ```
  > 在原机器执行 `xm migrate`（支持 `--keep-cert` / `--rebench-cf` / `--no-routing` / `--no-warp-license` / `--oneline` / `--raw`），完整导出 UUID、端口与路径、TLS ECH 密钥对、Hysteria2 完整参数、Cloudflare Tunnel 参数、WARP 引擎模式 (`--warp-mode`) / 接入点 (`--warp-endpoint`) / 许可证 (`--warp-license`) 以及纯净自定义分流规则（`--routing-b64`），目标机执行时自动适配纯 IPv4 / 纯 IPv6 / 双栈环境。

---

## 快捷管理命令

> 💡 所有管理功能已统一整合进 **`xm`** 控制台与命令行（`xm 1` ~ `xm 25` 及快捷体检键 `d`）；所有命令及子命令均支持免提权 `--help` 查看用法。原 `warp` 命令作为兼容软链接保留（`warp test --ai` 等价于 `xm warp test --ai`）。

### 1. Xray 统一管理器 (`xm`)

| 命令 | 说明 |
| :--- | :--- |
| `xm` / `xm --help` | 打开带 **`<50ms` 实时健康状态栏** 的交互式管理控制台菜单（支持 `xm 1` ~ `xm 25` / `d` 快捷调用；`--help` 免提权查看完整帮助） |
| `xm doctor [--fix] [--json]` (`xm 25` / `xm check`) | **全栈 8 项健康体检与一键自愈**：扫描 BBR/QUIC 缓冲、Xray 配置与服务存活、`geosite`/`geoip` 完整性、SSL/短期 IP 证书有效性与匹配、`nftables` 持久化与 Hy2 实时内核 NAT 跳跃规则、Cloudflare Tunnel `/ready` 与孤儿锁、WARP 双引擎凭据与状态及 SSH `StrictModes` 权限；`--fix` 自动修复并复验，`--json` 输出结构化 JSON |
| `xm info` / `xm 1` | 查看当前所有活跃节点详情与 `vless://` / `hysteria2://` 分享链接 |
| `xm sub [base64\|raw] [--no-ech]` / `xm 22` | 一键导出当前全部活跃节点的合并 Base64 订阅串或原始链接列表（附带 `--no-ech` 可剥离 `&ech=` 参数兼容第三方内核客户端） |
| `xm start` / `xm stop` / `xm status` | 启动、停止服务或查看运行状态（启动/重启时自动检测并自愈被冲刷的 Hysteria2 跳跃 NAT 规则） |
| `xm restart` / `xm reload` | 安全校验配置并重启服务（`xm reload` 仅无损重载 Xray，不中断 Cloudflare Tunnel） |
| `xm log [xray\|tunnel]` | 实时查看 Xray 或 Cloudflare 隧道日志（`Ctrl+C` 安全返回） |
| `xm loglevel <级别>` | 一键切换 Xray 日志级别（`error` / `warning` / `info` / `debug`） |
| `xm uuid [UUID]` | 更换或自定义 36 位 UUID 并自动同步入站路径 |
| `xm tunnel` / `xm 8` | Cloudflare Tunnel 全功能管理：`enable\|disable`、`status`（实时 HA 连接数/边缘机房/QUIC RTT）、`proto [auto\|http2\|quic\|default]`（ABBA 双轮测速择优）、`cdn`（自定义/实测优选地址）、`ip-version [auto\|4\|6]`、`restart`、`log`、`update-core` |
| `xm hy2` / `xm 20` | Hysteria2 QUIC 节点管理：`enable\|disable`、`cc` (`standard\|conservative\|aggressive\|reno\|brutal UP/DOWN`)、`hop <on\|off\|20000-20999\|heal>`（实时核验内核 NAT 规则防假绿灯，联动持久化 `nftables` 放行）、**`xm hy2 test [--fix]`**（构建匹配沙箱配置执行本地真 QUIC 握手与跳跃自检） |
| `xm ech` / `xm 21` | TLS ECH (加密 SNI) 独立三开关（`direct` / `hy2` / `cdn`）、密钥轮换 `rotate` 与 `test` 双栈握手 + DoH Type65 自检 |
| `xm cert` / `xm 14` | SSL 证书管理：`status` 查看、`issue` 申请/更换并应用、`renew` 强制续期 |
| `xm bbr` / `xm 12` | 开启 TCP BBR + fq 并写入 `/etc/sysctl.d/99-xray-tune.conf`（16MB UDP/TCP 缓冲区、`tcp_fastopen=3`、`tcp_notsent_lowat=131072`） |
| `xm ssh` / `xm 18` | **SSH 端口、密钥与防锁死安全中心**：交互式子菜单及 CLI `status`、`port [PORT]`（仅改端口）、`<PORT> [--yes]`（改端口+仅密钥加固）、`key list\|add [PUBKEY] [--user USER]\|gen`、`password <on\|off>`、`fix-perms [--check]`（自动检测修复 `StrictModes` 主目录 `go-w` / `.ssh 0700` / `authorized_keys 0600`，过滤云镜像受限占位公钥，并持久化 `nftables` 放行规则） |
| `xm route` / `xm 19` | **Xray 分流规则、命中模拟器与一键场景预设**：<br>• `add` / `combo` / `del [--yes]` / `move` / `strategy` / `stack`：管理 `v6v4` / `v6` / `v4` / `direct` / `block` 规则与多源协议栈自适应校准<br>• **`xm route test <域名\|IP\|URL> [--port P] [--net tcp\|udp] [--proto 协议] [--in 入站tag]`**：按真实优先级逐条模拟域名、精确 IPv4/IPv6 CIDR、端口、协议与 `domainStrategy` 二次解析命中序号 `[Rule #N] -> outboundTag`<br>• **`xm route preset [list\|ai\|streaming\|anti-bt\|cn-direct\|global-warp\|default] [--yes]`**：一键应用 AI 全家桶、流媒体解锁、屏蔽 BT 防封机、大陆直连、全局 WARP 隐藏源站 IP 或恢复出厂默认 |
| `xm update-core` / `xm update-cloudflared` | SHA256 校验升级 Xray 最新内核与 `cloudflared` 客户端 |
| `xm update-geo` / `xm geo-cron` | SHA256 校验更新 `geosite.dat` / `geoip.dat`（日志超 1MB 自动轮转裁剪）及定时自动更新管理（默认每日 `23:00`） |
| `xm update-script` / `xm 16` | 在线热更新 `xm` 主入口与模块化组件 |
| `xm reinstall [-y]` / `xm 17` | 保持全部现有参数与证书无损重建配置结构 |
| `xm migrate [选项]` / `xm 23` | 导出完整明文跨机迁移/重装命令 |
| `xm test` / `xm 11` | 校验 `/etc/xray/config.json` 语法正确性 |
| `xm uninstall` / `xm 24` | 彻底卸载服务、持久化防火墙规则与组件（默认保留证书防限频，安全保留外部非托管 `cloudflared`） |

### 2. 集成双引擎 WARP 子命令 (`xm warp` / `xm 15` / 兼容 `warp`)

| 命令 | 说明 |
| :--- | :--- |
| `xm warp` | 打开交互式双引擎 WARP 管理中心菜单 |
| `xm warp status` / `info` | 查看当前活跃引擎（`[内置WG]` vs `[warp-cli]`）、账户类型（Free / WARP+）、Endpoint 与分流规则 |
| `xm warp mode [wg\|client\|status]` | **在 Xray 内置用户态 WireGuard (`wg`，跨发行版免守护进程省 ~100MB 内存) 与官方 `warp-svc` (`client`) 间双向无损切换** |
| `xm warp license <KEY>` | 一键绑定 Cloudflare WARP+ 许可证密钥并热刷新设备配额与凭据（`wg` 与 `client` 双引擎通用） |
| `xm warp endpoint [auto\|<HOST:PORT>] [--apply]` | 切换或**并发自动扫描优选最低延迟 WARP Endpoint**（覆盖 IPv4/IPv6 官方多网段及 `2408/500/1701/4500` 多端口，一键突破 UDP 2408 阻断） |
| `xm warp test [--ai] [端口]` | 严格校验双栈 `warp=on\|plus` 连通性；附带 **`--ai`** 并行实测 **ChatGPT/OpenAI、Claude、Gemini、Netflix、YouTube** 解锁矩阵 |
| `xm warp register` / `unregister` | 重新注册刷新 WARP 设备凭据（解锁受限时可一键换新 IP 凭据）或注销设备 |
| `xm warp start` / `stop` / `restart` | 启动、断开或重启 WARP 连接 |
| `xm warp port <端口>` | （`client` 模式）修改本地 WARP SOCKS5 端口并同步 Xray 配置 |
| `xm warp autostart <on\|off>` | （`client` 模式）开关开机自连服务 |
| `xm warp logs [行数]` / `update` | （`client` 模式）查看 `warp-svc` 日志或无 GUI 白名单精简升级 `cloudflare-warp` |

---

## 节点链接用途对照

* **🌐 优选节点：【VLESS - XHTTP - CDN / Cloudflare Tunnel 优选节点】(隧道模式默认 / 原生模式节点 1 & 可选节点 4)**
  * 连接地址：隧道节点可通过 `xm 8` (`xm tunnel cdn`) 自定义单个或多个 Cloudflare 优选 IP/优选域名与官方 HTTPS 端口（如 `443/2053/2083/2087/2096/8443`，支持 IPv6 自动方括号封装与 `xm sub` 多节点展开）。
  * 特点：源站隐藏在 Cloudflare 后面，防墙、救砖、晚高峰优化；**节点 4 (CF Tunnel 优选)** 由 `cloudflared -> HTTP://127.0.0.1:8080` 免证书纯内网回源，无需暴露公网入站端口。若使用 Clash.Meta (Mihomo) / sing-box 等不支持 Xray `domain+DoH` 动态 ECH 语法的客户端，可使用 `xm sub --no-ech` 导出或执行 `xm ech cdn off`。
* **🛡️ 直连节点：【VLESS - XHTTP - TCP 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 443)
  * 特点：直接连 VPS TCP 端口，无 CDN 中转延迟损耗，默认开启服务端 TLS ECH 加密 SNI。
* **🚀 极速节点：【VLESS - XHTTP - H3 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 8443/udp)
  * 特点：基于 QUIC/UDP，跨国高丢包网络（如移动宽带）下抗丢包体验出色。
* **⚡ 附加节点：【Hysteria2 - UDP 加速】(原生 VPS 模式可选，`xm hy2`)**
  * 连接地址：你的真实域名/IP (默认 `18443/udp` + `20000-20999/udp` 自动端口跳跃 `&mport=`)
  * 特点：原生集成 Xray Hysteria2 入站，默认锁定 `BBR (standard)` 防测速断流，支持独立 TLS ECH、Salamander UDP 混淆、`nftables` 持久化放行与 `xm hy2 test` 本地握手自检，并共享全部 WARP AI / `xm route` 分流规则。

---

## 版本归档标签 (Git Archive Tags)

本项目关键架构里程碑均在远端仓库保留不可变 Annotated Git 标签，便于在本地 Git 仓库随时审阅、对比或按指定归档标签部署：

| 归档标签 | 版本里程碑主题 |
| :--- | :--- |
| `archive/iter-0-baseline` | 初始双模式基准版（VLESS-XHTTP + Cloudflare Tunnel H2/H3 ABBA 优选 + TLS ECH + Hysteria2） |
| `archive/iter-2` | 防火墙 `nftables` 独立持久化、Hysteria2 跳跃规则实时核验自愈 + `xm hy2 test`、防锁死 `xm ssh` 密钥与 `StrictModes` 中心 |
| `archive/iter-3` | 跨全发行版双引擎 WARP (`xm warp mode [wg\|client]`)、WARP+ 许可绑定、并发 Endpoint 优选、`xm warp test --ai` 与多源双栈探测 |
| `archive/iter-5` | 全栈健康体检与一键自愈 (`xm doctor [--fix] [--json]`)、路由命中模拟器与一键预设 (`xm route test`/`preset`)、`<50ms` 实时健康仪表盘 |

```bash
# 获取全部远端归档标签并查看里程碑说明
git fetch --tags origin
git tag -n1 "archive/iter-*"

# 检出任意历史归档标签进行审阅、测试或部署
git checkout archive/iter-3
```

---

## 项目目录结构

```text
xray-xhttp-warp/
├── LICENSE                            # MIT 开源许可证
├── README.md                          # 项目说明文档
├── install.sh                         # 主安装向导脚本（支持 --warp-mode / --warp-license 等非交互参数）
├── scripts/
│   ├── common.sh                      # 公共安装函数库（多源双栈探测、内置 WG 注册、nftables 持久化等）
│   ├── install_cert.sh                # 集成官方 acme.sh 证书申请、安装与自动续期脚本
│   ├── install_tunnel.sh              # 容器/NAT穿透模式自动化安装脚本
│   ├── install_warp.sh                # 跨发行版双引擎 WARP 自适应安装脚本（warp-svc + 内置用户态 WireGuard 回退）
│   ├── install_xray.sh                # Xray 原生双节点 + 双引擎 WARP 三模式出口分流主装机脚本
│   ├── xm_ctl.sh                      # /usr/local/bin/xm 轻量主入口（自动加载 /usr/local/lib/xm 子模块）
│   └── xm/                            # xm 模块化功能组件库
│       ├── core.sh                    # 基础元数据、分享链接/订阅输出、Xray 启停与日志管理
│       ├── tunnel.sh                  # Cloudflare Tunnel 生命周期、ABBA 协议测速与优选地址管理
│       ├── hy2.sh                     # Hysteria2 QUIC 入站、内核跳跃规则实时核验/自愈与 xm hy2 test 握手自检
│       ├── ech.sh                     # TLS ECH 密钥对、优选配置与双栈握手 + DoH Type65 测试
│       ├── geo_core.sh                # Xray 内核升级、GeoSite/GeoIP 规则库（含日志轮转）与定时更新
│       ├── route.sh                   # 分流路由引擎、命中模拟器 (test)、场景预设 (preset) 与多源协议栈自适应
│       ├── warp.sh                    # 双引擎 WARP 切换 (wg/client)、WARP+ 绑定、Endpoint 并发优选与 AI 解锁探测
│       ├── system.sh                  # 全栈体检自愈 (doctor)、BBR、热更新、无损重装、迁移导出与 SSL 证书
│       └── ssh.sh                     # 防火墙持久化放行 (ufw/firewalld/iptables/nftables) 与 SSH 密钥/StrictModes 安全中心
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
