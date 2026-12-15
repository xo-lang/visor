# Host `CADisplayLink` Vblank Pacing and Auto-Matched 120 Hz EDID

- **Status:** Observed 2026-12-14 (`v0.3.54` → `v0.3.59`)
- **Affected components:** `ui/visor_ui_app.m`, `ui/visor_ui.m`, `ui/visor_ui.h`, `ui/ui.xo`, `hv/visor_virgl.c`, `virtio/gpu.xo`, `virtio/virtio_test.xo`, `vmm/vmconfig.xo`, `vmm/machine.xo`

## Symptom

On a 120 Hz host monitor (e.g. Dell 120 Hz / Apple ProMotion), Linux guests (Fedora 45 KWin Wayland) showed two frame-pacing artifacts:
1. **Gradual 60-on-120 clock drift:** Frame-time wobble started at `0.4–0.6 ms` and climbed to `1.4–1.6 ms` (up to 9 uneven frames/sec) over ~20 seconds as the guest's free-running 60 Hz software timer drifted against the physical 120 Hz monitor clock.
2. **Startup burst hitches (~16–24 ms):** For 1–2 seconds after opening a new guest window, burst scanout flushes raced against an unaligned host `8 ms` sleep and `dispatch_async(main_queue)` submits, occasionally exhausting `CAMetalLayer`'s 3-drawable pool and hitting the 16 ms retry timer.

## Root Cause

- `virtio/gpu.xo` hardcoded 60 Hz with truncated pixel clock (`59.9991 Hz` at 1080p) and `Max pixel clock = 300 MHz` in `build_edid_128()`, preventing Linux/Windows guests from matching 120 Hz monitors.
- `GPU_CMD_RESOURCE_FLUSH` retired its VirtIO completion immediately (~0.3 ms) instead of on the host monitor's hardware refresh, so KWin's frame cadence never phase-locked to the physical display.
- `visor-ui` presented frames via ad-hoc `dispatch_async(main_queue)` instead of a `CADisplayLink` locked to the window's `NSScreen`.

## Fix

1. **`CADisplayLink` presentation & vblank ack (`ui/visor_ui_app.m`, `ui/visor_ui.m`, `ui/visor_ui.h`, `ui/ui.xo`):**
   - Attached `[g_window displayLinkWithTarget:selector:]` with `preferredFrameRateRange` locked to `window.screen.maximumFramesPerSecond` (auto-pausing after ~250 ms idle for 0% idle CPU, with a 33 ms fallback if macOS suspends the display link during display sleep).
   - Recreates/retargets the `CADisplayLink` on `NSWindowDidChangeScreenNotification` / `NSWindowDidChangeScreenProfileNotification` and notifies `visor` via `EV_DISPLAY_HZ` (`kind=8`).
   - Emits `EV_VBLANK` (`kind=9`) on each hardware refresh whenever a frame was presented or `vui_request_vblank_ack()` was set in `VuiShmStats`.
2. **Vblank-aligned 3D `RESOURCE_FLUSH` fence completion (`virtio/gpu.xo`, `vmm/machine.xo`):**
   - Added `VirtioGpuIo.vblank_fences` with `complete_ctrl_outcome_vblank`, `retire_vblank_fences`, and `retire_stale_vblank_fences` (40 ms watchdog).
   - 3D scanout `RESOURCE_FLUSH` completions park until `EV_VBLANK` arrives (superseding any prior parked flush so double/triple-buffered compositors never stall, and retiring immediately when the window minimizes/hides or on device reset).
3. **Auto-matched 120 Hz CVT-RB + DisplayID 1.2/1.3 EDID (`virtio/gpu.xo`, `vmm/vmconfig.xo`, `vmm/machine.xo`):**
   - Replaced `build_edid_128` with `build_edid(w, h, hz)` using VESA CVT Reduced Blanking (`hblank=80`, `vblank >= 460 µs`), rounded pixel clock (exact `120.00 Hz` at `1920x1080` and `2560x1440`), `60 Hz` fallback in DTD #2, raised range limits (`max H = 255 kHz`, `max pclk = 2550 MHz`), `120 Hz` Standard Timings (`1280x800@120`, `1920x1080@120`), and a 256-byte DisplayID 1.2/1.3 Type I extension block advertising up to 5 high-refresh modes across `1280x800`, `1920x1080`, `2560x1440`, `2560x1600`, and `3840x2160` whenever `hz > 60` (so guests get `120 Hz` at every desktop resolution, not only the initial `config.json` size). When the native mode itself exceeds EDID 1.4's `655.35 MHz` base DTD ceiling (e.g. `3840x2160@120`), Block 0 DTD #1 is left as a dummy (`0x10`, `PixelClock == 0`) with bit 1 of byte 24 cleared and DisplayID carries both `@hz` (preferred) and `@60` fallback so Windows `viogpu3d.sys` `ParseEdidTiming()` falls through to DisplayID and latches `120 Hz` instead of stopping on a `60 Hz` base DTD.
   - Added `refresh_hz` to `VmConfig` (`0` = auto-match host display, explicit `60..240` overrides).
