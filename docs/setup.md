[返回首页](../README.md) · [命令速查](commands.md)

# 安装与配置

有公网入站端口时选[原生模式](#原生模式)。只有出站网络时选[隧道模式](#隧道模式)。两种模式都能用 `xm route` 管理分流。

## 原生模式

客户端直接连接 VPS 上的 Xray。全套安装包含证书配置、网络参数优化、WARP 和 Xray，也可以附加 Cloudflare Tunnel。

1. 准备能运行 Bash 和 curl 的 Linux 主机。以普通用户登录时，脚本会调用 `sudo`。不要把 `sudo` 直接放在 `bash <(...)` 前面，提权时可能丢失脚本文件描述符。
2. 根据需要准备域名证书或 IP 证书。已有证书可通过 `CERT_PATH` 和 `KEY_PATH` 指定证书与私钥路径，否则按向导申请。HTTP-01 验证需要公网可达的 `80/tcp`。域名证书也可以使用 DNS API 验证。
3. 执行下面的安装命令。装好后运行 `xm info` 查看实际监听端口，并在云安全组放行需要的直连端口。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) all
```

### 节点和端口

| 入站 | 新装时的行为 | 端口冲突时 |
| --- | --- | --- |
| XHTTP TCP | 默认 `443/tcp` | 按安装提示选择空闲端口 |
| XHTTP H3 | XHTTP TCP 使用 443 且 UDP 可用时，优先 `443/udp` | 先尝试 `8443/udp`，再检查其他候选端口 |
| Vision | 默认 `9443/tcp`，与 XHTTP 共用 UUID 和证书 | 默认端口被占用时跳过。显式指定的端口冲突时中止安装 |
| Hysteria2 | 可选，通常为 `18443/udp` | 必须与 H3 使用不同的 UDP 端口 |

TCP 和 UDP 可以共用同一个端口号。若开启 Hysteria2 端口跳跃，另需放行 `xm hy2 hop status` 显示的 UDP 范围，默认是 `20000–20999`。

使用域名证书时，`xm info` 还可能列出 XHTTP CDN 优选链接。使用前需确认域名已配置 CDN 回源。裸 IP 证书会跳过这条链接。下方的 Tunnel 走独立隧道，两者的回源方式不同。

## 隧道模式

客户端连接 Cloudflare，服务器上的 `cloudflared` 通过已建立的隧道接收请求，再转给本地 Xray。纯隧道模式无需在 VPS 上申请公网 TLS 证书，也不创建 Vision、H3 或 Hysteria2 直连节点。

1. 在 Cloudflare 中创建 Tunnel，保存 Token，绑定对外访问的域名。
2. 将该域名的回源服务设成 **HTTP**，地址填 `127.0.0.1:8080`。本地回源保持 HTTP/2 关闭。若改用其他本地端口，两端必须一致。
3. 执行安装命令，按提示输入域名、Token 和回源端口。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) tunnel
```

运行 `xm tunnel status` 检查连接，用 `xm info` 获取链接。如果出现 502，先确认回源地址使用 `127.0.0.1`。`localhost` 可能解析为 IPv6，而 Xray 只在 IPv4 回环地址监听。

`xm tunnel proto` 控制 `cloudflared` 与 Cloudflare 边缘之间的连接协议。切换它不需要把本地回源改成 HTTPS。

## 安装参数

把参数加在模式名后面。例如，下面的命令在原生模式下把 Vision 改为 `19443/tcp`。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) all --vision-port 19443
```

| 需求 | 参数 |
| --- | --- |
| 修改 XHTTP 端口 | `--port-xc 443`、`--port-h3 8443` |
| 不安装 Vision | `--no-vision` |
| 同时启用 Hysteria2 | `--hy2`，可加 `--hy2-port 18443` 或 `--hy2-no-hop` |
| 关闭直连 ECH | `--ech-direct off` |
| 选择 WARP 引擎 | `--warp-mode auto`、`--warp-mode wg` 或 `--warp-mode client` |
| 修改隧道本地端口 | `--cf-port 18080`，同时修改 Cloudflare 回源地址 |
| 选择隧道传输协议 | `--cf-proto auto`、`--cf-proto http2` 或 `--cf-proto quic` |
| 指定隧道边缘连接的 IP 版本 | `--cf-ip-version 4` 或 `--cf-ip-version 6` |

部分参数会启用迁移模式。为现有部署保留配置时，优先使用 `xm reinstall`。查看当前版本的完整参数和取值说明：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main/install.sh) --help
```

## ECH 与客户端兼容性

原生新装使用域名证书时，直连节点默认启用 ECH。Vision 默认跟随 XHTTP TCP，可在 `xm 13` 选择 `2` 单独管理，Hysteria2 独立管理。裸 IP 证书不附带 ECH 参数。优选节点的 ECH 开关只影响导出的客户端参数。

- `xm ech status` 查看各组设置。链接含 `ech=` 表示已导出客户端配置，实际握手还取决于客户端支持。
- `xm ech test --vision-only` 在服务器上检查 Vision 的 ECH 握手、普通 TLS 兼容性和错误密钥拒绝。若缺少明确的 TLS 拒绝记录，结果会显示“无法确认”。
- `xm sub raw --no-ech` 仅对本次导出移除 ECH 参数，不改服务器配置。
- `xm ech rotate direct` 会更换直连密钥。使用此操作后需重新导入相关链接或刷新订阅。只需补齐旧 Vision 节点的密钥时，先查看 `xm doctor` 的诊断结果。

## WARP 与分流

Tunnel 负责接收客户端请求，WARP 负责让匹配规则的出站流量经 Cloudflare 转发。用 `xm route test example.com` 模拟规则匹配，用 `xm warp test` 检查实际出口。

| 引擎 | 如何工作 | 何时选择 |
| --- | --- | --- |
| `wg` | Xray 内置用户态 WireGuard | 无 systemd 的全套安装默认使用，也适合容器 |
| `masque` | Xray 内置 MASQUE，优先 H2，支持 H3 | 已有 WARP 出站，想免守护进程使用 MASQUE，安装后切换 |
| `client` | 官方 `warp-svc` 提供本地 SOCKS5，默认 `127.0.0.1:40000` | 已有官方客户端或需要用 `warp-cli` 管理 |

切换引擎、修改路由和设置定时检测的命令见[网络与分流](commands.md#网络与分流)。
