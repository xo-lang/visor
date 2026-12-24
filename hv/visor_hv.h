// Thin C shim over Apple Hypervisor.framework for Xo's `use c`.
// All VMM logic lives in Xo; this header only exposes flat C calls and structs.
#ifndef VISOR_HV_H
#define VISOR_HV_H

#include <stdint.h>

typedef struct vhv_bytes {
  const void *p;
  int64_t n;
} vhv_bytes;

typedef struct vhv_mut_bytes {
  void *p;
  int64_t n;
} vhv_mut_bytes;

typedef struct vhv_gic_params {
  int64_t status;
  uint64_t dist_size;
  uint64_t dist_align;
  uint64_t redist_region_size;
  uint64_t redist_size;
  uint64_t redist_align;
  uint64_t msi_size;
  uint64_t msi_align;
  uint32_t spi_base;
  uint32_t spi_count;
  uint32_t vtimer_intid;
  uint32_t ptimer_intid;
} vhv_gic_params;

typedef struct vhv_exit {
  int64_t status;
  uint32_t reason;
  uint32_t _pad;
  uint64_t syndrome;
  uint64_t va;
  uint64_t pa;
} vhv_exit;

typedef struct vhv_step_out {
  int64_t status;
  uint32_t reason;
  uint32_t has_mmu_regs;
  uint64_t syndrome;
  uint64_t va;
  uint64_t pa;
  uint64_t pc;
  uint64_t srt_val;
  uint64_t x0;
  uint64_t x1;
  uint64_t x2;
  uint64_t x3;
  uint64_t sctlr;
  uint64_t tcr;
  uint64_t ttbr0;
  uint64_t ttbr1;
} vhv_step_out;

// Last error message from a failed vhv_* call ("" if none).
const char *vhv_last_error(void);

// Host page size in bytes (16384 on Apple Silicon).
int64_t vhv_page_size(void);

// VM lifecycle (0 = success, negative = error).
int64_t vhv_vm_max_vcpus(void);
int64_t vhv_vm_create(void);
int64_t vhv_vm_create_ex(int64_t ipa_4kb);
int64_t vhv_vm_destroy(void);

// Hardware GICv3 (macOS 15+). Call vhv_gic_create after vhv_vm_create and
// before any vhv_vcpu_create.
vhv_gic_params vhv_gic_query(void);
int64_t vhv_gic_create(uint64_t dist_base, uint64_t redist_base,
                       uint64_t msi_base, uint32_t msi_intid_base,
                       uint32_t msi_intid_count);
int64_t vhv_gic_set_spi(uint32_t intid, int64_t level);
int64_t vhv_gic_send_msi(uint64_t msi_addr, uint32_t intid);
int64_t vhv_gic_reset(void);
vhv_bytes vhv_gic_save_state(void);
int64_t vhv_gic_restore_state(int64_t flags, const unsigned char *data, int64_t n);

// Guest memory regions (handles are 1-based; 0 = failure).
// flags bitmask: 1 = READ, 2 = WRITE, 4 = EXEC.
int64_t vhv_mem_alloc(uint64_t ipa, uint64_t size, uint32_t flags);
int64_t vhv_mem_free(int64_t handle);
int64_t vhv_mem_load_file(int64_t handle, uint64_t offset, const char *path);
vhv_bytes vhv_mem_read_bytes(int64_t handle, uint64_t offset, int64_t n);
vhv_mut_bytes vhv_mem_mut_bytes(int64_t handle, uint64_t offset, int64_t n);
int64_t vhv_mem_madvise_dontneed(int64_t handle, uint64_t offset, uint64_t len);
int64_t vhv_mem_is_zero(int64_t handle, uint64_t offset, uint64_t len);

// Guest Physical Address (GPA) helpers across all mapped regions (used by VirtIO DMA).
vhv_bytes vhv_gpa_read(uint64_t ipa, int64_t n);
vhv_bytes vhv_gpa_gather(const unsigned char *entries, int64_t entries_len,
                         uint64_t src_off, int64_t total_len);
vhv_bytes vhv_gpa_gather_rect(const unsigned char *entries, int64_t entries_len,
                              uint64_t src_off, int64_t stride,
                              int64_t row_bytes, int64_t rows);