4. **Eliminate 120 Hz `VOP_CREATE_FENCE` / `vrend-sync` stalls and tighten vblank headroom (`hv/visor_virgl.c`, `ui/visor_ui_app.m`, `vmm/machine.xo`):**
   - `VOP_CREATE_FENCE` previously called `vr_create_fence()` + `vr_poll()`, which woke `virglrenderer`'s `vrend-sync` thread to execute blocking `glClientWaitSync(1s)` on a shared ANGLE Metal context solely to fire our no-op `cb_write_fence`. Whenever `plasmashell` or `kwin_wayland` had a pending GL query (`has_waiting_queries`), `vrend-sync` held `vrend_state.poll_mutex` and stalled `virgl_worker_main` up to `320 ms` (20–40 missed 120 Hz refreshes when new Vulkan windows opened). Replacing `vr_create_fence()` with direct `glFlush()` (~`70 µs`) followed by `vr_poll()` cut total slow RPC time from `834 ms` to `390 ms` and max fence stall from `320 ms` to `16.6 ms`.
   - `worker_present_iosurface()` now saves/restores the active `EGLContext` directly via `cb_make_current` without calling `vr_force_ctx_0()`, cutting EGL context switches from 4 to 2 per 120 Hz frame and keeping KWin's compositor context hot in `vrend`.
   - `onDisplayLink:` keeps `present_frame(latest)` **before** `emit_vblank_event(hz, have)` so `EV_VBLANK` stays strictly in phase with `CAMetalLayer` drawable commits (moving `emit_vblank_event` before `present_frame` in `v0.3.58` let the guest race ahead of triple-buffered IOSurface consumption and correlated with 120 Hz `vkcube` multi-refresh lockups on MacBook + external Dell 120 Hz). Keeps `CADisplayLink` warm for `1 s` of inactivity (up from `250 ms`), and uses an `8 ms` (1-refresh) drawable retry at `>= 100 Hz` instead of `16 ms`.
   - `VOP_CREATE_FENCE` skips `vr_poll()` on `ctx_id == 0` (`RESOURCE_FLUSH`) and rate-limits `vr_poll()` to `>= 4 ms` intervals on VirGL contexts (`VOP_XFER_FROM_3D` still polls immediately before every query readback), cutting cross-context `vrend_renderer_check_queries()` stalls in `VOP_CREATE_FENCE` (`14` stalls up to `122 ms` → `3` stalls max `12.8 ms`).
   - `gpu_ctrl_task` coalesces `gpu_kick_ch` to once per drained `ctrlq` batch (cap 16 cmds), cutting mid-batch `g_call_mu` contention between `VOP_PRESENT_IOSURFACE` and Venus `VOP_SUBMIT_3D` (`18.6 ms` lock wait → `< 0.3 ms`, `visor-present-slow` `count=0`).
   - `input_task` tightens the vblank watchdog from `25 ms` poll / `40 ms` max age (`~50 ms` = `19.9 FPS` fallback if `EV_VBLANK` stops arriving, previously starved whenever input arrived within 25 ms) to `12 ms` poll / `22 ms` max age checked on every wake.
   - Guarded `pace_vblank` with `host_hz == 0 || host_hz >= guest_hz - 5` so a slower host display never throttles a faster overridden guest refresh mode.
   - Added zero-overhead env-gated `VISOR_SLOW_RPC_US=<threshold>` logging in `run_rpc()`, `VOP_CREATE_FENCE` (`visor-fence-slow`), and `worker_present_iosurface` (`visor-present-slow`) for future frame-pacing diagnostics.

## Verification

- **Unit tests (`virtio/virtio_test.xo`):** Verified 128-byte `1920x1080@120` + `60 Hz` fallback DTD, 256-byte `3840x2160@120` DisplayID extension block + checksums, and `vblank_fences` park/supersede/retire/watchdog lifecycle (`31 passed, 0 failed`).
- **Live Fedora 45 clone (`1920x1080@120 Hz`):** VirGL steady-state wobble `0.17–0.23 ms` (`0` missed frames across secs 1–5), Zink `0.52–0.66 ms` (`1` missed frame across 720 frames), and 9/9 `vkcube --c 600` runs across Wayland, X11 FIFO, and X11 `FIFO_RELAXED` at `117.4–119.1 FPS` (`0` half-rate lockups, `op=23` max stall `320 ms` → `16.6 ms`).
- **Full suites:** `./scripts/test.sh` and `./scripts/test-3d.sh` (Tiers 1–3 + live GRUB + Fedora 3D desktop) all passed.
