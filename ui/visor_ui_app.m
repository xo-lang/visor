// Standalone macOS AppKit + Metal display window helper for Visor (`bin/visor-ui`).
// Runs NSApplication/NSWindow + macOS Menu Bar on the OS main thread (Thread 0)
// so Xo's M:N fiber scheduler in `bin/visor` never touches AppKit from worker threads.
//
// IPC protocol (inherited Unix socketpair + POSIX shared memory double buffer):
//   Parent -> visor-ui: 24-byte VuiFrameMsg
//     - magic == 'VUIF': framebuffer present (reads pixels from shm slot)
//     - magic == 'VUIT': set window title (followed by `bytes` UTF-8 title bytes)
//   visor-ui -> Parent: 20-byte vui_event { kind, code, value, x, y }
//     - kind == 7 (EV_MENU) with value > 0 is immediately followed by `value` UTF-8 path bytes.
//     - kind == 99 signals window closed; EOF on socket exits visor-ui.

#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

#import "visor_ui.h"

#define VUI_FRAME_MAGIC 0x56554946u /* 'VUIF' */
#define VUI_IOSURF_MAGIC 0x56494F53u /* 'VIOS' */
#define VUI_TITLE_MAGIC 0x56554954u /* 'VUIT' */
#define VUI_CURSOR_IMG_MAGIC 0x56554349u /* 'VUCI' */
#define VUI_CURSOR_POS_MAGIC 0x56554350u /* 'VUCP' */
#define VUI_CDROM_STATE_MAGIC 0x56434452u /* 'VCDR' */
#define VUI_XFER_PROGRESS_MAGIC 0x56584652u /* 'VXFR' */
#define VUI_DRAG_READY_MAGIC 0x56445247u /* 'VDRG' */
#define VUI_DRAG_DONE_MAGIC 0x5644444Eu /* 'VDDN' */
#define VUI_SHM_SLOT_BYTES (32u * 1024u * 1024u)
#define VUI_SHM_FB_BYTES (2u * VUI_SHM_SLOT_BYTES)
#define VUI_SHM_STATS_OFFSET VUI_SHM_FB_BYTES
#define VUI_SHM_STATS_BYTES 16384u
#define VUI_SHM_TOTAL_BYTES (VUI_SHM_FB_BYTES + VUI_SHM_STATS_BYTES)
#define VUI_EV_MENU 7
#define VUI_EV_DISPLAY_HZ 8
#define VUI_EV_VBLANK 9
#define VUI_EV_CLOSED 99

typedef struct {
  _Atomic uint64_t presents;
  _Atomic uint64_t dropped_drawables;
  _Atomic uint64_t coalesced_drops;
  _Atomic uint64_t vblank_seq;
  _Atomic uint32_t display_hz;
  _Atomic uint32_t display_visible;
  _Atomic uint32_t vblank_want_ack;
} VuiShmStats;

#define VUI_MENU_COPY 1
#define VUI_MENU_PASTE 2
#define VUI_MENU_SELECT_ALL 3
#define VUI_MENU_START_KEY 4
#define VUI_MENU_CTRL_ALT_DEL 5
#define VUI_MENU_PAUSE_TOGGLE 6
#define VUI_MENU_SHUTDOWN 7
#define VUI_MENU_FORCE_OFF 8
#define VUI_MENU_SAVE_SNAP 9
#define VUI_MENU_RESTORE_SNAP 10
#define VUI_MENU_SCREENSHOT 11
#define VUI_MENU_MOUNT_ISO 12
#define VUI_MENU_EJECT_ISO 13
#define VUI_MENU_OPEN_SHARE 14
#define VUI_MENU_RESET_SIZE 15
#define VUI_MENU_RES_PRESET 16
#define VUI_MENU_MOUNT_GUEST_TOOLS 17
#define VUI_MENU_RESTART 18
#define VUI_MENU_FORCE_RESTART 19
#define VUI_MENU_DROP_FILE 20
#define VUI_MENU_MOUNT_ISO_2 21
#define VUI_MENU_EJECT_ISO_2 22
#define VUI_MENU_EJECT_ALL_ISOS 23
#define VUI_MENU_DRAG_QUERY 24
#define VUI_MENU_DRAG_OUT_START 25
#define VUI_MENU_DRAG_OUT_PULL 26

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
static id<MTLBuffer> g_shm_buf = nil;
static id<MTLTexture> g_staging = nil;
static id<MTLTexture> g_cursor_tex = nil;
static id<MTLRenderPipelineState> g_cur_pso_bgra = nil;
static id<MTLRenderPipelineState> g_cur_pso_rgba = nil;
static uint32_t g_tex_w = 0;
static uint32_t g_tex_h = 0;
static uint32_t g_tex_bgra = 1;
static uint32_t g_cur_w = 0;
static uint32_t g_cur_h = 0;
static int32_t g_cur_x = 0;
static int32_t g_cur_y = 0;
static int g_cur_visible = 0;
static NSCursor *g_hidden_cursor = nil;
static NSCursor *g_native_guest_cursor = nil;
static BOOL g_guest_uses_hw_cursor = NO;
static BOOL g_native_cur_active = NO;
static unsigned char *g_cur_rgba_cache = NULL;
static uint32_t g_cur_cache_w = 0;
static uint32_t g_cur_cache_h = 0;
static uint32_t g_cur_hot_x = 0;
static uint32_t g_cur_hot_y = 0;
static BOOL g_cur_cache_premul = YES;
static int32_t g_last_sent_nx = -1;
static int32_t g_last_sent_ny = -1;
static VuiFrameMsg g_last_frame = {0, 0, 0, 1, 0, 0};
static BOOL g_closed = NO;
static BOOL g_paused = NO;
static CADisplayLink *g_display_link = nil;
static uint32_t g_display_hz = 60;
static BOOL g_window_visible = NO;
static BOOL g_dl_paused = YES;
static BOOL g_dl_wake_queued = NO;
static int g_dl_idle_ticks = 0;
static uint64_t g_dl_tick_gen = 0;
static BOOL g_dl_fallback_armed = NO;
static id<NSObject> g_ui_activity = nil;
static NSMenuItem *g_pause_item = nil;
static NSMenuItem *g_eject1_item = nil;
static NSMenuItem *g_eject2_item = nil;
static NSMenuItem *g_eject_all_item = nil;
static BOOL g_cdrom1_mounted = NO;
static BOOL g_cdrom2_mounted = NO;

// Floating file-transfer progress HUD overlay.
static NSVisualEffectView *g_hud_view = nil;
static NSTextField *g_hud_label = nil;
static NSProgressIndicator *g_hud_bar = nil;
static uint64_t g_hud_gen = 0;

// Windows -> Mac (and Windows VM -> Windows VM) native NSFilePromiseProvider drag-out state.
static BOOL g_lmb_down = NO;
static NSPoint g_lmb_down_pt = {0, 0};
static BOOL g_drag_queried = NO;
static BOOL g_drag_session_active = NO;
static int32_t g_drag_query_seq = 0;
static NSString *g_drag_out_name = nil;
static NSOperationQueue *g_promise_queue = nil;
static NSMutableDictionary<NSNumber *, void (^)(NSError *)> *g_promise_handlers = nil;
static pthread_mutex_t g_promise_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_next_pull_req_id = 1;

@interface VisorFilePromiseDelegate : NSObject <NSFilePromiseProviderDelegate, NSDraggingSource>
@end

static VisorFilePromiseDelegate *g_promise_delegate = nil;

static void setup_transfer_hud(NSView *parent) {
  if (!parent) return;
  CGFloat w = 360.0, h = 54.0;
  CGFloat x = (parent.bounds.size.width - w) * 0.5;
  if (x < 16.0) x = 16.0;
  NSVisualEffectView *hud = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(x, 22.0, w, h)];
  hud.material = NSVisualEffectMaterialHUDWindow;
  hud.blendingMode = NSVisualEffectBlendingModeWithinWindow;
  hud.state = NSVisualEffectStateActive;
  hud.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
  hud.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMaxYMargin;
  hud.wantsLayer = YES;
  hud.layer.cornerRadius = 12.0;
  hud.layer.masksToBounds = YES;
  hud.hidden = YES;

  NSTextField *lbl = [NSTextField labelWithString:@""];
  lbl.frame = NSMakeRect(14.0, 28.0, w - 28.0, 18.0);
  lbl.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
  lbl.textColor = [NSColor whiteColor];
  lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [hud addSubview:lbl];

  NSProgressIndicator *bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(14.0, 11.0, w - 28.0, 10.0)];
  bar.style = NSProgressIndicatorStyleBar;
  bar.indeterminate = NO;
  bar.minValue = 0.0;
  bar.maxValue = 100.0;
  bar.doubleValue = 0.0;
  [hud addSubview:bar];

  [parent addSubview:hud];
  g_hud_view = hud;
  g_hud_label = lbl;
  g_hud_bar = bar;
}

static void update_transfer_hud(int percent, NSString *label) {
  if (!g_hud_view) return;
  g_hud_gen++;
  uint64_t myGen = g_hud_gen;
  if (percent < 0) {
    g_hud_view.hidden = YES;
    return;
  }
  if (label && label.length > 0) {
    g_hud_label.stringValue = label;
  }
  g_hud_bar.doubleValue = (double)(percent > 100 ? 100 : percent);
  g_hud_view.hidden = NO;
  if (percent >= 100) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (g_hud_gen == myGen && g_hud_view) {
        g_hud_view.hidden = YES;
      }
    });
  }
}

static void complete_drag_promise(int32_t req_id, BOOL ok) {
  void (^handler)(NSError *) = nil;
  pthread_mutex_lock(&g_promise_mu);
  NSNumber *key = @(req_id);
  handler = g_promise_handlers[key];
  if (handler) {
    [g_promise_handlers removeObjectForKey:key];
  }
  pthread_mutex_unlock(&g_promise_mu);
  if (handler) {
    NSError *err = ok ? nil : [NSError errorWithDomain:@"VisorDragError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Guest file transfer failed"}];
    handler(err);
  }
}

static void update_cdrom_menu_items(int drive, NSString *label) {
  BOOL mounted = (label && label.length > 0);
  if (drive == 1) {
    g_cdrom1_mounted = mounted;
    if (g_eject1_item) {
      g_eject1_item.title = mounted
        ? [NSString stringWithFormat:@"Eject Drive 1: %@", label]
        : @"Drive 1: Empty";
      g_eject1_item.enabled = mounted;
    }
  } else if (drive == 2) {
    g_cdrom2_mounted = mounted;
    if (g_eject2_item) {
      g_eject2_item.title = mounted
        ? [NSString stringWithFormat:@"Eject Drive 2: %@", label]
        : @"Drive 2: Empty";
      g_eject2_item.enabled = mounted;
    }
  }
  if (g_eject_all_item) {
    g_eject_all_item.enabled = (g_cdrom1_mounted || g_cdrom2_mounted);
  }
}

