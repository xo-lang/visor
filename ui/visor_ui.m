#import "visor_ui.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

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

typedef struct {
  uint32_t magic;
  uint32_t width;
  uint32_t height;
  uint32_t is_bgra;
  uint32_t slot;
  uint32_t bytes;
} VuiFrameMsg;

static int g_sock_fd = -1;
static pthread_mutex_t g_sock_w_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_shm_mu = PTHREAD_MUTEX_INITIALIZER;
static pid_t g_child_pid = -1;
static unsigned char *g_shm = NULL;
static unsigned char *g_fb_stage = NULL;
static int g_fb_stage_valid = 0;
static uint32_t g_last_present_slot = 0;
static uint64_t g_last_present_bytes = 0;
static char g_shm_name[64] = {0};
static uint32_t g_frame_seq = 0;
static uint32_t g_shm_seq = 0;
static int g_window_open = 0;
static _Atomic uint64_t g_sent_frames = 0;
static id<NSObject> g_vm_activity = nil;

#define VUI_EV_CAP 256
#define VUI_PATH_MAX 1024
static vui_event g_evs[VUI_EV_CAP];
static char g_ev_paths[VUI_EV_CAP][VUI_PATH_MAX];
static int32_t g_ev_path_lens[VUI_EV_CAP];
static int g_ev_head = 0;
static int g_ev_tail = 0;
static char g_last_path[VUI_PATH_MAX];
static int32_t g_last_path_len = 0;

static unsigned char g_ev_buf[sizeof(vui_event)];
static size_t g_ev_buf_len = 0;
static int g_reading_path = 0;
static vui_event g_pending_ev;
static char g_pending_path[VUI_PATH_MAX];
static size_t g_pending_path_need = 0;
static size_t g_pending_path_got = 0;

static void push_ev_with_path(vui_event e, const char *path, int32_t plen) {
  int next = (g_ev_tail + 1) % VUI_EV_CAP;
  if (next == g_ev_head) return; // drop on overflow
  g_evs[g_ev_tail] = e;
  if (path && plen > 0) {
    if (plen >= VUI_PATH_MAX) plen = VUI_PATH_MAX - 1;
    memcpy(g_ev_paths[g_ev_tail], path, (size_t)plen);
    g_ev_paths[g_ev_tail][plen] = '\0';
    g_ev_path_lens[g_ev_tail] = plen;
  } else {
    g_ev_paths[g_ev_tail][0] = '\0';
    g_ev_path_lens[g_ev_tail] = 0;
  }
  g_ev_tail = next;
}

vui_event vui_next_event(void) {
  vui_event empty = {0, 0, 0, 0, 0};
  g_last_path_len = 0;
  g_last_path[0] = '\0';
  if (g_ev_head == g_ev_tail) return empty;
  vui_event e = g_evs[g_ev_head];
  g_last_path_len = g_ev_path_lens[g_ev_head];
  if (g_last_path_len > 0) {
    memcpy(g_last_path, g_ev_paths[g_ev_head], (size_t)g_last_path_len + 1);
  }
  g_ev_head = (g_ev_head + 1) % VUI_EV_CAP;
  return e;
}

vui_bytes vui_last_event_path(void) {
  vui_bytes out = {g_last_path_len > 0 ? g_last_path : NULL, (int64_t)g_last_path_len};
  return out;
}

static int find_helper_path(char *out, size_t out_cap) {
  // 1. Sibling `visor-ui` beside the running `visor` executable (`bin/visor-ui`).
  char exe_path[1024];
  uint32_t sz = (uint32_t)sizeof(exe_path);
  if (_NSGetExecutablePath(exe_path, &sz) == 0) {
    char *slash = strrchr(exe_path, '/');
    if (slash) {
      *slash = '\0';
      int n = snprintf(out, out_cap, "%s/visor-ui", exe_path);
      if (n > 0 && (size_t)n < out_cap && access(out, X_OK) == 0) {
        return 0;
      }
    }
  }
  // 2. Fallback relative to `ui/libvisorui.dylib` -> `../bin/visor-ui`.
  Dl_info info;
  if (dladdr((const void *)vui_init, &info) != 0 && info.dli_fname) {
    char dylib_path[1024];
    snprintf(dylib_path, sizeof(dylib_path), "%s", info.dli_fname);
    char *slash = strrchr(dylib_path, '/');
    if (slash) {
      *slash = '\0';
      int n = snprintf(out, out_cap, "%s/../bin/visor-ui", dylib_path);
      if (n > 0 && (size_t)n < out_cap && access(out, X_OK) == 0) {
        return 0;
      }
    }
  }
  return -1;
}

int64_t vui_init(const char *title, int64_t width, int64_t height) {
  return vui_init_with_badge(title, width, height, "");
}

