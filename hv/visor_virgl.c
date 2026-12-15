// Thin C shim for VirtIO-GPU 3D (VirGL + ANGLE on Metal) compiled into libvisorhv.dylib.
// Dynamically loads libGLESv2, libEGL, libepoxy, and libvirglrenderer at runtime via dlopen
// so Visor builds cleanly without external headers and falls back gracefully to 2D if absent.
// All EGL/GLES/virglrenderer calls execute on one dedicated pthread for strict EGL thread affinity.

#include "visor_hv.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

extern unsigned char *vhv_resolve_gpa_ptr(uint64_t ipa, uint64_t len);
extern int64_t vhv_shm_map_ptr(uint64_t ipa, void *host_ptr, uint64_t size, int read_write);
extern int64_t vhv_shm_unmap_ipa(uint64_t ipa, uint64_t size);
extern void vhv_shm_unmap_all(void);
extern int64_t vhv_shm_map_active_count(void);

// ---- Minimal EGL / GLES3 / virglrenderer ABI definitions (no external headers needed) ----

typedef void *EGLDisplay;
typedef void *EGLConfig;
typedef void *EGLContext;
typedef void *EGLSurface;
typedef void *EGLClientBuffer;
typedef unsigned int EGLBoolean;
typedef unsigned int EGLenum;
typedef int32_t EGLint;
typedef intptr_t EGLAttrib;

typedef unsigned int GLenum;
typedef unsigned int GLbitfield;
typedef unsigned int GLuint;
typedef int GLint;
typedef int GLsizei;
typedef unsigned char GLubyte;

#define EGL_NO_DISPLAY ((EGLDisplay)0)
#define EGL_NO_CONTEXT ((EGLContext)0)
#define EGL_NO_SURFACE ((EGLSurface)0)
#define EGL_NONE 0x3038
#define EGL_VENDOR 0x3053
#define EGL_SURFACE_TYPE 0x3033
#define EGL_PBUFFER_BIT 0x0001
#define EGL_RENDERABLE_TYPE 0x3040
#define EGL_OPENGL_ES3_BIT 0x00000040
#define EGL_RED_SIZE 0x3024
#define EGL_GREEN_SIZE 0x3023
#define EGL_BLUE_SIZE 0x3022
#define EGL_ALPHA_SIZE 0x3021
#define EGL_WIDTH 0x3057
#define EGL_HEIGHT 0x3056
#define EGL_TEXTURE_FORMAT 0x3080
#define EGL_TEXTURE_TARGET 0x3081
#define EGL_TEXTURE_RGBA 0x305E
#define EGL_TEXTURE_2D 0x305F
#define EGL_BACK_BUFFER 0x3084
#define EGL_OPENGL_ES_API 0x30A0
#define EGL_CONTEXT_MAJOR_VERSION 0x3098
#define EGL_CONTEXT_MINOR_VERSION 0x30FB

#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#define EGL_IOSURFACE_ANGLE 0x3454
#define EGL_IOSURFACE_PLANE_ANGLE 0x345A
#define EGL_TEXTURE_TYPE_ANGLE 0x345C
#define EGL_TEXTURE_INTERNAL_FORMAT_ANGLE 0x345D

#define GL_RENDERER 0x1F01
#define GL_VERSION 0x1F02
#define GL_TEXTURE_2D 0x0DE1
#define GL_FRAMEBUFFER 0x8D40
#define GL_READ_FRAMEBUFFER 0x8CA8
#define GL_DRAW_FRAMEBUFFER 0x8CA9
#define GL_FRAMEBUFFER_COMPLETE 0x8CD5
#define GL_COLOR_ATTACHMENT0 0x8CE0
#define GL_COLOR_BUFFER_BIT 0x00004000
#define GL_NEAREST 0x2600
#define GL_LINEAR 0x2601
#define GL_RGBA 0x1908
#define GL_BGRA_EXT 0x80E1
#define GL_UNSIGNED_BYTE 0x1401
#define GL_PACK_ALIGNMENT 0x0D05

#define VIRGL_RENDERER_THREAD_SYNC (1 << 1)
#define VIRGL_RENDERER_USE_GLES (1 << 4)
#define VIRGL_RENDERER_VENUS (1 << 6)
#define VIRGL_RENDERER_ASYNC_FENCE_CB (1 << 8)
#define VIRGL_RENDERER_RENDER_SERVER (1 << 9)
#define VIRGL_RENDERER_NEPTUNE (1 << 15)
#define VIRGL_RENDERER_FENCE_FLAG_MERGEABLE (1 << 0)
#define VIRGL_CAPSET_VENUS 4
#define VIRGL_CAPSET_NEPTUNE 7
#define VIRGL_RENDERER_BLOB_FD_TYPE_SHM 3
#define VIRGL_RESOURCE_Y_0_TOP (1 << 0)
#define VIRGL_RES_BIND_RENDER_TARGET (1 << 1)
#define VIRGL_RES_BIND_SAMPLER_VIEW (1 << 3)
#define VIRGL_RES_BIND_SCANOUT (1 << 18)

typedef void *virgl_renderer_gl_context;

struct virgl_box {
  uint32_t x, y, z, w, h, d;
};

struct virgl_renderer_gl_ctx_param {
  int version;
  bool shared;
  int major_ver;
  int minor_ver;
  int compat_ctx;
};

struct virgl_renderer_callbacks {
  int version;
  void (*write_fence)(void *cookie, uint32_t fence);
  virgl_renderer_gl_context (*create_gl_context)(void *cookie, int scanout_idx,
                                                 struct virgl_renderer_gl_ctx_param *param);
  void (*destroy_gl_context)(void *cookie, virgl_renderer_gl_context ctx);
  int (*make_current)(void *cookie, int scanout_idx, virgl_renderer_gl_context ctx);
  int (*get_drm_fd)(void *cookie);
  void (*write_context_fence)(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
  int (*get_server_fd)(void *cookie, uint32_t version);
  void *(*get_egl_display)(void *cookie);
};

struct virgl_renderer_resource_create_blob_args {
  uint32_t res_handle;
  uint32_t ctx_id;
  uint32_t blob_mem;
  uint32_t blob_flags;
  uint64_t blob_id;
  uint64_t size;
  const struct iovec *iovecs;
  uint32_t num_iovs;
};

struct virgl_renderer_resource_create_args {
  uint32_t handle;
  uint32_t target;
  uint32_t format;
  uint32_t bind;
  uint32_t width;
  uint32_t height;
  uint32_t depth;
  uint32_t array_size;
  uint32_t last_level;
  uint32_t nr_samples;
  uint32_t flags;
};

struct virgl_renderer_resource_info {
  uint32_t handle;
  uint32_t virgl_format;
  uint32_t width;
  uint32_t height;
  uint32_t depth;
  uint32_t flags;
  uint32_t tex_id;
  uint32_t stride;
  int drm_fourcc;
  int fd;
};

// ---- Dynamic symbol table ----

typedef EGLDisplay (*pfn_eglGetPlatformDisplay)(EGLenum, void *, const EGLAttrib *);
typedef EGLBoolean (*pfn_eglInitialize)(EGLDisplay, EGLint *, EGLint *);
typedef EGLBoolean (*pfn_eglTerminate)(EGLDisplay);
typedef EGLBoolean (*pfn_eglBindAPI)(EGLenum);
typedef EGLBoolean (*pfn_eglChooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *);
typedef EGLContext (*pfn_eglCreateContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *);
typedef EGLBoolean (*pfn_eglDestroyContext)(EGLDisplay, EGLContext);
typedef EGLBoolean (*pfn_eglMakeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);
typedef EGLContext (*pfn_eglGetCurrentContext)(void);
typedef EGLSurface (*pfn_eglCreatePbufferSurface)(EGLDisplay, EGLConfig, const EGLint *);
typedef EGLSurface (*pfn_eglCreatePbufferFromClientBuffer)(EGLDisplay, EGLenum, EGLClientBuffer, EGLConfig, const EGLint *);
typedef EGLBoolean (*pfn_eglBindTexImage)(EGLDisplay, EGLSurface, EGLint);
typedef EGLBoolean (*pfn_eglReleaseTexImage)(EGLDisplay, EGLSurface, EGLint);
typedef EGLBoolean (*pfn_eglDestroySurface)(EGLDisplay, EGLSurface);

typedef const GLubyte *(*pfn_glGetString)(GLenum);
typedef void (*pfn_glGenTextures)(GLsizei, GLuint *);
typedef void (*pfn_glDeleteTextures)(GLsizei, const GLuint *);
typedef void (*pfn_glBindTexture)(GLenum, GLuint);
typedef void (*pfn_glTexImage2D)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *);
typedef void (*pfn_glGenFramebuffers)(GLsizei, GLuint *);
typedef void (*pfn_glBindFramebuffer)(GLenum, GLuint);
typedef void (*pfn_glFramebufferTexture2D)(GLenum, GLenum, GLenum, GLuint, GLint);
typedef GLenum (*pfn_glCheckFramebufferStatus)(GLenum);
typedef void (*pfn_glBlitFramebuffer)(GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLbitfield, GLenum);
typedef void (*pfn_glReadPixels)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *);
typedef void (*pfn_glDeleteFramebuffers)(GLsizei, const GLuint *);
typedef void (*pfn_glPixelStorei)(GLenum, GLint);
typedef GLenum (*pfn_glGetError)(void);
typedef void (*pfn_glFlush)(void);
typedef void (*pfn_glFinish)(void);

typedef int (*pfn_vr_init)(void *, int, struct virgl_renderer_callbacks *);
typedef void (*pfn_vr_cleanup)(void *);
typedef void (*pfn_vr_reset)(void);
typedef void (*pfn_vr_poll)(void);
typedef void (*pfn_vr_get_cap_set)(uint32_t, uint32_t *, uint32_t *);
typedef void (*pfn_vr_fill_caps)(uint32_t, uint32_t, void *);
typedef int (*pfn_vr_ctx_create)(uint32_t, uint32_t, const char *);
typedef int (*pfn_vr_ctx_create_flags)(uint32_t, uint32_t, uint32_t, const char *);
typedef void (*pfn_vr_ctx_destroy)(uint32_t);
typedef void (*pfn_vr_ctx_attach)(int, int);
typedef void (*pfn_vr_ctx_detach)(int, int);
typedef int (*pfn_vr_res_create)(struct virgl_renderer_resource_create_args *, struct iovec *, uint32_t);
typedef int (*pfn_vr_res_create_blob)(const struct virgl_renderer_resource_create_blob_args *);
typedef int (*pfn_vr_res_map)(uint32_t, void **, uint64_t *);
typedef int (*pfn_vr_res_unmap)(uint32_t);
typedef int (*pfn_vr_res_get_map_info)(uint32_t, uint32_t *);
typedef int (*pfn_vr_res_export_blob)(uint32_t, uint32_t *, int *);
typedef void (*pfn_vr_res_unref)(uint32_t);
typedef int (*pfn_vr_res_attach_iov)(int, struct iovec *, int);
typedef void (*pfn_vr_res_detach_iov)(int, struct iovec **, int *);
typedef int (*pfn_vr_xfer_write)(uint32_t, uint32_t, int, uint32_t, uint32_t, struct virgl_box *, uint64_t, struct iovec *, unsigned int);
typedef int (*pfn_vr_xfer_read)(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, struct virgl_box *, uint64_t, struct iovec *, int);
typedef int (*pfn_vr_submit_cmd)(void *, int, int);
typedef int (*pfn_vr_create_fence)(int, uint32_t);
typedef int (*pfn_vr_ctx_create_fence)(uint32_t, uint32_t, uint32_t, uint64_t);
typedef void (*pfn_vr_ctx_poll)(uint32_t);
typedef void (*pfn_vr_force_ctx_0)(void);
typedef int (*pfn_vr_res_get_info)(int, struct virgl_renderer_resource_info *);
typedef void *(*pfn_vr_get_cursor_data)(uint32_t, uint32_t *, uint32_t *);

typedef struct blob_map_entry {
  uint32_t res_id;
  uint64_t ipa;
  void *host_ptr;
  uint64_t size;
} blob_map_entry;

#define MAX_BLOB_MAPS 4096

typedef struct ctx_fence_entry {
  bool used;
  uint32_t ctx_id;
  uint32_t ring_idx;
  uint64_t last_fence;
} ctx_fence_entry;

#define MAX_CTX_FENCES 1024

typedef struct iosurf_slot {
  IOSurfaceRef surf;
  IOSurfaceID id;
  EGLSurface pbuf;
  GLuint tex;
  GLuint fbo;
  int64_t w;
  int64_t h;
} iosurf_slot;

#define IOSURF_SLOTS 3

typedef struct cpu_iosurf_slot {
  IOSurfaceRef surf;
  IOSurfaceID id;
  int64_t w;
  int64_t h;
} cpu_iosurf_slot;

#define CPU_IOSURF_SLOTS 3

typedef struct shm_scanout_entry {
  uint32_t res_id;
  void *ptr;
  size_t size;
} shm_scanout_entry;

#define SHM_SCANOUT_CACHE_SIZE 16

typedef struct iov_entry {
  uint32_t res_id;
  struct iovec *iov;
  int count;
} iov_entry;

#define MAX_IOV_ENTRIES 4096

static struct {
  bool libs_probed;
  bool libs_loaded;
  void *h_gles;
  void *h_egl;
  void *h_epoxy;
  void *h_moltenvk;
  void *h_virgl;
  bool venus_ready;
  bool neptune_ready;
  bool has_dxmt;
  char dxmt_path[PATH_MAX];
  bool has_vkd3d;
  char vkd3d_path[PATH_MAX];
  bool has_kosmickrisp;
  char kk_path[PATH_MAX];

  pfn_eglGetPlatformDisplay eglGetPlatformDisplay;
  pfn_eglInitialize eglInitialize;
  pfn_eglTerminate eglTerminate;
  pfn_eglBindAPI eglBindAPI;
  pfn_eglChooseConfig eglChooseConfig;
  pfn_eglCreateContext eglCreateContext;
  pfn_eglDestroyContext eglDestroyContext;
  pfn_eglMakeCurrent eglMakeCurrent;
  pfn_eglGetCurrentContext eglGetCurrentContext;
  pfn_eglCreatePbufferSurface eglCreatePbufferSurface;
  pfn_eglCreatePbufferFromClientBuffer eglCreatePbufferFromClientBuffer;
  pfn_eglBindTexImage eglBindTexImage;
  pfn_eglReleaseTexImage eglReleaseTexImage;
  pfn_eglDestroySurface eglDestroySurface;

  pfn_glGetString glGetString;
  pfn_glGenTextures glGenTextures;
  pfn_glDeleteTextures glDeleteTextures;
  pfn_glBindTexture glBindTexture;
  pfn_glTexImage2D glTexImage2D;
  pfn_glGenFramebuffers glGenFramebuffers;
  pfn_glBindFramebuffer glBindFramebuffer;
  pfn_glFramebufferTexture2D glFramebufferTexture2D;
  pfn_glCheckFramebufferStatus glCheckFramebufferStatus;
  pfn_glBlitFramebuffer glBlitFramebuffer;
  pfn_glReadPixels glReadPixels;
  pfn_glDeleteFramebuffers glDeleteFramebuffers;
  pfn_glPixelStorei glPixelStorei;
  pfn_glGetError glGetError;
  pfn_glFlush glFlush;
  pfn_glFinish glFinish;

