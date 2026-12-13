// Standalone macOS AppKit + Metal display window helper for Visor (`bin/visor-ui`).
// Runs NSApplication/NSWindow on the OS main thread (Thread 0) so Xo's M:N fiber
// scheduler in `bin/visor` never touches AppKit from worker threads.
//
// IPC protocol (inherited Unix socketpair + POSIX shared memory double buffer):
//   Parent -> visor-ui: 24-byte VuiFrameMsg { magic, width, height, is_bgra, slot, bytes }
//   visor-ui -> Parent: 20-byte vui_event   { kind, code, value, x, y }
//                       (kind=99 signals window closed; EOF on socket exits visor-ui).

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

#import "visor_ui.h"

#define VUI_FRAME_MAGIC 0x56554946u /* 'VUIF' */
#define VUI_SHM_SLOT_BYTES (32u * 1024u * 1024u)
#define VUI_SHM_TOTAL_BYTES (2u * VUI_SHM_SLOT_BYTES)
#define VUI_EV_CLOSED 99

typedef struct {
  uint32_t magic;
  uint32_t width;
  uint32_t height;
  uint32_t is_bgra;
  uint32_t slot;
  uint32_t bytes;
} VuiFrameMsg;

static int g_sock_fd = -1;
static unsigned char *g_shm = NULL;
static NSWindow *g_window = nil;
static CAMetalLayer *g_layer = nil;
static id<MTLDevice> g_device = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLTexture> g_staging = nil;
static uint32_t g_tex_w = 0;
static uint32_t g_tex_h = 0;
static uint32_t g_tex_bgra = 1;
static BOOL g_closed = NO;

static void send_ev(vui_event e) {
  if (g_sock_fd < 0) return;
  const unsigned char *p = (const unsigned char *)&e;
  size_t left = sizeof(e);
  while (left > 0) {
    ssize_t n = write(g_sock_fd, p, left);
    if (n > 0) {
      p += n;
      left -= (size_t)n;
    } else if (n < 0 && errno == EINTR) {
      continue;
    } else {
      break;
    }
  }
}

static void present_frame(VuiFrameMsg msg) {
  if (!g_layer || !g_device || !g_queue || !g_shm || g_closed) return;
  if (msg.magic != VUI_FRAME_MAGIC || msg.slot > 1) return;
  if (msg.width == 0 || msg.height == 0 || msg.width > 8192 || msg.height > 8192) return;
  uint64_t need = (uint64_t)msg.width * (uint64_t)msg.height * 4ull;
  if (need > VUI_SHM_SLOT_BYTES || msg.bytes < need) return;

  @autoreleasepool {
    const unsigned char *pixels = g_shm + ((size_t)msg.slot * VUI_SHM_SLOT_BYTES);
    MTLPixelFormat fmt = msg.is_bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    if (!g_staging || g_tex_w != msg.width || g_tex_h != msg.height || g_tex_bgra != msg.is_bgra) {
      MTLTextureDescriptor *desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                             width:(NSUInteger)msg.width
                                                            height:(NSUInteger)msg.height
                                                         mipmapped:NO];
      desc.usage = MTLTextureUsageShaderRead;
      g_staging = [g_device newTextureWithDescriptor:desc];
      if (!g_staging) return;
      g_tex_w = msg.width;
      g_tex_h = msg.height;
      g_tex_bgra = msg.is_bgra;
      g_layer.pixelFormat = fmt;
      g_layer.contentsScale = 1.0;
      g_layer.drawableSize = CGSizeMake((CGFloat)msg.width, (CGFloat)msg.height);
    }

    MTLRegion region = MTLRegionMake2D(0, 0, (NSUInteger)msg.width, (NSUInteger)msg.height);
    [g_staging replaceRegion:region
                 mipmapLevel:0
                   withBytes:pixels
                 bytesPerRow:(NSUInteger)(msg.width * 4)];

    id<CAMetalDrawable> drawable = [g_layer nextDrawable];
    if (!drawable) return;

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    NSUInteger cw = MIN((NSUInteger)msg.width, drawable.texture.width);
    NSUInteger ch = MIN((NSUInteger)msg.height, drawable.texture.height);
    [blit copyFromTexture:g_staging
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(cw, ch, 1)
                toTexture:drawable.texture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
  }
}

static BOOL send_pointer_from_event(NSEvent *ev) {
  if (!g_window || !g_window.contentView || ev.window != g_window) return NO;
  NSPoint p = [g_window.contentView convertPoint:ev.locationInWindow fromView:nil];
  NSSize sz = g_window.contentView.bounds.size;
  if (sz.width <= 0 || sz.height <= 0) return NO;
  if (p.x < 0 || p.y < 0 || p.x > sz.width || p.y > sz.height) return NO;
  int32_t nx = (int32_t)((p.x / sz.width) * 32767.0);
  int32_t ny = (int32_t)(((sz.height - p.y) / sz.height) * 32767.0);
  if (nx < 0) nx = 0; if (nx > 32767) nx = 32767;
  if (ny < 0) ny = 0; if (ny > 32767) ny = 32767;
  vui_event e = {2, 0, 0, nx, ny};
  send_ev(e);
  return YES;
}