int64_t vui_init_with_badge(const char *title, int64_t width, int64_t height, const char *os_badge) {
  vui_close();

  char helper[1024];
  if (find_helper_path(helper, sizeof(helper)) != 0) {
    fprintf(stderr, "visor: cannot find visor-ui helper binary (run ./scripts/build.sh)\n");
    return -1;
  }

  g_shm_seq++;
  snprintf(g_shm_name, sizeof(g_shm_name), "/vfb_%d_%u", (int)getpid(), g_shm_seq);
  shm_unlink(g_shm_name);
  int shm_fd = shm_open(g_shm_name, O_CREAT | O_EXCL | O_RDWR, 0600);
  if (shm_fd < 0) {
    perror("visor: shm_open");
    g_shm_name[0] = '\0';
    return -1;
  }
  if (ftruncate(shm_fd, (off_t)VUI_SHM_TOTAL_BYTES) != 0) {
    perror("visor: ftruncate shm");
    close(shm_fd);
    shm_unlink(g_shm_name);
    g_shm_name[0] = '\0';
    return -1;
  }
  void *addr = mmap(NULL, VUI_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
  close(shm_fd);
  if (addr == MAP_FAILED) {
    perror("visor: mmap shm");
    shm_unlink(g_shm_name);
    g_shm_name[0] = '\0';
    return -1;
  }
  g_shm = (unsigned char *)addr;
  memset(g_shm + VUI_SHM_STATS_OFFSET, 0, sizeof(VuiShmStats));
  atomic_store_explicit(&g_sent_frames, 0, memory_order_relaxed);

  int fds[2] = {-1, -1};
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
    perror("visor: socketpair");
    munmap(g_shm, VUI_SHM_TOTAL_BYTES);
    g_shm = NULL;
    shm_unlink(g_shm_name);
    g_shm_name[0] = '\0';
    return -1;
  }

  // Parent end is non-blocking, CLOEXEC, and SIGPIPE-safe.
  int one = 1;
  setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);
  int fl = fcntl(fds[0], F_GETFL, 0);
  if (fl >= 0) fcntl(fds[0], F_SETFL, fl | O_NONBLOCK);

  // Child end is inherited across posix_spawn.
  fcntl(fds[1], F_SETFD, 0);

  char fd_str[32], w_str[32], h_str[32];
  snprintf(fd_str, sizeof(fd_str), "%d", fds[1]);
  snprintf(w_str, sizeof(w_str), "%lld", (long long)(width > 64 ? width : 1280));
  snprintf(h_str, sizeof(h_str), "%lld", (long long)(height > 64 ? height : 800));
  const char *t = (title && title[0]) ? title : "Visor — ARM64";
  const char *b = (os_badge && os_badge[0]) ? os_badge : "";

  char *argv[] = {
    helper,
    "--fd", fd_str,
    "--shm", g_shm_name,
    "--title", (char *)t,
    "--width", w_str,
    "--height", h_str,
    "--badge", (char *)b,
    NULL
  };

  pid_t pid = -1;
  int rc = posix_spawn(&pid, helper, NULL, NULL, argv, environ);
  close(fds[1]);
  if (rc != 0) {
    fprintf(stderr, "visor: posix_spawn(%s) failed: %s\n", helper, strerror(rc));
    close(fds[0]);
    munmap(g_shm, VUI_SHM_TOTAL_BYTES);
    g_shm = NULL;
    shm_unlink(g_shm_name);
    g_shm_name[0] = '\0';
    return -1;
  }

  g_sock_fd = fds[0];
  g_child_pid = pid;
  g_frame_seq = 0;
  g_ev_head = 0;
  g_ev_tail = 0;
  g_ev_buf_len = 0;
  g_reading_path = 0;
  g_pending_path_need = 0;
  g_pending_path_got = 0;
  g_window_open = 1;
  @autoreleasepool {
    if (!g_vm_activity) {
      // Prevent macOS App Nap / runningboardd from demoting the windowless `visor run`
      // hypervisor process (whose AppKit window lives in the separate `visor-ui` PID).
      g_vm_activity = [[NSProcessInfo processInfo]
          beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                            reason:@"Running Visor ARM64 virtual machine"];
    }
  }
  // Wait briefly for visor-ui to create its window and report the host monitor's refresh rate
  // so VirtIO-GPU's initial EDID immediately matches 120 Hz / ProMotion displays at boot.
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    for (int i = 0; i < 40; i++) {
      if (atomic_load_explicit(&st->display_hz, memory_order_acquire) != 0) break;
      usleep(5000);
    }
  }
  return 0;
}

int64_t vui_set_title(const char *title) {
  if (!g_window_open || g_sock_fd < 0 || !title) return -1;
  size_t tlen = strlen(title);
  if (tlen == 0 || tlen >= 1024) return -1;
  VuiFrameMsg msg;
  memset(&msg, 0, sizeof(msg));
  msg.magic = VUI_TITLE_MAGIC;
  msg.bytes = (uint32_t)tlen;
  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  const unsigned char *p = (const unsigned char *)&msg;
  size_t left = sizeof(msg);
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) { p += w; left -= (size_t)w; }
    else if (w < 0 && errno == EINTR) { continue; }
    else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) { usleep(500); }
    else { pthread_mutex_unlock(&g_sock_w_mu); return -1; }
  }
  p = (const unsigned char *)title;
  left = tlen;
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) { p += w; left -= (size_t)w; }
    else if (w < 0 && errno == EINTR) { continue; }
    else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) { usleep(500); }
    else { pthread_mutex_unlock(&g_sock_w_mu); return -1; }
  }
  pthread_mutex_unlock(&g_sock_w_mu);
  return 0;
}

static int send_msg_locked(const void *hdr, size_t hdr_len, const void *payload, size_t payload_len) {
  const unsigned char *p = (const unsigned char *)hdr;
  size_t left = hdr_len;
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) {
      p += w;
      left -= (size_t)w;
    } else if (w < 0 && errno == EINTR) {
      continue;
    } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      if (left == hdr_len && payload_len == 0) return 0; // non-blocking skip if pipe busy
      usleep(500);
    } else {
      g_window_open = 0;
      return -1;
    }
  }
  if (payload && payload_len > 0) {
    p = (const unsigned char *)payload;
    left = payload_len;
    while (left > 0) {
      ssize_t w = write(g_sock_fd, p, left);
      if (w > 0) {
        p += w;
        left -= (size_t)w;
      } else if (w < 0 && errno == EINTR) {
        continue;
      } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        usleep(500);
      } else {
        g_window_open = 0;
        return -1;
      }
    }
  }
  return 0;
}