static void write_all(const void *buf, size_t len) {
  if (g_sock_fd < 0 || !buf || len == 0) return;
  const unsigned char *p = (const unsigned char *)buf;
  size_t left = len;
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

static void send_ev(vui_event e) {
  write_all(&e, sizeof(e));
}

static void send_menu(int32_t code, int32_t x, int32_t y, NSString *path) {
  const char *utf8 = path ? [path UTF8String] : NULL;
  int32_t plen = 0;
  if (utf8) {
    size_t n = strlen(utf8);
    if (n > 1020) n = 1020;
    plen = (int32_t)n;
  }
  vui_event e = {VUI_EV_MENU, code, plen, x, y};
  write_all(&e, sizeof(e));
  if (plen > 0) {
    write_all(utf8, (size_t)plen);
  }
}

static void apply_aspect_ratio(uint32_t w, uint32_t h, BOOL resize_to_exact) {
  if (!g_window || w < 64 || h < 64) return;
  g_window.contentAspectRatio = NSMakeSize((CGFloat)w, (CGFloat)h);
  NSRect vis = g_window.screen ? g_window.screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
  NSSize cur = g_window.contentView.bounds.size;
  CGFloat target_w = resize_to_exact ? (CGFloat)w : cur.width;
  if (target_w < 640.0) target_w = (CGFloat)w;
  CGFloat max_w = vis.size.width - 40.0;
  CGFloat max_h = vis.size.height - 60.0;
  if (target_w > max_w) target_w = max_w;
  CGFloat target_h = target_w * ((CGFloat)h / (CGFloat)w);
  if (target_h > max_h) {
    target_h = max_h;
    target_w = target_h * ((CGFloat)w / (CGFloat)h);
  }
  [g_window setContentSize:NSMakeSize(floor(target_w), floor(target_h))];
}

static void init_metal_cursor_pipelines(void) {
  if (!g_device) return;
  NSString *src =
      @"#include <metal_stdlib>\n"
       "using namespace metal;\n"
       "struct CurOut { float4 pos [[position]]; float2 uv; };\n"
       "vertex CurOut cur_vs(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {\n"
       "  const float2 q[4] = { float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0), float2(1.0, 1.0) };\n"
       "  float2 uv = q[vid];\n"
       "  float2 sp = rect.xy + uv * rect.zw;\n"
       "  CurOut o;\n"
       "  o.pos = float4(sp.x * 2.0 - 1.0, 1.0 - sp.y * 2.0, 0.0, 1.0);\n"
       "  o.uv = uv;\n"
       "  return o;\n"
       "}\n"
       "fragment float4 cur_fs(CurOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {\n"
       "  constexpr sampler s(mag_filter::nearest, min_filter::nearest);\n"
       "  return tex.sample(s, in.uv);\n"
       "}\n";
  NSError *err = nil;
  id<MTLLibrary> lib = [g_device newLibraryWithSource:src options:nil error:&err];
  if (!lib) return;
  id<MTLFunction> vs = [lib newFunctionWithName:@"cur_vs"];
  id<MTLFunction> fs = [lib newFunctionWithName:@"cur_fs"];
  if (!vs || !fs) return;

  MTLPixelFormat fmts[2] = {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm};
  for (int i = 0; i < 2; i++) {
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = vs;
    pd.fragmentFunction = fs;
    pd.colorAttachments[0].pixelFormat = fmts[i];
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    id<MTLRenderPipelineState> pso = [g_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (i == 0) g_cur_pso_bgra = pso;
    else g_cur_pso_rgba = pso;
  }
}

static pthread_mutex_t g_frame_mu = PTHREAD_MUTEX_INITIALIZER;
static VuiFrameMsg g_pending_frame;
static int g_has_pending_frame = 0;
static int g_present_scheduled = 0;

static NSRect visor_fb_rect_in_view(NSSize sz) {
  if (sz.width <= 0 || sz.height <= 0) return NSZeroRect;
  CGFloat rx = 0.0, ry = 0.0, rw = sz.width, rh = sz.height;
  uint32_t fw = g_tex_w > 0 ? g_tex_w : g_last_frame.width;
  uint32_t fh = g_tex_h > 0 ? g_tex_h : g_last_frame.height;
  if (fw > 0 && fh > 0) {
    CGFloat viewAspect = sz.width / sz.height;
    CGFloat fbAspect = (CGFloat)fw / (CGFloat)fh;
    if (viewAspect > fbAspect + 0.001) {
      rw = sz.height * fbAspect;
      rx = (sz.width - rw) * 0.5;
    } else if (viewAspect + 0.001 < fbAspect) {
      rh = sz.width / fbAspect;
      ry = (sz.height - rh) * 0.5;
    }
  }
  return NSMakeRect(rx, ry, rw, rh);
}

static NSCursor *ensure_hidden_cursor(void) {
  if (!g_hidden_cursor) {
    NSImage *blank = [[NSImage alloc] initWithSize:NSMakeSize(1.0, 1.0)];
    g_hidden_cursor = [[NSCursor alloc] initWithImage:blank hotSpot:NSZeroPoint];
  }
  return g_hidden_cursor;
}

static void schedule_coalesced_present_locked(void);

static void sync_native_cursor_active(void) {
  BOOL active = (g_native_guest_cursor != nil && g_window != nil && g_window.isKeyWindow && !g_paused && !g_drag_session_active);
  pthread_mutex_lock(&g_frame_mu);
  BOOL changed = (g_native_cur_active != active);
  g_native_cur_active = active;
  if (changed && (g_last_frame.magic == VUI_FRAME_MAGIC || g_last_frame.magic == VUI_IOSURF_MAGIC)) {
    g_pending_frame = g_last_frame;
    g_has_pending_frame = 1;
    schedule_coalesced_present_locked();
  }
  pthread_mutex_unlock(&g_frame_mu);
}

static void refresh_cursor_rects(void) {
  sync_native_cursor_active();
  if (g_window && g_window.contentView) {
    [g_window invalidateCursorRectsForView:g_window.contentView];
  }
}

static void rebuild_native_guest_cursor(void) {
  if (!g_cur_rgba_cache || g_cur_cache_w == 0 || g_cur_cache_h == 0) {
    g_native_guest_cursor = nil;
    refresh_cursor_rects();
    return;
  }
  @autoreleasepool {
    CGFloat scale = 1.0;
    if (g_window && g_window.contentView && g_tex_w > 0) {
      NSRect fb = visor_fb_rect_in_view(g_window.contentView.bounds.size);
      if (fb.size.width > 0.0) {
        scale = fb.size.width / (CGFloat)g_tex_w;
      }
    }
    if (scale < 0.25) scale = 0.25;
    if (scale > 4.0) scale = 4.0;

    NSBitmapFormat bfmt = g_cur_cache_premul ? (NSBitmapFormat)0 : NSBitmapFormatAlphaNonpremultiplied;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:(NSInteger)g_cur_cache_w
                      pixelsHigh:(NSInteger)g_cur_cache_h
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                    bitmapFormat:bfmt
                     bytesPerRow:(NSInteger)(g_cur_cache_w * 4u)
                    bitsPerPixel:32];
    if (!rep || !rep.bitmapData) {
      g_native_guest_cursor = nil;
      refresh_cursor_rects();
      return;
    }
    memcpy(rep.bitmapData, g_cur_rgba_cache, (size_t)g_cur_cache_w * (size_t)g_cur_cache_h * 4u);
    NSSize ptSz = NSMakeSize((CGFloat)g_cur_cache_w * scale, (CGFloat)g_cur_cache_h * scale);
    NSImage *img = [[NSImage alloc] initWithSize:ptSz];
    [img addRepresentation:rep];
    CGFloat hx = (CGFloat)(g_cur_hot_x < g_cur_cache_w ? g_cur_hot_x : (g_cur_cache_w - 1u)) * scale;
    CGFloat hy = (CGFloat)(g_cur_hot_y < g_cur_cache_h ? g_cur_hot_y : (g_cur_cache_h - 1u)) * scale;
    g_native_guest_cursor = [[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(hx, hy)];
    refresh_cursor_rects();
  }
}

static void update_cursor_texture(uint32_t w, uint32_t h, uint32_t is_bgra,
                                  uint32_t hot_x, uint32_t hot_y,
                                  const unsigned char *pixels) {
  if (!g_device || !pixels || w == 0 || h == 0 || w > 256 || h > 256) return;
  @autoreleasepool {
    MTLPixelFormat fmt = is_bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    if (!g_cursor_tex || g_cur_w != w || g_cur_h != h || g_cursor_tex.pixelFormat != fmt) {
      MTLTextureDescriptor *desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                             width:(NSUInteger)w
                                                            height:(NSUInteger)h
                                                         mipmapped:NO];
      desc.usage = MTLTextureUsageShaderRead;
      g_cursor_tex = [g_device newTextureWithDescriptor:desc];
      if (!g_cursor_tex) return;
      g_cur_w = w;
      g_cur_h = h;
    }
    MTLRegion r = MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h);
    [g_cursor_tex replaceRegion:r mipmapLevel:0 withBytes:pixels bytesPerRow:(NSUInteger)(w * 4)];

    size_t nbytes = (size_t)w * (size_t)h * 4u;
    unsigned char *rgba = (unsigned char *)malloc(nbytes);
    if (rgba) {
      BOOL premul = YES;
      size_t npx = (size_t)w * (size_t)h;
      for (size_t i = 0; i < npx; i++) {
        size_t o = i * 4u;
        unsigned char cr = is_bgra ? pixels[o + 2] : pixels[o + 0];
        unsigned char cg = pixels[o + 1];
        unsigned char cb = is_bgra ? pixels[o + 0] : pixels[o + 2];
        unsigned char ca = pixels[o + 3];
        rgba[o + 0] = cr;
        rgba[o + 1] = cg;
        rgba[o + 2] = cb;
        rgba[o + 3] = ca;
        if (cr > ca || cg > ca || cb > ca) premul = NO;
      }
      free(g_cur_rgba_cache);
      g_cur_rgba_cache = rgba;
      g_cur_cache_w = w;
      g_cur_cache_h = h;
      g_cur_hot_x = hot_x;
      g_cur_hot_y = hot_y;
      g_cur_cache_premul = premul;
      g_guest_uses_hw_cursor = YES;
      rebuild_native_guest_cursor();
    }
  }
}

#define VUI_IOSURF_CACHE_CAP 4
static uint32_t g_iosurf_sid[VUI_IOSURF_CACHE_CAP] = {0};
static uint32_t g_iosurf_w[VUI_IOSURF_CACHE_CAP] = {0};
static uint32_t g_iosurf_h[VUI_IOSURF_CACHE_CAP] = {0};
static IOSurfaceRef g_iosurf_ref[VUI_IOSURF_CACHE_CAP] = {NULL};
static id<MTLTexture> g_iosurf_tex[VUI_IOSURF_CACHE_CAP] = {nil};
static int g_iosurf_next = 0;

static id<MTLTexture> lookup_iosurface_tex(uint32_t sid, uint32_t w, uint32_t h) {
  if (!g_device || sid == 0 || w == 0 || h == 0) return nil;
  for (int i = 0; i < VUI_IOSURF_CACHE_CAP; i++) {
    if (g_iosurf_sid[i] == sid && g_iosurf_w[i] == w && g_iosurf_h[i] == h && g_iosurf_tex[i] != nil) {
      return g_iosurf_tex[i];
    }
  }
  IOSurfaceRef surf = IOSurfaceLookup((IOSurfaceID)sid);
  if (!surf) return nil;
  uint32_t sw = (uint32_t)IOSurfaceGetWidth(surf);
  uint32_t sh = (uint32_t)IOSurfaceGetHeight(surf);
  if (sw < w || sh < h) {
    CFRelease(surf);
    return nil;
  }
  MTLTextureDescriptor *desc =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                         width:(NSUInteger)sw
                                                        height:(NSUInteger)sh
                                                     mipmapped:NO];
  desc.usage = MTLTextureUsageShaderRead;
  desc.storageMode = MTLStorageModeShared;
  id<MTLTexture> tex = [g_device newTextureWithDescriptor:desc iosurface:surf plane:0];
  if (!tex) {
    CFRelease(surf);
    return nil;
  }
  int idx = g_iosurf_next % VUI_IOSURF_CACHE_CAP;
  g_iosurf_next++;
  if (g_iosurf_ref[idx]) {
    CFRelease(g_iosurf_ref[idx]);
  }
  g_iosurf_sid[idx] = sid;
  g_iosurf_w[idx] = w;
  g_iosurf_h[idx] = h;
  g_iosurf_ref[idx] = surf;
  g_iosurf_tex[idx] = tex;
  return tex;
}

