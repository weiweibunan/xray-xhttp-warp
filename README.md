# xray-xhttp-warp

> **全官方双引擎架构**：Cloudflare 官方 WARP（**`warp-svc` MASQUE 守护进程 / Xray 内置用户态 WireGuard 双引擎自由切换 + `xm warp heal`/`watchdog` 无人值守出口自愈**，跨 Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine 全发行版通用） + Xray 官方最新内核（VLESS-XHTTP `443/tcp` + `443/udp` 双栈、域名 `rejectUnknownSni` 源站隐身 + 可选 Hysteria2 端口跳跃，**全节点默认开启 TLS ECH 加密 SNI**） + WARP 三模式分流（默认 `ForceIPv6v4` IPv6 优先且兼容纯 IPv4 子域 + 严格 `ForceIPv6` 按需指定 + `ForceIPv4` 按需指定） + 全栈自愈体检中心 (`xm doctor [--deep]`) 与防锁死运维体系。
>
> 🌟 **容器 / NAT 穿透 & Alpine / OpenRC 全环境解锁**：全面适配 Alpine/OpenRC、Docker、PRoot、LXC、NAT VPS 等**无 Systemd 或无公网入站端口**环境；无 Systemd 原生机执行 `install.sh all` 自动启用内置 WireGuard WARP 与 OpenRC 守护，无公网端口容器基于 Cloudflare Tunnel 实现免证书纯内网回源！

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
        In443["xhttp-cdn-443-in (TCP/H2/H1.1 + rejectUnknownSni)"]
        InH3["xhttp-h3-in (QUIC/UDP 443，冲突回退 8443)"]
        InHy2["hysteria2-in (可选 QUIC + UDP 端口跳跃)"]

        Router{"Xray 路由分流 (AsIs 零延迟)"}

        OutDirect["freedom (直连)"]
        OutBlock["freedom firewall (拦截 geoip:private)"]
        OutWarpV6V4["freedom (ForceIPv6v4 IPv6 优先，回退 IPv4)"]
        WarpEngine["内置用户态 WireGuard (自适应协议栈 domainStrategy) 或 socks-warp"]
    end

    TargetDirect["常规国际网站 (原生 VPS 速度)"]
    TargetAI["OpenAI / Claude / Gemini (IPv6 优先，自动回退 IPv4)"]

    Client -->|直连 或 CDN 优选| In443
    Client -->|极速抗丢包 QUIC| InH3
    Client -->|UDP 端口跳跃加速| InHy2

    In443 --> Router
    InH3 --> Router
    InHy2 --> Router

    Router -->|私网/回环 IP| OutBlock
    Router -->|常规流量| OutDirect --> TargetDirect
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarpV6V4

    OutWarpV6V4 -->|dialerProxy| WarpEngine
    WarpEngine -->|Cloudflare WARP IPv6 优先出口| TargetAI
```

### 2. 容器 / NAT 穿透模式拓扑 (Cloudflare Tunnel + WireGuard WARP 分流)
```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"]) -->|CF 优选 IP:443| CFEdge["Cloudflare Anycast 边缘 (自动 TLS)"]
    CFEdge -->|Argo 双向隧道| CFTunnel["cloudflared (主动出站连接)"]
    CFTunnel -->|HTTP 127.0.0.1:8080| Inbound["Xray (xhttp-tunnel-in)"]

    Inbound --> Router{"Xray 路由分流 (AsIs)"}
    Router -->|私网/回环 IP| OutBlock["freedom firewall (拦截 geoip:private)"]
    Router -->|常规流量| OutDirect["freedom (容器直连出站)"] --> TargetDirect["国际互联网络"]
    Router -->|geosite:openai\ngeosite:google-deepmind| OutWarp["WireGuard (noKernelTun + ForceIPv6v4)"] --> TargetAI["Cloudflare WARP IPv6 优先出口 (AI / 流媒体解锁)"]