int64_t vui_set_cdrom_state(int64_t drive, const char *label) {
  if (!g_window_open || g_sock_fd < 0 || (drive != 1 && drive != 2)) return -1;
  size_t len = label ? strlen(label) : 0;
  if (len > 512) len = 512;
  VuiFrameMsg msg;
  memset(&msg, 0, sizeof(msg));
  msg.magic = VUI_CDROM_STATE_MAGIC;
  msg.slot = (uint32_t)drive;
  msg.bytes = (uint32_t)len;
  pthread_mutex_lock(&g_sock_w_mu);
  int rc = send_msg_locked(&msg, sizeof(msg), len > 0 ? label : NULL, len);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc == 0 ? 0 : -1;
}

int64_t vui_set_transfer_progress(int64_t percent, const char *label) {
  if (!g_window_open || g_sock_fd < 0) return -1;
  size_t len = label ? strlen(label) : 0;
  if (len > 512) len = 512;
  VuiFrameMsg msg;
  memset(&msg, 0, sizeof(msg));
  msg.magic = VUI_XFER_PROGRESS_MAGIC;
  msg.slot = (percent < 0) ? 0xffffffffu : (uint32_t)(percent > 100 ? 100 : percent);
  msg.bytes = (uint32_t)len;
  pthread_mutex_lock(&g_sock_w_mu);
  int rc = send_msg_locked(&msg, sizeof(msg), len > 0 ? label : NULL, len);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc == 0 ? 0 : -1;
}

int64_t vui_set_drag_ready(const char *name) {
  if (!g_window_open || g_sock_fd < 0) return -1;
  size_t len = name ? strlen(name) : 0;
  if (len > 512) len = 512;
  VuiFrameMsg msg;
  memset(&msg, 0, sizeof(msg));
  msg.magic = VUI_DRAG_READY_MAGIC;
  msg.bytes = (uint32_t)len;
  pthread_mutex_lock(&g_sock_w_mu);
  int rc = send_msg_locked(&msg, sizeof(msg), len > 0 ? name : NULL, len);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc == 0 ? 0 : -1;
}

int64_t vui_notify_drag_done(int64_t req_id, int64_t ok) {
  if (!g_window_open || g_sock_fd < 0) return -1;
  VuiFrameMsg msg;
  memset(&msg, 0, sizeof(msg));
  msg.magic = VUI_DRAG_DONE_MAGIC;
  msg.slot = (uint32_t)req_id;
  msg.width = ok ? 1u : 0u;
  pthread_mutex_lock(&g_sock_w_mu);
  int rc = send_msg_locked(&msg, sizeof(msg), NULL, 0);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc == 0 ? 0 : -1;
}

