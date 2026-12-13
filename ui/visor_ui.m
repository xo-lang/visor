#import "visor_ui.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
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
#define VUI_TITLE_MAGIC 0x56554954u /* 'VUIT' */
#define VUI_SHM_SLOT_BYTES (32u * 1024u * 1024u)
#define VUI_SHM_TOTAL_BYTES (2u * VUI_SHM_SLOT_BYTES)
#define VUI_EV_MENU 7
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
static pid_t g_child_pid = -1;
static unsigned char *g_shm = NULL;
static char g_shm_name[64] = {0};
static uint32_t g_frame_seq = 0;
static uint32_t g_shm_seq = 0;
static int g_window_open = 0;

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

  char *argv[] = {
    helper,
    "--fd", fd_str,
    "--shm", g_shm_name,
    "--title", (char *)t,
    "--width", w_str,
    "--height", h_str,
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
  const unsigned char *p = (const unsigned char *)&msg;
  size_t left = sizeof(msg);
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) { p += w; left -= (size_t)w; }
    else if (w < 0 && errno == EINTR) { continue; }
    else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) { usleep(500); }
    else { return -1; }
  }
  p = (const unsigned char *)title;
  left = tlen;
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) { p += w; left -= (size_t)w; }
    else if (w < 0 && errno == EINTR) { continue; }
    else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) { usleep(500); }
    else { return -1; }
  }
  return 0;
}

int64_t vui_present(const unsigned char *pixels, int64_t n,
                    int64_t width, int64_t height, int64_t is_bgra) {
  if (!g_window_open || g_sock_fd < 0 || !g_shm || !pixels) return -1;
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return -1;
  uint64_t need = (uint64_t)width * (uint64_t)height * 4ull;
  if (need > VUI_SHM_SLOT_BYTES || (uint64_t)n < need) return -1;

  uint32_t slot = g_frame_seq & 1u;
  g_frame_seq++;
  memcpy(g_shm + ((size_t)slot * VUI_SHM_SLOT_BYTES), pixels, (size_t)need);

  VuiFrameMsg msg;
  msg.magic = VUI_FRAME_MAGIC;
  msg.width = (uint32_t)width;
  msg.height = (uint32_t)height;
  msg.is_bgra = is_bgra ? 1u : 0u;
  msg.slot = slot;
  msg.bytes = (uint32_t)need;

  const unsigned char *p = (const unsigned char *)&msg;
  size_t left = sizeof(msg);
  while (left > 0) {
    ssize_t w = write(g_sock_fd, p, left);
    if (w > 0) {
      p += w;
      left -= (size_t)w;
    } else if (w < 0 && errno == EINTR) {
      continue;
    } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      // Helper is momentarily busy presenting a previous frame; skip if nothing sent yet.
      if (left == sizeof(msg)) return 0;
      usleep(500);
    } else {
      g_window_open = 0;
      return -1;
    }
  }
  return 0;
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

int64_t vui_open_url(const char *url) {
  if (!url) return -1;
  @autoreleasepool {
    NSString *s = [NSString stringWithUTF8String:url];
    if (!s) return -1;
    NSURL *u = (url[0] == '/') ? [NSURL fileURLWithPath:s] : [NSURL URLWithString:s];
    if (!u) return -1;
    BOOL ok = [[NSWorkspace sharedWorkspace] openURL:u];
    return ok ? 0 : -1;
  }
}

#define VUI_AQ_BUFS 24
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
  if (g_shm) {
    munmap(g_shm, VUI_SHM_TOTAL_BYTES);
    g_shm = NULL;
  }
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
