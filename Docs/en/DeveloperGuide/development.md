# Development and Validation

[简体中文](../../DeveloperGuide/development.md) | English

## Environment and Build

Requires macOS 15+, Xcode, Swift 6, `swiftformat`, and `swiftlint`. The only scheme is `CodexBar`, containing the app, `CodexBarHelper`, and the hostless Swift Testing target `CodexBarTests`. Run `bash Scripts/test-local.sh` for the isolated unit tests.

```bash
xcodebuild -project CodexBar.xcodeproj -scheme CodexBar -destination 'generic/platform=macOS' build
swiftformat .
swiftlint
```

`.swiftformat` configures Swift 6 and 4-space indentation. `swiftlint` checks only `CodexBar/`, excluding `Shared/`, `CodexBarHelper/`, and `Scripts/`.

Check `git status --short` before editing. With existing uncommitted work, format only Swift files touched by the change, or check with `swiftformat --lint . --cache ignore`. `swiftlint --no-cache` avoids cache writes.

Daily builds do not need Developer ID or notarization credentials. See [AGENTS.md](../../../AGENTS.md) for writing, Git, and compatibility rules.

## Implementation Entry Points

| Feature | Main location | Implementation guide |
| --- | --- | --- |
| Shared app-server and Automatic Reset | `Services/CodexStatus` and corresponding Settings | [app-server Data Flow](app-server.md) |
| Historical Hook statistics | `CodexHookSettings`, `WorkflowService`, aggregate models | [Hook Collection and Aggregation](hook-and-aggregation.md) |
| Live tasks and protection | `SharedCodexCollector.py`, `RemoteActivityController` and `CodexActivityMonitor` | [Live Task Monitoring](activity-monitor.md) |
| Sleep prevention and system wakes | `KeepAliveController`, `AutoResetWakeScheduler`, helper | [Sleep Prevention](sleep-prevention.md) |
| Notifications and sound | `CodexNotificationService`, notification Settings | [Notifications](notifications.md) |
| Sync | `UsageCollectorClient` and local maintenance | [Multi-device statistics](sync.md) |
| Menus, windows, hot keys | `Controllers` and corresponding views | [UI and Lifecycle](ui-and-lifecycle.md) |

`CodexBarAppDelegate` assembles long-lived objects. Add state to its existing owner where possible; views consume snapshots and emit action intents. See [Architecture](architecture.md) for source entry points.

## Change Review

Changes to persisted keys, schemas, identity computation, minimum OS versions, or version coexistence require explaining the impact and compatibility options, then waiting for the user’s choice. Review [Data and Privacy Boundaries](data-and-privacy.md) before adding networking, log fields.

Changes to aggregation algorithms, output semantics, or deduplication increment `WorkflowMaintenanceState.currentAggregationSchema` and rebuild from retained raw JSONL instead of adding field-level historical migrations.

For asynchronous changes, check cancellation, commit eligibility, and generation. Cross-process files still need `flock`; actors protect only one process. `@Published` subscriptions use the closure’s new value rather than rereading old state during `willSet`.

## Validation Workflow

1. Review the change scope and preserve existing work
2. Format and run `swiftlint`
3. Build the app and helper
4. Manually verify affected normal, failure, and recovery flows
5. Review documentation and run `git diff --check`

For build failures, find the first actual `error:`. Check Debug/Release identity for signing or entitlement errors, and both targets plus `Shared` for helper protocol changes. Compilation and static checks do not cover window focus, system authorization, or hardware power behavior.

Documentation-only changes run format checks, lint, and build, plus relative-link and bilingual-content checks.

### Manual Scenarios

| Change area | Key scenarios |
| --- | --- |
| Menus and windows | Rapid toggles, reopen during fade-out, popover/fallback, displays and Spaces, settings/log focus, notification clicks and hot keys |
| Hook and aggregation | Preserve handlers, minimum version, concurrent append, partial/corrupt lines, replacement/truncation, full rebuild |
| Live tasks | Bootstrap without replayed alerts, approval waits, late terminals, anonymous tasks, wake read-barrier failure and recovery |
| Notifications | Authorization denial/recovery, threshold crossing, cycle deduplication, withdrawal after progress, missing sounds |
| Proxy | First configuration, enable/disable, disable invalid data, delete corrupt records, cancel tests, rapid actions and failure rollback |
| Sync | Probe and HTTPS aggregation, offline recovery, and local rebuilds |
| Power and helper | First approval, running/waiting transitions, low battery, duration limit, external sleep sources, abnormal exit and restart |
| Automatic Reset wakes | Replace schedules, disable/exit cleanup, connection loss, helper restart, clear before unregistering, fresh reads when due |

