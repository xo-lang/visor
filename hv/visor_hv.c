#include "visor_hv.h"

#include <Hypervisor/Hypervisor.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <os/object.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define MAX_MEM_REGIONS 64
#define MAX_SHM_MAPS 4096
#define MAX_VCPUS 64

// macOS LaunchServices launches .app bundles with RLIMIT_NOFILE=256, which Neptune (shared D3D11
// SHM textures + event pipes/kqueues), virtio-fs, and NAT sockets exhaust quickly. Raise the soft
// limit at library load time so both GUI and CLI sessions have ample file descriptors.
__attribute__((constructor))
static void vhv_raise_nofile_limit(void) {
  (void)setpriority(PRIO_DARWIN_PROCESS, 0, 0);
  struct rlimit rl;
  if (getrlimit(RLIMIT_NOFILE, &rl) != 0) return;
  rlim_t target = 65536;
  int max_per_proc = 0;
  size_t sz = sizeof(max_per_proc);
  if (sysctlbyname("kern.maxfilesperproc", &max_per_proc, &sz, NULL, 0) == 0 && max_per_proc > 0) {
    if ((rlim_t)max_per_proc < target) target = (rlim_t)max_per_proc;
  }
  if (rl.rlim_max != RLIM_INFINITY && rl.rlim_max < target) {
    target = rl.rlim_max;
  }
  if (rl.rlim_cur < target) {
    rl.rlim_cur = target;
    if (setrlimit(RLIMIT_NOFILE, &rl) != 0 && target > 10240) {
      rl.rlim_cur = 10240;
      (void)setrlimit(RLIMIT_NOFILE, &rl);
    }
  }
}

typedef struct {
  int used;
  void *host;
  uint64_t ipa;
  uint64_t size;
  uint32_t flags;
} mem_region;

typedef struct {
  int used;
  void *host;
  uint64_t ipa;
  uint64_t size;
} shm_map_entry;

typedef enum {
  VCPU_OP_NONE = 0,
  VCPU_OP_RUN,
  VCPU_OP_GET_REG,
  VCPU_OP_SET_REG,
  VCPU_OP_GET_SIMD_REG,
  VCPU_OP_SET_SIMD_REG,
  VCPU_OP_GET_SYS_REG,
  VCPU_OP_SET_SYS_REG,
  VCPU_OP_SET_VTIMER_MASK,
  VCPU_OP_GET_VTIMER_OFFSET,
  VCPU_OP_SET_VTIMER_OFFSET,
  VCPU_OP_GET_ICC_REG,
  VCPU_OP_SET_ICC_REG,
  VCPU_OP_GET_REDIST_BASE,
  VCPU_OP_STEP,
  VCPU_OP_DESTROY
} vcpu_op_kind;

typedef struct {
  int used;
  int pinned;
  hv_vcpu_t vcpu;
  hv_vcpu_exit_t *exit;
  // Pinned-thread RPC mailbox (used when pinned == 1).
  pthread_t thread;
  pthread_mutex_t mu;
  pthread_cond_t req_cv;
  pthread_cond_t rsp_cv;
  int init_done;
  int shutting_down;
  hv_return_t init_rc;
  vcpu_op_kind op;
  uint32_t arg_reg;
  uint64_t arg_val;
  uint64_t arg_val2;
  uint32_t step_set_pc;
  uint64_t step_next_pc;
  uint32_t step_wr_reg;
  uint64_t step_wr_val;
  int step_unmask_vtimer;
  uint64_t rsp_val;
  uint64_t rsp_val2;
  hv_return_t rsp_rc;
  vhv_exit rsp_exit;
  vhv_step_out rsp_step;
} vcpu_slot;

static void *g_gic_state_buf = NULL;
static size_t g_gic_state_cap = 0;

static mem_region g_mem[MAX_MEM_REGIONS];
static shm_map_entry g_shm_maps[MAX_SHM_MAPS];
static pthread_mutex_t g_shm_map_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_shm_map_count = 0;
static vcpu_slot g_vcpu[MAX_VCPUS];
static pthread_mutex_t g_vcpu_alloc_mu = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local char g_err[256];

static void set_err(const char *op, hv_return_t rc) {
  const char *name = "unknown";
  switch (rc) {
    case HV_SUCCESS: name = "HV_SUCCESS"; break;
    case HV_ERROR: name = "HV_ERROR"; break;
    case HV_BUSY: name = "HV_BUSY"; break;
    case HV_BAD_ARGUMENT: name = "HV_BAD_ARGUMENT"; break;
    case HV_ILLEGAL_GUEST_STATE: name = "HV_ILLEGAL_GUEST_STATE"; break;
    case HV_NO_RESOURCES: name = "HV_NO_RESOURCES"; break;
    case HV_NO_DEVICE: name = "HV_NO_DEVICE"; break;
    case HV_DENIED: name = "HV_DENIED"; break;
    case HV_UNSUPPORTED: name = "HV_UNSUPPORTED"; break;
    default: break;
  }
  snprintf(g_err, sizeof(g_err), "%s failed: %s (0x%x)", op, name, (unsigned)rc);
}

static void set_errno_err(const char *op, int e) {
  snprintf(g_err, sizeof(g_err), "%s failed: %s (errno=%d)", op, strerror(e), e);
}

const char *vhv_last_error(void) { return g_err; }

int64_t vhv_page_size(void) { return (int64_t)getpagesize(); }

int64_t vhv_vm_max_vcpus(void) {
  uint32_t n = 0;
  hv_return_t rc = hv_vm_get_max_vcpu_count(&n);
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_get_max_vcpu_count", rc);
    return -1;
  }
  return (int64_t)n;
}

