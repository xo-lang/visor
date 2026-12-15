# ANGLE Metal `ANGLE_mix_bool` Flushes Subnormal TGSI Bits to Zero

- **Status:** Observed 2026-12-15 (`v0.3.59` → next)
- **Area:** VirGL (`virglrenderer` TGSI-to-GLSL on ANGLE Metal)

## Symptom

In Fedora 45 under VirGL, Firefox tab titles with overflowing text (which WebRender composites with a CSS `mask-image: linear-gradient(...)` fade) and any HTML element using CSS `mask-image` rendered bright red and black instead of crisp white fading out (e.g., `(204, 204, 204, 204)` became `(204, 0, 0, 204)` or `(0, 0, 0, 204)`). Non-masked text, URL bar text, icons, and the exact same Firefox page under Zink (`MESA_LOADER_DRIVER_OVERRIDE=zink`) rendered cleanly.

## Root Cause

1. `virglrenderer`'s TGSI-to-GLSL translator (`src/vrend/vrend_shader.c`) stores untyped 32-bit TGSI temporaries and `flat` varyings inside `vec4` registers using `uintBitsToFloat()` / `floatBitsToUint()`. Small integers like `1u` (`0x00000001`, subnormal float `1.4e-45`) and boolean masks like `0xffffffffu` (`NaN`) routinely travel inside `vec4`s.
2. For `TGSI_OPCODE_UCMP` and `TGSI_OPCODE_CMP`, `vrend_shader.c` emitted GLSL `mix(a, b, bvec4_cond)`. Under GLSL ES 3.00 §8.3, `mix(genType, genType, genBType)` is a pure bitwise component selection where unselected lanes may contain invalid floats (`NaN`/`Inf`) and selected lanes must not undergo floating-point arithmetic.
3. ANGLE's Metal translator (prebuilt `chromium-7151_rev1`) lowers `mix(vec4, vec4, bvec4)` into:
   ```cpp
   template <typename T, int N>
   metal::vec<T,N> ANGLE_mix_bool(metal::vec<T, N> a, metal::vec<T, N> b, metal::vec<bool, N> c) {
       return metal::mix(a, b, static_cast<metal::vec<T,N>>(c));
   }
   ```
   instead of `metal::select(a, b, c)`. On Apple Silicon Metal (`-ffast-math` / flush-to-zero), `metal::mix(a, b, t)` evaluates `a + (b - a) * t`:
   - Any subnormal integer bit pattern like `uintBitsToFloat(1u)` is flushed to `0.0f` (`0u`).
   - Any `NaN` (`0xffffffffu`) in an unselected lane poisons the result to `NaN`.
4. In Firefox WebRender's `R8` mask-multiply pass (`GL_ZERO, GL_SRC_COLOR` / `GL_ZERO, GL_SRC_ALPHA`), the vertex shader extracts the `is_alpha_mask` flag `1u` from bit 28 of `in_1.z`, passes it through `TGSI_OPCODE_UCMP` into `flat out vec4 vso_g3.y`, and the fragment shader checks `vso_g3.y != 0u` to swizzle the `R8` mask sample `(R, 0, 0, 1)` to `(R, R, R, R)`. Because `ANGLE_mix_bool` flushed `uintBitsToFloat(1u)` to `0.0`, the fragment shader skipped the `.xxxx` swizzle and multiplied white text by `(R, 0, 0, 1)`, turning masked pixels bright red (`R = 1`) or solid black (`R = 0`).

A related upstream `virglrenderer` GLES bug was also fixed in the same pass: in `vrend_renderer.c` (`vrend_link_separable_shader` and `add_shader_program`), non-dual-source MRT shaders with `feat_dual_src_blend` enabled omitted `layout(location = N)` in GLSL (`vrend_shader.c`) but skipped `glBindFragDataLocationIndexedEXT()` when `use_gles` was true.

## Fix

In `patches/virglrenderer-macos-venus-angle.patch`:

- **`src/vrend/vrend_shader.c`:**
  - On GLES `>= 300`, emit a bit-exact `vrend_select(vec4 a, vec4 b, bvec4 c)` helper using pure `uint32` operations (`uvec4 m = uvec4(0u) - uvec4(c); return uintBitsToFloat((floatBitsToUint(a) & ~m) | (floatBitsToUint(b) & m));`) whenever a shader uses `TGSI_OPCODE_UCMP` or `TGSI_OPCODE_CMP`.
  - In `emit_cbuf_colorspace_convert` (manual sRGB encode), clamp `pow(max(temp, vec3(0.0)), ...)` and use componentwise ternary selection instead of `mix(b, a, thresh)` so negative linear values cannot poison `fsout_c0` via `ANGLE_mix_bool`.
- **`src/vrend/vrend_renderer.c`:**
  - Call `glBindFragDataLocationIndexedEXT()` for non-dual-source MRT outputs on GLES when `has_feature(feat_dual_src_blend)` is set.

## Regression Test

- `tgsi_ucmp_subnormal_select_metal` in `tests/3d/test_virgl_server.c` (Tier 2, run under `MTL_DEBUG_LAYER=1` via `./scripts/test-3d.sh`) executes a TGSI `UCMP` selecting `uintBitsToFloat(1u)` with `0xffffffffu` in the unselected lane, passes it via a `CONSTANT` (`flat`) varying to a fragment shader, and verifies exact `(204, 204, 204, 204)` pixel readback.
- Live Fedora 45 Firefox visual verification confirmed both overflowing tab titles and CSS `mask-image: linear-gradient(...)` text render crisp white with smooth right-edge gradient fade.
