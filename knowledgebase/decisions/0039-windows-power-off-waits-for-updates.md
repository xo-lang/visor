# ADR 0039: A Windows Power-Off Is a Real Shutdown and Waits for Updates

- **Status:** Accepted (2026-12-23); changes point 1 of [ADR 0033](0033-power-off-pause-and-snapshot-consistency.md) for Windows guests

## Context

`visor vm stop` pressed the ACPI power button and cut the power after 120 s. In a Windows 11 guest on its default settings that did two wrong things (gotcha [windows-stop-hibernates-and-agent-gone](../gotchas/windows-stop-hibernates-and-agent-gone.md)):

- The button is set to "Sleep", which hibernates in a VM: the next start brings the old session back.
- A real shutdown installs waiting updates first. That took about 10 minutes in one guest and 30 in another, so the cut could come in the middle.

## Decision

The policy is one pure type, `PowerOff` in `vmm/power_off.xo`; the VM loop does what its `step` returns.

1. **The agent is asked first** (`shutdown /s`, a real shutdown). The power button follows only when the agent still answers 40 s later, or when no agent is connected. The menu's Shut Down asks the agent first too.
2. **After the default grace (120 s) a Windows guest that still works keeps its power.** It counts as working while no agent answers pings (the agent lives in the user's session, so one that answers means that Windows is not shutting down; an open connection does not say that) and its system disk finished a request in the last 5 minutes. The longest wait is 2 hours. While it waits, the power button is pressed every 2 minutes (added 2026-12-24): a guest that installs updates ignores it (15 presses during a 31 minute update, which completed), and one that called its shutdown off goes off with it.
3. **A `grace_ms` in the request is kept:** the power is cut then in any case. `ForceOff` and `vm stop --force` cut it at once.
4. `visor vm stop` waits until the VM is off and says after about 2 minutes why it can take long.

## Consequences

- A Windows guest without an agent that ignores its button, and keeps using its disk, runs for up to 2 hours after `vm stop`. `--force` ends it.
- A guest whose agent answers and that does not shut down (a program refuses) is cut after 120 s, as before.
- Windows can call a shutdown off, because a program refuses to close. An agent from before v0.3.83 has quit by then, so the guest looks like one that installs updates. v0.3.83 waited up to 2 hours for it; the button hibernates it after 2 minutes, with the session and the open program kept.
- Linux guests and sandboxes are unchanged.

## Alternatives

- A longer fixed grace: 30 minutes were needed once, and a guest that is really stuck would hold every caller that long.
- Turn off hibernation or change the button in the guest: that changes the user's Windows, and does not help with updates.
