# ADR 0031: Headless Windows 11 ARM64 Sandboxes (`visor sandbox --image <Bundle>`)

- **Status:** Accepted (2026-12-20)

## Context

`visor sandbox` previously supported only ARM64 Linux guests (`debian`, `alpine`, saved ext4 images) communicating with `visor-sandboxd` over UART1. Users and CI/agent workflows also need disposable, airgapped, headless **Windows 11 ARM64** sandboxes (for `cmd.exe`, `powershell.exe`, MSVC/LLVM, and Windows test runs) using the same `visor sandbox` lifecycle (`start`, `exec`, `stop`, `rm`, `--disk-gb`, `--data-disk`, `--net-allow`, `--publish`, `--credential-proxy`, `net-log`, owner-pid lease, and idle timeout).

Microsoft does not publish a public Windows Server ARM64 ISO, so Windows 11 ARM64 booted headless (`gui: false`) with `visor-agent.exe --allow-exec` provides the terminal-only Windows execution environment on Apple Silicon.

## Decision

1. **Template bundle resolution & APFS CoW cloning (`vmm/sandbox.xo`):**
   - `resolve_windows_template_bundle` resolves `--image` against a `.visorvm` bundle path or bundle name in `~/Visor/<Name>.visorvm` whose `config.json` has `os_preset == "windows11"` or `boot_mode == "uefi"`.
   - `prepare_sandbox_instance` sets `root_mode = "windows"`, APFS CoW-clones `disk.img` and `vars.fd` into `<inst_dir>/`, defaults RAM to `>= 4096 MiB` (matching the template), supports `--disk-gb` sparse growth and `--data-disk`, and auto-detects `<bundle>/sandbox-ready.snap` (or explicit `--snapshot PATH`) for warm RAM+device snapshot resume.
   - Persist `fw_path`, `vars_path`, and `snapshot_dir` in `SandboxConfig` (`config.json`).

2. **Unified Sandbox RPC bridge to `visor-agent.exe` (`vmm/sandbox_host.xo`, `vmm/machine.xo`):**
   - Add `sandbox_windows_bridge_start` speaking the exact same `SandboxReq`/`SandboxEvent` loopback TCP protocol as Linux sandboxes, translating `wait_ready`, `exec`, `ping`, `idle`, and `shutdown` into `ControlCmd.WaitReady`, `ControlCmd.GuestExec`, and `ControlCmd.Shutdown` against the VM's control server (`visor-agent.exe` over `virtio-vsock` / guest-local `10.0.2.2:5500` compat).
   - Strip Linux's default `/workspace` `cwd` in `build_windows_guest_exec_json` so Windows commands run in their native working directory unless an explicit Windows path is passed.
   - Default `--net none` on Windows sandboxes to `host-only` NAT (zero DNS, zero external internet) so `visor-agent.exe` can always reach the guest-local `10.0.2.2:5500` compat channel when `viosocklib.dll` is not registered (see [gotchas/windows-agent-viosock-and-tcp-compat.md](../gotchas/windows-agent-viosock-and-tcp-compat.md)).
   - Extend `spawn_sandbox_daemon`'s default `wait_ready` timeout to `120 s` for Windows cold boots (warm snapshots resume in ~1–2 s).

## Consequences

- **Positive:**
  - Verified live on an APFS CoW clone of `~/Visor/Windows 11 ARM64.visorvm`: `visor sandbox start win-diag --image "Windows 11 ARM64" --no-dir` booted headless, executed `cmd.exe /c "ver && whoami && echo WIN_SANDBOX_OK"` (`Microsoft Windows [Version 10.0.26300.9457]`) and `powershell.exe`, and stopped/cleaned up in 39 s total without touching the template bundle.
  - All existing `visor sandbox` lifecycle, network firewall, credential proxy, `--publish`, `--data-disk`, and `net-log` features work automatically for Windows 11 sandboxes.
- **Trade-offs:**
  - Requires a user-installed Windows 11 ARM64 `.visorvm` template with `visor-agent.exe --allow-exec` (Windows media is copyrighted and cannot be auto-downloaded).
  - Interactive terminals (`visor sandbox shell`, `visor sandbox exec --tty`, and zero-command `visor sandbox --image <Bundle>`) use Xo's built-in `std/pty` ConPTY (`CreatePseudoConsole`/`ResizePseudoConsole`) via `PtyStart`/`PtyStdin`/`PtyResize`/`PtyKill`/`PtyData`/`PtyExit` (`CAP_PTY` in `guest/proto/proto.xo`), verified live with an interactive `cmd.exe` session (`echo`, `whoami`, `exit` → exit code 0). Templates with an older `visor-agent.exe` can be updated in place via `visor vm update-agent`.

## Alternatives Considered

- **Separate `visor vm sandbox` subcommand:** Rejected because duplicating lease watchdogs, `net-log`, credential proxy, and CLI flags would diverge from `visor sandbox`; bridging `SandboxReq`/`SandboxEvent` to `GuestExec` gives 100% CLI and MCP reuse.
