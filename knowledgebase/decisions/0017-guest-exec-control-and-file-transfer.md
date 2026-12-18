# ADR 0017: Guest command exec, file transfer, and readiness over the control API

**Status:** Accepted (2026-12-17), revised 2026-12-17 (old agents, `update-agent`, readiness freshness; see "Revision" below). Amends the "optional host-to-guest command execution" part of [ADR 0005](0005-dual-target-xo-guest-agent-over-vsock.md).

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

## Revision (2026-12-17, after the first headless run on v0.3.71)

Feedback from driving the base Windows VM showed four gaps:

- **Old agents ran exec silently wrong.** An agent from before this ADR sends no `AgentHello`; it ran `GuestExec` while ignoring `cwd`, `env`, `stdin` and `timeout_ms` (a 3 s timeout ran 13 s and ended "no reply"), and the oldest builds have no `--allow-exec` check at all. Now an agent that has answered but sent no hello within `HELLO_GRACE_MS` is "old", and `GuestExec`, `GuestPutFile` and `GuestGetFile` refuse it with a message pointing at `visor vm update-agent`. `GuestExec` takes `allow_old_agent: true` to run plain program+args on an old agent (cwd/env/stdin are still refused); only `update-agent` uses it. The Mac-side `guest_exec` gate applies to it too.
- **No way to update the agent from the Mac.** `visor vm update-agent VM` (`vmm/agent_update.xo`): stage this Visor's agent build in the guest temp folder (`GuestPutFile` on current agents; on old agents base64 chunks through plain exec: `reg.exe add` values under `HKCU\Software\Visor\AgentUpdate` on Windows, 24000 bytes per 32000-character command line, or `printf >>` on Linux, then one decode step that prints the SHA-256), then start a detached script that checks the SHA-256, replaces the agent in the guest's layout, writes a launcher with `--allow-exec`, stops the old agent and starts the new one unelevated, logging to `visor-agent-update.log` in the guest temp folder. The CLI waits for an `AgentHello` from a new pid. Windows layouts: `C:\ProgramData\Visor` when its exe and the installer's HKLM Run entry both exist (a per-user Run entry is then removed so one agent starts); else the `.vbs` named by the HKCU Run entry (older installs such as `C:\Visor\start-agent.vbs`); else the running agent's folder or `%LOCALAPPDATA%\Visor` with a new HKCU Run entry. Linux: `~/.local/share/visor/visor-agent` and the user's autostart entry (`/usr/local/bin` is root-owned). An agent started without `--allow-exec` refuses, so the guest's opt-out holds.
- **`WaitReady` answered from a dead agent's cached state.** A killed agent's connection can stay open (observed with the Windows agent), so the host kept its caps. Now `WaitReady` replies only after a frame received after it was asked (the loop pings every second while one waits), the agent's handshake `Ping` resets the session (caps cleared until the new hello), and that handshake fails requests still pending on the previous process ("guest agent restarted before it replied") instead of leaving them to their timeouts. `AgentHello` carries the agent `pid` (optional field), reported by `WaitReady` and Stats (`agent_pid`); Stats also reports `agent_idle_ms`.
- **Smaller:** per-subcommand help for `vm wait|put|get|ctl|prune|update-agent`, and errors the agent reports itself end with a newline.

Verified 2026-12-17 on ephemeral clones of "Windows 11 ARM64": a v0.3.70 agent was refused exec and put with the update-agent message; `update-agent` replaced it through 173 `reg.exe` chunks in 22 s and through `GuestPutFile` in 12 s (layout `C:\Visor`, launcher rewritten with `--allow-exec`); an exec whose command killed the agent failed after 21 s (when the new agent connected) instead of 300 s; `vm wait` after an agent kill waited 14.7 s for the new pid while Stats still showed the dead one connected. The Linux update path is covered by unit tests only (no Linux VM with auto-login was available).

## Consequences

- Verified 2026-12-17 on an ephemeral clone of the Windows 11 ARM64 VM: `vm exec` (shell, argv, cwd, env, stdin, exit codes, 3 s timeout killing a `cmd`/`ping` tree with exit 124, spawn error 127), 20 MiB put and get with matching SHA-256 (315 ms / 216 ms), 5 MB of output truncated at 3 MiB, `WaitReady` with version and caps, `TypeText` wait, pixel mouse landing exactly, `--host-forward` from the guest, all four MCP tools, and SIGINT cleanup of the clone.
- A VM whose agent predates this ADR runs exec but reports no caps and refuses transfers until its agent is updated.
- Anyone who can reach a VM's control port (127.0.0.1) can run commands in a VM started with exec enabled. This is the reason exec is opt-in per VM rather than on by default.

## Alternatives

- **Agent-side gate only (`--allow-exec`, installer leaves it off):** every user would need to edit a guest startup script; the gate belongs with the person who starts the VM.
- **Exec on by default:** any local process could drive the guest through the TCP control port.
- **File transfer through the share HTTP server (5501):** works only when a share is configured and only into the shared folder; the agent path reaches any guest path.
- **Next step, not done here:** a Unix-domain control socket with mode 0600 in the bundle, so only the owning Mac user can reach the control API, after which exec could default on for VMs the user creates.
