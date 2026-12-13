# Memory & Power Efficiency Strategy

Because macOS is always the primary OS, Visor is engineered to minimize resident memory and idle CPU/battery impact while keeping Windows immediately available.

## 1. Sparse Guest RAM Allocation

- Guest physical memory is allocated via anonymous `mmap` (`MAP_PRIVATE | MAP_ANON`) aligned to macOS page size (16 KiB on Apple Silicon).
- Pages stay uncommitted until Windows actually writes to them; a VM configured with 8–16 GiB max RAM consumes only its active working set.

## 2. Dynamic Memory Reclamation (`virtio-balloon` + `madvise`)

- Listen to macOS host memory pressure (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`) and periodic guest memory stats from `virtio-balloon`.
- When Windows frees pages or macOS enters memory pressure, inflate the balloon to obtain guest physical page frames, then release backing host pages immediately with `madvise(addr, len, MADV_DONTNEED)` / `MADV_FREE`.
- Keep page alignment at 16 KiB boundaries (Apple Silicon host page size vs. 4 KiB Windows guest page size — track 4-guest-page groups before issuing `madvise`).

## 3. Zero-CPU Idle Auto-Freeze

- When the Visor window is hidden/minimized or receives no input for a configurable idle period (and no background audio/CLI `exec` is active):
  - **Implemented (`--idle-freeze-ms N` in `vmm/machine.xo`):** Once non-idle activity (PSCI/HVC, MMIO writes, UART TX, or `virtio-gpu` updates) stops for `N` ms, the coordinator drains per-vCPU wake channels, sets `frozen`, calls `hv_vcpus_exit` on all vCPUs, and parks every vCPU thread on `Chan[()].recv()` until AppKit input (`--gui`) or `virtio-net` RX arrives. Recommended desktop thresholds are `>= 5000 ms` (EDK2 boot itself pauses `2–5s` in `Stall`/`BDS` countdowns).
  - Signal all vCPU threads to exit cleanly (`hv_vcpu_exit`).
  - Suspend timer injection so host CPU utilization drops to **0.0%** with zero timer wakeups.
  - On window focus / key press / `visor exec`, immediately resume vCPUs and resync guest wall-clock time via the guest agent or RTC.

## 4. Fast Snapshots & Sparse Disks

- **Disk:** Favor APFS sparse raw files + APFS `clonefile` instant CoW snapshots on macOS (or evaluate a compact portable CoW format in a dedicated ADR before Stage 2/3).
- **RAM Snapshots:** Save vCPU registers, `hv_gic_state_*`, device state, and only resident non-zero guest RAM pages (`vhv_mem_is_zero` + `VSNP` sparse page format in `storage/snapshot.xo`) so restoring a booted desktop stays compact and fast. Verified via `./bin/visor snapshot-probe`: live VM+GIC (`126341 B`) + sparse RAM (`2/64` pages, `32 KiB`) + vCPU regs (`572 B`) resumed cleanly across a fresh VM instance. (Optional `zstd`/`lz4` compression + APFS `clonefile` disk snapshots remain for Stage 3.)
