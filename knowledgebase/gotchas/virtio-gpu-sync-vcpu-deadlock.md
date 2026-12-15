# VirtIO-GPU Synchronous vCPU `ctrlq` Execution Deadlocks Linux SMP & Freezes Display

**Status:** Observed 2026-12-14 (`v0.3.51`, Fedora 45 aarch64 3D testing after ~9 minutes)

## Symptom

During prolonged 3D testing in Fedora 45 aarch64 (4 vCPUs, Zink OpenGL 3.3 + Vulkan over Venus), the display froze and the serial console logged a Linux SMP soft lockup + RCU stall with **two vCPUs completely unresponsive to NMIs**:

```
watchdog: BUG: soft lockup - CPU#2 stuck for 22s! [kworker/2:1:72]
  pc : smp_call_function_many_cond+0x19c/0x9e8 -> kick_all_cpus_sync
rcu: INFO: rcu_preempt detected stalls on CPUs/tasks:
  3-...!: (1 GPs behind) idle=f10c/1/...
Sending NMI from CPU 2 to CPUs 3:
After 10 seconds, these CPUS still haven't responded to the NMI: 3
Sending NMI from CPU 2 to CPUs 0:
After 10 seconds, these CPUS still haven't responded to the NMI: 0
```

## Root Cause

`vmm/machine.xo` previously executed `VirtioGpu.mmio_write_sink_3d()` (which drained `ctrlq` and called `virglrenderer`/Venus RPCs synchronously via `virgl_worker_main`) **directly on the kicking vCPU thread while holding `gpu_mu`**:

1. vCPU 3 kicked VirtIO-GPU `ctrlq`, acquired `gpu_mu`, and blocked inside `virgl_worker_main` waiting on a synchronous Venus `proxy_context` RPC (e.g., `RESOURCE_CREATE_BLOB` / `CTX_DESTROY` / `SOCK_STREAM` backpressure while `render_context` waited on `vkr_ring` or a fence).
2. Because `gpu_mu` was held by vCPU 3:
   - vCPU 0 entered `vp_interrupt()` with hard IRQs disabled, read VirtIO-GPU ISR (`dispatch_mmio_read`), and blocked on `gpu_mu` — leaving both CPU 3 and CPU 0 stuck in host VMEXIT handlers, unable to answer guest IPIs or NMIs.
   - `gpu_fence_task` blocked on `gpu_mu` and could no longer retire pending Venus per-context fences back to the guest, completing the deadlock cycle if `vkr_ring` or a guest thread was waiting on a fence.
   - `gpu_present_task` blocked on `gpu_mu`, freezing the macOS display.

## Fix

Mirrored Visor's off-vCPU VirtIO-BLK architecture (`blk_task`) for VirtIO-GPU in [`virtio/gpu.xo`](../../virtio/gpu.xo) and [`vmm/machine.xo`](../../vmm/machine.xo):

1. **Split fast transport state (`VirtioGpuIo`, `gpu_io_mu`) from heavy renderer state (`VirtioGpu`, `gpu_mu`):**
   - `gpu_io_mu` holds only `VirtioTransport`, 16-byte `config`, fast cursor position state, and `pending_fences`. Every hold is `< 1 µs` and **never** nests `gpu_mu` or invokes `virglrenderer`.
   - vCPU MMIO reads (ISR/config) and writes (notify/reset/cursorq) lock only `gpu_io_mu`, returning to guest EL1 in `< 1 µs`. `cursorq` `MOVE_CURSOR` still executes immediately in `< 2 µs` for zero-jitter mouse tracking, while `ctrlq`, reset, and `UPDATE_CURSOR` image reads wake `gpu_ctrl_task`.
2. **Off-vCPU `gpu_ctrl_task` fiber:**
   - Pops one `ctrlq` descriptor chain under `gpu_io_mu`, unlocks `gpu_io_mu`, executes `g.exec_ctrl_req(...)` under `gpu_mu`, then commits the response/deferred fence under `gpu_io_mu` and wakes vCPUs.
3. **Lock-decoupled `gpu_fence_task`:**
   - Snapshots `io.pending_fences` under `gpu_io_mu`, polls `virgl.is_context_fence_done` completely unlocked (`g_fence_mu` in C), and retires completed fences under `gpu_io_mu` — **never touching `gpu_mu`**, so Venus fences continue draining even during slow Metal/Venus calls.