@interface VisorApplication : NSApplication
@end

@implementation VisorApplication
- (void)sendEvent:(NSEvent *)ev {
  NSEventType t = ev.type;
  if (t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) {
    // Allow Cmd+Q to quit the Visor window cleanly.
    if (t == NSEventTypeKeyDown && (ev.modifierFlags & NSEventModifierFlagCommand) != 0 &&
        ev.keyCode == 12 /* Q */) {
      [super sendEvent:ev];
      return;
    }
    vui_event e = {1, (int32_t)ev.keyCode, t == NSEventTypeKeyDown ? 1 : 0, 0, 0};
    send_ev(e);
    return; // suppress macOS system beep
  } else if (t == NSEventTypeFlagsChanged) {
    uint16_t kc = ev.keyCode;
    NSEventModifierFlags flags = ev.modifierFlags;
    int32_t down = -1;
    if (kc == 56 || kc == 60) {
      down = (flags & NSEventModifierFlagShift) != 0 ? 1 : 0;
    } else if (kc == 59 || kc == 62) {
      down = (flags & NSEventModifierFlagControl) != 0 ? 1 : 0;
    } else if (kc == 58 || kc == 61) {
      down = (flags & NSEventModifierFlagOption) != 0 ? 1 : 0;
    } else if (kc == 55 || kc == 54) {
      down = (flags & NSEventModifierFlagCommand) != 0 ? 1 : 0;
    } else if (kc == 57) {
      down = (flags & NSEventModifierFlagCapsLock) != 0 ? 1 : 0;
    }
    if (down >= 0) {
      vui_event e = {1, (int32_t)kc, down, 0, 0};
      send_ev(e);
    }
  } else if (t == NSEventTypeMouseMoved || t == NSEventTypeLeftMouseDragged ||
             t == NSEventTypeRightMouseDragged) {
    send_pointer_from_event(ev);
  } else if (t == NSEventTypeLeftMouseDown || t == NSEventTypeLeftMouseUp ||
             t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) {
    BOOL in_content = send_pointer_from_event(ev);
    if (in_content || t == NSEventTypeLeftMouseUp || t == NSEventTypeRightMouseUp) {
      int32_t btn = (t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) ? 1 : 0;
      int32_t down = (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown) ? 1 : 0;
      vui_event e = {3, btn, down, 0, 0};
      send_ev(e);
    }
  } else if (t == NSEventTypeScrollWheel && ev.window == g_window) {
    static double scroll_acc = 0.0;
    double dy = ev.hasPreciseScrollingDeltas ? (ev.scrollingDeltaY / 10.0) : ev.scrollingDeltaY;
    scroll_acc += dy;
    int32_t steps = (int32_t)scroll_acc;
    if (steps != 0) {
      scroll_acc -= (double)steps;
      if (steps > 12) steps = 12;
      if (steps < -12) steps = -12;
      vui_event e = {6, 0, steps, 0, 0};
      send_ev(e);
    }
  }
  [super sendEvent:ev];
}
@end

@interface VisorAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, copy) NSString *winTitle;
@property (nonatomic, assign) int winWidth;
@property (nonatomic, assign) int winHeight;
@end