int64_t vhv_vm_create_ex(int64_t ipa_4kb) {
  g_err[0] = '\0';
  hv_vm_config_t cfg = NULL;
  if (ipa_4kb) {
    // Only request 4 KiB IPA granule when VirtIO-GPU 3D blobs need 4 KiB-aligned SHM mappings
    // (matching QEMU/UTM's opt-in ipa-granule=4k). Keep Apple Silicon's native 16 KiB stage-2
    // granule for 2D VMs and sandboxes to preserve 4x larger stage-2 TLB coverage.
    cfg = hv_vm_config_create();
    if (cfg) {
      typedef hv_return_t (*set_granule_fn)(hv_vm_config_t, uint32_t);
      set_granule_fn p_set_granule = (set_granule_fn)dlsym(RTLD_DEFAULT, "hv_vm_config_set_ipa_granule");
      if (p_set_granule) {
        (void)p_set_granule(cfg, 0 /* HV_IPA_GRANULE_4KB */);
      }
    }
  }
  hv_return_t rc = hv_vm_create(cfg);
  if (cfg) {
    os_release(cfg);
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_create", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_vm_create(void) {
  return vhv_vm_create_ex(0);
}

int64_t vhv_shm_map_active_count(void) {
  return (int64_t)atomic_load_explicit(&g_shm_map_count, memory_order_acquire);
}

void vhv_shm_unmap_all(void) {
  pthread_mutex_lock(&g_shm_map_mu);
  for (int i = 0; i < MAX_SHM_MAPS; i++) {
    if (g_shm_maps[i].used) {
      (void)hv_vm_unmap(g_shm_maps[i].ipa, (size_t)g_shm_maps[i].size);
      memset(&g_shm_maps[i], 0, sizeof(g_shm_maps[i]));
    }
  }
  atomic_store_explicit(&g_shm_map_count, 0, memory_order_release);
  pthread_mutex_unlock(&g_shm_map_mu);
}

int64_t vhv_shm_map_ptr(uint64_t ipa, void *host_ptr, uint64_t size, int read_write) {
  if (!host_ptr || size == 0) return -1;
  hv_memory_flags_t flags = HV_MEMORY_READ | (read_write ? HV_MEMORY_WRITE : 0);
  pthread_mutex_lock(&g_shm_map_mu);
  int slot = -1;
  for (int i = 0; i < MAX_SHM_MAPS; i++) {
    if (!g_shm_maps[i].used) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    pthread_mutex_unlock(&g_shm_map_mu);
    snprintf(g_err, sizeof(g_err), "vhv_shm_map_ptr: MAX_SHM_MAPS reached");
    return -1;
  }
  hv_return_t rc = hv_vm_map(host_ptr, ipa, (size_t)size, flags);
  if (rc != HV_SUCCESS) {
    pthread_mutex_unlock(&g_shm_map_mu);
    set_err("hv_vm_map(shm)", rc);
    return -1;
  }
  g_shm_maps[slot].used = 1;
  g_shm_maps[slot].host = host_ptr;
  g_shm_maps[slot].ipa = ipa;
  g_shm_maps[slot].size = size;
  atomic_fetch_add_explicit(&g_shm_map_count, 1, memory_order_release);
  pthread_mutex_unlock(&g_shm_map_mu);
  return 0;
}

int64_t vhv_shm_unmap_ipa(uint64_t ipa, uint64_t size) {
  if (size == 0) return 0;
  pthread_mutex_lock(&g_shm_map_mu);
  hv_return_t rc = hv_vm_unmap(ipa, (size_t)size);
  for (int i = 0; i < MAX_SHM_MAPS; i++) {
    if (g_shm_maps[i].used && g_shm_maps[i].ipa == ipa && g_shm_maps[i].size == size) {
      memset(&g_shm_maps[i], 0, sizeof(g_shm_maps[i]));
      atomic_fetch_sub_explicit(&g_shm_map_count, 1, memory_order_release);
      break;
    }
  }
  pthread_mutex_unlock(&g_shm_map_mu);
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_unmap(shm)", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_vm_destroy(void) {
  vhv_shm_unmap_all();
  hv_return_t rc = hv_vm_destroy();
  // Always release any mapped guest memory regions belonging to the destroyed VM so
  // in-process reboots (PSCI SYSTEM_RESET) never leak RAM or leave stale g_mem[] slots
  // shadowing fresh regions in resolve_gpa().
  for (int i = 0; i < MAX_MEM_REGIONS; i++) {
    if (g_mem[i].used) {
      if (g_mem[i].host && g_mem[i].size > 0) {
        munmap(g_mem[i].host, (size_t)g_mem[i].size);
      }
      memset(&g_mem[i], 0, sizeof(g_mem[i]));
    }
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_destroy", rc);
    return -1;
  }
  return 0;
}

vhv_gic_params vhv_gic_query(void) {
  vhv_gic_params p;
  memset(&p, 0, sizeof(p));
  size_t s = 0;
  hv_return_t rc;

  if ((rc = hv_gic_get_distributor_size(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_distributor_size", rc); p.status = -1; return p;
  }
  p.dist_size = (uint64_t)s;

  if ((rc = hv_gic_get_distributor_base_alignment(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_distributor_base_alignment", rc); p.status = -1; return p;
  }
  p.dist_align = (uint64_t)s;

  if ((rc = hv_gic_get_redistributor_region_size(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_redistributor_region_size", rc); p.status = -1; return p;
  }
  p.redist_region_size = (uint64_t)s;

  if ((rc = hv_gic_get_redistributor_size(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_redistributor_size", rc); p.status = -1; return p;
  }
  p.redist_size = (uint64_t)s;

  if ((rc = hv_gic_get_redistributor_base_alignment(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_redistributor_base_alignment", rc); p.status = -1; return p;
  }
  p.redist_align = (uint64_t)s;

  if ((rc = hv_gic_get_msi_region_size(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_msi_region_size", rc); p.status = -1; return p;
  }
  p.msi_size = (uint64_t)s;

  if ((rc = hv_gic_get_msi_region_base_alignment(&s)) != HV_SUCCESS) {
    set_err("hv_gic_get_msi_region_base_alignment", rc); p.status = -1; return p;
  }
  p.msi_align = (uint64_t)s;

  if ((rc = hv_gic_get_spi_interrupt_range(&p.spi_base, &p.spi_count)) != HV_SUCCESS) {
    set_err("hv_gic_get_spi_interrupt_range", rc); p.status = -1; return p;
  }

  if ((rc = hv_gic_get_intid(HV_GIC_INT_EL1_VIRTUAL_TIMER, &p.vtimer_intid)) != HV_SUCCESS) {
    p.vtimer_intid = 27;
  }
  if ((rc = hv_gic_get_intid(HV_GIC_INT_EL1_PHYSICAL_TIMER, &p.ptimer_intid)) != HV_SUCCESS) {
    p.ptimer_intid = 30;
  }

  p.status = 0;
  return p;
}

int64_t vhv_gic_create(uint64_t dist_base, uint64_t redist_base,
                       uint64_t msi_base, uint32_t msi_intid_base,
                       uint32_t msi_intid_count) {
  hv_gic_config_t cfg = hv_gic_config_create();
  if (!cfg) {
    snprintf(g_err, sizeof(g_err), "hv_gic_config_create returned NULL");
    return -1;
  }

  hv_return_t rc;
  rc = hv_gic_config_set_distributor_base(cfg, dist_base);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_config_set_distributor_base", rc);
    os_release(cfg);
    return -1;
  }
  rc = hv_gic_config_set_redistributor_base(cfg, redist_base);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_config_set_redistributor_base", rc);
    os_release(cfg);
    return -1;
  }
  if (msi_base != 0 && msi_intid_count > 0) {
    rc = hv_gic_config_set_msi_region_base(cfg, msi_base);
    if (rc != HV_SUCCESS) {
      set_err("hv_gic_config_set_msi_region_base", rc);
      os_release(cfg);
      return -1;
    }
    rc = hv_gic_config_set_msi_interrupt_range(cfg, msi_intid_base, msi_intid_count);
    if (rc != HV_SUCCESS) {
      set_err("hv_gic_config_set_msi_interrupt_range", rc);
      os_release(cfg);
      return -1;
    }
  }

  rc = hv_gic_create(cfg);
  os_release(cfg);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_create", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_gic_set_spi(uint32_t intid, int64_t level) {
  hv_return_t rc = hv_gic_set_spi(intid, level != 0);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_set_spi", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_gic_send_msi(uint64_t msi_addr, uint32_t intid) {
  hv_return_t rc = hv_gic_send_msi(msi_addr, intid);
  if (rc != HV_SUCCESS) {
    static int err_logged = 0;
    if (err_logged < 8) {
      err_logged++;
      fprintf(stderr, "visor: hv_gic_send_msi(addr=0x%llx, intid=%u) failed rc=0x%x\n",
              (unsigned long long)msi_addr, intid, (unsigned)rc);
    }
    set_err("hv_gic_send_msi", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_gic_reset(void) {
  hv_return_t rc = hv_gic_reset();
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_reset", rc);
    return -1;
  }
  return 0;
}

vhv_bytes vhv_gic_save_state(void) {
  vhv_bytes out = {NULL, 0};
  if (__builtin_available(macOS 15.0, *)) {
    hv_gic_state_t st = hv_gic_state_create();
    if (!st) {
      snprintf(g_err, sizeof(g_err), "hv_gic_state_create returned NULL");
      return out;
    }
    size_t sz = 0;
    hv_return_t rc = hv_gic_state_get_size(st, &sz);
    if (rc != HV_SUCCESS || sz == 0) {
      set_err("hv_gic_state_get_size", rc);
      os_release(st);
      return out;
    }
    if (sz > g_gic_state_cap) {
      void *next = realloc(g_gic_state_buf, sz);
      if (!next) {
        snprintf(g_err, sizeof(g_err), "hv_gic_save_state: out of memory");
        os_release(st);
        return out;
      }
      g_gic_state_buf = next;
      g_gic_state_cap = sz;
    }
    rc = hv_gic_state_get_data(st, g_gic_state_buf);
    os_release(st);
    if (rc != HV_SUCCESS) {
      set_err("hv_gic_state_get_data", rc);
      return out;
    }
    out.p = g_gic_state_buf;
    out.n = (int64_t)sz;
    return out;
  }
  snprintf(g_err, sizeof(g_err), "hv_gic_state requires macOS 15.0+");
  return out;
}

int64_t vhv_gic_restore_state(int64_t flags, const unsigned char *data, int64_t n) {
  (void)flags;
  if (!data || n <= 0) {
    snprintf(g_err, sizeof(g_err), "vhv_gic_restore_state: empty state");
    return -1;
  }
  if (__builtin_available(macOS 15.0, *)) {
    hv_return_t rc = hv_gic_set_state(data, (size_t)n);
    if (rc != HV_SUCCESS) {
      set_err("hv_gic_set_state", rc);
      return -1;
    }
    return 0;
  }
  snprintf(g_err, sizeof(g_err), "hv_gic_set_state requires macOS 15.0+");
  return -1;
}

static mem_region *get_mem(int64_t handle) {
  if (handle < 1 || handle > MAX_MEM_REGIONS) return NULL;
  mem_region *r = &g_mem[handle - 1];
  return r->used ? r : NULL;
}

int64_t vhv_mem_alloc(uint64_t ipa, uint64_t size, uint32_t flags) {
  int slot = -1;
  for (int i = 0; i < MAX_MEM_REGIONS; i++) {
    if (!g_mem[i].used) { slot = i; break; }
  }
  if (slot < 0) {
    snprintf(g_err, sizeof(g_err), "vhv_mem_alloc: region table full");
    return 0;
  }
  void *host = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANON, -1, 0);
  if (host == MAP_FAILED) {
    set_errno_err("mmap", errno);
    return 0;
  }
  hv_memory_flags_t hv_flags = 0;
  if (flags & 1) hv_flags |= HV_MEMORY_READ;
  if (flags & 2) hv_flags |= HV_MEMORY_WRITE;
  if (flags & 4) hv_flags |= HV_MEMORY_EXEC;

  hv_return_t rc = hv_vm_map(host, ipa, (size_t)size, hv_flags);
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_map", rc);
    munmap(host, (size_t)size);
    return 0;
  }
  g_mem[slot].used = 1;
  g_mem[slot].host = host;
  g_mem[slot].ipa = ipa;
  g_mem[slot].size = size;
  g_mem[slot].flags = flags;
  return (int64_t)(slot + 1);
}

int64_t vhv_mem_free(int64_t handle) {
  mem_region *r = get_mem(handle);
  if (!r) {
    snprintf(g_err, sizeof(g_err), "vhv_mem_free: invalid handle %lld", (long long)handle);
    return -1;
  }
  hv_return_t rc = hv_vm_unmap(r->ipa, (size_t)r->size);
  munmap(r->host, (size_t)r->size);
  memset(r, 0, sizeof(*r));
  if (rc != HV_SUCCESS) {
    set_err("hv_vm_unmap", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_mem_load_file(int64_t handle, uint64_t offset, const char *path) {
  mem_region *r = get_mem(handle);
  if (!r) {
    snprintf(g_err, sizeof(g_err), "vhv_mem_load_file: invalid handle");
    return -1;
  }
  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    set_errno_err("open", errno);
    return -1;
  }
  struct stat st;
  if (fstat(fd, &st) != 0) {
    set_errno_err("fstat", errno);
    close(fd);
    return -1;
  }
  uint64_t fsize = (uint64_t)st.st_size;
  if (offset > r->size || fsize > r->size - offset) {
    snprintf(g_err, sizeof(g_err),
             "vhv_mem_load_file: file (%llu B) exceeds region at offset %llu",
             (unsigned long long)fsize, (unsigned long long)offset);
    close(fd);
    return -1;
  }
  unsigned char *dst = (unsigned char *)r->host + offset;
  uint64_t done = 0;
  while (done < fsize) {
    ssize_t n = read(fd, dst + done, (size_t)(fsize - done));
    if (n < 0) {
      if (errno == EINTR) continue;
      set_errno_err("read", errno);
      close(fd);
      return -1;
    }
    if (n == 0) break;
    done += (uint64_t)n;
  }
  close(fd);
  return (int64_t)done;
}

vhv_bytes vhv_mem_read_bytes(int64_t handle, uint64_t offset, int64_t n) {
  vhv_bytes out = {NULL, 0};
  mem_region *r = get_mem(handle);
  if (!r || n <= 0 || offset > r->size || (uint64_t)n > r->size - offset) {
    return out;
  }
  out.p = (const unsigned char *)r->host + offset;
  out.n = n;
  return out;
}

vhv_mut_bytes vhv_mem_mut_bytes(int64_t handle, uint64_t offset, int64_t n) {
  vhv_mut_bytes out = {NULL, 0};
  mem_region *r = get_mem(handle);
  if (!r || n <= 0 || offset > r->size || (uint64_t)n > r->size - offset) {
    return out;
  }
  out.p = (unsigned char *)r->host + offset;
  out.n = n;
  return out;
}

// Maps the resident host pages of a range into this process. madvise(MADV_FREE_REUSABLE) marks a
// page clean only through this process's own mapping. A page that only the guest has written has
// none, stays dirty, and macOS compresses and swaps it although it was released. Pages that are
// not resident are left alone: reading them would allocate them or bring them back from swap.
static void map_resident_pages(unsigned char *addr, size_t len) {
  int disp[256];
  const size_t page = 0x4000, most = sizeof(disp) / sizeof(disp[0]);
  for (size_t off = 0; off < len; off += most * page) {
    size_t n = (len - off) / page;
    if (n > most) n = most;
    mach_vm_size_t count = n;
    if (mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)(addr + off), n * page,
                                 (mach_vm_address_t)disp, &count) != KERN_SUCCESS) {
      return;
    }
    for (size_t i = 0; i < count; i++) {
      if (disp[i] & VM_PAGE_QUERY_PAGE_PRESENT) (void)*(volatile unsigned char *)(addr + off + i * page);
    }
  }
}

int64_t vhv_mem_madvise_dontneed(int64_t handle, uint64_t offset, uint64_t len) {
  mem_region *r = get_mem(handle);
  if (!r || offset > r->size || len > r->size - offset || len == 0) return -1;
  unsigned char *addr = (unsigned char *)r->host + offset;
  // On macOS (XNU):
  // - madvise(MADV_DONTNEED) and madvise(MADV_FREE) do not debit phys_footprint while idle.
  // - madvise(MADV_ZERO) only zeroes resident pages in-place without releasing them or
  //   dropping phys_footprint / Dirty.
  // - mmap(MAP_FIXED) releases pages immediately but splits the vm_map_entry into thousands
  //   of non-coalesced Untagged VM regions.
  // For 16 KiB-aligned ranges, unmap the Stage-2 IPA sub-range, call madvise(MADV_FREE_REUSABLE)
  // in-place (which immediately debits phys_footprint & Dirty, moves pages to XNU's reusable
  // pool without splitting vm_map_entry), and re-map the IPA range.
  if ((offset & 0x3fffULL) == 0 && (len & 0x3fffULL) == 0) {
    uint64_t ipa = r->ipa + offset;
    hv_memory_flags_t hv_flags = 0;
    if (r->flags & 1) hv_flags |= HV_MEMORY_READ;
    if (r->flags & 2) hv_flags |= HV_MEMORY_WRITE;
    if (r->flags & 4) hv_flags |= HV_MEMORY_EXEC;
    hv_return_t urc = hv_vm_unmap(ipa, (size_t)len);
    if (urc == HV_SUCCESS) {
      map_resident_pages(addr, (size_t)len);
      int rrc = madvise(addr, (size_t)len, MADV_FREE_REUSABLE);
      if (rrc != 0) {
        // Fallback if MADV_FREE_REUSABLE is unsupported on this kernel.
        (void)madvise(addr, (size_t)len, MADV_FREE);
      }
      // Drops this process's mapping again: with it, a page the guest uses later counts twice in
      // phys_footprint. The guest does not use the range now, so no device thread does either.
      if (mprotect(addr, (size_t)len, PROT_NONE) != 0 ||
          mprotect(addr, (size_t)len, PROT_READ | PROT_WRITE) != 0) {
        set_errno_err("mprotect reclaim", errno);
        return -1;
      }
      hv_return_t mrc = hv_vm_map(addr, ipa, (size_t)len, hv_flags);
      if (mrc != HV_SUCCESS) {
        set_err("hv_vm_map reclaim", mrc);
        return -1;
      }
      return 0;
    }
  }
  if (madvise(addr, (size_t)len, MADV_FREE_REUSABLE) != 0 &&
      madvise(addr, (size_t)len, MADV_DONTNEED) != 0) {
    set_errno_err("madvise", errno);
    return -1;
  }
  return 0;
}

int64_t vhv_detach_session(void) {
  return setsid() == (pid_t)-1 ? -1 : 0;
}

int64_t vhv_mem_is_zero(int64_t handle, uint64_t offset, uint64_t len) {
  mem_region *r = get_mem(handle);
  if (!r || offset > r->size || len > r->size - offset) return 0;
  const unsigned char *p = (const unsigned char *)r->host + offset;
  uint64_t i = 0;
  if (((uintptr_t)p & 7) == 0) {
    const uint64_t *w = (const uint64_t *)p;
    uint64_t words = len >> 3;
    for (uint64_t wi = 0; wi < words; wi++) {
      if (w[wi] != 0) return 0;
    }
    i = words << 3;
  }
  while (i < len) {
    if (p[i] != 0) return 0;
    i++;
  }
  return 1;
}

// The host address of a guest *RAM* range, or NULL. RAM stays mapped for the life of the VM,
// so the pointer may be kept. The GPU's shared-memory window is left out on purpose: its host
// memory goes away whenever the guest unmaps a blob, and a kept pointer into it would then
// read or write whatever the host put there. gpa_copy_out copies from that window safely.
static unsigned char *resolve_gpa(uint64_t ipa, uint64_t len) {
  for (int i = 0; i < MAX_MEM_REGIONS; i++) {
    mem_region *r = &g_mem[i];
    if (!r->used) continue;
    if (ipa >= r->ipa && len <= r->size && (ipa - r->ipa) <= r->size - len) {
      return (unsigned char *)r->host + (ipa - r->ipa);
    }
  }
  return NULL;
}

// Copies a guest range (RAM or a mapped blob) to dst, or zeros where nothing is mapped. The
// blob table stays locked during a copy from it, so the blob cannot be unmapped meanwhile.
static void gpa_copy_out(unsigned char *dst, uint64_t ipa, size_t len) {
  unsigned char *p = resolve_gpa(ipa, (uint64_t)len);
  if (p) {
    memcpy(dst, p, len);
    return;
  }
  if (atomic_load_explicit(&g_shm_map_count, memory_order_acquire) != 0) {
    pthread_mutex_lock(&g_shm_map_mu);
    for (int i = 0; i < MAX_SHM_MAPS; i++) {
      shm_map_entry *s = &g_shm_maps[i];
      if (!s->used) continue;
      if (ipa >= s->ipa && len <= s->size && (ipa - s->ipa) <= s->size - len) {
        memcpy(dst, (unsigned char *)s->host + (ipa - s->ipa), len);
        pthread_mutex_unlock(&g_shm_map_mu);
        return;
      }
    }
    pthread_mutex_unlock(&g_shm_map_mu);
  }
  memset(dst, 0, len);
}

unsigned char *vhv_resolve_gpa_ptr(uint64_t ipa, uint64_t len) {
  return resolve_gpa(ipa, len);
}

#define GPA_GATHER_BUF_CAP (36 * 1024 * 1024)
static _Thread_local unsigned char *tls_gather_buf = NULL;

vhv_bytes vhv_gpa_gather(const unsigned char *entries, int64_t entries_len,
                         uint64_t src_off, int64_t total_len) {
  vhv_bytes out = {NULL, 0};
  if (!entries || entries_len < 16 || total_len <= 0 || (uint64_t)total_len > GPA_GATHER_BUF_CAP) {
    return out;
  }
  if (!tls_gather_buf) {
    unsigned char *b = mmap(NULL, GPA_GATHER_BUF_CAP, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANON, -1, 0);
    if (b == MAP_FAILED) return out;
    tls_gather_buf = b;
  }
  int64_t count = entries_len / 16;
  uint64_t pos = 0;
  uint64_t need_off = src_off;
  int64_t written = 0;
  int64_t remaining = total_len;
  for (int64_t i = 0; i < count && remaining > 0; i++) {
    uint64_t eaddr = 0;
    uint32_t elen32 = 0;
    memcpy(&eaddr, entries + i * 16, 8);
    memcpy(&elen32, entries + i * 16 + 8, 4);
    uint64_t elen = (uint64_t)elen32;
    if (elen == 0) continue;
    if (need_off < pos + elen) {
      uint64_t in_e = need_off - pos;
      uint64_t avail = elen - in_e;
      int64_t take = ((uint64_t)remaining < avail) ? remaining : (int64_t)avail;
      gpa_copy_out(tls_gather_buf + written, eaddr + in_e, (size_t)take);
      written += take;
      need_off += (uint64_t)take;
      remaining -= take;
    }
    pos += elen;
  }
  if (written < total_len) {
    memset(tls_gather_buf + written, 0, (size_t)(total_len - written));
  }
  out.p = tls_gather_buf;
  out.n = total_len;
  return out;
}

vhv_bytes vhv_gpa_gather_rect(const unsigned char *entries, int64_t entries_len,
                              uint64_t src_off, int64_t stride,
                              int64_t row_bytes, int64_t rows) {
  vhv_bytes out = {NULL, 0};
  if (!entries || entries_len < 16 || stride <= 0 || row_bytes <= 0 || rows <= 0 || row_bytes > stride) {
    return out;
  }
  uint64_t total_u64 = (uint64_t)row_bytes * (uint64_t)rows;
  if (total_u64 == 0 || total_u64 > GPA_GATHER_BUF_CAP) {
    return out;
  }
  if (!tls_gather_buf) {
    unsigned char *b = mmap(NULL, GPA_GATHER_BUF_CAP, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANON, -1, 0);
    if (b == MAP_FAILED) return out;
    tls_gather_buf = b;
  }
  int64_t count = entries_len / 16;
  int64_t e_idx = 0;
  uint64_t e_pos = 0;
  int64_t dst_off = 0;
  for (int64_t r = 0; r < rows; r++) {
    uint64_t need_off = src_off + (uint64_t)r * (uint64_t)stride;
    int64_t rem = row_bytes;
    while (e_idx < count) {
      uint32_t elen32 = 0;
      memcpy(&elen32, entries + e_idx * 16 + 8, 4);
      uint64_t elen = (uint64_t)elen32;
      if (e_pos + elen > need_off) break;
      e_pos += elen;
      e_idx++;
    }
    int64_t cur_i = e_idx;
    uint64_t cur_pos = e_pos;
    while (cur_i < count && rem > 0) {
      uint64_t eaddr = 0;
      uint32_t elen32 = 0;
      memcpy(&eaddr, entries + cur_i * 16, 8);
      memcpy(&elen32, entries + cur_i * 16 + 8, 4);
      uint64_t elen = (uint64_t)elen32;
      if (elen > 0 && need_off < cur_pos + elen) {
        uint64_t in_e = need_off - cur_pos;
        uint64_t avail = elen - in_e;
        int64_t take = ((uint64_t)rem < avail) ? rem : (int64_t)avail;
        gpa_copy_out(tls_gather_buf + dst_off, eaddr + in_e, (size_t)take);
        dst_off += take;
        need_off += (uint64_t)take;
        rem -= take;
      }
      cur_pos += elen;
      cur_i++;
    }
    if (rem > 0) {
      memset(tls_gather_buf + dst_off, 0, (size_t)rem);
      dst_off += rem;
    }
  }
  out.p = tls_gather_buf;
  out.n = (int64_t)total_u64;
  return out;
}

vhv_bytes vhv_gpa_read(uint64_t ipa, int64_t n) {
  vhv_bytes out = {NULL, 0};
  if (n <= 0) return out;
  unsigned char *p = resolve_gpa(ipa, (uint64_t)n);
  if (!p) return out;
  out.p = p;
  out.n = n;
  return out;
}

vhv_mut_bytes vhv_gpa_mut_bytes(uint64_t ipa, int64_t n) {
  vhv_mut_bytes out = {NULL, 0};
  if (n <= 0) return out;
  unsigned char *p = resolve_gpa(ipa, (uint64_t)n);
  if (!p) return out;
  out.p = p;
  out.n = n;
  return out;
}

#define MAX_DISKS 16
#define DISK_IO_BUF_CAP (4 * 1024 * 1024)

typedef struct {
  int used;
  int fd;
  int read_only;
  uint64_t size;
} disk_slot;

static disk_slot g_disks[MAX_DISKS];
static pthread_rwlock_t g_disks_rwlock = PTHREAD_RWLOCK_INITIALIZER;
static _Thread_local unsigned char *tls_disk_io_buf = NULL;

static unsigned char *get_tls_disk_io_buf(void) {
  if (!tls_disk_io_buf) {
    unsigned char *buf = mmap(NULL, DISK_IO_BUF_CAP, PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANON, -1, 0);
    if (buf == MAP_FAILED) {
      set_errno_err("mmap tls disk buf", errno);
      return NULL;
    }
    tls_disk_io_buf = buf;
  }
  return tls_disk_io_buf;
}

static disk_slot *get_disk_locked(int64_t handle) {
  if (handle < 1 || handle > MAX_DISKS) return NULL;
  disk_slot *d = &g_disks[handle - 1];
  return d->used ? d : NULL;
}

int64_t vhv_disk_open(const char *path, int64_t read_only) {
  int flags = read_only ? O_RDONLY : O_RDWR;
  int fd = open(path, flags);
  if (fd < 0) {
    set_errno_err("vhv_disk_open", errno);
    return 0;
  }
  struct stat st;
  if (fstat(fd, &st) != 0) {
    set_errno_err("fstat", errno);
    close(fd);
    return 0;
  }
  pthread_rwlock_wrlock(&g_disks_rwlock);
  int slot = -1;
  for (int i = 0; i < MAX_DISKS; i++) {
    if (!g_disks[i].used) { slot = i; break; }
  }
  if (slot < 0) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    close(fd);
    snprintf(g_err, sizeof(g_err), "vhv_disk_open: disk table full");
    return 0;
  }
  g_disks[slot].used = 1;
  g_disks[slot].fd = fd;
  g_disks[slot].read_only = read_only != 0;
  g_disks[slot].size = (uint64_t)st.st_size;
  pthread_rwlock_unlock(&g_disks_rwlock);
  return (int64_t)(slot + 1);
}

int64_t vhv_disk_close(int64_t handle) {
  pthread_rwlock_wrlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  int fd = d->fd;
  memset(d, 0, sizeof(*d));
  pthread_rwlock_unlock(&g_disks_rwlock);
  close(fd);
  return 0;
}

uint64_t vhv_disk_size(int64_t handle) {
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  uint64_t sz = d ? d->size : 0;
  pthread_rwlock_unlock(&g_disks_rwlock);
  return sz;
}

vhv_bytes vhv_disk_read(int64_t handle, uint64_t offset, int64_t n) {
  vhv_bytes out = {NULL, 0};
  if (n <= 0 || (uint64_t)n > DISK_IO_BUF_CAP) return out;
  unsigned char *buf = get_tls_disk_io_buf();
  if (!buf) return out;

  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d || offset >= d->size) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return out;
  }
  uint64_t avail = d->size - offset;
  int64_t to_read = ((uint64_t)n <= avail) ? n : (int64_t)avail;
  int64_t done = 0;
  while (done < to_read) {
    ssize_t r = pread(d->fd, buf + done, (size_t)(to_read - done), (off_t)(offset + (uint64_t)done));
    if (r < 0) {
      if (errno == EINTR) continue;
      set_errno_err("pread", errno);
      pthread_rwlock_unlock(&g_disks_rwlock);
      return out;
    }
    if (r == 0) {
      break;
    }
    done += (int64_t)r;
  }
  pthread_rwlock_unlock(&g_disks_rwlock);

  if (done < n) {
    memset(buf + done, 0, (size_t)(n - done));
  }
  out.p = buf;
  out.n = n;
  return out;
}

int64_t vhv_disk_write(int64_t handle, uint64_t offset, const unsigned char *data, int64_t n) {
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d || d->read_only || n < 0 || offset > d->size || (uint64_t)n > d->size - offset) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  int64_t done = 0;
  while (done < n) {
    ssize_t w = pwrite(d->fd, data + done, (size_t)(n - done), (off_t)(offset + (uint64_t)done));
    if (w < 0) {
      if (errno == EINTR) continue;
      set_errno_err("pwrite", errno);
      pthread_rwlock_unlock(&g_disks_rwlock);
      return -1;
    }
    done += (int64_t)w;
  }
  pthread_rwlock_unlock(&g_disks_rwlock);
  return done;
}

int64_t vhv_disk_flush(int64_t handle) {
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  // On macOS fsync leaves the data in the drive's cache, which may write it out in any order:
  // after a power loss a guest's journal could be newer than the data it describes. The barrier
  // keeps the order (ADR 0036). File systems other than APFS and HFS+ do not have it.
  int rc = fcntl(d->fd, F_BARRIERFSYNC);
  if (rc != 0) rc = fsync(d->fd);
  if (rc != 0) set_errno_err("fsync", errno);
  pthread_rwlock_unlock(&g_disks_rwlock);
  return rc == 0 ? 0 : -1;
}

int64_t vhv_disk_discard(int64_t handle, uint64_t offset, uint64_t len) {
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d || d->read_only) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  // APFS F_PUNCHHOLE requires volume-block alignment (4 KiB); align inward so we never
  // punch outside the guest-discarded range.
  uint64_t start = (offset + 4095ULL) & ~4095ULL;
  uint64_t end = (offset + len) & ~4095ULL;
  if (end <= start) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return 0;
  }
  struct fpunchhole fp;
  memset(&fp, 0, sizeof(fp));
  fp.fp_offset = (off_t)start;
  fp.fp_length = (off_t)(end - start);
  int rc = fcntl(d->fd, F_PUNCHHOLE, &fp);
  pthread_rwlock_unlock(&g_disks_rwlock);
  // Discard is advisory; ignore ENOTSUP/EINVAL on non-APFS filesystems.
  (void)rc;
  return 0;
}

// Reads `n` bytes from disk at `disk_off` directly into guest RAM at `gpa` using
// mach_vm_write so the host process never faults guest RAM pages into its own Stage-1
// pmap (preventing XNU's 2x phys_footprint/RSS double-counting on Hypervisor.framework).
int64_t vhv_disk_read_gpa(int64_t handle, uint64_t disk_off, uint64_t gpa, int64_t n) {
  if (n <= 0) return 0;
  unsigned char *dst = resolve_gpa(gpa, (uint64_t)n);
  if (!dst) return -1;
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d || disk_off > d->size || (uint64_t)n > d->size - disk_off) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  int fd = d->fd;
  pthread_rwlock_unlock(&g_disks_rwlock);

  enum { CHUNK = 256 * 1024 };
  static __thread unsigned char bounce[CHUNK];
  int64_t done = 0;
  while (done < n) {
    int64_t want = (n - done) > CHUNK ? CHUNK : (n - done);
    int64_t got = 0;
    while (got < want) {
      ssize_t r = pread(fd, bounce + got, (size_t)(want - got), (off_t)(disk_off + (uint64_t)done + (uint64_t)got));
      if (r < 0) {
        if (errno == EINTR) continue;
        set_errno_err("pread", errno);
        return -1;
      }
      if (r == 0) return -1;
      got += (int64_t)r;
    }
    // Cap each mach_vm_write to <= 16 KiB (Apple Silicon PAGE_SIZE). On XNU,
    // mach_vm_write >= 32 KiB switches to vm_map_copy_overwrite_aligned COW-splicing,
    // which splits guest RAM into thousands of Untagged VM regions and creates shadow
    // object chains that inflate phys_footprint ~2.5x over Dirty.
    enum { WRITE_CHUNK = 16 * 1024 };
    int64_t woff = 0;
    while (woff < want) {
      int64_t wlen = (want - woff) > WRITE_CHUNK ? WRITE_CHUNK : (want - woff);
      kern_return_t kr = mach_vm_write(mach_task_self(),
                                       (mach_vm_address_t)(dst + done + woff),
                                       (vm_offset_t)(bounce + woff),
                                       (mach_msg_type_number_t)wlen);
      if (kr != KERN_SUCCESS) return -1;
      woff += wlen;
    }
    done += want;
  }
  return 0;
}

// Writes `n` bytes from guest RAM at `gpa` directly to disk at `disk_off` using
// mach_vm_read_overwrite so host disk writes never fault guest pages into Stage-1.
int64_t vhv_disk_write_gpa(int64_t handle, uint64_t disk_off, uint64_t gpa, int64_t n) {
  if (n <= 0) return 0;
  unsigned char *src = resolve_gpa(gpa, (uint64_t)n);
  if (!src) return -1;
  pthread_rwlock_rdlock(&g_disks_rwlock);
  disk_slot *d = get_disk_locked(handle);
  if (!d || d->read_only || disk_off > d->size || (uint64_t)n > d->size - disk_off) {
    pthread_rwlock_unlock(&g_disks_rwlock);
    return -1;
  }
  int fd = d->fd;
  pthread_rwlock_unlock(&g_disks_rwlock);

  enum { CHUNK = 256 * 1024 };
  static __thread unsigned char bounce[CHUNK];
  int64_t done = 0;
  while (done < n) {
    int64_t want = (n - done) > CHUNK ? CHUNK : (n - done);
    mach_vm_size_t out_sz = 0;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)(src + done),
                                              (mach_vm_size_t)want, (mach_vm_address_t)bounce, &out_sz);
    if (kr != KERN_SUCCESS || (int64_t)out_sz != want) return -1;
    int64_t wrote = 0;
    while (wrote < want) {
      ssize_t w = pwrite(fd, bounce + wrote, (size_t)(want - wrote), (off_t)(disk_off + (uint64_t)done + (uint64_t)wrote));
      if (w < 0) {
        if (errno == EINTR) continue;
        set_errno_err("pwrite", errno);
        return -1;
      }
      wrote += (int64_t)w;
    }
    done += want;
  }
  return 0;
}

// Never replaces a file: an existing path is a disk with someone's data (O_EXCL).
int64_t vhv_disk_create_sparse(uint64_t size_bytes, const char *path) {
  int fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0644);
  if (fd < 0) {
    if (errno == EEXIST) {
      snprintf(g_err, sizeof(g_err), "%s already exists; it was left as it is", path);
    } else {
      set_errno_err("vhv_disk_create_sparse open", errno);
    }
    return -1;
  }
  if (ftruncate(fd, (off_t)size_bytes) != 0) {
    set_errno_err("vhv_disk_create_sparse ftruncate", errno);
    close(fd);
    unlink(path);
    return -1;
  }
  close(fd);
  return 0;
}

int64_t vhv_disk_resize_sparse(uint64_t size_bytes, const char *path) {
  int fd = open(path, O_RDWR);
  if (fd < 0) {
    set_errno_err("vhv_disk_resize_sparse open", errno);
    return -1;
  }
  struct stat st;
  if (fstat(fd, &st) != 0) {
    set_errno_err("vhv_disk_resize_sparse fstat", errno);
    close(fd);
    return -1;
  }
  if ((uint64_t)st.st_size > size_bytes) {
    snprintf(g_err, sizeof(g_err), "vhv_disk_resize_sparse: refusing to shrink disk (%llu -> %llu)",
             (unsigned long long)st.st_size, (unsigned long long)size_bytes);
    close(fd);
    return -1;
  }
  if ((uint64_t)st.st_size < size_bytes) {
    if (ftruncate(fd, (off_t)size_bytes) != 0) {
      set_errno_err("vhv_disk_resize_sparse ftruncate", errno);
      close(fd);
      return -1;
    }
  }
  close(fd);
  return 0;
}

static vcpu_slot *get_vcpu(int64_t handle) {
  if (handle < 1 || handle > MAX_VCPUS) return NULL;
  vcpu_slot *s = &g_vcpu[handle - 1];
  return s->used ? s : NULL;
}

static hv_return_t exec_step_on_thread(vcpu_slot *s, uint32_t set_pc, uint64_t next_pc,
                                        uint32_t wr_reg, uint64_t wr_val, int unmask_vtimer,
                                        vhv_step_out *out) {
  memset(out, 0, sizeof(*out));
  hv_return_t rc = HV_SUCCESS;
  if (unmask_vtimer) {
    rc = hv_vcpu_set_vtimer_mask(s->vcpu, false);
    if (rc != HV_SUCCESS) { out->status = -1; return rc; }
  }
  if (wr_reg < 35) {
    rc = hv_vcpu_set_reg(s->vcpu, (hv_reg_t)wr_reg, wr_val);
    if (rc != HV_SUCCESS) { out->status = -1; return rc; }
  }
  if (set_pc) {
    rc = hv_vcpu_set_reg(s->vcpu, HV_REG_PC, next_pc);
    if (rc != HV_SUCCESS) { out->status = -1; return rc; }
  }
  rc = hv_vcpu_run(s->vcpu);
  if (rc != HV_SUCCESS) {
    out->status = -1;
    return rc;
  }
  out->status = 0;
  out->reason = (uint32_t)s->exit->reason;
  if (s->exit->reason == HV_EXIT_REASON_EXCEPTION) {
    uint64_t syn = s->exit->exception.syndrome;
    out->syndrome = syn;
    out->va = s->exit->exception.virtual_address;
    out->pa = s->exit->exception.physical_address;
    hv_vcpu_get_reg(s->vcpu, HV_REG_PC, &out->pc);
    uint32_t ec = (uint32_t)((syn >> 26) & 0x3f);
    if (ec == 0x24) {
      if ((syn & (1ULL << 6)) != 0 && (syn & (1ULL << 24)) != 0) {
        uint32_t srt = (uint32_t)((syn >> 16) & 0x1f);
        if (srt < 31) {
          hv_vcpu_get_reg(s->vcpu, (hv_reg_t)srt, &out->srt_val);
        }
      } else if ((syn & (1ULL << 24)) == 0) {
        // ISV=0: capture EL1 MMU translation sysregs inline on the owning vCPU thread,
        // eliminating 4 cross-thread pthread mailbox round-trips per insn walk.
        out->has_mmu_regs = 1;
        hv_vcpu_get_sys_reg(s->vcpu, HV_SYS_REG_SCTLR_EL1, &out->sctlr);
        hv_vcpu_get_sys_reg(s->vcpu, HV_SYS_REG_TCR_EL1, &out->tcr);
        hv_vcpu_get_sys_reg(s->vcpu, HV_SYS_REG_TTBR0_EL1, &out->ttbr0);
        hv_vcpu_get_sys_reg(s->vcpu, HV_SYS_REG_TTBR1_EL1, &out->ttbr1);
      }
    } else if (ec == 0x16 || ec == 0x17) {
      hv_vcpu_get_reg(s->vcpu, HV_REG_X0, &out->x0);
      hv_vcpu_get_reg(s->vcpu, HV_REG_X1, &out->x1);
      hv_vcpu_get_reg(s->vcpu, HV_REG_X2, &out->x2);
      hv_vcpu_get_reg(s->vcpu, HV_REG_X3, &out->x3);
    }
  }
  return HV_SUCCESS;
}

static void *pinned_vcpu_thread(void *arg) {
  (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  vcpu_slot *s = (vcpu_slot *)arg;
  hv_return_t rc = hv_vcpu_create(&s->vcpu, &s->exit, NULL);

  pthread_mutex_lock(&s->mu);
  s->init_rc = rc;
  s->init_done = 1;
  pthread_cond_signal(&s->rsp_cv);
  if (rc != HV_SUCCESS) {
    pthread_mutex_unlock(&s->mu);
    return NULL;
  }

  for (;;) {
    while (s->op == VCPU_OP_NONE) {
      pthread_cond_wait(&s->req_cv, &s->mu);
    }
    vcpu_op_kind op = s->op;
    uint32_t reg = s->arg_reg;
    uint64_t val = s->arg_val;
    uint64_t val2 = s->arg_val2;
    uint32_t step_set_pc = s->step_set_pc;
    uint64_t step_next_pc = s->step_next_pc;
    uint32_t step_wr_reg = s->step_wr_reg;
    uint64_t step_wr_val = s->step_wr_val;
    int step_unmask = s->step_unmask_vtimer;
    pthread_mutex_unlock(&s->mu);

    hv_return_t op_rc = HV_SUCCESS;
    uint64_t out_val = 0;
    uint64_t out_val2 = 0;
    vhv_exit out_exit;
    vhv_step_out out_step;
    memset(&out_exit, 0, sizeof(out_exit));
    memset(&out_step, 0, sizeof(out_step));

    switch (op) {
      case VCPU_OP_RUN: {
        op_rc = hv_vcpu_run(s->vcpu);
        if (op_rc == HV_SUCCESS) {
          out_exit.status = 0;
          out_exit.reason = (uint32_t)s->exit->reason;
          if (s->exit->reason == HV_EXIT_REASON_EXCEPTION) {
            out_exit.syndrome = s->exit->exception.syndrome;
            out_exit.va = s->exit->exception.virtual_address;
            out_exit.pa = s->exit->exception.physical_address;
          }
        } else {
          out_exit.status = -1;
        }
        break;
      }
      case VCPU_OP_GET_REG:
        op_rc = hv_vcpu_get_reg(s->vcpu, (hv_reg_t)reg, &out_val);
        break;
      case VCPU_OP_SET_REG:
        op_rc = hv_vcpu_set_reg(s->vcpu, (hv_reg_t)reg, val);
        break;
      case VCPU_OP_GET_SIMD_REG: {
        hv_simd_fp_uchar16_t qv;
        memset(&qv, 0, sizeof(qv));
        op_rc = hv_vcpu_get_simd_fp_reg(s->vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + reg), &qv);
        if (op_rc == HV_SUCCESS) {
          memcpy(&out_val, &qv, 8);
          memcpy(&out_val2, ((const unsigned char *)&qv) + 8, 8);
        }
        break;
      }
      case VCPU_OP_SET_SIMD_REG: {
        hv_simd_fp_uchar16_t qv;
        memcpy(&qv, &val, 8);
        memcpy(((unsigned char *)&qv) + 8, &val2, 8);
        op_rc = hv_vcpu_set_simd_fp_reg(s->vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + reg), qv);
        break;
      }
      case VCPU_OP_GET_SYS_REG:
        op_rc = hv_vcpu_get_sys_reg(s->vcpu, (hv_sys_reg_t)reg, &out_val);
        break;
      case VCPU_OP_SET_SYS_REG:
        op_rc = hv_vcpu_set_sys_reg(s->vcpu, (hv_sys_reg_t)reg, val);
        break;
      case VCPU_OP_SET_VTIMER_MASK:
        op_rc = hv_vcpu_set_vtimer_mask(s->vcpu, val != 0);
        break;
      case VCPU_OP_GET_VTIMER_OFFSET:
        op_rc = hv_vcpu_get_vtimer_offset(s->vcpu, &out_val);
        break;
      case VCPU_OP_SET_VTIMER_OFFSET:
        op_rc = hv_vcpu_set_vtimer_offset(s->vcpu, val);
        break;
      case VCPU_OP_GET_ICC_REG:
        if (__builtin_available(macOS 15.0, *)) {
          op_rc = hv_gic_get_icc_reg(s->vcpu, (hv_gic_icc_reg_t)reg, &out_val);
        } else {
          op_rc = HV_UNSUPPORTED;
        }
        break;
      case VCPU_OP_SET_ICC_REG:
        if (__builtin_available(macOS 15.0, *)) {
          op_rc = hv_gic_set_icc_reg(s->vcpu, (hv_gic_icc_reg_t)reg, val);
        } else {
          op_rc = HV_UNSUPPORTED;
        }
        break;
      case VCPU_OP_GET_REDIST_BASE: {
        hv_ipa_t addr = 0;
        op_rc = hv_gic_get_redistributor_base(s->vcpu, &addr);
        out_val = (uint64_t)addr;
        break;
      }
      case VCPU_OP_STEP:
        op_rc = exec_step_on_thread(s, step_set_pc, step_next_pc, step_wr_reg,
                                    step_wr_val, step_unmask, &out_step);
        break;
      case VCPU_OP_DESTROY:
        op_rc = hv_vcpu_destroy(s->vcpu);
        pthread_mutex_lock(&s->mu);
        s->rsp_rc = op_rc;
        s->op = VCPU_OP_NONE;
        pthread_cond_broadcast(&s->rsp_cv);
        pthread_mutex_unlock(&s->mu);
        return NULL;
      default:
        break;
    }

    pthread_mutex_lock(&s->mu);
    s->rsp_rc = op_rc;
    s->rsp_val = out_val;
    s->rsp_val2 = out_val2;
    s->rsp_exit = out_exit;
    s->rsp_step = out_step;
    s->op = VCPU_OP_NONE;
    pthread_cond_broadcast(&s->rsp_cv);
  }
}

