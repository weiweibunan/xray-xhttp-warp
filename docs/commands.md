[返回首页](../README.md) · [安装与配置](setup.md)

# xm 命令速查

输入 `xm` 打开菜单，`xm --help` 查看帮助。下表按当前菜单顺序排列。编号可能随版本调整，自动化脚本请使用英文命令。**旧版的 `xm 26` 曾经管理 Vision，现在会进入卸载流程。**

[节点](#节点与订阅) · [服务](#服务管理) · [协议](#协议与传输) · [分流](#网络与分流) · [体检](#系统与维护) · [更新](#更新与迁移) · [卸载](#卸载)

## 节点与订阅

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 1 | `xm info` | 查看节点链接、端口和连接参数 |
| 2 | `xm sub` | 导出聚合订阅。`xm sub base64` 输出编码内容，`xm sub raw` 输出逐行链接 |
| 3 | `xm uuid` | 更换 VLESS UUID。变更后重新导入受影响的节点 |

订阅内容和节点链接都含凭据。Base64 可以直接解码，请勿公开粘贴。

## 服务管理

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 4 | `xm start` | 启动服务 |
| 5 | `xm stop` | 停止服务 |
| 6 | `xm restart` | 重启服务。只需重启 Xray 时用 `xm reload` |
| 7 | `xm status` | 查看 Xray 和 Tunnel 状态 |
| 8 | `xm log` | 实时查看日志。可指定 `xm log xray` 或 `xm log tunnel` |
| 9 | `xm loglevel` | 设置日志级别，可选 `error`、`warning`、`info`、`debug` |

## 协议与传输

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 10 | `xm vision` | 管理 VLESS + TCP (RAW) + TLS + Vision |
| 11 | `xm hy2` | 管理 Hysteria2、拥塞控制和端口跳跃 |
| 12 | `xm tunnel` | 管理 Cloudflare Tunnel、域名、Token、传输协议和优选地址 |
| 13 | `xm ech` | 管理 XHTTP、Vision、Hy2 和优选节点的 ECH 设置 |

### 查看和测试

```bash
xm vision status
xm vision link
xm hy2 status
xm hy2 test
xm tunnel status
xm tunnel cdn status
xm ech status
xm ech test --vision-only
```

### 修改节点

| 操作 | 命令 |
| --- | --- |
| 启用 Vision 或更换端口 | `xm vision enable 19443`，再按实际端口调整云安全组 |
| 关闭 Vision | `xm vision disable` |
| 启用或关闭 Hy2 | `xm hy2 enable` 或 `xm hy2 disable` |
| 管理 Hy2 端口跳跃 | `xm hy2 hop status` 查看，`xm hy2 hop heal` 修复，`xm hy2 hop off` 关闭 |
| 隧道自动选择协议 | `xm tunnel proto auto` |
| 查看隧道优选地址选项 | `xm tunnel --help` |
| 管理 ECH | `xm ech --help` 查看开关、测试和密钥轮换参数 |

**单独管理 Vision ECH**　进入 `xm 13` 选 `8`。默认跟随直连 XHTTP，单独开启或关闭后不再随 XHTTP 改变。更改后请刷新订阅或重新导入 `xm vision link`。

| 操作 | 命令 |
| --- | --- |
| 独立开启或轮换密钥 | `xm ech vision on` 或 `xm ech rotate vision`，可附加 `--sni 外层域名` |
| 只关闭 Vision ECH | `xm ech vision off` |
| 恢复跟随 XHTTP | `xm ech vision follow` |
| 只测 Vision | `xm ech vision test` |

批量 ECH 操作会逐项报告结果。部分失败时，命令返回非零状态，已经成功的改动仍然保留。请先用 `xm ech status` 核对，再处理失败项，避免重复轮换其他节点的密钥。

## 网络与分流

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 14 | `xm warp` | 管理 WARP 引擎、连接和出口 |
| 15 | `xm route` | 管理分流规则、多出口和预设 |
| 16 | `xm geo` | 管理 geosite、geoip 规则库。`xm update-geo` 立即更新，`xm geo-cron status` 查看计划 |
| 17 | `xm bbr` | 检查或重新应用 BBR 和系统网络参数 |

### WARP 常用操作

| 任务 | 命令 |
| --- | --- |
| 查看引擎状态与账户信息 | `xm warp status`、`xm warp info` |
| 模拟目标域名的分流结果 | `xm route test example.com` |
| 检测出口 | `xm warp test`，加 `--ai` 检测指定在线服务 |
| 切换引擎 | `xm warp mode wg`、`xm warp mode masque` 或 `xm warp mode client` |
| 单独测试 MASQUE | `xm warp masque test h2` 或 `xm warp masque test h3`，不改当前配置 |
| 指定 MASQUE 传输 | `xm warp mode masque h2` 或 `xm warp mode masque h3` |
| 检测 WireGuard 接入点 | `xm warp endpoint auto`，确认应用时加 `--apply` |
| 尝试恢复出口连接 | `xm warp heal` |
| 管理定时自愈 | `xm warp watchdog status` 查看，把 `status` 换成 `on` 或 `off` 启停 |
| 查看其他操作 | `xm warp --help`，包含许可证、注册、端口、日志和更新 |

**首次使用原生 MASQUE**　先安装支持 MASQUE 的 Xray、jq、curl 和 OpenSSL，并确认已有 WARP 出站。运行 `xm warp mode` 选 3 注册，或将已有 usque 配置复制到 `/etc/xray/warp-masque.json` 并设为 600。也可阅读并同意 [Cloudflare 条款](https://www.cloudflare.com/application/terms/) 后运行 `xm warp masque register --accept-tos`。注册使用非官方接口，复用本地设备，不更换已有 WireGuard 密钥。

`xm warp mode masque` 先测 H2（TCP 443），失败再测 H3（UDP 443）。指定协议时仅测该协议。临时 Xray 通过本地 SOCKS 请求 Cloudflare trace，只有返回 `warp=on` 或 `warp=plus` 才会切换。切换不会停止已安装的官方客户端。

MASQUE 下 `xm warp test` 检查当前出站，`xm warp heal` 失败时验证另一种传输，均不做 AI 解锁测试。重装或导出迁移命令前先切回 wg 或 client。默认卸载删除本机 MASQUE 凭据，`--keep-warp` 可保留。

## 系统与维护

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 18 | `xm cert` | 查看证书、申请和续期。`xm cert status` 查看当前状态 |
| 19 | `xm ssh` | 管理 SSH 端口、密钥和登录方式 |
| 20 | `xm test` | 用 Xray 校验配置文件 |
| 21 | `xm doctor` | 检查服务、证书、ECH、网络和权限，别名 `xm check` |

先用 `xm doctor` 查看结果。`--deep` 增加实际网络探测，`--json` 输出机器可读结果，`--fix` 会修改配置并可能重启服务。修复 ECH 时会保留已有的独立 H3、Vision 和 Hy2 密钥。仅在跟随模式下同步 Vision 与 XHTTP TCP。裸 IP 证书跳过 ECH 修复。

修改 SSH 端口或登录方式时，保留当前会话，另开一个终端确认能正常登录后再退出。

## 更新与迁移

| 编号 | 命令 | 用途 |
| --- | --- | --- |
| 22 | `xm update-core` | 更新 Xray 内核。可用 `xm update-cloudflared` 单独更新隧道程序 |
| 23 | `xm update-script` | 只更新管理脚本和模块，保留节点配置 |
| 24 | `xm reinstall` | 保留现有部署参数，重新安装并同步配置结构 |
| 25 | `xm migrate` | 在原服务器导出带参数的安装命令 |

### 换服务器

1. 在原服务器运行 `xm migrate`。输出可能包含 UUID、ECH 服务端密钥、隧道 Token 和 WARP 许可证，按密钥保管。
2. 检查目标机的端口、证书和域名解析，再在目标机执行导出的命令。默认会进入证书申请流程。已有可复用证书时，在原机用 `xm migrate --keep-cert` 导出。
3. 在目标机运行 `xm status`、`xm test` 和 `xm info`。确认客户端能连接后再停用旧机。

按需添加 `--rebench-cf` 让目标机重新测试隧道协议，`--no-routing` 跳过自定义分流，`--no-warp-license` 排除 WARP+ 许可证。后者仍会输出其他凭据。

## 卸载

| 编号 | 命令 | 默认行为 |
| --- | --- | --- |
| 26 | `xm uninstall` | 卸载 Xray，同时清理系统 WARP 客户端和注册信息。默认保留证书及 acme.sh |

其他服务仍依赖 WARP 时，使用 `xm uninstall --keep-warp`。需要一并删除项目证书文件时才加 `--purge-cert`。
