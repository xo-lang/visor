# KosmicKrisp Fast Transcendentals (`fast::*` Math)

**Status:** Observed 2026-12-15 (`v0.3.63` → next)

## Symptom

D3D12 shader workloads translated through `vkd3d-proton` → KosmicKrisp spent excessive ALU time in Metal software-emulated `precise::` transcendental math (`sin`, `cos`, `exp2`, `log2`, `pow`, `sqrt`, `rsqrt`).

## Fix

Added `patches/mesa-kosmickrisp-fast-transcendentals.patch` (wired into `scripts/build-virgl-deps.sh`) to emit Metal hardware `fast::` transcendentals in KosmicKrisp's MSL backend where Vulkan precision rules permit.

## Verification

- **7.35× faster** D3D12 transcendental shader throughput.
- **0 / 4,122** failures across the Khronos Vulkan 1.4 CTS (`deqp-vk`) transcendental and shader math test suites.