  pfn_vr_init vr_init;
  pfn_vr_cleanup vr_cleanup;
  pfn_vr_reset vr_reset;
  pfn_vr_poll vr_poll;
  pfn_vr_get_cap_set vr_get_cap_set;
  pfn_vr_fill_caps vr_fill_caps;
  pfn_vr_ctx_create vr_ctx_create;
  pfn_vr_ctx_create_flags vr_ctx_create_flags;
  pfn_vr_ctx_destroy vr_ctx_destroy;
  pfn_vr_ctx_attach vr_ctx_attach;
  pfn_vr_ctx_detach vr_ctx_detach;
  pfn_vr_res_create vr_res_create;
  pfn_vr_res_create_blob vr_res_create_blob;
  pfn_vr_res_map vr_res_map;
  pfn_vr_res_unmap vr_res_unmap;
  pfn_vr_res_get_map_info vr_res_get_map_info;
  pfn_vr_res_export_blob vr_res_export_blob;
  pfn_vr_res_unref vr_res_unref;
  pfn_vr_res_attach_iov vr_res_attach_iov;
  pfn_vr_res_detach_iov vr_res_detach_iov;
  pfn_vr_xfer_write vr_xfer_write;
  pfn_vr_xfer_read vr_xfer_read;
  pfn_vr_submit_cmd vr_submit_cmd;
  pfn_vr_create_fence vr_create_fence;
  pfn_vr_ctx_create_fence vr_ctx_create_fence;
  pfn_vr_ctx_poll vr_ctx_poll;
  pfn_vr_force_ctx_0 vr_force_ctx_0;
  pfn_vr_res_get_info vr_res_get_info;
  pfn_vr_get_cursor_data vr_get_cursor_data;

  EGLDisplay dpy;
  EGLConfig cfg;
  EGLContext root_ctx;
  EGLSurface pbuf;
  GLuint scanout_fbo;
  GLuint probe_fbo;
  GLuint probe_tex;
  iosurf_slot iosurfs[IOSURF_SLOTS];
  int iosurf_next;
  cpu_iosurf_slot cpu_iosurfs[CPU_IOSURF_SLOTS];
  int cpu_iosurf_next;
  shm_scanout_entry shm_scanouts[SHM_SCANOUT_CACHE_SIZE];
  int shm_scanout_evict;
  char renderer_name[256];

  iov_entry iovs[MAX_IOV_ENTRIES];
  blob_map_entry blobs[MAX_BLOB_MAPS];
  uint32_t proxy_ctxs[MAX_CTX_FENCES];
  unsigned char *cmd_scratch;
  size_t cmd_scratch_cap;
  unsigned char *worker_buf;
  size_t worker_buf_cap;
} g_v;

// Per-context async fence tracker (touched ONLY under g_fence_mu; never nests g_call_mu/g_rpc_mu).
static pthread_mutex_t g_fence_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_fence_cv = PTHREAD_COND_INITIALIZER;
static ctx_fence_entry g_ctx_fences[MAX_CTX_FENCES];
static uint64_t g_fence_seq = 0;

static void proxy_ctx_reset_all(void) {
  pthread_mutex_lock(&g_fence_mu);
  memset(g_v.proxy_ctxs, 0, sizeof(g_v.proxy_ctxs));
  pthread_mutex_unlock(&g_fence_mu);
}

static bool proxy_ctx_contains(uint32_t ctx_id) {
  if (ctx_id == 0) return false;
  pthread_mutex_lock(&g_fence_mu);
  bool found = false;
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_v.proxy_ctxs[i] == ctx_id) { found = true; break; }
  }
  pthread_mutex_unlock(&g_fence_mu);
  return found;
}

static void proxy_ctx_add(uint32_t ctx_id) {
  if (ctx_id == 0) return;
  pthread_mutex_lock(&g_fence_mu);
  int empty = -1;
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_v.proxy_ctxs[i] == ctx_id) {
      pthread_mutex_unlock(&g_fence_mu);
      return;
    }
    if (g_v.proxy_ctxs[i] == 0 && empty < 0) empty = i;
  }
  if (empty >= 0) g_v.proxy_ctxs[empty] = ctx_id;
  pthread_mutex_unlock(&g_fence_mu);
}

static void proxy_ctx_remove(uint32_t ctx_id) {
  if (ctx_id == 0) return;
  pthread_mutex_lock(&g_fence_mu);
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_v.proxy_ctxs[i] == ctx_id) g_v.proxy_ctxs[i] = 0;
  }
  pthread_mutex_unlock(&g_fence_mu);
}

static void ctx_fence_reset_all(void) {
  pthread_mutex_lock(&g_fence_mu);
  memset(g_ctx_fences, 0, sizeof(g_ctx_fences));
  g_fence_seq++;
  pthread_cond_broadcast(&g_fence_cv);
  pthread_mutex_unlock(&g_fence_mu);
}

static void ctx_fence_clear_ctx(uint32_t ctx_id) {
  pthread_mutex_lock(&g_fence_mu);
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_ctx_fences[i].used && g_ctx_fences[i].ctx_id == ctx_id) {
      memset(&g_ctx_fences[i], 0, sizeof(g_ctx_fences[i]));
    }
  }
  pthread_mutex_unlock(&g_fence_mu);
}

static void cb_write_context_fence(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id) {
  (void)cookie;
  pthread_mutex_lock(&g_fence_mu);
  int empty = -1;
  int found = -1;
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_ctx_fences[i].used && g_ctx_fences[i].ctx_id == ctx_id && g_ctx_fences[i].ring_idx == ring_idx) {
      found = i;
      break;
    }
    if (!g_ctx_fences[i].used && empty < 0) empty = i;
  }
  if (found >= 0) {
    if (fence_id > g_ctx_fences[found].last_fence) {
      g_ctx_fences[found].last_fence = fence_id;
    }
  } else if (empty >= 0) {
    g_ctx_fences[empty].used = true;
    g_ctx_fences[empty].ctx_id = ctx_id;
    g_ctx_fences[empty].ring_idx = ring_idx;
    g_ctx_fences[empty].last_fence = fence_id;
  }
  g_fence_seq++;
  pthread_cond_broadcast(&g_fence_cv);
  pthread_mutex_unlock(&g_fence_mu);
}

// ---- Library discovery & dynamic loading ----

static bool try_load_from_dir(const char *dir) {
  char p_gles[PATH_MAX], p_egl[PATH_MAX], p_epoxy[PATH_MAX], p_kk[PATH_MAX], p_mvk[PATH_MAX], p_dxmt[PATH_MAX], p_vkd3d[PATH_MAX], p_virgl[PATH_MAX];
  char resolved_dxmt[PATH_MAX], resolved_vkd3d[PATH_MAX], resolved_kk[PATH_MAX];
  resolved_dxmt[0] = '\0';
  resolved_vkd3d[0] = '\0';
  resolved_kk[0] = '\0';
  bool found_dxmt = false;
  bool found_vkd3d = false;
  bool loaded_kk = false;

  if (dir && dir[0] != '\0') {
    snprintf(p_gles, sizeof(p_gles), "%s/libGLESv2.dylib", dir);
    snprintf(p_egl, sizeof(p_egl), "%s/libEGL.dylib", dir);
    snprintf(p_epoxy, sizeof(p_epoxy), "%s/libepoxy.0.dylib", dir);
    snprintf(p_kk, sizeof(p_kk), "%s/libvulkan_kosmickrisp.dylib", dir);
    snprintf(p_mvk, sizeof(p_mvk), "%s/libMoltenVK.dylib", dir);
    snprintf(p_dxmt, sizeof(p_dxmt), "%s/libdxmt-native.dylib", dir);
    snprintf(p_vkd3d, sizeof(p_vkd3d), "%s/libvkd3d-proton-d3d12.dylib", dir);
    snprintf(p_virgl, sizeof(p_virgl), "%s/libvirglrenderer.1.dylib", dir);
    if (access(p_virgl, R_OK) != 0 || access(p_egl, R_OK) != 0) return false;
    if (access(p_dxmt, R_OK) == 0) {
      found_dxmt = true;
      if (realpath(p_dxmt, resolved_dxmt) == NULL) {
        snprintf(resolved_dxmt, sizeof(resolved_dxmt), "%s", p_dxmt);
      }
    }
    if (access(p_vkd3d, R_OK) == 0) {
      found_vkd3d = true;
      if (realpath(p_vkd3d, resolved_vkd3d) == NULL) {
        snprintf(resolved_vkd3d, sizeof(resolved_vkd3d), "%s", p_vkd3d);
      }
    }
  } else {
    snprintf(p_gles, sizeof(p_gles), "@rpath/libGLESv2.dylib");
    snprintf(p_egl, sizeof(p_egl), "@rpath/libEGL.dylib");
    snprintf(p_epoxy, sizeof(p_epoxy), "@rpath/libepoxy.0.dylib");
    snprintf(p_kk, sizeof(p_kk), "@rpath/libvulkan_kosmickrisp.dylib");
    snprintf(p_mvk, sizeof(p_mvk), "@rpath/libMoltenVK.dylib");
    snprintf(p_dxmt, sizeof(p_dxmt), "@rpath/libdxmt-native.dylib");
    snprintf(p_vkd3d, sizeof(p_vkd3d), "@rpath/libvkd3d-proton-d3d12.dylib");
    snprintf(p_virgl, sizeof(p_virgl), "@rpath/libvirglrenderer.1.dylib");
  }

  void *hg = dlopen(p_gles, RTLD_LAZY | RTLD_GLOBAL);
  if (!hg) return false;
  void *he = dlopen(p_egl, RTLD_LAZY | RTLD_GLOBAL);
  if (!he) return false;
  void *hep = dlopen(p_epoxy, RTLD_LAZY | RTLD_GLOBAL);
  if (!hep) return false;
  // Prefer KosmicKrisp (Mesa Vulkan 1.4 on Metal 4, macOS 26+, supports nullDescriptor for Zink)
  // when Metal 4 is present and VISOR_VENUS_ICD != "moltenvk"; fall back to MoltenVK on macOS 15.
  void *hvk = NULL;
  const char *icd_env = getenv("VISOR_VENUS_ICD");
  bool want_kk = (!icd_env || strcmp(icd_env, "moltenvk") != 0);
  if (want_kk) {
    (void)dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    typedef void *(*pfn_objc_getClass)(const char *);
    pfn_objc_getClass get_cls = (pfn_objc_getClass)dlsym(RTLD_DEFAULT, "objc_getClass");
    if (get_cls && get_cls("MTL4CompilerDescriptor") != NULL) {
      // Enable KosmicKrisp's custom border color lowering so Zink gets VK_EXT_custom_border_color
      // (zero cost for Vulkan apps that do not enable the feature; user env still overrides).
      setenv("MESA_KK_EXPERIMENTAL", "custom_border", 0);
      hvk = dlopen(p_kk, RTLD_LAZY | RTLD_GLOBAL);
      if (hvk) {
        loaded_kk = true;
        void *kksym = dlsym(hvk, "vk_icdGetInstanceProcAddr");
        Dl_info kkdli;
        if (kksym && dladdr(kksym, &kkdli) != 0 && kkdli.dli_fname) {
          if (realpath(kkdli.dli_fname, resolved_kk) == NULL) {
            snprintf(resolved_kk, sizeof(resolved_kk), "%s", kkdli.dli_fname);
          }
        } else if (dir && dir[0] != '\0') {
          if (realpath(p_kk, resolved_kk) == NULL) {
            snprintf(resolved_kk, sizeof(resolved_kk), "%s", p_kk);
          }
        }
      }
    }
  }
  if (!hvk) {
    hvk = dlopen(p_mvk, RTLD_LAZY | RTLD_GLOBAL);
  }
  void *hv = dlopen(p_virgl, RTLD_LAZY | RTLD_LOCAL);
  if (!hv) return false;

  if (!found_dxmt && (!dir || dir[0] == '\0')) {
    void *hdx = dlopen(p_dxmt, RTLD_LAZY | RTLD_LOCAL);
    if (hdx) {
      void *sym = dlsym(hdx, "D3D11CreateDevice");
      Dl_info dli;
      if (sym && dladdr(sym, &dli) != 0 && dli.dli_fname) {
        found_dxmt = true;
        if (realpath(dli.dli_fname, resolved_dxmt) == NULL) {
          snprintf(resolved_dxmt, sizeof(resolved_dxmt), "%s", dli.dli_fname);
        }
      }
      dlclose(hdx);
    }
  }
  if (!found_vkd3d && (!dir || dir[0] == '\0')) {
    void *hvkd = dlopen(p_vkd3d, RTLD_LAZY | RTLD_LOCAL);
    if (hvkd) {
      void *sym = dlsym(hvkd, "D3D12CreateDevice");
      Dl_info dli;
      if (sym && dladdr(sym, &dli) != 0 && dli.dli_fname) {
        found_vkd3d = true;
        if (realpath(dli.dli_fname, resolved_vkd3d) == NULL) {
          snprintf(resolved_vkd3d, sizeof(resolved_vkd3d), "%s", dli.dli_fname);
        }
      }
      dlclose(hvkd);
    }
  }

  g_v.h_gles = hg;
  g_v.h_egl = he;
  g_v.h_epoxy = hep;
  g_v.h_moltenvk = hvk;
  g_v.h_virgl = hv;
  g_v.has_dxmt = found_dxmt;
  snprintf(g_v.dxmt_path, sizeof(g_v.dxmt_path), "%s", resolved_dxmt);
  g_v.has_vkd3d = found_vkd3d;
  snprintf(g_v.vkd3d_path, sizeof(g_v.vkd3d_path), "%s", resolved_vkd3d);
  g_v.has_kosmickrisp = loaded_kk;
  snprintf(g_v.kk_path, sizeof(g_v.kk_path), "%s", resolved_kk);
  return true;
}

static void parent_dir(const char *path, char *out, size_t cap) {
  snprintf(out, cap, "%s", path);
  char *slash = strrchr(out, '/');
  if (slash) *slash = '\0';
}

