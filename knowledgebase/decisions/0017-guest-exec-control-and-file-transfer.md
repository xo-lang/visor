# ADR 0017: Guest command exec, file transfer, and readiness over the control API

**Status:** Accepted (2026-12-17). Amends the "optional host-to-guest command execution" part of [ADR 0005](0005-dual-target-xo-guest-agent-over-vsock.md).

## Context

Agents driving a VM headless through the control API (`visor vm ctl`, the MCP server) reported, ranked:

1. No way to run a command in the guest. Everything went through Win+R and `TypeText`, which the Run box truncates at about 260 characters with no error.
2. No readiness signal: callers slept and took screenshots to guess when the desktop and agent were up.
3. No way to move files: the guest reaches only 10.0.2.2:5500/5501, and `--host-forward` worked only from the CLI path.
4. Throwaway clones needed `cp -c -R`, deleting `vm.lock`, editing `config.json`, and cleanup by hand.
5. `TypeText` returned before the keys were typed.
6. Mouse commands took the 0..32767 HID scale while screenshots are in pixels.
7. `visor run --help` failed with a stack trace.
8. `visor.log` was full of ANSI escapes, and a bundle folder name that differs from the VM name could not be used with `visor run`.

The agent protocol already had `ExecReq`/`ExecResp`, but nothing on the Mac sent them, and the guest side was gated only by the agent's own `--allow-exec` flag, which the installers did not pass.

## Decision

**Exec and file transfer are gated on the Mac, per VM.**

- `config.json` gains `"guest_exec": false` (default). `visor run --allow-guest-exec` turns it on for one run. With it off, `GuestExec`, `GuestPutFile` and `GuestGetFile` fail with a message naming both switches; Stats reports `guest_exec`.
- The installers (Windows VBS launcher and Linux autostart/nohup line) start the agent with `--allow-exec`. The agent flag stays as a guest-side kill switch: an agent started without it refuses exec and transfers and says so.
- Exec runs as the signed-in desktop user (the agent's own user). After `Update-Visor-Agent.cmd` (which self-elevates) the agent runs elevated until the next sign-in; see the gotcha.

**Protocol (backward compatible, version "2").**

- New frames: `AgentHello{version, os, caps}` sent after the handshake Ping and again after every host Ping; `FileGet{id, path}`; `FileDone{id, ok, error}`.
- New optional fields (`T?`, so old peers decode them as absent): `ExecReq.cwd/env/stdin_b64/timeout_ms`, `ExecResp.timed_out/truncated`, `FileBegin.dest`.
- Caps: `exec`, `file-put`, `file-get`, or `exec-disabled`. An agent with no hello (pre-0017) may still exec but cannot transfer files.
- Exec in the agent (`guest/agentops`, shared by both agents): stdout and stderr read on separate tasks, each capped at 3 MiB (`truncated`), and on timeout the process tree is killed (`std/proctree.descendants`, then the child). Spawn errors return code 127.
- Puts write to `<dest>.visor-part` then rename; gets stream `FileBegin{purpose:"get"}` / chunks / `FileEnd`, and the host writes to a temp file next to the destination and renames. Frames for a transfer the host does not own are dropped, never applied to the Mac clipboard.

**Control API** (`vmm/control.xo`, tracked by `vmm/guest_ops.xo`):

- `WaitReady{timeout_ms?}`: completes when the agent has answered after its last connect and has sent its hello. An agent that answers but never sends a hello (pre-0017) completes after `HELLO_GRACE_MS` (2.5 s) with empty caps. While someone waits, the VM loop pings a quiet agent every second; an answering agent with no hello is pinged up to 3 times. Waits survive an agent disconnect; exec and transfers fail on one.
- `GuestExec{program, args?, cwd?, env?, stdin?, timeout_ms?}` replies `{exit_code, stdout, stderr, timed_out, truncated, duration_ms}`.
- `GuestPutFile{src, dest}` / `GuestGetFile{src, dest}`: Mac paths are absolute, guest paths must be absolute.
- `TypeText{text, wait?}`: with `wait`, the reply comes after the last key event reaches the guest. The reply counts `untypable` characters.
- `MouseMove`/`MouseClick` take `units: "px"` (screenshot pixels of the active scanout) or `"abs"` (default for the raw API, unchanged). The MCP tools default to `px`.
- `send_vm_control_cmd` waits as long as the command needs (read deadline) and reads to the newline (it was a 4 KiB single read).

**CLI and MCP.** `visor vm wait|exec|put|get|ctl|prune`; `vm exec` exits with the guest's code (124 on timeout, 127 when the program cannot start) and takes `--shell` (PowerShell on Windows, `/bin/sh -c` on Linux). MCP adds `vm_wait_ready`, `vm_exec`, `vm_put_file`, `vm_get_file` (inline content up to 8 MiB, no host paths exposed).

**Ephemeral runs.** `visor run SOURCE --ephemeral [--name N]` makes an APFS clone (`cp -c`), marks it `.visor-ephemeral`, renames the VM inside, runs it, and deletes it on exit, including on SIGINT/SIGTERM (first signal sends Shutdown to the VM's own control address; a second exits 130). `visor vm prune` (and every `--ephemeral` start) removes ephemeral bundles left by a crash. The copied `vm.lock` is harmless (flock based).

**Smaller fixes.** `visor run` parses its own flags (`vmm/runargs.xo`), so `--help`/`-h` work anywhere before `--`, `--host-forward` is repeatable and validated for GUI and headless runs, and errors print one line (`VISOR_DEBUG=1` keeps the trace). Bundles resolve by display name when no folder matches, and `vm list` notes a mismatch. Serial output to a non-TTY is passed through a stateful ANSI stripper (`VISOR_RAW_SERIAL=1` keeps the raw bytes).

## Consequences

- Verified 2026-12-17 on an ephemeral clone of the Windows 11 ARM64 VM: `vm exec` (shell, argv, cwd, env, stdin, exit codes, 3 s timeout killing a `cmd`/`ping` tree with exit 124, spawn error 127), 20 MiB put and get with matching SHA-256 (315 ms / 216 ms), 5 MB of output truncated at 3 MiB, `WaitReady` with version and caps, `TypeText` wait, pixel mouse landing exactly, `--host-forward` from the guest, all four MCP tools, and SIGINT cleanup of the clone.
- A VM whose agent predates this ADR runs exec but reports no caps and refuses transfers until its agent is updated.
- Anyone who can reach a VM's control port (127.0.0.1) can run commands in a VM started with exec enabled. This is the reason exec is opt-in per VM rather than on by default.

## Alternatives

- **Agent-side gate only (`--allow-exec`, installer leaves it off):** every user would need to edit a guest startup script; the gate belongs with the person who starts the VM.
- **Exec on by default:** any local process could drive the guest through the TCP control port.
- **File transfer through the share HTTP server (5501):** works only when a share is configured and only into the shared folder; the agent path reaches any guest path.
- **Next step, not done here:** a Unix-domain control socket with mode 0600 in the bundle, so only the owning Mac user can reach the control API, after which exec could default on for VMs the user creates.