```

---

## 项目亮点

1. **跨全发行版双引擎 WARP、协议栈自适应 WireGuard 与无人值守出口自愈 (`xm warp heal` / `watchdog`)**：
   - **双引擎无损切换 (`xm warp mode [wg|client]`) & 宿主协议栈感知**：在 **Alpine / Rocky / Alma / CentOS / Fedora**、OpenRC/无 Systemd 环境或 `<400MB` 低内存机器上自动启用 **Xray 内置用户态 WireGuard (`noKernelTun: true`)**（立省 ~100MB 内存），并按宿主机 IPv4/IPv6 栈自动注入 `streamSettings.sockopt.domainStrategy` (`ForceIPv4` / `ForceIPv6` / `ForceIPv4v6`)、`mtu: 1280` 与 `keepAlive: 25`；支持 `wg` 与 `client` 双向无损切换。
   - **自治出口自愈与 AI 脏 IP 换新 (`xm warp heal [--ai]` / `xm warp watchdog`)**：出口失联时自动并发扫描 `2408 / 500 / 1701 / 4500` Anycast 节点并故障切换至最快接入点，仍不通则自动重注册刷新凭据并保留已绑定的 WARP+ `license_key`；附带 `--ai` 自动探测 ChatGPT/Claude 是否遭遇 `403/429` 封禁并自动轮换新 WARP IP；支持 `xm warp watchdog [on|off|status]` 部署 Systemd Timer 或 Cron 定时巡检（含防抖冷却锁）。
2. **源站主动探测隐身 (`rejectUnknownSni`)、抗 DPI 流量整形、6 天短期 IP 证书无人值守续期与 Alpine/OpenRC 解锁**：
   - **同端口双栈与源站防扫隐身**：原生默认同端口监听 `443/tcp` + `443/udp` H3/QUIC（端口占用自动回退 `8443/udp`）；域名 SAN 证书自动开启 **`rejectUnknownSni: true`** 拒绝未知 SNI 扫段探测（裸 IP 证书自动关闭防误拒，换证时动态同步全 TLS 入站）及 TLS `minVersion` (`1.2`/`1.3`)；XHTTP 默认注入 `xPaddingBytes: "100-1000"`、`scStreamUpServerSecs: "20-80"` 与 `Server: nginx` 抗 DPI 指纹特征。
   - **6 天短期 IP 证书 6h 无人值守续期 & 守护进程生产级加固**：内置 `xray-cert-renew.timer`（每 6 小时巡检 + 智能 80 端口服务/Docker 容器启停钩子，绝不误停 `sshd`/`xray`/`cloudflared`）；`install.sh all` 全面支持 Alpine/OpenRC 原生部署，`xray.service` 启用 `StartLimitIntervalSec=0`、`OOMScoreAdjust=-500`、`ExecStartPre=... run -test` 及 `/var/log/xray.log` `0600` 权限 `>2MB` 自动裁剪。
   - **ABBA 双轮消偏隧道测速、无损重装与跨机迁移 (`xm tunnel` / `reinstall` / `migrate`)**：支持附加或独立 Cloudflare Tunnel（ABBA H2/H3 测速与多优选地址防 `1034/421` 校验），一键无损重装或导出完整明文跨机迁移命令。
3. **深度全栈自愈 (`xm doctor [--deep]`)、低延迟内核调优、原子更新崩溃自动回退与 RFC 9849 HPKE `xm ech test`**：
   - **内存分级缓冲、低延迟 BBR/TFO/PMTUD 与 `nf_conntrack` 防洪水调优**：按物理内存分级写入 `4MB/8MB/16MB` UDP/TCP 缓冲，启用 `tcp_slow_start_after_idle=0`、`tcp_notsent_lowat=131072`、`tcp_mtu_probing=1`、`nf_conntrack` 扩容（防 Hy2 端口跳跃满表丢包）以及 Xray 用户态 `sockopt` (`tcpFastOpen` / `tcpKeepAliveIdle=60` / `tcpNoDelay`)。
   - **全栈体检与深度自愈 (`xm doctor [--fix] [--deep] [--json]`) & `<50ms` 实时仪表盘**：主菜单顶部纯 Bash ASN.1 DER 零子进程 `<50ms` 渲染状态栏；`xm doctor` 审计内核调优、`rejectUnknownSni` 与证书 SAN 同步、ECH 密钥一致性、续期定时器、`nftables` 与 Hy2 实时 NAT 跳跃规则、Tunnel `/ready` 及 SSH `StrictModes`，`--deep` 实测真实 WARP 出口并在 `--deep --fix` 下自动触发 `xm warp heal` 修复。
   - **零宕机原子更新与密码学 ECH 校验**：`xm update-core` / `xm update-geo` 强制校验官方 `.dgst` / `.sha256sum` 摘要、同目录防 `/tmp noexec` 预检，若新内核或新规则库启动失败则**自动原子回退旧版本并恢复服务在线**；`xm ech test` 基于 RFC 9849 HPKE (`echForceQuery: "full"`) 实测正向握手 RTT、同外层 SNI 错误密钥的 TLS 拒绝日志与 DoH Type65 报文校验。
4. **多源高可用协议栈探测、路由规则命中模拟器 (`xm route test`) 与一键场景预设 (`xm route preset`)**：
   - 多探测源（Cloudflare + `icanhazip` + `ipify` + 内核全局单播路由兜底）精准识别纯 IPv4 / 纯 IPv6 / 双栈主机，防止单一探测 IP 被阻断导致误判；内置 `warp-v6v4-out` (`ForceIPv6v4`，默认用于 `geosite:openai` / `geosite:google-deepmind`，避免 `openai.com` 等纯 IPv4 域名断联)、`warp-ipv6-out` (`ForceIPv6`，按需指定)、`warp-ipv4-out` (`ForceIPv4`) 三套策略出口。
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

## 同系列：sing-box SS-2022 共存版 (`singbox/`)

在不改动现有 Xray 配置的前提下，无需 TLS 证书，自动复用本机 WARP（`127.0.0.1:40000` 或 `/etc/xray/warp-tunnel.json`）与系统 BBR，默认仅将 **OpenAI / Gemini** 分流至 WARP（IPv6 优先、无则回退 IPv4，其余直连），错开端口（`29443/tcp+udp`）部署 **Shadowsocks 2022**（`2022-blake3-aes-128-gcm`，独立命令 `sb`）。详情见 [`singbox/README.md`](singbox/README.md)。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/singbox/install.sh)
```

