# Xo Cooperative Fiber Pool Starvation (1 ms I/O Floor) & Apple Silicon E-Core Scheduling

**Observed 2026-12-15 (`v0.3.62` → `v0.3.63`)**

## Symptoms
1. **1 ms floor on disk & network I/O:** On Fedora 45 ARM64, `QD=1` 4 KB `O_DIRECT` random reads averaged `1,017.7 µs` (`983 IOPS`) and NAT gateway `ping 10.0.2.2` averaged `1.15 ms` (`0.23–1.65 ms`). Microsecond host profiling showed `execute_blk_req` took only `32.6 µs` and guest IRQ delivery `15.6 µs`, while **`867.6 µs` (94%)** was spent waking `blk_task` after `blk_kick_ch.try_send(1)`.
2. **~30% lower 1-thread CPU throughput:** Single-threaded 7-Zip scored `6,228` MIPS/core vs `8,899` MIPS/core at 4 threads because macOS XNU scheduled a lone default-QoS vCPU pthread onto an Apple Silicon Efficiency (E) core.

## Root Cause
1. In `vmm/machine.xo`, the 4 vCPU tasks (`cpu_handle.step`), `input_task` (`ui.wait_events` `poll()`), `gpu_ctrl_task`, `gpu_fence_task`, `gpu_present_task`, `blk_task`, and `net_rx_task` were all spawned on Xo's cooperative M:N fiber pool (`os.tasks.spawn`). Blocking C FFI calls inside the vCPU and I/O tasks occupied worker OS threads, leaving newly awakened `blk_task` / `net_rx_task` fibers queued until Xo's ~1 ms work-stealing/sysmon tick.
2. `pinned_vcpu_thread` in `hv/visor_hv.c` did not call `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)`.

## Fix
1. **`hv/visor_hv.c`, `hv/visor_hv.h`, `hv/hv.xo`**: Set `QOS_CLASS_USER_INTERACTIVE` in `pinned_vcpu_thread` and exported `hv.set_thread_qos_interactive()`.
2. **`vmm/machine.xo`**: Wrapped the VM run loop in `scope vm_scope { ... }` and moved all blocking vCPU loops, `blk_task`, `net_rx_task`, `input_task`, `gpu_present_task`, `gpu_ctrl_task`, and `gpu_fence_task` onto dedicated `vm_scope.spawn_pinned(...)` OS threads running at `QOS_CLASS_USER_INTERACTIVE`.

## Verified Live Impact (Fedora 45 ARM64 CoW clone)
- **4 KB `O_DIRECT` random read (`QD=1`):** `1,017.7 µs` (`983 IOPS`) → **`53.0 µs` (`18,851 IOPS` — 19.2× faster)**
- **NAT gateway ping (`10.0.2.2`):** `1.154 ms` avg → **`0.134 ms` avg (`0.094–0.191 ms` — 8.6× faster)**
- **Fedora boot to login:** `35.2 s` → **`19.1 s` (~1.8× faster)**
