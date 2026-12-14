# Agent Troubleshooting Guide (`xo-lang/visor`)

This guide is a practical playbook for AI agents diagnosing, profiling, and fixing bugs in **Visor**. Follow [AGENTS.md](AGENTS.md) for repo rules and check [knowledgebase/gotchas/](knowledgebase/gotchas/README.md) before investigating a new symptom.

---

## 1. Golden Rules

1. **Measure before guessing.** Grab `vm.log`, `/stats`, `--trace-mmio`, `/usr/bin/time`, or a 3-second macOS `sample` profile before rewriting hot paths.
2. **Never claim a fix without running `./scripts/test.sh`.** Always run the full suite (build, unit tests, Hypervisor probes, FDT validation, and end-to-end EDK2 UEFI boot) after your final edit.
3. **Add a targeted regression test** in the same commit for every MMIO, VirtIO, xHCI, ACPI, storage, or guest-agent bug you fix.
4. **Keep the language boundary clean.** Put VMM and device logic in **Xo**; use C/Objective-C only in thin Apple-framework or C-library shims (`hv/`, `ui/`, `tpm/`).
5. **Respect safety and hygiene.** Never use `pkill`/`killall` on host processes, never commit personal paths, usernames, secrets, signing identities, or binary OS/disk artifacts, and record non-obvious traps in `knowledgebase/gotchas/` (and Xo compiler/stdlib gaps in `knowledgebase/infrastructure/xo-language-gaps.md`).

---

## 2. Where to Look First (Triage Map)

### Runtime Artifacts (Per-VM Bundle)
Each GUI VM lives in `~/Visor/<VM Name>.visorvm/`:
- `config.json` — persisted `VmConfig` (boot mode, preset, RAM, CPUs, disk/ISO paths, `share_dir`, `share_ro`, `net_mode`).
- `vm.log` — stderr/stdout of `bin/visor` plus guest PL011 serial console (`ttyAMA0`), EDK2 boot messages, VirtIO attachment lines, and kernel panics.
- `run.json` — live runtime metadata while running (`pid`, `control_addr`, `sandbox_rpc_addr`).
- `vars.fd` — UEFI NVRAM variable store (boot order and EFI variables).
- `disk.img` — primary VirtIO-BLK virtual disk.

### Live Control Server (`control_addr` in `run.json`)
While a VM is running, inspect live device counters and screenshots without touching the GUI:
```bash
# Inspect live counters (exits, gpu_flushes, scanout_res, ramfb_active, xhci_cmds, net_tx/rx, agent_connected)
curl -s "http://${CONTROL_ADDR}/stats"

# Capture a live PNG screenshot of the active display
curl -s -X POST "http://${CONTROL_ADDR}/screenshot" -d '{"path":"/tmp/visor-snap.png"}'
```

### Subsystem Ownership Map

| Symptom Area | Primary Files |
| --- | --- |
| vCPU exits, sysreg traps, GPA DMA, mutable GPU surfaces | `hv/visor_hv.c`, `hv/visor_hv.h`, `hv/hv.xo`, `vmm/machine.xo` |
| Machine wiring, PCIe BARs, IRQ routing, live ISO mount/eject | `vmm/machine.xo`, `vmm/vmconfig.xo` |
| ACPI tables, FDT, SMBIOS, PL011 UART, RTC, `fw_cfg` / `ramfb` | `board/` |
| VirtIO transport & devices (BLK, GPU, SCSI, FS, NET, Input, Balloon, Vsock, Snd) | `virtio/` |
| USB 3.0 xHCI controller, USB CD-ROM (MSC), HID, USB Audio | `usb/xhci.xo`, `usb/msc.xo`, `usb/hid.xo`, `usb/audio.xo` |
| User-mode NAT, DNS/DHCP, Shared LAN L2 switch | `net/` |
| vTPM 2.0 CRB & `libtpms` shim | `tpm/` |
| Metal display window, SHM double-buffering, AppKit input/modifiers, VM Manager UI | `ui/visor_ui.m`, `ui/visor_ui_app.m`, `ui/visor_manager.m`, `ui/ui.xo` |
| Windows & Linux guest agents + `VISOR_TOOLS` ISO scripts | `guest/agent/`, `guest/agent-linux/`, `vmm/guest_tools.xo` |
| Build, test, `.app` packaging, codesign, notarization | `scripts/build.sh`, `scripts/test.sh`, `scripts/package-app.sh`, `scripts/release.sh` |