---

## 快捷管理命令

> **升级提醒**　菜单已按功能重新编号，命令行数字快捷方式同步调整。Vision 改为 `xm 10`，体检改为 `xm 21`，卸载改为 `xm 26`。请将旧自动化脚本中的数字替换为英文命令。

> 💡 所有管理功能已统一整合进 **`xm`** 控制台与命令行（共 26 项）；所有命令及子命令均支持免提权 `--help` 查看用法。原 `warp` 命令作为兼容软链接保留（`warp test --ai` 等价于 `xm warp test --ai`）。

### 1. Xray 统一管理器 (`xm`)

| 命令 | 说明 |
| :--- | :--- |
| `xm` / `xm --help` | 打开带 **实时健康状态栏** 的交互式管理控制台菜单（支持全部 26 项快捷调用；`--help` 免提权查看完整帮助） |
| `xm info` / `xm 1` | 查看当前所有活跃节点详情与 `vless://` / `hysteria2://` 分享链接 |
| `xm sub [base64\|raw] [--no-ech]` / `xm 2` | 一键导出当前全部活跃节点的合并 Base64 订阅串或原始链接列表（附带 `--no-ech` 可剥离 `&ech=` 参数兼容第三方内核客户端） |
| `xm uuid [UUID]` / `xm 3` | 更换或自定义 36 位 UUID 并自动同步入站路径 |
| `xm start` (4) / `xm stop` (5) / `xm status` (7) | 启动、停止服务或查看运行状态（启动/重启时自动检测并自愈被冲刷的 Hysteria2 跳跃 NAT 规则） |
| `xm restart` / `xm reload` / `xm 6` | 安全校验配置并重启服务（`xm reload` 仅无损重载 Xray，不中断 Cloudflare Tunnel） |
| `xm log [xray\|tunnel]` / `xm 8` | 实时查看 Xray 或 Cloudflare 隧道日志（`Ctrl+C` 安全返回） |
| `xm loglevel <级别>` / `xm 9` | 一键切换 Xray 日志级别（`error` / `warning` / `info` / `debug`） |
| `xm ech test --vision-only` | 检查 Vision 的 ECH 握手、普通 TLS 兼容和错误密钥拒绝。域名证书下，`xm doctor --deep` 也会探测已启用的 Vision ECH。旧节点升级后用 `xm doctor --fix` 将 Vision 与 TCP 密钥同步。体检保留已有的独立 H3 和 Hy2 密钥，裸 IP 证书跳过 ECH 修复。直连开关及轮换同时作用于 XHTTP 和 Vision，轮换后需重新导入链接或刷新订阅。裸 IP 证书和 `xm sub --no-ech` 不附带 ECH。 |
| `xm vision` / `xm 10` | 原生新装默认启用 Vision（`9443/tcp`），域名证书下默认继承直连 ECH。默认端口冲突时提示并跳过，可用 `--vision-port 19443` 改端口或用 `--no-vision` 跳过安装。显式指定的端口冲突时中止。管理 VLESS + TCP (RAW) + TLS 1.3 + Vision 直连节点。用 `xm vision enable 9443` 启用或改端口，`status` 查看配置，`link` 导出链接，`disable` 关闭。沿用原生直连节点的证书、UUID、ECH 与分流，独立监听 TCP，默认 9443。请在云安全组放行该端口。变更会重启正在运行的 Xray。链接加入 `xm info` 和 `xm sub`，不经过 HTTP CDN，纯隧道模式不支持。 |
| `xm hy2` / `xm 11` | Hysteria2 QUIC 节点管理：`enable\|disable`、`cc` (`standard\|conservative\|aggressive\|reno\|brutal UP/DOWN`)、`hop <on\|off\|20000-20999\|heal>`（实时核验内核 NAT 规则防假绿灯，联动持久化 `nftables` 放行）、**`xm hy2 test [--fix]`**（构建匹配沙箱配置执行本地真 QUIC 握手与跳跃自检） |
| `xm tunnel` / `xm 12` | Cloudflare Tunnel 全功能管理：`enable\|disable`、`status`（实时 HA 连接数/边缘机房/QUIC RTT）、`proto [auto\|http2\|quic\|default]`（ABBA 双轮测速择优）、`cdn`（自定义/实测优选地址）、`ip-version [auto\|4\|6]`、`restart`、`log`、`update-core` |
| `xm ech` / `xm 13` | TLS ECH (加密 SNI) 独立三开关（`direct` / `hy2` / `cdn`）、密钥轮换 `rotate` 与 **`xm ech test [--build-only <文件>]`** RFC 9849 HPKE (`echForceQuery: "full"`) 正向 RTT、错误密钥握手和 DoH Type65 自检。收到任何 HTTP 响应均判为错误密钥测试失败，超时且无 TLS 拒绝记录时显示“无法确认”。批量操作逐项报告结果，部分失败时返回非零状态，已成功的操作保留。 |
| `xm warp` / `xm 14` | 管理 WARP 引擎、连接状态与出口，详见下方子命令表。 |
| `xm route` / `xm 15` | **Xray 分流规则、命中模拟器与一键场景预设**：<br>• `add` / `combo` / `del [--yes]` / `move` / `strategy` / `stack`：管理 `v6v4` / `v6` / `v4` / `direct` / `block` 规则与多源协议栈自适应校准<br>• **`xm route test <域名\|IP\|URL> [--port P] [--net tcp\|udp] [--proto 协议] [--in 入站tag]`**：按真实优先级逐条模拟域名、精确 IPv4/IPv6 CIDR、端口、协议与 `domainStrategy` 二次解析命中序号 `[Rule #N] -> outboundTag`<br>• **`xm route preset [list\|ai\|streaming\|anti-bt\|cn-direct\|global-warp\|default] [--yes]`**：一键应用 AI 全家桶、流媒体解锁、屏蔽 BT 防封机、大陆直连、全局 WARP 隐藏源站 IP 或恢复出厂默认 |
| `xm geo` (16) / `xm update-geo` / `xm geo-cron` | `.sha256sum` 校验原子更新 `geosite.dat` / `geoip.dat`（校验或重载失败自动回退旧库，日志超限自动裁剪）及定时自动更新管理 |
| `xm bbr` / `xm 17` | 开启 TCP BBR + fq 并写入 `/etc/sysctl.d/99-xray-tune.conf`（内存分级 `4MB/8MB/16MB` 缓冲、`tcp_fastopen=3`、`tcp_slow_start_after_idle=0`、`tcp_notsent_lowat=131072`、`tcp_mtu_probing=1` 与 `nf_conntrack` 调优） |
| `xm cert` / `xm 18` | SSL 与 6 天短期裸 IP 证书管理：`status` 查看、`issue` 申请/更换（动态同步全入站 `rejectUnknownSni`）、`renew` 强制续期及 6 小时 `xray-cert-renew.timer`/Cron 无人值守续期 |
| `xm ssh` / `xm 19` | **SSH 端口、密钥与防锁死安全中心**：交互式子菜单及 CLI `status`、`port [PORT]`（仅改端口）、`<PORT> [--yes]`（改端口+仅密钥加固）、`key list\|add [PUBKEY] [--user USER]\|gen`、`password <on\|off>`、`fix-perms [--check]`（自动检测修复 `StrictModes` 主目录 `go-w` / `.ssh 0700` / `authorized_keys 0600`，过滤云镜像受限占位公钥，并持久化 `nftables` 放行规则） |
| `xm test` / `xm 20` | 校验 `/etc/xray/config.json` 语法正确性 |
| `xm doctor [--fix] [--deep] [--json]` (`xm 21` / `xm check`) | **全栈健康体检、深度出口探测与一键自愈**：扫描低延迟 BBR/缓冲/`nf_conntrack`、Xray 配置与存活、`geosite`/`geoip`、SSL/6 天短期 IP 证书续期定时器与 `rejectUnknownSni` 同步、ECH 密钥一致性、`nftables` 与 Hy2 跳跃 NAT、Tunnel `/ready`、WARP 双引擎及 SSH `StrictModes`；**`--deep`** 实测端到端 WARP 出口（`--deep --fix` 自动联动 `xm warp heal` 自愈），`--json` 输出机器可读报告 |
| `xm update-core` / `xm update-cloudflared` / `xm 22` | `.dgst` / SHA256 严格摘要校验升级 Xray 6 架构内核与 `cloudflared`（同目录防 `/tmp noexec` 预检，启动异常自动原子回退旧内核并恢复在线） |
| `xm update-script` / `xm 23` | 默认从同一份 GitHub 源码包更新主入口和模块，按目标版本的模块清单校验。替换失败时自动恢复已改动的模块，成功后清除临时备份。 |
| `xm reinstall [-y]` / `xm 24` | 保持全部现有参数与证书无损重建配置结构 |
| `xm migrate [选项]` / `xm 25` | 导出明文跨机迁移/重装命令。未启用 Vision 时导出 `--no-vision`，已启用的 Vision 会带上 `--vision --vision-port <端口>`，目标机遇到 TCP 端口冲突时会中止。 |
| `xm uninstall` / `xm 26` | 卸载 Xray 和本项目管理的隧道组件。默认同时清理系统 WARP 客户端和注册信息，`--yes` 也一样。其他服务共用 WARP 时请用 `xm uninstall --keep-warp`。默认保留证书和 acme.sh，`--purge-cert` 仅删除项目证书文件。 |