vhv_mut_bytes vhv_gpa_mut_bytes(uint64_t ipa, int64_t n);

// Sparse file-backed disk I/O (1-based handle; 0 = failure).
int64_t vhv_disk_open(const char *path, int64_t read_only);
int64_t vhv_disk_close(int64_t handle);
uint64_t vhv_disk_size(int64_t handle);
vhv_bytes vhv_disk_read(int64_t handle, uint64_t offset, int64_t n);
int64_t vhv_disk_write(int64_t handle, uint64_t offset, const unsigned char *data, int64_t n);
int64_t vhv_disk_flush(int64_t handle);
int64_t vhv_disk_discard(int64_t handle, uint64_t offset, uint64_t len);
int64_t vhv_disk_read_gpa(int64_t handle, uint64_t disk_off, uint64_t gpa, int64_t n);
int64_t vhv_disk_write_gpa(int64_t handle, uint64_t disk_off, uint64_t gpa, int64_t n);
int64_t vhv_disk_create_sparse(uint64_t size_bytes, const char *path);
int64_t vhv_disk_resize_sparse(uint64_t size_bytes, const char *path);

// vCPU lifecycle (handles are 1-based; 0 = failure).
// vhv_vcpu_create binds to the calling OS thread; vhv_vcpu_create_pinned spawns
// a dedicated owning pthread so any Xo M:N worker task can safely drive the vCPU.
int64_t vhv_vcpu_create(void);
int64_t vhv_vcpu_create_pinned(void);
int64_t vhv_vcpu_destroy(int64_t handle);
vhv_exit vhv_vcpu_run(int64_t handle);
vhv_step_out vhv_vcpu_step(int64_t handle, uint32_t set_pc, uint64_t next_pc,
                           uint32_t wr_reg, uint64_t wr_val, int64_t unmask_vtimer);
int64_t vhv_vcpu_exit_one(int64_t handle);

// General registers: 0..30 = X0..X30, 31 = PC, 32 = FPCR, 33 = FPSR, 34 = CPSR.
uint64_t vhv_vcpu_get_reg(int64_t handle, uint32_t reg);
int64_t vhv_vcpu_set_reg(int64_t handle, uint32_t reg, uint64_t val);

// SIMD/FP registers: 0..31 = Q0..Q31 (128-bit little-endian split into lo/hi u64).
uint64_t vhv_vcpu_get_simd_lo(int64_t handle, uint32_t reg);
uint64_t vhv_vcpu_get_simd_hi(int64_t handle, uint32_t reg);
int64_t vhv_vcpu_set_simd(int64_t handle, uint32_t reg, uint64_t lo, uint64_t hi);

// System registers: pass Apple hv_sys_reg_t encoding (e.g. 0xc005 = MPIDR_EL1).
uint64_t vhv_vcpu_get_sys_reg(int64_t handle, uint32_t sys_reg);
int64_t vhv_vcpu_set_sys_reg(int64_t handle, uint32_t sys_reg, uint64_t val);

int64_t vhv_vcpu_set_vtimer_mask(int64_t handle, int64_t masked);
uint64_t vhv_vcpu_get_vtimer_offset(int64_t handle);
int64_t vhv_vcpu_set_vtimer_offset(int64_t handle, uint64_t offset);
uint64_t vhv_host_abs_time(void);
uint64_t vhv_vcpu_get_icc_reg(int64_t handle, uint32_t reg);
int64_t vhv_vcpu_set_icc_reg(int64_t handle, uint32_t reg, uint64_t val);
uint64_t vhv_vcpu_get_redist_base(int64_t handle);

// macOS host memory-pressure listener (0 = normal, 1 = warn, 2 = critical).
int64_t vhv_mem_pressure_init(void);
int64_t vhv_mem_pressure_level(void);

// Instant APFS copy-on-write file clone (returns 0 on success, -1 on error/non-APFS).
int64_t vhv_apfs_clonefile(const char *src, const char *dst);

