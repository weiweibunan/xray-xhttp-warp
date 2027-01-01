# xray-xhttp-warp

在 Linux VPS 或容器上部署 Xray，用 `xm` 管理节点、订阅、证书和 WARP 分流。

[安装与配置](docs/setup.md) · [全部 26 项命令](docs/commands.md) · [架构拓扑图](#架构拓扑图) · [故障排查](#故障排查) · [更新与迁移](#更新与迁移)

## 快速安装

在服务器的 Bash 终端运行安装向导。需要 root 权限或可用的 `sudo`，脚本会自动提权。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh)
```

| 你的环境 | 向导选项 | 安装前准备 |
| --- | --- | --- |
| 有公网入站端口的 VPS | **1 · 原生安装** | 准备域名或 IP 证书，可在向导中申请 |
| 没有公网入站端口的容器或 NAT VPS | **2 · Cloudflare Tunnel** | 准备隧道 Token 和域名，[设置本地回源](docs/setup.md#隧道模式) |
| 已安装，想保留参数重装 | **3 · 保留参数重装** | 仅更新管理脚本时直接运行 `xm update-script` |

安装后可用 `xm warp mode` 在 WireGuard、原生 MASQUE 和官方客户端之间切换。[MASQUE 设置与出口测试](docs/commands.md#warp-常用操作)

原生模式也可以加装 Tunnel。全套安装会配置 WARP 和系统网络参数。需要指定端口或跳过 Vision 时，见[安装参数](docs/setup.md#安装参数)。

## 获取节点

安装完成后输入 `xm` 打开菜单，或直接运行下面的命令。

```bash
xm info          # 查看节点链接
xm sub base64    # 导出可复制的 Base64 订阅内容
xm sub raw       # 逐行输出节点链接
```

**链接和订阅包含连接凭据。** 分享截图或日志前请遮住 UUID、密码和完整链接。

| 节点 | 什么时候选 | 常用端口 |
| --- | --- | --- |
| VLESS + TCP + TLS + Vision | 原生新装默认启用，可先试这个直连节点 | `9443/tcp` |
| VLESS + XHTTP TCP | 使用 XHTTP 直连 | `443/tcp` |
| VLESS + XHTTP H3 | 客户端支持 HTTP/3 且 UDP 可用 | 优先 `443/udp` |
| Hysteria2 | 需要额外的 UDP 节点时，用 `xm hy2` 开启 | `18443/udp` |
| XHTTP CDN 优选 | 使用已配置 CDN 回源的域名 | 通常为 `443/tcp` |
| Cloudflare Tunnel | 通过隧道访问，纯隧道模式仅提供此类节点 | 本地 `127.0.0.1:8080` |

直连端口需要在云安全组放行，以 `xm info` 显示的实际端口为准。隧道回源端口无需对公网开放。

## 架构拓扑图

<details>
<summary>原生 VPS 模式 · 直连、CDN 与 WARP 分流</summary>

```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"])

    subgraph CDN["Cloudflare CDN 边缘"]
        CFEdge["Cloudflare Anycast 节点 (HTTPS)"]
    end

    subgraph VPS["VPS 服务端"]
        Vision["vision-in (TCP + TLS + Vision，默认 9443)"]
        In443["xhttp-cdn-443-in (TCP 443，HTTP/2 或 HTTP/1.1)"]
        InH3["xhttp-h3-in (QUIC/UDP 443，冲突回退 8443)"]
        InHy2["hysteria2-in (可选 QUIC + UDP 端口跳跃)"]

        Router{"Xray 路由分流 (AsIs)"}

        OutDirect["freedom (直连)"]
        OutBlock["freedom firewall (拦截 geoip:private)"]
        OutWarpV6V4["freedom (ForceIPv6v4 IPv6 优先，回退 IPv4)"]
        WarpEngine["内置 WireGuard / MASQUE 或官方客户端 SOCKS5"]
    end

    TargetDirect["常规国际网站 (原生 VPS 速度)"]
    TargetAI["OpenAI / Gemini (IPv6 优先，自动回退 IPv4)"]

    Client -->|Vision 直连| Vision
    Client -->|XHTTP 直连| In443
    Client -->|CDN 优选| CFEdge -->|HTTPS 回源| In443
    Client -->|HTTP/3 直连| InH3
    Client -->|Hy2 可选端口跳跃| InHy2

    Vision --> Router
    In443 --> Router
    InH3 --> Router
    InHy2 --> Router

    Router -->|私网/回环 IP| OutBlock
    Router -->|常规流量| OutDirect --> TargetDirect
    Router -->|geosite:openai / geosite:google-deepmind| OutWarpV6V4

    OutWarpV6V4 -->|dialerProxy| WarpEngine
    WarpEngine -->|Cloudflare WARP IPv6 优先出口| TargetAI
```

</details>

<details>
<summary>容器 / NAT 模式 · Cloudflare Tunnel 与 WireGuard 分流</summary>

```mermaid
flowchart TD
    Client(["客户端 (v2rayN / Clash.Meta / Karing)"]) -->|CF 优选 IP:443| CFEdge["Cloudflare Anycast 边缘 (自动 TLS)"]
    CFEdge -->|Argo 双向隧道| CFTunnel["cloudflared (主动出站连接)"]
    CFTunnel -->|HTTP 127.0.0.1:8080| Inbound["Xray (xhttp-tunnel-in)"]

    Inbound --> Router{"Xray 路由分流 (AsIs)"}
    Router -->|私网/回环 IP| OutBlock["freedom firewall (拦截 geoip:private)"]
    Router -->|常规流量| OutDirect["freedom (容器直连出站)"] --> TargetDirect["国际互联网络"]
    Router -->|geosite:openai / geosite:google-deepmind| OutWarp["内置 WireGuard / MASQUE（IPv6 优先，回退 IPv4）"] --> TargetAI["Cloudflare WARP IPv6 优先出口 (OpenAI / Gemini)"]
```

</details>

## 故障排查

| 遇到的问题 | 先做什么 |
| --- | --- |
| 节点连不上 | 用 `xm status` 看服务状态，`xm test` 检查配置，`xm log` 查看日志 |
| 找不到 Vision | 用 `xm vision status` 检查。新装时若 9443 已占用，脚本会跳过 Vision |
| 客户端无法导入 ECH 参数 | 用 `xm sub base64 --no-ech` 导出兼容订阅。该订阅不含 ECH 配置 |
| 隧道返回 502 | 用 `xm tunnel status` 核对回源端口，再看 `xm log tunnel` |
| 分流结果不符合预期 | 用 `xm route test example.com` 查看规则命中，再用 `xm warp test` 检查出口 |

运行 `xm doctor` 查看综合体检结果。确认需要修改的项目后，再使用 `xm doctor --fix` 自动修复。

## 更新与迁移

| 操作 | 命令 |
| --- | --- |
| 更新 `xm` 管理脚本与模块 | `xm update-script` |
| 更新 Xray 内核 | `xm update-core` |
| 保留现有参数重装 | `xm reinstall` |
| 导出跨机迁移命令，输出含明文密钥 | `xm migrate` |

**卸载前注意**　`xm uninstall` 默认同时移除 WARP 客户端及注册信息。需要保留 WARP 时使用 `xm uninstall --keep-warp`。详见[卸载范围](docs/commands.md#卸载)。

---

[安装与配置](docs/setup.md) · [命令速查](docs/commands.md) · [历史版本](https://github.com/weiweibunan/xray-xhttp-warp/tags) · [MIT 许可证](LICENSE)