static void present_frame(VuiFrameMsg msg) {
  if (!g_layer || !g_device || !g_queue || g_closed) return;
  BOOL is_iosurf = (msg.magic == VUI_IOSURF_MAGIC);
  if (msg.width == 0 || msg.height == 0 || msg.width > 8192 || msg.height > 8192) return;
  if (!is_iosurf) {
    if (!g_shm || msg.magic != VUI_FRAME_MAGIC || msg.slot > 1) return;
    uint64_t need = (uint64_t)msg.width * (uint64_t)msg.height * 4ull;
    if (need > VUI_SHM_SLOT_BYTES || msg.bytes < need) return;
  } else if (msg.slot == 0) {
    return;
  }

  @autoreleasepool {
    id<MTLTexture> ioTex = nil;
    if (is_iosurf) {
      ioTex = lookup_iosurface_tex(msg.slot, msg.width, msg.height);
      if (!ioTex) return;
    }
    const unsigned char *pixels = is_iosurf ? NULL : (g_shm + ((size_t)msg.slot * VUI_SHM_SLOT_BYTES));
    MTLPixelFormat fmt = (is_iosurf || msg.is_bgra) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    uint32_t bgra_flag = (is_iosurf || msg.is_bgra) ? 1u : 0u;
    BOOL size_changed = (g_tex_w != msg.width || g_tex_h != msg.height);
    if (size_changed || g_tex_bgra != bgra_flag || (!is_iosurf && !g_shm_buf && !g_staging)) {
      if (!is_iosurf && !g_shm_buf) {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                               width:(NSUInteger)msg.width
                                                              height:(NSUInteger)msg.height
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        g_staging = [g_device newTextureWithDescriptor:desc];
        if (!g_staging) return;
      }
      g_tex_w = msg.width;
      g_tex_h = msg.height;
      g_tex_bgra = bgra_flag;
      g_layer.pixelFormat = fmt;
      g_layer.contentsScale = 1.0;
      g_layer.drawableSize = CGSizeMake((CGFloat)msg.width, (CGFloat)msg.height);
      if (size_changed) {
        apply_aspect_ratio(msg.width, msg.height, NO);
        if (g_cur_rgba_cache) {
          rebuild_native_guest_cursor();
        } else {
          refresh_cursor_rects();
        }
      }
    }

    id<CAMetalDrawable> drawable = [g_layer nextDrawable];
    if (!drawable) {
      if (g_shm) {
        VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
        atomic_fetch_add_explicit(&st->dropped_drawables, 1, memory_order_relaxed);
      }
      if (g_window && g_window.visible && !g_window.miniaturized) {
        uint64_t retry_ms = (g_display_hz >= 100) ? 8ull : 16ull;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retry_ms * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
          pthread_mutex_lock(&g_frame_mu);
          if (!g_has_pending_frame && (g_last_frame.magic == VUI_FRAME_MAGIC || g_last_frame.magic == VUI_IOSURF_MAGIC)) {
            g_pending_frame = g_last_frame;
            g_has_pending_frame = 1;
            schedule_coalesced_present_locked();
          }
          pthread_mutex_unlock(&g_frame_mu);
        });
      }
      return;
    }

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    NSUInteger cw = MIN((NSUInteger)msg.width, drawable.texture.width);
    NSUInteger ch = MIN((NSUInteger)msg.height, drawable.texture.height);
    if (ioTex) {
      // Zero-copy GPU-to-GPU blit from ANGLE Metal IOSurface directly to CAMetalDrawable!
      [blit copyFromTexture:ioTex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(cw, ch, 1)
                  toTexture:drawable.texture
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
    } else if (g_shm_buf) {
      // Zero-copy Apple Silicon unified-memory GPU blit straight from POSIX SHM!
      [blit copyFromBuffer:g_shm_buf
              sourceOffset:(NSUInteger)msg.slot * (NSUInteger)VUI_SHM_SLOT_BYTES
         sourceBytesPerRow:(NSUInteger)(msg.width * 4)
       sourceBytesPerImage:(NSUInteger)(msg.width * msg.height * 4)
                sourceSize:MTLSizeMake(cw, ch, 1)
                 toTexture:drawable.texture
          destinationSlice:0
          destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
    } else {
      MTLRegion region = MTLRegionMake2D(0, 0, (NSUInteger)msg.width, (NSUInteger)msg.height);
      [g_staging replaceRegion:region
                   mipmapLevel:0
                     withBytes:pixels
                   bytesPerRow:(NSUInteger)(msg.width * 4)];
      [blit copyFromTexture:g_staging
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(cw, ch, 1)
                  toTexture:drawable.texture
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [blit endEncoding];

    // GPU hardware cursor overlay (zero CPU alpha-blending or framebuffer copy on mouse move).
    // Skipped when macOS WindowServer is natively rendering the guest cursor via NSCursor.
    int cur_vis = 0;
    int32_t cx = 0, cy = 0;
    BOOL native_cur = NO;
    pthread_mutex_lock(&g_frame_mu);
    cur_vis = g_cur_visible;
    cx = g_cur_x;
    cy = g_cur_y;
    native_cur = g_native_cur_active;
    pthread_mutex_unlock(&g_frame_mu);

    id<MTLRenderPipelineState> pso = bgra_flag ? g_cur_pso_bgra : g_cur_pso_rgba;
    if (!native_cur && cur_vis && g_cursor_tex && g_cur_w > 0 && g_cur_h > 0 && pso && cw > 0 && ch > 0) {
      MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
      rpd.colorAttachments[0].texture = drawable.texture;
      rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
      rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
      [enc setRenderPipelineState:pso];
      float rect[4] = {
        (float)cx / (float)cw,
        (float)cy / (float)ch,
        (float)g_cur_w / (float)cw,
        (float)g_cur_h / (float)ch,
      };
      [enc setVertexBytes:rect length:sizeof(rect) atIndex:0];
      [enc setFragmentTexture:g_cursor_tex atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
      [enc endEncoding];
    }

    [cb presentDrawable:drawable];
    [cb commit];
    if (g_shm) {
      VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
      atomic_fetch_add_explicit(&st->presents, 1, memory_order_relaxed);
    }
  }
}

static uint32_t query_window_refresh_hz(NSWindow *win) {
  NSScreen *scr = (win && win.screen) ? win.screen : [NSScreen mainScreen];
  NSInteger fps = scr ? scr.maximumFramesPerSecond : 60;
  if (fps < 60) fps = 60;
  if (fps > 240) fps = 240;
  return (uint32_t)fps;
}

static void update_display_visible_shm(BOOL vis) {
  pthread_mutex_lock(&g_frame_mu);
  g_window_visible = vis;
  pthread_mutex_unlock(&g_frame_mu);
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    atomic_store_explicit(&st->display_visible, vis ? 1u : 0u, memory_order_release);
  }
}

static void emit_vblank_event(uint32_t hz, int presented) {
  uint64_t seq = 0;
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    seq = atomic_fetch_add_explicit(&st->vblank_seq, 1, memory_order_release) + 1;
  }
  vui_event ev = {
    VUI_EV_VBLANK,
    (int32_t)hz,
    presented ? 1 : 0,
    (int32_t)(seq & 0xffffffffu),
    (int32_t)(seq >> 32),
  };
  send_ev(ev);
}

static void schedule_coalesced_present_locked(void) {
  if (!g_has_pending_frame) return;
  // When CADisplayLink is active on a visible window, let its hardware vblank tick
  // drive present_frame() once per refresh — eliminating nextDrawable burst stalls
  // and phase-locking guest frames directly to the display (e.g. 120 Hz Dell / ProMotion).
  if (g_display_link && g_window_visible) {
    g_dl_idle_ticks = 0;
    if (g_dl_paused && !g_dl_wake_queued) {
      g_dl_wake_queued = YES;
      dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&g_frame_mu);
        g_dl_wake_queued = NO;
        g_dl_paused = NO;
        g_dl_idle_ticks = 0;
        pthread_mutex_unlock(&g_frame_mu);
        if (g_display_link && !g_closed) {
          g_display_link.paused = NO;
        }
      });
    }
    // Safety net: if macOS suspends CADisplayLink (e.g. display sleep / full occlusion
    // before occlusionState updates), flush the pending frame after 33 ms so presentation
    // never stalls.
    if (!g_dl_fallback_armed) {
      g_dl_fallback_armed = YES;
      uint64_t expected_gen = g_dl_tick_gen;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 33 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        VuiFrameMsg latest;
        int have = 0;
        uint32_t hz = 60;
        pthread_mutex_lock(&g_frame_mu);
        g_dl_fallback_armed = NO;
        if (g_has_pending_frame && g_dl_tick_gen == expected_gen) {
          latest = g_pending_frame;
          g_has_pending_frame = 0;
          have = 1;
          hz = g_display_hz;
        }
        pthread_mutex_unlock(&g_frame_mu);
        if (have) {
          present_frame(latest);
          emit_vblank_event(hz, 1);
        }
      });
    }
    return;
  }
  if (!g_present_scheduled) {
    g_present_scheduled = 1;
    dispatch_async(dispatch_get_main_queue(), ^{
      VuiFrameMsg latest;
      int have = 0;
      uint32_t hz = 60;
      pthread_mutex_lock(&g_frame_mu);
      if (g_has_pending_frame) {
        latest = g_pending_frame;
        g_has_pending_frame = 0;
        have = 1;
        hz = g_display_hz;
      }
      g_present_scheduled = 0;
      pthread_mutex_unlock(&g_frame_mu);
      if (have) {
        present_frame(latest);
        emit_vblank_event(hz, 1);
      }
    });
  }
}

static BOOL send_pointer_from_event(NSEvent *ev) {
  if (!g_window || !g_window.contentView || ev.window != g_window) return NO;
  NSPoint p = [g_window.contentView convertPoint:ev.locationInWindow fromView:nil];
  NSSize sz = g_window.contentView.bounds.size;
  if (sz.width <= 0 || sz.height <= 0) return NO;
  if (p.x < 0 || p.y < 0 || p.x > sz.width || p.y > sz.height) return NO;

  // Map pointer into the exact kCAGravityResizeAspect framebuffer sub-rect so letterbox
  // bars (e.g. 16:9 guest in a 16:10 window or fullscreen) never offset the cursor.
  NSRect fb = visor_fb_rect_in_view(sz);
  CGFloat u = (p.x - fb.origin.x) / fb.size.width;
  CGFloat v = (fb.origin.y + fb.size.height - p.y) / fb.size.height;
  if (u < 0.0) u = 0.0; if (u > 1.0) u = 1.0;
  if (v < 0.0) v = 0.0; if (v > 1.0) v = 1.0;

  int32_t nx = (int32_t)(u * 32767.0 + 0.5);
  int32_t ny = (int32_t)(v * 32767.0 + 0.5);
  if (nx < 0) nx = 0; if (nx > 32767) nx = 32767;
  if (ny < 0) ny = 0; if (ny > 32767) ny = 32767;
  if (ev.type == NSEventTypeMouseMoved && nx == g_last_sent_nx && ny == g_last_sent_ny) {
    return YES;
  }
  g_last_sent_nx = nx;
  g_last_sent_ny = ny;
  vui_event e = {2, 0, 0, nx, ny};
  send_ev(e);
  return YES;
}