static int vui_ensure_stage_locked(void) {
  if (!g_fb_stage) {
    void *p = mmap(NULL, VUI_SHM_SLOT_BYTES, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return 0;
    g_fb_stage = (unsigned char *)p;
  }
  if (!g_fb_stage_valid && g_shm && g_last_present_bytes > 0 && g_last_present_bytes <= VUI_SHM_SLOT_BYTES) {
    memcpy(g_fb_stage,
           g_shm + ((size_t)(g_last_present_slot & 1u) * VUI_SHM_SLOT_BYTES),
           (size_t)g_last_present_bytes);
    g_fb_stage_valid = 1;
  }
  return 1;
}

int64_t vui_fb_write_row(int64_t fb_w, int64_t fb_h, int64_t rx, int64_t ry,
                         const unsigned char *row, int64_t n) {
  if (!g_window_open || !row || n <= 0) return 0;
  if (fb_w <= 0 || fb_h <= 0 || fb_w > 8192 || fb_h > 8192) return -1;
  if (rx < 0 || ry < 0 || ry >= fb_h || rx >= fb_w) return 0;
  uint64_t off = ((uint64_t)ry * (uint64_t)fb_w + (uint64_t)rx) * 4ull;
  uint64_t max_row = ((uint64_t)fb_w - (uint64_t)rx) * 4ull;
  uint64_t copy_n = (uint64_t)n;
  if (copy_n > max_row) copy_n = max_row;
  if (off + copy_n > VUI_SHM_SLOT_BYTES) return -1;
  pthread_mutex_lock(&g_shm_mu);
  if (!g_shm || !vui_ensure_stage_locked()) {
    pthread_mutex_unlock(&g_shm_mu);
    return 0;
  }
  memcpy(g_fb_stage + off, row, (size_t)copy_n);
  g_fb_stage_valid = 1;
  pthread_mutex_unlock(&g_shm_mu);
  return 0;
}

int64_t vui_fb_write_rows(int64_t fb_w, int64_t fb_h, int64_t ry,
                          const unsigned char *rows, int64_t n) {
  if (!g_window_open || !rows || n <= 0) return 0;
  if (fb_w <= 0 || fb_h <= 0 || fb_w > 8192 || fb_h > 8192) return -1;
  if (ry < 0 || ry >= fb_h) return 0;
  uint64_t off = (uint64_t)ry * (uint64_t)fb_w * 4ull;
  uint64_t max_rem = ((uint64_t)fb_h - (uint64_t)ry) * (uint64_t)fb_w * 4ull;
  uint64_t copy_n = (uint64_t)n;
  if (copy_n > max_rem) copy_n = max_rem;
  if (off + copy_n > VUI_SHM_SLOT_BYTES) return -1;
  pthread_mutex_lock(&g_shm_mu);
  if (!g_shm || !vui_ensure_stage_locked()) {
    pthread_mutex_unlock(&g_shm_mu);
    return 0;
  }
  memcpy(g_fb_stage + off, rows, (size_t)copy_n);
  g_fb_stage_valid = 1;
  pthread_mutex_unlock(&g_shm_mu);
  return 0;
}

int64_t vui_fb_write_rect(int64_t fb_w, int64_t fb_h, int64_t rx, int64_t ry,
                          int64_t rw, int64_t rh, const unsigned char *rect, int64_t n) {
  if (!g_window_open || !rect || n <= 0) return 0;
  if (fb_w <= 0 || fb_h <= 0 || fb_w > 8192 || fb_h > 8192) return -1;
  if (rx < 0 || ry < 0 || rw <= 0 || rh <= 0 || rx >= fb_w || ry >= fb_h) return 0;
  int64_t vis_w = (rx + rw <= fb_w) ? rw : (fb_w - rx);
  int64_t vis_h = (ry + rh <= fb_h) ? rh : (fb_h - ry);
  uint64_t src_row_bytes = (uint64_t)rw * 4ull;
  uint64_t copy_row_bytes = (uint64_t)vis_w * 4ull;
  uint64_t fb_stride = (uint64_t)fb_w * 4ull;
  if ((uint64_t)vis_h * src_row_bytes > (uint64_t)n) {
    vis_h = (int64_t)((uint64_t)n / src_row_bytes);
    if (vis_h <= 0) return 0;
  }
  uint64_t last_end = ((uint64_t)(ry + vis_h - 1) * fb_stride) + ((uint64_t)rx * 4ull) + copy_row_bytes;
  if (last_end > VUI_SHM_SLOT_BYTES) return -1;
  pthread_mutex_lock(&g_shm_mu);
  if (!g_shm || !vui_ensure_stage_locked()) {
    pthread_mutex_unlock(&g_shm_mu);
    return 0;
  }
  unsigned char *dst = g_fb_stage + ((uint64_t)ry * fb_stride) + ((uint64_t)rx * 4ull);
  const unsigned char *src = rect;
  for (int64_t r = 0; r < vis_h; r++) {
    memcpy(dst, src, (size_t)copy_row_bytes);
    dst += fb_stride;
    src += src_row_bytes;
  }
  g_fb_stage_valid = 1;
  pthread_mutex_unlock(&g_shm_mu);
  return 0;
}

int64_t vui_present_shm(int64_t width, int64_t height, int64_t is_bgra) {
  if (!g_window_open || g_sock_fd < 0) return -1;
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return -1;
  uint64_t need = (uint64_t)width * (uint64_t)height * 4ull;
  if (need > VUI_SHM_SLOT_BYTES) return -1;

  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  pthread_mutex_lock(&g_shm_mu);
  if (!g_shm) {
    pthread_mutex_unlock(&g_shm_mu);
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  uint32_t slot = (g_frame_seq++) & 1u;
  if (g_fb_stage && g_fb_stage_valid) {
    memcpy(g_shm + ((size_t)slot * VUI_SHM_SLOT_BYTES), g_fb_stage, (size_t)need);
  } else if (slot != (g_last_present_slot & 1u)) {
    memcpy(g_shm + ((size_t)slot * VUI_SHM_SLOT_BYTES),
           g_shm + ((size_t)(g_last_present_slot & 1u) * VUI_SHM_SLOT_BYTES),
           (size_t)need);
  }
  g_last_present_slot = slot;
  g_last_present_bytes = need;
  pthread_mutex_unlock(&g_shm_mu);

  VuiFrameMsg msg;
  msg.magic = VUI_FRAME_MAGIC;
  msg.width = (uint32_t)width;
  msg.height = (uint32_t)height;
  msg.is_bgra = is_bgra ? 1u : 0u;
  msg.slot = slot;
  msg.bytes = (uint32_t)need;
  int rc = send_msg_locked(&msg, sizeof(msg), NULL, 0);
  if (rc == 0) atomic_fetch_add_explicit(&g_sent_frames, 1, memory_order_relaxed);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc;
}

int64_t vui_present_iosurface(uint32_t iosurface_id, int64_t width, int64_t height) {
  if (!g_window_open || g_sock_fd < 0 || iosurface_id == 0) return -1;
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return -1;
  uint64_t need = (uint64_t)width * (uint64_t)height * 4ull;

  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  VuiFrameMsg msg;
  msg.magic = VUI_IOSURF_MAGIC;
  msg.width = (uint32_t)width;
  msg.height = (uint32_t)height;
  msg.is_bgra = 1u;
  msg.slot = iosurface_id;
  msg.bytes = (uint32_t)need;
  int rc = send_msg_locked(&msg, sizeof(msg), NULL, 0);
  if (rc == 0) atomic_fetch_add_explicit(&g_sent_frames, 1, memory_order_relaxed);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc;
}

int64_t vui_set_cursor_image(int64_t width, int64_t height, int64_t is_bgra,
                             int64_t hot_x, int64_t hot_y,
                             const unsigned char *pixels, int64_t n) {
  if (!g_window_open || g_sock_fd < 0 || !pixels || n <= 0) return 0;
  if (width <= 0 || height <= 0 || width > 256 || height > 256) return -1;
  uint64_t need = (uint64_t)width * (uint64_t)height * 4ull;
  if ((uint64_t)n < need) return -1;

  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  uint32_t hx = (hot_x >= 0 && hot_x < 65535) ? (uint32_t)hot_x : 0u;
  uint32_t hy = (hot_y >= 0 && hot_y < 65535) ? (uint32_t)hot_y : 0u;
  VuiFrameMsg msg;
  msg.magic = VUI_CURSOR_IMG_MAGIC;
  msg.width = (uint32_t)width;
  msg.height = (uint32_t)height;
  msg.is_bgra = is_bgra ? 1u : 0u;
  msg.slot = (hx << 16) | hy;
  msg.bytes = (uint32_t)need;
  int rc = send_msg_locked(&msg, sizeof(msg), pixels, (size_t)need);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc;
}

int64_t vui_set_cursor_pos(int64_t x, int64_t y, int64_t visible) {
  if (!g_window_open || g_sock_fd < 0) return 0;
  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  VuiFrameMsg msg;
  msg.magic = VUI_CURSOR_POS_MAGIC;
  msg.width = (uint32_t)(int32_t)x;
  msg.height = (uint32_t)(int32_t)y;
  msg.is_bgra = visible ? 1u : 0u;
  msg.slot = 0u;
  msg.bytes = 0u;
  int rc = send_msg_locked(&msg, sizeof(msg), NULL, 0);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc;
}

int64_t vui_present(const unsigned char *pixels, int64_t n,
                    int64_t width, int64_t height, int64_t is_bgra) {
  if (!g_window_open || g_sock_fd < 0 || !pixels) return -1;
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return -1;
  uint64_t need = (uint64_t)width * (uint64_t)height * 4ull;
  if (need > VUI_SHM_SLOT_BYTES || (uint64_t)n < need) return -1;

  pthread_mutex_lock(&g_sock_w_mu);
  if (!g_window_open || g_sock_fd < 0) {
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  pthread_mutex_lock(&g_shm_mu);
  if (!g_shm) {
    pthread_mutex_unlock(&g_shm_mu);
    pthread_mutex_unlock(&g_sock_w_mu);
    return -1;
  }
  uint32_t slot = (g_frame_seq++) & 1u;
  memcpy(g_shm + ((size_t)slot * VUI_SHM_SLOT_BYTES), pixels, (size_t)need);
  g_last_present_slot = slot;
  g_last_present_bytes = need;
  g_fb_stage_valid = 0;
  pthread_mutex_unlock(&g_shm_mu);

  VuiFrameMsg msg;
  msg.magic = VUI_FRAME_MAGIC;
  msg.width = (uint32_t)width;
  msg.height = (uint32_t)height;
  msg.is_bgra = is_bgra ? 1u : 0u;
  msg.slot = slot;
  msg.bytes = (uint32_t)need;
  int rc = send_msg_locked(&msg, sizeof(msg), NULL, 0);
  if (rc == 0) atomic_fetch_add_explicit(&g_sent_frames, 1, memory_order_relaxed);
  pthread_mutex_unlock(&g_sock_w_mu);
  return rc;
}

int64_t vui_stat(int64_t which) {
  if (which == 3) {
    return (int64_t)atomic_load_explicit(&g_sent_frames, memory_order_relaxed);
  }
  pthread_mutex_lock(&g_shm_mu);
  int64_t val = 0;
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    if (which == 0) val = (int64_t)atomic_load_explicit(&st->presents, memory_order_relaxed);
    else if (which == 1) val = (int64_t)atomic_load_explicit(&st->dropped_drawables, memory_order_relaxed);
    else if (which == 2) val = (int64_t)atomic_load_explicit(&st->coalesced_drops, memory_order_relaxed);
    else if (which == 4) val = (int64_t)atomic_load_explicit(&st->vblank_seq, memory_order_acquire);
    else if (which == 5) val = (int64_t)atomic_load_explicit(&st->display_hz, memory_order_acquire);
    else if (which == 6) val = (int64_t)atomic_load_explicit(&st->display_visible, memory_order_acquire);
  }
  pthread_mutex_unlock(&g_shm_mu);
  return val;
}

void vui_request_vblank_ack(void) {
  pthread_mutex_lock(&g_shm_mu);
  if (g_shm) {
    VuiShmStats *st = (VuiShmStats *)(void *)(g_shm + VUI_SHM_STATS_OFFSET);
    atomic_store_explicit(&st->vblank_want_ack, 1u, memory_order_release);
  }
  pthread_mutex_unlock(&g_shm_mu);
}

int64_t vui_wait_events(int64_t timeout_ms) {
  if (!g_window_open || g_sock_fd < 0) return -1;
  struct pollfd pfd;
  pfd.fd = g_sock_fd;
  pfd.events = POLLIN;
  pfd.revents = 0;
  int t = (timeout_ms < 0) ? -1 : (int)timeout_ms;
  int rc = poll(&pfd, 1, t);
  if (rc > 0) return 1;
  if (rc == 0) return 0;
  if (errno == EINTR) return 0;
  return -1;
}

int64_t vui_poll(void) {
  if (!g_window_open || g_sock_fd < 0) return 0;

  while (1) {
    if (g_reading_path) {
      ssize_t r = read(g_sock_fd, g_pending_path + g_pending_path_got,
                       g_pending_path_need - g_pending_path_got);
      if (r > 0) {
        g_pending_path_got += (size_t)r;
        if (g_pending_path_got == g_pending_path_need) {
          push_ev_with_path(g_pending_ev, g_pending_path, (int32_t)g_pending_path_need);
          g_reading_path = 0;
          g_pending_path_need = 0;
          g_pending_path_got = 0;
        }
      } else if (r == 0) {
        g_window_open = 0;
        return 0;
      } else if (errno == EINTR) {
        continue;
      } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
        break;
      } else {
        g_window_open = 0;
        return 0;
      }
      continue;
    }

    ssize_t r = read(g_sock_fd, g_ev_buf + g_ev_buf_len, sizeof(vui_event) - g_ev_buf_len);
    if (r > 0) {
      g_ev_buf_len += (size_t)r;
      if (g_ev_buf_len == sizeof(vui_event)) {
        vui_event ev;
        memcpy(&ev, g_ev_buf, sizeof(ev));
        g_ev_buf_len = 0;
        if (ev.kind == VUI_EV_CLOSED) {
          g_window_open = 0;
          return 0;
        }
        if (ev.kind == VUI_EV_MENU && ev.value > 0 && ev.value < VUI_PATH_MAX) {
          g_pending_ev = ev;
          g_pending_path_need = (size_t)ev.value;
          g_pending_path_got = 0;
          g_reading_path = 1;
        } else {
          push_ev_with_path(ev, NULL, 0);
        }
      }
    } else if (r == 0) {
      g_window_open = 0;
      return 0;
    } else if (errno == EINTR) {
      continue;
    } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
      break;
    } else {
      g_window_open = 0;
      return 0;
    }
  }
  return g_window_open ? 1 : 0;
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

vui_bytes vui_get_clipboard_files(void) {
  vui_bytes out = {NULL, 0};
  @autoreleasepool {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSDictionary *opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    NSArray *urls = [pb readObjectsForClasses:@[[NSURL class]] options:opts];
    if (!urls || urls.count == 0) return out;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (id obj in urls) {
      if (![obj isKindOfClass:[NSURL class]]) continue;
      NSURL *u = (NSURL *)obj;
      if (!u.isFileURL || u.path.length == 0) continue;
      BOOL isDir = NO;
      if ([fm fileExistsAtPath:u.path isDirectory:&isDir] && !isDir) {
        [paths addObject:u.path];
      }
    }
    if (paths.count == 0) return out;
    NSString *joined = [paths componentsJoinedByString:@"\n"];
    NSData *data = [joined dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) return out;
    int64_t n = (int64_t)data.length;
    if (n > 1024 * 1024) n = 1024 * 1024;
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

int64_t vui_set_clipboard_files(const unsigned char *paths, int64_t n) {
  if (!paths || n <= 0) return -1;
  @autoreleasepool {
    NSString *str = [[NSString alloc] initWithBytes:paths length:(NSUInteger)n encoding:NSUTF8StringEncoding];
    if (!str) return -1;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *line in [str componentsSeparatedByString:@"\n"]) {
      NSString *p = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      if (p.length == 0) continue;
      BOOL isDir = NO;
      if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) {
        NSURL *u = [NSURL fileURLWithPath:p];
        if (u) [urls addObject:u];
      }
    }
    if (urls.count == 0) return -1;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb writeObjects:urls];
    return (int64_t)[pb changeCount];
  }
}

