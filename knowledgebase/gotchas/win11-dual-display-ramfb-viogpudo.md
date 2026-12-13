# Windows 11 ARM64 Dual-Display (`ramfb` + `viogpudo.sys`) Mouse Offset & Cursor Visibility

- **Status:** `Observed 2026-12-12` (Live Windows 11 Pro ARM64 `10.0.26300.9457` Desktop with `--gui`)

## Symptom
1. Clicking around the `--gui` window highlighted random items, while clicking the Start button or right-clicking the Desktop appeared to do nothing.
2. Desktop icons (`Recycle Bin`, `Microsoft Edge`), the system tray (Ethernet/Speaker), and the Windows mouse cursor were missing from the `viogpudo.sys` display.

## Root Cause
1. **Dual-display Extended mode:** Because `bootmgfw.efi` requires `etc/ramfb` (`Microsoft Basic Display Adapter`, `800x600`) to boot while installed Windows 11 also loads `viogpudo.sys` (`virtio-gpu` 2D, `1024x768`), Windows 11 defaults to **Extended dual-monitor mode** (`1824 px` virtual desktop width). Desktop icons, the system tray, and newly opened menus/windows landed on the hidden `ramfb` monitor while absolute pointer coordinates `[0..32767]` spanned both monitors.
2. **`vioinput.sys` tablet vs. inbox xHCI USB HID mouse:** Routing absolute pointer events to `virtio-input` (`vioinput.sys`) instead of the enumerated xHCI USB HID absolute mouse (`USBXHCI.SYS` + `mouhid.sys`) also caused Windows to treat the pointer as a digitizer rather than a standard mouse.
3. **Unimplemented VirtIO-GPU `cursorq`:** `virtio/gpu.xo` previously completed `cursorq` descriptors without parsing `GPU_CMD_UPDATE_CURSOR` / `GPU_CMD_MOVE_CURSOR`.
4. **AppKit layer-hosting order:** `ui/visor_ui_app.m` set `view.wantsLayer = YES` before `view.layer = g_layer` (layer-backed instead of layer-hosting) and didn't filter `ev.window != g_window`.

## Fix
1. **Single-display Windows topology:** Run `DisplaySwitch.exe /internal` once inside Windows 11 (persisted in Windows' display configuration registry across reboots) so `ramfb` still boots UEFI/`bootmgfw.efi` cleanly, then Windows switches exclusively to `viogpudo.sys` as the sole primary display once the desktop loads.
2. **Prefer xHCI USB HID absolute mouse + move coalescing:** Added `XhciController.tablet_ready()` and consecutive move-report coalescing in `usb/xhci.xo` so `vmm/machine.xo` routes pointer movement and clicks through Windows' inbox `USBXHCI.SYS` + `mouhid.sys` whenever configured (falling back to `virtio-input` otherwise).
3. **VirtIO-GPU hardware cursor compositing:** Implemented `GPU_CMD_UPDATE_CURSOR` and `GPU_CMD_MOVE_CURSOR` in `virtio/gpu.xo` with `scanout_pixels_with_cursor()` alpha blending for both `--gui` Metal presentation and PNG screenshots.
4. **AppKit layer-hosting & window filtering:** Set `view.layer = g_layer` before `view.wantsLayer = YES` and ignored events where `ev.window != g_window` in `ui/visor_ui_app.m`.
5. **Verified:** Live Windows 11 Pro ARM64 Desktop shows the white Windows cursor, Recycle Bin, Edge, full system tray, right-click Desktop context menu, and left-click Start Menu at exact pixel coordinates.
