// Confined file access for guest shares (ADR 0020): every path is resolved relative to a
// held root directory descriptor, with O_NOFOLLOW_ANY on the parent and no following of
// a link at the final name, so neither a symbolic link already in the shared folder nor
// one swapped in by a racing guest rename can lead outside it. Flat calls only; all
// policy (which operations a share allows) stays in Xo.
#include "visor_hv.h"

#include <sys/clonefile.h>
#include <errno.h>
#include <fcntl.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef O_NOFOLLOW_ANY
#error "O_NOFOLLOW_ANY (macOS 11+) is required"
#endif

static __thread int tls_cfs_errno = 0;
static __thread unsigned char *tls_cfs_buf = NULL;
static __thread size_t tls_cfs_cap = 0;

int64_t vhv_cfs_errno(void) { return tls_cfs_errno; }

static int fail(int e) {
  tls_cfs_errno = e;
  return -1;
}

static unsigned char *cfs_buf(size_t need) {
  if (need > tls_cfs_cap) {
    size_t cap = tls_cfs_cap ? tls_cfs_cap : 65536;
    while (cap < need) cap *= 2;
    unsigned char *p = realloc(tls_cfs_buf, cap);
    if (!p) return NULL;
    tls_cfs_buf = p;
    tls_cfs_cap = cap;
  }
  return tls_cfs_buf;
}

// A relative path with no empty, "." or ".." component and no leading '/'. "." alone
// names the root. Xo sanitizes first; this is the second wall.
static int rel_ok(const char *rel) {
  if (!rel || rel[0] == 0 || rel[0] == '/') return 0;
  if (strcmp(rel, ".") == 0) return 1;
  const char *p = rel;
  while (*p) {
    const char *slash = strchr(p, '/');
    size_t n = slash ? (size_t)(slash - p) : strlen(p);
    if (n == 0) return 0;
    if (n == 1 && p[0] == '.') return 0;
    if (n == 2 && p[0] == '.' && p[1] == '.') return 0;
    if (!slash) break;
    p = slash + 1;
  }
  return 1;
}

