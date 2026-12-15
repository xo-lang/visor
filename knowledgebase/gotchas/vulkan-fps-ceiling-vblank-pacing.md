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

**Patched and verified (2026-12-15).**
- [patches/mesa-venus-win32-gdi-present-modes.patch](../../patches/mesa-venus-win32-gdi-present-modes.patch) adds IMMEDIATE and MAILBOX to `present_modes_gdi`. It also guards `vn_common.h`'s MSVC-only `typedef int pid_t`, which clashes with mingw's `_pid_t`.
- [scripts/build-guest-venus-icd.sh](../../scripts/build-guest-venus-icd.sh) cross-builds `vulkan_virtio.dll` for Windows ARM64 on macOS with llvm-mingw. It uses WDK/SDK NuGet headers for `d3d10umddi.h`/`d3dkmthk.h`/..., because mingw has none of the WDDM DDI headers.
- The pinned `utmapp/mesa` commit `68b837c` is the same `driverInfo` (`Mesa 26.1.0-devel (git-68b837cda8)`) as the installed `viogpu3d` v0.6 driver.
- In a Windows 11 guest, loaded side by side with `VK_DRIVER_FILES` (the loader ignores it in elevated processes):

| Driver | Present modes reported | vkcube FIFO | `--present_mode 0` (IMMEDIATE) | `--present_mode 1` (MAILBOX) |
|---|---|---|---|---|
| stock `viogpu3d` v0.6 | FIFO | 92.7 FPS | "Present mode specified is not supported" | same |
| patched | IMMEDIATE, MAILBOX, FIFO | 102.1 FPS | runs, 73.6 FPS | runs, 72.1 FPS |

As predicted, the new modes are not faster: FPS on this path swings 70-100 between runs. Their value is compatibility.

## Implications

## Implications

- This is not a regression. On a 60 Hz host display, the expected visible rate is 60.
- To benchmark guest GPU throughput, set `refresh_hz` above the host refresh (or use a 120 Hz ProMotion display). Even then, FIFO-only presentation and the roughly 11 ms per-frame path limit the result, so to measure raw Venus throughput, time an offscreen renderer or `vkcube --c N` with pacing off.

## Next experiments

- The present-mode patch stays local to Visor: the owner decided (2026-12-15) not to submit it to `utmapp/mesa` or upstream Mesa. The patched DLL is unsigned and only for testing.
- Real throughput fix: a zero-copy present path for Venus on Windows (for example, export the swapchain image as a blob scanout and present it via `viogpu3d` instead of a GDI CPU copy).
- Trace the per-frame Venus submit → `VIRTIO_GPU_CMD_SUBMIT_3D` → host fence path with `ui_presents` and fence timestamps to find where the ~11 ms goes at 120 Hz.
