# KosmicKrisp `MTL4CommandQueue` Infinite `QueueWaitIdle` Hang & `vkr_device_destroy` Teardown Deadlock

## Symptom
During repeated Vulkan runs (`vkcube` on Fedora 45 aarch64 over Venus/KosmicKrisp), the VM display freezes silently (vCPUs remain alive after the off-vCPU `gpu_ctrl_task` split, so no Linux soft lockup fires). Sampling `visor` shows:
1. `vkr-ring-N`: `vn_dispatch_vkDestroyDevice` → `vkr_device_destroy` → `vk_common_DeviceWaitIdle` → `vk_common_QueueWaitIdle` → `kk_timeline_wait` → `-[IOSurfaceSharedEvent waitUntilSignaledValue:timeoutMS:]` (`iokit_user_client_trap`) stuck indefinitely.
2. `virgl-N-gpu_ren`: holding global `state.renderer_mutex` while blocked in `vkr_context_destroy_resource` → `vkr_ring_stop` (`thrd_join(vkr-ring-N)`).
3. `render_server_main`: blocked in `render_worker_destroy` (`thrd_join(virgl-N-gpu_ren)`).
4. `virgl_worker_main`: blocked waiting on `render_server_main` for `proxy_client_create_context`, freezing every 3D context and frame presentation across the VM.

## Root Cause
1. On macOS 26 Metal 4, once an `MTL4CommandQueue` encounters a GPU fault/timeout, subsequent `[MTL4CommandQueue signalEvent:ev value:v]` operations never signal `ev` (`signaledValue` remains `0` indefinitely).
2. KosmicKrisp's `kk_timeline_wait()` passed `timeoutMS = UINT64_MAX` directly to `-[IOSurfaceSharedEvent waitUntilSignaledValue:timeoutMS:]` without checking `vk_device_is_lost(device)`, and `vk_common_QueueWaitIdle` had no watchdog bound.
3. KosmicKrisp's `check_device_lost()` only logged via Mesa's debug path (silent in release builds), and `kk_queue_wait_for_commits()` used an unbounded `cnd_wait()`.
4. `virglrenderer`'s `vkr_device_destroy()` called unlocked `vk->DeviceWaitIdle(device)` without holding each queue's `queue->vk_mutex`, racing `vkr_queue_sync_submit` on the context worker thread during teardown.

## Fix
- **`patches/mesa-kosmickrisp-macos.patch`**:
  - `kk_sync.c` (`kk_timeline_wait`): slice waits into 250 ms chunks and return `VK_ERROR_DEVICE_LOST` immediately if `vk_device_is_lost(device)` trips.
  - `kk_queue.c`: implement `kk_QueueWaitIdle` with 250 ms slices and a 10 s GPU watchdog (2× Apple's 5 s timeout) that logs to stderr, marks `vk_device_set_lost()`, and returns `VK_ERROR_DEVICE_LOST`; bound `kk_queue_wait_for_commits()` to 10 s; log `MTLCommandQueueError` in `check_device_lost()` to stderr.
- **`patches/virglrenderer-macos-venus-angle.patch`** (`src/venus/vkr_device.c`):
  - Serialize `vkr_device_destroy()`'s idle wait via `vk->QueueWaitIdle(queue)` under each queue's `queue->vk_mutex`.
- **`hv/visor_virgl.c`** (`run_rpc`):
  - Wait in 5 s `pthread_cond_timedwait` slices and log `visor: virgl rpc slow (>Ns)` to stderr if any `virglrenderer` RPC stalls.