static hv_return_t pinned_call2(vcpu_slot *s, vcpu_op_kind op, uint32_t reg, uint64_t val, uint64_t val2,
                                uint64_t *out_val, uint64_t *out_val2, vhv_exit *out_exit) {
  pthread_mutex_lock(&s->mu);
  if (s->shutting_down && op != VCPU_OP_DESTROY) {
    pthread_mutex_unlock(&s->mu);
    return HV_ERROR;
  }
  s->arg_reg = reg;
  s->arg_val = val;
  s->arg_val2 = val2;
  s->op = op;
  pthread_cond_signal(&s->req_cv);
  while (s->op != VCPU_OP_NONE) {
    pthread_cond_wait(&s->rsp_cv, &s->mu);
  }
  hv_return_t rc = s->rsp_rc;
  if (out_val) *out_val = s->rsp_val;
  if (out_val2) *out_val2 = s->rsp_val2;
  if (out_exit) *out_exit = s->rsp_exit;
  pthread_mutex_unlock(&s->mu);
  return rc;
}

static hv_return_t pinned_call(vcpu_slot *s, vcpu_op_kind op, uint32_t reg, uint64_t val,
                               uint64_t *out_val, vhv_exit *out_exit) {
  return pinned_call2(s, op, reg, val, 0, out_val, NULL, out_exit);
}