static BOOL is_menu_shortcut(NSEvent *ev) {
  NSEventModifierFlags flags = ev.modifierFlags;
  if ((flags & NSEventModifierFlagCommand) == 0) return NO;
  BOOL opt = (flags & NSEventModifierFlagOption) != 0;
  BOOL ctrl = (flags & NSEventModifierFlagControl) != 0;
  uint16_t kc = ev.keyCode;
  // Bare Cmd shortcuts: Q(12), C(8), V(9), A(0), O(31), 0(29)
  if (!opt && !ctrl && (kc == 12 || kc == 8 || kc == 9 || kc == 0 || kc == 31 || kc == 29)) {
    return YES;
  }
  // Option+Cmd (+ optional Shift) shortcuts: P(35), S(1), R(15)
  if (opt && !ctrl && (kc == 35 || kc == 1 || kc == 15)) {
    return YES;
  }
  // Control+Cmd shortcut: F(3) Toggle Full Screen
  if (ctrl && !opt && kc == 3) {
    return YES;
  }
  return NO;
}

static uint16_t g_cmd_pending_kc = 0;      // 55 (Left Cmd) or 54 (Right Cmd) deferred while held
static BOOL g_cmd_sent_to_guest = NO;      // YES once flushed to guest for a non-menu key/click
static BOOL g_cmd_consumed_by_menu = NO;   // YES once a Visor Cmd shortcut (e.g. Cmd+V) fired
static BOOL g_lshift_down = NO, g_rshift_down = NO;
static BOOL g_lctrl_down = NO, g_rctrl_down = NO;
static BOOL g_lopt_down = NO, g_ropt_down = NO;

static void flush_pending_cmd_down(void) {
  if (g_cmd_pending_kc != 0 && !g_cmd_sent_to_guest && !g_cmd_consumed_by_menu) {
    vui_event ce = {1, (int32_t)g_cmd_pending_kc, 1, 0, 0};
    send_ev(ce);
    g_cmd_sent_to_guest = YES;
  }
}

static void cancel_pending_cmd(void) {
  if (g_cmd_sent_to_guest && g_cmd_pending_kc != 0) {
    vui_event ce = {1, (int32_t)g_cmd_pending_kc, 0, 0, 0};
    send_ev(ce);
  }
  g_cmd_pending_kc = 0;
  g_cmd_sent_to_guest = NO;
  g_cmd_consumed_by_menu = NO;
}

static void release_all_modifiers(void) {
  cancel_pending_cmd();
  if (g_lshift_down) { vui_event e = {1, 56, 0, 0, 0}; send_ev(e); g_lshift_down = NO; }
  if (g_rshift_down) { vui_event e = {1, 60, 0, 0, 0}; send_ev(e); g_rshift_down = NO; }
  if (g_lctrl_down)  { vui_event e = {1, 59, 0, 0, 0}; send_ev(e); g_lctrl_down = NO; }
  if (g_rctrl_down)  { vui_event e = {1, 62, 0, 0, 0}; send_ev(e); g_rctrl_down = NO; }
  if (g_lopt_down)   { vui_event e = {1, 58, 0, 0, 0}; send_ev(e); g_lopt_down = NO; }
  if (g_ropt_down)   { vui_event e = {1, 61, 0, 0, 0}; send_ev(e); g_ropt_down = NO; }
}

static void reconcile_modifiers(NSEventModifierFlags flags) {
  if ((flags & NSEventModifierFlagShift) == 0) {
    if (g_lshift_down) { vui_event e = {1, 56, 0, 0, 0}; send_ev(e); g_lshift_down = NO; }
    if (g_rshift_down) { vui_event e = {1, 60, 0, 0, 0}; send_ev(e); g_rshift_down = NO; }
  }
  if ((flags & NSEventModifierFlagControl) == 0) {
    if (g_lctrl_down) { vui_event e = {1, 59, 0, 0, 0}; send_ev(e); g_lctrl_down = NO; }
    if (g_rctrl_down) { vui_event e = {1, 62, 0, 0, 0}; send_ev(e); g_rctrl_down = NO; }
  }
  if ((flags & NSEventModifierFlagOption) == 0) {
    if (g_lopt_down) { vui_event e = {1, 58, 0, 0, 0}; send_ev(e); g_lopt_down = NO; }
    if (g_ropt_down) { vui_event e = {1, 61, 0, 0, 0}; send_ev(e); g_ropt_down = NO; }
  }
  if ((flags & NSEventModifierFlagCommand) == 0 && g_cmd_pending_kc != 0) {
    cancel_pending_cmd();
  }
}

@interface VisorApplication : NSApplication
@end

@implementation VisorApplication
- (void)sendEvent:(NSEvent *)ev {
  // Let modal NSOpenPanel / NSSavePanel handle its own keyboard/mouse events normally.
  if (self.modalWindow != nil) {
    [super sendEvent:ev];
    return;
  }
  NSEventType t = ev.type;
  if (t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) {
    if (is_menu_shortcut(ev)) {
      if (g_cmd_sent_to_guest && g_cmd_pending_kc != 0) {
        vui_event ce = {1, (int32_t)g_cmd_pending_kc, 0, 0, 0};
        send_ev(ce);
        g_cmd_sent_to_guest = NO;
      }
      g_cmd_consumed_by_menu = YES;
      if (t == NSEventTypeKeyDown) {
        [super sendEvent:ev];
      }
      return;
    }
    if (t == NSEventTypeKeyDown) {
      reconcile_modifiers(ev.modifierFlags);
      flush_pending_cmd_down();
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
      if (kc == 56) g_lshift_down = (down != 0); else g_rshift_down = (down != 0);
    } else if (kc == 59 || kc == 62) {
      down = (flags & NSEventModifierFlagControl) != 0 ? 1 : 0;
      if (kc == 59) g_lctrl_down = (down != 0); else g_rctrl_down = (down != 0);
    } else if (kc == 58 || kc == 61) {
      down = (flags & NSEventModifierFlagOption) != 0 ? 1 : 0;
      if (kc == 58) g_lopt_down = (down != 0); else g_ropt_down = (down != 0);
    } else if (kc == 55 || kc == 54) {
      // Defer Command (Super/Win) until we know it is not a Visor menu shortcut (Cmd+V/C/A/Q/...).
      // Prevents Cmd+V from holding Super while pasting text or popping open GNOME Activities / Windows Start.
      BOOL isDown = (flags & NSEventModifierFlagCommand) != 0;
      if (isDown) {
        g_cmd_pending_kc = kc;
        g_cmd_sent_to_guest = NO;
        g_cmd_consumed_by_menu = NO;
      } else {
        uint16_t rel_kc = g_cmd_pending_kc != 0 ? g_cmd_pending_kc : kc;
        if (g_cmd_sent_to_guest) {
          vui_event eUp = {1, (int32_t)rel_kc, 0, 0, 0};
          send_ev(eUp);
        } else if (!g_cmd_consumed_by_menu && g_cmd_pending_kc != 0) {
          vui_event eDown = {1, (int32_t)rel_kc, 1, 0, 0};
          vui_event eUp = {1, (int32_t)rel_kc, 0, 0, 0};
          send_ev(eDown);
          send_ev(eUp);
        }
        g_cmd_pending_kc = 0;
        g_cmd_sent_to_guest = NO;
        g_cmd_consumed_by_menu = NO;
      }
    } else if (kc == 57) {
      // Caps Lock on macOS emits FlagsChanged on toggle; send a clean momentary tap
      // (down + up) so the guest toggles Caps Lock without holding the key stuck down.
      vui_event eDown = {1, (int32_t)kc, 1, 0, 0};
      vui_event eUp = {1, (int32_t)kc, 0, 0, 0};
      send_ev(eDown);
      send_ev(eUp);
    }
    if (down >= 0) {
      vui_event e = {1, (int32_t)kc, down, 0, 0};
      send_ev(e);
    }
  } else if (t == NSEventTypeMouseMoved || t == NSEventTypeLeftMouseDragged ||
             t == NSEventTypeRightMouseDragged) {
    if (t == NSEventTypeLeftMouseDragged && g_lmb_down && !g_drag_session_active &&
        g_window && g_window.contentView && ev.window == g_window) {
      NSPoint p = [g_window.contentView convertPoint:ev.locationInWindow fromView:nil];
      NSRect bounds = g_window.contentView.bounds;
      if (!g_drag_queried) {
        CGFloat dx = p.x - g_lmb_down_pt.x;
        CGFloat dy = p.y - g_lmb_down_pt.y;
        if ((dx * dx + dy * dy) >= 36.0) {
          g_drag_queried = YES;
          g_drag_query_seq++;
          send_menu(VUI_MENU_DRAG_QUERY, g_drag_query_seq, 0, nil);
        }
      }
      if (!NSPointInRect(p, bounds) && g_drag_out_name && g_drag_out_name.length > 0 && g_promise_delegate) {
        NSString *fname = [g_drag_out_name copy];
        g_drag_session_active = YES;
        refresh_cursor_rects();
        g_lmb_down = NO;
        send_menu(VUI_MENU_DRAG_OUT_START, 0, 0, nil);

        NSString *ext = [fname pathExtension];
        UTType *ut = (ext.length > 0) ? [UTType typeWithFilenameExtension:ext] : nil;
        if (!ut) ut = UTTypeData;
        NSFilePromiseProvider *prov = [[NSFilePromiseProvider alloc] initWithFileType:ut.identifier delegate:g_promise_delegate];
        prov.userInfo = fname;
        NSDraggingItem *dragItem = [[NSDraggingItem alloc] initWithPasteboardWriter:prov];
        NSImage *icon = [[NSWorkspace sharedWorkspace] iconForContentType:ut];
        icon.size = NSMakeSize(48.0, 48.0);
        [dragItem setDraggingFrame:NSMakeRect(p.x - 24.0, p.y - 24.0, 48.0, 48.0) contents:icon];
        [g_window.contentView beginDraggingSessionWithItems:@[dragItem] event:ev source:g_promise_delegate];
        return;
      }
    }
    send_pointer_from_event(ev);
  } else if (t == NSEventTypeLeftMouseDown || t == NSEventTypeLeftMouseUp ||
             t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) {
    BOOL in_content = send_pointer_from_event(ev);
    if (t == NSEventTypeLeftMouseDown && in_content && g_window && g_window.contentView) {
      g_lmb_down = YES;
      g_lmb_down_pt = [g_window.contentView convertPoint:ev.locationInWindow fromView:nil];
      g_drag_queried = NO;
      g_drag_session_active = NO;
      g_drag_out_name = nil;
    } else if (t == NSEventTypeLeftMouseUp) {
      g_lmb_down = NO;
      g_drag_queried = NO;
      g_drag_session_active = NO;
    }
    if (in_content || t == NSEventTypeLeftMouseUp || t == NSEventTypeRightMouseUp) {
      int32_t btn = (t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) ? 1 : 0;
      int32_t down = (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown) ? 1 : 0;
      if (down && in_content) {
        reconcile_modifiers(ev.modifierFlags);
        flush_pending_cmd_down();
      }
      vui_event e = {3, btn, down, 0, 0};
      send_ev(e);
    }
  } else if (t == NSEventTypeScrollWheel && ev.window == g_window) {
    reconcile_modifiers(ev.modifierFlags);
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

@implementation VisorFilePromiseDelegate

- (NSString *)filePromiseProvider:(NSFilePromiseProvider *)filePromiseProvider
                  fileNameForType:(NSString *)fileType {
  (void)fileType;
  NSString *name = [filePromiseProvider.userInfo isKindOfClass:[NSString class]] ? (NSString *)filePromiseProvider.userInfo : nil;
  return (name && name.length > 0) ? name : @"file";
}

- (void)filePromiseProvider:(NSFilePromiseProvider *)filePromiseProvider
          writePromiseToURL:(NSURL *)url
          completionHandler:(void (^)(NSError * _Nullable))completionHandler {
  (void)filePromiseProvider;
  if (!url || !url.isFileURL || url.path.length == 0) {
    completionHandler([NSError errorWithDomain:@"VisorDragError" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Invalid destination URL"}]);
    return;
  }
  pthread_mutex_lock(&g_promise_mu);
  int32_t req_id = g_next_pull_req_id++;
  g_promise_handlers[@(req_id)] = [completionHandler copy];
  pthread_mutex_unlock(&g_promise_mu);
  send_menu(VUI_MENU_DRAG_OUT_PULL, req_id, 0, url.path);
}

- (NSOperationQueue *)operationQueueForFilePromiseProvider:(NSFilePromiseProvider *)filePromiseProvider {
  (void)filePromiseProvider;
  return g_promise_queue;
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session
sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
  (void)session;
  (void)context;
  return NSDragOperationCopy;
}

- (void)draggingSession:(NSDraggingSession *)session
           endedAtPoint:(NSPoint)screenPoint
              operation:(NSDragOperation)operation {
  (void)session;
  (void)screenPoint;
  (void)operation;
  g_drag_session_active = NO;
  g_drag_out_name = nil;
  refresh_cursor_rects();
}

@end

@interface VisorDropView : NSView <NSDraggingDestination>
@end

@implementation VisorDropView

- (void)resetCursorRects {
  [super resetCursorRects];
  if (!g_window || g_paused || g_drag_session_active || !g_window.isKeyWindow || g_tex_w == 0) {
    [self addCursorRect:self.bounds cursor:[NSCursor arrowCursor]];
    return;
  }
  NSRect fb = visor_fb_rect_in_view(self.bounds.size);
  if (fb.size.width <= 0.0 || fb.size.height <= 0.0) {
    [self addCursorRect:self.bounds cursor:[NSCursor arrowCursor]];
    return;
  }
  NSCursor *cur = nil;
  if (g_guest_uses_hw_cursor) {
    if (g_cur_visible && g_native_guest_cursor) {
      cur = g_native_guest_cursor;
    } else if (!g_cur_visible) {
      cur = ensure_hidden_cursor();
    }
  } else {
    // Guest renders its own software cursor into the framebuffer (e.g. Windows 11 HWCursor=0):
    // hide the duplicate macOS cursor over the active framebuffer so there is no trailing gap.
    cur = ensure_hidden_cursor();
  }
  if (cur) {
    [self addCursorRect:fb cursor:cur];
  } else {
    [self addCursorRect:self.bounds cursor:[NSCursor arrowCursor]];
  }
}

static NSArray<NSString *> *dropped_regular_files(NSPasteboard *pb) {
  if (!pb) return @[];
  NSDictionary *opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
  NSArray *urls = [pb readObjectsForClasses:@[[NSURL class]] options:opts];
  if (!urls || urls.count == 0) return @[];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSMutableArray<NSString *> *out = [NSMutableArray array];
  for (id obj in urls) {
    if (![obj isKindOfClass:[NSURL class]]) continue;
    NSURL *u = (NSURL *)obj;
    if (!u.isFileURL || u.path.length == 0) continue;
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:u.path isDirectory:&isDir] && !isDir) {
      [out addObject:u.path];
    }
  }
  return out;
}

static BOOL pasteboard_has_droppable_items(NSPasteboard *pb) {
  if (!pb) return NO;
  if (dropped_regular_files(pb).count > 0) return YES;
  NSArray *promises = [pb readObjectsForClasses:@[[NSFilePromiseReceiver class]] options:nil];
  return promises && promises.count > 0;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
  if (g_promise_delegate && [sender draggingSource] == g_promise_delegate) return NSDragOperationNone;
  if (!pasteboard_has_droppable_items([sender draggingPasteboard])) return NSDragOperationNone;
  if (g_layer) {
    g_layer.borderWidth = 3.0;
    g_layer.borderColor = [[NSColor controlAccentColor] CGColor];
  }
  return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
  (void)sender;
  if (g_layer) g_layer.borderWidth = 0.0;
}

- (void)draggingEnded:(id<NSDraggingInfo>)sender {
  (void)sender;
  if (g_layer) g_layer.borderWidth = 0.0;
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
  if (g_promise_delegate && [sender draggingSource] == g_promise_delegate) return NO;
  return pasteboard_has_droppable_items([sender draggingPasteboard]);
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
  if (g_layer) g_layer.borderWidth = 0.0;
  if (g_promise_delegate && [sender draggingSource] == g_promise_delegate) return NO;
  NSPasteboard *pb = [sender draggingPasteboard];
  NSArray<NSString *> *files = dropped_regular_files(pb);
  if (files.count > 0) {
    for (NSString *path in files) {
      send_menu(VUI_MENU_DROP_FILE, 0, 0, path);
    }
    return YES;
  }
  // Support NSFilePromiseReceiver (enables direct Windows VM 1 -> Windows VM 2 drag-and-drop
  // as well as dragging promised files from Safari/Mail/Photos directly into Windows).
  NSArray *promises = [pb readObjectsForClasses:@[[NSFilePromiseReceiver class]] options:nil];
  if (!promises || promises.count == 0) return NO;
  NSString *stagePath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"visor-promise-drop"];
  [[NSFileManager defaultManager] createDirectoryAtPath:stagePath withIntermediateDirectories:YES attributes:nil error:nil];
  NSURL *stageURL = [NSURL fileURLWithPath:stagePath isDirectory:YES];
  for (id obj in promises) {
    if (![obj isKindOfClass:[NSFilePromiseReceiver class]]) continue;
    NSFilePromiseReceiver *recv = (NSFilePromiseReceiver *)obj;
    [recv receivePromisedFilesAtDestination:stageURL options:@{} operationQueue:g_promise_queue reader:^(NSURL *fileURL, NSError *err) {
      if (!err && fileURL && fileURL.isFileURL && fileURL.path.length > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
          send_menu(VUI_MENU_DROP_FILE, 0, 0, fileURL.path);
        });
      }
    }];
  }
  return YES;
}
@end

