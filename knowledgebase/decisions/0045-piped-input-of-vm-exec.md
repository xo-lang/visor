# ADR 0045: Piped Input and No Time Limit for `visor vm exec`

- **Status:** Accepted (2026-12-24)

## Context

`visor vm exec` ignored its standard input without a word; only `--stdin-file` gave a command input, whole and before it started. Sandboxes pass piped input on (ADR 0040, ADR 0041). `--timeout-ms 0` meant the default limit of 5 minutes, and so did a value that is not a number.

## Decision

- `GuestExec` takes `"stdin_stream": true`. The control server gives the command an `input_id` and sends `{"kind":"input","code":N}` when the agent wants N more frames. The client answers with lines `{"op":"stdin","data_b64":...,"eof":...}` on the same connection, which ends with the reply. It works with and without `"stream": true`.
- `visor vm exec` passes its input on unless that is a terminal, also with `--json`. `--stdin-file` still sends the file with the request.
- `visor` warns when there was input and the guest did not ask for it.
- `--timeout-ms 0` means no limit for `visor vm exec`. A dead agent still ends the wait after 5 minutes (ADR 0043). A value that is not a number is an error for all `visor vm` commands.

## Consequences

- A loop such as `while read x; do visor vm exec ...; done < list` loses the rest of its list to the first command, as with `ssh`. `</dev/null` prevents that.
- A command that reads its input to the end now waits when the caller's input stays open.
- Windows guests need the agent of v0.3.86 or newer, Linux guests that of v0.3.89 or newer.

## Alternatives

- A flag for input: `visor sandbox exec` has none, and input would still be dropped without a word.
- A second connection for the input: the two would have to be matched and cleaned up.