int64_t vhv_vcpu_create(void) {
  pthread_mutex_lock(&g_vcpu_alloc_mu);
  int slot = -1;
  for (int i = 0; i < MAX_VCPUS; i++) {
    if (!g_vcpu[i].used) {
      slot = i;
      g_vcpu[i].used = 1;
      break;
    }
  }
  pthread_mutex_unlock(&g_vcpu_alloc_mu);
  if (slot < 0) {
    snprintf(g_err, sizeof(g_err), "vhv_vcpu_create: vcpu table full");
    return 0;
  }
  hv_vcpu_t vcpu = 0;
  hv_vcpu_exit_t *exit_info = NULL;
  hv_return_t rc = hv_vcpu_create(&vcpu, &exit_info, NULL);
  if (rc != HV_SUCCESS) {
    pthread_mutex_lock(&g_vcpu_alloc_mu);
    g_vcpu[slot].used = 0;
    pthread_mutex_unlock(&g_vcpu_alloc_mu);
    set_err("hv_vcpu_create", rc);
    return 0;
  }
  g_vcpu[slot].pinned = 0;
  g_vcpu[slot].vcpu = vcpu;
  g_vcpu[slot].exit = exit_info;
  return (int64_t)(slot + 1);
}

int64_t vhv_vcpu_create_pinned(void) {
  pthread_mutex_lock(&g_vcpu_alloc_mu);
  int slot = -1;
  for (int i = 0; i < MAX_VCPUS; i++) {
    if (!g_vcpu[i].used) {
      slot = i;
      memset(&g_vcpu[i], 0, sizeof(g_vcpu[i]));
      g_vcpu[i].used = 1;
      g_vcpu[i].pinned = 1;
      break;
    }
  }
  pthread_mutex_unlock(&g_vcpu_alloc_mu);
  if (slot < 0) {
    snprintf(g_err, sizeof(g_err), "vhv_vcpu_create_pinned: vcpu table full");
    return 0;
  }
  vcpu_slot *s = &g_vcpu[slot];
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->req_cv, NULL);
  pthread_cond_init(&s->rsp_cv, NULL);
  if (pthread_create(&s->thread, NULL, pinned_vcpu_thread, s) != 0) {
    pthread_cond_destroy(&s->rsp_cv);
    pthread_cond_destroy(&s->req_cv);
    pthread_mutex_destroy(&s->mu);
    pthread_mutex_lock(&g_vcpu_alloc_mu);
    s->used = 0;
    pthread_mutex_unlock(&g_vcpu_alloc_mu);
    snprintf(g_err, sizeof(g_err), "pthread_create failed");
    return 0;
  }
  pthread_mutex_lock(&s->mu);
  while (!s->init_done) {
    pthread_cond_wait(&s->rsp_cv, &s->mu);
  }
  hv_return_t rc = s->init_rc;
  pthread_mutex_unlock(&s->mu);
  if (rc != HV_SUCCESS) {
    pthread_join(s->thread, NULL);
    pthread_cond_destroy(&s->rsp_cv);
    pthread_cond_destroy(&s->req_cv);
    pthread_mutex_destroy(&s->mu);
    pthread_mutex_lock(&g_vcpu_alloc_mu);
    s->used = 0;
    pthread_mutex_unlock(&g_vcpu_alloc_mu);
    set_err("hv_vcpu_create", rc);
    return 0;
  }
  return (int64_t)(slot + 1);
}

