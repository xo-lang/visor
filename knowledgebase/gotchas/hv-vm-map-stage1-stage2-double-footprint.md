# `hv_vm_map` Stage-1 + Stage-2 Double-Counts `phys_footprint`, and `mmap(MAP_FIXED)` Fragments VM Regions

- **Status:** Observed 2026-12-20

## Symptom

Under heavy VirtIO-BLK I/O + guest page cache churn on a 24 GiB Linux sandbox (and reproduced on a 4 GiB sandbox with a 2.5 GiB `dd` + `cat` workload):
1. `vmmap --summary` reported `Physical footprint: 5.3G` (`ps RSS: 5.3G`) on a 4 GiB VM (and `29.1G` peak on a 24 GiB VM) — roughly **2×** `shared memory` resident (`2.5G`), even though `footprint` showed only `2.1G` actual dirty physical pages.
2. Guest RAM fragmented into **977** (and **7,883** on the 24 GiB pilot) non-coalesced `shared memory` VM regions.

## Root Cause

1. **XNU Stage-1 + Stage-2 double-counting:** On Apple Silicon `Hypervisor.framework`, when a guest vCPU faults a 16 KiB page via Stage-2 (`hv_vm_map`), XNU charges `+16 KiB` to the VMM process's `phys_footprint` and `resident_size`. When the host process *also* faults that exact same page into its own Stage-1 pmap (e.g., VirtIO-BLK `pread`/`pwrite` directly into `r->host`), XNU charges **another `+16 KiB`** to the same process (even with `MAP_SHARED | MAP_ANON` or `vm_allocate`).
2. **VM region fragmentation:** Using `mmap(..., MAP_FIXED)` to reclaim each 2 MiB balloon report replaced each sub-range with a distinct `vm_object`, preventing XNU from coalescing adjacent `vm_map_entry` regions.

## Fix

1. **Stage-1-fault-free VirtIO-BLK DMA (`vhv_disk_read_gpa` / `vhv_disk_write_gpa` in `hv/visor_hv.c`):** Use `mach_vm_write` (12.7 GB/s) and `mach_vm_read_overwrite` (15.4 GB/s) with a 256 KiB thread-local bounce buffer so host disk I/O never faults guest RAM pages into `visor`'s Stage-1 pmap.
2. **In-place reclamation with `MADV_ZERO` (`hv/visor_hv.c`):** In `vhv_mem_madvise_dontneed`, replace `mmap(MAP_FIXED)` with `hv_vm_unmap(ipa, len)` + `madvise(addr, len, MADV_ZERO)` + `hv_vm_map(addr, ipa, len, hv_flags)` (keeping `mmap(MAP_FIXED)` only as a fallback if `MADV_ZERO` fails), and coalesce contiguous reported ranges in `virtio/balloon.xo`.

Verified live on a 4 GiB Debian sandbox (2.5 GiB disk write+read + 2× 2 GiB mmap churn):
- Peak `Physical footprint`: **5.3G → 2.8G** (strictly 1×; `shared memory` stayed at `57.9M` through 5 GiB of disk I/O).
- `shared memory` VM regions: **977 → 37** (flat, zero fragmentation).
- Idle after `drop_caches` + churn: **`Physical footprint: 360.6M`**, **`ps RSS: 368 MiB`**.