static bool load_virgl_libs(void) {
  if (g_v.libs_probed) return g_v.libs_loaded;
  g_v.libs_probed = true;

  bool ok = false;
  const char *env_dir = getenv("VISOR_VIRGL_DIR");
  if (env_dir && env_dir[0] != '\0') {
    ok = try_load_from_dir(env_dir);
  }

  if (!ok) {
    char exe_raw[PATH_MAX], exe_real[PATH_MAX], exe_dir[PATH_MAX], cand[PATH_MAX];
    uint32_t sz = (uint32_t)sizeof(exe_raw);
    if (_NSGetExecutablePath(exe_raw, &sz) == 0) {
      const char *base = realpath(exe_raw, exe_real) ? exe_real : exe_raw;
      parent_dir(base, exe_dir, sizeof(exe_dir));
      snprintf(cand, sizeof(cand), "%s/../Frameworks", exe_dir);
      ok = try_load_from_dir(cand);
      if (!ok) {
        snprintf(cand, sizeof(cand), "%s/../work/virgl/lib", exe_dir);
        ok = try_load_from_dir(cand);
      }
      if (!ok) {
        ok = try_load_from_dir(exe_dir);
      }
    }
  }

  if (!ok) {
    Dl_info dli;
    if (dladdr((void *)&vhv_virgl_available, &dli) != 0 && dli.dli_fname) {
      char lib_real[PATH_MAX], lib_dir[PATH_MAX], cand[PATH_MAX];
      const char *base = realpath(dli.dli_fname, lib_real) ? lib_real : dli.dli_fname;
      parent_dir(base, lib_dir, sizeof(lib_dir));
      snprintf(cand, sizeof(cand), "%s/../work/virgl/lib", lib_dir);
      ok = try_load_from_dir(cand);
      if (!ok) {
        snprintf(cand, sizeof(cand), "%s/../Frameworks", lib_dir);
        ok = try_load_from_dir(cand);
      }
      if (!ok) {
        ok = try_load_from_dir(lib_dir);
      }
    }
  }

  if (!ok) {
    ok = try_load_from_dir(NULL);
  }
  if (!ok) return false;

#define LOAD_SYM(handle, field, name) \
  do { \
    g_v.field = dlsym(handle, name); \
    if (!g_v.field) return false; \
  } while (0)

  LOAD_SYM(g_v.h_egl, eglGetPlatformDisplay, "eglGetPlatformDisplay");
  LOAD_SYM(g_v.h_egl, eglInitialize, "eglInitialize");
  LOAD_SYM(g_v.h_egl, eglTerminate, "eglTerminate");
  LOAD_SYM(g_v.h_egl, eglBindAPI, "eglBindAPI");
  LOAD_SYM(g_v.h_egl, eglChooseConfig, "eglChooseConfig");
  LOAD_SYM(g_v.h_egl, eglCreateContext, "eglCreateContext");
  LOAD_SYM(g_v.h_egl, eglDestroyContext, "eglDestroyContext");
  LOAD_SYM(g_v.h_egl, eglMakeCurrent, "eglMakeCurrent");
  LOAD_SYM(g_v.h_egl, eglGetCurrentContext, "eglGetCurrentContext");
  LOAD_SYM(g_v.h_egl, eglCreatePbufferSurface, "eglCreatePbufferSurface");
  LOAD_SYM(g_v.h_egl, eglCreatePbufferFromClientBuffer, "eglCreatePbufferFromClientBuffer");
  LOAD_SYM(g_v.h_egl, eglBindTexImage, "eglBindTexImage");
  LOAD_SYM(g_v.h_egl, eglReleaseTexImage, "eglReleaseTexImage");
  LOAD_SYM(g_v.h_egl, eglDestroySurface, "eglDestroySurface");

  LOAD_SYM(g_v.h_gles, glGetString, "glGetString");
  LOAD_SYM(g_v.h_gles, glGenTextures, "glGenTextures");
  LOAD_SYM(g_v.h_gles, glDeleteTextures, "glDeleteTextures");
  LOAD_SYM(g_v.h_gles, glBindTexture, "glBindTexture");
  LOAD_SYM(g_v.h_gles, glTexImage2D, "glTexImage2D");
  LOAD_SYM(g_v.h_gles, glGenFramebuffers, "glGenFramebuffers");
  LOAD_SYM(g_v.h_gles, glBindFramebuffer, "glBindFramebuffer");
  LOAD_SYM(g_v.h_gles, glFramebufferTexture2D, "glFramebufferTexture2D");
  LOAD_SYM(g_v.h_gles, glCheckFramebufferStatus, "glCheckFramebufferStatus");
  LOAD_SYM(g_v.h_gles, glBlitFramebuffer, "glBlitFramebuffer");
  LOAD_SYM(g_v.h_gles, glReadPixels, "glReadPixels");
  LOAD_SYM(g_v.h_gles, glDeleteFramebuffers, "glDeleteFramebuffers");
  LOAD_SYM(g_v.h_gles, glPixelStorei, "glPixelStorei");
  LOAD_SYM(g_v.h_gles, glGetError, "glGetError");
  LOAD_SYM(g_v.h_gles, glFlush, "glFlush");
  LOAD_SYM(g_v.h_gles, glFinish, "glFinish");

  LOAD_SYM(g_v.h_virgl, vr_init, "virgl_renderer_init");
  LOAD_SYM(g_v.h_virgl, vr_cleanup, "virgl_renderer_cleanup");
  LOAD_SYM(g_v.h_virgl, vr_reset, "virgl_renderer_reset");
  LOAD_SYM(g_v.h_virgl, vr_poll, "virgl_renderer_poll");
  LOAD_SYM(g_v.h_virgl, vr_get_cap_set, "virgl_renderer_get_cap_set");
  LOAD_SYM(g_v.h_virgl, vr_fill_caps, "virgl_renderer_fill_caps");
  LOAD_SYM(g_v.h_virgl, vr_ctx_create, "virgl_renderer_context_create");
  LOAD_SYM(g_v.h_virgl, vr_ctx_destroy, "virgl_renderer_context_destroy");
  LOAD_SYM(g_v.h_virgl, vr_ctx_attach, "virgl_renderer_ctx_attach_resource");
  LOAD_SYM(g_v.h_virgl, vr_ctx_detach, "virgl_renderer_ctx_detach_resource");
  LOAD_SYM(g_v.h_virgl, vr_res_create, "virgl_renderer_resource_create");
  LOAD_SYM(g_v.h_virgl, vr_res_unref, "virgl_renderer_resource_unref");
  LOAD_SYM(g_v.h_virgl, vr_res_attach_iov, "virgl_renderer_resource_attach_iov");
  LOAD_SYM(g_v.h_virgl, vr_res_detach_iov, "virgl_renderer_resource_detach_iov");
  LOAD_SYM(g_v.h_virgl, vr_xfer_write, "virgl_renderer_transfer_write_iov");
  LOAD_SYM(g_v.h_virgl, vr_xfer_read, "virgl_renderer_transfer_read_iov");
  LOAD_SYM(g_v.h_virgl, vr_submit_cmd, "virgl_renderer_submit_cmd");
  LOAD_SYM(g_v.h_virgl, vr_create_fence, "virgl_renderer_create_fence");
  LOAD_SYM(g_v.h_virgl, vr_res_get_info, "virgl_renderer_resource_get_info");
  LOAD_SYM(g_v.h_virgl, vr_get_cursor_data, "virgl_renderer_get_cursor_data");
#undef LOAD_SYM

  // Optional Venus / blob symbols (non-fatal if using a VirGL-only dylib).
  g_v.vr_ctx_create_flags = (pfn_vr_ctx_create_flags)dlsym(g_v.h_virgl, "virgl_renderer_context_create_with_flags");
  g_v.vr_res_create_blob = (pfn_vr_res_create_blob)dlsym(g_v.h_virgl, "virgl_renderer_resource_create_blob");
  g_v.vr_res_map = (pfn_vr_res_map)dlsym(g_v.h_virgl, "virgl_renderer_resource_map");
  g_v.vr_res_unmap = (pfn_vr_res_unmap)dlsym(g_v.h_virgl, "virgl_renderer_resource_unmap");
  g_v.vr_res_get_map_info = (pfn_vr_res_get_map_info)dlsym(g_v.h_virgl, "virgl_renderer_resource_get_map_info");
  g_v.vr_res_export_blob = (pfn_vr_res_export_blob)dlsym(g_v.h_virgl, "virgl_renderer_resource_export_blob");
  g_v.vr_ctx_create_fence = (pfn_vr_ctx_create_fence)dlsym(g_v.h_virgl, "virgl_renderer_context_create_fence");
  g_v.vr_ctx_poll = (pfn_vr_ctx_poll)dlsym(g_v.h_virgl, "virgl_renderer_context_poll");
  g_v.vr_force_ctx_0 = (pfn_vr_force_ctx_0)dlsym(g_v.h_virgl, "virgl_renderer_force_ctx_0");

  g_v.libs_loaded = true;
  return true;
}

// ---- virglrenderer callbacks (always executed on virgl_worker thread) ----

static void cb_write_fence(void *cookie, uint32_t fence) {
  (void)cookie;
  (void)fence;
}

static virgl_renderer_gl_context cb_create_ctx(void *cookie, int scanout_idx,
                                               struct virgl_renderer_gl_ctx_param *param) {
  (void)cookie;
  (void)scanout_idx;
  // Reject desktop GL 4.x probes so virglrenderer cleanly selects GLES 3.0 on ANGLE Metal.
  if (param->major_ver > 3) return NULL;
  EGLint maj = (param->major_ver >= 2 && param->major_ver <= 3) ? param->major_ver : 3;
  EGLint min = (maj == 3 && param->minor_ver == 0) ? 0 : 0;
  EGLint attrs[] = {
      EGL_CONTEXT_MAJOR_VERSION, maj,
      EGL_CONTEXT_MINOR_VERSION, min,
      EGL_NONE,
  };
  // Always share with root_ctx so scanout readback sees every texture regardless of context.
  return g_v.eglCreateContext(g_v.dpy, g_v.cfg, g_v.root_ctx, attrs);
}

static void cb_destroy_ctx(void *cookie, virgl_renderer_gl_context ctx) {
  (void)cookie;
  if (ctx) g_v.eglDestroyContext(g_v.dpy, (EGLContext)ctx);
}

static int cb_make_current(void *cookie, int scanout_idx, virgl_renderer_gl_context ctx) {
  (void)cookie;
  (void)scanout_idx;
  // Prefer surfaceless EGL (ANGLE Metal supports EGL_KHR_surfaceless_context) so any
  // secondary sync thread never collides with virgl_worker_main on g_v.pbuf (EGL_BAD_ACCESS).
  if (g_v.eglMakeCurrent(g_v.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, (EGLContext)ctx)) {
    return 0;
  }
  EGLSurface s = ctx ? g_v.pbuf : EGL_NO_SURFACE;
  EGLBoolean ok = g_v.eglMakeCurrent(g_v.dpy, s, s, (EGLContext)ctx);
  return ok ? 0 : -1;
}

static void *cb_get_egl_display(void *cookie) {
  (void)cookie;
  return g_v.dpy;
}

// ---- Resource backing iovec ownership table ----

static void iov_track_free(uint32_t res_id) {
  for (int i = 0; i < MAX_IOV_ENTRIES; i++) {
    if (g_v.iovs[i].res_id == res_id) {
      free(g_v.iovs[i].iov);
      g_v.iovs[i].res_id = 0;
      g_v.iovs[i].iov = NULL;
      g_v.iovs[i].count = 0;
      return;
    }
  }
}

static void iov_track_set(uint32_t res_id, struct iovec *iov, int count) {
  iov_track_free(res_id);
  for (int i = 0; i < MAX_IOV_ENTRIES; i++) {
    if (g_v.iovs[i].res_id == 0) {
      g_v.iovs[i].res_id = res_id;
      g_v.iovs[i].iov = iov;
      g_v.iovs[i].count = count;
      return;
    }
  }
}

static void iov_track_free_all(void) {
  for (int i = 0; i < MAX_IOV_ENTRIES; i++) {
    if (g_v.iovs[i].iov) free(g_v.iovs[i].iov);
    g_v.iovs[i].res_id = 0;
    g_v.iovs[i].iov = NULL;
    g_v.iovs[i].count = 0;
  }
}

static unsigned char *ensure_worker_buf(size_t need) {
  if (need > g_v.worker_buf_cap) {
    unsigned char *nb = (unsigned char *)realloc(g_v.worker_buf, need);
    if (!nb) return NULL;
    g_v.worker_buf = nb;
    g_v.worker_buf_cap = need;
  }
  return g_v.worker_buf;
}

static void blob_track_unmap(uint32_t res_id) {
  for (int i = 0; i < MAX_BLOB_MAPS; i++) {
    if (g_v.blobs[i].res_id == res_id) {
      if (g_v.blobs[i].ipa != 0 && g_v.blobs[i].size > 0) {
        (void)vhv_shm_unmap_ipa(g_v.blobs[i].ipa, g_v.blobs[i].size);
      }
      if (g_v.vr_res_unmap) {
        (void)g_v.vr_res_unmap(res_id);
      }
      memset(&g_v.blobs[i], 0, sizeof(g_v.blobs[i]));
      return;
    }
  }
}

static void blob_track_unmap_all(void) {
  for (int i = 0; i < MAX_BLOB_MAPS; i++) {
    if (g_v.blobs[i].res_id != 0) {
      if (g_v.blobs[i].ipa != 0 && g_v.blobs[i].size > 0) {
        (void)vhv_shm_unmap_ipa(g_v.blobs[i].ipa, g_v.blobs[i].size);
      }
      if (g_v.vr_res_unmap) {
        (void)g_v.vr_res_unmap(g_v.blobs[i].res_id);
      }
      memset(&g_v.blobs[i], 0, sizeof(g_v.blobs[i]));
    }
  }
  vhv_shm_unmap_all();
}

static blob_map_entry *blob_track_find(uint32_t res_id) {
  for (int i = 0; i < MAX_BLOB_MAPS; i++) {
    if (g_v.blobs[i].res_id == res_id) return &g_v.blobs[i];
  }
  return NULL;
}

static iov_entry *iov_track_find(uint32_t res_id) {
  for (int i = 0; i < MAX_IOV_ENTRIES; i++) {
    if (g_v.iovs[i].res_id == res_id) return &g_v.iovs[i];
  }
  return NULL;
}

// ---- Dedicated VirGL renderer thread RPC ----

typedef enum virgl_op {
  VOP_NONE = 0,
  VOP_INIT,
  VOP_DESTROY,
  VOP_RESET,
  VOP_GET_CAPSET_INFO,
  VOP_GET_CAPSET,
  VOP_CTX_CREATE,
  VOP_CTX_CREATE_FLAGS,
  VOP_CTX_DESTROY,
  VOP_CTX_ATTACH,
  VOP_CTX_DETACH,
  VOP_RES_CREATE_2D,
  VOP_RES_CREATE_3D,
  VOP_RES_CREATE_BLOB,
  VOP_RES_MAP_BLOB,
  VOP_RES_UNMAP_BLOB,
  VOP_RES_UNREF,
  VOP_RES_ATTACH_BACKING,
  VOP_RES_DETACH_BACKING,
  VOP_XFER_TO_2D,
  VOP_XFER_TO_3D,
  VOP_XFER_FROM_3D,
  VOP_SUBMIT_3D,
  VOP_CREATE_FENCE,
  VOP_CTX_CREATE_FENCE,
  VOP_CTX_POLL,
  VOP_POLL,
  VOP_READ_SCANOUT,
  VOP_READ_BLOB_SCANOUT,
  VOP_PRESENT_IOSURFACE,
  VOP_PRESENT_BLOB_IOSURFACE,
  VOP_SCANOUT_HAS_NONZERO,
  VOP_BLOB_SCANOUT_HAS_NONZERO,
  VOP_READ_CURSOR,
} virgl_op;

typedef struct virgl_req {
  virgl_op op;
  uint32_t u0, u1, u2, u3, u4, u5, u6, u7, u8, u9, u10;
  uint64_t off;
  uint64_t u64_in;
  int64_t i0, i1, i2, i3, i4, i5;
  const unsigned char *in_ptr;
  int64_t in_len;

  int64_t rc;
  uint64_t u64_out;
  unsigned char *out_ptr;
  int64_t out_len;
} virgl_req;

static pthread_mutex_t g_call_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_rpc_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_rpc_req_cv = PTHREAD_COND_INITIALIZER;
static pthread_cond_t g_rpc_done_cv = PTHREAD_COND_INITIALIZER;
static pthread_t g_worker_tid;
static bool g_worker_started = false;
static bool g_virgl_ready = false;
static bool g_req_pending = false;
static bool g_req_done = false;
static virgl_req g_req;