int64_t vui_open_url(const char *url) {
  if (!url || !url[0]) return -1;
  @autoreleasepool {
    NSString *s = [NSString stringWithUTF8String:url];
    if (!s) return -1;
    NSURL *u = nil;
    if (strstr(url, "://") != NULL) {
      u = [NSURL URLWithString:s];
    } else {
      char resolved[PATH_MAX];
      NSString *pathStr = nil;
      if (realpath(url, resolved) != NULL) {
        pathStr = [NSString stringWithUTF8String:resolved];
      } else if (url[0] == '/') {
        pathStr = s;
      } else {
        NSString *cwd = [[NSFileManager defaultManager] currentDirectoryPath];
        pathStr = [cwd stringByAppendingPathComponent:s];
      }
      if (pathStr) u = [NSURL fileURLWithPath:pathStr];
    }
    if (!u) return -1;
    BOOL ok = [[NSWorkspace sharedWorkspace] openURL:u];
    return ok ? 0 : -1;
  }
}

#define VUI_AUDIO_RING_BYTES 131072u /* 128 KiB (~682 ms at 48 kHz S16LE stereo) */
#define VUI_AUDIO_RING_MASK (VUI_AUDIO_RING_BYTES - 1u)
#define VUI_AUDIO_PREROLL_MIN_BYTES 18432u /* 96 ms default jitter cushion (absorbs boot/shader bursts) */
#define VUI_AUDIO_PREROLL_STEP_BYTES 6144u /* +32 ms adaptive cushion per underrun */
#define VUI_AUDIO_PREROLL_MAX_BYTES 38400u /* 200 ms max cushion under heavy multi-VM load */
#define VUI_AUDIO_MAX_BUF_BYTES 76800u /* 400 ms overflow cap */
#define VUI_AUDIO_TRIM_TARGET_BYTES 34560u /* 180 ms post-trim target on long-term clock drift */
#define VUI_AUDIO_FADE_FRAMES 32u /* ~0.67 ms anti-click ramp at 48 kHz */

