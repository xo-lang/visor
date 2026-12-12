#import "visor_ui.h"

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <string.h>

@interface VisorWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) BOOL closed;
@end

@implementation VisorWindowDelegate
- (void)windowWillClose:(NSNotification *)notification {
  (void)notification;
  self.closed = YES;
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
      [NSApp sendEvent:ev];
    }
    [NSApp updateWindows];
  }
  return (g_delegate && g_delegate.closed) ? 0 : 1;
}

void vui_close(void) {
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
  }
}
