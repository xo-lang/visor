# ADR 0044: Streamed Output of `visor vm exec`

- **Status:** Accepted (2026-12-24)

## Context

`visor vm exec` printed all the output of a command when it had ended, as text, and at most 3 MiB per stream. Sandboxes stream theirs since ADR 0038 and ADR 0042.

## Decision

- `GuestExec` takes `"stream": true`. The control server then sends one JSON line per piece of output, `{"kind":"stdout"|"stderr","data_b64":...}`, and the usual reply as the last line, with `stdout` and `stderr` empty.
- The control server gives the command an `output_id` and passes its frames on, with the window and the confirmations of ADR 0042 (2 MiB per command). The VM loop does not wait for a client.
- `visor vm exec` asks for a stream. `--json`, MCP and other users of the control API keep the reply in one piece.
- The Linux desktop agent streams too: it uses the same code as the Windows agent.
- A client that goes away does not stop the command. `visor vm exec ... | head` ends with exit code 141.

## Consequences

- With an agent from before v0.3.87 (Linux: before this change), or a VM that an older Visor started, the output comes at the end as before. `visor vm exec` says so when it was cut off.
- The time limit (5 minutes by default) stays. A command that waits for a slow reader uses up its time.

## Alternatives

- The sandbox RPC port for all VMs: a second port, and `guest_exec` would have to guard it too.
- A stream for every `GuestExec`: clients that read one line as the reply would break.