int64_t vhv_vcpu_destroy(int64_t handle) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_return_t rc;
  if (s->pinned) {
    pthread_mutex_lock(&s->mu);
    s->shutting_down = 1;
    while (s->op != VCPU_OP_NONE) {
      hv_vcpu_t vc = s->vcpu;
      pthread_mutex_unlock(&s->mu);
      hv_vcpus_exit(&vc, 1);
      usleep(1000);
      pthread_mutex_lock(&s->mu);
    }
    s->op = VCPU_OP_DESTROY;
    pthread_cond_signal(&s->req_cv);
    while (s->op != VCPU_OP_NONE) {
      pthread_cond_wait(&s->rsp_cv, &s->mu);
    }
    rc = s->rsp_rc;
    pthread_mutex_unlock(&s->mu);
    pthread_join(s->thread, NULL);
    pthread_cond_destroy(&s->rsp_cv);
    pthread_cond_destroy(&s->req_cv);
    pthread_mutex_destroy(&s->mu);
  } else {
    rc = hv_vcpu_destroy(s->vcpu);
  }
  pthread_mutex_lock(&g_vcpu_alloc_mu);
  memset(s, 0, sizeof(*s));
  pthread_mutex_unlock(&g_vcpu_alloc_mu);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_destroy", rc);
    return -1;
  }
  return 0;
}

