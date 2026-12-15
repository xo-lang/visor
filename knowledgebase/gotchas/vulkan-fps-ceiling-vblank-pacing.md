# Windows Venus vkcube "62 FPS Ceiling" Is Host-Display vblank Pacing (Plus FIFO-Only)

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

## Implications

- This is not a regression. On a 60 Hz host display, the expected visible rate is 60.
- To benchmark guest GPU throughput, set `refresh_hz` above the host refresh (or use a 120 Hz ProMotion display). Even then, FIFO-only presentation and the roughly 11 ms per-frame path limit the result, so to measure raw Venus throughput, time an offscreen renderer or `vkcube --c N` with pacing off.

## Next experiments

- Expose MAILBOX/IMMEDIATE in the `viogpu3d` WSI path so uncapped benchmarks are possible.
- Trace the per-frame Venus submit → `VIRTIO_GPU_CMD_SUBMIT_3D` → host fence path with `ui_presents` and fence timestamps to find where the ~11 ms goes at 120 Hz.
