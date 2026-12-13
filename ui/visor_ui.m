#import "visor_ui.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static void push_ev(vui_event e);

@interface VisorWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) BOOL closed;
@end

@implementation VisorWindowDelegate
- (void)windowWillClose:(NSNotification *)notification {
  (void)notification;
  self.closed = YES;
}

- (void)windowDidResize:(NSNotification *)notification {
  NSWindow *win = notification.object;
  if (!win || !win.contentView) return;
  NSRect backing = [win.contentView convertRectToBacking:win.contentView.bounds];
  int32_t w = (int32_t)backing.size.width;
  int32_t h = (int32_t)backing.size.height;
  CGFloat scale = win.backingScaleFactor > 0 ? win.backingScaleFactor : 1.0;
  int32_t dpi = (int32_t)(scale * 96.0);
  if (w >= 64 && h >= 64) {
    vui_event e = {4, dpi, 0, w, h};
    push_ev(e);
  }
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
  (void)notification;
  vui_event e = {5, 0, 0, 0, 0};
  push_ev(e);
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
  (void)notification;
  vui_event e = {5, 0, 1, 0, 0};
  push_ev(e);
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
  NSWindow *win = notification.object;
  if (!win) return;
  int32_t visible = ((win.occlusionState & NSWindowOcclusionStateVisible) != 0 && !win.miniaturized) ? 1 : 0;
  vui_event e = {5, 0, visible, 0, 0};
  push_ev(e);
}
@end

static NSWindow *g_window = nil;
static VisorWindowDelegate *g_delegate = nil;
static CAMetalLayer *g_layer = nil;
static id<MTLDevice> g_device = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLTexture> g_staging = nil;
static int64_t g_tex_w = 0;
static int64_t g_tex_h = 0;
static int64_t g_tex_bgra = 1;

#define VUI_EV_CAP 256
static vui_event g_evs[VUI_EV_CAP];
static int g_ev_head = 0;
static int g_ev_tail = 0;

static void push_ev(vui_event e) {
  int next = (g_ev_tail + 1) % VUI_EV_CAP;
  if (next == g_ev_head) return; // drop on overflow
  g_evs[g_ev_tail] = e;
  g_ev_tail = next;
}

vui_event vui_next_event(void) {
  vui_event empty = {0, 0, 0, 0, 0};
  if (g_ev_head == g_ev_tail) return empty;
  vui_event e = g_evs[g_ev_head];
  g_ev_head = (g_ev_head + 1) % VUI_EV_CAP;
  return e;
}

int64_t vui_init(const char *title, int64_t width, int64_t height) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    g_device = MTLCreateSystemDefaultDevice();
    if (!g_device) return -1;
    g_queue = [g_device newCommandQueue];
    if (!g_queue) return -1;

    NSRect frame = NSMakeRect(0, 0, (CGFloat)width, (CGFloat)height);
    NSWindowStyleMask style = NSWindowStyleMaskTitled |
                              NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable;
    g_window = [[NSWindow alloc] initWithContentRect:frame
                                           styleMask:style
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    g_delegate = [[VisorWindowDelegate alloc] init];
    g_window.delegate = g_delegate;
    g_window.title = title ? [NSString stringWithUTF8String:title] : @"Visor";
    [g_window center];

    g_layer = [CAMetalLayer layer];
    g_layer.device = g_device;
    g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    g_layer.framebufferOnly = NO;
    g_layer.drawableSize = CGSizeMake((CGFloat)width, (CGFloat)height);

    NSView *view = g_window.contentView;
    view.wantsLayer = YES;
    view.layer = g_layer;

    [g_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    return 0;
  }
}

int64_t vui_present(const unsigned char *pixels, int64_t n,
                    int64_t width, int64_t height, int64_t is_bgra) {
  if (!g_layer || !g_device || !g_queue || !pixels) return -1;
  if (width <= 0 || height <= 0 || n < width * height * 4) return -1;

  @autoreleasepool {
    MTLPixelFormat fmt = is_bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    if (!g_staging || g_tex_w != width || g_tex_h != height || g_tex_bgra != is_bgra) {
      MTLTextureDescriptor *desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                             width:(NSUInteger)width
                                                            height:(NSUInteger)height
                                                         mipmapped:NO];
      desc.usage = MTLTextureUsageShaderRead;
      g_staging = [g_device newTextureWithDescriptor:desc];
      if (!g_staging) return -1;
      g_tex_w = width;
      g_tex_h = height;
      g_tex_bgra = is_bgra;
      g_layer.pixelFormat = fmt;
      g_layer.drawableSize = CGSizeMake((CGFloat)width, (CGFloat)height);
    }

    MTLRegion region = MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height);
    [g_staging replaceRegion:region
                 mipmapLevel:0
                   withBytes:pixels
                 bytesPerRow:(NSUInteger)(width * 4)];

    id<CAMetalDrawable> drawable = [g_layer nextDrawable];
    if (!drawable) return 0;

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    NSUInteger cw = MIN((NSUInteger)width, drawable.texture.width);
    NSUInteger ch = MIN((NSUInteger)height, drawable.texture.height);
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
    return 0;
  }
}