---

## 3. Diagnostic & Profiling Playbook

### Fast Verification Loops
```bash
# Full verification suite (always run after final edit)
./scripts/test.sh

# Targeted package unit tests while iterating
xo test virtio/...
xo test usb/...
xo test vmm/...
```

### Headless EDK2 / VirtIO-GPU Repros & Benchmarks
Reproduce UEFI, GOP, ACPI, and VirtIO device behavior deterministically from the CLI without launching the macOS GUI:
```bash
FW=/opt/homebrew/share/qemu/edk2-aarch64-code.fd
VARS=/opt/homebrew/share/qemu/edk2-arm-vars.fd

/usr/bin/time ./bin/visor uefi \
  --cpus 4 --fw "$FW" --vars "$VARS" \
  --gpu --width 1280 --height 800 --no-ramfb \
  --screenshot work/repro.png \
  --timeout-ms 25000 \
  --send "$(printf 'dh\rreset -s\r')"
```
- Compare `--gpu --no-ramfb` against headless (no `--gpu`) or `--ramfb` to isolate `VirtioGpuDxe` overhead.
- Add `--trace-mmio` to log unmapped MMIO accesses, trapped system registers, xHCI command/ring events, and FUSE ops.

### CPU & Kernel-Time Profiling (`sample`)
Whenever a guest feels laggy or CPU/kernel (`sys`) time spikes, profile the running `visor` process with macOS `sample`:
```bash
./bin/visor uefi ... >/tmp/visor_prof.out 2>&1 &
VPID=$!
sleep 3
sample "$VPID" 3 -file /tmp/visor_sample.txt
wait "$VPID" 2>/dev/null || true
```
Inspect where time is actually spent:
- **High `Hv::Vcpu::run` / `wait_for_interrupt`:** guest is idle or waiting on an interrupt/timer/device completion.
- **High `xo_f_prelude_2ebytes__into__builder` + `xo_f_heapos_2eunmap__os` (high `sys` time):** a hot loop is calling `Bytes.put` on a large `Bytes` buffer (in **Xo**, `Bytes.put` reallocates via `bytes_into_builder` and `munmap`s the old buffer). Move hot mutable buffers (like 4 MiB scanouts) to a C-backed buffer (`hv/visor_hv.c`) or keep mutations bounded to tiny slices.
- **High mutex contention (`pthread_mutex_lock`):** check whether an I/O or display fiber is holding `gpu_mu`, `bus_mu`, `net_mu`, or `g_shm_mu` across blocking or multi-millisecond work.

### Lock-Ordering Discipline
In `vmm/machine.xo`, `bus_mu`, `gpu_mu`, `blk_mu`, `net_mu`, `xhci_mu`, and `cdrom_mu` must **never** be nested in conflicting orders. Acquire one lock, extract/mutate state, release it, and then acquire the next lock or perform FFI/socket I/O outside locks.

---

## 4. Common Failure Modes by Subsystem

### Boot, Firmware & Kernel Crashes
- **`FIXME: "Implement, system register is ..."` or `SIGTRAP` in `vhv_vcpu_step`:**
  - Newer Linux kernels (e.g., 7.x+) may read an ARM64 system register not yet handled in `hv/visor_hv.c` (such as `PMMIR_EL1`). Handle the trapped `EC_SYSREG` read/write cleanly (typically RAZ/WI for unimplemented optional features) and add a regression check.
- **Linux UEFI black screen with `_` cursor after GRUB:**
  - Often normal while `quiet` boots systemd until GDM/Anaconda starts; check `vm.log` (`ttyAMA0`) to verify boot progress.
  - If `vm.log` reaches a login prompt (`ttyAMA0`) without starting the desktop, check guest RAM (desktop live ISOs like Fedora Workstation need `>= 4096 MiB`).
