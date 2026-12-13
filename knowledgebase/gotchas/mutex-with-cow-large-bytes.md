# `Mutex.with` Keeps `pack_orig` (`rc >= 2`), Causing Full CoW Copies on Large `Bytes` Buffers

Status: Observed 2026-12-12 (`xo 0.60.0 darwin/arm64`)

## Symptom

Storing a 64 MiB `Bytes` buffer inside `Mutex[MachineBus]` (`board/pflash.xo`) caused UEFI PFlash1 writes (`p.data.put_le(...)` / `p.data.put(...)`) inside `bus_mu.with(fn(var st) { ... })` to stall at ~1,500 exits/s and consume ~94% user CPU.

## Cause

In Xo's SSA lowering (`compiler/ssa/call.xo`), a `Mutex.with(fn(var st) { ... })` closure receives `pack_orig` so `Mutex` can restore the prior value if the closure faults. That extra reference keeps field refcounts at `rc >= 2` while the closure runs, so `Bytes.put` / `Bytes.put_le` triggers copy-on-write on the entire `Bytes` buffer.

## Fix / Workaround

Never hold large monolithic mutable `Bytes` buffers (`> 16 KiB`) directly inside a `Mutex[T]`-guarded state struct if they are mutated in small increments:
1. Partition large backing stores such as 64 MiB flash into sparse 4 KiB pages (`Map[Int, Bytes]`, missing page = `0xff`), capping any CoW mutation copy to 4 KiB (`board/pflash.xo`), and partition large GPU framebuffers (`GpuResource.rows: List[Bytes]`, one scanline per entry) with `take_scanout_snapshot()` so cursor compositing and `ui.present` run lock-free outside `bus_mu` (`virtio/gpu.xo`, `vmm/machine.xo`).
2. Back large DMA/framebuffer slabs via C/MMAP handles (`hv.MemRegion` / host slabs) outside CoW-tracked `Bytes` fields.
