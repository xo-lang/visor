# ADR 0029: VirtIO-Balloon Free Page Reporting (`VIRTIO_BALLOON_F_FREE_PAGE_REPORTING`)

- **Status:** Accepted (2026-12-19)

## Context

Visor's `VirtioBalloon` device (`virtio/balloon.xo`) previously supported only host-driven `inflateq`/`deflateq` driven by macOS `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` (`vmm/balloon_policy.xo`). That meant an idle Linux sandbox that had peaked at 2–8 GiB during a build held onto its entire peak host RSS indefinitely until macOS entered `Warn` or `Critical` memory pressure. Furthermore, `visor-sandbox-init` did not `modprobe virtio_balloon`, leaving the balloon device unbound in sandboxes.

## Decision

1. **Negotiate `VIRTIO_BALLOON_F_FREE_PAGE_REPORTING` (feature bit 5) and `reporting_vq` (`virtio/balloon.xo`):**
   - Offer `BALLOON_F_DEFLATE_ON_OOM | BALLOON_F_FREE_PAGE_REPORTING` with 3 virtqueues (`0 = inflateq`, `1 = deflateq`, `2 = reporting_vq`; per VirtIO 1.2 §5.5.2, absent optional queues `statsq` and `free_page_vq` are omitted so `reporting_vq` is queue index 2).
   - Process `reporting_vq` descriptor chains directly as `(gpa = d.addr, len = d.len)` free guest RAM ranges (unlike `inflateq`, which passes arrays of 32-bit PFNs).
   - Align each reported range inward to Apple Silicon 16 KiB host pages (`start = align_up(d.addr, 16384)`, `end = align_down(d.addr + d.len, 16384)`) so partial 16 KiB host pages that may contain live 4 KiB guest pages are never discarded.
   - Track `reported_reclaimed_16k_count` alongside `reclaimed_16k_count` (included in `BalloonState` with default `0` for snapshot compatibility).

2. **Load `virtio_balloon` automatically in sandboxes (`vmm/sandbox.xo`):**
   - Add `virtio_balloon` to the `modprobe` loop in `build_sandbox_init_script()` (`virtio_balloon.ko` is already bundled in Alpine's `initramfs-virt`).

3. **Immediate macOS RSS reclamation (`hv/visor_hv.c`):**
   - On macOS (XNU), `madvise(MADV_DONTNEED)` only marks pages inactive lazily and does **not** drop host `RSS` until memory pressure (see [gotchas/macos-madvise-dontneed-keeps-rss.md](../gotchas/macos-madvise-dontneed-keeps-rss.md)).
   - For 16 KiB-aligned ranges in `vhv_mem_madvise_dontneed`, unmap the IPA sub-range (`hv_vm_unmap`), replace the anonymous pages in-place with fresh demand-paged zero-fill pages (`mmap(..., MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0)`), and re-map the IPA range (`hv_vm_map`), falling back to `madvise(MADV_DONTNEED)` if unmap is unavailable.

## Consequences

- **Positive:**
  - Verified live in a 4 GiB Debian sandbox (`Linux 7.3.7-1-virt`, `dmesg`: `Free page reporting enabled`):
    - Baseline idle host RSS: **349 MiB**
    - Peak RSS (2.5 GiB dirty `mmap` in guest): **2,929 MiB**
    - After freeing in guest (no host memory pressure): **2,315 MiB** (+2s) → **1,675 MiB** (+4s) → **1,035 MiB** (+6s) → **580 MiB** (+10s), reclaiming **>2.3 GiB** back to macOS automatically.
    - Verified re-allocating and checking every 4 KiB page of a subsequent 2 GiB buffer (`REALLOC_VERIFY_OK`) succeeds with zero corruption.
- **Trade-offs:**
  - Linux's `page_reporting` workqueue runs on a 2-second cadence (`PAGE_REPORTING_DELAY = 2 * HZ`) and reports `pageblock_order` (2 MiB) free blocks, so full RSS recovery after a multi-GiB burst takes ~6–10 seconds.

## Alternatives Considered

- **`madvise(MADV_DONTNEED)` / `madvise(MADV_FREE)` alone:** Observed on macOS that neither drops host `RSS` (`2683 MiB -> 2684 MiB`) when idle, defeating the goal of returning memory without waiting for macOS memory pressure.
- **Periodic host-driven balloon inflation when idle:** Risks OOM-killing guest processes or thrashing page cache when a burst starts; guest-driven free page reporting only reports truly free buddy pages.
