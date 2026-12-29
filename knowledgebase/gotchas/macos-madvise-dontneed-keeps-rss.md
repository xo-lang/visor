# macOS `madvise(MADV_DONTNEED)` Does Not Drop Host RSS

- **Status:** Observed 2026-12-19

The current release sequence is in [released-guest-pages-stay-dirty.md](released-guest-pages-stay-dirty.md).

## Symptom

After enabling `VIRTIO_BALLOON_F_FREE_PAGE_REPORTING` in a 4 GiB Linux sandbox and allocating/freeing 2.25 GiB in the guest, Linux reported >2.4 GiB of freed pages on `reporting_vq` (`balloon_reclaimed_16k` increased from 40,320 to 153,984), and `madvise(addr, len, MADV_DONTNEED)` returned `0`, yet host `visor` RSS (`ps -o rss=`) remained flat at **2,684 MiB** instead of dropping.

## Root Cause

Unlike Linux (where `MADV_DONTNEED` immediately unmaps anonymous pages and drops RSS), macOS/XNU's `madvise(MADV_DONTNEED)` (and `MADV_FREE` / `MADV_FREE_REUSABLE`) only marks pages inactive or lazily reclaimable. Until macOS enters memory pressure, the physical pages remain resident in the process's RSS and `Hypervisor.framework` stage-2 mapping.

## Fix

In `vhv_mem_madvise_dontneed` (`hv/visor_hv.c`), for 16 KiB-aligned ranges, call `hv_vm_unmap(ipa, len)`, call `madvise(addr, len, MADV_ZERO)` in-place (falling back to `mmap(MAP_FIXED)` only if `MADV_ZERO` is unsupported), and immediately re-map the IPA sub-range with `hv_vm_map(addr, ipa, len, hv_flags)`. Using `MADV_ZERO` instead of `mmap(MAP_FIXED)` avoids splitting `vm_map_entry` into thousands of non-coalesced VM regions (see [hv-vm-map-stage1-stage2-double-footprint.md](hv-vm-map-stage1-stage2-double-footprint.md)). Because the guest has isolated the reported pages from its buddy allocator until the descriptor returns on the used ring, no vCPU accesses `[ipa, ipa + len)` during the swap, and macOS immediately reclaims the physical pages.
