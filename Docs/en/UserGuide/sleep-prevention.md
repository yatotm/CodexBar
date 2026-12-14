# Prevent System Sleep

[简体中文](../../UserGuide/sleep-prevention.md) | English

Follow Tasks automatically includes enabled local Codex, Claude Code and Gemini (agy) tasks, including additional directories. Existing users keep their setting. Remote tasks do not control sleep. Manual mode works independently of tasks. Both modes require an authorized power service. Ad-hoc signed builds cannot use it.

## Enable and Activate

1. In `Settings > Advanced > Prevent System Sleep`, select Manual or Follow Tasks
2. Confirm enabling sleep prevention
3. If background approval is required, click `Open System Settings` and allow CodexBar to run in the background

Sleep prevention requires CodexBar and its authorized background service to be running. Follow Tasks needs an eligible task from at least one healthy local source. Other local sources keep working if one disconnects. Low battery or the duration limit stops it; when conditions recover, task state determines whether it resumes. The keep-awake indicator in the main panel indicates that sleep prevention is active.

Anonymous tasks and tasks hidden by Stalled Task Protection do not prevent sleep.

## Closing the lid and the five-minute delay

Once the main panel shows that sleep prevention is active, you can close the lid even without an external display. CodexBar continues checking local tasks while network refreshes and remote sync pause.

After CodexBar confirms the last eligible task has ended, it keeps your Mac awake for another five minutes. A new eligible task cancels the timer. A fresh five minutes starts when the last task ends again. CodexBar then restores normal power management and macOS decides when to sleep.

If a Claude Code reply finishes while a verified background shell is still running, the timer waits for the shell and any follow-up work to finish. Stalled Task Protection still applies to long periods without progress.

An excluded approval wait, disconnection or unconfirmed task cannot start the timer. Turning the feature off, quitting, low battery and the duration limit take priority over the delay.

## Options

Click the options button beside the sleep-prevention setting:

| Option | Purpose | Default | Choices |
| --- | --- | --- | --- |
| Keep Awake While Waiting | Remain awake while waiting for your approval | Off | On or off |
| Keep Display Awake | Prevent display sleep, screen saver, and idle locking | Off | On or off |
| Keep-Awake Limit | Limit cumulative sleep prevention in one cycle | 12 hours | 1, 2, 4, 8, 12, or 24 hours; unlimited |
| Stalled Task Protection | Exclude stalled tasks from sleep prevention | 1 hour | 30 minutes; 1, 2, or 4 hours |
| Low Battery Protection | Restore sleep at low charge while on battery | Off | Off; 5%, 10%, 15%, 20%, or 25% |

Low Battery Protection is hidden on Macs without a built-in battery.

## Waiting and Display Wake

By default, only running tasks prevent sleep. The waiting option also covers blocking approval requests or questions until the time limit or a state change. Nonblocking questions and waiting for subagents remain running work.

Keep Display Awake works only while sleep prevention is active and may leave the screen unlocked after you step away.

## Keep-Awake Limit

The limit counts time spent preventing sleep, including the five-minute delay. Pauses and system sleep are excluded. A new running task or a waiting task returning to running starts a new cycle. Reaching the limit restores sleep until the next task cycle.

## Stalled Task Protection

A running task with no progress for the selected duration stops preventing sleep. New progress or a longer threshold can restore eligibility. The activity card and Task Center also hide stalled tasks from the primary Codex directory. Other local tasks remain visible.

Protection follows the main sleep-prevention switch and evaluates only non-anonymous running tasks, not tasks waiting for approval. Evaluation pauses during startup recovery, system sleep, and temporary task-data unavailability.

If notifications are enabled and authorized, CodexBar attempts an alert for stalled tasks from the primary Codex directory. Notification failure does not block protection.

## Low Battery Protection

On battery power, sleep prevention stops when charge reaches the threshold or lower. It resumes with eligible tasks after charge rises 5 percentage points above the threshold or power is connected.

For example, a 10% threshold stops sleep prevention at 10% and resumes it at 15%.

## Background Service and Other Apps

CodexBarHelper is the background service included with the app that controls system sleep. Settings provides guidance when approval is missing or the service fails; see [Troubleshooting](troubleshooting.md#codexbarhelper-cannot-be-registered).

If another app has already disabled system sleep, Settings identifies an external source. CodexBar preserves that setting when its tasks finish. If the external source stops while tasks remain, CodexBar takes over as needed.

Before a normal exit, CodexBar restores sleep state it manages and cancels Automatic Reset wake schedules. If exit does not complete, check Settings for background-service errors.

Back to the [User Guide](README.md).

## Fork behavior

The independent Helper requires fresh authorization and matching signing. Its root recovery state and scheduled-wake owner are isolated from upstream; see the [migration guide](../../UserGuide/migration.md).
