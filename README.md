<div align="center">

<img src="Images/icon.png" width="128" alt="CodexBar">

# CodexBar

**在 macOS 菜单栏查看 Codex、Claude Code 与 Gemini (agy) 用量**

简体中文 | [English](README.en.md)

[![macOS](https://img.shields.io/badge/macOS-15.0+-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Release](https://img.shields.io/github/v/release/yatotm/CodexBar?color=1F6FEB)](https://github.com/yatotm/CodexBar/releases)
[![Downloads](https://img.shields.io/github/downloads/yatotm/CodexBar/total?color=2EA043)](https://github.com/yatotm/CodexBar/releases)
[![License](https://img.shields.io/github/license/yatotm/CodexBar?color=8957E5)](LICENSE)

[功能](#功能) | [安装](#安装) | [快速开始](#快速开始) | [使用文档](#使用文档) | [隐私](#隐私) | [运行架构](Docs/DeveloperGuide/architecture.md)

<img src="Images/preview-zh.gif" width="640" alt="CodexBar 预览">

</div>

---

CodexBar 是面向 macOS 15 及更高版本的菜单栏 App，集中展示 Codex、Claude Code 与 Gemini (`agy` CLI) 的额度、实时任务状态、多机器统计以及周限美元价值外推。

> 本仓库是 [bob-zebedy/CodexBar](https://github.com/bob-zebedy/CodexBar) 的独立 fork。原生菜单栏界面、Codex 额度与任务能力来自原作；本分支在此基础上增加 Claude Code、Gemini (`agy`)、通用单向探针控制台和订阅价值估算。上游更新经审核适配后引入，下载、更新与反馈使用本仓库。

## 功能

### 账户与额度一目了然

- 展示当前 Codex 账户和套餐
- 展示全部额度窗口、剩余比例和重置时间
- 展示可用积分和留存重置
- 支持自动重置，可设置在留存重置过期前 15 分钟到 6 小时执行，默认提前 30 分钟；计划到点时可唤醒 Mac，并在执行前重新确认可用状态
- 菜单栏以人物徽章显示任务状态，以圆弧显示 Codex 7d 剩余额度
- Codex 额度可按 1、2、3、5 或 10 分钟刷新，睡眠时暂停；受限状态单独标在 Codex 额度卡片

### 看见自己的 Codex 使用节奏

- 展示累计 Token、单日峰值和连续使用天数
- 展示最长任务时长
- 通过 30 周热力图切换日／周用量，查看 Codex、Claude 和多机器汇总
- 结合共享后台与设备日志查看会话、对话轮次、工具调用和子 Agent 等每日统计，保留原 Hook 历史

### 控制中心与多机器单向探针

- 托盘主弹窗支持 `全部 / Codex / Claude / Gemini` 动态标签页；若某一渠道在全部活跃节点均未启用，主弹窗自动隐藏对应标签页
- 控制中心包含 `用量统计` 与 `节点与部署` 两个工作区，支持三种部署拓扑：`仅本机模式`、`局域网 / 组网直连` 与 `自建常驻中枢`
- 外部节点采用零 Hooks 通用单向探针，控制台直接生成携带独立单写密钥的一键部署命令，无需开放入站 SSH，更换中枢地址只需重新执行命令覆盖配置
- [Windows 探针](Docs/UserGuide/usage-center.md#windows-单向探针)通过 PowerShell 安装，登录后自动同步本地用量日志，支持 ChatGPT 桌面应用中的 Codex
- 自动通过无感包装 `statusLine` 采集 Claude 与 Gemini (`agy`) 的 `5h` 和 `7d` 官方额度及实时会话状态，保留原有自定义状态栏显示
- 本机可选开启「额外主动探测」，每 15 分钟通过 `agy` 刷新 Gemini 额度，休眠时暂停

### 了解订阅额度的使用价值

- Codex 通过本机 OAuth 读取官网账号分析，官方明细延迟时由同账号设备日志兜底估算
- Claude 与 Gemini 基于跨节点去重会话日志及 `7d` 额度重置周期，按标准 API 单价（含促销期与长上下文阶梯）外推周限美元总额
- 合并同账号设备的周限观察，支持提前重置识别、离线节点提示与套餐显示

### 不错过正在发生的任务

- 菜单栏状态点区分运行中、等待回应和刚完成任务
- 主面板展示当前任务、项目、模型、推理强度、持续时间和已记录 Token；有记录时补充执行阶段、计划进度和子任务状态
- 任务中心集中查看并发任务、最近完成和最近终止记录
- 支持任务完成、等待回应和异常会话提醒
- 可选任务流光，提示本机和远程 Codex、Claude 的任务状态，可调整颜色、速度、亮度和结束时长

### 让长任务安心运行

- 手动保持唤醒，或跟随本机 Codex、Claude Code 和 Gemini（agy）任务，支持无外屏合盖运行
- 可选择等待批准期间继续保持，或同时保持屏幕常亮
- 支持最长防睡眠时间、低电量保护和异常会话保护
- 解除防睡眠后恢复 macOS 电源管理，不主动强制睡眠

### 融入 macOS 工作流

- 作为菜单栏 App 运行，不占用 Dock
- 支持全局快捷键、开机启动和自动更新
- 原主面板支持中英文，新增用量中心以中文为主
- 复用每台机器的官方 Codex 共享后台，连接与代理设置沿用 Codex
- 可查看官方 Codex 服务状态，隐藏面板或睡眠时暂停状态查询
- 系统睡眠时暂停 Mac 的周期刷新，正式唤醒后恢复；VPS 采集独立运行

## 安装

### 下载

从本仓库的 [GitHub Releases](https://github.com/yatotm/CodexBar/releases/latest) 下载应用，解压后拖入 Applications。安装包名为 `CodexBar.app`。首次切换请手动安装并按 [迁移说明](Docs/UserGuide/migration.md) 复制旧数据，之后由本分支独立更新。

> 当前 Release 是未公证的通用构建，无需自行编译。首次打开若被系统阻止，请在 `系统设置 > 隐私与安全性` 中选择 `仍要打开`。本版使用开发签名，防睡眠和自动重置需在首次开启时允许后台运行；iCloud 功能已移除。

### 从源码构建

```bash
git clone https://github.com/yatotm/CodexBar.git
cd CodexBar
bash Scripts/build-local.sh
```

构建与发布配置见 [开发者指南](Docs/DeveloperGuide/releasing.md)。

## 运行要求

- macOS 15.0 或更高版本
- 已安装并登录 [Codex CLI](https://github.com/openai/codex)，共享后台实际运行版本为 `0.162.0` 或更高版本
- SSH 设备的 Codex 实时采集采用相同版本要求；Claude 继续使用本地日志和被动 Hook
- 采集本机或远程日志需要 Python 3.9 或更高版本，无需额外 Python 包
- Claude 统计需要可读取的会话日志；5h/7d 额度取决于客户端是否留下相应记录

## 快速开始

1. 启动 CodexBar，在菜单栏找到 CodexBar 图标
2. 左键点击图标，在 `全部 / Codex / Claude` 中查看额度与热力图
3. 右键或按住 Control 点击图标打开设置、日志或退出菜单
4. 点击 `用量详情` 添加 SSH 来源；在订阅价值卡片中选择已确认同账号的设备日志来源
5. 本机 Codex 自动连接共享后台；远端 Codex 和 Claude 在来源的 `实时任务` 中接入

默认全局快捷键为 `⌘⇧W`，可在设置中重新录制或关闭。

## 使用文档

| 文档 | 内容 |
| --- | --- |
| [用户指南](Docs/UserGuide/README.md) | 安装、主面板、实时任务、通知、防睡眠、同步、全部设置和问题排查 |
| [开发者指南](Docs/DeveloperGuide/README.md) | 架构、数据链路、核心状态机、存储、隐私边界和开发验证 |
| [多机器用量中心](Docs/UserGuide/usage-center.md) | SSH、Claude 被动额度、价值估算与统计边界 |
| [Linux 采集端](Collector/README.md) | 定时任务、Docker 与 HTTPS 部署 |
| [文档导航](Docs/README.md) | 用户与开发文档总目录 |

## 隐私

会话日志在各设备解析，只同步经过筛选的统计元数据，不传输对话正文、工具参数或登录 Token。Claude 采集器不主动请求 Anthropic；Codex 账户额度和官网分析使用本机登录访问官方服务。

本 fork 已移除 iCloud，同步使用所配置的 SSH/HTTPS 来源，更新检查使用独立 Sparkle 更新源。服务状态查询仅访问 OpenAI 公开状态页，不携带账户凭据。Token、额度比例和美元估算是不同口径，普通网页 Chat 对话不计入这些统计。

完整的数据访问、本机存储和网络边界见 [数据、同步与隐私](Docs/UserGuide/sync-data-privacy.md)

## 反馈

Bug、功能建议或使用问题欢迎通过 [GitHub Issues](https://github.com/yatotm/CodexBar/issues) 反馈。

## 致谢

感谢 [bob-zebedy/CodexBar](https://github.com/bob-zebedy/CodexBar) 的原作者及贡献者提供的基础与持续维护。

本项目认可并支持 [LINUX DO](https://linux.do/) 社区，感谢社区为开源项目提供分享与交流的平台。

## 许可证

[GNU General Public License v3.0](LICENSE)
