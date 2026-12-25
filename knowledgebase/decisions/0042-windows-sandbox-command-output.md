# ADR 0042: Streamed Output for Commands in Windows Sandboxes

- **Status:** Accepted (2026-12-24)

## Context

The output of a Windows command came in one piece when the command had ended: nothing to see while it ran, at most 3 MiB, and only text (`ExecResp` is JSON, so other bytes became U+FFFD). Linux sandboxes stream bytes.

## Decision

- `ExecReq` may carry an `output_id`. `visor-agent` then sends the output as `ExecOutput` frames of up to 32 KiB while the command runs, and `ExecResp` after the last one, with empty `stdout` and `stderr`.
- The window of [ADR 0038](0038-sandbox-output-window.md) applies: at most 64 frames (2 MiB) are unconfirmed. The bridge confirms them with `ExecOutputAck` in groups of 16, after writing them to the client. Without room the agent stops reading, and the command waits as on a full pipe.
- When the client is gone, or nobody waits for the frame (a restored snapshot), the Mac sends count 0. The command goes on and its output is dropped. The same happens when the connection to the Mac ends or the command's time is up.
- An older agent ignores `output_id` and answers as before. An older Visor does not send it. Output cut off at 3 MiB is then reported, with a hint to update the agent.
- `visor` ends when its own output has no reader any more (`| head`), with exit code 141.

## Consequences

- The template needs the new agent: `visor vm update-agent VM`, then a clean `visor vm stop VM`.
- Measured on 2026-12-24 with a Windows 11 sandbox: 50 MB with the right checksum in 1.2 s, five at once in 3.4 s. While a client does not read, three other commands take 0.19 s together and the agent uses under 1% of a CPU and 15 MB of memory.
- Commands still have a limit of 5 minutes. Removed in [ADR 0043](0043-windows-sandbox-commands-without-time-limit.md).
- `GuestExec` still answers in one piece, as text, with 3 MiB per stream, unless it is asked for a stream; `visor vm exec` asks for one ([ADR 0044](0044-streamed-output-of-vm-exec.md)).

## Alternatives

- Base64 in `ExecResp`: keeps bytes, but still one piece with a limit.
- `PtyData`, which exists for terminal sessions: a terminal changes the output and mixes stderr into it.
