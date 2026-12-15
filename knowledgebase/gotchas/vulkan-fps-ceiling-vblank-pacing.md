# Windows Venus vkcube "62 FPS Ceiling" Is Host-Display vblank Pacing; FIFO-Only Is a GDI WSI Limit

**Status:** Observed 2026-12-15

## Symptom

Vulkan apps on Windows 11 ARM64 (Venus, `viogpu3d`) seemed capped at about 62 FPS.

## Measurement

Setup:
- LunarG Vulkan SDK 1.4.363.1 Windows ARM64 `vkcube.exe`.
- Steady-state FPS = 3600 frames timed as `--c 3660` minus `--c 60`, which removes startup cost.
- Host is an Apple M5 Ultra with a 60 Hz external display; `--no-audio`.

| Guest refresh (`refresh_hz`) | Visor vblank pacing | vkcube steady FPS | Host `gpu_flushes`/s | Host `ui_presents`/s |
|---|---|---|---|---|
| default 60 Hz, 1024x768 | on (host 60 Hz >= guest 60 Hz) | **70.1** | **60.0** | 74.7 |
| 120 Hz, guest at 1920x1080 | off (host 60 Hz < guest 115 Hz) | **91.3** | 69.6 | 79.4 |

Present modes: Venus on Windows exposes only `VK_PRESENT_MODE_FIFO_KHR`. `--present_mode 0/1/3` (IMMEDIATE, MAILBOX, FIFO_RELAXED) fail with "Present mode specified is not supported".

## Cause

1. **What you see on screen is capped at the host display rate on purpose.** With `--gui`, when the host display refresh is at least the guest refresh minus 5 Hz (`vmm/machine.xo`, `pace_vblank`), each `RESOURCE_FLUSH` fence is held until the next host `CADisplayLink` tick. On a 60 Hz display that is exactly 60.0 flushes/s, which shows up as "~62 FPS" in guest overlays. A 60 Hz panel cannot show more frames anyway.
2. **The app's own FIFO rate is tied to the guest DWM vsync and the per-frame round trip.** It reached 70 FPS against a 60 Hz guest vblank and 91 FPS against 120 Hz, not 120. The rest of the frame time (about 11 ms) is in the Venus submit-to-fence path and DWM composition.

## Why Venus on Windows is FIFO-only, and why that does not cap FPS

Source: `utmapp/mesa` `neptune` branch, `src/vulkan/wsi/wsi_common_win32.cpp`.

- `wsi_win32_surface_get_present_modes` advertises IMMEDIATE/MAILBOX/FIFO only on the DXGI path, which requires `wsi_device->win32.get_d3d12_command_queue`. Only Dozen (Vulkan over D3D12) provides that.
- Venus has no D3D12 queue, so it takes the GDI path (`present_modes_gdi = { FIFO }`).
- The GDI `wsi_win32_queue_present` never waits for vblank. It memcpys the CPU-mapped image into a DIB and `StretchBlt`s it to the window DC synchronously.
- So "FIFO" on this path is already uncapped. Advertising IMMEDIATE/MAILBOX there (adding them to `present_modes_gdi`) is a compatibility fix for apps that require those modes, not a speed-up.
- The per-frame cost (about 11 ms at 120 Hz) is this synchronous fence-wait + CPU copy + GDI blit + DWM composition. When Visor's vblank pacing is on, DWM back-pressure from the paced flush fences also slows it (70 vs 91 FPS).

**Local patch tried and removed (2026-12-15).** A patch adding IMMEDIATE and MAILBOX to `present_modes_gdi`, cross-built with llvm-mingw, made those modes run (73.6 and 72.1 FPS vs 102.1 FIFO) but gave no speed-up. A long uncapped IMMEDIATE run with it ended in a Windows `0x133` bugcheck (see [windows-dpc-watchdog-during-venus-vkcube.md](windows-dpc-watchdog-during-venus-vkcube.md)). The patch and its build script were removed from the repo; recover them from git history (commit `a94f65e`) if needed.

## Implications

- This is not a regression. On a 60 Hz host display, the expected visible rate is 60.
- To benchmark guest GPU throughput, set `refresh_hz` above the host refresh (or use a 120 Hz ProMotion display). Even then, FIFO-only presentation and the roughly 11 ms per-frame path limit the result, so to measure raw Venus throughput, time an offscreen renderer or `vkcube --c N` with pacing off.

## Next experiments

- Real throughput fix: a zero-copy present path for Venus on Windows (for example, export the swapchain image as a blob scanout and present it via `viogpu3d` instead of a GDI CPU copy).
- Trace the per-frame Venus submit → `VIRTIO_GPU_CMD_SUBMIT_3D` → host fence path with `ui_presents` and fence timestamps to find where the ~11 ms goes at 120 Hz.