@interface VisorAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, copy) NSString *winTitle;
@property (nonatomic, copy) NSString *osBadge;
@property (nonatomic, assign) int winWidth;
@property (nonatomic, assign) int winHeight;
@end

@implementation VisorAppDelegate

- (void)refreshDisplayLinkForce:(BOOL)forceRecreate notifyGuest:(BOOL)notifyGuest {
  if (!g_window || g_closed) return;
  uint32_t hz = query_window_refresh_hz(g_window);
  BOOL hzChanged = (hz != g_display_hz);
  pthread_mutex_lock(&g_frame_mu);
  g_display_hz = hz;
  pthread_mutex_unlock(&g_frame_mu);
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    atomic_store_explicit(&st->display_hz, hz, memory_order_release);
  }

  if (forceRecreate || !g_display_link) {
    if (g_display_link) {
      [g_display_link invalidate];
      g_display_link = nil;
    }
    CADisplayLink *dl = [g_window displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
    if (dl) {
      dl.preferredFrameRateRange = CAFrameRateRangeMake((float)hz, (float)hz, (float)hz);
      dl.paused = NO;
      [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
      pthread_mutex_lock(&g_frame_mu);
      g_display_link = dl;
      g_dl_paused = NO;
      g_dl_idle_ticks = 0;
      pthread_mutex_unlock(&g_frame_mu);
    }
  } else if (hzChanged && g_display_link) {
    g_display_link.preferredFrameRateRange = CAFrameRateRangeMake((float)hz, (float)hz, (float)hz);
  }

  if (notifyGuest && hzChanged) {
    vui_event ev = {VUI_EV_DISPLAY_HZ, (int32_t)hz, 0, 0, 0};
    send_ev(ev);
  }
}

- (void)onDisplayLink:(CADisplayLink *)link {
  (void)link;
  if (g_closed) return;
  VuiFrameMsg latest;
  int have = 0;
  uint32_t hz = 60;
  pthread_mutex_lock(&g_frame_mu);
  g_dl_tick_gen++;
  hz = g_display_hz;
  if (g_has_pending_frame) {
    latest = g_pending_frame;
    g_has_pending_frame = 0;
    have = 1;
    g_dl_idle_ticks = 0;
  } else {
    g_dl_idle_ticks++;
  }
  pthread_mutex_unlock(&g_frame_mu);

  if (have) {
    present_frame(latest);
  }

  uint32_t want_ack = 0;
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    want_ack = atomic_exchange_explicit(&st->vblank_want_ack, 0u, memory_order_acq_rel);
  }
  // Emit the vblank ack AFTER present_frame() commits the Metal blit so the guest
  // compositor stays strictly in phase with CAMetalLayer drawable presentation and never
  // races ahead of IOSurface triple-buffer consumption on 120 Hz displays.
  if (have || want_ack) {
    emit_vblank_event(hz, have);
  } else {
    if (g_shm) {
      VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
      atomic_fetch_add_explicit(&st->vblank_seq, 1, memory_order_release);
    }
    int idle_limit = (int)hz;
    if (idle_limit < 60) idle_limit = 60;
    pthread_mutex_lock(&g_frame_mu);
    if (!g_has_pending_frame && g_dl_idle_ticks >= idle_limit) {
      g_dl_paused = YES;
      if (g_display_link) g_display_link.paused = YES;
    }
    pthread_mutex_unlock(&g_frame_mu);
  }
}

- (void)windowDidBecomeKey:(NSNotification *)note { (void)note; refresh_cursor_rects(); }
- (void)windowDidResignKey:(NSNotification *)note { (void)note; release_all_modifiers(); refresh_cursor_rects(); }
- (void)windowDidChangeScreen:(NSNotification *)note {
  (void)note;
  [self refreshDisplayLinkForce:YES notifyGuest:YES];
}
- (void)windowDidChangeScreenProfile:(NSNotification *)note {
  (void)note;
  [self refreshDisplayLinkForce:NO notifyGuest:YES];
}
- (void)windowDidResize:(NSNotification *)note {
  (void)note;
  if (g_cur_rgba_cache) {
    rebuild_native_guest_cursor();
  } else {
    refresh_cursor_rects();
  }
}
- (void)applicationDidResignActive:(NSNotification *)note { (void)note; release_all_modifiers(); refresh_cursor_rects(); }

- (void)onMenuCopy:(id)sender { (void)sender; send_menu(VUI_MENU_COPY, 0, 0, nil); }
- (void)onMenuPaste:(id)sender { (void)sender; send_menu(VUI_MENU_PASTE, 0, 0, nil); }
- (void)onMenuSelectAll:(id)sender { (void)sender; send_menu(VUI_MENU_SELECT_ALL, 0, 0, nil); }
- (void)onMenuStartKey:(id)sender { (void)sender; send_menu(VUI_MENU_START_KEY, 0, 0, nil); }
- (void)onMenuCtrlAltDel:(id)sender { (void)sender; send_menu(VUI_MENU_CTRL_ALT_DEL, 0, 0, nil); }
- (void)onMenuShutdown:(id)sender { (void)sender; send_menu(VUI_MENU_SHUTDOWN, 0, 0, nil); }
- (void)onMenuRestart:(id)sender { (void)sender; send_menu(VUI_MENU_RESTART, 0, 0, nil); }
- (void)onMenuForceOff:(id)sender {
  (void)sender;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = @"Force Power Off Virtual Machine?";
  alert.informativeText = @"Forcing power off immediately stops the VM without shutting down the guest OS and could cause unsaved work or disk data loss.";
  NSButton *btnForce = [alert addButtonWithTitle:@"Force Power Off"];
  btnForce.hasDestructiveAction = YES;
  [alert addButtonWithTitle:@"Cancel"];
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    send_menu(VUI_MENU_FORCE_OFF, 0, 0, nil);
  }
}
- (void)onMenuForceRestart:(id)sender {
  (void)sender;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = @"Force Restart Virtual Machine?";
  alert.informativeText = @"Forcing a restart immediately resets the VM without shutting down the guest OS and could cause unsaved work or disk data loss.";
  NSButton *btnForce = [alert addButtonWithTitle:@"Force Restart"];
  btnForce.hasDestructiveAction = YES;
  [alert addButtonWithTitle:@"Cancel"];
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    send_menu(VUI_MENU_FORCE_RESTART, 0, 0, nil);
  }
}
- (void)onMenuMountGuestTools:(id)sender {
  (void)sender;
  send_menu(VUI_MENU_MOUNT_GUEST_TOOLS, 0, 0, nil);
}