vhv_exit vhv_vcpu_run(int64_t handle) {
  vhv_exit out;
  memset(&out, 0, sizeof(out));
  vcpu_slot *s = get_vcpu(handle);
  if (!s) {
    snprintf(g_err, sizeof(g_err), "vhv_vcpu_run: invalid handle");
    out.status = -1;
    return out;
  }
  if (s->pinned) {
    hv_return_t rc = pinned_call(s, VCPU_OP_RUN, 0, 0, NULL, &out);
    if (rc != HV_SUCCESS) {
      set_err("hv_vcpu_run", rc);
      out.status = -1;
    }
    return out;
  }
  hv_return_t rc = hv_vcpu_run(s->vcpu);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_run", rc);
    out.status = -1;
    return out;
  }
  out.status = 0;
  out.reason = (uint32_t)s->exit->reason;
  if (s->exit->reason == HV_EXIT_REASON_EXCEPTION) {
    out.syndrome = s->exit->exception.syndrome;
    out.va = s->exit->exception.virtual_address;
    out.pa = s->exit->exception.physical_address;
  }
  return out;
}

vhv_step_out vhv_vcpu_step(int64_t handle, uint32_t set_pc, uint64_t next_pc,
                           uint32_t wr_reg, uint64_t wr_val, int64_t unmask_vtimer) {
  vhv_step_out out;
  memset(&out, 0, sizeof(out));
  vcpu_slot *s = get_vcpu(handle);
  if (!s) {
    snprintf(g_err, sizeof(g_err), "vhv_vcpu_step: invalid handle");
    out.status = -1;
    return out;
  }
  if (s->pinned) {
    pthread_mutex_lock(&s->mu);
    if (s->shutting_down) {
      pthread_mutex_unlock(&s->mu);
      out.status = -1;
      return out;
    }
    s->step_set_pc = set_pc;
    s->step_next_pc = next_pc;
    s->step_wr_reg = wr_reg;
    s->step_wr_val = wr_val;
    s->step_unmask_vtimer = unmask_vtimer != 0;
    s->op = VCPU_OP_STEP;
    pthread_cond_signal(&s->req_cv);
    while (s->op != VCPU_OP_NONE) {
      pthread_cond_wait(&s->rsp_cv, &s->mu);
    }
    hv_return_t rc = s->rsp_rc;
    out = s->rsp_step;
    pthread_mutex_unlock(&s->mu);
    if (rc != HV_SUCCESS) {
      set_err("vhv_vcpu_step", rc);
      out.status = -1;
    }
    return out;
  }
  hv_return_t rc = exec_step_on_thread(s, set_pc, next_pc, wr_reg, wr_val,
                                       unmask_vtimer != 0, &out);
  if (rc != HV_SUCCESS) {
    set_err("vhv_vcpu_step", rc);
    out.status = -1;
  }
  return out;
}

int64_t vhv_vcpu_exit_one(int64_t handle) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_vcpu_t id = s->vcpu;
  hv_return_t rc = hv_vcpus_exit(&id, 1);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpus_exit", rc);
    return -1;
  }
  return 0;
}

