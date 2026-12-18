# ADR 0018: Sandbox Owner Lease, Idle Timeout and Signal Stop

- **Status:** Accepted (2026-12-17)
- **Context:** A background sandbox is a separate `visor sandbox _serve <instance>` process. Sandboxes started by `visor mcp` were stopped only by a `defer` in `run_mcp_server` that runs when stdin reaches EOF, and one-shot `visor sandbox -- cmd` cleaned up in a `defer` too. A killed MCP server or CLI (SIGKILL, a crashed client) skipped those, so the VM kept running with 2 GiB of guest RAM and its throwaway instance folder stayed on disk; user feedback observed MCP sandboxes outliving their client. Separately, `_serve` ignored SIGTERM: Xo's default only cancels main's scope after a 30 s grace, which the pinned vCPU threads never observe.

## Decision

1. **Owner lease (`SandboxLease`, `vmm/sandbox.xo`).** `spawn_sandbox_daemon` takes an optional lease, passed to the child as `--owner-pid PID [--idle-timeout SEC] [--remove-on-stop]`. A watchdog fiber in `_serve` checks `os.proc.ppid()` every 250 ms: when the owner dies the child is reparented to launchd, so a changed parent pid proves death with no pid-reuse race and no pipe plumbing. The sandbox then stops itself: `shutdown` over the sandbox RPC, then the VMM control `Shutdown` after 5 s, then `exit(1)` after 5 s more.
   - `visor mcp` leases every sandbox it spawns, unless `--keep-alive`. Its per-session default sandbox (`.mcp-PID`) also gets `--remove-on-stop`.
   - One-shot `visor sandbox [flags] -- cmd` and the ephemeral shell lease theirs with `--remove-on-stop`.
   - `visor sandbox start NAME` passes no lease: persistent sandboxes are meant to outlive the CLI.
   - The MCP server now records a sandbox as its own only if it spawned it, so exiting no longer stops a sandbox the user started from the CLI.
2. **Idle timeout.** The host side of the sandbox RPC bridge counts sessions in flight and the time of the last session start or end, and answers a host-only `idle` request (`SandboxEvent{kind:"idle", code: idle_ms}`) without involving the guest. Idle time is zero while any session is open, so a long build is never cut off. The watchdog asks every 2 s. `visor mcp --idle-timeout DUR` (default 30m, `0` = never) sets it. An idle stop keeps the instance folder (the Debian `rootfs.raw` and any `--copy` workspace), so the next tool call boots it again with its disk; only a dead owner removes the throwaway instance.
3. **Signals.** `_serve` subscribes to SIGINT, SIGTERM and SIGHUP and runs the same graceful stop; a second signal exits at once. The reason is written to `<instance>/stop-reason`.

## Consequences

- Measured 2026-12-17 (Alpine and Debian, dev build): SIGKILL of the MCP server, and of a one-shot `visor sandbox -- sleep 120`, powered the sandbox off within 1 s and removed its instance folder; v0.3.72 under the same test kept the sandbox running. A 6 s idle timeout let a 10 s command finish, stopped the sandbox 7 s after it went idle, and the next call restarted it; a Debian file written before the idle stop was read back after it. SIGTERM stops a persistent sandbox at once (it was ignored before).
- On Alpine the root filesystem is the ISO plus tmpfs, so an idle stop loses anything installed there; Debian keeps it on disk.
- The idle query is a loopback TCP dial every 2 s per leased sandbox; negligible.
- A sandbox started by an older `visor` has no lease and must still be stopped by hand.

## Alternatives

- **Inherited pipe that hits EOF when the owner dies.** Equally robust, but needs the child's stdin plumbed through `Cmd.spawn` and kept open by every caller; the reparenting check needs nothing.
- **Polling `kill(owner, 0)`.** Subject to pid reuse after the owner exits.
- **Signal handling in the MCP server only.** Does nothing for SIGKILL or a crashed client.
- **Idle tracking inside `visor-sandboxd`.** The guest cannot see host-side RPC clients, and the host already sees every session.