int64_t vui_poll(void) {
  if (!g_window || (g_delegate && g_delegate.closed)) return 0;
  @autoreleasepool {
    NSEvent *ev = nil;
    while ((ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                    untilDate:[NSDate distantPast]
                                       inMode:NSDefaultRunLoopMode
                                      dequeue:YES]) != nil) {
      NSEventType t = ev.type;
      if (t == NSEventTypeKeyDown || t == NSEventTypeKeyUp) {
        vui_event e = {1, (int32_t)ev.keyCode, t == NSEventTypeKeyDown ? 1 : 0, 0, 0};
        push_ev(e);
        continue; // don't trigger macOS system beep on unhandled keyDown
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
          push_ev(e);
        }
      } else if (t == NSEventTypeMouseMoved || t == NSEventTypeLeftMouseDragged ||
                 t == NSEventTypeRightMouseDragged) {
        NSPoint p = ev.locationInWindow;
        NSSize sz = g_window.contentView.bounds.size;
        if (sz.width > 0 && sz.height > 0) {
          int32_t nx = (int32_t)((p.x / sz.width) * 32767.0);
          int32_t ny = (int32_t)(((sz.height - p.y) / sz.height) * 32767.0);
          if (nx < 0) nx = 0; if (nx > 32767) nx = 32767;
          if (ny < 0) ny = 0; if (ny > 32767) ny = 32767;
          vui_event e = {2, 0, 0, nx, ny};
          push_ev(e);
        }
      } else if (t == NSEventTypeLeftMouseDown || t == NSEventTypeLeftMouseUp ||
                 t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) {
        int32_t btn = (t == NSEventTypeRightMouseDown || t == NSEventTypeRightMouseUp) ? 1 : 0;
        int32_t down = (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown) ? 1 : 0;
        vui_event e = {3, btn, down, 0, 0};
        push_ev(e);
      }
      [NSApp sendEvent:ev];
    }
    [NSApp updateWindows];
  }
  return (g_delegate && g_delegate.closed) ? 0 : 1;
}

static char *g_clip_buf = NULL;
static int64_t g_clip_cap = 0;

int64_t vui_clipboard_change_count(void) {
  @autoreleasepool {
    return (int64_t)[[NSPasteboard generalPasteboard] changeCount];
  }
}

vui_bytes vui_get_clipboard(void) {
  vui_bytes out = {NULL, 0};
  @autoreleasepool {
    NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (!str) return out;
    NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) return out;
    int64_t n = (int64_t)data.length;
    if (n > 4 * 1024 * 1024) n = 4 * 1024 * 1024;
    if (n > g_clip_cap) {
      char *nb = (char *)realloc(g_clip_buf, (size_t)n);
      if (!nb) return out;
      g_clip_buf = nb;
      g_clip_cap = n;
    }
    memcpy(g_clip_buf, data.bytes, (size_t)n);
    out.p = g_clip_buf;
    out.n = n;
    return out;
  }
}

int64_t vui_set_clipboard(const unsigned char *s, int64_t n) {
  if (!s || n < 0) return -1;
  @autoreleasepool {
    NSString *str = [[NSString alloc] initWithBytes:s length:(NSUInteger)n encoding:NSUTF8StringEncoding];
    if (!str) return -1;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:str forType:NSPasteboardTypeString];
    return (int64_t)[pb changeCount];
  }
}

int64_t vui_open_url(const char *url) {
  if (!url) return -1;
  @autoreleasepool {
    NSString *s = [NSString stringWithUTF8String:url];
    if (!s) return -1;
    NSURL *u = [NSURL URLWithString:s];
    if (!u) return -1;
    BOOL ok = [[NSWorkspace sharedWorkspace] openURL:u];
    return ok ? 0 : -1;
  }
}

#define VUI_AQ_BUFS 8
#define VUI_AQ_BUF_BYTES 16384

static pthread_mutex_t g_aq_mu = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef g_aq = NULL;
static AudioQueueBufferRef g_aq_all[VUI_AQ_BUFS];
static AudioQueueBufferRef g_aq_free[VUI_AQ_BUFS];
static int g_aq_free_cnt = 0;

