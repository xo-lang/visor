# MCP VM Tools Sent Control Commands the VMM Never Accepted; `visor run` Ignored `--no-audio`

**Status:** Observed 2026-12-15

## Symptom

- `visor mcp --enable-vm-tools`: `vm_key_event`, `vm_status`, `vm_pause`, `vm_resume`, `vm_snapshot_save` and `vm_snapshot_restore` all failed with `invalid json command`. Only screenshot, type text and mouse tools worked.
- `visor run <bundle> --no-audio` still attached USB Audio (`attached USB Audio 1.0 (xHCI Port 5) CoreAudio output`), so automated test runs played guest sounds on the host.

## Cause

- `mcp/mcp.xo` built request JSON by hand from `MANUAL.md`, which documented commands the control server never had: `Status`, `KeyEvent{keycode}`, `Pause`, `Resume`, `SaveSnapshot`, `RestoreSnapshot`. The server decodes strictly into `vmm.ControlCmd` (`derive Json(tag: "cmd")`), whose variants were `Key{code}`, `Stats`, and no pause or snapshot at all. No test tied the two sides together.
- `visor run` has its own small flag parser. `--no-audio` / `--audio` were only parsed by `visor vm create` / `visor linux` / `visor uefi`, and `run` silently skipped unknown flags.

## Fix

- `mcp/mcp.xo` builds every control request through `mcp_*_json` helpers and `MCP_CTL_*` constants, and `mcp/mcp_test.xo` decodes each one with `vmm.decode_control_cmd` (regression test).
- Added `ControlCmd.Pause` / `ControlCmd.Resume` in `vmm/control.xo`, handled in `vmm/machine.xo` with the same `freeze_vcpus` / `wake_vcpus` path as the GUI pause menu (verified 0.4% host CPU while paused on Windows 11).
- `vm_snapshot_save` / `vm_snapshot_restore` briefly returned an explicit error because the VMM had no device-state snapshot; [ADR 0014](../decisions/0014-device-state-snapshots.md) then added `SaveSnapshot` / `RestoreSnapshot` control commands with full device state, and the tools now use them (3D GPU, virtio-fs and virtio-snd VMs get a clear refusal).
- `visor run` accepts `--no-audio` / `--audio` as a per-run override (config.json untouched) and warns on unknown flags.
- `MANUAL.md` control API list now matches `ControlCmd` exactly.