- (void)onMenuEjectIso:(id)sender { (void)sender; send_menu(VUI_MENU_EJECT_ISO, 0, 0, nil); }
- (void)onMenuEjectIso2:(id)sender { (void)sender; send_menu(VUI_MENU_EJECT_ISO_2, 0, 0, nil); }
- (void)onMenuEjectAllIsos:(id)sender { (void)sender; send_menu(VUI_MENU_EJECT_ALL_ISOS, 0, 0, nil); }
- (void)onMenuOpenShare:(id)sender { (void)sender; send_menu(VUI_MENU_OPEN_SHARE, 0, 0, nil); }

- (void)onMenuPauseToggle:(id)sender {
  (void)sender;
  g_paused = !g_paused;
  if (g_pause_item) {
    g_pause_item.title = g_paused ? @"Resume VM" : @"Pause VM";
  }
  refresh_cursor_rects();
  send_menu(VUI_MENU_PAUSE_TOGGLE, 0, 0, nil);
}

- (void)onMenuSaveSnap:(id)sender {
  (void)sender;
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.title = @"Save Visor VM Snapshot";
  panel.prompt = @"Save Snapshot";
  panel.nameFieldStringValue = @"visor-snapshot";
  panel.canCreateDirectories = YES;
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    send_menu(VUI_MENU_SAVE_SNAP, 0, 0, panel.URL.path);
  }
}

- (void)onMenuRestoreSnap:(id)sender {
  (void)sender;
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.title = @"Restore Visor VM Snapshot";
  panel.prompt = @"Restore";
  panel.canChooseFiles = NO;
  panel.canChooseDirectories = YES;
  panel.allowsMultipleSelection = NO;
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    send_menu(VUI_MENU_RESTORE_SNAP, 0, 0, panel.URL.path);
  }
}

- (void)onMenuScreenshot:(id)sender {
  (void)sender;
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.title = @"Save VM Screenshot";
  panel.prompt = @"Save PNG";
  panel.nameFieldStringValue = @"visor-screenshot.png";
  if (@available(macOS 11.0, *)) {
    panel.allowedContentTypes = @[UTTypePNG];
  }
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    send_menu(VUI_MENU_SCREENSHOT, 0, 0, panel.URL.path);
  }
}

- (void)mountIsoForDrive:(int)drive {
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.title = [NSString stringWithFormat:@"Mount ISO Image in CD-ROM Drive %d", drive];
  panel.prompt = @"Mount ISO";
  panel.canChooseFiles = YES;
  panel.canChooseDirectories = NO;
  panel.allowsMultipleSelection = NO;
  if (@available(macOS 11.0, *)) {
    UTType *isoType = [UTType typeWithFilenameExtension:@"iso"];
    if (isoType) panel.allowedContentTypes = @[isoType];
  }
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    send_menu(drive == 2 ? VUI_MENU_MOUNT_ISO_2 : VUI_MENU_MOUNT_ISO, 0, 0, panel.URL.path);
  }
}

- (void)onMenuMountIso:(id)sender {
  (void)sender;
  [self mountIsoForDrive:1];
}

- (void)onMenuMountIso2:(id)sender {
  (void)sender;
  [self mountIsoForDrive:2];
}

- (void)onMenuResetSize:(id)sender {
  (void)sender;
  uint32_t w = g_tex_w >= 64 ? g_tex_w : (uint32_t)self.winWidth;
  uint32_t h = g_tex_h >= 64 ? g_tex_h : (uint32_t)self.winHeight;
  apply_aspect_ratio(w, h, YES);
  [g_window center];
}

void visor_run_install_cli_dialog(NSWindow *parentWin) {
  NSString *exePath = [[NSProcessInfo processInfo] arguments].firstObject;
  if (!exePath || exePath.length == 0) {
    exePath = [[NSBundle mainBundle] executablePath];
  }
  NSString *visorBin = [[exePath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"visor"];
  if (![[NSFileManager defaultManager] isExecutableFileAtPath:visorBin]) {
    NSAlert *err = [[NSAlert alloc] init];
    err.alertStyle = NSAlertStyleWarning;
    err.messageText = @"Visor CLI binary not found";
    err.informativeText = [NSString stringWithFormat:@"Expected executable at %@", visorBin];
    if (parentWin) {
      [err beginSheetModalForWindow:parentWin completionHandler:nil];
    } else {
      [err runModal];
    }
    return;
  }
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:visorBin];
    task.arguments = @[@"install-cli"];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = outPipe;
    NSError *launchErr = nil;
    BOOL ok = [task launchAndReturnError:&launchErr];
    NSData *data = nil;
    int status = -1;
    if (ok) {
      data = [[outPipe fileHandleForReading] readDataToEndOfFile];
      [task waitUntilExit];
      status = task.terminationStatus;
    }
    NSString *msg = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    msg = [msg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!ok && launchErr) {
      msg = launchErr.localizedDescription;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      NSAlert *alert = [[NSAlert alloc] init];
      if (ok && status == 0) {
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = @"Command Line Tool Installed";
        alert.informativeText = msg.length > 0 ? msg : @"The `visor` CLI has been linked onto your PATH.";
      } else {
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"Could Not Install Command Line Tool";
        alert.informativeText = msg.length > 0 ? msg : @"Failed to run `visor install-cli`.";
      }
      if (parentWin) {
        [alert beginSheetModalForWindow:parentWin completionHandler:nil];
      } else {
        [alert runModal];
      }
    });
  });
}

- (void)onMenuInstallCli:(id)sender {
  (void)sender;
  visor_run_install_cli_dialog(g_window);
}

- (void)onMenuResPreset:(NSMenuItem *)sender {
  NSInteger tag = sender.tag;
  int32_t w = (int32_t)(tag >> 16);
  int32_t h = (int32_t)(tag & 0xffff);
  if (w >= 640 && h >= 480) {
    send_menu(VUI_MENU_RES_PRESET, w, h, nil);
  }
}

