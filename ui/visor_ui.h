// Thin Objective-C/Metal display shell for Visor's macOS desktop window.
// All VirtIO-GPU 2D logic lives in Xo; this shim only manages NSWindow + CAMetalLayer.
#ifndef VISOR_UI_H
#define VISOR_UI_H

#include <stdint.h>

// Initializes AppKit NSApplication + a Metal-backed NSWindow on the calling thread
// (must be macOS main thread when using --gui). Returns 0 on success.
int64_t vui_init(const char *title, int64_t width, int64_t height);

// Uploads a tightly packed BGRA8 (is_bgra=1) or RGBA8 (is_bgra=0) framebuffer
// to the Metal texture and presents it to the window's CAMetalLayer.
int64_t vui_present(const unsigned char *pixels, int64_t n,
                    int64_t width, int64_t height, int64_t is_bgra);

// Input and window events captured from AppKit.
// kind: 0 = none, 1 = key (code=macOS keycode, value=1 down / 0 up),
//       2 = pointer move (x, y in 0..32767 normalized window coords),
//       3 = mouse button (code=0 left / 1 right, value=1 down / 0 up),
//       4 = window resize (x=backing px width, y=backing px height, code=dpi),
//       5 = visibility change (value=1 visible / 0 hidden or miniaturized).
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

// Pumps pending AppKit events without blocking. Returns 1 while window is open,
// 0 if the user closed the window.
int64_t vui_poll(void);

// Pops the next captured keyboard/mouse/window event (kind == 0 when queue is empty).
vui_event vui_next_event(void);

// macOS pasteboard (clipboard) & workspace helpers.
int64_t vui_clipboard_change_count(void);
vui_bytes vui_get_clipboard(void);
int64_t vui_set_clipboard(const unsigned char *s, int64_t n);
int64_t vui_open_url(const char *url);

// CoreAudio (AudioQueue) S16LE PCM playback output for virtio-snd.
int64_t vui_audio_open(int64_t sample_rate, int64_t channels);
int64_t vui_audio_write(const unsigned char *pcm, int64_t n);
void vui_audio_close(void);

// Closes the window and releases Metal resources.
void vui_close(void);

#endif
