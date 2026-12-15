// Thin Objective-C/Metal display shell for Visor's macOS desktop window.
// All VirtIO-GPU 2D logic lives in Xo; this shim manages NSWindow + CAMetalLayer
// (via the main-thread `bin/visor-ui` helper) and CoreAudio playback.
#ifndef VISOR_UI_H
#define VISOR_UI_H

#include <stdint.h>

// Initializes AppKit NSApplication + a Metal-backed NSWindow via bin/visor-ui.
// Returns 0 on success.
int64_t vui_init(const char *title, int64_t width, int64_t height);
int64_t vui_init_with_badge(const char *title, int64_t width, int64_t height, const char *os_badge);

// Uploads a tightly packed BGRA8 (is_bgra=1) or RGBA8 (is_bgra=0) framebuffer
// to the Metal texture and presents it to the window's CAMetalLayer.
int64_t vui_present(const unsigned char *pixels, int64_t n,
                    int64_t width, int64_t height, int64_t is_bgra);

// Writes a dirty scanline span directly into the zero-copy shared framebuffer (slot 0).
int64_t vui_fb_write_row(int64_t fb_w, int64_t fb_h, int64_t rx, int64_t ry,
                         const unsigned char *row, int64_t n);

// Writes a contiguous block of full-width scanlines into the zero-copy shared framebuffer (slot 0).
int64_t vui_fb_write_rows(int64_t fb_w, int64_t fb_h, int64_t ry,
                          const unsigned char *rows, int64_t n);

// Writes a tightly packed 2D rectangle (rw x rh BGRA/RGBA pixels) into the staged framebuffer in one call.
int64_t vui_fb_write_rect(int64_t fb_w, int64_t fb_h, int64_t rx, int64_t ry,
                          int64_t rw, int64_t rh, const unsigned char *rect, int64_t n);

// Presents the current zero-copy shared framebuffer (slot 0) with a 24-byte IPC notify.
int64_t vui_present_shm(int64_t width, int64_t height, int64_t is_bgra);

// Presents a zero-copy GPU-to-GPU IOSurface (BGRA8) by global IOSurfaceID with a 24-byte IPC notify.
int64_t vui_present_iosurface(uint32_t iosurface_id, int64_t width, int64_t height);

// Updates the GPU hardware cursor texture (64x64 BGRA8/RGBA8), hotspot, and live cursor position.
int64_t vui_set_cursor_image(int64_t width, int64_t height, int64_t is_bgra,
                             int64_t hot_x, int64_t hot_y,
                             const unsigned char *pixels, int64_t n);
int64_t vui_set_cursor_pos(int64_t x, int64_t y, int64_t visible);

// Updates the macOS window title live (e.g. "Visor — ARM64 [Paused]").
int64_t vui_set_title(const char *title);

// Updates the Devices menu CD-ROM Drive 1/2 label live (empty string = Empty tray).
int64_t vui_set_cdrom_state(int64_t drive, const char *label);

// Updates the floating file-transfer progress HUD overlay (percent 0..100, or < 0 to hide).
int64_t vui_set_transfer_progress(int64_t percent, const char *label);

// Notifies visor-ui of a ready guest drag-out filename (empty string clears candidate).
int64_t vui_set_drag_ready(const char *name);

// Notifies visor-ui that an NSFilePromiseProvider pull request completed (ok=1) or failed (ok=0).
int64_t vui_notify_drag_done(int64_t req_id, int64_t ok);

// Input, window, and menu events captured from AppKit.
// kind: 0 = none, 1 = key (code=macOS keycode, value=1 down / 0 up),
//       2 = pointer move (x, y in 0..32767 normalized window coords),
//       3 = mouse button (code=0 left / 1 right, value=1 down / 0 up),
//       4 = window resize (x=width, y=height, code=dpi),
//       5 = visibility change (value=1 visible / 0 hidden or miniaturized),
//       6 = scroll wheel (value=signed scroll delta),
//       7 = menu action (code=VUI_MENU_*, x/y=optional preset size; optional path via vui_last_event_path),
//       8 = display refresh rate change (code=refresh_hz, e.g. 60 or 120),
//       9 = host display vblank tick (code=refresh_hz, value=1 if frame presented, x/y=vblank_seq lo/hi).
typedef struct vui_event {
  int32_t kind;
  int32_t code;
  int32_t value;
  int32_t x;
  int32_t y;
} vui_event;

typedef struct vui_bytes {
  const void *p;
  int64_t n;
} vui_bytes;

// Blocks up to timeout_ms waiting for socket events from bin/visor-ui.
// Returns 1 if events/EOF are ready, 0 on timeout, -1 if closed.
int64_t vui_wait_events(int64_t timeout_ms);

// Pumps pending AppKit events without blocking. Returns 1 while window is open,
// 0 if the user closed the window.
int64_t vui_poll(void);

// Pops the next captured keyboard/mouse/window/menu event (kind == 0 when queue is empty).
vui_event vui_next_event(void);

// Returns the UTF-8 file/directory path attached to the most recently popped vui_event (if any).
vui_bytes vui_last_event_path(void);

// macOS pasteboard (clipboard) & workspace helpers.
int64_t vui_clipboard_change_count(void);
vui_bytes vui_get_clipboard(void);
int64_t vui_set_clipboard(const unsigned char *s, int64_t n);
vui_bytes vui_get_clipboard_files(void);
int64_t vui_set_clipboard_files(const unsigned char *paths, int64_t n);
int64_t vui_open_url(const char *url);

// CoreAudio (HAL AudioUnit) S16LE PCM playback output.
int64_t vui_audio_open(int64_t sample_rate, int64_t channels);
int64_t vui_audio_write(const unsigned char *pcm, int64_t n);
int64_t vui_audio_stat(int64_t which);
void vui_audio_close(void);

// Lock-free Metal display telemetry:
//   0=presents, 1=dropped_drawables, 2=coalesced_drops, 3=sent_frames,
//   4=vblank_seq, 5=display_hz, 6=display_visible.
int64_t vui_stat(int64_t which);

// Requests a VUI_EV_VBLANK ack on the next host CADisplayLink tick (lock-free SHM flag).
void vui_request_vblank_ack(void);

// Closes the window and releases resources.
void vui_close(void);

#endif