static _Thread_local unsigned char *tls_virgl_out = NULL;
static _Thread_local size_t tls_virgl_out_cap = 0;

static vhv_bytes copy_to_tls(const unsigned char *src, int64_t n) {
  vhv_bytes r = {NULL, 0};
  if (!src || n <= 0) return r;
  if ((size_t)n > tls_virgl_out_cap) {
    unsigned char *nb = (unsigned char *)realloc(tls_virgl_out, (size_t)n);
    if (!nb) return r;
    tls_virgl_out = nb;
    tls_virgl_out_cap = (size_t)n;
  }
  memcpy(tls_virgl_out, src, (size_t)n);
  r.p = tls_virgl_out;
  r.n = n;
  return r;
}

static int64_t worker_do_init(void) {
  if (g_virgl_ready) return 0;
  if (!load_virgl_libs()) return -1;

  EGLAttrib dpy_attrs[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE, EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
      EGL_NONE,
  };
  g_v.dpy = g_v.eglGetPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE, NULL, dpy_attrs);
  if (g_v.dpy == EGL_NO_DISPLAY) return -2;

  EGLint maj = 0, min = 0;
  if (!g_v.eglInitialize(g_v.dpy, &maj, &min)) return -3;
  g_v.eglBindAPI(EGL_OPENGL_ES_API);

  EGLint cfg_attrs[] = {
      EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
      EGL_RED_SIZE, 8,
      EGL_GREEN_SIZE, 8,
      EGL_BLUE_SIZE, 8,
      EGL_ALPHA_SIZE, 8,
      EGL_NONE,
  };
  EGLint ncfg = 0;
  if (!g_v.eglChooseConfig(g_v.dpy, cfg_attrs, &g_v.cfg, 1, &ncfg) || ncfg < 1) return -4;

  EGLint pbuf_attrs[] = {EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE};
  g_v.pbuf = g_v.eglCreatePbufferSurface(g_v.dpy, g_v.cfg, pbuf_attrs);
  if (g_v.pbuf == EGL_NO_SURFACE) return -5;

  EGLint ctx_attrs[] = {
      EGL_CONTEXT_MAJOR_VERSION, 3,
      EGL_CONTEXT_MINOR_VERSION, 0,
      EGL_NONE,
  };
  g_v.root_ctx = g_v.eglCreateContext(g_v.dpy, g_v.cfg, EGL_NO_CONTEXT, ctx_attrs);
  if (g_v.root_ctx == EGL_NO_CONTEXT) return -6;
  if (!g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, g_v.root_ctx)) return -7;

  const char *rname = (const char *)g_v.glGetString(GL_RENDERER);
  if (rname) {
    snprintf(g_v.renderer_name, sizeof(g_v.renderer_name), "%s", rname);
  }
  g_v.glGenFramebuffers(1, &g_v.scanout_fbo);

  static struct virgl_renderer_callbacks cbs;
  memset(&cbs, 0, sizeof(cbs));
  cbs.write_fence = cb_write_fence;
  cbs.create_gl_context = cb_create_ctx;
  cbs.destroy_gl_context = cb_destroy_ctx;
  cbs.make_current = cb_make_current;
  cbs.write_context_fence = cb_write_context_fence;
  cbs.get_egl_display = cb_get_egl_display;

  proxy_ctx_reset_all();
  ctx_fence_reset_all();
  g_v.venus_ready = false;
  g_v.neptune_ready = false;

  int init_rc = -1;
  const char *no_venus_env = getenv("VISOR_NO_VENUS");
  bool venus_disabled = (no_venus_env && no_venus_env[0] != '\0' && strcmp(no_venus_env, "0") != 0);
  const char *no_neptune_env = getenv("VISOR_NO_NEPTUNE");
  bool neptune_disabled = (no_neptune_env && no_neptune_env[0] != '\0' && strcmp(no_neptune_env, "0") != 0);

  bool try_venus = (!venus_disabled && g_v.h_moltenvk != NULL && g_v.vr_res_create_blob != NULL && g_v.vr_ctx_create_flags != NULL);
  bool try_neptune = (!neptune_disabled && g_v.has_dxmt && g_v.vr_res_create_blob != NULL && g_v.vr_ctx_create_flags != NULL);

  if (try_neptune) {
    // utmapp/virglrenderer defaults on macOS to D3DMetal unless NPT_BACKEND=dxmt is explicit,
    // and DXMT writes `<exe>_dxmt.log` into CWD unless DXMT_LOG_PATH=none.
    setenv("NPT_BACKEND", "dxmt", 0);
    setenv("DXMT_LOG_PATH", "none", 0);
    setenv("DXMT_LOG_LEVEL", "error", 0);
    const char *no_d3d12_env = getenv("VISOR_NO_D3D12");
    bool d3d12_disabled = (no_d3d12_env && no_d3d12_env[0] != '\0' && strcmp(no_d3d12_env, "0") != 0);
    bool use_vkd3d = (!d3d12_disabled && g_v.has_vkd3d && g_v.has_kosmickrisp && g_v.vkd3d_path[0] != '\0');
    if (g_v.dxmt_path[0] != '\0') {
      setenv("NPT_D3D11_LIBRARY_PATH", g_v.dxmt_path, 0);
      setenv("NPT_DXGI_LIBRARY_PATH", g_v.dxmt_path, 0);
      if (use_vkd3d) {
        setenv("NPT_D3D12_LIBRARY_PATH", g_v.vkd3d_path, 0);
        if (g_v.kk_path[0] != '\0') {
          setenv("VKD3D_VULKAN_LIB", g_v.kk_path, 0);
        }
        setenv("VKD3D_SHADER_CACHE_PATH", "0", 0);
        setenv("VKD3D_DEBUG", "none", 0);
      } else {
        setenv("NPT_D3D12_LIBRARY_PATH", g_v.dxmt_path, 0);
      }
    }
  }

  if (try_venus || try_neptune) {
    cbs.version = 4;
    int base_flags = VIRGL_RENDERER_USE_GLES | VIRGL_RENDERER_RENDER_SERVER |
                     VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB;
    if (try_venus) base_flags |= VIRGL_RENDERER_VENUS;
    if (try_neptune) {
      init_rc = g_v.vr_init(&g_v, base_flags | VIRGL_RENDERER_NEPTUNE, &cbs);
    }
    if (init_rc != 0 && try_venus) {
      // Fall back without Neptune if an older virglrenderer lacks -Dneptune=true.
      init_rc = g_v.vr_init(&g_v, base_flags, &cbs);
    }
    if (init_rc == 0) {
      if (try_venus) {
        uint32_t vver = 0, vsz = 0;
        g_v.vr_get_cap_set(VIRGL_CAPSET_VENUS, &vver, &vsz);
        g_v.venus_ready = (vsz > 0);
      }
      if (try_neptune) {
        uint32_t nver = 0, nsz = 0;
        g_v.vr_get_cap_set(VIRGL_CAPSET_NEPTUNE, &nver, &nsz);
        g_v.neptune_ready = (nsz > 0);
      }
    }
  }
  if (init_rc != 0) {
    cbs.version = 1;
    cbs.write_context_fence = NULL;
    cbs.get_egl_display = NULL;
    init_rc = g_v.vr_init(&g_v, VIRGL_RENDERER_USE_GLES, &cbs);
  }
  if (init_rc != 0) {
    g_v.glDeleteFramebuffers(1, &g_v.scanout_fbo);
    g_v.scanout_fbo = 0;
    g_v.eglMakeCurrent(g_v.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    g_v.eglDestroyContext(g_v.dpy, g_v.root_ctx);
    g_v.eglDestroySurface(g_v.dpy, g_v.pbuf);
    g_v.eglTerminate(g_v.dpy);
    g_v.root_ctx = EGL_NO_CONTEXT;
    g_v.pbuf = EGL_NO_SURFACE;
    g_v.dpy = EGL_NO_DISPLAY;
    return -8;
  }

  g_virgl_ready = true;
  return 0;
}

static void dict_set_i32(CFMutableDictionaryRef d, CFStringRef k, int32_t v) {
  CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
  CFDictionarySetValue(d, k, n);
  CFRelease(n);
}

static void iosurf_slot_destroy(iosurf_slot *s) {
  if (s->fbo != 0) {
    g_v.glDeleteFramebuffers(1, &s->fbo);
    s->fbo = 0;
  }
  if (s->pbuf != EGL_NO_SURFACE) {
    g_v.eglReleaseTexImage(g_v.dpy, s->pbuf, EGL_BACK_BUFFER);
    g_v.eglDestroySurface(g_v.dpy, s->pbuf);
    s->pbuf = EGL_NO_SURFACE;
  }
  if (s->tex != 0) {
    g_v.glDeleteTextures(1, &s->tex);
    s->tex = 0;
  }
  if (s->surf != NULL) {
    CFRelease(s->surf);
    s->surf = NULL;
  }
  s->id = 0;
  s->w = 0;
  s->h = 0;
}

static bool iosurf_slot_ensure(iosurf_slot *s, int64_t w, int64_t h) {
  if (s->surf != NULL && s->w == w && s->h == h && s->fbo != 0 && s->id != 0) {
    return true;
  }
  iosurf_slot_destroy(s);

  CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (!dict) return false;
  int32_t bpr = (int32_t)(((w * 4) + 15) & ~15);
  dict_set_i32(dict, kIOSurfaceWidth, (int32_t)w);
  dict_set_i32(dict, kIOSurfaceHeight, (int32_t)h);
  dict_set_i32(dict, kIOSurfaceBytesPerElement, 4);
  dict_set_i32(dict, kIOSurfaceBytesPerRow, bpr);
  dict_set_i32(dict, kIOSurfacePixelFormat, (int32_t)'BGRA');
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CFDictionarySetValue(dict, kIOSurfaceIsGlobal, kCFBooleanTrue);
#pragma clang diagnostic pop
  s->surf = IOSurfaceCreate(dict);
  CFRelease(dict);
  if (!s->surf) return false;
  s->id = IOSurfaceGetID(s->surf);
  if (s->id == 0) {
    iosurf_slot_destroy(s);
    return false;
  }

  EGLint attrs[] = {
      EGL_WIDTH, (EGLint)w,
      EGL_HEIGHT, (EGLint)h,
      EGL_IOSURFACE_PLANE_ANGLE, 0,
      EGL_TEXTURE_TARGET, EGL_TEXTURE_2D,
      EGL_TEXTURE_INTERNAL_FORMAT_ANGLE, GL_BGRA_EXT,
      EGL_TEXTURE_FORMAT, EGL_TEXTURE_RGBA,
      EGL_TEXTURE_TYPE_ANGLE, GL_UNSIGNED_BYTE,
      EGL_NONE,
  };
  s->pbuf = g_v.eglCreatePbufferFromClientBuffer(g_v.dpy, EGL_IOSURFACE_ANGLE,
                                                 (EGLClientBuffer)s->surf, g_v.cfg, attrs);
  if (s->pbuf == EGL_NO_SURFACE) {
    iosurf_slot_destroy(s);
    return false;
  }

  g_v.glGenTextures(1, &s->tex);
  g_v.glBindTexture(GL_TEXTURE_2D, s->tex);
  if (!g_v.eglBindTexImage(g_v.dpy, s->pbuf, EGL_BACK_BUFFER)) {
    g_v.glBindTexture(GL_TEXTURE_2D, 0);
    iosurf_slot_destroy(s);
    return false;
  }
  g_v.glBindTexture(GL_TEXTURE_2D, 0);

  g_v.glGenFramebuffers(1, &s->fbo);
  g_v.glBindFramebuffer(GL_FRAMEBUFFER, s->fbo);
  g_v.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, s->tex, 0);
  GLenum st = g_v.glCheckFramebufferStatus(GL_FRAMEBUFFER);
  g_v.glBindFramebuffer(GL_FRAMEBUFFER, 0);
  if (st != GL_FRAMEBUFFER_COMPLETE) {
    iosurf_slot_destroy(s);
    return false;
  }

  s->w = w;
  s->h = h;
  return true;
}

static void cpu_iosurf_slot_destroy(cpu_iosurf_slot *s) {
  if (s->surf != NULL) {
    CFRelease(s->surf);
    s->surf = NULL;
  }
  s->id = 0;
  s->w = 0;
  s->h = 0;
}

static bool cpu_iosurf_slot_ensure(cpu_iosurf_slot *s, int64_t w, int64_t h) {
  if (s->surf != NULL && s->w == w && s->h == h && s->id != 0) {
    return true;
  }
  cpu_iosurf_slot_destroy(s);
  CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (!dict) return false;
  int32_t bpr = (int32_t)(((w * 4) + 15) & ~15);
  dict_set_i32(dict, kIOSurfaceWidth, (int32_t)w);
  dict_set_i32(dict, kIOSurfaceHeight, (int32_t)h);
  dict_set_i32(dict, kIOSurfaceBytesPerElement, 4);
  dict_set_i32(dict, kIOSurfaceBytesPerRow, bpr);
  dict_set_i32(dict, kIOSurfacePixelFormat, (int32_t)'BGRA');
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CFDictionarySetValue(dict, kIOSurfaceIsGlobal, kCFBooleanTrue);
#pragma clang diagnostic pop
  s->surf = IOSurfaceCreate(dict);
  CFRelease(dict);
  if (!s->surf) return false;
  s->id = IOSurfaceGetID(s->surf);
  if (s->id == 0) {
    cpu_iosurf_slot_destroy(s);
    return false;
  }
  s->w = w;
  s->h = h;
  return true;
}

static void shm_scanout_cache_remove(uint32_t res_id) {
  if (res_id == 0) return;
  for (int i = 0; i < SHM_SCANOUT_CACHE_SIZE; i++) {
    if (g_v.shm_scanouts[i].res_id == res_id) {
      if (g_v.shm_scanouts[i].ptr && g_v.shm_scanouts[i].ptr != MAP_FAILED && g_v.shm_scanouts[i].size > 0) {
        munmap(g_v.shm_scanouts[i].ptr, g_v.shm_scanouts[i].size);
      }
      g_v.shm_scanouts[i].res_id = 0;
      g_v.shm_scanouts[i].ptr = NULL;
      g_v.shm_scanouts[i].size = 0;
    }
  }
}

static void shm_scanout_cache_clear(void) {
  for (int i = 0; i < SHM_SCANOUT_CACHE_SIZE; i++) {
    if (g_v.shm_scanouts[i].ptr && g_v.shm_scanouts[i].ptr != MAP_FAILED && g_v.shm_scanouts[i].size > 0) {
      munmap(g_v.shm_scanouts[i].ptr, g_v.shm_scanouts[i].size);
    }
    g_v.shm_scanouts[i].res_id = 0;
    g_v.shm_scanouts[i].ptr = NULL;
    g_v.shm_scanouts[i].size = 0;
  }
  g_v.shm_scanout_evict = 0;
}

