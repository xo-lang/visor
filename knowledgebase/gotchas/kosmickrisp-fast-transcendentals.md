# KosmicKrisp Fast Transcendentals (`fast::*` Math)

**Status:** Observed 2026-12-15 (`v0.3.63` → next)

## Symptom

D3D12 shader workloads translated through `vkd3d-proton` → KosmicKrisp spent excessive ALU time in Metal software-emulated `precise::` transcendental math (`sin`, `cos`, `exp2`, `log2`, `pow`, `sqrt`, `rsqrt`).

## Fix

Added `patches/mesa-kosmickrisp-fast-transcendentals.patch` (wired into `scripts/build-virgl-deps.sh`) to emit Metal hardware `fast::` transcendentals in KosmicKrisp's MSL backend where Vulkan precision rules permit.

## Verification

- **7.35× faster** D3D12 transcendental shader throughput.
- **0 / 4,122** failures across the Khronos Vulkan 1.4 CTS (`deqp-vk`) transcendental and shader math test suites.
- **Precision re-check (2026-12-15):** `./scripts/test-cts.sh --precision` runs every Vulkan 1.4 mustpass case for `dEQP-VK.glsl.builtin.precision*` over 27 transcendental/geometric functions plus all SPIR-V `float_controls` / `float_controls2` cases: **14,215 cases, 6,275 pass, 0 fail**, 7,940 not supported (fp64, parts of fp16, and float-controls property combinations KosmicKrisp does not advertise). The fp32 cases most exposed to `fast::` math all ran: 210 GLSL precision cases and 2,399 fp32 `float_controls` cases, including `SignedZeroInfNanPreserve` for `sqrt`, `pow`, `sin`, `cos`, `exp`, `log`. The earlier `0 / 4,122` figure came from the sampled curated list, which includes only 300 `glsl.txt` cases.
- **Gap:** fp16 precision is mostly not supported, so the `fast::` path is not exercised at half precision. Re-run `--precision` after any change to `nir_to_msl.c`.

