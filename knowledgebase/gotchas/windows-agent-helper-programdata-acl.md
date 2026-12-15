# Windows Clipboard Silently Off: Agent Helper Scripts Read-Only in ProgramData

**Status:** Observed 2026-12-15 (v0.3.66 host, any agent before this fix)

## Symptom

On Windows 11 guests, Mac/Windows copy and paste stops working. `Stats` still reports `agent_connected: true`, and file drops still work. Re-running `Update-Visor-Agent.cmd` and rebooting fixes it only for a while.

## Cause

At startup, `visor-agent.exe` rewrites its PowerShell helpers (`visor-clip-helper.ps1`, `visor-vsock-bridge.ps1`) in `C:\ProgramData\Visor`, then launches them.

- Files an **elevated** process creates there (the guest-tools installer, `Update-Visor-Agent`, or an agent they start) are owned by Administrators. The inherited ProgramData ACL gives `BUILTIN\Users` only `RX` on existing files.
- The agent normally starts at logon from `HKLM\...\Run` with the user's non-elevated token. Its rewrite fails with "Access to the path ... is denied".
- `spawn_clip_helper` returned `None` on that failure without logging. The agent kept running, connected but with no clipboard helper, so clipboard sync was silently dead in both directions. `dial_vsock` had the same silent failure, which forced a fallback to the TCP compat path.

To diagnose, look for `visor-agent.exe` running with no `powershell.exe ... visor-clip-helper.ps1` child, and a helper file whose timestamp doesn't change at logon.

## Fix

- `guest/agent/main.xo`: `install_helper_script` writes helpers to `%LOCALAPPDATA%\Visor` first, then falls back to `C:\ProgramData\Visor`. It reuses an unwritable copy only if its content already matches, and logs failures instead of silently disabling clipboard sync.
- `vmm/guest_tools.xo`: the install and `Update-Visor-Agent` scripts grant `BUILTIN\Users` Modify on `C:\ProgramData\Visor` (`icacls ... /grant *S-1-5-32-545:(OI)(CI)M /T`), so older agents also recover.
- Regression tests: `guest/agent/proto_test.xo` (`helper_script_dirs` order) and `vmm/guest_tools_test.xo` (`icacls` grant in both scripts).

## Verification

On a CoW clone of a real Windows 11 VM:
- Under v0.3.66 the helper was missing and both directions failed.
- With the new agent copied in elevated (as the installer does) and the guest rebooted, the logon agent started its helper from `%LOCALAPPDATA%\Visor`, and Windows to Mac copy worked.
- Mac to Windows was not re-verified after the reboot: the test was stopped so as not to overwrite the owner's in-use Mac clipboard.

Existing guests need the new agent once, through `Update-Visor-Agent.cmd` from a guest-tools ISO built by the fixed host.

## Follow-on regression (Observed 2026-12-15, fixed in v0.3.68)

v0.3.67 broke Mac to Windows (clipboard, DropFile, drag and drop) while Windows to Mac kept working.
Once the helper scripts became writable, `dial_vsock` could install and start `visor-vsock-bridge.ps1` again.
The bridge's vsock connect half-opens (the host sees the REQUEST and marks the agent connected over vsock),
then the bridge never prints `OK`, so the agent falls back to TCP `10.0.2.2:5500`. No RST reaches the host.
`AgentChannel.send_msg` preferred vsock whenever `vsock_connected` was true, so every host-to-guest frame
went into the dead vsock stream (`Stats.vsock_diag` shows a stream with a growing `htx`).

Fix (host only, no guest update needed): `AgentChannel.prefer_tcp` records which transport the guest last
sent a frame on, and `agent_route_tcp` sends host-to-guest frames on that transport.
Regression test: `vmm/agent_host_test.xo` "host->guest agent frames follow the transport the guest last spoke on".
Verified on a Windows 11 clone with the v0.3.67 agent: a DropFile that never arrived under v0.3.67 lands on the Desktop with the fix.
