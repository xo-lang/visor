# macOS AppKit `NSWindow` Main-Thread Crash Under Xo's Fiber Scheduler

- **Status:** `Observed 2026-12-12` (`xo 0.60.0` on Apple Silicon macOS)

## Symptom
Launching Visor with `--gui` crashed immediately in `vui_init` with:
`NSInternalInconsistencyException: NSWindow should only be instantiated on the main thread!`
The stack trace showed `main` (`xo_f_entry_2emain__on__fiber`) executing on worker `Thread 2`, not macOS OS `Thread 0`.

## Root Cause
Xo's native runtime (`llrt`) executes `main` as a scheduled fiber on a worker thread rather than macOS `Thread 0`, while macOS AppKit enforces that `NSApplication`, `NSWindow`, and event dispatch run exclusively on the OS main thread.

## Fix
Moved the AppKit + Metal `CAMetalLayer` window loop into a lightweight standalone helper binary (`bin/visor-ui`, compiled from `ui/visor_ui_app.m` by `scripts/build.sh`) where `[NSApp run]` natively owns OS `Thread 0`:
- `ui/visor_ui.m` (`libvisorui.dylib`) transparently spawns `bin/visor-ui` via `posix_spawn` when `vui_init()` is called, passing an inherited Unix `socketpair` FD and a double-buffered POSIX shared memory region (`shm_open` + `mmap`, 2 × 32 MiB virtual slots).
- `vui_present()` writes the framebuffer into the next shared-memory slot and sends a 24-byte `VuiFrameMsg` header (`SO_NOSIGPIPE`, non-blocking); `visor-ui` blits straight to `CAMetalLayer` on its main thread.
- Keyboard, pointer, mouse button, window resize, occlusion/minimize, and window-close (`Cmd+Q` / red X) events stream back as 20-byte `vui_event` records drained by `vui_poll()` / `vui_next_event()`.
- Closing `bin/visor` closes the socketpair, causing `visor-ui` to terminate cleanly on EOF; `vui_close()` reaps the helper and unlinks the shared memory object.
- Keeps `bin/visor` 100% built by `xo build --entitlement=com.apple.security.hypervisor` with zero AppKit contention on vCPU threads and zero overhead in headless CLI/CI mode.