static pthread_mutex_t g_au_mu = PTHREAD_MUTEX_INITIALIZER;
static AudioUnit g_au = NULL;
static uint8_t g_au_ring[VUI_AUDIO_RING_BYTES];
static uint32_t g_au_r = 0;
static uint32_t g_au_w = 0;
static uint32_t g_au_count = 0;
static uint32_t g_au_frame_bytes = 4;
static uint32_t g_au_preroll_bytes = VUI_AUDIO_PREROLL_MIN_BYTES;
static int g_au_primed = 0;
static int g_au_idle_ticks = 0;
static uint32_t g_au_prev_count = 0;
static int g_au_was_silent = 1;
static int64_t g_au_underruns = 0;
static int64_t g_au_drops = 0;

static void vui_au_fade_s16(uint8_t *buf, uint32_t frames, uint32_t channels, int fade_in) {
  if (!buf || frames == 0 || (channels != 1 && channels != 2)) return;
  int16_t *samples = (int16_t *)buf;
  for (uint32_t i = 0; i < frames; i++) {
    int32_t num = fade_in ? (int32_t)i : (int32_t)(frames - 1u - i);
    for (uint32_t c = 0; c < channels; c++) {
      int32_t v = samples[i * channels + c];
      samples[i * channels + c] = (int16_t)((v * num) / (int32_t)frames);
    }
  }
}

