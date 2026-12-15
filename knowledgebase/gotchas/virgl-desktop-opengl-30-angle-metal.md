# VirGL Desktop OpenGL 3.0 on ANGLE Metal

**Status:** Observed 2026-12-15 (`v0.3.63` → next)

## Symptom

Under the default VirGL driver on Linux ARM64 guests, Mesa reported **Desktop OpenGL 2.1** (`GLSL 1.20`) even though OpenGL ES 3.0 was active and 15 of the 17 extensions required for `ver_3_0` in Mesa `src/mesa/main/version.c` were already supported.

## Cause

Two Mesa `ver_3_0` gates were missing when `virglrenderer` ran on ANGLE's Metal ES 3.0 backend:

1. **`GL_NV_conditional_render` (`caps->v1.bset.conditional_render`):** OpenGL ES 3.0 lacks `GL_NV_conditional_render`, so `vrend_renderer` left `conditional_render = 0` even though ANGLE Metal supports `GL_ANY_SAMPLES_PASSED` occlusion queries.
2. **`GL_EXT_framebuffer_sRGB` (`VIRGL_CAP_SRGB_WRITE_CONTROL`):** ANGLE's Metal backend exposes `GL_EXT_sRGB` (hardware `GL_SRGB8_ALPHA8` textures and FBOs), but does **not** expose `GL_EXT_sRGB_write_control` or `EGL_KHR_gl_colorspace` (unlike ANGLE's OpenGL 4.1 backend, which misled early `eglGetDisplay(EGL_DEFAULT_DISPLAY)` probes). Without `VIRGL_CAP_SRGB_WRITE_CONTROL`, Mesa set `dest_surface_srgb_control = false` and withheld `GL_EXT_framebuffer_sRGB`.

Note on `GL_EXT_shader_texture_lod`: Mesa does not expose `GL_EXT_shader_texture_lod` on desktop OpenGL (`extensions_table.h` restricts it to ES 2.0; desktop OpenGL already exposes `GL_ARB_shader_texture_lod`, and OpenGL ES 3.0 includes `textureLod` in core).

## Fix

In `patches/virglrenderer-macos-venus-angle.patch` (`vrend_renderer.c`, `vrend_shader.c`, `vrend_shader.h`):

1. **Emulated conditional render on GLES 3.0:** When `feat_conditional_render` is absent but `feat_occlusion_query_boolean` is present, advertise `caps->v1.bset.conditional_render = 1`. In `vrend_render_condition`, read the occlusion query result via `glGetQueryObjectuiv(..., GL_QUERY_RESULT, &res)` and set `sub_ctx->cond_render_emulated_skip` (honoring `condition` polarity and `vrend_pause_render_condition`). Check `vrend_cond_render_skip()` at the entry of `vrend_draw_vbo`, `vrend_clear`, `vrend_clear_surface`, and `vrend_renderer_blit`.
2. **Emulated sRGB write control on GLES 3.0 without `GL_EXT_sRGB_write_control`:**
   - Advertise `VIRGL_CAP_SRGB_WRITE_CONTROL` on GLES 3.0+ **without** setting `feat_srgb_write_control` (avoiding `GL_INVALID_ENUM` from `glEnable(GL_FRAMEBUFFER_SRGB_EXT)` on ANGLE Metal).
   - Keep `vrend_winsys_has_gl_colorspace() || epoxy_has_gl_extension("GL_EXT_sRGB_write_control")` so backends with native `GL_EXT_sRGB_write_control` still use hardware control.
   - On ANGLE Metal (`!has_feature(feat_srgb_write_control) && !has_feature(feat_texture_view)`):
     - Linear resource + sRGB surface view: reuse `needs_manual_srgb_encode_bitmask` (linear→sRGB in fragment shader and `vrend_clear_prepare`).
     - sRGB resource (`GL_SRGB8_ALPHA8`) + linear surface view (`glDisable(GL_FRAMEBUFFER_SRGB)`): add `needs_manual_srgb_decode_bitmask` in `vrend_sub_context` and `vrend_shader_key.fs`, injecting sRGB→linear pre-decoding in `emit_cbuf_colorspace_convert` and `vrend_clear_prepare` so Metal's fixed linear→sRGB hardware write cancels out to identity. Mark `sub_ctx->shader_dirty = true` whenever either bitmask changes.

## Verification & Ceiling

Verified live on Fedora 45:
- `GL_VERSION: 3.0 Mesa 26.2.8`, `GL_SHADING_LANGUAGE_VERSION: 1.30`
- `GL_SRGB8_ALPHA8` FBO clears & GLSL 1.30 shader draws produce `[188, 137, 0, 255]` with `GL_FRAMEBUFFER_SRGB` enabled and `[127, 64, 0, 255]` with `GL_FRAMEBUFFER_SRGB` disabled; empty occlusion query skips conditional clear; `GL_ERROR: 0x0`.
- **Ceiling:** Desktop OpenGL 3.1+ requires `GLSL 140` / texture buffer objects and 3.2+ Core requires geometry shaders, which ANGLE Metal (GLES 3.0) genuinely lacks. Apps requiring OpenGL 3.3–4.6 should use Mesa Zink over Venus (`MESA_LOADER_DRIVER_OVERRIDE=zink`), which exposes full **OpenGL 4.6** on KosmicKrisp/Metal.
