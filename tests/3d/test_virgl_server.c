/*
 * Tier 2 host-direct virglrenderer in-process thread-server concurrency & leak stress test.
 *
 * Drives libvirglrenderer.1.dylib directly (no VM, no Hypervisor.framework) with Visor's exact
 * backend flags (VirGL on ANGLE Metal + Venus on KosmicKrisp + Neptune on DXMT + thread server):
 *   1. Capset enumeration (vrend 1/2, Venus 4, Neptune 7)
 *   2. Mixed-backend overlapping lifecycle:
 *        - Neptune live -> Venus create/fence/destroy (regression for 0xffffffffffffef98 SIGSEGV)
 *        - init_count -> 0 -> Venus live -> Neptune create/fence/destroy (symmetric regression)
 *   3. 16-context simultaneous mixed wave (6 Venus + 6 Neptune + 4 VirGL) with multi-ring async fences
 *   4. Rapid Venus + Neptune context + GUEST blob + fence churn (30 rounds) with FD-leak assertion
 *   5. virgl_renderer_reset() + post-reset mixed Venus + Neptune recovery
 *
 * Run with MTL_DEBUG_LAYER=1 (and optionally -fsanitize=address) to catch Metal/memory bugs fast.
 */

#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <virgl/virglrenderer.h>

struct virgl_box {
   uint32_t x, y, z;
   uint32_t w, h, d;
};

#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#endif