static void vui_audio_cb(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf) {
  (void)user_data;
  (void)aq;
  pthread_mutex_lock(&g_aq_mu);
  if (g_aq && g_aq_free_cnt < VUI_AQ_BUFS) {
    g_aq_free[g_aq_free_cnt++] = buf;
  }
  pthread_mutex_unlock(&g_aq_mu);
}

void vui_audio_close(void) {
  AudioQueueRef aq = NULL;
  pthread_mutex_lock(&g_aq_mu);
  aq = g_aq;
  g_aq = NULL;
  g_aq_free_cnt = 0;
  memset(g_aq_all, 0, sizeof(g_aq_all));
  memset(g_aq_free, 0, sizeof(g_aq_free));
  pthread_mutex_unlock(&g_aq_mu);
  if (aq) {
    AudioQueueStop(aq, true);
    AudioQueueDispose(aq, true);
  }
}

int64_t vui_audio_open(int64_t sample_rate, int64_t channels) {
  if (sample_rate < 8000 || sample_rate > 192000 || (channels != 1 && channels != 2)) {
    return -1;
  }
  vui_audio_close();

  AudioStreamBasicDescription fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.mSampleRate = (Float64)sample_rate;
  fmt.mFormatID = kAudioFormatLinearPCM;
  fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
  fmt.mBitsPerChannel = 16;
  fmt.mChannelsPerFrame = (UInt32)channels;
  fmt.mFramesPerPacket = 1;
  fmt.mBytesPerFrame = (UInt32)(channels * 2);
  fmt.mBytesPerPacket = fmt.mBytesPerFrame;

  AudioQueueRef aq = NULL;
  OSStatus st = AudioQueueNewOutput(&fmt, vui_audio_cb, NULL, NULL, NULL, 0, &aq);
  if (st != noErr || !aq) return -1;

  pthread_mutex_lock(&g_aq_mu);
  g_aq = aq;
  g_aq_free_cnt = 0;
  for (int i = 0; i < VUI_AQ_BUFS; i++) {
    AudioQueueBufferRef buf = NULL;
    if (AudioQueueAllocateBuffer(aq, VUI_AQ_BUF_BYTES, &buf) != noErr || !buf) {
      pthread_mutex_unlock(&g_aq_mu);
      vui_audio_close();
      return -1;
    }
    g_aq_all[i] = buf;
    g_aq_free[g_aq_free_cnt++] = buf;
  }
  pthread_mutex_unlock(&g_aq_mu);

  if (AudioQueueStart(aq, NULL) != noErr) {
    vui_audio_close();
    return -1;
  }
  return 0;
}

int64_t vui_audio_write(const unsigned char *pcm, int64_t n) {
  if (!pcm || n <= 0) return 0;
  int64_t off = 0;
  while (off < n) {
    AudioQueueRef aq = NULL;
    AudioQueueBufferRef buf = NULL;
    pthread_mutex_lock(&g_aq_mu);
    aq = g_aq;
    if (aq && g_aq_free_cnt > 0) {
      buf = g_aq_free[--g_aq_free_cnt];
    }
    pthread_mutex_unlock(&g_aq_mu);
    if (!aq) return -1;
    if (!buf) {
      // Non-blocking drop when CoreAudio output queue is saturated so vCPU never stalls.
      return 0;
    }
    int64_t take = n - off;
    if (take > VUI_AQ_BUF_BYTES) take = VUI_AQ_BUF_BYTES;
    memcpy(buf->mAudioData, pcm + off, (size_t)take);
    buf->mAudioDataByteSize = (UInt32)take;
    if (AudioQueueEnqueueBuffer(aq, buf, 0, NULL) != noErr) {
      pthread_mutex_lock(&g_aq_mu);
      if (g_aq == aq && g_aq_free_cnt < VUI_AQ_BUFS) {
        g_aq_free[g_aq_free_cnt++] = buf;
      }
      pthread_mutex_unlock(&g_aq_mu);
      return -1;
    }
    off += take;
  }
  return 0;
}

void vui_close(void) {
  vui_audio_close();
  @autoreleasepool {
    if (g_window) {
      [g_window close];
      g_window = nil;
    }
    g_delegate = nil;
    g_staging = nil;
    g_layer = nil;
    g_queue = nil;
    g_device = nil;
    g_tex_w = 0;
    g_tex_h = 0;
    if (g_clip_buf) {
      free(g_clip_buf);
      g_clip_buf = NULL;
      g_clip_cap = 0;
    }
  }
}
