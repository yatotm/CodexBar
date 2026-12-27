本版支持通过探针同步 Windows 等设备的 Codex 订阅历史，修复了自动审查记录影响估值、Claude Code 后台命令结束后仍显示运行中的问题。

## 多设备采集改用探针

- **已停用 SSH 采集。** 旧 SSH 来源保留已有历史，未安装探针的设备将停止更新。已关联探针的来源沿用原有选择和缓存
- 在“Codex 订阅区间价值 → … → 同账号设备日志来源”中，可以勾选 Windows 等设备。中枢和探针核对账号后，按需同步主目录的周限、套餐档位、请求用量和速度。API 用量和附加配置目录不参与订阅估值

## 订阅估值与任务状态

- 缺少官方日报或日报尚未报全时，即使当天有未单独定价的 `codex-auto-review` 自动审查，其他有价格的请求也能正常参与估算。详情保留审查条数。Fast 计价规则不变，官方日报补齐后以日报为准
- 修复 Claude Code 后台命令的完成通知先于启动回执到达时，已结束的命令仍显示运行中的问题。并发运行的其他命令继续独立跟踪

## 更新说明

多设备用户请先更新中枢，再将各设备的探针更新至 `2.6.1`，保留原有节点配置和密钥。首次同步需等待探针完成扫描并上报。详见 [多设备使用说明](https://github.com/yatotm/CodexBar/blob/fork-v1.3.4/Docs/UserGuide/usage-center.md) 和 [Windows 探针安装步骤](https://github.com/yatotm/CodexBar/blob/fork-v1.3.4/Docs/UserGuide/usage-center.md#windows-单向探针)

已有用户可在“设置 → 关于”检查更新。首次安装请下载 DMG，将 CodexBar 拖入“应用程序”。本版支持 macOS 15 及以上的 Apple 芯片和 Intel Mac，使用开发签名，未经过 Apple 公证。
