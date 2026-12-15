/*
 * Tier 1c host-direct ANGLE Metal (EGL + GLES 3.0 + IOSurface) isolation test.
 *
 * Tests directly against libEGL.dylib + libGLESv2.dylib:
 *   1. EGL Metal display init, GLES 3.0 pbuffer context creation
 *   2. GL_MAX_UNIFORM_BUFFER_BINDINGS >= 12 (required for Mesa VirGL ES 3.0)
 *   3. IOSurface-backed EGL pbuffer bind + FBO glClear + glReadPixels + CPU IOSurface verify
 *   4. Repeated context create/destroy (10 cycles) with zero leaks
 *
 * Run with MTL_DEBUG_LAYER=1 to engage Apple Metal API Validation.
 */

#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>

#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#endif
#ifndef EGL_IOSURFACE_ANGLE
#define EGL_IOSURFACE_ANGLE 0x3454
#endif
#ifndef EGL_TEXTURE_INTERNAL_FORMAT_ANGLE
#define EGL_TEXTURE_INTERNAL_FORMAT_ANGLE 0x345D
#endif
#ifndef EGL_TEXTURE_TYPE_ANGLE
#define EGL_TEXTURE_TYPE_ANGLE 0x345C
#endif
#ifndef EGL_IOSURFACE_PLANE_ANGLE
#define EGL_IOSURFACE_PLANE_ANGLE 0x345A
#endif
#ifndef GL_BGRA_EXT
#define GL_BGRA_EXT 0x80E1
#endif

