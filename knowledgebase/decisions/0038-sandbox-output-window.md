# ADR 0038: Each Sandbox Command Has a Window for Its Output

- **Status:** Accepted (2026-12-23)

## Context

All commands of a sandbox send their output through one port (ADR 0037). The Mac kept 256 events for each client. When a client stopped reading (`visor sandbox exec NAME -- cat big | less`), its queue filled, and the guest CPU that delivered the next event waited inside the VM exit until there was room. Meanwhile no other command got an answer. If that client was then killed, nobody emptied the queue: the CPU stayed blocked, and `visor sandbox stop` waited forever for an answer from the guest.

## Decision

- The Mac sends `window: 64` with each `exec`. `visor-sandboxd` sends at most that many output events (2 MiB) that are not confirmed, and marks them with `ack`. It then stops reading from the command, which waits as it would on a full pipe.
- The Mac confirms events in groups of 16, after writing them to the client. The queue on the Mac has more room than a window, so the guest never waits inside a VM exit.
- When the client is gone, or the guest was restored from a snapshot and the command has no client, the Mac sends `ack` with count 0. The command goes on as before and its output is dropped.
- A daemon in a snapshot from before this decision sets no `ack` and is sent none. The Mac empties the queue of a client that is gone, so that such a guest does not stay blocked, and drops output that finds a full queue once a power-off was asked for.
- `visor sandbox stop` waits 3 s for the guest's answer, then cuts the power, and as the last step ends the VM process.

## Consequences

- Measured on 2026-12-23 with a Debian sandbox: with five clients that do not read, another command answers in 12 to 25 ms. In v0.3.81 it got no answer.
- A command whose client was killed still runs until it ends by itself.

## Alternatives

- An unlimited queue on the Mac: one `yes` with a stopped reader would fill the Mac's memory.
- Dropping output of slow clients: loses data without a trace.
- A port per command: ports have to be created and removed for each command, and a snapshot would have to keep them.
