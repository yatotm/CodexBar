本次更新改进了 Claude 多设备额度同步，并修复 Claude 和 Gemini（agy）五小时窗口到期后仍显示空进度条的问题。

## Claude 额度与多设备同步

- 直接读取 Claude Code 状态栏提供的额度，不读取 Claude 登录凭据，也不额外请求 Anthropic。旧版 CC Line 的联网缓存不再参与计算
- 分别保留五小时和七天窗口的用量、采样时间与截止时间。旧终端反复重绘时不会刷新采样时间，确认同周清零后排除清零前的读数
- 可将同一订阅的额度同步给其他机器上的 CC Line。该功能默认关闭，启用后由 CodexBar 和探针通过自建中枢交换额度，CC Line 仅读取本机文件。附加配置目录不参与同步

## 五小时窗口到期

- Claude 和 Gemini（agy）的五小时窗口到期后，菜单和控制中心显示剩余 `100%`，重置时间显示 `—`。下次收到有效响应时，直接采用实际用量和新截止时间
- 从未收到有效读数时显示 `--`。没有设备获得新响应时，刷新状态栏不会查到新的消费

## 更新说明

如使用 CC Line，请单独更新至 [`@yatotm/ccline` 的离线版本](https://www.npmjs.com/package/@yatotm/ccline)。仅升级 CodexBar 不会替换旧版 CC Line。需要跨设备显示时，请先更新中枢，再将相关设备的探针更新至 `2.5.3`，并在使用同一订阅的各端设置 `codexbar_sync = true` 或使用 `ccline --codexbar`。详见 [多设备使用说明](https://github.com/yatotm/CodexBar/blob/fork-v1.3.3/Docs/UserGuide/usage-center.md)

已有用户可在“设置 → 关于”检查更新。首次安装请下载 DMG，将 CodexBar 拖入“应用程序”。本版支持 macOS 15 及以上的 Apple 芯片和 Intel Mac，使用开发签名，未经过 Apple 公证。