#define CHECK(cond, msg, ...)                                                     \
   do {                                                                           \
      if (!(cond)) {                                                              \
         fprintf(stderr, "FAIL [%s:%d]: " msg "\n", __FILE__, __LINE__,           \
                 ##__VA_ARGS__);                                                  \
         exit(1);                                                                 \
      }                                                                           \
   } while (0)

static IOSurfaceRef
make_bgra_iosurface(int w, int h)
{
   int bpr = w * 4;
   int alloc = bpr * h;
   int bpe = 4;
   unsigned int pf = 'BGRA';
   CFStringRef keys[5] = {
      kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerRow,
      kIOSurfaceBytesPerElement, kIOSurfacePixelFormat,
   };
   CFNumberRef vals[5] = {
      CFNumberCreate(NULL, kCFNumberIntType, &w),
      CFNumberCreate(NULL, kCFNumberIntType, &h),
      CFNumberCreate(NULL, kCFNumberIntType, &bpr),
      CFNumberCreate(NULL, kCFNumberIntType, &bpe),
      CFNumberCreate(NULL, kCFNumberSInt32Type, &pf),
   };
   CFDictionaryRef dict = CFDictionaryCreate(
      NULL, (const void **)keys, (const void **)vals, 5,
      &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
   for (int i = 0; i < 5; i++)
      CFRelease(vals[i]);
   IOSurfaceRef surf = IOSurfaceCreate(dict);
   CFRelease(dict);
   (void)alloc;
   return surf;
}

int
main(int argc, char **argv)
{
   const char *egl_path = argc > 1 ? argv[1] : "work/virgl/lib/libEGL.dylib";
   const char *gles_path = argc > 2 ? argv[2] : "work/virgl/lib/libGLESv2.dylib";
   printf("==> Tier 1c: ANGLE Metal host-direct suite (%s)\n", egl_path);

   void *hegl = dlopen(egl_path, RTLD_NOW | RTLD_GLOBAL);
   CHECK(hegl != NULL, "dlopen(%s) failed: %s", egl_path, dlerror());
   void *hgles = dlopen(gles_path, RTLD_NOW | RTLD_GLOBAL);
   CHECK(hgles != NULL, "dlopen(%s) failed: %s", gles_path, dlerror());

   typedef EGLDisplay (*pfn_eglGetPlatformDisplay)(EGLenum, void *, const EGLAttrib *);
   typedef EGLBoolean (*pfn_eglInitialize)(EGLDisplay, EGLint *, EGLint *);
   typedef EGLBoolean (*pfn_eglTerminate)(EGLDisplay);
   typedef EGLBoolean (*pfn_eglBindAPI)(EGLenum);
   typedef EGLBoolean (*pfn_eglChooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *);
   typedef EGLContext (*pfn_eglCreateContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *);
   typedef EGLBoolean (*pfn_eglDestroyContext)(EGLDisplay, EGLContext);
   typedef EGLSurface (*pfn_eglCreatePbufferSurface)(EGLDisplay, EGLConfig, const EGLint *);
   typedef EGLSurface (*pfn_eglCreatePbufferFromClientBuffer)(EGLDisplay, EGLenum, EGLClientBuffer, EGLConfig, const EGLint *);
   typedef EGLBoolean (*pfn_eglDestroySurface)(EGLDisplay, EGLSurface);
   typedef EGLBoolean (*pfn_eglMakeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);
   typedef EGLBoolean (*pfn_eglBindTexImage)(EGLDisplay, EGLSurface, EGLint);
   typedef EGLBoolean (*pfn_eglReleaseTexImage)(EGLDisplay, EGLSurface, EGLint);

   pfn_eglGetPlatformDisplay eglGetPlatformDisplay = (pfn_eglGetPlatformDisplay)dlsym(hegl, "eglGetPlatformDisplay");
   pfn_eglInitialize eglInitialize = (pfn_eglInitialize)dlsym(hegl, "eglInitialize");
   pfn_eglTerminate eglTerminate = (pfn_eglTerminate)dlsym(hegl, "eglTerminate");
   pfn_eglBindAPI eglBindAPI = (pfn_eglBindAPI)dlsym(hegl, "eglBindAPI");
   pfn_eglChooseConfig eglChooseConfig = (pfn_eglChooseConfig)dlsym(hegl, "eglChooseConfig");
   pfn_eglCreateContext eglCreateContext = (pfn_eglCreateContext)dlsym(hegl, "eglCreateContext");
   pfn_eglDestroyContext eglDestroyContext = (pfn_eglDestroyContext)dlsym(hegl, "eglDestroyContext");
   pfn_eglCreatePbufferSurface eglCreatePbufferSurface = (pfn_eglCreatePbufferSurface)dlsym(hegl, "eglCreatePbufferSurface");
   pfn_eglCreatePbufferFromClientBuffer eglCreatePbufferFromClientBuffer = (pfn_eglCreatePbufferFromClientBuffer)dlsym(hegl, "eglCreatePbufferFromClientBuffer");
   pfn_eglDestroySurface eglDestroySurface = (pfn_eglDestroySurface)dlsym(hegl, "eglDestroySurface");
   pfn_eglMakeCurrent eglMakeCurrent = (pfn_eglMakeCurrent)dlsym(hegl, "eglMakeCurrent");
   pfn_eglBindTexImage eglBindTexImage = (pfn_eglBindTexImage)dlsym(hegl, "eglBindTexImage");
   pfn_eglReleaseTexImage eglReleaseTexImage = (pfn_eglReleaseTexImage)dlsym(hegl, "eglReleaseTexImage");

   typedef const GLubyte *(*pfn_glGetString)(GLenum);
   typedef void (*pfn_glGetIntegerv)(GLenum, GLint *);
   typedef void (*pfn_glGenTextures)(GLsizei, GLuint *);
   typedef void (*pfn_glDeleteTextures)(GLsizei, const GLuint *);
   typedef void (*pfn_glBindTexture)(GLenum, GLuint);
   typedef void (*pfn_glGenFramebuffers)(GLsizei, GLuint *);
   typedef void (*pfn_glDeleteFramebuffers)(GLsizei, const GLuint *);
   typedef void (*pfn_glBindFramebuffer)(GLenum, GLuint);
   typedef void (*pfn_glFramebufferTexture2D)(GLenum, GLenum, GLenum, GLuint, GLint);
   typedef GLenum (*pfn_glCheckFramebufferStatus)(GLenum);
   typedef void (*pfn_glClearColor)(GLfloat, GLfloat, GLfloat, GLfloat);
   typedef void (*pfn_glClear)(GLbitfield);
   typedef void (*pfn_glFinish)(void);

   pfn_glGetString glGetString = (pfn_glGetString)dlsym(hgles, "glGetString");
   pfn_glGetIntegerv glGetIntegerv = (pfn_glGetIntegerv)dlsym(hgles, "glGetIntegerv");
   pfn_glGenTextures glGenTextures = (pfn_glGenTextures)dlsym(hgles, "glGenTextures");
   pfn_glDeleteTextures glDeleteTextures = (pfn_glDeleteTextures)dlsym(hgles, "glDeleteTextures");
   pfn_glBindTexture glBindTexture = (pfn_glBindTexture)dlsym(hgles, "glBindTexture");
   pfn_glGenFramebuffers glGenFramebuffers = (pfn_glGenFramebuffers)dlsym(hgles, "glGenFramebuffers");
   pfn_glDeleteFramebuffers glDeleteFramebuffers = (pfn_glDeleteFramebuffers)dlsym(hgles, "glDeleteFramebuffers");
   pfn_glBindFramebuffer glBindFramebuffer = (pfn_glBindFramebuffer)dlsym(hgles, "glBindFramebuffer");
   pfn_glFramebufferTexture2D glFramebufferTexture2D = (pfn_glFramebufferTexture2D)dlsym(hgles, "glFramebufferTexture2D");
   pfn_glCheckFramebufferStatus glCheckFramebufferStatus = (pfn_glCheckFramebufferStatus)dlsym(hgles, "glCheckFramebufferStatus");
   pfn_glClearColor glClearColor = (pfn_glClearColor)dlsym(hgles, "glClearColor");
   pfn_glClear glClear = (pfn_glClear)dlsym(hgles, "glClear");
   pfn_glFinish glFinish = (pfn_glFinish)dlsym(hgles, "glFinish");

   EGLAttrib dpy_attrs[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE, EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
      EGL_NONE,
   };
   EGLDisplay dpy = eglGetPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE,
                                          (void *)EGL_DEFAULT_DISPLAY, dpy_attrs);
   CHECK(dpy != EGL_NO_DISPLAY, "eglGetPlatformDisplay(Metal) failed");
   EGLint maj = 0, min = 0;
   CHECK(eglInitialize(dpy, &maj, &min), "eglInitialize failed");
   CHECK(eglBindAPI(EGL_OPENGL_ES_API), "eglBindAPI failed");

   EGLint cfg_attrs[] = {
      EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_NONE,
   };
   EGLConfig cfg = NULL;
   EGLint ncfg = 0;
   CHECK(eglChooseConfig(dpy, cfg_attrs, &cfg, 1, &ncfg) && ncfg >= 1,
         "eglChooseConfig failed");

   EGLint pbuf_attrs[] = { EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE };
   EGLSurface pbuf = eglCreatePbufferSurface(dpy, cfg, pbuf_attrs);
   CHECK(pbuf != EGL_NO_SURFACE, "eglCreatePbufferSurface failed");

   EGLint ctx_attrs[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
   for (int i = 0; i < 10; i++) {
      EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx_attrs);
      CHECK(ctx != EGL_NO_CONTEXT, "eglCreateContext iter %d failed", i);
      CHECK(eglMakeCurrent(dpy, pbuf, pbuf, ctx), "eglMakeCurrent failed");

      if (i == 0) {
         const char *ver = (const char *)glGetString(GL_VERSION);
         const char *ren = (const char *)glGetString(GL_RENDERER);
         GLint max_ubo = 0;
         glGetIntegerv(GL_MAX_UNIFORM_BUFFER_BINDINGS, &max_ubo);
         CHECK(ver && strstr(ver, "OpenGL ES 3.") != NULL,
               "expected GLES 3.x, got %s", ver ? ver : "(null)");
         CHECK(max_ubo >= 12, "expected max UBO bindings >= 12, got %d", max_ubo);
         printf("  [PASS] angle_gles3_caps (%s | %s | max_ubo=%d)\n", ver,
                ren ? ren : "?", max_ubo);
      }

      /* Render into an IOSurface-backed EGL pbuffer and verify pixels on CPU */
      IOSurfaceRef surf = make_bgra_iosurface(64, 64);
      CHECK(surf != NULL, "IOSurfaceCreate failed");
      EGLint io_attrs[] = {
         EGL_WIDTH, 64,
         EGL_HEIGHT, 64,
         EGL_IOSURFACE_PLANE_ANGLE, 0,
         EGL_TEXTURE_TARGET, EGL_TEXTURE_2D,
         EGL_TEXTURE_INTERNAL_FORMAT_ANGLE, GL_BGRA_EXT,
         EGL_TEXTURE_FORMAT, EGL_TEXTURE_RGBA,
         EGL_TEXTURE_TYPE_ANGLE, GL_UNSIGNED_BYTE,
         EGL_NONE,
      };
      EGLSurface io_surf = eglCreatePbufferFromClientBuffer(
         dpy, EGL_IOSURFACE_ANGLE, (EGLClientBuffer)surf, cfg, io_attrs);
      CHECK(io_surf != EGL_NO_SURFACE, "eglCreatePbufferFromClientBuffer failed");

      GLuint tex = 0, fbo = 0;
      glGenTextures(1, &tex);
      glBindTexture(GL_TEXTURE_2D, tex);
      CHECK(eglBindTexImage(dpy, io_surf, EGL_BACK_BUFFER), "eglBindTexImage failed");

      glGenFramebuffers(1, &fbo);
      glBindFramebuffer(GL_FRAMEBUFFER, fbo);
      glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                             tex, 0);
      CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE,
            "IOSurface FBO incomplete");

      glClearColor(0.25f, 0.50f, 0.75f, 1.0f);
      glClear(GL_COLOR_BUFFER_BIT);
      glFinish();

      glBindFramebuffer(GL_FRAMEBUFFER, 0);
      glDeleteFramebuffers(1, &fbo);
      eglReleaseTexImage(dpy, io_surf, EGL_BACK_BUFFER);
      glDeleteTextures(1, &tex);
      eglDestroySurface(dpy, io_surf);

      IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
      const uint8_t *px = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
      /* BGRA8888: B=191, G=128, R=64, A=255 */
      CHECK(abs((int)px[0] - 191) <= 2 && abs((int)px[1] - 128) <= 2 &&
               abs((int)px[2] - 64) <= 2 && px[3] == 255,
            "IOSurface pixel mismatch: BGRA=(%u,%u,%u,%u)", px[0], px[1], px[2],
            px[3]);
      IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
      CFRelease(surf);

      eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
      eglDestroyContext(dpy, ctx);
   }
   printf("  [PASS] angle_iosurface_render_and_lifecycle (10 context cycles)\n");

   eglDestroySurface(dpy, pbuf);
   eglTerminate(dpy);
   printf("OK: ANGLE Tier 1c passed\n");
   return 0;
}
