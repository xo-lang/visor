# KosmicKrisp `VK_EXT_primitives_generated_query` (`GL_PRIMITIVES_GENERATED` on Zink OpenGL 4.6)

- **Status:** Observed 2026-12-14 (`v0.3.54` → next)
- **Affected components:** `patches/mesa-kosmickrisp-primgen-query.patch`, `scripts/build-virgl-deps.sh`, `tests/3d/test_kosmickrisp.c`

## Symptom

Under Zink OpenGL 4.6 on Fedora 45 (`MESA_LOADER_DRIVER_OVERRIDE=zink`), `glBeginQuery(GL_PRIMITIVES_GENERATED, q)` returned `0` for draws (including OpenGL 4.6 tessellation and geometry shader tests), because KosmicKrisp did not advertise `VK_EXT_primitives_generated_query` or `pipelineStatisticsQuery`.

## Root Cause

- Metal has no hardware `VK_QUERY_TYPE_PIPELINE_STATISTICS` / `PRIMITIVES_GENERATED` counter.
- Zink (`src/gallium/drivers/zink/zink_query.c`) automatically switches `PIPE_QUERY_PRIMITIVES_GENERATED` (`GL_PRIMITIVES_GENERATED`) from `VK_QUERY_TYPE_PIPELINE_STATISTICS` to `VK_QUERY_TYPE_PRIMITIVES_GENERATED_EXT` when the Vulkan driver exposes `VK_EXT_primitives_generated_query` (`primitivesGeneratedQuery = true`).
- `virglrenderer`'s Venus backend (`src/venus/vkr_common.c`) already enables `EXT_primitives_generated_query`, so implementing it in KosmicKrisp immediately flows through to Linux guests.

## Fix

Implemented full `VK_EXT_primitives_generated_query` (including `primitivesGeneratedQueryWithRasterizerDiscard` and `primitivesGeneratedQueryWithNonZeroStreams`) in `patches/mesa-kosmickrisp-primgen-query.patch` (applied by `scripts/build-virgl-deps.sh` on top of `mesa-kosmickrisp-xfb-mr44928.patch`):

1. **Device caps (`kk_physical_device.c`):** Enabled `EXT_primitives_generated_query` and all three `VkPhysicalDevicePrimitivesGeneratedQueryFeaturesEXT` booleans.
2. **Query pool & encoder barriers (`kk_query_pool.c`, `kk_cmd_buffer.h`):** Added `VK_QUERY_TYPE_PRIMITIVES_GENERATED_EXT` (1 × 64-bit report per query, tracked per stream in `kk_graphics_state.primgen_queries[POLY_MAX_VERTEX_STREAMS]`). In `kk_CmdEndQueryIndexedEXT`, emitted `MTL_STAGE_DISPATCH → MTL_STAGE_DISPATCH` queue + encoder barriers (or added `MTL_STAGE_DISPATCH` to `cmd->barrier.pending` when deferred to `post_render_writes`) so marking the query available never races ahead of prior counter-accumulation compute dispatches across encoder splits.
3. **Accumulation kernels (`libkk/kk_query.cl`):** Added 1-thread compute kernels `libkk_add_u64`, `libkk_add_u32_to_u64`, and `libkk_add_prims_indirect` (converting indirect `{vertexCount, instanceCount}` via `poly_decomposed_prims_for_vertices_with_tess`).
4. **Non-GS draws (`kk_cmd_draw.c`):**
   - `requires_unroll()` returns `true` for indexed draws with primitive restart enabled while `primgen_queries[0]` is active so restart-adjusted indirect counts are exact.
   - `kk_record_primgen_query()` accumulates exact primitive counts for direct, instanced, multi-draw, indexed, restart-unrolled, indirect, indirect-count, predicated, and tessellation-only draws (using `gfx->tess.prim` and `libkk_prefix_sum_tess`'s indirect draw descriptor), with both `mtl_barrier_after_queue_stages` and `mtl_barrier_after_encoder_stages` on `MTL_STAGE_DISPATCH` so back-to-back rasterized draws across `Compute → Render → Compute` encoder switches never race on the counter.
5. **Geometry shader draws (`kk_shader.c`, `kk_cmd_draw.c`):** Compiled `gs_count` and `pre_gs` for all geometry shaders (not only XFB), but only execute them at draw time when `gs->xfb || kk_has_active_primgen_query(gfx)` (zero overhead when neither is active). Per-stream counts accumulate into zeroed `primgen_tmp[4]` and add into `primgen_queries[i]` (and `xfb.queries[i] + 8` when both are active).

## Verification

- **Tier 1a (`tests/3d/test_kosmickrisp.c`, `test_primitives_generated_query`):** Verified 10 cases under `MTL_DEBUG_LAYER=1` + AddressSanitizer: direct + instanced + multi-draw + rasterizer discard (`7`), `TRIANGLE_STRIP` + instancing (`9`), indexed `TRIANGLE_STRIP` + primitive restart (`6`), `vkCmdDrawIndirect` (`12`), tessellation (`12`), non-XFB GS multi-draw (`10`), query ended outside render pass (`5`), non-zero stream index 1 (`0`), empty query (`0`), and real rasterized `RGBA8Unorm` multi-draw (`8`).
- **Live Fedora 45 ARM64 guest (disposable clone):** `vulkaninfo` confirmed `VK_EXT_primitives_generated_query` with all 3 features `true`, and Zink OpenGL 4.6 Core Profile (`MESA_LOADER_DRIVER_OVERRIDE=zink`) passed `GL_PRIMITIVES_GENERATED` on rasterized multi-draw (`7`), `GL_RASTERIZER_DISCARD` (`5`), OpenGL 4.6 tessellation (`12`), and geometry shader (`6`) with `glGetError=0x0`.