- (void)buildMenuBar {
  NSMenu *menubar = [[NSMenu alloc] init];

  // 1. Visor App Menu
  NSMenuItem *appItem = [[NSMenuItem alloc] init];
  [menubar addItem:appItem];
  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Visor"];
  NSMenuItem *miInstallCli = [appMenu addItemWithTitle:@"Install Command Line Tool (visor)…" action:@selector(onMenuInstallCli:) keyEquivalent:@""];
  miInstallCli.target = self;
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Quit Visor" action:@selector(terminate:) keyEquivalent:@"q"];
  [appItem setSubmenu:appMenu];

  // 2. Edit Menu (Mac Cmd+C/V/A -> Windows Ctrl+C/V/A)
  NSMenuItem *editItem = [[NSMenuItem alloc] init];
  [menubar addItem:editItem];
  NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
  NSMenuItem *miCopy = [editMenu addItemWithTitle:@"Copy (Ctrl+C)" action:@selector(onMenuCopy:) keyEquivalent:@"c"];
  miCopy.target = self;
  NSMenuItem *miPaste = [editMenu addItemWithTitle:@"Paste (Ctrl+V)" action:@selector(onMenuPaste:) keyEquivalent:@"v"];
  miPaste.target = self;
  NSMenuItem *miAll = [editMenu addItemWithTitle:@"Select All (Ctrl+A)" action:@selector(onMenuSelectAll:) keyEquivalent:@"a"];
  miAll.target = self;
  [editItem setSubmenu:editMenu];

  // 3. VM Menu
  NSMenuItem *vmItem = [[NSMenuItem alloc] init];
  [menubar addItem:vmItem];
  NSMenu *vmMenu = [[NSMenu alloc] initWithTitle:@"VM"];
  g_pause_item = [vmMenu addItemWithTitle:@"Pause VM" action:@selector(onMenuPauseToggle:) keyEquivalent:@"p"];
  g_pause_item.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  g_pause_item.target = self;
  [vmMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *miSave = [vmMenu addItemWithTitle:@"Save Snapshot…" action:@selector(onMenuSaveSnap:) keyEquivalent:@"s"];
  miSave.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  miSave.target = self;
  NSMenuItem *miRest = [vmMenu addItemWithTitle:@"Restore Snapshot…" action:@selector(onMenuRestoreSnap:) keyEquivalent:@"r"];
  miRest.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  miRest.target = self;
  NSMenuItem *miShot = [vmMenu addItemWithTitle:@"Save Screenshot…" action:@selector(onMenuScreenshot:) keyEquivalent:@"S"];
  miShot.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagShift | NSEventModifierFlagCommand;
  miShot.target = self;
  [vmMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *miStart = [vmMenu addItemWithTitle:@"Send Start Key (Win)" action:@selector(onMenuStartKey:) keyEquivalent:@""];
  miStart.target = self;
  NSMenuItem *miCad = [vmMenu addItemWithTitle:@"Send Ctrl+Alt+Del" action:@selector(onMenuCtrlAltDel:) keyEquivalent:@""];
  miCad.target = self;
  [vmMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *miSd = [vmMenu addItemWithTitle:@"Shut Down Guest" action:@selector(onMenuShutdown:) keyEquivalent:@""];
  miSd.target = self;
  NSMenuItem *miRestart = [vmMenu addItemWithTitle:@"Restart Guest" action:@selector(onMenuRestart:) keyEquivalent:@""];
  miRestart.target = self;
  [vmMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *miOff = [vmMenu addItemWithTitle:@"Force Power Off…" action:@selector(onMenuForceOff:) keyEquivalent:@""];
  miOff.target = self;
  NSMenuItem *miForceRst = [vmMenu addItemWithTitle:@"Force Restart…" action:@selector(onMenuForceRestart:) keyEquivalent:@""];
  miForceRst.target = self;
  [vmItem setSubmenu:vmMenu];

  // 4. Devices Menu (ISO CD-ROM Drive 1 & Drive 2 + Mac Share)
  NSMenuItem *devItem = [[NSMenuItem alloc] init];
  [menubar addItem:devItem];
  NSMenu *devMenu = [[NSMenu alloc] initWithTitle:@"Devices"];
  devMenu.autoenablesItems = NO;

  NSMenuItem *miIso1 = [devMenu addItemWithTitle:@"Mount ISO in Drive 1…" action:@selector(onMenuMountIso:) keyEquivalent:@"o"];
  miIso1.target = self;
  NSMenuItem *miTools = [devMenu addItemWithTitle:@"Mount Visor Guest Tools (Drive 1)" action:@selector(onMenuMountGuestTools:) keyEquivalent:@""];
  miTools.target = self;
  g_eject1_item = [devMenu addItemWithTitle:@"Drive 1: Empty" action:@selector(onMenuEjectIso:) keyEquivalent:@""];
  g_eject1_item.target = self;
  g_eject1_item.enabled = NO;

  [devMenu addItem:[NSMenuItem separatorItem]];

  NSMenuItem *miIso2 = [devMenu addItemWithTitle:@"Mount ISO in Drive 2…" action:@selector(onMenuMountIso2:) keyEquivalent:@""];
  miIso2.target = self;
  g_eject2_item = [devMenu addItemWithTitle:@"Drive 2: Empty" action:@selector(onMenuEjectIso2:) keyEquivalent:@""];
  g_eject2_item.target = self;
  g_eject2_item.enabled = NO;

  [devMenu addItem:[NSMenuItem separatorItem]];

  g_eject_all_item = [devMenu addItemWithTitle:@"Eject All CD-ROMs" action:@selector(onMenuEjectAllIsos:) keyEquivalent:@""];
  g_eject_all_item.target = self;
  g_eject_all_item.enabled = NO;

  [devMenu addItem:[NSMenuItem separatorItem]];

  NSMenuItem *miShare = [devMenu addItemWithTitle:@"Open Shared Folder in Finder" action:@selector(onMenuOpenShare:) keyEquivalent:@""];
  miShare.target = self;
  [devItem setSubmenu:devMenu];

  // 5. View Menu (Aspect-locked scaling + resolution presets + Full Screen)
  NSMenuItem *viewItem = [[NSMenuItem alloc] init];
  [menubar addItem:viewItem];
  NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
  NSMenuItem *mi11 = [viewMenu addItemWithTitle:@"Actual Size (1:1)" action:@selector(onMenuResetSize:) keyEquivalent:@"0"];
  mi11.target = self;
  [viewMenu addItem:[NSMenuItem separatorItem]];
  const struct { int w; int h; const char *aspect; } presets[] = {
    {1024, 768,  "4:3"},
    {1280, 720,  "16:9 HD"},
    {1280, 800,  "16:10"},
    {1440, 900,  "16:10"},
    {1512, 982,  "14\" MacBook Pro"},
    {1600, 900,  "16:9"},
    {1680, 1050, "16:10"},
    {1728, 1117, "16\" MacBook Pro"},
    {1920, 1080, "16:9 FHD"},
    {1920, 1200, "16:10 WUXGA"},
    {2048, 1280, "16:10"},
    {2560, 1440, "16:9 QHD"},
    {2560, 1600, "16:10 WQXGA"},
    {3024, 1964, "14\" Retina"},
    {3456, 2234, "16\" Retina"},
    {3840, 2160, "16:9 4K UHD"},
  };
  for (size_t i = 0; i < sizeof(presets) / sizeof(presets[0]); i++) {
    NSString *lbl = [NSString stringWithFormat:@"Request %d × %d (%s)", presets[i].w, presets[i].h, presets[i].aspect];
    NSMenuItem *pi = [viewMenu addItemWithTitle:lbl action:@selector(onMenuResPreset:) keyEquivalent:@""];
    pi.target = self;
    pi.tag = ((NSInteger)presets[i].w << 16) | (NSInteger)presets[i].h;
  }
  [viewMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *miFs = [viewMenu addItemWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
  miFs.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
  [viewItem setSubmenu:viewMenu];

  [NSApp setMainMenu:menubar];
}

static NSImage *visor_compose_badged_icon(NSImage *base, NSString *badgeKind) {
  if (!base) return nil;
  BOOL isWin = [badgeKind isEqualToString:@"windows"];
  BOOL isLin = [badgeKind isEqualToString:@"linux"];
  if (!isWin && !isLin) return base;

  const CGFloat S = 512.0;
  NSImage *out = [[NSImage alloc] initWithSize:NSMakeSize(S, S)];
  [out lockFocus];
  [NSGraphicsContext currentContext].imageInterpolation = NSImageInterpolationHigh;
  [base drawInRect:NSMakeRect(0, 0, S, S)
          fromRect:NSZeroRect
         operation:NSCompositingOperationSourceOver
          fraction:1.0];

  // Bottom-right circular badge (macOS AppKit origin is bottom-left).
  NSRect badgeRect = NSMakeRect(272.0, 36.0, 204.0, 204.0);
  NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:badgeRect];

  [NSGraphicsContext saveGraphicsState];
  NSShadow *shadow = [[NSShadow alloc] init];
  shadow.shadowOffset = NSMakeSize(0.0, -6.0);
  shadow.shadowBlurRadius = 14.0;
  shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.55];
  [shadow set];

  NSColor *topCol = isWin
    ? [NSColor colorWithSRGBRed:0.07 green:0.16 blue:0.32 alpha:1.0]
    : [NSColor colorWithSRGBRed:0.15 green:0.17 blue:0.21 alpha:1.0];
  NSColor *botCol = isWin
    ? [NSColor colorWithSRGBRed:0.04 green:0.09 blue:0.20 alpha:1.0]
    : [NSColor colorWithSRGBRed:0.08 green:0.09 blue:0.12 alpha:1.0];
  NSGradient *bgGrad = [[NSGradient alloc] initWithStartingColor:topCol endingColor:botCol];
  [bgGrad drawInBezierPath:circle angle:-90.0];
  [NSGraphicsContext restoreGraphicsState];

  // Crisp light ring around the badge so it separates cleanly from both the icon and Dock.
  [[NSColor colorWithWhite:1.0 alpha:0.92] setStroke];
  circle.lineWidth = 8.0;
  [circle stroke];

  if (isWin) {
    // 4-pane bright azure Windows 11 grid emblem centered inside badgeRect (center 374, 138).
    CGFloat cx = NSMidX(badgeRect);
    CGFloat cy = NSMidY(badgeRect);
    CGFloat pane = 45.0;
    CGFloat gap = 9.0;
    CGFloat r = 4.0;
    NSRect tl = NSMakeRect(cx - gap * 0.5 - pane, cy + gap * 0.5, pane, pane);
    NSRect tr = NSMakeRect(cx + gap * 0.5,        cy + gap * 0.5, pane, pane);
    NSRect bl = NSMakeRect(cx - gap * 0.5 - pane, cy - gap * 0.5 - pane, pane, pane);
    NSRect br = NSMakeRect(cx + gap * 0.5,        cy - gap * 0.5 - pane, pane, pane);

    [[NSColor colorWithSRGBRed:0.35 green:0.81 blue:0.99 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:tl xRadius:r yRadius:r] fill];
    [[NSColor colorWithSRGBRed:0.18 green:0.71 blue:0.97 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:tr xRadius:r yRadius:r] fill];
    [[NSColor colorWithSRGBRed:0.10 green:0.62 blue:0.92 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:bl xRadius:r yRadius:r] fill];
    [[NSColor colorWithSRGBRed:0.04 green:0.52 blue:0.86 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:br xRadius:r yRadius:r] fill];
  } else if (isLin) {
    // Crisp vector Tux penguin centered inside badgeRect (center 374, 138).
    CGFloat cx = NSMidX(badgeRect);
    CGFloat cy = NSMidY(badgeRect);

    // Flippers
    [[NSColor colorWithSRGBRed:0.04 green:0.05 blue:0.07 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 56.0, cy - 30.0, 26.0, 56.0)] fill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx + 30.0, cy - 30.0, 26.0, 56.0)] fill];

    // Body + head
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 46.0, cy - 58.0, 92.0, 102.0)] fill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 33.0, cy + 12.0, 66.0, 58.0)] fill];

    // White belly
    [[NSColor colorWithWhite:0.97 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 32.0, cy - 50.0, 64.0, 78.0)] fill];

    // Eyes (white sclera + dark pupils)
    [[NSColor whiteColor] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 21.0, cy + 32.0, 17.0, 21.0)] fill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx + 4.0,  cy + 32.0, 17.0, 21.0)] fill];
    [[NSColor colorWithWhite:0.06 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 15.0, cy + 37.0, 8.0, 10.0)] fill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx + 7.0,  cy + 37.0, 8.0, 10.0)] fill];

    // Warm golden-orange beak
    [[NSColor colorWithSRGBRed:0.98 green:0.65 blue:0.12 alpha:1.0] setFill];
    NSBezierPath *beak = [NSBezierPath bezierPath];
    [beak moveToPoint:NSMakePoint(cx, cy + 33.0)];
    [beak lineToPoint:NSMakePoint(cx + 18.0, cy + 23.0)];
    [beak lineToPoint:NSMakePoint(cx, cy + 12.0)];
    [beak lineToPoint:NSMakePoint(cx - 18.0, cy + 23.0)];
    [beak closePath];
    [beak fill];

    // Feet
    [[NSColor colorWithSRGBRed:0.96 green:0.60 blue:0.10 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 43.0, cy - 64.0, 36.0, 20.0)] fill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx + 7.0,  cy - 64.0, 36.0, 20.0)] fill];
  }

  [out unlockFocus];
  return out;
}