static bool shm_scanout_cache_get(uint32_t res_id, const unsigned char **out_ptr, size_t *out_size) {
  blob_map_entry *bm = blob_track_find(res_id);
  if (bm && bm->host_ptr && bm->size > 0) {
    *out_ptr = (const unsigned char *)bm->host_ptr;
    *out_size = (size_t)bm->size;
    return true;
  }
  int empty = -1;
  for (int i = 0; i < SHM_SCANOUT_CACHE_SIZE; i++) {
    if (g_v.shm_scanouts[i].res_id == res_id && g_v.shm_scanouts[i].ptr) {
      *out_ptr = (const unsigned char *)g_v.shm_scanouts[i].ptr;
      *out_size = g_v.shm_scanouts[i].size;
      return true;
    }
    if (g_v.shm_scanouts[i].res_id == 0 && empty < 0) empty = i;
  }
  if (!g_v.vr_res_export_blob) return false;
  uint32_t fd_type = 0;
  int fd = -1;
  if (g_v.vr_res_export_blob(res_id, &fd_type, &fd) != 0 || fd < 0) return false;
  void *m = MAP_FAILED;
  size_t msz = 0;
  if (fd_type == VIRGL_RENDERER_BLOB_FD_TYPE_SHM) {
    struct stat st;
    if (fstat(fd, &st) == 0 && st.st_size > 0) {
      m = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
      if (m != MAP_FAILED) msz = (size_t)st.st_size;
    }
  }
  close(fd);
  if (m == MAP_FAILED || msz == 0) return false;
  int slot = empty;
  if (slot < 0) {
    slot = g_v.shm_scanout_evict;
    g_v.shm_scanout_evict = (g_v.shm_scanout_evict + 1) % SHM_SCANOUT_CACHE_SIZE;
    if (g_v.shm_scanouts[slot].ptr && g_v.shm_scanouts[slot].size > 0) {
      munmap(g_v.shm_scanouts[slot].ptr, g_v.shm_scanouts[slot].size);
    }
  }
  g_v.shm_scanouts[slot].res_id = res_id;
  g_v.shm_scanouts[slot].ptr = m;
  g_v.shm_scanouts[slot].size = msz;
  *out_ptr = (const unsigned char *)m;
  *out_size = msz;
  return true;
}

static void worker_do_destroy(void) {
  if (!g_virgl_ready) return;
  shm_scanout_cache_clear();
  for (int i = 0; i < CPU_IOSURF_SLOTS; i++) {
    cpu_iosurf_slot_destroy(&g_v.cpu_iosurfs[i]);
  }
  blob_track_unmap_all();
  proxy_ctx_reset_all();
  ctx_fence_reset_all();
  EGLContext prev = g_v.eglGetCurrentContext();
  if (g_v.root_ctx != EGL_NO_CONTEXT) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, g_v.root_ctx);
    for (int i = 0; i < IOSURF_SLOTS; i++) {
      iosurf_slot_destroy(&g_v.iosurfs[i]);
    }
    if (g_v.probe_fbo != 0) {
      g_v.glDeleteFramebuffers(1, &g_v.probe_fbo);
      g_v.probe_fbo = 0;
    }
    if (g_v.probe_tex != 0) {
      g_v.glDeleteTextures(1, &g_v.probe_tex);
      g_v.probe_tex = 0;
    }
    if (g_v.scanout_fbo != 0) {
      g_v.glDeleteFramebuffers(1, &g_v.scanout_fbo);
      g_v.scanout_fbo = 0;
    }
  }
  if (prev && prev != g_v.root_ctx) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, prev);
  }
  g_v.vr_cleanup(&g_v);
  iov_track_free_all();
  g_v.eglMakeCurrent(g_v.dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  if (g_v.root_ctx != EGL_NO_CONTEXT) g_v.eglDestroyContext(g_v.dpy, g_v.root_ctx);
  if (g_v.pbuf != EGL_NO_SURFACE) g_v.eglDestroySurface(g_v.dpy, g_v.pbuf);
  if (g_v.dpy != EGL_NO_DISPLAY) g_v.eglTerminate(g_v.dpy);
  g_v.root_ctx = EGL_NO_CONTEXT;
  g_v.pbuf = EGL_NO_SURFACE;
  g_v.dpy = EGL_NO_DISPLAY;
  g_v.venus_ready = false;
  g_virgl_ready = false;
}

static int64_t visor_slow_rpc_us_threshold(void) {
  static int64_t slow_rpc_us = -1;
  if (slow_rpc_us < 0) {
    const char *e = getenv("VISOR_SLOW_RPC_US");
    slow_rpc_us = (e && e[0] != '\0') ? strtoll(e, NULL, 10) : 0;
  }
  return slow_rpc_us;
}

static uint32_t worker_present_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  static int iosurf_disabled = -1;
  if (iosurf_disabled < 0) {
    const char *e = getenv("VISOR_NO_IOSURFACE");
    iosurf_disabled = (e && e[0] != '\0' && strcmp(e, "0") != 0) ? 1 : 0;
  }
  if (iosurf_disabled || !g_virgl_ready || sw <= 0 || sh <= 0 || sw > 8192 || sh > 8192) return 0;

  int64_t slow_thr = visor_slow_rpc_us_threshold();
  uint64_t ts0 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;

  struct virgl_renderer_resource_info info;
  memset(&info, 0, sizeof(info));
  if (g_v.vr_res_get_info((int)res_id, &info) != 0 || info.tex_id == 0) return 0;
  if (sx < 0 || sy < 0 || sx + sw > (int64_t)info.width || sy + sh > (int64_t)info.height) return 0;

  // Save and restore the active EGLContext directly without vr_force_ctx_0() so vrend keeps
  // KWin's compositor context hot across 120 Hz scanout blits (2 switches instead of 4/frame).
  EGLContext prev = g_v.eglGetCurrentContext();
  if (prev != g_v.root_ctx) {
    cb_make_current(NULL, 0, g_v.root_ctx);
  }
  uint64_t ts1 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;

  int idx = g_v.iosurf_next;
  g_v.iosurf_next = (g_v.iosurf_next + 1) % IOSURF_SLOTS;
  iosurf_slot *slot = &g_v.iosurfs[idx];
  if (!iosurf_slot_ensure(slot, sw, sh)) {
    if (prev && prev != g_v.root_ctx) {
      cb_make_current(NULL, 0, prev);
    }
    return 0;
  }

  bool y_0_top = (info.flags & VIRGL_RESOURCE_Y_0_TOP) != 0;
  GLint src_y0 = y_0_top ? (GLint)((int64_t)info.height - sy - sh) : (GLint)sy;
  GLint src_y1 = src_y0 + (GLint)sh;
  GLint dst_y0 = y_0_top ? (GLint)sh : 0;
  GLint dst_y1 = y_0_top ? 0 : (GLint)sh;

  while (g_v.glGetError() != 0) {}
  g_v.glBindFramebuffer(GL_READ_FRAMEBUFFER, g_v.scanout_fbo);
  g_v.glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
  GLenum read_st = g_v.glCheckFramebufferStatus(GL_READ_FRAMEBUFFER);
  uint32_t out_id = 0;
  uint64_t ts2 = 0, ts3 = 0;
  if (read_st == GL_FRAMEBUFFER_COMPLETE) {
    g_v.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, slot->fbo);
    g_v.glBlitFramebuffer((GLint)sx, src_y0, (GLint)(sx + sw), src_y1,
                          0, dst_y0, (GLint)sw, dst_y1,
                          GL_COLOR_BUFFER_BIT, GL_NEAREST);
    GLenum blit_err = g_v.glGetError();
    g_v.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
    ts2 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    if (blit_err == 0) {
      // Flush (commit) ANGLE's Metal command buffer without stalling the CPU on glFinish().
      // IOSURF_SLOTS triple-buffers the surfaces and Metal orders cross-process IOSurface
      // reads in visor-ui after committed writes, avoiding 8 ms pipeline-drain stalls in VirGL.
      g_v.glFlush();
      out_id = (uint32_t)slot->id;
    } else {
      static bool logged_blit_err = false;
      if (!logged_blit_err) {
        logged_blit_err = true;
        fprintf(stderr, "visor: 3d iosurface glBlitFramebuffer error 0x%x (res=%u fmt=%u %lldx%lld); falling back to readback\n",
                (unsigned)blit_err, res_id, info.virgl_format, (long long)sw, (long long)sh);
      }
    }
    ts3 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
  }
  g_v.glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  g_v.glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);

  if (prev && prev != g_v.root_ctx) {
    cb_make_current(NULL, 0, prev);
  }
  if (slow_thr > 0) {
    uint64_t ts4 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t tot = (ts4 - ts0) / 1000ull;
    if ((int64_t)tot >= slow_thr) {
      fprintf(stderr, "visor-present-slow: res=%u tot=%lluus (mc1=%lluus blit=%lluus flush=%lluus mc2=%lluus)\n",
              res_id, (unsigned long long)tot,
              (unsigned long long)((ts1 - ts0) / 1000ull),
              (unsigned long long)(ts2 > ts1 ? (ts2 - ts1) / 1000ull : 0),
              (unsigned long long)(ts3 > ts2 ? (ts3 - ts2) / 1000ull : 0),
              (unsigned long long)(ts3 > 0 ? (ts4 - ts3) / 1000ull : 0));
    }
  }
  return out_id;
}

// Fast cached-SHM -> IOSurface presentation for linear 3D blobs (Neptune D3D11 / Venus WSI):
// avoids per-frame dup/fstat/mmap/munmap, Xo Bytes allocation, and visor-ui SHM IPC copies.
static uint32_t worker_present_blob_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                              int64_t stride, int64_t offset, bool is_bgra) {
  static int iosurf_disabled = -1;
  if (iosurf_disabled < 0) {
    const char *e = getenv("VISOR_NO_IOSURFACE");
    iosurf_disabled = (e && e[0] != '\0' && strcmp(e, "0") != 0) ? 1 : 0;
  }
  if (iosurf_disabled || !g_virgl_ready || sw <= 0 || sh <= 0 || sw > 8192 || sh > 8192) return 0;

  // 1. GL-textured VirGL blobs take the zero-copy GPU-to-GPU IOSurface blit.
  uint32_t gl_sid = worker_present_iosurface(res_id, sx, sy, sw, sh);
  if (gl_sid != 0) return gl_sid;

  // 2. Linear SHM/host-mapped blobs (Neptune D3D11 / Venus swapchain): single cached copy into IOSurface.
  if (stride <= 0) stride = sw * 4;
  if (sx < 0 || sy < 0 || offset < 0) return 0;
  const unsigned char *base = NULL;
  size_t total_size = 0;
  if (!shm_scanout_cache_get(res_id, &base, &total_size)) return 0;

  size_t row_bytes = (size_t)sw * 4;
  if ((size_t)sx * 4 + row_bytes > (size_t)stride) return 0;
  uint64_t last_end = (uint64_t)offset + (uint64_t)(sy + sh - 1) * (uint64_t)stride +
                      (uint64_t)sx * 4 + (uint64_t)row_bytes;
  if (last_end > (uint64_t)total_size) return 0;

  int idx = g_v.cpu_iosurf_next;
  g_v.cpu_iosurf_next = (g_v.cpu_iosurf_next + 1) % CPU_IOSURF_SLOTS;
  cpu_iosurf_slot *slot = &g_v.cpu_iosurfs[idx];
  if (!cpu_iosurf_slot_ensure(slot, sw, sh)) return 0;

  if (IOSurfaceLock(slot->surf, 0, NULL) != kIOReturnSuccess) return 0;
  unsigned char *dst = (unsigned char *)IOSurfaceGetBaseAddress(slot->surf);
  size_t dst_bpr = IOSurfaceGetBytesPerRow(slot->surf);
  if (dst && dst_bpr >= row_bytes) {
    if (is_bgra && sx == 0 && (size_t)stride == dst_bpr) {
      memcpy(dst, base + (size_t)offset + (size_t)sy * (size_t)stride, (size_t)sh * dst_bpr);
    } else if (is_bgra) {
      for (int64_t r = 0; r < sh; r++) {
        const unsigned char *src = base + (size_t)offset + (size_t)(sy + r) * (size_t)stride + (size_t)sx * 4;
        memcpy(dst + (size_t)r * dst_bpr, src, row_bytes);
      }
    } else {
      for (int64_t r = 0; r < sh; r++) {
        const unsigned char *src = base + (size_t)offset + (size_t)(sy + r) * (size_t)stride + (size_t)sx * 4;
        unsigned char *dp = dst + (size_t)r * dst_bpr;
        for (int64_t c = 0; c < sw; c++) {
          dp[c * 4 + 0] = src[c * 4 + 2];
          dp[c * 4 + 1] = src[c * 4 + 1];
          dp[c * 4 + 2] = src[c * 4 + 0];
          dp[c * 4 + 3] = src[c * 4 + 3];
        }
      }
    }
  }
  IOSurfaceUnlock(slot->surf, 0, NULL);
  return (uint32_t)slot->id;
}

static int64_t worker_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  if (!g_virgl_ready || sw <= 0 || sh <= 0 || sw > 8192 || sh > 8192) return 0;

  struct virgl_renderer_resource_info info;
  memset(&info, 0, sizeof(info));
  if (g_v.vr_res_get_info((int)res_id, &info) != 0 || info.tex_id == 0) return 0;
  if (sx < 0 || sy < 0 || sx + sw > (int64_t)info.width || sy + sh > (int64_t)info.height) return 0;

  if (g_v.vr_force_ctx_0) {
    g_v.vr_force_ctx_0();
  }
  EGLContext prev = g_v.eglGetCurrentContext();
  if (prev != g_v.root_ctx) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, g_v.root_ctx);
  }

  if (g_v.probe_fbo == 0) {
    g_v.glGenTextures(1, &g_v.probe_tex);
    g_v.glBindTexture(GL_TEXTURE_2D, g_v.probe_tex);
    g_v.glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    g_v.glBindTexture(GL_TEXTURE_2D, 0);
    g_v.glGenFramebuffers(1, &g_v.probe_fbo);
    g_v.glBindFramebuffer(GL_FRAMEBUFFER, g_v.probe_fbo);
    g_v.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, g_v.probe_tex, 0);
    g_v.glBindFramebuffer(GL_FRAMEBUFFER, 0);
  }

  bool y_0_top = (info.flags & VIRGL_RESOURCE_Y_0_TOP) != 0;
  GLint src_y0 = y_0_top ? (GLint)((int64_t)info.height - sy - sh) : (GLint)sy;
  GLint src_y1 = src_y0 + (GLint)sh;
  int64_t found = 0;

  // Single 16x16 GPU downsample blit + single 1 KiB glReadPixels (avoids 256 GPU pipeline stalls!).
  while (g_v.glGetError() != 0) {}
  g_v.glBindFramebuffer(GL_READ_FRAMEBUFFER, g_v.scanout_fbo);
  g_v.glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
  if (g_v.glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
    g_v.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, g_v.probe_fbo);
    g_v.glBlitFramebuffer((GLint)sx, src_y0, (GLint)(sx + sw), src_y1,
                          0, 0, 16, 16, GL_COLOR_BUFFER_BIT, GL_LINEAR);
    if (g_v.glGetError() == 0) {
      unsigned char buf[16 * 16 * 4];
      memset(buf, 0, sizeof(buf));
      g_v.glBindFramebuffer(GL_READ_FRAMEBUFFER, g_v.probe_fbo);
      g_v.glPixelStorei(GL_PACK_ALIGNMENT, 1);
      g_v.glReadPixels(0, 0, 16, 16, GL_RGBA, GL_UNSIGNED_BYTE, buf);
      for (int i = 0; i < 16 * 16 * 4; i += 4) {
        if (buf[i] != 0 || buf[i + 1] != 0 || buf[i + 2] != 0) {
          found = 1;
          break;
        }
      }
    }
    g_v.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
  }
  g_v.glBindFramebuffer(GL_READ_FRAMEBUFFER, g_v.scanout_fbo);
  g_v.glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  g_v.glBindFramebuffer(GL_FRAMEBUFFER, 0);

  if (prev && prev != g_v.root_ctx) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, prev);
  }
  return found;
}