// Opens the parent folder of rel (refusing a link anywhere on the way) and copies the last
// component to namebuf. Returns a descriptor, or -1. For a single-component rel that is
// the root descriptor itself; release it with put_parent, which leaves the root open.
static int open_parent(int root, const char *rel, char *namebuf, size_t namecap) {
  if (!rel_ok(rel) || strcmp(rel, ".") == 0) return fail(EINVAL);
  const char *slash = strrchr(rel, '/');
  if (!slash) {
    if (strlen(rel) >= namecap) return fail(ENAMETOOLONG);
    strcpy(namebuf, rel);
    return root;
  }
  size_t plen = (size_t)(slash - rel);
  if (strlen(slash + 1) >= namecap || plen >= 4096) return fail(ENAMETOOLONG);
  char parent[4096];
  memcpy(parent, rel, plen);
  parent[plen] = 0;
  strcpy(namebuf, slash + 1);
  int fd = openat(root, parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
  return fd < 0 ? fail(errno) : fd;
}

static void put_parent(int root, int pfd) {
  if (pfd >= 0 && pfd != root) close(pfd);
}

int64_t vhv_cfs_open_root(const char *path) {
  int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  return fd < 0 ? fail(errno) : fd;
}

int64_t vhv_cfs_close(int64_t fd) {
  if (fd < 0) return 0;
  return close((int)fd) == 0 ? 0 : fail(errno);
}

// flags: 1 read-write, 2 create, 4 exclusive, 8 truncate, 16 directory (read-only).
int64_t vhv_cfs_open(int64_t root, const char *rel, int64_t flags) {
  if (strcmp(rel, ".") == 0) {
    if (!(flags & 16)) return fail(EISDIR);
    int d = openat((int)root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    return d < 0 ? fail(errno) : d;
  }
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  // O_NONBLOCK: opening a FIFO without a writer would block the caller (a vCPU thread)
  // before the regular-file check below; it changes nothing for regular files.
  int of = O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK;
  if (flags & 16) {
    of |= O_RDONLY | O_DIRECTORY;
  } else {
    of |= (flags & 1) ? O_RDWR : O_RDONLY;
    if (flags & 2) of |= O_CREAT;
    if (flags & 4) of |= O_EXCL;
    if (flags & 8) of |= O_TRUNC;
  }
  int fd = openat(pfd, name, of, 0666);
  int e = errno;
  put_parent((int)root, pfd);
  if (fd < 0) return fail(e == ELOOP ? ELOOP : e);
  if (!(flags & 16)) {
    // A FIFO or device would block or reach outside the share; only regular files.
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
      close(fd);
      return fail(EACCES);
    }
  }
  return fd;
}

static void put_i64(unsigned char *b, int64_t v) { memcpy(b, &v, 8); }

static int64_t kind_of(mode_t m) {
  if (S_ISREG(m)) return 1;
  if (S_ISDIR(m)) return 2;
  if (S_ISLNK(m)) return 3;
  return 4;
}

// 40 bytes: kind (1 file, 2 dir, 3 link, 4 other), mode bits, size, mtime sec, mtime nsec.
// n == 0 on error (vhv_cfs_errno).
vhv_bytes vhv_cfs_stat(int64_t root, const char *rel) {
  vhv_bytes out = {NULL, 0};
  struct stat st;
  int rc;
  if (strcmp(rel, ".") == 0) {
    rc = fstat((int)root, &st);
  } else {
    char name[1024];
    int pfd = open_parent((int)root, rel, name, sizeof(name));
    if (pfd < 0) return out;
    rc = fstatat(pfd, name, &st, AT_SYMLINK_NOFOLLOW);
    int e = errno;
    put_parent((int)root, pfd);
    errno = e;
  }
  if (rc != 0) { fail(errno); return out; }
  unsigned char *b = cfs_buf(40);
  if (!b) { fail(ENOMEM); return out; }
  put_i64(b, kind_of(st.st_mode));
  put_i64(b + 8, (int64_t)(st.st_mode & 07777));
  put_i64(b + 16, (int64_t)st.st_size);
  put_i64(b + 24, (int64_t)st.st_mtimespec.tv_sec);
  put_i64(b + 32, (int64_t)st.st_mtimespec.tv_nsec);
  out.p = b;
  out.n = 40;
  return out;
}

// Records of [kind:1][mode:2 LE][size:8][mtime:8][namelen:2 LE][name], "." and ".."
// left out. Each entry is lstat'ed through the directory descriptor (no link followed).
vhv_bytes vhv_cfs_readdir(int64_t root, const char *rel) {
  vhv_bytes out = {NULL, 0};
  int dfd = (int)vhv_cfs_open(root, rel, 16);
  if (dfd < 0) return out;
  int walk_fd = dup(dfd);
  if (walk_fd < 0) { close(dfd); fail(errno); return out; }
  DIR *d = fdopendir(walk_fd);
  if (!d) { close(walk_fd); close(dfd); fail(errno); return out; }
  size_t len = 0;
  struct dirent *ent;
  unsigned char *b = cfs_buf(4096);
  if (!b) { closedir(d); close(dfd); fail(ENOMEM); return out; }
  while ((ent = readdir(d)) != NULL) {
    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
    size_t nl = strlen(ent->d_name);
    if (nl > 65535) continue;
    struct stat st;
    if (fstatat(dfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;
    size_t rec = 1 + 2 + 8 + 8 + 2 + nl;
    b = cfs_buf(len + rec);
    if (!b) { closedir(d); close(dfd); fail(ENOMEM); return out; }
    unsigned char *r = b + len;
    r[0] = (unsigned char)kind_of(st.st_mode);
    uint16_t m = (uint16_t)(st.st_mode & 07777);
    memcpy(r + 1, &m, 2);
    int64_t sz = (int64_t)st.st_size, mt = (int64_t)st.st_mtimespec.tv_sec;
    memcpy(r + 3, &sz, 8);
    memcpy(r + 11, &mt, 8);
    uint16_t n16 = (uint16_t)nl;
    memcpy(r + 19, &n16, 2);
    memcpy(r + 21, ent->d_name, nl);
    len += rec;
  }
  closedir(d);
  close(dfd);
  tls_cfs_errno = 0;
  out.p = len ? tls_cfs_buf : (const void *)"";
  out.n = (int64_t)len;
  return out;
}

int64_t vhv_cfs_mkdir(int64_t root, const char *rel, int64_t mode) {
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  int rc = mkdirat(pfd, name, (mode_t)(mode & 07777));
  int e = errno;
  put_parent((int)root, pfd);
  return rc == 0 ? 0 : fail(e);
}

// Removes a file, link or empty folder; a link is removed, never what it points at.
int64_t vhv_cfs_remove(int64_t root, const char *rel) {
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  struct stat st;
  int rc = fstatat(pfd, name, &st, AT_SYMLINK_NOFOLLOW);
  if (rc == 0) rc = unlinkat(pfd, name, S_ISDIR(st.st_mode) ? AT_REMOVEDIR : 0);
  int e = errno;
  put_parent((int)root, pfd);
  return rc == 0 ? 0 : fail(e);
}

int64_t vhv_cfs_rename(int64_t root, const char *old_rel, const char *new_rel, int64_t flags) {
  char on[1024], nn[1024];
  int op = open_parent((int)root, old_rel, on, sizeof(on));
  if (op < 0) return -1;
  int np = open_parent((int)root, new_rel, nn, sizeof(nn));
  if (np < 0) { put_parent((int)root, op); return -1; }
  int rc = flags == 0 ? renameat(op, on, np, nn)
                      : renameatx_np(op, on, np, nn, flags == 2 ? RENAME_SWAP : RENAME_EXCL);
  int e = errno;
  put_parent((int)root, op);
  put_parent((int)root, np);
  return rc == 0 ? 0 : fail(e);
}

// A copy-on-write clone of rel (a file or a whole folder) at the host path dst, which must
// not exist. APFS takes it in one step, so a guest writing meanwhile cannot swap a link in
// halfway; links inside are cloned as links, and rel itself is never followed.
int64_t vhv_cfs_clone(int64_t root, const char *rel, const char *dst) {
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  int rc = clonefileat(pfd, name, AT_FDCWD, dst, CLONE_NOFOLLOW);
  int e = errno;
  put_parent((int)root, pfd);
  return rc == 0 ? 0 : fail(e);
}

// The link's target text; n == 0 with errno EINVAL when rel is not a link.
vhv_bytes vhv_cfs_readlink(int64_t root, const char *rel) {
  vhv_bytes out = {NULL, 0};
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return out;
  unsigned char *b = cfs_buf(4096);
  if (!b) { put_parent((int)root, pfd); fail(ENOMEM); return out; }
  ssize_t n = readlinkat(pfd, name, (char *)b, 4096);
  int e = errno;
  put_parent((int)root, pfd);
  if (n < 0) { fail(e); return out; }
  tls_cfs_errno = 0;
  out.p = b;
  out.n = (int64_t)n;
  return out;
}

// Creates a link with the given target text. The host never follows it (every other call
// here refuses links), so the target only means something inside the guest.
int64_t vhv_cfs_symlink(int64_t root, const char *target, const char *rel) {
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  int rc = symlinkat(target, pfd, name);
  int e = errno;
  put_parent((int)root, pfd);
  return rc == 0 ? 0 : fail(e);
}

int64_t vhv_cfs_chmod(int64_t root, const char *rel, int64_t mode) {
  char name[1024];
  int pfd = open_parent((int)root, rel, name, sizeof(name));
  if (pfd < 0) return -1;
  int rc = fchmodat(pfd, name, (mode_t)(mode & 07777), AT_SYMLINK_NOFOLLOW);
  int e = errno;
  put_parent((int)root, pfd);
  return rc == 0 ? 0 : fail(e);
}
