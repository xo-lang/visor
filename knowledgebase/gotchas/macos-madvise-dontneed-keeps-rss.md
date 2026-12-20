# macOS `madvise(MADV_DONTNEED)` Does Not Drop Host RSS

- **Status:** Observed 2026-12-19

## Symptom

After enabling `VIRTIO_BALLOON_F_FREE_PAGE_REPORTING` in a 4 GiB Linux sandbox and allocating/freeing 2.25 GiB in the guest, Linux reported >2.4 GiB of freed pages on `reporting_vq` (`balloon_reclaimed_16k` increased from 40,320 to 153,984), and `madvise(addr, len, MADV_DONTNEED)` returned `0`, yet host `visor` RSS (`ps -o rss=`) remained flat at **2,684 MiB** instead of dropping.

## Root Cause

Unlike Linux (where `MADV_DONTNEED` immediately unmaps anonymous pages and drops RSS), macOS/XNU's `madvise(MADV_DONTNEED)` (and `MADV_FREE` / `MADV_FREE_REUSABLE`) only marks pages inactive or lazily reclaimable. Until macOS enters memory pressure, the physical pages remain resident in the process's RSS and `Hypervisor.framework` stage-2 mapping.

## Fix

In `vhv_mem_madvise_dontneed` (`hv/visor_hv.c`), for 16 KiB-aligned ranges, call `hv_vm_unmap(ipa, len)`, replace the backing anonymous pages in-place with `mmap(addr, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0)`, and immediately re-map the IPA sub-range with `hv_vm_map(addr, ipa, len, hv_flags)` (falling back to `madvise(MADV_DONTNEED)` if `hv_vm_unmap` fails). Because the guest has isolated the reported pages from its buddy allocator until the descriptor returns on the used ring, no vCPU accesses `[ipa, ipa + len)` during the swap, and macOS immediately reclaims the physical pages (verified live: RSS drops from 2,929 MiB to 580 MiB within 10s, and subsequent 2 GiB re-allocation verifies cleanly).
