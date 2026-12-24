# ADR 0041: Piped Input for Commands in Windows Sandboxes

- **Status:** Accepted (2026-12-24)

## Context

[ADR 0040](0040-sandbox-command-input.md) streams input to commands in Linux sandboxes. In a Windows sandbox `visor` could only warn that the command did not get its input: `GuestExec` takes the input as one piece, before the command starts.

## Decision

- `ExecReq` may carry an `input_id`. `visor-agent` then keeps the command's input open and asks for frames with `ExecInputWant`: 16 at the start, then one more for each frame that the command has taken. The Mac answers with `ExecInput` frames, the last one marked `eof`.
- The Windows bridge turns these into the `input` events and `stdin` frames of ADR 0040, so the command line is the same for both kinds of sandbox.
- The agent's read loop only puts frames in a queue. One task per command writes them, so a command that does not read holds up only itself.
- When the client or the connection to the Mac goes away, the command gets the end of its input.
- An older agent ignores `input_id` and never asks. `visor` then warns, as before.
- A Windows command that ran into the limit of 5 minutes now says so and gives exit code 124, and output that was cut off at 3 MiB is reported. Before, both were silent.
- Building needs Xo 0.66.2: with 0.66.1 the agent uses about 40% of a CPU while a command runs (gotcha `windows-agent-used-a-whole-cpu`).

## Consequences

- The template needs the new agent: `visor vm update-agent VM`, then a clean `visor vm stop VM`.
- Measured on 2026-12-24 with a Windows 11 sandbox: 50 MB with the right checksum in 1.75 s, five commands at once with the right checksum each. While a command ignores its input, three other commands take 0.18 s together and the agent uses 1% of a CPU.
- The output of a Windows command still comes as text, in one piece, at most 3 MiB. Binary output does not survive. Changed in [ADR 0042](0042-windows-sandbox-command-output.md).

## Alternatives

- `PtyStdin`, which exists for terminal sessions: a terminal changes binary data, and it has no way to slow the sender down.
- Sending the frames through the VM's control server: one connection per request and one reply line, so nothing could ask for more.
