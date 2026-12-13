# Windows 11 FADT Shutdown, VirtIO-GPU EDID, and NAT TCP Backpressure

- **Status:** `Observed 2026-12-12` (Live Windows 11 Pro ARM64 `10.0.26300.9457` Desktop)

## 1. Windows 11 UI "Shut down" Behaved Like a Restart (`FADT` `LOW_POWER_S0_IDLE_CAPABLE`)

- **Symptom:** Clicking **Start → Power → Shut down** inside Windows 11 appeared to restart/resume instead of cleanly powering off the VM, even though `shutdown /s /t 1` exited cleanly via `PSCI SYSTEM_OFF`.
- **Root Cause:** `board/acpi.xo` set `LOW_POWER_S0_IDLE_CAPABLE` (`bit 21`, Modern Standby S0ix) alongside `HW_REDUCED_ACPI` (`bit 20`) in the ACPI FADT flags. QEMU's ARM64 `virt` board sets only `HW_REDUCED_ACPI` (`1 << 20`).
- **Fix:** Removed bit 21 from FADT flags in `board/acpi.xo` (`b.write_le(1 << 20, 4)`). Verified live with Windows UI shutdown (`Win+X -> U -> U`) cleanly terminating via `PSCI SYSTEM_OFF` in 12 seconds.

## 2. `viogpudo.sys` Defaulted to `1024x768` Instead of Window Dimensions

- **Symptom:** Even when launched with `--width 1280 --height 800`, Windows `viogpudo.sys` stayed at `1024x768`, stretching slightly inside the `1280x800` macOS window.
- **Root Cause:** `virtio/gpu.xo` did not advertise `VIRTIO_GPU_F_EDID` (`bit 1`) or handle `GPU_CMD_GET_EDID` (`0x010a`), so Windows fell back to its generic `1024x768` default mode.
- **Fix:** Added `VIRTIO_GPU_F_EDID` and a valid 128-byte VESA EDID 1.4 generator (`build_edid_128`) in `virtio/gpu.xo` advertising `display_width x display_height @ 60 Hz` as Detailed Timing Descriptor #1. Verified Windows 11 boots directly into exact 1:1 `1280x800`.

## 3. Pure-Xo NAT Dropped TCP Segments on Multi-Megabyte Downloads

- **Symptom:** Downloading `visor-agent.exe` (`3.3 MiB`) over `http://10.0.2.2:5501/` stalled mid-transfer.
- **Root Cause:** `HostNat.spawn_tcp` in `net/nat.xo` used non-blocking `rx_ch.try_send(f)` into a 512-slot channel (~750 KiB), silently dropping TCP segments on any download larger than 512 segments.
- **Fix:** Changed `spawn_tcp`'s background reader task to blocking `rx_ch.send(f)` for automatic end-to-end TCP backpressure, bounded `drain_rx_max(room)` by `virtio-net`'s `rx_pending_len()` in `vmm/machine.xo`, and drained `rx_chan` in `HostNat.close()`. Verified `3.3 MiB` `visor-agent.exe` downloads cleanly inside Windows 11 with zero stalls.
