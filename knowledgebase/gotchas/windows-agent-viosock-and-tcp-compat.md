# Windows Guest Agent Clipboard Fallback (VSOCK Device Path & TCP Compat)

**Status:** Observed 2026-12-15 (`v0.3.63` → next)

## Symptom

On Windows 11 ARM64 guests, `Cmd+V` paste from macOS fell back to character-by-character HID keystroke typing (`expand_text_to_keys`) instead of instant clipboard sync via `visor-agent.exe`.

## Cause

Two separate issues prevented `visor-agent.exe` on Windows from connecting to Visor's host agent server:

1. **Host TCP compat disabled by default for Windows:** Switching the guest agent transport to VirtIO-VSOCK (`VISOR_AGENT_TCP_COMPAT` defaulting to `false`) broke both existing Windows VMs whose installed `visor-agent.exe` dialed `10.0.2.2:5500` and VMs where `pnputil /add-driver` installed `viosock.sys` without registering `viosocklib.dll` as a Winsock provider (`AF_VSOCK` unavailable in user space). When no guest agent connects, Visor's clipboard paste path intentionally falls back to `expand_text_to_keys`.
2. **Double-escaped VSOCK device path in `guest/agent/main.xo`:** The Windows C# codegen string `"\\\\??\\\\Viosock"` emitted `"\??\Viosock"` instead of `"\\?\Viosock"` when probing the kernel `viosock.sys` device via `CreateFileW`.

## Fix

1. **`vmm/machine.xo`:** Default `agent_tcp_compat` to `true` when `ucfg.guest_os == "windows"` (still overridable via `VISOR_AGENT_TCP_COMPAT=0`), forwarding only the guest-local NAT loopback `10.0.2.2:5500` to an ephemeral `127.0.0.1` listener inside the VMM process. Linux guests remain pure VirtIO-VSOCK (`agent_tcp_compat = false` by default).
2. **`guest/agent/main.xo`:** Fix the Windows `viosock.sys` device probe to try `"\\?\Viosock"` first and fall back to `"\\.\Viosock"`.

## Verification

Live Windows 11 ARM64 CoW clone booted with unmodified guest image reached `agent_connected: true` at `t = 20.9 s` via Visor's control server `Stats` query, restoring native bidirectional clipboard sync.
