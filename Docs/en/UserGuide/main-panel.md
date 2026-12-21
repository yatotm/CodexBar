# Main Panel and Menu Bar

[简体中文](../../UserGuide/main-panel.md) | English

## Menu Bar Icon

The menu bar uses person badges for tasks and an optional arc for the remaining Codex 7d allowance.

| Appearance | Meaning |
| --- | --- |
| Person | Idle |
| Key badge | Awaiting a reply |
| Clock badge | Running |
| Checkmark shield | Recently completed |
| Exclamation shield | Recently terminated |
| Slashed person | Account unavailable while idle |
| Quota arc | Remaining Codex 7d allowance; cached data is dimmed |

Waiting takes priority over running. When idle, the latest completion or termination appears for 10 seconds. Recent task history remains available for 10 minutes.

The icon combines Codex and Claude tasks across connected machines, independently of the panel tab. Its tooltip includes model, reasoning effort, machine, project and elapsed time. Active tasks remain visible when the local Codex account is unavailable.

## Layout Customization

Reorder and show or hide sections in `Settings > General > Main Panel Layout`, with undo and redo support. See [Settings Reference](settings.md#main-panel-layout).

## Account

- Shows the signed-in account or account type
- Identifies Enterprise, Team, Business, Pro, Plus, Edu, and Free plans
- Double-clicking the account icon refreshes account, rate-limit, and usage data immediately
- Double-clicking the email toggles blurring
- Shows `Not signed in` when no account is signed in
- Shows the minimum-version requirement when the Codex currently in use is too old
- Shows `Initialization failed` when the Codex connection cannot initialize

The About page shows connection failures. Once the account is verified, quota or usage failures fall back only to same-account cached data, shown faded with an explanation; the next refresh reconnects.

Logs supports selecting multiple methods; no selection shows all. Clearing requires confirmation and includes hidden entries, without affecting device history or usage ledgers. Logs remain bounded to 500 in-memory entries.

## Rate Limits

A fresh, explicit Codex usage restriction appears only in the Codex quota card. Missing or stale status does not create a warning or change the shared Codex/Claude task icon. Plan colors match complete names; an unfamiliar plan does not inherit another tier’s reference budget.

CodexBar shows every rate-limit group and window returned by Codex.

Each rate-limit window includes:

- A window name, such as `5h` or `7d`
- Remaining percentage
- A segmented progress bar
- The next reset time

When `Animation Effects` is enabled, each segmented progress bar fills from zero to its current remaining percentage whenever the main panel opens.

The primary rate-limit group may also show:

- Available credits or unlimited-credit status
- Available banked resets
- The expiration time for each batch of banked resets

Click `Banked Resets` to view expiration times by batch. The entry appears when the available count is greater than `0`.

## Token Usage and Heatmap

The summary area shows:

- All-time token usage
- Highest daily token usage
- Current usage streak
- Longest usage streak
- Longest task duration

The heatmap uses a 30-column by 7-row grid to show daily token usage over the last 30 weeks. Color intensity is relative to the highest value currently visible in the heatmap.

Click Daily / Weekly above the heatmap to switch modes. Daily is the default; the choice is shared across All, Codex, and Claude and persists. Weekly details aggregate UTC dates and keep collected device logs even when official daily data is missing. Session-days sum daily session counts, counting a session again on each day it appears. Missing data remains unavailable.

When `Animation Effects` is enabled, the day squares appear from the top left to the bottom right whenever the main panel opens.

Hover over a day to see its date, token count, and usage intensity.

Retained Codex Hook history, device logs, and shared-service observations provide available daily details:

- Most-used model
- Sessions
- Turns
- Subagents
- Tool calls
- Permission requests
- Context compactions

## Activity Card

Activity-card states are prioritized as awaiting a reply, running, recently completed, then recently terminated.

The card shows the following fields when available:

- Project name
- Model and reasoning effort
- Current tool or execution stage
- Running or waiting duration
- Active subagents, available plan progress, and pending replies
- Number of other concurrent tasks
- Anonymous-task icon

When sleep prevention is actively engaged, a keep-awake indicator appears on the right side of the activity card.

Tasks whose session cannot be identified show an orange anonymous icon with the tooltip `Anonymous tasks do not prevent sleep`.

The activity card’s `+N` shows the total number of other active tasks.

Click a populated activity card to open Task Center.

## Task Center

Task Center groups tasks into:

- Awaiting Reply
- Running
- Recently Completed
- Recently Terminated

Recently completed and terminated records remain for 10 minutes. Completion means a turn ended; termination means it was interrupted and does not trigger a completion notification.

Completion does not guarantee a successful result.

## Footer Status

The bottom of the main panel shows:

- Data update time
- Countdown to the next automatic refresh
- Available-update indicator

Use the update button beside the version in Settings > About. A downloaded update can install and relaunch directly; the main panel only shows its availability.

## Codex Service Status

This section shows Codex health from the public official status page, including operational, degraded, outage, maintenance, checking, and unknown states. Affected components use short labels; click the row to open the status page. It appears in All and Codex, and does not report Claude status.

Hide it in Main Panel Layout if unwanted. Requests stop while the panel is hidden or the Mac sleeps; visible checks follow the main refresh cycle and send no account credentials.

Back to the [User Guide](README.md)

## Fork behavior

The All, Codex, and Claude tabs select the menu scope. Device details start collapsed, with refresh and Usage Details still accessible. The menu selects Claude’s five-hour and weekly readings separately. It checks weekly usage against passive records from devices on the same account so an old session redraw cannot increase the displayed balance. A new week or a confirmed reset card starts a fresh count. Both providers replay quota bars when opening the menu or switching tabs. The separate Usage Center filter does not change the menu scope.


### Task tokens and detail effects

The task card shows recorded tokens from the current task and linked subagents. The task center keeps the total beside each status line. Input includes cache reads and writes; missing data stays unavailable, including Claude reasoning tokens when not reported separately. The task area keeps its simple hover outline, number transitions, and list fades. Status text no longer uses shimmer or particle effects.

Heatmap details separate activity metrics from device-log tokens. The Codex page keeps official account totals, retained Hook metrics, and collected device logs clearly labeled; these values are not added together.