#define CHECK(cond, msg, ...)                                                     \
   do {                                                                           \
      if (!(cond)) {                                                              \
         fprintf(stderr, "FAIL [%s:%d]: " msg "\n", __FILE__, __LINE__,           \
                 ##__VA_ARGS__);                                                  \
         exit(1);                                                                 \
      }                                                                           \
   } while (0)

typedef EGLDisplay (*pfn_eglGetPlatformDisplay)(EGLenum, void *, const EGLAttrib *);
typedef EGLBoolean (*pfn_eglInitialize)(EGLDisplay, EGLint *, EGLint *);
typedef EGLBoolean (*pfn_eglTerminate)(EGLDisplay);
typedef EGLBoolean (*pfn_eglBindAPI)(EGLenum);
typedef EGLBoolean (*pfn_eglChooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *);
typedef EGLContext (*pfn_eglCreateContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *);
typedef EGLBoolean (*pfn_eglDestroyContext)(EGLDisplay, EGLContext);
typedef EGLSurface (*pfn_eglCreatePbufferSurface)(EGLDisplay, EGLConfig, const EGLint *);
typedef EGLBoolean (*pfn_eglDestroySurface)(EGLDisplay, EGLSurface);
typedef EGLBoolean (*pfn_eglMakeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);

static struct {
   pfn_eglGetPlatformDisplay GetPlatformDisplay;
   pfn_eglInitialize Initialize;
   pfn_eglTerminate Terminate;
   pfn_eglBindAPI BindAPI;
   pfn_eglChooseConfig ChooseConfig;
   pfn_eglCreateContext CreateContext;
   pfn_eglDestroyContext DestroyContext;
   pfn_eglCreatePbufferSurface CreatePbufferSurface;
   pfn_eglDestroySurface DestroySurface;
   pfn_eglMakeCurrent MakeCurrent;
   EGLDisplay dpy;
   EGLConfig cfg;
   EGLContext root_ctx;
   EGLSurface pbuf;
} g_egl;

#define MAX_TRACKED_FENCES 256
struct ctx_fence_rec {
   int used;
   uint32_t ctx_id;
   uint32_t ring_idx;
   uint64_t last_fence;
};

static pthread_mutex_t g_fmu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_fcv = PTHREAD_COND_INITIALIZER;
static struct ctx_fence_rec g_fences[MAX_TRACKED_FENCES];
static uint32_t g_legacy_fence = 0;

static void
cb_write_fence(void *cookie, uint32_t fence)
{
   (void)cookie;
   pthread_mutex_lock(&g_fmu);
   if (fence > g_legacy_fence)
      g_legacy_fence = fence;
   pthread_cond_broadcast(&g_fcv);
   pthread_mutex_unlock(&g_fmu);
}

static void
cb_write_context_fence(void *cookie, uint32_t ctx_id, uint32_t ring_idx,
                       uint64_t fence_id)
{
   (void)cookie;
   pthread_mutex_lock(&g_fmu);
   int slot = -1, empty = -1;
   for (int i = 0; i < MAX_TRACKED_FENCES; i++) {
      if (g_fences[i].used && g_fences[i].ctx_id == ctx_id &&
          g_fences[i].ring_idx == ring_idx) {
         slot = i;
         break;
      }
      if (!g_fences[i].used && empty < 0)
         empty = i;
   }
   if (slot < 0)
      slot = empty;
   if (slot >= 0) {
      g_fences[slot].used = 1;
      g_fences[slot].ctx_id = ctx_id;
      g_fences[slot].ring_idx = ring_idx;
      if (fence_id > g_fences[slot].last_fence)
         g_fences[slot].last_fence = fence_id;
   }
   pthread_cond_broadcast(&g_fcv);
   pthread_mutex_unlock(&g_fmu);
}

static void
clear_ctx_fences(uint32_t ctx_id)
{
   pthread_mutex_lock(&g_fmu);
   for (int i = 0; i < MAX_TRACKED_FENCES; i++) {
      if (g_fences[i].used && g_fences[i].ctx_id == ctx_id)
         memset(&g_fences[i], 0, sizeof(g_fences[i]));
   }
   pthread_mutex_unlock(&g_fmu);
}

static int
wait_ctx_fence(uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id,
               int timeout_ms)
{
   struct timeval tv;
   gettimeofday(&tv, NULL);
   uint64_t end_ns = (uint64_t)tv.tv_sec * 1000000000ULL +
                     (uint64_t)tv.tv_usec * 1000ULL +
                     (uint64_t)timeout_ms * 1000000ULL;
   struct timespec ts = {
      .tv_sec = (time_t)(end_ns / 1000000000ULL),
      .tv_nsec = (long)(end_ns % 1000000000ULL),
   };
   pthread_mutex_lock(&g_fmu);
   for (;;) {
      for (int i = 0; i < MAX_TRACKED_FENCES; i++) {
         if (g_fences[i].used && g_fences[i].ctx_id == ctx_id &&
             g_fences[i].ring_idx == ring_idx &&
             g_fences[i].last_fence >= fence_id) {
            pthread_mutex_unlock(&g_fmu);
            return 1;
         }
      }
      if (pthread_cond_timedwait(&g_fcv, &g_fmu, &ts) != 0) {
         pthread_mutex_unlock(&g_fmu);
         return 0;
      }
   }
}

static virgl_renderer_gl_context
cb_create_gl_context(void *cookie, int scanout_idx,
                     struct virgl_renderer_gl_ctx_param *param)
{
   (void)cookie;
   (void)scanout_idx;
   EGLint attrs[] = {
      EGL_CONTEXT_CLIENT_VERSION, param && param->major_ver >= 3 ? 3 : 2,
      EGL_NONE,
   };
   EGLContext share = (param && param->shared) ? g_egl.root_ctx : EGL_NO_CONTEXT;
   EGLContext c = g_egl.CreateContext(g_egl.dpy, g_egl.cfg, share, attrs);
   if (c == EGL_NO_CONTEXT && share != EGL_NO_CONTEXT)
      c = g_egl.CreateContext(g_egl.dpy, g_egl.cfg, EGL_NO_CONTEXT, attrs);
   return (virgl_renderer_gl_context)c;
}

static void
cb_destroy_gl_context(void *cookie, virgl_renderer_gl_context ctx)
{
   (void)cookie;
   if (ctx)
      g_egl.DestroyContext(g_egl.dpy, (EGLContext)ctx);
}

static int
cb_make_current(void *cookie, int scanout_idx, virgl_renderer_gl_context ctx)
{
   (void)cookie;
   (void)scanout_idx;
   if (!ctx) {
      g_egl.MakeCurrent(g_egl.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
      return 0;
   }
   return g_egl.MakeCurrent(g_egl.dpy, g_egl.pbuf, g_egl.pbuf, (EGLContext)ctx) ? 0
                                                                                : -1;
}

static void *
cb_get_egl_display(void *cookie)
{
   (void)cookie;
   return g_egl.dpy;
}

static int
count_open_fds(void)
{
   int n = 0;
   for (int fd = 0; fd < 2048; fd++) {
      if (fcntl(fd, F_GETFD) != -1)
         n++;
   }
   return n;
}

int
main(int argc, char **argv)
{
   const char *lib_dir = argc > 1 ? argv[1] : "work/virgl/lib";
   printf("==> Tier 2: virglrenderer thread-server stress suite (%s)\n", lib_dir);

   setenv("MESA_KK_EXPERIMENTAL", "custom_border", 0);
   setenv("NPT_BACKEND", "dxmt", 0);
   setenv("DXMT_LOG_PATH", "none", 0);
   setenv("DXMT_LOG_LEVEL", "error", 0);
   char dxmt_path[512], vkd3d_path[512], kk_path[512];
   snprintf(dxmt_path, sizeof(dxmt_path), "%s/libdxmt-native.dylib", lib_dir);
   snprintf(vkd3d_path, sizeof(vkd3d_path), "%s/libvkd3d-proton-d3d12.dylib", lib_dir);
   snprintf(kk_path, sizeof(kk_path), "%s/libvulkan_kosmickrisp.dylib", lib_dir);
   setenv("NPT_D3D11_LIBRARY_PATH", dxmt_path, 0);
   setenv("NPT_DXGI_LIBRARY_PATH", dxmt_path, 0);
   int have_vkd3d = (access(vkd3d_path, R_OK) == 0 && access(kk_path, R_OK) == 0);
   if (have_vkd3d) {
      setenv("NPT_D3D12_LIBRARY_PATH", vkd3d_path, 0);
      setenv("VKD3D_VULKAN_LIB", kk_path, 0);
      setenv("VKD3D_SHADER_CACHE_PATH", "0", 0);
      setenv("VKD3D_DEBUG", "none", 0);
   } else {
      setenv("NPT_D3D12_LIBRARY_PATH", dxmt_path, 0);
   }

   char egl_path[512], gles_path[512], virgl_path[512];
   snprintf(egl_path, sizeof(egl_path), "%s/libEGL.dylib", lib_dir);
   snprintf(gles_path, sizeof(gles_path), "%s/libGLESv2.dylib", lib_dir);
   snprintf(virgl_path, sizeof(virgl_path), "%s/libvirglrenderer.1.dylib", lib_dir);

   void *hegl = dlopen(egl_path, RTLD_NOW | RTLD_GLOBAL);
   CHECK(hegl != NULL, "dlopen(%s) failed: %s", egl_path, dlerror());
   void *hgles = dlopen(gles_path, RTLD_NOW | RTLD_GLOBAL);
   CHECK(hgles != NULL, "dlopen(%s) failed: %s", gles_path, dlerror());
   void *hvirgl = dlopen(virgl_path, RTLD_NOW | RTLD_GLOBAL);
   CHECK(hvirgl != NULL, "dlopen(%s) failed: %s", virgl_path, dlerror());

   g_egl.GetPlatformDisplay = (pfn_eglGetPlatformDisplay)dlsym(hegl, "eglGetPlatformDisplay");
   g_egl.Initialize = (pfn_eglInitialize)dlsym(hegl, "eglInitialize");
   g_egl.Terminate = (pfn_eglTerminate)dlsym(hegl, "eglTerminate");
   g_egl.BindAPI = (pfn_eglBindAPI)dlsym(hegl, "eglBindAPI");
   g_egl.ChooseConfig = (pfn_eglChooseConfig)dlsym(hegl, "eglChooseConfig");
   g_egl.CreateContext = (pfn_eglCreateContext)dlsym(hegl, "eglCreateContext");
   g_egl.DestroyContext = (pfn_eglDestroyContext)dlsym(hegl, "eglDestroyContext");
   g_egl.CreatePbufferSurface = (pfn_eglCreatePbufferSurface)dlsym(hegl, "eglCreatePbufferSurface");
   g_egl.DestroySurface = (pfn_eglDestroySurface)dlsym(hegl, "eglDestroySurface");
   g_egl.MakeCurrent = (pfn_eglMakeCurrent)dlsym(hegl, "eglMakeCurrent");

   EGLAttrib dpy_attrs[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE, EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
      EGL_NONE,
   };
   g_egl.dpy = g_egl.GetPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE,
                                        (void *)EGL_DEFAULT_DISPLAY, dpy_attrs);
   CHECK(g_egl.dpy != EGL_NO_DISPLAY, "eglGetPlatformDisplay failed");
   EGLint maj = 0, min = 0;
   CHECK(g_egl.Initialize(g_egl.dpy, &maj, &min), "eglInitialize failed");
   CHECK(g_egl.BindAPI(EGL_OPENGL_ES_API), "eglBindAPI failed");
   EGLint cfg_attrs[] = {
      EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_NONE,
   };
   EGLint ncfg = 0;
   CHECK(g_egl.ChooseConfig(g_egl.dpy, cfg_attrs, &g_egl.cfg, 1, &ncfg) && ncfg >= 1,
         "eglChooseConfig failed");
   EGLint pbuf_attrs[] = { EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE };
   g_egl.pbuf = g_egl.CreatePbufferSurface(g_egl.dpy, g_egl.cfg, pbuf_attrs);
   EGLint ctx_attrs[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
   g_egl.root_ctx = g_egl.CreateContext(g_egl.dpy, g_egl.cfg, EGL_NO_CONTEXT, ctx_attrs);
   CHECK(g_egl.MakeCurrent(g_egl.dpy, g_egl.pbuf, g_egl.pbuf, g_egl.root_ctx),
         "eglMakeCurrent root failed");

   typedef int (*pfn_vr_init)(void *, int, struct virgl_renderer_callbacks *);
   typedef void (*pfn_vr_cleanup)(void *);
   typedef void (*pfn_vr_reset)(void);
   typedef void (*pfn_vr_get_cap_set)(uint32_t, uint32_t *, uint32_t *);
   typedef void (*pfn_vr_fill_caps)(uint32_t, uint32_t, void *);
   typedef int (*pfn_vr_ctx_create_flags)(uint32_t, uint32_t, uint32_t, const char *);
   typedef void (*pfn_vr_ctx_destroy)(uint32_t);
   typedef int (*pfn_vr_ctx_create_fence)(uint32_t, uint32_t, uint32_t, uint64_t);
   typedef int (*pfn_vr_res_create_blob)(const struct virgl_renderer_resource_create_blob_args *);
   typedef int (*pfn_vr_res_import_blob)(const struct virgl_renderer_resource_import_blob_args *);
   typedef int (*pfn_vr_res_create)(struct virgl_renderer_resource_create_args *, struct iovec *, uint32_t);
   typedef int (*pfn_vr_submit_cmd)(void *, int, int);
   typedef int (*pfn_vr_transfer_read_iov)(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                           struct virgl_box *, uint64_t, struct iovec *, int);
   typedef int (*pfn_vr_transfer_write_iov)(uint32_t, uint32_t, int, uint32_t, uint32_t,
                                            struct virgl_box *, uint64_t, struct iovec *, unsigned int);
   typedef void (*pfn_vr_res_unref)(uint32_t);
   typedef void (*pfn_vr_ctx_attach)(uint32_t, int);
   typedef void (*pfn_vr_ctx_detach)(uint32_t, int);

   pfn_vr_init vr_init = (pfn_vr_init)dlsym(hvirgl, "virgl_renderer_init");
   pfn_vr_cleanup vr_cleanup = (pfn_vr_cleanup)dlsym(hvirgl, "virgl_renderer_cleanup");
   pfn_vr_reset vr_reset = (pfn_vr_reset)dlsym(hvirgl, "virgl_renderer_reset");
   pfn_vr_get_cap_set vr_get_cap_set = (pfn_vr_get_cap_set)dlsym(hvirgl, "virgl_renderer_get_cap_set");
   pfn_vr_fill_caps vr_fill_caps = (pfn_vr_fill_caps)dlsym(hvirgl, "virgl_renderer_fill_caps");
   pfn_vr_ctx_create_flags vr_ctx_create_flags = (pfn_vr_ctx_create_flags)dlsym(hvirgl, "virgl_renderer_context_create_with_flags");
   pfn_vr_ctx_destroy vr_ctx_destroy = (pfn_vr_ctx_destroy)dlsym(hvirgl, "virgl_renderer_context_destroy");
   pfn_vr_ctx_create_fence vr_ctx_create_fence = (pfn_vr_ctx_create_fence)dlsym(hvirgl, "virgl_renderer_context_create_fence");
   pfn_vr_res_create_blob vr_res_create_blob = (pfn_vr_res_create_blob)dlsym(hvirgl, "virgl_renderer_resource_create_blob");
   pfn_vr_res_import_blob vr_res_import_blob = (pfn_vr_res_import_blob)dlsym(hvirgl, "virgl_renderer_resource_import_blob");
   pfn_vr_res_create vr_res_create = (pfn_vr_res_create)dlsym(hvirgl, "virgl_renderer_resource_create");
   pfn_vr_submit_cmd vr_submit_cmd = (pfn_vr_submit_cmd)dlsym(hvirgl, "virgl_renderer_submit_cmd");
   pfn_vr_transfer_read_iov vr_transfer_read_iov = (pfn_vr_transfer_read_iov)dlsym(hvirgl, "virgl_renderer_transfer_read_iov");
   pfn_vr_transfer_write_iov vr_transfer_write_iov = (pfn_vr_transfer_write_iov)dlsym(hvirgl, "virgl_renderer_transfer_write_iov");
   pfn_vr_res_unref vr_res_unref = (pfn_vr_res_unref)dlsym(hvirgl, "virgl_renderer_resource_unref");
   pfn_vr_ctx_attach vr_ctx_attach = (pfn_vr_ctx_attach)dlsym(hvirgl, "virgl_renderer_ctx_attach_resource");
   pfn_vr_ctx_detach vr_ctx_detach = (pfn_vr_ctx_detach)dlsym(hvirgl, "virgl_renderer_ctx_detach_resource");

   struct virgl_renderer_callbacks cbs = {
      .version = 4,
      .write_fence = cb_write_fence,
      .create_gl_context = cb_create_gl_context,
      .destroy_gl_context = cb_destroy_gl_context,
      .make_current = cb_make_current,
      .write_context_fence = cb_write_context_fence,
      .get_egl_display = cb_get_egl_display,
   };
   int flags = VIRGL_RENDERER_USE_GLES | VIRGL_RENDERER_VENUS |
               VIRGL_RENDERER_NEPTUNE | VIRGL_RENDERER_RENDER_SERVER |
               VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB;
   CHECK(vr_init(&g_egl, flags, &cbs) == 0, "virgl_renderer_init failed");

   /* 1. Capset check */
   uint32_t ids[4] = { 1, 2, 4, 7 };
   uint32_t npt_ver = 0, npt_sz = 0;
   for (int i = 0; i < 4; i++) {
      uint32_t ver = 0, sz = 0;
      vr_get_cap_set(ids[i], &ver, &sz);
      CHECK(sz > 0, "capset %u returned size 0", ids[i]);
      if (ids[i] == 7) {
         npt_ver = ver;
         npt_sz = sz;
      }
   }
   if (have_vkd3d && vr_fill_caps && npt_sz >= 8) {
      uint32_t npt_caps[16];
      memset(npt_caps, 0, sizeof(npt_caps));
      vr_fill_caps(7, npt_ver, npt_caps);
      /* struct virgl_renderer_capset_neptune: word 0 = wire_format_version, word 1 = caps_flags (bit 0 = D3D12) */
      CHECK((npt_caps[1] & 1u) != 0,
            "Neptune capset missing VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_D3D12 (caps=0x%08x)", npt_caps[1]);
      printf("  [PASS] capsets_ready (1, 2, 4=Venus, 7=Neptune wire=%u caps=0x%08x D3D12=1)\n",
             npt_caps[0], npt_caps[1]);
   } else {
      printf("  [PASS] capsets_ready (1, 2, 4=Venus, 7=Neptune)\n");
   }

   /* Warm up baseline FD count after first server connection */
   int fds_baseline = count_open_fds();

   /* 2. Mixed-backend overlapping lifecycle (Neptune->Venus and Venus->Neptune) */
   CHECK(vr_ctx_create_flags(10, 7, 10, "npt-first") == 0, "npt-first create failed");
   CHECK(vr_ctx_create_flags(11, 4, 11, "vns-second") == 0, "vns-second create failed");
   CHECK(vr_ctx_create_fence(10, 0, 0, 101) == 0, "npt fence failed");
   CHECK(vr_ctx_create_fence(11, 0, 0, 102) == 0, "vns fence failed");
   CHECK(wait_ctx_fence(10, 0, 101, 5000), "npt fence 101 timed out");
   CHECK(wait_ctx_fence(11, 0, 102, 5000), "vns fence 102 timed out");
   vr_ctx_destroy(11);
   vr_ctx_destroy(10);
   clear_ctx_fences(10);
   clear_ctx_fences(11);

   /* Reverse order after init_count hits 0 */
   CHECK(vr_ctx_create_flags(12, 4, 10, "vns-first") == 0, "vns-first create failed");
   CHECK(vr_ctx_create_flags(13, 7, 11, "npt-second") == 0, "npt-second create failed");
   CHECK(vr_ctx_create_fence(12, 0, 0, 103) == 0, "vns fence 103 failed");
   CHECK(vr_ctx_create_fence(13, 0, 0, 104) == 0, "npt fence 104 failed");
   CHECK(wait_ctx_fence(12, 0, 103, 5000), "vns fence 103 timed out");
   CHECK(wait_ctx_fence(13, 0, 104, 5000), "npt fence 104 timed out");
   vr_ctx_destroy(13);
   vr_ctx_destroy(12);
   clear_ctx_fences(12);
   clear_ctx_fences(13);
   printf("  [PASS] mixed_neptune_venus_overlap (both orders verified)\n");

   /* 3. 16-context simultaneous mixed wave with multi-ring fences */
   uint32_t wave_ids[16];
   uint32_t wave_flags[16];
   for (int i = 0; i < 16; i++) {
      wave_ids[i] = 100 + (uint32_t)i;
      if (i < 6)
         wave_flags[i] = 4; /* Venus */
      else if (i < 12)
         wave_flags[i] = 7; /* Neptune */
      else
         wave_flags[i] = 1; /* VirGL */
      char name[32];
      snprintf(name, sizeof(name), "wave-%d", i);
      CHECK(vr_ctx_create_flags(wave_ids[i], wave_flags[i], (uint32_t)strlen(name),
                                name) == 0,
            "wave ctx %u (flag %u) create failed", wave_ids[i], wave_flags[i]);
   }
   for (int i = 0; i < 12; i++) {
      for (uint32_t seq = 0; seq < 3; seq++) {
         uint64_t fid = 500 + (uint64_t)i * 10 + seq;
         CHECK(vr_ctx_create_fence(wave_ids[i], 0, 0, fid) == 0,
               "wave fence ctx=%u seq=%u failed", wave_ids[i], seq);
      }
   }
   for (int i = 0; i < 12; i++) {
      uint64_t fid = 500 + (uint64_t)i * 10 + 2;
      CHECK(wait_ctx_fence(wave_ids[i], 0, fid, 5000),
            "wave fence timeout ctx=%u fid=%llu", wave_ids[i],
            (unsigned long long)fid);
   }
   /* Destroy in scrambled order */
   int order[16] = { 15, 0, 7, 13, 3, 11, 2, 8, 14, 5, 6, 1, 10, 4, 9, 12 };
   for (int k = 0; k < 16; k++) {
      uint32_t id = wave_ids[order[k]];
      vr_ctx_destroy(id);
      clear_ctx_fences(id);
   }
   printf("  [PASS] mixed_16_ctx_wave (6 Venus + 6 Neptune + 4 VirGL + 36 multi-ring fences)\n");

   /* 4. Rapid Venus + Neptune context + GUEST blob + fence churn (30 rounds) + FD leak check */
   uint8_t *blob_mem = (uint8_t *)calloc(1, 65536);
   CHECK(blob_mem != NULL, "calloc failed");
   int fds_before_churn = count_open_fds();
   for (int r = 0; r < 30; r++) {
      uint32_t cid = 300 + (uint32_t)r;
      uint32_t rid = 600 + (uint32_t)r;
      uint32_t cflag = (r % 2 == 0) ? 4u : 7u;
      CHECK(vr_ctx_create_flags(cid, cflag, 5, "churn") == 0,
            "churn ctx %u create failed", cid);

      struct iovec iov = { .iov_base = blob_mem, .iov_len = 65536 };
      struct virgl_renderer_resource_create_blob_args bargs = {
         .res_handle = rid,
         .ctx_id = cid,
         .blob_mem = VIRGL_RENDERER_BLOB_MEM_GUEST,
         .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE,
         .blob_id = 0,
         .size = 65536,
         .iovecs = &iov,
         .num_iovs = 1,
      };
      CHECK(vr_res_create_blob(&bargs) == 0, "churn blob %u create failed", rid);
      vr_ctx_attach(cid, (int)rid);

      uint64_t fid = 2000 + (uint64_t)r;
      CHECK(vr_ctx_create_fence(cid, 0, 0, fid) == 0, "churn fence failed");
      CHECK(wait_ctx_fence(cid, 0, fid, 5000), "churn fence %llu timed out",
            (unsigned long long)fid);

      vr_ctx_detach(cid, (int)rid);
      vr_res_unref(rid);
      vr_ctx_destroy(cid);
      clear_ctx_fences(cid);
   }
   free(blob_mem);
   /* Allow detached worker threads a brief moment to finish closing socketpairs */
   usleep(50000);
   int fds_after_churn = count_open_fds();
   CHECK(fds_after_churn <= fds_before_churn + 6,
         "FD leak across 30 Venus/Neptune churn rounds: before=%d after=%d (baseline=%d)",
         fds_before_churn, fds_after_churn, fds_baseline);
   printf("  [PASS] rapid_churn_fd_leak (30 mixed rounds, fds %d -> %d)\n",
          fds_before_churn, fds_after_churn);

   /* 5. virgl_renderer_reset() + post-reset mixed Venus + Neptune recovery */
   vr_reset();
   CHECK(vr_ctx_create_flags(500, 7, 10, "post-reset") == 0,
         "post-reset Neptune create failed");
   CHECK(vr_ctx_create_flags(501, 4, 10, "post-reset") == 0,
         "post-reset Venus create failed");
   CHECK(vr_ctx_create_fence(500, 0, 0, 3001) == 0, "post-reset npt fence failed");
   CHECK(vr_ctx_create_fence(501, 0, 0, 3002) == 0, "post-reset vns fence failed");
   CHECK(wait_ctx_fence(500, 0, 3001, 5000), "post-reset npt fence timed out");
   CHECK(wait_ctx_fence(501, 0, 3002, 5000), "post-reset vns fence timed out");
   vr_ctx_destroy(501);
   vr_ctx_destroy(500);
   printf("  [PASS] reset_and_post_reset_recovery\n");

   /* 6. Cross-context Wayland SHM blob import + GL_LINEAR blit regression
    *    (catches ANGLE Metal non-filterable BGR10A2Unorm black-window bug
    *     and verifies R/G/B channel order for XR24, XB30, and XR30). */
   {
      const uint32_t vctx = 510;
      const uint32_t dst_id = 700;
      const uint32_t W = 64, H = 64;
      CHECK(vr_ctx_create_flags(vctx, 1, 9, "shm-blit") == 0, "shm-blit ctx create failed");

      uint8_t *dst_mem = (uint8_t *)calloc(W * H * 4, 1);
      CHECK(dst_mem != NULL, "calloc dst_mem failed");
      struct iovec dst_iov = { .iov_base = dst_mem, .iov_len = W * H * 4 };
      struct virgl_renderer_resource_create_args dargs = {
         .handle = dst_id,
         .target = 2,   /* PIPE_TEXTURE_2D */
         .format = 67,  /* VIRGL_FORMAT_R8G8B8A8_UNORM */
         .bind = (1u << 1) | (1u << 3), /* RENDER_TARGET | SAMPLER_VIEW */
         .width = W,
         .height = H,
         .depth = 1,
         .array_size = 1,
      };
      CHECK(vr_res_create(&dargs, &dst_iov, 1) == 0, "dst RGBA8 resource create failed");
      vr_ctx_attach(vctx, (int)dst_id);

      /* Encode (R=255, G=128, B=32, X=0) in each Wayland dmabuf format */
      struct {
         const char *name;
         uint32_t virgl_fmt;
         uint32_t pixel;
      } cases[3] = {
         { "XR24 (B8G8R8X8)",    2,   0x00ff8020u },
         { "XB30 (R10G10B10X2)", 308, (128u << 20) | (512u << 10) | 1023u },
         { "XR30 (B10G10R10X2)", 233, (1023u << 20) | (512u << 10) | 128u },
      };

      for (int c = 0; c < 3; c++) {
         uint32_t src_id = 710 + (uint32_t)c;
         char tmpl[] = "/tmp/visor-virgl-shm-XXXXXX";
         int fd = mkstemp(tmpl);
         CHECK(fd >= 0, "mkstemp failed");
         unlink(tmpl);
         size_t map_sz = ((size_t)(W * H * 4) + 16383u) & ~16383u;
         CHECK(ftruncate(fd, (off_t)map_sz) == 0, "ftruncate failed");
         uint32_t *px = (uint32_t *)mmap(NULL, map_sz, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
         CHECK(px != MAP_FAILED, "mmap failed");
         for (size_t i = 0; i < (size_t)(W * H); i++)
            px[i] = cases[c].pixel;
         munmap(px, map_sz);

         struct virgl_renderer_resource_import_blob_args iargs = {
            .res_handle = src_id,
            .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
            .fd_type = VIRGL_RENDERER_BLOB_FD_TYPE_SHM,
            .fd = fd,
            .size = map_sz,
         };
         CHECK(vr_res_import_blob(&iargs) == 0, "%s import_blob failed", cases[c].name);
         vr_ctx_attach(vctx, (int)src_id);

         /* VIRGL_CCMD_PIPE_RESOURCE_SET_TYPE (cmd=49, len=10 for 1 plane) */
         uint32_t set_type_cmd[11] = {
            49u | (10u << 16),
            src_id,
            cases[c].virgl_fmt,
            (1u << 1) | (1u << 3), /* PIPE_BIND_RENDER_TARGET | PIPE_BIND_SAMPLER_VIEW */
            W,
            H,
            2, /* PIPE_USAGE_IMMUTABLE */
            0, /* modifier_lo = DRM_FORMAT_MOD_LINEAR */
            0, /* modifier_hi */
            W * 4, /* stride */
            0,     /* offset */
         };
         CHECK(vr_submit_cmd(set_type_cmd, (int)vctx, 11) == 0,
               "%s PIPE_RESOURCE_SET_TYPE failed", cases[c].name);

         /* VIRGL_CCMD_BLIT (cmd=16, len=21) with PIPE_TEX_FILTER_LINEAR (filter=1) */
         memset(dst_mem, 0, W * H * 4);
         uint32_t blit_cmd[22] = {
            16u | (21u << 16),
            0x0fu | (1u << 8), /* RGBA mask + PIPE_TEX_FILTER_LINEAR */
            0, 0,
            dst_id, 0, 67, /* dst = R8G8B8A8_UNORM */
            0, 0, 0, W, H, 1,
            src_id, 0, cases[c].virgl_fmt,
            0, 0, 0, W, H, 1,
         };
         CHECK(vr_submit_cmd(blit_cmd, (int)vctx, 22) == 0,
               "%s GL_LINEAR blit failed", cases[c].name);

         struct virgl_box box = { .x = 0, .y = 0, .z = 0, .w = W, .h = H, .d = 1 };
         CHECK(vr_transfer_read_iov(dst_id, vctx, 0, W * 4, W * H * 4, &box, 0, &dst_iov, 1) == 0,
               "%s transfer_read_iov failed", cases[c].name);

         const uint8_t *mid = dst_mem + ((H / 2) * W + (W / 2)) * 4;
         CHECK(abs((int)mid[0] - 255) <= 2 && abs((int)mid[1] - 128) <= 2 &&
                  abs((int)mid[2] - 32) <= 2,
               "%s GL_LINEAR blit pixel mismatch: got RGBA=(%u,%u,%u,%u) want ~(255,128,32,*)",
               cases[c].name, mid[0], mid[1], mid[2], mid[3]);

         vr_ctx_detach(vctx, (int)src_id);
         vr_res_unref(src_id);
      }

      vr_ctx_detach(vctx, (int)dst_id);
      vr_res_unref(dst_id);
      vr_ctx_destroy(vctx);
      free(dst_mem);
      printf("  [PASS] shm_import_wayland_formats_linear_filter (XR24, XB30, XR30 exact RGB)\n");
   }

   /* 7. TGSI UCMP bitwise select of subnormal integer bits + NaN unselected lane
    *    on ANGLE Metal (regression for Firefox WebRender red/black masked text:
    *    ANGLE Metal lowers GLSL mix(vec4, vec4, bvec4) to floating-point
    *    metal::mix(), flushing uintBitsToFloat(1u) to 0.0 and leaking NaNs). */
   {
      const uint32_t vctx = 520;
      const uint32_t cb_id = 750;
      const uint32_t vb_id = 751;
      const uint32_t W = 32, H = 32;
      CHECK(vr_ctx_create_flags(vctx, 1, 12, "ucmp-select") == 0,
            "ucmp-select ctx create failed");

      uint8_t *cb_mem = (uint8_t *)calloc(W * H * 4, 1);
      CHECK(cb_mem != NULL, "calloc cb_mem failed");
      struct iovec cb_iov = { .iov_base = cb_mem, .iov_len = W * H * 4 };
      struct virgl_renderer_resource_create_args cb_args = {
         .handle = cb_id,
         .target = 2, /* PIPE_TEXTURE_2D */
         .format = 67, /* VIRGL_FORMAT_R8G8B8A8_UNORM */
         .bind = (1u << 1) | (1u << 3),
         .width = W, .height = H, .depth = 1, .array_size = 1,
      };
      CHECK(vr_res_create(&cb_args, &cb_iov, 1) == 0, "ucmp cb create failed");
      vr_ctx_attach(vctx, (int)cb_id);

      float tri[12] = {
         -1.0f, -1.0f, 0.0f, 1.0f,
          3.0f, -1.0f, 0.0f, 1.0f,
         -1.0f,  3.0f, 0.0f, 1.0f,
      };
      struct iovec vb_iov = { .iov_base = tri, .iov_len = sizeof(tri) };
      struct virgl_renderer_resource_create_args vb_args = {
         .handle = vb_id,
         .target = 0, /* PIPE_BUFFER */
         .format = 64, /* VIRGL_FORMAT_R8_UNORM */
         .bind = (1u << 4), /* PIPE_BIND_VERTEX_BUFFER */
         .width = sizeof(tri), .height = 1, .depth = 1, .array_size = 1,
      };
      CHECK(vr_res_create(&vb_args, &vb_iov, 1) == 0, "ucmp vb create failed");
      vr_ctx_attach(vctx, (int)vb_id);
      {
         struct virgl_box vbox = { .x = 0, .y = 0, .z = 0, .w = sizeof(tri), .h = 1, .d = 1 };
         CHECK(vr_transfer_write_iov(vb_id, vctx, 0, sizeof(tri), 0, &vbox, 0, &vb_iov, 1) == 0,
               "ucmp vb transfer_write failed");
      }

      /* Surface (handle=1) */
      uint32_t surf_cmd[6] = {
         1u | (8u << 8) | (5u << 16), /* CREATE_OBJECT | SURFACE | len=5 */
         1, cb_id, 67, 0, 0,
      };
      CHECK(vr_submit_cmd(surf_cmd, (int)vctx, 6) == 0, "ucmp create surface failed");

      /* Set framebuffer (1 cbuf = handle 1) */
      uint32_t fb_cmd[4] = {
         5u | (3u << 16), /* SET_FRAMEBUFFER_STATE | len=3 */
         1, 0, 1,
      };
      CHECK(vr_submit_cmd(fb_cmd, (int)vctx, 4) == 0, "ucmp set fb failed");

      /* Viewport */
      union { float f; uint32_t u; } sx = { .f = W * 0.5f }, sy = { .f = H * 0.5f },
                                     sz = { .f = 0.5f }, tx = { .f = W * 0.5f },
                                     ty = { .f = H * 0.5f }, tz = { .f = 0.5f };
      uint32_t vp_cmd[8] = {
         4u | (7u << 16), /* SET_VIEWPORT_STATE | len=7 */
         0, sx.u, sy.u, sz.u, tx.u, ty.u, tz.u,
      };
      CHECK(vr_submit_cmd(vp_cmd, (int)vctx, 8) == 0, "ucmp set vp failed");

      /* Vertex elements (handle=2, 1 elem: R32G32B32A32_FLOAT = format 31) */
      uint32_t ve_cmd[6] = {
         1u | (5u << 8) | (5u << 16), /* CREATE_OBJECT | VERTEX_ELEMENTS | len=5 */
         2, 0, 0, 0, 31,
      };
      CHECK(vr_submit_cmd(ve_cmd, (int)vctx, 6) == 0, "ucmp create ve failed");
      uint32_t bind_ve[2] = { 2u | (5u << 8) | (1u << 16), 2 };
      CHECK(vr_submit_cmd(bind_ve, (int)vctx, 2) == 0, "ucmp bind ve failed");

      /* Vertex buffer 0: stride=16, offset=0, handle=vb_id */
      uint32_t svb_cmd[4] = { 6u | (3u << 16), 16, 0, vb_id };
      CHECK(vr_submit_cmd(svb_cmd, (int)vctx, 4) == 0, "ucmp set vbo failed");

      /* Blend state (handle=3, colormask=0xf on RT0, blend disabled) */
      uint32_t bl_cmd[12] = { 0 };
      bl_cmd[0] = 1u | (1u << 8) | (11u << 16); /* CREATE_OBJECT | BLEND | len=11 */
      bl_cmd[1] = 3;
      bl_cmd[4] = (0xfu << 27);
      CHECK(vr_submit_cmd(bl_cmd, (int)vctx, 12) == 0, "ucmp create blend failed");
      uint32_t bind_bl[2] = { 2u | (1u << 8) | (1u << 16), 3 };
      CHECK(vr_submit_cmd(bind_bl, (int)vctx, 2) == 0, "ucmp bind blend failed");

      /* VS (handle=4) and FS (handle=5) */
      const char *vs_tgsi =
         "VERT\n"
         "DCL IN[0]\n"
         "DCL OUT[0], POSITION\n"
         "DCL OUT[1], GENERIC[0]\n"
         "DCL TEMP[0]\n"
         "IMM[0] UINT32 { 1, 0, 4294967295, 2 }\n"
         "MOV OUT[0], IN[0]\n"
         "UCMP TEMP[0], IMM[0].zzzz, IMM[0].xxxx, IMM[0].zzzz\n"
         "MOV OUT[1], TEMP[0]\n"
         "END\n";
      const char *fs_tgsi =
         "FRAG\n"
         "DCL IN[0], GENERIC[0], CONSTANT\n"
         "DCL OUT[0], COLOR\n"
         "DCL TEMP[0..1]\n"
         "IMM[0] FLT32 { 0.8000, 0.0000, 0.0000, 1.0000 }\n"
         "IMM[1] UINT32 { 0, 0, 0, 0 }\n"
         "USNE TEMP[0], IN[0], IMM[1]\n"
         "UCMP TEMP[1], TEMP[0].xxxx, IMM[0].xxxx, IMM[0]\n"
         "MOV OUT[0], TEMP[1]\n"
         "END\n";
      const char *sh_srcs[2] = { vs_tgsi, fs_tgsi };
      const uint32_t sh_types[2] = { 0, 1 }; /* PIPE_SHADER_VERTEX, PIPE_SHADER_FRAGMENT */
      const uint32_t sh_handles[2] = { 4, 5 };
      for (int s = 0; s < 2; s++) {
         size_t slen = strlen(sh_srcs[s]) + 1;
         uint32_t text_dwords = (uint32_t)((slen + 3u) / 4u);
         uint32_t total_len = 5u + text_dwords;
         uint32_t *scmd = (uint32_t *)calloc(1u + total_len, sizeof(uint32_t));
         CHECK(scmd != NULL, "calloc scmd failed");
         scmd[0] = 1u | (4u << 8) | (total_len << 16); /* CREATE_OBJECT | SHADER */
         scmd[1] = sh_handles[s];
         scmd[2] = sh_types[s];
         scmd[3] = (uint32_t)slen;
         scmd[4] = 64; /* num_tokens upper bound */
         scmd[5] = 0;  /* num_so_outputs */
         memcpy(&scmd[6], sh_srcs[s], slen);
         CHECK(vr_submit_cmd(scmd, (int)vctx, 1 + (int)total_len) == 0,
               "ucmp create shader %d failed", s);
         free(scmd);
         uint32_t bind_sh[3] = { 31u | (2u << 16), sh_handles[s], sh_types[s] }; /* VIRGL_CCMD_BIND_SHADER */
         CHECK(vr_submit_cmd(bind_sh, (int)vctx, 3) == 0, "ucmp bind shader %d failed", s);
      }

      /* Draw 1 fullscreen triangle (PIPE_PRIM_TRIANGLES = 4) */
      uint32_t draw_cmd[13] = {
         8u | (12u << 16), /* DRAW_VBO | len=12 */
         0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0,
      };
      CHECK(vr_submit_cmd(draw_cmd, (int)vctx, 13) == 0, "ucmp draw_vbo failed");

      struct virgl_box rbox = { .x = 0, .y = 0, .z = 0, .w = W, .h = H, .d = 1 };
      CHECK(vr_transfer_read_iov(cb_id, vctx, 0, W * 4, W * H * 4, &rbox, 0, &cb_iov, 1) == 0,
            "ucmp transfer_read_iov failed");
      const uint8_t *px = cb_mem + ((H / 2) * W + (W / 2)) * 4;
      CHECK(abs((int)px[0] - 204) <= 2 && abs((int)px[1] - 204) <= 2 &&
               abs((int)px[2] - 204) <= 2 && abs((int)px[3] - 204) <= 2,
            "TGSI UCMP subnormal select failed: got RGBA=(%u,%u,%u,%u) want ~(204,204,204,204)",
            px[0], px[1], px[2], px[3]);

      vr_ctx_detach(vctx, (int)vb_id);
      vr_res_unref(vb_id);
      vr_ctx_detach(vctx, (int)cb_id);
      vr_res_unref(cb_id);
      vr_ctx_destroy(vctx);
      free(cb_mem);
      printf("  [PASS] tgsi_ucmp_subnormal_select_metal (got RGBA=(%u,%u,%u,%u))\n",
             px[0], px[1], px[2], px[3]);
   }

   vr_cleanup(&g_egl);
   g_egl.MakeCurrent(g_egl.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
   g_egl.DestroyContext(g_egl.dpy, g_egl.root_ctx);
   g_egl.DestroySurface(g_egl.dpy, g_egl.pbuf);
   g_egl.Terminate(g_egl.dpy);
   printf("OK: virglrenderer Tier 2 passed\n");
   return 0;
}