### 2. 集成双引擎 WARP 子命令 (`xm warp` / `xm 14` / 兼容 `warp`)

| 命令 | 说明 |
| :--- | :--- |
| `xm warp` | 打开交互式双引擎 WARP 管理中心菜单 |
| `xm warp status` / `info` | 查看当前活跃引擎（`[内置WG]` vs `[warp-cli]`）、账户类型（Free / WARP+）、Endpoint 与分流规则 |
| `xm warp mode [wg\|client\|status]` | **在 Xray 内置用户态 WireGuard (`wg`，跨发行版免守护进程省 ~100MB 内存) 与官方 `warp-svc` (`client`) 间双向无损切换** |
| `xm warp license <KEY>` | 一键绑定 Cloudflare WARP+ 许可证密钥并热刷新设备配额与凭据（`wg` 与 `client` 双引擎通用） |
| `xm warp endpoint [auto\|<HOST:PORT>] [--apply]` | 切换或**并发自动扫描优选最低延迟 WARP Endpoint**（覆盖 IPv4/IPv6 官方多网段及 `2408/500/1701/4500` 多端口，一键突破 UDP 2408 阻断） |
| `xm warp test [--ai] [端口]` | 严格校验双栈 `warp=on\|plus` 连通性；附带 **`--ai`** 并行实测 **ChatGPT/OpenAI、Claude、Gemini、Netflix、YouTube** 解锁矩阵 |
| `xm warp heal [--ai] [--quiet]` | **WARP 出口自治自愈**：检测失联时自动并发优选切换 `2408/500/1701/4500` 最快 Endpoint 或重注册新凭据（自动继承已绑定 WARP+ `license_key`）；`--ai` 遇 ChatGPT/Claude `403/429` 封禁自动换新 WARP IP |
| `xm warp watchdog [on\|off\|status] [--ai] [--interval 5..120]` | **无人值守 WARP 巡检看门狗**：一键配置 Systemd `xray-warp-watchdog.timer`（默认 15 分钟）或非 Systemd Cron 定时后台执行 `xm warp heal --quiet [--ai]` |
| `xm warp register` / `unregister` | 重新注册刷新 WARP 设备凭据（解锁受限时可一键换新 IP 凭据）或注销设备 |
| `xm warp start` / `stop` / `restart` | 启动、断开或重启 WARP 连接 |
| `xm warp port <端口>` | （`client` 模式）修改本地 WARP SOCKS5 端口并同步 Xray 配置 |
| `xm warp autostart <on\|off>` | （`client` 模式）开关开机自连服务 |
| `xm warp logs [行数]` / `update` | （`client` 模式）查看 `warp-svc` 日志或无 GUI 白名单精简升级 `cloudflare-warp` |