Helper changes also require checking executable and plist placement inside the app, signatures, and registration fingerprints. Each feature guide lists more detailed state-transition scenarios.

Record the build, initial settings, action sequence, actual results, and relevant logs so validation can be reproduced.

### Performance Validation

View CPU, memory, wakeups, disk activity, and the recording environment in the [Upstream Performance Report](https://codexbar.zabrian.app/performance). Results apply to the build and workload recorded in the report.

For collection, report generation, and baseline comparisons, see the [performance tool guide (Chinese)](../../../Scripts/performance/README.md).

## Debug and Release

| Configuration | App bundle ID | Helper bundle ID |
| --- | --- | --- |
| Debug | `io.github.yatotm.codexbar.debug` | `io.github.yatotm.codexbar.debug.helper` |
| Release | `io.github.yatotm.codexbar` | `io.github.yatotm.codexbar.helper` |

Preferences and system approval are isolated by identity; Hook data and Activity Protection files are shared. Identify the running app, helper, and installed Hook executable path when debugging.

## Logs

Release system logs:

```bash
/usr/bin/log stream --predicate 'subsystem == "io.github.yatotm.codexbar"' --style compact
```

Debug uses `io.github.yatotm.codexbar.debug`; the helper subsystem uses its corresponding bundle ID.

The app’s Logs window retains the latest 500 app-server interactions. JSON preview formatting and layout run in the background; canceled previews cannot commit stale content.

| Problem | Inspect |
| --- | --- |
| Quota did not refresh | Handshake, method, retry, stale |
| Hook not working | Configuration, version, trust, completeness |
| Task did not finish | Reader generation, rollout reconciliation, source health |
| Missing sync data | Zone, fetch, upload, replacement, prune stages |
| Missing notification | Authorization, kind, duplicate, obsolete |
| Sleep prevention inactive | Block reason, helper registration, XPC generation, source |
| Automatic Reset did not run | Target, threshold, retry window, wake schedule |

Logs use `LogTrigger`, `LogDuration`, and `LogFields.joined` for stages, classifications, counts, and elapsed time. See [Data and Privacy Boundaries](data-and-privacy.md) for request-content and identity restrictions.

## Release and Cleanup Scripts

| Script | Purpose |
| --- | --- |
| `Scripts/build.sh` | Release archive, Developer ID export, notarization, stapling, and Gatekeeper checks |
| `Scripts/dmg.sh` | Package a DMG |
| `Scripts/appcast.sh` | Sign updates and generate the appcast |
| `Scripts/cleanup.swift` | Unregister helpers after all CodexBar instances exit; `--check` checks only, and `--debug` or `--release` limits scope |

Release scripts require signing and notarization credentials and are not daily validation tools. The version comes from [`Version.xcconfig`](../../../Config/Version.xcconfig).

Helper cleanup cancels and verifies an empty system wake schedule before unregistering; failure stops cleanup. See [Sleep Prevention](sleep-prevention.md).

## Fork integration

Use bash Scripts/build-local.sh for the independent Debug build and bash Scripts/verify-usage-center.sh for regression checks. Release workflow configuration and migration instructions are in the [fork release guide](../../DeveloperGuide/releasing.md). Manually verify all provider transitions, close/reopen, expansion, and side-panel cleanup. Ad-hoc builds cannot validate signed Helper operation.

## Issue notifications

The Issue notification workflow sends new issues and comments from other users to Bark, excluding pull requests and events from the configured owner. Set the `BARK_TOKEN` repository secret to the device key. Optional secrets are `BARK_SERVER_URL` (defaults to `https://api.day.app`) and `BARK_ICON_URL`. `SELF_LOGIN` is an optional repository variable for the ignored account. Missing credentials skip delivery. The title and issue link are sent over HTTPS POST; device keys are not printed or placed in URLs. No Mac background service is involved.

Shared-protocol tests use `python3 -B -m unittest discover -s Tests -p 'test_shared_codex_collector.py'`; isolated Helper tests use `bash Scripts/test-helper.sh`. Tests must not invoke real models, change system power or consume actual reset credits.
