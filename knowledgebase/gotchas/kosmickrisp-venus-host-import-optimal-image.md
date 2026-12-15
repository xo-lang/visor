# KosmicKrisp + Venus `VK_EXT_external_memory_host` `SIGSEGV` at `0x260` on `VK_IMAGE_TILING_OPTIMAL`

**Status:** Observed 2026-12-14 (`v0.3.50`, Fedora 45 aarch64 Zink OpenGL 3.3 test over Venus)

## Symptom

During guest Zink OpenGL 3.3 rendering over VirtIO-GPU Venus (`vkr-ring-3`), the host `visor` process crashed with:

```
EXC_BAD_ACCESS (SIGSEGV) at address 0x260
vkr-ring-3 -> vn_dispatch_vkCmdCopyImageToBuffer -> kk_CmdCopyImageToBuffer2
  -> mtl_copy_from_texture_to_buffer -> AGXMetalG17X copyTextureToBuffer (srcTexture == NULL)
```

## Root Cause

Three interactions combined on Apple Silicon macOS with KosmicKrisp + Venus:

1. Upstream KosmicKrisp (`src/kosmickrisp/vulkan/kk_physical_device.c`) exposed only **one** Vulkan memory type (`mem_types[0]`): `DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT | HOST_CACHED`.
2. In `virglrenderer` Venus (`src/venus/vkr_device_memory.c`), when `is_dma_buf_emulated` is active on macOS, every allocation whose memory type has `VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT` sets `force_shm_import = true` and imports a POSIX SHM pointer via `VK_EXT_external_memory_host`. Because `mem_types[0]` had `HOST_VISIBLE_BIT`, **100% of guest allocations** — including GPU-only `VK_IMAGE_TILING_OPTIMAL` render targets — went through host-pointer import.
3. KosmicKrisp's `import_host` path (`kk_device_memory.c`) creates `mem->bo->map` via `mtl_new_buffer_with_bytes_no_copy` and leaves `mem->bo->mtl_handle` (`MTLHeap`) as `NULL` because Metal cannot create an `MTLHeap` from an arbitrary host pointer. When a `VK_IMAGE_TILING_OPTIMAL` image was bound to that memory (`kk_image_plane_bind`), `mtl_new_texture_with_descriptor(NULL, ...)` returned `NULL` and `vkBindImageMemory` returned `VK_ERROR_OUT_OF_DEVICE_MEMORY`. Because Venus dispatches `vkBindImageMemory` asynchronously, the subsequent `vkCmdCopyImageToBuffer` passed `plane->mtl_handle == NULL` straight into `AGXMetalG17X`, dereferencing `NULL + 0x260`.

## Fix

Tracked in [`patches/mesa-kosmickrisp-macos.patch`](../../patches/mesa-kosmickrisp-macos.patch) and verified by [`scripts/test-3d.sh`](../../scripts/test-3d.sh) Stage 1a:

1. **Expose two spec-ordered memory types in `kk_physical_device.c`:**
   - `mem_types[0]`: `VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT` (strict subset placed first per Vulkan spec). GPU-only allocations and optimal images select type `0`, skipping Venus's `force_shm_import` path entirely and allocating a native `MTLHeap` with zero POSIX SHM overhead.
   - `mem_types[1]`: `DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT | HOST_CACHED` for CPU-mappable buffers and linear/exportable WSI images.
2. **Restrict `kk_GetMemoryHostPointerPropertiesEXT` to `HOST_VISIBLE` memory types (`BITFIELD_BIT(1)`):**
   - Keeps `mem_types[0]` out of host-pointer imports while allowing Venus (`vkr_device_memory.c`) to promote `might_export` allocations from type `0` to type `1` cleanly.
3. **Lazy fallback `MTLHeap` for `OPTIMAL` images bound to host-imported memory (`kk_bo.c` / `kk_image.c` / `kk_buffer.c`):**
   - If a guest explicitly binds a `VK_IMAGE_TILING_OPTIMAL` image to host-imported `mem_types[1]` memory (e.g., `VK_IMAGE_USAGE_HOST_TRANSFER_BIT_EXT` or a shared suballocator), `kk_bo_ensure_heap()` atomically allocates a shared `MTLHeap` on `mem->bo->mtl_handle` and adds it to `dev->residency_set`.
   - `kk_bo.is_host_imported` ensures `kk_bind_buffer_memory()` continues using `mem->bo->map` (coherent with host SHM) and `kk_destroy_bo()` removes both allocations from `dev->residency_set`.
   - `kk_cmd_copy.c` also guards `plane->mtl_handle` against `NULL` defensively.