// Host terminal helpers for interactive sandbox PTY passthrough.
// vhv_tty_size returns ((cols << 16) | rows), or 0 if not attached to a TTY.
int64_t vhv_tty_size(void);
void vhv_tty_watch_winch(void);
int64_t vhv_tty_poll_winch(void);
// Polls STDIN_FILENO for readability up to timeout_ms: 1 = ready, 0 = timeout, -1 = closed/error.
int64_t vhv_tty_poll_stdin(int64_t timeout_ms);
// Writes all n bytes to fd, waiting while it is full. 0, or -1 when it cannot take them.
int64_t vhv_write_fd(int64_t fd, const unsigned char *data, int64_t n);

// Host CPU brand string (e.g. "Apple M5 Ultra") from sysctlbyname("machdep.cpu.brand_string").
const char *vhv_host_cpu_brand(void);

// Raises the calling OS thread to QOS_CLASS_USER_INTERACTIVE so macOS XNU schedules
// latency-critical vCPU and VirtIO I/O threads on Apple Silicon Performance (P) cores.
void vhv_set_thread_qos_interactive(void);

// Mutable host-side VirtIO-GPU 2D surfaces (avoids 4 MiB Xo Bytes CoW clones on partial blits).
int64_t vhv_surf_create(int64_t width, int64_t height);
void vhv_surf_destroy(int64_t surf_id);
vhv_bytes vhv_surf_transfer_2d(int64_t surf_id, const unsigned char *entries, int64_t entries_len,
                               uint64_t src_off, int64_t stride,
                               int64_t rx, int64_t ry, int64_t rw, int64_t rh,
                               int64_t return_rect);
vhv_bytes vhv_surf_read_rect(int64_t surf_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh);
int64_t vhv_surf_has_nonzero(int64_t surf_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh);

// VirtIO-GPU 3D (VirGL + Venus Vulkan on Metal + Neptune D3D11/DXGI on Metal) runtime-loaded backend.
// All GL/EGL/virglrenderer calls execute on a dedicated renderer pthread.
int64_t vhv_virgl_available(void);
int64_t vhv_virgl_init(void);
int64_t vhv_virgl_venus_available(void);
int64_t vhv_virgl_neptune_available(void);
void vhv_virgl_destroy(void);
void vhv_virgl_reset(void);
// Returns ((max_ver << 32) | max_size), or 0 if unavailable.
uint64_t vhv_virgl_get_capset_info(uint32_t capset_id);
vhv_bytes vhv_virgl_get_capset(uint32_t capset_id, uint32_t version, uint32_t max_size);
int64_t vhv_virgl_ctx_create(uint32_t ctx_id, const unsigned char *data, int64_t n);
int64_t vhv_virgl_ctx_create_with_flags(uint32_t ctx_id, uint32_t ctx_flags, const unsigned char *data, int64_t n);
void vhv_virgl_ctx_destroy(uint32_t ctx_id);
void vhv_virgl_ctx_attach_resource(uint32_t ctx_id, uint32_t res_id);
void vhv_virgl_ctx_detach_resource(uint32_t ctx_id, uint32_t res_id);
int64_t vhv_virgl_res_create_2d(uint32_t res_id, uint32_t format, uint32_t width, uint32_t height);
int64_t vhv_virgl_res_create_3d(uint32_t res_id, uint32_t target, uint32_t format, uint32_t bind,
                                uint32_t width, uint32_t height, uint32_t depth,
                                uint32_t array_size, uint32_t last_level,
                                uint32_t nr_samples, uint32_t flags);
int64_t vhv_virgl_res_create_blob(uint32_t res_id, uint32_t ctx_id, uint32_t blob_mem, uint32_t blob_flags,
                                  uint64_t blob_id, uint64_t size, const unsigned char *entries, int64_t entries_len);
// Maps blob into guest IPA via hv_vm_map; returns map_info (>= 1) on success or negative error.
int64_t vhv_virgl_res_map_blob(uint32_t res_id, uint64_t ipa);
int64_t vhv_virgl_res_unmap_blob(uint32_t res_id);
void vhv_virgl_res_unref(uint32_t res_id);
int64_t vhv_virgl_res_attach_backing(uint32_t res_id, const unsigned char *entries, int64_t entries_len);
void vhv_virgl_res_detach_backing(uint32_t res_id);
int64_t vhv_virgl_transfer_to_host_2d(uint32_t res_id, uint64_t offset,
                                      uint32_t x, uint32_t y, uint32_t w, uint32_t h);
