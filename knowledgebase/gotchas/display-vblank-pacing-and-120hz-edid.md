# Host `CADisplayLink` Vblank Pacing and Auto-Matched 120 Hz EDID

- **Status:** Observed 2026-12-14 (`v0.3.54` → next)
- **Affected components:** `ui/visor_ui_app.m`, `ui/visor_ui.m`, `ui/visor_ui.h`, `ui/ui.xo`, `virtio/gpu.xo`, `virtio/virtio_test.xo`, `vmm/vmconfig.xo`, `vmm/machine.xo`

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
   - Replaced `build_edid_128` with `build_edid(w, h, hz)` using VESA CVT Reduced Blanking (`hblank=80`, `vblank >= 460 µs`), rounded pixel clock (exact `120.00 Hz` at `1920x1080` and `2560x1440`), `60 Hz` fallback in DTD #2, raised range limits (`max H = 255 kHz`, `max pclk = 2550 MHz`), `120 Hz` Standard Timings (`1280x800@120`, `1920x1080@120`), and a 256-byte DisplayID 1.2/1.3 Type I extension block advertising up to 5 high-refresh modes across `1280x800`, `1920x1080`, `2560x1440`, `2560x1600`, and `3840x2160` whenever `hz > 60` (so guests get `120 Hz` at every desktop resolution, not only the initial `config.json` size).
   - Added `refresh_hz` to `VmConfig` (`0` = auto-match host display, explicit `60..240` overrides).

## Verification

- **Unit tests (`virtio/virtio_test.xo`):** Verified 128-byte `1920x1080@120` + `60 Hz` fallback DTD, 256-byte `3840x2160@120` DisplayID extension block + checksums, and `vblank_fences` park/supersede/retire/watchdog lifecycle (`31 passed, 0 failed`).
- **Live Fedora 45 clone (`1920x1080`, `refresh_hz: 120`, `gui: true`):** Linux `virtio-gpu` parsed `EDID len=128 DTD1=1920x1080@120.00Hz` + `DTD2=1920x1080@60.00Hz` into `card0-Virtual-1/modes`, with `ui_presents=2376`, `ui_vblanks=3430`, `ui_dropped_drawables=0`, and `pending_gpu_fences=0`.
- **Full suites:** `./scripts/test.sh` (101 unit tests + probes + EDK2/SMP) and `./scripts/test-3d.sh` (Tiers 1–3 + live GRUB + Fedora 3D desktop) all passed.