static int64_t linear_grid_has_nonzero(const unsigned char *base, size_t total_size,
                                       int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                       int64_t stride, int64_t offset) {
  if (!base || sw <= 0 || sh <= 0 || sx < 0 || sy < 0 || stride <= 0 || offset < 0) return 0;
  int64_t step_y = (sh >= 16) ? (sh / 16) : 1;
  int64_t step_x = (sw >= 16) ? (sw / 16) : 1;
  for (int64_t dy = 0; dy < sh; dy += step_y) {
    uint64_t row_off = (uint64_t)offset + (uint64_t)(sy + dy) * (uint64_t)stride;
    for (int64_t dx = 0; dx < sw; dx += step_x) {
      uint64_t o = row_off + (uint64_t)(sx + dx) * 4ull;
      if (o + 3ull <= (uint64_t)total_size) {
        if (base[o] != 0 || base[o + 1] != 0 || base[o + 2] != 0) return 1;
      }
    }
  }
  return 0;
}

static int64_t worker_blob_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                               int64_t stride, int64_t offset) {
  if (!g_virgl_ready || sw <= 0 || sh <= 0 || sw > 8192 || sh > 8192) return 0;
  if (stride <= 0) stride = sw * 4;

  struct virgl_renderer_resource_info info;
  memset(&info, 0, sizeof(info));
  if (g_v.vr_res_get_info((int)res_id, &info) == 0 && info.tex_id != 0) {
    return worker_scanout_has_nonzero(res_id, sx, sy, sw, sh);
  }
  const unsigned char *shm_base = NULL;
  size_t shm_size = 0;
  if (shm_scanout_cache_get(res_id, &shm_base, &shm_size)) {
    return linear_grid_has_nonzero(shm_base, shm_size, sx, sy, sw, sh, stride, offset);
  }
  iov_entry *ie = iov_track_find(res_id);
  if (ie && ie->iov && ie->count > 0) {
    int64_t step_y = (sh >= 16) ? (sh / 16) : 1;
    int64_t step_x = (sw >= 16) ? (sw / 16) : 1;
    for (int64_t dy = 0; dy < sh; dy += step_y) {
      for (int64_t dx = 0; dx < sw; dx += step_x) {
        uint64_t target = (uint64_t)offset + (uint64_t)(sy + dy) * (uint64_t)stride + (uint64_t)(sx + dx) * 4ull;
        uint64_t pos = 0;
        for (int i = 0; i < ie->count; i++) {
          uint64_t elen = (uint64_t)ie->iov[i].iov_len;
          if (target + 3ull <= pos + elen && target >= pos) {
            const unsigned char *p = (const unsigned char *)ie->iov[i].iov_base + (target - pos);
            if (p[0] != 0 || p[1] != 0 || p[2] != 0) return 1;
            break;
          }
          pos += elen;
        }
      }
    }
  }
  return 0;
}

static void worker_read_tex_rgba(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                 bool prefix_wh, virgl_req *req) {
  req->out_ptr = NULL;
  req->out_len = 0;
  if (!g_virgl_ready) return;

  struct virgl_renderer_resource_info info;
  memset(&info, 0, sizeof(info));
  if (g_v.vr_res_get_info((int)res_id, &info) != 0 || info.tex_id == 0) {
    if (prefix_wh) {
      uint32_t cw = 0, ch = 0;
      void *cdata = g_v.vr_get_cursor_data(res_id, &cw, &ch);
      if (cdata && cw > 0 && ch > 0 && cw <= 512 && ch <= 512) {
        size_t pix_bytes = (size_t)cw * (size_t)ch * 4;
        unsigned char *dst = ensure_worker_buf(8 + pix_bytes);
        if (dst) {
          memcpy(dst, &cw, 4);
          memcpy(dst + 4, &ch, 4);
          // virgl_renderer_get_cursor_data returns BGRA8; swap B/R to RGBA8.
          const unsigned char *s = (const unsigned char *)cdata;
          unsigned char *d = dst + 8;
          for (size_t i = 0; i < pix_bytes; i += 4) {
            d[i + 0] = s[i + 2];
            d[i + 1] = s[i + 1];
            d[i + 2] = s[i + 0];
            d[i + 3] = s[i + 3];
          }
          req->out_ptr = dst;
          req->out_len = (int64_t)(8 + pix_bytes);
        }
        free(cdata);
      }
    }
    return;
  }

  if (prefix_wh) {
    sx = 0;
    sy = 0;
    sw = (int64_t)info.width;
    sh = (int64_t)info.height;
  }
  if (sw <= 0 || sh <= 0 || sx < 0 || sy < 0 ||
      sx + sw > (int64_t)info.width || sy + sh > (int64_t)info.height) {
    return;
  }
  size_t row_bytes = (size_t)sw * 4;
  size_t pix_bytes = row_bytes * (size_t)sh;
  size_t hdr_bytes = prefix_wh ? 8 : 0;
  unsigned char *dst = ensure_worker_buf(hdr_bytes + pix_bytes);
  if (!dst) return;
  if (prefix_wh) {
    uint32_t uw = (uint32_t)sw, uh = (uint32_t)sh;
    memcpy(dst, &uw, 4);
    memcpy(dst + 4, &uh, 4);
  }
  unsigned char *pix = dst + hdr_bytes;

  if (g_v.vr_force_ctx_0) {
    g_v.vr_force_ctx_0();
  }
  EGLContext prev = g_v.eglGetCurrentContext();
  if (prev != g_v.root_ctx) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, g_v.root_ctx);
  }

  bool y_0_top = (info.flags & VIRGL_RESOURCE_Y_0_TOP) != 0;
  GLint gl_y = y_0_top ? (GLint)((int64_t)info.height - sy - sh) : (GLint)sy;

  g_v.glBindFramebuffer(GL_FRAMEBUFFER, g_v.scanout_fbo);
  g_v.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
  g_v.glPixelStorei(GL_PACK_ALIGNMENT, 1);
  g_v.glReadPixels((GLint)sx, gl_y, (GLsizei)sw, (GLsizei)sh, GL_RGBA, GL_UNSIGNED_BYTE, pix);
  g_v.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  g_v.glBindFramebuffer(GL_FRAMEBUFFER, 0);

  if (prev && prev != g_v.root_ctx) {
    g_v.eglMakeCurrent(g_v.dpy, g_v.pbuf, g_v.pbuf, prev);
  }

  // Flip rows vertically when VIRGL_RESOURCE_Y_0_TOP is set so display always receives top-down pixels.
  if (y_0_top && sh > 1) {
    unsigned char *tmp = (unsigned char *)malloc(row_bytes);
    if (tmp) {
      for (int64_t y = 0; y < sh / 2; y++) {
        unsigned char *top = pix + (size_t)y * row_bytes;
        unsigned char *bot = pix + (size_t)(sh - 1 - y) * row_bytes;
        memcpy(tmp, top, row_bytes);
        memcpy(top, bot, row_bytes);
        memcpy(bot, tmp, row_bytes);
      }
      free(tmp);
    }
  }

  req->out_ptr = dst;
  req->out_len = (int64_t)(hdr_bytes + pix_bytes);
}

static bool copy_linear_rect(const unsigned char *base, size_t total_size,
                             int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                             int64_t stride, int64_t offset, virgl_req *req) {
  if (!base || sw <= 0 || sh <= 0 || sx < 0 || sy < 0 || stride <= 0 || offset < 0) return false;
  size_t row_bytes = (size_t)sw * 4;
  if ((size_t)sx * 4 + row_bytes > (size_t)stride) return false;
  uint64_t last_end = (uint64_t)offset + (uint64_t)(sy + sh - 1) * (uint64_t)stride +
                      (uint64_t)sx * 4 + (uint64_t)row_bytes;
  if (last_end > (uint64_t)total_size) return false;
  size_t out_bytes = row_bytes * (size_t)sh;
  unsigned char *dst = ensure_worker_buf(out_bytes);
  if (!dst) return false;
  for (int64_t r = 0; r < sh; r++) {
    const unsigned char *src = base + (size_t)offset + (size_t)(sy + r) * (size_t)stride + (size_t)sx * 4;
    memcpy(dst + (size_t)r * row_bytes, src, row_bytes);
  }
  req->out_ptr = dst;
  req->out_len = (int64_t)out_bytes;
  return true;
}

static void worker_read_blob_scanout(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                     int64_t stride, int64_t offset, virgl_req *req) {
  req->out_ptr = NULL;
  req->out_len = 0;
  if (!g_virgl_ready || sw <= 0 || sh <= 0 || sw > 8192 || sh > 8192) return;
  if (stride <= 0) stride = sw * 4;

  // 1. GL-textured blob (e.g. VirGL BLOB_MEM_HOST3D / BLOB_MEM_HOST3D_GUEST):
  //    MUST check before guest RAM iovecs because GPU-rendered textures leave guest RAM untouched (zeros).
  struct virgl_renderer_resource_info info;
  memset(&info, 0, sizeof(info));
  if (g_v.vr_res_get_info((int)res_id, &info) == 0 && info.tex_id != 0) {
    worker_read_tex_rgba(res_id, sx, sy, sw, sh, false, req);
    if (req->out_ptr && req->out_len >= sw * sh * 4) {
      // worker_read_tex_rgba returns RGBA8; swap R/B in place when the blob's native format is BGRA/BGRX
      // so callers interpreting the buffer using SET_SCANOUT_BLOB's format see true colors.
      bool native_bgra = (info.virgl_format == 1 || info.virgl_format == 2 ||
                          info.drm_fourcc == 0x34325241 || info.drm_fourcc == 0x34325258);
      if (native_bgra) {
        unsigned char *p = (unsigned char *)req->out_ptr;
        int64_t nbytes = sw * sh * 4;
        for (int64_t i = 0; i < nbytes; i += 4) {
          unsigned char r = p[i];
          p[i] = p[i + 2];
          p[i + 2] = r;
        }
      }
      return;
    }
  }

  // 2. Host-mapped or cached exportable SHM blob (RESOURCE_MAP_BLOB / Neptune D3D11 / Venus WSI).
  const unsigned char *shm_base = NULL;
  size_t shm_size = 0;
  if (shm_scanout_cache_get(res_id, &shm_base, &shm_size)) {
    if (copy_linear_rect(shm_base, shm_size, sx, sy, sw, sh, stride, offset, req)) {
      return;
    }
  }

  // 4. Guest-backed dumb blob (BLOB_MEM_GUEST iovecs, e.g. fbcon / Plymouth / KMS dumb buffers).
  iov_entry *ie = iov_track_find(res_id);
  if (ie && ie->iov && ie->count > 0) {
    size_t row_bytes = (size_t)sw * 4;
    size_t out_bytes = row_bytes * (size_t)sh;
    unsigned char *dst = ensure_worker_buf(out_bytes);
    if (dst) {
      bool ok = true;
      for (int64_t r = 0; r < sh && ok; r++) {
        uint64_t need_off = (uint64_t)offset + (uint64_t)(sy + r) * (uint64_t)stride + (uint64_t)sx * 4;
        size_t left = row_bytes;
        unsigned char *dp = dst + (size_t)r * row_bytes;
        uint64_t pos = 0;
        for (int i = 0; i < ie->count && left > 0; i++) {
          uint64_t elen = (uint64_t)ie->iov[i].iov_len;
          if (need_off < pos + elen) {
            uint64_t in_e = need_off - pos;
            uint64_t avail = elen - in_e;
            size_t take = (left < (size_t)avail) ? left : (size_t)avail;
            memcpy(dp, (const unsigned char *)ie->iov[i].iov_base + in_e, take);
            dp += take;
            need_off += take;
            left -= take;
          }
          pos += elen;
        }
        if (left > 0) ok = false;
      }
      if (ok) {
        req->out_ptr = dst;
        req->out_len = (int64_t)out_bytes;
        return;
      }
    }
  }
}