static OSStatus vui_au_render_cb(void *inRefCon,
                                 AudioUnitRenderActionFlags *ioActionFlags,
                                 const AudioTimeStamp *inTimeStamp,
                                 UInt32 inBusNumber,
                                 UInt32 inNumberFrames,
                                 AudioBufferList *ioData) {
  (void)inRefCon;
  (void)inTimeStamp;
  (void)inBusNumber;
  if (!ioData || ioData->mNumberBuffers == 0) return noErr;
  uint8_t *dst = (uint8_t *)ioData->mBuffers[0].mData;
  uint32_t fb = g_au_frame_bytes ? g_au_frame_bytes : 4u;
  uint32_t channels = fb / 2u;
  uint32_t need = inNumberFrames * fb;
  if (need > ioData->mBuffers[0].mDataByteSize) {
    need = ioData->mBuffers[0].mDataByteSize;
  }
  if (!dst || need == 0) return noErr;

  pthread_mutex_lock(&g_au_mu);
  if (!g_au_primed && g_au_count > 0) {
    if (g_au_count >= g_au_preroll_bytes) {
      g_au_primed = 1;
      g_au_idle_ticks = 0;
    } else if (g_au_count == g_au_prev_count) {
      // Producer stopped writing (short chime / end-of-stream tail): flush after 6 idle callbacks
      // (~32-64 ms) so brief boot/shader-compile scheduling pauses never prime an almost-empty ring.
      if (++g_au_idle_ticks >= 6) {
        g_au_primed = 1;
        g_au_idle_ticks = 0;
      }
    } else {
      // Producer is actively streaming in: wait for adaptive pre-roll cushion.
      g_au_idle_ticks = 0;
    }
    g_au_prev_count = g_au_count;
  } else if (g_au_count == 0) {
    g_au_idle_ticks = 0;
    g_au_prev_count = 0;
  }
  uint32_t take = 0;
  int do_fade_in = 0;
  int hit_empty = 0;
  if (g_au_primed && g_au_count > 0) {
    take = (g_au_count < need) ? g_au_count : need;
    take -= (take % fb);
    uint32_t first = VUI_AUDIO_RING_BYTES - g_au_r;
    if (first > take) first = take;
    memcpy(dst, g_au_ring + g_au_r, first);
    if (take > first) {
      memcpy(dst + first, g_au_ring, take - first);
    }
    g_au_r = (g_au_r + take) & VUI_AUDIO_RING_MASK;
    g_au_count -= take;
    do_fade_in = g_au_was_silent;
    g_au_was_silent = 0;
    if (g_au_count == 0) {
      g_au_primed = 0;
      g_au_idle_ticks = 0;
      g_au_prev_count = 0;
      if (take < need) {
        g_au_underruns++;
        if (g_au_preroll_bytes + VUI_AUDIO_PREROLL_STEP_BYTES <= VUI_AUDIO_PREROLL_MAX_BYTES) {
          g_au_preroll_bytes += VUI_AUDIO_PREROLL_STEP_BYTES;
        }
        g_au_was_silent = 1;
        hit_empty = 1;
      }
    }
  } else {
    g_au_was_silent = 1;
  }
  pthread_mutex_unlock(&g_au_mu);

  if (take == 0) {
    memset(dst, 0, need);
    if (ioActionFlags) *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
  } else {
    uint32_t take_frames = take / fb;
    if (do_fade_in && take_frames > 1) {
      uint32_t rf = (take_frames < VUI_AUDIO_FADE_FRAMES) ? take_frames : VUI_AUDIO_FADE_FRAMES;
      vui_au_fade_s16(dst, rf, channels, 1);
    }
    if (hit_empty && take_frames > 1) {
      uint32_t rf = (take_frames < VUI_AUDIO_FADE_FRAMES) ? take_frames : VUI_AUDIO_FADE_FRAMES;
      vui_au_fade_s16(dst + (take_frames - rf) * fb, rf, channels, 0);
    }
    if (take < need) {
      memset(dst + take, 0, need - take);
    }
  }
  ioData->mBuffers[0].mDataByteSize = need;
  return noErr;
}

int64_t vui_audio_stat(int64_t which) {
  int64_t val = 0;
  pthread_mutex_lock(&g_au_mu);
  if (which == 0) val = (int64_t)g_au_count;
  else if (which == 1) val = g_au_underruns;
  else if (which == 2) val = g_au_drops;
  pthread_mutex_unlock(&g_au_mu);
  return val;
}

void vui_audio_close(void) {
  AudioUnit au = NULL;
  pthread_mutex_lock(&g_au_mu);
  au = g_au;
  g_au = NULL;
  g_au_r = 0;
  g_au_w = 0;
  g_au_count = 0;
  g_au_preroll_bytes = VUI_AUDIO_PREROLL_MIN_BYTES;
  g_au_primed = 0;
  g_au_idle_ticks = 0;
  g_au_prev_count = 0;
  g_au_was_silent = 1;
  g_au_underruns = 0;
  g_au_drops = 0;
  pthread_mutex_unlock(&g_au_mu);
  if (au) {
    AudioOutputUnitStop(au);
    AudioUnitUninitialize(au);
    AudioComponentInstanceDispose(au);
  }
}

