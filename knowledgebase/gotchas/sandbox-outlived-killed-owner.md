# Sandboxes outlived a killed MCP server or CLI, and ignored SIGTERM

**Observed 2026-12-17.**

- Background sandboxes run in their own `visor sandbox _serve` process. `visor mcp` stopped them in a `defer` that only runs on stdin EOF, so SIGKILL of the server (or a crashed client) left the VM running and the `.mcp-PID` instance on disk. Reproduced with v0.3.72: the sandbox was still running 8 s after `kill -9` of the MCP server. One-shot `visor sandbox -- cmd` had the same hole.
- `kill -TERM` on `_serve` did nothing for at least 5 s: Xo's default SIGTERM handling cancels main's scope after a 30 s grace, and the VMM's pinned vCPU threads never look at that.
- `visor sandbox stop .mcp-NNN` sanitized the name to `mcp-NNN`, printed "stopped" and stopped nothing; `sandbox list` hid dotted instances. Now a dotted name that exists is used as typed, `stop`/`rm` fail on a name that does not exist, and `sandbox list --all` shows `.mcp-*` and `.ephemeral-*` instances with their stop reason.
- `visor sandbox start NAME --root DIR` on an existing sandbox rebuilt its config from defaults (an Alpine sandbox came back as Debian); any flag besides `--root` did. An existing sandbox now restarts with its saved settings and other flags are refused.

**Fix (ADR 0018):** an owner lease checked through the parent pid, an idle timeout, and SIGINT/SIGTERM/SIGHUP handling in `_serve`.
