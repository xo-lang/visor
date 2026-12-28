# Memory & Power Efficiency Strategy

Because macOS is always the primary OS, Visor is engineered to minimize resident memory and idle CPU/battery impact while keeping Windows immediately available.

## 1. Sparse Guest RAM Allocation

- Guest physical memory is allocated via anonymous `mmap` (`MAP_PRIVATE | MAP_ANON`) aligned to macOS page size (16 KiB on Apple Silicon).
- Pages stay uncommitted until Windows actually writes to them; a VM configured with 8–16 GiB max RAM consumes only its active working set.

## 2. Dynamic Memory Reclamation (`virtio-balloon` + `madvise`)

- Listen to macOS host memory pressure (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` in `hv/visor_hv.c`) and drive `BalloonPolicy` (`vmm/balloon_policy.xo`: `Normal` -> `0%`, `Warn` -> `25%`, `Critical` -> `50%`, always preserving `>= 512 MiB` guest headroom; Linux guests that report free pages are instead squeezed for file cache, [ADR 0047](../decisions/0047-balloon-takes-file-cache.md); overrideable via `--balloon-target-mb` / `--no-balloon-auto`).
- **Proactive Linux free page reporting (`VIRTIO_BALLOON_F_FREE_PAGE_REPORTING`, ADR 0029):** `virtio/balloon.xo` advertises feature bit 5 and processes `reporting_vq` (queue 2, or 3 with the statistics queue) so Linux guests proactively report freed 2 MiB pageblocks when idle without waiting for host memory pressure. `visor-sandbox-init` loads `virtio_balloon` automatically.
- **Immediate macOS RSS release:** Because XNU `madvise(MADV_DONTNEED)` does not drop RSS while idle, `vhv_mem_madvise_dontneed` (`hv/visor_hv.c`) unmaps 16 KiB-aligned IPA sub-ranges, replaces the anonymous backing in-place with `mmap(MAP_FIXED)`, and re-maps the IPA range (`hv_vm_map`), returning freed guest RAM to macOS immediately (verified live: 2,929 MiB peak → 580 MiB idle within 10 s).
- Keep page alignment at 16 KiB boundaries (Apple Silicon host page size vs. 4 KiB guest page size — track 4-guest-page groups on `inflateq` and align inward on `reporting_vq` before reclaiming).

## 3. Zero-CPU Idle Auto-Freeze

- When the Visor window is hidden/minimized or receives no input for a configurable idle period (and no background audio/CLI `exec` is active):
  - **Implemented (`--idle-freeze-ms N` in `vmm/machine.xo`):** Once non-idle activity (PSCI/HVC, MMIO writes, UART TX, or `virtio-gpu` updates) stops for `N` ms, the coordinator drains per-vCPU wake channels, sets `frozen`, calls `hv_vcpus_exit` on all vCPUs, and parks every vCPU thread on `Chan[()].recv()` until AppKit input (`--gui`) or `virtio-net` RX arrives. Recommended desktop thresholds are `>= 5000 ms` (EDK2 boot itself pauses `2–5s` in `Stall`/`BDS` countdowns).
  - Signal all vCPU threads to exit cleanly (`hv_vcpu_exit`).
  - Suspend timer injection so host CPU utilization drops to **0.0%** with zero timer wakeups.
  - On window focus / key press / `visor exec`, immediately resume vCPUs and resync guest wall-clock time via the guest agent or RTC.

## 4. Fast Snapshots & Sparse Disks

- **Disk:** Implemented sparse raw creation (`visor create-disk`), instant APFS `clonefile(2)` CoW cloning (`hv.apfs_clonefile` + `storage/disk.xo` `clone_disk_cow` with byte-copy fallback, exposed as `visor clone-disk SRC DST` and invoked automatically by `--save-snapshot`), and online APFS hole-punching via `VIRTIO_BLK_F_DISCARD` → `fcntl(F_PUNCHHOLE)` (ADR 0030) so deleting files inside guests automatically shrinks host `.raw` images (`520 MiB -> 8.5 MiB` verified live on `rm`). Verified cloning a 64 GiB sparse image in `0.00s`.
- **RAM Snapshots:** Save vCPU registers, `hv_gic_state_*`, device state, and only resident non-zero guest RAM pages (`vhv_mem_is_zero` + `VSNP` sparse page format in `storage/snapshot.xo`) so restoring a booted desktop stays compact and fast. Verified via `./bin/visor snapshot-probe`: live VM+GIC (`126341 B`) + sparse RAM (`2/64` pages, `32 KiB`) + vCPU regs (`572 B`) resumed cleanly across a fresh VM instance. (Optional `zstd`/`lz4` compression + APFS `clonefile` disk snapshots remain for Stage 3.)
