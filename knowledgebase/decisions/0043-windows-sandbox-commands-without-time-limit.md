# ADR 0043: No Time Limit for Commands in Windows Sandboxes

- **Status:** Accepted (2026-12-24)

## Context

`visor sandbox exec` ran Windows commands through `GuestExec` with its default limit of 5 minutes, so a longer build was killed. Linux sandboxes have no limit. The limit also ended requests whose agent was dead while its connection stayed open (gotcha `dead-agent-connection-stays-open`).

## Decision

- The Windows bridge sends `timeout_ms: 0`: the agent sets no limit, and the VM loop no deadline. Agents of all versions since 0.3.71 take 0 that way.
- Such a request ends with the command, when the agent disconnects or starts again, or when the agent has sent nothing for 5 minutes. A current agent sends a heartbeat every 10 s; one that is quiet for 30 s is asked for an answer.
- Only time in which the guest can run counts as silence. A paused VM or a Mac that sleeps does not end a command.
- `GuestExec` and `visor vm exec` keep their default of 5 minutes; `timeout_ms: 0` in the control API means no limit.

## Consequences

- A command whose client was killed runs until it ends by itself, as in a Linux sandbox (ADR 0038). Before, it was stopped after 5 minutes.
- The image does not need a new agent for this.

## Alternatives

- A flag for the limit: one more thing to know, and the two kinds of sandbox would still differ.
- No check for a dead agent: the client would wait forever.