static void worker_exec(virgl_req *req) {
  static int trace_gpu = -1;
  if (trace_gpu < 0) {
    const char *e = getenv("VISOR_TRACE_GPU");
    trace_gpu = (e && e[0] != '\0' && strcmp(e, "0") != 0) ? 1 : 0;
  }
  req->rc = 0;
  req->u64_out = 0;
  req->out_ptr = NULL;
  req->out_len = 0;

  switch (req->op) {
    case VOP_INIT:
      req->rc = worker_do_init();
      break;
    case VOP_DESTROY:
      worker_do_destroy();
      break;
    case VOP_RESET:
      if (g_virgl_ready) {
        shm_scanout_cache_clear();
        blob_track_unmap_all();
        proxy_ctx_reset_all();
        ctx_fence_reset_all();
        g_v.vr_reset();
        iov_track_free_all();
      }
      break;
    case VOP_GET_CAPSET_INFO:
      if (g_virgl_ready) {
        uint32_t max_ver = 0, max_size = 0;
        g_v.vr_get_cap_set(req->u0, &max_ver, &max_size);
        req->u64_out = ((uint64_t)max_ver << 32) | (uint64_t)max_size;
      }
      break;
    case VOP_GET_CAPSET:
      if (g_virgl_ready && req->u2 > 0 && req->u2 <= 65536) {
        unsigned char *dst = ensure_worker_buf(req->u2);
        if (dst) {
          memset(dst, 0, req->u2);
          g_v.vr_fill_caps(req->u0, req->u1, dst);
          req->out_ptr = dst;
          req->out_len = (int64_t)req->u2;
        }
      }
      break;
    case VOP_CTX_CREATE:
      if (!g_virgl_ready) { req->rc = -1; break; }
      req->rc = g_v.vr_ctx_create(req->u0, (uint32_t)req->in_len, (const char *)req->in_ptr);
      break;
    case VOP_CTX_CREATE_FLAGS: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      uint32_t capset_id = req->u1 & 0xffu;
      if (capset_id != 0 && g_v.vr_ctx_create_flags) {
        req->rc = g_v.vr_ctx_create_flags(req->u0, capset_id, (uint32_t)req->in_len, (const char *)req->in_ptr);
        if (req->rc == 0 && (capset_id == VIRGL_CAPSET_VENUS || capset_id == VIRGL_CAPSET_NEPTUNE)) {
          proxy_ctx_add(req->u0);
        }
      } else {
        req->rc = g_v.vr_ctx_create(req->u0, (uint32_t)req->in_len, (const char *)req->in_ptr);
      }
      break;
    }
    case VOP_CTX_DESTROY:
      if (g_virgl_ready) {
        g_v.vr_ctx_destroy(req->u0);
        proxy_ctx_remove(req->u0);
        ctx_fence_clear_ctx(req->u0);
      }
      break;
    case VOP_CTX_ATTACH:
      if (g_virgl_ready) g_v.vr_ctx_attach((int)req->u0, (int)req->u1);
      break;
    case VOP_CTX_DETACH:
      if (g_virgl_ready) g_v.vr_ctx_detach((int)req->u0, (int)req->u1);
      break;
    case VOP_RES_CREATE_2D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      struct virgl_renderer_resource_create_args a;
      memset(&a, 0, sizeof(a));
      a.handle = req->u0;
      a.target = 2; // PIPE_TEXTURE_2D
      a.format = req->u1;
      a.bind = VIRGL_RES_BIND_SAMPLER_VIEW | VIRGL_RES_BIND_RENDER_TARGET | VIRGL_RES_BIND_SCANOUT;
      a.width = req->u2;
      a.height = req->u3;
      a.depth = 1;
      a.array_size = 1;
      a.last_level = 0;
      a.nr_samples = 0;
      a.flags = 0;
      req->rc = g_v.vr_res_create(&a, NULL, 0);
      break;
    }
    case VOP_RES_CREATE_3D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      struct virgl_renderer_resource_create_args a;
      a.handle = req->u0;
      a.target = req->u1;
      a.format = req->u2;
      a.bind = req->u3;
      a.width = req->u4;
      a.height = req->u5;
      a.depth = req->u6;
      a.array_size = req->u7;
      a.last_level = req->u8;
      a.nr_samples = req->u9;
      a.flags = req->u10;
      req->rc = g_v.vr_res_create(&a, NULL, 0);
      break;
    }
    case VOP_RES_CREATE_BLOB: {
      if (!g_virgl_ready || !g_v.vr_res_create_blob) { req->rc = -1; break; }
      struct iovec *iov = NULL;
      int valid = 0;
      if (req->in_ptr && req->in_len >= 16) {
        int64_t count = req->in_len / 16;
        if (count > 65536) { req->rc = -1; break; }
        iov = (struct iovec *)calloc((size_t)count, sizeof(struct iovec));
        if (!iov) { req->rc = -1; break; }
        for (int64_t i = 0; i < count; i++) {
          uint64_t eaddr = 0;
          uint32_t elen = 0;
          memcpy(&eaddr, req->in_ptr + i * 16, 8);
          memcpy(&elen, req->in_ptr + i * 16 + 8, 4);
          if (elen == 0) continue;
          unsigned char *p = vhv_resolve_gpa_ptr(eaddr, (uint64_t)elen);
          if (!p) {
            free(iov);
            req->rc = -1;
            goto blob_create_done;
          }
          iov[valid].iov_base = p;
          iov[valid].iov_len = (size_t)elen;
          valid++;
        }
      }
      struct virgl_renderer_resource_create_blob_args ba;
      memset(&ba, 0, sizeof(ba));
      ba.res_handle = req->u0;
      ba.ctx_id = req->u1;
      ba.blob_mem = req->u2;
      ba.blob_flags = req->u3;
      ba.blob_id = req->off;
      ba.size = req->u64_in;
      ba.iovecs = iov;
      ba.num_iovs = (uint32_t)valid;
      int rc = g_v.vr_res_create_blob(&ba);
      if (rc != 0) {
        if (iov) free(iov);
        req->rc = rc;
      } else {
        if (iov) iov_track_set(req->u0, iov, valid);
        req->rc = 0;
      }
    blob_create_done:
      break;
    }
    case VOP_RES_MAP_BLOB: {
      if (!g_virgl_ready || !g_v.vr_res_map) { req->rc = -1; break; }
      void *host_ptr = NULL;
      uint64_t map_size = 0;
      int rc = g_v.vr_res_map(req->u0, &host_ptr, &map_size);
      if (rc != 0 || !host_ptr || map_size == 0) {
        req->rc = (rc != 0) ? rc : -1;
        break;
      }
      uint32_t map_info = 1; // VIRGL_RENDERER_MAP_CACHE_CACHED
      if (g_v.vr_res_get_map_info) {
        uint32_t mi = 0;
        if (g_v.vr_res_get_map_info(req->u0, &mi) == 0 && (mi & 0x0f) != 0) {
          map_info = mi & 0x0f;
        }
      }
      uint64_t map_aligned = (map_size + 4095ULL) & ~4095ULL;
      if (vhv_shm_map_ptr(req->off, host_ptr, map_aligned, 1) != 0) {
        static bool logged_map_err = false;
        if (!logged_map_err) {
          logged_map_err = true;
          fprintf(stderr, "visor: 3d map_blob failed (res=%u ipa=0x%llx host=%p size=%llu): %s\n",
                  req->u0, (unsigned long long)req->off, host_ptr, (unsigned long long)map_aligned, vhv_last_error());
        }
        if (g_v.vr_res_unmap) (void)g_v.vr_res_unmap(req->u0);
        req->rc = -2;
        break;
      }
      int slot = -1;
      for (int i = 0; i < MAX_BLOB_MAPS; i++) {
        if (g_v.blobs[i].res_id == 0) { slot = i; break; }
      }
      if (slot < 0) {
        (void)vhv_shm_unmap_ipa(req->off, map_aligned);
        if (g_v.vr_res_unmap) (void)g_v.vr_res_unmap(req->u0);
        req->rc = -3;
        break;
      }
      g_v.blobs[slot].res_id = req->u0;
      g_v.blobs[slot].ipa = req->off;
      g_v.blobs[slot].host_ptr = host_ptr;
      g_v.blobs[slot].size = map_aligned;
      req->rc = (int64_t)map_info;
      break;
    }
    case VOP_RES_UNMAP_BLOB:
      if (g_virgl_ready) {
        blob_track_unmap(req->u0);
      }
      break;
    case VOP_RES_UNREF:
      if (g_virgl_ready) {
        shm_scanout_cache_remove(req->u0);
        blob_track_unmap(req->u0);
        struct iovec *old_iov = NULL;
        int old_cnt = 0;
        g_v.vr_res_detach_iov((int)req->u0, &old_iov, &old_cnt);
        iov_track_free(req->u0);
        g_v.vr_res_unref(req->u0);
      }
      break;
    case VOP_RES_ATTACH_BACKING: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      int64_t count = req->in_len / 16;
      if (count <= 0 || count > 65536) { req->rc = -1; break; }
      struct iovec *iov = (struct iovec *)calloc((size_t)count, sizeof(struct iovec));
      if (!iov) { req->rc = -1; break; }
      int valid = 0;
      for (int64_t i = 0; i < count; i++) {
        uint64_t eaddr = 0;
        uint32_t elen = 0;
        memcpy(&eaddr, req->in_ptr + i * 16, 8);
        memcpy(&elen, req->in_ptr + i * 16 + 8, 4);
        if (elen == 0) continue;
        unsigned char *p = vhv_resolve_gpa_ptr(eaddr, (uint64_t)elen);
        if (!p) {
          free(iov);
          req->rc = -1;
          goto attach_done;
        }
        iov[valid].iov_base = p;
        iov[valid].iov_len = (size_t)elen;
        valid++;
      }
      struct iovec *old_iov = NULL;
      int old_cnt = 0;
      g_v.vr_res_detach_iov((int)req->u0, &old_iov, &old_cnt);
      iov_track_free(req->u0);
      int rc = g_v.vr_res_attach_iov((int)req->u0, iov, valid);
      if (rc != 0) {
        free(iov);
        req->rc = rc;
      } else {
        iov_track_set(req->u0, iov, valid);
        req->rc = 0;
      }
    attach_done:
      break;
    }
    case VOP_RES_DETACH_BACKING:
      if (g_virgl_ready) {
        struct iovec *old_iov = NULL;
        int old_cnt = 0;
        g_v.vr_res_detach_iov((int)req->u0, &old_iov, &old_cnt);
        iov_track_free(req->u0);
      }
      break;
    case VOP_XFER_TO_2D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      struct virgl_box box = {req->u1, req->u2, 0, req->u3, req->u4, 1};
      req->rc = g_v.vr_xfer_write(req->u0, 0, 0, 0, 0, &box, req->off, NULL, 0);
      break;
    }
    case VOP_XFER_TO_3D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      struct virgl_box box = {req->u5, req->u6, req->u7, req->u8, req->u9, req->u10};
      req->rc = g_v.vr_xfer_write(req->u0, req->u1, (int)req->u2, req->u3, req->u4,
                                  &box, req->off, NULL, 0);
      break;
    }
    case VOP_XFER_FROM_3D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      // Pump pending VirGL queries (vrend_renderer_check_queries) before readback so Mesa's
      // virgl_get_query_result() loop on PIPE_BIND_CUSTOM buffers sees completed queries even when
      // commands use per-context ring fences instead of legacy vr_poll().
      g_v.vr_poll();
      struct virgl_box box = {req->u5, req->u6, req->u7, req->u8, req->u9, req->u10};
      req->rc = g_v.vr_xfer_read(req->u0, req->u1, req->u2, req->u3, req->u4,
                                 &box, req->off, NULL, 0);
      break;
    }
    case VOP_SUBMIT_3D: {
      if (!g_virgl_ready) { req->rc = -1; break; }
      if (req->in_len <= 0 || (req->in_len & 3) != 0) { req->rc = -1; break; }
      void *buf = (void *)req->in_ptr;
      if (((uintptr_t)buf & 7u) != 0) {
        if ((size_t)req->in_len > g_v.cmd_scratch_cap) {
          unsigned char *nb = (unsigned char *)realloc(g_v.cmd_scratch, (size_t)req->in_len);
          if (!nb) { req->rc = -1; break; }
          g_v.cmd_scratch = nb;
          g_v.cmd_scratch_cap = (size_t)req->in_len;
        }
        memcpy(g_v.cmd_scratch, req->in_ptr, (size_t)req->in_len);
        buf = g_v.cmd_scratch;
      }
      req->rc = g_v.vr_submit_cmd(buf, (int)req->u0, (int)(req->in_len / 4));
      break;
    }
    case VOP_CREATE_FENCE:
      // Legacy VirGL ctrlq fences retire immediately in gpu_ctrl_task (cb_write_fence is a no-op).
      // Skip vr_create_fence() so vrend-sync never runs blocking glClientWaitSync(1s) on a shared
      // ANGLE Metal context. Flush ANGLE's active GL context (~70 us), and rate-limit vr_poll()
      // to non-zero VirGL contexts at >= 4 ms intervals (VOP_XFER_FROM_3D still polls immediately
      // before every query readback) so scanout flushes never trigger cross-context query waits.
      if (g_virgl_ready) {
        static uint64_t last_vr_poll_ns = 0;
        int64_t slow_thr = visor_slow_rpc_us_threshold();
        uint64_t tf0 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
        if (g_v.eglGetCurrentContext() != EGL_NO_CONTEXT) {
          g_v.glFlush();
        }
        uint64_t tf1 = slow_thr > 0 ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
        if (req->u1 != 0) {
          uint64_t now_ns = tf1 ? tf1 : clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
          if (now_ns - last_vr_poll_ns >= 4000000ull) {
            last_vr_poll_ns = now_ns;
            g_v.vr_poll();
          }
        }
        if (slow_thr > 0) {
          uint64_t tf2 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
          uint64_t tot = (tf2 - tf0) / 1000ull;
          if ((int64_t)tot >= slow_thr) {
            fprintf(stderr, "visor-fence-slow: ctx=%u tot=%lluus (flush=%lluus poll=%lluus)\n",
                    req->u1, (unsigned long long)tot,
                    (unsigned long long)((tf1 - tf0) / 1000ull),
                    (unsigned long long)((tf2 - tf1) / 1000ull));
          }
        }
      }
      break;
    case VOP_CTX_CREATE_FENCE:
      if (g_virgl_ready && g_v.vr_ctx_create_fence) {
        req->rc = g_v.vr_ctx_create_fence(req->u0, VIRGL_RENDERER_FENCE_FLAG_MERGEABLE, req->u1, req->off);
      } else {
        req->rc = -1;
      }
      break;
    case VOP_CTX_POLL:
      // Proxy contexts (Venus and Neptune) with VIRGL_RENDERER_ASYNC_FENCE_CB retire fences
      // asynchronously on their own sync threads; calling virgl_renderer_context_poll violates
      // proxy_context's assertion and races unlocked on timeline->fences. Only poll vrend contexts.
      if (g_virgl_ready && g_v.vr_ctx_poll && !proxy_ctx_contains(req->u0)) {
        g_v.vr_ctx_poll(req->u0);
      }
      break;
    case VOP_POLL:
      if (g_virgl_ready) {
        g_v.vr_poll();
      }
      break;
    case VOP_READ_SCANOUT:
      worker_read_tex_rgba(req->u0, req->i0, req->i1, req->i2, req->i3, false, req);
      break;
    case VOP_READ_BLOB_SCANOUT:
      worker_read_blob_scanout(req->u0, req->i0, req->i1, req->i2, req->i3, req->i4, req->i5, req);
      break;
    case VOP_PRESENT_IOSURFACE:
      req->u64_out = (uint64_t)worker_present_iosurface(req->u0, req->i0, req->i1, req->i2, req->i3);
      break;
    case VOP_PRESENT_BLOB_IOSURFACE:
      req->u64_out = (uint64_t)worker_present_blob_iosurface(req->u0, req->i0, req->i1, req->i2, req->i3,
                                                             req->i4, req->i5, req->u1 != 0);
      break;
    case VOP_SCANOUT_HAS_NONZERO:
      req->rc = worker_scanout_has_nonzero(req->u0, req->i0, req->i1, req->i2, req->i3);
      break;
    case VOP_BLOB_SCANOUT_HAS_NONZERO:
      req->rc = worker_blob_scanout_has_nonzero(req->u0, req->i0, req->i1, req->i2, req->i3, req->i4, req->i5);
      break;
    case VOP_READ_CURSOR:
      worker_read_tex_rgba(req->u0, 0, 0, 0, 0, true, req);
      break;
    default:
      break;
  }
  if (trace_gpu && req->op != VOP_POLL && req->op != VOP_CTX_POLL &&
      req->op != VOP_PRESENT_IOSURFACE && req->op != VOP_PRESENT_BLOB_IOSURFACE &&
      req->op != VOP_CREATE_FENCE && req->op != VOP_CTX_CREATE_FENCE &&
      !(req->op == VOP_SCANOUT_HAS_NONZERO && req->rc == 0) &&
      !(req->op == VOP_BLOB_SCANOUT_HAS_NONZERO && req->rc == 0)) {
    static int trace_count = 0;
    if (trace_count < 300) {
      trace_count++;
      fprintf(stderr, "virgl_trace: op=%d u0=%u u1=%u u2=%u u3=%u u4=%u u5=%u u6=%u u8=%u u9=%u off=0x%llx len=%lld rc=%lld\n",
              (int)req->op, req->u0, req->u1, req->u2, req->u3, req->u4, req->u5, req->u6, req->u8, req->u9,
              (unsigned long long)req->off, (long long)req->in_len, (long long)req->rc);
    }
  }
}

static void *virgl_worker_main(void *arg) {
  (void)arg;
  pthread_mutex_lock(&g_rpc_mu);
  for (;;) {
    while (!g_req_pending) {
      pthread_cond_wait(&g_rpc_req_cv, &g_rpc_mu);
    }
    g_req_pending = false;
    worker_exec(&g_req);
    g_req_done = true;
    pthread_cond_signal(&g_rpc_done_cv);
  }
  pthread_mutex_unlock(&g_rpc_mu);
  return NULL;
}

