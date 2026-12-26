# xray-xhttp-warp Agent 协作与质量规则

## 1. 模块边界（冻结 `common.sh` 膨胀）
- 新增业务功能优先放入独立的 `scripts/xm/<module>.sh`，不要继续往 `scripts/common.sh` 堆砌非公共逻辑。
- 所有 `.sh`、`systemd/*`、`config/*.template` 必须保持 **LF** 行尾。

## 2. Xray 26.12+ 强契约
- Outbound `vless` / `socks` 统一使用扁平 `settings`（禁止 `vnext`、`servers`）。
- 阻断出口统一使用 `freedom` + `settings.firewall`（禁止 `blackhole`）。
- `wireguard` 出站的 `domainStrategy` 必须放在 `streamSettings.sockopt.domainStrategy`（禁止放在死字段 `settings.domainStrategy`）。
- `ws` / `xhttp` / `grpc` / `httpupgrade` 严禁携带 `flow: "xtls-rprx-vision"`；`wsSettings` 使用顶层 `host` 字段。

## 3. 修改与回归要求
- 每次修复真实 Bug，必须在 `tests/` 下补充对应的最小回归测试。
- 提交前必须全部通过：
  ```bash
  bash tests/test_regressions.sh
  python3 tests/verify_configs.py   # Windows 使用: py tests/verify_configs.py
  ```
- 若宣称远端一键安装脚本已生效，Push 后必须通过 `raw.githubusercontent.com` 回读确认内容与提交一致。
