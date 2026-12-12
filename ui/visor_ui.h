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

// Pumps pending AppKit events without blocking. Returns 1 while window is open,
// 0 if the user closed the window.
int64_t vui_poll(void);

// Closes the window and releases Metal resources.
void vui_close(void);

#endif