uint64_t vhv_vcpu_get_reg(int64_t handle, uint32_t reg) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return 0;
  uint64_t val = 0;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_GET_REG, reg, 0, &val, NULL)
                             : hv_vcpu_get_reg(s->vcpu, (hv_reg_t)reg, &val);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_get_reg", rc);
    return 0;
  }
  return val;
}

int64_t vhv_vcpu_set_reg(int64_t handle, uint32_t reg, uint64_t val) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_SET_REG, reg, val, NULL, NULL)
                             : hv_vcpu_set_reg(s->vcpu, (hv_reg_t)reg, val);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_set_reg", rc);
    return -1;
  }
  return 0;
}

uint64_t vhv_vcpu_get_simd_lo(int64_t handle, uint32_t reg) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s || reg >= 32) return 0;
  uint64_t lo = 0, hi = 0;
  hv_return_t rc = HV_SUCCESS;
  if (s->pinned) {
    rc = pinned_call2(s, VCPU_OP_GET_SIMD_REG, reg, 0, 0, &lo, &hi, NULL);
  } else {
    hv_simd_fp_uchar16_t qv;
    memset(&qv, 0, sizeof(qv));
    rc = hv_vcpu_get_simd_fp_reg(s->vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + reg), &qv);
    if (rc == HV_SUCCESS) memcpy(&lo, &qv, 8);
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_get_simd_fp_reg", rc);
    return 0;
  }
  return lo;
}

uint64_t vhv_vcpu_get_simd_hi(int64_t handle, uint32_t reg) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s || reg >= 32) return 0;
  uint64_t lo = 0, hi = 0;
  hv_return_t rc = HV_SUCCESS;
  if (s->pinned) {
    rc = pinned_call2(s, VCPU_OP_GET_SIMD_REG, reg, 0, 0, &lo, &hi, NULL);
  } else {
    hv_simd_fp_uchar16_t qv;
    memset(&qv, 0, sizeof(qv));
    rc = hv_vcpu_get_simd_fp_reg(s->vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + reg), &qv);
    if (rc == HV_SUCCESS) memcpy(&hi, ((const unsigned char *)&qv) + 8, 8);
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_get_simd_fp_reg", rc);
    return 0;
  }
  return hi;
}

int64_t vhv_vcpu_set_simd(int64_t handle, uint32_t reg, uint64_t lo, uint64_t hi) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s || reg >= 32) return -1;
  hv_return_t rc = HV_SUCCESS;
  if (s->pinned) {
    rc = pinned_call2(s, VCPU_OP_SET_SIMD_REG, reg, lo, hi, NULL, NULL, NULL);
  } else {
    hv_simd_fp_uchar16_t qv;
    memcpy(&qv, &lo, 8);
    memcpy(((unsigned char *)&qv) + 8, &hi, 8);
    rc = hv_vcpu_set_simd_fp_reg(s->vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + reg), qv);
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_set_simd_fp_reg", rc);
    return -1;
  }
  return 0;
}

uint64_t vhv_vcpu_get_sys_reg(int64_t handle, uint32_t sys_reg) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return 0;
  uint64_t val = 0;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_GET_SYS_REG, sys_reg, 0, &val, NULL)
                             : hv_vcpu_get_sys_reg(s->vcpu, (hv_sys_reg_t)sys_reg, &val);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_get_sys_reg", rc);
    return 0;
  }
  return val;
}

int64_t vhv_vcpu_set_sys_reg(int64_t handle, uint32_t sys_reg, uint64_t val) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_SET_SYS_REG, sys_reg, val, NULL, NULL)
                             : hv_vcpu_set_sys_reg(s->vcpu, (hv_sys_reg_t)sys_reg, val);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_set_sys_reg", rc);
    return -1;
  }
  return 0;
}

int64_t vhv_vcpu_set_vtimer_mask(int64_t handle, int64_t masked) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_SET_VTIMER_MASK, 0, masked ? 1 : 0, NULL, NULL)
                             : hv_vcpu_set_vtimer_mask(s->vcpu, masked != 0);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_set_vtimer_mask", rc);
    return -1;
  }
  return 0;
}

// Guest CNTVCT_EL0 = mach_absolute_time() - vtimer offset (both in 24 MHz ticks on Apple
// Silicon). Snapshots save the guest count and restore the offset so guest time resumes
// where it stopped instead of jumping backwards in a new process.
// Returns UINT64_MAX on error (see vhv_last_error).
uint64_t vhv_vcpu_get_vtimer_offset(int64_t handle) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return UINT64_MAX;
  uint64_t val = 0;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_GET_VTIMER_OFFSET, 0, 0, &val, NULL)
                             : hv_vcpu_get_vtimer_offset(s->vcpu, &val);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_get_vtimer_offset", rc);
    return UINT64_MAX;
  }
  return val;
}

int64_t vhv_vcpu_set_vtimer_offset(int64_t handle, uint64_t offset) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return -1;
  hv_return_t rc = s->pinned ? pinned_call(s, VCPU_OP_SET_VTIMER_OFFSET, 0, offset, NULL, NULL)
                             : hv_vcpu_set_vtimer_offset(s->vcpu, offset);
  if (rc != HV_SUCCESS) {
    set_err("hv_vcpu_set_vtimer_offset", rc);
    return -1;
  }
  return 0;
}

// GIC CPU-interface (ICC_*_EL1) registers are per-vCPU and are NOT part of hv_gic_state:
// hv_gic_set_state() requires the VMM to restore them. Returns UINT64_MAX on error.
uint64_t vhv_vcpu_get_icc_reg(int64_t handle, uint32_t reg) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s || !s->pinned) return UINT64_MAX;
  uint64_t val = 0;
  hv_return_t rc = pinned_call(s, VCPU_OP_GET_ICC_REG, reg, 0, &val, NULL);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_get_icc_reg", rc);
    return UINT64_MAX;
  }
  return val;
}

int64_t vhv_vcpu_set_icc_reg(int64_t handle, uint32_t reg, uint64_t val) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s || !s->pinned) return -1;
  hv_return_t rc = pinned_call(s, VCPU_OP_SET_ICC_REG, reg, val, NULL, NULL);
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_set_icc_reg", rc);
    return -1;
  }
  return 0;
}

uint64_t vhv_host_abs_time(void) {
  return mach_absolute_time();
}

uint64_t vhv_vcpu_get_redist_base(int64_t handle) {
  vcpu_slot *s = get_vcpu(handle);
  if (!s) return 0;
  uint64_t val = 0;
  hv_return_t rc;
  if (s->pinned) {
    rc = pinned_call(s, VCPU_OP_GET_REDIST_BASE, 0, 0, &val, NULL);
  } else {
    hv_ipa_t addr = 0;
    rc = hv_gic_get_redistributor_base(s->vcpu, &addr);
    val = (uint64_t)addr;
  }
  if (rc != HV_SUCCESS) {
    set_err("hv_gic_get_redistributor_base", rc);
    return 0;
  }
  return val;
}

static _Atomic int64_t g_mem_pressure = 0;
static dispatch_source_t g_mem_pressure_src = NULL;

static int64_t query_sysctl_mem_pressure(void) {
  int val = 1;
  size_t sz = sizeof(val);
  if (sysctlbyname("kern.memorystatus_vm_pressure_level", &val, &sz, NULL, 0) != 0) {
    return -1;
  }
  // macOS kern.memorystatus_vm_pressure_level: 1=Normal, 2=Warn (Yellow), 4=Critical (Red).
  if (val >= 4) return 2;
  if (val >= 2) return 1;
  return 0;
}

int64_t vhv_mem_pressure_init(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    int64_t initial = query_sysctl_mem_pressure();
    if (initial >= 0) {
      atomic_store_explicit(&g_mem_pressure, initial, memory_order_relaxed);
    }
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    unsigned long mask = DISPATCH_MEMORYPRESSURE_NORMAL |
                         DISPATCH_MEMORYPRESSURE_WARN |
                         DISPATCH_MEMORYPRESSURE_CRITICAL;
    g_mem_pressure_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, mask, q);
    if (g_mem_pressure_src) {
      dispatch_source_set_event_handler(g_mem_pressure_src, ^{
        unsigned long data = dispatch_source_get_data(g_mem_pressure_src);
        int64_t lvl = 0;
        if (data & DISPATCH_MEMORYPRESSURE_CRITICAL) {
          lvl = 2;
        } else if (data & DISPATCH_MEMORYPRESSURE_WARN) {
          lvl = 1;
        }
        atomic_store_explicit(&g_mem_pressure, lvl, memory_order_relaxed);
      });
      dispatch_resume(g_mem_pressure_src);
    }
  });
  return g_mem_pressure_src ? 0 : -1;
}

int64_t vhv_mem_pressure_level(void) {
  int64_t live = query_sysctl_mem_pressure();
  if (live >= 0) {
    atomic_store_explicit(&g_mem_pressure, live, memory_order_relaxed);
    return live;
  }
  return atomic_load_explicit(&g_mem_pressure, memory_order_relaxed);
}

int64_t vhv_apfs_clonefile(const char *src, const char *dst) {
  if (!src || !dst) {
    set_errno_err("clonefile", EINVAL);
    return -1;
  }
  if (clonefile(src, dst, 0) == 0) {
    return 0;
  }
  if (errno == EEXIST) {
    // Atomically replace existing destination via a sibling temp clone.
    char tmp[1024];
    int n = snprintf(tmp, sizeof(tmp), "%s.visor_clone_%d", dst, (int)getpid());
    if (n > 0 && (size_t)n < sizeof(tmp)) {
      unlink(tmp);
      if (clonefile(src, tmp, 0) == 0) {
        if (rename(tmp, dst) == 0) {
          return 0;
        }
        int saved = errno;
        unlink(tmp);
        set_errno_err("rename", saved);
        return -1;
      }
    }
  }
  set_errno_err("clonefile", errno);
  return -1;
}

static _Atomic int64_t g_tty_winch = 0;

static void tty_winch_handler(int sig) {
  (void)sig;
  atomic_store_explicit(&g_tty_winch, 1, memory_order_relaxed);
}

int64_t vhv_tty_size(void) {
  struct winsize ws;
  for (int fd = 0; fd <= 2; fd++) {
    memset(&ws, 0, sizeof(ws));
    if (ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0) {
      return (((int64_t)ws.ws_col) << 16) | (int64_t)ws.ws_row;
    }
  }
  return 0;
}

void vhv_tty_watch_winch(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = tty_winch_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESTART;
  sigaction(SIGWINCH, &sa, NULL);
}