static void ensure_worker_started(void) {
  if (!g_worker_started) {
    pthread_create(&g_worker_tid, NULL, virgl_worker_main, NULL);
    pthread_detach(g_worker_tid);
    g_worker_started = true;
  }
}

static _Atomic uint64_t g_virgl_rpc_count = 0;
static _Atomic uint64_t g_virgl_rpc_max_us = 0;

static void run_rpc(virgl_req *req, vhv_bytes *out_tls) {
  static int64_t slow_rpc_us = -1;
  if (slow_rpc_us < 0) {
    const char *e = getenv("VISOR_SLOW_RPC_US");
    slow_rpc_us = (e && e[0] != '\0') ? strtoll(e, NULL, 10) : 0;
  }
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  pthread_mutex_lock(&g_call_mu);
  uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  ensure_worker_started();

  pthread_mutex_lock(&g_rpc_mu);
  g_req = *req;
  g_req_done = false;
  g_req_pending = true;
  pthread_cond_signal(&g_rpc_req_cv);
  int slow_sec = 0;
  while (!g_req_done) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct timespec ts;
    ts.tv_sec = tv.tv_sec + 5;
    ts.tv_nsec = (long)tv.tv_usec * 1000L;
    int wrc = pthread_cond_timedwait(&g_rpc_done_cv, &g_rpc_mu, &ts);
    if (wrc == ETIMEDOUT && !g_req_done) {
      slow_sec += 5;
      if (slow_sec <= 30 || (slow_sec % 30) == 0) {
        fprintf(stderr, "visor: virgl rpc slow (>%ds): op=%d u0=%u u1=%u u2=%u\n",
                slow_sec, (int)req->op, req->u0, req->u1, req->u2);
      }
    }
  }
  *req = g_req;
  pthread_mutex_unlock(&g_rpc_mu);

  if (out_tls) {
    *out_tls = copy_to_tls(req->out_ptr, req->out_len);
  }
  pthread_mutex_unlock(&g_call_mu);

  uint64_t t2 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  uint64_t dt_us = (t2 - t0) / 1000ull;
  if (slow_rpc_us > 0 && (int64_t)dt_us >= slow_rpc_us) {
    uint64_t lock_us = (t1 - t0) / 1000ull;
    uint64_t exec_us = (t2 - t1) / 1000ull;
    fprintf(stderr, "visor-rpc-slow: op=%d dt=%lluus (lock=%lluus exec=%lluus) u0=%u u1=%u len=%lld rc=%lld\n",
            (int)req->op, (unsigned long long)dt_us, (unsigned long long)lock_us, (unsigned long long)exec_us,
            req->u0, req->u1, (long long)req->in_len, (long long)req->rc);
  }
  atomic_fetch_add_explicit(&g_virgl_rpc_count, 1, memory_order_relaxed);
  uint64_t prev_max = atomic_load_explicit(&g_virgl_rpc_max_us, memory_order_relaxed);
  while (dt_us > prev_max &&
         !atomic_compare_exchange_weak_explicit(&g_virgl_rpc_max_us, &prev_max, dt_us,
                                                memory_order_relaxed, memory_order_relaxed)) {}
}

// ---- Public flat C API (declared in hv/visor_hv.h) ----

int64_t vhv_virgl_available(void) {
  pthread_mutex_lock(&g_call_mu);
  bool ok = load_virgl_libs();
  pthread_mutex_unlock(&g_call_mu);
  return ok ? 1 : 0;
}

int64_t vhv_virgl_init(void) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_INIT;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_venus_available(void) {
  return (g_virgl_ready && g_v.venus_ready) ? 1 : 0;
}

int64_t vhv_virgl_neptune_available(void) {
  return (g_virgl_ready && g_v.neptune_ready) ? 1 : 0;
}

void vhv_virgl_destroy(void) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_DESTROY;
  run_rpc(&req, NULL);
}

void vhv_virgl_reset(void) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RESET;
  run_rpc(&req, NULL);
}

uint64_t vhv_virgl_get_capset_info(uint32_t capset_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_GET_CAPSET_INFO;
  req.u0 = capset_id;
  run_rpc(&req, NULL);
  return req.u64_out;
}

vhv_bytes vhv_virgl_get_capset(uint32_t capset_id, uint32_t version, uint32_t max_size) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_GET_CAPSET;
  req.u0 = capset_id;
  req.u1 = version;
  req.u2 = max_size;
  vhv_bytes out = {NULL, 0};
  run_rpc(&req, &out);
  return out;
}

int64_t vhv_virgl_ctx_create(uint32_t ctx_id, const unsigned char *data, int64_t n) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_CREATE;
  req.u0 = ctx_id;
  req.in_ptr = data;
  req.in_len = n;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_ctx_create_with_flags(uint32_t ctx_id, uint32_t ctx_flags, const unsigned char *data, int64_t n) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_CREATE_FLAGS;
  req.u0 = ctx_id;
  req.u1 = ctx_flags;
  req.in_ptr = data;
  req.in_len = n;
  run_rpc(&req, NULL);
  return req.rc;
}

void vhv_virgl_ctx_destroy(uint32_t ctx_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_DESTROY;
  req.u0 = ctx_id;
  run_rpc(&req, NULL);
}

void vhv_virgl_ctx_attach_resource(uint32_t ctx_id, uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_ATTACH;
  req.u0 = ctx_id;
  req.u1 = res_id;
  run_rpc(&req, NULL);
}

void vhv_virgl_ctx_detach_resource(uint32_t ctx_id, uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_DETACH;
  req.u0 = ctx_id;
  req.u1 = res_id;
  run_rpc(&req, NULL);
}

int64_t vhv_virgl_res_create_2d(uint32_t res_id, uint32_t format, uint32_t width, uint32_t height) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_CREATE_2D;
  req.u0 = res_id;
  req.u1 = format;
  req.u2 = width;
  req.u3 = height;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_res_create_3d(uint32_t res_id, uint32_t target, uint32_t format, uint32_t bind,
                                uint32_t width, uint32_t height, uint32_t depth,
                                uint32_t array_size, uint32_t last_level,
                                uint32_t nr_samples, uint32_t flags) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_CREATE_3D;
  req.u0 = res_id;
  req.u1 = target;
  req.u2 = format;
  req.u3 = bind;
  req.u4 = width;
  req.u5 = height;
  req.u6 = depth;
  req.u7 = array_size;
  req.u8 = last_level;
  req.u9 = nr_samples;
  req.u10 = flags;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_res_create_blob(uint32_t res_id, uint32_t ctx_id, uint32_t blob_mem, uint32_t blob_flags,
                                  uint64_t blob_id, uint64_t size, const unsigned char *entries, int64_t entries_len) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_CREATE_BLOB;
  req.u0 = res_id;
  req.u1 = ctx_id;
  req.u2 = blob_mem;
  req.u3 = blob_flags;
  req.off = blob_id;
  req.u64_in = size;
  req.in_ptr = entries;
  req.in_len = entries_len;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_res_map_blob(uint32_t res_id, uint64_t ipa) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_MAP_BLOB;
  req.u0 = res_id;
  req.off = ipa;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_res_unmap_blob(uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_UNMAP_BLOB;
  req.u0 = res_id;
  run_rpc(&req, NULL);
  return req.rc;
}

void vhv_virgl_res_unref(uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_UNREF;
  req.u0 = res_id;
  run_rpc(&req, NULL);
}

int64_t vhv_virgl_res_attach_backing(uint32_t res_id, const unsigned char *entries, int64_t entries_len) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_ATTACH_BACKING;
  req.u0 = res_id;
  req.in_ptr = entries;
  req.in_len = entries_len;
  run_rpc(&req, NULL);
  return req.rc;
}

void vhv_virgl_res_detach_backing(uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_RES_DETACH_BACKING;
  req.u0 = res_id;
  run_rpc(&req, NULL);
}

int64_t vhv_virgl_transfer_to_host_2d(uint32_t res_id, uint64_t offset,
                                      uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_XFER_TO_2D;
  req.u0 = res_id;
  req.u1 = x;
  req.u2 = y;
  req.u3 = w;
  req.u4 = h;
  req.off = offset;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_transfer_to_host_3d(uint32_t res_id, uint32_t ctx_id,
                                      uint32_t level, uint32_t stride, uint32_t layer_stride,
                                      uint32_t x, uint32_t y, uint32_t z,
                                      uint32_t w, uint32_t h, uint32_t d, uint64_t offset) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_XFER_TO_3D;
  req.u0 = res_id;
  req.u1 = ctx_id;
  req.u2 = level;
  req.u3 = stride;
  req.u4 = layer_stride;
  req.u5 = x;
  req.u6 = y;
  req.u7 = z;
  req.u8 = w;
  req.u9 = h;
  req.u10 = d;
  req.off = offset;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_transfer_from_host_3d(uint32_t res_id, uint32_t ctx_id,
                                        uint32_t level, uint32_t stride, uint32_t layer_stride,
                                        uint32_t x, uint32_t y, uint32_t z,
                                        uint32_t w, uint32_t h, uint32_t d, uint64_t offset) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_XFER_FROM_3D;
  req.u0 = res_id;
  req.u1 = ctx_id;
  req.u2 = level;
  req.u3 = stride;
  req.u4 = layer_stride;
  req.u5 = x;
  req.u6 = y;
  req.u7 = z;
  req.u8 = w;
  req.u9 = h;
  req.u10 = d;
  req.off = offset;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_submit_3d(uint32_t ctx_id, const unsigned char *cmd_buf, int64_t cmd_len) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_SUBMIT_3D;
  req.u0 = ctx_id;
  req.in_ptr = cmd_buf;
  req.in_len = cmd_len;
  run_rpc(&req, NULL);
  return req.rc;
}

void vhv_virgl_create_fence(uint32_t fence_id, uint32_t ctx_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CREATE_FENCE;
  req.u0 = fence_id;
  req.u1 = ctx_id;
  run_rpc(&req, NULL);
}

int64_t vhv_virgl_ctx_create_fence(uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_CREATE_FENCE;
  req.u0 = ctx_id;
  req.u1 = ring_idx;
  req.off = fence_id;
  run_rpc(&req, NULL);
  return req.rc;
}

void vhv_virgl_ctx_poll(uint32_t ctx_id) {
  // Fast-path skip for Venus/Neptune proxy contexts (they retire fences asynchronously via
  // cb_write_context_fence) without contending on g_call_mu or waking virgl_worker_main.
  if (proxy_ctx_contains(ctx_id)) return;
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_CTX_POLL;
  req.u0 = ctx_id;
  run_rpc(&req, NULL);
}

int64_t vhv_virgl_is_ctx_fence_done(uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id) {
  int64_t done = 0;
  pthread_mutex_lock(&g_fence_mu);
  for (int i = 0; i < MAX_CTX_FENCES; i++) {
    if (g_ctx_fences[i].used && g_ctx_fences[i].ctx_id == ctx_id && g_ctx_fences[i].ring_idx == ring_idx) {
      if (g_ctx_fences[i].last_fence >= fence_id) done = 1;
      break;
    }
  }
  pthread_mutex_unlock(&g_fence_mu);
  return done;
}

uint64_t vhv_virgl_wait_fence_event(uint64_t last_seq, int64_t timeout_ms) {
  pthread_mutex_lock(&g_fence_mu);
  if (g_fence_seq == last_seq && timeout_ms > 0) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t ns = (uint64_t)tv.tv_usec * 1000ull + (uint64_t)timeout_ms * 1000000ull;
    struct timespec ts;
    ts.tv_sec = tv.tv_sec + (time_t)(ns / 1000000000ull);
    ts.tv_nsec = (long)(ns % 1000000000ull);
    (void)pthread_cond_timedwait(&g_fence_cv, &g_fence_mu, &ts);
  }
  uint64_t cur = g_fence_seq;
  pthread_mutex_unlock(&g_fence_mu);
  return cur;
}

void vhv_virgl_poll(void) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_POLL;
  run_rpc(&req, NULL);
}

vhv_bytes vhv_virgl_read_scanout_rgba(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_READ_SCANOUT;
  req.u0 = res_id;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  vhv_bytes out = {NULL, 0};
  run_rpc(&req, &out);
  return out;
}

vhv_bytes vhv_virgl_read_blob_scanout(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                      int64_t stride, int64_t offset) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_READ_BLOB_SCANOUT;
  req.u0 = res_id;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  req.i4 = stride;
  req.i5 = offset;
  vhv_bytes out = {NULL, 0};
  run_rpc(&req, &out);
  return out;
}

uint32_t vhv_virgl_present_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_PRESENT_IOSURFACE;
  req.u0 = res_id;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  run_rpc(&req, NULL);
  return (uint32_t)req.u64_out;
}

uint32_t vhv_virgl_present_blob_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                          int64_t stride, int64_t offset, int64_t is_bgra) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_PRESENT_BLOB_IOSURFACE;
  req.u0 = res_id;
  req.u1 = is_bgra ? 1u : 0u;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  req.i4 = stride;
  req.i5 = offset;
  run_rpc(&req, NULL);
  return (uint32_t)req.u64_out;
}

int64_t vhv_virgl_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_SCANOUT_HAS_NONZERO;
  req.u0 = res_id;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  run_rpc(&req, NULL);
  return req.rc;
}

int64_t vhv_virgl_blob_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                           int64_t stride, int64_t offset) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_BLOB_SCANOUT_HAS_NONZERO;
  req.u0 = res_id;
  req.i0 = sx;
  req.i1 = sy;
  req.i2 = sw;
  req.i3 = sh;
  req.i4 = stride;
  req.i5 = offset;
  run_rpc(&req, NULL);
  return req.rc;
}

vhv_bytes vhv_virgl_read_cursor_rgba(uint32_t res_id) {
  virgl_req req;
  memset(&req, 0, sizeof(req));
  req.op = VOP_READ_CURSOR;
  req.u0 = res_id;
  vhv_bytes out = {NULL, 0};
  run_rpc(&req, &out);
  return out;
}

const char *vhv_virgl_renderer_name(void) {
  return g_v.renderer_name;
}

int64_t vhv_virgl_diag_count(int64_t which) {
  if (which == 4) return vhv_shm_map_active_count();
  if (which == 5) return (int64_t)atomic_load_explicit(&g_virgl_rpc_count, memory_order_relaxed);
  if (which == 6) return (int64_t)atomic_load_explicit(&g_virgl_rpc_max_us, memory_order_relaxed);
  if (which == 2 || which == 3) {
    int64_t cnt = 0;
    pthread_mutex_lock(&g_fence_mu);
    if (which == 2) {
      for (int i = 0; i < MAX_CTX_FENCES; i++) {
        if (g_v.proxy_ctxs[i] != 0) cnt++;
      }
    } else {
      for (int i = 0; i < MAX_CTX_FENCES; i++) {
        if (g_ctx_fences[i].used) cnt++;
      }
    }
    pthread_mutex_unlock(&g_fence_mu);
    return cnt;
  }
  int64_t cnt = 0;
  pthread_mutex_lock(&g_call_mu);
  if (which == 0) {
    for (int i = 0; i < MAX_BLOB_MAPS; i++) {
      if (g_v.blobs[i].res_id != 0) cnt++;
    }
  } else if (which == 1) {
    for (int i = 0; i < MAX_IOV_ENTRIES; i++) {
      if (g_v.iovs[i].res_id != 0) cnt++;
    }
  }
  pthread_mutex_unlock(&g_call_mu);
  return cnt;
}
