# KosmicKrisp Metal 4 Occlusion Query CPU Coherency (`VK_QUERY_RESULT_WAIT_BIT`)

- **Status:** Observed 2026-12-15 (`v0.3.60` → next), discovered proactively via Khronos Vulkan 1.4 CTS (`deqp-vk`)
- **Area:** KosmicKrisp (`libvulkan_kosmickrisp.dylib`, Vulkan 1.4 on Metal 4)

## Symptom

Running `dEQP-VK.query_pool.occlusion_query.*` against KosmicKrisp passed 100% of `wait_queue` (`vkQueueWaitIdle`) and `copy_results` (GPU `vkCmdCopyQueryPoolResults`) tests, but failed all 72 `get_*_wait_query_*` tests (`vkGetQueryPoolResults` with `VK_QUERY_RESULT_WAIT_BIT` and no prior `vkQueueWaitIdle`), reading `result == 0` even after `availability == 1` (while reading the exact count `3` a few milliseconds later once the Metal commit completed).

## Root Cause

1. `kk_CmdEndQueryIndexedEXT` schedules `libkk_write_u32(available_addr, 1)` into `pool->bo` via `post_render_writes` after the render encoder ends.
2. Meanwhile, `MTL4RenderCommandEncoder` writes hardware visibility counts into a separate shared buffer (`dev->occlusion_queries.bo`).
3. On Apple Silicon Metal 4, the `MTL_STAGE_FRAGMENT -> MTL_STAGE_DISPATCH` barrier orders GPU-to-GPU reads (so `vkCmdCopyQueryPoolResults` sees the exact count), but **CPU** reads of `dev->occlusion_queries.bo` are not guaranteed coherent until the submitted `MTL4CommandBuffer` finishes.
4. `kk_GetQueryPoolResults` spun on `pool->bo`'s `available` flag (`kk_query_wait_for_available`) and immediately read stale `0` from `dev->occlusion_queries.bo` while the Metal commit was still in flight.
5. Additionally, `struct kk_queue` only tracked `commits_in_flight` for re-recorded `SIMULTANEOUS_USE` command buffers, not first-time submissions (`commit_callback`), so `kk_queue_wait_for_commits()` saw `0` in-flight commits for normal submits.

## Fix

In `patches/mesa-kosmickrisp-oq-cpu-coherency.patch`:

- **`kk_queue.h` / `kk_queue.c`:** Track `pending_commits` across *all* Metal command buffer commits (both first-time `commit_callback` and `rerecord_commit_callback`) under `queue->mutex`, and export `kk_queue_has_commits_in_flight()` + `kk_queue_wait_for_commits()`.
- **`kk_query_pool.c`:** In `kk_GetQueryPoolResults`, when reading an occlusion query (`kk_pool_is_oq(pool)`) with `VK_QUERY_RESULT_WAIT_BIT`, drain `kk_queue_wait_for_commits(&dev->queue)` once `available` is observed so `dev->occlusion_queries.bo` is guaranteed CPU-coherent before readback.

## Verification

- `dEQP-VK.query_pool.occlusion_query.*`: `434 / 434` supported tests pass (`0` failures, up from `72` failures).
- Curated 3,051-case Vulkan 1.4 CTS sweep across 14 subsystems (`scripts/test-cts.sh`): `1,466 / 1,466` supported tests pass (`0` failures).
- Full `dEQP-VK.transform_feedback.primitives_generated_query.*`: `96,538 / 96,538` supported tests pass (`0` failures).