int64_t vui_audio_open(int64_t sample_rate, int64_t channels) {
  if (sample_rate < 8000 || sample_rate > 192000 || (channels != 1 && channels != 2)) {
    return -1;
  }
  vui_audio_close();

  AudioComponentDescription desc;
  memset(&desc, 0, sizeof(desc));
  desc.componentType = kAudioUnitType_Output;
  desc.componentSubType = kAudioUnitSubType_DefaultOutput;
  desc.componentManufacturer = kAudioUnitManufacturer_Apple;

  AudioComponent comp = AudioComponentFindNext(NULL, &desc);
  if (!comp) return -1;

  AudioUnit au = NULL;
  if (AudioComponentInstanceNew(comp, &au) != noErr || !au) return -1;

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

  if (AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat,
                           kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)) != noErr) {
    AudioComponentInstanceDispose(au);
    return -1;
  }

  AURenderCallbackStruct cb;
  cb.inputProc = vui_au_render_cb;
  cb.inputProcRefCon = NULL;
  if (AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback,
                           kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr) {
    AudioComponentInstanceDispose(au);
    return -1;
  }

  if (AudioUnitInitialize(au) != noErr) {
    AudioComponentInstanceDispose(au);
    return -1;
  }

  pthread_mutex_lock(&g_au_mu);
  g_au = au;
  g_au_r = 0;
  g_au_w = 0;
  g_au_count = 0;
  g_au_frame_bytes = fmt.mBytesPerFrame;
  g_au_primed = 0;
  pthread_mutex_unlock(&g_au_mu);

  if (AudioOutputUnitStart(au) != noErr) {
    vui_audio_close();
    return -1;
  }
  return 0;
}

int64_t vui_audio_write(const unsigned char *pcm, int64_t n) {
  if (!pcm || n <= 0) return 0;
  pthread_mutex_lock(&g_au_mu);
  if (!g_au) {
    pthread_mutex_unlock(&g_au_mu);
    return -1;
  }
  uint32_t fb = g_au_frame_bytes ? g_au_frame_bytes : 4u;
  uint32_t len = (n > (int64_t)VUI_AUDIO_RING_BYTES) ? VUI_AUDIO_RING_BYTES : (uint32_t)n;
  len -= (len % fb);
  if (len == 0) {
    pthread_mutex_unlock(&g_au_mu);
    return 0;
  }
  // Cap buffered backlog at ~320 ms; if long-term crystal drift ever fills it, trim cleanly to 128 ms.
  uint32_t max_buf = VUI_AUDIO_MAX_BUF_BYTES;
  if (max_buf > VUI_AUDIO_RING_BYTES) max_buf = VUI_AUDIO_RING_BYTES;
  if (g_au_count + len > max_buf) {
    uint32_t target = VUI_AUDIO_TRIM_TARGET_BYTES;
    if (target + len > max_buf) target = (max_buf > len) ? (max_buf - len) : 0u;
    uint32_t drop = (g_au_count > target) ? (g_au_count - target) : 0u;
    drop += (fb - (drop % fb)) % fb;
    if (drop > g_au_count) drop = g_au_count;
    g_au_r = (g_au_r + drop) & VUI_AUDIO_RING_MASK;
    g_au_count -= drop;
    g_au_was_silent = 1; // apply smooth anti-click ramp after drift trim
    g_au_drops++;
  }
  uint32_t first = VUI_AUDIO_RING_BYTES - g_au_w;
  if (first > len) first = len;
  memcpy(g_au_ring + g_au_w, pcm, first);
  if (len > first) {
    memcpy(g_au_ring, pcm + first, len - first);
  }
  g_au_w = (g_au_w + len) & VUI_AUDIO_RING_MASK;
  g_au_count += len;
  pthread_mutex_unlock(&g_au_mu);
  return 0;
}

void vui_close(void) {
  @autoreleasepool {
    if (g_vm_activity) {
      [[NSProcessInfo processInfo] endActivity:g_vm_activity];
      g_vm_activity = nil;
    }
  }
  vui_audio_close();
  g_window_open = 0;
  if (g_sock_fd >= 0) {
    close(g_sock_fd);
    g_sock_fd = -1;
  }
  if (g_child_pid > 0) {
    int status = 0;
    int reaped = 0;
    for (int i = 0; i < 50; i++) {
      pid_t r = waitpid(g_child_pid, &status, WNOHANG);
      if (r == g_child_pid || r < 0) {
        reaped = 1;
        break;
      }
      usleep(10000);
    }
    if (!reaped) {
      kill(g_child_pid, SIGTERM);
      waitpid(g_child_pid, &status, 0);
    }
    g_child_pid = -1;
  }
  pthread_mutex_lock(&g_shm_mu);
  if (g_shm) {
    munmap(g_shm, VUI_SHM_TOTAL_BYTES);
    g_shm = NULL;
  }
  if (g_fb_stage) {
    munmap(g_fb_stage, VUI_SHM_SLOT_BYTES);
    g_fb_stage = NULL;
  }
  g_fb_stage_valid = 0;
  g_last_present_slot = 0;
  g_last_present_bytes = 0;
  pthread_mutex_unlock(&g_shm_mu);
  if (g_shm_name[0]) {
    shm_unlink(g_shm_name);
    g_shm_name[0] = '\0';
  }
  if (g_clip_buf) {
    free(g_clip_buf);
    g_clip_buf = NULL;
    g_clip_cap = 0;
  }
}