- **90-second Linux UEFI boot hang waiting for `dev-tpm0.device` / `dev-tpmrm0.device`:**
  - Cause: Linux 6.10+ kernels with `CONFIG_TCG_TPM2_HMAC=y` (such as Fedora) call `TPM2_CC_CreatePrimary` on probe; `SoftTpm2` returns `TPM_RC_COMMAND_CODE (323)` so `tpm_crb` aborts registration while systemd waits 90s for `/dev/tpmrm0`.
  - Rule: Keep `enable_tpm` enabled only for Windows 11 (`cfg.os_preset == "windows11"` in `vmm/vmconfig.xo`), omitting ACPI `TPM2` and DSDT `TPM0` (`MSFT0101`) for Linux presets.
- **Stale boot order / boot loop:**
  - UEFI boot entries persist in `<VM>.visorvm/vars.fd`. Removing `vars.fd` resets NVRAM cleanly on next start.

### Display, Scaling, Cursor Offset & Graphics Performance
- **Horizontal cursor drift (e.g., accurate on left, off by ~20% on right) on Linux UEFI:**
  - Cause: `ramfb` enabled alongside `virtio-gpu` causes Linux `simpledrm` to expose a phantom `800×600` (`Unknown 10"`) second display, stretching GNOME Wayland's virtual desktop across two monitors while `virtio-input` absolute tablet coordinates span the combined width.
  - Rule: Keep `enable_ramfb` enabled **only** for Windows 11 (`cfg.os_preset == "windows11"`); Linux UEFI boots directly on EDK2 `VirtioGpuDxe`.
- **Vertical cursor drift or bottom black bar (e.g., 32 px letterbox on Wayland):**
  - Cause: Mesa `llvmpipe`/GBM pads resource heights to 64-px tiles (e.g., `1280×832` for a `1280×800` display) and crops via `VIRTIO_GPU_CMD_SET_SCANOUT` `(x, y, width, height)`.
  - Rule: Always honor `effective_scanout_rect` across `scanout_meta`, `TRANSFER_TO_HOST_2D`, `take_scanout_fast_frame_mem`, `take_scanout_snapshot_mem`, and `has_visible_os_scanout_mem`.
- **Horizontal flickering / tearing lines:**
  - Cause: Host writing into the same POSIX SHM slot that `visor-ui` is uploading to Metal.
  - Rule: Keep true alternating double-buffered SHM slots (`slot 0` / `slot 1`) staged via `g_fb_stage` under `g_shm_mu` in `ui/visor_ui.m`, and set `scanout_synced_res` only after the initial `ui.present` returns.
- **Slow line-by-line GRUB drawing or laggy Wayland partial updates:**
  - Cause: EDK2 `VirtioGpuDxe` (`PixelBltOnly`) sends thousands of small partial `TRANSFER_TO_HOST_2D` rects. Ensure real VMs use the mutable C surface pool (`vhv_surf_*` in `hv/visor_hv.c`) and batched `vui_fb_write_rect` (`ui/visor_ui.m`) rather than per-row `Bytes.put` calls.

### Keyboard, Mouse, Modifiers & Clipboard
- **Scrollwheel zooms terminal font or keys behave as if `Ctrl`/`Shift`/`Option` is stuck:**
  - Cause: macOS focus loss swallowed a modifier key-up event.
  - Check `ui/visor_ui_app.m`: all 6 non-Command modifiers plus deferred Command must be released in `release_all_modifiers()` on `windowDidResignKey:` / `applicationDidResignActive:` and reconciled against `ev.modifierFlags` on key, click, and scroll events.
- **`⌘V` / `⌘C` triggers GNOME Activities, screenshot, or Windows Start Menu:**
  - Check deferred `⌘` forwarding in `ui/visor_ui_app.m`: `⌘` (`55`/`54`) must wait until Visor confirms the chord is not a Visor menu shortcut before forwarding `Super`/`Win` to the guest.
