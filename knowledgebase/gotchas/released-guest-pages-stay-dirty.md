# Released Guest Pages Stay Dirty and macOS Swaps Them

- **Status:** Observed 2026-12-28 (macOS 27.2, Apple Silicon)

## Symptom

The guest returned memory (balloon or free page reporting), `footprint` showed it as `Reclaimable`, and all looked well as long as the Mac had memory. Once macOS was short of it, the footprint of the VM grew again without the guest using more, and the difference was `Swapped`. `mach_vm_page_range_query` on a 28 GiB guest with 2 GB in use: 13 to 24 GB of released pages were compressed or in swap.

## Cause

`madvise(MADV_FREE_REUSABLE)` marks a page clean only through the calling process's own mapping. A page that a vCPU wrote through stage 2 has none, so it stays dirty, and macOS has to keep its contents. Memory that the process itself had written or read was fine, which hid this in tests that fill the memory from the host.

Seen in isolation: 256 MB written by a vCPU and released once, then memory pressure: 254 MB compressed. The same written by the host: 0.

These did not help: `MADV_ZERO` or `MADV_FREE_REUSE` before it, `MADV_FREE`, `VM_BEHAVIOR_DONTNEED`, the release before `hv_vm_unmap`. `mmap(MAP_FIXED)` and `mach_vm_allocate` with `VM_FLAGS_OVERWRITE` do, but split the RAM into one region per call.

## Fix

`vhv_mem_madvise_dontneed` (`hv/visor_hv.c`), between `hv_vm_unmap` and `hv_vm_map`:

1. Read a byte of each page that is resident (`map_resident_pages`). Others must not be read: that would allocate them or bring them back from swap.
2. `madvise(MADV_FREE_REUSABLE)`.
3. `mprotect` to `PROT_NONE` and back, which drops the mapping again. Otherwise a page that the guest uses later counts twice (see [hv-vm-map-stage1-stage2-double-footprint.md](hv-vm-map-stage1-stage2-double-footprint.md)).

A host thread that touched the range during step 3 would crash. The guest has given the range up at this point, so no device request points to it.

`scripts/test-reclaim.sh` checks this without memory pressure: right after the release no page may have `VM_PAGE_QUERY_PAGE_DIRTY`.
