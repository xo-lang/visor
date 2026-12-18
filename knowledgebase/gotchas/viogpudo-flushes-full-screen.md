# Windows viogpudo flushes the whole screen, and PNG encoding dominated screenshots

**Observed 2026-12-18** (Windows 11 ARM64 guest, 2D virtio-gpu, 1440x900, Visor v0.3.73).

## Symptom

- `WaitScreen` with `crop` returned `changed_rect` = the full 1440x900 for every change, even a
  blinking caret or the Start menu opening. The rectangle came from the union of
  virtio-gpu `RESOURCE_FLUSH` rectangles.
- `vm_screenshot` took ~159 ms. Profiling with the same frame showed `png.encode` (Default
  compression, 1.77 MB) at 157 ms of it.

## Cause

- The Windows `viogpudo` display-only driver issues `RESOURCE_FLUSH` (command 0x0104) for the
  whole scanout on every update, not for the damaged region. Flushes tell you *when* the
  screen changed, never *where*.
- PNG Default compression is slow on a 5 MB RGBA frame. JPEG q85 encodes the same frame in
  ~12 ms at 276 KB; PNG Speed is 50 ms / 1.9 MB.

## Fix / workaround

- Changed regions come from a pixel diff against the last frame the caller saw
  (`screen_diff_rect` in `vmm/screen_watch.xo`: whole-row compares, then 32-pixel chunks to
  find the x bounds), with `min_area` to ignore carets. Flush counting stays as the cheap
  "something changed" trigger. See [ADR 0027](../decisions/0027-screen-settle-watch-and-user-priority.md).
- Screenshots default to JPEG q85 (`format: "png"` when pixel-exact output matters).

Do not assume flush rectangles are tight on Linux either: check before relying on them.