---

## 节点链接用途对照

* **🌐 优选节点：【VLESS - XHTTP - CDN / Cloudflare Tunnel 优选节点】(隧道模式默认 / 原生模式节点 1 & 可选节点 4)**
  * 连接地址：隧道节点可通过 `xm 12` (`xm tunnel cdn`) 自定义单个或多个 Cloudflare 优选 IP/优选域名与官方 HTTPS 端口（如 `443/2053/2083/2087/2096/8443`，支持 IPv6 自动方括号封装与 `xm sub` 多节点展开）。
  * 特点：源站隐藏在 Cloudflare 后面，防墙、救砖、晚高峰优化；**节点 4 (CF Tunnel 优选)** 由 `cloudflared -> HTTP://127.0.0.1:8080` 免证书纯内网回源，无需暴露公网入站端口。若使用 Clash.Meta (Mihomo) / sing-box 等不支持 Xray `domain+DoH` 动态 ECH 语法的客户端，可使用 `xm sub --no-ech` 导出或执行 `xm ech cdn off`。
* **🛡️ 直连节点：【VLESS - XHTTP - TCP 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 443)
  * 特点：直接连 VPS TCP 端口，无 CDN 中转延迟损耗，默认开启服务端 TLS ECH 加密 SNI。
* **🚀 极速节点：【VLESS - XHTTP - H3 直连】(仅原生 VPS 模式)**
  * 连接地址：你的真实域名/IP (默认 `443/udp`，占用时自动回退 `8443/udp`)
  * 特点：基于 QUIC/UDP，跨国高丢包网络（如移动宽带）下抗丢包体验出色，域名证书下自动启用 `rejectUnknownSni: true` 源站隐身。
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
| `archive/iter-6` | 内存分级缓冲、低延迟 BBR/TFO/PMTUD 与 `nf_conntrack` 防洪水内核调优及全栈用户态 `sockopt` (`tcpFastOpen`/`tcpKeepAliveIdle`/`tcpNoDelay`) |
| `archive/iter-7` | 域名 SAN 感知 `rejectUnknownSni` 源站防扫隐身、TLS `minVersion`、XHTTP 抗 DPI 填充/流控参数与默认 `443/udp` 同端口 H3 部署 |
| `archive/iter-8` | 生产级 `xray.service` 加固、Alpine/OpenRC `install.sh all` 与 `/etc/init.d/xray` 对等守护、`0600` 日志自动轮转与 `warp-proxy-autoconnect` 自愈 |
| `archive/iter-9` | 零宕机内核/规则库 `.dgst`/`.sha256sum` 原子替换与崩溃自动回退、6 天短期 IP 证书 6h 无人值守续期及 RFC 9849 HPKE 密码学 `xm ech test` |
| `archive/iter-10` | 自治 WARP 出口自愈与无人值守看门狗 (`xm warp heal [--ai]` / `watchdog`)、协议栈自适应 WireGuard `domainStrategy` 与 `xm doctor --deep` |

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
│       ├── ech.sh                     # TLS ECH 密钥对、优选配置与 RFC 9849 HPKE 密码学握手 + DoH Type65 测试
│       ├── geo_core.sh                # Xray 内核/规则库 .dgst/.sha256sum 原子升级、崩溃自动回退与定时更新
│       ├── route.sh                   # 分流路由引擎、命中模拟器 (test)、场景预设 (preset) 与多源协议栈自适应
│       ├── warp.sh                    # 双引擎 WARP (wg/client)、自治自愈 (heal/watchdog)、WARP+、Endpoint 优选与 AI 探测
│       ├── system.sh                  # 全栈体检自愈 (doctor --deep)、BBR 调优、热更新、无损重装、迁移与 6h 证书续期
│       ├── vision.sh                  # VLESS RAW + TLS + Vision 直连节点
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
