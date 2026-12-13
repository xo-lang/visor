# VirtQueue `UInt16` Wrap-Around Overflow and Pinned vCPU Destroy Deadlock

- **Status:** `Observed 2026-12-12` (Full 16 GiB Windows 11 Pro ARM64 `dism /Apply-Image` installation on Apple Silicon)

## 1. VirtQueue `last_avail_idx` / `used_idx` `UInt16` Overflow After 65,536 I/O Operations

- **Symptom:** About 3.8 GiB into installing Windows 11 Pro ARM64 (`dism /Apply-Image` writing `install.wim` to a 64 GiB VirtIO-BLK disk), the VM aborted with:
  `fault: integer overflow: 65535 + 1 does not fit UInt16 at virtio/pci.xo:90:22`
- **Root Cause:** Xo performs checked arithmetic on integer additions and traps on overflow. Per OASIS VirtIO 1.2 §2.7, split virtqueue indices (`avail.idx`, `used.idx`, `last_avail_idx`, `used_idx`) are free-running 16-bit counters that wrap modulo `2^16` (`65535 -> 0`), and `config_gen` is an 8-bit counter that wraps modulo `2^8` (`255 -> 0`). Writing `q.last_avail_idx + 1` or `q.used_idx + 1` trapped on the 65,536th VirtIO-BLK operation.
- **Fix:** Explicitly wrap ring and config-generation counters via integer bitmasks:
  - `virtio/pci.xo`: `q.last_avail_idx = UInt16((Int(q.last_avail_idx) + 1) & 0xffff)` and `q.used_idx = UInt16((Int(q.used_idx) + 1) & 0xffff)`.
  - `virtio/balloon.xo` & `virtio/gpu.xo`: `config_gen = UInt8((Int(config_gen) + 1) & 0xff)`.
- **Regression Test:** `virtio/virtio_test.xo` (`virtqueue last_avail_idx and used_idx wrap across 65535 to 0`).

## 2. `vhv_vcpu_destroy` Deadlock When Unwinding While Sibling vCPU Threads Are Running

- **Symptom:** When one vCPU worker task hit a fault/exit and Xo's structured concurrency unwound `boot_uefi`'s `defer { destroy_cpus(cpus) }`, the process hung indefinitely at ~100% CPU on one sibling vCPU thread instead of terminating. A macOS `sample` trace showed the main fiber blocked in `vhv_vcpu_destroy -> pthread_cond_wait` waiting for the vCPU thread's `op == VCPU_OP_NONE` while that pinned pthread remained inside `hv_vcpu_run()`.
- **Root Cause:** Each vCPU runs on a dedicated OS pthread (`vcpu_thread_main`) because Apple `Hypervisor.framework` requires vCPU calls on the creating thread. Calling `vhv_vcpu_destroy` while `s->op == VCPU_OP_RUN` blocked waiting for `VCPU_OP_NONE` without kicking the running vCPU out of `hv_vcpu_run()` via `hv_vcpus_exit()`, and without setting a `shutting_down` flag to stop sibling Xo fibers from re-entering `vhv_vcpu_step`.
- **Fix:** In `hv/visor_hv.c`:
  1. Added `int shutting_down` to `vcpu_slot`.
  2. `vhv_vcpu_destroy` sets `s->shutting_down = 1`, broadcasts `rsp_cv`, and loops calling `hv_vcpus_exit(&vc, 1)` (with a 1 ms timedwait) while `s->op != VCPU_OP_NONE` before queuing `VCPU_OP_DESTROY`.
  3. `pinned_call` and `vhv_vcpu_step` return immediately if `s->shutting_down` is set.
- **Result:** Clean teardown under both normal `PSCI SYSTEM_OFF` and panic/fault unwind; full 16 GiB Windows 11 Pro ARM64 installation + OOBE + live Desktop completed with zero stalls (`rc=0`).