int64_t vhv_virgl_transfer_to_host_3d(uint32_t res_id, uint32_t ctx_id,
                                      uint32_t level, uint32_t stride, uint32_t layer_stride,
                                      uint32_t x, uint32_t y, uint32_t z,
                                      uint32_t w, uint32_t h, uint32_t d, uint64_t offset);
int64_t vhv_virgl_transfer_from_host_3d(uint32_t res_id, uint32_t ctx_id,
                                        uint32_t level, uint32_t stride, uint32_t layer_stride,
                                        uint32_t x, uint32_t y, uint32_t z,
                                        uint32_t w, uint32_t h, uint32_t d, uint64_t offset);
int64_t vhv_virgl_submit_3d(uint32_t ctx_id, const unsigned char *cmd_buf, int64_t cmd_len);
void vhv_virgl_create_fence(uint32_t fence_id, uint32_t ctx_id);
int64_t vhv_virgl_ctx_create_fence(uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
void vhv_virgl_ctx_poll(uint32_t ctx_id);
int64_t vhv_virgl_is_ctx_fence_done(uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
uint64_t vhv_virgl_wait_fence_event(uint64_t last_seq, int64_t timeout_ms);
void vhv_virgl_poll(void);
vhv_bytes vhv_virgl_read_scanout_rgba(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh);
vhv_bytes vhv_virgl_read_blob_scanout(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                      int64_t stride, int64_t offset);
// Zero-copy GPU-to-GPU blit from VirGL scanout texture into a double-buffered IOSurface.
// Returns non-zero IOSurfaceID on success, or 0 on failure (caller falls back to read_scanout_rgba).
uint32_t vhv_virgl_present_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh);
// Fast IOSurface presentation for 3D blobs (GL-textured VirGL blit OR cached SHM -> IOSurface copy for Neptune/Venus).
uint32_t vhv_virgl_present_blob_iosurface(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                          int64_t stride, int64_t offset, int64_t is_bgra);
// Samples a 16x16 grid of the active 3D/blob scanout to check for any non-black RGB pixel.
int64_t vhv_virgl_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh);
int64_t vhv_virgl_blob_scanout_has_nonzero(uint32_t res_id, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
                                           int64_t stride, int64_t offset);
// Returns RGBA8 cursor pixels prefixed by 8-byte little-endian (u32 width, u32 height).
vhv_bytes vhv_virgl_read_cursor_rgba(uint32_t res_id);
const char *vhv_virgl_renderer_name(void);
// Live host 3D resource table counts: 0=blobs, 1=iovs, 2=proxy_ctxs, 3=ctx_fences, 4=shm_maps.
int64_t vhv_virgl_diag_count(int64_t which);

// Confined share file access (hv/visor_cfs.c, ADR 0020).
int64_t vhv_cfs_errno(void);
int64_t vhv_cfs_open_root(const char *path);
int64_t vhv_cfs_close(int64_t fd);
int64_t vhv_cfs_open(int64_t root, const char *rel, int64_t flags);
vhv_bytes vhv_cfs_stat(int64_t root, const char *rel);
vhv_bytes vhv_cfs_readdir(int64_t root, const char *rel);
int64_t vhv_cfs_mkdir(int64_t root, const char *rel, int64_t mode);
int64_t vhv_cfs_remove(int64_t root, const char *rel);
int64_t vhv_cfs_rename(int64_t root, const char *old_rel, const char *new_rel, int64_t flags);
int64_t vhv_cfs_clone(int64_t root, const char *rel, const char *dst);
vhv_bytes vhv_cfs_readlink(int64_t root, const char *rel);
int64_t vhv_cfs_symlink(int64_t root, const char *target, const char *rel);
int64_t vhv_cfs_chmod(int64_t root, const char *rel, int64_t mode);

// Detaches a persistent background daemon from its controlling terminal (setsid).
int64_t vhv_detach_session(void);

#endif