static void visor_apply_app_icon(NSString *badgeKind) {
  NSString *exeDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  NSArray<NSString *> *candidates = @[
    [[NSBundle mainBundle] pathForResource:@"Visor" ofType:@"icns"] ?: @"",
    [exeDir stringByAppendingPathComponent:@"../Resources/Visor.icns"],
    [exeDir stringByAppendingPathComponent:@"../ui/Visor.icns"],
  ];
  for (NSString *p in candidates) {
    if (p.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p]) {
      NSImage *img = [[NSImage alloc] initWithContentsOfFile:p];
      if (img) {
        NSImage *finalImg = visor_compose_badged_icon(img, badgeKind);
        [NSApp setApplicationIconImage:(finalImg ?: img)];
        return;
      }
    }
  }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  if (!g_ui_activity) {
    g_ui_activity = [[NSProcessInfo processInfo]
        beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                          reason:@"Rendering interactive Visor VM display"];
  }
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
  visor_apply_app_icon(self.osBadge);
  [self buildMenuBar];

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
  g_window.contentAspectRatio = NSMakeSize((CGFloat)self.winWidth, (CGFloat)self.winHeight);
  g_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
  [g_window center];

  g_layer = [CAMetalLayer layer];
  g_layer.device = g_device;
  g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  g_layer.framebufferOnly = NO;
  g_layer.maximumDrawableCount = 3;
  g_layer.displaySyncEnabled = YES;
  g_layer.presentsWithTransaction = NO;
  g_layer.contentsScale = 1.0;
  g_layer.contentsGravity = kCAGravityResizeAspect;
  g_layer.drawableSize = CGSizeMake((CGFloat)self.winWidth, (CGFloat)self.winHeight);

  if (g_device && g_shm) {
    g_shm_buf = [g_device newBufferWithBytesNoCopy:g_shm
                                            length:VUI_SHM_FB_BYTES
                                           options:MTLResourceStorageModeShared
                                       deallocator:nil];
  }
  init_metal_cursor_pipelines();

  g_promise_queue = [[NSOperationQueue alloc] init];
  g_promise_queue.qualityOfService = NSQualityOfServiceUserInitiated;
  g_promise_handlers = [[NSMutableDictionary alloc] init];
  g_promise_delegate = [[VisorFilePromiseDelegate alloc] init];

  VisorDropView *view = [[VisorDropView alloc] initWithFrame:frame];
  view.layer = g_layer;
  view.wantsLayer = YES;
  NSMutableArray<NSPasteboardType> *dragTypes = [NSMutableArray arrayWithObject:NSPasteboardTypeFileURL];
  [dragTypes addObjectsFromArray:[NSFilePromiseReceiver readableDraggedTypes]];
  [view registerForDraggedTypes:dragTypes];
  g_window.contentView = view;
  setup_transfer_hud(view);

  [g_window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];

  BOOL initialVis = ((g_window.occlusionState & NSWindowOcclusionStateVisible) != 0 && !g_window.miniaturized);
  update_display_visible_shm(initialVis);
  [self refreshDisplayLinkForce:YES notifyGuest:NO];
  {
    vui_event ev = {VUI_EV_DISPLAY_HZ, (int32_t)g_display_hz, 0, 0, 0};
    send_ev(ev);
  }

  // Background reader thread drains incoming VuiFrameMsg packets and dispatches
  // Metal presentation or window title updates onto the main thread.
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
      if (msg.magic == VUI_TITLE_MAGIC && msg.bytes > 0 && msg.bytes < 1024) {
        char *tbuf = (char *)malloc(msg.bytes + 1);
        if (!tbuf) return;
        size_t tgot = 0;
        while (tgot < msg.bytes) {
          ssize_t n = read(g_sock_fd, tbuf + tgot, msg.bytes - tgot);
          if (n > 0) { tgot += (size_t)n; }
          else if (n < 0 && errno == EINTR) { continue; }
          else { free(tbuf); return; }
        }
        tbuf[msg.bytes] = '\0';
        NSString *nsTitle = [NSString stringWithUTF8String:tbuf];
        free(tbuf);
        dispatch_async(dispatch_get_main_queue(), ^{
          if (g_window && nsTitle) g_window.title = nsTitle;
        });
      } else if (msg.magic == VUI_CDROM_STATE_MAGIC && msg.bytes < 1024) {
        NSString *nsLabel = @"";
        if (msg.bytes > 0) {
          char *lbuf = (char *)malloc(msg.bytes + 1);
          if (!lbuf) return;
          size_t lgot = 0;
          while (lgot < msg.bytes) {
            ssize_t n = read(g_sock_fd, lbuf + lgot, msg.bytes - lgot);
            if (n > 0) { lgot += (size_t)n; }
            else if (n < 0 && errno == EINTR) { continue; }
            else { free(lbuf); return; }
          }
          lbuf[msg.bytes] = '\0';
          NSString *parsed = [NSString stringWithUTF8String:lbuf];
          free(lbuf);
          if (parsed) nsLabel = parsed;
        }
        int drive = (int)msg.slot;
        dispatch_async(dispatch_get_main_queue(), ^{
          update_cdrom_menu_items(drive, nsLabel);
        });
      } else if (msg.magic == VUI_XFER_PROGRESS_MAGIC && msg.bytes < 1024) {
        NSString *nsLabel = @"";
        if (msg.bytes > 0) {
          char *pbuf = (char *)malloc(msg.bytes + 1);
          if (!pbuf) return;
          size_t pgot = 0;
          while (pgot < msg.bytes) {
            ssize_t n = read(g_sock_fd, pbuf + pgot, msg.bytes - pgot);
            if (n > 0) { pgot += (size_t)n; }
            else if (n < 0 && errno == EINTR) { continue; }
            else { free(pbuf); return; }
          }
          pbuf[msg.bytes] = '\0';
          NSString *parsed = [NSString stringWithUTF8String:pbuf];
          free(pbuf);
          if (parsed) nsLabel = parsed;
        }
        int pct = (msg.slot == 0xffffffffu) ? -1 : (int)msg.slot;
        dispatch_async(dispatch_get_main_queue(), ^{
          update_transfer_hud(pct, nsLabel);
        });
      } else if (msg.magic == VUI_DRAG_READY_MAGIC && msg.bytes < 1024) {
        NSString *nsName = nil;
        if (msg.bytes > 0) {
          char *dbuf = (char *)malloc(msg.bytes + 1);
          if (!dbuf) return;
          size_t dgot = 0;
          while (dgot < msg.bytes) {
            ssize_t n = read(g_sock_fd, dbuf + dgot, msg.bytes - dgot);
            if (n > 0) { dgot += (size_t)n; }
            else if (n < 0 && errno == EINTR) { continue; }
            else { free(dbuf); return; }
          }
          dbuf[msg.bytes] = '\0';
          nsName = [NSString stringWithUTF8String:dbuf];
          free(dbuf);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
          g_drag_out_name = (nsName && nsName.length > 0) ? nsName : nil;
        });
      } else if (msg.magic == VUI_DRAG_DONE_MAGIC) {
        int32_t req_id = (int32_t)msg.slot;
        BOOL ok = (msg.width != 0);
        complete_drag_promise(req_id, ok);
      } else if (msg.magic == VUI_CURSOR_IMG_MAGIC && msg.bytes > 0 && msg.bytes <= 256u * 256u * 4u) {
        unsigned char *cbuf = (unsigned char *)malloc(msg.bytes);
        if (!cbuf) return;
        size_t cgot = 0;
        while (cgot < msg.bytes) {
          ssize_t n = read(g_sock_fd, cbuf + cgot, msg.bytes - cgot);
          if (n > 0) { cgot += (size_t)n; }
          else if (n < 0 && errno == EINTR) { continue; }
          else { free(cbuf); return; }
        }
        uint32_t cw = msg.width, ch = msg.height, cbgra = msg.is_bgra;
        uint32_t chx = (msg.slot >> 16) & 0xffffu;
        uint32_t chy = msg.slot & 0xffffu;
        dispatch_async(dispatch_get_main_queue(), ^{
          update_cursor_texture(cw, ch, cbgra, chx, chy, cbuf);
          free(cbuf);
          pthread_mutex_lock(&g_frame_mu);
          if (!g_native_cur_active &&
              (g_last_frame.magic == VUI_FRAME_MAGIC || g_last_frame.magic == VUI_IOSURF_MAGIC)) {
            g_pending_frame = g_last_frame;
            g_has_pending_frame = 1;
            schedule_coalesced_present_locked();
          }
          pthread_mutex_unlock(&g_frame_mu);
        });
      } else if (msg.magic == VUI_CURSOR_POS_MAGIC) {
        pthread_mutex_lock(&g_frame_mu);
        int old_vis = g_cur_visible;
        g_cur_x = (int32_t)msg.width;
        g_cur_y = (int32_t)msg.height;
        g_cur_visible = msg.is_bgra ? 1 : 0;
        int vis_changed = (old_vis != g_cur_visible);
        if (!g_native_cur_active &&
            (g_last_frame.magic == VUI_FRAME_MAGIC || g_last_frame.magic == VUI_IOSURF_MAGIC)) {
          g_pending_frame = g_last_frame;
          g_has_pending_frame = 1;
          schedule_coalesced_present_locked();
        }
        pthread_mutex_unlock(&g_frame_mu);
        if (vis_changed) {
          dispatch_async(dispatch_get_main_queue(), ^{
            refresh_cursor_rects();
          });
        }
      } else {
        // Coalesce incoming frames so at most one present_frame block is queued on the
        // AppKit main thread, preventing [g_layer nextDrawable] from backlogging input events.
        pthread_mutex_lock(&g_frame_mu);
        if (g_has_pending_frame && g_shm) {
          VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
          atomic_fetch_add_explicit(&st->coalesced_drops, 1, memory_order_relaxed);
        }
        g_last_frame = msg;
        g_pending_frame = msg;
        g_has_pending_frame = 1;
        schedule_coalesced_present_locked();
        pthread_mutex_unlock(&g_frame_mu);
      }
    }
  });
}

- (BOOL)confirmCloseRunningVM {
  if (g_closed) return YES;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = @"Virtual Machine Is Still Running";
  alert.informativeText = @"Closing this window without shutting down the guest OS first will immediately power off the VM and could cause unsaved work or disk data loss.\n\nChoose Shut Down Guest to power off gracefully.";
  [alert addButtonWithTitle:@"Shut Down Guest"];
  [alert addButtonWithTitle:@"Cancel"];
  NSButton *btnForce = [alert addButtonWithTitle:@"Force Power Off"];
  btnForce.hasDestructiveAction = YES;

  NSModalResponse r = [alert runModal];
  if (r == NSAlertFirstButtonReturn) {
    send_menu(VUI_MENU_SHUTDOWN, 0, 0, nil);
    return NO;
  }
  if (r == NSAlertThirdButtonReturn) {
    g_closed = YES;
    vui_event e = {VUI_EV_CLOSED, 0, 0, 0, 0};
    send_ev(e);
    return YES;
  }
  return NO;
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
  (void)sender;
  return [self confirmCloseRunningVM];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  (void)sender;
  if (g_closed) return NSTerminateNow;
  return [self confirmCloseRunningVM] ? NSTerminateNow : NSTerminateCancel;
}

- (void)windowWillClose:(NSNotification *)notification {
  (void)notification;
  update_display_visible_shm(NO);
  if (g_display_link) {
    [g_display_link invalidate];
    g_display_link = nil;
  }
  if (!g_closed) {
    g_closed = YES;
    vui_event e = {VUI_EV_CLOSED, 0, 0, 0, 0};
    send_ev(e);
  }
  [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  update_display_visible_shm(NO);
  if (g_display_link) {
    [g_display_link invalidate];
    g_display_link = nil;
  }
  if (g_ui_activity) {
    [[NSProcessInfo processInfo] endActivity:g_ui_activity];
    g_ui_activity = nil;
  }
  if (!g_closed) {
    g_closed = YES;
    vui_event e = {VUI_EV_CLOSED, 0, 0, 0, 0};
    send_ev(e);
  }
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
  (void)notification;
  update_display_visible_shm(NO);
  if (g_display_link) {
    pthread_mutex_lock(&g_frame_mu);
    g_dl_paused = YES;
    pthread_mutex_unlock(&g_frame_mu);
    g_display_link.paused = YES;
  }
  vui_event e = {5, 0, 0, 0, 0};
  send_ev(e);
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
  (void)notification;
  update_display_visible_shm(YES);
  [self refreshDisplayLinkForce:NO notifyGuest:YES];
  vui_event e = {5, 0, 1, 0, 0};
  send_ev(e);
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
  NSWindow *win = notification.object;
  if (!win) return;
  BOOL vis = ((win.occlusionState & NSWindowOcclusionStateVisible) != 0 && !win.miniaturized);
  update_display_visible_shm(vis);
  if (!vis && g_display_link) {
    pthread_mutex_lock(&g_frame_mu);
    g_dl_paused = YES;
    pthread_mutex_unlock(&g_frame_mu);
    g_display_link.paused = YES;
  }
  int32_t visible = vis ? 1 : 0;
  vui_event e = {5, 0, visible, 0, 0};
  send_ev(e);
}
@end

int visor_run_manager_app(const char *lib_dir);

int main(int argc, char **argv) {
  if (argc >= 2 && strcmp(argv[1], "--manager") == 0) {
    const char *lib_dir = (argc >= 3) ? argv[2] : "";
    return visor_run_manager_app(lib_dir);
  }
  const char *shm_name = NULL;
  const char *title = "Visor — ARM64";
  const char *badge = "";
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
    } else if (strcmp(argv[i], "--badge") == 0) {
      badge = argv[i + 1];
    }
  }
  if (g_sock_fd < 0 || !shm_name) {
    fprintf(stderr, "visor-ui: internal helper launched by visor --gui\n");
    return 2;
  }

  int shm_fd = shm_open(shm_name, O_RDWR, 0);
  if (shm_fd < 0) {
    perror("visor-ui: shm_open");
    return 1;
  }
  void *addr = mmap(NULL, VUI_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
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
    del.osBadge = [NSString stringWithUTF8String:badge];
    del.winWidth = width > 64 ? width : 1280;
    del.winHeight = height > 64 ? height : 800;
    [NSApp setDelegate:del];
    [NSApp run];
  }

  munmap(g_shm, VUI_SHM_TOTAL_BYTES);
  close(g_sock_fd);
  return 0;
}