@implementation VisorAppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

  // Minimal app menu so Cmd+Q works natively.
  NSMenu *menubar = [[NSMenu alloc] init];
  NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
  [menubar addItem:appMenuItem];
  [NSApp setMainMenu:menubar];
  NSMenu *appMenu = [[NSMenu alloc] init];
  NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Visor"
                                                    action:@selector(terminate:)
                                             keyEquivalent:@"q"];
  [appMenu addItem:quitItem];
  [appMenuItem setSubmenu:appMenu];

  g_device = MTLCreateSystemDefaultDevice();
  if (!g_device) {
    [NSApp terminate:nil];
    return;
  }
  g_queue = [g_device newCommandQueue];
  if (!g_queue) {
    [NSApp terminate:nil];
    return;
  }

  NSRect frame = NSMakeRect(0, 0, (CGFloat)self.winWidth, (CGFloat)self.winHeight);
  NSWindowStyleMask style = NSWindowStyleMaskTitled |
                            NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable |
                            NSWindowStyleMaskResizable;
  g_window = [[NSWindow alloc] initWithContentRect:frame
                                         styleMask:style
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
  g_window.delegate = self;
  g_window.title = self.winTitle ?: @"Visor — ARM64";
  g_window.acceptsMouseMovedEvents = YES;
  [g_window center];

  g_layer = [CAMetalLayer layer];
  g_layer.device = g_device;
  g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  g_layer.framebufferOnly = NO;
  g_layer.contentsScale = 1.0;
  g_layer.drawableSize = CGSizeMake((CGFloat)self.winWidth, (CGFloat)self.winHeight);

  NSView *view = g_window.contentView;
  view.layer = g_layer;
  view.wantsLayer = YES;

  [g_window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  // Background reader thread drains incoming VuiFrameMsg packets and dispatches
  // Metal presentation onto the main thread.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
    VuiFrameMsg msg;
    while (1) {
      unsigned char *p = (unsigned char *)&msg;
      size_t got = 0;
      while (got < sizeof(msg)) {
        ssize_t n = read(g_sock_fd, p + got, sizeof(msg) - got);
        if (n > 0) {
          got += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
          continue;
        } else {
          dispatch_async(dispatch_get_main_queue(), ^{
            g_closed = YES;
            [NSApp terminate:nil];
          });
          return;
        }
      }
      VuiFrameMsg copy = msg;
      dispatch_async(dispatch_get_main_queue(), ^{
        present_frame(copy);
      });
    }
  });
}

- (void)windowWillClose:(NSNotification *)notification {
  (void)notification;
  if (!g_closed) {
    g_closed = YES;
    vui_event e = {VUI_EV_CLOSED, 0, 0, 0, 0};
    send_ev(e);
  }
  [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  if (!g_closed) {
    g_closed = YES;
    vui_event e = {VUI_EV_CLOSED, 0, 0, 0, 0};
    send_ev(e);
  }
}

- (void)windowDidResize:(NSNotification *)notification {
  NSWindow *win = notification.object;
  if (!win || !win.contentView) return;
  NSSize sz = win.contentView.bounds.size;
  int32_t w = ((int32_t)sz.width) & ~7;
  int32_t h = ((int32_t)sz.height) & ~1;
  CGFloat scale = win.backingScaleFactor > 0 ? win.backingScaleFactor : 1.0;
  int32_t dpi = (int32_t)(scale * 96.0);
  if (w >= 640 && h >= 480) {
    vui_event e = {4, dpi, 0, w, h};
    send_ev(e);
  }
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
  (void)notification;
  vui_event e = {5, 0, 0, 0, 0};
  send_ev(e);
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
  (void)notification;
  vui_event e = {5, 0, 1, 0, 0};
  send_ev(e);
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
  NSWindow *win = notification.object;
  if (!win) return;
  int32_t visible = ((win.occlusionState & NSWindowOcclusionStateVisible) != 0 && !win.miniaturized) ? 1 : 0;
  vui_event e = {5, 0, visible, 0, 0};
  send_ev(e);
}
@end

int main(int argc, char **argv) {
  const char *shm_name = NULL;
  const char *title = "Visor — ARM64";
  int width = 1280;
  int height = 800;

  for (int i = 1; i + 1 < argc; i += 2) {
    if (strcmp(argv[i], "--fd") == 0) {
      g_sock_fd = atoi(argv[i + 1]);
    } else if (strcmp(argv[i], "--shm") == 0) {
      shm_name = argv[i + 1];
    } else if (strcmp(argv[i], "--title") == 0) {
      title = argv[i + 1];
    } else if (strcmp(argv[i], "--width") == 0) {
      width = atoi(argv[i + 1]);
    } else if (strcmp(argv[i], "--height") == 0) {
      height = atoi(argv[i + 1]);
    }
  }
  if (g_sock_fd < 0 || !shm_name) {
    fprintf(stderr, "visor-ui: internal helper launched by visor --gui\n");
    return 2;
  }

  int shm_fd = shm_open(shm_name, O_RDONLY, 0);
  if (shm_fd < 0) {
    perror("visor-ui: shm_open");
    return 1;
  }
  void *addr = mmap(NULL, VUI_SHM_TOTAL_BYTES, PROT_READ, MAP_SHARED, shm_fd, 0);
  close(shm_fd);
  if (addr == MAP_FAILED) {
    perror("visor-ui: mmap");
    return 1;
  }
  g_shm = (unsigned char *)addr;

  @autoreleasepool {
    [VisorApplication sharedApplication];
    VisorAppDelegate *del = [[VisorAppDelegate alloc] init];
    del.winTitle = [NSString stringWithUTF8String:title];
    del.winWidth = width > 64 ? width : 1280;
    del.winHeight = height > 64 ? height : 800;
    [NSApp setDelegate:del];
    [NSApp run];
  }

  munmap(g_shm, VUI_SHM_TOTAL_BYTES);
  close(g_sock_fd);
  return 0;
}