int64_t vhv_tty_poll_winch(void) {
  return atomic_exchange_explicit(&g_tty_winch, 0, memory_order_relaxed);
}

int64_t vhv_tty_poll_stdin(int64_t timeout_ms) {
  struct pollfd pfd;
  pfd.fd = STDIN_FILENO;
  pfd.events = POLLIN;
  pfd.revents = 0;
  int rc = poll(&pfd, 1, (int)timeout_ms);
  if (rc < 0) {
    if (errno == EINTR) return 0;
    return -1;
  }
  if (rc == 0) return 0;
  if (pfd.revents & POLLIN) return 1;
  if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) return -1;
  return 0;
}

int64_t vhv_write_fd(int64_t fd, const unsigned char *data, int64_t n) {
  while (n > 0) {
    ssize_t w = write((int)fd, data, (size_t)n);
    if (w > 0) {
      data += w;
      n -= w;
    } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      struct pollfd pfd = {.fd = (int)fd, .events = POLLOUT, .revents = 0};
      (void)poll(&pfd, 1, 1000);
    } else if (w == 0 || errno != EINTR) {
      return -1;
    }
  }
  return 0;
}

void vhv_set_thread_qos_interactive(void) {
  (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

const char *vhv_host_cpu_brand(void) {
  static char brand[128] = {0};
  static int loaded = 0;
  if (!loaded) {
    size_t len = sizeof(brand) - 1;
    if (sysctlbyname("machdep.cpu.brand_string", brand, &len, NULL, 0) != 0) {
      brand[0] = '\0';
    } else {
      brand[sizeof(brand) - 1] = '\0';
    }
    loaded = 1;
  }
  return brand;
}

#define MAX_GPU_SURFACES 256

typedef struct {
  int used;
  int64_t width;
  int64_t height;
  unsigned char *pixels;
} gpu_surface;

static gpu_surface g_surfaces[MAX_GPU_SURFACES];
static pthread_mutex_t g_surf_mu = PTHREAD_MUTEX_INITIALIZER;

int64_t vhv_surf_create(int64_t width, int64_t height) {
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return -1;
  uint64_t total = (uint64_t)width * (uint64_t)height * 4ull;
  if (total == 0 || total > GPA_GATHER_BUF_CAP) return -1;
  unsigned char *buf = (unsigned char *)calloc(1, (size_t)total);
  if (!buf) return -1;
  pthread_mutex_lock(&g_surf_mu);
  int64_t slot = -1;
  for (int i = 0; i < MAX_GPU_SURFACES; i++) {
    if (!g_surfaces[i].used) {
      g_surfaces[i].used = 1;
      g_surfaces[i].width = width;
      g_surfaces[i].height = height;
      g_surfaces[i].pixels = buf;
      slot = i;
      break;
    }
  }
  pthread_mutex_unlock(&g_surf_mu);
  if (slot < 0) {
    free(buf);
  }
  return slot;
}

void vhv_surf_destroy(int64_t surf_id) {
  if (surf_id < 0 || surf_id >= MAX_GPU_SURFACES) return;
  unsigned char *buf = NULL;
  pthread_mutex_lock(&g_surf_mu);
  if (g_surfaces[surf_id].used) {
    buf = g_surfaces[surf_id].pixels;
    g_surfaces[surf_id].used = 0;
    g_surfaces[surf_id].width = 0;
    g_surfaces[surf_id].height = 0;
    g_surfaces[surf_id].pixels = NULL;
  }
  pthread_mutex_unlock(&g_surf_mu);
  if (buf) free(buf);
}

vhv_bytes vhv_surf_transfer_2d(int64_t surf_id, const unsigned char *entries, int64_t entries_len,
                               uint64_t src_off, int64_t stride,
                               int64_t rx, int64_t ry, int64_t rw, int64_t rh,
                               int64_t return_rect) {
  vhv_bytes out = {NULL, 0};
  if (surf_id < 0 || surf_id >= MAX_GPU_SURFACES) return out;
  if (!entries || entries_len < 16 || stride <= 0 || rx < 0 || ry < 0 || rw <= 0 || rh <= 0) {
    return out;
  }
  pthread_mutex_lock(&g_surf_mu);
  gpu_surface *sf = &g_surfaces[surf_id];
  if (!sf->used || !sf->pixels || rx + rw > sf->width || ry + rh > sf->height) {
    pthread_mutex_unlock(&g_surf_mu);
    return out;
  }
  int64_t row_bytes = rw * 4;
  int64_t surf_stride = sf->width * 4;
  uint64_t total_u64 = (uint64_t)row_bytes * (uint64_t)rh;
  unsigned char *ret_buf = NULL;
  if (return_rect && total_u64 > 0 && total_u64 <= GPA_GATHER_BUF_CAP) {
    if (!tls_gather_buf) {
      unsigned char *b = mmap(NULL, GPA_GATHER_BUF_CAP, PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANON, -1, 0);
      if (b != MAP_FAILED) tls_gather_buf = b;
    }
    ret_buf = tls_gather_buf;
  }
  int64_t count = entries_len / 16;
  int64_t e_idx = 0;
  uint64_t e_pos = 0;
  int64_t ret_off = 0;
  for (int64_t r = 0; r < rh; r++) {
    uint64_t need_off = src_off + (uint64_t)r * (uint64_t)stride;
    int64_t rem = row_bytes;
    unsigned char *dst = sf->pixels + ((uint64_t)(ry + r) * (uint64_t)surf_stride) + ((uint64_t)rx * 4ull);
    while (e_idx < count) {
      uint32_t elen32 = 0;
      memcpy(&elen32, entries + e_idx * 16 + 8, 4);
      uint64_t elen = (uint64_t)elen32;
      if (e_pos + elen > need_off) break;
      e_pos += elen;
      e_idx++;
    }
    int64_t cur_i = e_idx;
    uint64_t cur_pos = e_pos;
    unsigned char *row_dst = dst;
    while (cur_i < count && rem > 0) {
      uint64_t eaddr = 0;
      uint32_t elen32 = 0;
      memcpy(&eaddr, entries + cur_i * 16, 8);
      memcpy(&elen32, entries + cur_i * 16 + 8, 4);
      uint64_t elen = (uint64_t)elen32;
      if (elen > 0 && need_off < cur_pos + elen) {
        uint64_t in_e = need_off - cur_pos;
        uint64_t avail = elen - in_e;
        int64_t take = ((uint64_t)rem < avail) ? rem : (int64_t)avail;
        gpa_copy_out(row_dst, eaddr + in_e, (size_t)take);
        row_dst += take;
        need_off += (uint64_t)take;
        rem -= take;
      }
      cur_pos += elen;
      cur_i++;
    }
    if (rem > 0) {
      memset(row_dst, 0, (size_t)rem);
    }
    if (ret_buf) {
      memcpy(ret_buf + ret_off, dst, (size_t)row_bytes);
      ret_off += row_bytes;
    }
  }
  pthread_mutex_unlock(&g_surf_mu);
  if (ret_buf) {
    out.p = ret_buf;
    out.n = (int64_t)total_u64;
  }
  return out;
}

vhv_bytes vhv_surf_read_rect(int64_t surf_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  vhv_bytes out = {NULL, 0};
  if (surf_id < 0 || surf_id >= MAX_GPU_SURFACES) return out;
  if (sx < 0 || sy < 0 || sw <= 0 || sh <= 0) return out;
  pthread_mutex_lock(&g_surf_mu);
  gpu_surface *sf = &g_surfaces[surf_id];
  if (!sf->used || !sf->pixels || sx + sw > sf->width || sy + sh > sf->height) {
    pthread_mutex_unlock(&g_surf_mu);
    return out;
  }
  uint64_t total = (uint64_t)sw * (uint64_t)sh * 4ull;
  if (total == 0 || total > GPA_GATHER_BUF_CAP) {
    pthread_mutex_unlock(&g_surf_mu);
    return out;
  }
  if (!tls_gather_buf) {
    unsigned char *b = mmap(NULL, GPA_GATHER_BUF_CAP, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANON, -1, 0);
    if (b == MAP_FAILED) {
      pthread_mutex_unlock(&g_surf_mu);
      return out;
    }
    tls_gather_buf = b;
  }
  if (sx == 0 && sw == sf->width) {
    uint64_t off = (uint64_t)sy * (uint64_t)sf->width * 4ull;
    memcpy(tls_gather_buf, sf->pixels + off, (size_t)total);
  } else {
    uint64_t src_stride = (uint64_t)sf->width * 4ull;
    uint64_t row_bytes = (uint64_t)sw * 4ull;
    const unsigned char *src = sf->pixels + (uint64_t)sy * src_stride + (uint64_t)sx * 4ull;
    unsigned char *dst = tls_gather_buf;
    for (int64_t r = 0; r < sh; r++) {
      memcpy(dst, src, (size_t)row_bytes);
      src += src_stride;
      dst += row_bytes;
    }
  }
  pthread_mutex_unlock(&g_surf_mu);
  out.p = tls_gather_buf;
  out.n = (int64_t)total;
  return out;
}

int64_t vhv_surf_has_nonzero(int64_t surf_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh) {
  if (surf_id < 0 || surf_id >= MAX_GPU_SURFACES) return 0;
  if (sx < 0 || sy < 0 || sw <= 0 || sh <= 0) return 0;
  pthread_mutex_lock(&g_surf_mu);
  gpu_surface *sf = &g_surfaces[surf_id];
  if (!sf->used || !sf->pixels || sx + sw > sf->width || sy + sh > sf->height) {
    pthread_mutex_unlock(&g_surf_mu);
    return 0;
  }
  int64_t step_y = (sh >= 16) ? (sh / 16) : 1;
  int64_t step_x = (sw >= 16) ? (sw / 16) : 1;
  uint64_t stride = (uint64_t)sf->width * 4ull;
  int64_t found = 0;
  for (int64_t dy = 0; dy < sh && !found; dy += step_y) {
    const unsigned char *row = sf->pixels + (uint64_t)(sy + dy) * stride;
    for (int64_t dx = 0; dx < sw; dx += step_x) {
      const unsigned char *px = row + (uint64_t)(sx + dx) * 4ull;
      if (px[0] != 0 || px[1] != 0 || px[2] != 0) {
        found = 1;
        break;
      }
    }
  }
  pthread_mutex_unlock(&g_surf_mu);
  return found;
}
