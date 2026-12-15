# ANGLE Metal `MTLPixelFormatBGR10A2Unorm` non-filterable with `GL_LINEAR` (black Wayland `XR30` windows)

**Observed 2026-12-14 (`v0.3.53`):** Native Wayland Vulkan (`vkcube --wsi wayland`) and Zink OpenGL (`MESA_LOADER_DRIVER_OVERRIDE=zink es2gears_wayland`) windows on Fedora 45 / KDE Plasma KWin rendered completely solid black (`(0, 0, 0, 255)` interior) whenever the client negotiated `DRM_FORMAT_XRGB2101010` (`XR30` / `VK_FORMAT_A2R10G10B10_UNORM_PACK32` / `VIRGL_FORMAT_B10G10R10X2_UNORM`), while X11/XWayland (`XR24` = `B8G8R8X8_UNORM`), `allow_rgb10_configs=false` (`XR24`), and Wayland `XB30` (`R10G10B10X2_UNORM`) rendered normally.

## Root Cause

1. Venus + KosmicKrisp rendered accurate pixels into the shared-memory (`VIRGL_RESOURCE_FD_SHM`) swapchain buffer for `VK_FORMAT_A2R10G10B10_UNORM_PACK32` (`XR30`, e.g., `250,000` non-zero pixels for a `500×500` `vkcube` window).
2. When KWin imported the guest dmabuf into its VirGL context via `VIRGL_CCMD_PIPE_RESOURCE_SET_TYPE`, `vrend_renderer_pipe_resource_set_type` wrapped the SHM buffer with `virgl_egl_metal_create_texture_from_shm` using `MTLPixelFormatBGR10A2Unorm` and passed that `MTLTexture` to ANGLE via `eglCreateImageKHR(EGL_METAL_TEXTURE_ANGLE)` + `glEGLImageTargetTexture2DOES`.
3. ANGLE's Metal backend treats `MTLPixelFormatBGR10A2Unorm` (`GL_BGR10_A2_ANGLEX`) as **non-filterable**. With `GL_NEAREST`, ANGLE sampled the pixels accurately; with `GL_LINEAR` (used by KWin's compositor and linear blits), ANGLE treated the texture as incomplete and sampled `(0, 0, 0, 1)` (solid black).
4. `vkcube --wsi wayland` appeared intermittent across runs/hosts because KWin's `zwp_linux_dmabuf` feedback lists `XB30` (`MTLPixelFormatRGB10A2Unorm`, filterable) and `XR30` (`MTLPixelFormatBGR10A2Unorm`, non-filterable) in variable order, whereas Zink Wayland EGL consistently selected `XR30` by default.
5. Note also that a Metal-level `newTextureViewWithPixelFormat:swizzle:` on `MTLPixelFormatRGB10A2Unorm` cannot be used to fix the channel order, because ANGLE overwrites the base Metal texture's swizzle whenever `virglrenderer` applies `GL_TEXTURE_SWIZZLE_A = GL_ONE` (for `X2` formats), leaving R and B swapped.

## Fix

In `patches/virglrenderer-macos-venus-angle.patch` (`src/vrend/vrend_renderer.h` and `src/vrend/vrend_renderer.c`):

- In `vrend_renderer_pipe_resource_set_type` (`ENABLE_METAL`), wrap `VIRGL_FORMAT_B10G10R10A2_UNORM` and `VIRGL_FORMAT_B10G10R10X2_UNORM` SHM blobs as `VIRGL_FORMAT_R10G10B10A2_UNORM` / `VIRGL_FORMAT_R10G10B10X2_UNORM` (`MTLPixelFormatRGB10A2Unorm`, which shares the identical `2-10-10-10` bit layout and is `GL_LINEAR`-filterable in ANGLE) and mark `gr->metal_rb_swizzle = true`.
- Apply the compensating `GL_RED <-> GL_BLUE` channel swap in `vrend_create_sampler_view` (and return `true` from `vrend_resource_needs_redblue_swizzle` so framebuffer output, `glClearColor`, and blits also preserve channel order, guarding `needs_view` against double-swizzling).
- Skip `vrend_resource_metal_init` for `B10G10R10{A,X}2_UNORM` so VirGL scanout textures also never hand `MTLPixelFormatBGR10A2Unorm` to ANGLE.
- Direct scanout (`virgl_renderer_resource_get_native_handle` in `src/virglrenderer.c`) continues to use native `MTLPixelFormatBGR10A2Unorm` since Visor's Metal presentation pipeline samples it directly without ANGLE.

## Regression Test

- `tests/3d/test_virgl_server.c` (`shm_import_wayland_formats_linear_filter`, run by `./scripts/test-3d-isolated.sh --asan`) imports SHM blobs encoded with asymmetric RGB values `(255, 128, 32)` for `XR24` (`B8G8R8X8`), `XB30` (`R10G10B10X2`), and `XR30` (`B10G10R10X2`), submits `VIRGL_CCMD_PIPE_RESOURCE_SET_TYPE` + `VIRGL_CCMD_BLIT` with `PIPE_TEX_FILTER_LINEAR`, and asserts exact RGB readback under `MTL_DEBUG_LAYER=1` and AddressSanitizer.