- **Linux Wayland copy/paste works Mac → Linux but not Linux → Mac:**
  - Cause: GNOME Mutter does not implement `wlr-data-control`, so `wl-paste --watch` fails on Ubuntu/Fedora GNOME.
  - Rule: `guest/agent-linux/main.xo` probes `wl-paste --watch` and falls back to XWayland `xclip` (`UTF8_STRING` + `text/uri-list`) with auto-detected `DISPLAY` and `/run/user/$UID/.mutter-Xwaylandauth.*`. (In Linux terminals, `Ctrl+C` sends `SIGINT`; use `Ctrl+Shift+C`/`Ctrl+Shift+V`.)

### Optical Media (CD-ROM) & Shared Folders (`virtio-fs`)
- **Duplicate disc icons (`/dev/sr0` and `/dev/sr1`), `"Folder is Empty"`, or `wrong fs type / bad superblock` on eject/swap:**
  - Never attach the same boot ISO to both VirtIO-SCSI and USB xHCI.
  - Both `virtio/scsi.xo` and `usb/msc.xo` must implement MMC-3 2-step media swaps (`Media Removed` → `New Media`), `GET EVENT STATUS NOTIFICATION (0x4a)`, `UNIT ATTENTION (0x06/0x28)`, `MEDIUM NOT PRESENT (0x02/0x3a)`, and guest-initiated `START STOP UNIT (0x1b, LoEj=1, Start=0)` eject synced back to `vmm/machine.xo` and `ui.set_cdrom_state`.
- **Shared folder (`~/Visor-Shared` / `/mnt/visor`) appears read-only (padlock icon) for normal Linux users:**
  - Cause: Linux `virtiofs` enforces `default_permissions`; advertising `uid=0, gid=0, mode=0755/0644` restricts writes to `root`.
  - Check `virtio/fs.xo`: RW shares must advertise `0777` (dirs) / `0666` (files) and handle `FUSE_ACCESS`; `--share-ro` shares must advertise `0555`/`0444` and return `EROFS` on write opens and mutations.
- **Systemd `degraded` or `No such device` on `~/Visor-Shared` when no share is configured:**
  - Check `vmm/guest_tools.xo`: detect active `virtiofs` mounts via `grep -qE ' /mnt/visor virtiofs ' /proc/mounts` (not `mountpoint -q`, which matches stale `x-systemd.automount` stubs), and clean up stale `~/Visor-Shared` + `/etc/fstab` + `systemctl daemon-reload` when unattached.

### USB / xHCI
- **Linux `xhci_hcd` kernel warnings (`Event TRB ... not part of TD`, `with no TDs queued`):**
  - Check `usb/xhci.xo`: handle `TRB_NOOP_XFER` (type 8) across EP0, HID, MSC, and Isoch transfer rings; zero the Event TRB pointer on `CC_RING_UNDERRUN` (xHCI §6.4.2.1); set `ep1_out_underrun = true` after `STOP_EP` / `SET_TR_DEQUEUE`.

### Guest Power Control (Shut Down / Restart)
- **Restart/Shut Down menu items do nothing on Linux UEFI:**
  - Check `vmm/machine.xo` + `guest/agent-linux/main.xo` + `vmm/guest_tools.xo`: Linux routes through `visor-agent-linux` (`systemctl reboot -i` / `systemctl poweroff -i` authorized by `/etc/polkit-1/rules.d/50-visor-agent.rules`) with a `Ctrl+Alt+Del` fallback when the agent is disconnected.

### Build, Codesigning & Release Packaging
- **`HV_DENIED` on launch:** binary is missing the `com.apple.security.hypervisor` entitlement (`codesign --entitlements entitlements.plist ...`). Run `./scripts/build.sh` or check `codesign -d --entitlements - bin/visor`.
- **Release verification:** `./scripts/release.sh vX.Y.Z --sign --notarize --publish` validates `codesign --verify --deep --strict`, `xcrun notarytool`, `xcrun stapler`, and `spctl --assess`. Never edit release artifacts after signing.

---

## 5. Closing the Loop

After fixing an issue:
1. Run `./scripts/test.sh` and confirm 0 failures and 0 hygiene violations.
2. If you uncovered a new trap, firmware quirk, or Xo limitation, document it in `knowledgebase/gotchas/` or `knowledgebase/infrastructure/xo-language-gaps.md` in the same commit.
3. Keep commit messages focused and free of machine-local paths or secrets.
