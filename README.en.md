<div align="center">

<img src="Images/icon.png" width="128" alt="CodexBar">

# CodexBar

**Codex and Claude Code usage in your macOS menu bar**

[简体中文](README.md) | English

[![macOS](https://img.shields.io/badge/macOS-15.0+-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Release](https://img.shields.io/github/v/release/yatotm/CodexBar?color=1F6FEB)](https://github.com/yatotm/CodexBar/releases)
[![Downloads](https://img.shields.io/github/downloads/yatotm/CodexBar/total?color=2EA043)](https://github.com/yatotm/CodexBar/releases)
[![License](https://img.shields.io/github/license/yatotm/CodexBar?color=8957E5)](LICENSE)

[Features](#features) | [Installation](#installation) | [Quick Start](#quick-start) | [Documentation](#documentation) | [Privacy](#privacy) | [Runtime Architecture](Docs/en/DeveloperGuide/architecture.md)

<img src="Images/preview-en.gif" width="640" alt="CodexBar preview">

</div>

---

CodexBar is a macOS 15+ menu bar app for Codex quotas and task status, plus Codex and Claude Code usage across local and remote machines.

> This is an independently maintained fork of [bob-zebedy/CodexBar](https://github.com/bob-zebedy/CodexBar). The original provides the native menu bar interface, Codex quotas, and task tracking. This fork adds Claude Code, multi-machine usage, and subscription value estimates. Upstream changes are reviewed and adapted; downloads, updates, and issue reports use this repository.

## Features

Codex account polling supports 1, 2, 3, 5, or 10-minute intervals and follows the existing sleep gate. Device collection and value estimates keep their own schedules.

### Account and rate limits at a glance

- View your current Codex account and plan
- See every rate-limit window, its remaining allowance, and reset time
- Check available credits and banked resets
- Automatically use banked resets from 15 minutes to 6 hours before they expire, with a default lead time of 30 minutes; CodexBar can wake your Mac at the scheduled time and revalidate availability before use
- Show the remaining Codex 7d allowance beside the menu bar icon

### Understand your Codex usage

- Track total tokens, your highest daily usage, and usage streaks
- See your longest task duration
- Review 30 weeks of daily token usage in a heatmap
- Combine the shared service and device logs for daily and weekly activity metrics while retaining existing Hook history

### Keep track of active tasks

- Menu bar status dots distinguish running tasks, tasks awaiting a reply, and recently completed tasks
- The main panel shows the task, project, model, reasoning effort, elapsed time, and recorded tokens; available stages, plan progress, and subagent status add detail
- Task Center brings concurrent, recently completed, and recently terminated tasks together
- Receive alerts for completed tasks, approval requests, and stalled tasks
- Optional task glow covers local and remote Codex and Claude, with configurable colors, speed, brightness, and end duration

### Let long-running tasks finish

- Keep the Mac awake manually or while local Codex, Claude Code or Gemini (agy) tasks run, even with the lid closed
- Optionally stay awake while waiting for approval or keep the display awake as well
- Set a keep-awake time limit, low-battery protection, and stalled task protection
- Restore macOS power management when sleep prevention ends, without explicitly putting the Mac to sleep

### Fit naturally into macOS

- Runs as a menu bar app without taking up space in the Dock
- Supports a global keyboard shortcut, launch at login, and automatic updates
- Provides Simplified Chinese and English interfaces
- Reuses the official shared Codex service on each machine, including its connection and proxy configuration
- Shows official Codex service status; checks pause while the panel is hidden or the Mac sleeps

### Multi-machine usage and subscription estimates

- Switch between All, Codex, and Claude while keeping the original menu bar interface
- Aggregate local and probe logs, with daily charts and model, input/output, and cache breakdowns
- Install the [Windows probe](Docs/UserGuide/usage-center.md#windows-单向探针) from PowerShell to sync usage logs, including Codex sessions in the ChatGPT desktop app, at sign-in and every minute thereafter
- Use optional Linux timers or a Docker/HTTPS collector; VPS collection continues while the Mac sleeps
- Read existing Claude quota caches without sending additional Anthropic requests
- Pause network refreshes during system sleep or when the lid is closed without a working external or virtual display
- Estimate subscription value from official analytics, falling back to account-matched device logs when daily data is delayed; handle early resets and plan changes

The new Usage Center currently uses Chinese. See the [usage guide](Docs/UserGuide/usage-center.md) and [Linux collector guide](Collector/README.md) for setup and data boundaries. Estimates are not billing statements.

## Installation

### Download

Download the app from [GitHub Releases](https://github.com/yatotm/CodexBar/releases/latest), extract it, and move it to Applications. Install `CodexBar.app` manually once; follow the [migration guide](Docs/UserGuide/migration.md) to copy existing data. Subsequent versions use independent `fork-v*` tags and their own Sparkle feed.

> Releases are universal development-signed builds without Apple notarization. If macOS blocks the first launch, use Open Anyway in System Settings > Privacy & Security. Sleep prevention and automatic resets require background approval when first enabled. iCloud has been removed.

### Build from source

```bash
git clone https://github.com/yatotm/CodexBar.git
cd CodexBar
bash Scripts/build-local.sh
```

## Requirements

- macOS 15.0 or later
- [Codex CLI](https://github.com/openai/codex) installed and signed in, with shared service version `0.162.0` or later
- Remote Codex live collection has the same requirement; Claude continues using local logs and passive Hooks
- Log collection requires Python 3.9 or later, with no extra packages
- Claude quotas require matching records in local client caches

## Quick Start

1. Launch CodexBar and find its icon in the menu bar
2. Left-click the icon to view your account, rate limits, and token usage
3. Right-click or Control-click the icon to open Settings, Logs, or the Quit menu
4. Local Codex connects automatically. Add remote probes in Usage Center and select devices on the same subscription for valuation

The default global shortcut is `⌘⇧W`. You can record a different shortcut or disable it in Settings.

## Documentation

| Document | Contents |
| --- | --- |
| [User Guide](Docs/en/UserGuide/README.md) | Installation, main panel, live tasks, notifications, sleep prevention, sync, settings, and troubleshooting |
| [Developer Guide](Docs/en/DeveloperGuide/README.md) | Architecture, data flows, core state machines, storage, privacy boundaries, and development validation |
| [Documentation Index](Docs/en/README.md) | Complete documentation index |

## Privacy

Each machine processes shared-service activity and logs locally, retaining existing Hook history. iCloud has been removed; configured probe and HTTPS sources transfer filtered statistics. Account data uses the official shared Codex service; update checks use this fork’s Sparkle feed. Public OpenAI status checks send no account credentials. Claude collection makes no Anthropic requests.

See [Data, Sync, and Privacy](Docs/en/UserGuide/sync-data-privacy.md) for complete details about data access, local storage, and network boundaries.

## Feedback

Report bugs, request features, or ask questions through [GitHub Issues](https://github.com/yatotm/CodexBar/issues).

## Acknowledgements

Thanks to the author and contributors of [bob-zebedy/CodexBar](https://github.com/bob-zebedy/CodexBar) for the original project and its ongoing maintenance.

This project recognizes and supports the [LINUX DO](https://linux.do/) community. Thank you for providing a place to share open-source projects and exchange technical knowledge.

## License

[GNU General Public License v3.0](LICENSE)
