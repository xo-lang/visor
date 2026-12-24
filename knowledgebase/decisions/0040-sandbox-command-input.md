# ADR 0040: A Sandbox Command Gets Its Input When It Asks for It

- **Status:** Accepted (2026-12-24)

## Context

`visor sandbox exec NAME -- CMD` and `visor sandbox -- CMD` gave the command an empty input and said nothing: `echo hello | visor sandbox exec dev -- cat` printed nothing, with exit code 0. Only `--tty` read the input, and a terminal changes binary data. `AGENT_WORKFLOWS.md` promised pipes in both directions.

## Decision

- Without `--tty`, the command gets the standard input of `visor`, as with `ssh`. When that is a terminal, the command gets an empty input, as before.
- An `exec` with `stdin` keeps the command's input open. `visor-sandboxd` asks for frames with an `input` event: 16 at the start, then one more for each frame that the command has taken. The Mac sends `stdin` frames of up to 32 KiB, only when they were asked for, and marks the end with `eof`.
- So at most 512 KiB per command waits in the guest, and a command that does not read holds up only its own input. The loop in `visor-sandboxd` that serves all commands never waits for one of them.
- When the client goes away, the command gets the end of its input. It keeps running, as before.
- An older `visor-sandboxd`, or a Windows sandbox, never sends `input`. If there was input, `visor` then says on stderr that the command did not get it.

## Consequences

- A command that reads its input now waits for a pipe that stays open. In a shell loop (`while read x; do visor sandbox exec ...; done < list`) the first command can take the rest of the list. Add `< /dev/null` to the command, as with `ssh`.
- Measured on 2026-12-24 with a Debian sandbox: 50 MB into `sha256sum` in 3.4 s, five at once with the right checksum each. While a command that does not read its input has a full window, three other commands take 0.06 s together.
- Sandboxes that were started by an older Visor have to be stopped and started once.

## Alternatives

- An option as `docker exec -i`: leaving it out loses the input without a trace, which is the bug.
- Reading all input first and sending it with the request: no streaming, and all of it in memory.
- Sending without being asked: a command that does not read would fill the guest's memory, or stop the other commands.
- Windows sandboxes: `GuestExec` takes the input as one piece, so Visor would have to wait for its end before it starts any command. That needs streaming in the Windows agent. Done in [ADR 0041](0041-windows-sandbox-command-input.md).
